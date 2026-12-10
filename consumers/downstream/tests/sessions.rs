//! A downstream program drives retained Codex sessions through the public
//! library alone, against the scripted Codex fixture.
#![cfg(unix)]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use agent_harness::codex_exec::{CodexConfig, CodexExec, TurnInput};
use agent_harness::policy::{Access, ToolFilter};
use agent_harness::selection::{Request, Selection};
use agent_harness::session::{
    Progress, ResumeRequest, RunRecord, SessionErrorKind, Store, TurnReport,
};
use agent_harness::turn::{CancelToken, STALLED_READER_GRACE, TurnError, channel_observer};

const FIXTURE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../crates/agent-cli/tests/fixtures/codex"
);
const NATIVE_ID: &str = "00000000-0000-4000-8000-000000000001";

struct Lab {
    _dir: tempfile::TempDir,
    root: PathBuf,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = fs::canonicalize(dir.path()).expect("canonical");
        for sub in ["home", "work", "codex"] {
            fs::create_dir(root.join(sub)).expect("lab directory");
        }
        Self { _dir: dir, root }
    }

    fn codex(&self) -> PathBuf {
        self.root.join("codex")
    }

    fn store(&self) -> Store {
        Store::new(self.root.join("state")).with_codex(self.config(Path::new(FIXTURE)))
    }

    fn config(&self, program: &Path) -> CodexConfig {
        CodexConfig {
            program: program.into(),
            home: Some(self.codex()),
            ..CodexConfig::default()
        }
    }

    // Install the interrupt handler before any frame can fail in the harness.
    fn interruptible(&self, extra_frames: &str) -> Store {
        let program = self.root.join("test-codex");
        let script = format!(
            r#"#!/bin/sh
sleep 8 >/dev/null &
tool=$!
trap 'kill "$tool" 2>/dev/null; wait "$tool"; echo interrupted > "$CODEX_HOME/interrupts"; exit 130' INT
printf '%s\n' '{{"type":"thread.started","thread_id":"{NATIVE_ID}"}}' '{{"type":"turn.started"}}'
{extra_frames}
wait "$tool"
"#
        );
        fs::write(&program, script).expect("test Codex");
        fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).expect("executable");
        Store::new(self.root.join("state")).with_codex(self.config(&program))
    }

    fn selection(&self) -> Selection {
        let request = Request {
            provider: "codex".into(),
            model: "m".into(),
            ..Request::default()
        };
        agent_harness::fresh_selection(&self.root.join("home"), &request, "shell").expect("select")
    }

    fn work(&self) -> PathBuf {
        self.root.join("work")
    }
}

fn ignore(_: Progress<'_>) -> Result<(), String> {
    Ok(())
}

#[test]
fn events_arrive_while_native_work_runs() {
    let lab = Lab::new();
    fs::write(lab.codex().join("mode"), "stream").expect("mode");
    let store = lab.store();
    let session = store.start(&lab.selection(), &lab.work()).expect("start");
    let cancel = CancelToken::new();
    let (mut forward, events) = channel_observer(8, cancel.clone());
    let marker = lab.codex().join("observed");
    let reader = std::thread::spawn(move || {
        let mut kinds = Vec::new();
        for event in events {
            if kinds.is_empty() {
                // Tell the fixture the first event arrived before it exits.
                fs::write(&marker, "").expect("marker");
            }
            kinds.push(event.kind);
        }
        kinds
    });
    let report = session.run_turn(
        "hello",
        None,
        &mut |p| match p {
            Progress::Event(e) => forward(e),
            Progress::RunStarted(_) => Ok(()),
        },
        &cancel,
    );
    drop(forward);
    let result = report.result.expect("answer");
    assert_eq!(result.answer(false).expect("text"), "answer 1");
    assert!(report.resumable);
    let kinds = reader.join().expect("reader");
    assert_eq!(
        kinds,
        [
            "thread.started",
            "turn.started",
            "item.completed",
            "turn.completed"
        ]
    );
    assert_eq!(
        fs::read_to_string(lab.codex().join("streamed")).expect("streamed"),
        "yes\n"
    );
    let events =
        fs::read_to_string(report.run_dir.expect("run").join("events.jsonl")).expect("events");
    assert_eq!(events.lines().count(), 4);
}

