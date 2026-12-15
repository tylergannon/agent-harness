//! One user, one native Codex executable, one foreground app-server.
//! A control stream lives for one operation. The supervisor never receives
//! prompts, queues requests or proxies RPC. Only unsent callers may wait.

use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use nix::poll::{PollFd, PollFlags, poll};
use rustix::process::{
    Pid, Signal, WaitId, WaitIdOptions, kill_process, kill_process_group, waitid,
};
use tempfile::TempDir;

use super::daemon::{self, ConnectError};
use super::rpc::{Limits, connect_unix, wait_ready};
use super::{AppServerConfig, check_budget};
use crate::turn::CancelToken;

const IDLE: Duration = Duration::from_secs(60);
const CONTROL: &str = "control.sock";

fn directory() -> Option<PathBuf> {
    let home = PathBuf::from(std::env::var_os("HOME")?);
    if !home.is_absolute()
        || std::env::var_os("CODEX_HOME").is_some_and(|p| Path::new(&p) != home.join(".codex"))
    {
        return None;
    }
    Some(home.join(".agent/supervisor"))
}

pub(super) fn installed() -> Option<PathBuf> {
    // A broken link must surface a failed start, never fall back to the
    // borrowed daemon (which may be running a completely different build).
    directory().filter(|d| d.join("codex").is_symlink())
}

#[derive(Debug)]
pub(super) struct Permit {
    control: UnixStream,
    pub(super) socket: PathBuf,
}

fn open(stream: &UnixStream) -> bool {
    matches!((&*stream).read(&mut [0]), Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted))
}

impl Permit {
    pub(super) fn alive(&self) -> bool {
        open(&self.control)
    }
}

