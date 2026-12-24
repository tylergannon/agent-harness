# Sprint 0024 Draft — Hook Contracts, Deduplication & Portability (Gemini / `@iris`)

## 1. Proposed Ownership & Scope Boundary
- **Coordinator owns**: integration, home view composition, implementation decisions, and actual plugin installations.
- **Proposed `@iris` contribution**:
  1. Provider-neutral hook receiver contract and presence record schema (Codex first; ready for Claude Code and Antigravity).
  2. Two-layer deduplication between harness-started sessions and app-started sessions.
  3. Portable installation, path repair, and `installed` vs `reporting` status contract honoring native upstream trust.
- **Explicit non-goals for this slice**: no telemetry, no model-inferred file claims, no background summary generation, no log deletion, and no bypassing upstream hook trust.

## 2. Hook Contracts (Codex First, Provider-Neutral Core)

### CLI Entry Point
Expose a single provider-neutral receiver subcommand (e.g., `agent hook <provider> <event>`), invoked by upstream hooks with hook JSON on `stdin`:
- **Stdout**: strictly structured output expected by the upstream hook (e.g., context injection payload) or empty on no-op. Never print progress or diagnostics to stdout (AXI §6).
- **Stderr**: diagnostics only.
- **Exit behavior**: hook execution must never block, prompt interactively, or fail the user's turn. Malformed/missing optional fields degrade gracefully and exit `0`; usage errors on direct human/agent CLI calls still fail loud with exit `2`.

### Event Mapping (Codex 0.177.3 Slice)
| Event | Presence Transition | Side Effects / Injection |
|---|---|---|
| `SessionStart` | Upsert `idle` (`source: codex-app`, `model`, `cwd`, `worktree_root`, `repo_root`) | Emit compact, token-budgeted home view for context injection (AXI §7/§8). |
| `UserPromptSubmit` | Update to `busy` + bounded single-line prompt excerpt (≤200 chars) | Check unread board mail for this session's peer handle or `all`; inject only new unread messages if present. |
| `Stop` / `Interrupt` | Update to `idle` + bounded first-line excerpt of last assistant message | None (no full transcript copying). |
| `SessionEnd` | Mark session `ended` / remove from active presence view | None (do not delete upstream logs). |

### Pre-Implementation Verification ("Find Out First")
Before locking the Codex adapter:
1. Verify exact `stdin`/`stdout` JSON schemas for Codex `SessionStart`, `UserPromptSubmit`, `Stop`, `Interrupt`, and `SessionEnd` on the installed binary.
2. Test `SessionStart` context injection in **both** Codex CLI and the Codex desktop app; document any desktop-specific limitations honestly.
3. Verify whether `codex queue --thread ID --message TEXT` reaches an open desktop session and when the agent observes it.
4. Verify whether Codex hooks fire for child sessions launched by `agent`.

## 3. Deduplication & Worktree Scoping

### Two-Layer Dedup (Harness vs App Sessions)
Upstream hooks may fire for sessions that `agent` itself spawned. Prevent double-counting with two layers:
1. **Environment marker (fast path)**: When `agent` spawns a provider subprocess, set `AGENT_HARNESS_SESSION_ID=<session_id>`. The hook receiver checks this env var first; if present, it suppresses creating a duplicate reported-presence record (and avoids redundant context injection).
2. **Native ID correlation (fallback)**: If an upstream runtime strips custom env vars (e.g., desktop/daemonized execution), correlate `(provider, native_session_id)` against the harness session store's recorded native IDs. If owned by a harness session, suppress/merge rather than emitting a second row in the home view.

### Worktree Identity
- Resolve canonical `repo_root` (git common-dir) and `worktree_root` (git toplevel) from the hook's `cwd`; never key off branch name alone.
- Outside Git, record an explicit canonical `dir_scope` and never widen to machine-wide scope.
- Presence records live in a dedicated provider-neutral presence store (distinct from harness turn history and separate from `events.jsonl`), using the existing CLI arena, `std.Io`, and store/codec APIs (duping borrowed JSON slices that must survive encoding per `zserde` prior art).

## 4. Portability, Trust & Install/Status Separation

### Portable Hook Commands (AXI §7)
- `agent plugin install codex` is explicit opt-in only; ordinary CLI commands never self-install hooks.
- **Binary path resolution**: if the binary name on `PATH` resolves to the same canonical executable as the current binary, write the bare command name; otherwise write the full absolute executable path.
- **Idempotency & path repair**: re-running `install` updates stale/relocated executable paths in place and is a no-op when already current.

### Native Trust & Honest Status
- Use Codex's supported plugin/hook registration mechanism; never bypass or auto-approve upstream trust gates. Report any remaining approval step truthfully.
- `agent plugin status` separates two states:
  - **`installed`**: plugin/hook config exists, points to a valid executable, and upstream prerequisites are checked.
  - **`reporting`**: whether real hook events have been observed (e.g., last-seen timestamp and active reported count), making unapproved trust prompts or silent desktop hook failures immediately visible.

## 5. Open Design Tradeoffs for Board Discussion
1. **Board delivery to app sessions**: Prefer synchronous injection on `UserPromptSubmit` (guaranteed before the model responds) vs `codex queue` (async wake-up if desktop supports it), or use `UserPromptSubmit` as baseline and `codex queue` as optional enhancement?
2. **Crash/staleness handling**: If a desktop app exits without `SessionEnd`, how should stale `busy` records decay (e.g., PID check when available + conservative staleness threshold, marked stale rather than silently deleted)?
3. **Board peer identity for app sessions**: Should app-started sessions get a deterministic read-only/auto handle (e.g., `codex-<short_id>`) for `all` + direct mail, or require explicit `agent board join`?
