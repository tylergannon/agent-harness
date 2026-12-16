# Sprint 0018: Generated Zig JSON Codec

**Proposed replacement architecture** · 16 December 2026 · Zig 0.17.1 on Bob

> **CLEAN-SLATE MANDATE — READ FIRST:**
> **ZERO existing Zig code in `zig/src/`, `zig/tests/`, `zig/fixtures/`, `zig/bench.zig`, `zig/proofs.zig`, or `zig/build.zig` is intended to be kept.**
> Do **NOT** preserve compatibility with any existing Zig source files, test harnesses, `Guard` allocators, error sets, internal modules, or build targets. Delete and replace them cleanly. You may glance at existing code or `zig/experiments/` for algorithm ideas only — **never** treat any existing code as a requirement, API constraint, or behavior to maintain.
>
> Keep the older temporary *documents* (`zig/docs/SPRINT-0017-proposed-architecture.md`, `zig/docs/codec-architecture.md`, `zig/docs/codec-evidence.md`, `docs/sprints/SPRINT-0017.md`) only until the new codec is built and verified; delete them afterward.

---

## 1. Design Principles & Non-Negotiables

1. **Small, boring, direct Zig.** Target **~1,800–2,200 non-test lines** across 10 focused files. If an implementation starts growing framework layers, stop and cut.
2. **Validate before returning success — NOT before allocating.**
   - The caller supplies `result_allocator: std.mem.Allocator` (typically an arena or `FixedBufferAllocator`) plus optional explicit scratch (`Workspace`).
   - Pass 1 measures sizes and captures structural facts fast, skipping numeric parsing, enum matching, and non-structural value checks.
   - **The decoder may request memory from `result_allocator` on malformed inputs** when an error is only caught in pass 2 (e.g., out-of-range integer, nonfinite float, unknown enum, or bad array syntax).
   - On pass-2 failure, `if (total != 0) result_allocator.free(block)` (via `errdefer`, keeping `block` typed as `[]align(max_align) u8`) releases the single block — which also rewinds `std.heap.ArenaAllocator` and `std.heap.FixedBufferAllocator` because it is the most recent allocation. Callers who want stricter isolation use a per-decode arena.
   - **Never return a partial `T`.** Every wire rule is strictly enforced before `decode` returns `T`.
3. **One exact allocation, zero temporary heap.**
   - Fixed shapes and zero-byte results (`total == 0`) make **zero** calls to `result_allocator`.
   - Nonempty dynamic results make **one** `result_allocator.alignedAlloc(u8, .fromByteUnits(max_align), total)`.
   - No per-string or per-slice allocations, no resizes or remaps on `result_allocator`. Returned slices point only into that one block, never into `input` or scratch.
4. **Only the decoded discriminator selects a union arm.**
   - Never infer or narrow union arms from payload keys, shapes, values, or field order.
5. **No Visitor pattern and no multi-strategy composition engine.**
   - Do **not** build a `Visitor`, `Handler`, `EventSink`, or generic `visit(phase, handler)` abstraction.
   - Keep `measure` separate from `decodeValue(T, comptime fixed_only: bool, ...)` (one plain `comptime bool` unifying fixed 1-pass and pass-2 construction without duplicating key/scalar/enum/diagnostic code).
6. **Principle demonstrations are references, not Go-Bots.**
   - `zig/experiments/` demonstrates individual principles ("do this part like that"). Do **not** rewrite or bolt them together; apply only the mechanisms in §8 and obey the exclusions in §9.

---

## 2. Public API, Error Sets & `json_schema` Rules

### Constants & Public Types (`zig/src/root.zig`)

