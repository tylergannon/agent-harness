# Sprint 0021 · Claude review of the Codex draft

**Verdict:** the architecture is sound, but the draft specifies the contract before gathering evidence, and its definition of done cannot prove "full upstream fidelity".

## Strongest ideas
- The delta / snapshot / final distinction tells clients whether to append or replace.
- Capturing frames verbatim before decoding keeps every decoder bug recoverable.
- The accounting rules are right: never sum `modelUsage` with the aggregate, never infer prices, and mark usage unknown when counters regress or the baseline is missing.
- The ownership contract is explicit: borrowed slices in callbacks, an owned result, and `deinit` leaving run files intact.

## Actionable gaps
- **No upstream inventory.** Add a Phase 0 that pins the Go and Rust versions and builds a matrix mapping every native frame, item type and field to an event or a documented omission.
- **Ordering.** Capture is wired in Phase 5, but real traces should drive the Phase 1 contract. Move capture first and replace synthetic-only traces with redacted live fixtures.
- **Claude keying is unverified.** Check whether completed assistant frames share block indexes with streamed ones, and whether repeated message IDs repeat usage. Name the source frames for retries and permission denials.
- **Codex limits are unstated.** List what exec never exposes, such as text deltas and USD, so "where exposed" is testable. Keep the raw cumulative usage alongside the derived run usage.
- **Open questions are blockers.** The public field allowlist and the baseline location (probably the prior run's retained files) must be decided before Phase 1. Also define "private": the draft gives library callers full native items while calling frames private.
- **Failure paths are missing.** Cover malformed or truncated lines, a child that exits mid-block, never-resolved tool calls, callback errors, oversized frames, and child stderr interleaving with public JSONL.
- **Scope.** Five phases across two decoders is heavy for one sprint. Stage Claude, then Codex, then accounting, each with its own exit gate.

## Definition of done
Add checkable invariants:
- Concatenated deltas equal the final snapshot.
- Every tool call ends resolved or explicitly pending.
- Every captured frame is either decoded or counted as unknown.
- Disagreements between `modelUsage` and the aggregate are surfaced, not repaired.
- Resume totals reconcile exactly.
- The stderr schema is versioned.
- The child's argv and process behaviour are unchanged.

The manual runs need pass/fail criteria.
