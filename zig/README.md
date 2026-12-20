# Agent Harness in Zig

[CHAPTER-0002](../docs/chapters/CHAPTER-0002-headless-zig-harness.md) defines the `AgentHarness`, `EventStream`, `SessionStore`, `Workflow`, `agent` CLI, provider routes, embedded Pi runtime, Phase 1 Rex remote execution, and compiled sprint planner for Zig 0.17.1 (the leading "tip" implementation). The [architecture and library alignment plan](docs/architecture-and-libraries.md) records our pure-Zig zero-libc dependency stack and component boundaries, and [workflow-and-rex.md](docs/workflow-and-rex.md) specifies the `Workflow` API and Rex Phase 1 contract (with empirical preview observations in [rex-api-rev41-notes.md](docs/rex-api-rev41-notes.md)). The [feature grid](../README.md#implementations-and-features) tracks what is available today.

## Typed JSON answers

Typed JSON decoding, encoding, struct-shape validation, and JSON Schema generation are provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) (imported internally as `@import("codec")` and re-exported as `agent.codec`). `Codec(T)` owns typed struct-shape validation in Zig — we do **not** validate typed Zig structs through a third-party JSON Schema validator. Its public API has five operations (`decode`, `decodeWithWorkspace`, `encode`, `encodeWithOptions`, `writeSchema`) using a caller-supplied `result_allocator: std.mem.Allocator`, input bytes, and `*std.Io.Writer` sinks:

```zig
const codec = @import("codec");
const Answer = struct { ok: bool, note: ?[]const u8 };
const C = codec.Codec(Answer);
try C.writeSchema(schema_writer, .{});
const answer = try C.decode(result_allocator, input, null);
try C.encode(answer_writer, answer);
```

By default, `C.encode` validates every string as well-formed RFC 3629 UTF-8 (`error.InvalidText` on invalid sequences). When encoding strings that are already guaranteed to be valid UTF-8 — for example, values just decoded by this codec or validated at ingestion — you can skip redundant UTF-8 re-validation with `codec.EncodeOptions` (`validate_utf8: bool = true` by default):

```zig
try C.encodeWithOptions(answer_writer, answer, .{ .validate_utf8 = false });
```

