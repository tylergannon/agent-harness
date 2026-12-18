//! Deterministic fixture tests for the app-server route against the shared
//! scripted daemon in `crates/fake-app-server`.

use std::fs;
use std::io;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use serde_json::json;

use fake_app_server::{Daemon, FTurn, Fake, Scratch, Start};

use super::rpc::Limits;
use super::{AppServer, AppServerConfig, Checkpoint, Client, SteerSlot, Tuning, Turn};
use crate::selection::Access;
use crate::turn::{CancelToken, OutputSchema, TurnError, TurnResult};

/// The responder and the configuration that reaches it.
struct Lab {
    fake: Fake,
    scratch: Scratch,
    config: AppServerConfig,
}

fn tuning() -> Tuning {
    Tuning {
        limits: Limits::default(),
        request: Duration::from_secs(5),
        control: Duration::from_secs(1),
        recovery_delay: Duration::from_millis(20),
        recovery_batch: Duration::from_secs(3),
        recovery_attempt: Duration::from_secs(1),
        busy_poll: Duration::from_millis(20),
        busy_wait: Duration::from_millis(400),
        detach: Duration::from_secs(1),
    }
}

impl Lab {
    fn new(down: bool) -> Self {
        let daemon = Daemon::new(down);
        let config = AppServerConfig {
            program: daemon.program.clone().into_os_string(),
            home: None,
            pass_env: Vec::new(),
        };
        Self {
            fake: daemon.fake,
            scratch: daemon.scratch,
            config,
        }
    }

    fn client(&self) -> Arc<Client> {
        Client::tuned(self.config.clone(), tuning())
    }

    fn workdir(&self) -> String {
        self.scratch.0.display().to_string()
    }
}

struct Outcome {
    result: Result<TurnResult, TurnError>,
    detach: String,
    kinds: Vec<String>,
    saves: Vec<Checkpoint>,
}

/// Runs one turn the way a session does.
fn run(
    app: &AppServer,
    native: &mut Option<Checkpoint>,
    workdir: &str,
    prompt: &str,
    schema: Option<&OutputSchema>,
    (cancel, steering): (&CancelToken, &SteerSlot),
    observe: &mut dyn FnMut(&crate::turn::Event) -> Result<(), String>,
) -> Outcome {
    let mut kinds = Vec::new();
    let mut saves = Vec::new();
    let mut save = |cp: &Checkpoint| {
        saves.push(cp.clone());
        Ok(())
    };
    let mut on_event = |e: &crate::turn::Event| {
        kinds.push(e.kind.clone());
        observe(e)
    };
    let (result, detach) = app.run(
        native,
        Turn {
            prompt,
            schema,
            model: "gpt-test",
            effort: "",
            workdir,
            save: &mut save,
            observe: &mut on_event,
            cancel,
            steering,
        },
    );
    Outcome {
        result,
        detach,
        kinds,
        saves,
    }
}

fn simple(
    app: &AppServer,
    native: &mut Option<Checkpoint>,
    workdir: &str,
    prompt: &str,
) -> Outcome {
    run(
        app,
        native,
        workdir,
        prompt,
        None,
        (&CancelToken::new(), &SteerSlot::default()),
        &mut |_| Ok(()),
    )
}

fn output(o: &Outcome) -> &str {
    match &o.result {
        Ok(r) => &r.output,
        Err(e) => panic!("turn failed: {e}"),
    }
}

