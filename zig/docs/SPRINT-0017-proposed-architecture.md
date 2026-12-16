# The generated Zig JSON reader

**Proposed architecture for the Sprint 0017 restart** · 15 December 2026 · Zig 0.17.1 on Bob

The [four SIMD scans](#scanning-blocks-of-json-with-simd), [five reader decisions](#decisions-the-reader-makes) and [workspace sizing rules](#11-space-bounds) have executable answers as of 16 December 2026. [Selection and composition](#compose-strategies-within-one-answer) work together in a small report. The [full report with both layouts](#13-worked-report) remains a separate acceptance test.

## Project aims

**At `comptime`, classify the shapes a Zig declaration permits and generate the decoding algorithm best suited to each class. Different parts of one answer can use different algorithms. Never require a single algorithm to handle every shape.**

**The codec is for ordinary JSON data.** A Zig struct describes an object when each of its fields has a [supported JSON representation](#which-declarations-qualify). Check the declaration before selecting a decoding strategy. A long list of nested records can qualify just as readily as a single record.

**This principle takes priority over every individual algorithm in this document.** First preserve the caller’s guarantees for every supported input. Then identify which shapes occur in real workloads and choose among the correct strategies for each. If a simpler method wins for a class, use it there. Even a successful demonstration of the combined reader earns it no priority elsewhere.

**Validate each value once its type is known, as part of the work that produces it. Finish every check before committing the answer.** In the [combined reader](#1-combined-reader), retained strings are normally the only payload values decoded and validated on the first pass. Check them while writing their final bytes. Count a list of numbers now and convert each number once, directly into its row during construction. Never convert a number just to discard it and convert it again. A direct reader can check and finish a field immediately.

The reader still needs to navigate safely. It checks structure, recognizes the keys needed for capture and resolves any tags needed to decide what to store. A quoted [enum name](#when-to-validate-a-value) takes no space in the text pool. The declaration usually tells the reader that before it sees the input.

**A counterexample on a supported input identifies where a specialization stops applying.** Define the affected class, what the compiler can detect and which decisions need input evidence. Route that class to the bounded general-purpose decoder when needed. Keep the specialization eligible for the classes where it meets the caller’s guarantees.

**Only the decoded discriminator selects a union arm.** Never infer or narrow the choice from payload keys, values, shapes or field order. Do not generate maps of possible arms or track candidates as fields arrive. A saved ordinal must come from the tag itself.

**The number of passes is a design choice for each shape.** A fixed record can finish in one pass. The [combined reader](#1-combined-reader) must demonstrate first-pass text placement and metadata capture together, then construct the [worked report](#13-worked-report) in a second pass. Other shapes may justify a local rewind, a third pass or a bounded general-purpose decoder. Every strategy must honor the same [wire contract](#4-wire-contract) and [ownership rules](#3-ownership).

**Aim for two or three sequential passes over ordinary dynamic answers, with no temporary copy of the payload.** Read from the caller’s input, write retained text once at its final address and convert each number once. Scratch holds bookkeeping such as lengths, indices and choices. Check these properties directly in tests. Use the [small benchmark](#basic-benchmark) to see how fast the result is.

**Test whether each array’s own length is enough.** Given stable result space, try reserving each array when construction reaches it. Capture should be able to leave only the permanent text and three kinds of facts — string lengths, array lengths and union choices. [Compare this directly with grouping rows by type](#do-we-need-aggregate-totals). Require evidence for any extra accounting.

**The first usable codec includes the [bounded general-purpose decoder](#bounded-general-purpose-decoder).** It covers every shape in the declared support contract, including finite recursive values within explicit limits. Generate specialized strategies for the shapes they suit and use the general-purpose strategy for the rest through the same API. The acyclic combined reader is a separate proof of one strategy.

**Clean-sheet implementation.** Generate one reader from the declared type, composing the selected strategies within it. Record facts in a fixed buffer or an expandable `std.ArrayList(Cell)`. Each call remembers its own [unfinished counts and choices](#8-pending-slots) by index. The unsigned integer `Cell` only has to hold the facts that construction reads. The final generated codec supplies fixed scratch for eligible small calls. A short fixed buffer returns an error. An expandable workspace grows and continues at the same operation, or returns an allocation error. Neither policy restarts decoding, switches algorithms or changes the result layout. The [workspace contract](#12-capacity-and-recovery) applies throughout this document.

## Pending proofs before the build

**Settle each question with a small Zig example before building the codec.** The [standalone experiments](../experiments/) use the standard library and local helpers, including [shared fixtures](../experiments/fixtures/README.md). Run each with `zig test` on Bob using the pinned compiler, independently of the application. The [historical mini proofs](#running-the-mini-proofs) remain in `zig/tests/proofs/`.

### Scanning blocks of JSON with SIMD

The [four experiments](../experiments/simd-scanning/README.md) (`894f577`) process 16 bytes at a time on Bob. **Callers need no input or output padding.** Each scan starts at the opening delimiter and returns the position just past the closing delimiter. A block may include the next field within the supplied slice. Its bytes never affect the result or advance the cursor. For a short final block, the [structural scans](../experiments/simd-scanning/common.zig#L7) fill unused lanes locally with spaces. String delivery finishes the tail with scalar code.

- [x] **[Count a numeric array](../experiments/simd-scanning/numeric_array.zig#L6).** Check for an empty list after whitespace. Otherwise count one plus the commas before the first `]` using `@popCount`. A flat numeric list needs no conversion during capture. The [malformed example](../experiments/simd-scanning/numeric_array.zig#L37) also counts two entries in `[01,1e+]`. Construction must check separators, spelling and range before committing.
- [x] **[Find the end of an escaped string](../experiments/simd-scanning/string_boundary.zig#L6).** Carry one bit indicating whether the first byte of the next block is escaped. Mask escaped quotes and take the first remaining quote. The [scalar comparison](../experiments/simd-scanning/string_boundary.zig#L18) checks all 65,536 backslash masks with both incoming states and verifies the outgoing bit. This suffices to skip an enum spelling until [construction validates it](#when-to-validate-a-value).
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
- [ ] **Reserve arrays from local lengths.** Feed the [team example](#do-we-need-aggregate-totals) hand-written counts. Reserve Alice and Bob together, then their scores. Change Bob’s count and show that Alice’s addresses stay fixed without knowing the total. Check the final byte count against a hand calculation, including padding.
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

**Check off each claim with a link to the committed example, its run command and a sentence saying what the build can rely on.** Reuse an existing standalone proof wherever it already demonstrates the claim. One example may answer several questions. If a technique only works on some shapes, show the boundary and the working approach for the other cases. If it fails, keep the small reproducer and demonstrate the replacement. Start the build once every item has a working answer. These are pass/fail tests only. Keep timers out of the proofs.

The [worked report](#13-worked-report) connects the pieces during the build. Its full decode, the public API tests and [performance comparisons](#basic-benchmark) come after these proofs.

## Architecture checklist

- [ ] [General-purpose coverage](#bounded-general-purpose-decoder) — Ship the bounded decoder in the first usable codec and verify finite recursive values and complex shapes through its normal entry point.
- [x] [Strategy selection](#select-strategies-at-comptime) — Child properties and destination availability select the demonstrated paths at compile time. The input supplies the tag and its position.
- [x] [First-pass requirements](#which-keys-must-capture-recognize) — The per-list examples derive which names affect capture. [Equivalence under both layouts](#experiments-that-must-survive-the-roadmap) remains open.
- [x] [Composition](#compose-strategies-within-one-answer) — The mixed report exercises direct and deferred children, a following sibling and failure under both workspace policies.
- [ ] [Validation timing](#when-to-validate-a-value) — Repeat the [observed conversion and rejection checks](#compose-strategies-within-one-answer) on the [full report](#lay-out-the-result-and-replay-it), including the deferred enum failure.
- [x] [Decisions by shape](#decide-by-shape) — The five cases identify which shortcuts apply and which operations they save. Speed comparisons remain open.
- [ ] [Experiments that must survive the roadmap](#experiments-that-must-survive-the-roadmap) — Carry these checks into the assembled codec and complete the two-layout comparison.

The remaining checks track the combined reference and the contracts it shares with other strategies.

- [ ] [1. Combined reader](#1-combined-reader) — Write final text, record lengths and identify union choices in one capture pass.
- [ ] [2. Generated codec](#2-generated-codec) — Derive the grammar, encoder, schema and storage bounds from T.
- [ ] [3. Ownership](#3-ownership) — Keep input, movable scratch and stable result bytes separate.
- [ ] [4. Wire contract](#4-wire-contract) — Check declaration support, validation, numeric meaning and error locations.
- [ ] [5. Ordered facts](#5-ordered-facts) — Use context to interpret lengths, counts and local union choices.
- [ ] [6. Permanent text](#6-permanent-text) — Verify that the combined report binds every slice to the bytes written by [direct delivery](#produce-both-units-in-one-operation) during capture.
- [ ] [7. Union selection](#7-union-selection) — Apply the [demonstrated tag rules](#what-the-two-lists-can-defer) to both layouts of the combined report.
- [ ] [8. Pending slots](#8-pending-slots) — Verify the [local indices](#worked-nested-lifetime) and actual patch addresses in the combined report.
- [ ] [9. Native layout](#9-native-layout) — Align rows after text and reserve sibling runs before descent.
- [ ] [Do we need aggregate totals?](#do-we-need-aggregate-totals) — Construct the same reports without totals and with grouped storage. Establish what each layout costs and when it fits.
- [ ] [10. Construction](#10-construction) — Finish deferred checks and reconcile every cursor before commit.
- [ ] [11. Space bounds](#11-space-bounds) — Verify the [tested storage contracts](#codec-storage-contracts) against the combined reader’s actual length pairs, ordinals, counts, lookahead and auxiliary storage.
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

**Assembly boundary.** Test the consumer independently with hand-authored inputs and with the real producer. In each [layout](#9-native-layout), pass the actual sealed prefix, used text slice, unchanged input, cell type and omission policy from one producer to one consumer. Only the grouped layout also receives class totals. Use the same lease throughout the call, place rows after the actual text, verify every end before commit and exercise each workspace policy. The existing fixtures leave these integration checks open.

The initial combined reader must accept a concrete [workspace chosen by the caller](#static-dispatch-for-child-codecs) so the caller can set the cell width explicitly.

## 1. Combined reader

**Scope of this experiment.** Prove that one call can place permanent text and record ordered metadata together, then construct the [report](#13-worked-report). Run the complete call with two ways of reserving arrays. In one, construction takes space for each list as it encounters it. In the other, capture also totals elements by type so construction can draw from prearranged groups. A faster result on a different shape cannot close this experiment.

**Historical mini proofs.** The [producer](../tests/proofs/visit.zig#L73) fully validates one root while delivering text and recording facts and totals. Its [report test](../tests/proofs/report.zig#L146) stops at seal and checks all three outputs. The [consumer test](../tests/proofs/report.zig#L196) starts separately from hand-authored facts, text and totals. The new reader defers [selected checks](#when-to-validate-a-value) to construction. Keep testing both sides independently so a shared ordering mistake is detectable.

A caller asks for a Zig value of a declared type. The decoder knows the type before seeing the answer. It can use the same knowledge twice. On the first walk it can recognize a string as a permanent part of the answer even when it cannot yet allocate the array of records containing that string. On the second walk it knows exactly which field needs the next slice. The string can already be sitting at its final address.

**The essential separation is between placing a string body and assigning the slice that points at it.** One can happen before the containing row exists. A count lets the reader put those rows in a contiguous run later. A small union choice lets it pick the right row type before encountering a late discriminator again. Lengths, counts and union ordinals share one homogeneous integer array. The reader knows which fact to expect at each position.

A successful reference call has the following shape.

```text
immutable answer + generated grammar + exclusive unused result tail
    │
    ├── follow the structure and resolve storage decisions in input order
    │      ├── validate and deliver retained UTF-8 to its final addresses
    │      ├── emit and patch the ordered facts in temporary memory
    │      └── for grouped storage only, accumulate element totals by type
    │
    ├── seal the facts, freeze text, start native storage after text
    │
    ├── consume facts, reserve each list, bind slices, check and fill values
    │
    └── require full validity and matching ends, commit, return plain T
```

“Together” means a single synchronous capture pass. Construction can start as soon as the facts and text are ready. Grouped storage adds a layout calculation at that boundary. Sealing fixes what the reader recorded. The input can still contain an invalid number or an unknown enum name. A structural lookahead may inspect some bytes earlier. It leaves the main cursor and output untouched. Count lookahead traffic separately. Workspace growth preserves the current traversal, including pending locations.

### What counts as the reference

The combined reference scope is a finite, acyclic answer type with variable-length lists, repeated record types, escaped strings and both common and incompatible late tags. A single generated entry must handle the [worked report](#13-worked-report) with enough scratch to finish recording. The logical schedule includes an ordinal for **every** tagged union, a count for **every variable list**, and both source and result lengths for **every retained string**. Fixed array arity comes from the type. This document uses an all-tags reference so the original short-code proposal is observable even on the easiest inputs. It defines omission of first tags separately. The two late-tag fixtures have exactly the same sequence under either convention.

The unit of acceptance is one invocation on the worked report. A correct value alone cannot show when the reader placed the bytes. Trace the call to show that it delivered the strings and recorded the facts together before construction. The [earlier sprint](../../docs/sprints/SPRINT-0017.md#first-read-text-trial) illustrates how two separate readers could demonstrate those effects on different inputs.

### Which decisions are still proposals

The combined walk, implicit context, ordered facts and one integer type for the metadata array are settled for the reference. Caller ownership and the two workspace policies apply across strategies. Both layouts use the same exclusive tail and cell convention. The choice of layout remains open for each shape. Use [static dispatch for child codecs](#static-dispatch-for-child-codecs) under both workspace policies. Initial buffer sizes and later optimizations remain open. A private callable entry is sufficient to establish the algorithm. It cannot establish public performance.

## 2. Generated codec

### Select strategies at comptime

**Make the selection decision explicit before writing a specialized loop.** A shape is the set of properties that matter to a decoding decision. Unrelated declarations can share a strategy. The same declaration can warrant different handling as a root and as an element whose final address depends on its enclosing list.

1. **Analyze the declaration.** [Build descriptions once](#build-descriptions-once). Distinguish facts proved by the type or enforced rules from facts that require input. Include what the parent can supply, such as a stable destination or a later construction visit.
2. **Identify eligible algorithms.** Check each candidate’s preconditions for the root and its children. For each conditional shortcut, identify the earliest safe test and the correct continuation for every legal outcome. Require a declared length or enforced maximum for a fixed table.
3. **Select and compose.** Use [evidence for this class](#decide-by-shape) to choose among eligible methods. Use the bounded general-purpose decoder wherever a specialization’s preconditions are unproved or the simpler traversal is the better choice. Check the cost of the whole combination, including the work a parent must repeat. Share generated routines for equivalent requirements.
4. **Generate and verify.** Assign every required check to the visit that uses its result. Emit those operations and any necessary input tests. Derive scratch bounds from the resulting schedule. In tests expose the selected method, the reason for it and the operations actually executed. Check that unrelated declarations incur no extra searches or storage for an exception they cannot encounter.

**Each child advertises what a parent may do without entering the child’s typed reader.** The [declaration `Codec(T).caps`](../experiments/deferred-union/reader.zig#L29) records whether the subtree contains retained text, enums, tagged unions, fixed arrays or variable lists. A record combines the flags of its immediate children. Optionals carry the child’s flags through. A parent may apply one simple operation across a region only when it works for every child in that region. Where a key or shared payload type identifies a child reader, delegate to it and keep the simpler operations for its siblings.

For example, [changing one employee field](../experiments/deferred-union/tests.zig#L229) from text to an enum leaves the JSON unchanged. With text, the enclosing result copies `Xopen` while waiting for the tag. With the enum, the department contains both text and enum names. Capture searches locally for a late tag and writes only `X`. Construction matches `open`. The adjacent publication still qualifies for simple capture when read on its own.

Generate these choices with `comptime` branches. The [optimized capture example](../experiments/deferred-union/README.md#inspect-the-generated-code) for the shared `Result` declaration on Bob emitted one recursive loop with the string action compiled in. It retained the four tag spellings and needed no runtime strategy dispatch. The input still determines the actual tag and when it arrives. [Workspace exhaustion](#12-capacity-and-recovery) never selects a continuation.

### Candidate algorithms and where they apply

These candidates can overlap. Choose by the requirements of the declaration and the work each visit needs to do.

| Candidate | Compile-time evidence | Work at runtime and principal cost |
|---|---|---|
| Direct construction | Fixed fields with a usable destination, including a fixed alternative once selected | Validate and fill once. A selected fixed root can finish without measuring or allocating. |
| One pass with a small length table | Known or enforced small string count, stable space for text and a way to finish the containing values | Write text as encountered. Store lengths in a compiler-sized table and bind slices from it. Text bytes still need capacity checks. |
| Combined capture and construction | Lists need sizing while text can reach its final home on the first walk | Record lengths and choices. Reserve arrays in encounter order or accumulate totals and group them by type. |
| Totals and replay | Input plus aggregate storage totals suffice to recover each destination, possibly by local counting | Spend less scratch on individual occurrences. Charge recounting and repeated searches. Convert each number when filling its destination. |
| Local union handling | The declared discriminator names the arm. | Read a first tag directly. For a late tag, patch the reserved slot when it arrives or look ahead locally for the tag before processing the payload. |
| Additional pass | An extra traversal of a known region can resolve uncertainty or avoid repeated overlapping probes | Revisit the bounded region and charge the extra reads. |
| Bounded general-purpose decoding | Any shape within the declared support contract, including recursive and highly complex shapes | Use a straightforward traversal with checked resource limits. Favor this for complex shapes such as large ASTs. |

### Two ways to finish in one pass

**String collection.** Write each string directly to stable storage and keep one decoded length. At the closing bracket, [walk those lengths](../experiments/single-pass-strings/tests.zig#L21) to fill inline descriptors or a newly reserved run of descriptors. Binding never reads the source, so it needs no quoted extents. On Bob the [length table](../experiments/single-pass-strings/tests.zig#L41) occupies 32 bytes for an exact count or enforced maximum of four. The [32-string array](../experiments/single-pass-strings/tests.zig#L177) uses 256 bytes. The example’s 32-entry stack budget is illustrative. The [growable table](../experiments/single-pass-strings/tests.zig#L185) accepts a fifth item after starting with room for four. Initial capacity places no restriction on input. A parent that must replay the field still needs a way to skip it.

**Fixed alternative.** A first tag selecting `stop` lets the [generated member loop](../experiments/direct-union-arm/tests.zig#L102) finish a `Point` with one selection and three scalar conversions. The [test](../experiments/direct-union-arm/tests.zig#L172) uses zero result capacity and a failing allocator for scalar scanning. Moving the same tag last costs one local search in this reader. The list alternative uses a caller-supplied row buffer. Only the direct first-tag path carries the allocation-free guarantee.

### Bounded general-purpose decoder

The same generated entry point handles every supported declaration and every legal value within its resource limits. The generator selects a strategy for a root or child from the declaration and enclosing context. Where the decision depends on the input, it emits a test and the eligible continuations in advance. Use the general-purpose traversal for the enclosing region when a child cannot be handled independently under the required handoff. Ordinary siblings can keep their own strategies when the handoff permits it.

The general-purpose decoder shares the wire validation, absolute diagnostics and result ownership rules. Specify and check its limits on active depth, frame storage, repeated source work and size arithmetic. The selected workspace policy governs scratch throughout the call. Exercise this route through the public decode entry with finite recursive values and representative complex shapes, alongside the neighboring cases that still select a specialization. See [recursive layout](#boundary-for-recursive-values) and [acceptance](#when-a-conclusion-is-justified).

### Compose strategies within one answer

The [mixed report](../experiments/mixed-strategies/tests.zig#L24) uses one unpublished root and a shared text prefix. For each root field the generator checks at compile time whether the destination is available and the child has neither variable lists nor tagged unions. Eligible fields can finish now. Other fields use [capture and replay](../experiments/deferred-union/reader.zig#L163).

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
const answer = try C.decode(&results, &work, input, &diagnostic);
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
const answer = try C.decode(&results, &work, input, &diagnostic);
```

Both explicit calls use the same grammar, fact schedule and text-first layout. The allocator in the second example serves workspace growth only.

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

**What the parents share.** Pass only the [layout cursors the child uses](../experiments/child-codec-sharing/layout.zig#L48). In the [two-parent test](../experiments/child-codec-sharing/tests.zig#L113), `Company` needs 8-byte and 2-byte buckets. `Committee` adds a 4-byte bucket. Both supply `Employee` with pointers to their 8-byte, 2-byte and text cursors. The [permissions test](../experiments/child-codec-sharing/tests.zig#L133) checks that the same view type reaches the second native cursor in one parent and the third in the other.

With the same writer and child view, the [optimized probe](../experiments/child-codec-sharing/probe.zig) found one `Employee` routine per phase across the standalone root, company employees, committee chair and members. Changing the writer can specialize capture. Sealing to the same reader type preserves construction sharing across backing policies at a given width.

| Distinct `Employee` routines on Bob | Measurement | Construction |
|---|---:|---:|
| Child view, one writer type | 1 | 1 |
| Child view, all tested writers | 8 | 2 |
| Full parent view, all tested writers | 16 | 4 |

The [96 entry points](../experiments/child-codec-sharing/README.md#evidence-and-controls) exercise `u16` and `u32` under both backing policies. They include the pending suffix as a control for [local indices](#8-pending-slots). With normal inlining in ReleaseFast LLVM on x86-64, workspace operations were direct or inlined. The only indirect calls were allocator operations during list growth. Leave inlining to Zig. These counts describe this object. The earlier, smaller `Reader(Person)` probe on Bob inlined all four calls under normal optimization. Neither probe measured throughput.

**Scope.** The proof consumes typed events in declaration order, measures text and copies it during construction. Its [text-only record](../experiments/child-codec-sharing/tests.zig#L310) can use `void` scratch. The combined reference places retained text during capture and records length pairs. Derive scratch from the selected schedule. The [comparison of result layouts](#do-we-need-aggregate-totals) remains independent of workspace dispatch.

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
3. Summarize maximum structural depth where the declaration proves it, whether a destination can be completed directly, possible retained text, reachable native element classes and which scheduled events can occur. Apply the general decoder’s traversal limits to recursive values. Derive recording bounds independently of final byte requirements. A fixed native footprint alone cannot establish an empty schedule.
4. For grouped storage only, build root-specific class indices and alignment order. Pass indices or maps to shared routines when embedding a child changes its class numbers. A root selecting a dynamic arm early must use the same mapping for sizing and filling, even if another arm would have required greater alignment.
5. Keep specialization proportional to distinct declarations and operations. If the local calculation cannot establish a complete bound, propagate that result and apply the [workspace policy](#codec-storage-contracts) before decoding. A declaration outside the supported language gets a compile-time error with the relevant path. These are different outcomes.

A chain of ten binary keep/flip decisions has 1,024 potential paths. A particular answer traverses one path per occurrence. Its terminal list can contribute to a u32 class or an f64 class. The input will expose the path again. Reserving 1,024 possible destinations or generating a body for every ancestry wastes work. One parity bit can identify a terminal class in that example, yet still cannot reconstruct all intervening native union tags. The distinction is between knowing **where bytes can go** and knowing **which actual value to return**.

### Which keys must capture recognize?

**For each reachable type, determine at compile time which fields require different work on the first pass.** A parent can recognize one key and then hand an entire list to a simpler child reader. Different Zig types can share capture code even when construction must treat them differently.

Make this decision locally within a known record. If the declaration gives no simple shortcut, use full field lookup. A field name can identify which union reader to call. Only that union’s discriminator selects its arm.

- **No name lookup.** During deferred capture, numbers, booleans and null need no key comparison. If every quoted value is text, retain each one. A lone enum beside a list of labels also needs no comparison. The opening quote and bracket distinguish their actions.
- **Selective lookup.** Beside text, compare a quoted value’s key with `status`, including `"st\u0061tus"`. For three lists with one exceptional enum list, compare the list keys with its name once per list. The [literal examples](../experiments/capture-key-selection/tests.zig#L196) count these comparisons.
- **Full lookup.** Use the field matcher where the simpler rules do not apply. Construction still checks field identity, duplicates and presence for deferred objects.

Across [320 valid documents](../experiments/capture-key-selection/tests.zig#L158), full and reduced lookup produced identical source offsets, counts, lengths and text. The four ordinary declarations needed zero field comparisons. `Ticket` needed three per document, all against one name. Skipping identification still requires navigating the key token safely.

For example, two lists of different numeric types both emit one count each. With per-list reservation, construction can use the key to determine element size and alignment. Grouping by type can require capture to identify that same key to credit the correct total. Derive first-pass requirements for the chosen layout, independently of the information construction needs.

Depth alone decides little. A flat record can mix enum names and text. A deeply nested list of records may only require counting arrays and copying every quoted value. If only `events` contains a union among several list fields, identifying that key can establish which discriminator name and ordinal dictionary to use for every element. Continue to handle [late tags](#7-union-selection) independently.

### Share grammar, specialize effects

A typed visit consumes exactly one value, including its own delimiters. Its caller owns the separator, the next member and the enclosing close. A failed speculative test cannot change the input position, seen set, diagnostic or output. A bounded subreader carries absolute coordinates and an exclusive end. Restoring a speculative cursor also restores any lookahead or lexical carry it owned.

| Information at this occurrence | Action and reason |
|---|---|
| Settled meaning and final destination | Validate and place directly. A fixed scalar root needs no plan. |
| Settled meaning, missing row destination | Deliver independent text now and establish the count or enclosing extent needed to place the row. |
| Tag pending, work independent of the tag | Leave the ordinal open. Continue counting or recording facts that can already be written. |
| Tag pending, work requires the arm | Read the tag within this object before doing that work. |

One compile-time action parameter or small set of generated handlers can implement capture and construction with checks assigned to each, including direct placement where the schedule permits it. Structural skip has a narrower contract. Keep common grammar, Unicode, numeric and error logic shared. Specialize the operations that change, for instance the body of a tight typed list loop. Avoid a virtual dispatch for every character, and avoid generating the Cartesian product of all storage and experiment options for every T.

Give declaration validation, typed visits, validated text, temporary facts and native layout distinct responsibilities. One coordinator owns the call. Only the workspace operations need to know how the backing bytes are supplied. The generated reader checks every fallible reservation, even on shapes with no finite schema-only bound.

## 3. Ownership

**Mini proofs.** [Region.begin and Lease.commit](../tests/proofs/layout.zig#L7) illustrate exclusive use and publication of a checked end. The [lifetime examples](../tests/proofs/recovery.zig#L116) use source and scratch poisoning to expose dangling references.

Keep the lease and workspace under a single owner. Copying a Zig struct cannot confer independent ownership. Under each workspace policy, verify that earlier answers can still be re-encoded after a rejection and after reuse of the input and scratch.

### Five distinct lifetimes

| Storage | Owner and permitted use | End of useful life |
|---|---|---|
| Generated descriptions | Immutable program data shared by calls | Program lifetime |
| Source bytes | Caller supplies a complete read-only slice, unchanged during probes and replay | Immediately reusable at return |
| Parse frames and workspace | One active call has exclusive use. Growth may relocate the workspace. | Logical contents die on every exit. Capacity may be retained. |
| Result region | Caller owns stable bytes. Only the unused tail is writable during a call. | Reset or release after the last user of every value sharing the region has finished |
| Optional diagnostic | Caller owns writable output and segment storage. Paths use static names and indices. | Remains useful after the source and scratch are reused |

Keep the writable ranges disjoint from each other and from the source. The decoder must never put a pointer to a temporary row, an input string, a workspace cell or a local frame into a returned value. Copying T copies its slice descriptors and shares the same storage lifetime. A recipient that outlives that region must receive ownership of the region or a deep copy. Interior slices are never individually freed.

Use a synchronous call with no mutable global decoding state. Independent calls may share immutable code and descriptors. Each needs its own mutable state and scratch, or serialized access to them. A worker may reuse a private buffer between answers. Any surrounding concurrent operation joins its workers before reusing or releasing their storage. Cancellation between calls is sufficient for this interface. If cancellation points are added inside a call, they must take the same unpublished failure path. These constraints follow the [three Zig promises](../README.md#three-promises).

### Obtain a permanent address before writing

A stable region has a backing slice and a committed end K. Require K within bounds. Lease the unused suffix exclusively for this call. Offset zero for the new text means the first byte at K, even when K is unaligned. All working positions are private. A second answer starts at the first answer’s exclusive end. Never move the backing storage while earlier answers are live.

```text
before   [ earlier answers ][                 unused tail                 ]
                            K
working  [ earlier answers ][ text ][ gap ][ typed rows ][ unused tail    ]
                            K                            tentative end
success  [ earlier answers ][ new answer and padding    ][ unused tail    ]
                                                         new K
failure  [ earlier answers ][ dirty but uncommitted bytes, reusable       ]
                            K unchanged
```

On success, compute the new end with checked arithmetic and publish it with the fully initialized root as one logical operation under exclusive ownership. There must be no fallible step after changing K. On failure discard the candidate value, reset logical scratch state and leave K unchanged. Rollback here means the next operation can reuse the tail. It guarantees neither zero writes nor erasure. Treat optional clearing of sensitive bytes as a separate policy and charge its cost.

### Why the result region must be stable

A good document and a document ending with an invalid revision can share a long text prefix. At the prefix there is no way to satisfy all of these conditions together.

- Write the prefix into its final allocation now.
- Make the first and only nonempty result request after successful whole-document validation.
- Obtain all writable space from an arbitrary allocator, with no storage supplied in advance.

Two valid documents with that prefix can also require different row counts. A general allocator does not promise adjacent requests, in-place extension or rewind. A second allocator for scratch changes none of those properties. The contradiction disappears with the caller’s existing stable tail. A pre-reserved upper bound is another possibility if its acquisition, unused bytes and failure lifetime are explicit.

Require stable result storage before the first retained write. A generic allocator alone supplies no such guarantee. An allocator can acquire a region in advance, and a scratch allocator can grow the list independently. Neither workspace policy changes when text is delivered or where rows are placed.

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

The generator knows the declaration at compile time. For a union, wait for its tag before performing any arm-specific checks. Check a value against its type when that interpretation is settled and the reader is ready to use it. Assign any deferred checks to the code that builds the value. Every successful path must complete them before the root commits.

| In the combined reader | Capture | Construction |
|---|---|---|
| Retained text | Validate UTF-8 and escapes while writing the decoded bytes. Record both lengths. | Bind the slice and jump over the spelling. |
| Number or boolean | Find the boundary needed to continue. Count list elements without converting them. | Check the complete spelling and convert once to the declared type, including numeric range checks. |
| Ordinary enum field | Locate the closing quote, accounting for escapes. Leave the text pool and length sequence untouched. | Validate the spelling, match the decoded name and store the enum value. Reject an unknown name. |
| Field name or union discriminator | Decode and check the names needed for dispatch and storage decisions. | Dispatch by key. Use the recorded choice at union entry and verify the tag where it occurs. |

For example, in `struct { status: Status, message: []const u8 }`, the declaration identifies `status` as an enum and `message` as text. Either key can come first. Only the message gets copied. The reader needs no extra pass to distinguish them. A direct reader can match the enum immediately when its destination is ready.

Check delimiters, bounds, presence and any limits needed for safe counting, reservation or copying at the point of use. In a quoted token, an escaped quote cannot close the token. When skipping a scalar, leave the following separator for the parent and let construction read the original spelling from the immutable input. Finding the end of a token leaves its deferred checks outstanding. For example, a reader can count three elements in `[1,2,999]` without converting a number. When filling a list of `u7`, it must reject `999` at byte 5 with index 2 in the path. The whole answer stays unpublished.

**Use a [block counter](#scanning-blocks-of-json-with-simd) when capture needs only the list length and end.** A list of numbers qualifies when construction owns the remaining checks. Counting the outer list in `[[1,2],[3]]` gives two, but the combined reference also owes construction the two child counts. Its [ordered facts](#define-the-sequence-independently) are `[2,2,1]`. Keep the typed child visits whenever they must deliver text, record facts or enforce a limit at a particular source position.

### Field selection

**Start with full field identification on both passes. Do not predict field order.** Generate one matcher per distinct set of legal names and use it for every member in the baseline. A union can act on a discriminator as soon as the reader encounters it.

- **Short plain keys.** Compare the whole name in a machine word when it fits. Include the closing quote when convenient. After the opening quote, `user_ip"` fits in eight bytes on Bob. Check the available input before loading and verify the exact key boundary.
- **Longer plain keys.** Use fixed-length equality and let the compiler vectorize it where profitable.
- **Escaped keys.** Validate and decode the key once per lookup. Reuse the decoded bytes for all candidate comparisons.

Parse whitespace and the colon separately. Use the field index for presence and dispatch. Reject unknown names and catch duplicates before a second assignment, including when one spelling uses escapes.

The [per-list capture example](#which-keys-must-capture-recognize) omits lookups where all matching tokens need the same action. Construction still identifies every field, checks any deferred name, presence and duplicate rules, and rejects malformed input before commit. An escaped spelling of a key such as `"st\u0061tus"` must trigger the same capture action as `"status"`. Preserve safe bounds and diagnostic locations even when a declaration-based shortcut encounters invalid input.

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

A deferred check can discover invalid input during construction, after text and earlier rows have been written. Return the same wire error, original offset and path that the check would have produced at the source token. Discard the candidate answer and leave the committed end unchanged. Reserve internal errors for disagreements in the reader’s own bookkeeping, such as a saved ordinal that contradicts a verified tag.

## 5. Ordered facts

The sequence below defines exactly what the combined reference records. Other strategies may complete a value directly, keep only totals or use a different sequence. Every recording strategy must state how its consumer knows what comes next, including when a child has already finished.

**Mini proofs.** The [independent renderer](../tests/proofs/model.zig#L42) writes expected facts from the chosen semantic values before it knows anything about the producer’s physical operations. [A nullable fixed choice](../tests/proofs/contracts.zig#L91) still contributes its ordinal and [empty text and lists](../tests/proofs/contracts.zig#L273) have observable entries even when no result bytes are allocated. [All tags versus deterministic omission](../tests/proofs/visit.zig#L259) tests both ends using sparse native tag values.

### The grammar supplies the labels

Consider a title of seven decoded bytes, a result whose local partial choice is 2, four integer items, a summary of twelve bytes and a description of ninety. The original shorthand is

```text
7        2          4        12       90
title    partial    items    summary  description
```

The typed routine at the title expects a string. The result routine expects a selection within this union. Its selected child expects a list count and then two strings. The integer items themselves come from the immutable source. The same number would mean something different at another point. The underlying idea is to exploit **layout and order as information**. There is no need to encode a field path, type identifier, occurrence number or type tag alongside each number.

The shorthand hides a distinction required for real JSON. With plain strings the complete paired reference is `[9,7,2,4,14,12,92,90]`. If the result discriminator occurs first and a separately defined schedule omits first tags, that version is `[9,7,4,14,12,92,90]`. If the discriminator occurs last, its code must still precede its children. The three sequences answer different questions. Record the convention beside every expected vector.

### Define the sequence independently

Let S(value) be the facts required by construction. The following definition is an oracle for the final prefix. It says nothing about when a fact becomes known or where a pending location lives. Concatenation follows the order of actual members or elements in the source.

```text
S(scalar or enum)       = []
S(absent or null)       = []
S(present optional x)   = S(x)
S(retained string s)    = [quoted_extent(s), decoded_bytes(s)]
S(fixed array a)        = concatenate S(a[i]) for i in order
S(variable list a)      = [element_count(a)] ++ concatenate S(a[i]) in order
S(record r)             = concatenate S(present field value) in wire order
S(tagged object u)      = [local_ordinal(u)] ++ S(selected payload members in wire order)
```

The tag member itself is excluded from the payload. This is preorder over **logical values**, with a parent’s count or selection before any dependent children. The key order among siblings is physical wire order. The order in which a producer learns the answers can differ from both. A structural probe never participates in S.

Define the text independently as the concatenation of the UTF-8 bytes of all selected retained string leaves in that same traversal. Both layouts use exactly this text and sequence. Grouped storage additionally sums the counts of selected lists by element type outside the sequence.

### Binding rules and omissions

An empty string contributes `[2,0]`, an empty variable list contributes `[0]`, an absent field contributes nothing and a null value contributes nothing. A fixed array contributes its children even though its arity needs no slot. An optional containing a tagged object must traverse the selected object whenever present. A fixed-size payload can still contain a scheduled choice. A generic “this subtree has no allocations” shortcut would skip that choice and desynchronize all subsequent reads.

A branch ordinal is local to a particular generated union. Assign dense declaration indices starting at zero, independently of a native enum’s underlying numeric representation. Validate the map in both directions. The same ordinal can be reused by unrelated unions. The sequence is private to one call and never crosses a schema revision.

Omit a fact only when the consumer can decide to omit it **before** trying to read it. Both visits can recognize that the first decoded member is the discriminator, even with escapes. Under the first-tag omission rule, always record a non-first tag’s ordinal. Arbitrary omissions are particularly dangerous because unrelated neighboring numbers may be plausible values for one another.

## 6. Permanent text

**Mini proofs.** [Sink.capture](../tests/proofs/text.zig#L54) reserves the pair before touching the body and checks each plain or escaped delivery against the tail. [Frozen.bind](../tests/proofs/text.zig#L86) uses the recorded lengths to check the source boundaries and slice the frozen pool. The [boundary test](../tests/proofs/text.zig#L100) poisons the encoded interior between quotes to distinguish jumping from revalidation, then compares every destination address. This is deliberate fault isolation in the test. Real calls still require immutable input. See also [malformed strings](../tests/proofs/text.zig#L135), [short buffers](../tests/proofs/text.zig#L146) and [200 × 100 bytes](../tests/proofs/text.zig#L166).

### Produce both units in one operation

The [tested loop](../experiments/simd-scanning/string_delivery.zig#L50) finds the safe prefix before writing. A full 16-byte store requires 16 plain ASCII bytes and at least 16 free destination bytes. With fewer plain bytes, write only that prefix, even when the destination has room for more. The [split surrogate test](../experiments/simd-scanning/string_delivery.zig#L155) overwrites the source after return and checks the retained bytes. A failed write can leave a prefix in the [uncommitted tail](#obtain-a-permanent-address-before-writing).

At the opening quote save absolute source position I₀ and the next free text offset T₀. Establish room for the pair in scratch, growing it if allowed. Use a validating text walker that emits to a checked result sink. For a plain run, validate and copy the run once. At an escape, consume the complete spelling and emit the corresponding UTF-8 bytes. A high surrogate needs the following low surrogate before scalar emission. Check remaining source and destination lengths before each load or store, including the final partial block.

On success I₁ is just past the closing quote and T₁ is the next free byte. Emit `Q = I₁ − I₀` and `D = T₁ − T₀` in that order. Use raw byte differences, independent of whitespace before or after the token. There is no terminator or separator in the permanent pool. The next retained string starts at T₁.

| JSON spelling | Q including quotes | D in UTF-8 | Permanent bytes, hex |
|---|---:|---:|---|
| `""` | 2 | 0 | empty |
| `"ab"` | 4 | 2 | 61 62 |
| `"a\u0062"` | 9 | 2 | 61 62 |
| `"\u0000"` | 8 | 1 | 00 |
| `"é"` | 4 | 2 | c3 a9 |
| `"\uD83D\uDE00"` | 14 | 4 | f0 9f 98 80 |

Keys and discriminator spellings guide dispatch. An ordinary enum name is matched when its value is built. The string `"12"` can be an owned label or an enum name in the same wire position. Only the label contributes a pair. A string held by an unselected alternative has no place in the pool. Do not normalize, intern or deduplicate equal strings in the reference. Two unequal occurrences can also have identical lengths.

### Bind without walking the body

On replay, read the next two cells as Q and D. Require the source position to be at an opening quote, Q at least two, Q within the current subreader, D within the sealed text and D no larger than Q minus two. Check the recorded closing boundary before moving to the following delimiter. Take the next D bytes as the slice and advance the input by Q. The source is immutable and the producer already validated that exact token. Do not scan for an escape, validate UTF-8, copy, unescape or search for the closing quote again.

A quote at a plausible offset alone cannot prove correct token identity. An escaped interior quote or another same-length string can fool that check. Correctness relies on the shared schedule, immutable input, validated string bodies and the actual binding trace. Bounds checks protect memory. The independent test checks the association.

For a plain token Q equals D plus two. A later representation may exploit this using an explicit flag and a second length only on the escaped path. The reader must know the format before consuming a variable number of bytes. For example, an unflagged entry can give D with Q derived as D + 2. A flagged entry can give D in the remaining bits and store a separate Q immediately afterward. A decoded length alone cannot tell it which source spelling occurred. Any flag consumes value range. Charge the extension, branches and alignment before claiming a saving.

### Define “once” precisely

Each retained byte in a successful call is delivered once into the address later referenced by its field. Construction reads the boundaries and assigns descriptors. A structural probe may have scanned the encoded spelling. Workspace growth moves temporary facts only. A failed call may leave dirty, unpublished result bytes that a later independent call can reuse. Track lookahead, scratch migration and permanent delivery separately. No promise of a single physical load of each source byte is required.

## 7. Union selection

**Only the tag selects the arm.** Read the discriminator at this object’s depth, wherever it occurs. A missing, duplicate, unknown or wrongly typed tag is an error, even if a payload key occurs in only one arm. Validate the payload against the arm the tag names. Never try another arm on failure.

In the all-tags reference, append a first tag’s ordinal directly. The [one-cell example](../experiments/deferred-union/tests.zig#L300) needs no pending index. For a late tag, use the declaration rules below. Construction reads the saved ordinal at object entry and checks the tag in place without a second search.

**Mini proofs.** [The union handler](../tests/proofs/visit.zig#L202) visits the same declared payload type before a late tag. It patches inside the member loop and bounds a selected incompatible traversal by the probe end. [Nested escaped lookalikes](../tests/proofs/contracts.zig#L43), [invalid tags and deep openings](../tests/proofs/contracts.zig#L61) and [incorrect saved ordinals](../tests/proofs/contracts.zig#L164) exercise distinct failure points.

### What the two lists can defer

**When capture can proceed without the tag, reserve the ordinal before the first payload child.** Save its [index in the current call](#8-pending-slots) and append child facts in wire order. As soon as the tag arrives, write the ordinal at that index and continue. The [middle-tag example](../experiments/deferred-union/tests.zig#L73) demonstrates the timing using a [separate stack of indices](../experiments/deferred-union/work.zig#L53). The following sibling binds its own string from the next pair.

The [compile-time rule](../experiments/deferred-union/reader.zig#L61) chooses the first applicable row for the acyclic, per-list reader. This selects a capture loop. Only the discriminator selects the arm.

| What the declaration guarantees | Operation before a late tag | Evidence |
|---|---|---|
| All arms use the same declared payload type | Visit that type directly. It can delegate to another union reader. | [Nested notes](../experiments/deferred-union/tests.zig#L39) deliver `hello` with three pending slots. |
| Retained text is present, with no nested tags or enum names | Count arrays, copy string values and skip ordinary scalars. Below the union, skip key identities. | [160 shuffled results](../experiments/deferred-union/tests.zig#L181) include publications and departments with different nested layouts. None needed a search. |
| No nested tags and no retained text | Count arrays and skip scalars, including [quoted enum names](../experiments/deferred-union/tests.zig#L281). | [Numeric lists](../experiments/deferred-union/tests.zig#L95) wait for the tag before conversion. |
| No rule above applies | Read the tag with a [bounded local lookup](../experiments/deferred-union/reader.zig#L96) before processing the payload. | [Labels and codes](../experiments/deferred-union/tests.zig#L128) use the same quoted prefix. |

**One extra count admits fixed arrays.** The [generic loop](../experiments/deferred-union/reader.zig#L138) records a count for every array. [Replay](../experiments/deferred-union/reader.zig#L285) consumes the extra count and checks fixed arity. Use this convention only when both visits agree. The [combined reference sequence](#define-the-sequence-independently) omits fixed counts, so its generic loop requires variable arrays throughout the region. Otherwise use typed capture or local lookup.

**A count can precede numeric interpretation.** The integer case preserves `9007199254740993` exactly and rejects `1e0`. The floating case rounds that integer and preserves the sign of `-0`. Both count without converting during capture. For grouped storage, crediting a count to its class when the tag arrives remains untested. Use a local lookup if the total needs the tag sooner.

### When capture needs the tag before it can continue

Saving the ordinal’s position preserves the order of facts. The first quoted element below also needs a decision about permanent storage.

```json
{"payload":["12","34"],"type":"labels"}
```

In the [worked report](#13-worked-report), changing only the tag to `codes` changes what `"12"` and `"34"` mean. Both are valid enum names and both are valid labels. Their spelling cannot decide which representation to use. The labels arm needs four permanent text bytes, two slice descriptors and two length pairs. The codes arm needs two enum elements. A reserved ordinal fixes the order of the facts but cannot tell capture which bytes to keep.

With the tag first, capture already knows what to do. With the tag last, the first string forces a decision. Copying it would keep unwanted bytes for codes. Skipping it would miss first-visit delivery for labels. Read the tag locally, then resume capture at the object opening. For labels, validate and copy the strings. For codes, count the elements and leave enum matching to construction.

The [two tag positions](../experiments/deferred-union/tests.zig#L128) produced zero local searches for a first tag, one for a last tag and none during construction. The search stops at the evidence object’s closing brace. The [rejection cases](../experiments/deferred-union/tests.zig#L157) include a missing tag and a tag naming an arm that rejects the supplied field. This limit concerns immediate placement. The [alignment bucket example](../experiments/alignment-buckets/report.zig#L130) can wait by postponing delivery until construction.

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

The [executable trace](../experiments/deferred-union/demo.zig#L10) and [JSON tests](../experiments/deferred-union/tests.zig#L39) use the suffix. They measured eight cells at peak and five at seal. Seven fixed cells fail before writing `hello`. A list starting at seven grows before writing the pair. The local column predicts the same schedule with indices kept in the three active calls. The [workspace experiment](../experiments/workspace-mechanics/cases.zig#L54) compares both placements on counts and choices. It leaves string pairs to the combined reader.

### When the index changes the cell width

The [1,000-list test](../experiments/workspace-mechanics/tests.zig#L199) records counts from 0 through 100. Only one count is unfinished at a time. Local indices let the 1,000 counts fit in 1,000 bytes of `u7` cells on Bob. The suffix must also store index 999. That widens every cell to `u10`, so the peak is 1,001 cells or 2,002 bytes.

Keep the simpler local variable. It avoids a second stack, shifting indices on growth and widening the buffer for positions. Charge local indices to traversal storage. The [optimized probes](../experiments/workspace-mechanics/README.md#optimized-code) show why source-level variable sizes alone cannot predict the compiled stack cost.

## 9. Native layout

**Mini proofs.** [Class layout](../tests/proofs/layout.zig#L38) sorts by alignment, counts by element type, then uses the actual address in [place](../tests/proofs/layout.zig#L66). [claim](../tests/proofs/layout.zig#L86) advances by a whole run. Examples cover [all eight starting residues](../tests/proofs/layout.zig#L106), [empty, zero-size and overflow cases](../tests/proofs/layout.zig#L128), [unequal reversed siblings](../tests/proofs/contracts.zig#L258) and [a root with different arm alignments](../tests/proofs/contracts.zig#L220). The [A and B before C test](../tests/proofs/layout.zig#L144) supplies a recursive class explicitly. It demonstrates contiguity only. Recursive declarations use the general-purpose decoder in the first usable codec.

### Do we need aggregate totals?

**Hypothesis.** With enough stable result space, the combined reader can construct the entire answer from the declared type, unchanged input, permanent text and just the [ordered facts](#define-the-sequence-independently). Each retained string supplies its quoted extent and decoded length. Each variable array supplies its own length. Each union supplies its local ordinal. Fixed array lengths come from the declaration.

The caller can supply a region with room to spare. Construction learns the exact number of bytes used as it goes. Start one byte cursor just past the text. At each array opening the enclosing field, element declaration and any selected union arm already determine the element type E. Read the local count n.

1. For a nonempty run with nonzero stride, align the actual next address for E. Check the padding and `n × @sizeOf(E)` against the remaining space using checked arithmetic. Keep the logical length of empty or zero-sized runs without consuming bytes or padding.
2. Reserve the **entire contiguous array** by advancing the cursor before visiting any element. This takes space from the leased tail without a separate heap allocation. Fill each element in place. Fixed arrays are already inline.
3. Repeat for each child. Every later reservation starts beyond the rows already claimed. If space runs out, return `DestinationFull` and leave K unchanged. Publish the final cursor only after all checks succeed.

For example, a team with Alice and Bob needs two adjacent member rows. Reserve both before reading Alice’s three scores. Reserve those three scores together, then Bob’s two when his array opens. When reserving Alice’s scores, the reader never needs to know that there are five scores across the team. A union inside a member gets its choice before its payload by the same ordering rule. Discovering that choice during capture can still require a local probe.

**What totals buy.** Knowing the combined count of five in advance lets a grouped layout set aside one pool for all scores. Once the text is complete, it can check whether the entire layout fits before constructing any rows. Grouping by alignment can save padding. It costs counters, a layout calculation and sometimes extra key recognition during capture. The [worked report](#lay-out-the-result-and-replay-it) includes cases where each layout uses less space. Test [whether the local facts suffice](#challenge-the-need-for-totals) independently of how few keys capture can recognize.

### Count by compatible element type

The grouped comparison adds a total for each compatible element type, called a class. The local count belongs to one occurrence. The class total answers how many elements of that type survive across the selected answer. For a list of E, open a count slot, capture each child’s required facts and text and increment a checked local count. At close patch the count and contribute that many elements to E’s total exactly once. A nested child list contributes to its own class. An inline struct or union field is already included in its containing row’s stride.

Use exact native element identity with compatible representation, alignment, lifetime and placement as the conservative class rule. Distinct types of equal byte size do not automatically share a pool. An array of text slices needs native space for the slice descriptors in addition to the bytes behind them. A list of enum values needs native enum storage. Unselected alternatives contribute no rows.

For two recommendations followed by three findings, reserve five Findings in one class. The first field claims indices [0,2), the next [2,5). If findings arrive first they claim [0,3), then recommendations claim [3,5). The source key identifies the destination field each time. No global path or stored field name is needed. The per-class total is enough to reserve the pool. The per-occurrence count lets the reader claim the complete run before reading children.

### Lay out from the actual address

Once capture reaches the end of the root and checks trailing whitespace, the text cursor gives a precise prefix length B. For the grouped layout, place the nonempty, nonzero-size native classes after that prefix in descending alignment, using stable graph discovery order for ties. The root is returned by value. It is outside this accounting. For a result tail whose first address is A, the following is checked pseudocode. Every addition, multiplication, address conversion and slice formation must be representable.

```text
end = B
for class in layout_order:
    n = total[class]
    size = native_stride(class)
    if n == 0 or size == 0:
        keep logical count, allocate no bytes, continue
    a = native_alignment(class)
    address = checked_add(A, end)
    padding = (a - (address mod a)) mod a
    start = checked_add(end, padding)
    bytes = checked_mul(n, size)
    require start <= capacity and bytes <= capacity - start
    reserve [start, start + bytes) for this class
    end = start + bytes
```

The offset measured from the tail alone may be unaligned because an earlier answer ended at an odd address. Use Zig alignment-aware conversions only after proof. Never reinterpret source bytes as native pointers or records. For a zero-sized type construct a legal slice with the proper logical length and alignment without reading nonexistent bytes. A zero-length run must not force an alignment gap. Do not assume allocator end rounding unless the result contract imposes it.

The class begins at its aligned start and extends by complete native strides, including each type’s internal padding. Inline fields must still be initialized. Never compare struct padding as semantic data. The descending order keeps subsequent alignments compatible on the target. The first gap after text is real. Three decoded bytes plus two u32s at a four-byte-aligned base need 3 + 1 + 8 = 12 bytes. With eleven bytes available at that base, both workspace policies return `DestinationFull` if scratch is sufficient. At a base one byte past a four-byte boundary the same text ends on an aligned address and eleven bytes suffice. Choosing a workspace never changes the layout calculation.

### Reserve before descending

Both layouts reserve the whole run before visiting children. In the grouped layout, read count n and find the next free element cursor j for E. Require j within the class and n no larger than the remaining count. Claim [j,j+n) in one operation, advance the cursor and then initialize each element in wire order. In either layout, keep claimed and initialized extents conceptually separate until the list closes. An error cannot expose a partially initialized slice. For n = 0 require an immediate legal close. For n > 0 require the exact separators and close after the nth item.

In the acyclic family an E containing another variable list of E would create a cycle. Reserving entire runs permits a stronger contiguity invariant. A descendant never splits siblings even if it later uses the same class.

### Boundary for recursive values

**Use the ordinary array layout for finite recursive trees.** Record each list’s immediate count during measurement. On replay, [claim the entire run](../experiments/recursive-generation/reader.zig#L178) before visiting its first child. This keeps siblings adjacent even when their children use the same storage pool. Recounting the remaining subtree at every level can make a chain quadratic.

In the [four-node test](../experiments/recursive-generation/tests.zig#L27), R has children A and B, and A has child C. Measurement visits R, A, C, B and records `[2, 1, 0, 0]`. R returns by value. The first count reserves A and B at offsets 0 and 32, so C starts at 64. The [alignment bucket layout](../experiments/recursive-generation/storage.zig#L95) places the four name bytes `RACB` at 96 for one 100-byte request on Bob. This experiment measures text first and writes it during construction. The sibling reservation rule also applies to the text-first layout in this section.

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

**Mini proofs.** [Typed visits](../tests/proofs/visit.zig#L98) share the same member and delimiter rules for capture and replay. [Replay](../tests/proofs/visit.zig#L80) rejects a failed value, trailing input, leftover facts or text and incomplete classes. [Independent cursor failures](../tests/proofs/contracts.zig#L143) change one boundary at a time. [Physical report checks](../tests/proofs/report.zig#L73) also compare byte slots, open and patch ownership, source coordinates, field paths, indices, destination addresses and row starts. These checks distinguish occurrences even when values repeat.

### The whole call

This pseudocode shows the complete combined call under both workspace policies. Generate the two layouts separately for comparison. Only the grouped version has totals or class cursors. The [concrete writer](#static-dispatch-for-child-codecs) determines `Cell`. Keep layout totals separate from ordered facts. A successful call visits the root once for capture and once for construction. The second visit consumes the sealed products of the first. An error exits the call. The reservation helper in [§12](#12-capacity-and-recovery) handles the difference between the policies. For [composed strategies](#compose-strategies-within-one-answer), specify the work each child performs on each visit and how the parent skips completed work.

```text
combined(comptime T, comptime grouped, region, work: anytype, input):
    old = region.committed_end
    tail = exclusive_unused_tail(region, old)
    reset_logical_state(work)
    on every exit: release the lease and invalidate temporary state

    initialize source, text sink and recording at zero
    if grouped: zero totals
    capture(T, source, tail, work, &totals if grouped else void)
    require root boundaries and trailing whitespace checked
    facts = work.seal()
    text = freeze(tail[0..written])
    if grouped: rows = place_classes_after(text, tail, totals)
    else:       rows = cursor_after(text, tail)

    source = fresh_cursor(input)
    text_pos = 0
    if grouped: zero rows.next for every class
    value = construct(T, source, &facts, text, rows)
    require complete root, valid trailing whitespace and all value checks complete
    require facts.left() == 0 and text_pos == text.len
    require every claimed run initialized and value fully initialized
    if grouped: require all classes exactly filled
    new_end = checked_add(old, rows.used)
    region.committed_end = new_end
    return value
```

A specialized general routine may thread the cursors by pointer to a local state or return updated positions. Either way, the text view is read-only to construction, typed writes are confined to disjoint extents and no mutable alias remains live across a scratch migration. The fact sequence is sealed for the duration of construction.

Each generated path completes its assigned checks before returning success. This follows from the generated control flow. It requires no extra validation pass or per-value table. A failed conversion propagates a [wire error](#preserve-failure-identity) through the same cleanup path as a failed string check during capture.

### Producer and consumer at the same occurrence

Here is the generated behavior in paired pseudocode. Each side runs during its own traversal. The helpers propagate errors, use the checked primitives above and carry the current diagnostic path. The left side always finishes for the whole root before the right side starts.

```text
CAPTURE                                      CONSTRUCT

number or boolean                            number or boolean
    scan_to_scalar_end(source)                   destination = checked_parse(T, source)

ordinary enum                                ordinary enum
    skip_quoted_token(source)                    destination = checked_enum(T, source)

retained string                              retained string
    ensure room for Q and D                      Q, D = take_pair()
    i = source.position                          check_source_extent(Q)
    t = text.written                             check_text_interval(D)
    validate_and_emit(source, text)              destination = text[next .. next+D]
    append_pair(source.position-i,               source.advance(Q)
                text.written-t)                  next += D

list of E                                    list of E
    enter_array()                                enter_array()
    slot = open_count_slot()                     n = take_count()
    n = 0                                        run = rows.claim(E, n)
    while another_element():                     for j in 0 .. n:
        capture(E, index=n)                          require_element(j)
        n = checked_add(n, 1)                        fill(E, run[j])
    require_close()                              require_close()
    resolve_count(slot, n)                       destination = initialized_run(run)
    if grouped: checked_add_to_total(class(E), n)

tagged object U                              tagged object U
    if first member is tag:                      k = take_checked_ordinal(U)
        k = read_first_tag(U)                    initialize_variant(destination, k)
        append_ordinal(k)                        read_members_in_order():
        capture_remaining(U, k, tag_seen)            if member is tag:
    else if can_defer_capture(U, schedule):              require_once_and_equal(k)
        slot = open_ordinal_slot()                   else:
        visit_payload_with_chosen_loop()                 fill_selected_member(k)
        at tag: resolve(slot, read_tag())        require_tag_and_selected_fields()
        continue_through_close()
    else:
        k, end = probe_without_effects(U)
        append_ordinal(k)
        capture_selected_from_open(U, k, end)
    require_tag_and_selected_fields()
```

The [late-tag rules](#what-the-two-lists-can-defer) select the loop at compile time. A shared payload uses its typed visit. Use the generic loop only if it emits exactly the facts and any class totals the chosen layout requires. In either loop, “at tag” runs **inside** the member loop and returns to it. After a local tag lookup, the selected traversal consumes the real tag again and verifies the probe. The array helpers distinguish a legal empty array from a missing item after a comma. The construction loop cannot advance past an early close or accept another element after exhausting its count.

For deterministic first-tag omission, change both union entries together. The producer leaves out the ordinal on the first branch. The consumer first tests the first decoded key without side effects. On a hit it obtains the choice from the tag itself and continues with the tag marked seen. On a miss it consumes an ordinal before any payload event. A tag appearing second still needs the ordinal under that convention.

### Construction cursors

| Cursor | Unit | Advances when |
|---|---|---|
| I, original input | Absolute source bytes | Grammar consumes whitespace, keys, punctuation, scalar tokens and tags. A retained token advances by Q. |
| P, facts | Cells in the sealed prefix | The generated visit consumes one cell per fact. A probe consumes none. |
| Tₚ, text | Bytes in the frozen result prefix | A retained occurrence attaches the next D bytes. Empty strings advance by zero. |
| Per-list layout only, next free byte | Offset from the leased base | Start at the frozen text end. Advance by each run’s padding and native byte size. |
| Grouped layout only, J[E] | Native elements of class E | Advance by each claimed count, including for zero-sized elements. |

For each record, decode the next key and select the actual native field. For each deferred scalar, check and convert it directly into its destination. When a composed strategy already finished a field, skip its verified extent and preserve the value. For a union read its local ordinal before the first payload child. For text attach the next slice. For a list claim first and descend. A missing omittable field receives null. The root must finish with every required field and tag present exactly once.

A structural subreader stops at its own exclusive end. The outer reader resumes at the following separator. For per-list placement the checked byte cursor gives the final extent. For grouped placement require each class cursor to reach its total, including zero-sized runs. Reject leftover facts, live pending slots, unwritten elements, extra source, unbound text or an unresolved tag. If a previously checked boundary disagrees with its saved fact, abort with an internal error and preserve the committed end and diagnostic. Invalid input found by a deferred check follows the wire rejection rules.

### Why replay agrees

For a deferred scalar, successful conversion must consume the same token that capture skipped. It consumes no facts or retained bytes. For a string the pair accounts for precisely one validated token and the next contiguous interval. For optional values, both visits see the same presence and null marker. For arrays, induction over the elements advances the same schedule and text subsequence, and the claimed count fixes the native run. Both walks see record members in wire order. Construction identifies each key. A simpler capture must produce the same effects for each member as full identification. For a union the validated local choice fixes the same payload and the actual tag corroborates it. Structural lookahead has no output effects. Applying the argument recursively yields the expected global ends.

This argument relies on an immutable source, deterministic event rules, a correct union decision and correct physical operations. Exchanging two equal-length slices can preserve every final cursor. The test protocol must therefore check where each individual step went.

## 11. Space bounds

**Size the operations the selected reader performs.** The [two-pass reader](../experiments/codec-storage-contracts/codec.zig#L108) measures text, then writes it during construction. It records one count per variable list and one ordinal per tagged union. The [combined reference](#what-counts-as-the-reference) also records two lengths per retained string. Even for the same type, [finishing a header early](../experiments/mixed-strategies/tests.zig#L260) adds a source extent. Each implementation owns those costs. When the input can select different continuations, cover the most demanding legal one for each resource.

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
| Permanent result | Account for native rows, padding and text separately. The [alignment buckets](../experiments/alignment-buckets/README.md) use measured totals for one exact backing allocation. |

Expose the [known figures](../experiments/codec-storage-contracts/workspace.zig#L28) at compile time so callers can choose storage. Report the cell count bound, cell type and stride, name buffer bound, and workspace size and alignment. Mark expandable components explicitly. A list of numbers and a list of names each need one count in the two-pass experiment. In the combined reference each name also leaves a length pair, so an unrestricted list of names needs expandable metadata.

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

**Still to verify in the assembled reader.** Apply the same contracts to the combined reference’s length pairs, saved extents and concurrent lookahead. The fixture reader uses required fields and can infer a union arm from a distinctive key. Preserve [tag-only selection](#7-union-selection) and the [wire contract](#4-wire-contract) in the codec. Verify complete error paths, the first excess source byte for a quoted limit and the start of the character or escape exceeding a decoded limit. Exercise malformed input at the scanner depth boundary as well as valid inputs.

### Two hundred strings

Suppose there are 200 retained strings, each with an enforced decoded maximum of 100 bytes. The text can occupy 20,000 bytes. The combined reference records 400 length cells plus one count for an enclosing variable list. The [alignment bucket experiment](../experiments/alignment-buckets/strings.zig#L85) writes text on the second visit, so it keeps just the list count and separate aggregate byte totals. In both cases the 200 native slice descriptors occupy another 3,200 permanent bytes on Bob.

## 12. Capacity and recovery

**The workspace policy is selected before decoding.** Follow the [codec storage contract](#codec-storage-contracts). A bounded implementation can use fixed or expandable backing subject to the author’s assertion. Unknown requirements need expandable backing. The automatic small-call form in [§2](#2-generated-codec) uses fixed storage. For a given strategy both policies preserve the same schedule and result layout. The generator selects the [general-purpose strategy](#bounded-general-purpose-decoder) by shape, independently of the workspace policy. Running out of scratch or result space never authorizes switching decoders or retrying.

| Workspace | When the pending operation will not fit |
|---|---|
| Fixed `[]Cell` | Return `PlanFull` immediately. Make no allocation and publish no result. |
| Expandable `std.ArrayList(Cell)` | Grow with the supplied allocator and complete the pending operation once. Propagate allocation failure. |

Check every reservation, including those in a proven fixed workspace. The short fixed buffers in the failure tests deliberately exercise the low-level writer. Their capacities make no guarantee about a complete decode.

### One reservation operation

The [recursive reader’s `open`](../experiments/recursive-generation/storage.zig#L68) shows the single-cell case. Remember `items.len`, append a zero with `append` or `appendBounded` and return that index. [At list close](../experiments/recursive-generation/reader.zig#L230) the saved index identifies the count in the current slice.

For a multi-cell operation, check space for the whole operation before performing any dependent writes. In particular, the combined reference needs room for both lengths before delivering a string.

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

A failure ends the call. Unwind the active calls or clear the explicit frame stack. Discard tentative facts, partial values and layout cursors. In the combined reference, release the result lease without changing K. Earlier answers remain valid. Only an actual wire rejection may write the optional diagnostic or its backing storage.

| Condition | Outcome |
|---|---|
| Fixed workspace has too little space | Return `PlanFull`. The shortfall describes this operation. Later operations could require more. |
| ArrayList cannot allocate | Propagate an allocation error such as `OutOfMemory`. Release any temporary replacement. |
| Result text or native rows do not fit | Return `DestinationFull` under either policy. Keep the text-first layout. |
| Actual metadata value or size cannot be represented | Return `SizeOverflow` before an invalid store, allocation, pointer or slice. |
| General decoder reaches an implementation limit on active depth or traversal work | Return the defined resource error before exceeding the limit. Declared wire limits follow the wire rejection rules. |
| Wire rejection | During capture or construction, report the reason at its absolute offset and path as described in [§4](#4-wire-contract). |
| Internal disagreement | Return an invariant failure and retain the trace in verification builds. |

If space runs out before the reader performs a deferred check, return the resource error even when the skipped token would later fail that check. Do not continue scanning to find a different error. A subsequent independent call starts with fresh logical state and may reuse the fixed slice or retained ArrayList capacity. The caller releases the list after its final use. Returned values never refer into that list.

**Remaining integration checks.** The standalone recorder counts events. The [combined report](#change-only-order-and-capacity) must also show that each scheduled traversal enters the root once, growth preserves the live reader state and resource failures leave the diagnostic and its backing storage untouched. Verify earlier answers after both successful and failed calls.

## 13. Worked report

**Mini proofs.** [The literal case definitions](../tests/proofs/report.zig#L40) fix both meanings and both orders. [Capture](../tests/proofs/report.zig#L146) tries every fixed capacity from zero through the predicted peak for each of three width settings. [Growth](../tests/proofs/report.zig#L181) occurs with the last count unresolved. [Construction](../tests/proofs/report.zig#L196) independently supplies the prefix and class totals, checks 95/96 and 57/58, poisons source and scratch, then compares re-encoding with the historical comparison decoder. Those sizes are tested component expectations for grouped storage. Per-list sizes below are predictions. The uniform-array scratch sizes are predictions for the combined reader. No full report invocation has been qualified.

The following values are **expected results for the proposed reader**. The earlier reproduction verified the historical late-writing reader’s cells, values and some capacities. That evidence does not establish first-pass delivery on this type.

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

The positions below are zero-based cell indices in the sealed sequence. A call can record child lengths before filling the count or ordinal at its saved index.

| Input event, opening byte | Cells for labels | Cells for codes | Capture action |
|---|---|---|---|
| Recommendations list 19, message 40 | 0–2 → 1,4,2 | 0–2 → 1,4,2 | Open count, skip the number `7`, write ab at [0,2), close count at one. |
| Note 54, message 65 | 3–5 → 1,9,2 | 3–5 → 1,9,2 | Reserve ordinal, decode the escape into cd at [2,4), patch warning = 1. |
| Evidence 104 | 6 → 0 | 6 → 1 | One local probe reads the evidence tag without writing output. |
| Payload 115, elements 116 and 121 | 7–11 → 2,4,2,4,2 | 7 → 2 | Count two in either case. Labels deliver 12 and 34 at [4,6) and [6,8). Codes skip both quoted tokens. |
| Findings 155 or 154, message 167 or 166 | 12–14 → 1,4,2 | 8–10 → 1,4,2 | Write ef at [8,10) or [4,6), skip the number `8`, patch count. |
| Title 191 or 190, revision following | 15–16 → 4,2 | 11–12 → 4,2 | Write gh at [10,12) or [6,8). Skip revision `1`. Consume the final brace. |

By the time the root finishes, there must be no unresolved locations. Freeze and inspect both outputs **before** constructing a single row.

```text
labels  [1,4,2,  1,9,2,  0,2,4,2,4,2,  1,4,2,  4,2]     abcd1234efgh
codes   [1,4,2,  1,9,2,  1,2,          1,4,2,  4,2]     abcdefgh
```

### Lay out the result and replay it

Assume an eight-byte-aligned tail on Bob, Finding size 24 with alignment 8, native slice size 16 with alignment 8, and CodeKind size and alignment 1. The first table uses grouped storage. Choose Finding before slice descriptors for equal alignment. All coordinates below are relative to this answer’s leased tail, with no extra end rounding.

| Extent or operation | Labels | Codes |
|---|---|---|
| Input consumed | 209 bytes | 208 bytes |
| Frozen text | [0,12) | [0,8) |
| Gap before first native row | [12,16) | none |
| Recommendations row, then findings row | [16,40), [40,64) | [8,32), [32,56) |
| Payload elements | Slice descriptors [64,80), [80,96) | Enums [56,57), [57,58) |
| Total new committed bytes | **96** | **58** |
| Result one byte short under either policy | 95 | 57 |
| Sealed cells / peak cells | 17 / 17 | 13 / 13 |
| Capture probes / construction probes | 1 / 0 | 1 / 0 |
| Claimed runs / construction text bytes written | 3 / 0 | 3 / 0 |

During replay the recommendation gets the first Finding despite the declaration order. Its message points to ab. The note ordinal selects warning and the next pair skips nine source bytes while attaching cd. The evidence ordinal selects a list of slices or a list of enums. In the labels case two pairs attach the slices to the existing four bytes. In the codes case the reader consumes no pairs there and checks each name against `CodeKind` as it fills the enum array. The next count belongs to findings in both cases. The last slice points to gh. The typed value must contain all numbers, tags, element identities and lengths, including the revision.

For either input, expect zero numeric conversions during capture and exactly three during construction (`line` values 7 and 8 and `revision` value 1). Expect zero payload enum matches during capture and either zero (labels) or two (codes) during construction. Count discriminator comparisons separately.

Change only `"34"` to `"99"` in the original order. The labels case must retain `99`. With sufficient space the codes case must reach construction, then reject the unknown name at its opening quote, byte 121, on `evidence.payload[1]`. Verify that the tentative text and rows remain unpublished under both workspace policies.

Within each layout, both workspaces must produce the same relative addresses at the same starting alignment. Check the actual addresses and seal-time bytes, then verify that construction left the entire text prefix unchanged and issued no string body writes.

**Now remove all aggregate totals.** Keep the same text and cells. Reserve each list when it opens in construction. The predicted extents follow the wire order.

| Per-list placement | Labels | Codes |
|---|---|---|
| Frozen text | [0,12) | [0,8) |
| Recommendations row | [16,40) | [8,32) |
| Payload elements | Slice descriptors [40,72) | Enums [32,34) |
| Findings row | [72,96) | [40,64) |
| Padding | [12,16) | [34,40) |
| Total new committed bytes | **96** | **64** |

For codes, the two enums leave the cursor six bytes short of the next aligned Finding. With 58–63 bytes available only the grouped layout fits. At 64 both must work. The gap explains the difference completely.

**Reverse the advantage.** Put evidence first in the codes input and start the tail at an address with remainder six modulo eight. After eight text bytes, the two enums at [8,10) bring the cursor exactly to an aligned address. The two Findings occupy [10,58). Grouping by descending alignment leaves [8,10) empty, puts the Findings at [10,58) and the enums at [58,60). Test both 58 and 60 bytes. Recompute the fact order for this input.

### Change only order and capacity

Return to the original input and aligned base. Move the title immediately before findings, keeping revision last. Both final sequences replace their last five cells `[1,4,2,4,2]` with `[4,2,1,4,2]`. The final pair is now emitted while the findings count is still open. This tests whether the saved local index survives growth without changing the peak cell count.

| Observation | Labels | Codes |
|---|---:|---:|
| New text order | `abcd1234ghef` | `abcdghef` |
| Title offset / findings message offset | 8 / 10 | 4 / 6 |
| Sealed cells / peak cells with local indices | 17 / 17 | 13 / 13 |
| Fixed capacity one cell short | 16 cells | 12 cells |
| Peak cells in the two-ended comparison | 18 | 14 |
| Required result bytes, grouped | 96 | 58 |
| Required result bytes, per list | 96 | 64 |

With two-byte cells the local-index version needs 34 or 26 metadata bytes. With sufficient result space, test at the exact fixed peak and every smaller capacity. At 16 cells for labels or 12 for codes, the reordered case has one cell free when the final pair needs two. Return `PlanFull` before delivering the findings message. Start the expandable list with the same usable capacity. Observe growth at the pair, verify the count is patched at index 14 or 10 respectively and check that the title was delivered only once. Force that allocation to fail and require an allocation error.

Next provide sufficient scratch and shorten only the result tail. Require `DestinationFull` one byte short under both workspace policies. For labels that means 95 bytes in either layout. For codes use 57 bytes grouped and 63 bytes per list. Require success at each exact fit. On every failure check K, earlier answers and untouched diagnostic storage. Repeat from an unaligned K with expected sizes computed from the actual starting address.

For this family let N be total Finding rows, L the number of retained labels, and U the number of ordinals emitted. U = 2 for the all-tags reference. Under deterministic first-tag omission U is the number of non-first discriminators. There are three variable lists and N + L + 2 retained strings. Therefore

```text
sealed cells = 3 + 2 × (N + L + 2) + U
sealed bytes = sealed cells × @sizeOf(Cell)
peak occupied metadata bytes with local indices = sealed bytes
```

Only one count or choice can be pending at a time in this schedule. The two Finding lists have no child list or union. The common note contains only a string. The evidence decision precedes its list. Reordering therefore adds one cell at peak only in the two-ended comparison. The [nested example](#worked-nested-lifetime) has three simultaneous indices. N and L describe actual input or enforced bounds. Never pass known answers from a generator to a timed reader as free preflight information.

## 14. Proof and adoption

### Decide by shape

Use the [child capabilities](#select-strategies-at-comptime) and the parent’s actual destination to choose the simplest eligible operation. Keep an exception local when the child can finish its own work and advance the shared cursors. The [mixed report](#compose-strategies-within-one-answer) demonstrates that choice under both workspace policies. Use the [basic benchmark](#basic-benchmark) to measure the effect on end-to-end performance.

### Experiments that must survive the roadmap

The [reader](#decisions-the-reader-makes) and [storage](#storage-and-generated-code) proofs establish the checked behaviors below. Preserve them as regression tests when assembling the codec. The full report, both layouts and public entry point have separate [acceptance criteria](#when-a-conclusion-is-justified).

- [x] **[Enforce workspace budgets](../experiments/codec-storage-contracts/check.sh).** Retain compile failures for an unbounded child and a one-byte budget shortfall. Exercise escaped names, reuse and failed growth on the selected reader.
- [x] **[Decode strings in one source traversal](../experiments/single-pass-strings/tests.zig#L156).** Exact and enforced counts work with long escaped strings. Binding needs only decoded lengths and stable text.
- [x] **[Finish a fixed union alternative directly](../experiments/direct-union-arm/tests.zig#L172).** A first tag selects `stop` once and the record finishes in one pass. The tests also cover a last tag and the list alternative.
- [x] **[Finish nested values independently](../experiments/mixed-strategies/tests.zig#L182).** The header survives replay, findings bind their messages in place and a deferred failure discards the whole answer.
- [ ] **Eliminate unnecessary first-pass key identification.** Start with full lookup on both walks. For each layout, compare [full, selective and no field lookup](#which-keys-must-capture-recognize) in eligible subtrees while holding construction fixed. Include large lists beneath one exceptional key, sibling arrays of different types, text beside enums, optional and reordered fields, escaped names, late tags and unions with different discriminator names or ordinal mappings. Verify identical facts, text and results on valid inputs. Check rejection, diagnostic locations and rollback on malformed, unknown, duplicate and missing keys with sufficient space. Show which fields actually needed a lookup in each example.

The [key comparison](#which-keys-must-capture-recognize) already establishes equal capture effects on valid per-list fixtures. The open check above covers construction, failure identity and the extra information required by grouped storage.

### Challenge the need for totals

**Required for the combined reference.** Try to disprove the [local-length hypothesis](#do-we-need-aggregate-totals). Begin with full key identification on both walks. Use the same input, cell width, text placement, tag policy and starting address for both layouts under each workspace policy.

1. **Remove the information.** Limit the sizing information available to construction to the declared type, source, frozen text, sealed sequence and remaining result space. Remove all advance totals for native rows and their storage, including any hidden in frames or allocator state. Allow ordinary traversal frames, local counts and current cursors. Forbid saved destination tables, a sizing scan of the facts, a third root walk and relocation of live rows. Trace the handoff and every claim. Keep the independent observer inaccessible to the decoder.
2. **Try to break it with ample space.** Change only Bob’s score count from two to two hundred, keeping the text and starting address fixed. Verify that the per-list reader reserves identical member rows and Alice’s scores before it reads Bob’s count. Trace actual reads so a glance ahead at a later count cannot pass unnoticed. Nest unequal arrays inside arrays of records, put different union arms in adjacent elements, move discriminators past their payloads and follow them with siblings of the same element type. Include empty lists and zero-sized elements. Verify every address, child, ordinal, slice, skipped string extent and final value. Then force a late error and reuse the region. If construction gets stuck, minimize the case. Name the first decision it cannot make, the missing fact and how a total would supply it.
3. **Try to make each layout lose.** Alternate many short lists of one-byte and highly aligned elements. Compare with equally aligned lists. Vary field order and starting alignment, including [both directions of the codes example](#lay-out-the-result-and-replay-it). Predict each extent independently. Test exact fit and one byte short for each layout, including a shortfall at the last claim. Check the committed end, earlier answers and subsequent reuse. Never retry with the other layout.
4. **Explain the difference.** Extra padding or a later shortfall can matter even when local lengths suffice. Check the actual bytes used by each layout and whether removing totals lets capture skip any key comparisons. State the benefit that would justify keeping aggregate accounting for that shape.

### What to do with a counterexample

1. Preserve the smallest failing declaration, input, resource conditions and trace. Identify which operation fails and the assumption it violates. A wrong result on a supported input requires a fix even if the input is rare.
2. Identify the narrowest affected class. State what the compiler can prove, what requires runtime evidence and which nearby shapes still benefit. Include a successful neighboring case in the regression tests.
3. Give the generator a rule that routes the affected class to the bounded general-purpose decoder. Use the smallest region that preserves the shared contracts and verify the following sibling and late failure. A local rewind or an extra pass may also resolve the case.
4. Report how broadly the problem applies. Widespread compile failures, poor results on common shapes or an expensive condition paid by every caller can justify dropping a specialization. A rare case with a cheap, reliable test can justify keeping it for the rest.

**Historical mini proofs.** The [mixed-width model](../tests/proofs/model.zig#L85) covers 5,332 combinations of zero to two sibling objects, field order, list length, tag placement, ordinal, omission and offset width. Each tests exact peak and one short. [Every truncation of a nested witness](../tests/proofs/model.zig#L118) is followed by poisoned reuse. Tests redirect [live reads and slice bindings](../tests/proofs/model.zig#L136) and [a migrated offset](../tests/proofs/model.zig#L163) before the operation. The [trace](../tests/proofs/visit.zig#L18) is optional verification state with room for 16 path segments per occurrence. This limit belongs to that observer alone.

### Observe the algorithm at its actual boundaries

Generate expected values independently of the production grammar. Render them using explicit choices of member order, escape spelling, whitespace and tag positions. From the semantic values and rendering positions produce an independent expected sequence, text intervals, native runs for each layout, boundaries and peak. Use hand-specified examples alongside generation. A separate decoder should compare every field, list item, union tag and payload, with bitwise checks where floating-point identity matters.

The testing build needs observations at the following places.

1. **Entry and workspace.** Capture the type, schedule, cell type and stride, layout, key lookup policy, chosen workspace, initial usable span and result base. Count every growth and root entry. Successful report calls must complete one capture and one construction. A workspace failure ends capture immediately.
2. **Physical production.** Record full field ancestry, all list indices, selected variant, absolute opening offset, fact kind, value, omission reason, physical cell index and text interval. For each unfinished count or choice, compare the index saved at opening with the actual patch index and store address in the current buffer.
3. **Seal.** Capture the current text address and bytes, initialized fact prefix, outstanding slot count and observed peak in cells and bytes. Verify totals in the grouped version and their absence in the per-list version. Assert that all retained text is already present and that earlier answers are intact.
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
| Validation timing | Check the [worked report](#lay-out-the-result-and-replay-it) conversion counts and the `99` mutation. Use a plain enum beside text in both orders, escaped equivalents and an unknown name. Verify zero probes for ordinary enums and tag-first evidence. |
| Strings and presence | Absent, null, empty, repeated equal values, equal lengths with different values, 200 × 100 bytes, dense escapes, Unicode boundary cases, malformed endings and no input padding. |
| Layout and arithmetic | All eight starting alignment residues on Bob for the worked report, alternatives with different alignments, empty and zero-sized runs, reversed siblings, 12 versus 11 bytes, 96 versus 95, 58 versus 57, 64 versus 63, the reversed padding advantage, one short and exact fit, and checked size arithmetic without huge allocations. |
| Workspace failure and reuse | Fixed exhaustion with unfinished counts, zero initial list capacity, growth with live indices, relocation and allocation failure at each growth. Poison before reuse. Verify earlier answers, a late invalid number and trailing junk with enough space. |
| Diagnostics | Check the [duplicate key and out-of-range score](#preserve-failure-identity) with full and truncated paths. Exercise malformed overlong keys. Force a deferred range error, malformed number and invalid escape in an enum during construction. Check original offsets, paths, rollback and reuse under both policies. |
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

Possible refinements include storing one length for plain strings, omitting first tags or redundant counts, and keeping only expensive late choices. Check correctness with the existing fixtures. Workspace pressure never selects a variant.

A bounded window can stage short lists of already settled descriptors if the text has a permanent home. When the window fills, preserve the first unconsumed item, all stable addresses and the enclosing schedule.

**Optional kernels.** Separate tests cover [flagged lengths](../tests/proofs/options.zig#L29), [two-bit ordinals](../tests/proofs/options.zig#L54), [bounded descriptor staging](../tests/proofs/options.zig#L64), [flat count omission](../tests/proofs/options.zig#L86), [a numeric split point](../tests/proofs/options.zig#L128) and [a vector quote mask](../tests/proofs/options.zig#L142). The window example transfers already settled descriptors. The quote kernel locates a boundary and leaves validation to the scalar walker. The latter adapts the 16-byte search in [json.zig at revision 443bd1c, lines 762–789](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L762) and checks parity and partial tails. These are independent building blocks. No timing or production threshold follows from them.

### When a conclusion is justified

- **First usable codec** requires general-purpose coverage through the same entry point as the specializations. Test finite recursive values with deep chains and wide sibling runs, a representative complex AST-like shape, the enforced traversal limits and a late wire error with its original offset and path. Exercise both workspace policies and verify that applicable neighboring shapes still select their specialized strategies.
- **Strategy selection and composition demonstrated** requires the generator to choose different methods for contrasting declarations and combine at least two within a single answer. Show why each was eligible, trace the work actually performed and include a neighboring case that changes the choice. Verify a following sibling and a late failure under both workspace policies. Record the [decision by shape](#decide-by-shape), even when adoption remains open.
- **Combined reference built** requires an inspectable single call for each report interpretation and field order under each workspace policy and both layouts. Check the permanent text, metadata array, native reservations and typed result from each call. Complete the [challenge to aggregate totals](#challenge-the-need-for-totals), including verification that the per-list reader has no hidden sizing step. Verify the [per-pass conversion counts and deferred enum failure](#lay-out-the-result-and-replay-it). Verify peak scratch against [§13](#13-worked-report) using the chosen cell type’s actual stride.
- **Correct on the tested domain** requires matching semantics, actual occurrence identity, stable addresses, bounds, resource errors, growth and reuse under the variations above.
- **Worth adopting for a shape** requires a [reason for the choice](#decide-by-shape) and a correct result through the caller’s interface. Support speed claims with the [basic benchmark](#basic-benchmark).
- **Impossible under stated conditions** requires a contradiction among the guarantees for a named class of shapes. State precisely which assumptions the proof needs. For example, §3 identifies a limitation of a generic allocator under a particular timing requirement. A stable destination changes that premise. A claim about the entire architecture must show why every permitted strategy or composition would encounter the same contradiction. Testing both workspace policies for one algorithm establishes no such result.

Report these conclusions separately. The [mixed report](#compose-strategies-within-one-answer) meets the selection and composition criterion for the tested declarations. The [combined reference](#1-combined-reader) must still construct the full report from its own text and ordered facts in each invocation. Only grouped placement uses class totals.

---

### Design record and worked precedents

The [earlier synthesis](research/zig-json-codec.md#decoding-one-subtree) and the [Sprint 0017 reading list](../../docs/sprints/SPRINT-0017.md#dependencies) describe the background. This proposal defines the [two workspace policies](#12-capacity-and-recovery), the [worked report](#13-worked-report) and the [acceptance criteria](#14-proof-and-adoption).

For historical examples, see the [declaration checks](../src/facts.zig#L86), [encoding](../src/encode.zig), [schema generation](../src/schema.zig), [diagnostics](../src/diag.zig) and [report fixture](../tests/proofs/report.zig) from the earlier codec and mini proofs.

The following sources in the Agent Harness token cache illustrate individual mechanisms. The [standalone experiments](#pending-proofs-before-the-build) supply the evidence for the Zig decisions.

- Zig `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`, [lib/std/json/static.zig, lines 335–372](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L372), pairs names and field types in an inline loop and tracks seen fields. This supplies the [full-lookup baseline](#which-keys-must-capture-recognize).
- The same revision’s [lib/std/json/static.zig, lines 216–231](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L216-L231) calls methods on a concrete `source: anytype`. [lib/std/json/static_test.zig, lines 291–317](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static_test.zig#L291-L317) passes a scanner and a reader through the same entry point. The [child codec](#static-dispatch-for-child-codecs) applies that pattern to the workspace.
- The same revision’s [lib/std/json/static.zig, lines 466–490](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L466-L490) grows a list while calling the typed child parser. The [recursive reader](#boundary-for-recursive-values) uses the saved count to reserve the whole list before descent.
- The same revision’s [lib/std/json/dynamic.zig, lines 76–123](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/dynamic.zig#L76-L123) keeps unfinished containers on an explicit stack. The experiment stores a continuation and destination for each open container and returns the application’s ordinary Zig value.
- The same revision’s [lib/std/process/Args.zig, lines 479–506](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/process/Args.zig#L479-L506) binds slices by walking lengths. [Direct delivery](#two-ways-to-finish-in-one-pass) eliminates its staging copy.
- The same revision’s [lib/std/multi_array_list.zig, lines 181–205](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/multi_array_list.zig#L181) orders native fields by alignment. Here the class layout must additionally account for an arbitrary starting address and preceding text.
- json.zig `443bd1c303d75700f769084d82de42628db3b7eb`, [src/decode.zig, lines 1097–1140](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1097-L1140), requires a first tag and continues into the selected record. [Lines 1152–1184](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1152-L1184) illustrate tracking seen fields. Our [late-tag paths](#7-union-selection) also accept other legal orders.
- json.zig computes [maximum key and tag lengths](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1470-L1485) at compile time. Its [escaped keys](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1305-L1313) still use a temporary list. Zig’s [typed parser](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L352-L364) frees the matched name before descent. The [storage experiment](../experiments/codec-storage-contracts/workspace.zig#L186) uses that lifetime and writes [decoded fragments](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L193-L207) straight into the shared buffer.
- Zig’s [scanner](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L309-L318) reserves one [bit per open container](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/BitStack.zig#L23-L34). Ordinary [list reservation](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L456-L460) adds [growth capacity](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1550-L1554). The [fixed workspace](../experiments/codec-storage-contracts/workspace.zig#L124) requests the precise byte capacity so [64 levels fit in eight backing bytes](../experiments/codec-storage-contracts/tests.zig#L273).
- simdjson `0fd234a586ab04fd64b4e3e275503268df5dd194` computes [escaped bytes across blocks](https://github.com/simdjson/simdjson/blob/0fd234a586ab04fd64b4e3e275503268df5dd194/src/generic/stage1/json_escape_scanner.h#L50-L142) and [string boundaries](https://github.com/simdjson/simdjson/blob/0fd234a586ab04fd64b4e3e275503268df5dd194/src/generic/stage1/json_string_scanner.h#L62-L85). The [Zig escape scan](../experiments/simd-scanning/common.zig#L36) applies the same parity rule to a 16-bit mask.
- simdjson’s [copy loop](https://github.com/simdjson/simdjson/blob/0fd234a586ab04fd64b4e3e275503268df5dd194/src/generic/stage2/stringparsing.h#L143-L200) assumes validated UTF-8 and spare output padding. [json.zig’s bounded scan](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L762-L789) finds the first stop byte with `@ctz`. [Direct delivery](#produce-both-units-in-one-operation) also stops at high bytes to validate each multibyte scalar before copying it.
- simd-json `00a71f6a931f7f365c23d7fc8d1f84ad693304d3`, [src/stage2.rs, lines 509–578](https://github.com/simd-lite/simd-json/blob/00a71f6a931f7f365c23d7fc8d1f84ad693304d3/src/stage2.rs#L509-L578), reserves container headers and fills them at close. The [Zig workspace](#worked-nested-lifetime) applies that timing to list counts and patches an ordinal as soon as the tag arrives.
