//! A downstream program drives Codex app-server sessions through the public
//! library alone, against the scripted daemon in `crates/fake-app-server`.
#![cfg(unix)]

use std::fs;
use std::path::PathBuf;
use std::time::Duration;

use agent_harness::app_server::AppServerConfig;
use agent_harness::policy::Access;
use agent_harness::selection::{Request, Selection};
use agent_harness::session::{Progress, ResumeRequest, Store, TurnReport};
use agent_harness::turn::{CancelToken, TurnError};
use fake_app_server::{Daemon, Start};

struct Lab {
    _dir: tempfile::TempDir,
    root: PathBuf,
    daemon: Daemon,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = fs::canonicalize(dir.path()).expect("canonical");
        for sub in ["home", "work"] {
            fs::create_dir(root.join(sub)).expect("lab directory");
        }
        Self {
            _dir: dir,
            root,
            daemon: Daemon::new(false),
        }
    }

    fn store(&self) -> Store {
        Store::new(self.root.join("state")).with_app_server(AppServerConfig {
            program: self.daemon.program.clone().into_os_string(),
            ..AppServerConfig::default()
        })
    }

    fn selection(&self) -> Selection {
        let request = Request {
            provider: "codex-app-server".into(),
            model: "gpt-test".into(),
            ..Request::default()
        };
        agent_harness::fresh_selection(&self.root.join("home"), &request, "shell").expect("select")
    }

    fn wait_for(&self, method: &str, n: usize) {
        self.daemon.fake.wait(method, |w| {
            w.log.iter().filter(|(_, m, _)| m == method).count() >= n
        });
    }
}

fn answer(report: &TurnReport) -> String {
    match &report.result {
        Ok(r) => r.answer(false).expect("text answer"),
        Err(e) => panic!("turn failed: {e}"),
    }
}

fn quiet(_: Progress<'_>) -> Result<(), String> {
    Ok(())
}

#[test]
fn sessions_in_one_store_share_a_connection_steer_fork_and_close() {
    let lab = Lab::new();
    let store = lab.store();
    lab.daemon.fake.world().starts.push_back(Start::Hold);
    let held = store
        .start(&lab.selection(), &lab.root.join("work"))
        .expect("start held");
    let other = store
        .clone()
        .start(&lab.selection(), &lab.root.join("work"))
        .expect("start other");
    let (held_id, other_id) = (held.id().to_owned(), other.id().to_owned());
    let steering = held.steering();
    assert_eq!(steering.provider(), Some("codex-app-server"));
    let cancel = CancelToken::new();
    let (done, finished) = std::sync::mpsc::channel::<()>();
    let watchdog_cancel = cancel.clone();
    let watchdog = std::thread::spawn(move || {
        if matches!(
            finished.recv_timeout(Duration::from_secs(5)),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout)
        ) {
            watchdog_cancel.cancel();
        }
    });
    let (first, second) = std::thread::scope(|s| {
        let first = s.spawn(|| held.run_turn("long task", None, &mut quiet, &cancel));
        lab.wait_for("turn/start", 1);
        let second =
            s.spawn(|| other.run_turn("short task", None, &mut quiet, &CancelToken::new()));
        lab.wait_for("turn/start", 2);
        while steering.steer("prefer small diffs") != Ok(true) {
            assert!(!cancel.is_cancelled(), "timed out steering the held turn");
            std::thread::sleep(Duration::from_millis(5));
        }
        let steers = lab.daemon.fake.calls("turn/steer");
        let thread = steers[0]["threadId"].as_str().expect("steered thread");
        let turn = steers[0]["expectedTurnId"].as_str().expect("steered turn");
        lab.daemon.fake.complete(thread, turn, "steered");
        (first.join().expect("first"), second.join().expect("second"))
    });
    drop(done);
    watchdog.join().expect("watchdog");
    assert_eq!(answer(&first), "steered");
    assert_eq!(answer(&second), "hello <world>");
    assert!(first.resumable && second.resumable);
    assert_eq!(lab.daemon.fake.world().accepts, 1, "one shared connection");
    assert_eq!(
        steering.steer("late"),
        Ok(false),
        "a stale handle steers nothing"
    );

    let report = store
        .resume(
            &held_id,
            &ResumeRequest {
                access: Some(Access::ReadOnly),
                ..ResumeRequest::default()
            },
        )
        .expect("resume")
        .run_turn("review", None, &mut quiet, &CancelToken::new());
    assert_eq!(answer(&report), "hello <world>");

    let branch = store
        .fork(
            &held_id,
            &ResumeRequest {
                access: Some(Access::Workspace),
                ..ResumeRequest::default()
            },
        )
        .expect("fork");
    assert_eq!(branch.turn_policy().access, Access::Workspace);
    let branch_id = branch.id().to_owned();
    assert_eq!(
        answer(&branch.run_turn("branch work", None, &mut quiet, &CancelToken::new())),
        "hello <world>"
    );
    assert_eq!(lab.daemon.fake.calls("thread/fork").len(), 1);
    assert_eq!(
        lab.daemon.fake.calls("thread/fork")[0]["sandbox"],
        "workspace-write"
    );
    // Parent retains its own confirmed read-only policy rather than the child's fork override.
    let parent_again = store
        .resume(&held_id, &ResumeRequest::default())
        .expect("resume parent");
    assert_eq!(parent_again.turn_policy().access, Access::ReadOnly);
    drop(parent_again);

    for id in [&branch_id, &held_id, &other_id] {
        let closed = store.close(id, Duration::from_secs(5)).expect("close");
        assert!(!closed.release_unconfirmed);
    }
    assert_eq!(lab.daemon.fake.calls("thread/archive").len(), 3);
    assert_eq!(lab.daemon.starts(), 0);
}

#[test]
fn a_confirmed_cancellation_keeps_the_session_resumable() {
    let lab = Lab::new();
    let store = lab.store();
    let first = store
        .start(&lab.selection(), &lab.root.join("work"))
        .expect("start");
    let id = first.id().to_owned();
    assert_eq!(
        answer(&first.run_turn("one", None, &mut quiet, &CancelToken::new())),
        "hello <world>"
    );

    lab.daemon.fake.world().starts.push_back(Start::Hold);
    let cancel = CancelToken::new();
    let session = store
        .resume(&id, &ResumeRequest::default())
        .expect("resume");
    let report = std::thread::scope(|s| {
        let run = s.spawn(|| session.run_turn("two", None, &mut quiet, &cancel));
        lab.wait_for("turn/start", 2);
        cancel.cancel();
        run.join().expect("run")
    });
    match &report.result {
        Err(TurnError::Failed(e)) => assert_eq!(e, "context canceled"),
        other => panic!("{other:?}"),
    }
    assert!(report.resumable && report.pending_run.is_none());
    assert_eq!(lab.daemon.fake.calls("turn/interrupt").len(), 1);
    let report = store
        .resume(&id, &ResumeRequest::default())
        .expect("resume after cancel")
        .run_turn("three", None, &mut quiet, &CancelToken::new());
    assert_eq!(answer(&report), "hello <world>");
}
