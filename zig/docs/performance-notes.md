# Zig JSON Codec Performance Notes & Optimization Roadmap

Baseline recorded on Bob (`x86_64-linux`, Zig `0.17.1`, `-Doptimize=ReleaseFast`) via:

```sh
just zig-bench-compare
```

Or directly from `zig/`:

```sh
zig build bench-compare -Doptimize=ReleaseFast \
  -Dlalinsky=/path/to/lalinsky-json.zig/src/json.zig
```

## Baseline (`ours` vs `lalinsky/json.zig` vs `std.json`)

> **Note on `lalinsky/json.zig` version:** The baseline numbers below were recorded against the currently cached revision (`443bd1c303d75700f769084d82de42628db3b7eb`). `lalinsky/json.zig` tagged **v0.3** on 2026-12-16 — sync the token cache to v0.3 (or pass `LALINSKY_JSON_ZIG=/path/to/src/json.zig`) before starting the optimization pass so we benchmark against the latest release (`just zig-bench-compare` automatically picks the newest cached revision).

Warm `ArenaAllocator` reset between iterations (`tagged_batch_first` forces the union discriminator first so `lalinsky/json.zig` can decode it; `std.json` does not support flattened tagged unions):

| Workload | Bytes | Ours Decode | `lalinsky` Decode | `std.json` Decode | Ours Encode | `lalinsky` Encode | Allocs / Remaps (ours vs `lalinsky`) |
|---|---:|---:|---:|---:|---:|---:|---|
| `small_answer` | 106 | 349 MB/s | 657 MB/s | 468 MB/s | 733 MB/s | 2,209 MB/s | **1 / 0** vs 1 / 0 |
| `typical_report` | 470 | 362 MB/s | 608 MB/s | 358 MB/s | 856 MB/s | 3,678 MB/s | **1 / 0** vs 13 / 2 |
| `escaped_prose` | 2,790 | 570 MB/s | 733 MB/s | 540 MB/s | 673 MB/s | 2,733 MB/s | **1 / 0** vs 30 / 28 |
| `numeric_array` | 21,520 | 327 MB/s | 781 MB/s | 446 MB/s | 682 MB/s | 712 MB/s | **1 / 0** vs 5 / 11 |
| `tagged_batch_first` | 1,371 | 333 MB/s | 507 MB/s | — | 1,015 MB/s | 2,917 MB/s | **1 / 0** vs 24 / 24 |

What the current codec already wins on:
- **1 exact allocation, 0 resizes, 0 remaps** across all workloads (vs 5–30 allocs and 2–28 remaps in `lalinsky/json.zig`).
- **Late / arbitrary-position union discriminators**, exact 0-based byte offset + path diagnostics, strict RFC 8259 + UTF-8 + odd-width int validation, comptime scratch bounds, and JSON Schema generation.

## Next Optimization Steps (Ordered by ROI)

1. **`src/encode.zig` — close the 3×–4× encode gap (~60 LOC):**
   - Pre-encode struct field keys and union discriminators at comptime (`"\"field\":"` / `",\"field\":"`) so field headers emit via a single `writer.writeAll` instead of calling `writeValidatedJsonString` + `writeByte(':')` at runtime.
   - Fuse UTF-8 validation and escape scanning into one SIMD/SWAR pass in `writeJsonString` (currently scans every string twice: `std.unicode.utf8ValidateSlice` then a byte loop).
   - Format integers directly into a small stack buffer instead of going through `writer.print("{d}", ...)`.

2. **`src/number.zig` — close the 2.4× `numeric_array` decode gap:**
   - Currently Pass 2 scans every float **3 times** (`readNumberSlice` → `validateJsonNumber` → `std.fmt.parseFloat`) on top of Pass 1's SIMD comma count.
   - Fuse RFC 8259 number validation with a fast-path decimal mantissa + Eisel-Lemire converter directly from the cursor, falling back to `std.fmt.parseFloat` only for >19 significant digits or exact midpoint boundary cases.
   - Same single-scan fusion for `parseInt` directly from `Cursor` (no intermediate slice pass).

3. **`src/decode.zig` & `src/cursor.zig` — narrow the 1.3×–1.9× struct/small-object decode gap:**
   - In `bench.zig` / `bench_compare.zig` and caller code, use stack-fixed `C.Workspace` (`u8`/`u16` cells) when bounded instead of `ExpandableWorkspace(usize)`.
   - Fast-path `skipWhitespace` with 1-byte check before loop (`if (c.pos < c.input.len and c.input[c.pos] > ' ') return;`) so compact JSON skips whitespace in a single predicted branch.
   - Key dispatch: branch on decoded key length (`switch (key.len)`) or first-8-byte word switch before per-field linear loops on wide structs.
   - Optional future fast mode for arena-backed callers: single-pass string/slice decoding when the caller explicitly opts out of single-block packing, keeping 2-pass single-block mode as the default.

4. **Benchmark coverage additions:**
   - Add a **cold-arena / multi-object slab** benchmark (packing 1,000 decoded objects into one arena without resetting) to measure fragmentation and total RSS alongside warm-arena throughput.
   - Add a **100% ASCII unescaped prose** workload and a **fixed-struct 1-pass** workload (`decodeFixedRoot`, 0 allocations) to track the zero-alloc path separately.
