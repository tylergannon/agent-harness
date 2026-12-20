# Sprint 0020 — Durable CLI Sessions (Headless Zig Harness, Chapter 0002)

## Overview

Add a lean, durable session store to the Zig CLI so that Codex exec and Claude Code turns survive process exit, are addressable by a harness-owned session ID, and never silently replay uncertain work. The library (`root.zig`, providers, `process.zig`) stays store-independent; the store is a CLI-side layer using typed `Codec(T)`, `std.Io` `File.tryLock`, and `Dir.createFileAtomic`. Target: idiomatic Zig 0.17.1 on Linux, matching useful Go behavior.

## Use Cases

1. **Start**: `agent --model <alias> --access read-only "prompt"` creates a session, prints its ID, records the run.
2. **Resume by session ID** from any directory; saved workspace, selection, and native binding apply. Explicit `--access full` upgrades access.
3. **Reject conflicts**: a different `-C`, provider, or model on resume fails before spawn.
4. **Reject competing owner**: a second process on a locked session fails immediately.
5. **Independent progress**: two sessions run concurrently without interference.
6. **Interrupt after effect**: a killed run leaves the pending run marked uncertain; next resume refuses automatic replay.
7. **Inspect**: print session and run records without touching the provider.
8. **Close**: settles the session (Codex archive); repeat close is an idempotent success.

## Architecture

**State root** (precedence): `--state-dir` > `AGENT_STATE_DIR` > `~/.agent`. Created `0700`, files `0600`.

```
<root>/sessions/<session-id>/
  lock              # stable owner lock, never replaced
  session.json      # atomic checkpoint
  runs/<run-id>.json
```

**Identity**: session ID and run ID are distinct harness UUIDs; the native provider ID is a field, never the key.

**Session record**: schema version, provider, model alias and resolved model (may be unset), effort, canonical workspace (realpath), access, native binding, state (`open`/`closed`), pending run ID, Codex cumulative usage baseline.

**Run record**: prompt, access used, status (`pending`/`succeeded`/`failed`/`uncertain`), progress (event count, last event kind), output, usage, failure.

**Ordering invariants**:
1. Acquire `tryLock` on `lock` (stable file; checkpoints are atomic replacements beside it).
2. Write the run as `pending` and set `pending_run` *before* spawn.
3. On `session_bound`, checkpoint the native ID *before* forwarding further events.
4. Settle the run record (output, usage, status) *before* clearing `pending_run`.
5. On load, an existing `pending_run` with no live owner means uncertain: mark it, refuse the new prompt.

**Boundary**: the store wraps the caller's event sink. Borrowed inline event slices are consumed or copied inside the callback; nothing borrowed is retained.

## Implementation Plan

### Phase 1 — Store core
- `zig/src/store.zig`: root resolution, ID generation, record types via `Codec(T)`, `open`/`create`/`load`/`checkpoint`, lock acquisition, version check with a clear incompatibility error.
- `zig/src/session.zig`: state transitions (`beginRun`, `bind`, `progress`, `settle`, `markUncertain`, `close`) as pure functions over records, plus thin I/O.
- Run `just zig-watch` throughout.

### Phase 2 — CLI integration
- `zig/src/main.zig`:
  - Add `--state-dir`, `--session <id>`, `--inspect`; route `--close` through the store.
  - New session: resolve config defaults and alias once, canonicalize `-C`, persist selection.
  - Resume: load the saved selection; config reload must not change it. Explicit flags that match are accepted; mismatched provider, model, or workspace are rejected. Access changes only when explicitly given, and the change is recorded per run.
  - `workspace` access remains Codex-only, validated before any state write.
  - Wrap the sink for bind and progress checkpoints; throttle progress writes (lifecycle events, not every delta).
  - Print the session ID on stderr and in `--events` JSONL.
- Keep native-UUID `--resume` and Claude `--fork` as stateless pass-through.

### Phase 3 — Uncertainty, close, inspect
- Interrupt path: sink error or signal leaves the run `pending`; the next owner converts it to `uncertain`. Remote cancellation cannot be proven, so no automatic replay.
- Resolution: an explicit new prompt with `--acknowledge-uncertain` (or equivalent) starts a fresh run; the old run stays recorded as uncertain.
- Close: Codex archives the native thread, Claude marks state only. Closed sessions reject prompts; repeat close exits 0.
- Codex usage: persist the cumulative baseline; emit a turn delta only when the baseline is valid.
- Inspect: read-only, takes no lock, tolerates a concurrent owner.

### Phase 4 — Docs and manual proof
- Update both READMEs: state layout, flags, access rules, uncertainty semantics, close.
- Run `just zig-check`.
- Execute the manual script on **both** routes with real models and tokens; record the transcript.

## Files Summary

| File | Change |
|---|---|
| `zig/src/store.zig` | New: root, IDs, lock, atomic checkpoint, codecs |
| `zig/src/session.zig` | New: records and transitions |
| `zig/src/main.zig` | Flags, resume/conflict logic, sink wrapper, inspect, close |
| `zig/src/root.zig` | Export only if needed; no store dependency |
| `codex.zig`, `claude.zig`, `process.zig` | Unchanged unless a defect is found |
| Both READMEs | Session documentation |

## Definition of Done

- `just zig-check` passes.
- Manual demonstration completed per route (Codex, Claude):
  1. Read-only, alias-selected assignment creates a session.
  2. Change directory and config defaults; resume by ID with explicit write access.
  3. Model recalls prior context **and** the requested file exists on disk.
  4. Conflicting workspace/provider/model is rejected; a competing owner is rejected.
  5. Two sessions progress independently.
  6. Interrupt after a visible effect; resume rejects replay.
  7. Inspect shows binding, runs, usage, failure.
  8. Close, then close again, both succeed.
- Library compiles and works without the store.
- Both READMEs updated. No automated proof added.

## Risks & Mitigations

| Risk | Mitigation |
|---|---|
| Crash between spawn and bind leaves no native ID | Pending run is written first; resume reports uncertain with an unbound session |
| Lock lost through atomic rename | Lock a separate stable file, never the checkpoint |
| Config drift changes a resumed session | Selection frozen at creation; reload affects new sessions only |
| Borrowed event slices outlive the callback | Copy inside the sink wrapper only |
| Checkpoint I/O slows streaming | Checkpoint on bind, lifecycle events, and settlement only |
| Grandchild processes survive a kill | Documented as uncertain; never auto-replayed |
| Zig 0.17.1 `std.Io` API differences | Verify `tryLock`/`createFileAtomic` signatures against the installed std early in Phase 1 |

## Dependencies

- Zig 0.17.1, Linux, `just` (`zig-watch`, `zig-check`).
- Authenticated Codex and Claude Code CLIs with real token budget.
- Existing `Codec(T)`, `AgentHarness`, and `session_bound` event behavior.

## Open Questions

1. Access downgrade on resume: allow freely, or require the same explicitness as an upgrade? (Proposed: any explicit change is allowed and recorded.)
2. Is an explicit `--model` matching the saved alias but resolving differently after a config change a conflict? (Proposed: compare the resolved model; reject.)
3. Exact flag name and shape for acknowledging uncertain work.
4. Should Claude close do anything natively, or state only?
5. Should stateless `--resume <native-uuid>` adopt into a store session, or stay pass-through? (Proposed: pass-through this sprint.)
6. Retention: is pruning of closed sessions out of scope? (Proposed: yes.)
7. Is prompt and output storage in plaintext under `0600` acceptable?
