//! Scoped, deterministic, typed model turns built on the harness session
//! lifecycle.
//!
//! A [`Scope`] holds small named Serde bindings, creates isolated child scopes
//! that inherit the parent's visible bindings at creation, renders prompts
//! deterministically, and executes fresh plan-mode sessions with typed
//! [`schemars::JsonSchema`] outputs validated by [`crate::turn::OutputSchema`].
//! Every owned session is closed on both success and failure.

use std::fmt;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use schemars::JsonSchema;
use schemars::r#gen::SchemaSettings;
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value};

use crate::selection::{Selection, SelectionError};
use crate::session::{MODE_PLAN, MODE_RUN, Progress, SessionError, Store};
use crate::turn::{CancelToken, Event, OutputSchema, TurnError};

/// Default timeout used when closing each owned session after a turn.
pub const DEFAULT_CLOSE_TIMEOUT: Duration = Duration::from_secs(30);

/// A named model route for workflow turns.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Route {
    /// Human-readable lane or route label included in errors and traces.
    pub name: String,
    /// Resolved harness selection for this route.
    pub selection: Selection,
    /// Optional per-route working directory override. When `None`, the
    /// [`Scope`]'s working directory is used.
    pub workdir: Option<PathBuf>,
}

impl Route {
    /// Creates a route with an already-resolved [`Selection`].
    pub fn new(name: impl Into<String>, selection: Selection) -> Self {
        Self {
            name: name.into(),
            selection,
            workdir: None,
        }
    }

    /// Creates a read-only plan-mode route from `selection`, validating native
    /// constraints before any turn runs.
    pub fn plan(name: impl Into<String>, mut selection: Selection) -> Result<Self, SelectionError> {
        selection.mode = MODE_PLAN.to_owned();
        selection.check_native()?;
        Ok(Self::new(name, selection))
    }

    /// Overrides the working directory for turns executed on this route.
    #[must_use]
    pub fn with_workdir(mut self, workdir: impl Into<PathBuf>) -> Self {
        self.workdir = Some(workdir.into());
        self
    }

    /// Returns the route label.
    pub fn name(&self) -> &str {
        &self.name
    }

    /// Returns the underlying harness selection.
    pub fn selection(&self) -> &Selection {
        &self.selection
    }
}

/// Captured metadata for one workflow turn at the session boundary.
#[derive(Debug, Clone)]
pub struct TurnCapture {
    /// Name of the scope that executed the turn.
    pub scope: String,
    /// Name of the route that executed the turn.
    pub route: String,
    /// Provider selected for the turn.
    pub provider: String,
    /// Transport selected for the turn.
    pub transport: String,
    /// Provider-native model identifier.
    pub model: String,
    /// Turn execution mode (for example `"plan"`).
    pub mode: String,
    /// Working directory supplied to the session.
    pub workdir: PathBuf,
    /// Deterministic rendered prompt passed to `run_turn_with_schema`.
    pub prompt: String,
    /// JSON Schema string compiled into [`OutputSchema`], when structured.
    pub schema: Option<String>,
    /// Owned harness session ID created for this turn.
    pub session_id: String,
    /// Durable run directory under the session store, when created.
    pub run_dir: Option<PathBuf>,
    /// Native events observed while the turn ran.
    pub events: Vec<Event>,
    /// Raw JSON answer returned by the turn on success.
    pub output: Option<String>,
    /// Error summary when the turn, decode, or session close failed.
    pub error: Option<String>,
}

/// Callback invoked at the end of every workflow turn with its [`TurnCapture`].
pub type TurnHook = Arc<dyn Fn(&TurnCapture) + Send + Sync>;

/// Why a workflow binding or turn operation failed.
#[derive(Debug)]
pub struct WorkflowError(Box<WorkflowErrorKind>);

/// Detailed cause of a [`WorkflowError`].
#[derive(Debug)]
pub enum WorkflowErrorKind {
    /// A scope binding name was invalid.
    InvalidBinding {
        /// Scope name.
        scope: String,
        /// Rejected binding name.
        name: String,
        /// Why the name was rejected.
        reason: String,
    },
    /// A bound value could not be serialized to JSON.
    Serialize {
        /// Scope name.
        scope: String,
        /// Binding name.
        name: String,
        /// Serde JSON error.
        source: serde_json::Error,
    },
    /// A response type's JSON Schema could not be derived or compiled.
    Schema {
        /// Scope name.
        scope: String,
        /// Route name.
        route: String,
        /// Rust type name.
        type_name: &'static str,
        /// Why schema derivation or compilation failed.
        reason: String,
    },
    /// The route's selection or requested mode is invalid.
    Selection {
        /// Scope name.
        scope: String,
        /// Route name.
        route: String,
        /// Why the selection or mode was rejected.
        reason: String,
        /// Underlying selection error, if any.
        source: Option<SelectionError>,
    },
    /// Starting a fresh session failed before any turn ran.
    SessionStart {
        /// Scope name.
        scope: String,
        /// Route name.
        route: String,
        /// Session startup error.
        source: SessionError,
    },
    /// The native turn failed, returned invalid output, or remained uncertain.
    Turn {
        /// Scope name.
        scope: String,
        /// Route name.
        route: String,
        /// Owned session ID.
        session_id: String,
        /// Durable run directory, if created.
        run_dir: Option<PathBuf>,
        /// Native turn error.
        source: TurnError,
        /// Secondary error if closing the owned session also failed.
        close_error: Option<SessionError>,
    },
    /// Decoding the validated turn output into the target Rust type failed.
    Decode {
        /// Scope name.
        scope: String,
        /// Route name.
        route: String,
        /// Owned session ID.
        session_id: String,
        /// Durable run directory, if created.
        run_dir: Option<PathBuf>,
        /// Raw JSON text returned by the turn.
        output: String,
        /// Serde decoding error.
        source: serde_json::Error,
        /// Secondary error if closing the owned session also failed.
        close_error: Option<SessionError>,
    },
    /// The turn completed and decoded, but closing the owned session failed.
    SessionClose {
        /// Scope name.
        scope: String,
        /// Route name.
        route: String,
        /// Owned session ID.
        session_id: String,
        /// Durable run directory, if created.
        run_dir: Option<PathBuf>,
        /// Session close error.
        source: SessionError,
    },
}

