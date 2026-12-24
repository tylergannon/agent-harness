# Sprint 0020 — Cross-critique

## Strongest ideas

The plan establishes a sound CLI boundary. Keeping persistence outside `AgentHarness` preserves the library’s ownership model and avoids coupling providers to storage. Separate session, run and native identities, a stable owner lock, atomic checkpoints and synchronous handling of borrowed events are appropriate choices for Zig 0.17.1.

Checkpointing native binding before observation and settling runs before clearing pending work are especially strong decisions. The manual demonstration also targets meaningful behavior across both transports.

## Architectural issues

**Recovery needs a precise state machine.** The proposed load rule incorrectly classifies every abandoned pending reference as uncertain. A crash after writing a successful run but before clearing `pending_run` leaves durable evidence of completion. Under the owner lock, reconcile terminal runs by completing the session checkpoint. Mark genuinely unresolved runs uncertain. Define handling for orphaned run files, missing records and incompatible versions. Atomic replacement of individual files does not make the two-record transition atomic.

**Uncertainty needs stronger boundaries.** A sink failure, idle timeout or interrupted child can leave remote effects outstanding. Distinguish confirmed failures from unknown outcomes. Define whether acknowledgement permits continuation without a native binding and how subsequent ownership interacts with potentially surviving work. Never silently create a replacement conversation. Consider deferring acknowledgement entirely if inspection and refusal satisfy the chapter.

**Close is another uncertain operation.** Codex archive may succeed before the local closed checkpoint lands. Specify recovery for interrupted archive, failed archive, unbound sessions and sessions with unresolved work. Keep Claude close explicitly local. Preserve existing native close behavior and define incompatible flag combinations.

**Freeze selection precisely.** Resolve alias drift, explicit effort conflicts and unset provider-selected models. An unset model cannot guarantee identical future provider behavior. Specify whether explicit access changes persist as session defaults or apply only to that run. Prefer run-scoped elevation to avoid accidentally retaining full access.

**Usage requires recovery rules.** Persist enough information to reconcile Codex baselines after interrupted settlement. Invalidate unreliable baselines after uncertain work and retain cumulative counters without inventing turn deltas. Preserve Claude’s supplied turn counters directly.

## Phasing and feasibility

Move recovery, settlement and close invariants into Phase 1 before integrating CLI commands. Verify the installed Zig APIs early and define checkpoint durability expectations. Integrate one complete transport path, then exercise the second against the same store contract. Update both READMEs alongside implementation. Keep `just zig-watch` running during Zig edits and finish with `just zig-check`.

## Definition of done

Retain the full real-token demonstration on both routes. Strengthen the evidence with distinct session and run IDs, unchanged native binding, canonical workspace, effective access, persisted progress and accurate usage. Verify that rejected operations spawn no provider and that interrupted work produces no duplicate effect. Demonstrate clean repeated close separately from uncertain-session handling. Record redacted commands and observations, including actual file contents and recalled context. Keep automated proof outside scope.
