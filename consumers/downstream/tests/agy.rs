//! Exercises Antigravity through the same public session API as agent.
#![cfg(unix)]

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use agent_harness::agy::AgyConfig;
use agent_harness::selection::{Request, Selection};
use agent_harness::session::{
    OpenSession, Progress, ResumeRequest, SessionErrorKind, Store, TurnReport,
};
use agent_harness::turn::{CancelToken, TurnError};
use serde_json::Value;

const FIXTURE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../crates/agent-cli/tests/fixtures/agy"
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
        let store = Store::new(work.join("private-state")).with_agy(AgyConfig {
            program: FIXTURE.into(),
            interrupt_grace: Duration::from_secs(1),
        });
        Self {
            _dir: dir,
            work,
            store,
        }
    }

    fn selection(&self, access: &str) -> Selection {
        agent_harness::fresh_selection(
            &self.work,
            &Request {
                provider: "agy".into(),
                model: "gemini-test".into(),
                access: Some(access.into()),
                ..Request::default()
            },
            "shell",
        )
        .expect("select Antigravity")
    }

    fn start(&self, access: &str) -> OpenSession {
        self.store
            .start(&self.selection(access), &self.work)
            .expect("start")
    }

    fn calls(&self) -> Vec<Value> {
        fs::read_to_string(self.work.join("agy-calls.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|l| serde_json::from_str(l).expect("call"))
            .collect()
    }
}

fn run(session: OpenSession, prompt: &str, schema: Option<&str>) -> TurnReport {
    session.run_turn(prompt, schema, &mut |_| Ok(()), &CancelToken::new())
}

fn wait_file(path: &Path) {
    let start = Instant::now();
    while !path.exists() && start.elapsed() < Duration::from_secs(10) {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(path.exists(), "{}", path.display());
}

fn event_data(report: &TurnReport, kind: &str) -> Vec<Value> {
    let path = report
        .run_dir
        .as_ref()
        .expect("run dir")
        .join("events.jsonl");
    fs::read_to_string(path)
        .expect("events")
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).expect("event JSON"))
        .filter(|event| event["type"] == kind)
        .map(|event| event["data"].clone())
        .collect()
}

#[test]
fn full_schema_resume_fork_and_idempotent_close() {
    let lab = Lab::new();
    let unsupported = agent_harness::fresh_selection(
        &lab.work,
        &Request {
            provider: "agy".into(),
            model: "gemini-test".into(),
            access: Some("read-only".into()),
            ..Request::default()
        },
        "shell",
    )
    .expect_err("read-only is not native");
    assert!(
        unsupported.to_string().contains("choose full"),
        "{unsupported}"
    );
    let session = lab.start("full");
    let id = session.id().to_owned();
    let first = run(session, "first witness", None);
    assert!(first.resumable);
    assert_eq!(first.result.expect("answer").output, r#""first witness""#);
    assert!(first.pending_run.is_none());

    let resume = ResumeRequest::default();
    let fork = lab
        .store
        .fork(&id, &resume)
        .expect_err("no print-mode fork");
    assert!(fork.to_string().contains("fork is unavailable"), "{fork}");
    let session = lab.store.resume(&id, &resume).expect("resume");
    let schema =
        r#"{"type":"object","properties":{"value":{"type":"string"}},"required":["value"]}"#;
    let report = run(session, "recall", Some(schema));
    assert_eq!(
        report.result.as_ref().expect("structured").output,
        r#"{"value":"first witness"}"#
    );
    let finish = event_data(&report, "session.tool.success");
    assert_eq!(finish.len(), 1, "the result settles the finish tool");
    let calls = lab.calls();
    assert!(
        calls
            .iter()
            .all(|c| c["plan"] == false && c["tools"].is_null())
    );
    assert!(calls[0]["conversation"].is_null());
    assert!(calls[1]["conversation"].is_string());

    let closed = lab.store.close(&id, Duration::from_secs(1)).expect("close");
    assert!(!closed.release_unconfirmed);
    lab.store
        .close(&id, Duration::from_secs(1))
        .expect("idempotent close");
    assert_eq!(lab.calls().len(), 2);
}

#[test]
fn a_steer_before_init_is_refused_and_never_replaces_the_prompt() {
    let lab = Lab::new();
    let session = lab.start("full");
    let id = session.id().to_owned();
    let steer = session.steering();
    assert_eq!(steer.provider(), Some("agy"));
    let token = CancelToken::new();
    let cancel = token.clone();
    let thread = std::thread::spawn(move || {
        session.run_turn("WAIT_BEFORE_INIT", None, &mut |_| Ok(()), &token)
    });
    wait_file(&lab.work.join("agy.ready"));
    assert!(!steer.steer("replacement").expect("refused before init"));
    cancel.cancel();
    let report = thread.join().expect("turn returns");
    let err = report.result.expect_err("canceled");
    assert!(
        matches!(
            err,
            TurnError::DeliveryUncertain {
                accepted: false,
                ..
            }
        ),
        "{err:?}"
    );
    let calls = lab.calls();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["prompt"], "WAIT_BEFORE_INIT");
    assert!(lab.work.join("agy.interrupted").exists());
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("never replayed")
            .kind,
        SessionErrorKind::Pending
    );
}

