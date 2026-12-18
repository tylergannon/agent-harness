//! Codex app-server sessions through the `agent` command, against the
//! scripted daemon in `crates/fake-app-server`. Each command is its own
//! process and client connection; the daemon outlives them all.
#![cfg(unix)]

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};

use fake_app_server::{Daemon, Start};
use serde_json::{Value, json};

struct FixtureChild(Option<Child>);

impl FixtureChild {
    fn id(&self) -> u32 {
        self.0.as_ref().expect("child").id()
    }

    fn wait_with_output(mut self) -> io::Result<Output> {
        self.0.take().expect("child").wait_with_output()
    }
}

impl Drop for FixtureChild {
    fn drop(&mut self) {
        if let Some(mut child) = self.0.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

struct Lab {
    _dir: tempfile::TempDir,
    root: PathBuf,
    daemon: Daemon,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = fs::canonicalize(dir.path()).expect("canonical tempdir");
        for sub in ["home", "work"] {
            fs::create_dir(root.join(sub)).expect("lab directory");
        }
        Self {
            _dir: dir,
            root,
            daemon: Daemon::new(false),
        }
    }

    fn command(&self, args: &[&str]) -> Command {
        let bin = self.daemon.program.parent().expect("bin");
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_agent"));
        cmd.env_clear()
            .env("HOME", self.root.join("home"))
            .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
            .current_dir(self.root.join("work"))
            .arg("--state-dir")
            .arg(self.root.join("state"))
            .args(args);
        cmd
    }

    fn run(&self, args: &[&str]) -> Output {
        self.command(args).output().expect("run agent")
    }

    fn spawn(&self, args: &[&str]) -> FixtureChild {
        FixtureChild(Some(
            self.command(args)
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .expect("spawn agent"),
        ))
    }

    fn session_dir(&self, id: &str) -> PathBuf {
        self.root.join("state/sessions").join(id)
    }

    fn calls(&self, method: &str) -> Vec<Value> {
        self.daemon.fake.calls(method)
    }

    fn wait_for(&self, method: &str, n: usize) {
        self.daemon.fake.wait(method, |w| {
            w.log.iter().filter(|(_, m, _)| m == method).count() >= n
        });
    }
}

fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

fn stdout(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).into_owned()
}

fn session_id(diag: &str) -> String {
    diag.lines()
        .find_map(|l| l.strip_prefix("Session: "))
        .expect("session line")
        .to_owned()
}

fn read_json(path: &Path) -> Value {
    serde_json::from_str(&fs::read_to_string(path).expect("read")).expect("decode")
}

fn ok(out: &Output) {
    assert!(out.status.success(), "{}", stderr(out));
}

#[test]
fn full_access_structured_fork_and_close_across_processes() {
    let lab = Lab::new();
    let out = lab.run(&[
        "--provider",
        "codex-app-server",
        "--model",
        "gpt-test",
        "make it",
    ]);
    ok(&out);
    assert_eq!(stdout(&out), "hello <world>\n");
    let id = session_id(&stderr(&out));
    let native = read_json(&lab.session_dir(&id).join("native.json"));
    assert_eq!(native["ID"], "thread-1");
    assert!(native.get("CommonPolicy").is_none() && native.get("Sandbox").is_none());
    let opened = &lab.calls("thread/start")[0];
    assert_eq!(opened["sandbox"], "danger-full-access");
    assert_eq!(opened["approvalPolicy"], "never");

    // The resumed thread gets the prompt as given and keeps the
    // permissions Codex holds for it: no request overrides them, and the
    // configured tools and servers are left alone.
    let out = lab.run(&["--resume", &id, "think"]);
    ok(&out);
    let start = &lab.calls("turn/start")[1];
    assert_eq!(start["input"][0]["text"], "think");
    let resume = &lab.calls("thread/resume")[0];
    for call in [start, resume] {
        for key in ["sandbox", "sandboxPolicy", "approvalPolicy", "config"] {
            assert!(call.get(key).is_none(), "{key}: {call}");
        }
    }

    lab.daemon.fake.world().answer = r#"{"n":1}"#.into();
    let schema = r#"{"type":"object","properties":{"n":{"type":"integer"}},"required":["n"]}"#;
    let out = lab.run(&["--resume", &id, "--output-schema", schema, "count"]);
    ok(&out);
    assert_eq!(stdout(&out), "{\"n\":1}\n");

    let out = lab.run(&["--fork", &id, "branch"]);
    ok(&out);
    let fork = session_id(&stderr(&out));
    assert_ne!(fork, id);
    let forked = read_json(&lab.session_dir(&fork).join("native.json"));
    assert_ne!(forked["ID"], native["ID"]);
    let forked_call = &lab.calls("thread/fork")[0];
    assert_eq!(forked_call["threadId"], "thread-1");
    assert!(forked_call.get("sandbox").is_none() && forked_call.get("approvalPolicy").is_none());
    assert!(
        read_json(&lab.session_dir(&fork).join("session.json"))
            .get("Access")
            .is_none()
    );

    for session in [&fork, &id] {
        let out = lab.run(&["--close", session]);
        ok(&out);
        assert!(stderr(&out).ends_with(&format!("Closed session {session}\n")));
    }
    let archived: Vec<Value> = lab
        .calls("thread/archive")
        .into_iter()
        .map(|p| p["threadId"].clone())
        .collect();
    assert_eq!(archived, vec![forked["ID"].clone(), json!("thread-1")]);
    // Every process used its own connection; none stopped the daemon.
    assert_eq!(lab.daemon.fake.world().accepts, 6);
    assert_eq!(lab.daemon.starts(), 0);
}

