# Sprint 0011 peer critique · Claude and Codex drafts

Both drafts target the agreed Sprint 0010 saved-draft replay over real `MODE_PLAN` turns, batched JSONL interviews, fresh editor synthesis, and approval-gated single-file publication. Combining Claude’s consumer-crate boundary and test harness with Codex’s leaner turn sequence and byte-verified publication yields the smallest sound plan.

## Critique of Claude draft (Claude Fable 5.2)

**Keep**
- **Public-API consumer crate:** Packaging `consumers/sprint-planner` (`lib` plus binary) like [consumers/downstream/Cargo.toml](file:///Users/tyler/.codex/worktrees/0864/agent-harness/consumers/downstream/Cargo.toml) proves `agent_harness::workflow` over the public API, runs under workspace tests, and exposes `plan(args, io)` for future `agent-cli` integration without disturbing its Go-compatible flag parser ([main.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/main.rs#L90-L104)) or `_turn` relay ([worker.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-cli/src/worker.rs#L35-L78)).
- **Schema spike, generic I/O, session close, and contrastive proof:** Spiking `schemars` against provider validators in Phase 1, parameterizing `exchange`/`ask_all` over `BufRead`/`Write`, calling `Store::close` ([session.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/session.rs#L844-L920)) after each turn, reusing the scripted Codex fixture ([sessions.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/consumers/downstream/tests/sessions.rs#L43-L53)), and running two live replays with opposite answers to prove steering.

**Material issues**
- **Cross-device publish and TOCTOU bug (Architecture):** Staging candidates under repo `tmp/sprint-plan-*/` and publishing via `fs::hard_link(candidate, destination)` fails with `EXDEV` whenever `--output` targets another mount (e.g., `/tmp` or `/var/folders`), and omits re-verifying candidate bytes against the offered buffer after waiting on stdin.
- **Unchecked self-draft reads in `project workdir` (Architecture/Proof):** Committing `fixtures/sprint-0010/drafts/<lane>.md` inside the repo while running `mode = "plan"` turns in `project workdir` leaves all drafts readable via plan-mode tools (`Read,Glob,Grep` in [claude/mod.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/claude/mod.rs#L254-L256); `read_file(*)` in [agy/mod.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/agy/mod.rs#L238-L242)). Omit fixture paths from prompts and audit `events.jsonl` ([session.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/session.rs#L1443-L1456)) during live proof to confirm no critic read `fixtures/` or `ephemeral/`.
- **Error types, `#[cfg(unix)]`, and repo gates (Feasibility/Phasing):** `anyhow` is not in `[workspace.dependencies]` ([Cargo.toml](file:///Users/tyler/.codex/worktrees/0864/agent-harness/Cargo.toml#L18-L33))—only unix-internal ([crates/agent-harness/Cargo.toml](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/Cargo.toml#L20-L28))—and `agent-harness` exports typed errors, not `anyhow::Error`. `Scope`, `exchange`, and `ask_all` are cross-platform; only `Store`-backed runners need `#[cfg(unix)]`. Every nested response struct also needs `#[serde(deny_unknown_fields)]` so `schemars` emits `additionalProperties: false` for Codex `--output-schema`. DoD omits `--locked` tests, `rustfmt`, and Linux cross-target Clippy ([SPRINT-0009.md](file:///Users/tyler/.codex/worktrees/0864/agent-harness/docs/sprints/SPRINT-0009.md#L17-L42)), and Phase 5 writes live notes under `docs/sprints/` instead of `ephemeral/`. (Concurrent `Store::start` is already safe via random `session_` IDs and per-session `owner.lock` in [session.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/session.rs#L520-L560).)

**Unnecessary machinery**
- **Live LLM `preflight` turns:** `"Reply with exactly ok."` turns waste cold-start processes and billing right before `critique_peers` hits the same routes; `fresh_selection` ([lib.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/lib.rs#L87-L96)) already runs `check_native()`.
- **Heading checks on saved drafts:** Requiring fixed task/acceptance headings risks rejecting historical Sprint 0010 Markdown drafts using titles like `## Implementation` ([SPRINT-0009.md](file:///Users/tyler/.codex/worktrees/0864/agent-harness/docs/sprints/SPRINT-0009.md#L11)).

## Critique of Codex draft (Codex Astra 6.2)

**Keep**
- **Minimal turn graph:** Seeding root `Scope` directly from saved intent skips `ORIENT`, `Brief`, and LLM preflight turns, running only peer critiques, `INTERVIEW`, and `MERGE`.
- **Safe publication contract:** Staging candidates on the destination filesystem and verifying byte equality against offered bytes before atomic no-overwrite publication prevents `EXDEV` and TOCTOU mutation.
- **Attributed merge notes:** Tracing synthesis choices to `(reviewer, target, stakeholder answer)` makes critique and interview uptake auditable.

**Material issues**
- **`examples/` placement blocks reuse (Architecture):** Putting modules under `crates/agent-harness/examples/sprint_plan/` leaves no library target for `agent-cli` to import later, complicates integration tests, attaches command dependencies to `agent-harness`, and skips the intent’s placement evaluation.
- **Incomplete `workflow` spec, missing schema spike, and unclosed sessions (Phasing/Feasibility):** Step 2 exports `workflow::Scope` without placing `run_prompt`, `run_structured`, `exchange`, `ask_all`, or `--debug` tracing ([README.md](file:///Users/tyler/.codex/worktrees/0864/agent-harness/ephemeral/sprint-planner-proposal/README.md#L39-L42)), omits an early `schemars` provider spike, omits `Store::close` archival cleanup, and names no fake-provider fixture for hermetic turn tests.
- **Non-counterfactual live proof (Proof):** One live run cannot prove answer steering if a saved draft already matched the chosen route count, and never exercises live `{"approved":false}` decline.

**Unnecessary machinery**
- **“Clean turn workdir”:** An empty workdir does not sandbox reads (`sandbox.enabled: false` in [claude/mod.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/claude/mod.rs#L255); `allowNonWorkspaceAccess: true` in [agy/mod.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/agy/mod.rs#L233); `--sandbox read-only` in [codex_exec.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/codex_exec.rs#L168)), yet breaks `PLAN_PREFIX` ([session.rs](file:///Users/tyler/.codex/worktrees/0864/agent-harness/crates/agent-harness/src/session.rs#L53)) inspection of `crates/agent-harness/`. Withheld Sprint 0010 outputs are already absent from this worktree.

## Converged plan shape and stakeholder decisions

1. **Library + spike:** Spike recursive strict `schemars` types across configured providers; implement typed-error `agent_harness::workflow` (`Scope`, `exchange`, `ask_all` cross-platform; `#[cfg(unix)]` `run_prompt`/`run_structured` closing sessions on exit; `--debug` stderr trace).
2. **Fixtures:** Materialize Sprint 0010 intent, drafts, and provenance from `c9143c0` with a test forbidding withheld critique/answer/plan filenames.
3. **Command crate:** Build `consumers/sprint-planner` (`lib` + bin) using `fresh_selection`, `--state-dir` isolation, peer-only `critique_peers`, `INTERVIEW`/`ask_all`, `MERGE`, and destination-filesystem byte-verified `hard_link` publish.
4. **Proof:** Pass `--locked` tests, `rustfmt`, workspace/Linux Clippy, scripted-provider tests, and two live runs with opposite route-count answers—declining one and approving the other to a scratch `--output`, auditing `events.jsonl` and recording live transcripts in `ephemeral/`.

Explicit `--output FILE` (no `next_sprint_id` or ledger writes) is already settled by the intent and reserved Sprint 0010. Genuine interview decisions:
1. **Command home:** Ship `consumers/sprint-planner` (`lib` + bin, recommended) now, or wire a hidden `agent sprint-plan` subcommand immediately?
2. **Live critic lanes and editor:** Must live proof run all three critic routes (`claude`, `codex`, `--gemini` via `agy`) to match every saved Sprint 0010 author, or are two critics over three saved drafts sufficient—and which route defaults as editor?
3. **Approval EOF:** Should stdin EOF at approval exit `1` as an interrupted exchange (retaining the candidate named in `approval`, recommended), or exit `2` with a `status: "declined"` record?
