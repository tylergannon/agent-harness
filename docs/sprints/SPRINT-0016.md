# Sprint 0016: Build the comptime shape-specialized Zig JSON codec

Chapter: `CHAPTER-0002` - The headless Zig harness

## Pyramid Index

**L0.** Add a new `Codec(T)` to the minimal Zig package. Its decoder, encoder and schema writer are generated from one comptime fact layer. `decode` returns plain `T` into the caller's result region with zero temporary heap. Each of the synthesis's fourteen optimizations gets a named seam with a simple correct first implementation or a recorded deferral. The coder and every reviewer read the whole synthesis first and keep source-to-decision and source-to-test evidence throughout.

**L1.**
- **Controlling input.** The synthesis *A Zig JSON codec compiled for the answer* (5,576 lines, SHA-256 `49820a94…bb351`) is committed verbatim as the first commit.
- **Reading gate.** The coder and every reviewer, including any added or replacement reviewer, independently read all of it (discussion, bibliography and inventory included) before their work. Each uses it and its cited resources for inspiration and planning, implementation or review, and validation, and keeps one compact evidence record per stage: design, progress and final.
- **Clean new implementation.** Work starts from the minimal Zig package on `dev`. Every codec source file, test root, fixture, benchmark and fuzz entry is new sprint work. There are zero compatibility, migration, parity or historical benchmark obligations.
- **Public surface.** `decode(region, input, diag)`, `encode` and `writeSchema` only. Measurement is private and directly unit-tested.
- **Placement.** Fixed subtrees write directly with no allocation. Subtrees that need dynamic placement use measure, one exact aligned request, then construct. Each region has one measurement owner. The mode is a per-subtree comptime fact.
- **Code identity versus position identity.** Identical types with identical rules share generated code. Each list position that can overlap another keeps its own region and cursor, even when the element type is the same.
- **Baseline versus permanent.** "Zero requests on malformed input" and "one exact request" describe this sprint's scalar baseline. The permanent contract is zero temporary heap and final-purpose result storage only.
- **Late tags.** Tag-first continuation, plus a structural probe that finds the tag and the object's exclusive end, then one replay through the selected reader. No speculative typed decoding.
- **Numbers.** A strict JSON number lexer sits in front of conversion. Integers keep the declared width and sign, including odd widths.
- **Fixtures.** A substantial hand-specified static suite, a randomized streaming fixture provider independent of the encoder and fact layer, and a separate mutation fuzz path.
- **Measurement.** A new `just zig-bench` prints one small per-workload table with first-pass timings, with the measure-walk time beside the total for dynamic shapes.
- **Optimization 6 stays alive.** Bounded-string first-read extraction is a named outstanding experiment with its seam, facts, rules and tests.
- **Delivery.** Zig only, on Bob with Zig 0.17.1, `just zig-check` green, a working watcher throughout, one ready-for-review PR to `dev`, no Rust reinstall, worktree removed. Execution needs Tyler's explicit go-ahead, separate from publication of this plan.

**L2.**
- Synthesis source: `/home/tyler/.codex/visualizations/2026/12/14/01a27588-9419-7d03-8648-b52ef9a2fd00/zig-json-codec.md`, committed at `zig/docs/research/zig-json-codec.md`. Sections by line:
  - architecture 13–165: type graph and fact layer 15–44 (code and position identity at 34), storage 79–93, wire contract 95–106, subtree operation 108–165
  - worked layouts 167–217 (separate nested positions at 182)
  - optimizations 219–465: optimization 6 at 298–327, optimization 9 at 359–387
  - costs 467–487: zero temporary heap and fixed zero-request at 468–477, stack accounting 479–481, traversal accounting 483–485
  - evidence boundaries 489–563: per-position proposal at 525, prevalidation at 528, "Where the evidence is strongest" 530–545, "Specific lines to inspect" from 547
  - discussion record 565–629
  - bibliography and inventory 631–5576
- Cache root: `/home/tyler/src/agent-harness-token-cache`, through the root checkout's `.agents/token-cache.local.json`. Route: `semantic-index/README.md` → `routes/zig-json/topics.md` → leaves.
- Closest worked model: R016 `repos/df4839703a6f66138d77e803/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig:1152-1221`.
- Starting tree: `zig/.zigversion` (pin), `zig/build.zig` and `zig/build.zig.zon` (register the empty module `zig/src/root.zig`), `zig/tests.zig` (import smoke test), `Justfile` recipes `zig-pin`, `zig-watch`, `zig-check`, `README.md` feature grid and Zig section, `zig/README.md`.
- Rules: `AGENTS.md`, `zig/README.md#before-each-feature`, `zig/README.md#three-promises`, `docs/chapters/CHAPTER-0002-headless-zig-harness.md`.

## Overview

This sprint builds the Zig typed-JSON codec as a new implementation. It adds `Codec(T)`, whose schema writer, encoder and decoder are generated at compile time from the destination type, following the architecture in the controlling synthesis.

**Starting point.** Work starts from `dev` with the minimal Zig package:
- `zig/.zigversion` pins Zig 0.17.1.
- `zig/build.zig` and `zig/build.zig.zon` register the module `agent_harness`, rooted at the empty `zig/src/root.zig`.
- `zig/tests.zig` holds an import smoke test.
- `just zig-watch` runs incremental Debug tests. `just zig-check` runs Debug and ReleaseSafe.
- `README.md` and `zig/README.md` are current and advertise no Zig API.

All other Zig code is new sprint work. The sprint adds internal test roots, build and manifest wiring, compile-failure fixtures, and benchmark and fuzz recipes with their entry points, each at the task that first needs it.

The radical choices are made now so that each later optimization is a local change:
- a region-lifetime API with one public decode entry point
- stack-only temporaries across the whole call graph
- a per-node operation family (`decode`, `measure`, `construct`, `skip`, with `capture` reserved) over one typed grammar
- a per-subtree placement mode
- a cursor and sub-reader model
- per-position aggregate layout, with code identity kept apart from storage position identity
- separate kernels for keys, text and numbers

Each seam starts scalar and simple. SIMD, bounded windows, first-read text extraction, candidate-mask narrowing and numeric staging are not implemented. Each is mapped to the file and function where it will go.

**Rules for all work in this sprint.**
- **Read first, use throughout.** The coding agent and every reviewer read the entire verified synthesis before their work, including its bibliography and inventory. They use the whole document and its pinned, cited original sources for inspiration and planning, for implementation or review, and for validation, at every stage. The reading gate in the implementation plan sets out what each must record.
- **No inherited behavior.** There are zero compatibility, migration and parity obligations. No wire rule, ownership choice or API is copied from Go or Rust because that language or its standard library does it that way. Each one is justified from the product, the synthesis, Zig and the actual application. Other implementations are examples or counterexamples only.
- **No historical baselines.** No comparison against earlier scores or other languages. No inherited goldens.
- **The contract is never relaxed.** Zero temporary heap, result ownership, strict validation and generated per-shape specialization hold throughout.
- **Authorization.** Publishing this plan does not authorize executing it. Work starts only on Tyler's explicit instruction to execute.

