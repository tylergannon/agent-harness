//! The foreground relay and the turn worker.
//!
//! The foreground starts `agent _turn ARGS` with a pipe as its standard
//! input and keeps the only writer. The worker owns the session lock and
//! cancels its operation when that pipe reaches end of file, when it
//! receives SIGINT, SIGTERM, or SIGHUP, or when `--timeout` expires.
//! Cancellation interrupts native work and records the outcome; it never
//! makes an assignment eligible for replay. A second signal to either
//! process restores the default action.

use std::ffi::OsString;
use std::fs;
use std::io::{self, Read, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{ChildStdin, Command, ExitCode, Stdio};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use agent_harness::config::HomeError;
use agent_harness::go_quote;
use agent_harness::selection;
use agent_harness::session::{Progress, ResumeRequest, Store};
use agent_harness::turn::{CancelToken, OutputSchema};
use signal_hook::consts::{SIGHUP, SIGINT, SIGTERM};
use signal_hook::iterator::Signals;
use signal_hook::low_level::emulate_default_handler;

use crate::flags::Options;

const SIGNALS: [i32; 3] = [SIGINT, SIGTERM, SIGHUP];

pub(crate) fn supervise() -> ExitCode {
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let run = || -> io::Result<()> {
        for signal in [SIGINT, SIGTERM] {
            signal_hook::flag::register(signal, Arc::clone(&stop))?;
        }
        agent_harness::app_server::supervise(&stop)
    };
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("agent: supervisor: {e}");
            ExitCode::FAILURE
        }
    }
}

/// Runs the worker and relays its exit. The worker writes the answer and
/// every diagnostic itself.
pub(crate) fn foreground(_: &[String]) -> ExitCode {
    let fail = |e: io::Error| {
        let _ = writeln!(io::stderr(), "agent: {e}");
        ExitCode::FAILURE
    };
    let exe = match std::env::current_exe() {
        Ok(exe) => exe,
        Err(e) => return fail(e),
    };
    // Register before the worker starts so no signal falls between.
    let mut signals = match Signals::new(SIGNALS) {
        Ok(s) => s,
        Err(e) => return fail(e),
    };
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let mut child = match Command::new(exe)
        .arg("_turn")
        .args(args)
        .stdin(Stdio::piped())
        .spawn()
    {
        Ok(child) => child,
        Err(e) => return fail(e),
    };
    let writer: Arc<Mutex<Option<ChildStdin>>> = Arc::new(Mutex::new(child.stdin.take()));
    let held = Arc::clone(&writer);
    std::thread::spawn(move || {
        let mut seen = false;
        for sig in signals.forever() {
            if seen {
                let _ = emulate_default_handler(sig);
            }
            seen = true;
            drop(held.lock().unwrap_or_else(PoisonError::into_inner).take());
        }
    });
    let status = child.wait();
    drop(writer);
    match status {
        Ok(status) if status.success() => ExitCode::SUCCESS,
        Ok(_) => ExitCode::FAILURE,
        Err(e) => fail(e),
    }
}

/// Starts watching the worker's cancellation sources: the foreground pipe
/// and termination signals.
pub(crate) fn watch() -> CancelToken {
    let cancel = CancelToken::new();
    let token = cancel.clone();
    std::thread::spawn(move || {
        let _ = io::copy(&mut io::stdin().lock(), &mut io::sink());
        token.cancel();
    });
    if let Ok(mut signals) = Signals::new(SIGNALS) {
        let token = cancel.clone();
        std::thread::spawn(move || {
            let mut seen = false;
            for sig in signals.forever() {
                if seen {
                    let _ = emulate_default_handler(sig);
                }
                seen = true;
                token.cancel();
            }
        });
    } else {
        let _ = writeln!(io::stderr(), "agent: cannot watch termination signals");
        cancel.cancel();
    }
    cancel
}

/// A validated operation.
pub(crate) struct Request<'a> {
    pub(crate) opt: &'a Options,
    pub(crate) root: &'a Path,
    pub(crate) custom_root: bool,
    pub(crate) home: Result<PathBuf, HomeError>,
    pub(crate) caller: &'static str,
    pub(crate) selection: selection::Request,
    pub(crate) schema: Option<&'a OutputSchema>,
}