impl WorkflowError {
    fn new(kind: WorkflowErrorKind) -> Self {
        Self(Box::new(kind))
    }

    /// Returns the structured cause of this workflow error.
    pub fn kind(&self) -> &WorkflowErrorKind {
        &self.0
    }

    /// Returns the scope name associated with this failure.
    pub fn scope(&self) -> &str {
        match &*self.0 {
            WorkflowErrorKind::InvalidBinding { scope, .. }
            | WorkflowErrorKind::Serialize { scope, .. }
            | WorkflowErrorKind::Schema { scope, .. }
            | WorkflowErrorKind::Selection { scope, .. }
            | WorkflowErrorKind::SessionStart { scope, .. }
            | WorkflowErrorKind::Turn { scope, .. }
            | WorkflowErrorKind::Decode { scope, .. }
            | WorkflowErrorKind::SessionClose { scope, .. } => scope,
        }
    }

    /// Returns the route label when this failure occurred during a turn.
    pub fn route(&self) -> Option<&str> {
        match &*self.0 {
            WorkflowErrorKind::InvalidBinding { .. } | WorkflowErrorKind::Serialize { .. } => None,
            WorkflowErrorKind::Schema { route, .. }
            | WorkflowErrorKind::Selection { route, .. }
            | WorkflowErrorKind::SessionStart { route, .. }
            | WorkflowErrorKind::Turn { route, .. }
            | WorkflowErrorKind::Decode { route, .. }
            | WorkflowErrorKind::SessionClose { route, .. } => Some(route),
        }
    }

    /// Returns the owned session ID when a session was started.
    pub fn session_id(&self) -> Option<&str> {
        match &*self.0 {
            WorkflowErrorKind::Turn { session_id, .. }
            | WorkflowErrorKind::Decode { session_id, .. }
            | WorkflowErrorKind::SessionClose { session_id, .. } => Some(session_id),
            _ => None,
        }
    }

    /// Returns the durable run directory when one was created.
    pub fn run_dir(&self) -> Option<&Path> {
        match &*self.0 {
            WorkflowErrorKind::Turn { run_dir, .. }
            | WorkflowErrorKind::Decode { run_dir, .. }
            | WorkflowErrorKind::SessionClose { run_dir, .. } => run_dir.as_deref(),
            _ => None,
        }
    }
}

impl fmt::Display for WorkflowError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &*self.0 {
            WorkflowErrorKind::InvalidBinding {
                scope,
                name,
                reason,
            } => write!(
                f,
                "workflow scope {scope}: invalid binding {:?}: {reason}",
                name
            ),
            WorkflowErrorKind::Serialize {
                scope,
                name,
                source,
            } => write!(
                f,
                "workflow scope {scope}: serialize binding {:?}: {source}",
                name
            ),
            WorkflowErrorKind::Schema {
                scope,
                route,
                type_name,
                reason,
            } => write!(
                f,
                "workflow scope {scope} route {route}: schema for {type_name}: {reason}"
            ),
            WorkflowErrorKind::Selection {
                scope,
                route,
                reason,
                ..
            } => write!(
                f,
                "workflow scope {scope} route {route}: invalid selection: {reason}"
            ),
            WorkflowErrorKind::SessionStart {
                scope,
                route,
                source,
            } => write!(
                f,
                "workflow scope {scope} route {route}: start session: {source}"
            ),
            WorkflowErrorKind::Turn {
                scope,
                route,
                session_id,
                source,
                close_error,
                ..
            } => {
                write!(
                    f,
                    "workflow scope {scope} route {route} (session {session_id}): {source}"
                )?;
                if let Some(close_err) = close_error {
                    write!(f, "; close session: {close_err}")?;
                }
                Ok(())
            }
            WorkflowErrorKind::Decode {
                scope,
                route,
                session_id,
                source,
                close_error,
                ..
            } => {
                write!(
                    f,
                    "workflow scope {scope} route {route} (session {session_id}): decode output: {source}"
                )?;
                if let Some(close_err) = close_error {
                    write!(f, "; close session: {close_err}")?;
                }
                Ok(())
            }
            WorkflowErrorKind::SessionClose {
                scope,
                route,
                session_id,
                source,
                ..
            } => write!(
                f,
                "workflow scope {scope} route {route} (session {session_id}): close session: {source}"
            ),
        }
    }
}

impl std::error::Error for WorkflowError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match &*self.0 {
            WorkflowErrorKind::InvalidBinding { .. } | WorkflowErrorKind::Schema { .. } => None,
            WorkflowErrorKind::Serialize { source, .. } => Some(source),
            WorkflowErrorKind::Selection { source, .. } => {
                source.as_ref().map(|err| err as &dyn std::error::Error)
            }
            WorkflowErrorKind::SessionStart { source, .. } => Some(source),
            WorkflowErrorKind::Turn { source, .. } => Some(source),
            WorkflowErrorKind::Decode { source, .. } => Some(source),
            WorkflowErrorKind::SessionClose { source, .. } => Some(source),
        }
    }
}

