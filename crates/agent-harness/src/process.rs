//! Owned native pipes and process-group supervision shared by the CLI adapters.

use std::fs::File;
use std::io::{self, BufRead, PipeReader, PipeWriter, Read, Write};
use std::os::fd::AsFd;
use std::process::{Child, Command, ExitStatus};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use nix::errno::Errno;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use nix::poll::{PollFd, PollFlags, poll};

use crate::turn::CancelToken;

/// The largest JSONL event accepted, as in Go.
pub const MAX_EVENT_BYTES: usize = 32 << 20;

/// The native stderr retained for diagnostics; the rest is drained.
pub const MAX_DIAGNOSTIC_BYTES: usize = 16 << 10;

/// The file descriptor at which the native process inherits the session
/// lease. It is mapped into that child only.
pub const LEASE_FD: i32 = 16;

/// Base environment allowed for native harness processes.
pub const DEFAULT_ENV: &[&str] = &[
    "HOME",
    "PATH",
    "USER",
    "LOGNAME",
    "SHELL",
    "TMPDIR",
    "TERM",
    "LANG",
    "TZ",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy",
    "NO_PROXY",
    "no_proxy",
    "ALL_PROXY",
    "all_proxy",
];

/// Whether `id` has the shape of a native thread UUID.
pub fn is_native_id(id: &str) -> bool {
    let groups: Vec<&str> = id.split('-').collect();
    groups.len() == 5
        && groups
            .iter()
            .zip([8, 4, 4, 4, 12])
            .all(|(g, n)| g.len() == n && g.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// A random version 4 UUID, the shape of native harness session IDs.
pub(crate) fn new_native_id() -> io::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(io::Error::other)?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    ))
}

pub(crate) const WAIT_DELAY: Duration = Duration::from_secs(5);
const CANCELED_DRAIN: Duration = Duration::from_millis(100);
pub(crate) const POLL_MS: u16 = 20;

#[cfg(unix)]
pub(crate) fn map_lease(cmd: &mut Command, lease: &File) -> io::Result<()> {
    map_lease_with(cmd, lease, [])
}

#[cfg(unix)]
pub(crate) fn map_lease_with(
    cmd: &mut Command,
    lease: &File,
    descriptors: impl IntoIterator<Item = command_fds::FdMapping>,
) -> io::Result<()> {
    use command_fds::{CommandFdExt, FdMapping};
    let parent_fd = std::os::fd::OwnedFd::from(lease.try_clone()?);
    let mut mappings = vec![FdMapping {
        parent_fd,
        child_fd: LEASE_FD,
    }];
    mappings.extend(descriptors);
    cmd.fd_mappings(mappings)
        .map(|_| ())
        .map_err(io::Error::other)
}

#[cfg(not(unix))]
pub(crate) fn map_lease(_: &mut Command, _: &File) -> io::Result<()> {
    Err(io::Error::other("session leases require Unix"))
}

pub(crate) fn set_nonblocking(fd: &impl AsFd) -> io::Result<()> {
    let flags = OFlag::from_bits_retain(fcntl(fd, FcntlArg::F_GETFL)?);
    fcntl(fd, FcntlArg::F_SETFL(flags | OFlag::O_NONBLOCK))?;
    Ok(())
}

pub(crate) fn output_pipes(cmd: &mut Command) -> io::Result<(PipeReader, PipeReader)> {
    let (out, child_out) = io::pipe()?;
    let (err, child_err) = io::pipe()?;
    set_nonblocking(&out)?;
    set_nonblocking(&err)?;
    cmd.stdout(child_out).stderr(child_err);
    Ok((out, err))
}

/// Poll in short intervals so a descriptor that never becomes ready still
/// sees changes to the process state. Only the parent ends are nonblocking.
pub(crate) fn poll_pipe(
    fd: &impl AsFd,
    interest: PollFlags,
    timeout_ms: u16,
) -> io::Result<PollFlags> {
    let mut fds = [PollFd::new(fd.as_fd(), interest)];
    match poll(&mut fds, timeout_ms) {
        Ok(_) => Ok(fds[0].revents().unwrap_or_else(PollFlags::empty)),
        Err(Errno::EINTR) => Ok(PollFlags::empty()),
        Err(e) => Err(e.into()),
    }
}