/// Starts, resumes, or closes a session.
pub(crate) fn dispatch(
    req: &Request<'_>,
    out: &mut dyn Write,
    cancel: &CancelToken,
) -> Result<(), String> {
    let opt = req.opt;
    let timeout = Duration::from_nanos(opt.timeout_ns.unsigned_abs());
    let started = Instant::now();
    let timer = cancel.clone();
    std::thread::spawn(move || {
        if !timer.wait_timeout(timeout.saturating_sub(started.elapsed())) {
            timer.cancel();
        }
    });
    let store = Store::new(req.root);
    let mut diag = io::stderr();
    let ioerr = |e: io::Error| e.to_string();
    if !opt.close.is_empty() {
        let report = store
            .close(&opt.close, timeout)
            .map_err(|e| e.to_string())?;
        if report.release_unconfirmed {
            writeln!(
                diag,
                "Native release unconfirmed: the prior process did not record a complete native lifecycle."
            )
            .map_err(ioerr)?;
        }
        return writeln!(diag, "Closed session {}", opt.close).map_err(ioerr);
    }
    let (session, selected) = if opt.resume.is_empty() && opt.fork.is_empty() {
        let home = req.home.clone().map_err(|e| e.to_string())?;
        let selected = agent_harness::fresh_selection(&home, &req.selection, req.caller)
            .map_err(|e| e.to_string())?;
        if !opt.steer_file.is_empty()
            && !matches!(
                selected.transport.as_str(),
                "claude" | "agy" | "codex-app-server" | "pi"
            )
        {
            return Err(STEER_PROVIDERS.to_owned());
        }
        let session = store
            .start(&selected, Path::new(&opt.workdir))
            .map_err(|e| e.to_string())?;
        (session, Some(selected))
    } else {
        let given = |name: &str, value: &str| opt.is_set(name).then(|| value.to_owned());
        let resume = ResumeRequest {
            provider: given("provider", &opt.provider),
            model: given("model", &opt.model),
            effort: given("effort", &opt.effort),
            workdir: opt.is_set("workdir").then(|| PathBuf::from(&opt.workdir)),
            access: crate::continuation_access(opt)?,
        };
        let session = if opt.fork.is_empty() {
            store.resume(&opt.resume, &resume)
        } else {
            store.fork(&opt.fork, &resume)
        }
        .map_err(|e| e.to_string())?;
        (session, None)
    };
    let id = session.id().to_owned();
    let record = session.record();
    let transport = if record.transport.is_empty() {
        record.provider.clone()
    } else {
        record.transport.clone()
    };
    let model = record.model.clone();
    if !opt.steer_file.is_empty()
        && !matches!(
            transport.as_str(),
            "claude" | "agy" | "codex-app-server" | "pi" | "codex"
        )
    {
        return Err(STEER_PROVIDERS.to_owned());
    }
    let session = session.with_deadline(started + timeout);
    write!(diag, "Session: {id}\nState: {}\n", session.dir().display()).map_err(ioerr)?;
    if let Some(selected) = &selected {
        writeln!(
            diag,
            "Selection: {}",
            selected.explanation_json().trim_end()
        )
        .map_err(ioerr)?;
    }
    let prompt = opt.args.first().map_or("", String::as_str);
    if started.elapsed() >= timeout {
        cancel.cancel();
    }
    let finished = CancelToken::new();
    if !opt.steer_file.is_empty() {
        watch_steer(
            PathBuf::from(&opt.steer_file),
            session.steering(),
            finished.clone(),
        );
    }
    let report = session.run_turn_with_schema(
        prompt,
        req.schema,
        &mut |progress| {
            if let Progress::RunStarted(dir) = progress {
                writeln!(io::stderr(), "Run: {}", dir.display()).map_err(|e| e.to_string())?;
            }
            Ok(())
        },
        cancel,
    );
    finished.cancel();
    if !report.detach_error.is_empty() {
        writeln!(diag, "Native detach: {}", report.detach_error).map_err(ioerr)?;
    }
    let continuation = report
        .resumable
        .then(|| continuation_command(req.root, req.custom_root, &id));
    let result = match report.result {
        Ok(result) => result
            .answer(req.schema.is_some())
            .map_err(|e| e.to_string())
            .and_then(|mut answer| {
                if !answer.ends_with('\n') {
                    answer.push('\n');
                }
                out.write_all(answer.as_bytes())
                    .and_then(|()| out.flush())
                    .map_err(ioerr)
            }),
        Err(e) => {
            let mut message = format!("{transport} model {}: {e}", go_quote(&model));
            if let Some(run) = &report.pending_run {
                message.push_str(&format!(
                    "; no confirmed continuation after {run}; use --close {id} and start a new session"
                ));
            }
            Err(message)
        }
    };
    if let Some(line) = continuation {
        let _ = writeln!(diag, "{line}");
    }
    result
}