#[derive(Clone)]
enum DebugSink {
    Stderr,
    Writer(Arc<Mutex<dyn Write + Send>>),
}

impl DebugSink {
    fn write_line(&self, line: &str) {
        match self {
            Self::Stderr => {
                let mut stderr = io::stderr().lock();
                let _ = writeln!(stderr, "{line}");
            }
            Self::Writer(writer) => {
                let mut guard = writer.lock().unwrap_or_else(PoisonError::into_inner);
                let _ = writeln!(guard, "{line}");
            }
        }
    }
}

/// Lexical scope for named workflow inputs and fresh typed model turns.
///
/// Child scopes created with [`Scope::child`] inherit a snapshot of the
/// parent's visible bindings at creation time. Writes inside a child stay local
/// and never mutate the parent or sibling scopes.
#[derive(Clone)]
pub struct Scope {
    name: String,
    store: Store,
    workdir: PathBuf,
    mode: String,
    bindings: Vec<(String, Value)>,
    debug: Option<DebugSink>,
    turn_hook: Option<TurnHook>,
    cancel: CancelToken,
    close_timeout: Duration,
}

impl fmt::Debug for Scope {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Scope")
            .field("name", &self.name)
            .field("workdir", &self.workdir)
            .field("mode", &self.mode)
            .field("bindings", &self.bindings)
            .field("debug", &self.debug.is_some())
            .field("has_turn_hook", &self.turn_hook.is_some())
            .field("close_timeout", &self.close_timeout)
            .finish()
    }
}

impl Scope {
    /// Creates a root workflow scope backed by `store` and running turns in
    /// `workdir`. By default, turns run in [`MODE_PLAN`].
    pub fn new(store: Store, workdir: impl Into<PathBuf>) -> Self {
        Self {
            name: "root".to_owned(),
            store,
            workdir: workdir.into(),
            mode: MODE_PLAN.to_owned(),
            bindings: Vec::new(),
            debug: None,
            turn_hook: None,
            cancel: CancelToken::new(),
            close_timeout: DEFAULT_CLOSE_TIMEOUT,
        }
    }

    /// Sets the name of this scope.
    #[must_use]
    pub fn with_name(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    /// Sets the execution mode applied to fresh sessions (defaults to
    /// [`MODE_PLAN`]).
    #[must_use]
    pub fn with_mode(mut self, mode: impl Into<String>) -> Self {
        self.mode = mode.into();
        self
    }

    /// Enables or disables debug tracing to stderr.
    ///
    /// When enabled, `set`, `run_prompt`, and `run_structured` emit the scope
    /// name, assigned values, and operation results or errors to stderr.
    #[must_use]
    pub fn with_debug(mut self, enabled: bool) -> Self {
        self.debug = enabled.then_some(DebugSink::Stderr);
        self
    }

    /// Enables debug tracing into a custom writer (for tests or log capture).
    #[must_use]
    pub fn with_debug_writer(mut self, writer: Arc<Mutex<dyn Write + Send>>) -> Self {
        self.debug = Some(DebugSink::Writer(writer));
        self
    }

    /// Installs a hook invoked after every turn with the captured prompt,
    /// schema, session ID, run directory, native events, and outcome.
    #[must_use]
    pub fn with_turn_hook(mut self, hook: TurnHook) -> Self {
        self.turn_hook = Some(hook);
        self
    }

    /// Sets the cooperative cancellation token shared by turns in this scope
    /// and its children.
    #[must_use]
    pub fn with_cancel(mut self, cancel: CancelToken) -> Self {
        self.cancel = cancel;
        self
    }

    /// Sets the timeout used when closing owned sessions after each turn.
    #[must_use]
    pub fn with_close_timeout(mut self, timeout: Duration) -> Self {
        self.close_timeout = timeout;
        self
    }

    /// Returns this scope's name.
    pub fn name(&self) -> &str {
        &self.name
    }

    /// Returns this scope's default working directory.
    pub fn workdir(&self) -> &Path {
        &self.workdir
    }

    /// Returns the underlying session [`Store`].
    pub fn store(&self) -> &Store {
        &self.store
    }

    /// Returns the execution mode applied to turns in this scope.
    pub fn mode(&self) -> &str {
        &self.mode
    }

    /// Returns the visible bindings in deterministic render order.
    pub fn bindings(&self) -> &[(String, Value)] {
        &self.bindings
    }

    /// Looks up a visible binding by name.
    pub fn get(&self, name: &str) -> Option<&Value> {
        self.bindings
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value)
    }

    /// Creates a child scope inheriting a snapshot of this scope's visible
    /// bindings, store, workdir, mode, debug sink, turn hook, cancellation
    /// token, and close timeout.
    pub fn child(&self, name: impl Into<String>) -> Self {
        let segment = name.into();
        let child_name = if self.name.is_empty() || self.name == "root" {
            segment
        } else if segment.is_empty() {
            self.name.clone()
        } else {
            format!("{}/{segment}", self.name)
        };
        Self {
            name: child_name,
            store: self.store.clone(),
            workdir: self.workdir.clone(),
            mode: self.mode.clone(),
            bindings: self.bindings.clone(),
            debug: self.debug.clone(),
            turn_hook: self.turn_hook.clone(),
            cancel: self.cancel.clone(),
            close_timeout: self.close_timeout,
        }
    }

