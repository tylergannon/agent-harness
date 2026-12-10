# Sprint 0004: Antigravity native sessions

Chapter: `CHAPTER-0001` · The headless Rust harness

## Pyramid Index

- L0 · Run Antigravity’s own conversation through the public Rust library and qualify the local Antigravity lane.
- L1 · Print-mode NDJSON, actual plan permissions, structured finish, owned process lifecycle, and interrupt-and-resume steering.
- L2 · See Implementation Plan and Definition of Done.

## Overview

Add Antigravity’s `agy` route using its headless print mode. Preserve native identity and the pinned Go observable contract. Create the native conversation on the first visible turn. Use the same library API for CLI and downstream callers. Scope fresh use, then retained and steering proof.

## Use Cases

- An authenticated Antigravity assignment writes a sprint draft to its designated workspace and returns the requested result.
- A retained conversation switches modes and can read or finish through schema while plan mode prevents workspace mutations.
- A Rust consumer steers a running turn, observes the new invocation using its established native identity, and can close the owned session.

## Architecture

Use shared provider supervision, lease and checkpoint handling from the native Rust routes. Keep Antigravity’s argument order, run/plan configuration, text and schema result selection, and event projection in its adapter. Preserve literal native arguments and the pinned legacy mode, sandbox and approval controls. Reject selectors that can conflict with owned state before spawning. For common plan, prove actual denial or unavailability of create, edit and command-mediated writes. Keep the read path and schema `finish` functional. If native flag behavior drifts, use the smallest compatible policy that actually preserves the contract.

Keep one logical turn per start and all of its allowed steer attempts. Accept a steer only after the native conversation ID is verified and while the current turn can still receive it. Clear undelivered steering when that logical turn ends. A successful request queues a message. Observe the resumed invocation and its effects to prove native consumption. Bound queued work and make cancellation win over another launch. The Go edge case that can start a new conversation from a pre-init steer would lose the original assignment, so return false there.

Treat result arrival, stdout EOF, native process exit, and release as distinct. After a trustworthy terminal result, bound native cleanup even if the parent or a descendant still holds the pipe. Signal only a still-owned process group with verifiable identity. Preserve unresolved outcomes or release if cessation cannot be established. Never replay after ambiguous dispatch.

## Implementation Plan

1. Probe installed `agy` and pinned Go on disposable state. Confirm selector handling, native environment allowance, policy and documented finish behavior against actual filesystem effects, and terminal/interrupt ordering. Read the crate and standard-library primitives already used by retained routes.
2. Add a fresh library route and proper durable session admission. Checkpoint validated native identity on receipt. Port progressive event mapping, per-step usage, plain result and schema output, including settlement of the called `finish` step and malformed or foreign response rejection. Record the pending intent and outcome in durable order. Cover terminal result with a living leader, child exit before drained stdout, descendant-held pipes, stdout EOF before cancellation, known ownership on foreground/owner death, and idempotent close. Report headless fork unsupported.
3. Qualify fresh dogfood on a dedicated local release. Require a live run write, a read-capable plan that denies actual write attempts and finishes a schema, a planted unrelated credential exclusion, and interrupt with verified bounded cleanup. Run one actual Antigravity draft on that path, then use the verified local build for the Antigravity lane with private state. Do not reassign a possibly executed prompt automatically.
4. Finish cross-process resume, both common mode switches, native-model and workspace retention, and interrupt-and-resume steering in the public API. Keep one owning lease, remaining time, policy, schema and native ID across steer attempts. Prove race orders for cancellation, pending steer and terminal result via scripted barriers. Confirm an active steer through the downstream consumer and native output. Probe Go checkpoint compatibility in isolated state.
5. Rerun exact-candidate native tests, Codex and Claude regressions, workspace rustfmt, Clippy, tests and hooks. Record the build path, native version, Go pin, decision on any deferred compatibility gap, and results.

## Files Summary

Library Antigravity adapter, shared process or session changes only where needed, and public API fixtures and consumer proof. CLI exposes the existing library route. Keep runtime assets headless.

## Definition of Done

- A real Antigravity planning assignment ran through the qualified local release. Plain and structured output, mode enforcement, scoped secret isolation and actual interruption are proven.
- The same native identity survives resume in a different process and cwd, as seen through structured recall. A live steering proof uses the same ID and shows an observed effect. Fork rejects explicitly. Close is idempotent and uncertainty remains honest.
- Fixtures prove unsupported argv before spawn, lazy native identity, partial events and malformed/foreign terminal handling, result and process races, and ownership. Linux and macOS runtime limitations are identified accurately.
- The CLI and a downstream Rust program use the same public API. Format, strict workspace Clippy, tests and Git hooks pass.

## Dependencies

Use the semantic operations and lifecycle routes in `docs/SEMANTIC-INDEX.md`. Inspect Go `ba037125f8fc0b9edf81c5d40245c9078fce58b8` files `agy/{agy,policy,events,executor}.go`, their fixtures and the Unix process code, plus `cmd/agent/{mode,session,provider}.go`. The earlier pinned live CLI test passed for Antigravity.

## Open Questions

The native CLI probe determines the exact guarded plan policy and cleanup mechanism. A genuine mismatch that prevents safe execution keeps the claim open.

## Results

The qualified build used Antigravity 1.5.27 on macOS and had SHA-256 `bd157c55dcb6259a79dd54ccae47ff8f8deb6dd71b5752eef17dd4b37910d1ec`.

- Separate native processes started, recalled a private conversation fact as structured output, and closed on the exact build. An authenticated Go → Rust → Go handoff preserved the native ID and work directory through run → plan → run, returned the exact structured fact on both resumes, and closed through Rust.
- Live steering interrupted an observed in-flight shell tool and completed the replacement file write under the same conversation ID. In a separate live cancellation, SIGINT stopped the exact observed tool in 0.22 s and close reported unconfirmed interrupted delivery. The launchers verify cancellation and close independently of output receipt.
- Earlier native runs of the same policy exercised run-mode writes, failed plan-mode create/edit/shell writes, read and structured `finish` in plan, and exclusion of a planted credential from the native shell. The exact qualified build executed the actual Antigravity Sprint 0005 draft and closed successfully.
- The final repair signals the process group only while it owns the unreaped leader. Drain deadlines keep inherited pipes bounded. Missing verified terminal state remains pending, including before native init. The fixtures cover these races and strict identity handling. A Claude fixture now observes the actual requesting event before steering instead of relying on timing.
- Workspace rustfmt, all-targets/all-features Clippy with warnings denied, and 134 workspace tests passed. The differential table has 247 cases, including 243 executed against Go `ba037125f8fc0b9edf81c5d40245c9078fce58b8`, with no failures. Authenticated Linux qualification and chapter-wide resource measurements remain for closeout.
