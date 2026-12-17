# Sprint 0019 Peer Critique (Gemini)

Critiqued drafts:
- `docs/sprints/drafts/SPRINT-0019-CLAUDE-DRAFT.md`
- `docs/sprints/drafts/SPRINT-0019-CODEX-DRAFT.md`

Verified against:
- `docs/sprints/drafts/SPRINT-0019-INTENT.md`, `AGENTS.md`, `docs/chapters/CHAPTER-0002-headless-zig-harness.md`, `zig/docs/architecture-and-libraries.md`, `zig/README.md`
- Landed codec (`zig/src/{root,meta,cursor,decode,workspace}.zig`) and `zig/build.zig`
- Installed Zig `0.17.1` stdlib (`/usr/lib/zig/std/{Io.zig,Io/Threaded.zig,Io/File.zig,Io/File/Atomic.zig,Io/File/MultiReader.zig,process/Child.zig}`)
- Product & wire evidence (`docs/rust-index/sources/{configuration,sessions,cli,codex-exec}.md`, `crates/agent-harness/src/codex_exec.rs`, `crates/agent-cli/tests/fixtures/{codex,cli/starter-config.json}`, `crates/agent-harness/catalog/go-catalog.json`, local `codex-cli 0.177.3`)

---

## Executive Verdict

The two drafts fail in almost exact mirror image:

- **Claude's draft** is crisp, well-scoped, and respects `AGENTS.md` simplicity, **but contains multiple concrete Zig 0.17.1 / codec / wire-protocol / crash-safety bugs** that will crash, hang, or violate product invariants at implementation time (broken Pass-2 `skipValue`, `O_PATH` directory `fsync` panic, 20-minute `MultiReader` hang on `retained-output`, missing `approval_policy=never` on `full` access, missing model catalog for `sol`/`opus`/`fable`, unsafe post-spawn `canceled_before_accept` → `idle`, destructive `close`).
- **Codex's draft** is exceptionally thorough on Zig 0.17.1 stdlib subtleties, crash-safety semantics, and the Codex CLI wire contract, **but severely over-engineers the architecture** and contradicts both `AGENTS.md` and `SPRINT-0019-INTENT.md` in key places (a second `agent-exec` binary that still inherits a real Zig 0.17.1 `spawnPosix` leak bug, a forbidden 20 ms `poll()` loop, skipping `codec.Map(V)` in favor of a parallel scanner, 4 KiB stack-copied chunked `Event` structs, and 12 external crash barriers).

**Bottom line:** Take **Claude's module compactness, `codec.Map(V)`, direct Linux `fork+prctl+execve`, `Session` handle, and `Fold` state machine**, and pair them with **Codex's verified crash-safety rules, `Catalog`, Codex CLI wire contract, `openDir(.{ .iterate = true })`, `waitid(WNOWAIT)` group teardown, `closing`/`closed` lifecycle, and verified OSC 7501 format** — while fixing the specific bugs both drafts share or missed.

---

## 1. Zig 0.17.1 API & Stdlib Accuracy

### 1.1 Claude Draft — Verified Bugs & Inaccuracies

1. **`.unknown_keys = .ignore` via `cursor.skipValue` fails immediately on Pass 2 AND silently accepts invalid JSON (§2.2).**
   - **Hard crash/failure on Pass 2:** In `zig/src/root.zig:94-98` and `zig/src/workspace.zig:199`, `ConstructCtx.probe_remaining` defaults to **`0`**. Calling `cursor.skipValue(ctx, remaining_depth)` inside `decodeStructBody` on Pass 2 calls `ctx.spendProbe(...)`, which immediately returns **`error.ProbeLimit`** on the very first unknown key.
   - **Malformed JSON bypass:** In `zig/src/cursor.zig:435-487`, `skipValue` was designed solely as a fast speculative union-discriminator probe (where the full value is re-validated after arm selection). It calls `stringBoundary()` (no UTF-8, control-character, or escape validation), `skipScalarToken()` (accepts garbage bare tokens like `truexyz` or `1..2`), and only balances `{}`/`[]` (accepts `[1, 2,,, ???]` and duplicate keys inside skipped objects). Repurposing it for `.unknown_keys = .ignore` breaks `Codec(T)`'s strict RFC 8259 guarantees.
