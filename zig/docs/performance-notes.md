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
| `fixed_struct` | 159 | **2,174.5 MB/s** (69.7 ns) | 779.1 MB/s | 355.7 MB/s | **2.79×** | **2,071.5 MB/s** (73.2 ns) | 812.3 MB/s | **2.55×** | **0 / 0** vs 0 / 0 |
| `small_answer` | 100 | **1,655.1 MB/s** (57.6 ns) | 1,300.0 MB/s | 444.5 MB/s | **1.27×** | **1,851.9 MB/s** (51.5 ns) | 1,361.8 MB/s | **1.36×** | **1 / 0** vs 1 / 0 |
| `typical_report` | 427 | **1,037.3 MB/s** (392.6 ns) | 996.5 MB/s | 338.5 MB/s | **1.04×** | **1,053.2 MB/s** (386.7 ns) | 1,008.5 MB/s | **1.04×** | **1 / 0** vs 13 / 2 |
| `typical_report_pretty` | 675 | **1,053.1 MB/s** (611.3 ns) | 771.9 MB/s | 482.9 MB/s | **1.36×** | **1,009.4 MB/s** (637.7 ns) | 837.4 MB/s | **1.21×** | **1 / 0** vs 13 / 2 |
| `typical_report_shuffled` | 427 | **722.4 MB/s** (563.7 ns) | 694.9 MB/s | 333.1 MB/s | **1.04×** | **787.1 MB/s** (517.4 ns) | 742.0 MB/s | **1.06×** | **1 / 0** vs 13 / 2 |
| `typical_report_diag` | 427 | 969.8 MB/s (419.9 ns) | — *(null: 393.3 ns)* | — | *+6.8% diag* | 1,019.4 MB/s (399.5 ns) | — *(null: 384.2 ns)* | *+4.0% diag* | **1 / 0** |
| `ascii_prose` | 2,665 | **6,528.5 MB/s** (389.3 ns) | 5,698.1 MB/s | 969.0 MB/s | **1.15×** | **5,748.3 MB/s** (442.1 ns) | 4,679.8 MB/s | **1.23×** | **1 / 0** vs 28 / 3 |
| `escaped_prose` | 2,246 | **1,067.9 MB/s** (2.01 µs) | 996.4 MB/s | 606.3 MB/s | **1.07×** | **1,195.5 MB/s** (1.79 µs) | 871.1 MB/s | **1.37×** | **1 / 0** vs 28 / 28 |
| `raw_utf8_prose` | 3,529 | **2,045.6 MB/s** (1.65 µs) | 1,831.8 MB/s | 988.5 MB/s | **1.12×** | 1,915.9 MB/s (1.76 µs) | 1,931.9 MB/s | **0.99×** | **1 / 0** vs 28 / 3 |
| `numeric_array` | 20,567 | **1,595.6 MB/s** (12.29 µs) | 797.4 MB/s | 450.3 MB/s | **2.00×** | **1,347.1 MB/s** (14.56 µs) | 809.7 MB/s | **1.66×** | **1 / 0** vs 5 / 11 |
| `mixed_ints` | 16,290 | **1,199.4 MB/s** (12.95 µs) | 584.9 MB/s | 246.0 MB/s | **2.05×** | **1,083.3 MB/s** (14.34 µs) | 554.4 MB/s | **1.95×** | **1 / 0** vs 6 / 16 |
| `wide64_inorder` | 985 | **1,731.9 MB/s** (542.4 ns) | 1,105.4 MB/s | 162.5 MB/s | **1.57×** | **1,837.1 MB/s** (511.3 ns) | 1,108.7 MB/s | **1.66×** | **1 / 0** vs 16 / 0 |
| `wide64_shuffled` | 985 | **1,278.0 MB/s** (735.0 ns) | 653.4 MB/s | 163.1 MB/s | **1.96×** | **1,340.8 MB/s** (700.6 ns) | 687.4 MB/s | **1.95×** | **1 / 0** vs 16 / 0 |
| `tree_node` | 4,839 | 863.7 MB/s (5.34 µs) | **996.2 MB/s** | 310.5 MB/s | **0.87×** | 904.7 MB/s (5.10 µs) | **925.9 MB/s** | **0.98×** | **1 / 0** vs 208 / 58 |
| `api_list_1000` (warm arena) | 156,043 | **1,483.7 MB/s** (100.30 µs) | 1,353.4 MB/s | 440.0 MB/s | **1.10×** | **1,531.5 MB/s** (97.17 µs) | 1,373.3 MB/s | **1.12×** | **1 / 0** vs 2,514 / 14 |
| `api_list_1000_cold_smp` | 156,043 | **1,042.0 MB/s** (142.82 µs) | 705.9 MB/s | 395.1 MB/s | **1.48×** | **1,074.7 MB/s** (138.47 µs) | 710.6 MB/s | **1.51×** | **1 / 0** vs 11 / 0 *(cold_ws: 1,042.3 / 1,080.1 MB/s)* |
| `tagged_batch_first` | 1,256 | **1,046.2 MB/s** (1.14 µs) | 695.7 MB/s | — | **1.50×** | **1,033.1 MB/s** (1.16 µs) | 699.8 MB/s | **1.48×** | **1 / 0** vs 24 / 24 |
| `tagged_batch_late` | 1,256 | **703.8 MB/s** (1.70 µs) | — | — | **1.01×** vs tag-first | 687.8 MB/s (1.74 µs) | — | **0.98×** vs tag-first | **1 / 0** |
| `slab_1000` (unreset arena) | 427,000 | **856.9 MB/s** (475.23 µs) | 762.6 MB/s | 312.5 MB/s | **1.12×** | **895.7 MB/s** (454.62 µs) | 797.6 MB/s | **1.12×** | **1,000 / 0 (272.5 KiB)** vs 13,000 / 2,000 (624.0 KiB) |

