//! Minimal scope-based workflow API for running typed plan-mode model turns.
//!
//! A [`Scope`] carries named Serde bindings, a harness [`Store`], and a target
//! working directory. Child scopes inherit their parent's bindings at creation
//! while keeping subsequent writes local. Each [`Scope::run_structured`] call
//! derives the response JSON Schema from the target Rust type with Schemars,
//! renders visible bindings deterministically ahead of the prompt, executes a
//! fresh plan-mode turn via the harness's session and schema APIs, decodes the
//! validated JSON answer, and closes the session on both success and failure.

use std::collections::BTreeMap;
use std::fmt;
use std::path::PathBuf;
use std::time::Duration;

use schemars::JsonSchema;
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::selection::{Access, Selection};
use crate::session::{Progress, SessionError, Store};
use crate::turn::{CancelToken, OutputSchema};

const CLOSE_TIMEOUT: Duration = Duration::from_secs(30);
const DEBUG_PREVIEW_CHARS: usize = 160;

/// Why a workflow operation failed.
#[derive(Debug)]
pub struct Error(String);

impl Error {
    fn msg(message: impl Into<String>) -> Self {
        Self(message.into())
    }

    fn attach_close(mut self, close_err: &SessionError) -> Self {
        self.0.push_str(&format!("; close session: {close_err}"));
        self
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

/// Named Serde bindings and harness context for fresh plan-mode model turns.
#[derive(Debug, Clone)]
pub struct Scope {
    name: String,
    store: Store,
    workdir: PathBuf,
    debug: bool,
    bindings: BTreeMap<String, serde_json::Value>,
}

impl Scope {
    /// Creates a root workflow scope targeting `workdir` with session state in `store`.
    pub fn new(store: Store, workdir: impl Into<PathBuf>, debug: bool) -> Self {
        Self {
            name: "root".to_owned(),
            store,
            workdir: workdir.into(),
            debug,
            bindings: BTreeMap::new(),
        }
    }

    /// Creates a child scope that inherits the parent's current bindings.
    ///
    /// Changes made in the child do not affect the parent or sibling scopes.
    pub fn child(&self, name: impl Into<String>) -> Self {
        let label = name.into();
        let trimmed = label.trim();
        let full_name = if trimmed.is_empty() {
            self.name.clone()
        } else {
            format!("{}/{trimmed}", self.name)
        };
        Self {
            name: full_name,
            store: self.store.clone(),
            workdir: self.workdir.clone(),
            debug: self.debug,
            bindings: self.bindings.clone(),
        }
    }

    /// Binds a Serde-serializable value under `name` in this scope.
    pub fn set<T: Serialize>(&mut self, name: impl Into<String>, value: &T) -> Result<(), Error> {
        let name = name.into();
        if name.trim().is_empty() {
            return Err(Error::msg(format!(
                "workflow {}: binding name must not be empty",
                self.name
            )));
        }
        let mut encoded = serde_json::to_value(value).map_err(|e| {
            Error::msg(format!(
                "workflow {}: encode binding {:?}: {e}",
                self.name, name
            ))
        })?;
        encoded.sort_all_objects();
        if self.debug {
            eprintln!(
                "[workflow:{}] set {} = {}",
                self.name,
                name,
                preview_value(&encoded)
            );
        }
        self.bindings.insert(name, encoded);
        Ok(())
    }

    /// Runs one fresh plan-mode turn on `route`, validating and decoding `T`.
    ///
    /// Visible bindings are rendered deterministically ahead of `prompt`. The
    /// JSON Schema is derived from `T` using Schemars and validated through
    /// [`OutputSchema`]. The underlying harness session is closed on both
    /// success and failure.
    pub fn run_structured<T: DeserializeOwned + JsonSchema>(
        &self,
        route: &Selection,
        prompt: &str,
    ) -> Result<T, Error> {
        let schema_doc = schemars::generate::SchemaSettings::draft07()
            .into_generator()
            .into_root_schema_for::<T>();
        let schema_json = serde_json::to_string(&schema_doc).map_err(|e| {
            Error::msg(format!(
                "workflow {}: serialize output schema: {e}",
                self.name
            ))
        })?;
        let schema = OutputSchema::parse(&schema_json).map_err(|e| {
            Error::msg(format!(
                "workflow {}: invalid output schema: {e}",
                self.name
            ))
        })?;

        if !route.harness_args.is_empty() {
            return Err(Error::msg(format!(
                "workflow {}: plan mode does not allow harness arguments",
                self.name
            )));
        }
        let mut plan_route = route.clone();
        plan_route.access = Access::ReadOnly;
        plan_route.access_source = format!("workflow {}", self.name);
        plan_route.check_native().map_err(|e| {
            Error::msg(format!(
                "workflow {}: invalid plan-mode route: {e}",
                self.name
            ))
        })?;

        let rendered = self.render_prompt(prompt);
        if self.debug {
            eprintln!(
                "[workflow:{}] run_structured route={}/{} bindings={} prompt_bytes={}",
                self.name,
                plan_route.provider,
                plan_route.model,
                self.bindings.len(),
                rendered.len()
            );
        }

        let session = self
            .store
            .start(&plan_route, &self.workdir)
            .map_err(|e| Error::msg(format!("workflow {}: start session: {e}", self.name)))?;
        let session_id = session.id().to_owned();
        let cancel = CancelToken::new();
        let mut observe = |_progress: Progress<'_>| Ok(());
        let report = session.run_turn_with_schema(&rendered, Some(&schema), &mut observe, &cancel);
        let close_result = self.store.close(&session_id, CLOSE_TIMEOUT);

        let outcome = match report.result {
            Ok(turn) => serde_json::from_str::<T>(&turn.output).map_err(|e| {
                Error::msg(format!(
                    "workflow {}: decode structured response: {e}",
                    self.name
                ))
            }),
            Err(err) => Err(Error::msg(format!(
                "workflow {}: turn failed: {err}",
                self.name
            ))),
        };

        let result = match (outcome, close_result) {
            (Ok(value), Ok(_)) => Ok(value),
            (Ok(_), Err(close_err)) => Err(Error::msg(format!(
                "workflow {}: close session {session_id}: {close_err}",
                self.name
            ))),
            (Err(primary), Ok(_)) => Err(primary),
            (Err(primary), Err(close_err)) => Err(primary.attach_close(&close_err)),
        };

        if self.debug {
            match &result {
                Ok(_) => eprintln!("[workflow:{}] ok session={session_id}", self.name),
                Err(err) => eprintln!("[workflow:{}] err session={session_id}: {err}", self.name),
            }
        }
        result
    }

    fn render_prompt(&self, prompt: &str) -> String {
        if self.bindings.is_empty() {
            return prompt.to_owned();
        }
        let mut out = String::from("# Inputs\n");
        for (name, value) in &self.bindings {
            out.push_str("\n## ");
            out.push_str(name);
            out.push_str("\n\n");
            match value {
                serde_json::Value::String(text) => {
                    out.push_str(text);
                    if !text.ends_with('\n') {
                        out.push('\n');
                    }
                }
                other => {
                    let pretty =
                        serde_json::to_string_pretty(other).unwrap_or_else(|_| other.to_string());
                    out.push_str("```json\n");
                    out.push_str(&pretty);
                    out.push_str("\n```\n");
                }
            }
        }
        out.push_str("\n# Task\n\n");
        out.push_str(prompt);
        out
    }
}

fn preview_value(value: &serde_json::Value) -> String {
    let text = value.to_string();
    let mut chars = text.chars();
    let preview: String = chars.by_ref().take(DEBUG_PREVIEW_CHARS).collect();
    if chars.next().is_some() {
        format!("{preview}...")
    } else {
        preview
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use std::fs;
    use std::path::Path;

    use fake_app_server::Daemon;
    use serde::Deserialize;

    use crate::app_server::AppServerConfig;
    use crate::config::UserConfig;
    use crate::selection::{self, Request};
    use crate::session::SessionRecord;

    #[derive(Debug, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
    #[serde(deny_unknown_fields)]
    struct Verdict {
        summary: String,
        items: Vec<String>,
    }

    fn assert_send_sync<T: Send + Sync>() {}

    fn app_server_route() -> Selection {
        let cfg = UserConfig::starter();
        let req = Request {
            provider: "codex-app-server".to_owned(),
            model: "sol".to_owned(),
            access: Some("read-only".to_owned()),
            ..Default::default()
        };
        let path = PathBuf::from("/tmp/config.json");
        let sel = selection::resolve(&req, &cfg, "shell", &path).expect("resolve route");
        sel.check_native().expect("native preflight");
        sel
    }

    fn fake_scope(daemon: &Daemon) -> (Scope, PathBuf) {
        let state_dir = daemon.scratch.0.join("state");
        let workdir = daemon.scratch.0.join("work");
        fs::create_dir_all(&workdir).expect("create workdir");
        let store = Store::new(&state_dir).with_app_server(AppServerConfig {
            program: daemon.program.clone().into_os_string(),
            home: None,
            pass_env: Vec::new(),
        });
        (Scope::new(store, workdir, false), state_dir)
    }

    fn single_session_record(state_dir: &Path) -> SessionRecord {
        let sessions_dir = state_dir.join("sessions");
        let mut entries: Vec<_> = fs::read_dir(&sessions_dir)
            .expect("read sessions dir")
            .map(|e| e.expect("dir entry").path())
            .collect();
        assert_eq!(entries.len(), 1, "expected exactly one session");
        let bytes = fs::read(entries.pop().expect("entry").join("session.json"))
            .expect("read session.json");
        serde_json::from_slice(&bytes).expect("decode session.json")
    }

    #[test]
    fn scope_inheritance_isolation_and_deterministic_render() {
        assert_send_sync::<Scope>();
        assert_send_sync::<Error>();

        let dir = tempfile::tempdir().expect("tempdir");
        let mut root = Scope::new(Store::new(dir.path()), dir.path(), false);
        assert_eq!(root.render_prompt("Do the thing."), "Do the thing.");

        root.set("zeta", &"second").expect("set zeta");
        root.set("alpha", &vec!["one", "two"]).expect("set alpha");

        let mut child = root.child("codex");
        child.set("alpha", &"overridden").expect("override alpha");
        let mut nested = serde_json::Map::new();
        nested.insert("b".to_owned(), serde_json::json!(2));
        nested.insert("a".to_owned(), serde_json::json!(1));
        child
            .set("beta", &serde_json::Value::Object(nested))
            .expect("set beta");

        let root_rendered = root.render_prompt("Review.");
        assert_eq!(
            root_rendered,
            "# Inputs\n\n## alpha\n\n```json\n[\n  \"one\",\n  \"two\"\n]\n```\n\n## zeta\n\nsecond\n\n# Task\n\nReview."
        );

        let child_rendered = child.render_prompt("Review.");
        assert_eq!(
            child_rendered,
            "# Inputs\n\n## alpha\n\noverridden\n\n## beta\n\n```json\n{\n  \"a\": 1,\n  \"b\": 2\n}\n```\n\n## zeta\n\nsecond\n\n# Task\n\nReview."
        );
        // Repeated rendering is byte-for-byte identical.
        assert_eq!(child.render_prompt("Review."), child_rendered);
    }

    #[test]
    fn rejects_blank_binding_name() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut scope = Scope::new(Store::new(dir.path()), dir.path(), false);
        let err = scope.set("   ", &"x").expect_err("blank name");
        assert!(err.to_string().contains("must not be empty"));
    }

    #[test]
    fn run_structured_rejects_harness_args_in_plan_mode() {
        let dir = tempfile::tempdir().expect("tempdir");
        let state_dir = dir.path().join("state");
        let scope = Scope::new(Store::new(&state_dir), dir.path(), false);
        let mut route = app_server_route();
        route.harness_args = vec!["--dangerously-bypass-approvals-and-sandbox".to_owned()];

        let err = scope
            .run_structured::<Verdict>(&route, "Return your verdict.")
            .expect_err("harness args must be rejected in plan mode");
        assert!(err.to_string().contains("harness arguments"), "{err}");
        assert!(!state_dir.join("sessions").exists());
    }

    #[test]
    fn run_structured_executes_plan_turn_decodes_and_closes_session() {
        let daemon = Daemon::new(false);
        daemon.fake.world().answer =
            r#"{"summary":"looks good","items":["keep tests"]}"#.to_owned();
        let (mut scope, state_dir) = fake_scope(&daemon);
        scope.set("intent", &"Ship Sprint 11").expect("set intent");

        let mut route = app_server_route();
        // Verify workflow requests read-only even if the caller passed full.
        route.access = Access::Full;

        let verdict: Verdict = scope
            .child("critic")
            .run_structured(&route, "Return your verdict.")
            .expect("structured turn");
        assert_eq!(
            verdict,
            Verdict {
                summary: "looks good".to_owned(),
                items: vec!["keep tests".to_owned()],
            }
        );

        let record = single_session_record(&state_dir);
        assert!(record.closed, "session must be closed on success");
        assert_eq!(daemon.fake.count("thread/archive"), 1);

        let world = daemon.fake.world();
        let thread_start = world
            .log
            .iter()
            .find(|(_, method, _)| method == "thread/start")
            .expect("thread/start logged");
        assert_eq!(thread_start.2["sandbox"], "read-only");
        assert_eq!(thread_start.2["approvalPolicy"], "never");
        let turn_start = world
            .log
            .iter()
            .find(|(_, method, _)| method == "turn/start")
            .expect("turn/start logged");
        let prompt = turn_start.2["input"][0]["text"].as_str().expect("prompt");
        assert!(prompt.contains("## intent\n\nShip Sprint 11"));
        assert!(prompt.contains("# Task\n\nReturn your verdict."));
        assert_eq!(
            turn_start.2["outputSchema"]["$schema"],
            "http://json-schema.org/draft-07/schema#"
        );
        assert_eq!(turn_start.2["outputSchema"]["type"], "object");
        assert_eq!(
            turn_start.2["outputSchema"]["additionalProperties"],
            serde_json::Value::Bool(false)
        );
    }

    #[test]
    fn run_structured_closes_session_on_invalid_output() {
        let daemon = Daemon::new(false);
        daemon.fake.world().answer = r#"{"summary":"missing items"}"#.to_owned();
        let (scope, state_dir) = fake_scope(&daemon);
        let route = app_server_route();

        let err = scope
            .run_structured::<Verdict>(&route, "Return your verdict.")
            .expect_err("schema mismatch must fail");
        assert!(err.to_string().contains("invalid agent output"), "{err}");

        let record = single_session_record(&state_dir);
        assert!(record.closed, "session must be closed on failure");
        assert_eq!(daemon.fake.count("thread/archive"), 1);
    }
}
