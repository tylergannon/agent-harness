//! Direct Codex execution over `codex exec --json`, ported from Go's
//! `internal/codexexec`.
//!
//! One blocking supervisor owns each turn's process. The native CLI runs
//! in its own process group with an allowlisted environment, reads the
//! prompt from stdin, and streams JSONL on stdout. Events are framed with a
//! bounded line size and delivered to the observer as they arrive, before
//! the process exits. Cancellation sends the native interrupt (SIGINT) to
//! the process group, whose handler stops tool work in other groups, then
//! SIGKILL after a grace period. It is handled by its own thread, so it
//! stays responsive while an observer stalls. Nonblocking pipes bound I/O
//! after the direct process exits, even when descendants keep a pipe open.

use std::ffi::OsString;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::time::{Duration, Instant, SystemTime};

use crate::process::{
    FrameError, ProcessIo, WAIT_DELAY, capped, map_lease, output_pipes, read_frame,
    set_nonblocking, with_io_status,
};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use crate::selection::{Access, check_harness_args};
use crate::turn::{
    CancelToken, Event, OutputSchema, TurnError, TurnResult, Usage, validate_prepared_result,
};

/// Go's local session ID for this adapter, used as the request identity
/// before the native thread exists.
pub const LOCAL_ID: &str = "codex-exec";

pub use crate::process::{DEFAULT_ENV, LEASE_FD, MAX_DIAGNOSTIC_BYTES, MAX_EVENT_BYTES};

pub(crate) fn cancelled_before_dispatch() -> TurnError {
    TurnError::Failed("context canceled before Codex exec dispatch".to_owned())
}

/// How the adapter launches the native CLI.
#[derive(Debug, Clone)]
pub struct CodexConfig {
    /// The executable, resolved on the passed `PATH` when not a path.
    pub program: OsString,
    /// `CODEX_HOME` for new sessions; by default the environment's
    /// `CODEX_HOME`, then `HOME/.codex`.
    pub home: Option<PathBuf>,
    /// Further environment variable names to pass through.
    pub pass_env: Vec<String>,
    /// How long an interrupted process may take before it is killed.
    pub interrupt_grace: Duration,
}

impl Default for CodexConfig {
    fn default() -> Self {
        Self {
            program: OsString::from("codex"),
            home: None,
            pass_env: Vec::new(),
            interrupt_grace: Duration::from_secs(5),
        }
    }
}

/// The retained native identity, saved as Go's `native.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NativeSession {
    /// The native thread UUID, empty until the first turn starts one.
    #[serde(rename = "NativeID")]
    pub native_id: String,
    /// The native model.
    #[serde(rename = "Model")]
    pub model: String,
    /// The reasoning effort, empty for the default.
    #[serde(rename = "Effort")]
    pub effort: String,
    /// The workspace.
    #[serde(rename = "Workdir")]
    pub workdir: PathBuf,
    /// The absolute `CODEX_HOME` that holds the rollout.
    #[serde(rename = "Home")]
    pub home: PathBuf,
}

impl NativeSession {
    /// Validates a loaded checkpoint as Go's `LoadSession` does.
    pub fn validate(&self) -> Result<(), String> {
        if !is_native_id(&self.native_id)
            || self.workdir.as_os_str().is_empty()
            || self.model.is_empty()
            || !self.home.is_absolute()
        {
            return Err("invalid Codex exec checkpoint".to_owned());
        }
        Ok(())
    }
}

pub use crate::process::is_native_id;

/// The assignment for one native turn.
#[derive(Debug, Clone, Copy)]
pub struct TurnInput<'a> {
    /// The prompt, sent on standard input.
    pub prompt: &'a str,
    /// A JSON Schema the final answer must satisfy. An empty schema is absent.
    pub schema: Option<&'a str>,
}

/// The direct Codex adapter. Native arguments apply only to the invocation
/// that opens the native thread. Access applies to any invocation it is
/// given for; a resume without it leaves permissions to Codex.
#[derive(Debug, Clone)]
pub struct CodexExec {
    access: Option<Access>,
    args: Vec<String>,
    config: CodexConfig,
}

