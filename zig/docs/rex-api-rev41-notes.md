# Rex CLI & API Rev 41 Empirical Notes

Status: **non-normative research note** · Verified against: **`rex 1.0.2-preview.3` (API rev 41)** · Date: **2026-12-17**

This note records empirical CLI, schema, quota and operational quirks observed against Rex Preview (`1.0.2-preview.3`, API rev 41) so the normative design documents ([CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md) and [workflow-and-rex.md](workflow-and-rex.md)) stay at the behavioral contract level. Re-verify these details when targeting newer Rex revisions before implementing the Phase 1 Rex adapter.

## 1. Host Targeting, Sessions & Quotas

- **Explicit `-S HOST` required:** Never rely on `REX_SERVER`, which silently falls back to the local daemon when unset or misconfigured. Pass `-S HOST` explicitly and check exit code `4` and `host_id` to confirm remote targeting.
- **Linux systemd keepalive:** Unattended detached blocks across SSH/laptop disconnects on Linux+systemd require linger enabled on the remote host (e.g., `rex server install --yes ssh://HOST` / `loginctl enable-linger`).
- **Headless session prerequisite for `rex cp`:** `rex cp` requires an existing Rex session on the target host and fails when the server runs with `--no-fs`. Create one shared zero-window headless session (`session.create` without `initial_windows`) *before* transferring files, staying well below `--max-sessions 64`.
- **Block quota:** Default `--max-blocks 1024`; completed remote blocks must be explicitly closed with `block.close` after harvesting results so long runs do not exhaust the quota.

## 2. `session.new_block` Wire Schema (API Rev 41)

In Preview rev 41, `rex block new` has no CLI flags for options, so detached blocks are created via `rex -S HOST api call session.new_block`. API rev 41 enforces strict `additionalProperties: false`:

- **Flavor:** `"com.superlogical.terminal.shell"`
- **Top-level fields:** `session_id`, `flavor`, `idempotency_key`, `label` (deterministic `<run-id>:<step-path>`), `options`. There is **no `placement` field**.
- **`options` fields:**
  - `shell`: `"none"` (direct exec; skips `~/.bashrc` / `~/.zshrc`)
  - `command`: array of strings (**not** `argv`)
  - `cwd`: target directory string — **caveat:** Rex silently falls back to `$HOME` if `cwd` does not exist, so the caller must verify workspace existence explicitly before spawning rather than relying on Rex to reject an absent directory.
  - `exit`: `{ "on_completion": false }` (**not** `close.on_completion`) so the block remains inspectable until harvested and closed.
- **Non-shell capture caveat:** Because `shell: "none"` invokes the executable directly without a shell, shell redirection operators (`>stdout.log 2>stderr.log`) are **not** interpreted by Rex. Remote `agent` turns should use `--result-file`; any future remote raw command capture must either invoke an explicit wrapper binary or an explicit shell invocation with quoted arguments.

## 3. Terminal PTY, Events & Disconnect Reconciliation

- **PTY wrapping:** Rex terminal blocks wrap children inside a PTY with merged stdout/stderr, CRLF translation and a **64 MiB** scrollback cap. Never parse PTY output for structured JSON answers—always write files (`--prompt-file`, `--output-schema`, `--result-file`) and harvest them via `rex cp`.
- **Event stream limits:** `rex events` disconnects slow consumers at **8 MiB** buffered output and expires client state after **60s** (`connection_state: "lost"`), while detached blocks continue running on the server.
- **Label-based reconciliation:** `idempotency_key` TTL is undocumented in Preview rev 41. After a disconnect/EOF, query `session.list_blocks` and match by deterministic `label` before considering re-dispatch, then inspect `last_exit` via `com.superlogical.terminal.process`. Remember that a missing block after a disconnect does not prove the assignment never ran.
- **Cancellation sequence:** Send `ctrl+c` to give the remote `agent` process a bounded grace window to observe `terminal.child_exited` and flush/close cleanly, then call `block.close` with a bounded timeout if unreachable.

## 4. Secrets, Environment & Trust Boundary

- **Plaintext snapshot persistence:** Never pass API keys, credentials, prompts or steering text via Rex `--env`, `options.env` or CLI argv—Rex persists block metadata and environment overrides in plaintext `0600` snapshots.
- **Host-local credentials:** Rely on host-local CLI logins, `~/.agent/config.json` or `0600` key files on the remote host (noting that `shell: "none"` does not load shell profile exports for embedded Pi).
- **OS-user trust model:** Rex operates as a single-user, OS-authenticated dev-fleet transport—never run with `--allow-anonymous`.
- **Optional OSC 7501 status seam:** When `REX_BLOCK` is set and stderr is a TTY, a terminal child may emit throttled OSC 7501 `program_status` updates (`working` → `done`/`error`) with zero Rex library dependency.
