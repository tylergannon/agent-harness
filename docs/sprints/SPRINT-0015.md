# Sprint 0015: Thin Zig decoder benchmark on seeded random answers, with common-case-first experiments toward a new default decoder

Chapter: `CHAPTER-0002` - The headless Zig harness

## Pyramid Index

**L0.** Optimize common decodes first and exotic payloads second. Replace the rejected tree decoder with an editable two-path reader. One small seeded generator feeds a benchmark and one opt-in fuzz test. The default `Codec(T)` decoder is chosen from measurements of ordinary successful answers.

**L1.**
- **One generator.** A few schema families with fixed case counts per size band form a stable profile. The data changes with the seed.
- **Replay.** Every run prints its seed. `--seed` replays it. Seed + family/band + index reproduces one case.
- **Fairness.** Inputs are generated outside timing. Every variant sees the same bytes in the same order, interleaved.
- **Common first.** `just zig-bench` times only the common profile. Stress cases and focused pairs are separate.
- **Fuzzing is opt-in.** One `std.testing.fuzz` test shares the generator and runs bounded in ReleaseSafe. Ordinary checks stay deterministic.
- **Arbitrary limits leave.** Byte and token caps go first. Type-derived depth and checked offsets follow. No compatibility work.
- **Decision rule.** A stress-only gain never justifies a slower ordinary decode. No blended score.

**L2.** Generator, timing and experiment table: Architecture · tasks 1-9: Implementation Plan · acceptance: Definition of Done.

## Overview

SPRINT-0014 shipped a decoder that builds a `std.json.Value` tree in scratch and rejects input over 1 MiB, over 65,536 tokens or deeper than 32 containers (`zig/src/read.zig:25-54`). The owner rejected it. There are no users, so APIs and tests change freely.

A prototype holds two alternative paths in one file: `run(comptime T, comptime path: Path, ...)` with `Path = enum { direct, scanned }`, at `~/.codex/visualizations/2026/12/13/01a2718f-5d40-7bd2-8cc3-9e06ae04e17e/codec-no-token-cap/read.zig:408`. It comes in as editable code.

Timing one literal repeatedly trains the branch predictor on that literal. A stable profile with changing data measures the range of ordinary answers, and the generated value is the expected result, so no separate oracle is needed.

**Zig design choices.**
- **Variants are comptime.** Each is its own specialization, selected by an enum that may grow into a small options struct.
- **The generator takes `source: anytype`** and asks only for bounded choices. A seeded PRNG serves the bench. `*std.testing.Smith` serves the fuzz test.
- **Ownership is unchanged.** Results belong to `result`. Input and scratch may be reused on return. Decoding is single-threaded. Generated data lives in one runner-owned arena.
- **Depth comes from `T`** at comptime. Recursive types are compile errors.
- **Narrow offsets and counts are checked** against input length, never truncated.
- **Budgets are allocators.** A bounded allocator yields `OutOfMemory`. There is no other resource limit.

**Excluded.** Rust and Go, provider routes, CLI, session API, releases, raw provider recordings, external libraries, hardware counters, corpus collection, ratified targets, scoring, frozen legacy control, manifest enforcement, generated-schema fuzzing and any compatibility work.

## Use Cases

- **See how ordinary answers decode.** `just zig-bench` prints the seed, then time, throughput and memory per band and variant.
- **Reproduce.** `--seed` regenerates the same run. Seed + family/band + index regenerates one failing case.
- **Try an idea.** Add a variant, run on a fixed seed, then confirm on fresh seeds.
- **Isolate one variable.** A focused pair renders the same values with one parameter flipped.
- **Catch a wrong speedup.** A variant that borrows from input, leaks or picks the wrong union branch fails before timing.
- **Fuzz for correctness.** One bounded ReleaseSafe command covers valid cases and known-invalid mutations.
- **Decode large answers.** A million integers, a 5 MiB string and a type nested 40 containers decode, bounded only by `T` and the caller's allocators.

## Architecture

**Files.** `zig/src/read.zig` holds `run(T, variant, ...)`, and public `decode` calls the default variant. `zig/bench_gen.zig` holds families, profile, generator, checks and tests. `zig/bench.zig` holds the runner. Both bench files import `src/read.zig` by path. Merge them if the split proves pointless.

**Generator.** Three functions, generic over the choice source:
- `generate(T, band, source, arena) T` builds the expected value.
- `render(value, source, writer)` writes one JSON spelling.
- `mutate(bytes, source)` applies one mutation that is invalid by construction: truncation, duplicate key (plain or escaped), unknown key, wrong type, out-of-range integer, broken UTF-8 or escape, trailing bytes.