2. **Missed `Codec(T)` workspace constraints for `codec.Map(V)` (§2.2, §2.3).**
   - A `Map(V)` without `max_items` has `Bounds.unbounded`. Calling `Codec(config.File).decode(...)` will **`@compileError("requires an expandable workspace; use decodeWithWorkspace")`** (`zig/src/root.zig:40-41`). Claude never mentions `decodeWithWorkspace` / `ExpandableWorkspace`, nor that `zig/src/meta.zig:206` currently rejects `max_items` on non-slices, nor that Pass 1 cannot detect duplicate escaped map keys (`"reviewer"` vs `"\u0072eviewer"`) without decoded key storage (duplicate detection must happen in Pass 2 after delivering keys into the text bucket).
3. **Directory `fsync` panics with `EBADF` (`errnoBug`) on Linux (§2.4, §4.1).**
   - Verified in `/usr/lib/zig/std/Io/Threaded.zig:5488-5489`: `dir.openDir(io, path, .{})` defaults to `.iterate = false`, which sets **`O_PATH`** on Linux.
   - Calling `Io.File{ .handle = dir.handle, ... }.sync(io)` invokes `fileSyncPosix` (`Io/Threaded.zig:8928-8937`), where `fsync()` on an `O_PATH` fd fails with `EBADF`, which Zig maps to **`.BADF => return errnoBug(err)`** (a panic/unreachable!).
   - Codex correctly caught this (must open syncable dirs with `.iterate = true`); Claude deferred checking it in §4.1.
4. **`MultiReader.fill` hangs for the full turn timeout (default 20 min) on `retained-output` (§2.7, §6.4).**
   - Verified in `/usr/lib/zig/std/Io/File/MultiReader.zig:202-233`: `fill` returns `error.EndOfStream` only when **all** streams hit EOF.
   - When Codex finishes (`turn.completed` + leader exits 0) while a background grandchild holds stdout or stderr open (`crates/agent-cli/tests/fixtures/codex:86-90`), `mr.fill(64 KiB, req.deadline)` blocks until `req.deadline` expires (**20 minutes by default**), then hits `error.Timeout` and kills the group. That breaks bounded post-exit drain (5s) and kills legitimate detached background services after a normal turn.
5. **Raw `fork` + `execve` sketch misses three mandatory POSIX safeguards (§2.5, §6.20).**
   - *FD collision during `dup2` ×3:* If `agent` was launched with fd 0/1/2 closed, `pipe2` or `input.txt` can land on 0/1/2; naive `dup2` ×3 clobbers a pipe or `err_pipe[1]` before use. Colliding fds must be relocated to `>= 3` (`fcntl(F_DUPFD_CLOEXEC, 3)`) first.
   - *Signal hygiene in child:* Zig's `Io.Threaded` installs `doNothingSignalHandler` on `SIGIO` and `SIGPIPE` (`Io/Threaded.zig:1707-1708`), and the CLI installs handlers on `INT`/`TERM`/`HUP`. Reset `SIGPIPE` to `SIG_DFL` and unblock `INT`/`TERM`/`HUP`/`PIPE` in the child (and mask signals across `fork` or handle `fork`-to-`execve` window cleanly so a signal cannot invoke the parent's `Io.Event` handler in the child).
   - *Reap on `err_pipe` failure:* If the child writes an errno to `err_pipe` and exits 127, the parent **must** close parent pipe ends and `wait4(pid, &status, 0, null)` to avoid leaking zombies/fds.
   - *Note on §6.20:* Claude's concern that adding `dusty` (`link_libc = true`) later invalidates raw `fork` is overstated — raw Linux syscalls (`dup2`, `setpgid`, `prctl`, `getppid`, `chdir`, `execve`, `write`, `exit_group`) do not touch libc locks/heap and remain async-signal-safe even with `link_libc = true` (this is exactly how Zig's own `Io/Threaded.zig:spawnPosix` works).
6. **CLI `main` returning `!void` (§2.8) and `SA.RESETHAND` cross-signal gap (§2.8).**
   - Returning `!void` prints a Zig error return trace instead of clean exit codes (`0/1/2/3/4/124/128+sig`). `pub fn main(init: std.process.Init) u8` (as Codex uses, verified in `std/start.zig`) is strictly better.
   - `SA.RESETHAND` only resets the *single* signal delivered: `SIGINT` followed by `SIGTERM` won't immediately fatal-kill unless the handler (or first-signal handling) restores `SIG_DFL` for all three (`SIGINT`, `SIGTERM`, `SIGHUP`).
   - Also: `Io.Event.set(io)` *is* async-signal-safe on Linux `Io.Threaded` (`Io/Threaded.zig:1159` calls raw `linux.futex_3arg(.WAKE)` because `use_parking_futex` is `false` on Linux/macOS), **but** coupling a global signal handler to `Io` vtable dispatch is unnecessary when a nonblocking self-pipe `write(wake_fd, &.{sig}, 1)` is 100% POSIX async-signal-safe, backend-independent, and wakes `poll()` directly.