With `.validate_utf8 = false`, control characters `< 0x20`, `"`, and `\` are still strictly escaped, and `error.NonFinite` and `error.DepthLimit` remain strictly enforced. Never set `.validate_utf8 = false` on untrusted or arbitrary byte slices.

Pass `null` explicitly for no diagnostics. To capture a rejection, initialize `var d: codec.Diagnostic = .{ .storage = &segments };` with a writable array of `codec.Segment` and pass `&d`. Only a `WireError` writes the reason, 0-based byte offset, path prefix, and full depth. Success and all `ResourceError`s (`OutOfMemory`, `PlanFull`, `DepthLimit`, `ProbeLimit`, `SizeOverflow`, `Inconsistent`) leave both the diagnostic and its storage slice untouched.

The input stays immutable until decode returns. Returned slices live in a single exact aligned block from `result_allocator` (zero allocations for fixed shapes and zero-byte results; `errdefer` reclaims the single block on pass-2 wire errors, which also rewinds `ArenaAllocator` and `FixedBufferAllocator`).

Objects are closed. Tagged unions encode the discriminator first and remaining payload fields in Zig declaration order. Recursive types are supported via `decodeWithWorkspace` with `ExpandableWorkspace`, emitting `$defs`/`$ref` in schemas. A nullable field like `note` above still requires its key unless the struct declares `pub const json_schema = .{ .fields = .{ .note = .{ .required = false } } };` (or `.require_nullable_fields = false`).

For the codec implementation, full API reference, tests, fuzzing, and cross-platform benchmarks (Linux x86_64 and Apple Silicon), see [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) and its [benchmark report](https://github.com/tylergannon/json.zig/blob/main/docs/benchmarks.md).

## Workflows

Write a sequential workflow as a Zig function over `agent.Workflow(Driver)`. The [two-turn example](examples/workflow_demo.zig) calls `session.prompt` for prose and `session.generate` for a typed answer on the same conversation. Run it from `zig/` with `zig build workflow-demo -- --mode tape` for offline rehearsal or `--mode live` for a real Codex CLI session. `RecordDriver` can wrap either driver to capture requests and outcomes.

Give each run a fresh evidence directory. The demo replaces only its default cache journal. An existing `run.jsonl` in a supplied `--evidence-dir` fails with `PathAlreadyExists`. Follow the journal with `tail -f` during a turn.

Use `defer scope.end()` for child scopes and `defer run.deinit()` for the run. Answers and turn details default to the active scope’s arena. Pass `.result_alloc` for data that must survive scope exit. Only eligible wire rejections get a repair prompt, with three attempts total by default. See the [workflow contracts](docs/workflow-and-rex.md) for cleanup, uncertainty and planned PR 3 work (`fanOut`, `cmd` and `check`).

## Per-turn access

Zig resolves `--access` (`full`, `workspace`, or `read-only`) identically on every invocation — fresh, resume, or fork — from explicit `--access`, then `--role`, then `"access"` in `~/.agent/config.json`, then built-in `full`. Sessions never store or enforce an access policy across turns: `session.json` (`SESSION_RECORD_VERSION = 2`) carries no `access` field, `AgentHarness.runTurn` / `runTurnTyped` require an explicit `access` field on `HarnessTurnRequest` (with no `.full` default), and `SessionStore` forwards each turn's resolved access explicitly.

On Codex CLI ([`src/providers/codex_cli.zig`](src/providers/codex_cli.zig)), `codex exec ... resume` does not inherit `sandbox_policy` from the rollout and silently drops to `read-only` if `--sandbox` is omitted. Zig therefore maps the turn’s resolved access (`full` → `danger-full-access`, `workspace` → `workspace-write`, `read-only` → `read-only`) and passes `--sandbox <mode>` explicitly before `resume` on every invocation.

## Development on Bob

Use Bob’s native `x86_64-linux` environment for Zig development, including edits, builds, tests and performance measurements. We [pin stable Zig 0.17.1](.zigversion). Update the compiler and the matching Mission Control references together when we choose a new release.

Run these recipes from the repository root. Each checks the active compiler against the pin.

- `just zig-watch` runs [incremental builds](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation) and Debug tests after each save. Keep the same process running while editing so the compiler can reuse its in-memory state. Stop it with Ctrl-C before removing the worktree.
- `just zig-check` runs all Zig harness test suites in both `Debug` and `ReleaseSafe`.

These checks need no external checkout, credentials or network once dependencies are cached.

Keep Bob’s global Zig cache across worktrees. Each checkout has its own `zig/.zig-cache`. For an isolated clean check, point `ZIG_LOCAL_CACHE_DIR` and `ZIG_GLOBAL_CACHE_DIR` at fresh directories for that invocation.

## Before each feature

Start with a question the design has to answer. For example, who owns a provider event after the reader reuses its buffer?

1. Use the [token-cache skill](../.agents/skills/token-cache/SKILL.md) in the checkout connected to Agent Harness’s Mission Control project. If a linked worktree lacks the local pointer, use the main checkout’s `.agents/token-cache.local.json`. Follow the index README to a task, then a leaf, then the cited source lines.
2. Look for a worked example with the same constraints. Check the relevant API against the pinned Zig source and tests. Older projects, development builds and proposals can illustrate good designs even when their APIs differ.
3. In the design discussion or PR, cite the example by revision, file and lines. Explain what you’ll adopt or change and why. If nothing fits, say where you looked and reason from the promises below. A missing example needn’t block the work.

For instance, [Andrew Kelley’s queue example](https://codeberg.org/andrewrk/async-io-examples/src/commit/3b2e8ec165172e9115ee23383481df7d3caf0ff5/example9.zig#L6-L34) passes a slice backed by a string literal. That works for the example. A slice into a reusable network buffer has a shorter lifetime. Before letting the reader overwrite it, copy the bytes into storage the receiver owns or hand off the buffer itself.

Use Mission Control’s **Sources** page to add useful missing references and **Update index** to make them discoverable.

## Architecture rules

Every Zig module in `agent-harness/zig` follows these hard architectural constraints alongside the [three promises](#three-promises):

- **No VTable objects.** Never build `*anyopaque` + vtable structs or hand-rolled dynamic trait objects (`rg -n 'anyopaque' zig/src` stays at `0`). Use a closed tagged union + `switch` for closed runtime dispatch (`AgentHarness` over supported upstream AI harnesses), and comptime duck typing at outer substitution boundaries where genuinely needed (`Workflow`'s `Driver`: `LiveDriver`, `TapeDriver`, `RecordDriver`).
- **Use `std.Io` by default.** Do not drop to raw OS syscalls (`std.os.linux.*`, `std.posix.*`, raw `poll`, `wake_fd`, etc.) for anything Zig `0.17.1` `std.Io` already handles natively. Every kernel guarantee that `std.Io` cannot express (directory `fsync`, `statx`/`fstatat` `O_NOFOLLOW` confinement, `flock`, process-group spawn/teardown with Linux `PR_SET_PDEATHSIG` + `waitid(WNOWAIT)`, POSIX `sigaction` self-pipe, and `O_NONBLOCK` stdin readability polling) is isolated in [`src/os.zig`](src/os.zig) (`src/os/linux.zig` zero-libc + `src/os/macos.zig` `std.c`, zero `UnsupportedPlatform` stubs, zero leaked raw OS descriptors). `transport/proc.zig` runs portably on `os.ProcessGroup` + native `std.Io` concurrent pipe tasks with instant cancellation (zero 50 ms poll tick).
- **Inactivity timeouts (`--idle-timeout`), never blanket wall-clock turn caps.** Turns use `--idle-timeout` (default `10m` on CLI, `null`/unlimited in library APIs) which resets on every stdout/stderr byte so active long-running agents are never guillotined. Users wanting a hard wall-clock ceiling wrap the invocation with OS `timeout` (e.g., `timeout 30m agent ...`).
- **Pure Zig, zero `libc` on Linux, owned `Codec(T)` validation.** Keep zero C networking libraries and zero third-party JSON Schema validators.

## Three promises

1. **Allocate by lifetime.** Give temporary data a common owner, such as a turn or a workflow branch. Reclaim it together. Backing storage can outlive many uses, but no reference to the old contents survives a reset.
2. **Communicate by value.** Borrow read-only inputs for the duration of a call. Copy retained data into the receiver's buffer or allocator, or transfer ownership outright. Include the bytes behind slices. Give mutable application state one owner.
3. **Join before returning.** The operation that starts concurrent work waits for it on every exit path, including errors and cancellation. Cancellation asks workers to stop. Only after they finish can we release the state they use. Callbacks stay within the operation that invoked them.

Keep worker creation and synchronization in the concurrency implementation. Call out new concurrency boundaries, shared mutable state or changes in ownership in review. First ask whether a narrower API would remove the need.

## Example — parallel reviews

Suppose a future `fan_out` runs 100 reviews with four workers. Each worker can reuse a private scratch arena. Before resetting it, the worker publishes a self-contained result through a queue. The coordinator alone collects results in caller-owned storage and decides when enough reviews have succeeded.

At quorum, the coordinator stops dispatching and requests cancellation. It keeps draining and discarding late results so workers can finish, then joins them all. A useful test holds one worker open during cancellation and checks that the call waits for it and that accepted results remain readable after all scratch storage is gone.

## Practicing performance engineering

Model latency usually dominates a turn. Use local workloads to build systems programming skill where the effects are visible. For example, replay the same batch of provider events with fresh and reused arenas. Compare allocation counts and retained bytes after one unusually large event. That tradeoff can tell us how much capacity to keep.

Look for simple opportunities to lay out related data contiguously, align frequently accessed records and copy in bulk. Measure a specific effect before adding complexity for speed. Routine changes need no benchmark. Keep the ownership promises even when a faster representation changes how we store the data.