```zig
pub const max_depth: usize = 64;
pub const default_stack_threshold: usize = 4096; // bytes, checked against @sizeOf(Codec(T).Workspace)

pub const WireError = error{
    Syntax,
    TrailingData,
    InvalidText,
    InvalidNumber,
    OutOfRange,
    UnknownKey,
    DuplicateKey,
    MissingKey,
    InvalidLength,
    MaxItemsExceeded,
    UnknownEnum,
    UnknownTag,
};
pub const Reason = enum {
    Syntax,
    TrailingData,
    InvalidText,
    InvalidNumber,
    OutOfRange,
    UnknownKey,
    DuplicateKey,
    MissingKey,
    InvalidLength,
    MaxItemsExceeded,
    UnknownEnum,
    UnknownTag,
};
pub const ResourceError = error{
    OutOfMemory,
    PlanFull,
    DepthLimit,
    ProbeLimit,
    SizeOverflow,
    Inconsistent,
};
pub const DecodeError = WireError || ResourceError;
pub const EncodeError = std.Io.Writer.Error || error{ InvalidText, NonFinite, DepthLimit };

pub const Segment = union(enum) { field: []const u8, index: usize };
pub const Diagnostic = struct {
    storage: []Segment,
    reason: Reason = undefined,
    offset: usize = undefined,
    path: []const Segment = &.{},
    depth: usize = 0,
};

pub const SchemaOptions = struct {
    /// Emit `maxItems` for `json_schema.fields.<name>.max_items` when true.
    /// Defaults to false because not all LLM structured-output providers support `maxItems`.
    /// Fixed arrays `[N]E` always emit `minItems` and `maxItems`.
    /// Decoding always enforces `max_items` regardless of this option.
    emit_max_items: bool = false,
};
```

### `Codec(T)` & Workspaces

```zig
pub fn Codec(comptime T: type) type {
    // Eagerly validates T, its json_schema, and any `.scratch = .bounded` / `.max_bytes` claim.
    return struct {
        pub const Workspace = ...; // Fixed ([N]Cell + [M]u8) if bounded, else Expandable (ArrayList(Cell) + [M]u8)

        /// Automatic fixed stack workspace for small bounded types.
        /// Checked LAZILY inside decode() so Codec(RecursiveType) still compiles for
        /// decodeWithWorkspace / encode / writeSchema.
        pub fn decode(
            result_allocator: std.mem.Allocator,
            input: []const u8,
            diag: ?*Diagnostic,
        ) DecodeError!T;

        /// Caller-supplied workspace (reusable across calls).
        /// Accepts *Codec(T).Workspace, *FixedWorkspace(Cell), or *ExpandableWorkspace(Cell).
        /// Comptime-checks mutable single-item pointer and maxInt(W.Cell) >= T_bounds.largest_value.
        pub fn decodeWithWorkspace(
            result_allocator: std.mem.Allocator,
            workspace: anytype,
            input: []const u8,
            diag: ?*Diagnostic,
        ) DecodeError!T;

        pub fn encode(writer: *std.Io.Writer, value: T) EncodeError!void;
        pub fn writeSchema(writer: *std.Io.Writer, options: SchemaOptions) std.Io.Writer.Error!void;
    };
}
```

Workspace construction (all own only facts + name buffer; `Cursor` and `Buckets` live on the call stack so `@sizeOf(Workspace)` stays minimal):
- **`Codec(T).Workspace`:** exposes `pub const Cell`, `pub const is_fixed: bool`.
  - When `is_fixed == true`: zero-initialized `var ws: C.Workspace = .{};` (plus no-op `pub fn deinit(_: *Workspace) void {}`). Owns `facts: [N]Cell` and `names: [M]u8`.
  - When `is_fixed == false`: `pub fn init(scratch_allocator: std.mem.Allocator) Workspace`, `pub fn deinit(*Workspace) void`. Owns `allocator`, `facts: std.ArrayList(Cell)`, and `names: [M]u8` (`M = max_name_bytes` is always comptime-known).
- **External reusable workspaces (for sharing across types or testing `PlanFull`):**
  - `pub fn FixedWorkspace(comptime Cell: type) type` — caller supplies `cells: []Cell` and `names: []u8` (returns `error.PlanFull` if either is too short).
  - `pub fn ExpandableWorkspace(comptime Cell: type) type` — `init(scratch_allocator)` / `deinit()`, owns `std.ArrayList(Cell)` and `std.ArrayList(u8)` (auto-ensures `names.len >= max_name_bytes`).

