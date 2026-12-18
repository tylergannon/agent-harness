# First Significant Workflow Slice: Offline Rehearsal of a Compiled Sprint-Planning Peer-Review Workflow in Pure Zig

Status: **proposed** · Target compiler: [Zig 0.17.1](../.zigversion) · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md) and [workflow-and-rex.md](workflow-and-rex.md)

---

## 1. Goal

A workflow author can compile and run a real multi-agent peer-review and synthesis workflow in pure Zig completely offline, inspect the exact prompts delivered to every participant, obtain locally validated reviews and a synthesized recommendation, and prove failure, uncertainty and cancellation behavior without contacting a live provider.

The exact same compiled ordinary-Zig workflow function must remain usable with a future native live driver without rewriting its control flow, prompt rendering or ownership semantics.

---

## 2. Context & Branch Dependencies

- **Starting point & branch independence:** This slice depends **only** on the named `codec` module (already exposed by `zig/build.zig` on current `dev` and on parallel branches) and **may start immediately from current `dev`**, without waiting for codec extraction or Sprint 0019 to merge. Live-driver integration follows once those branches land on `dev`.
- **Current PR #55 is documentation-only:** Implementation follows in a separate PR; this slice does not modify `zig/src/`, `crates/` or `docs/sprints/ledger.yaml` during planning.
- **Parallel codec extraction (`extract_json_codec`):** A separate parallel effort is extracting the landed Zig JSON codec (Sprints 0014–0018) into a standalone project-owned library. This slice imports the codec strictly as a named Zig module owned by `zig/build.zig` and does not modify codec internals or assume any in-tree codec directory layout.
- **Parallel Sprint 0019 foundation:** Parallel local branches (`dev` / `new_chapter_slice` at `8716173`, also present on `extract_json_codec` at `7bca177`) already implement Sprint 0019 (configuration, durable session store, Codex CLI start/`--resume`/close, inline `--output-schema`, single-process CLI and `fake-codex` fixture suite, marking `SPRINT-0019` done in their ledger), while `origin/dev` is at `2060476`. Building this offline workflow rehearsal slice avoids duplicating Sprint 0019 while proving the core workflow contracts immediately.
- **Sprint identifier assignment:** Assign the formal sprint ID and update [docs/sprints/ledger.yaml](../../docs/sprints/ledger.yaml) only after reconciling the parallel Sprint 0019 and codec-extraction branches onto `dev`.

---

## 3. In-Scope

- A compiled pure-Zig consumer example representing the peer-review and synthesis stage of sprint planning (taking a planning intent, two saved author drafts and an optional third draft).
- Ordinary Zig workflow control flow (no workflow DSL, AST scraper or custom linter).
- Named logical workflow roles independent of concrete providers, models and hosts.
- Scoped lexical context with predictable parent inheritance, child shadowing, duplicate-local rejection, sibling isolation and stable snapshots for concurrently executing children.
- Lazy scope-owned sessions with multi-turn reuse, subtree-only reachability, rejection of competing concurrent turns on the same session and automatic bounded cleanup on scope exit (even under cancellation).
- A compile-time duck-typed driver boundary (zero runtime vtable framework) covering only the operations exercised by this workflow.
- Deterministic offline scripted execution with stable participant/turn identity and a cancellation hold gate, requiring zero live provider credentials or network access.
- Schema-free plain prose responses (bypassing JSON decoding and schema validation) and typed structured responses decoded and validated locally through the project-owned JSON codec's public contract.
- Workflow-owned bounded correction of completed invalid typed answers on a continuable session (never triggered by local codec resource errors).
- Parallel independent peer reviews with exhaustive collection and attribution of critic outcomes, blocking synthesis on any failed review, plus cancellation-safe worker joining and accepted-result preservation.
- Observable inspection of rendered prompts, validated responses, rejected raw outputs + diagnostics per failed attempt and final outcomes.
- Integration into `just zig-check` in both `Debug` and `ReleaseSafe` on Bob with zero allocator leaks.

---

## 4. Explicit Non-Goals

