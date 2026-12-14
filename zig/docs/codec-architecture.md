# Typed JSON for Zig answers

[CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md) gives the caller a result type before an answer arrives. The same declaration can tell a provider what to produce, recognize a complete answer and write it again. This is the design for [Sprint 0016](../../docs/sprints/SPRINT-0016.md). The [trace table](#trace-table) connects the [synthesis](research/zig-json-codec.md) to the [source and test record](codec-evidence.md).

## Caller contract

`Codec(T)` is a namespace. Its three operations are

```zig
pub fn decode(region: std.mem.Allocator, input: []const u8, diag: ?*Diagnostic) DecodeError!T
pub fn encode(w: *std.Io.Writer, value: T) EncodeError!void
pub fn writeSchema(w: *std.Io.Writer) !void
```

The caller frames one immutable answer, keeps it readable through the call and can immediately reuse it afterwards. Pass `null` explicitly to omit diagnostics. Otherwise initialize the diagnostic with a writable segment buffer. Only a wire rejection writes output. The decoder never consults old output fields. It records a reason, zero-based original byte offset and a path of static field names and zero-based indices. If space runs out, keep the prefix and report the full depth. Unknown keys never enter the path. Success and `error.OutOfMemory` leave the diagnostic and its backing storage untouched. OOM is distinct from every wire error.

Allocate by lifetime. A region owns all dynamic result bytes. A fixed buffer works through `std.heap.FixedBufferAllocator`, with space for any initial alignment adjustment. Release the region as a whole. Interior slices cannot be freed individually. Communicate by value. Copying plain T shares that lifetime, so a longer-lived recipient must take the region or copy reachable data. Join before returning. The synchronous reader has one owner, no mutable globals, callbacks or workers. Independent calls share immutable generated data. The caller controls cancellation between calls and joins all users before resetting storage.

| Guarantee | Scope |
|---|---|
| Only final result storage, zero temporary heap across all helpers, no free, resize or remap | Permanent |
| Fixed shapes and zero-byte results make no request. Earlier results survive rejection | Permanent |
| One exactly sized aligned request for nonempty dynamic output | Scalar baseline |
| Complete typed validation through trailing whitespace before any request, including on late tags | Scalar baseline |

A future early placement experiment may consume final-purpose space before rejection. Isolate retries in a private lifetime in that case. Nothing permits resetting an older answer.

## One graph and separate storage positions

`facts.zig` walks Zig 0.17.1's parallel names, types and attributes at comptime. Check the active path for cycles before reusing a completed node. Use Zig type identity for a description with identical effective rules. Type-level declarations belong to that type. Presence and field descriptions belong to the enclosing edge. Pass position bases as data to shared generated routines. Specializing a reader on the entire ancestry would multiply code for repeated children.

Each description records kind, accepted initial bytes, ordered wire names and quoted fragments, tags and key-to-variant membership, presence and nullability, size, alignment, structural depth, dynamic descendants, placement mode, relative list positions and retained string count. Struct depth includes its object. A flattened union uses its deepest payload object's depth. Optionals add no container. An array or list adds one plus its child depth. A length-zero fixed array stops at one and has no child positions. String counts add across products and multiply across fixed arrays. An optional gives a maximum unless its child contributes zero. Exclusive alternatives take the largest bound, exact only if every branch agrees exactly. A slice of text-bearing children has unbounded count. Use checked arithmetic, including a zero multiplicity for an empty fixed array.

Position identity is separate ([34, 182, 525](codec-evidence.md#aggregate-gap)). Lay out each field's relative positions in declaration order. A child list reserves one position for its native elements plus its descendants. Occurrences across successive elements reuse their schema positions. Two sibling lists of the same child type and a third nested in rows share child code but own three totals, regions and cursors. An open run cannot tolerate a descendant appending to its position. Only text shares a pool, since emitting one string cannot allocate children. Further coalescing would require proof of noninterleaving.

Use declared UTF-8 identifiers exactly, including quoted Zig identifiers. `pub const json_schema` may supply a type description, a union discriminator (default `type`), a struct's `require_nullable_fields` (default true) and `fields.<field>.{required,description}`. Field policy overrides the struct default. Reject misspelled or ill-typed metadata, invalid names, duplicate wire names within one object, discriminator collisions, cycles, unsupported pointers, nested optionals, impossible omissions and unsupported number widths at the offending path. Zig already rejects duplicate native identifiers. Exercise the same wire-name validator directly with duplicate entries in a compile-failure fixture without adding a rename API.

## Reading and placement

`node.zig` specializes one grammar on a comptime action. `decode` writes a known fixed destination. `measure` validates without publishing or writing a value. `construct` fills prepared storage. `skip` locates extent only. Reserve `capture` for later. Each parent consumes separators and its own close. A child consumes one value. Failed predictions leave both position and presence unchanged. Separate first-member and after-comma states prevent trailing commas. Recursive helpers use explicit error sets.

* **Place now.** A fixed root validates directly into a private result. Inside a dynamic shape, measure still checks fixed children. Construct dispatches these children to direct decode at the field or element address.
* **Size and fill.** Only the root owns measurement in this baseline. Call the private `region.zig measure` once. Count selected list elements and decoded text, then check end of input. Rewind for construction. Children never start another measurement.
* **Finish locally.** Reserved for bounded windows and early extraction. No runtime configuration selects methods.

The per-position aggregate is an **unproven proposal**. Sort native regions by descending alignment at comptime, preserving declaration order on ties. Check count increments, alignment rounding, multiplication by native stride and extent addition. Append the byte pool. The base meets the greatest required alignment. Inline fields, including union payloads, already occupy their parent stride. Empty and zero-sized runs keep logical counts without consuming bytes.

During fill, remember the opening element cursor. Check capacity before claiming each slot. Initialize the selected payload before taking a pointer into it. Bind the contiguous initialized run by cursor subtraction at close. Check the byte pool before every write. Exhaustion of a measured extent or a final cursor mismatch is a decoder fault. Never publish a partial result. The report's two sections and two findings occupy 64 and 48 bytes plus six text bytes. The conversation's two messages and two calls occupy 64 bytes each plus eight text bytes on Bob.

## Union selection

Compare the first decoded key with this object's discriminator. A first tag selects a variant and continues at its separator, with the tag marked seen. Otherwise probe on a copied cursor from the opening brace. Compare keys at this level only. Save the tag site, reject a second tag, and skip all other values, continuing through the matching brace. The resulting end is exclusive. The iterative skip stack records expected closing kinds and checks capacity before each push against the maximum structural depth permitted below the object. Escaped quotes and punctuation inside strings cannot close containers.

Resolve the tag, then run only the selected reader once over `[open,end)` in a fresh bounded sub-reader. Preserve absolute coordinates, require exact exhaustion and resume the outer cursor at end. On both paths check the tag in the seen mask and enforce the selected payload's required mask. Assign null to absent omittable fields and reject contradictory members. The probe never runs a typed action on candidate payloads. A skipped nested union is first interpreted when the selected reader reaches it.

Fixed roots have one typed walk. A dynamic root probes and measures the chosen branch, then probes again during its one construct walk. Each selected dynamic position is charged once. For fixed schema and bounded dispatch, input N and payload R cost O(N + V + R) plus layout, where V is additional probe and replay traffic. A leaf under D late tags can be revisited D times, making V approach N × D.

## Wire rules

| Rule | Why | Static check |
|---|---|---|
| One root surrounded only by space, tab, CR or LF. No comments, missing separators or trailing comma | Framing belongs to the adapter. Every byte of the answer needs a meaning. | Empty, extra root, trailing junk, separator errors |
| Closed records in arbitrary order. Exact decoded UTF-8 equality, case sensitive without normalization. Reject duplicate and unknown keys | Producer order can vary. Two spellings of one field must have one meaning. | Shuffled record, escaped duplicate, late unknown |
| Required by default even with Zig initializers. Nullable permits explicit null. Only omittable nullable fields equate absence and null, encoding either as omission | Presence and representable value are independent. A non-nullable field has no absent value. | Missing required optional, override both ways, omission |
| Text slices of u8 hold UTF-8. Validate raw scalars and escapes, pair surrogates, reject raw controls | Owned text must survive reuse and be valid on output. | Multilingual, overlong, truncated, escaped pair and isolated surrogate |
| Other supported slices are lists. Fixed arrays require exact arity, including byte arrays | A native array must initialize every slot exactly once. | Empty, short, exact and long |
| Enum names are strings. Union branches are closed flattened structs with one required constant tag anywhere | Equal-shaped payloads can carry incompatible types. | Unknown enum, escaped tag, missing, repeated, contradictory and nested keep/flip. Task 12 covers an omitted nullable member with tag first and last. |
| Decimal integers of signed or unsigned widths 1–64, including odd widths. Accept minus zero. Reject negative unsigned nonzero, overflow, quoted numbers, fractions and exponents | Preserve author precision. Bound unsigned magnitude by sign before multiplying. Handle signed minimum separately. | Min, max and both neighbors including i1 and u64 |
| Strict JSON number grammar. Convert directly to f32 or f64, preserving signed zero and subnormals. Allow rounding to zero, reject nonfinite results | Destination rounding is observable. General conversion accepts additional spellings. | Ties, underflow, overflow, long compensating exponent, hex, plus and NaN |
| No input byte, token or arbitrary nesting limit | Finite graph bounds active state. Sibling count need not consume stack. | Over 4 MiB, 100,000 rows, 32,767 empty objects, depth over 32 |
| Emit declaration order and tag first with escaped static fragments. Reject invalid text and nonfinite output. Propagate writer failures without flushing | Callers own the sink and may see a partial prefix. Stable output aids prediction. | Short writer, invalid bytes, stable re-encoding |
| Schema preserves descriptions, required names, nullability, closed properties, enum, integer limits, cardinality and disjoint constant-tag branches | One declaration constrains all three products. Schema categories cannot enforce integer spelling or every machine rule. | Handwritten schema expectations and invalid Batch |

## Bounded strings

**Optimization 6 remains outstanding.** First measure the cost of the sizing walk separately beside total dynamic decode time. A faster sizing kernel could leave too little time to recover. Any trial must report capacity reserved, unused space, extra visits, writes and relocations.

A proven count sizes a stack table of decoded lengths or exclusive ends. A separate decoded-byte bound or adequate caller storage establishes a stable contiguous pool. Neither bound implies the other. The latter needs future declaration support or storage provision. Derive entry width from the largest inclusive end, with checked arithmetic. For 200 strings of at most 100 decoded bytes, 20,000 needs 15 bits, so a u16 end table occupies 400 bytes. Absolute source offsets have a different domain.

Use `finish_locally`, `text.zig emit` and a future pool and length table in `region.zig`. Validate and unescape retained text on its first read only when its final address and interpretation are known. A single exact slab cannot do this without prior reservation. Delay ambiguous strings. Preserve encounter order or associate each entry with its field and source position. Bind slices later without moving bytes. Keys, tags, enum spellings, absent and null values add no entry. An empty string does. Check both capacities before writing, including malformed input. Fall back to counting or replay on exhaustion without invalidating existing writes, hidden growth or changing acceptance.

Run the unchanged static and streaming suites plus permutations, dense escapes, equal-length strings reordered by late selection, exact and one-over count and byte capacities, empty versus absent versus null, allocation accounting and instrumented stable addresses with one write per byte. Quoted A consumes three source bytes and quoted `\u0041` consumes eight. Each contributes one byte. A saved decoded length cannot advance the source cursor.

## Trace table

The numbered rows are also the optimization map. Status describes the scalar implementation. The linked records give the R numbers, exact passages and tests. Adopt marks a worked mechanism, Choice a selected alternative and Hypothesis an open proposal.

| Synthesis lines and subject | Decision | Module and seam | Status | Evidence |
|---|---|---|---|---|
| 13 Architecture | Generate three operations per result type | root.zig Codec | Implemented | [Choice](codec-evidence.md#shape) |
| 15–44 Closed graph | Separate node identity from storage edges | facts.zig Shape | Implemented | [Choice](codec-evidence.md#shape) |
| 46–77 Recursive construction | Detect cycles on the active path and share completed children | facts.zig Shape | Implemented | [Adopt](codec-evidence.md#grammar) |
| 79–93 Storage and lifetime | Keep input borrowed only during the call | root.zig decode | Implemented | [Choice](codec-evidence.md#storage) |
| 95–106 Wire contract | Resolve presence once at declaration | facts.zig Shape | Implemented | [Choice](codec-evidence.md#presence) |
| 108–146 Decoding one subtree | A sub-reader owns an exact interval | cursor.zig bounded | Implemented | [Adopt](codec-evidence.md#replay) |
| 148–165 Combined operations | Dispatch each child by placement | node.zig read | Implemented | [Choice](codec-evidence.md#grammar) |
| 167 Worked layouts | Native counts by position with one byte pool | region.zig measure | Implemented proposal | [Hypothesis](codec-evidence.md#aggregate-gap) |
| 169–182 Report | Bind each finding run at close | node.zig read (.list) | Implemented | [Choice](codec-evidence.md#layout) |
| 184–217 Conversation | Sum calls across messages, retain empty runs | region.zig measure | Implemented | [Choice](codec-evidence.md#layout) |
| 219–236 Optimizations | Keep static seams without strategy flags | node.zig read | Implemented | [Choice](codec-evidence.md#grammar) |
| 1 · 238–250 Compile away parser | Emit typed calls and share heavy kernels | facts.zig Shape, node.zig read | Implemented | [Adopt](codec-evidence.md#grammar) |
| 2 · 252–262 Expected key | Try a guarded literal then stream exact fallback | key.zig Members.identify | Scalar | [Adopt](codec-evidence.md#keys) |
| 3 · 264–268 Final-purpose allocation | Reserve exactly once for nonempty dynamic shapes | root.zig decode, region.zig measure | Implemented | [Choice](codec-evidence.md#storage) |
| 270–276 Failure in placement | Keep root private, copy static path only on rejection | diag.zig Frame.report | Implemented | [Choice](codec-evidence.md#replay) |
| 4 · 278–282 Aggregate totals | Distinct position counters with checked layout | facts.zig Shape, region.zig measure | Scalar proposal | [Hypothesis](codec-evidence.md#aggregate-gap) |
| 5 · 284–296 Small windows | Reserve finish_locally and a counting fallback | node.zig read (.list) | Deferred | [Hypothesis](codec-evidence.md#first-gap) |
| 6 · 298–327 First-read extraction | Derive count now, require an independent byte bound for [the experiment](#bounded-strings) | text.zig emit, region.zig Fill.string | Outstanding | [Hypothesis](codec-evidence.md#first-gap) |
| 7 · 329–347 SIMD strings | Separate extent, validation and final output | text.zig findEnd, measure, emit | Scalar, SIMD deferred | [Choice](codec-evidence.md#boundary) |
| 8 · 349–357 Structural count | Use checked closers and typed counts without a tape | skip.zig value, node.zig read (.list) | Scalar, masks deferred | [Choice](codec-evidence.md#masks) |
| 9 · 359–387 Union dispatch | First-tag continuation and bounded probe, preserve membership facts | node.zig probe, select | Narrowing deferred | [Adopt](codec-evidence.md#tag) |
| 10 · 389–410 Numeric staging | Retain ambiguous source until typed replay | number.zig lex, node.zig Action.capture | Staging deferred | [Hypothesis](codec-evidence.md#split-gap) |
| 11 · 412–422 Conversion | Strict spelling, checked magnitude, destination precision | number.zig lex, integer, float | Scalar, dense fusion deferred | [Adopt](codec-evidence.md#number) |
| 12 · 424–445 Predictions | Share validation after hit or miss | key.zig Members.identify, facts.zig Shape | Hints and hashing deferred | [Choice](codec-evidence.md#wide) |
| 13 · 447–453 Schema and output | Emit static fragments directly | encode.zig write, schema.zig write | Implemented | [Adopt](codec-evidence.md#writers) |
| 14 · 455–465 Composition | Direct and size-and-fill, no retained span cache | node.zig read | Selective retention deferred | [Choice](codec-evidence.md#grammar) |
| 467–487 Costs | Count payload separately from stack and revisits | region.zig measure, node.zig probe | Implemented | [Choice](codec-evidence.md#layout) |
| 489–517 Evidence boundaries | Independent typed oracle and isolated timing | fixtures, bench.zig | Implemented | [Choice](codec-evidence.md#fixtures) |
| 519–528 Established versus open | Prevalidate including end, keep aggregate status provisional | root.zig decode | Baseline | [Choice](codec-evidence.md#storage) |
| 530–545 Strongest evidence | Check padded-buffer assumptions individually | text.zig emit | Implemented | [Adopt](codec-evidence.md#text) |
| 547–563 Specific passages | Preserve continuation and absolute coordinates | node.zig probe, cursor.zig bounded | Implemented | [Adopt](codec-evidence.md#replay) |
| 565–629 Discussion | Use plain values and no temporary heap | root.zig decode | Implemented | [Choice](codec-evidence.md#storage) |
| 631–645 Bibliography | Compare mechanisms at pinned revisions | key.zig Members.identify | Reviewed | [Adopt](codec-evidence.md#keys) |
| 646–660 Reading the references | Count mirrors once, no speed premise | bench.zig | Reviewed | [Choice](codec-evidence.md#fixtures) |
| 662–977 Zig readers | Share predicted and fallback field IDs | key.zig Members.identify | Implemented | [Adopt](codec-evidence.md#keys) |
| 979–1575 Other implementations | Adapt backtracking without intermediate contents | node.zig probe | Implemented | [Adopt](codec-evidence.md#replay) |
| 1577–2147 Papers and algorithms | Retain arbitrary-decimal fallback | number.zig float | Correction landed | [Choice](codec-evidence.md#number) |
| 2149–3469 Serialization documents | Vary order for the same values | fixtures render | Implemented | [Choice](codec-evidence.md#keys) |
| 3471–3921 Zig context | Check migration advice against pinned reflection | facts.zig Shape | Reviewed | [Adopt](codec-evidence.md#shape) |
| 3923–4927 Supporting Zig examples | Bind after stabilization and sort by alignment | region.zig measure | Implemented | [Adopt](codec-evidence.md#layout) |
| 4929–5415 Schema and application examples | Test Batch absence independently of nullability | schema.zig write | Implemented | [Choice](codec-evidence.md#presence) |
| 5417–5576 Inventory reconciliation | Excluded and unavailable entries establish no implementation claim | No runtime effect | Reviewed | [Choice](codec-evidence.md#external-gap) |

## Stack accounting

For P list positions, budget P counts, P offsets, P padding sizes and P fill cursors in machine words plus text count, offset and cursor, layout totals and the private root. Each open list saves a start and index. Each open record needs a seen bit per field rounded to machine words, plus prediction and cursor state. Required masks are immutable. Add the largest live child chain across siblings and exclusive variants, including diagnostic path state. Probing needs a copied cursor, tag location and one closing kind per possible nested container below the union. Each path frame stores a segment and parent pointer. A text escape uses four bytes of output scratch. The pinned decimal fallback stores 768 digits plus metadata and can overlap the 784-byte normalization buffer. A fixed shape needs no plan. For a dynamic shape the four P-sized arrays occupy 32P bytes on Bob plus fixed plan and fill state. Counts for zero-sized children still consume a word per position. This is explicit state accounting, not a measured machine stack bound. No local array depends on an untrusted length.

## Float conversion and call graph

**Correction landed.** On 0.17.1 the stock converter returned positive infinity for both 16777217 (f32) and 9007199254740993 (f64) followed by 700,000 zeros and an exponent of −700000. Both are exact midpoints. Changing the final zero to one should round up. The fast and fallback paths saturate exponents differently. After strict lexing, number.zig normalizes tokens longer than 768 bytes before conversion. Retain 768 significant digits and one sticky digit in a 784-byte buffer. Binary64 midpoints terminate within that prefix. Accumulate the point shift and exponent in i128, saturating the latter beyond 2⁸⁰ where no addressable input on Bob can cancel it. Clamp only the residual to ±2000, beyond either rounding range even for 769 digits. Convert once at destination precision. kernels_test.zig checks both midpoint neighbors, sticky tails and a compensated fraction.

## Call graph review

* `root.zig decode` owns the private result. Its only request is `alignedAlloc` after `region.measure` validates the root and layout. The allocator itself can have its own backing policy. Neither construction nor any error path calls it again. The public module and build-only internal root compile separately. Unit tests and the benchmark use that internal root. The trace observer exists only in test binaries.
* `node.read` descends the finite shape. For errors, `Cursor.fail` calls `Frame.report` on the live frame chain. It counts frames, then copies the prefix into caller storage. A field points at a declaration name. An index is a number. No message formatting, wire-key retention, heap fallback or stack recursion over siblings occurs.
* Unselected input reaches `probe`, `skip.value` and `text.findEnd`. Truncation, inconsistent delimiters and excess nesting exit before reading or writing out of bounds. Escaped keys use `text.matches` with at most a scalar in scratch. The probe never invokes a payload reader. A selected replay restores the outer path and keeps the original input origin.
* `number.lex` bounds a token by the supplied slice. Integer conversion uses a checked magnitude. The [float correction](#float-conversion-and-call-graph) uses a fixed buffer, including the exponent suffix written by `std.mem.print` through a fixed writer. `parseFloat` takes the short path, checks adjacent significands or falls back to bounded decimal shifts. No converter takes an allocator. See [rounding evidence](codec-evidence.md#p-round) and the [contract tests](../tests/contract.zig).
* [Source checks](../src/source_test.zig) cover all production files. The independent syntax oracle and allocator instrumentation live in tests. Writers stream to caller-owned sinks whose buffering and flushing belong to the caller.

## Deferred work

The table records the open experiments. Windows, first-read extraction, vectorized kernels, structural masks, candidate narrowing, numeric staging, dense fusion, hashes, hints and selective retention need separate evidence before changing the baseline. Provider envelopes, framing, schema dialects and admission budgets stay outside this package. The benchmark reports observations on prepared data and has no release threshold.