**Chapter fit.** CHAPTER-0002 needs typed turns that derive a schema from the result type, then validate and decode the answer. This sprint builds that foundation. It advances no session, CLI, route or planner acceptance row.

**Out of scope.**
- Rust and Go, provider routes, session, CLI, workflow and planner APIs, and releases
- Envelope extraction and provider schema-dialect adaptation, including `strict_shape`
- The optimization programme itself, performance targets, blended scores and strategy-switch matrices
- Any public decoding entry other than `decode`, declaration bounds and hints, seed selection and replay tooling

## Use Cases

- **Typed answer decode.** A caller holding one complete immutable answer runs `Codec(Report).decode(attempt.allocator(), input, null)`. It gets a plain `Report` whose slices all live in the result region. The caller owns that lifetime and may overwrite or free the input immediately.
- **Caller with existing storage.** There is no span entry point. The caller wraps its buffer in `std.heap.FixedBufferAllocator` and calls the same `decode`.
- **Fixed shapes.** `Codec(struct { approved: bool, line: u32 })` decodes with zero allocator requests. A fixed-size tagged union with a late tag replays bytes but still makes no request.
- **Batch with rejection.** A caller decodes several answers into one region. Results accepted earlier stay live after a later answer is rejected. Under this sprint's baseline the rejected answer also makes no request.
- **Rejection versus exhaustion.** A malformed answer returns a wire error and fills the diagnostic. A valid answer whose region cannot supply the storage returns `error.OutOfMemory`. The caller can tell the two apart from the error alone.
- **Diagnosable rejection.** A caller that passes a `Diagnostic` gets a reason, the original byte offset (also through replay) and a path of static field names and indices in storage it supplied. No attacker-controlled key is copied.
- **Schema and encode from the same facts.** `writeSchema` and `encode` emit key fragments precomputed at comptime. A value round-trips through encode → decode → encode byte-stably.
- **Declaration-time rejection.** Cycles, ambiguous wire names, tag collisions, unsupported pointers and incoherent presence rules fail compilation at the declaration.
- **Next-sprint engineer.** They pick one optimization, find its seam in `zig/docs/codec-architecture.md`, change one kernel or node, run `just zig-check` for correctness and `just zig-bench` before and after for numbers.

## Architecture

Designed for Zig. All std APIs are verified against the pinned 0.17.1 source in the cache (R298) before use, because model memory of this compiler version is unreliable.

**Public surface (`zig/src/root.zig`).**
```zig
pub fn Codec(comptime T: type) type  // namespace, no instance state
  decode(region: Allocator, input: []const u8, diag: ?*Diagnostic) DecodeError!T
  encode(w: *std.Io.Writer, value: T) EncodeError!void
  writeSchema(w: *std.Io.Writer) !void
```
- `decode` is the only public decoding entry point. `region` is the caller's result allocator. `input` is one complete immutable answer.
- `diag` is an optional output for wire rejections only. Synthesis line 100 asks for a path "where requested", and this is the request.
  - The codec writes it only when it returns a wire rejection. It is never read, and it is untouched on success and on `error.OutOfMemory`.
  - It holds `reason`, `offset` and a path written into a caller-supplied `[]Segment` (static field name or index).
  - Zig has no default arguments, so a caller that wants no diagnostics writes `null` explicitly. The note and `zig/README.md` say so.
- `DecodeError` is an explicit error set, which recursive helpers need. `error.OutOfMemory` is distinct from every wire rejection.
- `root.zig` does not re-export internal modules. Unit tests and the benchmark's measure-walk pass reach them through a build-only module rooted at `zig/src/internal.zig`. The coder confirms on the pinned compiler that each compilation sees a source file through one module only.

**Ownership and lifetimes (three promises).**
- *Allocate by lifetime.* Every allocator request is final-purpose result storage in the caller's region. There is no free, resize or remap, and no temporary heap anywhere in the call graph (synthesis 89–93, and `temporary heap requests = 0` at 474).
- *Communicate by value.* The input is borrowed for the call. Every retained byte is copied into the region. No input slice escapes.
- *Join before returning.* The decoder is synchronous and single-owner, with no threads, globals or callbacks. Concurrent decodes share only immutable generated data.

**Permanent contract and current baseline.** The note keeps these apart, and so do the tests.

| Property | Standing |
|---|---|
| Zero temporary heap. Requests are result storage only. No free, resize or remap. | Permanent (synthesis 89–93, 468–477) |
| Results accepted earlier in a region survive a later rejection. | Permanent |
| A fixed shape or a zero-byte result makes no request. | Permanent (synthesis 477) |
| A nonempty dynamic result makes exactly one request of exactly the measured size. | Baseline of this sprint's size-and-fill mode (synthesis 477 says an exactly sized aggregate "can use one") |
| A malformed input makes no request, because the measure walk validates fully first. | Baseline. Synthesis 528 offers full prevalidation as available, not required. |

A later finish-locally mode may request final storage before the whole answer is validated. A caller then isolates a retry with a private attempt lifetime. Tests for baseline rows are named as baseline tests, so a later sprint can change them without touching permanent ones.

**Code identity and storage position identity** (synthesis 34, 182, 525). These are two separate identities and the fact layer records both.
- *Code identity.* A node is interned by type plus effective wire rules. Identical types with identical rules share one set of generated routines, however many places use them.
- *Position identity.* Each list position in the type graph that can overlap another gets its own identity, total, region and cursor. Two positions never merge just because their native element types match (line 182).
- *Coalescing.* Positions are coalesced only after a proof that their runs cannot interleave. This sprint coalesces nothing except decoded text, which shares one byte region because a decoded string contains no child allocations (line 182).
- *Why it matters.* An open list owns a contiguous run of its position's region. A descendant that appended to the same region while that run was open would break the cursor-subtraction binding.

**Placement.** The placement mode is a comptime fact of each subtree, not a root-wide switch (synthesis 121–125). A dynamic descendant never forces every shape through two full traversals.

| Mode | This sprint | Use |
|---|---|---|
| Place now | Implemented | Fixed subtrees write directly into their destination, at the root or inside a dynamic parent |
| Size the region and fill | Implemented, scalar | Subtrees with dynamic descendants: measure, one exact request, construct |
| Finish locally | Reserved in the mode enum and the note | Bounded windows (5) and first-read text (6) |

- **One measurement owner per region.** This sprint has one result allocation per decode, owned by the single measure call in `root.zig`. Construction never measures. Children claim space from their own position's cursor (synthesis 123, 387). A test-only counter proves measure runs once per dynamic decode and never for a fixed shape.
- **Private measure function** (`region.zig`). It returns per-position counts, decoded text bytes and the layout: offsets, padding, alignment and total. `decode` consumes that same result, so the public path adds no traversal.
- **Layout** follows synthesis 167–217. Totals are per list position across occurrences, keyed by position identity. Position regions are sorted by descending alignment at comptime. Arithmetic is checked. Slices are bound by cursor subtraction at list close, and every final cursor is verified against its total. A mismatch is a decoder fault and never a returned slice.
- Lists of zero-sized elements keep logical counts and take no bytes.
- The per-position aggregate design is the synthesis's proposal, not a proven design (line 525). The note labels it so.
- Nodes ask their children for their mode. A later sprint can switch one subtree to local completion, SIMD measurement or first-walk extraction without changing its ancestors or the readers.

