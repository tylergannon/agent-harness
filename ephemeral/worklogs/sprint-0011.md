# Sprint 0011 worklog — Compiled sprint planner with Scope

## Actionable intelligence

- **Worktree `.git` boundary**: `.git` in the worktree points to `/Users/tyler/Projects/agent-harness/.git`, which sits outside the sandboxed worktree root. `docs/sprints/drafts/SPRINT-0010-*.md` already exist verbatim in this worktree, allowing sandboxed fixture extraction under `crates/agent-harness/examples/sprint_plan/fixtures/sprint-0010/` with SHA-256 and commit `c9143c098f1514afcd9cda240cefea53e790f9f8` provenance.
- **Sandbox offline Cargo builds**: `~/.cargo/registry/src` is read-only inside the sandbox. Running Cargo with `CARGO_HOME=/tmp/agent-harness-cargo-home` (symlinked to cached registry index/crates) allows full offline compilation and testing inside the sandbox.
- **Sandbox socket restriction & offline pipe tests**: `fake-app-server` WebSocket binding is blocked inside the sandbox, whereas scripted `codex` subprocess fixtures (`Store::with_codex`) execute the full `Store::start` -> `run_turn_with_schema` -> `OutputSchema` -> `store.close` + `archive` pipeline reliably both inside and outside the sandbox. `sprint_plan` supports both `--codex-program`/`--codex-home` and `--app-server-program` alongside default `~/.agent/config.json` routes.
- **Scratch workdir isolation**: `prepare_scratch_workdir` copies relevant source (`Cargo.toml`, `crates/` excluding `examples/sprint_plan`, `consumers/`, `ephemeral/issue-6-*.md`) while stripping `.git`, `target/`, `docs/sprints/`, `ephemeral/worklog*`, `ephemeral/sprint-planner-proposal/`, and keeping `--state-dir` and `--artifact-dir` outside the scratch directory so answer-key material is absent from the turn workdir.
- **Persistent stdin & safe publish-once**: Holding a single `Exchange<BufReader<StdinLock>, StdoutLock>` for the process lifetime prevents losing pipelined stdin lines across JSONL turns. Because `unsafe_code = "forbid"`, publish-once retains offered bytes in memory, verifies the public candidate is unmodified, writes+fsyncs a private same-filesystem staging file (`0o600`), links it via `std::fs::hard_link` (atomic `AlreadyExists` on collision), fsyncs the parent directory, and removes the public candidate only after publication succeeds.
- **Contrasting second synthesis without new workflow primitives**: `--artifact-dir` writes `bundle.json` (captured intent, drafts, attributed reviews, interview) and `--synthesize-from <bundle.json>` reuses it through the same `Scope`, JSONL interview exchange, and one fresh `MERGE` turn.
- **Audit catches fixed**:
  - `workdir.rs` must also exclude `crates/agent-harness/tests/sprint_plan*.rs` and `tests/workflow*.rs`, since integration tests embed mock Sprint 0010 answers/prompts.
  - Claude's projector (`src/claude/project.rs`) emits `session.tool.input.started` (`id`, `name`) and `session.tool.called` (`id`, `input.{file_path,path,command,pattern,glob}`), distinct from Codex's `command_execution` items; `artifacts.rs` now captures and correlates both.
- **Adversarial review fixes (Codex `gpt-6.2-sol`)**:
  - Reject `--output` overlapping `--artifact-dir` or `--state-dir` via symlink-aware lexical normalization upfront before creating dirs or writing `routes.json`.
  - Track candidate `(dev, ino)` + `offered_bytes`; after `hard_link` commits publication, warn rather than fail on post-commit `sync_dir` errors and remove the public candidate only if its inode and bytes are still unmodified (preserving concurrent edits).
  - Pass explicit `--intent`, `--draft`, `--fixture`, `--synthesize-from`, `--artifact-dir`, `--state-dir`, and `--output` paths into `prepare_scratch_workdir` exclusions so none located under `--project` leak into the scratch workdir.
  - Validate every caller JSONL reply recursively with a custom Serde `Visitor` rejecting duplicate object keys at all nesting levels before decoding.

