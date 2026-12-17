# Zig JSON Codec Performance Notes

Measured on quiet Bob (`AMD Ryzen 7 255`, Zen 4, `x86_64-linux`, AVX2 + BMI2, Zig `0.17.1`, `-Doptimize=ReleaseFast`) against `lalinsky/json.zig` (`443bd1c303d75700f769084d82de42628db3b7eb`) and Zig `std.json`, on both `-Dcpu=native` (32B AVX2) and portable `-Dcpu=x86_64` (16B baseline SSE2):

```sh
# Native (-Dcpu=native)
just zig-bench-compare

# Portable baseline x86_64 (16B SSE2, no AVX2/SSSE3/BMI2)
cd zig && zig build bench-compare -Doptimize=ReleaseFast -Dcpu=x86_64 \
  -Dlalinsky=/path/to/lalinsky-json.zig/src/json.zig
```

## Benchmark Methodology & Fairness

- **Canonical primary inputs:** Every primary workload uses strictly minified (0-whitespace) declaration-order JSON emitted via `codec.Codec(T).encode`, eliminating whitespace and key-order bias. Formatting sensitivity (`typical_report_pretty` 2-space indented), key-order sensitivity (`typical_report_shuffled`, `wide64_shuffled`), and diagnostic tracking overhead (`typical_report_diag`: `ours(null)` vs `ours(diag)`) are measured on explicit separate rows.
- **Matched null serialization:** Structs with optional fields (`Finding`, `ApiItem`) configure `lalinsky`'s `jsonFormat()` with `.omit_null_fields = false` so `ours` and `lalinsky` encode exact byte-for-byte lengths on every workload.
- **Warmup semantic equivalence:** Before timing any workload, `bench_compare.zig` asserts bit-exact deep equality (`@bitCast` on floats) across `ours`, `lalinsky`, and `std.json` decodes, exact encoded byte-length equality between `ours` and `lalinsky`, and valid round-trip decoding for all three engines.
- **Allocator & writer realism:** Single-object rows use a warm `ArenaAllocator` reset between iterations; `api_list_1000_cold_smp` measures un-pooled real-allocator decode on `std.heap.smp_allocator` (both warm and cold `Workspace`); `slab_1000` packs 1,000 minified `Report` objects into one unreset arena to measure throughput, allocation count, remaps, and retained memory (`KiB`); `stream_256_*` encodes through a 256-byte fixed draining `std.Io.Writer` sink with a byte-touching checksum to exercise real streaming flushes.
- **Intentional semantic asymmetry (encode UTF-8):** Our encoder strictly validates RFC 3629 UTF-8 on every string (`error.InvalidText`), whereas `lalinsky.encode` copies raw bytes without UTF-8 validation. Pure-ASCII strings pay zero validation overhead (piggybacked on the SIMD escape scan), while dense non-ASCII payloads (`raw_utf8_prose`) pay the SIMD UTF-8 validation pass.

---

## Results (`ours` vs `lalinsky/json.zig` vs `std.json`)

### Decode Throughput & Memory (Quiet Bob, `ReleaseFast`)