**Modules and seams.** Production files are `zig/src/*.zig` other than `*_test.zig`, `unit.zig` and `internal.zig`. They contain no `test` blocks.

| Module | Responsibility this sprint | Later mechanisms that land here |
|---|---|---|
| `facts.zig` | One comptime walk over `@typeInfo`. Interns code nodes keyed by type plus effective wire rules, so a repeated child is shared code. Separately assigns a storage position identity to every list position that can overlap another (synthesis 34). Records wire names, tag, presence and nullability, allowed initial bytes, size and alignment, dynamic descendants, list positions, structural depth, key-to-variant sets, placement mode, and per-subtree string count (exact, maximum or unbounded). Emits all compile errors. | Bounds, hints, decoded-byte bounds, numeric classes, proofs that let positions coalesce (4, 6, 10, 12) |
| `cursor.zig` | Immutable slice plus position, whitespace, delimiter expectation, checkpoint as offset, bounded sub-reader with absolute base and exclusive end that must be fully consumed | Block carry for SIMD (7, 8) |
| `key.zig` | Predicted next-field `"name":` token compare. Exact fallback that matches escaped spellings by streaming decode-compare against static names, with no key buffer. Seen and required masks. | Wider prediction, hashing for wide shapes (2, 12) |
| `text.zig` | Scalar string kernel with three separate jobs: find the end, validate and measure decoded length, emit into final bytes | SIMD per job, first-read emit (6, 7) |
| `number.zig` | Strict JSON number lexer, separate from conversion. Integers at declared width and sign, 1–64 bits. Floats at `f32` or `f64` behind one function. | Fused kernels, dense arrays, staging (10, 11) |
| `skip.zig` | Iterative, string-aware boundary finder with a delimiter stack in a stack array sized by shape-derived depth. Proves extent only. | Structural masks without a tape (8) |
| `node.zig` | Per-node `decode`, `measure` and `construct` for struct, union, optional, slice, fixed array, enum, text and scalars. One typed grammar with a comptime action parameter. Union probe and branch selection are separately callable. | Bounded windows (5), mask narrowing (9), capture (10, 14) |
| `region.zig` | Private measurement result, layout, one typed region and cursor per position identity, claim-before-write checks, final verification | Local exact placement, text pool, length table, windows (3–6) |
| `encode.zig`, `schema.zig` | Writers over the pinned std writer with comptime-concatenated key and punctuation fragments | Provider projections (13) |
| `diag.zig` | Shared cold error construction, reason enum, path segments | — |

Kernels (`key`, `text`, `number`, `skip`, `cursor`) take no allocator parameter. `Allocator` appears only in `root.zig` and `region.zig`.

**Unions and late tags** (synthesis 359–387).
- *Tag first.* If the discriminator is the first member, select and continue from the cursor (R050 `_core.c:19840-19849`).
- *Tag later.* A copied cursor probes the object from its opening brace:
  1. For each member it compares the key with the discriminator name using the exact key matcher.
  2. It passes every other value with `skip`. It records the tag value's site and rejects a second tag.
  3. It continues to this object's matching `}`. The offset just past that brace is the exclusive end.
- *Replay.* With the tag and the half-open span `[open, end)` known, the selected variant's reader runs once over that span in a sub-reader that must finish exactly at `end`. Absolute offsets are preserved. The outer cursor then resumes at `end` and never moves backwards (synthesis 375, R035 `json_parser.c:1039,1098`).
- *No speculation.* The probe is structural only. It never runs a typed `decode`, `measure` or `construct` for any candidate. Nested unions inside skipped values are skipped like any other value and probed only when the selected parent reader reaches them (synthesis 387).
- *Bounded probe.* The delimiter stack holds object and array kinds, so `[{]}` is rejected. Its capacity is the largest structural depth any variant allows below this point, a comptime fact. An opening past that depth is rejected before another entry is used (synthesis 385).
- *Validation.* The selected reader fully validates replayed values and counts the tag in its seen mask. A missing, repeated, unknown or contradictory tag is an error.
- *Passes.* In a dynamic decode, the measure walk probes and measures the selected variant once, charging it to the chosen position once. The construct walk probes again and constructs. Neither re-measures. Revisited bytes are `V` in `O(N + V + R)`, which can approach `N × D` under nested late tags (synthesis 485). The note records this.

**Wire contract** (synthesis 95–100). Each rule gets a row in the architecture note with its justification and the static cases that check it.
- Closed objects, any member order, exact key match including escaped spellings. Duplicate and unknown members are errors.
- Required and nullable are separate questions. A required `?T` still needs its key. An explicitly omittable nullable field maps absence and null to null and encodes null as omission.
- Fixed arrays need exact arity. Enums use declared wire names.
- Integers keep the author's width and sign, including odd widths, signed and unsigned. Strict decimal spelling. `-0` is integer zero. Negative nonzero unsigned values, fractions, exponents, overflow and quoted numbers are rejected.
- Floats parse at destination precision, preserve signed zero and subnormals, may round to zero, and reject nonfinite results.
- Exactly one root value, no trailing data, full UTF-8 and escape validation.
- No byte, token or depth caps. Runtime nesting is bounded by the finite type graph.

**Encoder and schema.** Tag-first output, omittable null omitted, negative zero preserved. Invalid UTF-8 and nonfinite floats are encode errors. Writer failures propagate. Schemas are closed with `additionalProperties: false`, separate nullability, fixed-array lengths and constant tags per union branch. Both writers emit directly from the facts, without a generic JSON serializer.

**Declaration language.** A type declares its rules with `pub const json_schema`, carrying `description`, `discriminator`, `require_nullable_fields` and `fields.{required, description}`, read by `facts.zig`. Synthesis line 97 names this declaration. No bounds or hints are added.

**Float conversion.** The lexer accepts only JSON number spellings, so the non-JSON spellings the pinned `std.fmt.parseFloat` accepts never reach it. The pinned slow path saturates long exponents (R298 `fmt/parse_float/decimal.zig:271-310`). Long mantissas with compensating exponents are therefore tested against independent bit expectations. If a case fails or an allocator is reachable, a stack-only correction lands behind `number.zig` in this sprint, with no input length cap.

**Optimization map.** All fourteen appear in the architecture note with seam, status, evidence label, R-numbers and cache lines.