> On decode, `ours` wins **16 of 17** comparable workloads on `-Dcpu=native` (and **15 of 17** on portable `-Dcpu=x86_64`, within 1–2% on `raw_utf8_prose` and `tree_node`), while maintaining **0/0** allocs on fixed shapes, **1/0** allocs on every dynamic shape, **1.48×–1.51×** speedup on cold `smp_allocator`, and **2.29× less retained memory** (`272.5 KiB` vs `lalinsky`'s `624.0 KiB`, and less than `std.json`'s `292.4 KiB`) on `slab_1000`.

### Encode Throughput — Warm Buffer & 256B Streaming Sink (Quiet Bob, `ReleaseFast`)

| Workload | Bytes | Native Ours | Native `lalinsky` | Native `std.json` | Native vs `lal` | `x86_64` Ours | `x86_64` `lalinsky` | `x86_64` vs `lal` | Notes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 159 | **3,259.2 MB/s** (46.5 ns) | 1,933.9 MB/s | 852.1 MB/s | **1.69×** | **3,220.1 MB/s** (47.1 ns) | 1,940.2 MB/s | **1.66×** | fixed unchecked |
| `small_answer` | 100 | **3,247.1 MB/s** (29.4 ns) | 2,172.4 MB/s | 760.3 MB/s | **1.49×** | **3,137.9 MB/s** (30.4 ns) | 2,222.1 MB/s | **1.41×** | |
| `typical_report` | 427 | 3,580.0 MB/s (113.7 ns) | **3,832.9 MB/s** | 777.5 MB/s | **0.93×** | **3,811.6 MB/s** (106.8 ns) | 3,727.3 MB/s | **1.02×** | strict UTF-8 |
| `ascii_prose` | 2,665 | **18,939.8 MB/s** (134.2 ns) | 8,087.8 MB/s | 1,337.9 MB/s | **2.34×** | **13,410.8 MB/s** (189.5 ns) | 7,890.1 MB/s | **1.70×** | 32B/16B SIMD |
| `escaped_prose` | 2,246 | **2,938.6 MB/s** (728.9 ns) | 2,594.9 MB/s | 822.0 MB/s | **1.13×** | **2,927.3 MB/s** (731.7 ns) | 2,872.4 MB/s | **1.02×** | strict UTF-8 |
| `raw_utf8_prose` | 3,529 | 7,609.2 MB/s (442.3 ns) | **9,802.5 MB/s** | 1,071.3 MB/s | **0.78×** | 4,578.0 MB/s (735.1 ns) | **9,781.8 MB/s** | **0.47×** | strict UTF-8 vs unvalidated |
| `numeric_array` | 20,567 | **1,494.9 MB/s** (13.12 µs) | 706.5 MB/s | 588.0 MB/s | **2.12×** | **1,436.2 MB/s** (13.66 µs) | 741.4 MB/s | **1.94×** | Zmij + Schubfach |
| `mixed_ints` | 16,290 | **2,315.2 MB/s** (6.71 µs) | 1,712.1 MB/s | 943.2 MB/s | **1.35×** | **2,345.3 MB/s** (6.62 µs) | 1,622.4 MB/s | **1.45×** | |
| `wide64_inorder` | 985 | 1,806.5 MB/s (520.0 ns) | **3,750.0 MB/s** | 746.5 MB/s | **0.48×** | 1,838.2 MB/s (511.0 ns) | **3,700.2 MB/s** | **0.50×** | 64 fields |
| `tree_node` | 4,839 | 2,971.8 MB/s (1.55 µs) | **3,213.0 MB/s** | 693.6 MB/s | **0.92×** | 3,218.3 MB/s (1.43 µs) | **3,219.4 MB/s** | **1.00×** | strict UTF-8 |
| `api_list_1000` | 156,043 | **3,754.4 MB/s** (39.64 µs) | 2,426.9 MB/s | 688.4 MB/s | **1.55×** | **3,758.3 MB/s** (39.60 µs) | 2,421.6 MB/s | **1.55×** | matched nulls |
| `tagged_batch_first` | 1,256 | **3,015.2 MB/s** (397.3 ns) | 2,863.4 MB/s | — | **1.05×** | **3,183.1 MB/s** (376.3 ns) | 2,968.0 MB/s | **1.07×** | matched nulls |
| `tagged_batch_late` | 1,256 | **3,049.1 MB/s** (392.8 ns) | — | — | **1.06×** | **3,178.6 MB/s** (376.8 ns) | — | **1.07×** | |
| `stream_256_typical_report` | 427 | 3,119.0 MB/s (130.6 ns) | **3,337.5 MB/s** | 756.9 MB/s | **0.93×** | **3,390.1 MB/s** (120.1 ns) | 3,262.0 MB/s | **1.04×** | 2 flushes |
| `stream_256_ascii_prose` | 2,665 | **12,607.0 MB/s** (201.6 ns) | 6,973.9 MB/s | 1,284.7 MB/s | **1.81×** | **10,371.8 MB/s** (245.0 ns) | 7,330.2 MB/s | **1.41×** | 9 flushes |
| `stream_256_escaped_prose` | 2,246 | 2,259.1 MB/s (948.1 ns) | **2,548.6 MB/s** | 813.8 MB/s | **0.89×** | 2,418.1 MB/s (885.8 ns) | **2,872.6 MB/s** | **0.84×** | 9 flushes, strict UTF-8 |
| `stream_256_raw_utf8_prose` | 3,529 | 5,706.6 MB/s (589.8 ns) | **7,084.2 MB/s** | 1,070.6 MB/s | **0.81×** | 4,131.6 MB/s (814.6 ns) | **9,225.2 MB/s** | **0.45×** | 13 flushes, strict UTF-8 |

