//! Retained sessions under a state root, with Go's record layout and
//! checkpoint order.
//!
//! ```text
//! ROOT/sessions/SESSION/session.json   selection, mode, pending run
//! ROOT/sessions/SESSION/native.json    native thread identity
//! ROOT/sessions/SESSION/owner.lock     exclusive owner (flock)
//! ROOT/runs/RUN/run.json               prompt, outcome, uncertainty
//! ROOT/runs/RUN/events.jsonl           streamed native events
//! ```
//!
//! One process owns a session at a time through `owner.lock`. A turn
//! records its pending run before native dispatch, saves the native
//! identity as soon as it is announced, and records the outcome before it
//! clears the pending run. A run without a confirmed outcome leaves the
//! session pending: it can be closed but never continued, so an uncertain
//! assignment is never replayed. The native process inherits the lock, so
//! the session stays excluded while that process outlives its owner.

use std::collections::BTreeMap;
use std::fmt;
use std::fs::{File, OpenOptions, TryLockError};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use crate::agy::{Agy, AgyConfig, Checkpoint as AgyCheckpoint, Turn as AgyTurn};
use crate::app_server::{
    AppServer, AppServerConfig, Checkpoint as AppServerCheckpoint, Client as AppServerClient,
    SteerSlot, ThreadError as AppServerThreadError, Turn as AppServerTurn,
};
use crate::claude::{Checkpoint as ClaudeCheckpoint, Claude, ClaudeConfig, Turn as ClaudeTurn};
use crate::codex_exec::{CodexConfig, CodexExec, NativeSession, cancelled_before_dispatch};
use crate::durable;
use crate::pi::{self, Pi};
use crate::policy::{Access, RouteInput, ToolFilter, TurnPolicy, qualify_route};
use crate::router::Router;
use crate::selection::Selection;
use crate::turn::{CancelToken, Event, OutputSchema, TurnError, TurnResult, Usage};

fn is_pi_record(record: &SessionRecord) -> bool {
    record.provider == "pi" && matches!(record.transport.as_str(), "" | "pi")
}

fn is_false(b: &bool) -> bool {
    !*b
}

/// A session's retained metadata, `session.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionRecord {
    /// The harness session ID.
    #[serde(rename = "ID")]
    pub id: String,
    /// The selected provider.
    #[serde(rename = "Provider")]
    pub provider: String,
    /// The selected model.
    #[serde(rename = "Model")]
    pub model: String,
    /// The selected reasoning effort.
    #[serde(rename = "Effort")]
    pub effort: String,
    /// The working directory retained across turns.
    #[serde(rename = "Workdir")]
    pub workdir: String,
    /// The selected native transport, empty in older records.
    #[serde(
        rename = "Transport",
        default,
        skip_serializing_if = "String::is_empty"
    )]
    pub transport: String,
    /// The last confirmed turn policy (`access` and `tools`). Absent before
    /// the first confirmed turn or in older pre-policy records.
    #[serde(
        rename = "TurnPolicy",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub policy: Option<TurnPolicy>,
    /// The requested turn policy for a turn whose outcome is pending.
    #[serde(
        rename = "PendingPolicy",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub pending_policy: Option<TurnPolicy>,
    /// A Pi router, retained as written.
    #[serde(rename = "Router", default, skip_serializing_if = "Option::is_none")]
    pub router: Option<Box<RawValue>>,
    /// Provider-specific arguments passed to the native process.
    #[serde(rename = "HarnessArgs", default, skip_serializing_if = "Vec::is_empty")]
    pub harness_args: Vec<String>,
    /// The run without a confirmed outcome, if any.
    #[serde(rename = "PendingRun", default)]
    pub pending_run: String,
    /// Whether close was started and still needs to be settled.
    #[serde(rename = "Closing", default)]
    pub closing: bool,
    /// Whether the session has been closed locally.
    #[serde(rename = "Closed", default)]
    pub closed: bool,
    /// Whether local closure left native release unconfirmed.
    #[serde(
        rename = "ReleaseUnconfirmed",
        default,
        skip_serializing_if = "is_false"
    )]
    pub release_unconfirmed: bool,
}

/// The recorded turn result.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResultRecord {
    /// The answer as JSON when it could be recorded.
    #[serde(rename = "Output")]
    pub output: Option<Box<RawValue>>,
    /// Usage reported by each model.
    #[serde(rename = "Usage")]
    pub usage: Option<BTreeMap<String, Usage>>,
}

/// One run's durable record, `run.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RunRecord {
    /// The harness session ID that owns this run.
    #[serde(rename = "Session")]
    pub session: String,
    /// The submitted prompt.
    #[serde(rename = "Prompt")]
    pub prompt: String,
    /// The requested turn policy (`access` and `tools`).
    #[serde(
        rename = "TurnPolicy",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub policy: Option<TurnPolicy>,
    /// The requested output schema, if supplied.
    #[serde(rename = "Schema", default, skip_serializing_if = "Option::is_none")]
    pub schema: Option<Box<RawValue>>,
    /// When the run began, as an RFC 3339 timestamp.
    #[serde(rename = "Started")]
    pub started: String,
    /// When the run was settled locally, if recorded.
    #[serde(rename = "Finished", default, skip_serializing_if = "Option::is_none")]
    pub finished: Option<String>,
    /// The recorded native result, if available.
    #[serde(rename = "Result", default, skip_serializing_if = "Option::is_none")]
    pub result: Option<ResultRecord>,
    /// The original output when it could not be stored as JSON.
    #[serde(
        rename = "InvalidOutput",
        default,
        skip_serializing_if = "String::is_empty"
    )]
    pub invalid_output: String,
    /// The recorded turn error, if any.
    #[serde(rename = "Error", default, skip_serializing_if = "String::is_empty")]
    pub error: String,
    /// Whether the native outcome could not be confirmed.
    #[serde(rename = "Uncertain", default, skip_serializing_if = "is_false")]
    pub uncertain: bool,
    /// The native detach error retained for Go record compatibility.
    #[serde(
        rename = "DetachError",
        default,
        skip_serializing_if = "String::is_empty"
    )]
    pub detach_error: String,
}

/// What kind of session operation failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionErrorKind {
    /// Another process owns the session.
    Busy,
    /// The session is closed or closing.
    Closed,
    /// A prior run has no confirmed outcome.
    Pending,
    /// The request conflicts with the retained selection.
    Conflict,
    /// The session or request is invalid.
    Invalid,
    /// The transport cannot execute in this build.
    Unsupported,
    /// A file or process operation failed.
    Io,
}

/// A session operation that failed before or around a turn. The message
/// matches Go's diagnostics.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionError {
    /// The failure category.
    pub kind: SessionErrorKind,
    message: String,
}