| # | Optimization | Seam | Status this sprint |
|---|---|---|---|
| 1 | Compile away the parser | `facts.zig`, `node.zig` | Implemented |
| 2 | Predict expected keys | `key.zig` | Simple version: one-field prediction plus exact fallback |
| 3 | Final-purpose allocation | `region.zig`, `root.zig` | Implemented |
| 4 | Aggregate totals | `facts.zig` position identities, `region.zig` measure and layout | Simple scalar version, labelled unproven |
| 5 | Bounded windows | `node.zig` list builder, finish-locally mode | Deferred |
| 6 | First-read text and bounded strings | `text.zig` emit job, `region.zig` text pool and length table, finish-locally mode | Deferred as a named experiment (below) |
| 7 | SIMD string jobs | `text.zig` three jobs | Scalar |
| 8 | Structural counts | `skip.zig`, measure count kernel | Scalar, no tape |
| 9 | Union narrowing | `node.zig` probe and select, key-to-variant facts | Tag-first and bounded replay. Masks deferred |
| 10 | Numeric staging | `number.zig` lexer and convert split, `capture` | Deferred |
| 11 | Fused numbers | `number.zig` | Strict lex and exact scalar conversion |
| 12 | Prediction versus validation | `key.zig`, `facts.zig` | Acceptance checks shared. No hints |
| 13 | Schema and writer from facts | `encode.zig`, `schema.zig` | Implemented |
| 14 | Composition | Per-subtree placement mode | Two modes implemented. Selective retention deferred |

**Outstanding experiment: bounded strings (optimization 6, synthesis 298–327).** Not implemented this sprint. It stays recorded as outstanding until evidence settles feasibility, cost and value.
- *What it is.* When a subtree's string count is known or has a small proven maximum, keep a stack array of compact decoded lengths or exclusive end offsets. With stable contiguous result storage available, validate and unescape each retained string straight into it during the first read. Later, bind slices from the saved lengths. The text is never decoded or copied a second time. The aim is a single traversal where shape and placement permit. A later traversal may still be needed to construct other rows.
- *Two separate bounds.* The count bound sizes the stack table. A separate decoded-byte bound, or sufficient supplied storage, establishes room for the text. Neither implies the other (line 316).
- *Facts it needs.* The per-subtree string count from `facts.zig`, computed this sprint. A decoded-byte bound, which needs declaration syntax this sprint does not add, or caller-supplied storage. A compact entry width derived from the byte bound (line 325).
- *Where it fits.* The finish-locally mode, the `text.zig` emit job (already separate from measure), and a stable text pool plus length table in `region.zig`. A root that demands one exact slab cannot use it unless the pool is already reserved (line 163).
- *Rules.*
  - Preserve encounter order or carry a field association, because replay can reorder strings (line 312).
  - Keep encoded and decoded lengths distinct. The quoted literal A occupies three input bytes, while its quoted six-character Unicode escape occupies eight. Both produce one decoded byte. A decoded length therefore cannot be used to skip an encoded token (line 325).
  - Retain values only, never keys, tags or enum spellings. Omitted and null fields add no entry. Empty strings stay distinct from absent and null.
  - Check table capacity before writing, even on malformed input. When the table or the buffer fills, fall back to counting or replay. A full buffer is never a wire error.
  - No temporary heap, arbitrary wire limits, hidden growth or relocation.
- *How to test.* The static suite and streaming provider run unchanged. Added cases:
  - members in permuted order
  - escape-heavy strings whose encoded and decoded lengths differ
  - the quoted literal A beside its quoted six-character Unicode escape: three and eight input bytes consumed, one decoded byte each, with the reader advancing by the encoded length
  - equal-length strings swapped by a late tag
  - exact count bound and one string past it
  - exact byte bound and one byte past it
  - empty versus absent versus null
  - a check that each text byte is written once and its address never changes
  - the allocation accounting assertions
- *Evidence needed first.* `just zig-bench` prints the measure walk's time beside total decode time for dynamic workloads. That number says how much the first traversal costs before anyone invests in removing it. SIMD measurement may make it small.

**Stack accounting.** The note states the explicit-local stack cost per shape class (synthesis 477–481): one counter and cursor per position identity, masks per open object, the delimiter stack, and the float workspace.

## Implementation Plan

Ordered. Each task leaves the tree compiling under `just zig-watch`. Nothing starts until Tyler explicitly authorizes execution.

**Reading gate (applies to tasks 3, 6, 13 and 22).** It binds the coding agent and every reviewer. A reviewer added or substituted later meets it in full before any of their findings or approvals count.
- **Read first.** Read the committed synthesis from line 1 to line 5,576 before starting work. This includes the discussion record and the whole bibliography and inventory. State the digest of the copy read.
- **Use throughout.** Use the entire document and its referenced original sources for inspiration and planning, for implementation or review, and for validation, at every stage of the sprint.
- **Work independently.** Each role opens the sources itself. Copying another role's record does not count.
- **One compact record per role and stage** in `zig/docs/codec-evidence.md`. Each role has one section with one table per stage (design, progress, final). Each row is a single source-to-decision and source-to-test line:
  - synthesis section and lines
  - R ID, cache revision and `path:lines` opened
  - what was adapted, or the source's limitation
  - the decision it supports (file and function)
  - the test that checks it
- **Link, do not repeat.** The record is the only place this evidence is written. The architecture note's trace table, review findings, reviewer reports and the PR body link to record rows. They do not restate them.
- **Cover both directions.** Every row names a decision and a test. A row with no test yet says which task adds it.
- **Record gaps honestly.** If no source establishes a point, or the source is not in the cache, the row is marked `gap`. It says what was searched and carries the synthesis's own label (proposal or Hypothesis). No citation is invented. Known gaps: per-position aggregate layout, first-read extraction, the numeric split, and the leads outside the cache.
- **Three stages.** Rows are added at design review, at the progress recheck and at final verification. One late attestation does not satisfy the gate.

1. **Set up.**
   - Create a read-write task worktree from `dev` on Bob. Do not use read-only plan mode. Confirm Zig 0.17.1 with `just zig-pin`.
   - Start `just zig-watch` in the background and confirm it is green on the starting tree. Keep it running for the whole sprint and check its output after every change.
   - Use the root checkout's `.agents/token-cache.local.json` (`cache_root` = `/home/tyler/src/agent-harness-token-cache`).
2. **Commit the synthesis.** Copy it verbatim to `zig/docs/research/zig-json-codec.md`. Verify SHA-256 `49820a9468a140574dbf63ea29af240a0cf4e1a2604f5cb763cdfe73278bb351` and 5,576 lines. Record the digest in `zig-json-codec.md.sha256` beside it. Add `docs` to the `paths` in `zig/build.zig.zon` if the package should carry it. This is the first commit. All later line references use this copy.
3. **Coder reads the whole synthesis** under the reading gate and opens the coder section of the evidence record.
4. **Worked-example pass** per `zig/README.md#before-each-feature`.
   - Open every passage under "Specific lines to inspect" (synthesis from 547) and the "Read this location first" table (530–545).
   - Open every cache range listed under Key sources in Dependencies.
   - Record what fits, what transfers only in part, and what was not found. Example: R298 `Args.zig:479-506` uses growing lists, so only its slice-binding step transfers.
5. **Write the design note** `zig/docs/codec-architecture.md` and commit it. Push the branch. Do not open a PR. The note contains:
   - the public surface, the diagnostic's role, the three promises, the permanent-versus-baseline table and the module seam table
   - the code-identity versus position-identity rule, with the coalescing rule and its citations (synthesis 34, 182, 525)
   - the late-tag probe and replay steps, with the pass and revisit accounting
   - a wire-rule table: rule, justification from product, synthesis, Zig or application, and the tests that check it
   - a trace table with one row per synthesis heading in lines 13–563, one per optimization 1–14 and one per bibliography subsection. Columns: decision or "no effect, because…", seam (file and function), status, evidence label (Adopt, Choice, Hypothesis), and a link to the evidence-record rows
   - the bounded-strings experiment entry as specified in Architecture