- Changes to the Zig JSON codec implementation or its extraction strategy.
- A second implementation of the core Codex CLI harness, configuration loader, durable session store or `agent` CLI (covered by parallel Sprint 0019).
- Live provider dispatch, network access, Rex distribution or remote command execution.
- Session fork, live steering or persistent run-directory recording not exercised by this example.
- The interactive interview, Markdown staging, human approval and exact file-publication stage of the full sprint planner (arrives when wiring the live planner).
- General-purpose local command execution (`cmd`/`check`), long-lived `Service` supervision, `PromiseLoop` wrappers or pluggable supervision frameworks.
- A second public concurrency abstraction, early-completion quorum cancellation or distributed scheduling.
- Automatic context spillover, attachment synchronization or content-addressed artifact storage.
- Tape replay (`.strict`, `.overlay_script`, `.branch_live`), generalized `ShapeGraph` projection, Mermaid/ASCII viewers or compiler-instrumentation coverage gates (`cov.zig`/sancov).
- A permanently frozen run-directory schema.
- Changes to Go or Rust.

---

## 5. Key Behavioral Contracts

1. **One workflow implementation:** Rehearsal executes the real compiled workflow decisions and prompt rendering; the scripted driver supplies outcomes only.
2. **Input isolation:** Each critic receives the intent and only the other authors' drafts. The editor receives all drafts and valid reviews. Sibling-local context never leaks between parallel critics, and concurrent children observe a stable snapshot of inherited parent context.
3. **Deterministic identity:** Scripted expectations match their intended participant and turn regardless of worker completion order. Missing, ambiguous and unused required expectations fail visibly with enough context to identify the offending participant or turn.
4. **Exhaustive review:** Every assigned peer is reviewed exactly once. Missing, duplicate or unexpected peer targets invalidate a review even when its JSON is structurally valid. Definite critic failures are collected and attributed by participant; any failed review prevents editor synthesis.
5. **Prose, typed correctness & rejection paths:** Plain prose turns pass through without JSON decoding, schema validation or corrective requests. Typed answers are accepted only after local codec validation and workflow-level coverage checks; successful raw provider bytes are discarded across results, events and inspection records. Rejected typed answers follow two distinct paths:
   - **Wire validation failure:** retains rejected raw bytes and actionable codec diagnostics for every failed attempt (including one followed by successful repair), and is eligible for bounded correction.
   - **Workflow coverage failure** (valid JSON with missing, duplicate or unexpected peers): retains the rejected evidence and a workflow-level explanation naming the missing/duplicate/unexpected peers, and fails the review **without** automatic correction.