impl SessionError {
    pub(crate) fn new(kind: SessionErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    pub(crate) fn io(e: impl fmt::Display) -> Self {
        Self::new(SessionErrorKind::Io, e.to_string())
    }
}

impl fmt::Display for SessionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for SessionError {}

/// Overrides given when continuing a session. Each must agree with the
/// retained selection, except `access`, which selects the next turn's
/// filesystem access.
#[derive(Debug, Clone, Default)]
pub struct ResumeRequest {
    /// A provider that must match the saved one.
    pub provider: Option<String>,
    /// A model that must match the saved one.
    pub model: Option<String>,
    /// An effort that must match the saved one.
    pub effort: Option<String>,
    /// A workspace that must resolve to the saved one.
    pub workdir: Option<PathBuf>,
    /// Filesystem access for this turn and, once confirmed, later turns.
    pub access: Option<Access>,
}

/// Progress reported during a turn.
#[derive(Debug)]
pub enum Progress<'a> {
    /// The run record exists. Native dispatch still depends on the observer
    /// returning successfully and the turn remaining uncancelled.
    RunStarted(&'a Path),
    /// A native event, already appended to `events.jsonl`.
    Event(&'a Event),
}

/// The outcome of one turn.
#[derive(Debug)]
pub struct TurnReport {
    /// The answer or why there is none.
    pub result: Result<TurnResult, TurnError>,
    /// The run directory, once created.
    pub run_dir: Option<PathBuf>,
    /// The run left without a confirmed outcome. The session can then be
    /// closed but not continued.
    pub pending_run: Option<String>,
    /// Whether the session can be continued with another turn.
    pub resumable: bool,
    /// Why releasing this client's native subscription after the turn
    /// failed, as retained in `run.json`. Empty when it succeeded or the
    /// transport keeps no subscription.
    pub detach_error: String,
}

/// What closing a session established.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CloseReport {
    /// The prior process did not record a complete native lifecycle, so
    /// the release does not prove that native work stopped.
    pub release_unconfirmed: bool,
}

/// A state root holding retained sessions and runs.
#[derive(Debug, Clone)]
pub struct Store {
    root: PathBuf,
    codex: CodexConfig,
    claude: ClaudeConfig,
    agy: AgyConfig,
    /// One lazily connected app-server client shared by clones and open
    /// sessions.
    app_server: Arc<AppServerClient>,
}

/// Whether `id` is a session ID: `session_` and 32 lower-case hex digits.
pub use crate::selection::valid_session_id;

impl Store {
    /// A store rooted at `root`, which should be absolute.
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self {
            root: root.into(),
            codex: CodexConfig::default(),
            claude: ClaudeConfig::default(),
            agy: AgyConfig::default(),
            app_server: AppServerClient::new(AppServerConfig::default()),
        }
    }

    /// Uses `codex` to launch the native Codex CLI.
    #[must_use]
    pub fn with_codex(mut self, codex: CodexConfig) -> Self {
        self.codex = codex;
        self
    }

    /// Uses the given native Claude launcher configuration.
    #[must_use]
    pub fn with_claude(mut self, claude: ClaudeConfig) -> Self {
        self.claude = claude;
        self
    }

    /// Uses the given native Antigravity launcher configuration.
    #[must_use]
    pub fn with_agy(mut self, agy: AgyConfig) -> Self {
        self.agy = agy;
        self
    }

    /// Uses the given Codex app-server launcher configuration. The store
    /// and its clones then share a new lazily connected client.
    #[must_use]
    pub fn with_app_server(mut self, config: AppServerConfig) -> Self {
        self.app_server = AppServerClient::new(config);
        self
    }

    /// The state root.
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// A session's directory.
    pub fn session_dir(&self, id: &str) -> PathBuf {
        self.root.join("sessions").join(id)
    }