6. **Design review before code.** Each reviewer (claude and codex) meets the reading gate, then reviews the design note in the pushed branch.
   - Each checks the fact layer (15–44), wire contract (95–106), storage (79–93), subtree operation (108–165), aggregate layout (167–217), optimization 6 (298–327) and optimization 9 (359–387) against the note, line by line.
   - Each adds its design-stage table to the evidence record and reports findings. A finding cites a synthesis section or R ID with cache lines, or links a record row. A finding about build or project behavior may stand on direct project evidence.
   - The coder answers every finding with a change or a cited reason. No codec source lands before both reviewers accept the design.
7. **`facts.zig` with the internal roots and build wiring.**
   - Add `zig/src/internal.zig` as the root of a build-only internal module and `zig/src/unit.zig` as the unit-test root. Extend `zig/build.zig` so `check` runs `tests.zig` and `unit.zig` in Debug and ReleaseSafe, and so the default step still runs Debug tests for the watcher. Confirm on the pinned compiler that each compilation sees a source file through one module only.
   - Add a compile-failure harness to `zig/build.zig`: each fixture under `zig/tests/compile_fail/` must fail to compile with an expected message, as part of `check`.
   - Update `paths` in `zig/build.zig.zon` for every new top-level path the package needs.
   - Build the interned fact table and every compile error with a path-bearing message: cycle, ambiguous or duplicate wire name, discriminator collision, unsupported pointer, nested optional, omittable non-nullable, bad metadata, integer width outside 1–64, float other than `f32` or `f64`. Add one compile-failure fixture per error.
   - Assign code identities and position identities separately. A comptime test on a shape that uses the same element type at two sibling list positions and at one nested list position asserts one shared code node and three distinct position identities.
   - Confirm `just zig-watch` picks up the new roots and is green.
8. **`cursor.zig`, `diag.zig`, `skip.zig`**, with unit tests in `*_test.zig`. Skip tests cover:
   - strings containing brackets and escaped quotes
   - mismatched closers (`[{]}`, `{[}]`)
   - truncation
   - nesting one past the shape-derived bound
   - a shape whose legal depth exceeds 32
9. **`text.zig` and `number.zig`**, with table tests.
   - Text: every escape, surrogate pairs and lone surrogates, raw controls, overlong and truncated UTF-8. Measured length equals emitted length.
   - Encoded versus decoded length: the quoted literal A consumes three input bytes and its quoted six-character Unicode escape consumes eight. Each measures and emits one decoded byte.
   - Lexer: rejects leading `+`, leading zeros, bare `.`, hex, `inf`, `nan`, underscores and a trailing `.`.
   - Integers: minimum, maximum and one past each at `u1`, `i1`, `u7`, `i7`, `u13`, `i13`, `u63`, `i63`, `u64` and `i64`. Also `-0`, negative nonzero unsigned, fraction, exponent and quoted-number rejection.
   - Floats: signed zero, subnormals, ties at destination precision, underflow to zero, overflow rejected, long mantissas with compensating exponents against hand-computed bits.
   - Record the float finding. Land the correction behind `number.zig` if one is needed.
10. **`key.zig` and fixed-shape `node.zig`.** Struct, optional, enum, scalar and fixed-array readers with the `decode` action. Predicted-key path, exact fallback, seen and required masks. Static cases for these shapes start here and grow with each later task.
11. **`region.zig`, dynamic nodes and `decode` in `root.zig`.** `measure` and `construct` for text and slices, per-subtree placement mode, one region and cursor per position identity, alignment-sorted layout, cursor verification, the single allocation site and the single measure call.
    - **Private measurement tests** call the same internal function `decode` uses, on predetermined inputs. Each asserts hand-calculated per-position counts, decoded text bytes, alignment and padding, and exact total bytes. Each then compares these with the actual allocation request and the final cursors after construct.
    - Cases: both worked layouts from synthesis 169–217, a zero-byte result, escape-heavy text, nested dynamic rows, mixed alignment, and a nonempty list of zero-sized elements.
    - **Same child type at distinct positions.** One shape holds the same element type in two sibling lists and in a list nested inside another list's rows. The test asserts a separate hand-calculated count, region and final cursor for each position, that each returned slice is one contiguous run inside its own position's region, that no two runs overlap, and that the values are correct when the positions' elements interleave in the input.
    - A test-only counter shows one measure per dynamic decode, none for a fixed shape, and none during construct.
12. **Unions.** Tag-first path, then probe and replay as specified in Architecture. Only the selected variant's dynamic descendants are counted. Tests:
    - the probe's exclusive end equals the offset past the matching brace
    - a duplicate tag is rejected
    - a test-only counter shows no typed action runs before selection
    - a late-tag union nested in a late-tag union decodes correctly
13. **Progress recheck.** Each reviewer re-reads the sections that govern the code now present. They check `facts`, the kernels, `node`, `region` and unions against the synthesis and the original passages they opened, add their progress-stage table to the evidence record and report findings. The coder resolves them before going on.
14. **`encode.zig` and `schema.zig`** from the same facts. Tests:
    - omittable null encodes as omission
    - negative zero survives
    - invalid UTF-8 and nonfinite floats are rejected
    - a failing writer propagates its error
    - schema closure, cardinalities, nullability and disjoint constant-tag branches match hand-written expectations
15. **Complete the static fixture suite** (`zig/tests/static/`). Hand-specified wire bytes inline in Zig, each with an independently known value or an expected reason and offset, and storage expectations where relevant. No expectation is produced by the codec. Coverage:
    - ordinary application answers (reviews with findings, reports, tagged batches)
    - primitive and numeric boundaries, including the odd widths
    - nested arrays and records, fixed arrays, the same element type at distinct list positions
    - text and Unicode escapes, multilingual text
    - absent versus null, required versus nullable versus omittable
    - tags first, middle and last, escaped tag spellings, missing, duplicate, unknown and contradictory tags, a union inside a list inside a union
    - truly ambiguous shared payloads, including the keep/flip fixture from synthesis line 383, where changing any one tag changes the leaf type
    - malformed inputs: separators, extra roots, trailing data, duplicate and unknown keys including escaped spellings
    - extreme legal inputs: a string over 4 MiB, 100,000 rows, 32,767 empty objects, heavy whitespace