6. **Outcome model, bounded recovery & honest uncertainty:** This slice uses the chapter/workflow six-state outcome model (`ok`, `invalid_output`, `provider_error`, `cancelled`, `timed_out`, `uncertain`) at its own driver boundary (independent of Sprint 0019's interim session outcome type, to be aligned when wiring the live driver). Only completed wire-validation failures on a continuable session are eligible for workflow-owned corrective follow-ups, up to an explicit bound, using the same logical session. Local codec resource errors never trigger corrective turns. Uncertain delivery never triggers automatic retry or dependent synthesis and remains distinct from definite failure.
7. **Ownership & cleanup visibility:** Accepted results remain independently usable after worker and scope cleanup; retained inspection evidence owns its bytes. Scope exit closes owned sessions cleanly (skipping native close for unused lazy sessions) and keeps cleanup errors visible without obscuring the primary workflow outcome.
8. **Structured cancellation:** Cancellation stops further dependent work, waits for every started local worker to finish cleanup before returning, releases late worker allocations and leaves no worker accessing released state.
9. **Offline & honest rehearsal boundary:** All shipped rehearsal scenarios run with zero credentials, provider CLIs, external services or network access. Documentation states plainly that the scripted driver intercepts driver-routed effects only and that the example keeps external side effects isolated during rehearsal.

---

## 6. Observable "Done When" Checks

| Scenario / Check | Required Observable Evidence |
| --- | --- |
| **Two-author happy path** | Both critics receive only the intent and the opposite author's draft; both valid reviews reach editor synthesis and produce a typed recommendation. |
| **Three-author happy path** | Every critic reviews both peers; permuting worker completion order does not alter assignments, prompt inputs or synthesis results. |
| **Plain prose turn** | Ordinary non-JSON prose survives a successful turn without JSON decoding, schema validation or corrective requests and is returned cleanly to workflow logic. |
| **Literal prompt inspection** | Recorded rendered prompts match the exact bytes delivered to each scripted participant; private and shadowed entries are absent where required. |
| **Context isolation** | Duplicate assignment in the same scope is rejected; child shadowing overrides parent keys cleanly; sibling-local values never leak across parallel branches. |
| **Multi-turn reuse & laziness** | A corrective follow-up reuses the original logical session; an unused lazy session handle triggers zero provider start/close calls; competing concurrent turns on the same session are rejected. |
| **Invalid then valid answer** | Attempt 1's rejected raw output and codec diagnostic remain inspectable after Attempt 2 succeeds; the accepted typed value is independently owned; no redundant raw provider bytes are retained for the accepted turn. |
| **Exhausted correction & resource errors** | Reaching the correction bound halts, attributes the failure and skips synthesis; a local codec resource error fails immediately without dispatching a corrective model turn. |
| **Incorrect review coverage** | Missing, duplicate or unexpected peer review targets fail the review even when the JSON matches the schema, retaining the rejected evidence plus a workflow-level explanation naming the peer discrepancy **without** triggering automatic correction. |
| **Multiple critic failures** | All definite critic failures are collected and reported by participant; the editor is never invoked. |
| **Uncertain delivery** | An uncertain critic outcome triggers neither retry nor synthesis, and the final report distinguishes uncertainty from definite failure. |
| **Cancellation with a held worker** | Cancelling while a worker is held open does not return until that worker finishes cleanup; already-accepted results survive cleanup and late worker allocations are freed cleanly. |
| **Unexpected scripted interaction** | Missing, ambiguous or unused required expectations fail visibly, identifying the participant and turn. |
| **Compiled consumer binary** | The standalone sprint-planning peer-review example builds and runs through the public workflow surface on both success and rejection scenarios. |
| **Qualification gate** | `just zig-check` exercises all new tests and the compiled example in both `Debug` and `ReleaseSafe` on Bob, all existing checks remain green, and allocator-backed runs report zero leaked bytes. |

---

## 7. Worked-Example Grounding

Per [Before each feature](../README.md#before-each-feature), this slice is grounded in the Mission Control token cache, pinned Zig `0.17.1` sources and the Rust product inventory:

- **Owned decoded storage:** Cached `json.zig` (`443bd1c303d75700f769084d82de42628db3b7eb`, `src/decode.zig:812–847`) demonstrates transferring decoded strings into independently owned storage before reusing input buffers. That ownership rule fits directly; our project-owned Zig JSON codec already supplies the decoding foundation.
- **Waiting for owned work:** Cached `child.zig` (`a5c17c4d9324c8795723ab9005fe49bff99780e4:19–36`) illustrates waiting for owned child work before cleanup, though its older threading API is not an implementation template for Zig `0.17.1`.
- **Zig `0.17.1` group lifetime & cancellation tests:** Pinned Zig `0.17.1` `std/Io.zig:1348–1429` documents group lifetime and cancellation boundaries and confirms group joins do not automatically aggregate application failures—reinforcing explicit critic-result collection in the workflow layer. `std/Io/RwLock.zig:300–320` models deterministic cancellation tests verifying restored state.
- **Product behavior reference:** [docs/rust-index/sources/planner.md](../../docs/rust-index/sources/planner.md) and [docs/rust-index/sources/workflow.md](../../docs/rust-index/sources/workflow.md) define the sprint-planning peer-review behavior and edge cases without dictating Zig internal types. No existing token-cache example covers the full proposed Zig workflow contract, so the remaining design follows the [three promises](../README.md#three-promises) directly.
