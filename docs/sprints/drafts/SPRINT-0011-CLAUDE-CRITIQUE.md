Source inspection is done; here is the critique of both drafts.

# Sprint 0011 · Peer critique of the CODEX and GEMINI drafts

## Pyramid index

- **L0** — Both drafts fit the saved-draft prototype. Merge Codex's proof discipline with Gemini's concrete turn path, after fixing Gemini's crate placement and one leakage gap that both share.
- **L1** — Codex is under-specified on schemas and offline execution. Gemini assumes a library target that does not exist and carries live-drafting leftovers.
- **L2** — Per-author findings, shared gaps, and the two decisions that are worth the stakeholder's time.

## CODEX draft

**Keep**

- **Placement:** `crates/agent-harness/examples/sprint_plan/` with a thin `main.rs` builds today. It can use `fake-app-server`, already a dev-dependency of `agent-harness`, and needs no crate restructuring.
- **Destination:** a caller-supplied destination avoids `next_sprint_id` and the ledger code in the proposal's `publish`.
- **Critic checks:** binding critic identity before launch and verifying one review per expected peer matches the proposal's `require_one_per`.
- **Proof:** the definition of done separates fixture checks from live proof. Its caveat that a valid schema can still hold a vague synthesis is the right reason for caller inspection.
- **Candidate path:** "a unique path on the destination filesystem" is the correct constraint for a no-overwrite link or rename.

**Fix**

- **Schema source is missing.** "Typed structured turns" never says where schemas come from. `schemars` is not in the workspace; only `jsonschema` is. The plan must add it or hand-write three schemas.
- **Offline tests have no stated route.** Approval EOF, decline, collision and changed-candidate checks need the binary to run without live models. Name the `fake-app-server` route through `Store::with_app_server`, as `consumers/downstream/tests/app_server.rs` does.
- **Critic prompt check is too weak.** Inspecting "each rendered critic prompt" tests the formatter only. `RunRecord.prompt` (`session.rs:183`) records what was actually submitted, so assert on `runs/*/run.json`.
- **Clean workdir conflicts with critique quality.** The Sprint 0010 drafts cite repository code, and critics in an empty directory cannot check those claims. State this trade explicitly.
- **Protocol placement is unspecified.** The draft does not say where the JSONL `exchange` and `ask_all` helpers live or where the fixtures go.
- **Approval EOF is not an open decision.** The intent and the proposal's exit-code comment already settle it: exit 1, candidate retained.

**Machinery**

- The byte-equality check before publish is cheap and backs the claim that the reviewed file is what gets published. Keep it, with no locking or watching beyond that.

## GEMINI draft

**Keep**

- **Turn path:** `Store::start`, `MODE_PLAN`, `OpenSession::run_turn_with_schema` and `Store::close` all exist as named. `#[cfg(unix)]` is right because `session` is gated the same way (`lib.rs:36`).
- **Entry point reasoning:** `main.rs:62` dispatches `_turn` and `worker.rs:86` drains stdin, so staying out of `main.rs` is well-grounded.
- **Publication:** `hard_link` plus `remove_file` is a concrete no-clobber publish. The warning about bare `fs::rename` is correct.
- **Offline path:** `fake-app-server` integration and `run.json` isolation assertions are the strongest deterministic checks in either draft.
- **Schema risk:** the strict-schema concern (`additionalProperties: false`, all fields required) is real for derived schemas.

**Fix**

- **`crates/agent-cli/src/lib.rs` does not exist.** `agent-cli` is bin-only (`[[bin]] name = "agent"`; sources are `flags`, `goflags`, `main`, `worker`). An example cannot import from a bin crate, so this placement adds an unbudgeted lib/bin split. Use Codex's placement, or budget the split as its own task.
- **`durable.rs` is not reusable from the CLI.** `mod durable` is private and `sync_dir` is `pub(crate)`, so `agent-cli` cannot call it. Publish from inside the harness or copy the few lines.
- **`anyhow` is already present.** It is a unix dependency of `agent-harness`; only `schemars` is new.
- **The offline answer test proves less than claimed.** With a fake, the "answer-changed" tasks come from the scripted reply. That shows the answer reaches the merge prompt and the renderer, and nothing about synthesis. The real evidence is the live run, and the definition of done should say so.
- **The fixture location defeats its own leakage rule.** Fixtures under `crates/agent-cli/tests/fixtures/sprint-0010/` sit inside any `--project` that points at this repository, so a critic can read its own draft with plan-mode tools.
- **The candidate path is under-constrained.** `tmp/` is not gitignored, and nothing guarantees `tmp/sprint-plan-*` shares a filesystem with the destination, which `hard_link` requires.
- **Verification is back-loaded.** Every test lands in Phase 4. Put the Scope and JSONL tests in Phase 2.
- **Links are not portable.** The absolute `file:///Users/...` links must become repo-relative.

**Machinery to drop**

- **Parallel `"ok"` preflight:** with saved drafts the first step is already the parallel critique, which fails just as fast.
- **`--gemini` flag:** the lanes are simply the saved draft files.
- **`run_prompt`:** it has no caller once preflight is gone.
- **Library `Route` type:** `selection::Selection` already fills that role.

## Gaps in both drafts

- **Store root location.** Neither draft says where the session store lives. Each `run.json` holds a full prompt, so critic B's record contains critic A's draft. If the store root is readable from the turn workdir, prompt isolation is defeated; put it outside.
- **Phase order.** Neither sequences an offline end-to-end run before the live run. Suggested order:
  1. Fixtures and schemas.
  2. Scope and JSONL helpers, with unit tests.
  3. Full workflow against the fake route.
  4. One live replay.
- **Lane-to-route mapping.** The saved authors are CLAUDE, CODEX and GEMINI, but the intent says planning assignments set no model requirement. Neither draft says whether two lanes may share one route.
- **Schema pinning.** I did not check how the Claude and agy transports enforce schemas, so a test that pins each schema and a live structured turn per route are both needed.

## Stakeholder decisions

1. **Live gate.** Should sign-off need two live routes or three, and may lanes share a route? Both drafts raise this, and it mirrors the Sprint 0010 replay question.
2. **Critic workdir.** Should critics run in the real project, which gives a prompt-scope guarantee only, or in a scratch directory, which isolates the filesystem but prevents checking drafts against code? I recommend a scratch project for the replay and a documented prompt-scope guarantee for the product.

The rest need no stakeholder input:

- Approval EOF is already settled.
- Lanes come from the draft files.
- The entry point stays an example.
- `schemars` versus hand-written schemas is the implementer's call; I recommend `schemars` with pinned-schema tests.