#[test]
fn an_active_steer_interrupts_and_resumes_the_same_conversation() {
    let lab = Lab::new();
    let session = lab.start("full");
    let steer = session.steering();
    let thread = std::thread::spawn(move || run(session, "WAIT", None));
    wait_file(&lab.work.join("agy.ready"));
    // The fixture is ready before the harness has necessarily read and
    // saved its init; until then a steer is refused, so retry.
    let start = Instant::now();
    while !steer.steer("apply steering witness").expect("steer") {
        assert!(start.elapsed() < Duration::from_secs(10), "never live");
        std::thread::sleep(Duration::from_millis(10));
    }
    let report = thread.join().expect("turn returns");
    assert_eq!(
        report.result.as_ref().expect("answer").output,
        r#""steered: apply steering witness""#
    );
    let steers = event_data(&report, "agy.steer");
    assert_eq!(steers.len(), 1);
    assert_eq!(steers[0]["message"], "apply steering witness");
    let calls = lab.calls();
    assert_eq!(calls.len(), 2);
    assert!(calls[1]["conversation"].is_string());
    assert!(lab.work.join("agy.interrupted").exists());
    assert!(!steer.steer("after completion").expect("inactive"));
}

#[test]
fn a_steer_racing_the_result_is_delivered_not_lost() {
    let lab = Lab::new();
    let session = lab.start("full");
    let steer = session.steering();
    let barrier = lab.work.join("result.emitted");
    let mut late = None;
    let report = session.run_turn(
        "LATE_STEER",
        None,
        &mut |progress| {
            if let Progress::Event(event) = progress
                && event.kind == "session.step.ended"
                && late.is_none()
            {
                // The native result is already written behind this event.
                wait_file(&barrier);
                late = Some(steer.steer("apply steering witness"));
            }
            Ok(())
        },
        &CancelToken::new(),
    );
    assert_eq!(late, Some(Ok(true)));
    assert_eq!(
        report.result.as_ref().expect("answer").output,
        r#""steered: apply steering witness""#
    );
    assert_eq!(event_data(&report, "agy.steer").len(), 1);
    assert!(event_data(&report, "agy.steer.discarded").is_empty());
    assert_eq!(lab.calls().len(), 2);
    assert!(!steer.steer("after settlement").expect("inactive"));
}

#[test]
fn a_queued_steer_cannot_continue_a_foreign_result_without_init() {
    let lab = Lab::new();
    let session = lab.start("full");
    let id = session.id().to_owned();
    let steer = session.steering();
    let thread = std::thread::spawn(move || run(session, "WAIT", None));
    wait_file(&lab.work.join("agy.ready"));
    let deadline = Instant::now() + Duration::from_secs(10);
    while !steer.steer("FOREIGN_RESULT_NO_INIT").expect("steer") {
        assert!(Instant::now() < deadline, "never live");
        std::thread::sleep(Duration::from_millis(10));
    }
    wait_file(&lab.work.join("foreign-result.ready"));
    assert!(
        steer
            .steer("must be discarded")
            .expect("queue second steer")
    );
    fs::write(lab.work.join("foreign-result.go"), "").expect("release result");
    let report = thread.join().expect("turn returns");
    assert!(
        matches!(&report.result, Err(TurnError::DeliveryUncertain { accepted: true, reason, .. })
            if reason.contains("required conversation_id")),
        "{:?}",
        report.result
    );
    assert!(report.pending_run.is_some());
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("retry blocked")
            .kind,
        SessionErrorKind::Pending
    );
    let discarded = event_data(&report, "agy.steer.discarded");
    assert_eq!(discarded.len(), 1);
    assert_eq!(discarded[0]["message"], "must be discarded");
    let calls = lab.calls();
    assert_eq!(calls.len(), 2, "invalid result started a third invocation");
    assert_eq!(calls[1]["prompt"], "FOREIGN_RESULT_NO_INIT");
    assert!(calls[1]["conversation"].is_string());
}

#[test]
fn a_steer_queued_after_reap_cannot_recover_a_missing_result() {
    let lab = Lab::new();
    let session = lab.start("full");
    let steer = session.steering();
    let report = session.run_turn(
        "NO_RESULT_AFTER_REAP",
        None,
        &mut |progress| {
            if let Progress::Event(event) = progress
                && event.kind == "session.step.ended"
            {
                wait_file(&lab.work.join("leader.reaped"));
                assert!(steer.steer("must be discarded").expect("queue steer"));
            }
            Ok(())
        },
        &CancelToken::new(),
    );
    assert!(
        matches!(&report.result, Err(TurnError::DeliveryUncertain { accepted: true, reason, .. })
            if reason.contains("stream ended without a result")),
        "{:?}",
        report.result
    );
    assert!(report.pending_run.is_some());
    let discarded = event_data(&report, "agy.steer.discarded");
    assert_eq!(discarded.len(), 1);
    assert_eq!(discarded[0]["message"], "must be discarded");
    assert_eq!(lab.calls().len(), 1);
}