### Supported Types & `json_schema` Declarations
- **Supported:** ordinary (`auto`) structs, `bool`, signed/unsigned 1–64 bit integers (including odd widths), `f32`, `f64`, `[]const u8` / `[]u8` (UTF-8 text), `[]const E` / `[]E` (variable lists, including recursive edges and zero-sized `E`), `[N]E` (fixed arrays, including `[0]E` and `[N]u8` as JSON number arrays), `?Child` (no nested optionals), exhaustive non-empty enums (string names), tagged `union(enum)` with non-empty struct payloads (flattened closed objects).
- **Rejected at comptime (with offending path):** `packed`/`extern` structs, tuples, comptime fields, functions, non-slice pointers, sentinel slices/arrays, volatile/allowzero/addrspace/non-natural-align slices, overaligned fields with `@alignOf(E) > 64`, nested optionals, omittable non-nullable fields, empty/non-exhaustive enums, empty unions, non-struct union payloads, duplicate/invalid UTF-8 wire names, discriminator collisions, unsupported `json_schema` keys.
- **`pub const json_schema` fields:**
  - `description: []const u8` (structs, unions, fields)
  - `discriminator: []const u8` (unions; default `"type"`)
  - `require_nullable_fields: bool` (structs; default `true`)
  - `fields.<name>.description: []const u8`
  - `fields.<name>.required: bool` (only valid on `?Child` fields)
  - `fields.<name>.max_items: usize` (only valid on `[]const E` / `[]E` or `?[]const E` / `?[]E`, where `E != u8`; `0` is allowed and permits only `[]`)
  - `scratch: .auto | .bounded | .{ .max_bytes = N } | .expandable` (checked on any type declaring it; `.expandable` propagates upward to parents without skipping child validation)

### Diagnostics Discipline
- Only `WireError` writes `diag` (reason, 0-based byte offset, static path prefix, full depth).
- Success and all `ResourceError`s leave `diag` and its `storage` slice completely untouched.
- Speculative lookaheads (e.g., tag-first check) must never call `c.fail` on non-fatal mismatch so `diag` is never dirtied before fallback.

---

## 3. Execution Architecture

Two clean functions in `decode.zig` — `measure(T)` and `decodeValue(T, comptime fixed_only: bool, ...)` — plus bounded local `probe(U)`:

### Fast Path: Fixed Root (`fixed_only == true`) — 1 pass, zero workspace, zero allocation
- Selected at comptime when `T` is fixed (no variable lists, no retained text, no recursion), **or** at runtime when `T` is a root tagged union whose first decoded key is the discriminator and selects a fixed arm.
- Calls `decodeValue(T, true, ...)` with one root-level `var name_buf: [max_name_bytes]u8 = undefined;` passed as `[]u8` (not allocated per recursion frame).
- On a root union: if the first key is not the discriminator or selects a dynamic arm, rewind cursor to `0` and run Pass 1 → Allocate → Pass 2. Inside a fixed root union, still recognize the discriminator key so a duplicate discriminator returns `DuplicateKey`. If a fixed union has a late tag, `decodeValue(U, true, ...)` uses `probe(U)` to find the arm.

