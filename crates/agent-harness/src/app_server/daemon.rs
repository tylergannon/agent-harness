//! Discovery and startup of the shared app-server daemon, ported from Go's
//! `connect`, `daemonStatus` and `startup_lock.go`.
//!
//! The configured `codex` reports the daemon socket with `app-server daemon
//! version`. A turn-capable operation starts an absent daemon under a
//! private lock adjacent to the canonical socket, with the same file name
//! and `flock` semantics as Go, so Go and Rust starters exclude each other.
//! The selected endpoint is rechecked under the lock. The library never
//! stops or restarts a daemon.
//!
//! Go raises its own soft `RLIMIT_NOFILE` before starting a daemon. That
//! changes the whole host process, which a library must not do, so it is
//! not ported; an operator raises the limit in the shell that starts the
//! daemon, as Go documents for daemons it does not start.

use std::ffi::OsString;
use std::fs::{DirBuilder, File, OpenOptions, TryLockError};
use std::io;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::rpc::{Connection, Lane, Limits};
use super::{AppServerConfig, check_budget};
use crate::process::{DEFAULT_ENV, ProcessIo, capped, output_pipes};
use crate::turn::CancelToken;

/// Go's `requestTimeout`.
pub(crate) const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// The longest Unix socket path the platform can address.
#[cfg(target_os = "macos")]
const MAX_SOCKET_PATH: usize = 103;
#[cfg(not(target_os = "macos"))]
const MAX_SOCKET_PATH: usize = 107;

/// The exact cause 0.175.0 reports for an absent control socket.
const MISSING_SOCKET: &str = "Caused by:\n    No such file or directory (os error 2)";

/// Why no connection was made.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ConnectError {
    /// The daemon is down and the operation may not start it.
    NotRunning,
    /// Discovery, startup, dialing or initialization failed.
    Failed(String),
}

impl std::fmt::Display for ConnectError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotRunning => f.write_str("codex: app-server daemon is not running"),
            Self::Failed(e) => f.write_str(e),
        }
    }
}

/// A connected, initialized client.
#[derive(Debug)]
pub(crate) struct Connected {
    pub(crate) conn: Arc<Connection>,
    /// The daemon's `codexHome`, its scope identity.
    pub(crate) codex_home: String,
}

/// The environment for the configured `codex`: the shared allowlist,
/// locale, the configured passthrough, and `CODEX_HOME` when configured.
pub(crate) fn child_env(config: &AppServerConfig) -> Vec<(OsString, OsString)> {
    let mut env: Vec<(OsString, OsString)> = Vec::new();
    let names = DEFAULT_ENV
        .iter()
        .map(|n| (*n).to_owned())
        .chain(
            [
                "LC_ALL",
                "LC_CTYPE",
                "LC_NUMERIC",
                "LC_TIME",
                "LC_COLLATE",
                "LC_MONETARY",
                "LC_MESSAGES",
                "LC_PAPER",
                "LC_NAME",
                "LC_ADDRESS",
                "LC_TELEPHONE",
                "LC_MEASUREMENT",
                "LC_IDENTIFICATION",
            ]
            .into_iter()
            .map(str::to_owned),
        )
        .chain(
            config
                .pass_env
                .iter()
                .filter(|name| name.as_str() != "DIFFUSION_API_KEY")
                .cloned(),
        )
        .chain(std::iter::once("CODEX_HOME".to_owned()));
    for name in names {
        if let Some(value) = std::env::var_os(&name) {
            env.push((OsString::from(name), value));
        }
    }
    if let Some(home) = &config.home {
        env.retain(|(n, _)| n != "CODEX_HOME");
        env.push(("CODEX_HOME".into(), home.clone().into_os_string()));
    }
    // Nested `agent` calls from the daemon's tools detect their caller
    // from this, as Go's turn process sets it before starting a daemon.
    env.push(("AGENT_CALLER".into(), "codex".into()));
    env
}

/// What the native CLI printed and how it exited.
struct Output {
    ok: bool,
    exit: String,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
}

