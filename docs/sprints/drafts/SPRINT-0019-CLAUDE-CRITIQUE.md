# Sprint 0019 Peer Critique (Claude Fable 5.2)

Scope: Intent, Gemini draft, Codex draft, governing docs, `zig/src`, and the Zig 0.17.1 stdlib at `/usr/lib/zig/std`. All stdlib claims are from source inspection; nothing was compiled. Threaded.zig line numbers marked `~` are approximate.

**Verdict:** Gemini has the right shape (in-process, `std.Io`-native, follows Intent) but contains real process-hygiene and durability bugs. Codex has the more accurate stdlib reading and the better crash-safety model, but violates the Intent in six places and is roughly three times the scope the slice needs. Synthesize from Gemini's architecture with Codex's corrections.

## 1. Zig 0.17.1 Stdlib & Compiler Accuracy

### Codec claims
- **Both are right that `Codec(T)` has no dynamic-key map.** `meta.zig` `GraphState.visit` ends in `else => fail("unsupported type")`, and objects are closed (`decode.zig:264,291,440,468` give `UnknownKey` / `DuplicateKey`).
- **Codex's refusal of `codec.Map(V)` violates Intent Target Scope 1.** Its `std.json.Scanner` adapter plus `Named(T)` slices in `config/decode.zig` creates a second decoder with separate duplicate-key and diagnostic behavior. Flat `Usage` drops the mandated `Usage.models`.
- **Gemini's `Map(V)` has a dangling-diagnostic bug.** `diag.zig` `record` copies `Segment` values, not the bytes they point to. A `.{ .field = key }` segment pointing into the decoded block dangles once `root.zig`'s `errdefer` frees that block. The key slice must point into the input bytes.
- **Gemini's ~140 LOC estimate for `Map(V)` is optimistic.** It must touch measure, construct, encode, schema, and the fuzz and adversarial suites.
- **Gemini's `build.zig.zon` `.paths` claim is wrong.** There is no `bench_compare.zig`; the actual list is `build.zig, build.zig.zon, src, tests.zig, proofs.zig, tests, experiments, fixtures, bench.zig`.
- Both drafts' `build.zig` line references (41, 54, 83, 122) are correct.

### Spawn and `PR_SET_PDEATHSIG`
- **Both are right that `SpawnOptions` has no post-fork hook** (`process.zig:383-464`). `spawnPosix` (Threaded `~15387-15556`) does no `prctl` and no signal mask or disposition reset.
- **Codex is right that `std.process.replace` is "illegal to call in a fork() child"** (`process.zig:284-327`). Its answer, a sidecar `agent-exec` binary, is valid but heavy.
- **Gemini's raw fork path is viable but under-specified in five ways:**
  1. Block all signals before `fork`, then reset dispositions and unblock in the child. Otherwise the parent's self-pipe handler can run in the child before exec and write into the shared pipe.
  2. On exec failure reported through the CLOEXEC error pipe, the parent must reap the child and close all six pipe ends.
  3. `PR_SET_PDEATHSIG` is thread-scoped: the child is signalled when the spawning thread exits, not the process. Codex states this; Gemini does not. The thread that spawns must be the one that joins.
  4. `posix.zig` has no `fork`, `execve`, `dup2`, `pipe2`, `chdir` or `close` wrappers. Use `std.os.linux.*` (`fork` 1105, `execve` 1087, `setpgid` 2625, `prctl` 3273).
  5. `@intFromEnum(linux.PR.SET_PDEATHSIG)` is not the 0.17.1 idiom. `os/linux.zig` has zero `@intFromEnum` and std uses `@backingInt` throughout (`posix.prctl` at `posix.zig:1296` does). Needs a compile check.
