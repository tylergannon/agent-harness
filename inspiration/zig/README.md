# Agent Harness in Zig

[CHAPTER-0002](../docs/chapters/CHAPTER-0002-headless-zig-harness.md) defines the product goals for Zig 0.17.1 (the leading "tip" implementation): `AgentHarness`, `SessionStore`, `Workflow`, the `agent` CLI, five provider routes including embedded Pi, Phase 1 Rex remote execution, and a compiled sprint planner. Working design notes live in [architecture-and-libraries.md](docs/architecture-and-libraries.md) and [workflow-and-rex.md](docs/workflow-and-rex.md) (with empirical Rex observations in [rex-api-rev41-notes.md](docs/rex-api-rev41-notes.md)). The [feature grid](../README.md#implementations-and-features) tracks what is available today.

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

Write a workflow as ordinary Zig code that binds roles, sets context in lexical scopes, and calls `prompt` or `generate` on a session. The [author/critic review example](examples/workflow_demo.zig) runs the same code offline on `--mode tape` or live on `--mode live` against Codex CLI (`zig build workflow-demo -- --mode tape`); `zig build check` runs the tape mode in Debug and ReleaseSafe.

Give each run a fresh evidence directory: `run.jsonl` is created exclusively, every turn is announced by a write-ahead `turn_started` row before dispatch, and `scope.fail(...)` / `run.finish(...)` record explicit verdicts. Scope teardown is owner-only (`defer scope.close()`), results default to the `Run` arena (with an opt-in `.result_alloc` override for bounded loop scratch storage), and wire-error repair runs up to three attempts strictly on eligible wire rejections. See the working design notes in [workflow-and-rex.md](docs/workflow-and-rex.md).

## Per-turn access

Zig resolves `--access` (`full`, `workspace`, or `read-only`) identically on every invocation — fresh, resume, or fork — from explicit `--access`, then `--role`, then `"access"` in `~/.agent/config.json`, then built-in `full`. Sessions never store or enforce an access policy across turns: `session.json` carries no `access` field, `AgentHarness.runTurn` requires an explicit `access` field (with no `.full` default), and `SessionStore` forwards each turn's resolved access explicitly.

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

1. **Check pinned Zig `0.17.1` stdlib source (`/usr/lib/zig/std/`) first** so designs reflect actual stdlib APIs and behavior rather than assumptions or stale examples.
2. When looking at external references, use the [token-cache skill](../.agents/skills/token-cache/SKILL.md) in the checkout connected to Agent Harness’s Mission Control project (or the main checkout’s `.agents/token-cache.local.json`).
3. Reason from the actual code and the promises below; a missing example needn’t block the work.

## Architecture guidelines

Apply these principles through engineering judgment in design and code review (not mechanical `rg` checks or arbitrary LOC caps):

- **Prefer closed tagged unions and simple comptime over VTable frameworks.** Avoid hand-rolled `*anyopaque` + vtable frameworks. Use closed tagged unions + `switch` or simple comptime generics wherever they keep the API cleanest.
- **Use `std.Io` by default, with clean comptime abstractions for genuine OS calls.** Use Zig `0.17.1` `std.Io` / `std.process` natively first. Isolate genuine OS calls behind clean comptime platform abstractions that share common POSIX logic rather than duplicating per-OS implementations, and never leak raw OS descriptors into public APIs.
- **Assume polite consumers.** Stream events inline (e.g., via a simple comptime `EventSink`) rather than inserting mandatory cross-thread queues or stalled-consumer backpressure killers. Keep async queues strictly opt-in if a caller actually needs one.
- **Inactivity timeouts (`--idle-timeout`), never blanket wall-clock turn caps.** Turns use `--idle-timeout` (default `10m` on CLI, `null`/unlimited in library APIs) which resets on every stdout/stderr byte so active long-running agents are never guillotined. Users wanting a hard wall-clock ceiling wrap the invocation with OS `timeout` (e.g., `timeout 30m agent ...`).
- **Lean pure-Zig dependency stack.** Keep zero C networking libraries and zero third-party JSON Schema validators (`Codec(T)` owns typed struct validation).
- **No defensive review theater.** Never add test-only `FaultHooks` to public production structs, and never turn programmer misuse into recoverable error variants when a compile-time constraint or always-on `@panic`/assert is cleaner.

## Three promises

1. **Allocate by lifetime.** Give temporary data a common owner, such as a turn, run, or parallel branch. Reclaim it together without leaving silent use-after-free traps (e.g., do not default returned workflow results into an inner scope arena that frees on block exit) and without allocating an arena per event.
2. **Communicate by value.** Borrow read-only inputs for the duration of a call. Copy retained data into the receiver's buffer or allocator, or transfer ownership outright. Include the bytes behind slices. Give mutable application state one owner. Do not deep-clone reports across synchronous calls just to satisfy a slogan.
3. **Join before returning.** The operation that starts concurrent work waits for it on every exit path, including errors and cancellation. Cancellation asks workers to stop. Only after they finish can we release the state they use. Callbacks stay within the operation that invoked them. Owner-only sequential scopes do not need concurrent-teardown machinery.

Keep worker creation and synchronization in the concurrency implementation. Call out new concurrency boundaries, shared mutable state or changes in ownership in review. First ask whether a narrower API would remove the need.

## Example — parallel reviews

Suppose a future `fan_out` runs 100 reviews with four workers. Each worker can reuse a private scratch arena. Before resetting it, the worker publishes a self-contained result through a queue. The coordinator alone collects results in caller-owned storage and decides when enough reviews have succeeded.

At quorum, the coordinator stops dispatching and requests cancellation. It keeps draining and discarding late results so workers can finish, then joins them all. A useful test holds one worker open during cancellation and checks that the call waits for it and that accepted results remain readable after all scratch storage is gone.

## Practicing performance engineering

Model latency usually dominates a turn. Use local workloads to build systems programming skill where the effects are visible. For example, replay the same batch of provider events with fresh and reused arenas. Compare allocation counts and retained bytes after one unusually large event. That tradeoff can tell us how much capacity to keep.

Look for simple opportunities to lay out related data contiguously, align frequently accessed records and copy in bulk. Measure a specific effect before adding complexity for speed. Routine changes need no benchmark. Keep the ownership promises even when a faster representation changes how we store the data.
