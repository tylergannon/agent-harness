//! Retained session lifecycle through the `agent` command, against the
//! scripted Codex fixture in `fixtures/codex`.
//!
//! Each test runs in a fresh home, Codex home, state directory, and
//! workspace, with no inherited environment except a planted credential
//! that must never reach the native process.
#![cfg(unix)]

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};

const FIXTURE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/codex");
const SECRET: &str = "PLANTED_SECRET";

struct Lab {
    _dir: tempfile::TempDir,
    root: PathBuf,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = fs::canonicalize(dir.path()).expect("canonical tempdir");
        for sub in ["home", "work", "codex", "bin"] {
            fs::create_dir(root.join(sub)).expect("lab directory");
        }
        fs::copy(FIXTURE, root.join("bin/codex")).expect("fixture");
        Self { _dir: dir, root }
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }

    fn state(&self) -> PathBuf {
        self.path("state")
    }

    fn set(&self, control: &str, value: &str) {
        fs::write(self.path("codex").join(control), value).expect("fixture control");
    }

    fn control(&self, name: &str) -> String {
        fs::read_to_string(self.path("codex").join(name)).unwrap_or_default()
    }

    fn calls(&self) -> Vec<String> {
        self.control("calls").lines().map(str::to_owned).collect()
    }

    fn command(&self, args: &[&str]) -> Command {
        self.prepare(Command::new(env!("CARGO_BIN_EXE_agent")), args)
    }

    fn prepare(&self, mut cmd: Command, args: &[&str]) -> Command {
        cmd.env_clear()
            .env("HOME", self.path("home"))
            .env(
                "PATH",
                format!("{}:/usr/bin:/bin", self.path("bin").display()),
            )
            .env("CODEX_HOME", self.path("codex"))
            .env(SECRET, "hunter2")
            // Ambient Claude credentials and endpoint: neither native child
            // may receive them, and Claude keeps its native login.
            .env("ANTHROPIC_API_KEY", "planted-ambient-key")
            .env("ANTHROPIC_AUTH_TOKEN", "planted-ambient-token")
            .env(
                "ANTHROPIC_BASE_URL",
                "planted-ambient-https://example.invalid",
            )
            .current_dir(self.path("work"))
            .arg("--state-dir")
            .arg(self.state())
            .args(args);
        cmd
    }

    fn run(&self, args: &[&str]) -> Output {
        self.command(args).output().expect("run agent")
    }

    fn spawn(&self, args: &[&str]) -> Child {
        self.command(args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn agent")
    }

    fn start(&self, prompt: &str) -> (Output, String) {
        let out = self.run(&[
            "--provider",
            "codex",
            "--model",
            "gpt-test",
            "--effort",
            "low",
            prompt,
        ]);
        let id = session_id(&out);
        (out, id)
    }

    fn session(&self, id: &str) -> serde_json::Value {
        read_json(&self.state().join("sessions").join(id).join("session.json"))
    }

    fn runs(&self) -> Vec<serde_json::Value> {
        let mut runs: Vec<serde_json::Value> = fs::read_dir(self.state().join("runs"))
            .map(|d| {
                d.flatten()
                    .map(|e| read_json(&e.path().join("run.json")))
                    .collect()
            })
            .unwrap_or_default();
        runs.sort_by(|a, b| a["Started"].as_str().cmp(&b["Started"].as_str()));
        runs
    }

    /// Waits for the hung fixture to report its process, tool, and parent.
    fn hung(&self) -> (u32, u32, u32) {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let ids: Vec<u32> = self
                .control("pids")
                .split_whitespace()
                .filter_map(|p| p.parse().ok())
                .collect();
            if let [native, tool, owner] = ids[..] {
                return (native, tool, owner);
            }
            assert!(Instant::now() < deadline, "fixture never hung");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn assert_no_leak(&self) {
        assert_eq!(self.control("leaks"), "", "credential reached Codex");
    }
}

fn session_id(out: &Output) -> String {
    stderr(out)
        .lines()
        .find_map(|l| l.strip_prefix("Session: "))
        .unwrap_or_default()
        .to_owned()
}

fn read_json(path: &Path) -> serde_json::Value {
    serde_json::from_str(&fs::read_to_string(path).expect("read record")).expect("decode record")
}

fn stdout(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).into_owned()
}

fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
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
fn fresh_resume_access_and_close() {
    let lab = Lab::new();
    let (out, id) = lab.start("first");
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(stdout(&out), "answer 1\n", "stdout carries only the answer");
    let diag = stderr(&out);
    assert!(
        diag.contains("Selection: {\"provider\":\"codex\",\"transport\":\"codex-exec\""),
        "{diag}"
    );
    assert!(
        diag.contains(&format!("--resume {id} \"Your next prompt\"")),
        "{diag}"
    );

    let session = lab.session(&id);
    assert!(session.get("Access").is_none(), "{session}");
    assert_eq!(session["PendingRun"], "");
    let native = read_json(&lab.state().join("sessions").join(&id).join("native.json"));
    let native_id = native["NativeID"].as_str().expect("native id").to_owned();
    let run = &lab.runs()[0];
    assert_eq!(run["Result"]["Output"], "answer 1");
    assert_eq!(
        run["Result"]["Usage"]["gpt-test"]["tokens"],
        serde_json::json!({"input": 6, "output": 5, "reasoning": 2, "cache": {"read": 4, "write": 0}})
    );

    // Resume from another directory. Only the opening call selects the
    // sandbox; resume leaves permissions to Codex.
    let out = lab
        .command(&["--resume", &id, "second"])
        .current_dir(lab.path("home"))
        .output()
        .expect("resume");
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(stdout(&out), "answer 2\n");
    let calls = lab.calls();
    assert!(
        calls[0].contains("--sandbox danger-full-access"),
        "{}",
        calls[0]
    );
    assert!(!calls[1].contains("--sandbox"), "{}", calls[1]);
    assert!(!calls[1].contains("approval_policy"), "{}", calls[1]);
    assert!(
        calls[1].ends_with(&format!("resume -- {native_id} -")),
        "{}",
        calls[1]
    );

    // A read-only session opens in the native read-only sandbox, without an
    // injected instruction; its resume sends no sandbox override.
    let out = lab.run(&[
        "--provider",
        "codex",
        "--model",
        "gpt-test",
        "--effort",
        "low",
        "--access",
        "read-only",
        "third",
    ]);
    assert!(out.status.success(), "{}", stderr(&out));
    let read_only = session_id(&out);
    let out = lab.run(&["--resume", &read_only, "fourth"]);
    assert!(out.status.success(), "{}", stderr(&out));
    assert!(lab.session(&read_only).get("Access").is_none());
    assert!(
        lab.calls()[2].contains("--sandbox read-only"),
        "{}",
        lab.calls()[2]
    );
    assert!(!lab.calls()[3].contains("--sandbox"), "{}", lab.calls()[3]);
    assert!(!lab.control("prompts").contains("Plan mode:"));
    // Explicit access on a resume applies natively to that invocation only.
    // The next plain resume sends no override, and nothing is saved.
    let out = lab.run(&["--resume", &read_only, "--access", "full", "fifth"]);
    assert!(out.status.success(), "{}", stderr(&out));
    let out = lab.run(&["--resume", &read_only, "sixth"]);
    assert!(out.status.success(), "{}", stderr(&out));
    let calls = lab.calls();
    assert!(
        calls[4].contains("--sandbox danger-full-access")
            && calls[4].contains("-c approval_policy=never")
            && calls[4].contains(" resume -- "),
        "{}",
        calls[4]
    );
    assert!(!calls[5].contains("--sandbox"), "{}", calls[5]);
    assert!(!calls[5].contains("approval_policy"), "{}", calls[5]);
    assert!(lab.session(&read_only).get("Access").is_none());
    let out = lab.run(&["--resume", &read_only, "--access", "plan", "x"]);
    assert_eq!(
        stderr(&out),
        "agent: invalid --access \"plan\" (choose full, workspace or read-only)\n"
    );

    // Selection conflicts are rejected without a native call.
    let out = lab.run(&["--resume", &id, "--model", "other", "x"]);
    assert_eq!(
        stderr(&out),
        "agent: selection conflicts with the saved provider, model or effort\n"
    );
    assert_eq!(lab.calls().len(), 6);

    let out = lab.run(&["--close", &id]);
    assert_eq!(stderr(&out), format!("Closed session {id}\n"));
    assert!(lab.calls()[6].starts_with(&format!("archive {native_id}")));
    let out = lab.run(&["--close", &id]);
    assert!(out.status.success(), "close is idempotent");
    assert_eq!(
        lab.calls().len(),
        7,
        "a closed session is not archived again"
    );
    let out = lab.run(&["--resume", &id, "again"]);
    assert_eq!(
        stderr(&out),
        format!("agent: session {id} is closed or closing\n")
    );
    // Each turn's native process holds the lease; archiving runs under the
    // closing owner's lock instead.
    let leases: Vec<String> = lab.control("lease").lines().map(str::to_owned).collect();
    assert_eq!(
        leases,
        ["held", "held", "held", "held", "held", "held", "absent"]
    );
    lab.assert_no_leak();
}

