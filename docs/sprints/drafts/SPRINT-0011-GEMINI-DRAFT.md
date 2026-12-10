# Sprint 0011 · Saved-Draft Sprint Planner with Scope

## Pyramid Index

- L0 · Prove a coding agent can drive one foreground Rust workflow turning competing saved drafts and a stakeholder answer into an approved sprint file.
- L1 · Add `agent_harness::workflow` (`Scope`, typed plan-mode turns, JSONL caller I/O) and a saved-draft planner with isolated peer critiques, batched interview, synthesis, and approval-gated publish.
- L2 · Verify deterministically with materialized Sprint 0010 fixtures and live across real routes without a state service or replay engine.

## Use Cases

1. **Agent-driven synthesis**: A calling agent supplies an intent file, saved drafts, and destination path; answers one batched `questions` JSONL request on `stdin`; inspects `tmp/sprint-plan-*/<ID>-proposed.md` before sending `{"approved":true}`; and receives `{"type":"result","status":"published","plan":"..."}` (exit `0`).
2. **Decline or disconnect**: `{"approved":false}` emits `status: "declined"` (exit `2`); `EOF` or invalid `stdin` exits `1`. Both preserve the candidate on disk and leave the destination untouched for a fresh restart.
3. **Offline verification**: Integration tests exercise the real `Store` turn pipeline and JSONL protocol against `fake-app-server` without live credentials.

## Architecture and Placement

- **Library (`agent_harness::workflow`)**: Export a sprint-agnostic `#[cfg(unix)]` module in [crates/agent-harness/src/lib.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/lib.rs) with `Scope`, `Route`, `exchange`, and `ask_all`. `Scope` holds the target workdir, `session::Store`, `debug` flag, and ordered `serde_json::Value` bindings. `Scope::child` inherits parent bindings while keeping child `set` writes local, rendering visible inputs deterministically before the prompt. `run_prompt` and `run_structured<T: JsonSchema + DeserializeOwned>` derive schemas via `schemars`, validate with `OutputSchema` ([crates/agent-harness/src/turn.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/turn.rs)), run a fresh `MODE_PLAN` turn via `Store::start` and `OpenSession::run_turn_with_schema` ([crates/agent-harness/src/session.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/session.rs)), and call `Store::close` to release native threads.
- **Planner placement**: Put reusable types (`Review`, `Interview`, `Sprint`), prompts (`CRITIQUE`, `INTERVIEW`, `MERGE`), scoped-thread `parallel`, Markdown rendering, candidate staging, and publication in [crates/agent-cli/src/lib.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/lib.rs) and [crates/agent-cli/src/sprint_plan.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/sprint_plan.rs), run via [crates/agent-cli/examples/sprint_plan.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/examples/sprint_plan.rs) (adapted from [ephemeral/sprint-planner-proposal/sprint_plan.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/ephemeral/sprint-planner-proposal/sprint_plan.rs)). Because [crates/agent-cli/src/main.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/main.rs) and [crates/agent-cli/src/worker.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/worker.rs) re-exec `_turn` and drain `stdin` for cancellation, an example binary preserves pflag behavior now while letting a future `agent sprint-plan` subcommand call `sprint_plan::run` before `worker::foreground`.
- **Saved-draft seam**: Pass saved Markdown drafts as `BTreeMap<String, String>` (compatible with future typed `Draft` values in `Scope::set`), deferring live drafting, research, chapters, and ledgers.

## Phased Files and Tasks