#[test]
fn fresh_turn_checkpoints_identity_then_turn_and_projects_the_answer() {
    let lab = Lab::new(false);
    let client = lab.client();
    let app = AppServer::new(Arc::clone(&client), Some(Access::Full));
    let mut native = None;
    let o = simple(&app, &mut native, &lab.workdir(), "say hello");
    assert_eq!(output(&o), r#""hello <world>""#);
    assert_eq!(o.detach, "");
    // Identity is saved before dispatch, the admitted turn before settling.
    assert_eq!(o.saves[0].id, "thread-1");
    assert_eq!(o.saves[0].turn, "");
    assert_eq!(o.saves.last().expect("save").turn, "turn-2");
    let cp = native.expect("checkpoint");
    assert_eq!(cp.codex_home, "/fake/codex-home");
    assert!(
        o.kinds.contains(&"session.text.delta".to_owned()),
        "{:?}",
        o.kinds
    );
    assert!(
        o.kinds.contains(&"session.step.ended".to_owned()),
        "{:?}",
        o.kinds
    );
    // Access leaves the configured tools and servers alone.
    let start = &lab.fake.calls("thread/start")[0];
    assert_eq!(start["sandbox"], "danger-full-access");
    assert_eq!(start["approvalPolicy"], "never");
    assert!(start["config"].is_null(), "{start}");
    // turn/start leaves the thread's own permissions in force.
    let turn = &lab.fake.calls("turn/start")[0];
    assert!(turn.get("sandboxPolicy").is_none(), "{turn}");
    assert!(turn.get("approvalPolicy").is_none(), "{turn}");
    // The subscription is released. The open handle keeps the shared
    // connection, and the last handle's release closes it.
    assert_eq!(lab.fake.count("thread/unsubscribe"), 1);
    assert!(client.connected());
    drop(app);
    assert!(!client.connected());
    lab.fake.wait("the client to close", |w| {
        w.log.iter().any(|(_, m, _)| m == "<closed>")
    });
}

#[test]
fn resume_sends_only_explicit_access() {
    let lab = Lab::new(false);
    let client = lab.client();
    let opener = AppServer::new(Arc::clone(&client), Some(Access::ReadOnly));
    let mut native = None;
    output(&simple(&opener, &mut native, &lab.workdir(), "one"));
    assert_eq!(lab.fake.calls("thread/start")[0]["sandbox"], "read-only");
    let full = AppServer::new(Arc::clone(&client), Some(Access::Full));
    AppServer::validate(native.as_ref().expect("cp")).expect("identity");
    output(&simple(&full, &mut native, &lab.workdir(), "two"));
    let resume = &lab.fake.calls("thread/resume")[0];
    assert_eq!(resume["sandbox"], "danger-full-access");
    assert_eq!(resume["approvalPolicy"], "never");
    let later = AppServer::new(Arc::clone(&client), None);
    output(&simple(&later, &mut native, &lab.workdir(), "three"));
    let resume = &lab.fake.calls("thread/resume")[1];
    for key in ["sandbox", "approvalPolicy", "config"] {
        assert!(resume.get(key).is_none(), "{key}: {resume}");
    }
    for turn in lab.fake.calls("turn/start") {
        assert!(turn.get("sandboxPolicy").is_none(), "{turn}");
        assert!(turn.get("approvalPolicy").is_none(), "{turn}");
    }
}

#[test]
fn structured_output_is_raw_and_validated() {
    let lab = Lab::new(false);
    lab.fake.world().answer = r#"{"n":1}"#.into();
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let schema = OutputSchema::optional(Some(
        r#"{"type":"object","properties":{"n":{"type":"integer"}},"required":["n"]}"#,
    ))
    .expect("schema")
    .expect("present");
    let mut native = None;
    let o = run(
        &app,
        &mut native,
        &lab.workdir(),
        "n",
        Some(&schema),
        (&CancelToken::new(), &SteerSlot::default()),
        &mut |_| Ok(()),
    );
    assert_eq!(output(&o), r#"{"n":1}"#);
    assert_eq!(
        lab.fake.calls("turn/start")[0]["outputSchema"]["required"],
        json!(["n"])
    );
    lab.fake.world().answer = r#"{"n":"x"}"#.into();
    let o = run(
        &app,
        &mut native,
        &lab.workdir(),
        "n",
        Some(&schema),
        (&CancelToken::new(), &SteerSlot::default()),
        &mut |_| Ok(()),
    );
    assert!(
        matches!(o.result, Err(TurnError::InvalidOutput { .. })),
        "{:?}",
        o.result
    );
}

#[test]
fn concurrent_sessions_share_one_connection_and_ignore_foreign_threads() {
    let lab = Lab::new(false);
    lab.fake.world().foreign = true;
    let client = lab.client();
    let workdir = lab.workdir();
    let results: Vec<Outcome> = std::thread::scope(|s| {
        let handles: Vec<_> = (0..3)
            .map(|i| {
                let client = Arc::clone(&client);
                let workdir = workdir.clone();
                s.spawn(move || {
                    let app = AppServer::new(client, None);
                    let mut native = None;
                    simple(&app, &mut native, &workdir, &format!("task {i}"))
                })
            })
            .collect();
        handles
            .into_iter()
            .map(|h| h.join().expect("join"))
            .collect()
    });
    for o in &results {
        assert_eq!(output(o), r#""hello <world>""#);
    }
    assert_eq!(lab.fake.world().accepts, 1, "one shared connection");
    // A session without an access leaves the new thread to Codex.
    let start = &lab.fake.calls("thread/start")[0];
    for key in ["sandbox", "approvalPolicy", "config"] {
        assert!(start.get(key).is_none(), "{key}: {start}");
    }
}

#[test]
fn contending_starters_start_the_daemon_once() {
    let lab = Lab::new(true);
    let workdir = lab.workdir();
    std::thread::scope(|s| {
        for _ in 0..3 {
            let app = AppServer::new(lab.client(), Some(Access::Full));
            let workdir = workdir.clone();
            s.spawn(move || output(&simple(&app, &mut None, &workdir, "x")).to_owned());
        }
    });
    let starts = fs::read_to_string(lab.scratch.0.join("starts")).expect("starts");
    assert_eq!(starts.lines().count(), 1);
}

#[test]
fn close_never_starts_the_daemon_and_archives_only_an_idle_thread() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let mut native = None;
    output(&simple(&app, &mut native, &lab.workdir(), "x"));
    let cp = native.expect("cp");
    lab.fake
        .world()
        .threads
        .get_mut(&cp.id)
        .expect("thread")
        .active = true;
    let err = app
        .archive(&cp, Duration::from_secs(1))
        .expect_err("active");
    assert!(
        err.ends_with("has an active operation; wait for it to finish"),
        "{err}"
    );
    lab.fake
        .world()
        .threads
        .get_mut(&cp.id)
        .expect("thread")
        .active = false;
    app.archive(&cp, Duration::from_secs(1)).expect("archive");
    assert_eq!(
        lab.fake.calls("thread/archive"),
        vec![json!({"threadId": cp.id})]
    );
    // A missing rollout is already released.
    app.archive(&cp, Duration::from_secs(1))
        .expect("idempotent");
    fs::write(lab.scratch.0.join("down"), "").expect("down");
    let down = Lab {
        fake: lab.fake.clone(),
        scratch: Scratch::new(),
        config: lab.config.clone(),
    };
    let err = AppServer::new(down.client(), Some(Access::Full))
        .archive(&cp, Duration::from_secs(1))
        .expect_err("down");
    assert!(
        err.contains("unconfirmed") && err.contains("not running"),
        "{err}"
    );
    assert!(!lab.scratch.0.join("starts").exists());
}

#[test]
fn fork_allocates_an_independent_thread_and_archives_it_when_unsaved() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let mut native = None;
    output(&simple(&app, &mut native, &lab.workdir(), "x"));
    let parent = native.expect("cp");
    let child = app.fork(&parent, &mut |_| Ok(())).expect("fork");
    assert_ne!(child.id, parent.id);
    assert_eq!(
        lab.fake.calls("thread/fork")[0]["threadId"],
        parent.id.as_str()
    );
    let err = app
        .fork(&parent, &mut |_| Err(io::Error::other("disk full")))
        .expect_err("unsaved");
    assert!(
        err.to_string()
            .starts_with("save Codex app-server checkpoint: disk full"),
        "{err}"
    );
    let archived = lab.fake.calls("thread/archive");
    assert_eq!(archived.len(), 1);
    assert_ne!(archived[0]["threadId"], parent.id.as_str());
    assert_ne!(archived[0]["threadId"], child.id.as_str());
}

#[test]
fn lost_start_reply_settles_from_one_exact_new_turn_without_replay() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let mut native = None;
    output(&simple(&app, &mut native, &lab.workdir(), "first"));
    lab.fake.world().starts.push_back(Start::LoseReply);
    let o = simple(&app, &mut native, &lab.workdir(), "second");
    assert_eq!(output(&o), r#""hello <world>""#);
    assert_eq!(lab.fake.count("turn/start"), 2, "no replay");
    assert!(o.kinds.contains(&"session.connection".to_owned()));
    assert_eq!(native.expect("cp").turn, "turn-3");
}

#[test]
fn disconnect_after_admission_resubscribes_and_follows_the_running_turn() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    lab.fake.world().starts.push_back(Start::CloseAfterReply);
    let fake = lab.fake.clone();
    let finisher = std::thread::spawn(move || {
        // Complete only after the replacement connection subscribed.
        fake.wait("re-subscription", |w| {
            w.accepts == 2 && w.subs.get("thread-1").is_some_and(|s| s.contains(&2))
        });
        fake.complete("thread-1", "turn-2", "after loss");
    });
    let mut native = None;
    let o = simple(&app, &mut native, &lab.workdir(), "work");
    finisher.join().expect("finisher");
    assert_eq!(output(&o), r#""after loss""#);
    assert_eq!(lab.fake.count("turn/start"), 1, "no replay");
    let resumed = lab.fake.calls("thread/resume");
    assert_eq!(resumed[0]["excludeTurns"], true);
}

#[test]
fn recovered_active_turn_checks_history_when_no_terminal_event_arrives() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    lab.fake.world().starts.push_back(Start::CloseAfterReply);
    let fake = lab.fake.clone();
    let settle = std::thread::spawn(move || {
        fake.wait("the active full-history reply to be queued", |w| {
            w.log.iter().any(|(conn, method, params)| {
                *conn == 2 && method == "thread/turns/list" && params["itemsView"] == "full"
            })
        });
        let mut state = fake.world();
        let thread = state.threads.get_mut("thread-1").expect("owned thread");
        thread.active = false;
        thread.turns[0].status = "completed".to_owned();
        thread.turns[0]
            .items
            .push(json!({"type": "agentMessage", "phase": "final_answer", "text": "from history"}));
    });
    let cancel = CancelToken::new();
    let (done, finished) = std::sync::mpsc::channel::<()>();
    let watchdog = cancel.clone();
    let timer = std::thread::spawn(move || {
        if matches!(
            finished.recv_timeout(Duration::from_secs(3)),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout)
        ) {
            watchdog.cancel();
        }
    });
    let o = run(
        &app,
        &mut None,
        &lab.workdir(),
        "work",
        None,
        (&cancel, &SteerSlot::default()),
        &mut |_| Ok(()),
    );
    drop(done);
    timer.join().expect("watchdog");
    settle.join().expect("settled history");
    assert_eq!(output(&o), r#""from history""#);
    assert_eq!(lab.fake.count("turn/start"), 1);
}