    fn adapter(
        &self,
        record: &SessionRecord,
        policy: &TurnPolicy,
        closing: bool,
    ) -> Result<Adapter, SessionError> {
        let transport = if record.transport.is_empty() {
            record.provider.as_str()
        } else {
            record.transport.as_str()
        };
        if transport == "pi" {
            let router = record
                .router
                .as_ref()
                .map(|raw| serde_json::from_str::<Router>(raw.get()))
                .transpose()
                .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e.to_string()))?
                .unwrap_or_else(Router::diffusion);
            return pi_adapter(record, policy, router).map(Adapter::Pi);
        }
        if transport == "claude" {
            if record.provider != "claude" {
                return Err(SessionError::new(
                    SessionErrorKind::Conflict,
                    "retained selection conflicts with the Claude transport",
                ));
            }
            let effective_args = if closing {
                Vec::new()
            } else {
                record.harness_args.clone()
            };
            let effective_policy = if closing {
                TurnPolicy::default()
            } else {
                policy.clone()
            };
            return Claude::new(self.claude.clone(), &effective_policy, effective_args)
                .map(Adapter::Claude)
                .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e));
        }
        if transport == "agy" {
            if record.provider != "agy" {
                return Err(SessionError::new(
                    SessionErrorKind::Conflict,
                    "retained selection conflicts with the Antigravity transport",
                ));
            }
            let effective_policy = if closing {
                TurnPolicy::default()
            } else {
                policy.clone()
            };
            let effective_args: &[String] = if closing { &[] } else { &record.harness_args };
            return Agy::new(self.agy.clone(), &effective_policy, effective_args)
                .map(Adapter::Agy)
                .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e));
        }
        if matches!(transport, "codex-app-server" | "codex") {
            if !matches!(record.provider.as_str(), "codex" | "codex-app-server")
                || (!closing && !record.harness_args.is_empty())
            {
                return Err(SessionError::new(
                    SessionErrorKind::Conflict,
                    "retained selection conflicts with the Codex app-server transport",
                ));
            }
            return Ok(Adapter::AppServer(AppServer::new(
                Arc::clone(&self.app_server),
                policy.access,
            )));
        }
        if transport != "codex-exec" {
            return Err(SessionError::new(
                SessionErrorKind::Unsupported,
                format!(
                    "{} sessions cannot run in this build; only direct Codex execution (--provider codex), the Codex app-server (--provider codex-app-server), Claude Code (--provider claude), Antigravity (--provider agy), and embedded Pi (--provider pi) are available",
                    crate::go_quote(transport)
                ),
            ));
        }
        if record.provider != "codex" {
            return Err(SessionError::new(
                SessionErrorKind::Conflict,
                "retained provider does not match the Codex exec transport",
            ));
        }
        let effective_args = if closing {
            Vec::new()
        } else {
            record.harness_args.clone()
        };
        let effective_access = if closing { Access::Full } else { policy.access };
        CodexExec::new(effective_access, effective_args, self.codex.clone())
            .map(Adapter::Codex)
            .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e))
    }

    fn lock(&self, dir: &Path) -> Result<File, SessionError> {
        let path = dir.join("owner.lock");
        let wrap = |detail: String| format!("open session lock {}: {detail}", path.display());
        let mut options = OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        let file = options.open(&path).map_err(|e| {
            SessionError::new(
                SessionErrorKind::Invalid,
                wrap(crate::gotext::path_error("open", &path, &e)),
            )
        })?;
        match file.try_lock() {
            Ok(()) => Ok(file),
            Err(TryLockError::WouldBlock) => Err(SessionError::new(
                SessionErrorKind::Busy,
                wrap("session has an active operation; wait for it to finish".to_owned()),
            )),
            Err(TryLockError::Error(e)) => Err(SessionError::io(wrap(e.to_string()))),
        }
    }

    /// Creates a session for a fresh selection in `workdir`, owned by the
    /// returned handle. Rechecks route qualification at the public store
    /// boundary before creating any session state.
    pub fn start(
        &self,
        selection: &Selection,
        workdir: &Path,
    ) -> Result<OpenSession, SessionError> {
        let qualified = selection
            .qualify_for(workdir)
            .map_err(qualify_session_error)?;
        let workdir = qualified
            .workdir
            .to_str()
            .ok_or_else(|| {
                SessionError::new(SessionErrorKind::Invalid, "workspace path is not UTF-8")
            })?
            .to_owned();
        let id = durable::new_id("session_").map_err(SessionError::io)?;
        let turn_policy = selection.policy.clone();
        let record = SessionRecord {
            id: id.clone(),
            provider: selection.provider.clone(),
            model: selection.model.clone(),
            effort: selection.effort.clone(),
            workdir,
            transport: selection.transport.clone(),
            policy: None,
            pending_policy: None,
            router: selection
                .router
                .as_ref()
                .map(serde_json::value::to_raw_value)
                .transpose()
                .map_err(SessionError::io)?,
            harness_args: selection.harness_args.clone(),
            pending_run: String::new(),
            closing: false,
            closed: false,
            release_unconfirmed: false,
        };
        let adapter = self.adapter(&record, &turn_policy, false)?;
        let dir = self.session_dir(&id);
        durable::create_private_dir_all(&self.root.join("sessions")).map_err(SessionError::io)?;
        durable::create_private_dir(&dir).map_err(SessionError::io)?;
        let lock = self.lock(&dir)?;
        durable::write(&dir.join("session.json"), &record).map_err(SessionError::io)?;
        Ok(OpenSession {
            store: self.clone(),
            dir,
            record,
            turn_policy,
            lock,
            native: None,
            steering: Steering::for_adapter(&adapter),
            adapter,
            deadline: None,
        })
    }

    fn open_existing(&self, id: &str) -> Result<(PathBuf, File, SessionRecord), SessionError> {
        if !valid_session_id(id) {
            return Err(SessionError::new(
                SessionErrorKind::Invalid,
                format!("invalid session ID {}", crate::go_quote(id)),
            ));
        }
        let dir = self.session_dir(id);
        for path in [
            &self.root.join("sessions"),
            &dir,
            &dir.join("owner.lock"),
            &dir.join("session.json"),
        ] {
            if std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_symlink()) {
                return Err(SessionError::new(
                    SessionErrorKind::Conflict,
                    "symlink in owned session state",
                ));
            }
        }
        let lock = self.lock(&dir)?;
        let record: SessionRecord = durable::read(&dir.join("session.json")).map_err(|e| {
            SessionError::io(crate::gotext::path_error(
                "open",
                &dir.join("session.json"),
                &e,
            ))
        })?;
        if record.id != id {
            return Err(SessionError::new(
                SessionErrorKind::Invalid,
                "session identity mismatch",
            ));
        }
        Ok((dir, lock, record))
    }

    /// Takes ownership of a retained session for its next turn.
    pub fn resume(&self, id: &str, req: &ResumeRequest) -> Result<OpenSession, SessionError> {
        let (dir, lock, mut record) = self.open_existing(id)?;
        if record.closed || record.closing {
            return Err(SessionError::new(
                SessionErrorKind::Closed,
                format!("session {id} is closed or closing"),
            ));
        }
        if !record.pending_run.is_empty() {
            // No native process uses this lock. Release it before returning
            // so an immediate close can proceed even during a concurrent spawn.
            let _ = lock.unlock();
            return Err(SessionError::new(
                SessionErrorKind::Pending,
                format!(
                    "session has no confirmed continuation after run {}; close this session and start a new one",
                    record.pending_run
                ),
            ));
        }
        let differs =
            |given: &Option<String>, saved: &str| given.as_deref().is_some_and(|g| g != saved);
        if differs(&req.provider, &record.provider)
            || differs(&req.model, &record.model)
            || differs(&req.effort, &record.effort)
        {
            return Err(SessionError::new(
                SessionErrorKind::Conflict,
                "selection conflicts with the saved provider, model or effort",
            ));
        }
        if let Some(workdir) = &req.workdir {
            let p = crate::selection::workspace(workdir)
                .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e.to_string()))?;
            if p != Path::new(&record.workdir) {
                return Err(SessionError::new(
                    SessionErrorKind::Conflict,
                    format!(
                        "--workdir conflicts with saved workspace {}",
                        record.workdir
                    ),
                ));
            }
        }
        let workspace = crate::selection::workspace(Path::new(&record.workdir))
            .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e.to_string()))?;
        let turn_policy = policy_for_turn(&record, req.access)?;
        let (adapter, native) = if is_pi_record(&record) {
            if workspace != Path::new(&record.workdir) {
                return Err(SessionError::new(
                    SessionErrorKind::Conflict,
                    "Pi workspace no longer resolves to the saved path",
                ));
            }
            let retained = pi::Retained::load(&dir, &record)?;
            let router = retained.checkpoint.router();
            qualify_route(&RouteInput {
                provider: &record.provider,
                transport: "pi",
                model: &record.model,
                effort: &record.effort,
                router: Some(&router),
                workdir: &workspace,
                policy: &turn_policy,
                harness_args: &record.harness_args,
                role: "",
                access_source: if req.access.is_some() { "--access" } else { "" },
                tools_source: "",
                effort_source: "",
                config_path: None,
            })
            .map_err(qualify_session_error)?;
            let adapter = pi_adapter(&record, &turn_policy, router)?;
            retained.checkpoint.validate_policy(&adapter)?;
            (Adapter::Pi(adapter), Native::Pi(Box::new(retained)))
        } else {
            let adapter = self.adapter(&record, &turn_policy, false)?;
            let (norm_provider, norm_transport) = match adapter {
                Adapter::Codex(_) => ("codex", "codex-exec"),
                Adapter::AppServer(_) => ("codex-app-server", "codex-app-server"),
                Adapter::Claude(_) => ("claude", "claude"),
                Adapter::Agy(_) => ("agy", "agy"),
                Adapter::Pi(_) => ("pi", "pi"),
            };
            qualify_route(&RouteInput {
                provider: norm_provider,
                transport: norm_transport,
                model: &record.model,
                effort: &record.effort,
                router: None,
                workdir: &workspace,
                policy: &turn_policy,
                harness_args: &record.harness_args,
                role: "",
                access_source: if req.access.is_some() { "--access" } else { "" },
                tools_source: "",
                effort_source: "",
                config_path: None,
            })
            .map_err(qualify_session_error)?;
            let native = adapter.load_native(&dir, &record, false)?.ok_or_else(|| {
                SessionError::new(
                    SessionErrorKind::Invalid,
                    format!("missing {} checkpoint", adapter.name()),
                )
            })?;
            (adapter, native)
        };
        let _ = &mut record;
        Ok(OpenSession {
            store: self.clone(),
            dir,
            record,
            turn_policy,
            lock,
            native: Some(native),
            steering: Steering::for_adapter(&adapter),
            adapter,
            deadline: None,
        })
    }

    /// Creates a branch from a confirmed retained conversation. A Claude
    /// fork is dispatched on the branch's first turn. A Codex app-server
    /// thread is forked natively at once with an independent identity.
    pub fn fork(&self, id: &str, req: &ResumeRequest) -> Result<OpenSession, SessionError> {
        let parent = self.resume(id, req)?;
        if let (Adapter::Pi(adapter), Some(Native::Pi(saved))) = (&parent.adapter, &parent.native) {
            let mut record = parent.record.clone();
            record.id = durable::new_id("session_").map_err(SessionError::io)?;
            record.pending_policy = None;
            let dir = self.session_dir(&record.id);
            durable::create_private_dir(&dir).map_err(SessionError::io)?;
            let publish = || -> Result<_, SessionError> {
                let lock = self.lock(&dir)?;
                let native = saved.fork(&dir, adapter)?;
                durable::write(&dir.join("session.json"), &record).map_err(SessionError::io)?;
                Ok((lock, native))
            };
            let (lock, native) = match publish() {
                Ok(child) => child,
                Err(error) => {
                    if let Err(cleanup) = std::fs::remove_dir_all(&dir) {
                        return Err(SessionError::io(format!(
                            "{error}; remove unpublished Pi child: {cleanup}"
                        )));
                    }
                    return Err(error);
                }
            };
            return Ok(OpenSession {
                store: self.clone(),
                dir,
                record,
                turn_policy: parent.turn_policy,
                lock,
                native: Some(Native::Pi(Box::new(native))),
                steering: Steering::for_adapter(&parent.adapter),
                adapter: parent.adapter,
                deadline: None,
            });
        }
        if let Adapter::Agy(_) = parent.adapter {
            let _ = parent.lock.unlock();
            return Err(SessionError::new(
                SessionErrorKind::Unsupported,
                "agy: fork is unavailable in print mode",
            ));
        }
        if let (Adapter::AppServer(adapter), Some(Native::AppServer(saved))) =
            (&parent.adapter, &parent.native)
        {
            let mut record = parent.record.clone();
            record.id = durable::new_id("session_").map_err(SessionError::io)?;
            record.pending_policy = None;
            let dir = self.session_dir(&record.id);
            durable::create_private_dir(&dir).map_err(SessionError::io)?;
            let lock = self.lock(&dir)?;
            let native_path = dir.join("native.json");
            let meta = dir.join("session.json");
            let mut disk = record.clone();
            disk.closing = true;
            durable::write(&meta, &disk).map_err(SessionError::io)?;
            let mut allocated = None;
            let native = match adapter.fork(saved, &mut |n| {
                allocated = Some(n.clone());
                durable::write(&native_path, n)
            }) {
                Ok(native) => native,
                Err(AppServerThreadError::Definite(e)) => {
                    let _ = std::fs::remove_dir_all(&dir);
                    return Err(SessionError::new(SessionErrorKind::Io, e));
                }
                Err(AppServerThreadError::Uncertain(mut e)) => {
                    if let Some(n) = allocated
                        && !native_path.is_file()
                        && let Err(save) = durable::write(&native_path, &n)
                    {
                        e.push_str(&format!("\nsave Codex app-server fork checkpoint: {save}"));
                    }
                    return Err(SessionError::new(
                        SessionErrorKind::Pending,
                        format!(
                            "Codex app-server fork for session {} is unresolved: {e}",
                            record.id
                        ),
                    ));
                }
            };
            disk.closing = false;
            durable::write(&meta, &disk).map_err(|e| {
                SessionError::new(
                    SessionErrorKind::Pending,
                    format!(
                        "Codex app-server fork for session {} is retained for close: {e}",
                        record.id
                    ),
                )
            })?;
            return Ok(OpenSession {
                store: self.clone(),
                dir,
                record,
                turn_policy: parent.turn_policy,
                lock,
                native: Some(Native::AppServer(native)),
                steering: Steering::for_adapter(&parent.adapter),
                adapter: parent.adapter,
                deadline: None,
            });
        }
        let (Adapter::Claude(adapter), Some(Native::Claude(saved))) =
            (&parent.adapter, &parent.native)
        else {
            return Err(SessionError::new(
                SessionErrorKind::Unsupported,
                "fork requires a Pi, Claude or Codex app-server session",
            ));
        };
        if saved.fresh || !saved.parent.is_empty() {
            return Err(SessionError::new(
                SessionErrorKind::Pending,
                "Claude parent has not completed a native turn",
            ));
        }
        let mut record = parent.record.clone();
        record.id = durable::new_id("session_").map_err(SessionError::io)?;
        record.pending_policy = None;
        let native = adapter
            .create(
                &record.model,
                &record.effort,
                &saved.workdir,
                saved.id.clone(),
            )
            .map_err(SessionError::io)?;
        let dir = self.session_dir(&record.id);
        durable::create_private_dir(&dir).map_err(SessionError::io)?;
        let lock = self.lock(&dir)?;
        durable::write(&dir.join("native.json"), &native).map_err(SessionError::io)?;
        durable::write(&dir.join("session.json"), &record).map_err(SessionError::io)?;
        Ok(OpenSession {
            store: self.clone(),
            dir,
            record,
            turn_policy: parent.turn_policy,
            lock,
            native: Some(Native::Claude(native)),
            steering: Steering::for_adapter(&parent.adapter),
            adapter: parent.adapter,
            deadline: None,
        })
    }

    /// Releases a session's native thread and marks it closed, retaining
    /// its records. Closing a closed session succeeds. A failed release
    /// leaves the session closing, so close can be retried but the session
    /// cannot be continued.
    pub fn close(&self, id: &str, timeout: Duration) -> Result<CloseReport, SessionError> {
        let (dir, lock, mut record) = self.open_existing(id)?;
        if record.closed {
            let _ = lock.unlock();
            return Ok(CloseReport {
                release_unconfirmed: record.release_unconfirmed,
            });
        }
        let close_policy = record
            .policy
            .clone()
            .or_else(|| record.pending_policy.clone())
            .unwrap_or(TurnPolicy {
                access: Access::ReadOnly,
                tools: ToolFilter::Inherit,
            });
        let pi = is_pi_record(&record);
        let pi_checkpoint = if pi {
            pi::Checkpoint::read(&dir, &record)?
        } else {
            None
        };
        let (adapter, native) = if pi {
            (None, None)
        } else {
            let adapter = self.adapter(&record, &close_policy, true)?;
            let native = adapter.load_native(&dir, &record, true)?;
            (Some(adapter), native)
        };
        let meta = dir.join("session.json");
        record.closing = true;
        durable::write(&meta, &record).map_err(SessionError::io)?;
        if let (Some(Adapter::Codex(adapter)), Some(Native::Codex(native))) = (&adapter, &native) {
            adapter
                .archive(native, timeout)
                .map_err(|e| SessionError::new(SessionErrorKind::Io, e))?;
        } else if let (Some(Adapter::AppServer(adapter)), Some(Native::AppServer(native))) =
            (&adapter, &native)
        {
            adapter
                .archive(native, timeout)
                .map_err(|e| SessionError::new(SessionErrorKind::Io, e))?;
        } else if native.is_none() && !pi {
            // A process can die between native allocation and its first
            // checkpoint. Close the record without claiming native release.
            record.release_unconfirmed = true;
        }
        if let Some(checkpoint) = pi_checkpoint {
            checkpoint.close(&dir)?;
        }
        if !record.pending_run.is_empty() {
            let run_id = record.pending_run.strip_prefix("run_");
            record.release_unconfirmed |= !run_id.is_some_and(|id| {
                id.len() == 32
                    && id.bytes().all(|byte| byte.is_ascii_hexdigit())
                    && durable::read::<RunRecord>(
                        &self
                            .root
                            .join("runs")
                            .join(&record.pending_run)
                            .join("run.json"),
                    )
                    .is_ok_and(|run| {
                        run.session == record.id && run.finished.is_some() && !run.uncertain
                    })
            });
        }
        record.closed = true;
        record.closing = false;
        durable::write(&meta, &record).map_err(SessionError::io)?;
        let _ = lock.unlock();
        Ok(CloseReport {
            release_unconfirmed: record.release_unconfirmed,
        })
    }
}

