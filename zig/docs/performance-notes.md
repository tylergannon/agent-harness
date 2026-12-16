# Zig JSON Codec Performance Notes

Measured on Bob (`AMD Ryzen 7 255`, Zen 4, `x86_64-linux`, AVX2 + BMI2, Zig `0.17.1`, `-Doptimize=ReleaseFast`) against `lalinsky/json.zig` (`443bd1c303d75700f769084d82de42628db3b7eb`) and Zig `std.json`:

```sh
just zig-bench-compare
```

Or directly from `zig/`:

```sh
zig build bench-compare -Doptimize=ReleaseFast \
  -Dlalinsky=/path/to/lalinsky-json.zig/src/json.zig
```

## Results (`ours` vs `lalinsky/json.zig` vs `std.json`)

Warm `ArenaAllocator` reset between single-object iterations; `slab_1000` packs 1,000 `typical_report` objects into one unreset arena to measure throughput, allocation count, remaps, and retained memory (`KiB`). `tagged_batch_first` places the union discriminator first so `lalinsky/json.zig` can decode it (`std.json` does not support flattened tagged unions); `tagged_batch_late` places the discriminator last (supported by our codec without narrowing heuristics).

### Decode Throughput & Memory

| Workload | Bytes | Phase 0 Ours | Final Ours | `lalinsky` | `std.json` | vs Phase 0 | vs `lalinsky` | Allocs / Remaps (ours vs `lalinsky`) |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `fixed_struct` | 167 | 445 MB/s | **1,687.3 MB/s** (94.4 ns) | 625.1 MB/s | 386.2 MB/s | **3.79×** | **2.70×** | **0 / 0** vs 0 / 0 |
| `small_answer` | 106 | 339 MB/s | **1,486.5 MB/s** (68.0 ns) | 585.6 MB/s | 455.5 MB/s | **4.38×** | **2.54×** | **1 / 0** vs 1 / 0 |
| `typical_report` | 470 | 353 MB/s | **757.2 MB/s** (591.9 ns) | 565.1 MB/s | 360.2 MB/s | **2.15×** | **1.34×** | **1 / 0** vs 13 / 2 |
| `ascii_prose` | 2,686 | 1,588 MB/s | **5,729.5 MB/s** (447.1 ns) | 4,817.1 MB/s | 1,021.6 MB/s | **3.61×** | **1.19×** | **1 / 0** vs 28 / 3 |
| `escaped_prose` | 2,790 | 560 MB/s | **895.8 MB/s** (2,970.4 ns) | 727.8 MB/s | 513.1 MB/s | **1.60×** | **1.23×** | **1 / 0** vs 30 / 28 |
| `numeric_array` | 21,520 | 287 MB/s | **1,614.5 MB/s** (12.71 µs) | 772.5 MB/s | 464.4 MB/s | **5.63×** | **2.09×** | **1 / 0** vs 5 / 11 |
| `tagged_batch_first` | 1,371 | 320 MB/s | **904.7 MB/s** (1,445.3 ns) | 496.9 MB/s | — | **2.83×** | **1.82×** | **1 / 0** vs 24 / 24 |
| `tagged_batch_late` | 1,368 | — | **851.6 MB/s** (1,531.9 ns) | — | — | — | **1.71×** vs tag-first | **1 / 0** |
| `slab_1000` | 470,000 | 316 MB/s | **680.1 MB/s** (659.1 µs) | 489.6 MB/s | 337.1 MB/s | **2.15×** | **1.39×** | **1,000 / 0 (272.5 KiB)** vs 13,000 / 2,000 (624.0 KiB) |

### Encode Throughput

| Workload | Bytes | Phase 0 Ours | Final Ours | `lalinsky` | `std.json` | vs Phase 0 | vs `lalinsky` |
|---|---:|---:|---:|---:|---:|---:|---:|
| `fixed_struct` | 167 | 1,096 MB/s | **3,130.2 MB/s** (48.4 ns) | 1,907.8 MB/s | 843.5 MB/s | **2.86×** | **1.64×** |
| `small_answer` | 106 | 786 MB/s | **3,286.8 MB/s** (29.0 ns) | 2,177.9 MB/s | 761.4 MB/s | **4.18×** | **1.51×** |
| `typical_report` | 470 | 862 MB/s | **3,724.1 MB/s** (109.3 ns) | 3,661.9 MB/s | 777.7 MB/s | **4.32×** | **1.02×** *(with strict UTF-8)* |
| `ascii_prose` | 2,686 | 764 MB/s | **19,046.6 MB/s** (133.4 ns) | 8,610.3 MB/s | 1,387.9 MB/s | **24.93×** | **2.21×** |
| `escaped_prose` | 2,790 | 669 MB/s | **3,003.0 MB/s** (713.3 ns) | 2,693.7 MB/s | 797.9 MB/s | **4.49×** | **1.11×** *(with strict UTF-8)* |
| `numeric_array` | 21,520 | 655 MB/s | **1,513.2 MB/s** (12.96 µs) | 728.8 MB/s | 605.3 MB/s | **2.31×** | **2.08×** |
| `tagged_batch_first` | 1,371 | 997 MB/s | **3,216.8 MB/s** (372.4 ns) | 2,915.0 MB/s | — | **3.23×** | **1.10×** |
| `tagged_batch_late` | 1,368 | — | **3,214.1 MB/s** (372.7 ns) | — | — | — | **1.10×** |