fn run_codex(
    config: &AppServerConfig,
    args: &[&str],
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<Output, String> {
    check_budget(deadline, cancel).map_err(|e| e.to_string())?;
    let mut cmd = Command::new(&config.program);
    cmd.args(args)
        .env_clear()
        .envs(child_env(config))
        .stdin(Stdio::null());
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    let (out, err) = output_pipes(&mut cmd).map_err(|e| e.to_string())?;
    let child = cancel
        .unless_cancelled(|| {
            if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "context deadline exceeded",
                ));
            }
            cmd.spawn()
        })
        .ok_or_else(|| "context canceled".to_owned())?
        .map_err(|e| {
            format!(
                "exec: {}: {}",
                crate::go_quote(&config.program.to_string_lossy()),
                crate::gotext::errno_text(&e)
            )
        })?;
    drop(cmd);
    let pipes = ProcessIo::new(cancel.clone(), Some(deadline));
    let (status, (stdout, _), (stderr, _)) = std::thread::scope(|scope| {
        let supervisor = scope.spawn(|| pipes.supervise(child, Duration::ZERO));
        let stderr = scope.spawn(|| capped(pipes.output(err)));
        let stdout = capped(pipes.output(out));
        (
            supervisor
                .join()
                .unwrap_or_else(|_| Err(io::Error::other("supervisor panicked"))),
            stdout,
            stderr
                .join()
                .unwrap_or_else(|_| (Vec::new(), Err(io::Error::other("stderr panicked")))),
        )
    });
    // A started daemon may keep inherited pipes open; the exit status of
    // the command, not EOF, decides the outcome.
    check_budget(deadline, cancel).map_err(|e| e.to_string())?;
    let status = status.map_err(|e| e.to_string())?;
    Ok(Output {
        ok: status.success(),
        exit: match status.code() {
            Some(code) => format!("exit status {code}"),
            None => status.to_string(),
        },
        stdout,
        stderr,
    })
}

/// The selected socket and whether the daemon is up.
fn status(
    config: &AppServerConfig,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<(PathBuf, bool), String> {
    let out = run_codex(
        config,
        &["app-server", "daemon", "version"],
        deadline,
        cancel,
    )
    .map_err(|e| format!("codex: app-server daemon version: {e}"))?;
    if !out.ok {
        let stderr = String::from_utf8_lossy(&out.stderr).replace("\r\n", "\n");
        let message = stderr.trim();
        let (first, cause) = message.split_once('\n').unwrap_or((message, ""));
        if let Some(socket) = first.strip_prefix("Error: failed to connect to ")
            && Path::new(socket).is_absolute()
            && cause.trim() == MISSING_SOCKET
        {
            return Ok((checked_socket(socket)?, false));
        }
        return Err(format!(
            "codex: app-server daemon version: {}: {message}",
            out.exit
        ));
    }
    let v: Value = serde_json::from_slice(&out.stdout)
        .map_err(|e| format!("codex: decode daemon version: {e}"))?;
    let socket = v.get("socketPath").and_then(Value::as_str).unwrap_or("");
    if socket.is_empty() {
        return Err(format!(
            "codex: daemon version has no socketPath: {}",
            String::from_utf8_lossy(&out.stdout).trim()
        ));
    }
    let running = matches!(
        v.get("status").and_then(Value::as_str),
        Some("running" | "alreadyRunning")
    );
    Ok((checked_socket(socket)?, running))
}

fn checked_socket(socket: &str) -> Result<PathBuf, String> {
    if !Path::new(socket).is_absolute() {
        return Err(format!(
            "codex: daemon socket {} is not absolute",
            crate::go_quote(socket)
        ));
    }
    if socket.len() > MAX_SOCKET_PATH {
        return Err(format!(
            "codex: daemon socket {} exceeds the {MAX_SOCKET_PATH}-byte Unix address limit",
            crate::go_quote(socket)
        ));
    }
    Ok(PathBuf::from(socket))
}

/// The startup lock beside the canonical socket directory. The file
/// persists: unlinking it could split waiters across inodes.
pub(crate) fn lock_path(socket: &Path) -> io::Result<PathBuf> {
    let dir = socket.parent().unwrap_or(Path::new("/"));
    DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let dir = dir.canonicalize()?;
    let mut name = socket.file_name().unwrap_or_default().to_owned();
    name.push(".gimbal-start.lock");
    Ok(dir.join(name))
}

fn lock_startup(socket: &Path, deadline: Instant, cancel: &CancelToken) -> Result<File, String> {
    let path = lock_path(socket).map_err(|e| format!("codex: startup lock path: {e}"))?;
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(&path)
        .map_err(|e| format!("codex: open startup lock: {e}"))?;
    loop {
        check_budget(deadline, cancel).map_err(|e| format!("codex: daemon startup lock: {e}"))?;
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(TryLockError::WouldBlock) => {}
            Err(TryLockError::Error(e)) => return Err(format!("codex: lock startup: {e}")),
        }
        cancel.wait_timeout(
            deadline
                .saturating_duration_since(Instant::now())
                .min(Duration::from_millis(10)),
        );
    }
}

