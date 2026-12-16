# Agent Harness in Zig

[CHAPTER-0002](../docs/chapters/CHAPTER-0002-headless-zig-harness.md) defines the planned session and workflow APIs, CLI, provider routes and compiled sprint planner. The [feature grid](../README.md#implementations-and-features) tracks what is available today.

## Typed JSON answers

Use `agent_harness.Codec(T)` for one complete answer. Its [public API](src/root.zig) has three operations. This example uses a result allocator `region`, input bytes and two `*std.Io.Writer` sinks.

```zig
const Answer = struct { ok: bool, note: ?[]const u8 };
const C = @import("agent_harness").Codec(Answer);
try C.writeSchema(schema_writer);
const answer = try C.decode(region, input, null);
try C.encode(answer_writer, answer);
```

Pass `null` explicitly for no diagnostics. To capture a rejection, initialize `var d: agent_harness.Diagnostic = .{ .storage = &segments };` with a writable array of `agent_harness.Segment` and pass `&d`. Only a wire error writes the reason, absolute byte offset, path prefix and full depth. Success and `error.OutOfMemory` leave both the diagnostic and the array untouched.

The input stays immutable until decode returns. Retained text and lists live in the caller’s region. Release the region as a unit after the last use of every copy of the answer. A fixed buffer works through `std.heap.FixedBufferAllocator`. Fixed shapes and zero-byte results request no storage. The current implementation validates a dynamic result before one exact aligned request for its nonempty storage.

Objects are closed. A nullable field like `note` above still needs its key. Add `pub const json_schema = .{ .fields = .{ .note = .{ .required = false } } };` inside the struct to accept absence and omit null on output. See [wire rules](docs/codec-architecture.md#wire-rules), [examples](tests/static/answers.zig) and [implementation evidence](docs/codec-evidence.md). Framing and provider-specific schema restrictions belong to the adapter.

The [Sprint 0017 restart proposal](docs/SPRINT-0017-proposed-architecture.md) describes the planned reader and the [standalone proofs to complete before the build](docs/SPRINT-0017-proposed-architecture.md#pending-proofs-before-the-build).

The [alignment bucket experiment](experiments/alignment-buckets/README.md) measures retained text on the first pass and writes it on the second. Run `zig build experiments` from this directory to check the single-allocation layout in Debug and ReleaseSafe.

## Development on Bob

Use Bob’s native `x86_64-linux` environment for Zig development, including edits, builds, tests and performance measurements. We [pin stable Zig 0.17.1](.zigversion). Update the compiler and the matching Mission Control references together when we choose a new release.

Run these recipes from the repository root. Each checks the active compiler against the pin.

- `just zig-watch` runs [incremental builds](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation) and Debug tests after each save. Keep the same process running while editing so the compiler can reuse its in-memory state. Stop it with Ctrl-C before removing the worktree.
- `just zig-check` runs public and internal tests in Debug and ReleaseSafe and checks the expected errors for invalid declarations.
- `just zig-fuzz` runs longer batches of independent answers and mutations in ReleaseSafe.
- `just zig-bench` times five prepared workloads in ReleaseSafe. The table includes result storage and reset, with a separate sizing pass for dynamic workloads.

To run just the private reader component tests, use `cd zig && zig build proofs --summary all`. The [test root](proofs.zig) imports reusable [components and unit tests](tests/proofs). The [report fixtures](tests/proofs/report.zig) check capture and construction independently against literal expectations. They make no claim about a combined call or its performance. The watch and check recipes include these tests. They add no public codec entry.

These checks need no external checkout, credentials or network.

Keep Bob’s global Zig cache across worktrees. Each checkout has its own `zig/.zig-cache`. For an isolated clean check, point `ZIG_LOCAL_CACHE_DIR` and `ZIG_GLOBAL_CACHE_DIR` at fresh directories for that invocation.

## Before each feature

Start with a question the design has to answer. For example, who owns a provider event after the reader reuses its buffer?

1. Use the [token-cache skill](../.agents/skills/token-cache/SKILL.md) in the checkout connected to Agent Harness’s Mission Control project. If a linked worktree lacks the local pointer, use the main checkout’s `.agents/token-cache.local.json`. Follow the index README to a task, then a leaf, then the cited source lines.
2. Look for a worked example with the same constraints. Check the relevant API against the pinned Zig source and tests. Older projects, development builds and proposals can illustrate good designs even when their APIs differ.
3. In the design discussion or PR, cite the example by revision, file and lines. Explain what you’ll adopt or change and why. If nothing fits, say where you looked and reason from the promises below. A missing example needn’t block the work.

For instance, [Andrew Kelley’s queue example](https://codeberg.org/andrewrk/async-io-examples/src/commit/3b2e8ec165172e9115ee23383481df7d3caf0ff5/example9.zig#L6-L34) passes a slice backed by a string literal. That works for the example. A slice into a reusable network buffer has a shorter lifetime. Before letting the reader overwrite it, copy the bytes into storage the receiver owns or hand off the buffer itself.

Use Mission Control’s **Sources** page to add useful missing references and **Update index** to make them discoverable.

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
