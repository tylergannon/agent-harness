# Sprint 0019 Synthesis Merge Notes

Inputs synthesized:
- Intent: [SPRINT-0019-INTENT.md](SPRINT-0019-INTENT.md)
- Drafts: [SPRINT-0019-GEMINI-DRAFT.md](SPRINT-0019-GEMINI-DRAFT.md), [SPRINT-0019-CLAUDE-DRAFT.md](SPRINT-0019-CLAUDE-DRAFT.md), [SPRINT-0019-CODEX-DRAFT.md](SPRINT-0019-CODEX-DRAFT.md)
- Peer critiques: [SPRINT-0019-GEMINI-CRITIQUE.md](SPRINT-0019-GEMINI-CRITIQUE.md), [SPRINT-0019-CLAUDE-CRITIQUE.md](SPRINT-0019-CLAUDE-CRITIQUE.md), [SPRINT-0019-CODEX-CRITIQUE.md](SPRINT-0019-CODEX-CRITIQUE.md)

Target spec: [../SPRINT-0019.md](../SPRINT-0019.md) · Starting revision: `9a2ed3b` · Compiler: Zig `0.17.1`

---

## 1. Empirical Pre-Synthesis Verifications

Before locking the spec, three empirical checks were run directly against live sources and this host:

1. **OSC 7501 Program Status Protocol (resolved Intent Open Question #1):**
   - Verified directly against the official Superlogical [Program Status Protocol (OSC 7501)](https://www.superlogical.com/rex/docs/build/program-status.md) specification (Revision `0.4`, 2026-10-10), referenced in the Rex session transcript.
   - Wire syntax: `OSC 7501 ; pairs ST` (`OSC` = `\x1b]`, `ST` = `\x1b\\` preferred; `BEL` `\x07` also accepted), `pairs := key=value` separated by `:`.
   - Exact sequences for `agent`:
     - Running: `\x1b]7501;state=working:app=agent\x1b\\`
     - Completed: `\x1b]7501;state=done:app=agent\x1b\\`
     - Failed / uncertain / invalid output / timeout: `\x1b]7501;state=error:app=agent\x1b\\`
     - User-initiated interrupt / cancel: `\x1b]7501;state=idle:app=agent\x1b\\`
   - Each report replaces its record completely, so `app=agent` is repeated in every report. Terminals do not require heartbeats (`working` lives until replaced or process exit; `done` and `error` survive process exit).
   - Verdict: **Adopted Codex's verified format; rejected Gemini's unverified `program_status=<state>` + BEL guess and Claude's unverified deferral to `architecture-and-libraries.md`.**

2. **`Hejsil/zig-clap` `0.13.0` cache & fetch path:**
   - Checked `~/.cache/zig/p/` on Bob: `zig-clap` is **not** yet cached locally.
   - Verified `zig/build.zig.zon` currently has no `.dependencies` block and `.paths = .{ "build.zig", "build.zig.zon", "src", "tests.zig", "proofs.zig", "tests", "experiments", "fixtures", "bench.zig" }`.
   - Wave 0 runs `cd zig && zig fetch --save=clap https://github.com/Hejsil/zig-clap/archive/16536116d63546662a96e7b8d6111334704206dc.tar.gz` and commits the compiler-generated `.hash`. All subsequent `just zig-check` runs execute offline from `~/.cache/zig/p/`.
   - `lalinsky/dusty` remains deferred so Sprint 0019 stays pure-Zig and zero-libc on Linux.

3. **Offline model catalog & real Codex CLI flags:**
   - Verified `crates/agent-harness/catalog/go-catalog.json`: contains **16 model families** (`astra`, `deepseek-flash`, `fable`, `flash`, `glm`, `glm-flash`, `glm-vision`, `gpt`, `haiku`, `luna`, `neon`, `opus`, `pro`, `sol`, `sonnet`, `terra`) including `latest`, versioned members, and `historical` flags.
   - Verified `crates/agent-cli/tests/fixtures/cli/starter-config.json`: relies on `sol`, `sonnet`, `opus`, `fable`, `deepseek-flash`, `gemini-4-neon-low`, and `diffusion` router — confirming an offline catalog is mandatory so real `~/.agent/config.json` works with `codex` CLI (which expects `gpt-6.2-sol`, not `sol`).
   - Verified `crates/agent-harness/src/codex_exec.rs:170-212`: emits `--sandbox <danger-full-access|workspace-write|read-only>` AND `-c approval_policy=never` whenever `access != null` (including `full`!), omits both on plain `--resume` unless `--access` is explicitly passed, places `exec ...` options before `resume -- <native_id> -`, passes `-c model_reasoning_effort="<effort>"` when non-empty, passes `--output-schema <tmp_path>` when set, and appends opening `harness_args` before `-- -` on the opening turn only.

---

## 2. Resolution of Every P0 / P1 Critique Finding

| # | Severity | Issue Raised in Critiques | Synthesized Resolution in `SPRINT-0019.md` |
| --- | --- | --- | --- |
| 1 | P0 | **Gemini `codec.Map(V)` UAF in `Diagnostic.Segment`** (`diag.record` shallow-copies `.field` slices; `root.zig` `errdefer` frees result block on error). | Map diagnostics use `.{ .index = entry_index }` plus the exact byte `offset` of the offending key's opening quote in `input`. Zero pointers into freed result/workspace blocks. Regression test poisons allocators before reading `Diagnostic`. |
| 2 | P0 | **Claude `.unknown_keys = .ignore` via `cursor.skipValue` fails on Pass 2 (`probe_remaining == 0`) & accepts malformed JSON.** | **Dropped.** Keep `Codec(T)` strictly closed-object. Codex CLI's open-ended JSONL lines are parsed in a bounded provider-local parser (`providers/codex_cli.zig`) with duplicate-key rejection. |
| 3 | P0 | **Codex skips `codec.Map(V)` & flattens `Usage` (violating Intent Scope #1).** | **Rejected Codex's scanner bypass.** Implement `codec.Map(V)` in `zig/src/codec/` with single-block layout (`layout.zig`), Pass-2 decoded-key duplicate check, deterministic entry/comparison bound, and `Usage { models: codec.Map(ModelUsage) }`. |
| 4 | P0 | **Gemini & Claude directory `fsync` on Linux `O_PATH` fd panics (`EBADF` → `errnoBug`).** | All syncable directories (`~/.agent`, `sessions/`, `sessions/<id>/`) are opened with **`.iterate = true`** on Linux so `fsync` operates on a real directory fd. Tested on real filesystems. |
| 5 | P0 | **Gemini `Child.wait` cancellation destroys `Child` (`childCleanupPosix` closes pipes + nulls `id` without reaping).** | Do **not** wrap `Child.wait`. Single reap owner in `transport/proc.zig` owns raw `pid` and independent pipe fds. |
| 6 | P0 | **Codex `std.process.spawn` + `agent-exec` sidecar binary leaks zombies/fds on exec failure (`Threaded.zig:15627`) and violates simplicity.** | **Dropped `agent-exec` binary.** Direct in-process Linux `fork + setpgid(0,0) + prctl(PR_SET_PDEATHSIG, SIGTERM) + getppid() race check + signal reset + collision-safe dup2 + execve + 8-byte CLOEXEC err_pipe`. Parent closes pipes and reaps child on `err_pipe` failure. macOS uses `std.process.spawn(.{ .pgid = 0 })` with immediate handle transfer. |
| 7 | P0 | **Claude `MultiReader` hangs for full turn timeout (20m) on `retained-output`, and `input.txt` persists prompts on disk; Codex uses forbidden 20 ms `poll()` loop.** | Single nonblocking `poll()` loop in `transport/proc.zig` multiplexing `stdin` (`POLLOUT`), `stdout` (`POLLIN`), `stderr` (`POLLIN`), 1-byte nonblocking `wake_fd` (`POLLIN` — 0 ms cancel wakeup, zero polling!), optional pipe-verified `stdin_eof_fd`, and Linux `pidfd_open` (`POLLIN`) for instant leader-exit detection with 5s bounded post-exit drain. Zero prompt files on disk. |
| 8 | P0 | **Gemini & Claude post-reap `kill(-pgid, SIGKILL)` has PID-reuse race and kills legitimate background services on normal exit.** | Observe leader exit via `pidfd` + `waitid(P_PID, pid, &info, WEXITED \| WNOHANG \| WNOWAIT)` so leader PID stays reserved during cancellation escalation (`kill(-pgid, SIGTERM)` → grace → `kill(-pgid, SIGKILL)`), followed by one cancel-protected consuming `wait4`. On normal exit, bound pipe drain without killing surviving background work. |
| 9 | P0 | **Claude classifies post-spawn pre-`turn.started` cancellation as definite failure → `idle` (unsafe replay).** | Conservative post-exec uncertainty: only confirmed pre-exec errors (`err_pipe` or pre-dispatch checks) prove non-delivery. Once `execve` succeeds, cancellation/crash/disconnect/persistence failure before terminal settlement → `uncertain` (`resumable = false`). |
| 10 | P0 | **Claude `--close` deletes session dir (flock unlink race, loses history, drops `release_confirmed`).** | Explicit `Lifecycle { open, closing, closed }` + `CloseReport { closed, release_confirmed, already_closed, warning }`. `--close` **never** deletes the session dir or unlinks `owner.lock`; failed `codex archive` is retryable and runs from a safe neutral cwd if workdir was deleted. |
| 11 | P0 | **Gemini & Claude `events.jsonl` assumes `O_APPEND` not exposed by `std.Io`; Gemini omits `statx` UID/`nlink` checks.** | Positional append at tracked end offset under exclusive `owner.lock` (`file.tryLock(io, .exclusive)`), plus `O_NOFOLLOW` + Linux `statx` UID/`nlink == 1`/mode checks on existing mutable files. |
| 12 | P0 | **Claude omits `-c approval_policy=never` on `full` access, omits offline catalog, omits rollout mutation check, omits `.invalid_output` outcome, and changes `--output-schema` to a file path.** | Adopted verified Codex CLI flags (`approval_policy=never` on all 3 explicit access modes; omitted on plain resume), full 16-family catalog, pre/post `(size, mtime)` rollout mutation verification, inline JSON `--output-schema` (recursive unique-key check + private temp file cleaned on every exit), and distinct `.invalid_output` outcome (exit 4, session stays resumable). |
| 13 | P1 | **Gemini `Event` ownership contradiction + speculative `BoundedEventChannel`; Codex 4 KiB stack-copied chunked `Event`.** | Single synchronous borrowed-event callback (`EventObserver`) with explicit `Event.dupe(allocator)` for callers that retain events. No chunking, no `BoundedEventChannel`, typed observer error set (no `anyerror`). |
| 14 | P1 | **Gemini sets `SIGPIPE = SIG_IGN` (inherited by children on macOS); `SignalTrap` placed in library; `SA.RESETHAND` misses mixed second signals.** | Keep signals CLI-only (`cli/signals.zig`). Never set `SIGPIPE = SIG_IGN` (preserve `Io.Threaded`). On first `INT`/`TERM`/`HUP`, handler writes signal byte to nonblocking wake pipe AND restores `SIG_DFL` for **all three** signals so any second signal (including mixed `INT` → `TERM`) is immediately fatal. |
| 15 | P1 | **Both Claude and Codex omit `"1h"` in `--timeout`; Gemini adds arbitrary 24h cap; Codex drops `--router`, `--api-key-env`, `--harness-args`, and steering seam.** | Restored full Intent surface: `--timeout` supports bare seconds, `s`, `m`, `h` with checked `i64` seconds (default `20m`, no arbitrary 24h cap); `--router`, `--api-key-env`, `--harness-args` validated pre-launch and reflected in `--explain`; explicit `Session.supportsSteering()` / `Session.steer()` seam returning `error.Unsupported` on Codex CLI. |
| 16 | P1 | **Claude `main() !void`, `io.recancel()` precondition hazard, and external `crates/` fixture coupling.** | `pub fn main(init: std.process.Init) u8` with explicit exit code table (`0/1/2/3/4/124/129/130/143`); no unsafe unconditional `io.recancel()`; self-contained Zig-hosted `fake_codex` helper built by `zig/build.zig` (`getEmittedBin()` + `addOptionPath`). |

---

## 3. Adopted Strengths by Draft

- **From Gemini:** Full Intent feature scope, `codec.Map(V)` single-block placement, `Usage.models` map, `ErrorDetail` diagnostic out-parameter, `InvalidSchema`/`InvalidOutput`/`Failed`/`Uncertain` outcome taxonomy, exact Codex CLI access/approval argv and env allowlist, steering seam, and lean scope.
- **From Claude:** Compact single-module boundaries, pure zero-I/O `Fold` protocol state machine, synchronous borrowed `Event` + `Event.dupe`, single mutable turn coordinator, Zig-hosted `fake_codex` test binary, `1,000`-spawn FD stability test, and `README.md` / ledger delivery checklist.
- **From Codex:** Verified Zig `0.17.1` stdlib findings (`O_PATH` `fsync`, `statx` ownership/`nlink`, positional append, `waitid(WNOWAIT)` + leader-unreaped teardown, `Threaded.spawnPosix` exec-error leak, thread-scoped `PR_SET_PDEATHSIG`), verified OSC 7501 Program Status Protocol syntax, `Lifecycle { open, closing, closed }` + non-destructive close + `CloseReport`, conservative post-exec uncertainty + abandoned `running` recovery, absolute `.awake` deadlines, and resume flag assertions.

---

## 4. Open Questions Resolved

1. **OSC 7501 wire format:** Resolved empirically — `\x1b]7501;state=<working|done|error|idle>:app=agent\x1b\\` (Superlogical Program Status Protocol v0.4).
2. **`--output-schema` local validation:** Confirmed — pre-dispatch checks inline schema is a valid single JSON object with recursively unique keys; post-completion checks answer is valid single-value JSON with recursively unique keys (`.invalid_output` on failure, keeping session resumable); full Draft 2020-12 runtime validation (`h0rv/jsonschema.zig`) remains deferred.
3. **Interrupt signal:** Confirmed — `SIGTERM` default (`kill(-pgid, SIGTERM)` → 5s grace → unconditional abort `SIGKILL`) with optional `graceful_signal` on `SpawnOptions`.

---

## 5. Post-Synthesis Validation Pass (ChatGPT Astra 6.3 & Claude Fable 5.2)

Independent read-only validation passes (`session_7b43a10afff4b4479a7e0aae3ebfd589` on ChatGPT Astra 6.3 and `session_7bdd65a7ad5296d6fd944966f3a3a0a3` on Claude Fable 5.2) audited `SPRINT-0019.md` and `SPRINT-0019-MERGE-NOTES.md` before implementation. Every P0/P1 finding and simplification was folded directly into `SPRINT-0019.md`:

| Area | Validation Finding (Astra / Claude) | Applied Fix in `SPRINT-0019.md` |
| --- | --- | --- |
| **§3.5 Group teardown** | Readable `pidfd` proves leader exit only; a TERM-ignoring grandchild can survive. | Keep leader unreaped via `WNOWAIT` through grace, then send **unconditional `kill(-pgid, SIGKILL)`** on every abort/cancel path even if leader already exited, followed by single consuming `wait4` reap. Never signal after `ECHILD`. |
| **§3.5 `poll()` spin & `EINTR`** | Level-triggered `pidfd`/`stdin_eof_fd` spins 100% CPU during 5 s drain; `std.posix.poll` retries `EINTR` with stale timeout. | Drop `pidfd` and `stdin_eof_fd` from poll set immediately on first fire; drain wake pipe byte; call `linux.poll` directly with recomputed absolute monotonic deadline clamped to `i32`. |
| **§3.5 Spawn cleanup & `err_pipe`** | Blocking `err_pipe` bypasses cancel/deadline; `pidfd_open` failure could leak child. | Install `defer` child cleanup immediately after `fork`; multiplex `err_pipe` with `pidfd` + wake pipe inside `poll()`. |
| **§3.5 Syscalls & platform** | Pin exact 0.17.1 `waitid`/`wait4`/`prctl` forms; document `WNOWAIT` exclusive reaping; simplify untested macOS path; avoid flaky 0 ms latency gate. | Documented `linux.waitid(.PID, pid, &info, W.EXITED \| W.NOHANG \| W.NOWAIT, null)`, `i32` wait status, `@backingInt` probe, no ignored `SIGCHLD`/`SA_NOCLDWAIT` in embedders, compile-only `error.UnsupportedPlatform` non-Linux stub, and `< 50 ms` Wave 1B cancel gate. |
| **§3.4 Store durability** | Torn `events.jsonl` tail fuses lines; `createFile` lacks `O_NOFOLLOW`; stale 16-hex atomic temps; failed final checkpoint after `replace(.idle)` leaves resumable disk state; clarify `O_CLOEXEC` vs Rust's inherited lease; `--close` with `native_id == null`. | Added torn-tail truncation on open under lock, `createFile(.exclusive = true)` vs `openFile(.follow_symlinks = false)` + `statx`, stale temp cleanup, shared `writeFileAtomic` with immediate `defer af.deinit(io)`, fallback atomic `.uncertain` / `CheckpointFailed` on post-`replace` dir-sync error, explicit single-process `O_CLOEXEC` contract, and `native_id == null` close with `release_confirmed = true`. |
| **§3.6 Codex CLI & §3.3 Config** | Nested `sessions/YYYY/MM/DD/` rollouts; standalone `error` JSONL event is diagnostic (`codex_exec.rs:620-700`); `--effort` TOML injection; short/`=` `--harness-args`; unify dynamic JSON parsing. | Added recursive rollout walk + cached `rollout_relpath` in `session.json` + nested `fake_codex` layout; aligned standalone `error`/`turn.failed` as diagnostic with conservative post-exec `uncertain`; validated `--effort` against `Effort` enum; blocked all session-owned Codex flags in long/short/`=` forms; standardized on bounded `std.json.Value` (`.duplicate_field_behavior = .@"error"`). |
| **§3.1 Codec & §3.7 CLI** | Simplify map bounds & enforce uniqueness on encode; mask all 3 signals in `sa_mask`; state exit-code precedence; unify `ErrorDetail`; reword unfetched `zig-clap` claim with fallback. | Set `max_entries = 256` with length-first compare and encode-side `DuplicateKey`/`MaxItemsExceeded`; masked all 3 signals in `sa_mask`; locked `signal (129/130/143) > timeout (124) > outcome`; unified diagnostics into arena strings; gated `zig-clap 0.13.0` in Wave 0 with ~120 LOC fallback. |