/// Starts the daemon under the startup lock unless another starter did.
fn start_locked(
    config: &AppServerConfig,
    socket: &Path,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<PathBuf, String> {
    let lock = lock_startup(socket, deadline, cancel)?;
    let selected = lock_path(socket).map_err(|e| e.to_string())?;
    let same = |current: &Path| -> Result<bool, String> {
        Ok(lock_path(current).map_err(|e| e.to_string())? == selected)
    };
    let (current, running) = status(config, deadline, cancel)?;
    if !same(&current)? {
        return Err("codex: daemon endpoint changed while waiting for startup lock".to_owned());
    }
    if running {
        return Ok(current);
    }
    let out = run_codex(config, &["app-server", "daemon", "start"], deadline, cancel)
        .map_err(|e| format!("codex: start app-server daemon: {e}"))?;
    if !out.ok {
        return Err(format!(
            "codex: start app-server daemon: {}: {}",
            out.exit,
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let up = deadline.min(Instant::now() + Duration::from_secs(10));
    loop {
        let (current, running) = status(config, up, cancel)?;
        if !same(&current)? {
            return Err("codex: daemon endpoint changed during startup".to_owned());
        }
        if running {
            drop(lock);
            return Ok(current);
        }
        cancel.wait_timeout(
            up.saturating_duration_since(Instant::now())
                .min(Duration::from_millis(100)),
        );
    }
}

/// Finds the daemon, starting it only when `start` is set, then dials and
/// initializes one client connection.
pub(crate) fn connect(
    config: &AppServerConfig,
    start: bool,
    limits: Limits,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<Connected, ConnectError> {
    let (mut socket, running) = status(config, deadline, cancel).map_err(ConnectError::Failed)?;
    if !running {
        if !start {
            return Err(ConnectError::NotRunning);
        }
        socket = start_locked(config, &socket, deadline, cancel).map_err(ConnectError::Failed)?;
    }
    dial(&socket, limits, deadline, cancel, None)
}

pub(super) fn version(
    config: &AppServerConfig,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<String, String> {
    let out = run_codex(config, &["--version"], deadline, cancel)?;
    if out.ok
        && let Some(version) = String::from_utf8_lossy(&out.stdout)
            .trim()
            .strip_prefix("codex-cli ")
        && !version.is_empty()
        && !version.contains(char::is_whitespace)
    {
        return Ok(version.to_owned());
    }
    Err(format!("cannot determine Codex version ({})", out.exit))
}

pub(super) fn dial(
    socket: &Path,
    limits: Limits,
    deadline: Instant,
    cancel: &CancelToken,
    expected_version: Option<&str>,
) -> Result<Connected, ConnectError> {
    let conn = Connection::open(socket, limits, deadline, cancel).map_err(|e| {
        ConnectError::Failed(format!(
            "codex: dial app-server daemon at {}: {e}",
            socket.display()
        ))
    })?;
    let conn = Arc::new(conn);
    let initialized = conn
        .call(
            "initialize",
            json!({
                "clientInfo": {"name": "agent-harness", "title": "Agent Harness", "version": env!("CARGO_PKG_VERSION")},
                "capabilities": {"experimentalApi": true},
            }),
            Lane::Normal,
            deadline,
            Some(cancel),
        )
        .map_err(|e| e.to_string())
        .and_then(|reply| {
            check_budget(deadline, cancel).map_err(|e| e.to_string())?;
            if let Some(version) = expected_version {
                let agent = reply["userAgent"].as_str().unwrap_or_default();
                if agent.split_whitespace().next() != Some(&format!("agent-harness/{version}")) {
                    return Err(format!("expected Codex {version}, got {agent:?}"));
                }
            }
            conn.notify("initialized", json!({}))
                .map_err(|e| e.to_string())?;
            Ok(reply
                .get("codexHome")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned())
        });
    match initialized {
        Ok(codex_home) => Ok(Connected { conn, codex_home }),
        Err(e) => {
            conn.shutdown("initialization failed");
            Err(ConnectError::Failed(e))
        }
    }
}