16. **Streaming fixture provider and fuzz entry** (`zig/fixtures/`), shared by tests, fuzz and benchmark.
    - A family of at least eight comptime-known shapes spanning fixed, dynamic, nested and tagged cases.
    - Each shape has a handwritten `generate` that produces a known typed value and a handwritten `render` that writes equivalent JSON with literal wire names. Neither imports `encode.zig` or `facts.zig`. Shared helpers cover only string escaping, number spelling, whitespace and member ordering.
    - It supplies fresh cases continuously in bounded batches. "Streaming" describes delivery. The codec always receives one complete immutable answer.
    - It varies these independently: member order, cardinality, nesting, string length, escape density, multilingual text, numeric values and spellings, discriminator placement and ambiguity, whitespace, omissions and nulls.
    - Oracle checks per case:
      - the decoded value equals the known value, with float bits compared
      - encode → decode → encode is stable
      - `std.json.validate` (tests only) accepts every input the codec accepts
    - Separate invalid path: mutate valid cases (delete, insert, flip, truncate, duplicate a member, swap a closer). Assert no crash, the baseline zero requests on rejection, and that anything accepted is valid JSON and round-trips.
    - `zig build check` runs a bounded number of batches. Add a `fuzz` build step with its own entry point and a `just zig-fuzz` recipe that runs the same paths longer.
    - On failure, print the shape and the failing wire bytes. Seed selection and replay tooling are deferred.
17. **Contract tests.**
    - *Permanent contract.*
      - A wrapping allocator fails any free, resize or remap, across valid, malformed, late-tag and long-float inputs.
      - Zero requests for fixed shapes and zero-byte results.
      - An earlier result survives a rejected attempt in the same region.
      - Decode from a heap buffer, fill it with `0xAA`, free it, then compare the result.
    - *Baseline placement.* Exactly one request of exactly the measured size and alignment for nonempty dynamic results. Zero requests for every malformed input, including a malformed final value and trailing data.
    - *Exhaustion versus rejection.*
      - A valid input with a failing allocator returns `error.OutOfMemory` and leaves the diagnostic untouched.
      - A malformed input with the same failing allocator returns its wire error with the diagnostic filled.
    - *Existing storage.* Decode through a `FixedBufferAllocator` succeeds at exact fit and returns `error.OutOfMemory` one byte short. Guard bytes around the buffer are untouched.
    - *Diagnostics.* Reason, offset and static path asserted for a nested failure, including through replay. Passing `null` works on every path.
    - *Production source check.* A unit test embeds each production file and fails on `std.json`, `std.heap`, `ArrayList`, `BitStack` or `Stringify`, and on `Allocator` outside `root.zig` and `region.zig`. Test files, fixtures and the benchmark are not checked.
    - *Call-graph review.* A written supplement in the architecture note covering diagnostics, malformed lookahead and decimal conversion.
    - *Compile cost.* A 64-field and a 256-field struct instantiate successfully.
18. **Small benchmark** (new `zig/bench.zig`). Add a `bench` build step and a `just zig-bench` recipe.
    - One ReleaseSafe run prints one table: workload, ns/value, MB/s, allocations/value. Workloads: small review, typical review, tagged batch, dense numbers, escaped prose.
    - Batches come from the fixture provider with one constant in-source seed, so two runs see the same prepared batches. There are no flags.
    - Generation and correctness checks happen outside the timed region. The timed region includes result allocation and consumes the decoded result. The table header states how cleanup is treated.
    - Allocation counts come from a separate instrumented pass, not the timed one.
    - For dynamic workloads, a separate pass times the private measure function and prints measure-walk ns/value beside the total.
    - No comparator, threshold, stored results, provenance, tracking or variant machinery. Run it, change code, run it again and compare the numbers.
19. **Docs and wiring.**
    - Complete the trace table, wire-rule table, stack accounting, optimization map and deferred list. Add the coder's final-stage table to the evidence record.
    - Update `zig/README.md` (the public API paragraph, the recipe list with `zig-fuzz` and `zig-bench`, and the explicit-`null` note) and the `README.md` feature grid and Zig section to describe what now exists. No performance claim.
    - Confirm `zig/build.zig`, `zig/build.zig.zon` `paths` and the `Justfile` match the files present.
20. **Verify.**
    - Run `just zig-check` (Debug, ReleaseSafe, compile-failure fixtures), `just zig-fuzz` and `just zig-bench`. Confirm `just zig-watch` is still running and green.
    - Check documentation links: every relative link in `README.md`, `zig/README.md`, `zig/docs/codec-architecture.md` and `zig/docs/codec-evidence.md` resolves to a file present at the branch head, and every anchor the new docs use exists.
21. **Open one PR to `dev`**, ready for review (`gh pr create --base dev`). The body is short and links rather than repeats:
    - links to the architecture note (trace table, float finding, stack accounting, call-graph review) and to the evidence record
    - the `just zig-check` output and the first benchmark table
    - deviations from this plan
22. **Final verification.** Each reviewer works from the PR head and adds its final-stage table to the evidence record. That table covers:
    - the digest of the copy they read
    - the fact layer, wire contract, storage, subtree operation and aggregate layout checked line by line against code
    - for each "Specific lines to inspect" passage, the cache `file:line` they opened and the code or test they compared it with
    - a seam audit: for three optimizations of their choice, including optimization 6, the files a future change would touch
    - a check of the coder's `gap` rows by following the cache route themselves

    The reviewer's report on the PR lists findings and a verdict and links to those rows. Findings are cited as in task 6. The coder answers every finding with a fix or a cited reason. If the head changes, reviewers recheck the changed parts.
23. **Land and clean up.** Merge into `dev`. In the root checkout run `git fetch origin dev && git merge --ff-only origin/dev`. No Rust reinstall. Stop `zig-watch` and remove the task worktree.

If the sprint cannot meet every item in the Definition of Done, the coder stops and reports to Tyler. Nothing is cut silently.

## Files Summary

| Path | Action |
|---|---|
| `zig/docs/research/zig-json-codec.md`, `zig-json-codec.md.sha256` | Add, first commit: the synthesis verbatim and its recorded digest |
| `zig/docs/codec-architecture.md` | Add: design, permanent-versus-baseline table, code and position identity rule, wire-rule table, trace table, optimization map, bounded-strings experiment, stack accounting, call-graph review, deferred list |
| `zig/docs/codec-evidence.md` | Add: one section per role (coder, each reviewer) with one compact table per stage (design, progress, final). Other documents link here. |
| `zig/src/root.zig` | Extend the empty module: `Codec(T)` with `decode`, `encode`, `writeSchema`. The single allocation site and single measure call. |
| `zig/src/facts.zig` | Add: comptime fact layer with shared code nodes, separate storage position identities and all declaration errors |
| `zig/src/cursor.zig`, `skip.zig`, `diag.zig` | Add: cursor and sub-reader, delimiter-stack boundary finder, diagnostics |
| `zig/src/key.zig`, `text.zig`, `number.zig` | Add: key selection, string kernel, strict number lexer and conversion |
| `zig/src/node.zig`, `region.zig` | Add: per-type operation builders, union probe, private measurement, per-position regions and cursors, layout and placement |
| `zig/src/encode.zig`, `schema.zig` | Add: fact-driven writers |
| `zig/src/internal.zig`, `unit.zig`, `*_test.zig` | Add: build-only internal module root, unit-test root, private unit tests including measurement tests and the production source check |
| `zig/tests.zig` | Extend: keep the import smoke test and become the root for the public tests |
| `zig/tests/static/*` | Add: hand-specified static fixture suite |
| `zig/tests/*.zig` | Add: contract tests (allocation, ownership, diagnostics, existing storage) |
| `zig/tests/compile_fail/*` | Add: one compile-failure fixture per declaration error |
| `zig/fixtures/*` | Add: shape family, handwritten generators and renderers, batch provider, mutation path, fuzz entry point |
| `zig/bench.zig` | Add: small benchmark entry point |
| `zig/build.zig` | Extend: internal module, unit-test root, compile-failure harness (task 7), `fuzz` step (task 16), `bench` step (task 18). The default step keeps running Debug tests for the watcher. |
| `zig/build.zig.zon` | Update `paths` for the new top-level files and directories |
| `Justfile` | Add `zig-fuzz` (task 16) and `zig-bench` (task 18). `zig-pin`, `zig-watch` and `zig-check` keep working. |
| `README.md` (feature grid, Zig section), `zig/README.md` (API paragraph, recipes) | Update to describe the new codec, the new recipes and the explicit-`null` note |

