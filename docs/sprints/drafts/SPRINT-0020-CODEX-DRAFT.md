# Sprint 0020 — Durable CLI Sessions

## Overview

Chapter 0002 extends the headless Zig harness with durable CLI sessions for Codex exec and Claude Code. Preserve useful Go behavior through a small, idiomatic Zig 0.17.1 implementation on Linux.

A session survives process exit, configuration changes, and changes to the caller’s working directory. Each invocation records a distinct run. The CLI owns persistence and recovery while `AgentHarness` remains independent of storage.

The central guarantee is that an interrupted invocation leaves enough evidence to inspect its work without automatically repeating it.

## Use Cases

- Start a read-only assignment using a configured model alias and receive a durable session ID.
- Change directories and configuration defaults, then resume by session ID with explicit write access. Retain the original provider, model selection, workspace, and conversation.
- Inspect prompts, progress, responses, token usage, and failures after process exit.
- Reject incompatible overrides and concurrent writers while allowing unrelated sessions to progress independently.
- Interrupt a run after a filesystem effect, inspect its uncertain outcome, and prevent accidental replay.
- Close a session repeatedly without reopening it or repeating a completed archive.

## Architecture

### Identity and storage

Generate separate UUIDs for sessions and runs. Store the provider-native conversation ID as a binding distinct from either local ID.

Resolve the private state root in descending precedence through `--state-dir`, `AGENT_STATE_DIR`, and `~/.agent`. Use owner-only directories and files.

```text
sessions/<session-id>/
  owner.lock
  session.json
  runs/<run-id>/
    prompt
    progress.jsonl
    output
    result.json
```

Use a versioned `session.json` checkpoint containing selection, canonical workspace, access, native binding, lifecycle state, and pending run ID. Serialize typed records through `Codec(T)`.

Acquire `std.Io.File.tryLock` on a stable owner file before mutating session state. Hold it throughout execution and settlement. Replace checkpoints using `std.Io.Dir.createFileAtomic`. Never replace the locked file.

### Selection and compatibility

Reload configuration on every invocation. Resolve aliases when creating a session and persist the effective provider, model, and effort, including an explicitly represented provider-default model.

Resume restores saved selection and workspace. Reject conflicting provider, model, effort, or canonical `-C` overrides before launching a child. Preserve saved access unless explicitly changed. Validate and persist authorized access changes, retaining Codex-only workspace access.

Distinguish durable session resume from existing native UUID resume unambiguously. Preserve native resume and Claude fork behavior without expanding their scope.

### Run lifecycle

1. Acquire ownership, validate the checkpoint, and reject closed or unresolved sessions.
2. Allocate a run ID, save the prompt and invocation settings, then checkpoint the pending run before dispatch.
3. Call blocking `AgentHarness.runTurn` through a CLI-owned event sink. Persist `session_bound` before forwarding that event to observers.
4. Serialize borrowed event data synchronously. Preserve existing `--events` JSONL behavior on stderr.
5. Persist output, usage, and terminal success or failure before clearing the pending checkpoint.

Record Codex cumulative counters separately from turn deltas. Calculate deltas only with a valid baseline. Preserve Claude’s turn counters directly.

After interruption, reconcile an already settled run against its checkpoint. Treat remaining pending work as uncertain. Refuse automatic replay and expose the recorded evidence through inspection. Require explicit acknowledgement before further execution.

Close archives Codex conversations and closes Claude sessions locally. Persist successful closure and make subsequent closes harmless. Preserve uncertainty if archive completion cannot be established.

## Implementation Plan

### Phase 1 — CLI contract and records

- Update `zig/src/main.zig` with state-root selection, durable session identity, inspection, acknowledgement, and close routing.
- Add `zig/src/session.zig` for typed session and run records, lifecycle transitions, and compatibility checks.
- Establish the distinction between native and durable resume in both READMEs.

### Phase 2 — Durable storage

- Add `zig/src/store.zig` for private directories, UUID paths, stable ownership, atomic checkpoints, progress append, and run settlement.
- Implement checkpoint loading, version rejection, and pending-run reconciliation.
- Fail closed on malformed records, ownership conflicts, and persistence errors.

### Phase 3 — Harness integration

- Add `zig/src/session_runner.zig` to coordinate dispatch, event persistence, usage accounting, and settlement.
- Integrate the runner in `main.zig`, preserving prompt/stdin handling, output schemas, stdout, and event forwarding.
- Review `root.zig`, `codex.zig`, `claude.zig`, and `process.zig`. Change only interfaces essential to durable execution.
- Run `just zig-watch` while editing Zig.

### Phase 4 — Manual demonstration and documentation

- Exercise both real transports using actual models and tokens.
- Update `README.md` and `zig/README.md` with commands, storage layout, compatibility, recovery, and close semantics.
- Run `just zig-check` before delivery.

## Files Summary

| File | Responsibility |
|---|---|
| `zig/src/main.zig` | CLI parsing and routing |
| `zig/src/session.zig` | Records and lifecycle rules |
| `zig/src/store.zig` | Locking and persistence |
| `zig/src/session_runner.zig` | Harness integration and settlement |
| Existing harness and provider files | Minimal compatibility changes if required |
| Both READMEs | User contract and operating examples |

## Definition of Done

Manually demonstrate the following on **both Codex exec and Claude Code**.

- Start a read-only assignment through a model alias.
- Change directory and configuration defaults.
- Resume by durable ID with explicit write access. Verify conversation memory and inspect the actual created file.
- Reject conflicting selection, workspace, and competing ownership.
- Show independent progress in another session.
- Interrupt after an observable effect. Reject replay and inspect the pending run.
- Demonstrate recovery, recorded usage, and repeated close.

Capture commands, session and run IDs, observed outcomes, and token evidence. Use real-model demonstrations as behavioral proof. Do not add automated proof machinery.

Both READMEs are current and `just zig-check` passes.

## Risks & Mitigations

- **Remote work may continue after interruption.** Preserve uncertainty because killing the immediate child cannot establish remote cancellation.
- **A crash may separate settlement from checkpoint replacement.** Reconcile durable terminal records before permitting another run.
- **Provider defaults may change.** Preserve unset model selection explicitly and document its limitations.
- **Stored prompts and outputs may contain sensitive data.** Restrict filesystem permissions and document retention.

## Dependencies

Zig 0.17.1 on Linux, existing typed codecs and harness contracts, installed and authenticated Codex exec and Claude Code clients, real token budgets, and existing `just` recipes.

## Open Questions

- Which CLI spelling best distinguishes durable resume from legacy native `--resume`?
- Should acknowledgement permit continuation when interruption occurred before native binding?
- How should users resolve an uncertain Codex archive when provider confirmation is unavailable?