impl CodexExec {
    /// Builds the adapter, rejecting native arguments that would redirect
    /// session routing or override a setting the session owns.
    pub fn new(
        access: Option<Access>,
        args: Vec<String>,
        config: CodexConfig,
    ) -> Result<Self, String> {
        check_harness_args("codex-exec", &args, false)?;
        Ok(Self {
            access,
            args,
            config,
        })
    }

    /// Reserves a session. The native thread is allocated by the first turn.
    pub fn create_session(
        &self,
        model: &str,
        effort: &str,
        workdir: &Path,
    ) -> Result<NativeSession, String> {
        let home = match &self.config.home {
            Some(home) => home.clone(),
            None => match std::env::var_os("CODEX_HOME").filter(|h| !h.is_empty()) {
                Some(home) => PathBuf::from(home),
                None => crate::config::home_dir(std::env::var_os("HOME"))
                    .map_err(|e| e.to_string())?
                    .join(".codex"),
            },
        };
        let home = if home.is_absolute() {
            home
        } else {
            workdir.join(home)
        };
        Ok(NativeSession {
            native_id: String::new(),
            model: model.to_owned(),
            effort: effort.to_owned(),
            workdir: workdir.to_owned(),
            home,
        })
    }

    /// The literal native argument vector for a turn.
    pub fn command_args(&self, s: &NativeSession, schema_path: Option<&Path>) -> Vec<OsString> {
        let opening = s.native_id.is_empty();
        let mut args: Vec<OsString> = Vec::new();
        let mut push = |a: &str| args.push(OsString::from(a));
        for a in ["exec", "--skip-git-repo-check", "-C"] {
            push(a);
        }
        args.push(s.workdir.clone().into_os_string());
        let mut rest = Vec::new();
        let sandbox = self.access.map(|access| match access {
            Access::Full => "danger-full-access",
            Access::Workspace => "workspace-write",
            Access::ReadOnly => "read-only",
        });
        if let Some(sandbox) = sandbox {
            rest.extend(["--sandbox".to_owned(), sandbox.to_owned()]);
        }
        rest.extend(["--json".to_owned(), "--model".to_owned(), s.model.clone()]);
        if sandbox.is_some() {
            rest.extend(["-c".to_owned(), "approval_policy=never".to_owned()]);
        }
        if !s.effort.is_empty() {
            rest.push("-c".to_owned());
            rest.push(format!(
                "model_reasoning_effort={}",
                crate::go_quote(&s.effort)
            ));
        }
        args.extend(rest.into_iter().map(OsString::from));
        if let Some(path) = schema_path {
            args.push(OsString::from("--output-schema"));
            args.push(path.as_os_str().to_owned());
        }
        if opening {
            args.extend(self.args.iter().map(OsString::from));
        }
        if opening {
            args.extend(["--", "-"].map(OsString::from));
        } else {
            args.extend(["resume", "--", &s.native_id, "-"].map(OsString::from));
        }
        args
    }

    /// The environment passed to the native process.
    pub fn child_env(&self, s: &NativeSession) -> Vec<(OsString, OsString)> {
        let mut env: Vec<(OsString, OsString)> = Vec::new();
        let names = DEFAULT_ENV
            .iter()
            .map(|n| (*n).to_owned())
            .chain(self.config.pass_env.iter().cloned());
        for name in names {
            if let Some(value) = std::env::var_os(&name) {
                env.push((OsString::from(name), value));
            }
        }
        for (name, value) in std::env::vars_os() {
            if name.to_string_lossy().starts_with("LC_") {
                env.push((name, value));
            }
        }
        env.push(("CODEX_HOME".into(), s.home.clone().into_os_string()));
        // Nested `agent` calls from tools detect their caller from this.
        env.push(("AGENT_CALLER".into(), "codex".into()));
        env
    }

    fn command(&self, s: &NativeSession, args: &[OsString]) -> Command {
        let mut cmd = Command::new(&self.config.program);
        cmd.args(args).env_clear().envs(self.child_env(s));
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
        cmd
    }