| Workload | Bytes | Native Ours | Native `lalinsky` | Native `std.json` | Native vs `lal` | `x86_64` Ours | `x86_64` `lalinsky` | `x86_64` vs `lal` | Allocs / Remaps (`ours` vs `lal`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 159 | **2,595.8 MB/s** (58.4 ns) | 782.5 MB/s | 351.5 MB/s | **3.32×** | **2,431.5 MB/s** (62.4 ns) | 786.7 MB/s | **3.09×** | **0 / 0** vs 0 / 0 |
| `small_answer` | 100 | **1,934.3 MB/s** (49.3 ns) | 1,297.0 MB/s | 430.7 MB/s | **1.49×** | **1,792.0 MB/s** (53.2 ns) | 1,350.6 MB/s | **1.33×** | **1 / 0** vs 1 / 0 |
| `typical_report` | 427 | **1,377.7 MB/s** (295.6 ns) | 992.4 MB/s | 343.0 MB/s | **1.39×** | **1,469.2 MB/s** (277.2 ns) | 994.4 MB/s | **1.48×** | **1 / 0** vs 13 / 2 |
| `typical_report_pretty` | 675 | **1,093.5 MB/s** (588.7 ns) | 793.5 MB/s | 483.8 MB/s | **1.38×** | **1,006.3 MB/s** (639.7 ns) | 791.4 MB/s | **1.27×** | **1 / 0** vs 13 / 2 |
| `typical_report_shuffled` | 427 | **783.6 MB/s** (519.7 ns) | 722.5 MB/s | 329.0 MB/s | **1.08×** | **827.2 MB/s** (492.3 ns) | 678.9 MB/s | **1.22×** | **1 / 0** vs 13 / 2 |
| `typical_report_diag` | 427 | 1,348.4 MB/s (302.0 ns) | — *(null: 296.2 ns)* | — | *+2.0% diag* | 1,417.3 MB/s (287.3 ns) | — *(null: 278.3 ns)* | *+3.2% diag* | **1 / 0** |
| `ascii_prose` | 2,665 | **7,106.2 MB/s** (357.6 ns) | 5,944.5 MB/s | 1,082.9 MB/s | **1.20×** | **5,846.8 MB/s** (434.7 ns) | 5,753.0 MB/s | **1.02×** | **1 / 0** vs 28 / 3 |
| `escaped_prose` | 2,246 | **1,742.7 MB/s** (1.23 µs) | 1,019.9 MB/s | 603.6 MB/s | **1.71×** | **1,613.9 MB/s** (1.33 µs) | 1,086.6 MB/s | **1.49×** | **1 / 0** vs 28 / 28 |
| `raw_utf8_prose` | 3,529 | **4,661.7 MB/s** (722.0 ns) | 1,848.6 MB/s | 989.5 MB/s | **2.52×** | **3,131.8 MB/s** (1.07 µs) | 1,945.4 MB/s | **1.61×** | **1 / 0** vs 28 / 3 |
| `numeric_array` | 20,567 | **1,598.0 MB/s** (12.27 µs) | 782.7 MB/s | 462.3 MB/s | **2.04×** | **1,388.9 MB/s** (14.12 µs) | 806.4 MB/s | **1.72×** | **1 / 0** vs 5 / 11 |
| `mixed_ints` | 16,290 | **1,198.8 MB/s** (12.96 µs) | 588.7 MB/s | 249.4 MB/s | **2.04×** | **1,051.3 MB/s** (14.78 µs) | 546.2 MB/s | **1.92×** | **1 / 0** vs 6 / 16 |
| `wide64_inorder` | 985 | **1,840.5 MB/s** (510.4 ns) | 1,122.7 MB/s | 165.0 MB/s | **1.64×** | **1,700.5 MB/s** (552.4 ns) | 1,036.5 MB/s | **1.64×** | **1 / 0** vs 16 / 0 |
| `wide64_shuffled` | 985 | **1,319.3 MB/s** (712.0 ns) | 663.3 MB/s | 165.1 MB/s | **1.99×** | **1,354.5 MB/s** (693.5 ns) | 676.9 MB/s | **2.00×** | **1 / 0** vs 16 / 0 |
| `tree_node` | 4,839 | **1,366.3 MB/s** (3.38 µs) | 1,006.2 MB/s | 306.5 MB/s | **1.36×** | **1,411.8 MB/s** (3.27 µs) | 1,028.5 MB/s | **1.37×** | **1 / 0** vs 208 / 58 |
| `api_list_1000` (warm arena) | 156,043 | **2,078.9 MB/s** (71.58 µs) | 1,402.2 MB/s | 445.6 MB/s | **1.48×** | **2,125.0 MB/s** (70.03 µs) | 1,426.2 MB/s | **1.49×** | **1 / 0** vs 2,514 / 14 |
| `api_list_1000_cold_smp` | 156,043 | **1,317.9 MB/s** (112.92 µs) | 719.2 MB/s | 406.0 MB/s | **1.83×** | **1,361.9 MB/s** (109.27 µs) | 743.0 MB/s | **1.83×** | **1 / 0** vs 11 / 0 *(cold_ws: 1,311.4 / 1,359.1 MB/s)* |
| `tagged_batch_first` | 1,256 | **1,314.7 MB/s** (911.1 ns) | 705.9 MB/s | — | **1.86×** | **1,307.2 MB/s** (916.3 ns) | 730.3 MB/s | **1.79×** | **1 / 0** vs 24 / 24 |
| `tagged_batch_late` | 1,256 | 702.1 MB/s (1.71 µs) | — | — | *0.99× vs lal tag-first* | 674.4 MB/s (1.78 µs) | — | *0.92× vs lal tag-first* | **1 / 0** |
| `slab_1000` (unreset arena) | 427,000 | **1,123.7 MB/s** (362.38 µs) | 784.7 MB/s | 318.0 MB/s | **1.43×** | **1,197.6 MB/s** (340.03 µs) | 778.9 MB/s | **1.54×** | **1,000 / 0 (272.5 KiB)** vs 13,000 / 2,000 (624.0 KiB) |

> On decode, `ours` achieves a **17 of 17 clean sweep** against `lalinsky/json.zig` on **both** `-Dcpu=native` (AVX2) and portable `-Dcpu=x86_64` (16B baseline SSE2) — including `tree_node` (**1.36×** / **1.37×**), `raw_utf8_prose` (**2.52×** / **1.61×**), `escaped_prose` (**1.71×** / **1.49×**), `api_list_1000` (**1.48×** / **1.49×**), and `api_list_1000_cold_smp` (**1.83×** / **1.83×**) — while maintaining **0/0** allocs on fixed shapes, **1/0** allocs on every dynamic shape, only **+2.0% / +3.2%** diagnostic tracking overhead, and **2.29× less retained memory** (`272.5 KiB` vs `lalinsky`'s `624.0 KiB`, and less than `std.json`'s `292.4 KiB`) on `slab_1000`.

### Encode Throughput — Warm Buffer & 256B Streaming Sink (Quiet Bob, `ReleaseFast`)

| Workload | Bytes | Native Ours | Native `lalinsky` | Native `std.json` | Native vs `lal` | `x86_64` Ours | `x86_64` `lalinsky` | `x86_64` vs `lal` | Notes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 159 | **3,016.6 MB/s** (50.3 ns) | 1,915.3 MB/s | 843.6 MB/s | **1.58×** | **3,191.6 MB/s** (47.5 ns) | 1,902.5 MB/s | **1.68×** | fixed unchecked |
| `small_answer` | 100 | **3,038.2 MB/s** (31.4 ns) | 2,192.4 MB/s | 780.8 MB/s | **1.39×** | **3,099.9 MB/s** (30.8 ns) | 2,223.6 MB/s | **1.39×** | |
| `typical_report` | 427 | **4,753.1 MB/s** (85.7 ns) | 3,803.1 MB/s | 801.5 MB/s | **1.25×** | **5,140.6 MB/s** (79.2 ns) | 3,737.8 MB/s | **1.38×** | strict UTF-8 |
| `ascii_prose` | 2,665 | **18,198.1 MB/s** (139.7 ns) | 8,050.4 MB/s | 1,488.0 MB/s | **2.26×** | **14,082.0 MB/s** (180.5 ns) | 8,022.0 MB/s | **1.76×** | 32B/16B SIMD |
| `escaped_prose` | 2,246 | **3,638.1 MB/s** (588.8 ns) | 2,670.3 MB/s | 847.2 MB/s | **1.36×** | **3,042.6 MB/s** (704.0 ns) | 2,914.9 MB/s | **1.04×** | strict UTF-8 |
| `raw_utf8_prose` | 3,529 | **11,297.1 MB/s** (297.9 ns) | 10,016.0 MB/s | 1,078.0 MB/s | **1.13×** | 5,467.6 MB/s (615.5 ns) | **10,732.7 MB/s** | **0.51×** | strict UTF-8 vs unvalidated |
| `numeric_array` | 20,567 | **1,513.5 MB/s** (12.96 µs) | 726.5 MB/s | 578.6 MB/s | **2.08×** | **1,433.0 MB/s** (13.69 µs) | 742.5 MB/s | **1.93×** | Zmij + Schubfach |
| `mixed_ints` | 16,290 | **2,286.7 MB/s** (6.79 µs) | 1,719.8 MB/s | 963.1 MB/s | **1.33×** | **2,320.9 MB/s** (6.69 µs) | 1,633.5 MB/s | **1.42×** | |
| `wide64_inorder` | 985 | **5,374.7 MB/s** (174.8 ns) | 3,837.4 MB/s | 786.4 MB/s | **1.40×** | **5,165.0 MB/s** (181.9 ns) | 3,719.3 MB/s | **1.39×** | fused fixed runs |
| `tree_node` | 4,839 | **4,482.3 MB/s** (1.03 µs) | 3,198.3 MB/s | 619.6 MB/s | **1.40×** | **4,646.7 MB/s** (993.1 ns) | 3,172.3 MB/s | **1.46×** | strict UTF-8 |
| `api_list_1000` | 156,043 | **4,824.2 MB/s** (30.85 µs) | 2,507.1 MB/s | 681.4 MB/s | **1.92×** | **4,660.1 MB/s** (31.93 µs) | 2,496.8 MB/s | **1.87×** | matched nulls |
| `tagged_batch_first` | 1,256 | **3,077.2 MB/s** (389.3 ns) | 3,026.3 MB/s | — | **1.02×** | **3,256.6 MB/s** (367.8 ns) | 2,973.8 MB/s | **1.10×** | matched nulls |
| `tagged_batch_late` | 1,256 | **3,081.7 MB/s** (388.7 ns) | — | — | **1.02×** | **3,177.3 MB/s** (377.0 ns) | — | **1.07×** | |
| `stream_256_typical_report` | 427 | **4,228.8 MB/s** (96.3 ns) | 3,342.7 MB/s | 788.8 MB/s | **1.27×** | **4,440.3 MB/s** (91.7 ns) | 3,356.6 MB/s | **1.32×** | 2 flushes |
| `stream_256_ascii_prose` | 2,665 | **12,801.1 MB/s** (198.5 ns) | 7,672.3 MB/s | 1,413.4 MB/s | **1.67×** | **11,299.6 MB/s** (224.9 ns) | 7,980.5 MB/s | **1.42×** | 9 flushes |
| `stream_256_escaped_prose` | 2,246 | **3,292.0 MB/s** (650.7 ns) | 2,585.7 MB/s | 853.4 MB/s | **1.27×** | **3,045.7 MB/s** (703.3 ns) | 2,833.6 MB/s | **1.07×** | 9 flushes, strict UTF-8 |
| `stream_256_raw_utf8_prose` | 3,529 | 8,616.9 MB/s (390.6 ns) | **9,060.2 MB/s** | 1,096.4 MB/s | **0.95×** | 4,987.4 MB/s (674.8 ns) | **8,980.9 MB/s** | **0.56×** | 13 flushes, strict UTF-8 |

> On encode, `ours` wins **15 of 16** comparable workloads on `-Dcpu=native` — including a **12 of 12 clean sweep on all warm-buffer workloads** (even `raw_utf8_prose` at **1.13×** while enforcing strict RFC 3629 UTF-8 validation vs `lalinsky`'s unvalidated raw copy, and within 5% at **0.95×** on 13-flush `stream_256_raw_utf8_prose`) — and **14 of 16** on portable `-Dcpu=x86_64` (only trailing on the two dense non-ASCII `raw_utf8_prose` rows where baseline SSE2 lacks `pshufb`).

---

## Red-Team & Benchmark Audit Findings Fixed

An independent correctness red-team and benchmark fairness audit uncovered two real bugs and five benchmark/performance blind spots, all fixed and covered by permanent regression tests:

1. **Signed / wide sequential enum tag cast (`zig/src/encode.zig`):** `enumJsonLiteral` indexed the comptime literal table with `@backingInt(value)` directly, failing to compile on valid sequential enums backed by signed or `> usize` integers (`enum(i8)`, `enum(i32)`, `enum(u128)`). Fixed to `@intCast(@backingInt(value))` with regression tests in `zig/src/encode.zig` and `zig/tests/main.zig`.
2. **Input-length-invariant `readKey` / `readKeyColon` (`zig/src/cursor.zig`):** The 16-byte SIMD fast path did not check `n > name_buf.len`, causing oversized unknown keys to classify as `error.UnknownKey` when `< 16` bytes remained vs `error.Syntax` when `>= 16` bytes remained (e.g., `{"bb" 1}` vs `{"bb" 1, "padding_sixteen": 0}`). Added the `n > name_buf.len` guard before `:` consumption in both functions with permanent regression coverage.
3. **SIMD streaming `writeStringSlow` (`zig/src/encode.zig`):** Previously, whenever `avail < s.len + 2` (any small streaming sink), string encoding fell back to scalar byte-by-byte emission plus an upfront `validateUtf8` pass, collapsing `stream_256_ascii_prose` to `0.76×` (`0.36×` at 64B). Replaced with a `vec_len`-byte SIMD streaming loop with piggybacked `high_or |= chunk` ASCII fast path and `mapWriteError` to preserve strict `error.InvalidText` precedence over `error.WriteFailed` on buffers of size `0..32`, flipping `stream_256_ascii_prose` to **1.81×** native / **1.41×** `x86_64`.
4. **Portable 16B SSE2 / SSSE3 / NEON UTF-8 validator (`zig/src/encode.zig`):** Added `klStep16LookupPrevs` (16B `pshufb` on SSSE3 / `tbl` on AArch64 NEON) and `klStep16PortablePrevs` (pure range-based 16B SSE2 with zero `pshufb`), plus peeled block 0 direct loads for `prev1`/`prev2`/`prev3`, doubling portable `x86_64` `raw_utf8_prose` encode throughput (`0.24× -> 0.47×` warm, `0.20× -> 0.45×` 256B stream).
5. **`Wide64` 1-pass text-only & packed-word key dispatch (`zig/src/meta.zig`, `zig/src/decode.zig`, `zig/src/cursor.zig`):** Raised `max_text_only_fields` from `8` to `64`, added `matchLenBucket` / `matchNameIndex` (packed `u8..u64` comptime enum switch for `len <= 8` and most-discriminating 8-byte window for `len > 8`), disabled speculative `tryToken` after a miss in the `> 32`-field branch, inlined tight space-run skipping in `skipWs` for pretty-printed JSON, and added a signed-`i8 < 0x20` pure-ASCII fast path in `scanTextSpan`. Flipped `Wide64` decode from `0.84×` loss to **1.57×** in-order / **1.96×** shuffled (native) and **1.66×** / **1.95×** (`x86_64`).
6. **Eliminated `fixtures.render` whitespace bias & null-omission asymmetry (`zig/bench_compare.zig`):** Replaced randomized whitespace/shuffled fixture inputs in the primary benchmark with canonical minified in-order JSON, added explicit `pretty`/`shuffled`/`diag`/`cold_smp`/`stream_256`/`wide64`/`tree_node`/`raw_utf8_prose`/`mixed_ints` rows, matched `.omit_null_fields = false` on `lalinsky`, and added mandatory warmup equivalence assertions.

---

## Preserved Contracts & Verification Gates

All speedups preserve Sprint 0018 and Three Promises guarantees: strict RFC 8259 grammar, strict UTF-8 validation on decode and encode (`error.InvalidText`), arbitrary-position union discriminators (`tagged_batch_late`), exact 0-based `diag.offset` + path diagnostics (leaving `diag` and its storage untouched on success and all `ResourceError`s), 1–64 bit signed/unsigned odd-width integers (`-0`, `minInt`), shortest round-trip `f32`/`f64` serialization (`error.NonFinite`), `max_depth = 64`, `probe_budget`, `max_items`, and comptime scratch bounds.

Verified across `-Dcpu=native` (AVX2), `-Dcpu=x86_64` (portable 16B SSE2), and `-Dcpu=x86_64_v2` (16B SSSE3):

- `just zig-check` (Debug + ReleaseSafe native): **22/22 steps, 72/72 tests passed** (including signed/wide sequential enum, `readKeyColon` length invariance, 768-digit `2^-1075` / `f32` `2^-150` float midpoints, UTF-8 invalid-sequence boundary sweep across offsets `0..68`, text-only 1-pass edge cases, and `Cursor(false)` vs `Cursor(true)` differential parity).
- `cd zig && zig build check -Dcpu=x86_64 --summary all` (Debug + ReleaseSafe portable SSE2): **22/22 steps, 72/72 tests passed**.
- `cd zig && zig build test -Dcpu=x86_64_v2 --summary all` (Debug SSSE3): **10/10 steps, 36/36 tests passed**.
- `just zig-fuzz` & `cd zig && zig build fuzz -Dcpu=x86_64 --summary all` (ReleaseSafe): **5/5 steps passed** on both targets.
- Direct module tests (`src/number.zig` 6/6, `src/zmij.zig` 2/2, `src/encode.zig` 8/8): passed in Debug native, ReleaseSafe native (AVX2), ReleaseSafe `x86_64` (SSE2), and ReleaseSafe `x86_64_v2` (SSSE3).
- Red-team conformance sweeps (on both `x86_64_v3` AVX2 and `x86_64` SSE2 in ReleaseSafe):
  - **JSONTestSuite:** **188/188** `n_*` must-reject cases rejected across 25 candidate types (0 panics/UB, 100% `diag` vs `null` parity); **80/80** applicable `y_*` cases matched `std.json` + round-trip; **35/35** `i_*` handled safely (0 invalid UTF-8 / lone surrogates accepted).
  - **Zmij float serializer:** **~1.9M floats** (including `±0.0`, `1e-4`/`1e15` ±ULP boundaries, ~900k `f32` subnormals, all `f32`/`f64` powers of 2 ±ULPs, 1M random `f32`/`f64`) verified bit-exact round-trip and byte-identical shortest output vs `std.fmt.float.render` with `0xA5` canary guards (0 overruns).
  - **UTF-8 SIMD boundary sweep:** all 41 invalid UTF-8 patterns at offsets `0..70` across `encode` (buffer sizes `0..4096`) and `decode` (Pass 1/2, text-only 1-pass, `decodeName` keys, unpadded heap slices) verified exact `error.InvalidText` and 0-based `diag.offset`.
  - **Benchmark equivalence:** all warmup bit-exact decode and encode byte-length assertions passed on both `-Dcpu=native` and `-Dcpu=x86_64`.

---

## Key Optimizations & Attributions

Our core architecture provides the structural foundation — **single-block descending-alignment bucket layout** (`layout.zig`), **comptime type-graph analysis, quantized `Cell` workspaces, and `active_buckets: u7` specialization** (`meta.zig`, `workspace.zig`, `root.zig`), **zero-overhead `Cursor(track_diag)` specialization with leaf `diag.Frame` elision**, **straight-line in-order struct fast path with `prefixMask` handoff to cold `*StructBodySlow` and depth-checked empty-`[]` fast path**, **1-pass exact-allocation text-only struct fast path (up to 64 fields) with packed-word key dispatch**, and **all-runs fixed-field struct encoding with register-resident `(buf, end, cap)` cursor and `noalias *const S` passing** — combined with techniques adapted from external references:

- **`lalinsky/json.zig`** (commit `443bd1c303d75700f769084d82de42628db3b7eb`, MIT):
  - Inline 1-byte `skipWs` (`ch > ' '`, extended with a 1-cycle `ws_mask_u64` check and inline space-run skipping for pretty-printed JSON), combined `firstItem`/`nextItem` container loops, `tryToken` comptime word matching, predictive `next_field` key dispatch, and piggybacked `acc |= bytes` non-ASCII detection (`src/decode.zig`, `src/cursor.zig`).
  - Direct-to-buffer `noalias w: *std.Io.Writer` inline `writeByte`/`writeAll` with cold `noinline writeAllSlow` drain fallback (`src/encode.zig`).
- **`fast_float` & Daniel Lemire** (`fast_float` commit `7b546290044a3ad1f44ca7a36f42356048cc4f57`, Apache-2.0/MIT; Lemire 2022 SWAR note; Zig 0.17.1 `std/fmt/parse_float/convert_eisel_lemire.zig`):
  - Single-pass RFC 8259 `scanInt` / `scanFloat` (`src/number.zig`) fusing SWAR 8/4-digit parsing (credit @aqrit / Daniel Lemire), branchless-sign Clinger fast path, inline 128-bit Eisel–Lemire conversion with 651-entry `pow5_table_128`, and cold `std.fmt.parseFloat` fallback for `> 19`-digit or midpoint edge cases.
- **Zmij & Schubfach** (Victor Zverovich `vitaut/zmij`, MIT; Junekey Jeon Dragonbox; Raffaello Giulietti Schubfach; James Anhalt SWAR 8-digit conversion; Kendall Willets / Alexandrescu / `{fmt}` `@clz` digit counting):
  - Two-tier shortest round-trip `f32`/`f64` formatter (`src/zmij.zig`) pairing a 1-`mulx` fast path over a comptime-generated `u1280` 5 KiB `pow10_hi` table with a cold exact 192-bit Schubfach `rop` fallback, parallel SSE2/AVX2 `pmulhuw` 16-digit conversion, and register-only bitwise `.` insertion.
- **Keiser–Lemire SIMD UTF-8 & `simdjson`** (John Keiser & Daniel Lemire 2020, `simdjson`/`simdutf`, Apache-2.0/MIT):
  - Single-pass fused copy + escape + 32-byte AVX2 `vpshufb` / 16-byte SSSE3-NEON `pshufb`/`tbl` / 16-byte portable SSE2 XOR-select UTF-8 validation in `src/encode.zig` (`writeStringLongUtf8` / `finishWriteStringSlowUtf8` with overlapping tails and peeled direct `prev1`/`prev2`/`prev3` loads) and in `src/cursor.zig` (`scanTextSpanSlow` / `deliverStringSlow` with `escape_out_table` and inline 16B short-string fast paths).
  - Fixed-width bounds-checked SIMD string stores (`simdjson` `stringparsing.h`, guarded by `dst.len - d >= width` with no caller padding required) and signed-`i8 < 0x20` ASCII span scanning in `src/cursor.zig` and `src/encode.zig`.
