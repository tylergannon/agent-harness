//! Retained Antigravity sessions through the `agent` command, against the
//! scripted print-mode fixture in `fixtures/agy`.
//!
//! Each test runs in a fresh home, state directory and workspace with a
//! cleared environment plus planted credentials that must never reach the
//! native process (the fixture asserts their absence).
#![cfg(unix)]

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};

use serde_json::Value;

const FIXTURE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/agy");

struct Lab {
    _dir: tempfile::TempDir,
    root: PathBuf,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = fs::canonicalize(dir.path()).expect("canonical tempdir");
        for sub in ["home", "work", "other", "bin"] {
            fs::create_dir(root.join(sub)).expect("lab directory");
        }
        fs::copy(FIXTURE, root.join("bin/agy")).expect("fixture");
        Self { _dir: dir, root }
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }

    fn state(&self) -> PathBuf {
        self.path("state")
    }

    fn command_in(&self, cwd: &str, args: &[&str]) -> Command {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_agent"));
        cmd.env_clear()
            .env("HOME", self.path("home"))
            .env(
                "PATH",
                format!("{}:/usr/bin:/bin", self.path("bin").display()),
            )
            .env("PLANTED_SECRET", "hunter2")
            .env("GEMINI_API_KEY", "planted-ambient-gemini")
            .env("GOOGLE_API_KEY", "planted-ambient-google")
            .current_dir(self.path(cwd))
            .arg("--state-dir")
            .arg(self.state())
            .args(args);
        cmd
    }

    fn run(&self, args: &[&str]) -> Output {
        self.command_in("work", args).output().expect("run agent")
    }

    fn spawn(&self, args: &[&str]) -> Child {
        self.command_in("work", args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn agent")
    }

    fn start(&self, extra: &[&str], prompt: &str) -> (Output, String) {
        let mut args = vec!["--provider", "agy", "--model", "gemini-test"];
        args.extend_from_slice(extra);
        args.push(prompt);
        let out = self.run(&args);
        let id = session_id(&out);
        (out, id)
    }

    fn calls(&self) -> Vec<Value> {
        fs::read_to_string(self.path("work/agy-calls.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|l| serde_json::from_str(l).expect("fixture call"))
            .collect()
    }

    fn native(&self, id: &str) -> Value {
        read_json(&self.state().join("sessions").join(id).join("native.json"))
    }

    fn session(&self, id: &str) -> Value {
        read_json(&self.state().join("sessions").join(id).join("session.json"))
    }

    fn runs(&self) -> Vec<Value> {
        let mut runs: Vec<Value> = fs::read_dir(self.state().join("runs"))
            .map(|d| {
                d.flatten()
                    .map(|e| read_json(&e.path().join("run.json")))
                    .collect()
            })
            .unwrap_or_default();
        runs.sort_by(|a, b| a["Started"].as_str().cmp(&b["Started"].as_str()));
        runs
    }

    fn events(&self) -> Vec<Value> {
        let runs = self.state().join("runs");
        let mut dirs: Vec<PathBuf> = fs::read_dir(runs)
            .expect("runs")
            .flatten()
            .map(|e| e.path())
            .collect();
        dirs.sort_by_key(|d| fs::metadata(d).and_then(|m| m.modified()).ok());
        let last = dirs.last().expect("a run");
        fs::read_to_string(last.join("events.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|l| serde_json::from_str(l).expect("event"))
            .collect()
    }

    fn wait_file(&self, name: &str) -> PathBuf {
        let path = self.path("work").join(name);
        let deadline = Instant::now() + Duration::from_secs(10);
        while !fs::metadata(&path).is_ok_and(|m| m.len() > 0 || name.ends_with(".ready")) {
            assert!(Instant::now() < deadline, "no fixture file {name}");
            std::thread::sleep(Duration::from_millis(10));
        }
        path
    }

    fn pid(&self, name: &str) -> u32 {
        fs::read_to_string(self.wait_file(name))
            .expect("read pid")
            .trim()
            .parse()
            .expect("parse pid")
    }
}

fn read_json(path: &Path) -> Value {
    serde_json::from_str(&fs::read_to_string(path).expect("read record")).expect("decode record")
}

fn stdout(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).into_owned()
}

fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

fn session_id(out: &Output) -> String {
    stderr(out)
        .lines()
        .find_map(|l| l.strip_prefix("Session: "))
        .unwrap_or_default()
        .to_owned()
}

fn argv(call: &Value) -> Vec<String> {
    call["argv"]
        .as_array()
        .expect("argv")
        .iter()
        .map(|a| a.as_str().expect("arg").to_owned())
        .collect()
}

fn alive(pid: u32) -> bool {
    Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

fn signal(pid: u32, sig: &str) {
    let status = Command::new("kill")
        .args([sig, &pid.to_string()])
        .status()
        .expect("kill");
    assert!(status.success(), "signal {sig} {pid}");
}

fn wait_gone(pid: u32) -> bool {
    let deadline = Instant::now() + Duration::from_secs(10);
    while alive(pid) {
        if Instant::now() > deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    true
}

#[test]
fn fresh_resume_schema_and_close() {
    let lab = Lab::new();
    let (fresh, id) = lab.start(&[], "remember the witness");
    assert!(fresh.status.success(), "{}", stderr(&fresh));
    assert_eq!(stdout(&fresh), "remember the witness\n");
    let native = lab.native(&id);
    let conversation = native["ConversationID"].as_str().expect("conversation");
    assert_eq!(native["Model"], "gemini-test");
    assert!(native.get("Common").is_none(), "{native}");
    assert_eq!(native["Workdir"], lab.path("work").display().to_string());

    let call = &lab.calls()[0];
    let args = argv(call);
    let work = lab.path("work").display().to_string();
    assert_eq!(
        args[..6],
        [
            "-p",
            "remember the witness",
            "--output-format",
            "stream-json",
            "--add-dir",
            &work
        ]
    );
    assert_eq!(args[6], "--new-project");
    assert!(args.contains(&"--dangerously-skip-permissions".to_owned()));
    assert_eq!(call["plan"], false);
    let env: Vec<&str> = call["env"]
        .as_array()
        .expect("env")
        .iter()
        .filter_map(Value::as_str)
        .collect();
    assert!(!env.contains(&"PLANTED_SECRET") && !env.contains(&"GEMINI_API_KEY"));

    // A resume from another directory keeps the retained workspace and
    // conversation and leaves permissions to Antigravity; the schema
    // reaches the native turn.
    let schema =
        r#"{"type":"object","properties":{"value":{"type":"string"}},"required":["value"]}"#;
    let plan = lab
        .command_in(
            "other",
            &["--resume", &id, "--output-schema", schema, "recall"],
        )
        .output()
        .expect("resume");
    assert!(plan.status.success(), "{}", stderr(&plan));
    assert_eq!(stdout(&plan), "{\"value\":\"remember the witness\"}\n");
    let call = &lab.calls()[1];
    assert_eq!(call["plan"], false);
    assert_eq!(call["conversation"], conversation);
    assert_eq!(call["cwd"], work);
    let args = argv(call);
    assert!(!args.contains(&"--new-project".to_owned()));
    assert!(!args.contains(&"--settings".to_owned()));
    assert!(!args.contains(&"--dangerously-skip-permissions".to_owned()));
    assert!(args.contains(&"--json-schema".to_owned()));
    // Without a role filter the configured inventory is left alone.
    assert!(call["tools"].is_null() && !args.contains(&"--agent".to_owned()));
    assert!(lab.session(&id).get("Access").is_none());
    let events = lab.events();
    let finish = events
        .iter()
        .filter(|e| e["type"] == "session.tool.success")
        .find(|e| e["data"]["content"][0]["text"] == "{\"value\":\"remember the witness\"}");
    assert!(finish.is_some(), "the result settles the schema finish");
    assert_eq!(lab.native(&id)["ConversationID"], conversation);

    // Explicit full access on a resume sends Antigravity's native settings
    // with that conversation turn only; nothing is saved.
    let full = lab.run(&["--resume", &id, "--access", "full", "again"]);
    assert!(full.status.success(), "{}", stderr(&full));
    let call = &lab.calls()[2];
    assert_eq!(call["conversation"], conversation);
    let args = argv(call);
    assert!(!args.contains(&"--new-project".to_owned()));
    assert!(args.contains(&"--settings".to_owned()));
    assert!(args.contains(&"--dangerously-skip-permissions".to_owned()));
    assert!(lab.session(&id).get("Access").is_none());
    // Unsupported access and the native fork limitation are reported
    // before dispatch.
    let read_only = lab.run(&["--resume", &id, "--access", "read-only", "x"]);
    assert_eq!(
        stderr(&read_only),
        "agent: agy cannot honor access \"read-only\": its native modes do not enforce read-only; choose full\n"
    );
    let fork = lab.run(&["--fork", &id, "--access", "full", "x"]);
    assert_eq!(
        stderr(&fork),
        "agent: agy: fork is unavailable in print mode\n"
    );
    assert_eq!(lab.calls().len(), 3);

    let close = lab.run(&["--close", &id]);
    assert!(close.status.success(), "{}", stderr(&close));
    assert_eq!(lab.session(&id)["Closed"], true);
    assert_eq!(lab.calls().len(), 3, "close makes no native call");
}

#[test]
fn read_only_and_role_filters_are_rejected_before_any_state() {
    let lab = Lab::new();
    fs::create_dir(lab.path("home/.agent")).expect("config dir");
    fs::write(
        lab.path("home/.agent/config.json"),
        r#"{"roles":{"reader":{"access":"read-only"},"lister":{"access":"full","tools":{"allow":["read_file"]}}}}"#,
    )
    .expect("config");
    for (role, message) in [
        (
            "reader",
            "agent: agy cannot honor access \"read-only\" from roles[\"reader\"].access: its native modes do not enforce read-only; choose full\n",
        ),
        (
            "lister",
            "agent: agy cannot honor roles[\"lister\"].tools.allow: it has no native tool selector\n",
        ),
    ] {
        let out = lab.run(&[
            "--role",
            role,
            "--provider",
            "agy",
            "--model",
            "gemini-test",
            "x",
        ]);
        assert_eq!(stderr(&out), message);
    }
    assert!(!lab.state().join("sessions").exists() || lab.runs().is_empty());
    assert!(lab.calls().is_empty());
}

#[test]
fn owned_selectors_and_fork_are_rejected_before_any_state() {
    let lab = Lab::new();
    for native in [
        "--conversation x",
        "--output-format text",
        "--json-schema {}",
    ] {
        let out = lab.run(&[
            "--provider",
            "agy",
            "--model",
            "gemini-test",
            "--harness-args",
            native,
            "x",
        ]);
        assert!(!out.status.success(), "{native}");
        assert!(stderr(&out).contains("agy: "), "{native}: {}", stderr(&out));
    }
    assert!(!lab.state().join("sessions").exists() || lab.runs().is_empty());
    assert!(lab.calls().is_empty());
    let read_only_args = lab.run(&[
        "--provider",
        "agy",
        "--model",
        "gemini-test",
        "--access",
        "read-only",
        "--harness-args",
        "--log-file=x",
        "x",
    ]);
    assert!(!read_only_args.status.success());
    assert!(
        stderr(&read_only_args).contains("--harness-args requires full access"),
        "{}",
        stderr(&read_only_args)
    );
    let workspace = lab.run(&[
        "--provider",
        "agy",
        "--model",
        "gemini-test",
        "--access",
        "workspace",
        "x",
    ]);
    assert!(!workspace.status.success());
    assert_eq!(
        stderr(&workspace),
        "agent: agy cannot honor access \"workspace\" from --access: it has no native setting that confines writes to the workdir; choose full or read-only\n"
    );
    assert!(!lab.state().join("sessions").exists() || lab.runs().is_empty());
    assert!(lab.calls().is_empty());
}

#[test]
fn failures_settle_by_what_the_native_turn_proved() {
    let lab = Lab::new();
    // The process started, even though no init acknowledged delivery.
    let (drop, id) = lab.start(&[], "DROP_BEFORE_INIT");
    assert!(!drop.status.success());
    assert!(stderr(&drop).contains("synthetic startup failure"));
    assert_eq!(lab.session(&id)["Closed"], false);
    assert_eq!(lab.runs()[0]["Uncertain"], true);

    // A native error status after a verified init: a definite failure, but
    // Go keeps a failed first assignment pending once its identity exists,
    // so the session is neither closed nor resumable.
    let (failed, id) = lab.start(&[], "FAIL_STATUS");
    assert!(!failed.status.success());
    assert!(stderr(&failed).contains("synthetic native failure"));
    assert_ne!(lab.runs().last().expect("run")["Uncertain"], true);
    assert_eq!(lab.session(&id)["Closed"], false);
    let calls = lab.calls().len();
    let next = lab.run(&["--resume", &id, "after failure"]);
    assert!(stderr(&next).contains("no confirmed continuation"));
    assert_eq!(lab.calls().len(), calls);

    // After a confirmed first turn, a native failure keeps the session usable.
    let (ok, id) = lab.start(&[], "first");
    assert!(ok.status.success(), "{}", stderr(&ok));
    let failed = lab.run(&["--resume", &id, "FAIL_STATUS"]);
    assert!(stderr(&failed).contains("synthetic native failure"));
    let next = lab.run(&["--resume", &id, "recall"]);
    assert!(next.status.success(), "{}", stderr(&next));
    assert_eq!(stdout(&next), "first\n");

    // A malformed stream after init: delivery is unresolved, never replayed.
    let (bad, id) = lab.start(&[], "MALFORMED");
    assert!(!bad.status.success());
    assert!(lab.runs().last().expect("run")["Uncertain"] == true);
    let calls = lab.calls().len();
    let blocked = lab.run(&["--resume", &id, "never replay"]);
    assert!(stderr(&blocked).contains("no confirmed continuation"));
    assert_eq!(lab.calls().len(), calls);
    assert!(lab.path("work/agy.interrupted").exists());

    // A schema turn whose result lacks structured output is invalid.
    let schema = r#"{"type":"object"}"#;
    let (none, _) = lab.start(&["--output-schema", schema], "NO_STRUCTURED");
    assert!(!none.status.success());
    assert!(stderr(&none).contains("without structured_output"));
}

#[test]
fn resumed_invocations_without_a_result_retain_the_pending_run() {
    for (prompt, reason) in [
        ("NO_RESULT", "stream ended without a result"),
        ("CRASH", "synthetic crash"),
        ("DROP_BEFORE_INIT", "synthetic startup failure"),
    ] {
        let lab = Lab::new();
        let (first, id) = lab.start(&[], "first");
        assert!(first.status.success(), "{}", stderr(&first));
        let native = lab.native(&id);

        let lost = lab.run(&["--resume", &id, prompt]);
        assert!(!lost.status.success());
        assert!(stderr(&lost).contains(reason), "{}", stderr(&lost));
        let pending = lab.session(&id)["PendingRun"]
            .as_str()
            .expect("run id")
            .to_owned();
        assert!(!pending.is_empty());
        let run = read_json(&lab.state().join("runs").join(&pending).join("run.json"));
        assert_eq!(run["Uncertain"], true);
        assert!(run["Finished"].is_string());
        assert_eq!(lab.native(&id), native);
        assert_eq!(lab.calls()[1]["conversation"], native["ConversationID"]);

        let retry = lab.run(&["--resume", &id, "never replay"]);
        assert!(!retry.status.success());
        assert!(stderr(&retry).contains(&format!("no confirmed continuation after run {pending}")));
        assert_eq!(lab.calls().len(), 2);
    }
}

#[test]
fn close_is_idempotent_for_a_pending_first_turn_with_native_args() {
    let lab = Lab::new();
    let (out, id) = lab.start(&["--harness-args=--log-file=x"], "NO_RESULT");
    assert!(!out.status.success());
    let before = lab.session(&id);
    assert!(before["Mode"].is_null() && before["PendingMode"].is_null());
    assert!(before.get("Access").is_none() && before.get("HarnessArgs").is_none());
    assert!(
        before["PendingRun"]
            .as_str()
            .is_some_and(|id| !id.is_empty())
    );
    assert!(argv(&lab.calls()[0]).contains(&"--log-file=x".into()));
    let native = lab.native(&id);

    for _ in 0..2 {
        let closed = lab.run(&["--close", &id]);
        assert!(closed.status.success(), "{}", stderr(&closed));
        assert!(stderr(&closed).contains("Native release unconfirmed"));
        let record = lab.session(&id);
        assert_eq!(record["Closed"], true);
        assert_eq!(record["Closing"], false);
        assert_eq!(record["ReleaseUnconfirmed"], true);
        assert_eq!(record["PendingRun"], before["PendingRun"]);
    }
    assert_eq!(lab.native(&id), native);
    assert_eq!(lab.calls().len(), 1);
}

#[test]
fn pipes_held_after_leader_reap_leave_release_unconfirmed() {
    for pipe in ["stdout", "stderr"] {
        let lab = Lab::new();
        let prompt = format!("RESULT_AFTER_REAP_{}", pipe.to_uppercase());
        let began = Instant::now();
        let (out, id) = lab.start(&[], &prompt);
        let elapsed = began.elapsed();
        // The descendant can leave through its own barrier. This marker
        // proves it survived the supervisor's return after the leader reaped.
        fs::write(lab.path("work/descendant.release"), "").expect("release fixture");
        assert_eq!(
            fs::read_to_string(lab.wait_file("descendant.done")).expect("descendant finished"),
            pipe
        );
        assert!(!out.status.success(), "{}", stderr(&out));
        assert!(
            stderr(&out).contains("native output pipe did not close"),
            "{}",
            stderr(&out)
        );
        assert!(elapsed < Duration::from_secs(5), "drain took {elapsed:?}");
        assert_eq!(lab.runs()[0]["Uncertain"], true);
        let closed = lab.run(&["--close", &id]);
        assert!(closed.status.success(), "{}", stderr(&closed));
        assert!(stderr(&closed).contains("Native release unconfirmed"));
    }
}

#[test]
fn a_terminal_result_stops_a_living_leader() {
    let lab = Lab::new();
    let began = Instant::now();
    let (wait, _) = lab.start(&[], "RESULT_THEN_WAIT");
    assert!(wait.status.success(), "{}", stderr(&wait));
    assert!(began.elapsed() < Duration::from_secs(10));
    assert!(lab.path("work/agy.interrupted").exists());
}

#[test]
fn a_steer_file_interrupts_and_resumes_the_same_conversation() {
    let lab = Lab::new();
    let steer = lab.path("steer.txt");
    let steer_arg = steer.display().to_string();
    let fg = lab.spawn(&[
        "--provider",
        "agy",
        "--model",
        "gemini-test",
        "--steer-file",
        &steer_arg,
        "WAIT",
    ]);
    let tool = lab.pid("tool.pid");
    fs::write(lab.path("steer.tmp"), "apply steering witness").expect("steer");
    fs::rename(lab.path("steer.tmp"), &steer).expect("publish steer");
    let out = fg.wait_with_output().expect("agent");
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(stderr(&out).contains("Steer sent to Antigravity"));
    assert_eq!(stdout(&out), "steered: apply steering witness\n");
    assert!(lab.path("work/steer.effect").exists());
    assert!(wait_gone(tool));
    let calls = lab.calls();
    assert_eq!(calls.len(), 2);
    let first = argv(&calls[0]);
    assert!(first.contains(&"--new-project".to_owned()));
    assert_eq!(calls[1]["prompt"], "apply steering witness");
    assert!(calls[1]["conversation"].is_string());
    assert!(lab.events().iter().any(|e| e["type"] == "agy.steer"));
}

#[test]
fn steering_is_refused_for_other_providers() {
    let lab = Lab::new();
    let out = lab.run(&[
        "--provider",
        "codex",
        "--model",
        "gpt-test",
        "--steer-file",
        "/nonexistent",
        "x",
    ]);
    assert!(!out.status.success());
    assert!(
        stderr(&out).contains(
            "--steer-file requires a Claude, Antigravity, Codex app-server or Pi session"
        )
    );
}

#[test]
fn foreground_loss_interrupts_the_native_group() {
    let lab = Lab::new();
    let mut fg = lab.spawn(&["--provider", "agy", "--model", "gemini-test", "WAIT"]);
    let tool = lab.pid("tool.pid");
    let _ = lab.wait_file("agy.ready");
    let native = u32::try_from(lab.calls()[0]["pid"].as_u64().expect("pid")).expect("width");
    fg.kill().expect("kill foreground");
    let _ = fg.wait();
    assert!(wait_gone(native) && wait_gone(tool));
    assert!(lab.path("work/agy.interrupted").exists());
    let deadline = Instant::now() + Duration::from_secs(10);
    while lab.runs().first().is_none_or(|r| r["Finished"].is_null()) {
        assert!(Instant::now() < deadline, "run never settled");
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(lab.runs()[0]["Uncertain"], true);
}

#[test]
fn owner_death_retains_the_lease_and_never_replays() {
    let lab = Lab::new();
    let mut fg = lab.spawn(&["--provider", "agy", "--model", "gemini-test", "HOLD_OWNER"]);
    let _ = lab.wait_file("agy.ready");
    let native = u32::try_from(lab.calls()[0]["pid"].as_u64().expect("pid")).expect("width");
    let id = fs::read_dir(lab.state().join("sessions"))
        .expect("sessions")
        .next()
        .expect("created")
        .expect("entry")
        .file_name()
        .into_string()
        .expect("id");
    let worker = Command::new("pgrep")
        .args(["-f", "agent _turn"])
        .output()
        .expect("pgrep");
    let workers: Vec<u32> = stdout(&worker)
        .split_whitespace()
        .filter_map(|p| p.parse::<u32>().ok())
        .filter(|p| {
            let ppid = Command::new("ps")
                .args(["-o", "ppid=", "-p", &p.to_string()])
                .output()
                .map(|o| stdout(&o).trim().to_owned())
                .unwrap_or_default();
            ppid == fg.id().to_string()
        })
        .collect();
    let [owner] = workers[..] else {
        panic!("one owned worker, found {workers:?}");
    };
    signal(owner, "-KILL");
    let _ = fg.wait();
    let blocked = lab.run(&["--resume", &id, "never replay"]);
    assert!(stderr(&blocked).contains("session has an active operation"));
    signal(native, "-TERM");
    assert!(wait_gone(native));
    let pending = lab.run(&["--resume", &id, "never replay"]);
    assert!(stderr(&pending).contains("no confirmed continuation"));
    let close = lab.run(&["--close", &id]);
    assert!(close.status.success(), "{}", stderr(&close));
    assert!(stderr(&close).contains("Native release unconfirmed"));
    assert_eq!(lab.calls().len(), 1);
}