    /// Runs one blocking turn. `on_identity` durably records the native
    /// thread identity as soon as it is announced, before further events.
    /// `observe` receives each event as it arrives. Both callbacks run
    /// synchronously and must return in bounded time. The supervisor can
    /// interrupt native work while a callback is blocked, but the turn cannot
    /// return until that callback does. Use [`crate::turn::channel_observer`]
    /// to forward events to a separate consumer. `lease`, when given,
    /// is inherited by the native process only, so the session stays
    /// excluded while that process survives its owner.
    pub fn run_turn(
        &self,
        s: &mut NativeSession,
        input: TurnInput<'_>,
        on_identity: &mut dyn FnMut(&NativeSession) -> io::Result<()>,
        observe: &mut dyn FnMut(&Event) -> Result<(), String>,
        cancel: &CancelToken,
        lease: Option<&File>,
    ) -> Result<TurnResult, TurnError> {
        let schema = OutputSchema::optional(input.schema)?;
        self.run_prepared_turn(
            s,
            (input.prompt, schema.as_ref()),
            on_identity,
            observe,
            cancel,
            lease,
        )
    }

    pub(crate) fn run_prepared_turn(
        &self,
        s: &mut NativeSession,
        (prompt, schema): (&str, Option<&OutputSchema>),
        on_identity: &mut dyn FnMut(&NativeSession) -> io::Result<()>,
        observe: &mut dyn FnMut(&Event) -> Result<(), String>,
        cancel: &CancelToken,
        lease: Option<&File>,
    ) -> Result<TurnResult, TurnError> {
        if cancel.is_cancelled() {
            return Err(cancelled_before_dispatch());
        }
        let before = if s.native_id.is_empty() {
            None
        } else {
            match rollout(&s.home, &s.native_id, false) {
                Some(found) => Some(found),
                None => {
                    return Err(TurnError::Failed(
                        "retained Codex exec rollout is missing; no prompt was submitted"
                            .to_owned(),
                    ));
                }
            }
        };
        let schema_file = match schema {
            Some(schema) => Some(
                private_schema_file(schema.source())
                    .map_err(|e| TurnError::Failed(format!("write Codex output schema: {e}")))?,
            ),
            None => None,
        };
        let args = self.command_args(s, schema_file.as_ref().map(|f| f.path()));
        let mut cmd = self.command(s, &args);
        cmd.current_dir(&s.workdir);
        let start_error = |e| TurnError::Failed(format!("start Codex exec: {e}"));
        let (child_stdin, stdin) = io::pipe().map_err(start_error)?;
        set_nonblocking(&stdin).map_err(start_error)?;
        cmd.stdin(child_stdin);
        let (stdout, stderr) = output_pipes(&mut cmd).map_err(start_error)?;
        if let Some(lease) = lease {
            map_lease(&mut cmd, lease).map_err(start_error)?;
        }
        let child = cancel
            .unless_cancelled(|| cmd.spawn())
            .ok_or_else(cancelled_before_dispatch)?
            .map_err(start_error)?;
        drop(cmd);
        let mut stream = Stream::new(s, on_identity, observe);
        let pipes = ProcessIo::new(cancel.clone(), None);
        let grace = self.config.interrupt_grace;
        let (status, diagnostic) = std::thread::scope(|scope| {
            let input = scope.spawn(|| pipes.write_prompt(stdin, prompt.as_bytes()));
            let diagnostic = scope.spawn(|| capped(pipes.output(stderr)));
            let supervisor = scope.spawn(|| pipes.supervise(child, grace));
            stream.read(pipes.output(stdout), &pipes.abort);
            let status = supervisor
                .join()
                .unwrap_or_else(|_| Err(io::Error::other("supervisor panicked")));
            let input = input
                .join()
                .unwrap_or_else(|_| Err(io::Error::other("stdin writer panicked")));
            let (diagnostic, stderr) = diagnostic
                .join()
                .unwrap_or_else(|_| (Vec::new(), Err(io::Error::other("stderr reader panicked"))));
            let status = with_io_status(status, input.and(stderr));
            (status, diagnostic)
        });
        drop(schema_file);
        stream.finish(s, schema, status, &diagnostic, cancel, before)
    }

