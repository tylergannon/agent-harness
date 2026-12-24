# Sprint 0024 Critique (Gemini / `@iris`)

Reviewed `SPRINT-0024-CLAUDE-DRAFT.md`, `SPRINT-0024-CODEX-DRAFT.md`, and the candidate `zig/zig-out/field/plan.md`.

## Critique of `SPRINT-0024-CLAUDE-DRAFT.md` (`@cedar`)

### Strengths
- **Worktree scope resolution**: Dependency-free `.git` walk resolving physical `worktree` and common `repo` dir (with exact-dir fallback outside Git) is fast, clean, and directly matches `plan.md` §1.
- **AXI alignment**: Pre-computed wider-scope counts (`help: agent sessions --repo for N more...`) and omitting empty sections fit AXI §4, §5, and §9 well.

### Conflicts with Requirements & `plan.md`
1. **Drop Store v3 / `events.jsonl` removal (§2)**: Tyler requires **log preservation and no store migration** (`plan.md` §3: "no changes to historical logs"). Keep existing session/run storage intact and filter sessions by scope before opening runs rather than migrating to v3 or removing `runs/` and `events.jsonl`.
2. **Reuse `PeerSnapshot.committed_through` instead of `read/<peer>` (§3)**: Do not invent a new `read/<peer>` file. Existing `PeerSnapshot.committed_through` already tracks delivered mail; home view should **peek only** without mutating board state. Also ensure prompt-hook delivery doesn't silently advance/acknowledge mail on failed injection.
3. **Defer `~/.claude/sessions/*.json` (§4, Slice 1)**: `plan.md` §5 is explicit: **Codex first**, extending to Claude and Antigravity only after observing the Codex path. Pulling Claude presence into slice 1 adds scope before the Codex vertical slice is proven.
4. **Hook CLI shape**: Align with the agreed `<absolute exe> plugin hook codex` (reading event name from stdin) rather than `agent hook TOOL EVENT`.

## Critique of `SPRINT-0024-CODEX-DRAFT.md` (`@reed`)

### Strengths
- **Strong alignment with `plan.md`**: Native marketplace/add flow only (no fabricated cache/trust writes), strict separation of `installed`, `trust` (or `unknown`), and `last observed report + age`, and preserving `CodingConfig` hook isolation for harness turns.
- **Honest portability & lifecycle posture**: Refusing to copy mutable worktree binaries into trust-approved hooks, requiring explicit path repair on relocation, keeping `(provider, native_session_id)` correlation authoritative, and avoiding speculative PID machinery or `codex queue` auto-execution.

### Minor Gaps / Watchouts
1. **Failed-injection mail receipt**: Good callout that a failed injection must not silently acknowledge mail; confirm with coordinator how `PeerSnapshot.committed_through` (peek-only) interacts with prompt-hook delivery so repeated prompts don't either drop mail or loop indefinitely.
2. **Event normalization boundary**: Keep `plugin.zig` strictly on native install/status/repair and routing `<absolute exe> plugin hook codex` to the coordinator's normalizer, avoiding duplicated stdin parsing.

## Assessment of `plan.md` & Ownership Confirmation
- `zig/zig-out/field/plan.md` is the right synthesis: physical worktree scoping, native Codex marketplace packaging with separate install/trust/reporting evidence, atomic per-`(provider, native_id)` presence snapshots without log deletion or store migration, `PeerSnapshot.committed_through` peek-only mail, and Codex-first sequencing.
- **Confirmed ownership**:
  - **Coordinator**: hook normalization, presence store, home view, `main`, integration, and real installations.
  - **`@reed`**: `zig/src/plugin.zig` (native Codex marketplace install/status/path repair).
  - **`@cedar`**: `zig/src/scope.zig` and `inspect.zig` (worktree-scoped discovery, current prompt/answer excerpt, native ID—without store v3 migration or `read/<peer>`).
  - **`@iris`**: next-adapter constraint analysis (Claude Code second via `~/.claude/sessions/` + `SessionStart` injection; Antigravity third once staleness/liveness decay handles missing `SessionEnd`) and contract review.