#[test]
fn paused_recovery_continues_only_after_one_resume_confirmation() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let mut native = None;
    output(&simple(&app, &mut native, &lab.workdir(), "first"));
    // The start is lost and its turn interrupted: history holds the exact
    // prompt as a stopped turn, which recovery may not settle alone.
    lab.fake
        .world()
        .starts
        .extend([Start::LoseReplyIdle, Start::CloseAfterReply]);
    let steering = SteerSlot::default();
    let fake = lab.fake.clone();
    let operator = steering.clone();
    let cancel = CancelToken::new();
    let operator_cancel = cancel.clone();
    let confirm = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            match operator.steer("keep going") {
                Err(e) if e.contains("recovery is paused") => break,
                _ => assert!(Instant::now() < deadline, "never paused"),
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(
            fake.count("turn/start"),
            2,
            "automatic recovery started nothing"
        );
        assert_eq!(operator.steer(" resume\n"), Ok(true));
        // Complete the follow-up only after the client automatically
        // reconnects, without a second confirmation.
        while Instant::now() < deadline {
            if fake
                .world()
                .subs
                .get("thread-1")
                .is_some_and(|s| s.contains(&3))
            {
                fake.complete("thread-1", "turn-4", "follow-up recovered");
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        operator_cancel.cancel();
    });
    let o = run(
        &app,
        &mut native,
        &lab.workdir(),
        "second",
        None,
        (&cancel, &steering),
        &mut |_| Ok(()),
    );
    confirm.join().expect("operator");
    assert_eq!(output(&o), r#""follow-up recovered""#);
    let starts = lab.fake.calls("turn/start");
    assert_eq!(starts.len(), 3);
    let text = starts[2]["input"][0]["text"].as_str().expect("text");
    assert!(
        text.starts_with("The connection was lost during this task.")
            && text.ends_with("\n\nsecond"),
        "{text}"
    );
    assert!(
        o.saves
            .windows(2)
            .any(|checkpoints| checkpoints[0].turn.is_empty() && checkpoints[1].turn == "turn-4")
    );
}

#[test]
fn recovery_cancels_a_stalled_owned_discovery() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    lab.fake.world().starts.push_back(Start::CloseAfterReply);
    let cancel = CancelToken::new();
    let cancel_in_thread = cancel.clone();
    let marker = lab.scratch.0.join("version-pid");
    let (done, finished) = std::sync::mpsc::channel::<()>();
    let canceller = std::thread::spawn(move || {
        let end = Instant::now() + Duration::from_secs(2);
        loop {
            if let Ok(pid) = fs::read_to_string(&marker)
                && let Ok(pid) = pid.trim().parse::<u32>()
            {
                cancel_in_thread.cancel();
                return Some(pid);
            }
            match finished.recv_timeout(Duration::from_millis(5)) {
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) if Instant::now() < end => {}
                _ => {
                    cancel_in_thread.cancel();
                    return None;
                }
            }
        }
    });
    let start = Instant::now();
    let work = lab.workdir();
    let mut native = None;
    let o = run(
        &app,
        &mut native,
        &work,
        "work",
        None,
        (&cancel, &SteerSlot::default()),
        &mut |e| {
            if e.kind == "session.connection" {
                fs::write(lab.scratch.0.join("stall-version"), "").map_err(|e| e.to_string())?;
            }
            Ok(())
        },
    );
    drop(done);
    let pid = canceller
        .join()
        .expect("canceller")
        .expect("fake discovery started");
    assert!(
        start.elapsed() < Duration::from_secs(1),
        "{:?}",
        start.elapsed()
    );
    assert!(
        matches!(
            o.result,
            Err(TurnError::DeliveryUncertain { accepted: true, .. })
        ),
        "{:?}",
        o.result
    );
    let pid = nix::unistd::Pid::from_raw(i32::try_from(pid).expect("pid"));
    assert_eq!(
        nix::sys::signal::kill(pid, None),
        Err(nix::errno::Errno::ESRCH)
    );
    assert_eq!(lab.fake.count("turn/start"), 1);
    assert_eq!(lab.fake.world().accepts, 1);
    let close = Instant::now();
    let close_error = app
        .archive(&native.expect("checkpoint"), Duration::from_millis(120))
        .expect_err("stalled close");
    assert!(
        close_error.contains("context deadline exceeded"),
        "{close_error}"
    );
    assert!(
        close.elapsed() < Duration::from_secs(1),
        "{:?}",
        close.elapsed()
    );
    assert_eq!(lab.fake.count("thread/archive"), 0);
}