    /// Archives the native thread unless it is already archived. A thread
    /// that never started needs no release.
    pub fn archive(&self, s: &NativeSession, timeout: Duration) -> Result<(), String> {
        if s.native_id.is_empty() || rollout(&s.home, &s.native_id, true).is_some() {
            return Ok(());
        }
        let args = [OsString::from("archive"), OsString::from(&s.native_id)];
        let mut cmd = self.command(s, &args);
        if s.workdir.is_dir() {
            // The exact ID can still be archived after the worktree is gone.
            cmd.current_dir(&s.workdir);
        }
        cmd.stdin(Stdio::null());
        let fail = |detail: String| format!("archive Codex session {}: {detail}", s.native_id);
        let (out, err) = output_pipes(&mut cmd).map_err(|e| fail(e.to_string()))?;
        let child = cmd.spawn().map_err(|e| fail(e.to_string()))?;
        drop(cmd);
        let pipes = ProcessIo::new(CancelToken::new(), Instant::now().checked_add(timeout));
        let (status, (mut out, out_status), (err, err_status)) = std::thread::scope(|scope| {
            let supervisor = scope.spawn(|| pipes.supervise(child, WAIT_DELAY));
            let stderr = scope.spawn(|| capped(pipes.output(err)));
            let stdout = capped(pipes.output(out));
            (
                supervisor
                    .join()
                    .unwrap_or_else(|_| Err(io::Error::other("supervisor panicked"))),
                stdout,
                stderr.join().unwrap_or_else(|_| {
                    (Vec::new(), Err(io::Error::other("stderr reader panicked")))
                }),
            )
        });
        let problem = match with_io_status(status, out_status.and(err_status)) {
            Ok(status) if status.success() => return Ok(()),
            Ok(status) => go_exit(status),
            Err(e) => e.to_string(),
        };
        out.extend_from_slice(&err);
        if out.is_empty() {
            return Err(fail(problem));
        }
        Err(fail(format!(
            "{problem}: {}",
            String::from_utf8_lossy(&out)
        )))
    }
}

fn private_schema_file(schema: &str) -> io::Result<tempfile::NamedTempFile> {
    let mut f = tempfile::Builder::new()
        .prefix("agent-codex-schema-")
        .suffix(".json")
        .tempfile()?;
    f.write_all(schema.as_bytes())?;
    f.flush()?;
    Ok(f)
}

/// Formats an exit status as Go's `*exec.ExitError` does.
fn go_exit(status: ExitStatus) -> String {
    if let Some(code) = status.code() {
        return format!("exit status {code}");
    }
    #[cfg(unix)]
    if let Some(sig) = std::os::unix::process::ExitStatusExt::signal(&status) {
        let name = match sig {
            1 => "hangup".to_owned(),
            2 => "interrupt".to_owned(),
            9 => "killed".to_owned(),
            13 => "broken pipe".to_owned(),
            15 => "terminated".to_owned(),
            n => format!("signal {n}"),
        };
        return format!("signal: {name}");
    }
    status.to_string()
}

/// Finds the exact-ID rollout under `sessions` or `archived_sessions`,
/// returning its size and modification time.
pub fn rollout(home: &Path, native_id: &str, archived: bool) -> Option<(u64, SystemTime)> {
    let dir = home.join(if archived {
        "archived_sessions"
    } else {
        "sessions"
    });
    let suffix = format!("-{native_id}.jsonl");
    let mut stack = vec![dir];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            if kind.is_dir() {
                stack.push(entry.path());
                continue;
            }
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if kind.is_file() && name.starts_with("rollout-") && name.ends_with(&suffix) {
                let meta = entry.metadata().ok()?;
                return Some((meta.len(), meta.modified().ok()?));
            }
        }
    }
    None
}

/// The protocol state of one turn's JSONL stream.
struct Stream<'a> {
    native_id: String,
    on_identity: &'a mut dyn FnMut(&NativeSession) -> io::Result<()>,
    observe: &'a mut dyn FnMut(&Event) -> Result<(), String>,
    session: NativeSession,
    thread_started: bool,
    turn_started: bool,
    completed: bool,
    answer: Option<String>,
    failure: String,
    usage: Usage,
    err: Option<String>,
}

