# Sprint 0021: Full Upstream Event Fidelity and Accounting

## Overview
Clients currently get a reduced view of Claude Code (`-p --output-format stream-json`) and Codex (`exec --json`) runs. This sprint normalizes every upstream event into one public event model covering tools, nesting, deltas, steps, diagnostics, per-model tokens, and reported USD. It does not change process handling, steering, or providers. File names below are proposed, since this draft is written from the scenario alone.

## Use cases
- **Tool activity:** render a tool call with parsed input, live progress, and final outcome (success, error, denied).
- **Nested work:** attribute subagent activity to its parent tool call.
- **Incremental output:** stream text and reasoning deltas, then reconcile with the completed block.
- **Diagnostics:** explain stalls through retry and permission events.
- **Accounting:** bill or budget from per-model token breakdowns and upstream-reported cost.

## Architecture
- **Three layers:** private native frames (verbatim, retained) → per-route normalizer → public `Event` union.
- **Sinks:**
  - stderr emits one public JSONL event per line.
  - stdout carries the final answer only.
  - Library callbacks receive borrowed events, valid only for the duration of the call.
  - `RunResult` owns copies of the final answer, usage, and outcome.
- **Event kinds:** `step_start/end`, `text_delta`, `reasoning_delta`, `block_complete`, `tool_start`, `tool_progress`, `tool_end`, `retry`, `permission`, `usage`, `result`, `unknown`.
- **Common fields:** every event carries `seq`, `route`, `parent_id`, and a native frame reference.
- **Claude:**
  - Deduplicate streamed and completed blocks by message id plus block index; completed content is authoritative.
  - Keep a pending-tool map keyed by `tool_use_id` so delayed results match their call.
  - Map `parent_tool_use_id` to `parent_id`.
  - Accounting comes from the final `result` only: `modelUsage` for per-model rows, aggregate `usage` and `total_cost_usd` for totals. Per-message usage is never summed.
- **Codex:**
  - Forward `item.started/updated/completed` with the full native item embedded.
  - Turns are the step boundaries.
  - On resume, usage is cumulative, so the run delta is the cumulative figure minus the baseline stored in the retained run file. Both are exposed.
  - Cost is `null` when upstream reports none; it is never estimated.

## Phased implementation
1. **Model and accounting**
   - `src/events.zig`: public union and JSONL serializer.
   - `src/usage.zig`: per-model rows, aggregate, cost, cumulative and delta.
2. **Claude normalizer**
   - `src/claude/frames.zig`: tolerant native parsing.
   - `src/claude/normalize.zig`: dedup, pending tools, nesting, retry and permission mapping.
3. **Codex normalizer**
   - `src/codex/frames.zig`: tolerant native parsing.
   - `src/codex/normalize.zig`: item lifecycle, turn steps, resume baseline.
4. **Sinks and retention**
   - `src/sink.zig`: stderr JSONL, callback dispatch, owned result assembly.
   - `src/runfiles.zig`: native frames, public events, usage baseline.
   - `src/lib.zig`, `src/main.zig`: wiring only.
5. **Fixtures and proof**
   - `test/fixtures/{claude,codex}/*.jsonl`: captured transcripts.
   - `test/normalize_test.zig`: golden-file tests.

## Files summary
| Area | Files |
|---|---|
| Public model | `events.zig`, `usage.zig` |
| Claude | `claude/frames.zig`, `claude/normalize.zig` |
| Codex | `codex/frames.zig`, `codex/normalize.zig` |
| Output | `sink.zig`, `runfiles.zig`, `lib.zig`, `main.zig` |
| Tests | `test/fixtures/**`, `test/normalize_test.zig` |

## Definition of done
- `zig build test` passes on Zig 0.17.1 with golden fixtures for both routes.
- Unknown native frames surface as `unknown` events and are never dropped or fatal.
- stdout contains only the answer, and every stderr line parses as JSON.
- **Manual live proof on the Claude route:** one run with a subagent, a delayed tool result, and a permission denial shows nested events, no duplicated text, and per-model totals matching the native `result` frame.
- **Manual live proof on the Codex route:** one fresh run plus one resume shows full items, turn boundaries, and a delta equal to cumulative minus baseline.
- Retained run files for both proofs replay to identical public events.

## Risks and mitigations
- **Upstream schema drift:** parse tolerantly, pass unknown frames through, and pin CLI versions in the fixtures.
- **Double counting:** use a single accounting source per route and assert it in tests.
- **Borrowed-memory misuse:** document the lifetime, use a per-event arena, and keep owned copies only in `RunResult`.
- **Tool results that never arrive:** close pending tools as `outcome=unknown` at run end.
- **Large tool inputs or outputs:** stream to run files and add a size-cap flag for stderr.

## Dependencies
- Installed and authenticated Claude Code and Codex CLIs for the live proof.
- Partial-message streaming enabled on the Claude invocation.
- The existing process runner and run-file layout, unchanged.
- The upstream Go and Rust event definitions as the fidelity reference.

## Open questions
1. Should the public events embed the full native payload or only reference the retained frame?
2. Is breaking the current stderr schema acceptable, or does it need a version field and a compatibility flag?
3. Should Codex cost stay `null`, or is a clearly labeled client-side estimate wanted later?
4. Should reasoning deltas be on by default or opt-in?
5. When Claude's `modelUsage` and aggregate usage disagree, should we report both as they are or flag the mismatch?
