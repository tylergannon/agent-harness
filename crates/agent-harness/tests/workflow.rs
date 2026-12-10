//! Integration tests for `agent_harness::workflow` driving real harness
//! sessions through a scripted Codex subprocess fixture.
#![cfg(unix)]

use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use agent_harness::codex_exec::CodexConfig;
use agent_harness::selection::{Request, Selection};
use agent_harness::session::{
    MODE_PLAN, PLAN_PREFIX, ResumeRequest, RunRecord, SessionErrorKind, SessionRecord, Store,
};
use agent_harness::turn::TurnError;
use agent_harness::workflow::{Route, Scope, TurnCapture, WorkflowErrorKind};
use schemars::JsonSchema;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

/// A scripted `codex` binary supporting `exec --json` (including saving the
/// `--output-schema` file contents) and `archive`, controlled via files in
/// `CODEX_HOME`.
const SCRIPTED_CODEX: &str = r#"#!/bin/sh
set -eu
H="$CODEX_HOME"
printf '%s\n' "$*" >> "$H/calls"

if [ "$1" = "archive" ]; then
    f=$(find "$H/sessions" -name "rollout-*-$2.jsonl" 2>/dev/null | head -n 1 || true)
    if [ -z "$f" ]; then
        printf 'no rollout for %s\n' "$2" >&2
        exit 1
    fi
    mkdir -p "$H/archived_sessions"
    mv "$f" "$H/archived_sessions/"
    printf '%s\n' "$2" >> "$H/archived"
    exit 0
fi

# Capture --output-schema file before the harness deletes its tempfile.
prev=""
for a in "$@"; do
    if [ "$prev" = "--output-schema" ]; then
        cp "$a" "$H/last-schema.json"
    fi
    prev="$a"
done

n=$(wc -l < "$H/calls" | tr -d ' ')
id=$(printf '00000000-0000-4000-8000-%012d' "$n")
prompt=$(cat)
printf '%s' "$prompt" > "$H/prompt-$n.txt"

printf '{"type":"thread.started","thread_id":"%s"}\n' "$id"
d="$H/sessions/2026/12/10"
mkdir -p "$d"
printf '{"turn":%s}\n' "$n" >> "$d/rollout-2026-12-10T00-00-00-$id.jsonl"
printf '{"type":"turn.started"}\n'

mode=$(cat "$H/mode" 2>/dev/null || printf 'ok')
if [ "$mode" = "uncertain" ]; then
    printf 'simulated transport loss\n' >&2
    exit 1
fi

if [ -f "$H/answer-$n" ]; then
    answer=$(cat "$H/answer-$n")
elif [ -f "$H/answer" ]; then
    answer=$(cat "$H/answer")
else
    answer='"ok"'
fi
printf '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":%s}}\n' "$answer"
printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":2,"output_tokens":5,"reasoning_output_tokens":1}}\n'
"#;

struct Lab {
    _dir: tempfile::TempDir,
    root: PathBuf,
    program: PathBuf,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = fs::canonicalize(dir.path()).expect("canonical");
        for sub in ["home", "work", "codex", "state"] {
            fs::create_dir(root.join(sub)).expect("lab dir");
        }
        let program = root.join("scripted-codex");
        fs::write(&program, SCRIPTED_CODEX).expect("write scripted codex");
        fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).expect("chmod");
        Self {
            _dir: dir,
            root,
            program,
        }
    }

    fn codex_home(&self) -> PathBuf {
        self.root.join("codex")
    }

    fn work(&self) -> PathBuf {
        self.root.join("work")
    }

    fn state(&self) -> PathBuf {
        self.root.join("state")
    }

    fn store(&self) -> Store {
        self.store_with_codex_home(self.codex_home())
    }

    fn store_with_codex_home(&self, codex_home: PathBuf) -> Store {
        Store::new(self.state()).with_codex(CodexConfig {
            program: self.program.clone().into_os_string(),
            home: Some(codex_home),
            ..CodexConfig::default()
        })
    }

    fn selection(&self) -> Selection {
        let req = Request {
            provider: "codex".into(),
            model: "gpt-test".into(),
            mode: Some(MODE_PLAN.into()),
            ..Request::default()
        };
        agent_harness::fresh_selection(&self.root.join("home"), &req, "shell").expect("select")
    }

    fn route(&self, name: &str) -> Route {
        Route::plan(name, self.selection()).expect("plan route")
    }

    fn set_answer_json_string(&self, raw_json_literal: &str) {
        fs::write(self.codex_home().join("answer"), raw_json_literal).expect("write answer");
    }

    fn set_answer_text(&self, text: &str) {
        let encoded = serde_json::to_string(text).expect("json string");
        self.set_answer_json_string(&encoded);
    }

    fn set_mode(&self, mode: &str) {
        fs::write(self.codex_home().join("mode"), mode).expect("write mode");
    }

    fn calls(&self) -> String {
        fs::read_to_string(self.codex_home().join("calls")).unwrap_or_default()
    }

    fn archived(&self) -> Vec<String> {
        fs::read_to_string(self.codex_home().join("archived"))
            .unwrap_or_default()
            .lines()
            .map(ToOwned::to_owned)
            .collect()
    }

    fn read_session(&self, id: &str) -> SessionRecord {
        let path = self.state().join("sessions").join(id).join("session.json");
        let text = fs::read_to_string(path).expect("session.json");
        serde_json::from_str(&text).expect("parse session.json")
    }

    fn read_run(&self, run_dir: &Path) -> RunRecord {
        let text = fs::read_to_string(run_dir.join("run.json")).expect("run.json");
        serde_json::from_str(&text).expect("parse run.json")
    }
}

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

