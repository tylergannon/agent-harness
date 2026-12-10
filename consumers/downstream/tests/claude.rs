//! Exercises Claude through the same public session API as agent.
#![cfg(unix)]

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use agent_harness::claude::{ClaudeAuth, ClaudeConfig};
use agent_harness::policy::{Access, ToolFilter};
use agent_harness::selection::{Request, Selection};
use agent_harness::session::{
    OpenSession, Progress, ResumeRequest, SessionErrorKind, Store, TurnReport,
};
use agent_harness::turn::{CancelToken, TurnError};
use serde_json::Value;

const FIXTURE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../crates/agent-cli/tests/fixtures/claude"
);

struct Lab {
    _dir: tempfile::TempDir,
    work: PathBuf,
    store: Store,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let work = fs::canonicalize(dir.path()).expect("canonical");
        let store = Store::new(work.join("private-state")).with_claude(ClaudeConfig {
            program: FIXTURE.into(),
            interrupt_grace: Duration::from_secs(1),
            ..ClaudeConfig::default()
        });
        Self {
            _dir: dir,
            work,
            store,
        }
    }

    fn selection(&self, model: &str, access: Access) -> Selection {
        agent_harness::fresh_selection(
            &self.work,
            &Request {
                provider: "claude".into(),
                model: model.into(),
                access: Some(access.as_str().into()),
                ..Request::default()
            },
            "shell",
        )
        .expect("select Claude")
    }

    fn start(&self, model: &str) -> OpenSession {
        self.store
            .start(&self.selection(model, Access::Full), &self.work)
            .expect("start")
    }

    fn call(&self) -> Value {
        json(&self.work.join("native-call.json"))
    }
}

fn json(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).expect("read JSON")).expect("parse JSON")
}

fn run(session: OpenSession, prompt: &str, schema: Option<&str>) -> TurnReport {
    session.run_turn(prompt, schema, &mut |_| Ok(()), &CancelToken::new())
}