const STEER_PROVIDERS: &str =
    "--steer-file requires a Claude, Antigravity, Codex app-server or Pi session";

/// Reads a steer from a regular file published by the caller. Claude and
/// Antigravity take one steer. The Codex app-server re-arms when the file's
/// content changes, so a later `resume` can confirm a paused recovery.
fn watch_steer(path: PathBuf, steer: agent_harness::session::Steering, finished: CancelToken) {
    const LIMIT: u64 = 64 << 10;
    let rearm = steer.provider() == Some("codex-app-server");
    std::thread::spawn(move || {
        let mut message: Option<String> = None;
        let mut handled: Option<String> = None;
        while !finished.is_cancelled() {
            if rearm {
                // During admission or recovery the active slot can reject
                // a message temporarily. Re-read the publication on retry.
                message = None;
            }
            if message.is_none() {
                match fs::metadata(&path) {
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Ok(meta) if meta.is_file() && meta.len() <= LIMIT => {
                        let mut text = String::new();
                        let result = fs::File::open(&path)
                            .and_then(|f| f.take(LIMIT + 1).read_to_string(&mut text));
                        if result.is_ok() && text.len() as u64 <= LIMIT && !text.trim().is_empty() {
                            if handled.as_deref() != Some(text.as_str()) {
                                message = Some(text);
                            }
                        } else if rearm && result.is_ok() && text.is_empty() {
                            // A publisher can temporarily expose an empty
                            // file between create/truncate and write.
                        } else if !rearm || handled.is_none() {
                            let _ = writeln!(
                                io::stderr(),
                                "Steer file must contain nonblank UTF-8 text within 64 KiB"
                            );
                            return;
                        }
                    }
                    _ => {
                        let _ = writeln!(
                            io::stderr(),
                            "Steer file must be a regular file within 64 KiB"
                        );
                        return;
                    }
                }
            }
            if let Some(text) = &message {
                let outcome = steer.steer(text);
                let settled = !matches!(outcome, Ok(false));
                match outcome {
                    Ok(true) => {
                        let target = match steer.provider() {
                            Some("agy") => "Antigravity",
                            Some("codex-app-server") => "Codex app-server",
                            Some("pi") => "Pi",
                            _ => "Claude Code",
                        };
                        let _ = writeln!(io::stderr(), "Steer sent to {target}");
                    }
                    Ok(false) => {}
                    Err(e) => {
                        let _ = writeln!(io::stderr(), "Steer failed: {e}");
                    }
                }
                if settled {
                    if !rearm {
                        return;
                    }
                    handled = message.take();
                }
            }
            finished.wait_timeout(Duration::from_millis(25));
        }
    });
}

/// Go's `quoteArg` for POSIX shells.
fn quote_arg(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

/// The first executable `agent` on `PATH`.
fn installed_agent() -> Option<fs::Metadata> {
    use std::os::unix::fs::PermissionsExt;
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .map(|dir| dir.join("agent"))
        .filter_map(|p| fs::metadata(p).ok())
        .find(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

/// The command that continues session `id`, naming this executable unless
/// it is the `agent` found on `PATH`.
fn continuation_command(root: &Path, custom_root: bool, id: &str) -> String {
    let mut name = "agent".to_owned();
    if let Ok(exe) = std::env::current_exe()
        && let Ok(actual) = fs::metadata(&exe)
    {
        let same =
            installed_agent().is_some_and(|m| m.dev() == actual.dev() && m.ino() == actual.ino());
        if !same {
            name = quote_arg(&exe.to_string_lossy());
        }
    }
    let root_flag = if custom_root {
        format!(" --state-dir {}", quote_arg(&root.to_string_lossy()))
    } else {
        String::new()
    };
    format!("To continue this session, run: {name}{root_flag} --resume {id} \"Your next prompt\"")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quotes_arguments_like_go() {
        assert_eq!(quote_arg("/a b/it's"), r#"'/a b/it'"'"'s'"#);
    }
}