#[derive(Debug)]
enum Adapter {
    Codex(CodexExec),
    AppServer(AppServer),
    Claude(Claude),
    Agy(Agy),
    Pi(Pi),
}

#[derive(Debug)]
enum Native {
    Pi(Box<pi::Retained>),
    Codex(NativeSession),
    AppServer(AppServerCheckpoint),
    Claude(ClaudeCheckpoint),
    Agy(AgyCheckpoint),
}

impl Adapter {
    fn name(&self) -> &'static str {
        match self {
            Self::Codex(_) => "Codex exec",
            Self::AppServer(_) => "Codex app-server",
            Self::Claude(_) => "Claude",
            Self::Agy(_) => "Antigravity",
            Self::Pi(_) => "Pi",
        }
    }

    fn load_native(
        &self,
        dir: &Path,
        record: &SessionRecord,
        closing: bool,
    ) -> Result<Option<Native>, SessionError> {
        match self {
            Self::Pi(_) => Err(SessionError::new(
                SessionErrorKind::Invalid,
                "Pi checkpoint must supply retained authority",
            )),
            Self::Codex(_) => load_codex(dir, record).map(|n| n.map(Native::Codex)),
            Self::AppServer(adapter) => {
                let native: AppServerCheckpoint = match durable::read(&dir.join("native.json")) {
                    Ok(native) => native,
                    Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
                    // Another route's checkpoint never decodes as a thread.
                    Err(e) if e.kind() == io::ErrorKind::InvalidData => {
                        return Err(SessionError::new(
                            SessionErrorKind::Conflict,
                            format!("invalid Codex app-server checkpoint: {e}"),
                        ));
                    }
                    Err(e) => return Err(SessionError::io(e)),
                };
                adapter
                    .validate(&native, closing)
                    .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e))?;
                if native.model != record.model
                    || native.effort != record.effort
                    || native.workdir != record.workdir
                {
                    return Err(SessionError::new(
                        SessionErrorKind::Conflict,
                        "Codex app-server checkpoint conflicts with the saved model, effort or workspace",
                    ));
                }
                Ok(Some(Native::AppServer(native)))
            }
            Self::Claude(adapter) => {
                let native: ClaudeCheckpoint = match durable::read(&dir.join("native.json")) {
                    Ok(native) => native,
                    Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
                    Err(e) => return Err(SessionError::io(e)),
                };
                adapter
                    .validate(&native, closing)
                    .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e))?;
                if native.model != record.model
                    || native.effort != record.effort
                    || !native.workdir.is_absolute()
                    || native.workdir.as_os_str() != record.workdir.as_str()
                {
                    return Err(SessionError::new(
                        SessionErrorKind::Conflict,
                        "Claude checkpoint conflicts with the saved model, effort or workspace",
                    ));
                }
                Ok(Some(Native::Claude(native)))
            }
            Self::Agy(adapter) => {
                let native: AgyCheckpoint = match durable::read(&dir.join("native.json")) {
                    Ok(native) => native,
                    Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
                    Err(e) => return Err(SessionError::io(e)),
                };
                adapter
                    .validate(&native, closing)
                    .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e))?;
                if native.model != record.model
                    || native.effort != record.effort
                    || !native.workdir.is_absolute()
                    || native.workdir.as_os_str() != record.workdir.as_str()
                {
                    return Err(SessionError::new(
                        SessionErrorKind::Conflict,
                        "Antigravity checkpoint conflicts with the saved model, effort or workspace",
                    ));
                }
                Ok(Some(Native::Agy(native)))
            }
        }
    }
}