Varied per case: array presence and length · string length and kind (ASCII, multi-byte Unicode, code-like) · escape density, placement and kind, including surrogate pairs · optionals present, omitted or `null` · integer width, sign and float spelling · key order and union tag position · whitespace style.

**Profile.** Families, bands and counts are stable across seeds. They are assumptions about ordinary answers, labelled so in the doc, and reuse shapes from `zig/tests/fixtures.zig` and `zig/tests/public.zig`.

| Family | Bands | Cases (starting value) |
| --- | --- | --- |
| `Review` | 0-2 findings · 5-20 findings with a paragraph each | 64 · 32 |
| `Batch` | 3-30 tagged events | 32 |
| Records | single `Person`, `Team`, `Config` · list of 10-200 | 64 · 16 |
| Integers | a few hundred small integers | 16 |
| Text | prose 64 B to 2 KiB · escaped code snippet | 32 · 32 |

Each band has a per-case byte ceiling, so total generated bytes stay under one bound (start at 16 MiB).

**Seeds.** The default is a fresh OS seed, printed with revision, compiler, CPU and a hash of all generated bytes. Each case derives its stream from (seed, family, band, index). Replay holds only at the same revision.

**Check, then time.** Before timing, every variant decodes every case, scratch is reset, the input copy is overwritten and the result is compared with the generated value. A failure prints seed, family/band and index, and stops the run.

**Timing.** ReleaseSafe under `taskset`, with warm-up. The clock wraps only decode calls. A pass decodes the whole band in order. Variants are interleaved over two rounds on the same bytes. Memory comes from an untimed pass through a counting allocator.

**Table.** One row per band and variant: case count, bytes (total, min, median, max), minimum and median ns per document, MB/s, result bytes retained, result and scratch high-water, allocation count and round-to-round spread. A difference smaller than the spread is inconclusive.

**Command.** `just zig-bench [--seed N] [stress|pairs|all] [filter]`.
- **Pairs.** One parameter pinned two ways on identical values: key order, tag position, escape density.
- **Stress.** Fixed cases behind an `enabled` flag: 65,534 and 1,000,000 small integers · 10,000 floats · 1,000 findings · one 5 MiB string · escapes at offsets 31-33 and 63-65 · every character escaped · ambiguous `Measurement` (`Counts` or `Ratios`, tag last, preceding bytes valid for both) · 32 nested late-tag unions · a type nested 40 containers · a megabyte of `[` (rejection only).

**Fuzz test.** One `std.testing.fuzz` test in `bench_gen.zig`. Smith picks each bounded parameter and whether to mutate. A valid case must pass the shared checks on every variant. A mutated case must return an error without panic or leak. Under `just zig-check` it runs only fixed inputs. Fuzzing runs only through `just zig-fuzz`, in ReleaseSafe with a `--fuzz=<limit>` bound.

Tooling status: on Bob at 0.17.1, in a disposable `zig init` project, `zig build test --fuzz=256 -j2` failed in Debug with a corrupted coverage file (`pcs_len` zero). The same command with `-Doptimize=ReleaseSafe` passed the bundled example (276 runs). That proves the tooling only. The decoder has not been fuzzed.

**Decision rule.** A variant is a default candidate only if it wins or ties on the common table across seeds. A win is recorded after a matched-seed comparison and two fresh-seed reruns. A result that flips is seed-dependent. A stress-only change is kept only if no common row slows beyond its spread.

**Experiments.** One table in `zig/docs/decoder-experiments.md`: question, variants, inputs (bands, seed, bytes), result, verdict or `untried`.

| # | Idea | Compare | Common inputs first | Then |
| --- | --- | --- | --- | --- |
| 1 | Base path | direct · scanned | whole profile | stress |
| 2 | Field order | expected-next-field first · generic match | `Review`, records, key-order pair | - |
| 3 | First-pass strings | copy and unescape on pass one with compact lengths and offsets · size first, copy on pass two | text bands, typical `Review` | 5 MiB, all-escaped |
| 4 | SIMD quote and escape search | scalar · `@Vector` blocks | text bands, escape pair | 5 MiB, block edges |
| 5 | List allocation | growing list · count then exact | typical `Review`, record lists | 1,000 findings, 1,000,000 integers |
| 6 | Aggregate sizing | one whole-document sizing pass · per-list sizing | typical `Review`, `Batch` | large lists |
| 7 | Scratch | stack-only state · sparse scratch records | whole profile | deep type |
| 8 | Tag position | tag first · tag later | `Batch`, tag pair | - |
| 9 | Actual-shape ambiguity | distinguishing key · rescan · record spans and replay | - | `Measurement`, 32 nested unions |
| 10 | Numeric staging | parse in place · stage spans, convert in a loop | integer band | 1,000,000 integers, floats |
| - | Later | handwritten `Review` ceiling · `std.json` typed row · `max_items` hints · comptime offset width | - | - |