- **Stdlib bug that both drafts under-handle.** `processSpawnPosix` (`~15627-15656`) returns the child's exec error without closing the parent's pipe ends or reaping the child, leaving one zombie and leaked fds per failed launch. Codex flags it as "needs probe"; it is confirmed in source. Gemini's macOS path and Codex's launcher path are both exposed.
- **PDEATHSIG reaches only the direct child.** Grandchildren (for example a node shim's children) are covered only by the group kill. Neither draft says this plainly.

### Wait, kill and cancellation
- **`Child.wait` is cancelable, but cancellation destroys the handle.** `childWaitPosix` (`~15770`) runs `defer childCleanupPosix`, which closes the child's pipes and sets `child.id = null` even on `error.Canceled`, without reaping. Gemini's "`Process.wait` … does NOT kill child if canceled" is unsafe if built directly on `Child.wait`. Keep your own pid and null the `Child` pipe fields first, which Codex does.
- **`childKillPosix` signals the leader only**, then waits uncancelably. Codex is correct; both need `kill(-pgid, …)`.
- **Gemini's `terminateGroupAndReap` has a pid-reuse window** if the leader is reaped before the group kill. Codex's `waitid(WEXITED|WNOHANG|WNOWAIT)` (`linux.zig:2266`, `W.NOWAIT = 0x1000000`) fixes this by keeping the leader unreaped until the group is dead.
- **Raw `linux.*` blocking calls are not `std.Io`-cancelable.** `Syscall` is private to `Threaded.zig` (`~1389`). Codex's `poll` loop sidesteps this with its own atomic `Cancel` flag, which is a parallel cancellation system.
- **Codex's 20 ms poll loop violates Intent line 49.** `fileReadStreamingPosix` (`~10009-10064`) is cancelable on EINTR, so Gemini's claim holds and the loop is unnecessary.
- **Neither draft uses `Io.File.MultiReader`.** `std.process.run` (`process.zig:507-560`) uses it to read stdout and stderr with an `Io.Timeout`. It replaces Gemini's separate stdout and stderr tasks and all of Codex's poll loop.
- Gemini's descriptions of `Select(U)` (drain `cancel()` until null), `Group`, `swapCancelProtection` (`Io.zig:1451-1487`) and `Timeout` are accurate.
- **`io.concurrent` can fail with `ConcurrencyUnavailable`.** Gemini has no cleanup path for this after the child is spawned.

### Signals
- **Gemini's `SIGPIPE = SIG_IGN` is wrong.** `Threaded.init` (`1699-1709`) already installs a no-op handler for `SIGPIPE` and `SIGIO`. A handler resets on exec; `SIG_IGN` is inherited by Codex CLI on the macOS `std.process.spawn` path. Delete it. Codex's "preserve Threaded's handling" is correct.
- **Gemini puts `SignalTrap` in `transport/proc.zig`.** Process-global signal state belongs in the CLI only. `SA.RESETHAND` replaces the re-`sigaction` inside the handler.

### Files and locks
- **`File.tryLock` is as both describe** (`Io/File.zig:637-654`: `flock(LOCK_EX|LOCK_NB)`, `AGAIN → false`).
- **Atomic writes are as both describe** (`File/Atomic.zig`, `Dir.createFileAtomic`).
- **Gemini's directory fsync is a bug.** `dirOpenDir` (`~5474-5490`) sets `O_PATH` unless `iterate = true`, and `fsync` on an `O_PATH` fd fails with `EBADF`. Codex has this right.
- **`File.Stat` has no uid** (`Io/File.zig:58-89`). Codex's native `statx` owner check is correct. Gemini has no owner or `nlink` check.
- **I found no append-mode open in `std.Io`.** `Dir.CreateFileOptions` and `OpenFileOptions` expose no append flag (grep of `Io/Dir.zig` and `Io/File.zig`). Codex's positional append at a tracked offset under the lock is the right model; any plan text that assumes `O_APPEND` should go.

### zig-clap 0.13.0
- **Unverified by both.** The package is not in the local Zig cache, and neither draft shows a `zig fetch` hash or a compile proof. Gemini's claim that "`main` fails on 0.17.1" is unsupported. Make this a Wave-0 gate.

## 2. Simplicity vs Over-Engineering & Quirk Mimicry

**Codex**
- **Scope bloat.** 2391 lines, 5 waves, tasks A–J, 23 fixture modes, 12 crash-injection barriers, 100-cycle loops, router URL validation and a catalog-projection equality test.
- **Sidecar `agent-exec` binary.** `launcher_path` in the public `Runtime` makes every embedder ship and locate a second executable to get one `prctl`.
- **Chunked `Event`.** The inline `[4096]u8` with `chunk`, `final_chunk` and `len: u16` forces every consumer to reassemble. It also encodes as a JSON array of numbers if it ever reaches the codec (`encode.zig:85-93`).
- **Library-level `Control`.** `cancel_on_eof: ?Io.File` and the atomic `Cancel` flag put CLI policy in the library API.
- **Intent omissions.** It drops `--router`, `--api-key-env`, `--harness-args`, the `1h` timeout form, and the `supportsSteering`/`steer` seam. None of these is a simplification; each is a missed requirement.
- **Quirk risk.** The 9-row exit-code table (124/130/143/129) is shell convention, which is fine, but check that none of it copies Go or Rust behavior the Intent did not ask for.

**Gemini**
- **`BoundedEventChannel`** (`Io.Queue(Event)`, `max_bytes`, stall grace) has no consumer this sprint. Cut it.
- **Four concurrent tasks per turn** is more than needed. `MultiReader` plus one waiter is enough, and the stdin writer can run inline if the prompt is written before the read loop starts or fits within the pipe buffer.
- **`anyerror` in `TurnCallbacks`** erases the error set. Use a concrete set.
- **Tests depend on `../crates/agent-cli/tests/fixtures/codex`.** This couples Zig tests to the Rust tree. `AGENTS.md` wants reusable fixtures in one shared place; move it or copy it under `zig/fixtures`.

## 3. Three Promises

- **Promise 2, Gemini.** `EventObserver` receives a freshly allocated `Event` and "sink moves/clones it; otherwise Session frees it". Ownership is ambiguous: a double free or a leak depending on a convention the type cannot express. Fix: the event is borrowed for the callback's duration and the callee copies what it keeps.
- **Promise 1, Gemini.** A `Session` handle holding `owner.lock` across turns ties the lock's lifetime to a caller object. Codex's per-operation lease (`start`/`resume`/`close(runtime, request)`) never outlives the call and is the better shape. Keep it compatible with a future steer seam.
- **Promise 3, Gemini.** Two join gaps: the canceled-wait handle loss, and `ConcurrencyUnavailable` after spawn. Either one returns with a live child and unjoined tasks.
- **Promise 3, Codex.** One supervisor is easy to join. But a shared `*const Cancel` atomic is shared state rather than a value, and it runs alongside `Future.cancel`.
- **Teardown protocol both should adopt:**
  1. Cancel the readers and the waiter. The leader stays unreaped, so the pgid stays pinned.
  2. `kill(-pgid, TERM)`.
  3. `Select(wait, sleep grace)`.
  4. `kill(-pgid, KILL)`.
  5. Final wait under `swapCancelProtection(.blocked)`.
  6. Return.

## 4. Crash-Safety, Store, Rollout and Wire Protocol

- **Checkpoint before dispatch.** Both write `running` before spawn. A crash between checkpoint and spawn leaves `running` with no child. Codex's recovery table handles it; Gemini blocks until manual action. Adopt the table, trimmed.
- **Codex's `turn_intent` event** persists the prompt and adds a second fsync per turn. The `running` checkpoint already carries intent. Drop it unless a recovery row needs it, and do not persist prompts by default.
- **Outcome before continuation.** Gemini's promotion of a failed final checkpoint to `uncertain`, and of `.failed` with a known thread id to `uncertain`, are both correct and should be kept.
- **Close and archive.** Gemini's single `closed` bool cannot represent a failed `codex archive`. Codex's `Lifecycle{open, closing, closed}` makes it retryable.
- **Lock file.** Neither draft says what happens when `owner.lock` sits on a filesystem that returns `FileLocksUnsupported`. Fail closed with a typed error.
- **Rollout verification.** Comparing `(size, mtime)` is granularity-sensitive. Prefer size growth or existence plus the thread id.
- **`--access`.** Both agree that omitting it on resume emits no sandbox flags. Add an explicit test that a fresh default and a resumed omission differ.
- **`--output-schema`.** Gemini's temp file inside the session directory is fine, but it needs cleanup on every exit path and exclusion from recovery scans.
- **JSONL.** Codex's fragmented and partial-final-line tests are necessary; Gemini has no equivalent. Both need a maximum line length with a typed failure.
- **OSC 7501.** The drafts disagree: Gemini has `program_status=<state>` terminated by BEL, Codex has `state=working:app=agent` terminated by ST. This is an Intent open question and must be decided by the human, not by synthesis.
- **Usage math.** With Codex's flat `Usage`, per-model accounting is impossible. Keep the map.

## 5. Synthesis Recommendations

### Adopt from Gemini
- `codec.Map(V)` per Intent, with the diagnostic fix.
- An in-process Linux fork path with the `getppid` race guard, and no sidecar binary.
- `std.Io`-cancelable blocking reads, with no poll loop.
- A self-pipe signal trap that triggers Io cancel, moved to the CLI.
- The `Select.cancel()` drain loop.
- `Io.Timeout` in the request, with s/m/h parsing.
- The `ErrorDetail` out-parameter.
- The `uncertain` promotions.
- The steer seam.
- The 3-wave plan size.

### Adopt from Codex
- `waitid(WNOWAIT)` and leader-unreaped group teardown.
- Own pid copy and nulled `Child` pipe fields.
- `iterate = true` for directory fsync.
- `statx` owner and `nlink` checks.
- The spawn exec-error leak workaround (now confirmed).
- The spawning-thread-lifetime rule.
- No SIGPIPE override.
- Signals only in the CLI.
- The `closing` lifecycle.
- The per-operation lease.
- No env sniffing in the library.
- The typed `Failure` enum.
- Fixed-size ids.
- Positional append under the lock.
- The recovery table.
- Partial-line JSONL tests.
- Absolute deadlines.

### Fix / Simplify Before Synthesis
1. **Wave-0 gates.** `zig fetch` zig-clap 0.13.0 plus a compile smoke; a compile check of the fork/prctl snippet using `@backingInt`; a probe test for the exec-failure leak.
2. **Readers.** Replace both reader designs with `MultiReader` plus one waiter.
3. **Cancellation.** One mechanism only, `std.Io`. Delete `Cancel`, `cancel_on_eof` and the 20 ms poll.
4. **Events.** Borrowed for the callback, with no chunking and no channel.
5. **CLI surface.** Restore the Intent items Codex dropped: three flags, `1h`, `Usage.models`, the steer seam.
6. **Tests.** Cut to the Intent's fixture modes plus about four crash barriers: before the checkpoint, after the checkpoint, after spawn, before the final checkpoint.
7. **Open decisions for the human.** OSC 7501 payload and terminator, and the interrupt signal.
8. **Fixture location.** Put the fake `codex` in a shared or Zig-owned path.