#[test]
fn plan_mode_run_prompt_closes_session_and_captures_turn() {
    let lab = Lab::new();
    lab.set_answer_text("ok");
    let captures: Arc<Mutex<Vec<TurnCapture>>> = Arc::new(Mutex::new(Vec::new()));
    let hook_captures = Arc::clone(&captures);

    let store = lab.store();
    let scope = Scope::new(store.clone(), lab.work()).with_turn_hook(Arc::new(move |cap| {
        hook_captures.lock().expect("lock").push(cap.clone());
    }));

    let reply = scope
        .run_prompt(&lab.route("preflight"), "Reply with exactly ok.")
        .expect("run_prompt");
    assert_eq!(reply, "ok");

    let calls = lab.calls();
    assert!(
        calls.contains("--sandbox read-only"),
        "expected plan mode read-only sandbox in calls: {calls}"
    );
    assert!(
        !calls.contains("--output-schema"),
        "unstructured prompt should not pass --output-schema: {calls}"
    );

    let submitted = fs::read_to_string(lab.codex_home().join("prompt-1.txt")).expect("prompt");
    assert_eq!(submitted, format!("{PLAN_PREFIX}Reply with exactly ok."));

    let captured = captures.lock().expect("lock");
    assert_eq!(captured.len(), 1);
    let cap = &captured[0];
    assert_eq!(cap.scope, "root");
    assert_eq!(cap.route, "preflight");
    assert_eq!(cap.provider, "codex");
    assert_eq!(cap.transport, "codex-exec");
    assert_eq!(cap.model, "gpt-test");
    assert_eq!(cap.mode, MODE_PLAN);
    assert_eq!(cap.prompt, "Reply with exactly ok.");
    assert!(cap.schema.is_none());
    assert!(cap.error.is_none());
    assert_eq!(cap.output.as_deref(), Some("\"ok\""));
    assert!(!cap.events.is_empty());

    // Session was closed and archived; resume must report Closed.
    let session = lab.read_session(&cap.session_id);
    assert!(session.closed, "session must be closed after turn");
    assert_eq!(lab.archived().len(), 1);
    let resume_err = store
        .resume(&cap.session_id, &ResumeRequest::default())
        .expect_err("closed session cannot resume");
    assert_eq!(resume_err.kind, SessionErrorKind::Closed);

    let run = lab.read_run(cap.run_dir.as_deref().expect("run dir"));
    assert_eq!(run.prompt, "Reply with exactly ok.");
    assert_eq!(run.mode, MODE_PLAN);
    assert!(run.schema.is_none());
}