#[test]
fn workspace_access_opens_the_native_sandbox_and_only_explicit_access_overrides_it() {
    let lab = Lab::new();
    let out = lab.run(&[
        "--provider",
        "codex-app-server",
        "--access",
        "workspace",
        "--model",
        "gpt-test",
        "x",
    ]);
    ok(&out);
    let start = &lab.calls("thread/start")[0];
    assert_eq!(start["sandbox"], "workspace-write");
    assert!(start.get("config").is_none());
    let id = session_id(&stderr(&out));
    let native = read_json(&lab.session_dir(&id).join("native.json"));
    assert!(native.get("CommonPolicy").is_none() && native.get("Sandbox").is_none());
    ok(&lab.run(&["--resume", &id, "y"]));
    let resume = &lab.calls("thread/resume")[0];
    assert!(resume.get("sandbox").is_none(), "{resume}");
    for turn in lab.calls("turn/start") {
        assert!(turn.get("sandboxPolicy").is_none(), "{turn}");
    }
    assert!(
        read_json(&lab.session_dir(&id).join("session.json"))
            .get("Access")
            .is_none()
    );

    // Explicit access on a resume or fork sends the native settings with
    // that invocation's thread call only; the next plain resume sends none.
    let last = |method: &str| lab.calls(method).last().cloned().expect(method);
    ok(&lab.run(&["--resume", &id, "--access", "read-only", "z"]));
    let resume = last("thread/resume");
    assert_eq!(resume["sandbox"], "read-only");
    assert_eq!(resume["approvalPolicy"], "never");
    let out = lab.run(&["--fork", &id, "--access", "full", "branch"]);
    ok(&out);
    let fork = session_id(&stderr(&out));
    let forked = last("thread/fork");
    assert_eq!(forked["sandbox"], "danger-full-access");
    assert_eq!(forked["approvalPolicy"], "never");
    assert_eq!(last("thread/resume")["sandbox"], "danger-full-access");
    let resumes = lab.calls("thread/resume").len();
    ok(&lab.run(&["--resume", &fork, "again"]));
    let calls = lab.calls("thread/resume");
    assert_eq!(calls.len(), resumes + 1);
    let resume = calls.last().expect("plain resume");
    assert!(resume.get("sandbox").is_none() && resume.get("approvalPolicy").is_none());
    for turn in lab.calls("turn/start") {
        assert!(turn.get("sandboxPolicy").is_none(), "{turn}");
    }
    for session in [&id, &fork] {
        assert!(
            read_json(&lab.session_dir(session).join("session.json"))
                .get("Access")
                .is_none()
        );
    }
}