    /// Binds a Serde-serializable value under `name` in this scope.
    ///
    /// Updating an existing binding preserves its deterministic position; new
    /// bindings are appended in insertion order. Writes stay local to this
    /// scope.
    pub fn set<T: Serialize + ?Sized>(
        &mut self,
        name: impl Into<String>,
        value: &T,
    ) -> Result<(), WorkflowError> {
        let name = name.into();
        if name.trim().is_empty() {
            let err = WorkflowError::new(WorkflowErrorKind::InvalidBinding {
                scope: self.name.clone(),
                name,
                reason: "binding name must be nonblank".to_owned(),
            });
            self.trace(&format!("[workflow:{}] error: {err}", self.name));
            return Err(err);
        }
        let mut encoded = serde_json::to_value(value).map_err(|source| {
            let err = WorkflowError::new(WorkflowErrorKind::Serialize {
                scope: self.name.clone(),
                name: name.clone(),
                source,
            });
            self.trace(&format!("[workflow:{}] error: {err}", self.name));
            err
        })?;
        encoded.sort_all_objects();
        if let Some((_, existing)) = self.bindings.iter_mut().find(|(key, _)| key == &name) {
            *existing = encoded.clone();
        } else {
            self.bindings.push((name.clone(), encoded.clone()));
        }
        if self.debug.is_some() {
            let rendered = serde_json::to_string(&encoded).unwrap_or_else(|_| "<json>".to_owned());
            self.trace(&format!(
                "[workflow:{}] set {:?} = {rendered}",
                self.name, name
            ));
        }
        Ok(())
    }

    /// Deterministically renders this scope's visible bindings together with
    /// `instruction` into a single prompt string.
    ///
    /// When the scope has no bindings, `instruction` is returned verbatim.
    /// String bindings are embedded verbatim (preserving original Markdown
    /// text and headings); non-string values are formatted as deterministic
    /// pretty JSON with sorted object keys.
    pub fn render_prompt(&self, instruction: &str) -> String {
        if self.bindings.is_empty() {
            return instruction.to_owned();
        }
        let mut out = String::from("<scope-inputs>\n");
        for (name, value) in &self.bindings {
            let escaped_name = escape_attr(name);
            match value {
                Value::String(text) => {
                    out.push_str("<binding name=\"");
                    out.push_str(&escaped_name);
                    out.push_str("\">\n");
                    out.push_str(text);
                    if !text.ends_with('\n') {
                        out.push('\n');
                    }
                    out.push_str("</binding>\n");
                }
                other => {
                    let pretty =
                        serde_json::to_string_pretty(other).unwrap_or_else(|_| other.to_string());
                    out.push_str("<binding name=\"");
                    out.push_str(&escaped_name);
                    out.push_str("\" format=\"json\">\n");
                    out.push_str(&pretty);
                    out.push_str("\n</binding>\n");
                }
            }
        }
        out.push_str("</scope-inputs>\n\n");
        out.push_str(instruction);
        out
    }

    /// Runs a fresh unstructured text turn on `route` using the rendered scope
    /// prompt and closes the owned session on both success and failure.
    pub fn run_prompt(&self, route: &Route, instruction: &str) -> Result<String, WorkflowError> {
        let TurnOutcome {
            session_id,
            run_dir,
            turn_result,
            close_result,
            base,
        } = self.execute_turn(route, instruction, None)?;
        let decoded = turn_result.answer(false);
        let raw_output = turn_result.output;
        match (decoded, close_result) {
            (Ok(text), Ok(())) => {
                self.emit_capture(base.into_capture(Some(raw_output), None));
                self.trace(&format!(
                    "[workflow:{}] run_prompt({}) ok: {:?}",
                    self.name, route.name, text
                ));
                Ok(text)
            }
            (Ok(_), Err(close_err)) => {
                let err = WorkflowError::new(WorkflowErrorKind::SessionClose {
                    scope: self.name.clone(),
                    route: route.name.clone(),
                    session_id,
                    run_dir,
                    source: close_err,
                });
                self.emit_capture(base.into_capture(Some(raw_output), Some(err.to_string())));
                self.trace(&format!(
                    "[workflow:{}] run_prompt({}) error: {err}",
                    self.name, route.name
                ));
                Err(err)
            }
            (Err(decode_err), close_result) => {
                let err = WorkflowError::new(WorkflowErrorKind::Decode {
                    scope: self.name.clone(),
                    route: route.name.clone(),
                    session_id,
                    run_dir,
                    output: raw_output.clone(),
                    source: decode_err,
                    close_error: close_result.err(),
                });
                self.emit_capture(base.into_capture(Some(raw_output), Some(err.to_string())));
                self.trace(&format!(
                    "[workflow:{}] run_prompt({}) error: {err}",
                    self.name, route.name
                ));
                Err(err)
            }
        }
    }

