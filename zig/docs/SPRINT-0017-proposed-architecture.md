# The generated Zig JSON reader

**Proposed architecture for the Sprint 0017 restart** · Updated 16 December 2026 · Zig 0.17.1 on Bob

**All 14 [standalone questions](#standalone-proofs-before-the-build) have experimental answers as of 16 December 2026.** The last [experiment](../experiments/local-reservation/README.md) separates two decisions. Each variable array needs its own length to tell construction what to reserve. The reader needs the total size to request one result block from the caller’s allocator. The [full report](#13-worked-report) and public codec still need integration tests.

## Project aims

**At `comptime`, classify the shapes a Zig declaration permits and generate the decoding algorithm best suited to each class. Different parts of one answer can use different algorithms. Never require a single algorithm to handle every shape.**

**The codec is for ordinary JSON data.** A Zig struct describes an object when each of its fields has a [supported JSON representation](#which-declarations-qualify). Check the declaration before selecting a decoding strategy. A long list of nested records can qualify just as readily as a single record.

**This principle takes priority over every individual algorithm in this document.** First preserve the caller’s guarantees for every supported input. Then identify which shapes occur in real workloads and choose among the correct strategies for each. If a simpler method wins for a class, use it there. Even a successful demonstration of the combined reader earns it no priority elsewhere.

**Validate before requesting result memory.** For the ordinary allocator call, check the whole document against the declaration and measure it on the first walk. Then request one exactly sized, aligned block if the result needs backing storage. Construct the value on the second walk. Malformed input must make zero requests to the result allocator. Scratch has its own [budget and lifetime](#11-space-bounds).

**Reserve arrays in encounter order. Keep all retained text together at the end.** During construction, at each list opening, read its count and reserve the whole run before descending. Scalars and structs use the same rule. Zig determines the stride and alignment of each element. There are no alignment buckets or per-type pools.

**A counterexample on a supported input identifies where a specialization stops applying.** Define the affected class, what the compiler can detect and which decisions need input evidence. Route that class to the bounded general-purpose decoder when needed. Keep the specialization eligible for the classes where it meets the caller’s guarantees.

**Only the decoded discriminator selects a union arm.** Never infer or narrow the choice from payload keys, values, shapes or field order. Do not generate maps of possible arms or track candidates as fields arrive. A saved ordinal must come from the tag itself.

**Keep two running totals, each measured in bytes.** `native_bytes: usize` covers array storage and the gaps needed for alignment. `text_bytes: usize` covers decoded UTF-8 that the answer keeps. These are two separate counters (eight bytes apiece on Bob). [Native layout](#9-native-layout) explains when simple addition works and when the reader must account for the order of reservations.

**Choose the number of passes by shape.** A fixed record can finish immediately. Aim for two sequential walks over ordinary dynamic answers, without a temporary payload copy. A bounded local lookup or another sizing traversal can be necessary. Write retained bytes once at their final addresses. Prefer a single numeric conversion when a cheaper check can prove the value will fit. Full validation takes priority. Measure the cost with the [basic benchmark](#basic-benchmark).

The [earlier first-pass delivery experiments](#6-permanent-text) assume an existing writable result tail. They demonstrate useful specializations under that ownership contract. They cannot supply the guarantee of leaving the target untouched on invalid input.

**The first usable codec includes the [bounded general-purpose decoder](#bounded-general-purpose-decoder).** It covers every shape in the declared support contract, including finite recursive values within explicit limits. Generate specialized strategies for the shapes they suit and use the general-purpose strategy for the rest through the same API. The acyclic combined reader is a separate proof of one strategy.

**Clean-sheet implementation.** Generate one reader from the declared type, composing the selected strategies within it. Record facts in a fixed buffer or an expandable `std.ArrayList(Cell)`. Each call remembers its own [unfinished counts and choices](#8-pending-slots) by index. The unsigned integer `Cell` only has to hold the facts that construction reads. The final generated codec supplies fixed scratch for eligible small calls. A short fixed buffer returns an error. An expandable workspace grows and continues at the same operation, or returns an allocation error. Neither policy restarts decoding, switches algorithms or changes the result layout. The [workspace contract](#12-capacity-and-recovery) applies throughout this document.

<a id="pending-proofs-before-the-build"></a>

## Standalone proofs before the build

The [standalone experiments](../experiments/) use the standard library and local helpers, including [shared fixtures](../experiments/fixtures/README.md). Each check below applies to the example and limits cited. Run each with `zig test` on Bob using the pinned compiler, independently of the application. The [historical mini proofs](#running-the-mini-proofs) remain in `zig/tests/proofs/`.

### Scanning blocks of JSON with SIMD

The [four experiments](../experiments/simd-scanning/README.md) (`894f577`) process 16 bytes at a time on Bob. **Callers need no input or output padding.** Each scan starts at the opening delimiter and returns the position just past the closing delimiter. A block may include the next field within the supplied slice. Its bytes never affect the result or advance the cursor. For a short final block, the [structural scans](../experiments/simd-scanning/common.zig#L7) fill unused lanes locally with spaces. String delivery finishes the tail with scalar code.

- [x] **[Count a numeric array](../experiments/simd-scanning/numeric_array.zig#L6).** Check for an empty list after whitespace. Otherwise count one plus the commas before the first `]` using `@popCount`. The [malformed example](../experiments/simd-scanning/numeric_array.zig#L37) also counts two entries in `[01,1e+]`. Before requesting memory, check separators, spelling and range separately.
- [x] **[Find the end of an escaped string](../experiments/simd-scanning/string_boundary.zig#L6).** Carry one bit indicating whether the first byte of the next block is escaped. Mask escaped quotes and take the first remaining quote. The [scalar comparison](../experiments/simd-scanning/string_boundary.zig#L18) checks all 65,536 backslash masks with both incoming states and verifies the outgoing bit. A boundary scan still leaves the decoded identity of an enum to check.
- [x] **[Count a nested array](../experiments/simd-scanning/nested_array.zig#L21).** Carry the inside-string bit as well. [Prefix XOR over unescaped quotes](../experiments/simd-scanning/nested_array.zig#L11) hides quoted punctuation. Consume each block’s remaining delimiters in order and count only commas at the array’s own depth. `["a,b", [1,2], "]"]` has three items. The [test stack](../experiments/simd-scanning/nested_array.zig#L73) accepts 64 open containers including the root and rejects the 65th. Charge the actual stack to the [codec’s scanner budget](#codec-storage-contracts).
- [x] **[Write a string directly into its final space](../experiments/simd-scanning/string_delivery.zig#L50).** Check the destination before each store. Copy plain ASCII up to the first quote, backslash, control or non-ASCII byte. End at a quote, reject a raw control, or handle one escape or UTF-8 scalar and resume. The [tests](../experiments/simd-scanning/string_delivery.zig#L104) verify both lengths, guard bytes, exact fit, short destinations, malformed input and resumed full-block stores after a split surrogate pair.

The [independent checks](../experiments/simd-scanning/scalar.zig) compare array counts and ends with Zig’s [`Scanner.skipValue`](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L252-L289), locate quotes byte by byte and decode strings with `std.json`. All 11 tests passed in each mode. ReleaseSafe emitted packed byte comparisons in all four routines. Run from the repository root.

```sh
cd zig/experiments/simd-scanning
for mode in Debug ReleaseSafe; do
    for proof in numeric_array string_boundary nested_array string_delivery; do
        zig test -O "$mode" "$proof.zig" || exit 1
    done
done
```

### Storage and generated code

- [x] **[Size the metadata array](../experiments/metadata-sizing/README.md)** (`3a38b1c`). Count retained facts and choose their width independently. The [codec storage contracts](../experiments/codec-storage-contracts/README.md) (`b995022`) generate the whole workspace, including zero-cell cases, and enforce byte budgets at compile time. [Decisions and run commands](#11-space-bounds).
- [x] **[Share a child codec](../experiments/child-codec-sharing/README.md)** (`4daff02`, `fd1b6a1`). Put the cell width on the workspace. Pass its concrete pointer through `anytype` and give each child the same view type across parents. [Decision and run commands](#static-dispatch-for-child-codecs).
- [x] **[Grow with unfinished entries](../experiments/workspace-mechanics/README.md)** (`292c643`, `4dae567`). Keep a local index across child calls. [Two open counts](../experiments/child-codec-sharing/tests.zig#L222) survive relocation. [Three open positions](../experiments/workspace-mechanics/tests.zig#L134) survive repeated growth. Allocation failure and fixed exhaustion stop at the same operation. [Run the proofs](#workspace-tests).
- [x] **[Reserve arrays from local lengths](../experiments/local-reservation/README.md)** (`bebd801`). Both member rows and Alice’s scores have final addresses before Bob’s count is supplied. The [separate allocator test](../experiments/local-reservation/exact.zig#L29) validates and measures the shared `Report` before one exact request. [Limits and run command](#9-native-layout).
- [x] **[Handle a recursive type](../experiments/recursive-generation/README.md)** (`f8953b2`). Reuse the description of `Node`, reserve siblings together and [bound active descent](#boundary-for-recursive-values). The same typed visits work with ordinary calls or explicit frames.

### Decisions the reader makes

- [x] **[Recognize just the necessary keys](../experiments/capture-key-selection/README.md)** (`a3d33de`). Skip name lookup when the opening token determines the action. In a record mixing text and an enum, distinguish the enum key among quoted values.
- [x] **[Defer a union choice with two lists](../experiments/deferred-union/README.md)** (`6c9e63f`). Reserve before the first child, save the index and patch from the decoded tag. [The payload rules](#what-the-two-lists-can-defer) determine when capture can keep going.
- [x] **[Finish a small list of strings in one pass](../experiments/single-pass-strings/README.md)** (`3f4166b`). When the collection can finish at its close, bind slices from decoded lengths alone. An exact count or enforced maximum can bound the stack table.
- [x] **[Finish a fixed union alternative immediately](../experiments/direct-union-arm/README.md)** (`b156693`). A first tag selecting a flat numeric and boolean record permits direct construction without a sizing walk, metadata or result allocation.
- [x] **[Finish one field ahead of its siblings](../experiments/mixed-strategies/README.md)** (`60bb832`). Save a completed header’s extent, deliver messages before their rows exist and keep the entire answer unpublished until the last check succeeds.

All 27 tests passed in each mode on Bob with Zig 0.17.1. Run from the repository root. The last command prints the [nested trace](#worked-nested-lifetime).

```sh
cd zig
for mode in Debug ReleaseSafe; do
    for proof in capture-key-selection deferred-union single-pass-strings direct-union-arm; do
        zig test -O "$mode" --dep fixtures -Mroot="experiments/$proof/tests.zig" \
            -Mfixtures=experiments/fixtures/root.zig || exit 1
    done
    zig test -O "$mode" --dep fixtures --dep reader -Mroot=experiments/mixed-strategies/tests.zig \
        -Mfixtures=experiments/fixtures/root.zig -Mreader=experiments/deferred-union/reader.zig || exit 1
done
zig run experiments/deferred-union/demo.zig
```

The standalone checks establish feasibility. Keep them as pass/fail tests without timers. The [worked report](#13-worked-report), public API tests and [performance comparisons](#basic-benchmark) belong to assembly.

## Architecture checklist

- [ ] [General-purpose coverage](#bounded-general-purpose-decoder) — Ship the bounded decoder in the first usable codec and verify finite recursive values and complex shapes through its normal entry point.
- [x] [Strategy selection](#select-strategies-at-comptime) — Child properties and destination availability select the demonstrated paths at compile time. The input supplies the tag and its position.
- [x] [First-pass requirements](#which-keys-must-capture-recognize) — The examples establish which names affect deferred capture. Validation before allocation has additional obligations.
- [x] [Composition](#compose-strategies-within-one-answer) — The mixed report exercises direct and deferred children, a following sibling and failure under both workspace policies.
- [ ] [Validation timing](#when-to-validate-a-value) — Reject invalid input before allocation on the full report, including the late enum failure.
- [x] [Decisions by shape](#decide-by-shape) — The five cases identify which shortcuts apply and which operations they save. Speed comparisons remain open.
- [ ] [Experiments that must survive the roadmap](#experiments-that-must-survive-the-roadmap) — Carry the applicable tests into the assembled codec.

The remaining checks track the combined reference and the contracts it shares with other strategies.

- [ ] [1. Combined reader](#1-combined-reader) — Validate, measure and record ordered facts together before requesting memory.
- [ ] [2. Generated codec](#2-generated-codec) — Derive the grammar, encoder, schema and storage bounds from T.
- [ ] [3. Ownership](#3-ownership) — Keep input, movable scratch and stable result bytes separate.
- [ ] [4. Wire contract](#4-wire-contract) — Check declaration support, validation, numeric meaning and error locations.
- [ ] [5. Ordered facts](#5-ordered-facts) — Use context to interpret lengths, counts and local union choices.
- [ ] [6. Permanent text](#6-permanent-text) — Verify every retained slice binds to its final bytes at the end of the block.
- [ ] [7. Union selection](#7-union-selection) — Apply the [tag rules](#what-the-two-lists-can-defer) during validation and construction.
- [ ] [8. Pending slots](#8-pending-slots) — Verify the [local indices](#worked-nested-lifetime) and actual patch addresses in the combined report.
- [ ] [9. Native layout](#9-native-layout) — Check the predicted padding against every actual claim, including mixed alignments.
- [ ] [10. Construction](#10-construction) — Reconcile every cursor and initialized run before returning the answer.
- [ ] [11. Space bounds](#11-space-bounds) — Verify the [tested storage contracts](#codec-storage-contracts) against actual counts, ordinals, sizing state and lookahead.
- [ ] [12. Capacity and recovery](#12-capacity-and-recovery) — Carry the [tested growth and failure behavior](#workspace-tests) into the combined reader. Check cursor continuity, diagnostics and earlier answers.
- [ ] [13. Worked report](#13-worked-report) — Demonstrate the full path on both late meanings and field orders.
- [ ] [14. Proof and adoption](#14-proof-and-adoption) — Verify physical operations before evaluating performance.

## Running the mini proofs

The [test root](../proofs.zig#L1) imports ten private Zig files. The examples below refer to revision `c2c07fe716c0e5729abd1f2a63b8dd08244a362b` (PR #44). The earlier codec and these proofs are sources of ideas and examples only. This proposal defines the new codec’s requirements. Derive expected behavior from the declared type and the rules here. Build the new codec independently of the old implementation, its API, metadata and storage choices.

```sh
cd zig
zig build proofs --summary all
zig test proofs.zig --test-filter "producer only"
zig test proofs.zig --test-filter "consumer only"
cd ..
just zig-check
```

On Bob with Zig 0.17.1, the proof suite ran 48 named tests plus its import root in each of Debug and ReleaseSafe. The full fresh check passed 23 build steps and 178 test executions across the two modes, including those proofs. Those counts describe the historical suite. Its [retry fixture](../tests/proofs/recovery.zig#L94) tested a discarded proposal, and its [growth fixture](../tests/proofs/workspace.zig#L107) used a manually managed buffer. Neither qualifies the new ArrayList implementation.

**Assembly boundary.** Test construction independently with hand-authored counts, choices, byte totals and immutable input. Then run it with those same inputs supplied by measurement in one call. Check every end and exercise both scratch policies.

The initial combined reader must accept a concrete [workspace chosen by the caller](#static-dispatch-for-child-codecs) so the caller can set the cell width explicitly.

## 1. Combined reader

**The reference combines validation, measurement and recording in one walk.** The caller supplies one immutable document, separate scratch and a result allocator. The generated reader returns the declared Zig value. Consider a report containing two groups of scores.

```text
input     Alice has three scores, Bob has two
pass 1    validate the report and record counts [2, 3, 2]
          native_bytes = 64 for two rows + 20 for five u32 scores
          text_bytes   = 8 for AliceBob
request   92 bytes aligned for Group
pass 2    [ Alice row | Bob row | three scores | two scores | AliceBob ]
return    Report whose slices point into this block
```

The first count reserves both adjacent rows. The next two counts tell the reader how many scores belong to each row. Knowing only the total of five scores would lose that distinction. Conversely, the two byte totals let the reader make a single request before it knows any destination addresses.

### What counts as the reference

The [worked report](#13-worked-report) adds escaped strings, two lists of the same element type and late tags. Record one count per variable list and one local ordinal per tagged object, in [logical order](#5-ordered-facts). Measure retained text on the first walk and deliver it on the second. Use a single checked native cursor for all element types. The reference must demonstrate this in one invocation, including failure before allocation.

The [small allocator experiment](../experiments/local-reservation/exact.zig#L111) covers integer scores, names and nested lists. It has no unions or mixed-alignment gaps. The [older report](../experiments/alignment-buckets/README.md) demonstrates exact allocation with a different layout. Neither establishes the combined result.

### Which decisions are still proposals

Local reservation, contiguous trailing text and validation before the target request are settled for the allocator path. The implementation must still demonstrate [exact sizing in reservation order](#do-we-need-aggregate-totals) for more complex declarations. The scratch policy never changes the layout. Public names, automatic stack thresholds and performance choices remain open.

## 2. Generated codec

### Select strategies at comptime

**Make the selection decision explicit before writing a specialized loop.** A shape is the set of properties that matter to a decoding decision. Unrelated declarations can share a strategy. The same declaration can warrant different handling as a root and as an element whose final address depends on its enclosing list.

1. **Analyze the declaration.** [Build descriptions once](#build-descriptions-once). Distinguish facts proved by the type or enforced rules from facts that require input. Include what the parent can supply, such as a stable destination or a later construction visit.
2. **Identify eligible algorithms.** Check each candidate’s preconditions for the root and its children. For each conditional shortcut, identify the earliest safe test and the correct continuation for every legal outcome. Require a declared length or enforced maximum for a fixed table.
3. **Select and compose.** Use [evidence for this class](#decide-by-shape) to choose among eligible methods. Use the bounded general-purpose decoder wherever a specialization’s preconditions are unproved or the simpler traversal is the better choice. Check the cost of the whole combination, including the work a parent must repeat. Share generated routines for equivalent requirements.
4. **Generate and verify.** Assign every required check to the visit that uses its result. Emit those operations and any necessary input tests. Derive scratch bounds from the resulting schedule. In tests expose the selected method, the reason for it and the operations actually executed. Check that unrelated declarations incur no extra searches or storage for an exception they cannot encounter.

**Each child advertises what a parent may do without entering the child’s typed reader.** The [declaration `Codec(T).caps`](../experiments/deferred-union/reader.zig#L29) records whether the subtree contains retained text, enums, tagged unions, fixed arrays or variable lists. A record combines the flags of its immediate children. Optionals carry the child’s flags through. A parent may apply one simple operation across a region only when it works for every child in that region. Where a key or shared payload type identifies a child reader, delegate to it and keep the simpler operations for its siblings.

In the earlier stable-tail experiment, [changing one employee field](../experiments/deferred-union/tests.zig#L229) from text to an enum leaves the JSON unchanged. With text, the enclosing result copies `Xopen` while waiting for the tag. With the enum, the department contains both text and enum names. Capture searches locally for a late tag and writes only `X`. Construction matches `open`. The adjacent publication still qualifies for simple capture when read on its own.

Generate these choices with `comptime` branches. The [optimized capture example](../experiments/deferred-union/README.md#inspect-the-generated-code) for the shared `Result` declaration on Bob emitted one recursive loop with the string action compiled in. It retained the four tag spellings and needed no runtime strategy dispatch. The input still determines the actual tag and when it arrives. [Workspace exhaustion](#12-capacity-and-recovery) never selects a continuation.

### Candidate algorithms and where they apply

These candidates can overlap. Choose by the requirements of the declaration and the work each visit needs to do.

| Candidate | Compile-time evidence | Work at runtime and principal cost |
|---|---|---|
| Direct construction | Fixed fields with a usable destination, including a fixed alternative once selected | Validate and fill once. A selected fixed root can finish without measuring or allocating. |
| One pass with a small length table | Known or enforced small string count, stable space for text and a way to finish the containing values | Write text as encountered. Store lengths in a compiler-sized table and bind slices from it. Text bytes still need capacity checks. |
| Validate, measure and construct | Dynamic result with a caller-supplied allocator | Record local counts and choices, calculate both byte totals and write trailing text during construction. |
| Early text delivery | Caller has already supplied a stable writable tail and allows unpublished writes | Write retained text during capture. Record length pairs where replay must skip the spelling. |
| Local union handling | The declared discriminator names the arm. | Read a first tag directly. For a late tag, patch the reserved slot when it arrives or look ahead locally for the tag before processing the payload. |
| Additional pass | An extra traversal of a known region can resolve uncertainty or avoid repeated overlapping probes | Revisit the bounded region and charge the extra reads. |
| Bounded general-purpose decoding | Any shape within the declared support contract, including recursive and highly complex shapes | Use a straightforward traversal with checked resource limits. Favor this for complex shapes such as large ASTs. |

### Two ways to finish in one pass

These shortcuts require either no dynamic result or a destination already available under the caller’s contract. A child of an allocator-backed answer must preserve the parent’s validation boundary.

**String collection.** Write each string directly to stable storage and keep one decoded length. At the closing bracket, [walk those lengths](../experiments/single-pass-strings/tests.zig#L21) to fill inline descriptors or a newly reserved run of descriptors. Binding never reads the source, so it needs no quoted extents. On Bob the [length table](../experiments/single-pass-strings/tests.zig#L41) occupies 32 bytes for an exact count or enforced maximum of four. The [32-string array](../experiments/single-pass-strings/tests.zig#L177) uses 256 bytes. The example’s 32-entry stack budget is illustrative. The [growable table](../experiments/single-pass-strings/tests.zig#L185) accepts a fifth item after starting with room for four. Initial capacity places no restriction on input. A parent that must replay the field still needs a way to skip it.

**Fixed alternative.** A first tag selecting `stop` lets the [generated member loop](../experiments/direct-union-arm/tests.zig#L102) finish a `Point` with one selection and three scalar conversions. The [test](../experiments/direct-union-arm/tests.zig#L172) uses zero result capacity and a failing allocator for scalar scanning. Moving the same tag last costs one local search in this reader. The list alternative uses a caller-supplied row buffer. Only the direct first-tag path carries the allocation-free guarantee.

### Bounded general-purpose decoder

The same generated entry point handles every supported declaration and every legal value within its resource limits. The generator selects a strategy for a root or child from the declaration and enclosing context. Where the decision depends on the input, it emits a test and the eligible continuations in advance. Use the general-purpose traversal for the enclosing region when a child cannot be handled independently under the required handoff. Ordinary siblings can keep their own strategies when the handoff permits it.

The general-purpose decoder shares the wire validation, absolute diagnostics and result ownership rules. Specify and check its limits on active depth, frame storage, repeated source work and size arithmetic. The selected workspace policy governs scratch throughout the call. Exercise this route through the public decode entry with finite recursive values and representative complex shapes, alongside the neighboring cases that still select a specialization. See [recursive layout](#boundary-for-recursive-values) and [acceptance](#when-a-conclusion-is-justified).

### Compose strategies within one answer

The [mixed report](../experiments/mixed-strategies/tests.zig#L24) tested the earlier stable-tail strategy. It uses one unpublished root and a shared text prefix. The following table describes that experiment. For the allocator path, a header may still finish in the root early, but the reader measures messages and validates evidence before requesting result memory.

| Field | Capture | Construction |
|---|---|---|
| Numeric header | Validate and fill the inline record. Save its source extent. | Jump that extent and preserve the completed fields. |
| Variable list of findings | Count rows, deliver messages to permanent storage and record both lengths. | Claim the entire run, bind each message and convert each line number once. |
| Evidence | Read a first tag directly or look ahead only within this object. Record the choice and list count. Deliver labels and skip enum spellings. | Verify the tag and fill the selected array. Resume at the next sibling. |

The [deferred-header control](../experiments/mixed-strategies/tests.zig#L260) converts the same revision once during construction. Early completion keeps the root live and spends one extra cell to skip a 15-byte record on replay. Moving the header [inside a variable list](../experiments/mixed-strategies/tests.zig#L282) delays conversion until the row exists. Changing the findings to `[2]Finding` makes both rows available immediately. Capture completes them and saves two extents so replay can advance past both their source and their already bound text.

Generate both sides of each handoff together. Specify who consumes the source value, which facts and text intervals advance on each visit, who owns each destination and which work remains for the parent. Visit siblings in input order even when the header comes last. A child resolves its own pending slots before returning, leaves the parent’s separator untouched and reports failures with the original path and byte offset. Only the root commits storage. When the parent cannot supply these conditions, select a compatible method for the enclosing region.

The [192 shuffled reports](../experiments/mixed-strategies/tests.zig#L182) cover all six field orders, both evidence meanings and first and last tags. Each runs with fixed and growing scratch. Tests check the following string’s address, aligned row runs, actual jumps and final cursors. A [late overflow](../experiments/mixed-strategies/tests.zig#L231) at `findings[2].line` reports the original byte offset, leaves the previous answer intact and permits reuse of the tail. A [nested exception](../experiments/mixed-strategies/tests.zig#L313) confines the search to one child inside a finding.

**Mini proofs.** [Graph(T)](../tests/proofs/bounds.zig#L48) collects distinct element types and summarizes outstanding depth independently of list positions. [Ten keep/flip levels](../tests/proofs/bounds.zig#L160) retain two native classes and ten choices. [Visit(T, phase)](../tests/proofs/visit.zig#L47) reuses the old codec’s declaration validator, key matcher, scalar grammar and bounded probe. The [declaration test](../tests/proofs/contracts.zig#L91) follows one type through presence rules, reordered input, encoding and schema emission. Those dependencies belong to the proof.

Generate descriptions by type and effective rules from the outset. Keep per-path position tables out of every phase, including field dispatch and sizing.

### One declaration and three products

Zig evaluates the declaration and its effective wire rules at compile time. A generated namespace provides schema emission, decoding and encoding. **Keep the namespace `Codec(T)`.** The concrete workspace type selects the unsigned cell width and backing policy. Both examples below show the metadata component of a [complete workspace](#codec-storage-contracts). The fixed example assumes a proven bound. These illustrative calls use the [experiment’s workspace types](../experiments/child-codec-sharing/workspace.zig#L7) with local indices (`.frame`). The public names remain open.

```zig
const Cell = u16;
const C = Codec(Answer);
try C.writeSchema(schema_writer);
var cells: [2048]Cell = undefined;
var work: ws.Fixed(Cell, .frame) = .{ .buffer = .{ .cells = &cells } };
const answer = try C.decode(result_allocator, &work, input, &diagnostic);
try C.encode(answer_writer, answer);
```

The application chooses the numeric widths, object fields, array types, variants and optionality. Decoding returns the application’s plain value. Encoding writes one value to the caller’s writer. Schema projection describes that same value to a producer. A provider adapter owns framing, model restrictions and any translation to a provider dialect. The core receives one complete immutable document. It need not maintain a token tree, retain a generic JSON value, infer a schema or own a long-lived parser object.

For expandable scratch, supply the same decoder with a caller-owned list and an allocator for that list. The result region stays separate and stable.

```zig
var scratch: std.ArrayList(Cell) = .empty;
defer scratch.deinit(scratch_allocator);
var work: ws.Expandable(Cell, .frame) = .{
    .buffer = .{ .list = &scratch, .allocator = scratch_allocator },
};
const answer = try C.decode(result_allocator, &work, input, &diagnostic);
```

Both examples assume a caller-owned result arena. Its allocator serves the one result request. The second example’s `scratch_allocator` serves workspace growth only. Both use the same layout.

**Required behavior for small calls.** When the [entire generated workspace](#codec-storage-contracts) fits the small-call budget, the final codec supplies it automatically. The caller passes the result region, input and optional diagnostic. A zero-cell recording still requires any scanner, name and layout storage used by the selected operations. A large proven workspace can live in caller-supplied memory. If a bound is unavailable, require expandable scratch unless the author requires a fixed bound, in which case compilation fails.

The initial combined reader may require explicit workspace for all calls. The public names and threshold for automatic stack placement remain open. The [working example](../experiments/codec-storage-contracts/workspace.zig#L89) instantiates the proved count N and unsigned type Cell as the array `[N]Cell`. For example, `[200]u16` accounts for 400 bytes of the workspace.

### Static dispatch for child codecs

**Pass the root’s concrete workspace by pointer.** The [generated visitor](../experiments/child-codec-sharing/codec.zig#L23) takes `work: anytype` and a compile-time phase. Zig infers the pointer type at each call and checks the operations used in that phase for that declaration. The instance, capacity and counts are runtime data. Use ordinary method calls with no workspace vtable or runtime policy switch.

| Where | What the caller passes | What the child does |
|---|---|---|
| Capture a list | Pointer to the active writer | Save `try work.open()` in a local `usize`, visit children with the same pointer, then `try work.resolve(slot, count)`. |
| Construct a list | Pointer to the shared `Reader(Cell)` | Take `try work.read()` as a `usize` and claim the sibling run before descending. |
| Visit a scalar | `void` suffices | Use no workspace methods. |

Only the [root](../experiments/child-codec-sharing/codec.zig#L86) resets the writer, seals it after all holes close and checks that construction consumed every fact. Children exchange `usize` counts with the [writer](../experiments/child-codec-sharing/workspace.zig#L63) and reader. The writer checks each count before narrowing it to `Cell`. [Both policies reject 256 in a byte](../experiments/child-codec-sharing/tests.zig#L200) with `SizeOverflow`. The [sealed reader](../experiments/child-codec-sharing/workspace.zig#L93) borrows just the finished `[]const Cell` until the call ends. Construction needs no growth or patching operations. When the chosen schedule records no facts, omit the metadata workspace.

**What Zig checks.** The [small proof](../experiments/child-codec-sharing/proof.zig#L16) runs one codec with fixed `u8` and expandable `u32` cells. Both record `[2, 3, 2]` and rebuild the same two rows. In a [second test](../experiments/child-codec-sharing/proof.zig#L68), an observer with only `open` and `resolve` checks the patch order. An unrelated object with only `read` supplies the expected counts for construction. [Omit a required method](../experiments/child-codec-sharing/reject.zig) and compilation fails at the corresponding call. This is compile-time duck typing.

**What the parents share.** Give the child only the cursors it uses. The [two-parent test](../experiments/child-codec-sharing/tests.zig#L113) used different alignment buckets in its parents to test sharing across layouts. The chosen design needs only a native cursor and a text cursor for construction.

With the same writer and child view, the [optimized probe](../experiments/child-codec-sharing/probe.zig) found one `Employee` routine per phase across the standalone root, company employees, committee chair and members. Changing the writer can specialize capture. Sealing to the same reader type preserves construction sharing across backing policies at a given width.

| Distinct `Employee` routines on Bob | Measurement | Construction |
|---|---:|---:|
| Child view, one writer type | 1 | 1 |
| Child view, all tested writers | 8 | 2 |
| Full parent view, all tested writers | 16 | 4 |

The [96 entry points](../experiments/child-codec-sharing/README.md#evidence-and-controls) exercise `u16` and `u32` under both backing policies. They include the pending suffix as a control for [local indices](#8-pending-slots). With normal inlining in ReleaseFast LLVM on x86-64, workspace operations were direct or inlined. The only indirect calls were allocator operations during list growth. Leave inlining to Zig. These counts describe this object. The earlier, smaller `Reader(Person)` probe on Bob inlined all four calls under normal optimization. Neither probe measured throughput.

**Scope.** The proof consumes typed events in declaration order, measures text and copies it during construction. Its [text-only record](../experiments/child-codec-sharing/tests.zig#L310) can use `void` metadata. Derive scratch from the chosen operations.

Run from the repository root on Bob with Zig 0.17.1. The [checker](../experiments/child-codec-sharing/inspect_calls.py) verifies the expected compiler errors and inspects the optimized object with GNU nm, objdump and addr2line. The [workspace tests](#workspace-tests) include the full fixture suite in Debug and ReleaseSafe.

```sh
cd zig/experiments/child-codec-sharing
zig test proof.zig
python3 inspect_calls.py
```

### Build descriptions once

Each `Codec(T)` describes its own declaration once per effective interpretation. For [sizing](#codec-storage-contracts), read only the figures published by immediate children. Never traverse a child’s fields again to reconstruct its costs, enumerate possible answers or build a separate map of the hierarchy. Keep a field’s presence override and contextual description on the field. Two fields may share a child reader while one requires a key and the other allows absence. Neither the ancestry nor the current list index belongs in the specialization key.

1. When a slice leads back to a type currently being described, [reuse that description and stop expanding it](../experiments/recursive-generation/storage.zig#L17). Use bounded traversal for the recursive shape. A [second field of an already completed type](../experiments/recursive-generation/tests.zig#L152) can reuse it without making the parent recursive. Validate supported layouts, names, wire metadata and discriminator collisions while the declaration path is available.
2. Record kind, accepted opening tokens, native size and alignment, element or child identities, fixed lengths, declaration order for encoding, field names and their byte lengths for [key recognition](#field-selection), required masks, tag spelling and the local map between variants and small ordinals. Distinguish a nullable value from an omittable edge.
3. Summarize structural depth where the declaration proves it, whether a destination can be completed directly, possible retained text and which recorded events can occur. Apply the general decoder’s traversal limits to recursive values. Derive recording bounds independently of result bytes.
4. Use each element’s Zig stride and alignment. Request a base alignment sufficient for all runs. A conservative maximum over possible arms works even when the selected arm needs less. Keep only actual runs in the size calculation.
5. Keep specialization proportional to distinct declarations and operations. If the local calculation cannot establish a complete bound, propagate that result and apply the [workspace policy](#codec-storage-contracts) before decoding. A declaration outside the supported language gets a compile-time error with the relevant path. These are different outcomes.

A chain of ten binary keep/flip choices has 1,024 potential paths. The answer traverses one path per occurrence. Record the actual ordinals and let the selected child supply its element type. No table of all possible destinations is needed.

### Which keys must capture recognize?

**Identify everything needed for validation and sizing.** Begin with full field lookup. A list of u16 and a list of u64 may both contribute one count, yet their ranges, sizes and alignments differ. The reader needs the key before it can validate their values or measure their runs.

The [key-selection experiment](../experiments/capture-key-selection/README.md) asked a narrower question. If validation can wait and capture only needs counts and text, which comparisons can it skip? Its rules follow.

- **No name lookup.** During deferred capture, numbers, booleans and null need no key comparison. If every quoted value is text, retain each one. A lone enum beside a list of labels also needs no comparison. The opening quote and bracket distinguish their actions.
- **Selective lookup.** Beside text, compare a quoted value’s key with `status`, including `"st\u0061tus"`. For three lists with one exceptional enum list, compare the list keys with its name once per list. The [literal examples](../experiments/capture-key-selection/tests.zig#L196) count these comparisons.
- **Full lookup.** Use the field matcher where the simpler rules do not apply. Construction still checks field identity, duplicates and presence for deferred objects.

Across [320 valid documents](../experiments/capture-key-selection/tests.zig#L158), full and reduced lookup produced identical source offsets, counts, lengths and text. The four ordinary declarations needed zero field comparisons. `Ticket` needed three per document, all against one name. Skipping identification still requires navigating the key token safely.

Use a shortcut only when all checks and measurements for the selected path still occur in time. In particular, a producer that skips names cannot certify the absence of unknown, duplicate or missing keys on the strength of the counts alone.

### Share grammar, specialize effects

A typed visit consumes exactly one value, including its own delimiters. Its caller owns the separator, the next member and the enclosing close. A failed speculative test cannot change the input position, seen set, diagnostic or output. A bounded subreader carries absolute coordinates and an exclusive end. Restoring a speculative cursor also restores any lookahead or lexical carry it owned.

| Information at this occurrence | Action and reason |
|---|---|
| Settled meaning and final destination | Validate and place directly. A fixed scalar root needs no plan. |
| Settled meaning, missing row destination | Validate the value, count retained bytes and record any list length needed for construction. |
| Tag pending, work independent of the tag | Leave the ordinal open. Continue counting or recording facts that can already be written. |
| Tag pending, work requires the arm | Read the tag within this object before doing that work. |

One compile-time action parameter or small set of generated handlers can implement capture and construction with checks assigned to each, including direct placement where the schedule permits it. Structural skip has a narrower contract. Keep common grammar, Unicode, numeric and error logic shared. Specialize the operations that change, for instance the body of a tight typed list loop. Avoid a virtual dispatch for every character, and avoid generating the Cartesian product of all storage and experiment options for every T.

Give declaration validation, typed visits, validated text, temporary facts and native layout distinct responsibilities. One coordinator owns the call. Only the workspace operations need to know how the backing bytes are supplied. The generated reader checks every fallible reservation, even on shapes with no finite schema-only bound.

## 3. Ownership

**Mini proofs.** [Region.begin and Lease.commit](../tests/proofs/layout.zig#L7) illustrate exclusive use and publication of a checked end. The [lifetime examples](../tests/proofs/recovery.zig#L116) use source and scratch poisoning to expose dangling references.

Give one call exclusive use of its workspace and unpublished result. Copying a Zig struct cannot confer independent ownership. Under each workspace policy, verify that earlier answers can still be re-encoded after a rejection and after reuse of the input and scratch.

### Five distinct lifetimes

| Storage | Owner and permitted use | End of useful life |
|---|---|---|
| Generated descriptions | Immutable program data shared by calls | Program lifetime |
| Source bytes | Caller supplies a complete read-only slice, unchanged during probes and replay | Immediately reusable at return |
| Parse frames and workspace | One active call has exclusive use. Growth may relocate the workspace. | Logical contents die on every exit. Capacity may be retained. |
| Result block | Caller owns the allocation or its containing arena. Only the active call initializes the new block. | Free the block or reset the arena after the last user of every value sharing the storage has finished. |
| Optional diagnostic | Caller owns writable output and segment storage. Paths use static names and indices. | Remains useful after the source and scratch are reused |

Keep the writable ranges disjoint from each other and from the source. The decoder must never put a pointer to a temporary row, an input string, a workspace cell or a local frame into a returned value. Copying T copies its slice descriptors and shares the same storage lifetime. A recipient that outlives that region must receive ownership of the region or a deep copy. Interior slices are never individually freed.

Use a synchronous call with no mutable global decoding state. Independent calls may share immutable code and descriptors. Each needs its own mutable state and scratch, or serialized access to them. A worker may reuse a private buffer between answers. Any surrounding concurrent operation joins its workers before reusing or releasing their storage. Cancellation between calls is sufficient for this interface. If cancellation points are added inside a call, they must take the same unpublished failure path. These constraints follow the [three Zig promises](../README.md#three-promises).

### Obtain a permanent address before writing

For the allocator path, complete all wire checks, seal the ordered facts and check the requested byte count before calling the result allocator. If the sum is zero, make no request. Otherwise obtain one block with a base aligned for every native run. Complete construction in that block. Return the root only when all runs and slices are initialized.

The [experiment](../experiments/local-reservation/exact.zig#L24) returns both a slice for freeing the block and the value. With a caller-owned arena, the caller can release the entire arena and receive plain T. Never lose the owner of an allocation that must be freed individually. A failed request propagates the allocator error. After a successful request, clean up on internal failure according to the allocator’s lifetime rules.

### Why the result region must be stable

A string early in the input can precede a bad final score. Writing it at its final address immediately requires memory before we know whether the document is valid. Waiting until validation succeeds means revisiting the spelling to write its bytes. The allocator path accepts that cost.

When a caller already owns a stable tail and permits speculative writes, the [earlier experiment](../experiments/local-reservation/tests.zig#L74) illustrates another contract. Start at the committed end K, write the names and align the next actual address. On success publish the new end. On failure leave K unchanged. The tail can be dirty and reusable while all earlier answers stay intact. This is a separate ownership choice. Scratch growth never changes it.

## 4. Wire contract

**Mini proofs.** [Numeric alternatives](../tests/proofs/contracts.zig#L14) distinguish integer precision, negative zero and an exponent under a late tag. [Malformed members](../tests/proofs/contracts.zig#L122) cover escapes, duplicate names, fixed arity, separators and presence. The [diagnostic fixture](../tests/proofs/recovery.zig#L177) checks the escaped duplicate at byte 10 and the range error at byte 25. The [wide key loop](../tests/proofs/contracts.zig#L231) invokes decoded comparison 32,896 times for 256 reversed escaped keys. This historical count illustrates the cost of a linear search.

### Which declarations qualify

Start with ordinary structs whose named fields describe JSON data. Check every field at `comptime`, including fields inside nested records, list elements and union alternatives. The same check governs decoding, encoding and schema generation.

For example, `struct { name: []const u8, active: bool }` describes `{"name":"Ada","active":true}`. Add a field `on_change: *const fn () void` and the struct falls outside the contract. JSON can carry the user’s name and active status. It cannot supply a callable function. Reject the declaration at `on_change` and explain why. Silently dropping the field or inventing a value would misrepresent the declared type.

Support for specialized layouts such as `packed struct` and `extern struct` remains open. Document any additional supported forms here with their JSON mapping. For a supported declaration, a missing optimization affects the choice of algorithm only.

### One wire contract for every strategy

Accept every legal ordering and spelling under both workspace policies.

| Subject | Required behavior |
|---|---|
| Framing | Accept exactly one root. Permit space, tab, CR and LF around tokens. Reject comments, trailing commas, missing separators, extra values and trailing junk. Distinguish the first member state from the state after a comma. |
| Objects | Closed fields, arbitrary order, exact decoded UTF-8 names, case sensitive, no normalization. Reject unknown names and duplicates including escaped equivalents. A seen bit survives a null value. |
| Booleans | A Zig `bool` accepts the JSON literals `true` and `false`. |
| Presence | A nullable field still requires a key by default. Honor struct policy and field overrides. Only an omittable nullable field can equate absence to null. A native initializer does not make a required wire key optional. |
| Strings | Validate raw UTF-8, JSON escapes and paired surrogates. Reject raw control bytes, isolated surrogates, overlong encodings and truncation. Count decoded bytes, including embedded zero. |
| Arrays | Supported u8 slices represent text. Other supported slices represent variable lists. Fixed arrays, including byte arrays, require exactly their declared number of elements. |
| Enums and unions | Enum names are strings. A tagged union is a closed flattened object with one required discriminator (default key `type`) and a struct payload. Select solely by the decoded tag. On replay verify any saved ordinal against the tag. |
| Integers | Parse the author’s signed or unsigned 1–64 bit type, including odd widths. Check sign and magnitude before multiply/add. Handle signed minimum explicitly. Accept minus zero. Reject unsigned negative nonzero, overflow, strings, fractions and exponents. |
| Floating point | Enforce JSON spelling before direct conversion to f32 or f64. Preserve signed zero, destination rounding and subnormals. Allow rounding to zero. Reject nonfinite results. A generic f64 intermediate can destroy integer precision or change f32 rounding. |

The support contract includes finite values of recursively declared types through supported slice fields, subject to the general decoder’s resource limits. Reject non-slice pointers, sentinel slices, nested optionals, omittable non-nullable fields, non-struct union payloads and discriminator collisions. Report unsupported layouts, unsupported slice attributes and invalid metadata at the offending declaration path.

### When to validate a value

**Complete every check that can reject the wire document before the result request.** This includes trailing input and the last field of the last row. The selected union tag determines which checks apply. A count, closing quote or storage estimate alone says nothing about validity.

| Value | Validation and measurement | Construction from the same immutable input |
|---|---|---|
| Retained string | Validate raw UTF-8, escapes and declared limits. Add the decoded length to `text_bytes`. | Decode into the text suffix and bind the slice. |
| Integer | Check spelling, sign and range for the declared width. | Convert into the destination. |
| Float | Establish that conversion to the destination type meets the wire rules, including finiteness. | Preserve the required rounding and sign. |
| Boolean or enum | Validate the literal or match the decoded name. Count no retained bytes. | Store the typed value. |
| Object or tagged union | Check decoded keys, duplicates, presence and actual tag. Apply the selected payload rules. | Dispatch by key and verify the saved choice against the tag. |

The [u32 example](../experiments/local-reservation/exact.zig#L80) uses JSON grammar plus a digit check and a comparison with `4294967295`. It accepts `-0`. Conversion happens once, during construction. For `[]const u7` the input `[1,2,999]` must fail at byte 5, index 2, before allocation. The integer example proves no shortcut for floats. If checking a float requires conversion, account for that work explicitly.

The [SIMD scans](#scanning-blocks-of-json-with-simd) can locate boundaries. The deferred experiments use a count alone where the next visit owns validation. An allocator-backed reader must also validate each item and record any nested counts before allocating. For `[[1,2],[3]]` the [ordered facts](#define-the-sequence-independently) are `[2,2,1]`.

### Field selection

**Start with full field identification on both passes. Do not predict field order.** Generate one matcher per distinct set of legal names and use it for every member in the baseline. A union can act on a discriminator as soon as the reader encounters it.

- **Short plain keys.** Compare the whole name in a machine word when it fits. Include the closing quote when convenient. After the opening quote, `user_ip"` fits in eight bytes on Bob. Check the available input before loading and verify the exact key boundary.
- **Longer plain keys.** Use fixed-length equality and let the compiler vectorize it where profitable.
- **Escaped keys.** Validate and decode the key once per lookup. Reuse the decoded bytes for all candidate comparisons.

Parse whitespace and the colon separately. Use the field index for presence and dispatch. Reject unknown names and catch duplicates before a second assignment, including when one spelling uses escapes.

The [deferred capture example](#which-keys-must-capture-recognize) omits some lookups. For the allocator path, an escaped spelling such as `"st\u0061tus"` must trigger the same checks as `"status"` before allocation. Preserve bounds and diagnostics for invalid input.

### Encode and describe the same type

Generate the encoder and schema writer from the same validated declaration and effective wire rules as the decoder.

The generated encoder writes fields in declaration order, puts the selected tag first, omits null only when permitted and escapes names and text. It rejects invalid text and nonfinite numbers, propagates sink errors and leaves flushing to the owner. A writer may already have a prefix when it fails. Re-encoding need not reproduce original key order, whitespace or escapes.

The generated schema writer projects descriptions, required names, closed properties, nullable alternatives, enum names, integer bounds, fixed item counts and disjoint constant-tag branches. A schema category such as integer cannot enforce every lexical or native conversion rule. Keep the decoder authoritative. The workspace format, number of passes and scratch capacity never appear in the wire schema.

### Preserve failure identity

A wire rejection supplies a reason, original zero-based byte offset and field/index path if diagnostics were requested. Record the full depth even when the caller can store only a prefix. Unknown names cannot leave borrowed source slices in the path. Test null diagnostics, zero segment capacity, one segment and full capacity. Success and resource failures leave the old diagnostic **and its backing storage** untouched.

With sufficient workspace, check these cases under both policies.

- For `struct { a: ?bool }`, the second key in `{"a":null,"\u0061":false}` repeats `a`. Report the duplicate at its opening quote, byte 10.
- For an `add` payload with `scores: []const u7`, use one leading space followed by `{"events":[{"scores":[2,999],"type":"add"}]}`. The first digit of `999` is at byte 25. Report a range error there with depth four and path `events[0].scores[1]`.

Keep speculative diagnostics local. A failed field-name comparison leaves the cursor at the original key. A bounded probe must find exactly one valid discriminator in this object. If selection fails, report the decisive structural or discriminator error at its original location. Otherwise the selected typed visit owns payload errors. Keep the enclosing path and absolute offsets throughout. Use the same precedence for both workspaces. Never run another root validation to produce a diagnostic or search past a resource failure for a later wire error.

The [failing allocator test](../experiments/local-reservation/tests.zig#L142) distinguishes wire errors from a valid input that reaches allocation. Apply the same test to late enum, range and presence failures. A contradiction between a sealed choice and a verified tag during construction is an internal error. Preserve the diagnostic on internal and resource failures.

## 5. Ordered facts

The sequence below defines exactly what the combined reference records. Other strategies may complete a value directly, keep only totals or use a different sequence. Every recording strategy must state how its consumer knows what comes next, including when a child has already finished.

**Mini proofs.** The [independent renderer](../tests/proofs/model.zig#L42) writes expected facts from the chosen semantic values before it knows anything about the producer’s physical operations. [A nullable fixed choice](../tests/proofs/contracts.zig#L91) still contributes its ordinal and the older [empty text and lists test](../tests/proofs/contracts.zig#L273) records a length pair for early text delivery. The allocator reference omits that pair. [All tags versus deterministic omission](../tests/proofs/visit.zig#L259) tests both ends using sparse native tag values.

### The grammar supplies the labels

For [Alice and Bob](#1-combined-reader), `[2,3,2]` means two groups, three scores, two scores. The generated code knows which count comes next. It needs no field path, type identifier or occurrence number alongside each count. Both counters live outside the fact sequence.

### Define the sequence independently

Let S(value) be the facts required by construction. The following definition is an oracle for the final prefix. It says nothing about when a fact becomes known or where a pending location lives. Concatenation follows the order of actual members or elements in the source.

```text
S(scalar or enum)       = []
S(absent or null)       = []
S(present optional x)   = S(x)
S(retained string s)    = []  (add decoded_bytes(s) to text_bytes)
S(fixed array a)        = concatenate S(a[i]) for i in order
S(variable list a)      = [element_count(a)] ++ concatenate S(a[i]) in order
S(record r)             = concatenate S(present field value) in wire order
S(tagged object u)      = [local_ordinal(u)] ++ S(selected payload members in wire order)
```

The tag member itself is excluded from the payload. This is preorder over **logical values**, with a parent’s count or selection before any dependent children. The key order among siblings is physical wire order. The order in which a producer learns the answers can differ from both. A structural probe never participates in S.

Define the expected text independently as the concatenation of the selected retained strings in this same traversal. Measurement only needs its total length. Construction uses the input to recover each body and its individual extent.

### Binding rules and omissions

An empty string contributes zero text bytes and no cells. An empty variable list contributes `[0]`. Absence and null contribute nothing. A fixed array contributes its children. A fixed-size payload can still contain a scheduled choice. Skipping a subtree solely because it allocates no bytes can desynchronize subsequent reads.

A branch ordinal is local to a particular generated union. Assign dense declaration indices starting at zero, independently of a native enum’s underlying numeric representation. Validate the map in both directions. The same ordinal can be reused by unrelated unions. The sequence is private to one call and never crosses a schema revision.

Omit a fact only when the consumer can decide to omit it **before** trying to read it. Both visits can recognize that the first decoded member is the discriminator, even with escapes. Under the first-tag omission rule, always record a non-first tag’s ordinal. Arbitrary omissions are particularly dangerous because unrelated neighboring numbers may be plausible values for one another.

## 6. Permanent text

### Measure decoded bytes and write them on replay

**Count decoded bytes, then write them together.** In the first pass, sum the lengths of the selected strings’ decoded UTF-8 fragments. On the second pass, start the text cursor at `block[native_bytes..]`. For each string, remember the cursor, write its fragments directly and bind the slice from the remembered position to the new cursor. There is no terminator or separator. The next string starts at that cursor.

[The reader](../experiments/local-reservation/exact.zig#L53) uses the same fragment loop with and without an output sink. It follows Zig’s [Scanner fragment handling](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L192-L209). The [SIMD delivery experiment](../experiments/simd-scanning/string_delivery.zig#L50) demonstrates a bounded copy loop that can write at the final address without spare padding.

The quoted source extent Q and the decoded length D are different units. Only D contributes to `text_bytes`.

| JSON spelling | Q including quotes | D in UTF-8 | Permanent bytes, hex |
|---|---:|---:|---|
| `""` | 2 | 0 | empty |
| `"ab"` | 4 | 2 | 61 62 |
| `"a\u0062"` | 9 | 2 | 61 62 |
| `"\u0000"` | 8 | 1 | 00 |
| `"é"` | 4 | 2 | c3 a9 |
| `"\uD83D\uDE00"` | 14 | 4 | f0 9f 98 80 |

Keys, discriminator spellings and ordinary enum names consume no permanent text. The string `"12"` contributes two bytes as a label and zero as an enum. Count repeated strings separately, even when they have equal lengths or equal bytes.

### Bind without walking the body

Earlier [capture](../tests/proofs/text.zig#L54) and [binding](../tests/proofs/text.zig#L86) tests wrote into an existing tail on the first visit and stored Q and D so replay could jump over each spelling. Their [boundary test](../tests/proofs/text.zig#L100) checks the actual destination addresses. That optimization requires a writable destination from the start. The allocator path reads the spelling again and needs no length pair per string.

### Define “once” precisely

Each retained byte is written once at its permanent address. Escapes may be interpreted on both walks. A local tag lookup may inspect the spelling again. Count source visits separately from permanent writes.

## 7. Union selection

**Only the tag selects the arm.** Read the discriminator at this object’s depth, wherever it occurs. A missing, duplicate, unknown or wrongly typed tag is an error, even if a payload key occurs in only one arm. Validate the payload against the arm the tag names. Never try another arm on failure.

In the all-tags reference, append a first tag’s ordinal directly. The [one-cell example](../experiments/deferred-union/tests.zig#L300) needs no pending index. For a late tag, use the declaration rules below. Construction reads the saved ordinal at object entry and checks the tag in place without a second search.

**Mini proofs.** [The union handler](../tests/proofs/visit.zig#L202) visits the same declared payload type before a late tag. It patches inside the member loop and bounds a selected incompatible traversal by the probe end. [Nested escaped lookalikes](../tests/proofs/contracts.zig#L43), [invalid tags and deep openings](../tests/proofs/contracts.zig#L61) and [incorrect saved ordinals](../tests/proofs/contracts.zig#L164) exercise distinct failure points.

### What the two lists can defer

**When capture can proceed without the tag, reserve the ordinal before the first payload child.** Save its [index in the current call](#8-pending-slots) and append child facts in wire order. As soon as the tag arrives, write the ordinal at that index and continue. The [middle-tag example](../experiments/deferred-union/tests.zig#L73) demonstrates the timing using a [separate stack of indices](../experiments/deferred-union/work.zig#L53). The following sibling binds its own string from the next pair.

The [compile-time rule](../experiments/deferred-union/reader.zig#L61) below describes the earlier reader with a writable tail and deferred checks. For the allocator path, continue without a tag only when **validation, counts and byte accounting** are all independent of the arm. Otherwise use the bounded lookup below.

| What the declaration guarantees | Operation before a late tag | Evidence |
|---|---|---|
| All arms use the same declared payload type | Visit that type directly. It can delegate to another union reader. | [Nested notes](../experiments/deferred-union/tests.zig#L39) deliver `hello` with three pending slots. |
| Retained text is present, with no nested tags or enum names | Count arrays, copy string values and skip ordinary scalars. Below the union, skip key identities. | [160 shuffled results](../experiments/deferred-union/tests.zig#L181) include publications and departments with different nested layouts. None needed a search. |
| No nested tags and no retained text | Count arrays and skip scalars, including [quoted enum names](../experiments/deferred-union/tests.zig#L281). | [Numeric lists](../experiments/deferred-union/tests.zig#L95) wait for the tag before conversion. |
| No rule above applies | Read the tag with a [bounded local lookup](../experiments/deferred-union/reader.zig#L96) before processing the payload. | [Labels and codes](../experiments/deferred-union/tests.zig#L128) use the same quoted prefix. |

**One extra count admits fixed arrays.** The [generic loop](../experiments/deferred-union/reader.zig#L138) records a count for every array. [Replay](../experiments/deferred-union/reader.zig#L285) consumes the extra count and checks fixed arity. Use this convention only when both visits agree. The [combined reference sequence](#define-the-sequence-independently) omits fixed counts, so its generic loop requires variable arrays throughout the region. Otherwise use typed capture or local lookup.

**A count can precede numeric interpretation.** The integer case preserves `9007199254740993` exactly and rejects `1e0`. The floating case rounds that integer and preserves the sign of `-0`. Counting alone works for deferred capture. The allocator path needs the selected numeric rules before it can approve the payload.

### When capture needs the tag before it can continue

Saving the ordinal’s position preserves the order of facts. The first quoted element below also needs a decision about permanent storage.

```json
{"payload":["12","34"],"type":"labels"}
```

In the [worked report](#13-worked-report), changing only the tag to `codes` changes what `"12"` and `"34"` mean. Labels require four text bytes and two native slice descriptors. Codes require two enum elements and validation of each decoded name. A reserved ordinal fixes the order of facts but cannot determine the storage or validation rules.

Read a first tag directly. For a late incompatible tag, look it up locally, then resume at the object opening. The [two tag positions](../experiments/deferred-union/tests.zig#L128) produced zero and one local searches respectively, with no search on replay. Reuse this decision rule and complete the selected checks before requesting the result.

Use the following bounded lookup when eligibility is uncertain. Do not generate a field-by-field comparison of union arms. The [standalone reader](../experiments/deferred-union/reader.zig#L96) uses the default `type` key, 96-byte name buffers and a depth limit of 32 for structural scans. The combined reader must derive its bounds from the supported declaration and enforced limits.

1. Copy the cursor at the object opening. Bound it by the enclosing value’s permitted range. Track matching delimiters and string escapes. Compare decoded keys at this object’s depth only. A tag-looking substring and a tag in a child object do not select the parent.
2. Find the discriminator, reject invalid identity and check uniqueness through the matching brace. Record selection and exclusive end locally. Use a checked depth bound derived from the permitted shape. Leave the payload, scratch, result, main seen bits and published diagnostic untouched.
3. Return to the original opening. Append the selected local ordinal. Capture the selected payload in a bounded cursor with original absolute coordinates. Check field names, duplicates, required masks, tag agreement and exact close. Apply the [validation schedule](#when-to-validate-a-value) to each payload value. Resume the outer cursor at the exclusive end, leaving the following separator to its parent.
4. In construction select from the saved ordinal, initialize the native union before taking its payload address, and compare the real tag in place. Reject ordinal range or agreement failures. A second tag search would repeat precisely the work the ordinal is meant to save.

The probe reads the tag and locates the object end. The selected reader completes all payload checks. Keep the original order of facts, including those of any siblings that follow this object.

## 8. Pending slots

**Save the index in the function reading the array or union.** The function stays active until it knows the count or the tag. A local `usize` lasts exactly as long as needed. For an [explicit traversal frame](../experiments/recursive-generation/reader.zig#L37), put the same index in that frame. In either case the metadata buffer grows in one direction.

### Store the answer where construction will need it

For `[[1,2,3],[4,5]]`, construction needs the outer length first. Capture learns it last.

| First pass | Recorded counts | Action |
|---|---|---|
| Open outer array | `[?]` | Remember index 0. |
| Open first child | `[?, ?]` | The child remembers index 1. |
| Close first child | `[?, 3]` | Write 3 at index 1 and return. |
| Open second child | `[?, 3, ?]` | The next child remembers index 2. |
| Close second child | `[?, 3, 2]` | Write 2 at index 2 and return. |
| Close outer array | `[2, 3, 2]` | Write 2 at index 0. |

Each `?` occupies one initialized cell. The [shared report](../experiments/workspace-mechanics/tests.zig#L57) checks these exact writes in order, including the two equal counts. The [generated child example](../experiments/child-codec-sharing/proof.zig) reads the counts in opening order to rebuild the rows.

The [recorder](../experiments/workspace-mechanics/workspace.zig#L150) uses three simple rules.

1. **Open.** Save the current number of recorded cells, then append a zero placeholder. Zero is also a legal answer. Control flow tells us which values are unfinished.
2. **Fill once.** After the child calls, check that the count or ordinal fits `Cell`. Get the current slice and write at the saved index. The buffer may have moved. An index still works where a saved pointer could dangle.
3. **Finish or unwind.** Each successful call fills its own slot before returning. At the root, expose only the completed prefix as `[]const Cell`. On error unwind the calls and discard the recording. [Start the next call at zero](../experiments/workspace-mechanics/workspace.zig#L167).

Keep the index private to the call. A bare integer cannot distinguish two uses of the same position. Passing it between calls or resolving it twice breaks the contract. Keeping it local avoids the need for a registry of active handles. Verification builds [check the actual patch index](../experiments/workspace-mechanics/workspace.zig#L123) against independently expected positions.

Zig’s own parser uses the same trick. It [saves the function declaration index, parses the body and fills the node](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/zig/Parse.zig#L667-L678). Its [reserve and set helpers](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/zig/Parse.zig#L83-L92) work with node indices. Here a failed capture can discard all its facts together.

### Worked nested lifetime

This historical trace uses the early-delivery schedule with length pairs. The allocator reference records only the two ordinals and the list count, `[2,1,1]`, plus five decoded bytes in the text total.

Assume a report variant with ordinal 2 and a warning variant with ordinal 1. Both tags arrive last. At each level the arms use the same declared payload type.

```json
{"children":[{"message":"hello","type":"warning"}],"type":"report"}
```

Each pending position below is a zero-based index, innermost first. The last two columns count metadata cells only. The **suffix** experiment stores the same indices at the right edge of the buffer as a second stack.

| Event | Recorded facts | Pending positions | Local indices | Suffix |
|---|---|---|---:|---:|
| Enter enclosing union | ? | 0 | 1 | 2 |
| Open children | ? ? | 1 0 | 2 | 4 |
| Enter child union | ? ? ? | 2 1 0 | 3 | 6 |
| Deliver hello and record Q,D | ? ? ? 7 5 | 2 1 0 | 5 | 8 |
| Read warning | ? ? 1 7 5 | 1 0 | 5 | 7 |
| Close list | ? 1 1 7 5 | 0 | 5 | 6 |
| Read report | 2 1 1 7 5 | empty | 5 | 5 |

The [executable trace](../experiments/deferred-union/demo.zig#L10) and [JSON tests](../experiments/deferred-union/tests.zig#L39) use the suffix. They measured eight cells at peak and five at seal. The local column predicts the same early-delivery schedule with indices kept in the three active calls. The [workspace experiment](../experiments/workspace-mechanics/cases.zig#L54) compares both placements on counts and choices.

### When the index changes the cell width

The [1,000-list test](../experiments/workspace-mechanics/tests.zig#L199) records counts from 0 through 100. Only one count is unfinished at a time. Local indices let the 1,000 counts fit in 1,000 bytes of `u7` cells on Bob. The suffix must also store index 999. That widens every cell to `u10`, so the peak is 1,001 cells or 2,002 bytes.

Keep the simpler local variable. It avoids a second stack, shifting indices on growth and widening the buffer for positions. Charge local indices to traversal storage. The [optimized probes](../experiments/workspace-mechanics/README.md#optimized-code) show why source-level variable sizes alone cannot predict the compiled stack cost.

## 9. Native layout

### Do we need aggregate totals?

**Yes for sizing an exact request. Each individual reservation still uses its own count.** Keep two checked `usize` counters in the call. Their values are byte counts, independent of the width selected for metadata cells.

| Counter | What it includes | What it excludes |
|---|---|---|
| `native_bytes` | Whole runs of native elements in encounter order, including internal struct padding and gaps between runs | The root returned by value and fields already counted in a containing row |
| `text_bytes` | Actual decoded UTF-8 bytes retained by the selected answer | Quotes, escape syntax, keys, enum names and terminators |

For a list of strings, the slice descriptors belong to native storage. The bytes they point to belong to text. Scratch, diagnostics and allocator overhead are separate.

```text
one aligned block of checked_add(native_bytes, text_bytes) bytes
[ native run ][ gap ][ native run ] ... [ contiguous UTF-8 ]
0                                       native_bytes        end
```

The [earlier bucket experiment](../experiments/alignment-buckets/README.md) showed that arrays can share pools by alignment. We use a single native cursor instead. This keeps reservation local and removes the counters and cursors for separate pools. The experiments establish no speed advantage for either approach.

### Lay out from the actual address

Use a base aligned for the strictest possible run. Relative offsets then have the same alignment as their final addresses. Apply the following operation in **reservation order** during sizing and again when claiming a run. Check all arithmetic before taking pointers or slices.

```text
reserve(E, n, offset):
    if n == 0 or sizeOf(E) == 0: return an empty byte interval and keep offset unchanged
    start = checked_align_forward(offset, alignOf(E))
    end = checked_add(start, checked_mul(n, sizeOf(E)))
    during construction require end <= native_bytes
    take [start, end) and advance to end
```

The last end is `native_bytes`. No rounding is needed before byte-aligned text. For an existing tail of arbitrary alignment, [Runs.claim](../experiments/local-reservation/runs.zig#L8) aligns the current pointer, as Zig’s [FixedBufferAllocator](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/heap/FixedBufferAllocator.zig#L62-L72) does. Never assume that an offset from an unaligned base gives the right answer.

**Two totals describe the finished layout. Computing them can require more information.** One u16 followed by one u64 from an aligned base uses 16 bytes. The same runs reversed use 10. [The counterexample](../experiments/local-reservation/tests.zig#L103) rules out merely adding element sizes. A parent list also learns its count at close, after seeing its children. Adding padding in closing order can give the wrong answer.

For the [tested Report](../experiments/local-reservation/exact.zig#L29), all 32-byte Group rows precede all u32 runs. Neither introduces a gap from an eight-byte-aligned start. Adding the sizes at close works here. In the [worked report](#13-worked-report), no variable list contains another variable list. Closing order agrees with reservation order, so measurement can add each gap and run at close.

Where neither shortcut is proved, use a bounded sizing walk before requesting the block. Follow the validated input and recorded choices and counts in construction order, advancing a byte offset without writing rows. Counts alone may lack field identity. Charge this additional work and test it on nested mixed alignments. This is a proposed fallback. The small Report experiment leaves the general two-pass question open.

### Reserve before descending

Read the current list’s count, reserve all its elements contiguously, then initialize them in order. This keeps siblings adjacent. Fixed arrays live inline. Empty and zero-sized runs keep their logical lengths and cost no bytes or alignment gap. Check the exact number of elements and the close before exposing the slice.

In the [hand-written proof](../experiments/local-reservation/tests.zig#L36), both rows and Alice’s three scores have addresses before the test supplies Bob’s count. Changing his count from 2 to 200 leaves all those addresses unchanged at each of eight starting alignments. The aligned example grows from 92 to 884 bytes. [One byte short](../experiments/local-reservation/tests.zig#L74) at the last claim leaves earlier answers intact.

The [interleaved example](../experiments/local-reservation/tests.zig#L214) needs 96 bytes when each name precedes its scores and 92 for a contiguous text prefix. In a [different example](../experiments/local-reservation/tests.zig#L120), seven decoded bytes need one padding byte before the rows and none after them. Placing text last reduces the request from 80 to 79 bytes. These are space measurements for specific inputs.

The [allocator comparison](../experiments/local-reservation/tests.zig#L172) checks both text positions across 256 seeded reports, including shuffled fields and escaped keys. The experiment has scratch for 32 groups. All eight tests passed in each mode on Bob with Zig 0.17.1. Run from the repository root.

```sh
cd zig
for mode in Debug ReleaseSafe; do
    zig test -O "$mode" --dep fixtures -Mroot=experiments/local-reservation/tests.zig \
        -Mfixtures=experiments/fixtures/root.zig || exit 1
done
```
### Boundary for recursive values

**Use the ordinary array layout for finite recursive trees.** Record each list’s immediate count during measurement. On replay, [claim the entire run](../experiments/recursive-generation/reader.zig#L178) before visiting its first child. This keeps siblings adjacent even when their children use the same storage pool. Recounting the remaining subtree at every level can make a chain quadratic.

In the [four-node test](../experiments/recursive-generation/tests.zig#L27), R has children A and B, and A has child C. Measurement visits R, A, C, B and records `[2, 1, 0, 0]`. R returns by value. The first count reserves A and B at offsets 0 and 32, so C starts at 64. The [earlier implementation](../experiments/recursive-generation/storage.zig#L95) places the four name bytes `RACB` at 96 for one 100-byte request on Bob. The sibling reservation rule carries over to a single cursor.

**Bound simultaneous descent.** Start with ordinary typed calls and check the depth limit before entering each object or array on both visits. Returning from a child releases its frame. The [4,096 leaf siblings](../experiments/recursive-generation/tests.zig#L230) needed only four open containers, but their 4,097 list counts remained live for replay. Budget those facts separately. The [explicit frames](../experiments/recursive-generation/reader.zig#L190) demonstrate a separately budgeted alternative if a future requirement justifies the extra machinery. A [bounded scratch claim](#codec-storage-contracts) leaves the machine stack subject to the depth policy.

The [chain test](../experiments/recursive-generation/tests.zig#L190) checks `DepthLimit` with both approaches and `FramesFull` when the explicit slice is one frame short. Its ceilings of 64 and 4,096 open containers are experimental. Choose a call depth that fits the target’s stack budget. The [compiled stack measurements](../experiments/recursive-generation/README.md#compiled-stack-cost) depend on the declaration and build.

Account for the scanner’s nesting separately. At a typed depth limit of one, the experiment’s [string reader](../experiments/recursive-generation/reader.zig#L120) rejects `{"type":[]}` after the scanner consumes `[`. Scanner depth briefly reaches two without a second typed descent. For a strict scanner bound, [peek at the token kind](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L1092-L1103) before [consuming an opening](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L309-L338), including where a scalar is expected.

**Scope of the proof.** The [2,048 seeded documents](../experiments/recursive-generation/tests.zig#L129) exercise fixed and expandable workspaces, including direct and mutual recursion. A [late numeric failure](../experiments/recursive-generation/tests.zig#L314) preserves the original offset, path and earlier answer.

The [expression chain](../experiments/recursive-generation/tests.zig#L190) adds nine scanner tokens per nested call per pass, even with every tag last. The experiment [assumes distinct payload keys](../experiments/recursive-generation/storage.zig#L37), infers a choice from a key and checks the eventual tag. That shortcut limits what the test proves about repeated source work. In the codec, [only the tag selects the arm](#7-union-selection). Bound any repeated lookahead separately.

The first usable codec still needs [general-purpose coverage](#when-a-conclusion-is-justified) through the public entry point, a termination rule for encoding finite trees and a schema representation for recursive declarations. Cyclic object identity and arbitrary pointer graphs remain outside the contract.

Run the 12 standalone tests in each mode from the repository root on Bob with Zig 0.17.1.

```sh
cd zig
for mode in Debug ReleaseSafe; do
    zig test -O "$mode" --dep fixtures -Mroot=experiments/recursive-generation/tests.zig \
        -Mfixtures=experiments/fixtures/root.zig || exit 1
done
```

## 10. Construction

### The whole call

The reference uses one typed reader and the [concrete workspace](#static-dispatch-for-child-codecs) chosen for the call. Children advance shared cursors. Only the root requests and publishes storage.

```text
combined(T, result_allocator, work, input):
    reset logical scratch and release it on every exit
    validate_and_measure(T, input, work)
    require complete root, legal trailing whitespace and all wire checks passed
    facts = seal(work)
    finish sizing in reservation order if necessary, leaving facts ready for replay
    size = checked_add(native_bytes, text_bytes)
    block = aligned request for size bytes, or empty if size is zero
    on failure release any owned block
    rows = cursor(block[0 .. native_bytes])
    text = cursor(block[native_bytes .. size])
    value = construct(T, input, facts, rows, text)
    require complete root, all fields and claimed elements initialized
    require facts, rows and text exhausted exactly
    return value with its backing storage under the caller’s ownership
```

Verify the checked operations even after successful measurement. The source stays immutable and scratch cannot move after sealing. An allocator rejection is a resource failure. A disagreement with the sealed data is an internal failure. Neither publishes a partial value.

### Producer and consumer at the same occurrence

| Occurrence | Measurement | Construction |
|---|---|---|
| Scalar or enum | Check the complete typed spelling and range. | Fill the selected field directly. |
| String | Add decoded bytes to the text total. | Save the text cursor, deliver the body and bind the interval just written. |
| Variable list | Save a placeholder index, visit children, patch the count and account for the run in reservation order. | Take the count and claim the whole run before filling the first item. |
| Tagged object | Record the decoded choice before child facts, using a local index or bounded lookup as needed. | Take the ordinal, initialize the selected union arm, verify the actual discriminator and fill its fields. |

A middle tag resolves its slot inside the member loop. The loop then continues through the remaining members. See [union selection](#7-union-selection). For the optional first-tag omission experiment, both visits must recognize the first decoded key before deciding whether to emit or consume the ordinal.

### Construction cursors

The source cursor tracks absolute byte offsets. The fact cursor advances in cells. The native and text cursors each count bytes in their own disjoint slice. An empty list consumes a count without advancing the native cursor. An empty string advances only the source cursor.

A child consumes exactly its own value. The parent owns the next separator. When a composed strategy has already completed a field, skip its verified extent and preserve its value. A missing omittable field receives null.

### Why replay agrees

Both visits see the same immutable document, presence markers and wire order. A list’s recorded count fixes its contiguous run. Each selected tag fixes the same payload. Each retained spelling delivers exactly the number of bytes contributed during measurement. The size calculation and construction follow the same reservation order.

Matching ends alone cannot detect two equal-length strings bound to each other’s fields. Compare the actual slot, source and destination of every occurrence with an independent expectation. The [historical physical checks](../tests/proofs/report.zig#L73) illustrate the observation technique.

## 11. Space bounds

**Size the operations the selected reader performs.** The [two-pass reader](../experiments/codec-storage-contracts/codec.zig#L108) and the reference record one count per variable list and one ordinal per tagged union. The stable-tail experiments also store length pairs for text delivered early. [Finishing a header early](../experiments/mixed-strategies/tests.zig#L260) adds a source extent. Cover the most demanding legal continuation for each resource.

### Codec storage contracts

[Generate the summary alongside the visitor](../experiments/codec-storage-contracts/codec.zig#L54). At `comptime`, combine the codec’s own operations with the summaries of its immediate children. Keep a field’s item limit on that field. Two parents can use the same child under different repetition limits. In the [keep/flip test](../experiments/codec-storage-contracts/tests.zig#L71), both parents reference the same child codec and storage declaration. Ten and 32 levels compile under Zig’s default evaluation quota. The ten-level reader records exactly ten choices and one list count. It never needs 1,024 path descriptions.

**Decline a difficult sizing question.** Treat variable lists, strings and recursive repetitions as unrestricted unless an enforced rule supplies the relevant bound. Use no workload frequencies, generator settings, minimum serialized sizes or inferred cardinalities from document byte budgets. Keep each figure that can be established locally. An unknown or unrepresentable maximum requires expandable storage for that resource. A valid type remains decodable under that policy.

The [author’s declarations](../experiments/codec-storage-contracts/tests.zig#L8) have three distinct effects. The spellings below are those of the experiment.

| Declaration in `json_schema` | Effect |
|---|---|
| `.fields = .{ .groups = .{ .max_items = 2 } }` | Changes the wire contract. Reject the third group before descending into it. |
| `.scratch = .bounded` | Require a finite bound for all explicitly managed scratch. Fail at codec construction if any required component lacks a proof. |
| `.scratch = .{ .max_bytes = 1024 }` | Additionally require the whole fixed workspace to fit the byte budget, including alignment padding. |
| `.scratch = .expandable` | Decline fixed sizing here. Use checked growth and propagate the requirement to parents that use this storage. |

With no scratch declaration, choose fixed storage where proved and expandable storage elsewhere. A scratch assertion never restricts legal input. The [compiler checks](../experiments/codec-storage-contracts/claims.zig#L15) accept a single-list workspace of 240 bytes on Bob, reject 239 bytes and identify `Report.groups` when removing its limit makes a bounded claim impossible. Validate wire rules independently of sizing. Even [a list limited to zero](../experiments/codec-storage-contracts/claims.zig#L48) must expose an unsupported presence rule on its element.

A [direct self-slice](../experiments/codec-storage-contracts/codec.zig#L84) can decline sizing immediately. For indirect recursion, select expandable storage before requesting a circular summary. The [Expression wrapper](../experiments/codec-storage-contracts/tests.zig#L36) makes that choice explicitly. An unmarked indirect cycle can still produce a Zig dependency error in this experiment. Avoid solving cycles to obtain a smaller buffer. The [runtime depth limit](#boundary-for-recursive-values) remains independent of this choice.

### Account for separate resources

| Resource | How to budget it |
|---|---|
| Ordered metadata | Add the cells retained for replay. Choose one width for the root. |
| Reusable decoding buffers | Take the maximum across operations that finish before the next borrow. Add any storage that must remain live concurrently. |
| Active traversal | Keep local indices, seen masks and control state across child calls. Bound simultaneous descent. Siblings and successive passes reuse stack space. |
| Permanent result | Request the checked sum of [native bytes including padding and decoded text bytes](#9-native-layout). |

Expose the [known figures](../experiments/codec-storage-contracts/workspace.zig#L28) at compile time so callers can choose storage. Report the cell count bound, cell type and stride, name buffer bound, and workspace size and alignment. Mark expandable components explicitly. Lists of numbers and lists of strings each need just one count for the reference. Their result byte totals can still grow with the input.

**Share one name buffer per decode.** Size it for the longest decoded key, tag or enum spelling needed by any participating operation. [Match the name](../experiments/codec-storage-contracts/codec.zig#L255), retain only its index and release the bytes before reading another name or calling a child. If the bound is unknown, grow the buffer before lending it. A saved key needed after descent would require separate storage. The [escaped-name test](../experiments/codec-storage-contracts/tests.zig#L150) overwrites released bytes and rejects overlapping borrows.

Charge scanner state and backing, allocation counters, layout cursors, handles and padding to the workspace. For fixed storage, check `@sizeOf(Workspace)`. For expandable storage, also report backing capacity and transient allocations during growth. Account separately for the input, result, caller’s diagnostic storage, test instrumentation, allocator overhead and native stack. A depth limit does not specify the compiled frame size.

[Measured on Bob](../experiments/codec-storage-contracts/tests.zig#L333) with Zig 0.17.1, all these workspaces have eight-byte alignment. The totals include the test observer pointer.

| Two-pass fixture | Fact array | Shared name buffer | Whole fixed workspace |
|---|---:|---:|---:|
| Person | 0 B | 10 B | 216 B |
| Decision with a two-way union | 1 B | 8 B | 216 B |
| Two groups, up to 255 scores each | 3 B | 6 B | 264 B |
| Unrestricted list of enums with a 512-byte spelling | 8 B | 512 B | 752 B |

The [million-element test](../experiments/codec-storage-contracts/tests.zig#L105) reused one buffer address for two million name reads across the two passes with a failing scratch allocator. Conversely, [4,096 groups with empty scores](../experiments/codec-storage-contracts/tests.zig#L241) needed 4,097 counts. Only the facts grew. The name buffer stayed at six bytes. The same test forced a growth failure, then successfully reused the workspace on the next call.

### Compose peak and final size

**For the ordered facts in §5, peak occupied cells equal the final count on a successful call.** Each append adds a cell. Filling a placeholder changes a value and leaves the length alone. We can size the array without working out how many parent counts are open at the same time.

[Compose the bounds locally](../experiments/codec-storage-contracts/workspace.zig#L38). Add coexisting fields. Take the largest alternative plus any recorded ordinal. Repeat the child’s contribution by the fixed length or enforced maximum. An empty repetition contributes zero. Reordering fields preserves the length when the same facts are recorded.

For a variable list that records one count and whose element can leave at most F cells, the upper bound is `1 + n × F` for a proven maximum of n items. Without a maximum, **zero persistent cells per element still gives one cell for the entire list**. The child may borrow and release scratch on every iteration. Any positive or unknown persistent contribution instead requires expandable facts. A local list count still needs its own range check.

The [two-ended comparison](#worked-nested-lifetime) also stores one index per open slot. With at most M final facts and D open slots, M + D cells suffice there. In the selected design M cells suffice. Budget the active calls or explicit frames separately.

Use checked multiplication by `@sizeOf(Cell)` for bytes. Account separately for unused capacity and any overlap in the lifetimes of old and new allocations. If [bound arithmetic overflows](../experiments/codec-storage-contracts/tests.zig#L322), apply the unknown-bound policy. Return `SizeOverflow` if an actual size calculation cannot be represented.

### Select one integer type before capture

Choose one unsigned `Cell` for the root’s [concrete workspace](#static-dispatch-for-child-codecs). For automatic scratch, bound the largest value the selected schedule can record anywhere in the root or its children. Size the number of cells separately. The local index always has type `usize`.

The [bounded example](../experiments/child-codec-sharing/bounds.zig#L38) combines required fields and repeated children at compile time. A company limited to two employees still needs `u9` when [one employee can have 256 permissions](../experiments/child-codec-sharing/tests.zig#L261). Conversely, [opening slot 300](../experiments/child-codec-sharing/tests.zig#L176) after 300 empty lists leaves `u8` sufficient for counts bounded by 200. The [automatic call](../experiments/child-codec-sharing/codec.zig#L109) instantiates the resulting fixed array for these bounded examples.

The reference stores only counts and ordinals in cells. The two result counters remain `usize` even with narrow cells. Include the first two rows below only for a strategy that records those lengths.

| Stored value | Evidence for the maximum |
|---|---|
| Quoted extent Q or a saved source span | Enforced maximum source bytes, including quotes for Q. Otherwise use `usize`. |
| Decoded byte length D | Enforced UTF-8 byte limit or a bound on that token’s quoted extent. Otherwise use `usize`. |
| List count | Enforced maximum items on that list. Otherwise use `usize`. |
| Local union ordinal | Largest dense ordinal, k − 1 for k legal variants. |

[Choose the unsigned range](../experiments/codec-storage-contracts/workspace.zig#L66) using Zig’s [IntFittingRange](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/math.zig#L799-L821) with at least one bit. The [count tests](../experiments/codec-storage-contracts/tests.zig#L215) select `u8`, `u9`, `u16` and `u17` at 255, 256, 65,535 and 65,536 items. Use `@sizeOf(Cell)` for stride. A bound on groups alone leaves the scores count at `usize` unless scores also have a limit.

Check wire limits before narrowing. Reject an [excess item](../experiments/codec-storage-contracts/tests.zig#L190) at its opening token with its index in the path. A legal count of 256 in [manually selected byte cells](../experiments/workspace-mechanics/tests.zig#L213) instead returns `SizeOverflow` with the diagnostic untouched. Growing capacity cannot widen a cell.

### Pre-assembly metadata sizing spike

The [early arithmetic proofs](../tests/proofs/bounds.zig#L14) separated live and final bytes and [tested width boundaries](../tests/proofs/bounds.zig#L140). The [first experiment](../experiments/metadata-sizing/tests.zig#L24) constructs actual arrays, including zero bytes, and [checks reservations independently](../experiments/metadata-sizing/observer.zig). Retain those arithmetic controls. Retire its [minimum wire size calculation](../experiments/metadata-sizing/sizing.zig#L99) and independent walk of descendants. They duplicated wire rules and exhausted the evaluation quota on shared types. The [replacement](../experiments/codec-storage-contracts/README.md) measures and constructs values for [128 seeds on each of 19 fixture shapes](../experiments/codec-storage-contracts/tests.zig#L43). Samples challenge the bounds and never determine them.

On Bob with Zig 0.17.1, all 15 sizing tests and 13 contract tests passed in both Debug and ReleaseSafe. The [contract script](../experiments/codec-storage-contracts/check.sh) also accepted the exact budget and verified four expected compiler rejections by diagnostic. Reproduce both proofs from the repository root.

```sh
cd zig/experiments/metadata-sizing
for mode in Debug ReleaseSafe; do
    zig test -O "$mode" --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig || exit 1
done
../codec-storage-contracts/check.sh
```

**Still to verify in the assembled reader.** Apply the same contracts to the reference’s sizing state, saved extents and concurrent lookahead. The fixture reader uses required fields and can infer a union arm from a distinctive key. Preserve [tag-only selection](#7-union-selection) and the [wire contract](#4-wire-contract). Verify complete error paths, the first excess source byte for a quoted limit and the start of the character or escape exceeding a decoded limit. Exercise malformed input at the scanner depth boundary as well as valid inputs.

### Two hundred strings

For 200 retained strings with a decoded maximum of 100 bytes each, `text_bytes` can reach 20,000. A variable list adds 200 native slice descriptors occupying 3,200 bytes on Bob and one count in scratch. The [early-delivery strategy](#bind-without-walking-the-body) would also need 400 length cells. Its scratch requirement belongs to that strategy alone.

## 12. Capacity and recovery

**The workspace policy is selected before decoding.** Follow the [codec storage contract](#codec-storage-contracts). A bounded implementation can use fixed or expandable backing subject to the author’s assertion. Unknown requirements need expandable backing. The automatic small-call form in [§2](#2-generated-codec) uses fixed storage. For a given strategy both policies preserve the same schedule and result layout. The generator selects the [general-purpose strategy](#bounded-general-purpose-decoder) by shape, independently of the workspace policy. Running out of scratch or result space never authorizes switching decoders or retrying.

| Workspace | When the pending operation will not fit |
|---|---|
| Fixed `[]Cell` | Return `PlanFull` immediately. Make no allocation and publish no result. |
| Expandable `std.ArrayList(Cell)` | Grow with the supplied allocator and complete the pending operation once. Propagate allocation failure. |

Check every reservation, including those in a proven fixed workspace. The short fixed buffers in the failure tests deliberately exercise the low-level writer. Their capacities make no guarantee about a complete decode.

### One reservation operation

The [recursive reader’s `open`](../experiments/recursive-generation/storage.zig#L68) shows the single-cell case. Remember `items.len`, append a zero with `append` or `appendBounded` and return that index. [At list close](../experiments/recursive-generation/reader.zig#L230) the saved index identifies the count in the current slice.

For a multi-cell operation, check space for the whole operation before performing any dependent writes. This includes both lengths when an early-delivery strategy records a pair.

```text
ensure(cells):
    require used <= capacity
    if cells <= capacity - used: return
    if comptime workspace is fixed: return error.PlanFull
    minimum = checked_add(used, cells)
    check that minimum × @sizeOf(Cell) fits
    ensure list capacity for minimum cells
```

After growth, continue at the same operation with the same input position, lexical state, seen fields, selected arms, totals, text end and active calls. Obtain the writable slice after the reservation succeeds. Keep all recorded cells within the list’s item slice. Zig’s [resize documentation](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1241-L1247) warns that pointers may become invalid. [The capacity implementation](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1355-L1381) can copy only `items` when it replaces the backing allocation.

### Workspace tests

The [workspace experiment](../experiments/workspace-mechanics/README.md) deliberately controls growth so both versions can be compared. Its [growth helper](../experiments/workspace-mechanics/workspace.zig#L73) reuses spare capacity before doubling the usable span with [checked limits](../experiments/workspace-mechanics/workspace.zig#L27). The chosen local-index design needs no extra move. The comparison keeps the suffix inside `items` and [moves three pending indices by one cell](../experiments/workspace-mechanics/tests.zig#L184) when the old and new ranges overlap.

- [Forced relocation and failure](../experiments/workspace-mechanics/tests.zig#L134) disables [allocator remapping](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/testing/FailingAllocator.zig#L102-L111). The test observes a change of address with three slots open, checks the exact patch positions, fails each allocation in turn and reuses the same list after overwriting its cells. An equally short fixed slice stops at the same event.
- [Generated child visits](../experiments/child-codec-sharing/tests.zig#L222) force growth with two counts pending, verify the sealed counts and check the constructed value after overwriting scratch.
- [Shared fixture traces](../experiments/workspace-mechanics/tests.zig#L82) exercise both index placements with both backing policies. The [capacity sweep](../experiments/workspace-mechanics/tests.zig#L23) checks every shorter fixed span for peaks up to 32 cells, exact fit and one extra cell.

Run from the repository root on Bob with Zig 0.17.1.

```sh
cd zig
for mode in Debug ReleaseSafe; do
    for proof in workspace-mechanics child-codec-sharing deferred-union; do
        zig test -O "$mode" --dep fixtures -Mroot="experiments/$proof/tests.zig" \
            -Mfixtures=experiments/fixtures/root.zig || exit 1
    done
done
```

### Failure and reuse

A failure ends the call. Unwind the active calls or clear the explicit frame stack. Discard tentative facts, partial values and layout cursors. Earlier answers remain valid. Only an actual wire rejection may write the optional diagnostic or its backing storage.

| Condition | Outcome |
|---|---|
| Fixed workspace has too little space | Return `PlanFull`. The shortfall describes this operation. Later operations could require more. |
| ArrayList cannot allocate | Propagate an allocation error such as `OutOfMemory`. Release any temporary replacement. |
| Result allocator refuses the exact request | Propagate the allocation error. Do not retry or change layout. |
| An existing caller-supplied tail is too short | Return `DestinationFull` without advancing the committed end. |
| Actual metadata value or size cannot be represented | Return `SizeOverflow` before an invalid store, allocation, pointer or slice. |
| General decoder reaches an implementation limit on active depth or traversal work | Return the defined resource error before exceeding the limit. Declared wire limits follow the wire rejection rules. |
| Wire rejection | Report the reason at its absolute offset and path as described in [§4](#4-wire-contract). On the allocator path this happens before the result request. |
| Internal disagreement | Return an invariant failure and retain the trace in verification builds. |

If scratch runs out before a later wire error, return the resource error immediately. Do not continue scanning to find a different error. A subsequent independent call starts with fresh logical state and may reuse the fixed slice or retained ArrayList capacity. The caller releases the list after its final use. Returned values never refer into that list.

**Remaining integration checks.** The standalone recorder counts events. The [combined report](#change-only-order-and-capacity) must also show that each scheduled traversal enters the root once, growth preserves the live reader state and resource failures leave the diagnostic and its backing storage untouched. Verify earlier answers after both successful and failed calls.

## 13. Worked report

The [earlier literal fixtures](../tests/proofs/report.zig#L40) define both meanings and both field orders. The [bucket reader](../experiments/alignment-buckets/README.md) exercised the same five facts with different placement rules. The following figures are **predictions for the combined call**. Verify them with one native cursor, trailing text and complete validation before allocation.

### Read the actual type

The declarations below define the report for this experiment. The two lists deliberately share a native type. The note alternatives agree. The evidence alternatives disagree about the meaning of text.

```zig
const Finding = struct { line: u32, message: []const u8 };
const NoteBody = struct { message: []const u8 };
const CommonNote = union(enum) { info: NoteBody, warning: NoteBody };
const CodeKind = enum { @"12", @"34", @"56" };
const IncompatibleEvidence = union(enum) {
    labels: struct { payload: []const []const u8 },
    codes: struct { payload: []const CodeKind },
};
const TaggedReport = struct {
    title: []const u8,
    revision: u32,
    findings: []const Finding,
    recommendations: []const Finding,
    note: CommonNote,
    evidence: IncompatibleEvidence,
};
```

Use these exact UTF-8 bytes, excluding any surrounding newline. Change only `"labels"` to `"codes"` for the second input. The [producer table](#walk-the-producer) gives absolute byte offsets. The evidence tag is followed by another list, so a reader cannot get away with losing the enclosing cursor.

```json
{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"\u0063d","type":"warning"},"evidence":{"payload":["12","34"],"type":"labels"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
```

### Walk the producer

Read in wire order. Byte offsets refer to the two literal inputs above. Each list records a count at opening and patches it at close. In this declaration no variable array contains another variable array, so the reader can account for native bytes at list close.

| Occurrence | Labels facts | Codes facts | Validation and measurement |
|---|---|---|---|
| Recommendations at 19 | 1 | 1 | Check line 7, measure `ab` and charge one Finding. |
| Note at 54 | 1 | 1 | Measure `cd` as two bytes after decoding the escape. Patch the ordinal from the late `warning` tag. |
| Evidence at 104 | 0 | 1 | Look up the late discriminator within this object. |
| Payload at 115 | 2 | 2 | For labels measure four bytes and charge two descriptors. For codes match both enum names and charge two enum elements. |
| Findings at 155 or 154 | 1 | 1 | Measure `ef`, check line 8 and account for an aligned Finding. |
| Title at 191 or 190 and revision | — | — | Measure `gh`, validate revision 1 and check the end of the document. |

At seal, expect `[1,1,0,2,1]` for labels and `[1,1,1,2,1]` for codes. Both use five cells at peak with local indices. The result allocator has received no calls yet.

### Lay out the result and replay it

Assume an eight-byte-aligned allocation on Bob. A Finding occupies 24 bytes and a native slice descriptor 16, both aligned to eight. A CodeKind occupies one byte. Offsets below are relative to the block and ends are exclusive.

| Extent or operation | Labels | Codes |
|---|---:|---:|
| Source bytes consumed | 209 | 208 |
| Recommendations row | [0,24) | [0,24) |
| Payload | [24,56) | [24,26) |
| Padding before findings | none | [26,32) |
| Findings row | [56,80) | [32,56) |
| `native_bytes` | 80 | 56 |
| `text_bytes` | 12 | 8 |
| **Exact request** | **92 bytes** | **64 bytes** |
| Text extent | [80,92) | [56,64) |
| Text at return | `abcd1234efgh` | `abcdefgh` |

The codes case needs six bytes of padding because the next Finding must begin on an eight-byte boundary. There is no gap between the final native run and the first character. Use the saved choice on replay and verify the actual tag in place. Expect one evidence lookup in measurement and none in construction. Verify each message, title and label points to its own interval, and each of the three integers reaches its declared destination.

Change only `"34"` to `"99"`. Labels must retain `99`. Codes must reject the unknown enum at its opening quote, byte 121, on `evidence.payload[1]` **before the target allocator is called**. Test both scratch policies with an allocator that fails on its first request. Invalid input must report the wire error without triggering the allocator. Valid nonempty input must reach that allocator and report its failure.

### Change only order and capacity

Move the title immediately before findings, keeping revision last. The facts stay the same because a string contributes no cell. The text becomes `abcd1234ghef` or `abcdghef` and the request sizes stay the same. Check every slice address.

Then move the entire evidence object after findings in the original codes example. The two Findings now occupy [0,48), followed by two codes at [48,50) and text at [50,58). The new facts are `[1,1,1,1,2]`. **The same data now needs 58 bytes instead of 64.** The reader follows input order in both cases.

Use an exact five-cell fixed workspace and test every smaller span at the low-level recorder. Four cells leave no room for the original findings count. Expect `PlanFull` before any target request. With four expandable cells, require growth at that reservation and no repeated visit to the root. Fail the growth and check that the result allocator, previous answers and diagnostic storage are untouched.

For the all-tags reference the three variable lists and two ordinals occupy `5 × @sizeOf(Cell)` bytes. Keep the two `usize` totals and other call state separate. Verify exact-fit and one-byte-short target buffers with a known aligned base. A fixed-buffer allocator can require extra leading space to align an arbitrary backing slice. That space belongs to the allocator.

## 14. Proof and adoption

### Decide by shape

Use the [child capabilities](#select-strategies-at-comptime) and the parent’s actual destination to choose the simplest eligible operation. Keep an exception local when the child can finish its own work and advance the shared cursors. The [mixed report](#compose-strategies-within-one-answer) demonstrates that choice under both workspace policies. Use the [basic benchmark](#basic-benchmark) to measure the effect on end-to-end performance.

### Experiments that must survive the roadmap

The [reader](#decisions-the-reader-makes) and [storage](#storage-and-generated-code) proofs establish the checked behaviors below. Preserve the tested semantics for each strategy. The full report and public entry point have separate [acceptance criteria](#when-a-conclusion-is-justified).

- [x] **[Enforce workspace budgets](../experiments/codec-storage-contracts/check.sh).** Retain compile failures for an unbounded child and a one-byte budget shortfall. Exercise escaped names, reuse and failed growth on the selected reader.
- [x] **[Decode strings in one source traversal](../experiments/single-pass-strings/tests.zig#L156).** Exact and enforced counts work with long escaped strings. Binding needs only decoded lengths and stable text.
- [x] **[Finish a fixed union alternative directly](../experiments/direct-union-arm/tests.zig#L172).** A first tag selects `stop` once and the record finishes in one pass. The tests also cover a last tag and the list alternative.
- [x] **[Finish nested values independently](../experiments/mixed-strategies/tests.zig#L182).** The header survives replay, findings bind their messages in place and a deferred failure discards the whole answer.
- [x] **[Reserve from local counts](../experiments/local-reservation/README.md).** Preserve the two-versus-200 test, the mixed-alignment counterexample and the checks for zero result requests on invalid input.
- [ ] **Eliminate unnecessary first-pass key identification where safe.** Compare [full, selective and no field lookup](#which-keys-must-capture-recognize) only where the chosen strategy permits it. Verify equivalent results, error identity and allocation timing. Deferred capture of valid input alone cannot establish equivalence for validation.

### Verify local reservation and exact sizing

1. Compare the declared count, observed count and actual reservation of every run. Exercise unequal nested lists, adjacent union arms, late tags, empty lists and zero-sized elements. Check sibling addresses before descending.
2. Predict each gap independently. Include both [codes orders](#change-only-order-and-capacity), alternating small and highly aligned elements and a parent that closes after its children. Check that any extra sizing traversal stays within its budget.
3. Trace the target allocator. Require no requests on invalid input, scratch failure or zero backing size. Require one aligned request for a valid nonempty result. Verify allocation failure, reuse and earlier answers.
4. Poison the source and scratch after return. Verify every slice still points into the owned block and every value can be re-encoded.

### What to do with a counterexample

1. Preserve the smallest failing declaration, input, resource conditions and trace. Identify which operation fails and the assumption it violates. A wrong result on a supported input requires a fix even if the input is rare.
2. Identify the narrowest affected class. State what the compiler can prove, what requires runtime evidence and which nearby shapes still benefit. Include a successful neighboring case in the regression tests.
3. Give the generator a rule that routes the affected class to the bounded general-purpose decoder. Use the smallest region that preserves the shared contracts and verify the following sibling and late failure. A local rewind or an extra pass may also resolve the case.
4. Report how broadly the problem applies. Widespread compile failures, poor results on common shapes or an expensive condition paid by every caller can justify dropping a specialization. A rare case with a cheap, reliable test can justify keeping it for the rest.

**Historical mini proofs.** The [mixed-width model](../tests/proofs/model.zig#L85) covers 5,332 combinations of zero to two sibling objects, field order, list length, tag placement, ordinal, omission and offset width. Each tests exact peak and one short. [Every truncation of a nested witness](../tests/proofs/model.zig#L118) is followed by poisoned reuse. Tests redirect [live reads and slice bindings](../tests/proofs/model.zig#L136) and [a migrated offset](../tests/proofs/model.zig#L163) before the operation. The [trace](../tests/proofs/visit.zig#L18) is optional verification state with room for 16 path segments per occurrence. This limit belongs to that observer alone.

### Observe the algorithm at its actual boundaries

Generate expected values independently of the production grammar. Render them with explicit choices of member order, escapes, whitespace and tag positions. From those values and positions predict the sequence, text intervals, native runs, gaps and peak. Use hand-specified examples alongside generation. A separate decoder should compare every field, list item, union tag and payload, with bitwise checks where floating-point identity matters.

The testing build needs observations at the following places.

1. **Entry and workspace.** Capture the type, schedule, cell type and stride, key lookup policy, chosen workspace and initial usable span. Count growth, root visits and any separate sizing walks. The worked report needs one measurement and one construction.
2. **Physical production.** Record full field ancestry, all list indices, selected variant, absolute opening offset, fact kind, value, omission reason, physical cell index and text interval. For each unfinished count or choice, compare the index saved at opening with the actual patch index and store address in the current buffer.
3. **Seal and allocation.** Capture the initialized prefix, outstanding slot count, peak occupancy and both byte totals. Verify completion of wire checks before the first target request. Record the requested alignment, size and returned address separately from scratch allocations.
4. **Consumption.** Observe the actual slot read, input boundaries, run claim, alignment padding and destination interval of every slice. Compare by occurrence with the independent expectation. Record the number of body visits and writes, including ordinary copies as well as unescapes. Trace numeric conversions and enum matches by occurrence and pass, including direct completions.
5. **Exit.** Check exact ends, committed bytes, branch identities, diagnostic state and the original answers. Overwrite input, poison scratch, reuse the workspace on a different document and re-encode all still-live values.

A late ordinal can be physically patched after its child facts were written. Compare logical order by slot and compare the time of the patch against the pending-lifetime model. A chronological log of stores is not itself the final preorder. Keep these expensive identities and observers out of shipping metadata.

### Make plausible mistakes detectable

Redirect a patch to another valid in-range slot. The [suffix test](../experiments/workspace-mechanics/tests.zig#L240) does this before a real write. Swap two equal-valued reads. Bind equal-length strings to each other’s intervals. Drop one omission, alter a saved index across growth, consume an extra fact after a fixed child, or permit a write after abort. Verify the injected path ran and the independent observer identified the first wrong operation. Editing a copy of a successful trace tests the comparison function alone.

| Test family | Required cases and distinguishing observation |
|---|---|
| Declarations | Generate all three operations for the [ordinary struct](#which-declarations-qualify). Add a callback inside a nested record and verify a compile-time error naming its field path. |
| Ordering | Empty, unary and many-child containers, first/middle/last tags, nested pending lifetimes, interrupted visits and following siblings. Verify peak at exact capacity and every shorter capacity for small witnesses. |
| Meaning | First, middle and late tags, including escaped spellings and nested tags with different names. A distinctive payload key must never select an arm. Reject missing, duplicate, unknown or wrongly typed tags and payloads invalid for the selected arm. |
| Validation timing | Check the [worked report](#lay-out-the-result-and-replay-it) and the `99` mutation. Test an ordinary enum beside text in both orders, escaped equivalents and an unknown name. Verify zero probes for ordinary enums and tag-first evidence. |
| Strings and presence | Absent, null, empty, repeated equal values, equal lengths with different values, 200 × 100 bytes, dense escapes, Unicode boundary cases, malformed endings and no input padding. |
| Layout and arithmetic | All eight starting residues for stable tails, exact allocation alignment, empty and zero-sized runs, reversed siblings, the predicted 92, 64 and 58 byte results, one short, exact fit and checked size arithmetic without huge allocations. |
| Workspace failure and reuse | Fixed exhaustion with unfinished counts, zero initial list capacity, growth with live indices, relocation and allocation failure at each growth. Poison before reuse. Verify earlier answers, a late invalid number and trailing junk with enough space. |
| Diagnostics | Check the [duplicate key and out-of-range score](#preserve-failure-identity) with full and truncated paths. Exercise malformed overlong keys, a late range error, a malformed number and an invalid escape in an enum. Check original offsets, paths, zero result requests and reuse under both scratch policies. |
| Scale | Independently vary graph width, depth, repeated alternatives, list cardinality and text length. Keep the keep/flip regression, large ordinary valid arrays and a malformed deep opening sequence that must stop safely. |

The earlier executable model checked 10,878 small event trees. It supports the ordering argument under that model. It does not prove correct ambiguity handling, native layout or Zig memory safety. Extend the model to cover omitted events, middle resolutions, growth and interruptions. Keep independent checks in the compiled implementation.

### Basic benchmark

**One command, one small table. Compare primarily with our own previous revisions.** Keep the benchmark limited to complete decodes on a handful of representative workloads. Do not add per-function benchmarks, combinations of every option, separate benchmark suites for the proofs or a results database.

- Run `just zig-bench` on a small answer, a typical report, escaped prose, a numeric array and a batch of tagged records. Keep these workloads stable across revisions.
- Print one tab-separated row per workload with the Git revision, workload name, nanoseconds per decode and MB/s. Save the output with ordinary redirection, for example `just zig-bench > before.tsv`. Repeat as `after.tsv` on the same machine with the same build settings and compare matching rows.
- Prepare inputs before timing and check the results afterward. When using the randomized fixture stream, replay the same bounded batch for both revisions.

For an external baseline, reuse one suitable typed case and [the Zig timing loop from json-bench](https://github.com/KercyDing/json-bench/blob/dec407759ece665abd1c34f23489be7bc1577f83/zig/bench.zig#L57) with an existing decoder such as `std.json`. Decode the same fields with the same string ownership. Routine comparisons use our own saved results.

### Costs and optional refinements

Use tests to check the number of source visits, final text addresses, numeric conversions and workspace behavior. A longer numeric list still needs one count cell and one local index. Nested late tags can cause repeated scans of the same bytes. Inspect those visits when choosing between local lookahead and a sequential pass.

The [four block scans](#scanning-blocks-of-json-with-simd) establish correctness on the tested inputs. Use the [basic benchmark](#basic-benchmark) to decide when they improve complete decodes. Additional SIMD work on [field selection](#field-selection) waits until a profile identifies key matching as the largest source of latency.

Possible refinements include omitting first tags or redundant counts and keeping only expensive late choices. Check correctness with the existing fixtures. Workspace pressure never selects a variant.

A bounded window can stage short lists of already settled descriptors if the text has a permanent home. When the window fills, preserve the first unconsumed item, all stable addresses and the enclosing schedule.

**Optional kernels.** Separate tests cover [flagged lengths](../tests/proofs/options.zig#L29), [two-bit ordinals](../tests/proofs/options.zig#L54), [bounded descriptor staging](../tests/proofs/options.zig#L64), [flat count omission](../tests/proofs/options.zig#L86), [a numeric split point](../tests/proofs/options.zig#L128) and [a vector quote mask](../tests/proofs/options.zig#L142). The window example transfers already settled descriptors. The quote kernel locates a boundary and leaves validation to the scalar walker. The latter adapts the 16-byte search in [json.zig at revision 443bd1c, lines 762–789](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L762) and checks parity and partial tails. These are independent building blocks. No timing or production threshold follows from them.

### When a conclusion is justified

- **First usable codec** requires general-purpose coverage through the same entry point as the specializations. Test finite recursive values with deep chains and wide sibling runs, a representative complex AST-like shape, the enforced traversal limits and a late wire error with its original offset and path. Exercise both workspace policies and verify that applicable neighboring shapes still select their specialized strategies.
- **Strategy selection and composition demonstrated** requires the generator to choose different methods for contrasting declarations and combine at least two within a single answer. Show why each was eligible, trace the work actually performed and include a neighboring case that changes the choice. Verify a following sibling and a late failure under both workspace policies. Record the [decision by shape](#decide-by-shape), even when adoption remains open.
- **Combined reference built** requires an inspectable single call for both report meanings and the specified orders under both workspace policies. Verify the [validation boundary, request sizes, ordered facts and addresses](#lay-out-the-result-and-replay-it), error identity and actual peak storage. Complete the [local reservation checks](#verify-local-reservation-and-exact-sizing).
- **Correct on the tested domain** requires matching semantics, actual occurrence identity, stable addresses, bounds, resource errors, growth and reuse under the variations above.
- **Worth adopting for a shape** requires a [reason for the choice](#decide-by-shape) and a correct result through the caller’s interface. Support speed claims with the [basic benchmark](#basic-benchmark).
- **Impossible under stated conditions** requires a contradiction among the guarantees for a named class of shapes. State precisely which assumptions the proof needs. For example, §3 identifies a limitation of a generic allocator under a particular timing requirement. A stable destination changes that premise. A claim about the entire architecture must show why every permitted strategy or composition would encounter the same contradiction. Testing both workspace policies for one algorithm establishes no such result.

Report these conclusions separately. The [mixed report](#compose-strategies-within-one-answer) demonstrates composition with an existing writable tail. The [local reservation proof](../experiments/local-reservation/README.md) demonstrates exact allocation for a smaller report. The combined reference must still validate, measure and construct the full report in one call.

---

### Design record and worked precedents

The [earlier synthesis](research/zig-json-codec.md#decoding-one-subtree) and the [Sprint 0017 reading list](../../docs/sprints/SPRINT-0017.md#dependencies) describe the background. This proposal defines the [two workspace policies](#12-capacity-and-recovery), the [worked report](#13-worked-report) and the [acceptance criteria](#14-proof-and-adoption).

For historical examples, see the [declaration checks](../src/facts.zig#L86), [encoding](../src/encode.zig), [schema generation](../src/schema.zig), [diagnostics](../src/diag.zig) and [report fixture](../tests/proofs/report.zig) from the earlier codec and mini proofs.

The following sources in the Agent Harness token cache illustrate individual mechanisms. The [standalone experiments](#standalone-proofs-before-the-build) supply the evidence for the Zig decisions.

- Zig `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`, [lib/std/json/static.zig, lines 335–372](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L372), pairs names and field types in an inline loop and tracks seen fields. This supplies the [full-lookup baseline](#which-keys-must-capture-recognize).
- The same revision’s [lib/std/json/static.zig, lines 216–231](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L216-L231) calls methods on a concrete `source: anytype`. [lib/std/json/static_test.zig, lines 291–317](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static_test.zig#L291-L317) passes a scanner and a reader through the same entry point. The [child codec](#static-dispatch-for-child-codecs) applies that pattern to the workspace.
- The same revision’s [lib/std/json/static.zig, lines 466–490](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L466-L490) grows a list while calling the typed child parser. The [recursive reader](#boundary-for-recursive-values) uses the saved count to reserve the whole list before descent.
- The same revision’s [lib/std/json/dynamic.zig, lines 76–123](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/dynamic.zig#L76-L123) keeps unfinished containers on an explicit stack. The experiment stores a continuation and destination for each open container and returns the application’s ordinary Zig value.
- The same revision’s [lib/std/process/Args.zig, lines 479–506](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/process/Args.zig#L479-L506) binds slices by walking lengths. [Direct delivery](#two-ways-to-finish-in-one-pass) eliminates its staging copy.
- The same revision’s [lib/std/heap/FixedBufferAllocator.zig, lines 62–72](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/heap/FixedBufferAllocator.zig#L62-L72) checks space after aligning the current pointer. The [local cursor](../experiments/local-reservation/runs.zig#L8) also checks size arithmetic and handles zero-sized runs.
- json.zig `443bd1c303d75700f769084d82de42628db3b7eb`, [src/decode.zig, lines 1097–1140](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1097-L1140), requires a first tag and continues into the selected record. [Lines 1152–1184](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1152-L1184) illustrate tracking seen fields. Our [late-tag paths](#7-union-selection) also accept other legal orders.
- json.zig computes [maximum key and tag lengths](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1470-L1485) at compile time. Its [escaped keys](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1305-L1313) still use a temporary list. Zig’s [typed parser](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L352-L364) frees the matched name before descent. The [storage experiment](../experiments/codec-storage-contracts/workspace.zig#L186) uses that lifetime and writes [decoded fragments](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L193-L207) straight into the shared buffer.
- Zig’s [scanner](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L309-L318) reserves one [bit per open container](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/BitStack.zig#L23-L34). Ordinary [list reservation](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L456-L460) adds [growth capacity](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1550-L1554). The [fixed workspace](../experiments/codec-storage-contracts/workspace.zig#L124) requests the precise byte capacity so [64 levels fit in eight backing bytes](../experiments/codec-storage-contracts/tests.zig#L273).
- simdjson `0fd234a586ab04fd64b4e3e275503268df5dd194` computes [escaped bytes across blocks](https://github.com/simdjson/simdjson/blob/0fd234a586ab04fd64b4e3e275503268df5dd194/src/generic/stage1/json_escape_scanner.h#L50-L142) and [string boundaries](https://github.com/simdjson/simdjson/blob/0fd234a586ab04fd64b4e3e275503268df5dd194/src/generic/stage1/json_string_scanner.h#L62-L85). The [Zig escape scan](../experiments/simd-scanning/common.zig#L36) applies the same parity rule to a 16-bit mask.
- simdjson’s [copy loop](https://github.com/simdjson/simdjson/blob/0fd234a586ab04fd64b4e3e275503268df5dd194/src/generic/stage2/stringparsing.h#L143-L200) assumes validated UTF-8 and spare output padding. [json.zig’s bounded scan](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L762-L789) finds the first stop byte with `@ctz`. [Direct delivery](#measure-decoded-bytes-and-write-them-on-replay) also stops at high bytes to validate each multibyte scalar before copying it.
- simd-json `00a71f6a931f7f365c23d7fc8d1f84ad693304d3`, [src/stage2.rs, lines 509–578](https://github.com/simd-lite/simd-json/blob/00a71f6a931f7f365c23d7fc8d1f84ad693304d3/src/stage2.rs#L509-L578), reserves container headers and fills them at close. The [Zig workspace](#worked-nested-lifetime) applies that timing to list counts and patches an ordinal as soon as the tag arrives.