#[test]
fn verified_init_remains_accepted_when_its_checkpoint_write_fails() {
    let lab = Lab::new();
    let session = lab.start("full");
    let id = session.id().to_owned();
    let checkpoint = session.dir().join("native.json");
    let steer = session.steering();
    let report = session.run_turn(
        "NO_RESULT",
        None,
        &mut |progress| {
            if matches!(progress, Progress::RunStarted(_)) {
                // Atomic replacement of a directory with a file fails
                // even when the test runs with elevated permissions.
                fs::create_dir(&checkpoint).expect("block checkpoint replacement");
            }
            Ok(())
        },
        &CancelToken::new(),
    );
    let error = report.result.as_ref().expect_err("checkpoint fault");
    let TurnError::DeliveryUncertain {
        request_id,
        accepted,
        reason,
    } = error
    else {
        panic!("expected uncertain receipt, got {error:?}");
    };
    assert!(accepted);
    assert!(reason.contains("save Antigravity checkpoint"), "{reason}");
    assert!(
        lab.work
            .join(format!("conversation-{request_id}.txt"))
            .is_file()
    );
    assert!(checkpoint.is_dir());
    assert!(report.pending_run.is_some());
    assert!(!steer.steer("must not dispatch").expect("steering refused"));
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("retry blocked")
            .kind,
        SessionErrorKind::Pending
    );
    assert_eq!(lab.calls().len(), 1);
}

#[test]
fn an_expired_deadline_discards_queued_steers_without_new_work() {
    let lab = Lab::new();
    let session = lab
        .start("full")
        .with_deadline(Instant::now() + Duration::from_millis(300));
    let id = session.id().to_owned();
    let steer = session.steering();
    let thread = std::thread::spawn(move || run(session, "WAIT", None));
    wait_file(&lab.work.join("agy.ready"));
    std::thread::sleep(Duration::from_millis(400));
    assert!(steer.steer("too late").expect("still live"));
    let report = thread.join().expect("turn returns");
    let err = report.result.as_ref().expect_err("unresolved");
    assert!(
        matches!(err, TurnError::DeliveryUncertain { accepted: true, reason, .. }
            if reason.contains("deadline")),
        "{err:?}"
    );
    let discarded = event_data(&report, "agy.steer.discarded");
    assert_eq!(discarded.len(), 1);
    assert_eq!(discarded[0]["message"], "too late");
    assert_eq!(lab.calls().len(), 1, "no continuation after the deadline");
    assert!(
        lab.store
            .close(&id, Duration::from_secs(1))
            .expect("close")
            .release_unconfirmed
    );
}

#[test]
fn a_slow_observer_sees_every_tool_outcome_in_order() {
    let lab = Lab::new();
    let mut kinds = Vec::new();
    let report = lab.start("full").run_turn(
        "TOOLS",
        None,
        &mut |progress| {
            if let Progress::Event(event) = progress {
                std::thread::sleep(Duration::from_millis(30));
                kinds.push(event.kind.clone());
            }
            Ok(())
        },
        &CancelToken::new(),
    );
    assert_eq!(report.result.as_ref().expect("answer").output, r#""TOOLS""#);
    let failed = event_data(&report, "session.tool.failed");
    assert_eq!(failed.len(), 1);
    assert_eq!(failed[0]["error"]["message"], "denied by policy");
    let position = |kind: &str| kinds.iter().position(|k| k == kind).expect(kind);
    assert!(position("session.tool.called") < position("session.tool.failed"));
    assert_eq!(kinds.last().map(String::as_str), Some("session.step.ended"));
}

#[test]
fn definite_and_unresolved_failures_are_distinguished() {
    let lab = Lab::new();
    let failed = run(lab.start("full"), "FAIL_STATUS", None);
    assert!(
        matches!(&failed.result, Err(TurnError::Failed(reason)) if reason.contains("synthetic native failure")),
        "{:?}",
        failed.result
    );
    let crash = run(lab.start("full"), "CRASH", None);
    assert!(
        matches!(&crash.result, Err(TurnError::DeliveryUncertain { accepted: true, reason, .. })
        if reason.contains("synthetic crash")),
        "{:?}",
        crash.result
    );
    assert!(crash.pending_run.is_some());
    let foreign = run(lab.start("full"), "BAD_INIT", None);
    assert!(foreign.result.expect_err("bad init").is_uncertain());
    let invalid = run(
        lab.start("full"),
        "NO_STRUCTURED",
        Some(r#"{"type":"object"}"#),
    );
    assert!(invalid.resumable);
    assert!(invalid.result.expect_err("no value").is_invalid_output());
}