#[test]
fn resume_from_another_handle_and_close() {
    let lab = Lab::new();
    let store = lab.store();
    let session = store.start(&lab.selection(), &lab.work()).expect("start");
    let id = session.id().to_owned();
    let report = session.run_turn("one", None, &mut ignore, &CancelToken::new());
    assert!(report.result.is_ok());

    // A second store over the same root, as another process would open it.
    let other = lab.store();
    let req = ResumeRequest {
        access: Some(Access::ReadOnly),
        workdir: Some(lab.work()),
        ..ResumeRequest::default()
    };
    let session = other.resume(&id, &req).expect("resume");
    assert_eq!(session.turn_policy().access, Access::ReadOnly);
    // The owner excludes every other handle until its turn ends.
    let busy = store
        .resume(&id, &ResumeRequest::default())
        .expect_err("busy");
    assert_eq!(busy.kind, SessionErrorKind::Busy);
    let report = session.run_turn("two", None, &mut ignore, &CancelToken::new());
    assert_eq!(
        report.result.expect("answer").answer(false).expect("text"),
        "answer 2"
    );

    let conflict = store
        .resume(
            &id,
            &ResumeRequest {
                workdir: Some(lab.root.join("home")),
                ..ResumeRequest::default()
            },
        )
        .expect_err("conflict");
    assert_eq!(conflict.kind, SessionErrorKind::Conflict);

    let closed = store.close(&id, Duration::from_secs(5)).expect("close");
    assert!(!closed.release_unconfirmed);
    let again = store
        .resume(&id, &ResumeRequest::default())
        .expect_err("closed");
    assert_eq!(again.kind, SessionErrorKind::Closed);
}