pub(crate) struct ProcessIo {
    cancel: CancelToken,
    pub(crate) abort: CancelToken,
    deadline: Mutex<Option<Instant>>,
    finished: OnceLock<Instant>,
    eof_deadline: OnceLock<Instant>,
    signalled: AtomicBool,
}

impl ProcessIo {
    pub(crate) fn new(cancel: CancelToken, deadline: Option<Instant>) -> Self {
        Self {
            cancel,
            abort: CancelToken::new(),
            deadline: Mutex::new(deadline),
            finished: OnceLock::new(),
            eof_deadline: OnceLock::new(),
            signalled: AtomicBool::new(false),
        }
    }

    pub(crate) fn stdin_closed(&self) {
        let _ = self.eof_deadline.set(Instant::now() + WAIT_DELAY);
    }

    pub(crate) fn set_deadline(&self, next: Option<Instant>) {
        *self.deadline.lock().unwrap_or_else(PoisonError::into_inner) = next;
    }

    pub(crate) fn signalled(&self) -> bool {
        self.signalled.load(Ordering::Relaxed)
    }

    fn cancelled_at(&self) -> Option<Instant> {
        let deadline = *self.deadline.lock().unwrap_or_else(PoisonError::into_inner);
        [
            self.cancel.cancelled_at(),
            self.abort.cancelled_at(),
            self.eof_deadline
                .get()
                .copied()
                .filter(|at| *at <= Instant::now()),
            deadline.filter(|at| *at <= Instant::now()),
        ]
        .into_iter()
        .flatten()
        .min()
    }

    pub(crate) fn supervise(&self, child: Child, grace: Duration) -> io::Result<ExitStatus> {
        self.supervise_with(child, grace, || false)
    }

    /// Supervises a process-group leader held alive by its parent until the
    /// command has reported its status. Terminate the group before reaping
    /// the leader, including when ordinary shell work has finished.
    pub(crate) fn supervise_shell(&self, child: Child) -> io::Result<ExitStatus> {
        let pid = child.id();
        self.supervise_with(child, Duration::ZERO, || signal_group_id(pid, Signal::Kill))
    }

    /// The native interrupt can replace the initial signal when it was delivered.
    pub(crate) fn supervise_with(
        &self,
        mut child: Child,
        grace: Duration,
        interrupt: impl FnOnce() -> bool,
    ) -> io::Result<ExitStatus> {
        let status = self.wait(&mut child, grace, interrupt);
        let _ = self.finished.set(Instant::now());
        if status.is_err() {
            // A child stuck in the kernel may take longer to reap even
            // after SIGKILL. Keep it out of the scope's join in that case.
            let _ = std::thread::Builder::new().spawn(move || child.wait());
        }
        status
    }

    /// This thread alone reaps and signals. Once it sees an exit it never
    /// signals the group, even if another process still holds its pipes.
    fn wait(
        &self,
        child: &mut Child,
        grace: Duration,
        interrupt: impl FnOnce() -> bool,
    ) -> io::Result<ExitStatus> {
        let mut interrupt = Some(interrupt);
        let mut interrupted: Option<Instant> = None;
        let mut killed: Option<Instant> = None;
        let interval = Duration::from_millis(POLL_MS.into());
        loop {
            if let Some(status) = child.try_wait()? {
                return Ok(status);
            }
            if self.cancelled_at().is_none() {
                self.cancel.wait_timeout(interval);
                continue;
            }
            match (interrupted, killed) {
                (None, _) => {
                    if !interrupt.take().is_some_and(|interrupt| interrupt())
                        && signal_group(child, Signal::Interrupt)
                    {
                        self.signalled.store(true, Ordering::Relaxed);
                    }
                    interrupted = Some(Instant::now());
                }
                (Some(at), None) if at.elapsed() >= grace => {
                    if signal_group(child, Signal::Kill) {
                        self.signalled.store(true, Ordering::Relaxed);
                    }
                    killed = Some(Instant::now());
                }
                (_, Some(at)) if at.elapsed() >= WAIT_DELAY => {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "native child did not exit after SIGKILL",
                    ));
                }
                _ => {}
            }
            std::thread::sleep(interval);
        }
    }

    pub(crate) fn write_prompt(
        &self,
        mut pipe: PipeWriter,
        mut remaining: &[u8],
    ) -> io::Result<()> {
        while !remaining.is_empty() {
            if self.finished.get().is_some() || self.cancelled_at().is_some() {
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "Codex stdin closed before sending the full prompt",
                ));
            }
            match pipe.write(remaining) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(n) => remaining = &remaining[n..],
                Err(e) if e.kind() == io::ErrorKind::BrokenPipe => return Ok(()),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    poll_pipe(&pipe, PollFlags::POLLOUT, POLL_MS)?;
                }
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    pub(crate) fn output(&self, reader: PipeReader) -> ProcessOutput<'_> {
        ProcessOutput {
            process: self,
            reader,
        }
    }
}