> **Note on remaining encode asymmetry:** Unlike `lalinsky.encode` (which emits raw string bytes without checking UTF-8), our encoder enforces strict RFC 3629 UTF-8 validation (`error.InvalidText`) on every string, even when writing through tiny fixed buffers. On pure ASCII (`ascii_prose`), validation is free and we lead **2.34×** warm / **1.81×** 256B stream (native) and **1.70×** / **1.41×** (`x86_64`). On dense non-ASCII `raw_utf8_prose`, strict validation accounts for the `0.78×` (AVX2) / `0.47×` (portable SSE2, improved from `0.24×` after adding the 16B portable SIMD validator) gap.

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

Verified across both `-Dcpu=native` (AVX2) and `-Dcpu=x86_64` (portable 16B SSE2):

- `just zig-check` (Debug + ReleaseSafe native): **22/22 steps, 72/72 tests passed** (including signed/wide sequential enum, `readKeyColon` length invariance, 768-digit `2^-1075` / `f32` `2^-150` float midpoints, UTF-8 invalid-sequence boundary sweep across offsets `0..68`, text-only 1-pass edge cases, and `Cursor(false)` vs `Cursor(true)` differential parity).
- `cd zig && zig build check -Dcpu=x86_64 --summary all` (Debug + ReleaseSafe portable SSE2): **22/22 steps, 72/72 tests passed**.
- `just zig-fuzz` & `cd zig && zig build fuzz -Dcpu=x86_64 --summary all` (ReleaseSafe): **5/5 steps passed** on both targets.
- Direct module tests (`src/number.zig` 6/6, `src/zmij.zig` 2/2, `src/encode.zig` 5/5): passed in Debug native, ReleaseSafe native (AVX2), ReleaseSafe `x86_64` (SSE2), and ReleaseSafe `x86_64_v2` (SSSE3).
- Red-team conformance sweeps (on both `x86_64_v3` AVX2 and `x86_64` SSE2 in ReleaseSafe):
  - **JSONTestSuite:** **188/188** `n_*` must-reject cases rejected across 25 candidate types (0 panics/UB, 100% `diag` vs `null` parity); **80/80** applicable `y_*` cases matched `std.json` + round-trip; **35/35** `i_*` handled safely (0 invalid UTF-8 / lone surrogates accepted).
  - **Zmij float serializer:** **~1.9M floats** (including `±0.0`, `1e-4`/`1e15` ±ULP boundaries, ~900k `f32` subnormals, all `f32`/`f64` powers of 2 ±ULPs, 1M random `f32`/`f64`) verified bit-exact round-trip and byte-identical shortest output vs `std.fmt.float.render` with `0xA5` canary guards (0 overruns).
  - **UTF-8 SIMD boundary sweep:** all 41 invalid UTF-8 patterns at offsets `0..70` across `encode` (buffer sizes `0..4096`) and `decode` (Pass 1/2, text-only 1-pass, `decodeName` keys, unpadded heap slices) verified exact `error.InvalidText` and 0-based `diag.offset`.
  - **Benchmark equivalence:** all warmup bit-exact decode and encode byte-length assertions passed on both `-Dcpu=native` and `-Dcpu=x86_64`.