### 1.2 Codex Draft — Verified Bugs & Inaccuracies

1. **`std.process.spawn` inherits a real Zig 0.17.1 stdlib zombie + FD leak bug (§2.6, §4.2 #7).**
   - Verified in `/usr/lib/zig/std/Io/Threaded.zig:15627-15656`: when `execvpe` fails inside `spawnPosix`, `processSpawnPosix` returns `child_err` immediately **without closing `spawned.stdin/stdout/stderr` and without calling `waitpid` on `spawned.pid`**.
   - Codex itself spotted this in §4.2 #7, yet still built `transport/proc.zig` on `std.process.spawn`! Consequently, Codex's own leak test (§7.5: 100 failed launch attempts, zero zombies/fds) will **fail** whenever `agent-exec` fails to spawn.
2. **Forbidden 20 ms `poll()` loop (§2.6).**
   - `SPRINT-0019-INTENT.md` explicitly forbids 20 ms polling loops where event-driven wakeup works. Codex ticks `poll()` every 20 ms solely to poll `Cancel.isRequested()`. Adding a 1-byte wake pipe (or Linux `eventfd`) to the `poll()` set gives instant 0 ms cancellation wakeup with zero idle CPU wakeups.
3. **`--timeout` omits `"h"` in BOTH drafts (Claude §2.3, Codex §2.4).**
   - `SPRINT-0019-INTENT.md` Target Scope #2 explicitly specifies `300`, `300s`, `20m`, `1h`. Both drafts only accept `s` and `m` and reject `1h`.
4. **Skipping `codec.Map(V)` violates Sprint 0019 scope (§2.4).**
   - `SPRINT-0019-INTENT.md` Target Scope #1 explicitly schedules `codec.Map(V)` in `Codec(T)` (used by `~/.agent/config.json` now and `Usage.models` / `z-kit` later). Codex leaves `codec` untouched and duplicates JSON object framing + escaped-key duplicate detection inside `config/decode.zig` using `std.json.Scanner`.

---

## 2. Simplicity vs Over-Engineering (`AGENTS.md`)

### Codex Draft — Major Over-Engineering Flags

1. **`agent-exec` separate helper binary (`transport/linux_exec.zig`, §2.2, §2.6):**
   - Ships a **second executable** just to run `prctl(PR_SET_PDEATHSIG)` + `getppid()` before `execve`.
   - Pollutes the public library API with `Runtime.launcher_path: ?[]const u8`, breaks zero-setup `@import("agent")` library embedding (downstream Zig consumers must build, install, and locate `agent-exec`), adds `LauncherUnavailable` failure modes, doubles `execve` cost on every turn and `archive` call, and **still requires writing `transport/posix.zig`** with raw Linux `waitid`, `poll`, `fcntl`, `kill`, and `sigaction`.
   - Direct ~140 LOC Linux `fork+setpgid+prctl+getppid+execve` inside `transport/proc.zig` is strictly simpler, faster, avoids Zig's `spawnPosix` leak bug, and keeps one binary.
2. **4 KiB stack-copied chunked `Event` struct (`bytes: [4096]u8`, §2.7):**
   - Copies 4.1 KiB on the stack for *every* event (including 0-byte `turn_started`) and forces every observer to implement a multi-chunk reassembly state machine (`chunk`, `final_chunk`, UTF-8 boundary splitting).
   - A small tagged union `Event` (borrowed slice during synchronous callback + `event.dupe(allocator)` if the caller wants to retain it) honors "communicate by value" with zero chunking complexity and 100× less stack traffic.
3. **Excessive file/process/test ceremony (§2.1, §2.5, §7.4):**
   - 20+ source files, 3 extra test helper binaries (`process_tree`, `lock_holder`, `fake_codex`), a 12-barrier external-SIGKILL crash-injection harness (`after_lease` … `during_archive`), and manual `File.writePositionalAll` offset tracking for `events.jsonl` (when `O_APPEND` or sequential writes under exclusive `owner.lock` are simpler and safer against partial-write offset drift).
   - Keep `store.zig` concise (1–2 files), trim external crash tests to 2–3 high-signal SIGKILL subprocess tests plus deterministic in-process fault injection.

### Claude Draft — Under-Engineering / Oversimplification Flags

1. **Omitting `catalog.zig` (§2.3):** Replacing `crates/agent-harness/catalog/go-catalog.json` with a prefix table breaks the starter config (`"sol"`, `"opus"`, `"fable"`, `"deepseek-flash"`) against real `codex` CLI, which rejects `"sol"` and requires `"gpt-6.2-sol"`.
2. **Using `input.txt` on disk instead of a stdin pipe (§2.5, §6.3):** Avoids pipe deadlock at the cost of persisting sensitive prompts to disk (surviving crashes) and failing to exercise the `retained-input` pipe fixture (`crates/agent-cli/tests/fixtures/codex:40-46`). A single nonblocking `poll()` loop handles stdin+stdout+stderr simultaneously in ~40 extra LOC with zero prompt files on disk.
3. **Dropping `CloseReport` / `closing` state and deleting the session dir on `close` (§2.4, §2.7):** Loses history, breaks retryable close, cannot report `release_confirmed`, and introduces a POSIX `flock` unlink race if another caller opens the same path while `owner.lock` is being deleted.

---

## 3. Three Promises: Ownership, Lifetimes & Concurrency

1. **Allocate by lifetime:**
   - **Claude's `Session.turn(s, arena, req)`** cleanly gives per-turn `Outcome` slices the caller's arena lifetime while keeping session metadata in a session arena.
   - **Codex's `Report { ..., arena: ArenaAllocator, pub fn deinit(*Report) }`** is also clean (great for standalone `Session.start/resume`), **but** note a subtle Zig pitfall: `Report` embeds `ArenaAllocator` by value (`arena`), so returning `Report` by value is safe only if nothing holds pointers to `report.arena` itself (slices point to heap-allocated arena nodes, which survive moves, so this is actually valid in Zig — just make sure `Report` never stores `arena.allocator()` inside itself).
   - **Both:** Verify large-line scratch reclamation (`32 MiB` max line): a `reset(.free_all)` or `.retain_with_limit(64 * 1024)` after processing an oversized JSONL line prevents permanently retaining 32 MiB across turns.
2. **Communicate by value:**
   - **Claude's `Sink`** borrows the line buffer during the sync callback and provides `Event.dupe(arena)`. Make sure `SPRINT-0019` tests explicitly verify that `Event.dupe` survives buffer overwrite and turn teardown (matching `zig/README.md#three-promises`).
   - **Codex's `Event`** over-corrects with `[4096]u8` inline chunks (see §2 above).
3. **Join before returning & cancellation:**
   - **Claude's `Io.Select` + `io.concurrent` in `cli/main.zig` (§2.8):** If `--cancel-on-stdin-eof` spawns a blocking stdin reader task, confirm that `future.cancel(io)` actually interrupts a blocking `read` on a pipe in Zig 0.17.1 (it sends `SIGIO` under `Io.Threaded`), **AND** that `main` awaits BOTH the turn future and the stdin watcher before returning on every path. Even simpler: multiplex stdin-EOF directly inside `transport/proc.zig`'s `poll()` loop (as Codex does) — **zero extra concurrency tasks, zero thread-cancel races, guaranteed join by construction!**
   - **PID-reuse race in Claude's `terminate` (§2.5):** Claude's `reapBy` calls `wait4(WNOHANG)` (consuming the leader's PID) and *then* calls `posix.kill(-pid, .KILL)` afterward to sweep stragglers. **Once `wait4` reaps `pid`, the kernel is free to recycle `pid`!** Calling `kill(-pid, .KILL)` *after* reaping the leader is a classic POSIX PID-reuse hazard. Codex (§2.6) solves this properly using **`waitid(P.PID, pid, &info, W.EXITED | W.NOHANG | W.NOWAIT)`**: observe exit without releasing the PID, finish group `kill(-pid, ...)` / bounded drain, and do one final consuming `wait4` only after all group signaling is finished!
   - **PDEATHSIG thread-affinity (both drafts got this right!):** Both correctly note Linux `PR_SET_PDEATHSIG` triggers when the *spawning thread* exits, so spawn and reap must execute on the same thread/task (never split across an `Io.Threaded` worker pool thread that might exit before reap).

---

## 4. Missing Edge Cases, Crash-Safety Holes & Codex Wire-Protocol Gaps

| Area | Claude Draft | Codex Draft | Required Fix / Verdict |
| --- | --- | --- | --- |
| **Codex `full` access `-c approval_policy=never`** | **BUG:** omits `approval_policy=never` on `full` (§2.6). Real `codex` can block on interactive approval. | **Correct:** emits `-c approval_policy=never` whenever `access != null` (matches `codex_exec.rs:188-190`). | Adopt Codex. |
| **Codex `--resume` access omission** | **BUG:** implies `--sandbox` is always passed from `route.access`. | **Correct:** omits `--sandbox` and `approval_policy` on resume unless `--access` explicitly overridden. | Adopt Codex. |
| **Codex `exec resume` `-s`/`-C` placement** | Correctly flags as top live-smoke risk (§6.1; verified in `codex-cli 0.177.3` help: `resume` itself omits `-s`/`-C`, which live on parent `exec`). | Places before `resume` matching `codex_exec.rs:170-210`. | Keep placement + verify in live smoke test (Claude §7.4 #5). |
| **Offline model catalog (`sol` → `gpt-6.2-sol`)** | **BUG:** prefix table only — starter config fails against real `codex`. | **Correct:** uses `crates/agent-harness/catalog/go-catalog.json`. | Adopt Codex. |
| **Post-spawn / pre-`turn.started` cancellation** | **UNSAFE:** returns `failed{canceled_before_accept}` → `idle`, allowing replay of an assignment Codex may already have sent! | **Correct:** failure to observe `turn.started` does not prove non-delivery; post-exec ambiguity → `uncertain`. | Adopt Codex. |
| **Malformed structured output (`--output-schema`)** | **BUG:** classifies as `uncertain{protocol_invalid}` (blocks resume) and takes `<file>` instead of inline JSON. | **Correct:** inline JSON `--output-schema`, distinct `.invalid_output` outcome (exit 4) keeping session resumable (`idle`). | Adopt Codex. |
| **Rollout verification on resume** | **BUG:** `rolloutPresent` only checks existence (always true on turn 2!). | **Correct:** snapshots `(size, mtime)` before resume and verifies creation or mutation after completion. | Adopt Codex. |
| **`close` lifecycle & history retention** | **BUG:** deletes session dir (flock unlink race + loses history + no `release_confirmed` + breaks retry). | **Correct:** `closing` → `closed`, retains history, retryable, returns `CloseReport { closed, release_confirmed, already_closed }`, handles deleted workdir. | Adopt Codex. |
| **CLI flags on `--resume` & deferred flags** | Rejects `--provider`/`--model`/`--effort` on resume; omits `--router`/`--api-key-env`/`--harness-args`. | Allows `--provider`/`--model`/`--effort`/`--workdir` as assertions on resume; rejects fresh-only `--role`/`--router`. | Adopt Codex + accept `--router`/`--api-key-env`/`--harness-args` for pre-launch validation/`--explain` per Intent #6. |
| **`--timeout` `"1h"` support** | **Missing `"h"`**. | **Missing `"h"`**. | Fix both: support `s`, `m`, `h`, or bare integer seconds. |
| **OSC 7501 exact Rex wire format** | Hand-waves to `architecture-and-libraries.md` (which has no wire format). | **Verified** against Superlogical Rex Program Status Protocol: `\x1b]7501;state=<working\|done\|error\|idle>:app=agent\x1b\\`. | Adopt Codex (resolves Intent Open Question #1). |
| **Usage fields (`cache_write`, `cost_usd`)** | Omits `cache_write` and `cost_usd`. | Includes all optional token/cost fields (`input_tokens`, `output_tokens`, `reasoning_tokens`, `cache_read_tokens`, `cache_write_tokens`, `cost_usd`). | Adopt Codex's `Usage` struct (plus optional `models` map when multi-model arrives). |

---

## 5. Concrete Recommendations for Round 3 Synthesis

1. **Codec (`zig/src/codec/`):**
   - **Take Claude's `codec.Map(V)`** (insertion-order slice of `{ key, value }` entries in the single result block, `max_items` support in `meta.zig`, `additionalProperties` in `schema.zig`, Pass-2 duplicate-key detection after JSON unescaping, decoded via `decodeWithWorkspace` + `ExpandableWorkspace`). Run `just zig-bench-compare` to confirm zero regression on the struct fast path.
   - **Drop Claude's `.unknown_keys = .ignore` (`skipValue`) AND drop Codex's `config/decode.zig` scanner bypass.** Keep `Codec(T)` strictly closed-object for config, store, explain, and typed turns; decode Codex's open-ended wire JSONL in `providers/codex_jsonl.zig` using `std.json.Scanner` / `std.json.Value` inside a bounded per-line scratch arena (with duplicate-key rejection).
2. **Config & Catalog (`zig/src/config.zig`, `zig/src/catalog.zig`):**
   - **Take Codex's catalog + validation + `--explain` JSON contract** (`go-catalog.json`-backed resolution so `sol` → `gpt-6.2-sol`, optional `Router.apiKeyEnv` with semantic validation, `tools.allow`/`deny` checks, `compaction` defaults, `sources` + `capabilities` in `--explain`).
   - **Fix `--timeout`** to support integer seconds plus `s`, `m`, and `h` (`300`, `300s`, `20m`, `1h`).
   - **Verify starter config** round-trips through `Codec(config.File)` and publish via `createFileAtomic(.{ .permissions = .fromMode(0o600), .replace = false })` + `sync` + `link` + dir `fsync`.
3. **Store (`zig/src/store.zig`):**
   - **Take Claude's compact single-file structure** + **Codex's durability & lifecycle semantics**:
     - Open all syncable directories with **`.iterate = true`** on Linux (avoiding the `O_PATH` `fsync` `EBADF` panic).
     - Store `Lifecycle` (`open | closing | closed`) + `TurnState` (`idle | running | uncertain`) in `session.json`; keep `events.jsonl` and `session.json` on `close` (never unlink `owner.lock`); return `CloseReport { closed, release_confirmed, already_closed }`.
     - Append `events.jsonl` sequentially under `owner.lock` (drop Codex's manual `writePositionalAll` offset tracking).
4. **Process Supervision (`zig/src/transport/proc.zig`):**
   - **Take Claude's direct Linux `fork+setpgid+prctl+getppid+execve`** (~140 LOC; **drop Codex's `agent-exec` binary and `launcher_path`**), adding: (a) FD-collision-safe `dup2`, (b) child signal reset (`SIGPIPE` → `SIG_DFL`, unmask `INT`/`TERM`/`HUP`/`PIPE`), (c) parent pipe cleanup + `wait4` reap on `err_pipe` failure. Keep `std.process.spawn(.{ .pgid = 0 })` as the macOS fallback.
   - **Take Codex's nonblocking `poll()` readiness loop + `waitid(WNOWAIT)` group teardown** (fixing Claude's 20-minute `MultiReader` `retained-output` hang, removing Claude's `input.txt` on-disk prompt file, and fixing Claude's post-reap `kill(-pid)` PID-reuse race), **but replace Codex's 20 ms poll timeout with a 1-byte nonblocking wake pipe (`eventfd`/pipe)** written on cancellation or signal. This gives 0 ms wakeup, zero polling, no extra worker threads, and clean `--cancel-on-stdin-eof` multiplexing in one loop.
5. **Session API & Codex Provider (`zig/src/session.zig`, `zig/src/providers/codex_cli.zig`):**
   - **Take Claude's `Session` handle struct** (`start`, `resume`, `turn`, `close`, `deinit`, plus explicit `supportsSteering()`/`steer()` seam) and **pure `Fold` state machine** + **borrowed-slice `Event` with `Event.dupe(allocator)`** (drop Codex's `[4096]u8` chunked `Event`).
   - **Take Codex's settlement & Codex CLI wire rules:** `-c approval_policy=never` for all 3 access modes including `full`; omit sandbox/approval on plain resume; pre/post `(size, mtime)` rollout verification; neutral workdir fallback on `codex archive`; strict post-exec uncertainty (never replay post-spawn cancels); distinct `.invalid_output` outcome keeping the session resumable.
6. **CLI & Rex Seam (`zig/src/cli/`):**
   - **Take Codex's `main(init: std.process.Init) u8`**, exit code table (`0/1/2/3/4/124/128+sig`), inline JSON `--output-schema`, `--resume` flag assertions, and verified OSC 7501 Rex sequences (`\x1b]7501;state=<state>:app=agent\x1b\\`).
   - **Signal handler:** atomic signal store + 1-byte write to the nonblocking `wake_fd` + restore `SIG_DFL` for **all three** (`SIGINT`, `SIGTERM`, `SIGHUP`) on the first signal.
   - **Task plan & tests:** Use Claude's lean 9-task DAG (T0–T8) with Codex's thorough fake-Codex fixture scenarios (`retained-input`, `retained-output`, `unchanged-rollout`, `invalid-answer`, `stderr-flood`, `archive-failure`, `env-probe`), trimming Codex's 12 external crash barriers down to targeted in-process fault injection + 2–3 real SIGKILL subprocess tests.
