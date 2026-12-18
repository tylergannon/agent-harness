# Agent Harness in Zig

[CHAPTER-0002](../docs/chapters/CHAPTER-0002-headless-zig-harness.md) defines the planned session and workflow APIs, CLI, provider routes, embedded Pi runtime, and compiled sprint planner for Zig 0.17.1 (the leading "tip" implementation). The [architecture and library alignment plan](docs/architecture-and-libraries.md) records our verified Zig 0.17.1 dependency stack, unified `agent-harness` + `z-kit` networking strategy, and embedded Pi build-vs-borrow decisions. The [feature grid](../README.md#implementations-and-features) tracks what is available today.

## Typed JSON answers

Use `codec.Codec(T)` for one complete answer. `Codec(T)` owns typed struct-shape validation in Zig — we do **not** validate typed Zig structs through a third-party JSON Schema validator. Its [public API](src/root.zig) has five operations (`decode`, `decodeWithWorkspace`, `encode`, `encodeWithOptions`, `writeSchema`) using a caller-supplied `result_allocator: std.mem.Allocator`, input bytes, and `*std.Io.Writer` sinks:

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

Objects are closed. Tagged unions encode the discriminator first and remaining payload fields in Zig declaration order ([src/encode.zig](src/encode.zig), [src/schema.zig](src/schema.zig)). Recursive types are supported via `decodeWithWorkspace` with `ExpandableWorkspace`, emitting `$defs`/`$ref` in schemas. A nullable field like `note` above still requires its key unless the struct declares `pub const json_schema = .{ .fields = .{ .note = .{ .required = false } } };` (or `.require_nullable_fields = false`). See [SPRINT-0018-proposed-architecture.md](docs/SPRINT-0018-proposed-architecture.md) for the implemented Sprint 0018 codec design.

## Offline workflow rehearsal

The `workflow` module ([workflow/root.zig](workflow/root.zig)) lets ordinary Zig workflow functions run offline against a compile-time duck-typed `ScriptDriver` with scoped lexical context, lazy scope-owned sessions, schema-free plain prose and `Codec(T)` typed turns, bounded wire-validation correction, exhaustive parallel `fanOut` with structured cancellation, and caller-owned `Inspection` evidence. Run the compiled [sprint-review example](examples/sprint_review.zig) with `cd zig && zig build sprint-review -- two-author` (or `three-author`, `repair`, `plain-prose`, `coverage-reject`, `critic-failures`, `uncertain`); `just zig-check` runs all workflow unit, integration, and scenario checks in both `Debug` and `ReleaseSafe`.

**Honest rehearsal boundary:** `ScriptDriver` intercepts only operations routed through the workflow driver boundary. Because workflows remain ordinary Zig code, direct filesystem, process, or network calls inside workflow code are not sandboxed by the driver; workflow examples isolate external side effects during offline rehearsal.

## Performance & Benchmarks

Every decoded value lives in a single descending-alignment block allocated from `result_allocator` (**0 allocations / 0 remaps** for fixed shapes, **1 allocation / 0 remaps** for every dynamic shape — compared with up to 2,514 allocations and 14–58 remaps in element-wise decoders). Packing 1,000 `Report` objects into one unreset arena (`slab_1000`) retains **272.5 KiB** (`1,000 / 0` allocs/remaps) vs `lalinsky/json.zig`'s **624.0 KiB** (`13,000 / 2,000`) — **2.29× less retained RAM** (and less than `std.json`'s `292.4 KiB`).

On [Apple M4 with macOS](docs/performance-notes.md#apple-m4-on-macos), NEON scanning and short enum matching raised decode throughput by **15.2% for fixed structs** and **24.7% for small answers** over the previous codec. Against Lalinsky, the updated codec was faster on **12/17** comparable decodes, **14/16** strict encodes and **16/16** trusted encodes.

For the previous codec, the Linux comparison used a quiet AMD Ryzen 7 255 (Zen 4) with Zig `0.17.1` in `ReleaseFast` mode.

- **Decode:** **17/17 clean sweep** vs `lalinsky/json.zig` on both `-Dcpu=native` (AVX2) and portable `-Dcpu=x86_64` (16B SSE2) — e.g. `fixed_struct` **2,494 MB/s** (**3.29×**), `raw_utf8_prose` **4,821 MB/s** (**2.60×**), `api_list_1000` **2,050 MB/s** (**1.45×** warm arena / **1.85×** cold `smp_allocator`), `numeric_array` **1,589 MB/s** (**1.95×**), `wide64_shuffled` **1,309 MB/s** (**1.97×**), and `typical_report` **1,353 MB/s** (**1.40×**).
- **Encode — Strict UTF-8 (default `C.encode`):** **15/16 wins** on `-Dcpu=native` (**12/12** on all warm-buffer workloads, including `raw_utf8_prose` at **11,147 MB/s = 1.10×** even while validating RFC 3629 UTF-8 against `lalinsky`'s unvalidated copy, `ascii_prose` **17,231 MB/s = 2.10×**, `typical_report` **5,049 MB/s = 1.64×**, `api_list_1000` **4,809 MB/s = 1.94×**) and **14/16 wins** on portable `-Dcpu=x86_64`.
- **Encode — Trusted UTF-8 (`C.encodeWithOptions(..., .{ .validate_utf8 = false })`, apples-to-apples with `lalinsky`):** **16/16 clean sweep** on both `-Dcpu=native` (**1.21×–2.36×**) and portable `-Dcpu=x86_64` (**1.24×–1.95×**) — including `raw_utf8_prose` at **23,900 MB/s** (**2.36×** native / **16,523 MB/s = 1.60×** `x86_64`), `stream_256_raw_utf8_prose` at **16,598 MB/s** (**1.80×** native / **13,094 MB/s = 1.42×** `x86_64`), `ascii_prose` **19,062 MB/s** (**2.32×**), and `typical_report` **6,293 MB/s** (**2.05×**).

See the [performance report](docs/performance-notes.md) for the macOS and Linux tables, methodology, verification gates and reproduction commands.

## Development on Bob

Use Bob’s native `x86_64-linux` environment for Zig development, including edits, builds, tests and performance measurements. We [pin stable Zig 0.17.1](.zigversion). Update the compiler and the matching Mission Control references together when we choose a new release.

Run these recipes from the repository root. Each checks the active compiler against the pin.

- `just zig-watch` runs [incremental builds](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation) and Debug tests after each save. Keep the same process running while editing so the compiler can reuse its in-memory state. Stop it with Ctrl-C before removing the worktree.
- `just zig-check` runs all codec suites (unit/contract, compile-fail, fuzz, adversarial) plus fixture tests in both `Debug` and `ReleaseSafe`.
- `just zig-fuzz` runs the randomized stability and adversarial suites in `ReleaseSafe`.
- `just zig-bench` times five prepared workloads in `ReleaseFast`.
- `just zig-bench-compare` runs the head-to-head `ReleaseFast` benchmark against `lalinsky/json.zig` (auto-discovered from the local token cache or `LALINSKY_JSON_ZIG`) and `std.json`.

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