    /// Runs a fresh schema-validated structured turn on `route`, decodes the
    /// validated JSON response into `T`, and closes the owned session on both
    /// success and failure.
    pub fn run_structured<T>(&self, route: &Route, instruction: &str) -> Result<T, WorkflowError>
    where
        T: DeserializeOwned + JsonSchema,
    {
        let schema = output_schema_for::<T>().map_err(|reason| {
            let err = WorkflowError::new(WorkflowErrorKind::Schema {
                scope: self.name.clone(),
                route: route.name.clone(),
                type_name: std::any::type_name::<T>(),
                reason,
            });
            self.trace(&format!(
                "[workflow:{}] run_structured({}) error: {err}",
                self.name, route.name
            ));
            err
        })?;
        let TurnOutcome {
            session_id,
            run_dir,
            turn_result,
            close_result,
            base,
        } = self.execute_turn(route, instruction, Some(&schema))?;
        let output = turn_result.output;
        let decoded = serde_json::from_str::<T>(&output);
        match (decoded, close_result) {
            (Ok(value), Ok(())) => {
                self.emit_capture(base.into_capture(Some(output.clone()), None));
                self.trace(&format!(
                    "[workflow:{}] run_structured({}) ok: {output}",
                    self.name, route.name
                ));
                Ok(value)
            }
            (Ok(_), Err(close_err)) => {
                let err = WorkflowError::new(WorkflowErrorKind::SessionClose {
                    scope: self.name.clone(),
                    route: route.name.clone(),
                    session_id,
                    run_dir,
                    source: close_err,
                });
                self.emit_capture(base.into_capture(Some(output), Some(err.to_string())));
                self.trace(&format!(
                    "[workflow:{}] run_structured({}) error: {err}",
                    self.name, route.name
                ));
                Err(err)
            }
            (Err(decode_err), close_result) => {
                let err = WorkflowError::new(WorkflowErrorKind::Decode {
                    scope: self.name.clone(),
                    route: route.name.clone(),
                    session_id,
                    run_dir,
                    output: output.clone(),
                    source: decode_err,
                    close_error: close_result.err(),
                });
                self.emit_capture(base.into_capture(Some(output), Some(err.to_string())));
                self.trace(&format!(
                    "[workflow:{}] run_structured({}) error: {err}",
                    self.name, route.name
                ));
                Err(err)
            }
        }
    }

    fn execute_turn(
        &self,
        route: &Route,
        instruction: &str,
        schema: Option<&OutputSchema>,
    ) -> Result<TurnOutcome, WorkflowError> {
        let mut selection = route.selection.clone();
        if !self.mode.is_empty() {
            selection.mode.clone_from(&self.mode);
        }
        if selection.mode != MODE_PLAN && selection.mode != MODE_RUN {
            let err = WorkflowError::new(WorkflowErrorKind::Selection {
                scope: self.name.clone(),
                route: route.name.clone(),
                reason: format!(
                    "invalid workflow mode {} (choose run or plan)",
                    crate::go_quote(&selection.mode)
                ),
                source: None,
            });
            self.trace(&format!(
                "[workflow:{}] turn({}) error: {err}",
                self.name, route.name
            ));
            return Err(err);
        }
        if selection.mode == MODE_PLAN && !selection.harness_args.is_empty() {
            let err = WorkflowError::new(WorkflowErrorKind::Selection {
                scope: self.name.clone(),
                route: route.name.clone(),
                reason: "--harness-args is available only in run mode".to_owned(),
                source: None,
            });
            self.trace(&format!(
                "[workflow:{}] turn({}) error: {err}",
                self.name, route.name
            ));
            return Err(err);
        }
        if let Err(source) = selection.check_native() {
            let reason = source.to_string();
            let err = WorkflowError::new(WorkflowErrorKind::Selection {
                scope: self.name.clone(),
                route: route.name.clone(),
                reason,
                source: Some(source),
            });
            self.trace(&format!(
                "[workflow:{}] turn({}) error: {err}",
                self.name, route.name
            ));
            return Err(err);
        }
        let workdir = route
            .workdir
            .as_deref()
            .unwrap_or(self.workdir.as_path())
            .to_path_buf();
        let prompt = self.render_prompt(instruction);
        let schema_source = schema.map(|s| s.source().to_owned());

        let session = self.store.start(&selection, &workdir).map_err(|source| {
            let err = WorkflowError::new(WorkflowErrorKind::SessionStart {
                scope: self.name.clone(),
                route: route.name.clone(),
                source,
            });
            self.trace(&format!(
                "[workflow:{}] turn({}) error: {err}",
                self.name, route.name
            ));
            err
        })?;
        let session_id = session.id().to_owned();
        let mut events = Vec::new();
        let mut run_dir = None;
        let report = session.run_turn_with_schema(
            &prompt,
            schema,
            &mut |progress| {
                match progress {
                    Progress::RunStarted(dir) => run_dir = Some(dir.to_path_buf()),
                    Progress::Event(event) => events.push(event.clone()),
                }
                Ok(())
            },
            &self.cancel,
        );
        let run_dir = report.run_dir.or(run_dir);
        let close_result = self
            .store
            .close(&session_id, self.close_timeout)
            .map(|_| ());

        let base = CaptureBase {
            scope: self.name.clone(),
            route: route.name.clone(),
            provider: selection.provider,
            transport: selection.transport,
            model: selection.model,
            mode: selection.mode,
            workdir,
            prompt,
            schema: schema_source,
            session_id: session_id.clone(),
            run_dir: run_dir.clone(),
            events,
        };

        match report.result {
            Ok(turn_result) => Ok(TurnOutcome {
                session_id,
                run_dir,
                turn_result,
                close_result,
                base,
            }),
            Err(source) => {
                let err = WorkflowError::new(WorkflowErrorKind::Turn {
                    scope: self.name.clone(),
                    route: route.name.clone(),
                    session_id,
                    run_dir,
                    source,
                    close_error: close_result.err(),
                });
                self.emit_capture(base.into_capture(None, Some(err.to_string())));
                self.trace(&format!(
                    "[workflow:{}] turn({}) error: {err}",
                    self.name, route.name
                ));
                Err(err)
            }
        }
    }