### Preserved Contracts & Invariants

All speedups preserve our Sprint 0018 and Three Promises guarantees:
- **Zero/single exact allocation, zero resizes, zero remaps:** `0 / 0` on fixed shapes (`fixed_struct`), `1 / 0` on every dynamic single-decode workload, and `1,000 / 0` with **2.29× less retained memory** (`272.5 KiB` vs `lalinsky`'s `624.0 KiB`, and less than `std.json`'s `292.4 KiB`) on `slab_1000`.
- **Full correctness contracts:** strict RFC 8259 grammar, strict UTF-8 validation on both decode and encode (`error.InvalidText`), arbitrary-position union discriminators (`tagged_batch_late`), exact 0-based `diag.offset` + path diagnostics (leaving `diag` and its storage completely untouched on success and all `ResourceError`s), 1–64 bit signed/unsigned odd-width integers (`-0`, `minInt`), shortest round-trip `f32`/`f64` serialization (`error.NonFinite`), `max_depth = 64`, `probe_budget`, `max_items`, and comptime scratch bounds.

## Key Optimizations & Attributions

Our own core architecture provides the structural foundation — **single-block descending-alignment bucket layout** (`layout.zig`), **comptime type-graph analysis, quantized `Cell` workspaces, and `active_buckets: u7` specialization** (`meta.zig`, `workspace.zig`, `root.zig`), **zero-overhead `Cursor(track_diag)` specialization with leaf `diag.Frame` elision**, and the **1-pass exact-allocation text-only struct fast path** — combined with best-in-class techniques adapted from external references:

- **`lalinsky/json.zig`** (commit `443bd1c303d75700f769084d82de42628db3b7eb`, MIT):
  - Inline 1-byte `skipWs` (`ch > ' '`, extended with a 1-cycle `ws_mask_u64` inline single-byte whitespace skip for spaced/pretty JSON), combined `firstItem`/`nextItem` container loops, `tryToken` comptime word matching, predictive `next_field` key dispatch, and piggybacked `acc |= bytes` non-ASCII detection (`src/decode.zig:L324-L493`, `L762-L786`, `L1170-L1196`).
  - Direct-to-buffer `noalias w: *std.Io.Writer` inline `writeByte`/`writeAll` with cold `noinline writeAllSlow` drain fallback (`src/encode.zig:L351-L387`).
- **`fast_float` & Daniel Lemire** (`fast_float` commit `7b546290044a3ad1f44ca7a36f42356048cc4f57`, Apache-2.0/MIT; Lemire 2022 SWAR note; Zig 0.17.1 `std/fmt/parse_float/convert_eisel_lemire.zig`):
  - Single-pass RFC 8259 `scanInt` / `scanFloat` (`src/number.zig`) fusing SWAR 8/4-digit parsing (`ascii_number.h:L149-L200`, credit @aqrit / Daniel Lemire), branchless-sign Clinger fast path (`float_common.h:L677-L856`), inline 128-bit Eisel–Lemire conversion with 651-entry `pow5_table_128` (`decimal_to_binary.h:L20-L240`, `fast_table.h:L41-L693`), and cold `std.fmt.parseFloat` fallback for `> 19`-digit or midpoint edge cases.
- **Zmij & Schubfach** (Victor Zverovich `vitaut/zmij`, MIT; Junekey Jeon Dragonbox; Raffaello Giulietti Schubfach; James Anhalt SWAR 8-digit conversion; Kendall Willets / Alexandrescu / `{fmt}` `@clz` digit counting):
  - Two-tier shortest round-trip `f32`/`f64` formatter (`src/zmij.zig`) pairing a 1-`mulx` fast path over a comptime-generated `u1280` 5 KiB `pow10_hi` table with a cold exact 192-bit Schubfach `rop` fallback, parallel SSE2/AVX2 `pmulhuw` 16-digit conversion, and register-only bitwise `.` insertion.
- **Keiser–Lemire SIMD UTF-8 & `simdjson`** (John Keiser & Daniel Lemire 2020, `simdjson`/`simdutf`, Apache-2.0/MIT):
  - 32-byte AVX2 `vpshufb` Keiser–Lemire UTF-8 validator in `src/encode.zig` for non-ASCII string encoding while pure-ASCII strings prove valid UTF-8 for free via `high_or |= chunk`.
  - Fixed-width bounds-checked SIMD string stores (`simdjson` `stringparsing.h`, guarded by `dst.len - d >= width` with no caller padding required) in `src/cursor.zig`.