No Rust or Go file changes.

## Definition of Done

Every item is required. None is conditional.

**Architecture**
- [ ] `Codec(T)` exposes exactly `decode`, `encode` and `writeSchema`. No other public decoding entry exists, and `root.zig` re-exports no internal module.
- [ ] `decode` takes the result allocator, one complete immutable input and `?*Diagnostic`. The note and `zig/README.md` state that callers pass `null` explicitly and that the diagnostic is written only on wire rejection.
- [ ] `node.zig`, `encode.zig` and `schema.zig` take wire rules only from `facts.zig`.
- [ ] The placement mode is a per-subtree fact. A test shows a fixed subtree inside a dynamic parent is written directly during construct.
- [ ] Code identity and position identity are separate facts. A comptime test shows one shared code node and distinct position identities for the same element type used at two sibling list positions and one nested list position.
- [ ] The production source check passes: no `std.json`, `std.heap`, `ArrayList`, `BitStack` or `Stringify` in production files, and `Allocator` appears only in `root.zig` and `region.zig`.
- [ ] Every declaration error in task 7 has a compile-failure fixture that runs in `just zig-check`.

**Contract**
- [ ] Permanent contract tests pass:
  - no free, resize or remap on any input
  - zero requests for fixed shapes and zero-byte results
  - an earlier result survives a rejected attempt
  - the result compares equal after the input is overwritten and freed
- [ ] Baseline placement tests pass, and are named as baseline: exactly one exact-size aligned request for nonempty dynamic results, and zero requests for every malformed input.
- [ ] A valid input with a failing allocator returns `error.OutOfMemory` with the diagnostic untouched. A malformed input with the same allocator returns its wire error with the diagnostic filled.
- [ ] The private measurement tests pass against the same internal function `decode` uses. Hand-calculated per-position counts, text bytes, padding, alignment and totals equal the measured values, the actual allocation request and the final cursors. Cases: both worked layouts, a zero-byte result, escapes, nested dynamic rows, mixed alignment and zero-sized elements.
- [ ] The same-child-type test passes: each of the distinct positions has its own count, region and final cursor, every returned slice is one contiguous run in its own position's region, no runs overlap, and values are correct when the positions interleave in the input.
- [ ] Counter tests show one measure per dynamic decode, none for fixed shapes, none during construct, and no typed action before union selection.
- [ ] Decode through a fixed-buffer allocator passes at exact fit and fails with `error.OutOfMemory` one byte short, with guard bytes intact.
- [ ] Errors report reason, byte offset and static path in caller storage, including through replay.
- [ ] Late-tag tests pass: the probe end equals the offset past the matching brace, a duplicate tag is rejected, and nested late-tag unions and the keep/flip fixture decode correctly.
- [ ] The skip walker rejects `[{]}`, `{[}]` and nesting past the shape-derived bound, and accepts a legal shape deeper than 32.
- [ ] Integer tests pass at the minimum, maximum and one past each for `u1`, `i1`, `u7`, `i7`, `u13`, `i13`, `u63`, `i63`, `u64` and `i64`.
- [ ] The text kernel test passes for encoded versus decoded length: the quoted literal A consumes three input bytes, its quoted six-character Unicode escape consumes eight, and each yields one decoded byte.
- [ ] The lexer rejects every non-JSON spelling in task 9. Long-mantissa cases match hand-computed bits. The float finding is recorded as either "pinned converter sufficient" or "correction landed".
- [ ] Encoder tests pass for negative zero, invalid UTF-8, nonfinite floats and writer failure. Schema tests pass for closure, cardinalities, nullability and tagged branches.

**Fixtures and measurement**
- [ ] The static suite covers every category listed in task 15, with wire bytes and expectations written by hand.
- [ ] The streaming provider covers at least eight shapes and varies every listed dimension. It imports neither `encode.zig` nor `facts.zig`. A bounded number of batches passes in `just zig-check`.
- [ ] The mutation path runs in `just zig-check` and for longer under `just zig-fuzz`. A failure prints the shape and wire bytes.
- [ ] `just zig-bench` prints one table with ns/value, MB/s and allocations/value for the five workloads, plus measure-walk ns/value beside the total for dynamic ones. The first table is in the PR. No threshold, stored result, comparator, tracking machinery or flag exists.

**Evidence**
- [ ] The committed synthesis matches SHA-256 `49820a94…bb351` and has 5,576 lines.
- [ ] `zig/docs/codec-evidence.md` has one section for the coder and one for each reviewer. Each states the digest read and has one compact table at each of the design, progress and final stages. Each row carries section and lines, R ID, cache revision and `path:lines` (or a `gap` entry saying what was searched), adaptation or limitation, the decision, and the test.
- [ ] The evidence appears once. The trace table, review findings, reviewer reports and the PR body link to record rows and do not restate them.
- [ ] The design was accepted by both reviewers before task 7 began. The progress recheck took place before task 14.
- [ ] `zig/docs/codec-architecture.md` has a trace row for every synthesis heading in lines 13–563, every bibliography subsection and all fourteen optimizations. Each row has a decision, seam, status, evidence label and record link.
- [ ] The wire-rule table justifies every rule from the product, the synthesis, Zig or the application, without appeal to Go or Rust.
- [ ] The bounded-strings entry states its seam, the separate count and byte bounds, required facts, rules, test plan and the evidence needed. It is marked outstanding.
- [ ] Each reviewer's final-stage table names the sections and passages checked with cache lines and includes a three-optimization seam audit with optimization 6. All findings are resolved or answered with citations.

**Delivery**
- [ ] `just zig-check` passes in Debug and ReleaseSafe on Bob with Zig 0.17.1, with output attached to the PR.
- [ ] The tree compiled under a running `just zig-watch` at every task boundary, and the watcher still works with the new roots.
- [ ] `zig/build.zig`, `zig/build.zig.zon` `paths` and the `Justfile` match the files present. `just zig-fuzz` and `just zig-bench` run from the repository root.
- [ ] The README grid and `zig/README.md` describe what exists, with no performance claim. Every relative link in `README.md`, `zig/README.md` and the two new docs resolves at the PR head.
- [ ] One PR is merged into `dev`, the root checkout is fast-forwarded, the watcher is stopped and the worktree is removed. No Rust or Go file changed.

## Risks & Mitigations

