# Zig JSON Codec Performance Report

[Apple M4 results](#apple-m4-on-macos) · [Linux x86-64 results](#linux-x86-64-results) · [Run on macOS](#running-on-macos)

## Linux x86-64 reference

The Linux tables and verification matrix below describe the [previous codec](https://github.com/tylergannon/agent-harness/tree/6620e7775eb6daa45c5a6a6b0e9fed9bdb656f6f/zig). The M4 comparison measures both revisions on the same Mac.

Measured on quiet Bob (`AMD Ryzen 7 255`, Zen 4, `x86_64-linux`, AVX2 + BMI2, Zig `0.17.1`, `-Doptimize=ReleaseFast`) against `lalinsky/json.zig` (`443bd1c303d75700f769084d82de42628db3b7eb`) and Zig `std.json`, on both `-Dcpu=native` (32B AVX2) and portable `-Dcpu=x86_64` (16B baseline SSE2):

```sh
# Native (-Dcpu=native)
just zig-bench-compare

# Portable baseline x86_64 (16B SSE2, no AVX2/SSSE3/BMI2)
cd zig && zig build bench-compare -Doptimize=ReleaseFast -Dcpu=x86_64 \
  -Dlalinsky=/path/to/lalinsky-json.zig/src/json.zig
```

## Linux x86-64 summary

- **Memory layout & allocations:** Every decoded value lives in a single descending-alignment block allocated from `result_allocator`: **0 / 0** allocs/remaps on fixed shapes, **1 / 0** on every dynamic shape (vs up to `2,514 / 14` on `api_list_1000` and `208 / 58` on `tree_node` in `lalinsky/json.zig`), and **2.29× less retained memory** on `slab_1000` (`272.5 KiB` across `1,000 / 0` allocs/remaps vs `lalinsky`'s `624.0 KiB` across `13,000 / 2,000`, and less than `std.json`'s `292.4 KiB`).
- **Decode throughput:** **17 of 17 clean sweep** against `lalinsky/json.zig` on **both** `-Dcpu=native` (AVX2, **1.17×–3.29×**) and portable `-Dcpu=x86_64` (SSE2, **1.05×–3.26×**).
- **Encode throughput — Strict UTF-8 (`ours`, default `EncodeOptions{ .validate_utf8 = true }`):** Rejects invalid UTF-8 with `error.InvalidText` while still winning **15 of 16** comparable workloads on `-Dcpu=native` (**12 of 12** warm-buffer clean sweep, including `raw_utf8_prose` at **11,147.1 MB/s = 1.10×** vs `lalinsky`'s unvalidated raw copy, and **0.94×** on 13-flush `stream_256_raw_utf8_prose`) and **14 of 16** on portable `-Dcpu=x86_64`.
- **Encode throughput — Trusted UTF-8 (`ours_valid_utf8`, `EncodeOptions{ .validate_utf8 = false }`):** Apples-to-apples with `lalinsky/json.zig`'s unvalidated encode (while still escaping `< 0x20`, `"`, `\` and enforcing `error.NonFinite` / `error.DepthLimit`). Achieves a **16 of 16 clean sweep** on **both** `-Dcpu=native` (**1.21×–2.36×**, peaking at **23,900.3 MB/s = 2.36×** on `raw_utf8_prose` and **16,597.5 MB/s = 1.80×** on `stream_256_raw_utf8_prose`) and portable `-Dcpu=x86_64` (**1.24×–1.95×**, peaking at **16,523.4 MB/s = 1.60×** on `raw_utf8_prose` and **13,093.9 MB/s = 1.42×** on `stream_256_raw_utf8_prose`).

---

## Benchmark Methodology & Fairness

- **Canonical primary inputs:** Every primary workload uses strictly minified (0-whitespace) declaration-order JSON emitted via `codec.Codec(T).encode`, eliminating whitespace and key-order bias. Formatting sensitivity (`typical_report_pretty` 2-space indented), key-order sensitivity (`typical_report_shuffled`, `wide64_shuffled`), and diagnostic tracking overhead (`typical_report_diag`: `ours(null)` vs `ours(diag)`) are measured on explicit separate rows.
- **Matched null serialization:** Structs with optional fields (`Finding`, `ApiItem`) configure `lalinsky`'s `jsonFormat()` with `.omit_null_fields = false` so `ours` and `lalinsky` encode exact byte-for-byte lengths on every workload.
- **Warmup semantic equivalence:** Before timing any workload, `bench_compare.zig` asserts bit-exact deep equality (`@bitCast` on floats) across `ours`, `lalinsky`, and `std.json` decodes, byte-for-byte identical encoded output between `ours` and `ours_valid_utf8`, exact encoded byte-length equality with `lalinsky`, and valid round-trip decoding for all engines.
- **Allocator & writer realism:** Single-object rows use a warm `ArenaAllocator` reset between iterations; `api_list_1000_cold_smp` measures un-pooled real-allocator decode on `std.heap.smp_allocator` (both warm and cold `Workspace`); `slab_1000` packs 1,000 minified `Report` objects into one unreset arena to measure throughput, allocation count, remaps, and retained memory (`KiB`); `stream_256_*` encodes through a 256-byte fixed draining `std.Io.Writer` sink with a byte-touching checksum to exercise real streaming flushes.
- **Dual UTF-8 encode modes (strict vs trusted):**
  - **Strict UTF-8 (`ours`, default `C.encode` / `EncodeOptions{ .validate_utf8 = true }`):** Strictly validates RFC 3629 UTF-8 on every string and returns `error.InvalidText` on ill-formed bytes. Pure-ASCII strings pay zero validation overhead (signed-`i8 < 0x20` SIMD screening), while dense non-ASCII payloads (`raw_utf8_prose`) run our fused single-pass Keiser–Lemire SIMD validator.
  - **Trusted UTF-8 (`ours_valid_utf8`, `C.encodeWithOptions(w, val, .{ .validate_utf8 = false })`):** Opt-in mode for callers whose strings are already guaranteed valid UTF-8 (e.g., decoded by this codec or validated at ingestion). Provides a strict apples-to-apples comparison against `lalinsky/json.zig`'s unvalidated encoder while still strictly escaping `< 0x20`, `"`, `\` and enforcing `error.NonFinite` and `error.DepthLimit`.

---

## Linux x86-64 results

### Decode Throughput & Memory (Quiet Bob, `ReleaseFast`)

| Workload | Bytes | Native Ours | Native `lalinsky` | Native `std.json` | Native vs `lal` | `x86_64` Ours | `x86_64` `lalinsky` | `x86_64` vs `lal` | Allocs / Remaps (`ours` vs `lal`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 159 | **2,494.1 MB/s** (60.8 ns) | 758.9 MB/s | 352.4 MB/s | **3.29×** | **2,501.7 MB/s** (60.6 ns) | 767.0 MB/s | **3.26×** | **0 / 0** vs 0 / 0 |
| `small_answer` | 100 | **1,702.8 MB/s** (56.0 ns) | 1,302.2 MB/s | 435.1 MB/s | **1.31×** | **1,768.8 MB/s** (53.9 ns) | 1,346.0 MB/s | **1.31×** | **1 / 0** vs 1 / 0 |
| `typical_report` | 427 | **1,353.0 MB/s** (301.0 ns) | 965.5 MB/s | 320.2 MB/s | **1.40×** | **1,488.3 MB/s** (273.6 ns) | 1,031.3 MB/s | **1.44×** | **1 / 0** vs 13 / 2 |
| `typical_report_pretty` | 675 | **1,072.9 MB/s** (600.0 ns) | 789.1 MB/s | 483.5 MB/s | **1.36×** | **1,065.2 MB/s** (604.3 ns) | 799.1 MB/s | **1.33×** | **1 / 0** vs 13 / 2 |
| `typical_report_shuffled` | 427 | **789.2 MB/s** (516.0 ns) | 677.3 MB/s | 328.0 MB/s | **1.17×** | **842.5 MB/s** (483.3 ns) | 727.5 MB/s | **1.16×** | **1 / 0** vs 13 / 2 |
| `typical_report_diag` | 427 | 1,358.3 MB/s (299.8 ns) | — *(null: 319.8 ns)* | — | *~0% diag* | 1,298.4 MB/s (313.6 ns) | — *(null: 275.8 ns)* | *+13.7% diag* | **1 / 0** |
| `ascii_prose` | 2,665 | **7,162.4 MB/s** (354.8 ns) | 6,054.1 MB/s | 1,093.8 MB/s | **1.18×** | **5,914.7 MB/s** (429.7 ns) | 5,618.9 MB/s | **1.05×** | **1 / 0** vs 28 / 3 |
| `escaped_prose` | 2,246 | **1,704.9 MB/s** (1.26 µs) | 1,056.2 MB/s | 648.0 MB/s | **1.61×** | **1,624.4 MB/s** (1.32 µs) | 1,082.9 MB/s | **1.50×** | **1 / 0** vs 28 / 28 |
| `raw_utf8_prose` | 3,529 | **4,821.0 MB/s** (698.1 ns) | 1,856.7 MB/s | 1,060.0 MB/s | **2.60×** | **3,138.5 MB/s** (1.07 µs) | 1,934.3 MB/s | **1.62×** | **1 / 0** vs 28 / 3 |
| `numeric_array` | 20,567 | **1,588.7 MB/s** (12.35 µs) | 813.4 MB/s | 458.4 MB/s | **1.95×** | **1,357.8 MB/s** (14.45 µs) | 813.4 MB/s | **1.67×** | **1 / 0** vs 5 / 11 |
| `mixed_ints` | 16,290 | **1,176.8 MB/s** (13.20 µs) | 587.8 MB/s | 246.9 MB/s | **2.00×** | **1,088.7 MB/s** (14.27 µs) | 565.1 MB/s | **1.93×** | **1 / 0** vs 6 / 16 |
| `wide64_inorder` | 985 | **1,750.1 MB/s** (536.8 ns) | 1,088.3 MB/s | 164.4 MB/s | **1.61×** | **1,751.8 MB/s** (536.2 ns) | 1,069.4 MB/s | **1.64×** | **1 / 0** vs 16 / 0 |
| `wide64_shuffled` | 985 | **1,309.2 MB/s** (717.5 ns) | 665.0 MB/s | 161.9 MB/s | **1.97×** | **1,355.8 MB/s** (692.9 ns) | 665.0 MB/s | **2.04×** | **1 / 0** vs 16 / 0 |
| `tree_node` | 4,839 | **1,363.1 MB/s** (3.39 µs) | 1,019.2 MB/s | 296.5 MB/s | **1.34×** | **1,414.1 MB/s** (3.26 µs) | 921.3 MB/s | **1.53×** | **1 / 0** vs 208 / 58 |
| `api_list_1000` (warm arena) | 156,043 | **2,050.3 MB/s** (72.58 µs) | 1,413.0 MB/s | 461.6 MB/s | **1.45×** | **2,134.9 MB/s** (69.71 µs) | 1,385.6 MB/s | **1.54×** | **1 / 0** vs 2,514 / 14 |
| `api_list_1000_cold_smp` | 156,043 | **1,306.6 MB/s** (113.89 µs) | 706.7 MB/s | 404.6 MB/s | **1.85×** | **1,313.8 MB/s** (113.27 µs) | 711.0 MB/s | **1.85×** | **1 / 0** vs 11 / 0 *(cold_ws: 1,311.0 / 1,340.2 MB/s)* |
| `tagged_batch_first` | 1,256 | **1,322.5 MB/s** (905.7 ns) | 675.4 MB/s | — | **1.96×** | **1,294.3 MB/s** (925.4 ns) | 707.6 MB/s | **1.83×** | **1 / 0** vs 24 / 24 |
| `tagged_batch_late` | 1,256 | 684.9 MB/s (1.75 µs) | — | — | *1.01× vs lal tag-first* | 673.4 MB/s (1.78 µs) | — | *0.95× vs lal tag-first* | **1 / 0** |
| `slab_1000` (unreset arena) | 427,000 | **1,027.0 MB/s** (396.53 µs) | 758.9 MB/s | 315.8 MB/s | **1.35×** | **1,199.3 MB/s** (339.54 µs) | 789.4 MB/s | **1.52×** | **1,000 / 0 (272.5 KiB)** vs 13,000 / 2,000 (624.0 KiB) |

> **Allocation & RAM advantage (`slab_1000`):** Packing 1,000 `Report` objects into one unreset arena retains **272.5 KiB** (`1,000 / 0` allocs/remaps) with `ours`, compared to **624.0 KiB** (`13,000 / 2,000`) with `lalinsky/json.zig` (**2.29× less RAM**) and **292.4 KiB** (`2,026 / 2,000`) with `std.json`.

---

### Encode Throughput — Native (`-Dcpu=native`, AVX2, Quiet Bob, `ReleaseFast`)

Both modes are shown side-by-side: **Strict (`ours`)** validates RFC 3629 UTF-8 on every string (`validate_utf8 = true`, default); **Trusted (`ours_valid_utf8`)** uses `EncodeOptions{ .validate_utf8 = false }` for an apples-to-apples comparison with `lalinsky`'s unvalidated encoder. (Non-string workloads emit identical code in both modes and show `—` in the Trusted column.)

| Workload | Bytes | Strict (`ours`) | Trusted (`ours_valid_utf8`) | `lalinsky` | `std.json` | Strict vs `lal` | Trusted vs `lal` | Notes |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 159 | **3,123.6 MB/s** (48.5 ns) | — *(identical)* | 1,925.6 MB/s | 442.0 MB/s | **1.62×** | **1.62×** | fixed unchecked |
| `small_answer` | 100 | **2,804.1 MB/s** (34.0 ns) | **3,748.4 MB/s** (25.4 ns) | 2,218.6 MB/s | 446.1 MB/s | **1.26×** | **1.69×** | |
| `typical_report` | 427 | **5,049.4 MB/s** (80.6 ns) | **6,292.7 MB/s** (64.7 ns) | 3,074.8 MB/s | 365.1 MB/s | **1.64×** | **2.05×** | |
| `ascii_prose` | 2,665 | **17,230.8 MB/s** (147.5 ns) | **19,062.1 MB/s** (133.3 ns) | 8,219.3 MB/s | 1,247.0 MB/s | **2.10×** | **2.32×** | 32B AVX2 |
| `escaped_prose` | 2,246 | **3,336.2 MB/s** (642.0 ns) | **4,242.5 MB/s** (504.9 ns) | 2,656.8 MB/s | 679.8 MB/s | **1.26×** | **1.60×** | |
| `raw_utf8_prose` | 3,529 | **11,147.1 MB/s** (301.9 ns) | **23,900.3 MB/s** (140.8 ns) | 10,127.8 MB/s | 976.1 MB/s | **1.10×** | **2.36×** | strict KL vs 32B scan |
| `numeric_array` | 20,567 | **1,500.9 MB/s** (13.07 µs) | — *(identical)* | 718.7 MB/s | 543.6 MB/s | **2.09×** | **2.09×** | Zmij + Schubfach |
| `mixed_ints` | 16,290 | **2,278.0 MB/s** (6.82 µs) | — *(identical)* | 1,696.2 MB/s | 554.4 MB/s | **1.34×** | **1.34×** | |
| `wide64_inorder` | 985 | **5,522.0 MB/s** (170.1 ns) | **6,264.1 MB/s** (150.0 ns) | 3,680.8 MB/s | 341.8 MB/s | **1.50×** | **1.70×** | fused fixed runs |
| `tree_node` | 4,839 | **4,557.3 MB/s** (1.01 µs) | **5,393.1 MB/s** (855.7 ns) | 3,086.9 MB/s | 368.6 MB/s | **1.48×** | **1.75×** | |
| `api_list_1000` | 156,043 | **4,809.2 MB/s** (30.94 µs) | **4,916.6 MB/s** (30.27 µs) | 2,479.9 MB/s | 428.0 MB/s | **1.94×** | **1.98×** | matched nulls |
| `tagged_batch_first` | 1,256 | **3,090.6 MB/s** (387.6 ns) | **3,584.1 MB/s** (334.2 ns) | 2,968.3 MB/s | — | **1.04×** | **1.21×** | matched nulls |
| `tagged_batch_late` | 1,256 | **3,146.6 MB/s** (380.7 ns) | — | — | — | *1.06× vs tag-first* | — | |
| `stream_256_typical_report` | 427 | **4,307.5 MB/s** (94.5 ns) | **5,146.5 MB/s** (79.1 ns) | 3,360.7 MB/s | 371.0 MB/s | **1.28×** | **1.53×** | 2 flushes |
| `stream_256_ascii_prose` | 2,665 | **12,975.5 MB/s** (195.9 ns) | **15,287.1 MB/s** (166.3 ns) | 8,104.9 MB/s | 1,198.3 MB/s | **1.60×** | **1.89×** | 9 flushes |
| `stream_256_escaped_prose` | 2,246 | **3,332.5 MB/s** (642.7 ns) | **4,220.6 MB/s** (507.5 ns) | 2,584.4 MB/s | 665.7 MB/s | **1.29×** | **1.63×** | 9 flushes |
| `stream_256_raw_utf8_prose` | 3,529 | 8,639.8 MB/s (389.5 ns) | **16,597.5 MB/s** (202.8 ns) | 9,222.5 MB/s | 789.8 MB/s | **0.94×** | **1.80×** | 13 flushes |

---

### Encode Throughput — Portable (`-Dcpu=x86_64`, 16B Baseline SSE2, Quiet Bob, `ReleaseFast`)

| Workload | Bytes | Strict (`ours`) | Trusted (`ours_valid_utf8`) | `lalinsky` | `std.json` | Strict vs `lal` | Trusted vs `lal` | Notes |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 159 | **3,016.5 MB/s** (50.3 ns) | — *(identical)* | 1,937.4 MB/s | 847.4 MB/s | **1.56×** | **1.56×** | fixed unchecked |
| `small_answer` | 100 | **3,120.3 MB/s** (30.6 ns) | **3,584.9 MB/s** (26.6 ns) | 2,183.9 MB/s | 760.2 MB/s | **1.43×** | **1.64×** | |
| `typical_report` | 427 | **5,228.5 MB/s** (77.9 ns) | **6,360.2 MB/s** (64.0 ns) | 3,658.2 MB/s | 782.2 MB/s | **1.43×** | **1.74×** | |
| `ascii_prose` | 2,665 | **13,940.4 MB/s** (182.3 ns) | **14,284.2 MB/s** (177.9 ns) | 7,816.5 MB/s | 1,567.2 MB/s | **1.78×** | **1.83×** | 16B SSE2 |
| `escaped_prose` | 2,246 | **3,020.7 MB/s** (709.1 ns) | **4,673.1 MB/s** (458.4 ns) | 2,855.8 MB/s | 917.0 MB/s | **1.06×** | **1.64×** | |
| `raw_utf8_prose` | 3,529 | 5,452.0 MB/s (617.3 ns) | **16,523.4 MB/s** (203.7 ns) | 10,350.7 MB/s | 1,044.9 MB/s | **0.53×** | **1.60×** | SSE2 KL vs 16B scan |
| `numeric_array` | 20,567 | **1,442.8 MB/s** (13.59 µs) | — *(identical)* | 739.5 MB/s | 604.8 MB/s | **1.95×** | **1.95×** | Zmij + Schubfach |
| `mixed_ints` | 16,290 | **2,385.4 MB/s** (6.51 µs) | — *(identical)* | 1,629.6 MB/s | 969.5 MB/s | **1.46×** | **1.46×** | |
| `wide64_inorder` | 985 | **5,432.1 MB/s** (172.9 ns) | **5,727.9 MB/s** (164.0 ns) | 3,778.1 MB/s | 778.0 MB/s | **1.44×** | **1.52×** | fused fixed runs |
| `tree_node` | 4,839 | **4,692.6 MB/s** (983.4 ns) | **5,442.3 MB/s** (848.0 ns) | 3,136.9 MB/s | 693.5 MB/s | **1.50×** | **1.73×** | |
| `api_list_1000` | 156,043 | **4,597.1 MB/s** (32.37 µs) | **4,665.6 MB/s** (31.90 µs) | 2,493.2 MB/s | 753.2 MB/s | **1.84×** | **1.87×** | matched nulls |
| `tagged_batch_first` | 1,256 | **3,186.4 MB/s** (375.9 ns) | **3,678.7 MB/s** (325.6 ns) | 2,974.0 MB/s | — | **1.07×** | **1.24×** | matched nulls |
| `tagged_batch_late` | 1,256 | 2,944.7 MB/s (406.8 ns) | — | — | — | *0.99× vs tag-first* | — | |
| `stream_256_typical_report` | 427 | **4,445.9 MB/s** (91.6 ns) | **5,275.6 MB/s** (77.2 ns) | 3,397.2 MB/s | 775.7 MB/s | **1.31×** | **1.55×** | 2 flushes |
| `stream_256_ascii_prose` | 2,665 | **11,377.9 MB/s** (223.4 ns) | **12,213.2 MB/s** (208.1 ns) | 7,434.8 MB/s | 1,517.5 MB/s | **1.53×** | **1.64×** | 9 flushes |
| `stream_256_escaped_prose` | 2,246 | **2,895.9 MB/s** (739.7 ns) | **4,175.3 MB/s** (513.0 ns) | 2,875.9 MB/s | 919.2 MB/s | **1.01×** | **1.45×** | 9 flushes |
| `stream_256_raw_utf8_prose` | 3,529 | 4,979.6 MB/s (675.9 ns) | **13,093.9 MB/s** (257.0 ns) | 9,231.3 MB/s | 1,035.6 MB/s | **0.54×** | **1.42×** | 13 flushes |

> On baseline `x86_64` SSE2, strict UTF-8 encode pays the range-based SSE2 Keiser–Lemire pass only on dense non-ASCII strings (`raw_utf8_prose`, where baseline SSE2 lacks `pshufb`). With `EncodeOptions{ .validate_utf8 = false }` (apples-to-apples with `lalinsky`), `ours_valid_utf8` wins **16 of 16** workloads on both native AVX2 (**1.21×–2.36×**) and portable `x86_64` SSE2 (**1.24×–1.95×**).

---

## Apple M4 on macOS

On Apple M4, the [NEON and short-enum update](https://github.com/tylergannon/agent-harness/commit/eb2272f8aeebd928b29278120c600594a63a21e3) increased decode throughput by **15.2% on fixed structs**, **24.7% on small answers** and **13.6% on the warm 1,000-item API list** relative to [6620e77](https://github.com/tylergannon/agent-harness/commit/6620e7775eb6daa45c5a6a6b0e9fed9bdb656f6f). Mixed integer decoding fell 1.3%. Strict UTF-8 prose encoding improved 17.7% in memory and 10.1% through a 256-byte writer. The largest strict encode drop in the table was 1.9% on streaming ASCII.

Against [Lalinsky](https://github.com/lalinsky/json.zig/tree/443bd1c303d75700f769084d82de42628db3b7eb), the updated codec had higher median throughput on **12 of 17** comparable decodes, **14 of 16** strict encodes and **16 of 16** trusted encodes. Both strict losses were on raw UTF-8 prose. The late discriminator has no equivalent Lalinsky decode. Allocation and remap counts were unchanged between our builds.

### How to read the M4 results

- Apple M4, macOS 27.2.1 (26B131), arm64, Zig 0.17.1, `ReleaseFast` and `-Dcpu=native`. Both builds used the same [benchmark driver](../bench_compare.zig) and Lalinsky revision. Each completed a warm-up run with the driver's equivalence checks.
- Rates are median **MiB/s** across four timed launches per build in order A B B A B A A B. A is the previous codec and B is the update. Change compares B with A. The Lalinsky and std.json columns use the B launches. Ratios divide the median rates before rounding. A ratio above one favors our codec.
- Small differences can vary with code placement and timing. The first workload, `fixed_struct`, hits the 100,000-iteration cap in about 5 ms. Its decode times ranged from 47.5 to 60.6 ns before and 42.2 to 55.6 ns after. The two ranges overlap.

### M4 decoding

| Workload | Previous | Current | Change | Lalinsky | Current / Lalinsky | std.json |
|---|---:|---:|---:|---:|---:|---:|
| `fixed_struct` | 3,012.0 | 3,470.1 | +15.2% | 1,034.0 | 3.356× | 449.9 |
| `small_answer` | 2,924.6 | 3,647.4 | +24.7% | 1,704.7 | 2.140× | 543.1 |
| `typical_report` | 1,092.2 | 1,218.7 | +11.6% | 1,237.0 | 0.985× | 390.6 |
| `typical_report_pretty` | 1,102.9 | 1,198.9 | +8.7% | 893.7 | 1.342× | 555.6 |
| `typical_report_shuffled` | 556.5 | 662.6 | +19.1% | 753.8 | 0.879× | 404.9 |
| `ascii_prose` | 4,952.5 | 5,510.9 | +11.3% | 6,317.3 | 0.872× | 894.4 |
| `escaped_prose` | 1,826.3 | 1,966.4 | +7.7% | 1,028.3 | 1.912× | 726.0 |
| `raw_utf8_prose` | 3,929.4 | 4,406.4 | +12.1% | 2,098.8 | 2.100× | 734.2 |
| `numeric_array` | 1,916.2 | 1,926.2 | +0.5% | 811.0 | 2.375× | 452.8 |
| `mixed_ints` | 1,249.8 | 1,233.5 | -1.3% | 670.5 | 1.840× | 287.1 |
| `wide64_inorder` | 1,663.2 | 1,790.8 | +7.7% | 1,301.7 | 1.376× | 197.1 |
| `wide64_shuffled` | 966.5 | 1,112.0 | +15.1% | 712.6 | 1.560× | 197.2 |
| `tree_node` | 921.5 | 1,015.7 | +10.2% | 1,272.4 | 0.798× | 352.4 |
| `api_list_1000` | 1,315.2 | 1,494.3 | +13.6% | 1,449.2 | 1.031× | 499.2 |
| `api_list_1000_cold_smp` | 1,244.2 | 1,390.9 | +11.8% | 1,236.1 | 1.125× | 481.8 |
| `tagged_batch_first` | 1,118.7 | 1,202.0 | +7.4% | 883.8 | 1.360× | — |
| `tagged_batch_late` | 567.0 | 623.7 | +10.0% | — | — | — |
| `slab_1000` | 1,096.5 | 1,215.5 | +10.9% | 1,239.9 | 0.980× | 388.4 |

### M4 encoding

The previous and current columns use strict UTF-8 validation. Trusted mode assumes valid input, as Lalinsky does. A dash in the trusted column means the driver did not time a separate trusted path. As in the x86 tables, the comparison count uses the strict rate for those rows. Formatting and key-order variants repeat the same encode and are omitted.

| Workload | Previous | Current | Change | Trusted | Lalinsky | Strict / Lalinsky | Trusted / Lalinsky | std.json |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `fixed_struct` | 5,755.6 | 5,740.1 | -0.3% | — | 3,064.6 | 1.873× | — | 1,352.3 |
| `small_answer` | 4,547.1 | 4,519.2 | -0.6% | 5,315.7 | 3,627.8 | 1.246× | 1.465× | 1,198.7 |
| `typical_report` | 5,435.3 | 5,801.2 | +6.7% | 8,327.9 | 3,798.7 | 1.527× | 2.192× | 929.0 |
| `ascii_prose` | 20,199.4 | 19,850.6 | -1.7% | 22,839.2 | 9,875.7 | 2.010× | 2.313× | 1,447.1 |
| `escaped_prose` | 3,039.2 | 3,056.4 | +0.6% | 4,107.0 | 2,555.7 | 1.196× | 1.607× | 1,182.3 |
| `raw_utf8_prose` | 7,535.1 | 8,869.2 | +17.7% | 25,694.7 | 11,840.0 | 0.749× | 2.170× | 1,033.0 |
| `numeric_array` | 2,302.9 | 2,315.2 | +0.5% | — | 1,221.9 | 1.895× | — | 927.0 |
| `mixed_ints` | 3,719.9 | 3,708.2 | -0.3% | — | 1,865.3 | 1.988× | — | 1,067.5 |
| `wide64_inorder` | 7,101.0 | 7,089.9 | -0.2% | 8,842.6 | 4,640.9 | 1.528× | 1.905× | 1,018.8 |
| `tree_node` | 5,046.3 | 5,060.2 | +0.3% | 6,635.4 | 2,110.1 | 2.398× | 3.145× | 782.5 |
| `api_list_1000` | 5,473.0 | 5,462.8 | -0.2% | 5,828.4 | 3,468.4 | 1.575× | 1.680× | 953.5 |
| `tagged_batch_first` | 4,221.7 | 4,159.4 | -1.5% | 5,220.0 | 3,452.9 | 1.205× | 1.512× | — |
| `tagged_batch_late` | 4,158.4 | 4,175.4 | +0.4% | — | — | — | — | — |
| `stream_256_typical_report` | 5,124.9 | 5,042.7 | -1.6% | 6,921.4 | 4,073.3 | 1.238× | 1.699× | 929.6 |
| `stream_256_ascii_prose` | 16,406.5 | 16,098.9 | -1.9% | 18,936.8 | 9,401.6 | 1.712× | 2.014× | 1,427.2 |
| `stream_256_escaped_prose` | 3,388.1 | 3,402.6 | +0.4% | 4,141.1 | 2,417.1 | 1.408× | 1.713× | 1,147.1 |
| `stream_256_raw_utf8_prose` | 8,028.9 | 8,840.0 | +10.1% | 20,334.8 | 10,369.2 | 0.853× | 1.961× | 1,011.3 |

### Why the fixed struct changed

The fixed struct takes the one-pass path. Its `status` field is a quoted enum, so it still used the string scanner. The updated decoder tries complete quoted literals first for enums with up to four names of at most six bytes each. On a miss, the existing reader handles escaped spellings and reports invalid input at the original position. The public API, allocation strategy and result lifetime are unchanged.

In a separate experiment we varied the placement of the numeric readers, fixed decoder and enum/array helpers across eight layouts. The same baseline object ranged from 44.3 to 52.3 ns per decode. NEON alone gained or lost depending on layout. The literal shortcut was fastest in all eight layouts. With 4,096 pseudorandom status values, the combined change improved fixed-struct throughput by 9.4% on M4 and 3.3% on Ryzen 7 255. These focused tests are excluded from the tables.

On little-endian AArch64 with NEON, the scanner packs 16 comparison results into four bits per byte with `SHRN`, following the [simd-json NEON example](https://github.com/simd-lite/simd-json/blob/00a71f6a931f7f365c23d7fc8d1f84ad693304d3/src/impls/neon/stage1.rs#L20-L47). The UTF-8 validator checks consecutive blocks for ASCII using a vector maximum. The first ASCII block after non-ASCII still goes through validation so a split sequence cannot be skipped.

## Running on macOS

Both `aarch64-macos` (Apple Silicon NEON) and `x86_64-macos` cross-compile cleanly on Zig `0.17.1` across `Debug`, `ReleaseSafe`, and `ReleaseFast` (using 16-byte NEON `tbl` lookup tables for Keiser–Lemire UTF-8 validation and 16-byte NEON vector scans on Apple Silicon).

To record native macOS numbers on an Apple Silicon Mac:

```sh
# 1. Confirm Zig 0.17.1 matches zig/.zigversion
zig version

# 2. Run the full verification suite on macOS
just zig-check
just zig-fuzz

# 3. Run the head-to-head benchmark (use the same local checkout of lalinsky/json.zig for both builds)
(cd zig && zig build bench-compare -Doptimize=ReleaseFast -Dcpu=native \
  -Dlalinsky=/path/to/lalinsky-json.zig/src/json.zig)

# Or invoke zig build directly without lalinsky (compares ours vs ours_valid_utf8 vs std.json):
cd zig && zig build bench-compare -Doptimize=ReleaseFast
```

---

## Red-Team & Benchmark Audit Findings Fixed

An independent correctness red-team and benchmark fairness audit uncovered two real bugs and five benchmark/performance blind spots, all fixed and covered by permanent regression tests:

1. **Signed / wide sequential enum tag cast (`zig/src/encode.zig`):** `enumJsonLiteral` indexed the comptime literal table with `@backingInt(value)` directly, failing to compile on valid sequential enums backed by signed or `> usize` integers (`enum(i8)`, `enum(i32)`, `enum(u128)`). Fixed to `@intCast(@backingInt(value))` with regression tests in `zig/src/encode.zig` and `zig/tests/main.zig`.
2. **Input-length-invariant `readKey` / `readKeyColon` (`zig/src/cursor.zig`):** The 16-byte SIMD fast path did not check `n > name_buf.len`, causing oversized unknown keys to classify as `error.UnknownKey` when `< 16` bytes remained vs `error.Syntax` when `>= 16` bytes remained (e.g., `{"bb" 1}` vs `{"bb" 1, "padding_sixteen": 0}`). Added the `n > name_buf.len` guard before `:` consumption in both functions with permanent regression coverage.
3. **SIMD streaming `writeStringSlow` (`zig/src/encode.zig`):** Previously, whenever `avail < s.len + 2` (any small streaming sink), string encoding fell back to scalar byte-by-byte emission plus an upfront `validateUtf8` pass, collapsing `stream_256_ascii_prose` to `0.76×` (`0.36×` at 64B). Replaced with a `vec_len`-byte SIMD streaming loop with signed-`i8 < 0x20` ASCII screening and `mapWriteError` to preserve strict `error.InvalidText` precedence over `error.WriteFailed` on buffers of size `0..32`, flipping `stream_256_ascii_prose` to **1.60×–1.89×** native / **1.53×–1.64×** `x86_64`.
4. **Portable 16B SSE2 / SSSE3 / NEON UTF-8 validator (`zig/src/encode.zig`):** Added `klStep16LookupPrevs` (16B `pshufb` on SSSE3 / `tbl` on AArch64 NEON) and `klStep16PortablePrevs` (pure range-based 16B SSE2 with XOR-select simplification and zero `pshufb`), plus peeled block 0 direct loads for `prev1`/`prev2`/`prev3` and single-pass fused `writeStringLongUtf8` / `finishWriteStringSlowUtf8`, more than doubling portable `x86_64` strict `raw_utf8_prose` encode throughput (`0.24× -> 0.53×` warm, `0.20× -> 0.54×` 256B stream).
5. **`Wide64` 1-pass text-only & packed-word key dispatch (`zig/src/meta.zig`, `zig/src/decode.zig`, `zig/src/cursor.zig`):** Raised `max_text_only_fields` from `8` to `64`, added `matchLenBucket` / `matchNameIndex` (packed `u8..u64` comptime enum switch for `len <= 8` and most-discriminating 8-byte window for `len > 8`), disabled speculative `tryToken` after a miss in the `> 32`-field branch, inlined tight space-run skipping in `skipWs` for pretty-printed JSON, and added a signed-`i8 < 0x20` pure-ASCII fast path in `scanTextSpan`. Flipped `Wide64` decode from `0.84×` loss to **1.61×** in-order / **1.97×** shuffled (native) and **1.64×** / **2.04×** (`x86_64`).
6. **Eliminated `fixtures.render` whitespace bias & null-omission asymmetry (`zig/bench_compare.zig`):** Replaced randomized whitespace/shuffled fixture inputs in the primary benchmark with canonical minified in-order JSON, added explicit `pretty`/`shuffled`/`diag`/`cold_smp`/`stream_256`/`wide64`/`tree_node`/`raw_utf8_prose`/`mixed_ints` rows, matched `.omit_null_fields = false` on `lalinsky`, added mandatory warmup equivalence assertions, and added dual `ours` (strict) + `ours_valid_utf8` (trusted) encode benchmarks.

---

## Preserved Contracts & Verification Gates

All speedups preserve Sprint 0018 and Three Promises guarantees: strict RFC 8259 grammar, strict UTF-8 validation on decode and default encode (`error.InvalidText`), opt-in `EncodeOptions{ .validate_utf8 = false }` (preserving `< 0x20`/`"`/`\` escaping, `error.NonFinite`, and `error.DepthLimit`), arbitrary-position union discriminators (`tagged_batch_late`), exact 0-based `diag.offset` + path diagnostics (leaving `diag` and its storage untouched on success and all `ResourceError`s), 1–64 bit signed/unsigned odd-width integers (`-0`, `minInt`), shortest round-trip `f32`/`f64` serialization (`error.NonFinite`), `max_depth = 64`, `probe_budget`, `max_items`, and comptime scratch bounds.

The original Linux verification matrix covered `-Dcpu=native` (AVX2), `-Dcpu=x86_64` (portable 16B SSE2), `-Dcpu=x86_64_v2` (16B SSSE3), and cross-compiled macOS targets (`aarch64-macos` NEON & `x86_64-macos`):

- `just zig-check` (Debug + ReleaseSafe native): **22/22 steps, 74/74 fresh (+ 16 cached = 90/90) tests passed** (including `EncodeOptions` strict vs trusted UTF-8 parity & tiny-buffer `InvalidText`/`WriteFailed` precedence, signed/wide sequential enum, `readKeyColon` length invariance, 768-digit `2^-1075` / `f32` `2^-150` float midpoints, UTF-8 invalid-sequence boundary sweep across offsets `0..68`, text-only 1-pass edge cases, and `Cursor(false)` vs `Cursor(true)` differential parity).
- `cd zig && zig build check -Dcpu=x86_64 --summary all` (Debug + ReleaseSafe portable SSE2): **22/22 steps, 74/74 fresh (+ 16 cached = 90/90) tests passed**.
- `cd zig && zig build test -Dcpu=x86_64_v2 --summary all` (Debug SSSE3): **passed**.
- `just zig-fuzz` & `cd zig && zig build fuzz -Dcpu=x86_64 --summary all` (ReleaseSafe): **5/5 steps passed** on both targets.
- Direct module tests (`src/number.zig` 6/6, `src/zmij.zig` 2/2, `src/encode.zig` 9/9): passed in Debug native, ReleaseSafe native (AVX2), ReleaseSafe `x86_64` (SSE2), and ReleaseSafe `x86_64_v2` (SSSE3).
- **macOS cross-compilation (`aarch64-macos` & `x86_64-macos`):** Clean 0-error Mach-O compilation across `Debug`, `ReleaseSafe`, and `ReleaseFast` for all 11 `src/*.zig` modules, all test suites (`test-unit`, `test-compile-fail`, `test-fuzz`, `test-adversarial`), `bench`, and `bench-compare` (both with and without `-Dlalinsky`).
- Red-team conformance sweeps (on both `x86_64_v3` AVX2 and `x86_64` SSE2 in ReleaseSafe):
  - **JSONTestSuite:** **188/188** `n_*` must-reject cases rejected across 25 candidate types (0 panics/UB, 100% `diag` vs `null` parity); **80/80** applicable `y_*` cases matched `std.json` + round-trip; **35/35** `i_*` handled safely (0 invalid UTF-8 / lone surrogates accepted).
  - **Zmij float serializer:** **~1.9M floats** (including `±0.0`, `1e-4`/`1e15` ±ULP boundaries, ~900k `f32` subnormals, all `f32`/`f64` powers of 2 ±ULPs, 1M random `f32`/`f64`) verified bit-exact round-trip and byte-identical shortest output vs `std.fmt.float.render` with `0xA5` canary guards (0 overruns).
  - **UTF-8 SIMD boundary sweep:** all 41 invalid UTF-8 patterns at offsets `0..70` across `encode` (buffer sizes `0..4096`) and `decode` (Pass 1/2, text-only 1-pass, `decodeName` keys, unpadded heap slices) verified exact `error.InvalidText` and 0-based `diag.offset`.
  - **Benchmark equivalence:** all warmup bit-exact decode, byte-for-byte `ours == ours_valid_utf8` encode, and `lalinsky` byte-length assertions passed on both `-Dcpu=native` and `-Dcpu=x86_64`.

---

## Key Optimizations & Attributions

Our core architecture provides the structural foundation — **single-block descending-alignment bucket layout** (`layout.zig`), **comptime type-graph analysis, quantized `Cell` workspaces, and `active_buckets: u7` specialization** (`meta.zig`, `workspace.zig`, `root.zig`), **zero-overhead `Cursor(track_diag)` specialization with leaf `diag.Frame` elision**, **straight-line in-order struct fast path with `prefixMask` handoff to cold `*StructBodySlow` and depth-checked empty-`[]` fast path**, **1-pass exact-allocation text-only struct fast path (up to 64 fields) with packed-word key dispatch**, and **all-runs fixed-field struct encoding with register-resident `(buf, end, cap)` cursor, `noalias *const S` passing, and comptime-specialized `EncodeOptions.validate_utf8` dispatch** — combined with techniques adapted from external references:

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