fn pi_adapter(
    record: &SessionRecord,
    policy: &TurnPolicy,
    router: Router,
) -> Result<Pi, SessionError> {
    if !is_pi_record(record) || !record.harness_args.is_empty() {
        return Err(SessionError::new(
            SessionErrorKind::Conflict,
            "retained selection conflicts with the Pi transport",
        ));
    }
    Pi::new(router, policy, &record.effort)
        .map_err(|error| SessionError::new(SessionErrorKind::Invalid, error))
}

fn load_codex(dir: &Path, record: &SessionRecord) -> Result<Option<NativeSession>, SessionError> {
    let native: NativeSession = match durable::read(&dir.join("native.json")) {
        Ok(native) => native,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(SessionError::io(e)),
    };
    native
        .validate()
        .map_err(|e| SessionError::new(SessionErrorKind::Invalid, e))?;
    if native.model != record.model
        || native.effort != record.effort
        || !native.workdir.is_absolute()
        || native.workdir.as_os_str() != record.workdir.as_str()
    {
        return Err(SessionError::new(
            SessionErrorKind::Conflict,
            "Codex exec checkpoint conflicts with the saved model, effort or workspace",
        ));
    }
    Ok(Some(native))
}

/// A handle for steering a session's running turn from another thread.
///
/// Claude receives a steer as live input at its next boundary. Antigravity
/// is interrupted and resumed in the same conversation with the message
/// ([`crate::agy::Steering`]). The Codex app-server steers the active
/// native turn, and while its recovery is paused accepts only `resume`,
/// once, to confirm continuation. Direct Codex execution has no steering,
/// and its handle always reports false.
#[derive(Debug, Clone)]
pub struct Steering(SteerRoute);

#[derive(Debug, Clone)]
enum SteerRoute {
    None,
    Claude(crate::claude::Steering),
    Agy(crate::agy::Steering),
    AppServer(SteerSlot),
    Pi(pi::Steering),
}

impl Steering {
    fn for_adapter(adapter: &Adapter) -> Self {
        Self(match adapter {
            Adapter::Codex(_) => SteerRoute::None,
            Adapter::Pi(_) => SteerRoute::Pi(pi::Steering::default()),
            Adapter::AppServer(_) => SteerRoute::AppServer(SteerSlot::default()),
            Adapter::Claude(_) => SteerRoute::Claude(crate::claude::Steering::default()),
            Adapter::Agy(_) => SteerRoute::Agy(crate::agy::Steering::default()),
        })
    }

    /// Sends a steer to the running turn. Returns false when that turn
    /// cannot receive one now; see the native handles for when that is.
    pub fn steer(&self, message: &str) -> Result<bool, String> {
        match &self.0 {
            SteerRoute::None => Ok(false),
            SteerRoute::Pi(steering) => steering.steer(message),
            SteerRoute::Claude(steering) => steering.steer(message),
            SteerRoute::Agy(steering) => steering.steer(message),
            SteerRoute::AppServer(steering) => steering.steer(message),
        }
    }

