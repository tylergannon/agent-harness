//! End-to-end process tests driving the compiled `sprint_plan` Cargo example
//! through real stdin/stdout/stderr pipes against a scripted Codex fixture.
#![cfg(unix)]

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::OnceLock;

use serde_json::{Value, json};

static EXAMPLE_BIN: OnceLock<PathBuf> = OnceLock::new();

fn newest_mtime(dir: &Path) -> Option<std::time::SystemTime> {
    let mut latest = None;
    let Ok(entries) = fs::read_dir(dir) else {
        return None;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let candidate = if path.is_dir() {
            newest_mtime(&path)
        } else {
            entry.metadata().ok().and_then(|m| m.modified().ok())
        };
        if let Some(t) = candidate
            && latest.is_none_or(|cur| t > cur)
        {
            latest = Some(t);
        }
    }
    latest
}

fn sprint_plan_bin() -> &'static Path {
    EXAMPLE_BIN
        .get_or_init(|| {
            let exe = std::env::current_exe().expect("current test exe");
            let profile_dir = exe
                .parent()
                .and_then(Path::parent)
                .expect("target profile dir");
            let bin = profile_dir.join("examples").join("sprint_plan");
            let example_src = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/sprint_plan");
            let bin_mtime = bin.metadata().ok().and_then(|m| m.modified().ok());
            let src_mtime = newest_mtime(&example_src);
            let needs_build =
                !bin.is_file() || matches!((bin_mtime, src_mtime), (Some(b), Some(s)) if s > b);
            if needs_build {
                let status = Command::new(env!("CARGO"))
                    .args([
                        "build",
                        "-p",
                        "agent-harness",
                        "--example",
                        "sprint_plan",
                        "--locked",
                    ])
                    .status()
                    .expect("build sprint_plan example");
                assert!(status.success(), "failed to build sprint_plan example");
            }
            assert!(
                bin.is_file(),
                "expected compiled example at {}",
                bin.display()
            );
            bin
        })
        .as_path()
}

struct TestLab {
    _dir: tempfile::TempDir,
    root: PathBuf,
    home: PathBuf,
    project: PathBuf,
    codex_home: PathBuf,
    state_dir: PathBuf,
    artifact_dir: PathBuf,
    script: PathBuf,
}

impl TestLab {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = fs::canonicalize(dir.path()).expect("canonical tempdir");
        let home = root.join("home");
        let project = root.join("project");
        let codex_home = root.join("codex-home");
        let state_dir = root.join("state");
        let artifact_dir = root.join("artifacts");
        for sub in [
            home.join(".agent"),
            project.join("crates/agent-harness/src"),
            project.join("docs/sprints/drafts"),
            codex_home.clone(),
            state_dir.clone(),
            artifact_dir.clone(),
        ] {
            fs::create_dir_all(&sub).expect("create lab subdir");
        }
        // Minimal harness config pointing codex at model `m`.
        fs::write(
            home.join(".agent/config.json"),
            agent_harness::config::STARTER_JSON,
        )
        .expect("write starter config");

        // Project source + planted historical answer-key file that MUST be
        // excluded from the model's scratch workdir.
        fs::write(
            project.join("crates/agent-harness/src/lib.rs"),
            "// sample project source\n",
        )
        .expect("write sample source");
        fs::write(
            project.join("docs/sprints/SPRINT-0010.md"),
            "SECRET_HISTORICAL_ANSWER_KEY_DO_NOT_EXPOSE\n",
        )
        .expect("write answer key");
        fs::write(
            project.join("docs/sprints/drafts/SPRINT-0010-MERGE-NOTES.md"),
            "SECRET_MERGE_NOTES_DO_NOT_EXPOSE\n",
        )
        .expect("write merge notes");

        let script = root.join("scripted-codex");
        write_scripted_codex(&script);