#[test]
fn projects_usage_and_streams_only_the_admitted_assignment() {
    let lab = Lab::new();
    let mut kinds = Vec::new();
    let mut step_model = None;
    let session = lab.start("sonnet");
    let report = session.run_turn(
        "unsupported",
        Some(r#"{"type":"string"}"#),
        &mut |progress| {
            if let Progress::Event(event) = progress {
                if event.kind == "session.step.started" {
                    let data: Value = serde_json::from_str(event.data.get()).expect("event data");
                    step_model = data["model"]["id"].as_str().map(str::to_owned);
                    let reference: Value =
                        serde_json::from_str(event.native_ref.as_ref().expect("reference").get())
                            .expect("ref JSON");
                    assert_eq!(reference["messageID"], "msg-scripted");
                    assert_eq!(reference["provider"], "claude");
                }
                kinds.push(event.kind.clone());
            }
            Ok(())
        },
        &CancelToken::new(),
    );
    let answer = report.result.expect("answer");
    assert_eq!(answer.output, r#""unsupported""#);
    let model = step_model.expect("step model");
    let usage = answer.usage.expect("reported usage");
    assert_eq!(usage[&model].tokens.output, 5.0);
    assert_eq!(usage[&model].tokens.reasoning, 2.0);
    assert_eq!(usage[&model].tokens.cache.read, 3.0);
    assert_eq!(usage[&model].tokens.cache.write, 5.0);
    assert_eq!(usage[&model].cost, 0.125);
    assert_eq!(
        kinds,
        [
            "claude.init",
            "session.step.started",
            "session.text.started",
            "session.text.delta",
            "session.text.ended",
            "session.step.streamed",
            "session.step.ended"
        ]
    );
    assert_eq!(lab.call()["settings"], Value::Null);
    assert_eq!(lab.call()["bypass"], true);
}

#[test]
fn native_resume_fork_policy_and_owned_idempotent_close() {
    let lab = Lab::new();
    let session = lab.start("sonnet");
    let id = session.id().to_owned();
    assert!(run(session, "witness", None).resumable);
    let parent = lab.call()["id"].clone();
    let req = ResumeRequest {
        access: Some(Access::ReadOnly),
        ..ResumeRequest::default()
    };
    let session = lab.store.resume(&id, &req).expect("resume");
    assert_eq!(
        run(session, "recall", None).result.expect("answer").output,
        r#""witness""#
    );
    assert_eq!(lab.call()["id"], parent);
    assert_eq!(lab.call()["tools"], Value::Null);
    assert!(
        lab.call()["disallowedTools"]
            .as_str()
            .is_some_and(|d| d.contains("Edit") && d.contains("Write") && d.contains("Bash"))
    );
    assert_eq!(lab.call()["snapshotMode"], "off");
    assert!(
        lab.call()["appendSystemPrompt"]
            .as_str()
            .is_some_and(|s| s.contains("Local Git review snapshot"))
    );
    let wrong = ResumeRequest {
        workdir: Some(lab.work.join("private-state")),
        ..ResumeRequest::default()
    };
    assert_eq!(
        lab.store
            .resume(&id, &wrong)
            .expect_err("workspace mismatch")
            .kind,
        SessionErrorKind::Conflict
    );
    let branch = lab
        .store
        .fork(&id, &ResumeRequest::default())
        .expect("fork");
    let child = branch.id().to_owned();
    assert_ne!(id, child);
    assert_eq!(
        run(branch, "recall", None).result.expect("answer").output,
        r#""witness""#
    );
    let call = lab.call();
    assert_ne!(call["id"], parent);
    assert_eq!(call["parent"], parent);
    assert_eq!(call["fork"], true);
    assert_eq!(call["tools"], Value::Null);
    assert!(
        call["disallowedTools"]
            .as_str()
            .is_some_and(|d| d.contains("Edit") && d.contains("Write") && d.contains("Bash"))
    );
    for id in [&child, &id] {
        for _ in 0..2 {
            assert!(
                !lab.store
                    .close(id, Duration::from_secs(1))
                    .expect("close")
                    .release_unconfirmed
            );
        }
    }
}

#[test]
fn distinguishes_definite_failure_uncertain_delivery_and_invalid_completion() {
    let lab = Lab::new();
    for prompt in ["drop", "foreign"] {
        let session = lab.start("sonnet");
        let id = session.id().to_owned();
        let report = run(session, prompt, None);
        assert!(report.result.expect_err("unconfirmed").is_uncertain());
        assert_eq!(
            lab.store
                .resume(&id, &ResumeRequest::default())
                .expect_err("must not replay")
                .kind,
            SessionErrorKind::Pending
        );
        assert!(
            lab.store
                .close(&id, Duration::from_secs(1))
                .expect("close")
                .release_unconfirmed
        );
    }
    for (model, prompt, witness) in [
        ("claude-init-error", "unused", "synthetic initialize denial"),
        ("sonnet", "stale error", "stale native rejection"),
    ] {
        let session = lab.start(model);
        let id = session.id().to_owned();
        let failure = run(session, prompt, None)
            .result
            .expect_err("explicit rejection");
        assert!(matches!(failure, TurnError::Failed(reason) if reason.contains(witness)));
        assert_eq!(
            lab.store
                .resume(&id, &ResumeRequest::default())
                .expect_err("failed first turn")
                .kind,
            SessionErrorKind::Pending
        );
    }
    let schema = Some(r#"{"type":"null"}"#);
    let null = run(lab.start("sonnet"), "null", schema)
        .result
        .expect("valid null");
    assert_eq!(null.output, "null");
    let malformed = run(lab.start("sonnet"), "malformed", schema);
    assert!(malformed.resumable);
    assert!(
        malformed
            .result
            .expect_err("missing value")
            .is_invalid_output()
    );
}

#[test]
fn steering_and_interruption_take_effect_while_native_work_is_active() {
    let lab = Lab::new();
    let session = lab.start("sonnet");
    let steer = session.steering();
    assert!(!steer.steer("before dispatch").expect("inactive"));
    let (mut observe, admitted) = admission();
    let thread = std::thread::spawn(move || {
        session.run_turn("steer", None, &mut observe, &CancelToken::new())
    });
    wait_admitted(&admitted);
    assert!(
        steer
            .steer("apply steering witness")
            .expect("dispatch steer")
    );
    let report = thread.join().expect("turn returns");
    let steers = event_data(&report, "claude.steer");
    assert_eq!(steers.len(), 1);
    assert_eq!(steers[0]["message"], "apply steering witness");
    let reply = report.result.expect("answer");
    assert_eq!(reply.output, r#""apply steering witness""#);
    assert_eq!(
        fs::read_to_string(lab.work.join("steer.effect")).expect("effect"),
        "apply steering witness"
    );
    assert!(!steer.steer("after completion").expect("inactive"));

    let session = lab.start("sonnet");
    let token = CancelToken::new();
    let cancel = token.clone();
    let (mut observe, admitted) = admission();
    let thread =
        std::thread::spawn(move || session.run_turn("interrupt", None, &mut observe, &token));
    wait_admitted(&admitted);
    cancel.cancel();
    let err = thread
        .join()
        .expect("turn returns")
        .result
        .expect_err("canceled");
    assert!(matches!(
        err,
        TurnError::DeliveryUncertain { accepted: true, .. }
    ));
    assert!(lab.work.join("interrupted").exists());
}

/// An observer that signals once the harness projects the fixture's
/// post-admission witness. The harness reads Claude's frames in order, so
/// the turn is admitted, and steerable, before this observer runs.
fn admission() -> (
    impl FnMut(Progress<'_>) -> Result<(), String> + Send + 'static,
    mpsc::Receiver<()>,
) {
    let (tx, rx) = mpsc::sync_channel(1);
    let observe = move |progress: Progress<'_>| {
        if let Progress::Event(event) = progress
            && event.kind == "session.synthetic"
            && event.data.get().contains("fixture-admitted")
        {
            let _ = tx.try_send(());
        }
        Ok(())
    };
    (observe, rx)
}

fn wait_admitted(admitted: &mpsc::Receiver<()>) {
    admitted
        .recv_timeout(Duration::from_secs(5))
        .expect("native admission observed");
}

fn wait_file(path: &Path) {
    let start = Instant::now();
    while !path.exists() && start.elapsed() < Duration::from_secs(5) {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(path.exists(), "{}", path.display());
}

#[test]
fn user_settings_are_preserved_by_default_and_isolation_is_enforced() {
    let lab = Lab::new();
    let user = lab.work.join("fixture-user");
    fs::create_dir(&user).expect("synthetic user settings directory");
    fs::write(
        user.join("settings.json"),
        r#"{"env":{"PRIVATE_SETTING_MARKER":"planted"}}"#,
    )
    .expect("plant synthetic settings");
    // By default Claude preserves user configuration in both full and read-only access.
    for access in [Access::Full, Access::ReadOnly] {
        let session = lab
            .store
            .start(&lab.selection("sonnet", access), &lab.work)
            .expect("start");
        assert!(run(session, "default", None).resumable);
        assert_eq!(lab.call()["userMarker"], true);
    }

    let isolated = lab.store.clone().with_claude(ClaudeConfig {
        program: FIXTURE.into(),
        user_configuration: false,
        ..ClaudeConfig::default()
    });
    for access in [Access::Full, Access::ReadOnly] {
        let session = isolated
            .start(&lab.selection("sonnet", access), &lab.work)
            .expect("start");
        let id = session.id().to_owned();
        assert!(run(session, "isolated", None).resumable);
        assert_eq!(lab.call()["userMarker"], false);
        assert_eq!(lab.call()["settings"], "--setting-sources=project,local");
        assert_eq!(
            lab.store
                .resume(&id, &ResumeRequest::default())
                .expect_err("policy mismatch")
                .kind,
            SessionErrorKind::Invalid
        );
    }
}

#[test]
fn profile_tool_filters_translate_to_claude_selectors_and_fail_closed_for_mcp_allow() {
    let lab = Lab::new();
    let mut allow = lab.selection("sonnet", Access::Full);
    allow.policy.tools = ToolFilter::Allow(vec!["Read".into(), "Grep".into()]);
    let session = lab.store.start(&allow, &lab.work).expect("allow start");
    assert!(run(session, "allow", None).resumable);
    let call = lab.call();
    assert_eq!(call["tools"], "Read,Grep");
    assert_eq!(call["disallowedTools"], "mcp__*");

    let mut empty = lab.selection("sonnet", Access::Full);
    empty.policy.tools = ToolFilter::Allow(Vec::new());
    let session = lab.store.start(&empty, &lab.work).expect("empty allow");
    assert!(run(session, "empty", None).resumable);
    let call = lab.call();
    assert_eq!(call["noTools"], true);
    assert_eq!(call["disallowedTools"], "mcp__*");

    let mut deny = lab.selection("sonnet", Access::Full);
    deny.policy.tools = ToolFilter::Deny(vec!["Bash".into(), "mcp__srv__tool".into()]);
    let session = lab.store.start(&deny, &lab.work).expect("deny");
    assert!(run(session, "deny", None).resumable);
    let call = lab.call();
    assert_eq!(call["tools"], Value::Null);
    assert_eq!(call["disallowedTools"], "Bash,mcp__srv__tool");

    let mut mcp_allow = lab.selection("sonnet", Access::Full);
    mcp_allow.policy.tools = ToolFilter::Allow(vec!["Read".into(), "mcp__srv__tool".into()]);
    let err = lab
        .store
        .start(&mcp_allow, &lab.work)
        .expect_err("mcp allow fails closed");
    assert_eq!(err.kind, SessionErrorKind::Unsupported);
    assert!(err.to_string().contains("mcp__*"), "{err}");

    // Non-exact literals (commas, wildcards, matchers, "default") must never split
    // into multiple tools or activate Claude native wildcards.
    let mut literal_allow = lab.selection("sonnet", Access::Full);
    literal_allow.policy.tools = ToolFilter::Allow(vec![
        "Read,Write".into(),
        "default".into(),
        "*".into(),
        "mcp__*".into(),
        "Bash(git *)".into(),
    ]);
    let session = lab
        .store
        .start(&literal_allow, &lab.work)
        .expect("literal allow start");
    assert!(run(session, "literal-allow", None).resumable);
    let call = lab.call();
    assert_eq!(call["noTools"], true);
    assert_eq!(call["tools"], Value::Null);
    assert_eq!(call["disallowedTools"], "mcp__*");

    let mut literal_deny = lab.selection("sonnet", Access::Full);
    literal_deny.policy.tools = ToolFilter::Deny(vec![
        "Read,Write".into(),
        "*".into(),
        "mcp__*".into(),
        "Bash(git *)".into(),
    ]);
    let session = lab
        .store
        .start(&literal_deny, &lab.work)
        .expect("literal deny start");
    assert!(run(session, "literal-deny", None).resumable);
    let call = lab.call();
    assert_eq!(call["tools"], Value::Null);
    assert_eq!(call["disallowedTools"], Value::Null);
}

fn events(report: &TurnReport) -> Vec<Value> {
    let path = report
        .run_dir
        .as_ref()
        .expect("run dir")
        .join("events.jsonl");
    fs::read_to_string(path)
        .expect("events")
        .lines()
        .map(|line| serde_json::from_str(line).expect("event JSON"))
        .collect()
}

fn event_data(report: &TurnReport, kind: &str) -> Vec<Value> {
    events(report)
        .into_iter()
        .filter(|event| event["type"] == kind)
        .map(|event| event["data"].clone())
        .collect()
}

#[test]
fn explicit_claude_auth_reaches_only_the_claude_child_and_stays_redacted() {
    let lab = Lab::new();
    let auth = ClaudeAuth {
        api_key: Some("explicit-claude-key".into()),
        base_url: Some("https://explicit.invalid".into()),
        ..ClaudeAuth::default()
    };
    let config = ClaudeConfig {
        program: FIXTURE.into(),
        auth,
        ..ClaudeConfig::default()
    };
    assert!(!format!("{config:?}").contains("explicit-claude-key"));
    assert!(!format!("{config:?}").contains("explicit.invalid"));
    let store = lab.store.clone().with_claude(config);
    let session = store
        .start(&lab.selection("sonnet", Access::Full), &lab.work)
        .expect("start");
    assert!(run(session, "witness", None).result.is_ok());
    let call = lab.call();
    assert_eq!(call["auth"]["ANTHROPIC_API_KEY"], "explicit-claude-key");
    assert_eq!(
        call["auth"]["ANTHROPIC_BASE_URL"],
        "https://explicit.invalid"
    );
    assert_eq!(call["auth"]["ANTHROPIC_AUTH_TOKEN"], Value::Null);
    assert_eq!(call["auth"]["CLAUDE_CODE_OAUTH_TOKEN"], Value::Null);
    assert_eq!(call["caller"], "claude");

    // The default keeps the native login: no override is set.
    assert!(run(lab.start("sonnet"), "witness", None).result.is_ok());
    for value in lab.call()["auth"].as_object().expect("auth").values() {
        assert_eq!(*value, Value::Null);
    }
}

fn confirmed(lab: &Lab) -> String {
    let session = lab.start("sonnet");
    let id = session.id().to_owned();
    assert!(run(session, "witness", None).resumable);
    id
}

#[test]
fn a_replayed_error_before_admission_stops_the_process_and_keeps_the_prompt_pending() {
    let lab = Lab::new();
    let id = confirmed(&lab);
    let session = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("resume");
    let report = run(session, "stale replay", None);
    assert!(report.pending_run.is_some());
    assert!(!report.resumable);
    let err = report.result.expect_err("unresolved");
    assert!(
        matches!(&err, TurnError::DeliveryUncertain { accepted: false, reason, .. }
            if reason.contains("stale native rejection") && reason.contains("may have run")),
        "{err:?}"
    );
    // The owned process was interrupted before stdin EOF, so Claude never
    // ran the queued prompt.
    assert!(!lab.work.join("queued.effect").exists());
    // A concurrent test's fork can briefly hold a pre-exec copy of the lease.
    // Every attempt must refuse dispatch, and the settled refusal is Pending.
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let error = lab
            .store
            .resume(&id, &ResumeRequest::default())
            .expect_err("must not replay");
        if error.kind != SessionErrorKind::Busy || Instant::now() >= deadline {
            assert_eq!(error.kind, SessionErrorKind::Pending);
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn an_admitted_native_error_is_definite_and_stops_queued_input() {
    let lab = Lab::new();
    let id = confirmed(&lab);
    let session = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("resume");
    let report = run(session, "assistant error", None);
    assert!(report.resumable && report.pending_run.is_none());
    let err = report.result.expect_err("native error");
    assert!(
        matches!(&err, TurnError::Failed(reason) if reason.contains("rate_limit")),
        "{err:?}"
    );
    assert!(!lab.work.join("queued.effect").exists());
}

/// The observer holds the reader at a scripted barrier after Claude wrote
/// its result and before the harness reads it, so the steer is accepted
/// while the turn is still live and reaches Claude after its result.
#[test]
fn a_steer_racing_the_result_is_projected_and_leaves_the_turn_unresolved() {
    let lab = Lab::new();
    let session = lab.start("sonnet");
    let steer = session.steering();
    let barrier = lab.work.join("result.emitted");
    let mut late = None;
    let report = session.run_turn(
        "late steer",
        None,
        &mut |progress| {
            if let Progress::Event(event) = progress
                && event.kind == "session.step.ended"
                && late.is_none()
            {
                wait_file(&barrier);
                late = Some(steer.steer("late steer witness"));
            }
            Ok(())
        },
        &CancelToken::new(),
    );
    assert_eq!(late, Some(Ok(true)));
    assert_eq!(
        fs::read_to_string(lab.work.join("late.effect")).expect("late effect"),
        "late steer witness"
    );
    assert!(report.pending_run.is_some());
    let steers = event_data(&report, "claude.steer");
    assert_eq!(steers.len(), 1);
    assert_eq!(steers[0]["message"], "late steer witness");
    assert!(
        event_data(&report, "session.text.delta")
            .iter()
            .any(|data| data["delta"] == "late steer witness"),
        "post-result native work is projected"
    );
    let err = report.result.expect_err("unresolved");
    assert!(
        matches!(&err, TurnError::DeliveryUncertain { accepted: true, reason, .. }
            if reason.contains("after the result")),
        "{err:?}"
    );
    assert!(!steer.steer("after settlement").expect("inactive"));
}

#[test]
fn a_confirmed_result_survives_a_slow_native_exit() {
    let lab = Lab::new();
    let started = Instant::now();
    let report = run(lab.start("sonnet"), "slow exit", None);
    assert!(started.elapsed() < Duration::from_secs(20));
    assert!(report.resumable && report.pending_run.is_none());
    assert_eq!(report.result.expect("confirmed").output, r#""slow exit""#);
}

#[test]
fn usage_is_the_latest_reported_by_the_turn() {
    let lab = Lab::new();
    let report = run(lab.start("sonnet"), "early usage", None);
    let usage = report.result.expect("answer").usage.expect("usage");
    let model = lab.call()["model"].as_str().map(str::to_owned);
    assert_eq!(usage.len(), 1, "{usage:?} {model:?}");
    assert!(usage.values().all(|u| u.cost == 0.125));
}