## Live Proof Evidence (distinct from deterministic offline fixtures)

- **Routes & peer assignments:**
  - `claude` critic (`claude/claude-fable-5-2`, `plan`) reviewed only `codex`'s draft (`session_f73f4fdfc54d760010a5f34852ba8def`).
  - `codex` critic (`codex/gpt-6.2-sol`, `plan`) reviewed only `claude`'s draft (`session_53bafaaa1e7bd1f0abcdce4fc57bc45d`).
  - `editor` (`claude/claude-fable-5-2`, `plan`) executed a fresh interview turn (`session_d0515e20ed894332c43d47f676895b65`) and a fresh synthesis turn (`session_05b44dd96491419f1b064b575dffcf14`).
  - Observed reads across all turns stayed clean of `docs/sprints/SPRINT-0010.md`, critiques, merge notes, and `docs/sprints/SPRINT-0011.md`.
- **Run 1 — non-historical 2-route answer:**
  - **`q2` answer:** `"Require read-only Git review (status, diff, log) on exactly 2 routes only: codex and codex-app-server. Ship claude, agy, and pi with an explicit pre-dispatch unsupported error for read-only Git review instead of implementing Git review adapters for them in this sprint."` (`q3` declined snapshot/allow-rules/Pi Git tool.)
  - **Resulting tasks:** Task 7 (`7. Claude, AGY and Pi: full access only` — rejects `workspace` and `read-only` before dispatch; adds no Git snapshot, allow-rule, or Pi Git tool), while Tasks 5–6 deliver `read-only` Git review on `codex` and `codex-app-server`.
  - **Resulting acceptance clauses:** pre-dispatch non-zero rejection matching `--explain` for `--access workspace` and `--access read-only` on Claude, AGY, and Pi (zero native invocations), plus live `status`/`diff`/`log` and unchanged worktree/index/refs checks on Codex exec and Codex app-server.
  - **Candidate-to-published check:** inspected before approval at `36,990` bytes (SHA-256 `a20f47782debf5ca069108b6536bae3856a244f497e0ff55d2b2dd10127d81fa`); published file matched byte-for-byte (`36,990` bytes, identical SHA-256), public candidate removed, exit `0`.
- **Run 2 — contrasting 5-route synthesis via `--synthesize-from` (1 live turn, `session_ca07f300a924b74e73afedde776b952e`):**
  - **`q2` answer:** `"Require read-only Git review (status, diff, log) on all 5 routes (codex, codex-app-server, claude, agy, and pi) as a hard release requirement; no route may drop to unsupported."` (`q3`: bounded Git snapshot for Claude & AGY plus fixed read-only Git tool in Pi's registry.)
  - **Contrasting tasks:** Task 5 (`5. Hardened Git review reader` — `git_review.rs`, 256 KiB cap), Tasks 7–8 (Claude & AGY per-turn snapshot), and Task 9 (`pi/tools/git.rs`).
  - **Contrasting acceptance clauses:** all 5 routes report staged file/diff/log with unchanged worktree/index/refs; hardened Git reader ignores malicious diff driver and `fsmonitor` hook; resumed Claude/AGY turns reflect fresh snapshot.
  - **Candidate-to-published check:** `36,103` bytes (SHA-256 `966189a3b42eb12e096437917163bfcf0d6194f1f497ac62071fecce8a89bf3d`) matched byte-for-byte after approval, public candidate removed, exit `0`. All 5 live sessions closed (`"Closed":true`).
- **Independent `agent` CLI adversarial review (`gpt-6.2-sol`, `session_7beceb5357ed8c2341dca1945c6fa8a9`, closed):** surfaced 6 findings (artifact/output overlap, concurrent candidate edit race, post-`hard_link` `sync_dir` commit semantics, explicit input/artifact exclusion from scratch workdir, duplicate JSON keys in replies, `#[serde(default)]` schema normalization); all 6 were fixed, covered by tests, and re-audited.