#[test]
fn unmaterialized_history_cannot_authorize_a_follow_up() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    lab.fake
        .world()
        .starts
        .push_back(Start::LoseReplyUnmaterialized);
    let cancel = CancelToken::new();
    let steering = SteerSlot::default();
    let mut pauses = 0;
    let o = run(
        &app,
        &mut None,
        &lab.workdir(),
        "work",
        None,
        (&cancel, &steering),
        &mut |e| {
            if e.kind == "session.connection" && e.data.get().contains(r#""state":"paused""#) {
                pauses += 1;
                if pauses == 1 {
                    assert_eq!(steering.steer("resume"), Ok(true));
                    assert_eq!(steering.steer("resume"), Ok(false));
                } else {
                    cancel.cancel();
                }
            }
            Ok(())
        },
    );
    assert_eq!(pauses, 2);
    assert_eq!(lab.fake.count("turn/start"), 1);
    assert!(matches!(
        o.result,
        Err(TurnError::DeliveryUncertain {
            accepted: false,
            ..
        })
    ));
}

#[test]
fn allocation_identity_is_saved_before_registration_on_a_closed_connection() {
    let lab = Lab::new(false);
    let client = lab.client();
    let app = AppServer::new(Arc::clone(&client), Some(Access::Full));
    lab.fake.world().close_after_thread_start = true;
    let mut native = None;
    let mut saved = None;
    let workdir = lab.workdir();
    let (outcome, _) = app.run(
        &mut native,
        Turn {
            prompt: "work",
            schema: None,
            model: "gpt-test",
            effort: "",
            workdir: &workdir,
            save: &mut |checkpoint| {
                lab.fake.wait("thread allocation connection to close", |w| {
                    w.log.iter().any(|(_, method, _)| method == "<closed>")
                });
                let deadline = Instant::now() + Duration::from_secs(1);
                while client
                    .pool()
                    .conn
                    .as_ref()
                    .is_some_and(|conn| conn.dead().is_none())
                {
                    assert!(Instant::now() < deadline, "driver did not observe closure");
                    std::thread::yield_now();
                }
                saved = Some(checkpoint.clone());
                Ok(())
            },
            observe: &mut |_| Ok(()),
            cancel: &CancelToken::new(),
            steering: &SteerSlot::default(),
        },
    );
    assert_eq!(saved.as_ref().map(|cp| cp.id.as_str()), Some("thread-1"));
    assert_eq!(saved, native);
    assert!(
        matches!(
            outcome,
            Err(TurnError::DeliveryUncertain {
                accepted: false,
                ..
            })
        ),
        "{outcome:?}"
    );
    assert_eq!(lab.fake.count("turn/start"), 0);
}