#[test]
fn structured_nested_review_compiles_schema_validates_decodes_and_closes() {
    let lab = Lab::new();
    let expected = Review {
        per_draft: vec![DraftReview {
            author: "codex".to_owned(),
            keep: vec!["Preserve no-overwrite publish".to_owned()],
            fix: vec!["Isolate turn workdir from answer key".to_owned()],
        }],
    };
    let expected_json = serde_json::to_string(&expected).expect("serialize expected");
    // Codex agent_message.text holds the JSON text as a JSON string literal.
    lab.set_answer_text(&expected_json);

    let captures: Arc<Mutex<Vec<TurnCapture>>> = Arc::new(Mutex::new(Vec::new()));
    let hook_captures = Arc::clone(&captures);

    let store = lab.store();
    let mut root = Scope::new(store.clone(), lab.work()).with_turn_hook(Arc::new(move |cap| {
        hook_captures.lock().expect("lock").push(cap.clone());
    }));
    root.set("brief", "# Sprint 0010\n\nShared brief.")
        .expect("set brief");

    let mut lane = root.child("claude");
    let mut peers = BTreeMap::new();
    peers.insert("codex", "# Codex Draft\n\nDetails.");
    lane.set("peer drafts", &peers).expect("set peers");

    let review: Review = lane
        .run_structured(&lab.route("claude-critic"), "Review each peer draft.")
        .expect("run_structured");
    assert_eq!(review, expected);

    // Check the exact schema file written for Codex --output-schema.
    let schema_text =
        fs::read_to_string(lab.codex_home().join("last-schema.json")).expect("saved schema");
    let schema_doc: Value = serde_json::from_str(&schema_text).expect("parse schema");
    assert_eq!(schema_doc["type"], "object");
    assert_eq!(schema_doc["additionalProperties"], false);
    assert_eq!(schema_doc["required"], serde_json::json!(["per_draft"]));
    assert_eq!(
        schema_doc["properties"]["per_draft"]["items"]["additionalProperties"],
        false
    );
    assert_eq!(
        schema_doc["properties"]["per_draft"]["items"]["required"],
        serde_json::json!(["author", "fix", "keep"])
    );
    assert!(schema_doc.get("$schema").is_none());
    assert!(schema_doc.get("$id").is_none());

    let captured = captures.lock().expect("lock");
    assert_eq!(captured.len(), 1);
    let cap = &captured[0];
    assert_eq!(cap.scope, "claude");
    assert_eq!(cap.route, "claude-critic");
    assert!(cap.prompt.contains("# Sprint 0010\n\nShared brief."));
    assert!(
        cap.prompt
            .contains("\"codex\": \"# Codex Draft\\n\\nDetails.\"")
    );
    assert!(cap.schema.is_some());

    let session = lab.read_session(&cap.session_id);
    assert!(session.closed);
    assert_eq!(lab.archived().len(), 1);

    let run = lab.read_run(cap.run_dir.as_deref().expect("run dir"));
    assert!(run.schema.is_some());
}