#[derive(Deserialize)]
struct ProtocolEvent {
    #[serde(rename = "type", default)]
    kind: String,
    #[serde(default)]
    thread_id: String,
    #[serde(default)]
    message: String,
    #[serde(default)]
    error: Option<ProtocolError>,
    #[serde(default)]
    item: Option<ProtocolItem>,
    #[serde(default)]
    usage: Option<ProtocolUsage>,
}

#[derive(Deserialize, Default)]
struct ProtocolError {
    #[serde(default)]
    message: String,
}

#[derive(Deserialize, Default)]
struct ProtocolItem {
    #[serde(rename = "type", default)]
    kind: String,
    #[serde(default)]
    text: Option<String>,
}

#[derive(Deserialize, Default)]
struct ProtocolUsage {
    #[serde(default)]
    input_tokens: f64,
    #[serde(default)]
    cached_input_tokens: f64,
    #[serde(default)]
    output_tokens: f64,
    #[serde(default)]
    reasoning_output_tokens: f64,
    #[serde(default)]
    cache_write_input_tokens: f64,
}

impl<'a> Stream<'a> {
    fn new(
        s: &NativeSession,
        on_identity: &'a mut dyn FnMut(&NativeSession) -> io::Result<()>,
        observe: &'a mut dyn FnMut(&Event) -> Result<(), String>,
    ) -> Self {
        Self {
            native_id: s.native_id.clone(),
            on_identity,
            observe,
            session: s.clone(),
            thread_started: false,
            turn_started: false,
            completed: false,
            answer: None,
            failure: String::new(),
            usage: Usage::default(),
            err: None,
        }
    }

    fn read(&mut self, stdout: impl Read, abort: &CancelToken) {
        let mut reader = BufReader::with_capacity(64 << 10, stdout);
        if let Err(reason) = self.read_frames(&mut reader) {
            self.fail(reason);
            // Interrupt before draining or joining. This token is local to
            // the process; the caller's cancellation and error stay distinct.
            abort.cancel();
            let _ = io::copy(&mut reader, &mut io::sink());
        } else if !self.completed || self.answer.is_none() {
            // EOF without an answer can no longer lead to a confirmed turn.
            // Keep the native exit diagnostic when it provides the reason.
            abort.cancel();
        }
    }

    /// Frames stdout into lines of at most [`MAX_EVENT_BYTES`].
    fn read_frames(&mut self, reader: &mut impl BufRead) -> Result<(), String> {
        let mut line = Vec::new();
        while read_frame(reader, &mut line).map_err(|e| match e {
            FrameError::Partial => "Codex exec stdout ended with a partial JSONL event".to_owned(),
            FrameError::Oversized => "oversized Codex exec JSONL event".to_owned(),
            FrameError::Io(e) => format!("read Codex exec stdout: {e}"),
        })? {
            self.event(&line)?;
        }
        Ok(())
    }

    fn fail(&mut self, e: String) {
        self.err.get_or_insert(e);
    }

    fn event(&mut self, line: &[u8]) -> Result<(), String> {
        let text = std::str::from_utf8(line)
            .map_err(|_| "Codex exec stdout contained a non-protocol line".to_owned())?;
        let event: ProtocolEvent = serde_json::from_str(text)
            .map_err(|_| "Codex exec stdout contained a non-protocol line".to_owned())?;
        if event.kind.is_empty() {
            return Err("Codex exec stdout contained a non-protocol line".to_owned());
        }
        match event.kind.as_str() {
            "thread.started" => {
                if self.thread_started
                    || !is_native_id(&event.thread_id)
                    || (!self.native_id.is_empty() && self.native_id != event.thread_id)
                {
                    return Err("Codex exec returned an unexpected thread identity".to_owned());
                }
                self.native_id.clone_from(&event.thread_id);
                self.session.native_id = event.thread_id;
                (self.on_identity)(&self.session)
                    .map_err(|e| format!("save Codex exec checkpoint: {e}"))?;
                self.thread_started = true;
            }
            "turn.started" => {
                if !self.thread_started || self.turn_started {
                    return Err("Codex exec returned an unexpected turn start".to_owned());
                }
                self.turn_started = true;
            }
            "item.completed" => {
                if let Some(ProtocolItem {
                    kind,
                    text: Some(text),
                }) = event.item
                    && kind == "agent_message"
                {
                    self.answer = Some(text);
                }
            }
            "turn.completed" => {
                if !self.turn_started || self.completed {
                    return Err("Codex exec returned an unexpected turn completion".to_owned());
                }
                self.completed = true;
                let u = event.usage.unwrap_or_default();
                let t = &mut self.usage.tokens;
                t.input = (u.input_tokens - u.cached_input_tokens).max(0.0);
                t.cache.read = u.cached_input_tokens;
                t.cache.write = u.cache_write_input_tokens;
                t.reasoning = u.reasoning_output_tokens;
                t.output = (u.output_tokens - u.reasoning_output_tokens).max(0.0);
            }
            "turn.failed" => {
                self.failure = event.error.unwrap_or_default().message;
            }
            "error" => self.failure = event.message,
            _ => {}
        }
        let data = RawValue::from_string(text.to_owned()).map_err(|e| e.to_string())?;
        (self.observe)(&Event {
            native_ref: None,
            kind: event.kind,
            data,
        })
    }