#[test]
fn cancellation_interrupts_the_admitted_turn_while_the_observer_blocks() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    lab.fake.world().starts.push_back(Start::Hold);
    let cancel = CancelToken::new();
    let release = Arc::new((Mutex::new(false), Condvar::new()));
    let fake = lab.fake.clone();
    let (gate, canceller) = (Arc::clone(&release), cancel.clone());
    let control = std::thread::spawn(move || {
        fake.wait("dispatch", |w| {
            w.log.iter().any(|(_, m, _)| m == "turn/start")
        });
        canceller.cancel();
        // The interrupt arrives while the observer is still blocked.
        fake.wait("interrupt", |w| {
            w.log.iter().any(|(_, m, _)| m == "turn/interrupt")
        });
        *gate.0.lock().expect("gate") = true;
        gate.1.notify_all();
    });
    let mut first = true;
    let mut native = None;
    let o = run(
        &app,
        &mut native,
        &lab.workdir(),
        "long",
        None,
        (&cancel, &SteerSlot::default()),
        &mut |_| {
            if std::mem::take(&mut first) {
                let mut open = release.0.lock().expect("gate");
                while !*open {
                    open = release.1.wait(open).expect("gate");
                }
            }
            Ok(())
        },
    );
    control.join().expect("control");
    let _ = o.kinds;
    match o.result {
        Err(TurnError::Failed(e)) => assert_eq!(e, "context canceled"),
        other => panic!("{other:?}"),
    }
    assert_eq!(lab.fake.calls("turn/interrupt")[0]["turnId"], "turn-2");
}