The order after experiment 1 follows its findings.

## Implementation Plan

Work on Bob in the task worktree with `just zig-watch` running. Zig only.

1. **Worked examples.** Through the Mission Control pointer in the root checkout (`/home/tyler/src/agent-harness/.agents/token-cache.local.json`), re-read json-bench `repos/8f400d245014105f082e8feb/dec407759ece665abd1c34f23489be7bc1577f83/zig/bench.zig:57-95` for the timing region. In pinned Zig (`be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`), read `lib/std/testing.zig:1271-1284` (`fuzz`), `lib/std/deque.zig:619-668` (Smith weighted choices), `lib/std/zon/Serializer.zig:470-507` (round-trip fuzz model) and `lib/compiler/Maker/ScannedConfig.zig:359-362` (`--fuzz=limit`). Note in the doc what fits and what the cache lacks: a 0.17.1 bench step, a counting allocator and a typed-decode fuzzer.

2. **Swap the reader.** Replace `zig/src/read.zig` with the prototype's two-path reader. Delete `preflight`, the tree walk, the 1 MiB check and the token cap. Keep `Codec(T).decode` on a provisional default. Rewrite the cap tests at `zig/tests/validation.zig:113-135` and update `zig/docs/typed-json.md:10`. `just zig-check` passes.

3. **Generator.** Write `zig/bench_gen.zig`: families, profile, `generate`, `render`, `mutate`, the seeded source and the shared checks. Add fixed-input tests for replay, single-case regeneration, the byte bound, coverage of each varied property, and acceptance or rejection by every variant. Add a fixed rejection table and `std.testing.checkAllAllocationFailures` on small cases that allocate.

4. **Bench.** Write `zig/bench.zig`: seed handling, counting allocator, pre-timing check, interleaved timing, table, pairs and stress cases. In `zig/build.zig`, add a ReleaseSafe `bench` step that depends on the bench tests, and add those tests to `check`. Add both files to `build.zig.zon` paths and add `just zig-bench *args`.

5. **Fuzz.** Write the Smith source and the one fuzz test. Add a `fuzz` build step that builds only that test in ReleaseSafe, because `check` hardcodes Debug and ReleaseSafe together and Debug fuzzing fails. Add `just zig-fuzz` running `zig build fuzz --fuzz=<limit> -j2`. Run it once on Bob. Record the command, limit and outcome. Promote any failure to a fixed test, then fix the reader.

6. **Experiment 1.** Run `just zig-bench` on three fresh seeds. Paste the first table into the doc. Write what won, what was inconclusive and which experiment follows.

7. **Iterate on common cases.** Complete at least two follow-ups that the findings point to, recording losses too. Read the cached Sonic-C++ `SkipString` and simdjson escape-scanner sources (via `routes/json-benchmarks/topics.md`) before the SIMD experiment.

8. **Finish limit removal.** In `zig/src/shape.zig`, replace `max_depth` with the comptime depth of `T` and reject recursive types by compile error. Size `Diagnostic` path storage from `T`. Check narrow offsets and counts. Bound strings by input length in place of the scanner's 4 MiB default. Add public tests for the three large decodes, the `[` rejection, the recursive-type failure and one too-small-allocator test per large case. Enable each stress case as it passes. Rerun the common table on task 7's last seed and fix any slowed row.

9. **Stress, default, deliver.** Run `just zig-bench stress` and at least one stress experiment, then rerun the common table on a matched seed. Set the default variant from common tables on three seeds and name the supporting rows. Rerun `just zig-check`, `just zig-fuzz` and `just zig-bench all`. Link the doc from `zig/README.md`. Open a PR to `dev`. After merge, fast-forward the root checkout on `dev`, stop the watcher and remove the worktree.

## Files Summary