        Self {
            _dir: dir,
            root,
            home,
            project,
            codex_home,
            state_dir,
            artifact_dir,
            script,
        }
    }

    fn write_response(&self, name: &str, json_value: &Value) {
        let serialized = serde_json::to_string(json_value).expect("serialize response");
        // Wrap as JSON string literal for `agent_message.text`.
        let encoded = serde_json::to_string(&serialized).expect("encode json string literal");
        fs::write(self.codex_home.join(format!("resp_{name}.json")), encoded)
            .expect("write response fixture");
    }

    fn write_default_two_lane_responses(&self) {
        self.write_response(
            "critique_claude",
            &json!({
                "per_draft": [{
                    "author": "codex",
                    "keep": ["CLAUDE_CRITIC_KEEP_CODEX_SNAPSHOT"],
                    "fix": ["CLAUDE_CRITIC_FIX_CODEX_ROUTES"]
                }]
            }),
        );
        self.write_response(
            "critique_codex",
            &json!({
                "per_draft": [{
                    "author": "claude",
                    "keep": ["CODEX_CRITIC_KEEP_CLAUDE_POLICY"],
                    "fix": []
                }]
            }),
        );
        self.write_response(
            "interview",
            &json!({
                "briefing": "Drafts disagree on how many routes must ship local Git review.",
                "questions": [
                    "How many routes must support local Git review?",
                    "Any optional note for the merge?"
                ]
            }),
        );
        self.write_response(
            "synthesis",
            &json!({
                "title": "Sprint 0010 · Config-first permissions",
                "summary_l0": "Configure access and web search once across routes.",
                "summary_l1": "Ship route-scoped policy enforcement matching stakeholder route count.",
                "overview": "Unifies permissions behind --access and --web-search.",
                "decisions": [{
                    "question_id": "q1",
                    "decision": "Ship local Git review on 3 routes (codex, codex-app-server, pi).",
                    "rationale": "Matches stakeholder answer q1."
                }],
                "tasks": [{
                    "title": "Implement capability policy table",
                    "description": "Enforce 3-route local Git review in policy.rs and adapters.",
                    "affected_files": [
                        "crates/agent-harness/src/policy.rs",
                        "crates/agent-harness/src/session.rs"
                    ]
                }],
                "acceptance_checks": [
                    "Local Git review passes on codex, codex-app-server, and pi without writes."
                ],
                "risks": [
                    "Native sandbox behavior varies across platforms."
                ],
                "merge_notes": [
                    "Adopted claude's policy table (kept by codex) and resolved codex route count."
                ]
            }),
        );
    }

    fn write_marked_inputs(&self) -> (PathBuf, PathBuf, PathBuf) {
        let inputs_dir = self.root.join("inputs");
        fs::create_dir_all(&inputs_dir).expect("mkdir inputs");
        let intent = inputs_dir.join("intent.md");
        let claude = inputs_dir.join("claude.md");
        let codex = inputs_dir.join("codex.md");
        fs::write(&intent, "# Shared Brief\n\nSHARED_INTENT_MARKER_42\n").expect("write intent");
        fs::write(&claude, "# Claude Draft\n\nCLAUDE_ONLY_MARKER_991\n")
            .expect("write claude draft");
        fs::write(&codex, "# Codex Draft\n\nCODEX_ONLY_MARKER_772\n").expect("write codex draft");
        (intent, claude, codex)
    }

    fn spawn_two_lane(
        &self,
        intent: &Path,
        claude: &Path,
        codex: &Path,
        output: &Path,
    ) -> PlannerProc {
        let mut cmd = Command::new(sprint_plan_bin());
        cmd.args([
            "--intent",
            intent.to_str().expect("intent utf8"),
            "--draft",
            &format!("claude={}", claude.display()),
            "--draft",
            &format!("codex={}", codex.display()),
            "--project",
            self.project.to_str().expect("project utf8"),
            "--output",
            output.to_str().expect("output utf8"),
            "--home",
            self.home.to_str().expect("home utf8"),
            "--state-dir",
            self.state_dir.to_str().expect("state utf8"),
            "--artifact-dir",
            self.artifact_dir.to_str().expect("artifacts utf8"),
            "--critic-route",
            "claude=codex:gpt-5",
            "--critic-route",
            "codex=codex:gpt-5",
            "--editor",
            "codex:gpt-5",
            "--codex-program",
            self.script.to_str().expect("script utf8"),
            "--codex-home",
            self.codex_home.to_str().expect("codex_home utf8"),
            "--debug",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
        PlannerProc::spawn(cmd)
    }
}

struct PlannerProc {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    stderr_handle: Option<std::thread::JoinHandle<String>>,
}

impl PlannerProc {
    fn spawn(mut cmd: Command) -> Self {
        let mut child = cmd.spawn().expect("spawn sprint_plan");
        let stdin = child.stdin.take().expect("piped stdin");
        let stdout = BufReader::new(child.stdout.take().expect("piped stdout"));
        let mut stderr = child.stderr.take().expect("piped stderr");
        let stderr_handle = std::thread::spawn(move || {
            let mut buf = String::new();
            let _ = stderr.read_to_string(&mut buf);
            buf
        });
        Self {
            child,
            stdin: Some(stdin),
            stdout,
            stderr_handle: Some(stderr_handle),
        }
    }

    fn read_jsonl(&mut self) -> Option<Value> {
        let mut line = String::new();
        let n = self.stdout.read_line(&mut line).expect("read stdout line");
        if n == 0 {
            return None;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        let parsed: Value = serde_json::from_str(trimmed)
            .unwrap_or_else(|e| panic!("non-JSONL line on stdout: {trimmed:?} ({e})"));
        Some(parsed)
    }

    fn send_line(&mut self, line: &str) {
        let stdin = self.stdin.as_mut().expect("stdin still open");
        writeln!(stdin, "{line}").expect("write stdin line");
        stdin.flush().expect("flush stdin");
    }

    fn close_stdin(&mut self) {
        self.stdin.take();
    }

    fn finish(mut self) -> (i32, Vec<String>, String) {
        self.stdin.take();
        let mut trailing_stdout = Vec::new();
        loop {
            let mut line = String::new();
            let n = self.stdout.read_line(&mut line).expect("drain stdout");
            if n == 0 {
                break;
            }
            trailing_stdout.push(line);
        }
        let status = self.child.wait().expect("wait child");
        let stderr = self
            .stderr_handle
            .take()
            .expect("stderr thread")
            .join()
            .expect("join stderr");
        (status.code().unwrap_or(-1), trailing_stdout, stderr)
    }
}

/// Writes an executable shell script implementing the Codex CLI `exec --json`
/// and `archive` contract. Routes each turn deterministically by inspecting the
/// prompt received on stdin and records workdir/prompt checks.
fn write_scripted_codex(path: &Path) {
    let script = r#"#!/bin/sh
set -eu
H="$CODEX_HOME"
if [ "${1:-}" = "archive" ]; then
    id="$2"
    f=$(find "$H/sessions" -name "rollout-*-$id.jsonl" 2>/dev/null | head -n 1 || true)
    if [ -z "$f" ]; then
        echo "no rollout for $id" >&2
        exit 1
    fi
    mkdir -p "$H/archived_sessions"
    mv "$f" "$H/archived_sessions/"
    printf '%s\n' "$id" >> "$H/archived"
    exit 0
fi

# Atomic sequence counter using mkdir lock for concurrent parallel critics.
lock="$H/seq.lock"
while ! mkdir "$lock" 2>/dev/null; do
    sleep 0.01
done
n=0
if [ -f "$H/seq" ]; then
    n=$(cat "$H/seq")
fi
n=$((n + 1))
printf '%s' "$n" > "$H/seq"
rmdir "$lock"

prompt_file="$H/prompt-$n.txt"
cat > "$prompt_file"
pwd > "$H/workdir-$n.txt"

# Check whether any forbidden historical file leaked into the turn workdir.
if [ -e "docs/sprints/SPRINT-0010.md" ] || [ -e ".git" ] || [ -e "crates/agent-harness/examples/sprint_plan" ]; then
    echo "leaked" >> "$H/workdir_leaks"
fi

kind="unknown"
if grep -q "You are a peer sprint critic." "$prompt_file"; then
    has_claude=0
    has_codex=0
    has_gemini=0
    if grep -q '"claude":' "$prompt_file"; then has_claude=1; fi
    if grep -q '"codex":' "$prompt_file"; then has_codex=1; fi
    if grep -q '"gemini":' "$prompt_file"; then has_gemini=1; fi
    if [ "$has_claude" -eq 0 ] && [ "$has_codex" -eq 1 ]; then
        kind="critique_claude"
    elif [ "$has_codex" -eq 0 ] && [ "$has_claude" -eq 1 ]; then
        kind="critique_codex"
    elif [ "$has_gemini" -eq 0 ] && [ "$has_claude" -eq 1 ] && [ "$has_codex" -eq 1 ]; then
        kind="critique_gemini"
    fi
elif grep -q "You are the sprint editor preparing a concise stakeholder interview." "$prompt_file"; then
    kind="interview"
elif grep -q "You are the sprint editor synthesizing the canonical sprint plan" "$prompt_file"; then
    kind="synthesis"
fi

printf '%s:%s\n' "$n" "$kind" >> "$H/turn_kinds"

# Optional deterministic ordering barrier: force codex critic to finish before claude critic.
if [ -f "$H/force_codex_first" ]; then
    if [ "$kind" = "critique_claude" ]; then
        i=0
        while [ ! -f "$H/codex_done" ] && [ "$i" -lt 200 ]; do
            sleep 0.02
            i=$((i + 1))
        done
    fi
fi

id=$(printf '00000000-0000-4000-8000-%012d' "$n")
printf '{"type":"thread.started","thread_id":"%s"}\n' "$id"
d="$H/sessions/2026/12/09"
mkdir -p "$d"
printf '{"turn":%s}\n' "$n" >> "$d/rollout-2026-12-09T00-00-00-$id.jsonl"
printf '{"type":"turn.started"}\n'

resp_file="$H/resp_${kind}.json"
if [ ! -f "$resp_file" ]; then
    echo "missing fixture response for kind=$kind" >&2
    exit 1
fi
answer=$(cat "$resp_file")
printf '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":%s}}\n' "$answer"
printf '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":5,"reasoning_output_tokens":0}}\n'

if [ "$kind" = "critique_codex" ]; then
    touch "$H/codex_done"
fi
"#;
    fs::write(path, script).expect("write scripted codex");
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).expect("chmod scripted codex");
}

#[test]
fn happy_path_parallel_attribution_batched_interview_inspect_and_publish() {
    let lab = TestLab::new();
    lab.write_default_two_lane_responses();
    // Force codex critic to complete strictly before claude critic.
    fs::write(lab.codex_home.join("force_codex_first"), "1").expect("set barrier");

    let (intent, claude, codex) = lab.write_marked_inputs();
    let dest = lab.root.join("published/SPRINT-0010.md");
    let mut proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);

    // 1. Batched interview request on stdout.
    let q_msg = proc.read_jsonl().expect("questions jsonl");
    assert_eq!(q_msg["type"], "questions");
    assert_eq!(
        q_msg["briefing"],
        "Drafts disagree on how many routes must ship local Git review."
    );
    let qs = q_msg["questions"].as_array().expect("questions array");
    assert_eq!(qs.len(), 2);
    assert_eq!(qs[0]["id"], "q1");
    assert_eq!(qs[1]["id"], "q2");

    // 2. Reply with exact IDs including a valid blank string answer.
    proc.send_line(r#"{"answers":{"q1":"3 routes: codex, codex-app-server, pi","q2":""}}"#);

    // 3. Approval request arrives; inspect candidate while process waits.
    let appr = proc.read_jsonl().expect("approval jsonl");
    assert_eq!(appr["type"], "approval");
    let candidate_path = PathBuf::from(appr["candidate"].as_str().expect("candidate path"));
    let destination_path = PathBuf::from(appr["destination"].as_str().expect("destination path"));
    assert_eq!(destination_path, dest);
    assert!(
        candidate_path.is_file(),
        "caller must be able to open candidate while process waits"
    );
    assert!(
        !dest.exists(),
        "destination must not exist before explicit approval"
    );
    let inspected_bytes = fs::read(&candidate_path).expect("read candidate while waiting");
    let inspected_text = String::from_utf8(inspected_bytes.clone()).expect("utf8 markdown");
    assert!(
        inspected_text.contains("3 routes: codex, codex-app-server, pi"),
        "rendered candidate must record stakeholder answer: {inspected_text}"
    );

    // 4. Approve and verify final JSONL result + exit code 0.
    proc.send_line(r#"{"approved":true}"#);
    let res = proc.read_jsonl().expect("result jsonl");
    assert_eq!(res["type"], "result");
    assert_eq!(res["status"], "published");
    assert_eq!(PathBuf::from(res["plan"].as_str().expect("plan")), dest);

    let (code, trailing, stderr) = proc.finish();
    assert_eq!(code, 0, "stderr: {stderr}");
    assert!(
        stderr.contains("[workflow:"),
        "expected debug scope tracing on stderr: {stderr}"
    );
    assert!(
        trailing.is_empty(),
        "unexpected trailing stdout: {trailing:?}"
    );

    // 5. Published bytes match inspected bytes byte-for-byte; candidate removed.
    let published_bytes = fs::read(&dest).expect("read published plan");
    assert_eq!(published_bytes, inspected_bytes);
    assert!(
        !candidate_path.exists(),
        "public candidate must be removed after publication"
    );

    // 6. Verify scratch workdir had zero answer-key leakage.
    assert!(
        !lab.codex_home.join("workdir_leaks").exists(),
        "forbidden answer-key files leaked into model turn workdir"
    );

    // 7. Verify critic prompts (via durable runs/*/run.json and artifacts) for
    //    shared brief + exact peer markers and zero self-draft leakage.
    let turns_json: Value = serde_json::from_str(
        &fs::read_to_string(lab.artifact_dir.join("turns.json")).expect("read turns.json"),
    )
    .expect("parse turns.json");
    let turns = turns_json.as_array().expect("turns array");
    assert_eq!(turns.len(), 4, "2 critics + 1 interview + 1 synthesis");

    let mut saw_claude_critic = false;
    let mut saw_codex_critic = false;
    let mut saw_interview = false;
    let mut saw_synthesis = false;
    for turn in turns {
        let stage = turn["stage"].as_str().expect("stage");
        let prompt_rel = turn["prompt_file"].as_str().expect("prompt_file");
        let prompt = fs::read_to_string(lab.artifact_dir.join(prompt_rel)).expect("read prompt");
        let run_dir = PathBuf::from(turn["run_dir"].as_str().expect("run_dir"));
        let run_record: Value = serde_json::from_str(
            &fs::read_to_string(run_dir.join("run.json")).expect("read run.json"),
        )
        .expect("parse run.json");
        assert_eq!(
            run_record["Prompt"].as_str().expect("run prompt"),
            prompt,
            "captured prompt must match durable run.json prompt"
        );
        match stage {
            "sprint-plan/critique/claude" => {
                saw_claude_critic = true;
                assert!(prompt.contains("SHARED_INTENT_MARKER_42"));
                assert!(prompt.contains("CODEX_ONLY_MARKER_772"));
                assert!(
                    !prompt.contains("CLAUDE_ONLY_MARKER_991"),
                    "claude critic must never receive its own draft"
                );
            }
            "sprint-plan/critique/codex" => {
                saw_codex_critic = true;
                assert!(prompt.contains("SHARED_INTENT_MARKER_42"));
                assert!(prompt.contains("CLAUDE_ONLY_MARKER_991"));
                assert!(
                    !prompt.contains("CODEX_ONLY_MARKER_772"),
                    "codex critic must never receive its own draft"
                );
            }
            "sprint-plan/interview" => {
                saw_interview = true;
                // Verify parallel out-of-order completion preserved exact critic attribution.
                assert!(prompt.contains("CLAUDE_ONLY_MARKER_991"));
                assert!(prompt.contains("CODEX_ONLY_MARKER_772"));
                let claude_pos = prompt
                    .find("\"claude\": {\n    \"per_draft\"")
                    .expect("claude review attributed under claude key");
                let claude_keep_pos = prompt
                    .find("CLAUDE_CRITIC_KEEP_CODEX_SNAPSHOT")
                    .expect("claude keep finding");
                let codex_pos = prompt
                    .find("\"codex\": {\n    \"per_draft\"")
                    .expect("codex review attributed under codex key");
                let codex_keep_pos = prompt
                    .find("CODEX_CRITIC_KEEP_CLAUDE_POLICY")
                    .expect("codex keep finding");
                assert!(claude_pos < claude_keep_pos && claude_keep_pos < codex_pos);
                assert!(codex_pos < codex_keep_pos);
            }
            "sprint-plan/synthesis" => {
                saw_synthesis = true;
                assert!(
                    prompt
                        .contains("Drafts disagree on how many routes must ship local Git review.")
                );
                assert!(prompt.contains("3 routes: codex, codex-app-server, pi"));
            }
            other => panic!("unexpected stage {other}"),
        }
    }
    assert!(saw_claude_critic && saw_codex_critic && saw_interview && saw_synthesis);

    // 8. Verify every owned session was closed and archived (4 turns -> 4 archives).
    let archived = fs::read_to_string(lab.codex_home.join("archived")).expect("archived log");
    assert_eq!(archived.lines().count(), 4);
    assert!(lab.artifact_dir.join("bundle.json").is_file());
}

#[test]
fn contrasting_synthesis_reuses_bundle_with_single_model_turn() {
    let lab = TestLab::new();
    lab.write_default_two_lane_responses();
    let (intent, claude, codex) = lab.write_marked_inputs();
    let dest1 = lab.root.join("out/plan1.md");

    // First full run captures bundle.json.
    let mut proc1 = lab.spawn_two_lane(&intent, &claude, &codex, &dest1);
    let _ = proc1.read_jsonl().expect("questions");
    proc1.send_line(r#"{"answers":{"q1":"3 routes","q2":""}}"#);
    let _ = proc1.read_jsonl().expect("approval");
    proc1.send_line(r#"{"approved":true}"#);
    let _ = proc1.read_jsonl().expect("result");
    assert_eq!(proc1.finish().0, 0);

    let bundle_path = lab.artifact_dir.join("bundle.json");
    assert!(bundle_path.is_file());

    // Reset turn counter and run contrasting synthesis reusing the captured bundle.
    let _ = fs::remove_file(lab.codex_home.join("turn_kinds"));
    lab.write_response(
        "synthesis",
        &json!({
            "title": "Sprint 0010 · Contrasting five-route plan",
            "summary_l0": "Ship local Git review across all five routes.",
            "summary_l1": "Adds Git reader wrappers for Claude, AGY, and Pi alongside Codex.",
            "overview": "Contrasting five-route scope chosen by stakeholder.",
            "decisions": [{
                "question_id": "q1",
                "decision": "Require all 5 routes for local Git review.",
                "rationale": "Contrasting stakeholder answer."
            }],
            "tasks": [{
                "title": "Implement five-route Git review",
                "description": "Wire local Git review across codex, codex-app-server, claude, agy, and pi.",
                "affected_files": ["crates/agent-harness/src/policy.rs"]
            }],
            "acceptance_checks": [
                "All 5 routes return local git status/diff/log in read-only mode."
            ],
            "risks": [],
            "merge_notes": []
        }),
    );

    let dest2 = lab.root.join("out/plan2.md");
    let artifact_dir2 = lab.root.join("artifacts2");
    let mut cmd = Command::new(sprint_plan_bin());
    cmd.args([
        "--synthesize-from",
        bundle_path.to_str().expect("bundle utf8"),
        "--project",
        lab.project.to_str().expect("project utf8"),
        "--output",
        dest2.to_str().expect("dest2 utf8"),
        "--home",
        lab.home.to_str().expect("home utf8"),
        "--state-dir",
        lab.root.join("state2").to_str().expect("state2 utf8"),
        "--artifact-dir",
        artifact_dir2.to_str().expect("artifacts2 utf8"),
        "--editor",
        "codex:gpt-5",
        "--codex-program",
        lab.script.to_str().expect("script utf8"),
        "--codex-home",
        lab.codex_home.to_str().expect("codex_home utf8"),
    ])
    .stdin(Stdio::piped())
    .stdout(Stdio::piped())
    .stderr(Stdio::piped());

    let mut proc2 = PlannerProc::spawn(cmd);
    let q_msg = proc2.read_jsonl().expect("reused questions");
    assert_eq!(q_msg["type"], "questions");
    proc2.send_line(r#"{"answers":{"q1":"all 5 routes","q2":"contrast"}}"#);
    let appr = proc2.read_jsonl().expect("approval");
    assert_eq!(appr["type"], "approval");
    proc2.send_line(r#"{"approved":true}"#);
    let res = proc2.read_jsonl().expect("result");
    assert_eq!(res["status"], "published");
    let (code, _, stderr) = proc2.finish();
    assert_eq!(code, 0, "stderr: {stderr}");

    // Exactly ONE model turn ran (synthesis only).
    let turn_kinds = fs::read_to_string(lab.codex_home.join("turn_kinds")).expect("turn_kinds");
    let kinds: Vec<&str> = turn_kinds.lines().collect();
    assert_eq!(kinds.len(), 1, "expected 1 synthesis turn, got {kinds:?}");
    assert!(kinds[0].ends_with(":synthesis"), "{kinds:?}");

    let plan2 = fs::read_to_string(&dest2).expect("read plan2");
    assert!(plan2.contains("all 5 routes"));
    assert!(plan2.contains("Implement five-route Git review"));
}

#[test]
fn empty_interview_skips_question_exchange() {
    let lab = TestLab::new();
    lab.write_default_two_lane_responses();
    lab.write_response(
        "interview",
        &json!({
            "briefing": "Drafts agree on all material decisions.",
            "questions": []
        }),
    );
    let (intent, claude, codex) = lab.write_marked_inputs();
    let dest = lab.root.join("out/empty-interview.md");
    let mut proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);

    // First message MUST be approval (no questions exchange!).
    let first = proc.read_jsonl().expect("approval jsonl");
    assert_eq!(
        first["type"], "approval",
        "empty interview must skip questions exchange"
    );
    proc.send_line(r#"{"approved":true}"#);
    let res = proc.read_jsonl().expect("result jsonl");
    assert_eq!(res["status"], "published");
    let (code, _, stderr) = proc.finish();
    assert_eq!(code, 0, "stderr: {stderr}");
    assert!(dest.is_file());
}

#[test]
fn invalid_review_missing_duplicate_or_unknown_target_stops_before_interview() {
    let cases = [
        ("missing", json!({ "per_draft": [] })),
        (
            "duplicate",
            json!({
                "per_draft": [
                    { "author": "codex", "keep": ["a"], "fix": [] },
                    { "author": "codex", "keep": ["b"], "fix": [] }
                ]
            }),
        ),
        (
            "unknown_self",
            json!({
                "per_draft": [
                    { "author": "claude", "keep": ["self"], "fix": [] }
                ]
            }),
        ),
    ];

    for (label, bad_review) in cases {
        let lab = TestLab::new();
        lab.write_default_two_lane_responses();
        lab.write_response("critique_claude", &bad_review);

        let (intent, claude, codex) = lab.write_marked_inputs();
        let dest = lab.root.join(format!("out/{label}.md"));
        let proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);
        let (code, stdout_lines, stderr) = proc.finish();

        assert_eq!(code, 1, "case {label}: expected exit 1, stderr: {stderr}");
        assert!(
            stdout_lines.is_empty(),
            "case {label}: invalid review must emit nothing on stdout, got {stdout_lines:?}"
        );
        assert!(
            stderr.contains("claude"),
            "case {label}: stderr must identify failing lane: {stderr}"
        );
        assert!(!dest.exists(), "case {label}: must not publish");

        // Neither interview nor synthesis may have started, and both critic
        // sessions must have been joined and archived.
        let turn_kinds = fs::read_to_string(lab.codex_home.join("turn_kinds")).expect("turn_kinds");
        assert!(
            !turn_kinds.contains("interview") && !turn_kinds.contains("synthesis"),
            "case {label}: workflow did not stop before interview: {turn_kinds}"
        );
        let archived = fs::read_to_string(lab.codex_home.join("archived")).expect("archived");
        assert_eq!(
            archived.lines().count(),
            2,
            "case {label}: both started critic sessions must be joined and closed"
        );
    }
}

#[test]
fn interview_rejects_missing_extra_or_duplicate_answer_ids() {
    for (label, reply) in [
        ("missing_id", r#"{"answers":{"q1":"only q1"}}"#),
        (
            "extra_id",
            r#"{"answers":{"q1":"a","q2":"b","q3":"extra"}}"#,
        ),
        (
            "duplicate_id",
            r#"{"answers":{"q1":"first","q1":"second","q2":""}}"#,
        ),
    ] {
        let lab = TestLab::new();
        lab.write_default_two_lane_responses();
        let (intent, claude, codex) = lab.write_marked_inputs();
        let dest = lab.root.join(format!("out/{label}.md"));
        let mut proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);

        let q = proc.read_jsonl().expect("questions");
        assert_eq!(q["type"], "questions");
        proc.send_line(reply);

        let (code, trailing, stderr) = proc.finish();
        assert_eq!(code, 1, "case {label}: expected exit 1, stderr: {stderr}");
        assert!(
            trailing.is_empty(),
            "case {label}: trailing stdout {trailing:?}"
        );
        assert!(
            stderr.contains("mismatch") || stderr.contains("duplicate JSON key"),
            "case {label}: stderr should explain rejection: {stderr}"
        );
        assert!(!dest.exists());
        let turn_kinds = fs::read_to_string(lab.codex_home.join("turn_kinds")).expect("turn_kinds");
        assert!(
            !turn_kinds.contains("synthesis"),
            "case {label}: synthesis must not run after rejected answers"
        );
    }
}

#[test]
fn decline_emits_declined_result_retains_candidate_and_exits_2() {
    let lab = TestLab::new();
    lab.write_default_two_lane_responses();
    let (intent, claude, codex) = lab.write_marked_inputs();
    let dest = lab.root.join("out/declined.md");
    let mut proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);

    let _ = proc.read_jsonl().expect("questions");
    proc.send_line(r#"{"answers":{"q1":"3 routes","q2":""}}"#);

    let appr = proc.read_jsonl().expect("approval");
    let candidate = PathBuf::from(appr["candidate"].as_str().expect("candidate"));
    let reviewed_bytes = fs::read(&candidate).expect("read candidate");

    proc.send_line(r#"{"approved":false}"#);
    let res = proc.read_jsonl().expect("declined result");
    assert_eq!(res["type"], "result");
    assert_eq!(res["status"], "declined");
    assert_eq!(
        PathBuf::from(res["candidate"].as_str().expect("candidate")),
        candidate
    );

    let (code, trailing, stderr) = proc.finish();
    assert_eq!(code, 2, "expected exit code 2 on decline, stderr: {stderr}");
    assert!(trailing.is_empty());
    assert!(!dest.exists(), "declined plan must not be published");
    assert_eq!(
        fs::read(&candidate).expect("candidate retained"),
        reviewed_bytes
    );
}

#[test]
fn eof_and_malformed_approval_retain_candidate_and_report_on_stderr() {
    for (label, malformed_reply) in [
        ("eof", None),
        ("non_boolean", Some(r#"{"approved":"true"}"#)),
        ("unknown_field", Some(r#"{"approved":true,"extra":1}"#)),
        (
            "duplicate_key",
            Some(r#"{"approved":false,"approved":true}"#),
        ),
        ("invalid_json", Some("{not valid json")),
    ] {
        let lab = TestLab::new();
        lab.write_default_two_lane_responses();
        let (intent, claude, codex) = lab.write_marked_inputs();
        let dest = lab.root.join(format!("out/{label}.md"));
        let mut proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);

        let _ = proc.read_jsonl().expect("questions");
        proc.send_line(r#"{"answers":{"q1":"3 routes","q2":""}}"#);

        let appr = proc.read_jsonl().expect("approval");
        let candidate = PathBuf::from(appr["candidate"].as_str().expect("candidate"));
        let reviewed_bytes = fs::read(&candidate).expect("read candidate");

        match malformed_reply {
            Some(line) => proc.send_line(line),
            None => proc.close_stdin(),
        }

        let (code, trailing, stderr) = proc.finish();
        assert_eq!(code, 1, "case {label}: expected exit 1, stderr: {stderr}");
        assert!(
            trailing.is_empty(),
            "case {label}: trailing stdout {trailing:?}"
        );
        assert!(
            !dest.exists(),
            "case {label}: destination must remain absent"
        );
        assert_eq!(
            fs::read(&candidate).expect("candidate retained"),
            reviewed_bytes,
            "case {label}: candidate must remain intact"
        );
        assert!(
            stderr.contains(&candidate.display().to_string()),
            "case {label}: stderr must report retained candidate path: {stderr}"
        );
    }
}

#[test]
fn destination_collision_at_publish_does_not_overwrite_either_path() {
    let lab = TestLab::new();
    lab.write_default_two_lane_responses();
    let (intent, claude, codex) = lab.write_marked_inputs();
    let dest = lab.root.join("out/collision.md");
    let mut proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);

    let _ = proc.read_jsonl().expect("questions");
    proc.send_line(r#"{"answers":{"q1":"3 routes","q2":""}}"#);

    let appr = proc.read_jsonl().expect("approval");
    let candidate = PathBuf::from(appr["candidate"].as_str().expect("candidate"));
    let reviewed_bytes = fs::read(&candidate).expect("read candidate");

    // Create destination AFTER approval request while process waits.
    let existing = b"# EXISTING CANONICAL PLAN - DO NOT OVERWRITE\n";
    fs::write(&dest, existing).expect("plant collision file");

    proc.send_line(r#"{"approved":true}"#);
    let (code, trailing, stderr) = proc.finish();

    assert_eq!(code, 1, "collision must exit 1, stderr: {stderr}");
    assert!(trailing.is_empty(), "no published result on collision");
    assert_eq!(
        fs::read(&dest).expect("destination preserved"),
        existing,
        "collision must NOT overwrite existing destination"
    );
    assert_eq!(
        fs::read(&candidate).expect("candidate preserved"),
        reviewed_bytes,
        "collision must NOT overwrite or delete candidate"
    );
    assert!(
        stderr.contains(&candidate.display().to_string()),
        "stderr must report retained candidate path: {stderr}"
    );
}

#[test]
fn edited_candidate_at_publish_refuses_without_overwriting_either_path() {
    let lab = TestLab::new();
    lab.write_default_two_lane_responses();
    let (intent, claude, codex) = lab.write_marked_inputs();
    let dest = lab.root.join("out/edited.md");
    let mut proc = lab.spawn_two_lane(&intent, &claude, &codex, &dest);

    let _ = proc.read_jsonl().expect("questions");
    proc.send_line(r#"{"answers":{"q1":"3 routes","q2":""}}"#);

    let appr = proc.read_jsonl().expect("approval");
    let candidate = PathBuf::from(appr["candidate"].as_str().expect("candidate"));

    // Modify candidate on disk before approving.
    let edited = b"# EDITED BY EXTERNAL TOOL WHILE WAITING\n";
    fs::write(&candidate, edited).expect("edit candidate");

    proc.send_line(r#"{"approved":true}"#);
    let (code, trailing, stderr) = proc.finish();

    assert_eq!(code, 1, "edited candidate must exit 1, stderr: {stderr}");
    assert!(
        trailing.is_empty(),
        "no published result on edited candidate"
    );
    assert!(
        !dest.exists(),
        "edited candidate must not publish destination"
    );
    assert_eq!(
        fs::read(&candidate).expect("edited candidate preserved"),
        edited,
        "must not overwrite user's edited candidate"
    );
    assert!(
        stderr.contains(&candidate.display().to_string()),
        "stderr must report retained candidate path: {stderr}"
    );
}

#[test]
fn sprint_0010_fixture_with_optional_gemini_third_lane() {
    let lab = TestLab::new();
    lab.write_response(
        "critique_claude",
        &json!({
            "per_draft": [
                { "author": "codex", "keep": ["Snapshot design"], "fix": [] },
                { "author": "gemini", "keep": ["Policy matrix"], "fix": ["Clarify agy"] }
            ]
        }),
    );
    lab.write_response(
        "critique_codex",
        &json!({
            "per_draft": [
                { "author": "claude", "keep": ["Capability table"], "fix": [] },
                { "author": "gemini", "keep": ["git_read flags"], "fix": [] }
            ]
        }),
    );
    lab.write_response(
        "critique_gemini",
        &json!({
            "per_draft": [
                { "author": "claude", "keep": ["Honest starting point"], "fix": [] },
                { "author": "codex", "keep": ["First slice"], "fix": [] }
            ]
        }),
    );
    lab.write_response(
        "interview",
        &json!({
            "briefing": "Three drafts differ on local Git review route count.",
            "questions": ["How many routes must support read-only Git review?"]
        }),
    );
    lab.write_response(
        "synthesis",
        &json!({
            "title": "Sprint 0010 · Three-lane synthesis",
            "summary_l0": "Three-lane synthesis over Sprint 0010 fixture.",
            "summary_l1": "Combines Claude, Codex, and Gemini drafts.",
            "overview": "Synthesized from Sprint 0010 provenance fixture.",
            "decisions": [{
                "question_id": "q1",
                "decision": "Ship 3 routes",
                "rationale": "Stakeholder answer."
            }],
            "tasks": [{
                "title": "Add policy engine",
                "description": "Implement policy.rs for 3 routes.",
                "affected_files": ["crates/agent-harness/src/policy.rs"]
            }],
            "acceptance_checks": ["3 routes pass read-only Git review."],
            "risks": [],
            "merge_notes": ["Combined all three peer critiques."]
        }),
    );

    let fixture =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/sprint_plan/fixtures/sprint-0010");
    let dest = lab.root.join("out/three-lane.md");
    let mut cmd = Command::new(sprint_plan_bin());
    cmd.args([
        "--fixture",
        fixture.to_str().expect("fixture utf8"),
        "--gemini",
        "--project",
        lab.project.to_str().expect("project utf8"),
        "--output",
        dest.to_str().expect("dest utf8"),
        "--home",
        lab.home.to_str().expect("home utf8"),
        "--state-dir",
        lab.state_dir.to_str().expect("state utf8"),
        "--artifact-dir",
        lab.artifact_dir.to_str().expect("artifacts utf8"),
        "--critic-route",
        "claude=codex:gpt-5",
        "--critic-route",
        "codex=codex:gpt-5",
        "--critic-route",
        "gemini=codex:gpt-5",
        "--editor",
        "codex:gpt-5",
        "--codex-program",
        lab.script.to_str().expect("script utf8"),
        "--codex-home",
        lab.codex_home.to_str().expect("codex_home utf8"),
    ])
    .stdin(Stdio::piped())
    .stdout(Stdio::piped())
    .stderr(Stdio::piped());

    let mut proc = PlannerProc::spawn(cmd);
    let q = proc.read_jsonl().expect("questions");
    assert_eq!(q["type"], "questions");
    proc.send_line(r#"{"answers":{"q1":"3 routes"}}"#);
    let appr = proc.read_jsonl().expect("approval");
    assert_eq!(appr["type"], "approval");
    proc.send_line(r#"{"approved":true}"#);
    let res = proc.read_jsonl().expect("result");
    assert_eq!(res["status"], "published");
    let (code, _, stderr) = proc.finish();
    assert_eq!(code, 0, "stderr: {stderr}");

    // 3 critics + 1 interview + 1 synthesis = 5 turns, all archived.
    let archived = fs::read_to_string(lab.codex_home.join("archived")).expect("archived");
    assert_eq!(archived.lines().count(), 5);
}

#[test]
fn output_overlapping_artifact_or_state_dir_is_rejected_before_writing() {
    let lab = TestLab::new();
    lab.write_default_two_lane_responses();
    let (intent, claude, codex) = lab.write_marked_inputs();

    // Plant an existing file at artifact_dir/routes.json and point --output at it.
    let sentinel = b"DO NOT OVERWRITE EXISTING FILE\n";
    let overlapping_dest = lab.artifact_dir.join("routes.json");
    fs::write(&overlapping_dest, sentinel).expect("write sentinel");

    let proc = lab.spawn_two_lane(&intent, &claude, &codex, &overlapping_dest);
    let (code, stdout_lines, stderr) = proc.finish();
    assert_eq!(code, 1, "overlapping --artifact-dir must exit 1: {stderr}");
    assert!(stdout_lines.is_empty());
    assert!(stderr.contains("--artifact-dir"), "{stderr}");
    assert_eq!(
        fs::read(&overlapping_dest).expect("sentinel preserved"),
        sentinel,
        "artifact recorder must never clobber --output"
    );

    // Also reject --output overlapping --state-dir.
    let state_overlap = lab.state_dir.join("sessions");
    let proc = lab.spawn_two_lane(&intent, &claude, &codex, &state_overlap);
    let (code, stdout_lines, stderr) = proc.finish();
    assert_eq!(code, 1, "overlapping --state-dir must exit 1: {stderr}");
    assert!(stdout_lines.is_empty());
    assert!(stderr.contains("--state-dir"), "{stderr}");
    assert!(
        !state_overlap.exists(),
        "state dir must not create overlapping output path"
    );
}