pub(crate) struct ProcessOutput<'a> {
    process: &'a ProcessIo,
    reader: PipeReader,
}

impl Read for ProcessOutput<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            if let Some(&finished) = self.process.finished.get()
                && (finished.elapsed() >= WAIT_DELAY
                    || self
                        .process
                        .cancelled_at()
                        .is_some_and(|at| finished.max(at).elapsed() >= CANCELED_DRAIN))
                // A slow observer can reach the deadline with all writers
                // already gone. The remaining bytes can be read to EOF.
                && !poll_pipe(&self.reader, PollFlags::POLLIN, 0)?.contains(PollFlags::POLLHUP)
            {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "native output pipe did not close after the child exited",
                ));
            }
            match self.reader.read(buf) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    poll_pipe(&self.reader, PollFlags::POLLIN, POLL_MS)?;
                }
                result => return result,
            }
        }
    }
}

pub(crate) fn with_io_status(
    status: io::Result<ExitStatus>,
    io_status: io::Result<()>,
) -> io::Result<ExitStatus> {
    let status = status?;
    if status.success() {
        io_status?;
    }
    Ok(status)
}

#[derive(Clone, Copy)]
enum Signal {
    Interrupt,
    Kill,
}

#[cfg(unix)]
fn signal_group(child: &Child, signal: Signal) -> bool {
    signal_group_id(child.id(), signal)
}

#[cfg(unix)]
fn signal_group_id(pid: u32, signal: Signal) -> bool {
    use nix::sys::signal::{Signal as Sig, killpg};
    use nix::unistd::Pid;
    let Ok(pid) = i32::try_from(pid) else {
        return false;
    };
    let sig = match signal {
        Signal::Interrupt => Sig::SIGINT,
        Signal::Kill => Sig::SIGKILL,
    };
    // ESRCH means the group already exited.
    killpg(Pid::from_raw(pid), sig).is_ok()
}

#[cfg(not(unix))]
fn signal_group(_: &Child, _: Signal) -> bool {
    false
}

/// Drains diagnostics, keeping the prefix even on a read error.
pub(crate) fn capped(mut r: impl Read) -> (Vec<u8>, io::Result<()>) {
    let mut kept = Vec::new();
    let mut buf = [0u8; 8192];
    loop {
        match r.read(&mut buf) {
            Ok(0) => return (kept, Ok(())),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return (kept, Err(e)),
            Ok(n) => {
                let room = MAX_DIAGNOSTIC_BYTES.saturating_sub(kept.len());
                kept.extend_from_slice(&buf[..n.min(room)]);
            }
        }
    }
}

/// Read a bounded newline-terminated JSONL frame, retaining buffer capacity.
pub(crate) fn read_frame(
    reader: &mut impl BufRead,
    line: &mut Vec<u8>,
) -> Result<bool, FrameError> {
    line.clear();
    loop {
        let buf = match reader.fill_buf() {
            Ok([]) if line.is_empty() => return Ok(false),
            Ok([]) => return Err(FrameError::Partial),
            Ok(buf) => buf,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(FrameError::Io(e)),
        };
        let end = buf.iter().position(|b| *b == b'\n');
        let chunk = &buf[..end.unwrap_or(buf.len())];
        let used = chunk.len() + usize::from(end.is_some());
        if line.len() + chunk.len() > MAX_EVENT_BYTES {
            return Err(FrameError::Oversized);
        }
        line.extend_from_slice(chunk);
        reader.consume(used);
        if end.is_some() {
            return Ok(true);
        }
    }
}

pub(crate) enum FrameError {
    Partial,
    Oversized,
    Io(io::Error),
}