pub(super) fn acquire(
    dir: &Path,
    start: bool,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<Permit, ConnectError> {
    let failed =
        |e: io::Error| ConnectError::Failed(format!("codex supervisor (before dispatch): {e}"));
    loop {
        let mut stream = connect_unix(&dir.join(CONTROL), deadline, cancel).map_err(failed)?;
        stream
            .write_all(if start { b"S" } else { b"C" })
            .map_err(failed)?;
        let mut response = Vec::new();
        loop {
            wait_ready(&stream, PollFlags::POLLIN, deadline, cancel).map_err(failed)?;
            let mut buf = [0; 1024];
            let n = stream.read(&mut buf).map_err(failed)?;
            response.extend_from_slice(&buf[..n]);
            if response.ends_with(b"\n") {
                break;
            }
            if n == 0 || response.len() > 4096 {
                return Err(failed(io::Error::other("incomplete supervisor response")));
            }
        }
        let response = String::from_utf8_lossy(&response);
        match response.trim_end() {
            "absent" => return Err(ConnectError::NotRunning),
            "draining" => {
                cancel.wait_timeout(
                    deadline
                        .saturating_duration_since(Instant::now())
                        .min(Duration::from_millis(100)),
                );
            }
            reply => {
                if let Some(name) = reply.strip_prefix("ready ")
                    && name.starts_with("gen-")
                    && !name.contains('/')
                {
                    return Ok(Permit {
                        control: stream,
                        socket: dir.join(name).join("s"),
                    });
                }
                return Err(failed(io::Error::other(reply.to_owned())));
            }
        }
    }
}

/// Resolve symlink switches and in-place package updates on every admission.
#[derive(PartialEq, Eq)]
struct Image {
    path: PathBuf,
    identity: (u64, u64, i64, i64),
}

impl Image {
    fn read(dir: &Path) -> io::Result<Self> {
        let path = dir.join("codex").canonicalize()?;
        let m = path.metadata()?;
        Ok(Self {
            path,
            identity: (m.dev(), m.ino(), m.ctime(), m.ctime_nsec()),
        })
    }
}

struct Server {
    child: Child,
    image: Image,
    generation: TempDir,
    draining: bool,
}

impl Server {
    fn start(dir: &Path, image: Image) -> io::Result<Self> {
        let generation = tempfile::Builder::new().prefix("gen-").tempdir_in(dir)?;
        let socket = generation.path().join("s");
        std::os::unix::net::SocketAddr::from_pathname(&socket)?;
        let config = AppServerConfig {
            program: image.path.clone().into_os_string(),
            ..Default::default()
        };
        let deadline = Instant::now() + Duration::from_secs(10);
        let cancel = CancelToken::new();
        let version = daemon::version(&config, deadline, &cancel).map_err(io::Error::other)?;
        let child = Command::new(&image.path)
            .args(["app-server", "--listen"])
            .arg(format!("unix://{}", socket.display()))
            .env_clear()
            .envs(daemon::child_env(&config))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .process_group(0)
            .spawn()?;
        let mut server = Self {
            child,
            image,
            generation,
            draining: false,
        };
        let result = server.ready(dir, &socket, &version, deadline, &cancel);
        if let Err(e) = result {
            // No operation has been granted. Failed startup cannot have
            // admitted work. The group leader is still ours, even on exit.
            server.reap()?;
            return Err(e);
        }
        eprintln!(
            "Codex {version} started (pid {}, {})",
            server.child.id(),
            server.image.path.display()
        );
        Ok(server)
    }

    fn ready(
        &mut self,
        dir: &Path,
        socket: &Path,
        version: &str,
        deadline: Instant,
        cancel: &CancelToken,
    ) -> io::Result<()> {
        while !socket.exists() {
            check_budget(deadline, cancel)?;
            if self.exited()? {
                return Err(io::Error::other("app-server exited during startup"));
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let probe = daemon::dial(socket, Limits::default(), deadline, cancel, Some(version))
            .map_err(|e| io::Error::other(e.to_string()))?;
        probe.conn.shutdown("startup probe complete");
        if Image::read(dir)? != self.image {
            return Err(io::Error::other("Codex changed during startup"));
        }
        Ok(())
    }

    fn retire(&mut self) -> io::Result<()> {
        if !self.draining {
            // SIGHUP closes native admission and waits for any work that
            // outlived its caller. Never escalate a slow drain on upgrade.
            kill_process(Pid::from_child(&self.child), Signal::HUP)?;
            self.draining = true;
        }
        Ok(())
    }

    fn exited(&self) -> io::Result<bool> {
        let pid = Pid::from_child(&self.child);
        // Keep the leader unreaped until cleanup, so the group ID cannot be
        // reused. Descendants that left this group are outside our ownership.
        let options = WaitIdOptions::EXITED | WaitIdOptions::NOHANG | WaitIdOptions::NOWAIT;
        Ok(waitid(WaitId::Pid(pid), options)?.is_some())
    }

    fn reap(&mut self) -> io::Result<()> {
        let pid = Pid::from_child(&self.child);
        if let Err(e) = kill_process_group(pid, Signal::KILL)
            && e != rustix::io::Errno::SRCH
        {
            eprintln!("Codex helper cleanup failed: {e}");
        }
        let status = self.child.wait()?;
        eprintln!("Codex pid {pid} exited: {status}");
        Ok(())
    }
}

/// Run the installed per-user Codex supervisor until shutdown is requested.
/// The service manager owns this foreground process and handles recovery.
pub fn supervise(stop: &AtomicBool) -> io::Result<()> {
    let dir = installed().ok_or_else(|| {
        io::Error::other("expected ~/.agent/supervisor/codex symlink and default CODEX_HOME")
    })?;
    serve(&dir, stop, IDLE)
}

pub(super) fn serve(dir: &Path, stop: &AtomicBool, idle: Duration) -> io::Result<()> {
    let meta = dir.symlink_metadata()?;
    if !meta.is_dir()
        || meta.mode() & 0o077 != 0
        || meta.uid() != rustix::process::geteuid().as_raw()
    {
        return Err(io::Error::other(
            "supervisor requires a private, user-owned directory (0700)",
        ));
    }
    let lock = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join("owner.lock"))?;
    lock.try_lock()
        .map_err(|e| io::Error::other(format!("supervisor lock: {e}")))?;
    let path = dir.join(CONTROL);
    if path
        .symlink_metadata()
        .is_ok_and(|m| m.file_type().is_socket())
    {
        fs::remove_file(&path)?;
    }
    let listener = UnixListener::bind(&path)?;
    listener.set_nonblocking(true)?;
    let mut server: Option<Server> = None;
    let mut users: Vec<UnixStream> = Vec::new();
    let mut last = Instant::now();
    loop {
        let mut fds = vec![PollFd::new(listener.as_fd(), PollFlags::POLLIN)];
        fds.extend(
            users
                .iter()
                .map(|s| PollFd::new(s.as_fd(), PollFlags::POLLIN)),
        );
        let tick = if server.as_ref().is_some_and(|s| s.draining) {
            25u16
        } else {
            500
        };
        match poll(&mut fds, tick) {
            Ok(_) | Err(nix::errno::Errno::EINTR) => {}
            Err(e) => return Err(e.into()),
        }
        if !users.is_empty() {
            users.retain(open);
            last = Instant::now();
        }
        if let Some(current) = &mut server
            && current.exited()?
        {
            current.reap()?;
            users.clear();
            server = None;
        }
        let stopping = stop.load(Ordering::Relaxed);
        if users.is_empty()
            && (stopping || last.elapsed() >= idle)
            && let Some(current) = &mut server
        {
            current.retire()?;
        }
        if stopping && server.is_none() {
            return fs::remove_file(path);
        }
        let (mut stream, _) = match listener.accept() {
            Ok(pair) => pair,
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                ) =>
            {
                continue;
            }
            Err(e) => return Err(e),
        };
        let mut request = [0];
        stream.set_nonblocking(false)?;
        stream.set_read_timeout(Some(Duration::from_millis(100)))?;
        if stream.read_exact(&mut request).is_err() || !matches!(request[0], b'S' | b'C') {
            continue;
        }
        stream.set_nonblocking(true)?;
        if stopping || users.len() >= 256 {
            let _ = writeln!(stream, "supervisor stopping or busy");
            continue;
        }
        if request[0] == b'C' && server.is_none() {
            let _ = writeln!(stream, "absent");
            continue;
        }
        let image = match Image::read(dir) {
            Ok(image) => image,
            Err(e) => {
                let _ = writeln!(stream, "cannot resolve Codex: {e}");
                continue;
            }
        };
        if let Some(current) = &mut server {
            if current.draining || current.image != image {
                if users.is_empty() {
                    current.retire()?;
                }
                let _ = writeln!(stream, "draining");
                continue;
            }
        } else {
            match Server::start(dir, image) {
                Ok(child) => server = Some(child),
                Err(e) => {
                    eprintln!("Codex startup failed: {e}");
                    let _ = writeln!(stream, "Codex startup failed: {e}");
                    continue;
                }
            }
        }
        let current = server.as_ref().expect("started above");
        let name = current
            .generation
            .path()
            .file_name()
            .expect("generation name");
        last = Instant::now();
        if writeln!(stream, "ready {}", name.to_string_lossy()).is_ok() {
            users.push(stream);
        }
    }
}
