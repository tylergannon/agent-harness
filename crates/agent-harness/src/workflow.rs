//! Minimal scope-based workflow API for running typed model turns.
//!
//! A [`Scope`] carries named Serde bindings, a harness [`Store`], and a target
//! working directory. Child scopes inherit their parent's bindings at creation
//! while keeping subsequent writes local. Each [`Scope::run_structured`] call
//! derives the response JSON Schema from the target Rust type with Schemars,
//! renders visible bindings deterministically ahead of the prompt, executes a
//! fresh turn via the harness's session and schema APIs, decodes the
//! validated JSON answer, and closes the session on both success and failure.
//! [`Scope::fan_out`] runs independent child scopes in parallel.

use std::collections::BTreeMap;
use std::fmt;
use std::path::PathBuf;
use std::time::Duration;

use schemars::JsonSchema;
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::selection::Selection;
use crate::session::{Progress, SessionError, Store};
use crate::turn::{CancelToken, OutputSchema};

mod fan_out;

pub use fan_out::FanOut;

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

/// Named Serde bindings and harness context for fresh model turns.
#[derive(Debug, Clone)]
pub struct Scope {
    name: String,
    store: Store,
    workdir: PathBuf,
    debug: bool,
    bindings: BTreeMap<String, serde_json::Value>,
    cancel: CancelToken,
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
            cancel: CancelToken::new(),
        }
    }

    /// Creates a child scope that inherits the parent's current bindings.
    ///
    /// Changes made in the child do not affect the parent or sibling scopes.
    /// The child shares the parent's cancellation.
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
            cancel: self.cancel.clone(),
        }
    }

    /// Whether an enclosing [`Scope::fan_out`] has stopped this scope's work.
    ///
    /// Turns started from a cancelled scope fail without opening a session,
    /// and a running turn is interrupted. Long-running Rust callbacks can
    /// check this to stop early.
    pub fn is_cancelled(&self) -> bool {
        self.cancel.is_cancelled()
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

    /// Runs one fresh turn on `route`, validating and decoding `T`.
    ///
    /// The orchestration program controls access through the resolved
    /// [`Selection`]. Access defaults to full. Only the caller can select
    /// read-only access, directly or through a role or configuration.
    /// Planning, review, and structured output never change access. After
    /// [`Selection::check_native`] succeeds, the session receives the original
    /// selection, including its native arguments.
    ///
    /// Visible bindings are rendered deterministically ahead of `prompt`. The
    /// JSON Schema is derived from `T` using Schemars and validated through
    /// [`OutputSchema`]. The underlying harness session is closed on both
    /// success and failure. A cancelled scope fails before opening a session.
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

        route
            .check_native()
            .map_err(|e| Error::msg(format!("workflow {}: invalid route: {e}", self.name)))?;

        let rendered = self.render_prompt(prompt);
        if self.debug {
            eprintln!(
                "[workflow:{}] run_structured route={}/{} bindings={} prompt_bytes={}",
                self.name,
                route.provider,
                route.model,
                self.bindings.len(),
                rendered.len()
            );
        }

        if self.is_cancelled() {
            return Err(Error::msg(format!("workflow {}: cancelled", self.name)));
        }
        let session = self
            .store
            .start(route, &self.workdir)
            .map_err(|e| Error::msg(format!("workflow {}: start session: {e}", self.name)))?;
        let session_id = session.id().to_owned();
        let mut observe = |_progress: Progress<'_>| Ok(());
        let report =
            session.run_turn_with_schema(&rendered, Some(&schema), &mut observe, &self.cancel);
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

    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    use fake_app_server::{Daemon, Start};
    use serde::Deserialize;

    use crate::app_server::AppServerConfig;
    use crate::codex_exec::CodexConfig;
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

    fn app_server_route(cfg: &UserConfig, access: Option<&str>) -> Selection {
        let req = Request {
            provider: "codex-app-server".to_owned(),
            model: "sol".to_owned(),
            access: access.map(str::to_owned),
            ..Default::default()
        };
        let path = PathBuf::from("/tmp/config.json");
        let sel = selection::resolve(&req, cfg, "shell", &path).expect("resolve route");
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
    fn run_structured_preserves_native_arguments_and_checks_reserved_options() {
        let dir = tempfile::tempdir().expect("tempdir");
        let home = dir.path();
        let state_dir = home.join("state");
        let store = Store::new(&state_dir).with_codex(CodexConfig {
            program: concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../agent-cli/tests/fixtures/codex"
            )
            .into(),
            home: Some(home.to_owned()),
            ..Default::default()
        });
        let scope = Scope::new(store, home, false);
        let cfg = UserConfig::starter();
        let route = |args: &str| {
            let req = Request {
                provider: "codex".into(),
                harness_args: Some(args.into()),
                ..Default::default()
            };
            selection::resolve(&req, &cfg, "shell", &home.join("config.json")).expect("resolve")
        };

        let err = scope
            .run_structured::<Verdict>(&route("--sandbox=read-only"), "Return your verdict.")
            .expect_err("reserved option");
        assert!(
            err.to_string()
                .contains("overrides a setting the session owns"),
            "{err}"
        );
        assert!(!state_dir.join("sessions").exists());

        let answer = r#"{"summary":"ok","items":[]}"#;
        fs::write(
            home.join("answer"),
            serde_json::to_string(answer).expect("encode answer"),
        )
        .expect("write answer");
        scope
            .run_structured::<Verdict>(&route("--profile=review"), "Return your verdict.")
            .expect("valid native argument");
        let calls = fs::read_to_string(home.join("calls")).expect("Codex calls");
        assert!(calls.contains("--profile=review"), "{calls}");
    }

    #[test]
    fn run_structured_honors_configured_access_and_explicit_overrides() {
        let cfg = UserConfig {
            access: "workspace".into(),
            ..UserConfig::starter()
        };
        for (access, sandbox) in [
            (None, "workspace-write"),
            (Some("full"), "danger-full-access"),
            (Some("read-only"), "read-only"),
        ] {
            let daemon = Daemon::new(false);
            daemon.fake.world().answer = r#"{"summary":"ok","items":[]}"#.to_owned();
            let (scope, _) = fake_scope(&daemon);
            let route = app_server_route(&cfg, access);
            scope
                .run_structured::<Verdict>(&route, "Return your verdict.")
                .expect("structured turn");
            assert_eq!(daemon.fake.calls("thread/start")[0]["sandbox"], sandbox);
        }
    }

    #[test]
    fn run_structured_defaults_to_full_access_decodes_and_closes_session() {
        let daemon = Daemon::new(false);
        daemon.fake.world().answer =
            r#"{"summary":"looks good","items":["keep tests"]}"#.to_owned();
        let (mut scope, state_dir) = fake_scope(&daemon);
        scope.set("intent", &"Ship Sprint 11").expect("set intent");

        let route = app_server_route(&UserConfig::starter(), None);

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
        assert_eq!(thread_start.2["sandbox"], "danger-full-access");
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
        let route = app_server_route(&UserConfig::starter(), None);

        let err = scope
            .run_structured::<Verdict>(&route, "Return your verdict.")
            .expect_err("schema mismatch must fail");
        assert!(err.to_string().contains("invalid agent output"), "{err}");

        let record = single_session_record(&state_dir);
        assert!(record.closed, "session must be closed on failure");
        assert_eq!(daemon.fake.count("thread/archive"), 1);
    }

    #[test]
    fn fan_out_interrupts_a_nested_turn_and_leaves_other_work_usable() {
        let daemon = Daemon::new(false);
        daemon.fake.world().answer = r#"{"summary":"ok","items":[]}"#.to_owned();
        daemon.fake.world().starts.push_back(Start::Hold);
        let fake = &daemon.fake;
        let (cx, state_dir) = fake_scope(&daemon);
        let route = app_server_route(&UserConfig::starter(), None);
        let sessions = || -> Vec<SessionRecord> {
            fs::read_dir(state_dir.join("sessions"))
                .expect("sessions")
                .map(|e| {
                    let path = e.expect("entry").path().join("session.json");
                    serde_json::from_slice(&fs::read(path).expect("read")).expect("decode")
                })
                .collect()
        };

        let unrelated = cx.fan_out("unrelated", [()]).run(|unrelated, ()| {
            // The race runs on an owned thread, so a missed interrupt fails
            // the bounded wait below instead of hanging a join.
            let nested_exited = Arc::new(AtomicBool::new(false));
            let race = std::thread::spawn({
                let (cx, route, fake) = (cx.clone(), route.clone(), fake.clone());
                let nested_exited = Arc::clone(&nested_exited);
                move || {
                    cx.fan_out("race", ["nested", "sibling"])
                        .until(|done: &[Result<&str, Error>]| done.iter().any(|r| r.is_ok()))
                        .run(|cx, which| {
                            if which == "sibling" {
                                fake.wait("held turn", |w| w.threads.values().any(|t| t.active));
                                return Ok(which);
                            }
                            let inner = cx
                                .fan_out("inner", [()])
                                .run(|cx, ()| cx.run_structured::<Verdict>(&route, "Hold."));
                            nested_exited.store(true, Ordering::SeqCst);
                            Err(Error::msg(format!("nested returned {}", inner.len())))
                        })
                }
            });
            fake.wait("turn/interrupt", |w| {
                w.log.iter().any(|(_, m, _)| m == "turn/interrupt")
            });
            let raced = race.join().expect("race");

            // When the winning group returns, the held turn was interrupted,
            // its session archived and closed, and its worker joined.
            assert!(matches!(raced.as_slice(), [Ok("sibling")]), "{raced:?}");
            assert!(nested_exited.load(Ordering::SeqCst), "nested worker joined");
            let held = fake.calls("turn/start")[0]["threadId"].clone();
            let interrupts = fake.calls("turn/interrupt");
            assert_eq!(interrupts.len(), 1);
            assert_eq!(interrupts[0]["threadId"], held);
            let archives = fake.calls("thread/archive");
            assert_eq!(archives.len(), 1);
            assert_eq!(archives[0]["threadId"], held);
            assert!(
                single_session_record(&state_dir).closed,
                "held session closed"
            );

            assert!(!unrelated.is_cancelled());
            unrelated.run_structured::<Verdict>(&route, "Unrelated.")
        });
        assert!(matches!(unrelated.as_slice(), [Ok(_)]), "{unrelated:?}");

        // The parent is still usable after the group stopped.
        assert!(!cx.is_cancelled());
        cx.run_structured::<Verdict>(&route, "After.")
            .expect("parent turn");

        // Every session was archived and closed.
        assert_eq!(fake.count("thread/archive"), 3);
        let records = sessions();
        assert_eq!(records.len(), 3);
        assert!(records.iter().all(|r| r.closed));
    }
}