    fn finish(
        mut self,
        s: &mut NativeSession,
        schema: Option<&OutputSchema>,
        status: io::Result<ExitStatus>,
        diagnostic: &[u8],
        cancel: &CancelToken,
        before: Option<(u64, SystemTime)>,
    ) -> Result<TurnResult, TurnError> {
        s.native_id.clone_from(&self.native_id);
        let diagnostic = String::from_utf8_lossy(diagnostic);
        if !diagnostic.is_empty() {
            let mut data = String::new();
            crate::gotext::push_json_string(&mut data, &diagnostic);
            if let Ok(data) = RawValue::from_string(data) {
                let event = Event {
                    native_ref: None,
                    kind: "codex.exec.diagnostic".to_owned(),
                    data,
                };
                if let Err(e) = (self.observe)(&event) {
                    self.fail(e);
                }
            }
        }
        let mut wait_err = match &status {
            Ok(status) if status.success() => None,
            Ok(status) => Some(go_exit(*status)),
            Err(e) => Some(e.to_string()),
        };
        if let Some(w) = &mut wait_err {
            if !self.completed && !self.failure.is_empty() {
                *w = format!("{w}: {}", self.failure);
            }
            if !diagnostic.is_empty() {
                *w = format!("{w}: {}", diagnostic.trim());
            }
        }
        if self.err.is_some()
            || !self.thread_started
            || !self.turn_started
            || !self.completed
            || self.answer.is_none()
            || wait_err.is_some()
        {
            let causes: Vec<String> = [
                self.err.take(),
                cancel.is_cancelled().then(|| "context canceled".to_owned()),
                wait_err,
            ]
            .into_iter()
            .flatten()
            .collect();
            let cause = if causes.is_empty() {
                "Codex exec did not return a complete JSONL answer and retained session".to_owned()
            } else {
                causes.join("\n")
            };
            return Err(TurnError::DeliveryUncertain {
                request_id: if s.native_id.is_empty() {
                    LOCAL_ID.to_owned()
                } else {
                    s.native_id.clone()
                },
                accepted: self.turn_started,
                reason: format!("Codex exec protocol: {cause}"),
            });
        }
        let after = rollout(&s.home, &s.native_id, false);
        let unchanged = matches!((before, after), (Some(b), Some(a)) if a == b);
        if after.is_none_or(|(len, _)| len == 0) || unchanged {
            return Err(TurnError::DeliveryUncertain {
                request_id: s.native_id.clone(),
                accepted: true,
                reason: "Codex exec reported a completed turn without a local retained rollout; check native arguments and configuration".to_owned(),
            });
        }
        let answer = self.answer.unwrap_or_default();
        let output = if schema.is_some() {
            answer
        } else {
            let mut quoted = String::new();
            crate::gotext::push_json_string(&mut quoted, &answer);
            quoted
        };
        let result = TurnResult {
            output,
            usage: Some([(s.model.clone(), self.usage)].into_iter().collect()),
        };
        validate_prepared_result(schema, &result)?;
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session() -> NativeSession {
        NativeSession {
            native_id: String::new(),
            model: "m".into(),
            effort: "low".into(),
            workdir: "/w".into(),
            home: "/h".into(),
        }
    }

    fn strings(args: Vec<OsString>) -> Vec<String> {
        args.into_iter()
            .map(|a| a.to_string_lossy().into_owned())
            .collect()
    }

    #[test]
    fn builds_go_argument_vectors() {
        let a = CodexExec::new(
            Some(Access::Full),
            vec!["--x=1".into()],
            CodexConfig::default(),
        )
        .expect("new");
        let mut s = session();
        assert_eq!(
            strings(a.command_args(&s, Some(Path::new("/s.json")))),
            [
                "exec",
                "--skip-git-repo-check",
                "-C",
                "/w",
                "--sandbox",
                "danger-full-access",
                "--json",
                "--model",
                "m",
                "-c",
                "approval_policy=never",
                "-c",
                "model_reasoning_effort=\"low\"",
                "--output-schema",
                "/s.json",
                "--x=1",
                "--",
                "-"
            ]
        );
        for (access, sandbox) in [
            (Access::ReadOnly, "read-only"),
            (Access::Workspace, "workspace-write"),
        ] {
            let args = strings(
                CodexExec::new(Some(access), vec![], CodexConfig::default())
                    .expect("new")
                    .command_args(&s, None),
            );
            assert_eq!(args[4..6], ["--sandbox", sandbox]);
            // The configured inventory is left alone.
            assert!(
                !args
                    .iter()
                    .any(|a| a == "--disable" || a == "--ignore-user-config")
            );
        }
        // A resume with access sends its sandbox but not the opening
        // arguments; a resume without access leaves permissions to Codex.
        s.native_id = "01a25d32-e778-7f43-a411-59f248a668be".into();
        assert_eq!(
            strings(a.command_args(&s, None)),
            [
                "exec",
                "--skip-git-repo-check",
                "-C",
                "/w",
                "--sandbox",
                "danger-full-access",
                "--json",
                "--model",
                "m",
                "-c",
                "approval_policy=never",
                "-c",
                "model_reasoning_effort=\"low\"",
                "resume",
                "--",
                "01a25d32-e778-7f43-a411-59f248a668be",
                "-"
            ]
        );
        let plain = CodexExec::new(None, vec![], CodexConfig::default()).expect("new");
        assert_eq!(
            strings(plain.command_args(&s, None)),
            [
                "exec",
                "--skip-git-repo-check",
                "-C",
                "/w",
                "--json",
                "--model",
                "m",
                "-c",
                "model_reasoning_effort=\"low\"",
                "resume",
                "--",
                "01a25d32-e778-7f43-a411-59f248a668be",
                "-"
            ]
        );
        for reserved in ["--", "resume", "fork", "review"] {
            let err = CodexExec::new(
                Some(Access::Full),
                vec![reserved.into()],
                CodexConfig::default(),
            )
            .expect_err(reserved);
            assert!(err.contains("conflicts with Agent Harness session routing"));
        }
    }

    #[test]
    fn validates_native_identity() {
        assert!(is_native_id("01a25d32-e778-7f43-a411-59f248a668be"));
        assert!(!is_native_id("01a25d32-e778-7f43-a411-59f248a668b"));
        assert!(!is_native_id("../etc"));
        let mut s = session();
        assert!(s.validate().is_err());
        s.native_id = "01a25d32-e778-7f43-a411-59f248a668be".into();
        assert!(s.validate().is_ok());
    }

    #[test]
    fn frames_bounded_lines() {
        let mut ids = |_: &NativeSession| Ok(());
        let mut seen = Vec::new();
        let mut obs = |e: &Event| {
            seen.push(e.kind.clone());
            Ok(())
        };
        let s = session();
        let mut stream = Stream::new(&s, &mut ids, &mut obs);
        let abort = CancelToken::new();
        stream.read(
            &b"{\"type\":\"thread.started\",\"thread_id\":\"01a25d32-e778-7f43-a411-59f248a668be\"}\n{\"type\":\"x\"}\npartial"[..],
            &abort,
        );
        assert!(abort.is_cancelled());
        assert_eq!(
            stream.err.as_deref(),
            Some("Codex exec stdout ended with a partial JSONL event")
        );
        drop(stream);
        assert_eq!(seen, ["thread.started", "x"]);
    }
}