#[test]
fn cancellation_reports_an_unresolved_delivery() {
    let lab = Lab::new();
    fs::write(lab.codex().join("mode"), "hang").expect("mode");
    let store = lab.store();
    let session = store.start(&lab.selection(), &lab.work()).expect("start");
    let id = session.id().to_owned();
    let cancel = CancelToken::new();
    let trigger = cancel.clone();
    let pids = lab.codex().join("pids");
    std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !pids.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        trigger.cancel();
    });
    let report = session.run_turn("work", None, &mut ignore, &cancel);
    match report.result {
        Err(TurnError::DeliveryUncertain {
            accepted,
            ref reason,
            ..
        }) => {
            assert!(accepted);
            assert!(reason.contains("context canceled"), "{reason}");
        }
        ref other => panic!("expected an unresolved delivery, got {other:?}"),
    }
    assert!(!report.resumable);
    let pending = report.pending_run.expect("pending run");
    // A concurrent fork can briefly hold a copy of the native lease.
    // Every resume attempt must refuse to dispatch the pending turn.
    let deadline = Instant::now() + Duration::from_secs(2);
    let err = loop {
        let err = store
            .resume(&id, &ResumeRequest::default())
            .expect_err("must not replay");
        if err.kind != SessionErrorKind::Busy || Instant::now() >= deadline {
            break err;
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(err.kind, SessionErrorKind::Pending);
    assert!(err.to_string().contains(&pending));
    assert_eq!(read(&lab.codex().join("interrupts")), "interrupted\n");
    assert!(
        store
            .close(&id, Duration::from_secs(5))
            .expect("close")
            .release_unconfirmed
    );
}

#[test]
fn cancelled_before_dispatch_leaves_no_pending_assignment() {
    let lab = Lab::new();
    let store = lab.store();
    for cancel_at_run_started in [false, true] {
        let session = store.start(&lab.selection(), &lab.work()).expect("start");
        let id = session.id().to_owned();
        let cancel = CancelToken::new();
        if !cancel_at_run_started {
            cancel.cancel();
        }
        let report = session.run_turn(
            "never sent",
            None,
            &mut |p| match p {
                Progress::RunStarted(_) => {
                    assert!(cancel_at_run_started);
                    cancel.cancel();
                    Ok(())
                }
                Progress::Event(_) => panic!("native execution started"),
            },
            &cancel,
        );
        assert!(matches!(
            report.result,
            Err(TurnError::Failed(ref reason)) if reason.contains("canceled before Codex exec dispatch")
        ));
        assert!(!report.resumable);
        assert!(report.pending_run.is_none());
        if let Some(dir) = report.run_dir {
            let saved = run_record(&dir);
            assert!(saved.finished.is_some());
            assert!(!saved.uncertain);
            assert!(!dir.join("events.jsonl").exists());
        } else {
            assert!(!cancel_at_run_started);
        }
        assert!(
            !store
                .close(&id, Duration::from_secs(1))
                .expect("close")
                .release_unconfirmed
        );
    }
    assert!(!lab.codex().join("calls").exists());
}

#[test]
fn cancelled_resume_keeps_the_last_confirmed_mode_and_identity() {
    let lab = Lab::new();
    let store = lab.store();
    let session = store.start(&lab.selection(), &lab.work()).expect("start");
    let id = session.id().to_owned();
    let report = session.run_turn("first", None, &mut ignore, &CancelToken::new());
    assert!(report.result.is_ok());
    let native_path = store.session_dir(&id).join("native.json");
    let native = fs::read(&native_path).expect("native checkpoint");

    let req = ResumeRequest {
        access: Some(Access::ReadOnly),
        ..ResumeRequest::default()
    };
    let session = store.resume(&id, &req).expect("resume");
    let cancel = CancelToken::new();
    let report = session.run_turn(
        "never sent",
        None,
        &mut |_| {
            cancel.cancel();
            Ok(())
        },
        &cancel,
    );
    assert!(matches!(report.result, Err(TurnError::Failed(_))));
    assert!(report.resumable && report.pending_run.is_none());
    assert_eq!(fs::read(native_path).expect("native checkpoint"), native);
    let session = store
        .resume(&id, &ResumeRequest::default())
        .expect("resume again");
    assert_eq!(session.turn_policy().access, Access::Full);
    assert_eq!(read(&lab.codex().join("calls")).lines().count(), 1);
}

#[test]
fn store_admission_enforces_shared_route_qualification() {
    let lab = Lab::new();
    let store = lab.store();
    let mut filtered = lab.selection();
    filtered.policy.tools = ToolFilter::Allow(vec!["read".into()]);
    filtered.tools_source = r#"roles["review"].tools"#.into();
    let err = store
        .start(&filtered, &lab.work())
        .expect_err("codex tool filter rejected at store admission");
    assert_eq!(err.kind, SessionErrorKind::Unsupported);
    assert!(err.to_string().contains("tool filtering"), "{err}");
    assert!(!lab.codex().join("calls").exists());
}

#[test]
fn both_public_turn_entry_points_reject_invalid_schema_before_dispatch() {
    let lab = Lab::new();
    let store = lab.store();
    let adapter =
        CodexExec::new(Access::Full, Vec::new(), lab.config(Path::new(FIXTURE))).expect("adapter");
    let mut native = adapter
        .create_session("m", "", &lab.work())
        .expect("native");
    for schema in ["{", r#"{"type":7}"#] {
        let session = store.start(&lab.selection(), &lab.work()).expect("start");
        let report = session.run_turn(
            "never sent",
            Some(schema),
            &mut |_| {
                panic!("preparation reached the observer");
            },
            &CancelToken::new(),
        );
        assert!(matches!(report.result, Err(TurnError::InvalidSchema(_))));
        assert!(report.run_dir.is_none() && report.pending_run.is_none());
        let result = adapter.run_turn(
            &mut native,
            TurnInput {
                prompt: "never sent",
                schema: Some(schema),
            },
            &mut |_| panic!("checkpointed native identity"),
            &mut |_| panic!("observed a native event"),
            &CancelToken::new(),
            None,
        );
        assert!(matches!(result, Err(TurnError::InvalidSchema(_))));
    }
    assert!(native.native_id.is_empty());
    assert!(!lab.codex().join("calls").exists());
    assert!(!store.root().join("runs").exists());
}

#[test]
fn invalid_native_protocol_interrupts_owned_work() {
    for (frames, reason) in [
        ("printf '%s\n' 'not JSON'", "non-protocol line"),
        ("printf '%s' 'partial'; exec 1>&-", "partial JSONL event"),
    ] {
        let lab = Lab::new();
        let store = lab.interruptible(frames);
        let session = store.start(&lab.selection(), &lab.work()).expect("start");
        let cancel = CancelToken::new();
        let report = session.run_turn("work", None, &mut ignore, &cancel);
        assert_uncertain(&report, true, reason);
        assert!(!cancel.is_cancelled());
        assert_eq!(read(&lab.codex().join("interrupts")), "interrupted\n");
    }
}

#[test]
fn checkpoint_failure_interrupts_owned_work_before_admission_is_observed() {
    let lab = Lab::new();
    let store = lab.interruptible("");
    let session = store.start(&lab.selection(), &lab.work()).expect("start");
    // The atomic checkpoint rename cannot replace a directory.
    fs::create_dir(session.dir().join("native.json")).expect("block native checkpoint");
    let cancel = CancelToken::new();
    let report = session.run_turn("work", None, &mut ignore, &cancel);
    assert_uncertain(&report, false, "save Codex exec checkpoint");
    assert!(!cancel.is_cancelled());
    assert_eq!(read(&lab.codex().join("interrupts")), "interrupted\n");
}

#[test]
fn disconnected_channel_interrupts_without_caller_cancellation() {
    unconsumed_channel(false);
}

#[test]
fn stalled_channel_bounds_observation_during_cancellation() {
    unconsumed_channel(true);
}

fn unconsumed_channel(stalled: bool) {
    let lab = Lab::new();
    let store = lab.interruptible("");
    let session = store.start(&lab.selection(), &lab.work()).expect("start");
    let cancel = CancelToken::new();
    let (mut forward, events) = channel_observer(1, cancel.clone());
    let mut receiver = Some(events);
    let report = session.run_turn(
        "work",
        None,
        &mut |p| {
            let Progress::Event(e) = p else { return Ok(()) };
            if e.kind != "turn.started" {
                return forward(e);
            }
            if stalled {
                // The previous event fills the queue. The supervisor must
                // interrupt the child even while this callback is stalled.
                cancel.cancel();
                let start = Instant::now();
                let result = forward(e);
                assert!(start.elapsed() < STALLED_READER_GRACE + Duration::from_secs(1));
                assert_eq!(read(&lab.codex().join("interrupts")), "interrupted\n");
                result
            } else {
                drop(receiver.take());
                forward(e)
            }
        },
        &cancel,
    );
    let reason = if stalled {
        "event reader stalled after cancellation"
    } else {
        "event reader disconnected"
    };
    assert_uncertain(&report, true, reason);
    assert_eq!(cancel.is_cancelled(), stalled);
    assert_eq!(read(&lab.codex().join("interrupts")), "interrupted\n");
}

fn assert_uncertain(report: &TurnReport, accepted: bool, cause: &str) {
    assert!(
        matches!(
            &report.result,
            Err(TurnError::DeliveryUncertain { request_id, accepted: actual, reason })
                if request_id == NATIVE_ID && *actual == accepted && reason.contains(cause)
        ),
        "{report:?}"
    );
    assert!(report.pending_run.is_some() && !report.resumable);
    let saved = run_record(report.run_dir.as_deref().expect("run directory"));
    assert!(saved.uncertain);
    assert!(saved.error.contains(cause), "{}", saved.error);
}

fn run_record(dir: &Path) -> RunRecord {
    serde_json::from_str(&read(&dir.join("run.json"))).expect("run record")
}

#[test]
fn child_exit_unblocks_a_prompt_writer_with_retained_stdin() {
    let lab = Lab::new();
    fs::write(lab.codex().join("mode"), "retained-input").expect("mode");
    let session = lab
        .store()
        .start(&lab.selection(), &lab.work())
        .expect("start");
    let prompt = "a".repeat(2 << 20);
    let started = Instant::now();
    let report = session.run_turn(&prompt, None, &mut ignore, &CancelToken::new());
    let elapsed = started.elapsed();
    let retained = read(&lab.codex().join("retained"));
    let pid: u32 = retained.trim().parse().expect("retained PID");
    let survived = Command::new("kill")
        .args(["-TERM", &pid.to_string()])
        .status()
        .expect("stop fixture descendant")
        .success();
    assert!(
        elapsed < Duration::from_secs(3),
        "stdin write took {elapsed:?}"
    );
    assert!(survived, "the harness signalled the descendant after exit");
    assert!(
        matches!(
            report.result,
            Err(TurnError::DeliveryUncertain { accepted: true, ref reason, .. })
                if reason.contains("before sending the full prompt")
        ),
        "{:?}",
        report.result
    );
    assert!(report.pending_run.is_some());
}

fn read(path: &Path) -> String {
    fs::read_to_string(path).unwrap_or_default()
}
