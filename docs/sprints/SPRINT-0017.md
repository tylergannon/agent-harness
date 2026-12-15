# Sprint 0017: What should the generated Zig JSON reader remember?

Chapter: `CHAPTER-0002` - The headless Zig harness

## Pyramid Index

**L0.** Repair the reader’s storage planning, then use real typed answers to decide which facts are worth saving between validation and construction.

**L1.**

- Share storage by element type, remove path expansion and isolate the cost of recovering from unexpected key order.
- Generate both passes from one grammar. Prove their agreement when a late tag either preserves or changes the meaning of earlier fields.
- Exercise automatic, fixed and capped growable memory. Compare retaining metadata with finishing work immediately, including a small first-read string trial.
- Decide by shape using independent expected values, failure tests and simple paired measurements of time and memory.

**L2.** Start with [Dependencies](#dependencies). [Architecture](#architecture) defines the experiment. [Implementation Plan](#implementation-plan) separates two deliveries. [Definition of Done](#definition-of-done) specifies the evidence and decision.

## Overview

A worker returns a review. Can the caller still trust every finding after the worker has reused its input and temporary memory? This sprint advances that prerequisite of [the headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md) offline. It covers only the Zig codec. Sessions, providers, dialects, cancellation, CLI, compiled planner, releases and ports remain separate.

Keep the strict scalar conversions, owned results, diagnostics, encoder and schema projection from [SPRINT-0016](SPRINT-0016.md). At `ab60b30` the reader reserves planning counters for every possible list position. Ten nested keep/flip choices produce 1,024 positions and a 24,592-byte plan even when the answer retains four bytes. The layout sort can exhaust the compiler’s evaluation quota on 64 ordinary list fields. Fix the representation first. That gives the workspace a credible competitor.

The principal proposal supersedes the universal stack-only rule for **explicit** scratch. Ordinary callers still supply only their result allocator. Build both explicit forms privately and bring measurements back for a later public API decision. No threshold, speedup or public workspace commitment follows from this plan.

## Use Cases

- A fixed decision, including an early `stop` in a union with a dynamic alternative, finishes without sizing or allocation.
- A report has a title, required numeric revision, two lists of the same `Finding { line, message }` type, and tagged details. Recommendations can precede findings. Nested events may announce their types last.
- A worker reuses scratch across a short review, an outlier, malformed input and another good answer. Previously returned reviews remain valid until their result region is reset.
- Two identical arrays of JSON strings become either retained labels or enum codes. A later discriminator is the only way to tell which facts will be needed.

## Architecture

### One grammar and a compact control

Preserve `Codec(T).decode(region, input, diag)`, `encode` and `writeSchema`. Borrow complete immutable bytes until return. Return plain `T` with retained storage in the caller’s region. Keep one owner per active workspace, disjoint from input, diagnostic and result storage. Keep objects closed, keys exact after decoding, required presence separate from null, author-selected numeric widths and strict spelling, UTF-8, escape and complete-input checks. No background work, escaping scratch pointers, generic value tree, fixture-specific readers or caller strategy switches.

Start with zero per-occurrence facts. Write fixed values directly. For dynamic output, validate through trailing whitespace, count retained text bytes and elements, request one exact aligned slab if nonempty, then replay in input order. Keep presence rules on field edges. Intern each distinct native type with its effective rules. Use active and completed sets as in `facts.zig:86–143`. Compute summaries once per description, skip zero repetitions and remove descendant position concatenation, `Field.base` and ancestry-dependent reader parameters. Let a root-specific counts/fill state resolve `classOf(E)` at comptime from its deduplicated list types. Share child routines across occurrences within a root. Measure specialization across roots.

One class per compatible element type works here because an open run of E cannot contain another list of E without a rejected type cycle. Siblings finish sequentially. Two recommendations and three findings consume [0,2) then [2,5) of one class. Reversing the keys changes the runs, preserving field identity. Keep separate totals for u32 and f64 leaves in a mixed batch. Use stable descending alignment buckets derived from actual classes, checked counts, products, padding, offsets and claims. Preserve logical lengths for zero-sized elements.

For a first decoded tag at a mixed root, dispatch once and continue the fixed branch directly or hand the selected continuation to sizing. Separately trial completing one required scalar beside dynamic fields during validation. Store its typed value and verified source bounds in root-local state outside optional recording. Match its occurrence on replay, bypass conversion and preserve the value through initialization and fallback. Charge those locals. Compare with ordinary rereading.

### A sequence whose meaning comes from the reader

Use unaligned-safe, fixed-width `usize` cells in a byte slice. Generate these rules together for producer and consumer within a dynamic region. The immutable bytes supply order and field identity. No paths, type IDs or fact tags in the stream.

| Encounter | Validation | Construction |
|---|---|---|
| Fixed cardinality, scalar, absent, null or first discriminator | Omit the corresponding fact. Visit present children. | Reproduce the decision from type and input. |
| Variable list, including empty | Reserve count before children and patch at close. | Claim a checked contiguous run once, fill exactly that many elements and check close. Compare with per-element claims and cursor subtraction. |
| Retained text, even empty | Append quoted source extent and decoded byte count together. Exclude keys, tags and enum names. | For validated extent equal to decoded bytes plus two, copy the plain body directly. Every valid escape shrinks. Otherwise unescape into the exact span and verify both ends. |
| Non-first tag | Put the local ordinal before all payload facts. | Enter the selected record without searching for the tag. Check the mandatory tag and agreement in place. |

The proposal’s logical example `7, 2, 4, 12, 90` means title length, local choice, count and two lengths. Test that logical example separately. For plain strings and a first tag require the wide sequence `[9,7,4,14,12,92,90]`.

Use the first **decoded** key after whitespace, including escaped spellings, to decide omission. No producer-only decision may change the schedule. Guard the fixed-child shortcut in `node.zig:27–30` with a comptime test for possible scheduled descendants. A fixed tagged child inside a dynamic batch may consume an ordinal. Compare the wide reference with late ordinals alone and totals alone. Isolate counts and text separately before attributing gains.

**Common meaning.** For this slice require identical payload type and effective validation, retention and child schedule across all variants of that union. For a late tag, reserve the ordinal, measure shared children without initializing an inactive union, select and patch on seeing the tag, then continue checking fields and duplicates. A tag never validated earlier cannot use the existing `findEnd` shortcut. No structural probe here or for first tags.

Give outer variants summary, digest, report the same record with children, and inner variants info, warning the same record with a message. Use zero-based declaration order.

```json
{"children":[{"message":"hello","type":"warning"}],"type":"report"}
```

The proposal’s one-length worked example seals `[2,1,1,5]` and peaks at seven cells. The real wide reader seals `[2,1,1,7,5]` and peaks at **eight** with outer, list and inner locations still live. Assert 64 bytes suffice on Bob and 63 fail with a strict suffix stack. Frame-held offsets use five buffer cells plus three live locations. With both tags first the selective wide prefix is `[1,7,5]`.

**Different meanings.** For `{"payload":["12","34"],"type":"labels"}` versus `codes` with enum names `@"12"` and `@"34"`, a hole for the parent cannot choose the children. With labels first in the declaration, require `[0,2,4,2,4,2]` versus `[1,2]`. Use one bounded structural lookahead from the object opening during measurement, before any child effects. Preserve the outer cursor, emit nothing during lookahead and process only the selected interpretation in original order. Include a distinguishing key before a late tag under the same conservative rule. Never try every branch. Bound searches by schema depth and one per affected occurrence per pass. Count revisited bytes, including repeated scans by ancestors.

Construction with a saved ordinal performs zero probes. Consume through this object’s close and return to the parent. Call `finish` only at the document end or a known exclusive bound. Test a following sibling. For a late common tag, compare against both the original two-probe dynamic replay and totals using common measurement plus one construction probe. For late incompatible payloads totals still needs two.

### Workspace and exhaustion

Build thin `decode(region, input, diag)` and `decodeWithWorkspace(region, &work, input, diag)` wrappers over the same reader through the internal module. Exercise `Workspace.initBuffer(bytes)`, `initGrowable(scratch, .{ .max_bytes = limit })` and `deinit`. Reset logical state on every entry and exit. Free only owned scratch on deinit. Never read stale bytes. Retain only owned capacity until release.

- Prefix [0,L) holds final cells and initialized holes. Suffix [R,capacity) holds byte offsets from the start. Check cursor order and checked operation size against R − L before mutation. Opening reserves both pieces atomically. Resolve by popping the youngest location and writing in place. Check that the top belongs to the current event in tests. No shifting or search. Seal only with all holes filled and suffix empty.
- A child settles its own holes before returning. By induction each open preserves earlier positions and each pop therefore targets the correct pending occurrence. This assumes nested lifetimes **and** the agreed schedule. Compare with offsets held directly in frames. Keep shadow identities in tests only.
- Grow geometrically from zero within the capacity cap. Copy initialized prefix to the start and suffix to the new end. Invalidate raw pointers. Release the old allocation only after success. Failed growth preserves the prior buffer and cursors until call cleanup. Report transient old plus new storage and allocator retention separately.
- Compute checked bounds for final bytes F, peak P and maximum pending depth. A known w-byte fact gives (w,w). Sequence A then B gives (Fa + Fb, max(Pa, Fa + Pb)). Holding slot w and index i across a child gives (w + Fc, w + i + Pc). Compose bounded repeats, with (0,0) for zero. Take conservative maxima over variants. For arbitrary order use sum of child peak bounds if necessary. Never enumerate permutations. Expose full-recording bounds, active depth and chosen automatic strategy internally. Report unknown on unbounded recording or unrepresentable optional estimates.
- Eliminate empty plans. Size small proved buffers at comptime. Use totals when the full bound is too large or unknown, plus the bounded comparison below. Assert zero for fixed numbers, four cells for two required strings, and at most two buffer cells for an arbitrary list of u32 (one count plus one pending offset). A list of names has an unbounded full sequence. Test both totals and a bounded automatic attempt for the latter. On exhaustion discard **all** optional facts, invalidate pending handles, suppress subsequent writes and patches, continue authoritative totals and validation, then fill by replay. Test that discarded prefixes are never consumed. No result retry, hidden heap, input-sized stack or new input limit.

Only wire errors write diagnostics. Keep `Cursor.fail` wire-only. Move `SizeOverflow` out of `WireError` and `Reason`, retain it alongside result `OutOfMemory` in `DecodeError`, and update internal error propagation and affected diagnostic callers. Only explicit scratch adds `PlanFull` for fixed or capped exhaustion and `ScratchOutOfMemory` for allocation failure. Report next operation space separately from full bounds. Strict exhaustion can precede a later wire error. Propagate malformed input with absolute offsets and paths through fallible construction. Treat impossible post-validation cursor disagreement as an internal defect. No unchecked skip before validation. Check source, destination and plan bounds before slicing in every build.

### First-read text trial

Privately exercise a generated record with two retained strings and a required final integer. Give this trial a fresh, stable caller-owned **result** span per attempt. Write decoded bytes contiguously in encounter order, bind slices directly and publish only on complete success. Also test a separate fixed array of strings. No second walk over string bodies. Reuse the validating string walker with checked capacity before every write. Its existing measured-output panic is unsafe here.

Then add one `[]const u32` sibling to the two-string record. Preflight six workspace cells (two text pairs plus one count and at most one pending location) before early writes. During validation write retained text at the front of the stable span while sizing the list. After validation align the nonempty list after actual text using the real base address. Check the remaining space and stride product. During fill advance the input by quoted extents, bind the next decoded spans by length without copying, and fill the reserved list. Verify all three cursors and list end. Try the list first, between the strings and last. Exclude unresolved interpretations from this trial.

A known string count bounds descriptors alone. Input length bounds retained text bytes in these examples, but cannot guarantee space for native rows. Compare a caller-selected capacity with exact fit and one byte short for nonempty output. Exercise shortage during text and after alignment. On shortage return a private capacity outcome without writing diagnostics. On rejection or shortage discard only that isolated attempt. Verify ordinary decode separately. Never assume allocator rollback. Bind empty runs without consuming storage. Charge supplied capacity even when unused. This trial changes no schema rule or ordinary allocation promise.

## Implementation Plan

### PR 1 · Repair and measure the baseline

1. After execution authorization, use a writable task checkout from current `dev` on Bob. Complete the reading below, run `just zig-pin`, start `just zig-watch` in the background and inspect it after edits. Capture the existing five workloads and reproduce the review probes. Record discrepancies. Adapt probes that inspect removed fields when comparing revisions.
2. Land graph, alignment, overflow and construction fixes together with independent layout assertions. Add the early stop separately. Record before and after for each change.
3. Isolate key recovery in its own commit. Keep whole-token prediction. On miss validate the key in one walk, using a borrowed plain span or comparison storage bounded by declared names including the discriminator. Verify exactly against all candidates including seen fields, then mark. Validate overlong unknown keys through the end. Compare ordered, reversed, escaped and pre-colon whitespace at widths 4, 16, 64 and 256. Count key walks and comparisons separately.
4. Review and check this repair independently. Record the merged revision and keep layout and dispatch fixed during workspace comparisons.

### PR 2 · Build and try to disprove the proposal

5. Start from the repaired baseline with its own watcher. Build static examples, a seeded report generator, an independent renderer and expected preorder from the semantic tree and rendering choices. Add a test-only reference decoder limited to this family using independent tokenization that preserves duplicate occurrences, raw numbers and order. Neither oracle may import production grammar, writer, layout or workspace. Include guaranteed-invalid edits with expected reasons and offsets alongside unconstrained mutations.
6. Implement and test fixed wide storage, frame alternative, then growth. Port the proposal’s generator and independent preorder oracle to Zig. Check all 10,878 trees against independently computed peak, exact fit, one short and growth from zero for both designs. Extend with arbitrary arity samples, midpoint resolution, mixed fixed widths in primitive tests, omissions, interruptions and repeated equal values.
7. Integrate the two passes, bounds, fallback and wrappers. Prove the ambiguous case first, then actual pending parents over children. Run the automatic and explicit trials on the same reports. Test local scalar completion, direct text and the mixed stable-span trial. Have an independent reviewer inspect generated paths, oracle independence, accounting and error paths before timing.
8. Run the comparisons below. Save a reproducible tested revision and commands before simplifying. Remove losing configurations from the shipped tree. Keep useful regressions and publish negative findings even if no workspace variant wins. Recheck the retained version. An automatic change must pass the decision rule through the ordinary public call. Report explicit workspace results to Tyler for a subsequent decision.

## Files Summary

Paths under `zig/` unless specified.

| Files | Work |
|---|---|
| `src/{facts,region,node,root,diag,cursor,key,text,skip}.zig` | Graph, allocation, dispatch, validated replay, error flow and test-only observation. Preserve numeric, schema and encode contracts. |
| New `src/workspace.zig`, `src/{internal,source_test,unit}.zig`, `build.zig` | Private wrappers and suite wiring. Audit every new production helper. Confine scratch allocator access to explicit operations. Add a ReleaseFast measurement path alongside ReleaseSafe. |
| `src/{facts_test,region_test,guard_test}.zig`, new workspace and sequence unit tests, `tests.zig`, `tests/{contract,static/*}.zig` | Internal traces, layout, failure injection, public contract, scaling and writer regressions. Retain compile failures. |
| `fixtures/{provider,check,equal,fuzz}.zig`, new report oracle, `bench.zig` | Independent checks and prepared workloads. Separate instrumented tests from uninstrumented timings. |
| `docs/codec-architecture.md`, `docs/codec-evidence.md`, Zig README and repository feature grid | Actual behavior, error changes, evidence and limits. Update availability only as warranted. |

## Definition of Done

- [ ] Compile **and decode** keep/flip depths 1, 4, 7, 8, 10 and 16 with two leaf classes and constant class-plan size. Check both leaves, single flips and alternating siblings. Test 64 fields split 32 × `[]u16` then 32 × `[]u64`, a 256-field extension and a separately generated wide set of distinct element types. Include over-alignment, sibling zero-sized runs and `[0][]u16`. No quota-only fix. Record graph size, plan bytes, compile time and generated code. Use at least 64 distinct classes to exercise alignment after sharing. Measure expanded schema bytes separately at depths 3–10.
- [ ] Preserve 118-byte report, 136-byte conversation and 48-byte interleaved result on Bob. For the existing interleaved wire order verify rows at offset 0 and b, row-0 items, row-1 items, a at 32, 38, 40, 44. Check contents, alignment and disjointness. Early stop gives one selection, zero measures and requests. Local revision converts once even after fallback.
- [ ] For complete recordings match independent, produced and consumed traces by field, enclosing indices, absolute opening offset, kind, width, value and omission. Compare typed results, measured peaks versus predicted bounds and final input, plan, text and every class cursor. Inject wrong patch targets, swapped equal-width facts and omissions to demonstrate detection. No identity trace in shipping code.
- [ ] Check shuffled keys, equal-length different values, custom tag names, first/middle/last tags, escaped first key, duplicate after resolution, missing, unknown and contradictory tags. Exercise fixed tagged children beside dynamic fields, empty, omitted, required nullable and explicit null, invalid Unicode, integer widths, negative zero, compensating exponents, truncations and invalid endings. Preserve escaped duplicate at byte 10 and nested range failure at byte 25 with full depth. A malformed suffix on an overlong key still yields invalid text.
- [ ] Test exact peak, a cell and a byte short where applicable, zero capacity, misalignment, canaries, poisoned reuse, forced arithmetic overflow and failure at each allocation. Grow from zero with outstanding holes. Force automatic abandonment at every capacity boundary including nested text and verify totals-equivalent results and diagnostics even on a bad ending. Check exact and short result space. On allocator-based paths fixed and zero-byte results, wire rejection and preallocation resource failures issue zero result requests. Nonempty dynamic output makes one, including a failed allocation. Success and resource failures leave diagnostics and segment storage untouched.
- [ ] Overwrite input and scratch, reuse after each failure, deinitialize, then compare and re-encode earlier live results. For early extraction verify one body visit, escaped equivalents, reversed order, empty strings, unequal raw/decoded lengths, invalid last number and one-short capacity without out-of-bounds writes. Test equal-length swaps and a mixed case with three decoded bytes and two u32 elements. With a four-byte-aligned base it uses 12 bytes including one pad byte. The ordinary list-first layout uses 11. A 200-string array of 100 decoded bytes each needs 20,000 payload bytes even with different wire spellings.
- [ ] Complete the measurement and review below. For each PR run `just zig-check`, `just zig-fuzz`, `just zig-bench`, check watcher output and review the final diff. Target `dev`, verify merge and fast-forward the root checkout with `git fetch origin dev` and `git merge --ff-only origin/dev`. Verify the merged change there, stop task processes and remove the merged task worktree. No Rust reinstall.

### How to decide

Keep `small review`, `typical review`, `tagged batch`, `dense numbers` and `escaped prose`. Add reports with 0–2 and 5–20 findings, early and both late cases, shuffled and escaped equivalents. Match equivalent spellings within ASCII and Unicode examples, varying sparse and dense escapes, key order, text length and whitespace independently. Generate matched inputs outside timing. Verify values separately. Rotate paired runs on one recorded CPU with repeated seeds and a fresh seed. Include allocation and reset. Charge the stable span’s acquisition and report its unused capacity. Exact-fit sizing from known answers is a test control only. Separate cold and warm runs. Keep simple raw samples, median, spread, tail latency, throughput, compiler, target, revision and commands.

Compare direct where applicable, repaired totals, local completion, wide frame and suffix, late-only and first-read text on eligible shapes. Start automatic trials at 2 KiB, vary 256 B through 4 KiB on representative cases and compare a reusable 16 KiB buffer and capped growth. Avoid a Cartesian product. Count allocation requests, probes, claims, conversions, copied and revisited bytes, peak/retained/unused memory, growth and fallback. Separate analytical estimates from observed stack high water, initialization stores and stack probes in ReleaseSafe and ReleaseFast. Inspect optimized code size with either entry alone and both.

For each shape record **adopt, reject or inconclusive**. Require correctness, bounded resources, a demonstrated reduction in the claimed work and repeatable ordinary gains beyond the spread of repeated baseline-versus-itself runs without material ordinary regressions. Account for code and memory costs alongside time. Simplify and retest a plausible loser. Keep the simpler control on mixed evidence. Stress wins alone do not decide defaults. Explicit API exposure remains a separate choice. These synthetic bands make no provider frequency claim. Later check original answer spellings at the adapter boundary.

## Risks & Mitigations

- The tree model assumes the schedule. Real JSON tests cover the exercised family. Require a rule for every generated omission and a counterexample for every proposed relaxation.
- A single key walk can still involve many comparisons. A compact decode graph can still emit exponentially long schemas. Report each separately.
- Bound stack by compiled shape and the chosen automatic budget. Revisit depth and work limits before recursive values. Scratch limits never change the wire language.

## Dependencies

**Before designing or reviewing**, every implementer and reviewer, including replacements, must personally use the [token-cache skill](../../.agents/skills/token-cache/SKILL.md) and [Zig instructions](../../zig/README.md#before-each-feature). Use Bob x86_64-linux, pinned Zig 0.17.1. Read the root checkout’s `.agents/token-cache.local.json`. Bob’s cache is `/home/tyler/src/agent-harness-token-cache`. From the configured `index_root` follow `README.md`, routes for memory, unions and schema, then source leaves. Search and open originals under `cache_root/repos/<id>/<revision>`. Resolve moved IDs by exact revision.

1. Separately read `supplements/zig-json-2026-12-14/principal-architecture-proposal.md` in full including the model (SHA-256 `772aca984ae0baa019059498177dd48459eb58b07ad13442885ec9ff3bfb7481`). It postdates the archive and search database. Read the supplement README, coverage, decision guide and register, `messages.json`, `annotations.json` and the requests across all 34 discussions with the relevant exchanges in `conversations/`. Check for truncated reads. Follow decisions into `originals/{brainstorm,full-goal,combined-findings,rewrite}.md` and [the earlier synthesis](../../zig/docs/research/zig-json-codec.md) lines 1–629 and cited sources.
2. Reconcile ownership and presence (`topic-013`, `schema-008`), actual order and sparse recording (`strategy-041`, `staging-005`, `quotes-007`, `followup-011`), first-read strings (`choices-003`), ordinary priorities (`hints-010`, `priorities-001`), earlier stack limits (`writeup-006`) and experiment cleanup (`revise-goals-018`). Cross-check the final review, `reproduce.md` and chain, scale, wide, stop and order probes under `/home/tyler/.codex/visualizations/2026/12/14/01a2764f-b47f-74d3-a19b-71132673fd0f/`.
3. Open json.zig `443bd1c303d75700f769084d82de42628db3b7eb`, `src/decode.zig:1097–1105,1152–1219` for prediction and recovery. Preserve late tags here. In Zig `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`, see `lib/std/process/Args.zig:479–506` for binding by lengths, `lib/std/multi_array_list.zig:181–211` for alignment and `lib/std/heap/ArenaAllocator.zig:86–110` for retention. simd-json `00a71f6a931f7f365c23d7fc8d1f84ad693304d3`, `src/stage2.rs:509–594` patches container counts. None establishes this protocol.

Each role records a concise source, decision, implementation location, observable test and unresolved gap before relying on the design. Reviewers tie findings to those checks. Recheck at integration and final review. Report inaccessible material and recover it before claiming coverage. Keep private exchanges local. Share derived engineering evidence only.

## Open Questions

After evaluation, which callers benefit from explicit scratch and which shapes justify automatic recording? Report the trade-offs without freezing the API.

Keep `JSON $.children[]: cycle` until a bounded general reader represents back-edges once, counts immediate children, reserves sibling runs before descent and tests finite trees, deep chains and work exhaustion. Decide recursive encode and schema separately. Next test narrower fixed widths against proved maxima, partial-prefix replay against a synchronized cut, array windows at spill boundaries, key-based narrowing with mandatory tag confirmation, numeric staging and SIMD against measured bottlenecks, and schema references against provider rules. None is required to decide this slice.