| File | Change |
| --- | --- |
| `zig/src/read.zig`, `zig/src/shape.zig`, `zig/src/root.zig` | Two-path reader; type-derived depth; checked offsets; default variant |
| `zig/bench_gen.zig` | New. Generator, checks, fixed tests, fuzz test |
| `zig/bench.zig` | New. Runner, counting allocator, pairs, stress, table |
| `zig/build.zig`, `zig/build.zig.zon`, `Justfile` | `bench` and `fuzz` steps; bench tests under `check`; `zig-bench`, `zig-fuzz` |
| `zig/tests/*.zig` | Cap tests replaced; large-input, deep-type and budget tests |
| `zig/docs/decoder-experiments.md` | New. Assumptions, experiment table, results, fuzz command |
| `zig/docs/typed-json.md`, `zig/README.md` | Bounds text and links |

Unchanged: Rust, Go, provider code and `zig/testdata/`.

## Definition of Done

- **Replay.** `just zig-bench` prints a fresh seed and input hash. Rerunning with that `--seed` prints the same hash, counts and bytes. Tests show the same seed gives identical bytes, a different seed gives the same profile with different bytes, and one case regenerates alone.
- **Variation and bound.** A fixed-seed test finds every varied property at least once. Total bytes stay under the stated bound across several seeds.
- **Fair, common-only table.** On Bob, offline, at Zig 0.17.1, the default command prints one common table with the listed columns. Every variant receives the same pre-generated bytes in the same order. Stress and pairs print separately. No output holds a combined score.
- **Checks first.** Temporarily making a variant return an input-backed string fails the run before timing, naming seed, family/band and index.
- **Fuzzing.** `just zig-check` passes in Debug and ReleaseSafe, runs the fuzz test on fixed inputs only and asserts no timing. The doc records the exact bounded ReleaseSafe command and the result of one run against the actual decoder on Bob. Any failure found is a fixed regression test.
- **Limits gone.** `zig/src` holds no `std.json.Value` decoder, `InputTooLong`, `TooManyTokens` or fixed `max_depth`. Tests decode 1,000,000 integers, a 5 MiB string and a 40-deep type. A recursive type fails to compile with a clear message.
- **Bounded failure.** A megabyte of `[` and the rejection table return errors with path and offset, without panic or leak. Exhaustive allocation failure passes on small cases. Each large case returns `OutOfMemory` cleanly under a too-small allocator.
- **Evidence.** The doc holds experiment 1, two common follow-ups and one stress experiment. Each has seed, counts, bytes, measurements and a verdict. Wins show matched-seed and fresh-seed runs. Every stress case is enabled or explained. Remaining ideas are `untried`. Profile numbers are labelled assumptions.
- **Default.** The doc names the default and its supporting common rows on three seeds. No common row slowed beyond spread after a kept stress change.
- **Delivered.** PR merged to `dev` with no shim, alias or retained old reader. Root checkout fast-forwarded and task worktree removed.

## Risks & Mitigations

- **The profile is a guess.** It sits in one labelled table that real answers can correct later.
- **Random data adds variance.** Compare on matched seeds and trust only differences beyond the spread.
- **Generator and decoder share a blind spot.** The hand-written rejection table and `zig/tests/public.zig` are independent of the generator.
- **Fuzz tooling is fragile.** Only the bundled example has run, and only in ReleaseSafe. If the bounded run fails against the real test, record that and loop the PRNG source over many seeds.
- **The generator grows into a framework.** It stays one file of hand-written families.
- **Limit removal slips.** Task 7 is capped at what task 8 needs to start. The prototype's fixed depth bound stays until depth comes from `T`.
- **Spike-quality prototype.** It must pass the public suite and generator tests before any number is trusted.

## Dependencies

- **Host.** Bob, Zig 0.17.1 per `zig/.zigversion`, `just`, `taskset`.
- **Repository.** `dev` at or after `287f528`.
- **Prototype.** `~/.codex/visualizations/2026/12/13/01a2718f-5d40-7bd2-8cc3-9e06ae04e17e/codec-no-token-cap/` (`read.zig`, `shape.zig`, `tests.zig`, `bench.zig`). If it is gone, write the two paths from the Overview.
- **Zig std at `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`.** The four citations in task 1, plus `lib/std/json/Scanner.zig:1569-1571` (4 MiB value default).
- **Worked examples.** Mission Control cache: json-bench `zig/bench.zig:57-95` (timing region) and json_performance `src/main.cpp:200-221` (key-order workload).
- **No new packages.** Standard library only. No network or credentials.

## Open Questions

None block a task. Routine choices are made during implementation and noted in the doc: pinned core, sample counts, band counts and ceilings, the fuzz limit and the provisional default.

Open beyond this sprint:
- **Real answer distribution.** The profile rests on assumptions until real answers are studied.
- **Performance targets.** The thread's numbers stay unratified.
- **Longer or scheduled fuzz runs.**