    fn emit_capture(&self, capture: TurnCapture) {
        if let Some(hook) = &self.turn_hook {
            hook(&capture);
        }
    }

    fn trace(&self, line: &str) {
        if let Some(sink) = &self.debug {
            sink.write_line(line);
        }
    }
}

struct CaptureBase {
    scope: String,
    route: String,
    provider: String,
    transport: String,
    model: String,
    mode: String,
    workdir: PathBuf,
    prompt: String,
    schema: Option<String>,
    session_id: String,
    run_dir: Option<PathBuf>,
    events: Vec<Event>,
}

impl CaptureBase {
    fn into_capture(self, output: Option<String>, error: Option<String>) -> TurnCapture {
        TurnCapture {
            scope: self.scope,
            route: self.route,
            provider: self.provider,
            transport: self.transport,
            model: self.model,
            mode: self.mode,
            workdir: self.workdir,
            prompt: self.prompt,
            schema: self.schema,
            session_id: self.session_id,
            run_dir: self.run_dir,
            events: self.events,
            output,
            error,
        }
    }
}

struct TurnOutcome {
    session_id: String,
    run_dir: Option<PathBuf>,
    turn_result: crate::turn::TurnResult,
    close_result: Result<(), SessionError>,
    base: CaptureBase,
}

/// Derives a deterministic, strict JSON Schema string from `T`.
///
/// The generated schema is normalized for compatibility with
/// [`OutputSchema`], Codex strict structured outputs, and Claude's completion
/// schema wrapper:
/// - subschemas are inlined where non-recursive (avoiding `$ref` sibling
///   rejections),
/// - any remaining `definitions` are normalized to `$defs`,
/// - `$schema` and root `$id` are omitted,
/// - every object schema has `"additionalProperties": false`, while
///   preserving `schemars`'s own `required` list (so strict structs require
///   all fields while `#[serde(default)]` and `Option<T>` fields remain
///   optional for both [`OutputSchema`] and Serde), and
/// - Rust integer/float `format` hints rejected by OpenAI strict mode are
///   stripped.
pub fn schema_json_for<T: JsonSchema>() -> Result<String, String> {
    let settings = SchemaSettings::draft07().with(|s| {
        s.meta_schema = None;
        s.inline_subschemas = true;
        s.option_add_null_type = true;
        s.option_nullable = false;
    });
    let root = settings.into_generator().into_root_schema_for::<T>();
    let mut value = serde_json::to_value(&root).map_err(|e| e.to_string())?;
    normalize_strict_schema(&mut value);
    value.sort_all_objects();
    serde_json::to_string(&value).map_err(|e| e.to_string())
}

/// Derives and compiles an [`OutputSchema`] from `T`.
pub fn output_schema_for<T: JsonSchema>() -> Result<OutputSchema, String> {
    let json = schema_json_for::<T>()?;
    OutputSchema::parse(&json)
}

fn normalize_strict_schema(root: &mut Value) {
    if let Some(obj) = root.as_object_mut() {
        obj.remove("$id");
        if let Some(defs) = obj.remove("definitions") {
            match obj.get_mut("$defs") {
                Some(Value::Object(existing)) => {
                    if let Value::Object(extra) = defs {
                        existing.extend(extra);
                    }
                }
                _ => {
                    obj.insert("$defs".to_owned(), defs);
                }
            }
            rewrite_definition_refs(obj);
        }
    }
    normalize_schema_node(root);
}

fn rewrite_definition_refs(map: &mut Map<String, Value>) {
    for (key, value) in map {
        if key == "$ref" {
            if let Some(reference) = value.as_str()
                && let Some(rest) = reference.strip_prefix("#/definitions/")
            {
                *value = Value::String(format!("#/$defs/{rest}"));
            }
            continue;
        }
        if matches!(key.as_str(), "const" | "default" | "enum" | "examples") {
            continue;
        }
        rewrite_definition_refs_value(value);
    }
}

fn rewrite_definition_refs_value(value: &mut Value) {
    match value {
        Value::Object(map) => rewrite_definition_refs(map),
        Value::Array(items) => {
            for item in items {
                rewrite_definition_refs_value(item);
            }
        }
        _ => {}
    }
}

fn normalize_schema_node(node: &mut Value) {
    let Some(obj) = node.as_object_mut() else {
        return;
    };

    if let Some(fmt_val) = obj.get("format").and_then(Value::as_str)
        && is_unsupported_numeric_format(fmt_val)
    {
        obj.remove("format");
    }

    let is_object_type = match obj.get("type") {
        Some(Value::String(t)) => t == "object",
        Some(Value::Array(types)) => types.iter().any(|t| t.as_str() == Some("object")),
        _ => false,
    };
    let has_properties = obj.get("properties").is_some_and(Value::is_object);
    let has_schema_additional = obj
        .get("additionalProperties")
        .is_some_and(Value::is_object);

    if has_properties || (is_object_type && !has_schema_additional) {
        if !has_properties {
            obj.insert("properties".to_owned(), Value::Object(Map::new()));
        }
        if !has_schema_additional {
            obj.insert("additionalProperties".to_owned(), Value::Bool(false));
        }
    }

    for map_key in ["properties", "$defs", "definitions"] {
        if let Some(Value::Object(children)) = obj.get_mut(map_key) {
            for child in children.values_mut() {
                normalize_schema_node(child);
            }
        }
    }

    for single_key in ["items", "additionalProperties", "not"] {
        if let Some(child) = obj.get_mut(single_key) {
            match child {
                Value::Object(_) => normalize_schema_node(child),
                Value::Array(items) => {
                    for item in items {
                        normalize_schema_node(item);
                    }
                }
                _ => {}
            }
        }
    }

    for list_key in ["anyOf", "oneOf", "allOf", "prefixItems"] {
        if let Some(Value::Array(items)) = obj.get_mut(list_key) {
            for item in items {
                normalize_schema_node(item);
            }
        }
    }
}