#[test]
fn fork_without_an_ack_retains_a_closable_branch_without_guessing_native_identity() {
    let lab = Lab::new();
    let parent = lab.run(&[
        "--provider",
        "codex-app-server",
        "--model",
        "gpt-test",
        "start",
    ]);
    ok(&parent);
    let parent = session_id(&stderr(&parent));
    lab.daemon.fake.world().lose_fork_reply = true;
    let fork = lab.run(&["--fork", &parent, "work"]);
    let diag = stderr(&fork);
    assert!(!fork.status.success(), "{diag}");
    let branch = fs::read_dir(lab.root.join("state/sessions"))
        .expect("sessions")
        .map(|entry| {
            entry
                .expect("session")
                .file_name()
                .into_string()
                .expect("id")
        })
        .find(|id| id != &parent)
        .expect("retained branch");
    assert!(diag.contains(&branch), "{diag}");
    let branch_dir = lab.session_dir(&branch);
    assert_eq!(read_json(&branch_dir.join("session.json"))["Closing"], true);
    assert!(!branch_dir.join("native.json").exists());
    ok(&lab.run(&["--close", &branch]));
    assert_eq!(
        read_json(&branch_dir.join("session.json"))["ReleaseUnconfirmed"],
        true
    );
    assert!(lab.calls("thread/archive").is_empty());
    assert_eq!(lab.calls("turn/start").len(), 1);
}

#[test]
fn the_steer_file_reaches_the_running_turn() {
    let lab = Lab::new();
    lab.daemon.fake.world().starts.push_back(Start::Hold);
    let steer = lab.root.join("steer.txt");
    fs::write(&steer, "").expect("empty file before publication");
    let child = lab.spawn(&[
        "--provider",
        "codex-app-server",
        "--model",
        "gpt-test",
        "--steer-file",
        steer.to_str().expect("path"),
        "work",
    ]);
    lab.wait_for("turn/start", 1);
    fs::write(&steer, "focus on tests").expect("steer");
    lab.wait_for("turn/steer", 1);
    lab.daemon.fake.complete("thread-1", "turn-2", "steered");
    let out = child.wait_with_output().expect("agent");
    ok(&out);
    assert!(
        stderr(&out).contains("Steer sent to Codex app-server\n"),
        "{}",
        stderr(&out)
    );
    let steer = &lab.calls("turn/steer")[0];
    assert_eq!(
        (
            steer["expectedTurnId"].as_str(),
            steer["input"][0]["text"].as_str()
        ),
        (Some("turn-2"), Some("focus on tests"))
    );
}

#[test]
fn a_failed_detach_is_reported_and_recorded() {
    let lab = Lab::new();
    lab.daemon.fake.world().fail_unsubscribe = true;
    let out = lab.run(&["--provider", "codex-app-server", "--model", "gpt-test", "x"]);
    ok(&out);
    let diag = stderr(&out);
    assert!(
        diag.contains(
            "Native detach: codex: thread/unsubscribe thread-1 unconfirmed; local scope released:"
        ),
        "{diag}"
    );
    let run = diag
        .lines()
        .find_map(|l| l.strip_prefix("Run: "))
        .expect("run");
    let record = read_json(&Path::new(run).join("run.json"));
    assert!(
        record["DetachError"]
            .as_str()
            .is_some_and(|e| e.contains("unsubscribe refused"))
    );
}

#[test]
fn an_unconfirmed_interruption_stays_pending_until_a_settled_close() {
    let lab = Lab::new();
    {
        let mut w = lab.daemon.fake.world();
        w.starts.push_back(Start::Hold);
        w.ignore_interrupt = true;
    }
    let child = lab.spawn(&[
        "--provider",
        "codex-app-server",
        "--model",
        "gpt-test",
        "work",
    ]);
    lab.wait_for("turn/start", 1);
    let status = Command::new("kill")
        .args(["-TERM", &child.id().to_string()])
        .status()
        .expect("kill");
    assert!(status.success());
    let out = child.wait_with_output().expect("agent");
    assert!(!out.status.success());
    let diag = stderr(&out);
    assert!(
        diag.contains("the native turn may still be running"),
        "{diag}"
    );
    assert!(
        diag.contains("no confirmed continuation after run_"),
        "{diag}"
    );
    assert_eq!(lab.calls("turn/interrupt")[0]["turnId"], "turn-2");
    let id = session_id(&diag);

    // A busy thread is never archived; the record stays closable.
    let out = lab.run(&["--close", &id]);
    assert!(
        stderr(&out).contains("has an active operation; wait for it to finish"),
        "{}",
        stderr(&out)
    );
    lab.daemon.fake.finish("thread-1", "turn-2", "completed");
    let out = lab.run(&["--close", &id]);
    ok(&out);
    assert!(
        stderr(&out).starts_with("Native release unconfirmed:"),
        "{}",
        stderr(&out)
    );
    assert_eq!(lab.calls("thread/archive").len(), 1);
}