#[test]
fn invalid_structured_output_fails_with_context_and_still_closes_session() {
    let lab = Lab::new();
    // Violates additionalProperties: false on nested DraftReview.
    lab.set_answer_text(r#"{"per_draft":[{"author":"codex","keep":[],"fix":[],"extra":1}]}"#);

    let captures: Arc<Mutex<Vec<TurnCapture>>> = Arc::new(Mutex::new(Vec::new()));
    let hook_captures = Arc::clone(&captures);

    let store = lab.store();
    let scope = Scope::new(store.clone(), lab.work())
        .with_turn_hook(Arc::new(move |cap| {
            hook_captures.lock().expect("lock").push(cap.clone());
        }))
        .child("codex");

    let err = scope
        .run_structured::<Review>(&lab.route("codex-critic"), "Critique.")
        .expect_err("invalid nested field must fail");

    assert_eq!(err.scope(), "codex");
    assert_eq!(err.route(), Some("codex-critic"));
    let session_id = err.session_id().expect("session id").to_owned();
    assert!(err.run_dir().is_some());
    assert!(
        matches!(
            err.kind(),
            WorkflowErrorKind::Turn {
                source: TurnError::InvalidOutput { .. },
                close_error: None,
                ..
            }
        ),
        "unexpected error: {err:?}"
    );
    let display = err.to_string();
    assert!(display.contains("codex"), "{display}");
    assert!(display.contains("codex-critic"), "{display}");

    // Session MUST be closed and archived even though output validation failed.
    let session = lab.read_session(&session_id);
    assert!(session.closed, "session must be closed on InvalidOutput");
    assert_eq!(lab.archived().len(), 1);
    let resume_err = store
        .resume(&session_id, &ResumeRequest::default())
        .expect_err("closed");
    assert_eq!(resume_err.kind, SessionErrorKind::Closed);

    let captured = captures.lock().expect("lock");
    assert_eq!(captured.len(), 1);
    assert!(captured[0].error.is_some());
}

#[test]
fn transport_failure_fails_with_context_and_still_closes_session() {
    let lab = Lab::new();
    lab.set_mode("uncertain");

    let store = lab.store();
    let scope = Scope::new(store.clone(), lab.work()).child("editor");

    let err = scope
        .run_structured::<Review>(&lab.route("editor-route"), "Synthesize.")
        .expect_err("transport loss must fail");

    assert_eq!(err.scope(), "editor");
    assert_eq!(err.route(), Some("editor-route"));
    let session_id = err.session_id().expect("session id").to_owned();
    assert!(
        matches!(
            err.kind(),
            WorkflowErrorKind::Turn {
                source: TurnError::DeliveryUncertain { .. },
                close_error: None,
                ..
            }
        ),
        "unexpected error: {err:?}"
    );

    let session = lab.read_session(&session_id);
    assert!(session.closed, "session must be closed on transport error");
    assert_eq!(lab.archived().len(), 1);
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct RejectForbidden(String);

impl JsonSchema for RejectForbidden {
    fn schema_name() -> String {
        "RejectForbidden".to_owned()
    }

    fn json_schema(generator: &mut schemars::r#gen::SchemaGenerator) -> schemars::schema::Schema {
        String::json_schema(generator)
    }
}

impl<'de> Deserialize<'de> for RejectForbidden {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        if value == "forbidden" {
            return Err(serde::de::Error::custom("token is forbidden"));
        }
        Ok(Self(value))
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct TokenEnvelope {
    token: RejectForbidden,
}

#[test]
fn decode_failure_after_schema_validation_still_closes_session() {
    let lab = Lab::new();
    lab.set_answer_text(r#"{"token":"allowed"}"#);
    let store = lab.store();
    let scope = Scope::new(store.clone(), lab.work()).child("decode-lane");
    let ok = scope
        .run_structured::<TokenEnvelope>(&lab.route("decode-route"), "Return token.")
        .expect("allowed token decodes");
    assert_eq!(ok.token.0, "allowed");

    lab.set_answer_text(r#"{"token":"forbidden"}"#);
    let err = scope
        .run_structured::<TokenEnvelope>(&lab.route("decode-route"), "Return token.")
        .expect_err("custom deserializer must reject forbidden token");

    let session_id = err.session_id().expect("session id").to_owned();
    assert!(
        matches!(
            err.kind(),
            WorkflowErrorKind::Decode {
                close_error: None,
                ..
            }
        ),
        "expected Decode error, got {err:?}"
    );
    assert!(err.to_string().contains("token is forbidden"), "{err}");

    let session = lab.read_session(&session_id);
    assert!(session.closed, "session must be closed on decode error");
    assert_eq!(lab.archived().len(), 2);
}

#[test]
fn parallel_child_scopes_isolate_peer_drafts_and_run_fresh_sessions() {
    let lab = Lab::new();
    let codex_home_a = lab.root.join("codex-a");
    let codex_home_b = lab.root.join("codex-b");
    fs::create_dir(&codex_home_a).expect("dir a");
    fs::create_dir(&codex_home_b).expect("dir b");

    let review_a = Review {
        per_draft: vec![DraftReview {
            author: "codex".to_owned(),
            keep: vec!["A keeps codex".to_owned()],
            fix: vec![],
        }],
    };
    let review_b = Review {
        per_draft: vec![DraftReview {
            author: "claude".to_owned(),
            keep: vec!["B keeps claude".to_owned()],
            fix: vec![],
        }],
    };
    fs::write(
        codex_home_a.join("answer"),
        serde_json::to_string(&serde_json::to_string(&review_a).expect("json")).expect("str"),
    )
    .expect("answer a");
    fs::write(
        codex_home_b.join("answer"),
        serde_json::to_string(&serde_json::to_string(&review_b).expect("json")).expect("str"),
    )
    .expect("answer b");

    let captures: Arc<Mutex<Vec<TurnCapture>>> = Arc::new(Mutex::new(Vec::new()));
    let hook_a = Arc::clone(&captures);
    let hook_b = Arc::clone(&captures);

    let mut root_a = Scope::new(lab.store_with_codex_home(codex_home_a), lab.work())
        .with_turn_hook(Arc::new(move |cap| {
            hook_a.lock().expect("lock").push(cap.clone());
        }));
    root_a
        .set("brief", "# Shared Brief\n\nCommon goal.")
        .expect("brief");

    let mut root_b = Scope::new(lab.store_with_codex_home(codex_home_b), lab.work())
        .with_turn_hook(Arc::new(move |cap| {
            hook_b.lock().expect("lock").push(cap.clone());
        }));
    root_b
        .set("brief", "# Shared Brief\n\nCommon goal.")
        .expect("brief");

    let route_claude = lab.route("claude");
    let route_codex = lab.route("codex");

    let (res_claude, res_codex) = std::thread::scope(|s| {
        let h1 = s.spawn(|| {
            let mut lane = root_a.child("claude");
            let mut peers = BTreeMap::new();
            peers.insert("codex", "PEER_MARKER_CODEX_ONLY");
            lane.set("peer drafts", &peers).expect("set claude peers");
            lane.run_structured::<Review>(&route_claude, "Critique peer drafts.")
        });
        let h2 = s.spawn(|| {
            let mut lane = root_b.child("codex");
            let mut peers = BTreeMap::new();
            peers.insert("claude", "PEER_MARKER_CLAUDE_ONLY");
            lane.set("peer drafts", &peers).expect("set codex peers");
            lane.run_structured::<Review>(&route_codex, "Critique peer drafts.")
        });
        (
            h1.join().expect("join claude"),
            h2.join().expect("join codex"),
        )
    });

    assert_eq!(res_claude.expect("claude review"), review_a);
    assert_eq!(res_codex.expect("codex review"), review_b);
    assert!(root_a.get("peer drafts").is_none());
    assert!(root_b.get("peer drafts").is_none());

    let captured = captures.lock().expect("lock");
    assert_eq!(captured.len(), 2);
    assert_ne!(captured[0].session_id, captured[1].session_id);

    let claude_cap = captured
        .iter()
        .find(|c| c.scope == "claude")
        .expect("claude capture");
    let codex_cap = captured
        .iter()
        .find(|c| c.scope == "codex")
        .expect("codex capture");

    assert!(claude_cap.prompt.contains("# Shared Brief\n\nCommon goal."));
    assert!(claude_cap.prompt.contains("PEER_MARKER_CODEX_ONLY"));
    assert!(!claude_cap.prompt.contains("PEER_MARKER_CLAUDE_ONLY"));

    assert!(codex_cap.prompt.contains("# Shared Brief\n\nCommon goal."));
    assert!(codex_cap.prompt.contains("PEER_MARKER_CLAUDE_ONLY"));
    assert!(!codex_cap.prompt.contains("PEER_MARKER_CODEX_ONLY"));

    assert!(lab.read_session(&claude_cap.session_id).closed);
    assert!(lab.read_session(&codex_cap.session_id).closed);
}

#[test]
fn invalid_mode_and_plan_harness_args_rejected_before_session_creation() {
    let lab = Lab::new();
    let store = lab.store();

    let bad_mode_scope = Scope::new(store.clone(), lab.work()).with_mode("bogus");
    let err = bad_mode_scope
        .run_prompt(&lab.route("bad"), "hello")
        .expect_err("bogus mode rejected");
    assert!(
        matches!(err.kind(), WorkflowErrorKind::Selection { .. }),
        "{err:?}"
    );

    let mut sel_with_args = lab.selection();
    sel_with_args.harness_args = vec!["--extra".to_owned()];
    let route_with_args = Route::new("with-args", sel_with_args);
    let plan_scope = Scope::new(store, lab.work());
    let err = plan_scope
        .run_prompt(&route_with_args, "hello")
        .expect_err("harness_args rejected in plan mode");
    assert!(
        matches!(err.kind(), WorkflowErrorKind::Selection { .. }),
        "{err:?}"
    );

    assert!(
        !lab.state().join("sessions").exists(),
        "no session directory should be created when selection is rejected"
    );
    assert!(lab.calls().is_empty(), "native CLI should not be invoked");
}

#[test]
fn debug_tracing_emits_scope_bindings_results_and_errors() {
    let lab = Lab::new();
    let log = Arc::new(Mutex::new(Vec::<u8>::new()));
    let mut root = Scope::new(lab.store(), lab.work())
        .with_debug_writer(Arc::clone(&log) as Arc<Mutex<dyn Write + Send>>);
    root.set("brief", "debug brief").expect("set brief");

    lab.set_answer_text("pong");
    let reply = root
        .run_prompt(&lab.route("ping"), "Say pong.")
        .expect("run_prompt");
    assert_eq!(reply, "pong");

    let mut child = root.child("critic-a");
    child.set("target", &"codex").expect("set target");
    lab.set_answer_text(r#"{"per_draft":"not-an-array"}"#);
    let _ = child
        .run_structured::<Review>(&lab.route("critic-route"), "Review.")
        .expect_err("invalid review");

    let trace = String::from_utf8(log.lock().expect("lock").clone()).expect("utf8");
    assert!(
        trace.contains(r#"[workflow:root] set "brief" = "debug brief""#),
        "{trace}"
    );
    assert!(
        trace.contains(r#"[workflow:root] run_prompt(ping) ok: "pong""#),
        "{trace}"
    );
    assert!(
        trace.contains(r#"[workflow:critic-a] set "target" = "codex""#),
        "{trace}"
    );
    assert!(
        trace.contains("[workflow:critic-a] turn(critic-route) error:"),
        "{trace}"
    );
}