---

## Key Optimizations & Attributions

Our core architecture provides the structural foundation — **single-block descending-alignment bucket layout** (`layout.zig`), **comptime type-graph analysis, quantized `Cell` workspaces, and `active_buckets: u7` specialization** (`meta.zig`, `workspace.zig`, `root.zig`), **zero-overhead `Cursor(track_diag)` specialization with leaf `diag.Frame` elision**, and the **1-pass exact-allocation text-only struct fast path (up to 64 fields) with packed-word key dispatch** — combined with techniques adapted from external references:

- **`lalinsky/json.zig`** (commit `443bd1c303d75700f769084d82de42628db3b7eb`, MIT):
  - Inline 1-byte `skipWs` (`ch > ' '`, extended with a 1-cycle `ws_mask_u64` check and inline space-run skipping for pretty-printed JSON), combined `firstItem`/`nextItem` container loops, `tryToken` comptime word matching, predictive `next_field` key dispatch, and piggybacked `acc |= bytes` non-ASCII detection (`src/decode.zig`, `src/cursor.zig`).
  - Direct-to-buffer `noalias w: *std.Io.Writer` inline `writeByte`/`writeAll` with cold `noinline writeAllSlow` drain fallback (`src/encode.zig`).
- **`fast_float` & Daniel Lemire** (`fast_float` commit `7b546290044a3ad1f44ca7a36f42356048cc4f57`, Apache-2.0/MIT; Lemire 2022 SWAR note; Zig 0.17.1 `std/fmt/parse_float/convert_eisel_lemire.zig`):
  - Single-pass RFC 8259 `scanInt` / `scanFloat` (`src/number.zig`) fusing SWAR 8/4-digit parsing (credit @aqrit / Daniel Lemire), branchless-sign Clinger fast path, inline 128-bit Eisel–Lemire conversion with 651-entry `pow5_table_128`, and cold `std.fmt.parseFloat` fallback for `> 19`-digit or midpoint edge cases.
- **Zmij & Schubfach** (Victor Zverovich `vitaut/zmij`, MIT; Junekey Jeon Dragonbox; Raffaello Giulietti Schubfach; James Anhalt SWAR 8-digit conversion; Kendall Willets / Alexandrescu / `{fmt}` `@clz` digit counting):
  - Two-tier shortest round-trip `f32`/`f64` formatter (`src/zmij.zig`) pairing a 1-`mulx` fast path over a comptime-generated `u1280` 5 KiB `pow10_hi` table with a cold exact 192-bit Schubfach `rop` fallback, parallel SSE2/AVX2 `pmulhuw` 16-digit conversion, and register-only bitwise `.` insertion.
- **Keiser–Lemire SIMD UTF-8 & `simdjson`** (John Keiser & Daniel Lemire 2020, `simdjson`/`simdutf`, Apache-2.0/MIT):
  - 32-byte AVX2 `vpshufb`, 16-byte SSSE3/NEON `pshufb`/`tbl`, and 16-byte portable SSE2 range-based UTF-8 validators in `src/encode.zig` with peeled direct `prev1`/`prev2`/`prev3` loads, while pure-ASCII strings prove valid UTF-8 for free via `high_or |= chunk`.
  - Fixed-width bounds-checked SIMD string stores (`simdjson` `stringparsing.h`, guarded by `dst.len - d >= width` with no caller padding required) and signed-`i8 < 0x20` ASCII span scanning in `src/cursor.zig`.