#[test]
fn structured_output_and_invalid_answers() {
    let lab = Lab::new();
    lab.set("answer", r#""{\"ok\": true}""#);
    let schema = r#"{"type":"object","required":["ok"]}"#;
    let out = lab.run(&[
        "--provider",
        "codex",
        "--model",
        "m",
        "--output-schema",
        schema,
        "go",
    ]);
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(stdout(&out), "{\"ok\": true}\n");
    assert_eq!(
        lab.runs()[0]["Result"]["Output"],
        serde_json::json!({"ok": true})
    );
    assert_eq!(
        lab.runs()[0]["Schema"],
        serde_json::json!({"type":"object","required":["ok"]})
    );

    // An answer that violates the schema completes the turn but fails it.
    lab.set("answer", r#""{\"no\": 1}""#);
    let out = lab.run(&[
        "--provider",
        "codex",
        "--model",
        "m",
        "--output-schema",
        schema,
        "go",
    ]);
    assert!(!out.status.success());
    let diag = stderr(&out);
    assert!(diag.contains("invalid agent output"), "{diag}");
    assert!(
        diag.contains("To continue this session"),
        "a completed turn stays resumable: {diag}"
    );
    lab.assert_no_leak();
}

#[test]
fn schema_preflight_preserves_cli_error_precedence() {
    let lab = Lab::new();
    for (args, expected) in [
        (
            &["--output-schema", "{", "--timeout", "0s"][..],
            "expected one nonblank PROMPT argument",
        ),
        (
            &["--output-schema", "", "--timeout", "0s", "work"][..],
            "--output-schema:",
        ),
        (
            &["--resume", "invalid-id", "--output-schema", "{", "work"][..],
            "--output-schema:",
        ),
        (
            &["--output-schema", "{}", "--timeout", "0s", "work"][..],
            "--timeout must be positive",
        ),
    ] {
        let out = lab.run(args);
        assert!(!out.status.success());
        assert!(
            stderr(&out).starts_with(&format!("agent: {expected}")),
            "{}",
            stderr(&out)
        );
    }
    assert!(!lab.state().exists());
    assert!(lab.calls().is_empty());
}

#[test]
fn expired_timeout_before_dispatch_starts_no_native_assignment() {
    let lab = Lab::new();
    let out = lab.run(&[
        "--provider",
        "codex",
        "--model",
        "m",
        "--timeout",
        "1ns",
        "work",
    ]);
    assert!(!out.status.success());
    let diag = stderr(&out);
    assert!(
        diag.contains("context canceled before Codex exec dispatch"),
        "{diag}"
    );
    let id = diag
        .lines()
        .find_map(|l| l.strip_prefix("Session: "))
        .expect("session id");
    assert_eq!(lab.session(id)["PendingRun"], "");
    assert_eq!(lab.session(id)["Closed"], true);
    assert!(lab.runs().is_empty());
    assert!(lab.calls().is_empty());
}

#[test]
fn retained_checkpoint_must_match_route_and_selection_before_resume_or_close() {
    let lab = Lab::new();
    let (out, id) = lab.start("first");
    assert!(out.status.success(), "{}", stderr(&out));
    let dir = lab.state().join("sessions").join(&id);
    let meta_path = dir.join("session.json");
    let native_path = dir.join("native.json");
    let meta = read_json(&meta_path);
    let native = read_json(&native_path);

    for (in_native, field, value, diagnostic) in [
        (false, "Provider", "pi", "retained provider does not match"),
        // Go Codex records with an explicit or empty transport use the
        // app-server route, which rejects a direct exec checkpoint.
        (
            false,
            "Transport",
            "codex-app-server",
            "invalid Codex app-server checkpoint",
        ),
        (
            false,
            "Transport",
            "",
            "invalid Codex app-server checkpoint",
        ),
        (false, "Transport", "pi", "conflicts with the Pi transport"),
        (
            true,
            "Model",
            "other-model",
            "checkpoint conflicts with the saved",
        ),
        (
            true,
            "Effort",
            "high",
            "checkpoint conflicts with the saved",
        ),
        (
            true,
            "Workdir",
            lab.path("home").to_str().expect("workspace"),
            "checkpoint conflicts with the saved",
        ),
    ] {
        let mut saved_meta = meta.clone();
        let mut saved_native = native.clone();
        if in_native {
            saved_native[field] = value.into();
        } else {
            saved_meta[field] = value.into();
        }
        fs::write(&meta_path, saved_meta.to_string()).expect("session checkpoint");
        fs::write(&native_path, saved_native.to_string()).expect("native checkpoint");
        for args in [&["--resume", &id, "again"][..], &["--close", &id][..]] {
            let out = lab.run(args);
            assert!(!out.status.success());
            assert!(stderr(&out).contains(diagnostic), "{}", stderr(&out));
        }
        assert_eq!(read_json(&meta_path), saved_meta);
        assert_eq!(lab.runs().len(), 1);
        assert_eq!(lab.calls().len(), 1);
    }
}

#[test]
fn resumes_and_closes_a_go_shaped_direct_codex_checkpoint() {
    let lab = Lab::new();
    let id = "session_1234567890abcdef1234567890abcdef";
    let native_id = "00000000-0000-4000-8000-000000000077";
    let dir = lab.state().join("sessions").join(id);
    fs::create_dir_all(&dir).expect("session directory");
    let meta = serde_json::json!({
        "ID": id, "Provider": "codex", "Transport": "codex-exec",
        "Model": "gpt-test", "Effort": "", "Workdir": lab.path("work"),
        "Policy": {
            "CodexSandbox": "", "ClaudeMode": "", "PiTools": "", "AgyMode": "",
            "ClaudeTextOnly": false, "AgySandbox": false, "AgySkip": false
        },
        "Mode": "plan", "PendingRun": "", "Closing": false, "Closed": false
    });
    let native = serde_json::json!({
        "NativeID": native_id, "Model": "gpt-test", "Effort": "",
        "Workdir": lab.path("work"), "Home": lab.path("codex")
    });
    fs::write(dir.join("session.json"), meta.to_string()).expect("Go session");
    fs::write(dir.join("native.json"), native.to_string()).expect("Go native checkpoint");
    let rollout_dir = lab.path("codex/sessions/2026/12/09");
    fs::create_dir_all(&rollout_dir).expect("rollout directory");
    let rollout = format!("rollout-2026-12-09T00-00-00-{native_id}.jsonl");
    fs::write(rollout_dir.join(&rollout), "{\"turn\":1}\n").expect("retained rollout");

    let out = lab
        .command(&["--resume", id, "again"])
        .current_dir(lab.path("home"))
        .output()
        .expect("resume");
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(stdout(&out), "answer 1\n");
    // The legacy plan policy is ignored: resume sends no sandbox override.
    assert!(!lab.calls()[0].contains("--sandbox"), "{}", lab.calls()[0]);
    assert!(lab.calls()[0].ends_with(&format!("resume -- {native_id} -")));
    let out = lab.run(&["--close", id]);
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(lab.calls()[1], format!("archive {native_id}"));
    assert!(lab.path("codex/archived_sessions").join(rollout).is_file());
}

#[test]
fn event_write_failure_interrupts_native_work() {
    let lab = Lab::new();
    // Replace only the disposable copy. Ignore SIGXFSZ and set a file size
    // limit in the worker so the oversized log write returns an I/O error.
    fs::write(lab.path("bin/codex"), r#"#!/bin/sh
sleep 8 &
tool=$!
trap 'kill "$tool" 2>/dev/null; wait "$tool"; echo interrupted > "$CODEX_HOME/interrupts"; exit 130' INT
printf '%s\n' '{"type":"thread.started","thread_id":"00000000-0000-4000-8000-000000000001"}' '{"type":"turn.started"}'
awk 'BEGIN {
    printf "{\"type\":\"large\",\"text\":\"";
    for (i = 0; i < 262144; i++) printf "x";
    print "\"}";
}'
wait "$tool"
"#).expect("test Codex");
    let mut shell = Command::new("/bin/sh");
    shell.args([
        "-c",
        "trap '' XFSZ && ulimit -f 64 && exec \"$@\"",
        "sh",
        env!("CARGO_BIN_EXE_agent"),
    ]);
    let out = lab
        .prepare(shell, &["--provider", "codex", "--model", "m", "work"])
        .output()
        .expect("limited worker");
    assert!(!out.status.success());
    let diag = stderr(&out);
    assert!(
        diag.contains("outcome unresolved: Codex exec protocol: write events:"),
        "{diag}"
    );
    assert!(!diag.contains("context canceled"), "{diag}");
    assert_eq!(lab.control("interrupts"), "interrupted\n");
    assert_eq!(lab.runs()[0]["Uncertain"], true);
}

#[test]
fn confirmed_success_leaves_an_intentional_background_service_running() {
    let lab = Lab::new();
    let mut fixture = fs::OpenOptions::new()
        .append(true)
        .open(lab.path("bin/codex"))
        .expect("test Codex");
    // Keep the inherited lease but detach all stdio from the CLI.
    writeln!(
        fixture,
        "sleep 15 </dev/null >/dev/null 2>&1 &\necho \"$!\" > \"$H/retained\"",
    )
    .expect("background service");
    drop(fixture);
    let (out, id) = lab.start("start a service");
    let pid = lab.control("retained").trim().parse().expect("service PID");
    let continued = alive(pid);
    let closed = lab.run(&["--close", &id]);
    let survived_close = alive(pid);
    if survived_close {
        signal(pid, "-TERM");
    }
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(stdout(&out), "answer 1\n");
    assert!(closed.status.success(), "{}", stderr(&closed));
    assert!(continued && survived_close);
}

#[test]
fn unresolved_delivery_is_never_replayed() {
    let lab = Lab::new();
    lab.set("mode", "uncertain");
    let (out, id) = lab.start("assignment");
    assert!(!out.status.success());
    let run_id = lab.session(&id)["PendingRun"]
        .as_str()
        .expect("pending")
        .to_owned();
    assert!(!run_id.is_empty());
    assert_eq!(
        stderr(&out).lines().last().expect("error line"),
        format!(
            "agent: codex-exec model \"gpt-test\": request 00000000-0000-4000-8000-000000000001 outcome unresolved: Codex exec protocol: exit status 1: simulated transport loss; no confirmed continuation after {run_id}; use --close {id} and start a new session"
        )
    );
    assert!(!stderr(&out).contains("To continue"));
    assert_eq!(lab.runs()[0]["Uncertain"], true);

    lab.set("mode", "ok");
    for args in [
        vec!["--resume", id.as_str(), "retry"],
        vec!["--resume", id.as_str(), "--model", "other", "retry"],
    ] {
        let out = lab.run(&args);
        assert_eq!(
            stderr(&out),
            format!(
                "agent: session has no confirmed continuation after run {run_id}; close this session and start a new one\n"
            )
        );
    }
    assert_eq!(lab.calls().len(), 1, "no further native call");

    let out = lab.run(&["--close", &id]);
    assert_eq!(
        stderr(&out),
        format!(
            "Native release unconfirmed: the prior process did not record a complete native lifecycle.\nClosed session {id}\n"
        )
    );
    lab.assert_no_leak();
}

#[test]
fn a_completed_turn_without_a_rollout_is_unresolved() {
    let lab = Lab::new();
    lab.set("mode", "norollout");
    let (out, id) = lab.start("assignment");
    assert!(!out.status.success());
    assert!(
        stderr(&out).contains("without a local retained rollout"),
        "{}",
        stderr(&out)
    );
    assert!(
        !lab.session(&id)["PendingRun"]
            .as_str()
            .unwrap_or_default()
            .is_empty()
    );
}

#[test]
fn timeout_bounds_drain_of_retained_output_pipes() {
    retained_output("700ms", Duration::from_secs(3), true);
}

#[test]
fn child_exit_bounds_drain_without_cancellation() {
    retained_output("30s", Duration::from_secs(9), false);
}

fn retained_output(timeout: &str, limit: Duration, cancelled: bool) {
    let lab = Lab::new();
    lab.set("mode", "retained-output");
    let start = Instant::now();
    let out = lab.run(&[
        "--provider",
        "codex",
        "--model",
        "m",
        "--timeout",
        timeout,
        "assignment",
    ]);
    let elapsed = start.elapsed();
    let descendant = lab
        .control("retained")
        .trim()
        .parse()
        .expect("retained PID");
    let survived = alive(descendant);
    if survived {
        signal(descendant, "-TERM");
    }
    assert!(elapsed < limit, "pipe drain took {elapsed:?}");
    assert!(survived, "the harness signalled the descendant after exit");
    assert!(!out.status.success());
    assert!(out.stdout.is_empty());
    let diag = stderr(&out);
    assert!(diag.contains("outcome unresolved"), "{diag}");
    assert!(diag.contains("output pipe did not close"), "{diag}");
    assert_eq!(diag.contains("context canceled"), cancelled, "{diag}");
    let id = diag
        .lines()
        .find_map(|line| line.strip_prefix("Session: "))
        .expect("session id");
    let run = &lab.runs()[0];
    assert_eq!(run["Uncertain"], true);
    assert_eq!(run["Result"]["Output"], serde_json::Value::Null);
    assert_ne!(lab.session(id)["PendingRun"], "");
    let run_dir = diag
        .lines()
        .find_map(|line| line.strip_prefix("Run: "))
        .expect("run directory");
    let events = fs::read_to_string(Path::new(run_dir).join("events.jsonl")).expect("events");
    let events: Vec<serde_json::Value> = events
        .lines()
        .map(|line| serde_json::from_str(line).expect("event"))
        .collect();
    let kinds: Vec<&str> = events
        .iter()
        .map(|event| event["type"].as_str().expect("event type"))
        .collect();
    assert_eq!(
        kinds,
        [
            "thread.started",
            "turn.started",
            "item.completed",
            "turn.completed",
            "codex.exec.diagnostic",
        ]
    );
    assert_eq!(events[2]["data"]["item"]["text"], "answer 1");
    assert_eq!(events[4]["data"], "diagnostic before exit\n");
    let resumed = lab.run(&["--resume", id, "next"]);
    assert!(!resumed.status.success());
    assert!(stderr(&resumed).contains("no confirmed continuation"));
    assert_eq!(lab.calls().len(), 1, "resume dispatched a new prompt");
}

#[test]
fn foreground_loss_interrupts_native_work() {
    let lab = Lab::new();
    let mut bystander = Command::new("sleep").arg("30").spawn().expect("bystander");
    lab.set("mode", "hang");
    let mut fg = lab.spawn(&["--provider", "codex", "--model", "m", "work"]);
    let (native, tool, owner) = lab.hung();
    fg.kill().expect("kill foreground");
    let _ = fg.wait();
    assert!(wait_gone(owner), "worker outlived its foreground");
    assert!(wait_gone(native), "native process outlived the interrupt");
    assert!(wait_gone(tool), "tool process outlived the interrupt");
    assert_eq!(lab.control("interrupts"), "interrupted\n");
    let run = &lab.runs()[0];
    assert_eq!(run["Uncertain"], true);
    assert!(
        run["Error"]
            .as_str()
            .is_some_and(|e| e.contains("context canceled"))
    );
    assert!(
        alive(bystander.id()),
        "cleanup touched an unrelated process"
    );
    let _ = bystander.kill();
    let _ = bystander.wait();
}

#[test]
fn a_signal_interrupts_and_records_the_turn() {
    let lab = Lab::new();
    lab.set("mode", "hang");
    let fg = lab.spawn(&["--provider", "codex", "--model", "m", "work"]);
    let (native, tool, _) = lab.hung();
    signal(fg.id(), "-INT");
    let out = fg.wait_with_output().expect("wait");
    assert!(!out.status.success());
    assert!(
        stderr(&out).contains("outcome unresolved"),
        "{}",
        stderr(&out)
    );
    assert!(!alive(native) && !alive(tool));
    assert_eq!(stdout(&out), "");
}

#[test]
fn native_work_keeps_the_session_after_owner_death() {
    let lab = Lab::new();
    lab.set("mode", "hang");
    let mut fg = lab.spawn(&["--provider", "codex", "--model", "m", "work"]);
    let (native, _, owner) = lab.hung();
    signal(owner, "-KILL");
    let _ = fg.wait();
    assert!(alive(native), "the fixture keeps running without its owner");
    let id = fs::read_dir(lab.state().join("sessions"))
        .expect("sessions")
        .flatten()
        .next()
        .expect("session")
        .file_name()
        .to_string_lossy()
        .into_owned();
    for args in [
        vec!["--close", id.as_str()],
        vec!["--resume", id.as_str(), "x"],
    ] {
        let out = lab.run(&args);
        assert!(
            stderr(&out).ends_with("session has an active operation; wait for it to finish\n"),
            "{}",
            stderr(&out)
        );
    }
    signal(native, "-INT");
    assert!(wait_gone(native));
    let out = lab.run(&["--close", &id]);
    assert_eq!(
        stderr(&out),
        format!(
            "Native release unconfirmed: the prior process did not record a complete native lifecycle.\nClosed session {id}\n"
        )
    );
}

#[test]
fn concurrent_owners_are_excluded() {
    let lab = Lab::new();
    let (out, id) = lab.start("first");
    assert!(out.status.success());
    lab.set("mode", "hang");
    let fg = lab.spawn(&["--resume", &id, "second"]);
    let (native, ..) = lab.hung();
    let out = lab.run(&["--resume", &id, "third"]);
    assert!(
        stderr(&out).ends_with("session has an active operation; wait for it to finish\n"),
        "{}",
        stderr(&out)
    );
    signal(fg.id(), "-TERM");
    let _ = fg.wait_with_output();
    assert!(wait_gone(native));
    assert_eq!(
        lab.calls().len(),
        2,
        "the excluded owner made no native call"
    );
}

#[test]
fn pi_requires_the_explicit_router_credential() {
    let lab = Lab::new();
    let out = lab.run(&[
        "--router",
        "http://127.0.0.1:9/v1",
        "--api-key-env",
        "SPRINT_0006_MISSING_KEY",
        "--model",
        "fixture/exact",
        "x",
    ]);
    assert!(
        stderr(&out).contains("pi: SPRINT_0006_MISSING_KEY is required for the selected router"),
        "{}",
        stderr(&out)
    );
    assert!(!out.status.success());
    assert!(out.stdout.is_empty());
}

fn install_claude(lab: &Lab) {
    let fixture = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/claude");
    fs::copy(fixture, lab.path("bin/claude")).expect("Claude fixture");
}

fn wait_claude_file(lab: &Lab, name: &str) -> PathBuf {
    let path = lab.path("work").join(name);
    for _ in 0..250 {
        if fs::metadata(&path).is_ok_and(|m| m.len() > 0) {
            return path;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    panic!("no fixture file {}", path.display())
}

fn claude_pid(lab: &Lab, name: &str) -> u32 {
    fs::read_to_string(wait_claude_file(lab, name))
        .expect("read pid")
        .trim()
        .parse()
        .expect("parse pid")
}

#[test]
fn claude_access_and_role_filter_keep_native_login_without_ambient_credentials() {
    let lab = Lab::new();
    install_claude(&lab);
    fs::create_dir_all(lab.path("home/.agent")).expect("config dir");
    fs::write(
        lab.path("home/.agent/config.json"),
        r#"{"roles":{"reader":{"model":"sonnet","access":"read-only","tools":{"allow":["Read","Grep"]}}}}"#,
    )
    .expect("config");
    let run = lab
        .command(&["--provider", "claude", "--role", "reader", "fenced"])
        .env("OPENAI_API_KEY", "planted-other-provider")
        .env("DIFFUSION_API_KEY", "planted-router")
        .env("CLAUDECODE", "1")
        .env("CLAUDE_CODE_SESSION_ID", "planted-nesting")
        .env("CLAUDE_CODE_OAUTH_TOKEN", "planted-ambient-oauth")
        .output()
        .expect("run Claude");
    assert!(run.status.success(), "{}", stderr(&run));
    assert_eq!(stdout(&run), "fenced\n");
    let check = || {
        let call = read_json(&lab.path("work/native-call.json"));
        assert_eq!(call["permission"], "plan");
        assert_eq!(call["bypass"], false);
        // The role's list keeps only those built-in tools, so MCP servers
        // are dropped; the user's settings stay loaded.
        assert_eq!(call["tools"], "Read,Grep");
        assert_eq!(call["strict"], true);
        assert_eq!(call["noTools"], false);
        assert_eq!(call["settings"], serde_json::Value::Null);
        assert_eq!(call["flagSettings"], r#"{"sandbox":{"enabled":false}}"#);
        call
    };
    let call = check();
    // The CLI has no Claude credential override: an exported key, token
    // or endpoint never changes the native login or billing route.
    for key in [
        "CLAUDE_CODE_OAUTH_TOKEN",
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_BASE_URL",
    ] {
        assert_eq!(call["auth"][key], serde_json::Value::Null, "{key}");
    }
    assert_eq!(call["caller"], "claude");
    let id = session_id(&run);
    let resume = lab.run(&["--resume", &id, "fenced"]);
    assert!(resume.status.success(), "{}", stderr(&resume));
    // Resume leaves permissions and tools to Claude's own session.
    let call = read_json(&lab.path("work/native-call.json"));
    for key in ["permission", "tools", "flagSettings", "disallowed"] {
        assert_eq!(call[key], serde_json::Value::Null, "{key}");
    }
    assert_eq!(
        (&call["bypass"], &call["strict"]),
        (&false.into(), &false.into())
    );

    // Explicit access on a resume or fork uses Claude's native mode for that
    // invocation only. The role's filter is not reapplied, and the next
    // plain continuation sends no override.
    let native = || read_json(&lab.path("work/native-call.json"));
    let resume = lab.run(&["--resume", &id, "--access", "full", "fenced"]);
    assert!(resume.status.success(), "{}", stderr(&resume));
    let call = native();
    assert_eq!(call["permission"], "bypassPermissions");
    assert_eq!(call["bypass"], true);
    assert_eq!(call["flagSettings"], r#"{"sandbox":{"enabled":false}}"#);
    assert_eq!(call["tools"], serde_json::Value::Null);
    let fork = lab.run(&["--fork", &id, "--access", "read-only", "fenced"]);
    assert!(fork.status.success(), "{}", stderr(&fork));
    let call = native();
    assert_eq!(
        (&call["permission"], &call["fork"]),
        (&"plan".into(), &true.into())
    );
    assert_eq!(call["bypass"], false);
    assert_eq!(call["tools"], serde_json::Value::Null);
    let child = session_id(&fork);
    let resume = lab.run(&["--resume", &child, "fenced"]);
    assert!(resume.status.success(), "{}", stderr(&resume));
    let call = native();
    assert_eq!(
        (&call["permission"], &call["fork"]),
        (&serde_json::Value::Null, &false.into())
    );
    for session in [&id, &child] {
        assert!(lab.session(session).get("Access").is_none());
    }
    fs::remove_file(lab.path("work/native-call.json")).expect("clear call");
    let resume = lab.run(&["--resume", &id, "--access", "workspace", "fenced"]);
    assert_eq!(
        stderr(&resume),
        "agent: claude cannot honor access \"workspace\": it has no native setting that confines writes to the workdir; choose full or read-only\n"
    );
    assert!(!lab.path("work/native-call.json").exists());

    // An ordinary full-access session keeps the user's configured tools.
    let run = lab.run(&["--provider", "claude", "--model", "sonnet", "fenced"]);
    assert!(run.status.success(), "{}", stderr(&run));
    let call = read_json(&lab.path("work/native-call.json"));
    assert_eq!(call["permission"], "bypassPermissions");
    assert_eq!(call["strict"], false);
    assert_eq!(call["settings"], serde_json::Value::Null);

    // Claude has no native setting that confines writes to the workdir.
    let sessions = fs::read_dir(lab.path("state/sessions"))
        .expect("sessions")
        .count();
    let run = lab.run(&[
        "--provider",
        "claude",
        "--model",
        "sonnet",
        "--access",
        "workspace",
        "fenced",
    ]);
    assert_eq!(
        stderr(&run),
        "agent: claude cannot honor access \"workspace\" from --access: it has no native setting that confines writes to the workdir; choose full or read-only\n"
    );
    assert_eq!(
        fs::read_dir(lab.path("state/sessions"))
            .expect("sessions")
            .count(),
        sessions
    );
}

#[test]
fn claude_foreground_loss_interrupts_the_owned_tool() {
    let lab = Lab::new();
    install_claude(&lab);
    let mut fg = lab.spawn(&["--provider", "claude", "--model", "sonnet", "interrupt"]);
    let child = claude_pid(&lab, "tool.pid");
    let owner = claude_pid(&lab, "worker.pid");
    let native = read_json(&lab.path("work/native-call.json"))["pid"]
        .as_u64()
        .expect("native PID");
    fg.kill().expect("kill foreground");
    let _ = fg.wait();
    assert!(wait_gone(child) && wait_gone(owner));
    assert!(wait_gone(u32::try_from(native).expect("PID width")));
    assert!(lab.path("work/interrupted").exists());
    assert_eq!(lab.runs()[0]["Uncertain"], true);
}

#[test]
fn claude_retains_lease_after_owner_loss_and_never_replays() {
    let lab = Lab::new();
    install_claude(&lab);
    let mut fg = lab.spawn(&["--provider", "claude", "--model", "sonnet", "hold owner"]);
    let _ = claude_pid(&lab, "tool.pid");
    let owner = claude_pid(&lab, "worker.pid");
    let native = read_json(&lab.path("work/native-call.json"))["pid"]
        .as_u64()
        .expect("native PID");
    let native = u32::try_from(native).expect("PID width");
    signal(owner, "-KILL");
    let _ = fg.wait();
    let id = fs::read_dir(lab.state().join("sessions"))
        .expect("sessions")
        .next()
        .expect("created")
        .expect("session entry")
        .file_name()
        .into_string()
        .expect("session id");
    let blocked = lab.run(&["--resume", &id, "never replay"]);
    signal(native, "-INT");
    assert!(wait_gone(native));
    assert!(stderr(&blocked).contains("session has an active operation"));
    let pending = lab.run(&["--resume", &id, "never replay"]);
    assert!(stderr(&pending).contains("no confirmed continuation"));
    let close = lab.run(&["--close", &id]);
    assert!(close.status.success());
    assert!(stderr(&close).contains("Native release unconfirmed"));
    assert_eq!(lab.runs().len(), 1);
}