    /// The provider this handle steers, or `None` when it cannot steer.
    pub fn provider(&self) -> Option<&'static str> {
        match self.0 {
            SteerRoute::None => None,
            SteerRoute::Pi(_) => Some("pi"),
            SteerRoute::Claude(_) => Some("claude"),
            SteerRoute::Agy(_) => Some("agy"),
            SteerRoute::AppServer(_) => Some("codex-app-server"),
        }
    }
}

/// Computes the policy for a resumed or forked turn from the last confirmed
/// policy and an optional `--access` override. Refuses older or unconfirmed
/// records whose authority cannot be established.
fn policy_for_turn(
    record: &SessionRecord,
    access: Option<Access>,
) -> Result<TurnPolicy, SessionError> {
    let Some(confirmed) = record.policy.clone() else {
        return Err(SessionError::new(
            SessionErrorKind::Invalid,
            "session record has no confirmed access policy; start a new session",
        ));
    };
    let next_access = access.unwrap_or(confirmed.access);
    if next_access != Access::Full && !record.harness_args.is_empty() {
        return Err(SessionError::new(
            SessionErrorKind::Invalid,
            "this session has --harness-args; start a new session to change access from full",
        ));
    }
    Ok(TurnPolicy {
        access: next_access,
        tools: confirmed.tools,
    })
}

/// Removes insignificant whitespace from valid JSON text, as Go does when
/// it encodes a raw message.
fn compact_json(json: &str) -> String {
    let mut out = String::with_capacity(json.len());
    let (mut in_string, mut escaped) = (false, false);
    for c in json.chars() {
        if in_string {
            out.push(c);
            if escaped {
                escaped = false;
            } else if c == '\\' {
                escaped = true;
            } else if c == '"' {
                in_string = false;
            }
        } else if !matches!(c, ' ' | '\t' | '\n' | '\r') {
            in_string = c == '"';
            out.push(c);
        }
    }
    out
}

/// Raw JSON as Go would encode it, or `None` if `json` is not valid.
fn go_raw(json: &str) -> Option<Box<RawValue>> {
    serde_json::from_str::<&RawValue>(json).ok()?;
    RawValue::from_string(crate::turn::go_escape_raw(&compact_json(json))).ok()
}

/// A session owned by this handle for one turn. Dropping it releases
/// ownership.
#[derive(Debug)]
pub struct OpenSession {
    store: Store,
    dir: PathBuf,
    record: SessionRecord,
    turn_policy: TurnPolicy,
    lock: File,
    native: Option<Native>,
    adapter: Adapter,
    steering: Steering,
    deadline: Option<Instant>,
}

impl OpenSession {
    /// The session ID.
    pub fn id(&self) -> &str {
        &self.record.id
    }

    /// The session directory.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The retained metadata.
    pub fn record(&self) -> &SessionRecord {
        &self.record
    }

    /// The policy the next turn runs under.
    pub fn turn_policy(&self) -> &TurnPolicy {
        &self.turn_policy
    }

    /// A handle for steering this session while its next turn runs.
    pub fn steering(&self) -> Steering {
        self.steering.clone()
    }

    /// Bounds the next turn's native work at `deadline`, which the caller
    /// still enforces by cancelling. Antigravity also receives it as its
    /// own print timeout, with Go's 30-second margin.
    #[must_use]
    pub fn with_deadline(mut self, deadline: Instant) -> Self {
        self.deadline = Some(deadline);
        self
    }