#[test]
fn unconfirmed_cancellation_is_uncertain() {
    let lab = Lab::new(false);
    let mut w = lab.fake.world();
    w.starts.push_back(Start::Hold);
    w.ignore_interrupt = true;
    drop(w);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let cancel = CancelToken::new();
    let (fake, canceller) = (lab.fake.clone(), cancel.clone());
    std::thread::spawn(move || {
        fake.wait("dispatch", |w| {
            w.log.iter().any(|(_, m, _)| m == "turn/start")
        });
        canceller.cancel();
    });
    let o = run(
        &app,
        &mut None,
        &lab.workdir(),
        "long",
        None,
        (&cancel, &SteerSlot::default()),
        &mut |_| Ok(()),
    );
    match o.result {
        Err(TurnError::DeliveryUncertain {
            request_id,
            accepted,
            reason,
        }) => {
            assert_eq!((request_id.as_str(), accepted), ("turn-2", true));
            assert!(
                reason.ends_with("the native turn may still be running"),
                "{reason}"
            );
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn server_requests_are_refused_and_the_turn_is_stopped() {
    let lab = Lab::new(false);
    lab.fake.world().starts.push_back(Start::Request);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let o = simple(&app, &mut None, &lab.workdir(), "approve?");
    match o.result {
        Err(TurnError::Failed(e)) => assert_eq!(
            e,
            r#"codex: unexpected interactive request "item/commandExecution/requestApproval""#
        ),
        other => panic!("{other:?}"),
    }
    let replies = lab.fake.calls("<reply>");
    assert_eq!(replies[0]["result"]["decision"], "decline");
    assert!(
        o.kinds.contains(&"session.permission.asked".to_owned())
            || o.kinds
                .iter()
                .any(|k| k.contains("approval") || k.contains("permission")),
        "{:?}",
        o.kinds
    );
    assert_eq!(lab.fake.count("turn/interrupt"), 1);
}

#[test]
fn observer_failure_after_dispatch_stops_and_stays_unresolved() {
    let lab = Lab::new(false);
    lab.fake.world().starts.push_back(Start::Hold);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let fake = lab.fake.clone();
    std::thread::spawn(move || {
        fake.wait("dispatch", |w| {
            w.log.iter().any(|(_, m, _)| m == "turn/start")
        });
        let item = json!({"threadId": "thread-1", "turnId": "turn-2", "itemId": "m", "delta": "x"});
        let w = fake.world();
        Fake::notify(&w, "thread-1", "item/agentMessage/delta", item);
    });
    let o = run(
        &app,
        &mut None,
        &lab.workdir(),
        "x",
        None,
        (&CancelToken::new(), &SteerSlot::default()),
        &mut |_| Err("sink closed".into()),
    );
    match o.result {
        Err(TurnError::DeliveryUncertain {
            request_id,
            accepted: true,
            reason,
        }) => {
            assert_eq!(request_id, "turn-2");
            assert!(reason.starts_with("sink closed"), "{reason}");
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(lab.fake.count("turn/interrupt"), 1);
}

#[test]
fn busy_threads_are_awaited_and_only_our_turn_is_interrupted() {
    let lab = Lab::new(false);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let mut native = None;
    output(&simple(&app, &mut native, &lab.workdir(), "first"));
    let id = native.as_ref().expect("cp").id.clone();
    let busy = |turn: &str| {
        let mut w = lab.fake.world();
        let t = w.threads.get_mut(&id).expect("thread");
        t.active = true;
        t.turns.push(FTurn {
            id: turn.into(),
            status: "inProgress".into(),
            items: Vec::new(),
        });
    };
    // Another caller's turn is never interrupted; nothing is dispatched.
    busy("theirs");
    let o = simple(&app, &mut native, &lab.workdir(), "second");
    match o.result {
        Err(TurnError::Failed(e)) => assert!(
            e.contains("is still running turn theirs; no prompt was submitted"),
            "{e}"
        ),
        other => panic!("{other:?}"),
    }
    assert_eq!(
        (
            lab.fake.count("turn/interrupt"),
            lab.fake.count("turn/start")
        ),
        (0, 1)
    );
    lab.fake.finish(&id, "theirs", "completed");
    // Our own retained turn is stopped before the next dispatch.
    let ours = native.as_ref().expect("cp").turn.clone();
    lab.fake
        .world()
        .threads
        .get_mut(&id)
        .expect("thread")
        .turns
        .retain(|t| t.id != ours);
    busy(&ours);
    output(&simple(&app, &mut native, &lab.workdir(), "third"));
    assert_eq!(lab.fake.calls("turn/interrupt")[0]["turnId"], ours.as_str());
}

#[test]
fn steering_targets_the_running_turn_and_stale_handles_report_false() {
    let lab = Lab::new(false);
    lab.fake.world().starts.push_back(Start::Hold);
    let app = AppServer::new(lab.client(), Some(Access::Full));
    let steering = SteerSlot::default();
    assert_eq!(steering.steer("early"), Ok(false));
    let (fake, handle) = (lab.fake.clone(), steering.clone());
    let driver = std::thread::spawn(move || {
        fake.wait("dispatch", |w| {
            w.log.iter().any(|(_, m, _)| m == "turn/start")
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        while handle.steer("focus") != Ok(true) {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(5));
        }
        fake.complete("thread-1", "turn-2", "steered");
    });
    let o = run(
        &app,
        &mut None,
        &lab.workdir(),
        "x",
        None,
        (&CancelToken::new(), &steering),
        &mut |_| Ok(()),
    );
    driver.join().expect("driver");
    assert_eq!(output(&o), r#""steered""#);
    let steer = &lab.fake.calls("turn/steer")[0];
    assert_eq!(
        (
            steer["expectedTurnId"].as_str(),
            steer["input"][0]["text"].as_str()
        ),
        (Some("turn-2"), Some("focus"))
    );
    assert_eq!(steering.steer("late"), Ok(false));
}

#[test]
fn a_slow_observer_loses_only_display_frames_and_is_told() {
    let lab = Lab::new(false);
    lab.fake.world().starts.push_back(Start::Hold);
    let limits = Limits {
        route_messages: 4,
        ..Limits::default()
    };
    let client = Client::tuned(lab.config.clone(), Tuning { limits, ..tuning() });
    let app = AppServer::new(client, Some(Access::Full));
    let fake = lab.fake.clone();
    let flooded = Arc::new((Mutex::new(false), Condvar::new()));
    let gate = Arc::clone(&flooded);
    std::thread::spawn(move || {
        fake.wait("dispatch", |w| {
            w.log.iter().any(|(_, m, _)| m == "turn/start")
        });
        {
            let w = fake.world();
            for i in 0..40 {
                let delta = json!({"threadId": "thread-1", "turnId": "turn-2", "itemId": "r", "delta": format!("{i} ")});
                Fake::notify(&w, "thread-1", "item/reasoning/summaryTextDelta", delta);
            }
        }
        fake.complete("thread-1", "turn-2", "kept");
        // The reply to a thread-less probe proves every earlier frame was read.
        fake.wait("the probe reply", |w| {
            w.log
                .iter()
                .any(|(_, m, p)| m == "<reply>" && p["id"] == "probe")
        });
        *gate.0.lock().expect("gate") = true;
        gate.1.notify_all();
    });
    let observer_lab = lab.fake.clone();
    let mut blocked = true;
    let o = run(
        &app,
        &mut None,
        &lab.workdir(),
        "x",
        None,
        (&CancelToken::new(), &SteerSlot::default()),
        &mut |e| {
            if std::mem::take(&mut blocked) {
                // Hold the reader until the flood and completion were queued.
                observer_lab.wait("completion", |w| {
                    w.threads.get("thread-1").is_some_and(|t| !t.active)
                });
                let w = observer_lab.world();
                let conn = w.conns.keys().copied().next().expect("conn");
                Fake::send(
                    &w,
                    conn,
                    &json!({"id": "probe", "method": "probe/ping", "params": {}}),
                );
                drop(w);
                let mut open = flooded.0.lock().expect("gate");
                while !*open {
                    open = flooded.1.wait(open).expect("gate");
                }
            }
            let _ = e;
            Ok(())
        },
    );
    assert_eq!(output(&o), r#""kept""#);
    assert!(
        o.kinds.contains(&"session.connection".to_owned()),
        "{:?}",
        o.kinds
    );
}

#[test]
fn retired_route_is_replaced_before_reconciliation_reads_stale_history() {
    let lab = Lab::new(false);
    let limits = Limits {
        route_messages: 2,
        ..Limits::default()
    };
    let client = Client::tuned(lab.config.clone(), Tuning { limits, ..tuning() });
    let app = AppServer::new(client, Some(Access::Full));
    lab.fake.world().starts.push_back(Start::HoldWithTool);
    let cancel = CancelToken::new();
    let watchdog = cancel.clone();
    let (done, finished) = std::sync::mpsc::channel::<()>();
    let timer = std::thread::spawn(move || {
        if matches!(
            finished.recv_timeout(Duration::from_secs(3)),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout)
        ) {
            watchdog.cancel();
        }
    });
    let mut flood = true;
    let o = run(
        &app,
        &mut None,
        &lab.workdir(),
        "work",
        None,
        (&cancel, &SteerSlot::default()),
        &mut |_| {
            if std::mem::take(&mut flood) {
                let mut w = lab.fake.world();
                for id in ["one", "two", "three"] {
                    Fake::notify(
                        &w,
                        "thread-1",
                        "item/started",
                        json!({
                            "threadId": "thread-1", "turnId": "turn-2",
                            "item": {"type": "commandExecution", "id": id, "command": "test"}
                        }),
                    );
                }
                w.full_history_notices = vec![
                    json!({"method": "item/completed", "params": {"threadId": "thread-1", "turnId": "turn-2",
                    "item": {"type": "agentMessage", "id": "answer", "phase": "final_answer", "text": "from replacement route"}}}),
                    json!({"method": "turn/completed", "params": {"threadId": "thread-1", "turn": {"id": "turn-2", "status": "completed"}}}),
                ];
                Fake::send(
                    &w,
                    1,
                    &json!({"id": "overflow-barrier", "method": "probe/ping"}),
                );
                drop(w);
                lab.fake.wait("overflow frames to be consumed", |w| {
                    w.log.iter().any(|(_, method, reply)| {
                        method == "<reply>" && reply["id"] == "overflow-barrier"
                    })
                });
            }
            Ok(())
        },
    );
    drop(done);
    timer.join().expect("watchdog");
    assert_eq!(output(&o), r#""from replacement route""#);
    assert_eq!(lab.fake.world().accepts, 1);
    assert_eq!(lab.fake.count("turn/start"), 1);
}

#[test]
fn go_checkpoints_load_without_their_permissions() {
    for legacy in [
        r#"{"CommonPolicy":true,"Sandbox":2,"ID":"t","Model":"m","Effort":"","Workdir":"/w"}"#,
        r#"{"Sandbox":1,"ID":"t","Model":"m","Effort":"","Workdir":"/w"}"#,
    ] {
        let go: Checkpoint = serde_json::from_str(legacy).expect("go checkpoint");
        AppServer::validate(&go).expect("identity");
        assert_eq!(
            serde_json::to_string(&go).expect("encode"),
            r#"{"ID":"t","Model":"m","Effort":"","Workdir":"/w"}"#
        );
    }
}

#[test]
fn an_unreachable_daemon_fails_before_dispatch() {
    let scratch = Scratch::new();
    let app = AppServer::new(
        Client::tuned(
            AppServerConfig {
                program: scratch.0.join("missing").into_os_string(),
                ..AppServerConfig::default()
            },
            tuning(),
        ),
        Some(Access::Full),
    );
    let mut native = None;
    let o = simple(&app, &mut native, &scratch.0.display().to_string(), "x");
    match o.result {
        Err(TurnError::Failed(e)) => assert!(
            e.starts_with("codex: app-server daemon version: exec:"),
            "{e}"
        ),
        other => panic!("{other:?}"),
    }
    assert!(native.is_none() && o.saves.is_empty());
}

#[test]
fn supervised_operations_gate_rotation_and_release_idle_children() {
    use super::supervisor;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::sync::atomic::{AtomicBool, Ordering};

    let lab = Lab::new(false);
    let temp = tempfile::Builder::new()
        .prefix("ah")
        .tempdir_in("/tmp")
        .expect("short directory");
    let dir = temp.path();
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).expect("private");
    let link = dir.join("codex");
    let select = |name: &str, version: &str| {
        let bin = dir.join(name);
        // Forward the child's private endpoint to the scripted responder.
        // The shell and its extra helper belong to the new process group.
        let script = format!(
            r#"#!/bin/sh
if [ "$1" = --version ]; then echo "codex-cli {version}"; exit; fi
[ "$1 $2" = "app-server --listen" ] || exit 9
echo '{name}' >> '{}/starts'
trap 'exit 0' HUP
sleep 60 &
ln -s '{}/d.sock' "${{3#unix://}}"
wait
"#,
            dir.display(),
            lab.scratch.0.display()
        );
        fs::write(&bin, script).expect("script");
        fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).expect("executable");
        symlink(&bin, dir.join("new")).expect("link");
        fs::rename(dir.join("new"), &link).expect("atomic switch");
    };
    let starts = || fs::read_to_string(dir.join("starts")).unwrap_or_default();
    let wait_for = |condition: &dyn Fn() -> bool| {
        let deadline = Instant::now() + Duration::from_secs(6);
        while !condition() {
            assert!(
                Instant::now() < deadline,
                "supervisor timeout: {}",
                starts()
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    select("first", "0.177.4");
    let stop = AtomicBool::new(false);
    // Ensure the owner loop stops on an assertion failure, too.
    struct Stop<'a>(&'a AtomicBool);
    impl Drop for Stop<'_> {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Relaxed);
        }
    }
    std::thread::scope(|scope| {
        let owner = scope.spawn(|| supervisor::serve(dir, &stop, Duration::from_millis(500)));
        let guard = Stop(&stop);
        wait_for(&|| dir.join("control.sock").exists());
        assert!(supervisor::serve(dir, &AtomicBool::new(true), Duration::ZERO).is_err());
        let get = |start, ms| {
            supervisor::acquire(
                dir,
                start,
                Instant::now() + Duration::from_millis(ms),
                &CancelToken::new(),
            )
        };
        assert!(matches!(
            get(false, 500),
            Err(super::ConnectError::NotRunning)
        ));
        assert_eq!(starts(), "");
        let app = AppServer::new(
            Client::configured(AppServerConfig::default(), tuning(), Some(dir.into())),
            None,
        );
        let mut native = None;
        let work = lab.workdir();
        lab.fake.world().starts.push_back(Start::HoldWithTool);
        let mut checked = false;
        let one = run(
            &app,
            &mut native,
            &work,
            "one",
            None,
            (&CancelToken::new(), &SteerSlot::default()),
            &mut |_| {
                if !std::mem::replace(&mut checked, true) {
                    lab.fake
                        .wait("held turn", |w| w.threads.values().any(|t| t.active));
                    // A second independent operation shares this generation.
                    drop(get(true, 3000).expect("second process permit"));
                    assert_eq!(starts(), "first\n");
                    select("second", "0.177.4");
                    // Even a pooled connection must wait. The original
                    // turn outlives the idle interval with no CPU activity.
                    let waiting = app.client.lease().connect(
                        true,
                        Instant::now() + Duration::from_millis(750),
                        &CancelToken::new(),
                    );
                    assert!(
                        waiting
                            .expect_err("bounded gate")
                            .to_string()
                            .contains("deadline")
                    );
                    assert_eq!(starts(), "first\n");
                    lab.fake.complete("thread-1", "turn-2", "finished once");
                }
                Ok(())
            },
        );
        assert_eq!(output(&one), r#""finished once""#);
        assert!(simple(&app, &mut native, &work, "two").result.is_ok());
        assert_eq!(starts(), "first\nsecond\n");
        assert_eq!(lab.fake.count("turn/start"), 2);
        // A retained session is not an active task.
        wait_for(&|| {
            !dir.read_dir()
                .expect("directory")
                .flatten()
                .any(|item| item.file_name().to_string_lossy().starts_with("gen-"))
        });
        assert!(matches!(
            get(false, 500),
            Err(super::ConnectError::NotRunning)
        ));
        select("mismatch", "0.177.5");
        let failed = simple(&app, &mut native, &work, "never sent");
        assert!(
            failed
                .result
                .expect_err("version mismatch")
                .to_string()
                .contains("expected Codex")
        );
        assert_eq!(lab.fake.count("turn/start"), 2);
        select("fixed", "0.177.4");
        assert!(simple(&app, &mut native, &work, "three").result.is_ok());
        assert_eq!(lab.fake.count("turn/start"), 3);
        assert_eq!(starts(), "first\nsecond\nmismatch\nfixed\n");
        drop(guard);
        owner.join().expect("owner").expect("clean exit");
    });

    let log = fs::read_to_string(dir.join("lifecycle.log")).expect("lifecycle log");
    let events: Vec<_> = log
        .lines()
        .filter(|line| line.contains("event=drain ") || line.contains("event=reaped "))
        .collect();
    assert_eq!(events.len(), 7, "{log}");
    for (i, reason) in [(0, "binary_changed"), (2, "idle"), (5, "shutdown")] {
        let pid = events[i]
            .split_whitespace()
            .find(|field| field.starts_with("pid="))
            .expect("child pid");
        assert!(
            events[i].contains(&format!("event=drain {pid} reason={reason} signal=HUP")),
            "{log}"
        );
        assert!(
            events[i + 1].contains(&format!("event=reaped {pid} reason={reason} success=true")),
            "{log}"
        );
    }
    let idle_ms: u64 = events[2]
        .split_once("idle_ms=")
        .expect("idle interval")
        .1
        .parse()
        .expect("milliseconds");
    assert!(idle_ms >= 500);
    assert!(events[4].contains("reason=startup_failed"));
    assert!(log.contains("event=start_failed"));
    assert!(!log.contains("finished once"));
}
