# Sprint 0001 Gemini draft

## Overview

Sprint 0001 replaces PR #5's partial flag unification with an honest CLI contract across `codex`, `claude`, `pi`, and `agy`: default coding mode, enforced `--mode plan` across separate-process resumes, and guarded `--harness-args`. Existing `harness.Adapter` and provider Go constructors remain unchanged. Sprint 0001 retains legacy Codex checkpoints on RPC and ships `codex exec --json` as opt-in `codex-exec`, deferring default `codex` cutover until live qualification passes.

## Use Cases

1. **Default coding run**: Run with normal coding tools, no harness sandbox/approvals, clean stdout, and stderr continuation.
2. **Cross-process mode switch**: Switch `plan` ↔ `run` via `--resume` on one native conversation while blocking writes in `plan`.
3. **Provider escape hatch**: Pass native options via `--harness-args` without breaking lifecycle, output, or plan guarantees.

## Architecture

- **Narrow CLI surface**: Ship `--mode run|plan` and `--harness-args`; omit portable `--sandbox`/`--tools` flags until cross-provider parity is proven.
- **Per-turn enforcement**: Persist `mode` and transport ID (`codex-app-server` vs `codex-exec`) in CLI checkpoints, and reapply tool/write policies every resume—never trust retained native state (`pi/executor.go` restores prior tools; `agy/policy.go` retains original agent/tool inventory).
- **Hard plan denial**: Block mutations via OS sandbox, omitted write/exec tools, or dispatch rejection—never prompt compliance.
- **Guarded `--harness-args`**: Shell-tokenize in `cmd/agent`, reject reserved lifecycle/output/plan-weakening flags, and explicitly translate or reject flags for in-process `pi` and Codex RPC.
- **Isolated `codex-exec`**: Add `codex exec --json` alongside RPC so Go callers and legacy checkpoints stay untouched.

## Implementation Plan

1. **Milestone 1A — CLI & Checkpoints**: Add `--mode`, `--harness-args` tokenizer/validator, and transport-versioned metadata/pending-run state while preserving lease cleanup and Go APIs.
2. **Milestone 1B — Enforced Plan (`claude`, `pi`, `agy`)**: Reapply explicit tool inventories per turn in `pi/` (treating upstream CLI docs as prior art, not Go proof); enforce dispatch-level write blocking in `agy/`; wire Claude read-only tool limits.
3. **Milestone 1C — `codex-exec` Transport**: Implement JSONL streaming, output schema, exact-ID resume (empirically testing pre-`resume` sandbox/cwd placement on Codex `0.174.0`), cancellation, archive/close, and uncertain-turn native-state checks to prevent duplicate prompts.
4. **Milestone 1D — Proof & Docs**: Add offline fixtures, run native live proof, and sync `--help`, `README.md`, and `.agents/skills/agent-harness/SKILL.md`.

## Files Summary

- `cmd/agent/{main,provider,session}.go`: `--mode`, `--harness-args` parser/guard, transport-tagged checkpoints, legacy RPC routing.
- `codex/`: Keep RPC adapter; add `codex-exec` JSONL transport, cancellation, archive, and recovery check.
- `claude/`, `pi/`, `agy/`: Per-turn tool reapplication (`pi/executor.go`) and enforced write/dispatch denial (`agy/policy.go`).
- `cmd/agent/live_test.go`: Live `plan` ↔ `run` continuation and adversarial write-denial assertions.
- `README.md`, `.agents/skills/agent-harness/SKILL.md`: Synchronized CLI flags, plan guarantees, and transport semantics.

## Definition of Done

- **Fixture proof** (`go test -race ./...`, `go vet ./...`): Verifies tokenization, reserved-flag rejection, checkpoint compatibility, stdout/stderr isolation, Pi tool reapplication, Antigravity dispatch blocking, and `codex-exec` JSONL/recovery states offline.
- **Native proof (release gate)**: Authenticated `TestLiveContinuation` passes `plan → run → plan → close` on Codex `0.174.0`, Claude, Antigravity, and Pi using an explicit write-attempt prompt proving OS/tool denial or dispatch rejection and zero file creation.
- CLI `--help`, `README.md`, and skill match.

## Risks and Mitigations

- **Compliance masquerading as enforcement**: Replace "if allowed, write" prompts with mandatory write attempts asserting denial telemetry and absent files.
- **Duplicate prompts in `codex-exec`**: Inspect native session history after uncertain turns; fail closed if exec cannot authoritatively prove non-execution.
- **Antigravity resume drift**: If native resume retains write tools despite policy updates, reject cross-mode resume on `agy` rather than faking safety.
- **Premature default cutover**: Keep `codex` on RPC until `codex-exec` passes Sprint 0001 live gates.

## Dependencies

- Codex `0.174.0` installed for empirical option/resume validation.
- Authenticated credentials and capacity for Codex, Claude, Antigravity, and Pi live runs.
- Backward-compatibility for `Gimbal` and `Mission Control`.

## Open Questions

1. **Codex cutover**: Ship `codex-exec` opt-in in Sprint 0001 and flip default `codex` (RPC as `codex-app-server`) in Sprint 0002?
2. **Pi capacity**: If authenticated Pi tool runs remain capacity-blocked, hold release or mark Pi plan mode experimental?
3. **Antigravity resume**: If `agy` cannot strip write tools on resume, hard-fail `run` ↔ `plan` switches on `agy`?
4. **`--harness-args` in plan mode**: Reject `--harness-args` outright under `--mode plan` to prevent native flag bypasses?