### Pass 1: `measure(T)` — fast structural scan + sizing
Computes exact bucket totals + `text_bytes` and records preorder facts (`1` count cell per variable list, `1` dense ordinal cell per tagged union):
- **Scalars (`bool`, `int`, `float`):** Skip token boundary only. Zero numeric parsing or range checks.
- **Enums:** Find closing quote via 16-byte SIMD escape-parity scan (`string_boundary` principle). Zero name decoding or matching.
- **Retained strings (`[]const u8` / `[]u8`):** Measure decoded UTF-8 length into `text_bytes` using the 16-byte SIMD loop (`string_delivery` in sinkless measure mode).
- **Unbounded flat scalar slices (`[]const int/float/bool`, `max_items == null`):** Run 16-byte SIMD comma counter (`numeric_array` principle: check empty `[]` and reject immediate `,`, otherwise `1 + @popCount(',')` before `]`, rejecting nested containers/quotes). Record 1 count cell `n`; add `n * @sizeOf(E)` to bucket `@alignOf(E)`.
- **Unbounded fixed-struct slices (`[]const S` where `S` transitively contains no retained text, variable lists, or unions, `max_items == null`):** Run 16-byte SIMD top-level comma counter (`nested_array` principle, passing `remaining_depth = max_depth - ctx.depth` and rejecting bare `\` outside quotes as `Syntax`). Record 1 count cell `n`; add `n * @sizeOf(S)` to bucket `@alignOf(S)`.
- **General slices & ANY slice with `max_items != null`:**
  1. `const slot = try ctx.open();` (local `usize` index — survives `ArrayList` growth).
  2. Loop elements with strict separator checks: if `max_items` is set and `n >= max_items`, fail immediately with `error.MaxItemsExceeded` at the element's opening offset and index `n` (before calling `measure(E)` or overflowing a narrow `Cell`). Increment `n`, call `measure(E, ...)`.
  3. `try ctx.patch(slot, n);` and add `n * @sizeOf(E)` to bucket `@alignOf(E)`.
- **Structs:** Always match keys using the fast plain-key word compare (no fragile key-skipping heuristic). Track depth before entering `{`.
- **Tagged unions (tag-only, 2 paths only — no key narrowing, no `CommonNote` special case):**
  - **Tag first:** Check if first key is the discriminator (`decodeName` without mutating `diag`); if so, match dense ordinal `k`, append `k` directly, and measure arm `k`'s remaining members.
  - **Late tag:** Run bounded local `probe(U)` from `{` using the shared SIMD prefix-XOR structural skipper (enforcing `max_depth - ctx.depth`, full top-level `,`/`:` punctuation, and `probe_budget`). **Stop immediately upon finding the first valid discriminator** (pass 1's arm walk checks for duplicate tags anyway). Append ordinal `k`, rewind cursor to `{`, and measure arm `k`.
- **End of Pass 1:** Call `try c.finish()` (rejects trailing data before allocating!).
- **Mandatory safety bounds in Pass 1:**
  - Entering any `{` or `[` checks `if (ctx.depth >= max_depth) return error.DepthLimit;`.
  - Cumulative `probe_budget: usize = @max(@as(usize, 64 * 1024), input.len *| 32)` across all `probe()` calls in one decode (`error.ProbeLimit` on exceed).
  - Checked `std.math.mul` / `std.math.add` on every byte total (`error.SizeOverflow`).

### Pass 2: `decodeValue(T, false, ...)` — strict single validation + direct placement
Reads sealed `[]const Cell` (read-only — no growth, no patching, no probes):
- **Lists:** Read `n = try ctx.readFact()`. Claim contiguous `rows: []E` from bucket `@alignOf(E)` **before** descending into element `0`. While filling elements, check `if (i >= rows.len) return c.fail(error.Syntax, ...)` before writing (catches malformed pass-1 SIMD undercounts like `[1 2]`). At `]`, require `i == rows.len` (catches overcounts like `[1,2,]`).
- **Strings:** Decode directly into trailing text cursor via 16-byte SIMD `string_delivery` (bounds-checked: return `error.Inconsistent`, never panic; preserve escape start offset for `diag.offset`) and bind slice.
- **Scalars & enums:** Parse and validate **once** (strict JSON numbers, `-0` accepted for signed & unsigned ints, explicit `minInt`, exact `f32`/`f64` rounding + finiteness, exact decoded enum match) and store straight into `*T`.
- **Optionals (`?Child`):** On `null` assign `null`; otherwise decode into a local `var tmp: Child = undefined` and assign `out.* = tmp` (never take `&out.*.?` on an uninitialized optional slice).
- **Structs:** Full key matching (8-byte word compare for plain keys `≤ 8` B, fixed-length compare for longer plain keys, shared `name_buf` via `decodeName` for escaped keys), duplicate check and required mask using `Mask = @Int(.unsigned, fields.len + @intFromBool(has_tag))` (guarding `@bitSizeOf(Mask) == 0` for empty structs). Absent omittable nullable fields receive `null`.
- **Tagged unions:** Read saved ordinal `k`, `@unionInit` arm `k`, verify actual decoded discriminator matches `k` in place (`error.Inconsistent` on disagreement), check duplicate/missing tag, validate and fill arm `k`'s fields.
- **Root finish:** Call `try c.finish()` and verify facts cursor, every bucket cursor, and text cursor are exhausted exactly (`error.Inconsistent` otherwise).

---

## 4. Result Memory Layout: Non-Generic Descending Alignment Buckets

```text
block = result_allocator.alignedAlloc(u8, .fromByteUnits(max_align), total) // only if total != 0
[ align-64 | align-32 | align-16 | align-8 | align-4 | align-2 | align-1 | trailing UTF-8 text ]
```

- **Non-generic `Buckets` and `BucketCursors`:**
  - `Buckets` holds `bytes: [7]usize = @splat(0)` (index `comptime @ctz(@alignOf(E))` for alignments `1..64`) + `text: usize = 0`.
  - `BucketCursors` holds `runs: [7][]u8` + `text: []u8`.
  - Because `Buckets` and `BucketCursors` are **not** parameterized by the root's alignment mask, child functions share identical machine code across parents with different alignment sets.
- **Zero inter-run padding gaps, strictly 2 passes for every type** (nested mixed alignments, recursive trees, arbitrary field order).
- **Allocation & reclamation:** Keep `block` typed as `[]align(max_align) u8`; `errdefer if (total != 0) result_allocator.free(block);`.
- **Zero-sized elements (`@sizeOf(E) == 0`) & `@alignCast` ordering:**
  - Short-circuit `if (@sizeOf(E) == 0)` in both `Buckets.add` (0 bytes) and `BucketCursors.claim` (return `var run: []E = &.{}; run.len = n; return run;`, preserving a non-null aligned pointer for `?[]const struct {}`).
  - In `claim(E, n)`, check `n == 0`, `@sizeOf(E) == 0`, and `size > remaining.len` (returning `error.Inconsistent`) **before** `@alignCast(remaining.ptr)`.

---

## 5. Comptime Type Graph, Scratch Sizing & Codegen Sharing

### Two-step cycle-safe comptime analysis (`meta.zig`)
Never call `Codec(Child)` inside `Codec(T)`'s comptime body — walk `@typeInfo` directly with `@setEvalBranchQuota(...)` and freeze any `comptime var` arrays before returning slices:
1. **Reachability & validation DFS (`(active, done)`):**
   - Validates every reachable type and its `json_schema` (including through `[0]E` and `.scratch = .expandable`).
   - Records the unique `graph.types` slice and `recursive_types` (any type encountered while in `active` — covers direct `[]const Self`, `?[]const Self`, union-mediated `Expression`, and mutual `Left`/`Right`).
   - Folds over `graph.types` to compute graph-wide `max_name_bytes` (longest key/discriminator/variant/enum name) and `max_align` (strictest reachable nonzero-sized slice element alignment, capped at `64`).
2. **Bounds composition:**
   - Computes `cells: ?usize` and `largest_value: usize` bottom-up, applying `max_items` at the **struct-field edge** onto `E`'s independent summary (never caching `[]const E` with a parent field's `max_items`).
   - Any recursive back-edge or `.scratch = .expandable` sets `cells = null` and `largest_value = maxInt(usize)`. `[0]E` contributes `0` cells.
   - **Quantize `Cell` to `{ u8, u16, u32, usize }`** (`<= 255 -> u8`, `<= 65535 -> u16`, `<= maxInt(u32) -> u32`, else `usize`). Avoids `u64 != usize` mismatches and limits monomorphizations to at most 4 widths with zero `@sizeOf(Workspace)` penalty.
   - Eagerly enforce `.scratch = .bounded` and `.scratch = .{ .max_bytes = N }` against `@sizeOf(Codec(T).Workspace)`.

### Preserving child codegen sharing
- `Workspace(bounds)` owns `[N]Cell` / `ArrayList(Cell)` and `[M]u8` so `@sizeOf(Workspace)` is exact.
- Before calling `measure` / `decodeValue`, the root builds a thin borrowed context:
  - `MeasureCtx(Cell, backing_kind)` — `[]Cell` or `ArrayList` handle, `[]u8` name buffer, `Cursor`, `Buckets`, `depth`, `probe_remaining`.
  - `ConstructCtx(Cell)` — `[]const Cell`, `[]u8` name buffer, `Cursor`, `BucketCursors`, `depth`.
- Child functions specialize only on `(T, Cell, backing_kind)` in pass 1 and `(T, Cell)` in pass 2.
- Every function participating in recursive cycles (`measure`, `decodeValue`, `probe`, `encode`, `writeSchema`) declares an **explicit error set** (`DecodeError`, `EncodeError`, `std.Io.Writer.Error`).

---

## 6. Custom `Cursor`, `decodeName`, Encoding & Schema

### Custom byte `Cursor` (no `std.json.Scanner`)
- Exact 0-based `pos` for diagnostics, stack-linked `diag.Frame` path nodes, zero-cost `probe()` rewinding (`var look = c.*;`), bounds-safe 16-byte unpadded SIMD tail loads (filling unused lanes locally with spaces).
- **`decodeName(name_buf: []u8)`:** Decodes a JSON string into the shared `name_buf`. If decoded bytes exceed `name_buf.len`, set `overflow = true`, stop writing, and **continue validating UTF-8/escapes to the closing `"`** before returning `.too_long` (so `{"too_long\uD800":1}` still returns `InvalidText` and `probe()` stays aligned at `:`).
- Shared prefix-XOR quote/escape helper used by both `nested_array` and `probe()`'s `skipValue`.
- Strict integer parser (1–64 bit signed/unsigned, odd widths, `-0`, explicit `minInt`) and exact `f32`/`f64` parser (signed zero, subnormals, exact rounding, long-decimal fallback, rejecting nonfinite).

### Encoding & Schema
- **`encode(writer, value)`:** Writes struct fields in declaration order, writes union discriminator first, omits `null` only when `required == false`, escapes keys and text, rejects invalid UTF-8 and nonfinite floats, enforces `max_depth = 64` returning `error.DepthLimit`.
- **`writeSchema(writer, options)`:** Emits closed JSON Schema (`additionalProperties: false`, `required`, nullable `anyOf`, enum strings, integer `minimum`/`maximum`, fixed array `minItems`/`maxItems`, union `oneOf`).
  - Emits `maxItems` for `fields.<name>.max_items` **only** when `options.emit_max_items == true`.
  - **Recursive `$defs`/`$ref`:** Uses `recursive_types` from `meta.zig`. Assigns deterministic unique keys by sanitizing the type's short name (tail after last `.`, keeping `[A-Za-z0-9_-]`) and appending `_2`, `_3`, ... on collision in DFS discovery order. Emits `"$defs": { "<Name>": <schema>, ... }` at the root object, and `"$ref": "#/$defs/<Name>"` at recursive occurrences (including at the root when the root itself is recursive, with sibling `"description"` permitted).

---

## 7. Concrete File Map & Bloat Guardrail

Target total: **~1,800–2,200 non-test lines** in `zig/src/`:

| File | Responsibility | Target LOC |
|---|---|---:|
| `root.zig` | Public `Codec(T)`, error sets, `SchemaOptions`, dispatch (`decodeFixed` vs `measure`→alloc→`construct`) | ~150 |
| `meta.zig` | Comptime declaration validator, `(active, done)` graph, `json_schema` parser, `Bounds` & quantized `Cell` | ~360 |
| `workspace.zig` | `Workspace(bounds)`, `FixedWorkspace`, `ExpandableWorkspace`, `MeasureCtx`/`ConstructCtx` | ~190 |
| `layout.zig` | Non-generic `[7]usize` `Buckets`, single `alignedAlloc`, `BucketCursors`, `claim` + ZST handling | ~115 |
| `cursor.zig` | Byte cursor, whitespace, SIMD `string_delivery`/`string_boundary`/`numeric_array`/shared prefix-XOR `nested_array` & `skipValue`, `decodeName`, word-load key matcher | ~400 |
| `number.zig` | Strict 1–64 bit integer parser & exact `f32`/`f64` parser with long-decimal fallback | ~110 |
| `diag.zig` | `Diagnostic`, `Segment`, `Reason`, `WireError`, `ResourceError`, stack-linked `Frame` | ~45 |
| `decode.zig` | Plain `measure(T)`, unified `decodeValue(T, fixed_only)`, and bounded local `probe(U)` | ~420 |
| `encode.zig` | Declaration-order encoder with `max_depth` check | ~95 |
| `schema.zig` | Closed JSON Schema writer with `SchemaOptions.emit_max_items` and `$defs`/`$ref` | ~170 |

If any file grows past ~1.5× its target or a new abstraction layer appears, pause and simplify before continuing.

---

## 8. Principle Demonstrations to Reference ("Do This Part Like That")

| Mechanism | Reference demonstration | What to carry over |
|---|---|---|
| Descending alignment buckets | `zig/experiments/alignment-buckets/layout.zig` | Power-of-two descending buckets + trailing text, 1 exact `alignedAlloc` (use non-generic `[7]usize` + safe ZSTs). |
| Local `usize` pending slots | `zig/experiments/workspace-mechanics/workspace.zig` | `.frame` mode only: `open() -> usize`, `patch(slot, n)` across `ArrayList` growth, `PlanFull` on fixed exhaustion. |
| Comptime scratch contracts | `zig/experiments/codec-storage-contracts/{codec,workspace}.zig` | `.max_items`, `.scratch = .bounded / .max_bytes / .expandable`, shared single name buffer (quantize `Cell` to `{u8,u16,u32,usize}`). |
| Child codegen sharing | `zig/experiments/child-codec-sharing/workspace.zig` | Pass slice-backed `MeasureCtx`/`ConstructCtx`, never `[N]Cell`-typed `Workspace`, into child routines. |
| Cycle-safe recursion & sibling reservation | `zig/experiments/recursive-generation/{storage,reader}.zig` | `(active, done)` cycle detection, depth check before descent, claim sibling run before recursing (drop key-based union inference). |
| First-tag fixed union fast path | `zig/experiments/direct-union-arm/tests.zig` | 1-pass zero-alloc path when root union's first key selects a fixed arm. |
| SIMD string delivery & array counting | `zig/experiments/simd-scanning/{common,string_delivery,string_boundary,numeric_array,nested_array}.zig` | Unpadded 16-byte tail load, ASCII copy/measure, escape parity, `@popCount` flat scalar arrays (unbounded only), shared prefix-XOR for `nested_array` (unbounded only) & `probe()` skip. |

---

## 9. Explicitly Excluded (Do Not Build)

- **No union narrowing** from payload keys, shapes, or field order.
- **No suffix stack** for pending indices (local `usize` variables only).
- **No Visitor pattern** (`Visitor`, `Handler`, `EventSink`, or unified `visit` callback framework).
- **No "validate before allocating" requirement** (validate strictly before returning success; `errdefer free` reclaims the single block on pass-2 errors).
- **No pass-1 struct key-skipping heuristic** and **no `CommonNote` identical-payload union special case**.
- **No 3rd sizing walk** or encounter-order mixed-alignment padding solver.
- **No `single-pass-strings` or `mixed-strategies` early `source_extent` jumping**.
- **No `std.json.Scanner`** in production code.
- **No silent fallback or algorithm switching** on scratch exhaustion (`PlanFull` / `OutOfMemory` ends the call).
- **No explicit heap frame-stack state machine** in v1 (checked native recursion up to `max_depth = 64`).
- **No compatibility shims** for any existing `zig/src/`, `zig/tests/`, `zig/fixtures/`, `zig/bench.zig`, or `zig/proofs.zig` code.

---

## 10. Build Order & Verification Gates

Build a clean `zig/build.zig` and fresh test suite alongside the new `zig/src/`:

1. **Vertical slice 1 — Core + `TaggedReport`:** Implement all 10 files in `zig/src/`. Verify `TaggedReport` (both `labels` and `codes`, all field orders, first/middle/last tags, escaped keys/tags), fixed & expandable workspaces, `errdefer` single-block reclamation on pass-2 wire errors (`"99"` enum, `999` in `u7`, `[01,1e+]`, `[1,2,]`, `[1 2]`), exact byte-offset + path diagnostics, untouched `diag` on success/`ResourceError`, and SIMD `numeric_array`/`nested_array`/`string_delivery` edge cases (including `max_items` enforcement and unpadded input tails).
2. **Vertical slice 2 — Recursion, scale & schema:** Verify direct recursion (`Node`), union recursion (`Expression` with all tags last under tag-only selection + `ProbeLimit`), mutual recursion (`Left`/`Right`), 32-level keep/flip DAG, 64/256-field structs, zero-sized slice elements, odd-width 1–64 bit ints (`-0`, `minInt`), exact `f32`/`f64` rounding/subnormals/long decimals, `$defs`/`$ref` schema emission, `SchemaOptions.emit_max_items` (`false` vs `true`), recursive `encode` depth limit, and compile-fail tests (invalid types, `.scratch = .bounded` failure, `.max_bytes` 1-byte shortfall).
3. **Fuzz & benchmark:**
   - Run randomized round-trip + mutation tests (`encode -> decode -> encode` stability, source & scratch poisoning) in `Debug` and `ReleaseSafe`.
   - Build a clean `zig/bench.zig` outputting a simple TSV table across 5 representative workloads (small answer, typical report, escaped prose, numeric array, tagged batch).
4. **Cleanup (only after gates 1–3 pass):** Delete all superseded temporary docs (`zig/docs/SPRINT-0017-proposed-architecture.md`, `zig/docs/codec-architecture.md`, `zig/docs/codec-evidence.md`, `docs/sprints/SPRINT-0017.md`).