fn is_unsupported_numeric_format(fmt: &str) -> bool {
    matches!(
        fmt,
        "int8"
            | "int16"
            | "int32"
            | "int64"
            | "int128"
            | "uint"
            | "uint8"
            | "uint16"
            | "uint32"
            | "uint64"
            | "uint128"
            | "float"
            | "double"
    )
}

fn escape_attr(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '"' => out.push_str("&quot;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            other => out.push(other),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;
    use std::collections::BTreeMap;

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
    #[serde(deny_unknown_fields)]
    struct DraftReview {
        author: String,
        keep: Vec<String>,
        fix: Vec<String>,
    }

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
    #[serde(deny_unknown_fields)]
    struct Review {
        per_draft: Vec<DraftReview>,
    }

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
    struct DefaultAndOptional {
        #[serde(default)]
        count: usize,
        note: Option<String>,
        nested: Option<DraftReview>,
    }

    #[test]
    fn scope_is_send_and_sync() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<Scope>();
        assert_send_sync::<Route>();
        assert_send_sync::<TurnCapture>();
    }

    #[test]
    fn child_inherits_parent_snapshot_and_isolates_writes() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut root = Scope::new(Store::new(dir.path().join("state")), dir.path());
        root.set("brief", "shared brief").expect("set brief");

        let mut claude = root.child("claude");
        let mut codex = root.child("codex");
        claude
            .set("peer drafts", &vec!["codex"])
            .expect("set claude");
        codex
            .set("peer drafts", &vec!["claude"])
            .expect("set codex");
        claude
            .set("brief", "overridden in claude")
            .expect("override");

        // Parent writes after child creation do not leak into existing children.
        root.set("after", "later").expect("set after");

        assert_eq!(root.name(), "root");
        assert_eq!(claude.name(), "claude");
        assert_eq!(codex.name(), "codex");
        assert_eq!(claude.child("sub").name(), "claude/sub");

        assert_eq!(
            root.get("brief"),
            Some(&Value::String("shared brief".into()))
        );
        assert!(root.get("peer drafts").is_none());
        assert_eq!(
            claude.get("brief"),
            Some(&Value::String("overridden in claude".into()))
        );
        assert!(claude.get("after").is_none());
        assert_eq!(
            codex.get("brief"),
            Some(&Value::String("shared brief".into()))
        );
        assert_eq!(
            codex.get("peer drafts"),
            Some(&serde_json::json!(["claude"]))
        );
    }

    #[test]
    fn renders_prompts_deterministically_preserving_markdown() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut scope = Scope::new(Store::new(dir.path().join("state")), dir.path());
        assert_eq!(
            scope.render_prompt("Reply with exactly ok."),
            "Reply with exactly ok."
        );

        let markdown = "# Heading\n\n- item 1\n- item 2";
        let mut peers = BTreeMap::new();
        peers.insert("codex", "# Codex draft");
        peers.insert("claude", "# Claude draft");
        scope.set("intent", markdown).expect("set intent");
        scope.set("peers", &peers).expect("set peers");

        let first = scope.render_prompt("Review the peers.");
        let second = scope.render_prompt("Review the peers.");
        assert_eq!(first, second);
        assert!(first.contains("# Heading\n\n- item 1\n- item 2\n</binding>"));
        assert!(first.contains("\"claude\": \"# Claude draft\""));
        assert!(first.contains("\"codex\": \"# Codex draft\""));
        assert!(first.ends_with("</scope-inputs>\n\nReview the peers."));
    }

    #[test]
    fn rejects_blank_binding_name() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut scope = Scope::new(Store::new(dir.path().join("state")), dir.path());
        let err = scope.set("   ", &"x").expect_err("blank name");
        assert!(matches!(
            err.kind(),
            WorkflowErrorKind::InvalidBinding { .. }
        ));
        assert_eq!(err.scope(), "root");
    }

    #[test]
    fn nested_review_schema_is_strict_and_compiles_with_output_schema() {
        let json = schema_json_for::<Review>().expect("schema json");
        let doc: Value = serde_json::from_str(&json).expect("parse json");

        assert!(doc.get("$schema").is_none(), "unexpected $schema: {doc}");
        assert!(doc.get("$id").is_none(), "unexpected $id: {doc}");
        assert!(
            doc.get("definitions").is_none() && doc.get("$defs").is_none(),
            "non-recursive nested struct should be inlined: {doc}"
        );
        assert_eq!(doc["type"], "object");
        assert_eq!(doc["additionalProperties"], false);
        assert_eq!(doc["required"], serde_json::json!(["per_draft"]));

        let item = &doc["properties"]["per_draft"]["items"];
        assert_eq!(item["type"], "object");
        assert_eq!(item["additionalProperties"], false);
        assert_eq!(
            item["required"],
            serde_json::json!(["author", "fix", "keep"])
        );

        let compiled = output_schema_for::<Review>().expect("compile OutputSchema");
        let valid = crate::turn::TurnResult {
            output: r#"{"per_draft":[{"author":"codex","keep":["k1"],"fix":[]}]}"#.to_owned(),
            usage: None,
        };
        crate::turn::validate_prepared_result(Some(&compiled), &valid).expect("valid review");

        let unknown_nested = crate::turn::TurnResult {
            output: r#"{"per_draft":[{"author":"codex","keep":[],"fix":[],"extra":1}]}"#.to_owned(),
            usage: None,
        };
        assert!(
            crate::turn::validate_prepared_result(Some(&compiled), &unknown_nested)
                .expect_err("reject unknown nested field")
                .is_invalid_output()
        );

        let missing_required = crate::turn::TurnResult {
            output: r#"{"per_draft":[{"author":"codex","keep":[]}]}"#.to_owned(),
            usage: None,
        };
        assert!(
            crate::turn::validate_prepared_result(Some(&compiled), &missing_required)
                .expect_err("reject missing required field")
                .is_invalid_output()
        );
    }

    #[test]
    fn preserves_serde_default_and_optional_required_list_and_strips_numeric_formats() {
        let json = schema_json_for::<DefaultAndOptional>().expect("schema json");
        let doc: Value = serde_json::from_str(&json).expect("parse json");

        assert_eq!(doc["additionalProperties"], false);
        assert!(
            doc.get("required").is_none() || doc["required"].as_array().is_some_and(Vec::is_empty),
            "default/optional fields should not be forced into required: {doc}"
        );
        assert!(
            doc["properties"]["count"].get("format").is_none(),
            "uint format should be stripped: {doc}"
        );

        let compiled = output_schema_for::<DefaultAndOptional>().expect("compile");

        // `{}` must satisfy OutputSchema and decode via #[serde(default)] + Option.
        let empty = crate::turn::TurnResult {
            output: "{}".to_owned(),
            usage: None,
        };
        crate::turn::validate_prepared_result(Some(&compiled), &empty)
            .expect("empty object valid for default/optional struct");
        let decoded: DefaultAndOptional = serde_json::from_str(&empty.output).expect("decode {}");
        assert_eq!(
            decoded,
            DefaultAndOptional {
                count: 0,
                note: None,
                nested: None,
            }
        );

        let with_nulls = crate::turn::TurnResult {
            output: r#"{"count":2,"note":null,"nested":null}"#.to_owned(),
            usage: None,
        };
        crate::turn::validate_prepared_result(Some(&compiled), &with_nulls).expect("nulls valid");
        let decoded: DefaultAndOptional = serde_json::from_str(&with_nulls.output).expect("decode");
        assert_eq!(
            decoded,
            DefaultAndOptional {
                count: 2,
                note: None,
                nested: None,
            }
        );

        let with_nested = crate::turn::TurnResult {
            output: r#"{"count":1,"note":"hi","nested":{"author":"a","keep":["k"],"fix":[]}}"#
                .to_owned(),
            usage: None,
        };
        crate::turn::validate_prepared_result(Some(&compiled), &with_nested).expect("nested valid");
        let decoded: DefaultAndOptional =
            serde_json::from_str(&with_nested.output).expect("decode");
        assert_eq!(decoded.note.as_deref(), Some("hi"));
        assert_eq!(
            decoded.nested.as_ref().map(|d| d.author.as_str()),
            Some("a")
        );

        // Unknown fields are still rejected by additionalProperties: false.
        let extra = crate::turn::TurnResult {
            output: r#"{"unexpected":true}"#.to_owned(),
            usage: None,
        };
        assert!(
            crate::turn::validate_prepared_result(Some(&compiled), &extra)
                .expect_err("reject unknown field")
                .is_invalid_output()
        );
    }

    #[test]
    fn debug_writer_records_scope_and_binding_values() {
        let dir = tempfile::tempdir().expect("tempdir");
        let log = Arc::new(Mutex::new(Vec::<u8>::new()));
        let mut root = Scope::new(Store::new(dir.path().join("state")), dir.path())
            .with_debug_writer(Arc::clone(&log) as Arc<Mutex<dyn Write + Send>>);
        root.set("brief", "hello").expect("set brief");
        let mut child = root.child("claude");
        child.set("peers", &vec!["codex"]).expect("set peers");

        let text = String::from_utf8(log.lock().expect("lock").clone()).expect("utf8");
        assert!(
            text.contains(r#"[workflow:root] set "brief" = "hello""#),
            "{text}"
        );
        assert!(
            text.contains(r#"[workflow:claude] set "peers" = ["codex"]"#),
            "{text}"
        );
    }

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
    #[serde(deny_unknown_fields)]
    struct RecursiveNode {
        label: String,
        children: Vec<RecursiveNode>,
    }

    #[test]
    fn recursive_schema_rewrites_definitions_to_defs_and_compiles() {
        let json = schema_json_for::<RecursiveNode>().expect("recursive schema");
        let doc: Value = serde_json::from_str(&json).expect("parse");
        assert!(
            doc.get("definitions").is_none(),
            "should rewrite to $defs: {doc}"
        );
        assert!(
            !json.contains("#/definitions/"),
            "should rewrite #/definitions/ refs: {json}"
        );
        let compiled = output_schema_for::<RecursiveNode>().expect("compile recursive");
        let valid = crate::turn::TurnResult {
            output: r#"{"label":"root","children":[{"label":"leaf","children":[]}]}"#.to_owned(),
            usage: None,
        };
        crate::turn::validate_prepared_result(Some(&compiled), &valid)
            .expect("recursive instance valid");
    }
}