| Risk | Mitigation |
|---|---|
| Scope: a full codec, two fixture systems and a benchmark in one sprint | Seams start scalar. Masks, windows, SIMD, staging and first-read text are deferred by design. If the Definition of Done cannot be met, the coder stops and reports to Tyler. |
| The aggregate layout is an unproven proposal (synthesis 525) | Placement lives in `region.zig` and the per-subtree mode. Readers share one grammar, so a move to local placement changes placement and not readers. The note labels it unproven, and the benchmark reports what the measure walk costs. |
| Two list positions with the same element type get merged into one region, so interleaved runs corrupt slices | Position identity is a separate fact from code identity. Nothing but text is coalesced this sprint. The comptime identity test and the same-child-type measurement test both check it. |
| Baseline promises harden into permanent ones and block first-read extraction | The note and the tests separate permanent rows from baseline rows. Baseline tests are named as such. |
| Measure and construct walks disagree | One grammar with a comptime action. Cursor-equals-total is a hard fault. The private measurement tests and the streaming provider both exercise it. |
| The probe grows into speculative decoding, or passes multiply | The probe calls only `skip` and the key matcher. A counter test shows no typed action before selection. One measure call per region. |
| Replay revisits bytes under nested late tags (`V` up to `N × D`) | Recorded as the correctness baseline with work stated as `O(N + V + R)`. The mask seam is reserved in the key-to-variant facts and the probe step. |
| The pinned float converter mishandles long compensating exponents, or a helper allocates | Strict lexer first. Long-mantissa tests against hand-computed bits. The source check and allocation tests catch heap use. A correction lands behind `number.zig` if needed. |
| A source file ends up in two modules and the build fails | Internal access goes through one build-only module. The coder confirms the arrangement on the pinned compiler in task 7. |
| New build roots break the incremental watcher | Each wiring change (tasks 7, 16, 18) ends with a check that `just zig-watch` rebuilds and is green. The default step keeps running Debug tests. |
| Handwritten renderers drift from the codec's wire names | That independence is the point. A mismatch fails on the first batch, and the static suite pins the names by hand. |
| Random cases fail without a replay tool | Bounded batches, and the failing shape and wire bytes are printed. Seed replay is an explicit later item. |
| The benchmark grows into infrastructure | One file, one table, one constant seed, no flags. Reviewers reject ledgers, variants, tracking and stored results. |
| Optimization 6 is forgotten once the baseline works | It has its own entry in the note, a row in the map, a reserved placement mode, a place in every reviewer's seam audit and a line in Open Questions. |
| "Read everything" becomes a box-tick | Per-role records at three stages need opened source lines, an adaptation note, a decision and a test per row. Reviewers open the passages themselves and check the coder's gap rows. |
| Evidence paperwork is duplicated across note, reports and PR | One record per role and stage in `codec-evidence.md`. Everything else links to it. |
| A source does not support a decision | The row is marked `gap` with the synthesis's own label. No citation is invented. |
| Cargo-culting from Go or Rust | The wire-rule table demands a justification per rule. Reviewers reject "the other implementation does it". |
| Comptime cost on wide or deep shapes | Intern code nodes once, share cold routines, and compile 64-field and 256-field structs in the check. |
| Zig 0.17.1 API drift from model memory | Verify every std API against the cached pinned revision (R298) and cite the lines. |

## Dependencies

- **Execution authorization.** Tyler's explicit instruction to execute. Publication of this plan does not supply it.
- **Base.** `dev` containing the minimal Zig package described under Starting point in the Overview. No dependency on Rust or Go work in either direction.
- **Machine and toolchain.** Bob (`x86_64-linux`), Zig 0.17.1 per `zig/.zigversion`, `just`, `gh`.
- **Synthesis.** `/home/tyler/.codex/visualizations/2026/12/14/01a27588-9419-7d03-8648-b52ef9a2fd00/zig-json-codec.md`, 5,576 lines, SHA-256 `49820a9468a140574dbf63ea29af240a0cf4e1a2604f5cb763cdfe73278bb351`. The path is needed only until task 2 commits the file.
- **Mission Control cache.** `/home/tyler/src/agent-harness-token-cache`, reached through the root checkout's `.agents/token-cache.local.json` because task worktrees lack the pointer. No sync is required.
- **Key sources** (paths under the cache root's `repos/`).
  - R016 `df4839703a6f66138d77e803/443bd1c3…`: `src/decode.zig:1097-1105,1152-1221`, `src/encode.zig:206,290-349`
  - R050 `8a361a43…`: `src/msgspec/_core.c:19833-19857`
  - R035 `57bf99bb66ebf845701f2426/7ba78ebc…`: `src/runtime/json_parser.c:1032-1053,1085-1106`
  - R031 `425dccb09a60bb090d15cfad/95af2bda…`: `json.h:2242-2254`
  - R044 `8a6253b1d141d0e0f22f951d/bc55f19d…`: `include/glaze/json/read.hpp:2452-2463,4227-4241`
  - R298 `70ac8e94f0a9ad3faaf9edff/be248cc1…`: `lib/std/process/Args.zig:479-506`, `lib/std/multi_array_list.zig:181-211`, `lib/std/json/Scanner.zig:50-80`, `lib/std/fmt/parse_float/decimal.zig:19-82,271-310`, `lib/std/fmt/parse_float.zig:19-69`
  - R041 `8112a24df5e2e530b132564a/dac4b963…`: `include/sonic/internal/arch/common/x86_common/skip.inc.h:64-90`
  - R051: conformance categories
- **Leads outside the cache.** JSON Tiles, SIMD JSONPath, Arrow and simdjson PR 2042 are optional reading. They are recorded as `gap` rows and are not a gate.
- **Access and reviewers.** Agents need read-write access. The reviewers are claude and codex. Any added or replacement reviewer meets the full reading gate first.

## Open Questions

The interview settled placement, public surface, fixtures and benchmark. What remains:

1. **Diagnostic parameter, flagged for Tyler.** The plan keeps `decode(region, input, diag: ?*Diagnostic)` as the one entry. The interview answer named only the allocator and the input. The optional output is how reason, offset and static path reach a caller without allocation. Zig has no default arguments, so every caller that wants no diagnostics writes `null`. Say so if diagnostics should travel another way.
2. **Float kernel.** Decided by experiment on Bob in task 9: the pinned converter behind the strict lexer, or a stack-only correction if the long-exponent cases fail. The outcome is reported in the PR.
3. **Bounded strings (optimization 6).** Outstanding experiment. Feasibility, cost and value stay open until the benchmark shows what the first traversal costs. A decoded-byte bound needs declaration syntax that this sprint does not add.
4. **Seed selection and replay.** Deferred by decision. The first sprint that needs reproducible random failures adds it.
5. **Deferred surfaces.** A caller-span entry or public measurement, declaration bounds and hints, `strict_shape`, and candidate masks each wait for a caller or an experiment that needs them.
6. **Research file in the package.** Task 2 leaves it to the coder whether `zig/build.zig.zon` `paths` should include `docs`, so the 387 KB synthesis ships with the package or stays repository-only. Say so if you have a preference.