    /// Runs one turn and releases the session. Validates the schema before
    /// recording an assignment. An empty schema is treated as absent.
    /// See [`Self::run_turn_with_schema`] for the observation and cancellation
    /// contract.
    pub fn run_turn(
        self,
        prompt: &str,
        schema: Option<&str>,
        observe: &mut dyn FnMut(Progress<'_>) -> Result<(), String>,
        cancel: &CancelToken,
    ) -> TurnReport {
        match OutputSchema::optional(schema) {
            Ok(schema) => self.run_turn_with_schema(prompt, schema.as_ref(), observe, cancel),
            Err(e) => self.reject_turn(e),
        }
    }

    /// Runs one turn with a prevalidated schema and releases the session.
    ///
    /// The observer sees the run directory before dispatch and each event
    /// after it is appended to the log. It runs synchronously and must return
    /// in bounded time. The supervisor can interrupt native work while the
    /// observer is blocked. Turn return still depends on the observer returning.
    /// For event delivery on a separate
    /// thread, use [`crate::turn::channel_observer`] with this turn's token.
    ///
    /// An observer error or cancellation before dispatch prevents native
    /// execution. After dispatch, an observation error requests interruption
    /// and leaves delivery unresolved. Uncertainty never establishes that
    /// native work stopped.
    pub fn run_turn_with_schema(
        mut self,
        prompt: &str,
        schema: Option<&OutputSchema>,
        observe: &mut dyn FnMut(Progress<'_>) -> Result<(), String>,
        cancel: &CancelToken,
    ) -> TurnReport {
        if cancel.is_cancelled() {
            return self.reject_turn(cancelled_before_dispatch());
        }
        let fresh = self.native.is_none();
        let mut report = TurnReport {
            result: Err(TurnError::Failed(String::new())),
            run_dir: None,
            pending_run: None,
            resumable: false,
            detach_error: String::new(),
        };
        let failed = |e: String| Err(TurnError::Failed(e));
        let run_id = match durable::new_id("run_") {
            Ok(id) => id,
            Err(e) => {
                report.result = failed(e.to_string());
                return report;
            }
        };
        let run_dir = self.store.root.join("runs").join(&run_id);
        if let Err(e) = durable::create_private_dir_all(&run_dir) {
            report.result = failed(e.to_string());
            return report;
        }
        let mut record = RunRecord {
            session: self.record.id.clone(),
            prompt: prompt.to_owned(),
            policy: Some(self.turn_policy.clone()),
            schema: schema.and_then(|s| go_raw(s.source())),
            started: durable::now(),
            finished: None,
            result: None,
            invalid_output: String::new(),
            error: String::new(),
            uncertain: false,
            detach_error: String::new(),
        };
        let run_path = run_dir.join("run.json");
        if let Err(e) = durable::write(&run_path, &record) {
            report.result = failed(e.to_string());
            return report;
        }
        report.run_dir = Some(run_dir.clone());
        let meta = self.dir.join("session.json");
        let continuation = pi::Continuation::new();
        let mut entered_execution = false;
        let result = observe(Progress::RunStarted(&run_dir))
            .map_err(TurnError::Failed)
            .and_then(|()| {
                if cancel.is_cancelled() {
                    return Err(cancelled_before_dispatch());
                }
                self.record.pending_run.clone_from(&run_id);
                self.record.pending_policy = Some(self.turn_policy.clone());
                durable::write(&meta, &self.record)
                    .map_err(|e| TurnError::Failed(e.to_string()))?;
                entered_execution = true;
                self.execute(
                    &run_dir,
                    &mut record,
                    schema,
                    observe,
                    cancel,
                    &continuation,
                )
            });
        record.finished = Some(durable::now());
        let completed = result.is_ok() || result.as_ref().is_err_and(TurnError::is_invalid_output);
        // Go leaves a failed first Claude or Antigravity assignment pending
        // once the native identity exists. Only confirmed or invalid output
        // establishes a first continuation.
        let failed_first = fresh
            && !completed
            && matches!(
                self.adapter,
                Adapter::Claude(_) | Adapter::Agy(_) | Adapter::AppServer(_)
            )
            && self.dir.join("native.json").is_file();
        let usable = !failed_first && !result.as_ref().is_err_and(TurnError::is_uncertain);
        // A definite Pi failure after a confirmed, durably settled mutating
        // batch keeps that prefix for manual resume. Nothing is retried.
        let settled_prefix = fresh
            && matches!(result, Err(TurnError::Failed(_)))
            && continuation.settled_prefix.load(Ordering::Acquire);
        let recorded = match &result {
            Ok(r) | Err(TurnError::InvalidOutput { result: r, .. }) => {
                let output = go_raw(&r.output);
                if output.is_none() {
                    // Preserve malformed native output without placing
                    // invalid JSON in the record.
                    record.invalid_output.clone_from(&r.output);
                }
                ResultRecord {
                    output,
                    usage: r.usage.clone(),
                }
            }
            Err(_) => ResultRecord {
                output: None,
                usage: None,
            },
        };
        record.result = Some(recorded);
        if let Err(e) = &result {
            record.error = e.to_string();
            record.uncertain = e.is_uncertain();
        }
        let mut result = result;
        if let Err(e) = durable::write(&run_path, &record) {
            result = Err(join(result, e.to_string()));
        } else if usable {
            let prev_policy = self.record.policy.clone();
            let pending = std::mem::take(&mut self.record.pending_run);
            let pending_policy = self.record.pending_policy.take();
            if completed || settled_prefix {
                self.record.policy = pending_policy
                    .clone()
                    .or_else(|| Some(self.turn_policy.clone()));
            }
            // Fresh, definite failures never allocated a native thread, except
            // a Pi history that already settled a confirmed effect.
            self.record.closed = fresh && !completed && !settled_prefix;
            if let Err(e) = durable::write(&meta, &self.record) {
                self.record.policy = prev_policy;
                self.record.pending_run = pending;
                self.record.pending_policy = pending_policy;
                result = Err(join(result, e.to_string()));
            }
        }
        if !entered_execution
            || ((completed || settled_prefix) && self.record.pending_run.is_empty())
        {
            // When native execution never began or has settled, release the
            // lease even if a concurrent process launch duplicated the fd.
            let _ = self.lock.unlock();
        }
        report.pending_run =
            (!self.record.pending_run.is_empty()).then(|| self.record.pending_run.clone());
        report.resumable = continuation.available.load(Ordering::Acquire)
            && report.pending_run.is_none()
            && !self.record.closed
            && (!fresh || completed || settled_prefix);
        report.detach_error.clone_from(&record.detach_error);
        report.result = result;
        report
    }

    fn reject_turn(mut self, mut error: TurnError) -> TurnReport {
        let resumable = self.native.is_some();
        if !resumable {
            self.record.closed = true;
            self.record.pending_policy = None;
            if let Err(e) = durable::write(&self.dir.join("session.json"), &self.record) {
                error = join(Err(error), e.to_string());
            }
        }
        let _ = self.lock.unlock();
        TurnReport {
            result: Err(error),
            run_dir: None,
            pending_run: None,
            resumable,
            detach_error: String::new(),
        }
    }

    fn execute(
        &mut self,
        run_dir: &Path,
        record: &mut RunRecord,
        schema: Option<&OutputSchema>,
        observe: &mut dyn FnMut(Progress<'_>) -> Result<(), String>,
        cancel: &CancelToken,
        continuation: &pi::Continuation,
    ) -> Result<TurnResult, TurnError> {
        let native_path = self.dir.join("native.json");
        let mut events = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode_private()
            .open(run_dir.join("events.jsonl"))
            .map_err(|e| TurnError::Failed(e.to_string()))?;
        let prompt = record.prompt.clone();
        let mut on_event = |e: &Event| {
            let mut line = e.to_go_json();
            line.push('\n');
            events
                .write_all(line.as_bytes())
                .map_err(|e| format!("write events: {e}"))?;
            observe(Progress::Event(e))
        };
        let workdir = Path::new(&self.record.workdir);
        let (result, native_id) = match (&self.adapter, self.native.take()) {
            (Adapter::Pi(adapter), native) => {
                let retained = match native {
                    Some(Native::Pi(saved)) => Some(*saved),
                    None => None,
                    _ => return Err(TurnError::Failed("mismatched Pi checkpoint".into())),
                };
                let Steering(SteerRoute::Pi(steering)) = &self.steering else {
                    return Err(TurnError::Failed("mismatched Pi steering".into()));
                };
                let id = self.record.id.clone();
                let result = adapter.run(
                    pi::Turn {
                        id: &id,
                        dir: &self.dir,
                        cwd: workdir,
                        model: &self.record.model,
                        prompt: &prompt,
                        schema,
                        cancel,
                        deadline: self.deadline,
                        lease: &self.lock,
                        steering,
                        continuation,
                    },
                    retained,
                    &mut on_event,
                );
                (result, id)
            }
            (Adapter::Codex(adapter), native) => {
                let mut native = match native {
                    Some(Native::Codex(native)) => native,
                    None => adapter
                        .create_session(&self.record.model, &self.record.effort, workdir)
                        .map_err(TurnError::Failed)?,
                    _ => {
                        return Err(TurnError::Failed(
                            "mismatched native Codex checkpoint".into(),
                        ));
                    }
                };
                let mut on_identity = |n: &NativeSession| durable::write(&native_path, n);
                let mut result = adapter.run_prepared_turn(
                    &mut native,
                    (&prompt, schema),
                    &mut on_identity,
                    &mut on_event,
                    cancel,
                    Some(&self.lock),
                );
                if !native.native_id.is_empty()
                    && !matches!(result, Err(TurnError::Failed(_)))
                    && let Err(e) = durable::write(&native_path, &native)
                {
                    result = Err(checkpoint_failed(
                        result,
                        &native.native_id,
                        format!("save Codex exec checkpoint: {e}"),
                    ));
                }
                (result, native.native_id)
            }
            (Adapter::AppServer(adapter), native) => {
                let mut native = match native {
                    Some(Native::AppServer(native)) => Some(native),
                    None => None,
                    _ => {
                        return Err(TurnError::Failed(
                            "mismatched native Codex app-server checkpoint".into(),
                        ));
                    }
                };
                let Steering(SteerRoute::AppServer(steering)) = &self.steering else {
                    return Err(TurnError::Failed(
                        "mismatched Codex app-server steering".into(),
                    ));
                };
                let mut save = |n: &AppServerCheckpoint| durable::write(&native_path, n);
                let (mut result, detach) = adapter.run(
                    &mut native,
                    AppServerTurn {
                        prompt: &prompt,
                        schema,
                        model: &self.record.model,
                        effort: &self.record.effort,
                        workdir: &self.record.workdir,
                        save: &mut save,
                        observe: &mut on_event,
                        cancel,
                        steering,
                    },
                );
                record.detach_error = detach;
                let id = native.as_ref().map(|n| n.id.clone()).unwrap_or_default();
                // The admitted turn ID is part of the final checkpoint.
                if let Some(n) = &native
                    && let Err(e) = durable::write(&native_path, n)
                {
                    result = Err(checkpoint_failed(
                        result,
                        &id,
                        format!("save Codex app-server checkpoint: {e}"),
                    ));
                }
                (result, id)
            }
            (Adapter::Claude(adapter), native) => {
                let mut native = match native {
                    Some(Native::Claude(native)) => native,
                    None => adapter
                        .create(
                            &self.record.model,
                            &self.record.effort,
                            workdir,
                            String::new(),
                        )
                        .map_err(|e| TurnError::Failed(e.to_string()))?,
                    _ => {
                        return Err(TurnError::Failed(
                            "mismatched native Claude checkpoint".into(),
                        ));
                    }
                };
                adapter.checkpoint_policy(&mut native);
                let mut checkpoint = |n: &ClaudeCheckpoint| durable::write(&native_path, n);
                checkpoint(&native)
                    .map_err(|e| TurnError::Failed(format!("save Claude checkpoint: {e}")))?;
                let result = adapter.run(
                    &mut native,
                    ClaudeTurn {
                        prompt: &prompt,
                        schema,
                        checkpoint: &mut checkpoint,
                        observe: &mut on_event,
                        cancel,
                        lease: &self.lock,
                        steering: match &self.steering {
                            Steering(SteerRoute::Claude(steering)) => steering,
                            _ => {
                                return Err(TurnError::Failed("mismatched Claude steering".into()));
                            }
                        },
                    },
                );
                (result, native.id)
            }
            (Adapter::Agy(adapter), native) => {
                let mut native = match native {
                    Some(Native::Agy(native)) => native,
                    None => adapter
                        .create(&self.record.model, &self.record.effort, workdir)
                        .map_err(|e| TurnError::Failed(e.to_string()))?,
                    _ => {
                        return Err(TurnError::Failed(
                            "mismatched native Antigravity checkpoint".into(),
                        ));
                    }
                };
                let mut checkpoint = |n: &AgyCheckpoint| durable::write(&native_path, n);
                let Steering(SteerRoute::Agy(steering)) = &self.steering else {
                    return Err(TurnError::Failed("mismatched Antigravity steering".into()));
                };
                let result = adapter.run(
                    &mut native,
                    AgyTurn {
                        prompt: &prompt,
                        schema,
                        session_dir: &self.dir,
                        deadline: self.deadline,
                        checkpoint: &mut checkpoint,
                        observe: &mut on_event,
                        cancel,
                        lease: &self.lock,
                        steering,
                    },
                );
                let id = if native.conversation_id.is_empty() {
                    native.id
                } else {
                    native.conversation_id
                };
                (result, id)
            }
        };
        if let Err(e) = events.sync_all() {
            return Err(checkpoint_failed(
                result,
                &native_id,
                format!("sync events: {e}"),
            ));
        }
        result
    }
}

/// Maps route qualification errors onto [`SessionErrorKind::Unsupported`] when
/// a route lacks the requested capability, or [`SessionErrorKind::Invalid`] for
/// malformed inputs or workspaces.
fn qualify_session_error(error: crate::selection::SelectionError) -> SessionError {
    let message = error.to_string();
    let kind = if message.contains("does not support")
        || message.contains("is not supported")
        || message.contains("is unsupported")
        || message.contains("not yet qualified")
        || message.contains("cannot selectively allow")
    {
        SessionErrorKind::Unsupported
    } else {
        SessionErrorKind::Invalid
    };
    SessionError::new(kind, message)
}

/// Final persistence happens after process cleanup. A failed checkpoint
/// leaves a dispatched turn pending even if the native result arrived.
fn checkpoint_failed(
    result: Result<TurnResult, TurnError>,
    native_id: &str,
    reason: String,
) -> TurnError {
    match result {
        Ok(_) | Err(TurnError::InvalidOutput { .. }) => TurnError::DeliveryUncertain {
            request_id: native_id.to_owned(),
            accepted: true,
            reason,
        },
        result => join(result, reason),
    }
}

/// Adds a bookkeeping failure to a turn outcome without hiding an
/// unresolved delivery.
fn join(result: Result<TurnResult, TurnError>, extra: String) -> TurnError {
    match result {
        Ok(_) => TurnError::Failed(extra),
        Err(TurnError::DeliveryUncertain {
            request_id,
            accepted,
            reason,
        }) => TurnError::DeliveryUncertain {
            request_id,
            accepted,
            reason: format!("{reason}\n{extra}"),
        },
        Err(TurnError::InvalidSchema(reason)) => {
            TurnError::InvalidSchema(format!("{reason}\n{extra}"))
        }
        Err(e) => TurnError::Failed(format!("{e}\n{extra}")),
    }
}

trait PrivateMode {
    fn mode_private(&mut self) -> &mut Self;
}

impl PrivateMode for OpenOptions {
    fn mode_private(&mut self) -> &mut Self {
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(self, 0o600);
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compacts_and_escapes_raw_json_like_go() {
        let raw = go_raw("{ \"a\" : [1, \"x <y>\\\" z\"] }\n").expect("valid");
        assert_eq!(raw.get(), r#"{"a":[1,"x \u003cy\u003e\" z"]}"#);
        assert!(go_raw("{").is_none());
    }

    #[test]
    fn chooses_resumed_policy_and_rejects_legacy_records() {
        let old: SessionRecord = serde_json::from_str(
            r#"{"ID":"session_00000000000000000000000000000000","Provider":"codex","Model":"m","Effort":"","Workdir":"/w","Policy":{"CodexSandbox":"read-only","ClaudeMode":"default","PiTools":"none","AgyMode":"","ClaudeTextOnly":false,"AgySandbox":false,"AgySkip":false},"Transport":"codex-exec","Mode":"plan","PendingRun":"","Closing":false,"Closed":false}"#,
        )
        .expect("old record deserializes for close");
        assert!(old.policy.is_none());
        assert!(policy_for_turn(&old, None).is_err());
        assert!(policy_for_turn(&old, Some(Access::ReadOnly)).is_err());

        let mut record: SessionRecord = serde_json::from_str(
            r#"{"ID":"session_00000000000000000000000000000000","Provider":"codex","Model":"m","Effort":"","Workdir":"/w","Transport":"codex-exec","TurnPolicy":{"access":"read-only","tools":{"mode":"inherit"}},"PendingRun":"","Closing":false,"Closed":false}"#,
        )
        .expect("new record");
        assert_eq!(
            policy_for_turn(&record, None).expect("kept"),
            TurnPolicy {
                access: Access::ReadOnly,
                tools: ToolFilter::Inherit,
            }
        );
        assert_eq!(
            policy_for_turn(&record, Some(Access::Workspace))
                .expect("override")
                .access,
            Access::Workspace
        );
        record.harness_args = vec!["--profile=review".into()];
        record.policy = Some(TurnPolicy {
            access: Access::Full,
            tools: ToolFilter::Inherit,
        });
        assert!(policy_for_turn(&record, Some(Access::ReadOnly)).is_err());
        assert_eq!(
            policy_for_turn(&record, None).expect("kept full").access,
            Access::Full
        );
    }
}