1. **Phase 1 — Dependencies and fixtures** ([Cargo.toml](file:///Users/tyler/.codex/worktrees/0864/agent-harness/Cargo.toml), [crates/agent-harness/Cargo.toml](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/Cargo.toml), [crates/agent-cli/Cargo.toml](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/Cargo.toml), [crates/agent-cli/tests/fixtures/sprint-0010/](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/tests/fixtures/sprint-0010/)):
   - Add `schemars` (and `anyhow` in `agent-cli`) to workspace dependencies.
   - Materialize Sprint 0010's intent and saved Markdown drafts from `c9143c0` (`docs/sprints/drafts`), withholding prior answers, critiques, merge notes, and the final Sprint 0010 plan.
2. **Phase 2 — `workflow` primitives** ([crates/agent-harness/src/workflow.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/workflow.rs), [crates/agent-harness/src/lib.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/lib.rs), [consumers/downstream/tests/public_api.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/consumers/downstream/tests/public_api.rs)):
   - Implement `Scope` (`new`, `set`, `child`, deterministic prompt formatting, `--debug` `stderr` tracing), `run_prompt`, and `run_structured`.
   - Implement stream-injectable and stdio `exchange` and `ask_all` with flushed JSONL lines, exact answer-key matching (empty strings valid), and `EOF` interruption.
3. **Phase 3 — Saved-draft workflow and publish** ([crates/agent-cli/src/lib.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/lib.rs), [crates/agent-cli/src/sprint_plan.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/sprint_plan.rs), [crates/agent-cli/examples/sprint_plan.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/examples/sprint_plan.rs)):
   - Resolve distinct plan-mode routes (`df-sprint-plan/*` roles or provider defaults, optional `--gemini`) and run parallel `"ok"` preflight.
   - Bind intent as `"brief"` on root `Scope`; run parallel `critique_peers` in child scopes binding only `drafts.except(critic.id())` and enforce `require_one_per`; bind drafts and critiques on root; run `INTERVIEW` (`0..=4` questions), `ask_caller`, and `MERGE`.
   - Render one canonical Markdown plan, stage `tmp/sprint-plan-*/<ID>-proposed.md`, gate on boolean `Approval`, and publish atomically without clobbering (`hard_link` + `remove_file` or `create_new` fallback, syncing parent directory per [crates/agent-harness/src/durable.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/durable.rs)).
4. **Phase 4 — Verification** ([crates/agent-cli/tests/sprint_plan_fixtures.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/tests/sprint_plan_fixtures.rs)):
   - Assert critic peer isolation in `runs/*/run.json`, interview-driven task/acceptance mutations, and approve/decline/`EOF`/collision exit codes (`0`/`2`/`1`) via `fake-app-server`.
   - Run one live agent-driven Sprint 0010 replay answering the local-review and live-search route-count question, inspecting the candidate before approval, and recording live evidence separately from fixture checks.

## Definition of Done

- Captured `run.json` prompts confirm each critic sees only the inherited brief and peer drafts—never its own draft or withheld Sprint 0010 artifacts.
- Offline tests prove an interview answer alters rendered tasks and acceptance criteria, decline (`exit 2`) and `EOF` (`exit 1`) leave the candidate unpublished, and approval (`exit 0`) publishes exact candidate bytes without overwriting existing files.
- One live calling-agent replay resolves Sprint 0010's local-review/live-search route-count question, inspects the candidate on disk prior to `{"approved":true}`, and publishes one sprint document.
- `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`, and `cargo test --workspace --locked` pass.

## Risks, Dependencies, and Open Decisions

- **Dependencies**: Materialized Sprint 0010 files from `c9143c0`; `schemars` in `Cargo.lock`; authenticated CLIs for live verification only.
- **Risks**:
  - *Strict provider schemas*: Codex requires `additionalProperties: false` and all fields `required`; enforce `#[serde(deny_unknown_fields)]`, avoid optional fields, and test derived schemas against native validators.
  - *Workdir leakage*: Keep withheld Sprint 0010 answers/final plan outside the `--project` tree readable by plan-mode tools.
  - *Silent overwrite*: Avoid bare `fs::rename`, which clobbers existing POSIX targets.
- **Decisions for interview**:
  1. *Entrypoint*: Keep Sprint 0011 in `--example sprint_plan` over `agent_cli::sprint_plan` (default), or wire `agent sprint-plan` subcommand bypass in `main.rs` now?
  2. *Critic lanes*: Infer active lanes from saved draft files, or require `--gemini` to include the third critic and draft?
  3. *Live gate*: Require two live routes (`Claude` + `Codex`) or three (`--gemini` via `agy`) for Sprint 0011 sign-off?
