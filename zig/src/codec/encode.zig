//! High-throughput declaration-order JSON encoder with strict UTF-8, finiteness,
//! and depth (`diag.max_depth`) checks.
//!
//! Attributions & techniques:
//! - Direct-to-buffer `noalias w: *std.Io.Writer` inline `writeByte`/`writeAll`
//!   with cold `noinline writeAllSlow` drain fallback: adapted from
//!   `lalinsky/json.zig` commit `443bd1c3` (`src/encode.zig:L351-L387`).
//! - Comptime pre-escaped struct keys, union headers (fused with first required
//!   field key), and enum tags, eliminating runtime `first` flags once any
//!   required field (or union discriminator) has been emitted.
//! - Direct-to-buffer 2-digits-at-a-time (`digits2`) integer formatting with
//!   branchless `@clz` digit counting (Kendall Willets / Alexandrescu / `{fmt}`)
//!   and 32-bit vs 64-bit arithmetic specialization for 1..64-bit signed/unsigned
//!   integers (including `minInt` and odd widths like `i1`/`u1`).
//! - Single-pass SIMD speculative copy + escape scan (`32B` AVX2 on AVX2 targets,
//!   `16B` portable SIMD elsewhere) piggybacking `high_or |= chunk` for zero-cost
//!   pure-ASCII UTF-8 proof, with Keiser–Lemire SIMD UTF-8 validation
//!   (Keiser & Lemire 2020, `simdjson`/`simdutf`, Apache-2.0/MIT) when non-ASCII
//!   bytes are present.
//! - Shortest round-trip `f32`/`f64` serialization directly into `w.buffer` via
//!   `zmij.zig` (Schubfach / Zmij).

const std = @import("std");
const builtin = @import("builtin");
const diag = @import("diag.zig");
const meta = @import("meta.zig");
const zmij = @import("zmij.zig");

const EncodeError = diag.EncodeError;
const WriterError = std.Io.Writer.Error;

const has_avx2 = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
const has_ssse3 = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .ssse3);
const has_neon = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .neon);
const vec_len: usize = if (has_avx2) 32 else 16;

pub fn encode(comptime T: type, noalias writer: *std.Io.Writer, value: T) EncodeError!void {
    return encodeWithMode(T, true, writer, value);
}

pub fn encodeWithMode(comptime T: type, comptime validate_utf8: bool, noalias writer: *std.Io.Writer, value: T) EncodeError!void {
    if (comptime @typeInfo(T) == .@"struct") {
        return encodeStruct(T, validate_utf8, writer, &value, 0);
    }
    try encodeValue(T, validate_utf8, writer, value, 0);
}

pub fn writeJsonString(noalias writer: *std.Io.Writer, s: []const u8) EncodeError!void {
    try writeString(true, writer, s);
}

pub fn writeValidatedJsonString(noalias writer: *std.Io.Writer, s: []const u8) WriterError!void {
    try writeString(false, writer, s);
}

// ============================================================================
// Direct-to-buffer writer helpers (adapted from lalinsky/json.zig 443bd1c3
// src/encode.zig:L351-L387)
// ============================================================================

inline fn writeByte(noalias w: *std.Io.Writer, byte: u8) WriterError!void {
    if (w.end < w.buffer.len) {
        @branchHint(.likely);
        w.buffer[w.end] = byte;
        w.end += 1;
        return;
    }
    return writeAllSlow(w, &.{byte});
}

inline fn writeAll(noalias w: *std.Io.Writer, bytes: []const u8) WriterError!void {
    if (w.buffer.len - w.end >= bytes.len) {
        @branchHint(.likely);
        @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
        w.end += bytes.len;
        return;
    }
    return writeAllSlow(w, bytes);
}

noinline fn writeAllSlow(w: *std.Io.Writer, bytes: []const u8) WriterError!void {
    @branchHint(.cold);
    return w.writeAll(bytes);
}

// ============================================================================
// Integer formatting (1..64-bit signed & unsigned, branchless @clz countDigits)
// ============================================================================

const digits2: [200]u8 = blk: {
    var t: [200]u8 = undefined;
    for (0..100) |n| {
        t[n * 2] = '0' + @as(u8, @intCast(n / 10));
        t[n * 2 + 1] = '0' + @as(u8, @intCast(n % 10));
    }
    break :blk t;
};

const pow10_u64 = [_]u64{
    1,
    10,
    100,
    1_000,
    10_000,
    100_000,
    1_000_000,
    10_000_000,
    100_000_000,
    1_000_000_000,
    10_000_000_000,
    100_000_000_000,
    1_000_000_000_000,
    10_000_000_000_000,
    100_000_000_000_000,
    1_000_000_000_000_000,
    10_000_000_000_000_000,
    100_000_000_000_000_000,
    1_000_000_000_000_000_000,
    10_000_000_000_000_000_000,
};

comptime {
    // Verify `(msb * 1233) >> 12 == floor(log10(2^msb))` for all msb in 0..63.
    var p: u64 = 1;
    var expected_t: usize = 0;
    for (0..64) |msb| {
        while (expected_t + 1 < pow10_u64.len and p >= pow10_u64[expected_t + 1]) {
            expected_t += 1;
        }
        std.debug.assert(((msb * 1233) >> 12) == expected_t);
        if (msb < 63) p <<= 1;
    }
}

inline fn countDigits32(x: u32) usize {
    const msb: usize = 31 - @as(usize, @clz(x | 1));
    const t: usize = (msb * 1233) >> 12;
    return t + 1 + @intFromBool(@as(u64, x) >= pow10_u64[t + 1]);
}

inline fn countDigits64(x: u64) usize {
    const msb: usize = 63 - @as(usize, @clz(x | 1));
    const t: usize = (msb * 1233) >> 12;
    return t + 1 + @intFromBool(x >= pow10_u64[t + 1]);
}

fn maxIntBytes(comptime T: type) usize {
    const info = @typeInfo(T).int;
    const max_abs: u64 = @max(@as(u64, @abs(std.math.minInt(T))), @as(u64, @abs(std.math.maxInt(T))));
    var n: usize = 1;
    var v = max_abs;
    while (v >= 10) : (v /= 10) n += 1;
    return n + @intFromBool(info.signedness == .signed);
}

/// Format any 1..64-bit signed or unsigned integer directly into `dst`.
/// Caller guarantees `dst` has at least `maxIntBytes(T)` writable bytes.
inline fn formatIntUnchecked(comptime T: type, dst: [*]u8, value: T) usize {
    const info = @typeInfo(T).int;
    var pos: usize = 0;

    if (comptime info.bits <= 8) {
        const x: u32 = if (comptime info.signedness == .signed) blk: {
            if (value < 0) {
                dst[0] = '-';
                pos = 1;
            }
            break :blk @abs(value);
        } else value;

        if (x < 10) {
            dst[pos] = '0' + @as(u8, @intCast(x));
            return pos + 1;
        }
        if (x < 100) {
            dst[pos..][0..2].* = digits2[x * 2 ..][0..2].*;
            return pos + 2;
        }
        // 100..255
        const h: u32 = @as(u32, @intFromBool(x >= 200)) + 1;
        const rem = x - h * 100;
        dst[pos] = '0' + @as(u8, @intCast(h));
        dst[pos + 1 ..][0..2].* = digits2[rem * 2 ..][0..2].*;
        return pos + 3;
    }

    if (comptime info.bits <= 32) {
        var x: u32 = if (comptime info.signedness == .signed) blk: {
            if (value < 0) {
                dst[0] = '-';
                pos = 1;
            }
            break :blk @abs(value);
        } else value;

        if (x < 10) {
            dst[pos] = '0' + @as(u8, @intCast(x));
            return pos + 1;
        }
        if (x < 100) {
            dst[pos..][0..2].* = digits2[x * 2 ..][0..2].*;
            return pos + 2;
        }
        if (x < 10_000) {
            const hi = (x * 5243) >> 19; // x / 100 (exact for x < 10000)
            const lo = x - hi * 100;
            if (hi < 10) {
                dst[pos] = '0' + @as(u8, @intCast(hi));
                dst[pos + 1 ..][0..2].* = digits2[lo * 2 ..][0..2].*;
                return pos + 3;
            }
            dst[pos..][0..2].* = digits2[hi * 2 ..][0..2].*;
            dst[pos + 2 ..][0..2].* = digits2[lo * 2 ..][0..2].*;
            return pos + 4;
        }
        // Fast loop-free 9..10-digit path using Zmij 8-digit SWAR (common for random u32/i32).
        if (comptime info.bits >= 27) {
            if (x >= 100_000_000) {
                const hi: u32 = @intCast((@as(u64, x) * 1441151881) >> 57); // x / 100_000_000
                const lo: u32 = x - hi * 100_000_000;
                const lo_ascii = zmij.swar8Digits(lo);
                if (hi < 10) {
                    dst[pos] = '0' + @as(u8, @intCast(hi));
                    dst[pos + 1 ..][0..8].* = @bitCast(std.mem.nativeToLittle(u64, lo_ascii));
                    return pos + 9;
                }
                dst[pos..][0..2].* = digits2[hi * 2 ..][0..2].*;
                dst[pos + 2 ..][0..8].* = @bitCast(std.mem.nativeToLittle(u64, lo_ascii));
                return pos + 10;
            }
        }

        const n = countDigits32(x);
        const total = pos + n;
        var i = total;
        while (x >= 100) {
            const q = x / 100;
            const r = x - q * 100;
            x = q;
            i -= 2;
            dst[i..][0..2].* = digits2[r * 2 ..][0..2].*;
        }
        if (x < 10) {
            dst[i - 1] = '0' + @as(u8, @intCast(x));
        } else {
            dst[i - 2 ..][0..2].* = digits2[x * 2 ..][0..2].*;
        }
        return total;
    }

    var x: u64 = if (comptime info.signedness == .signed) blk: {
        if (value < 0) {
            dst[0] = '-';
            pos = 1;
        }
        break :blk @abs(value);
    } else value;

    if (x < 10) {
        dst[pos] = '0' + @as(u8, @intCast(x));
        return pos + 1;
    }
    if (x < 100) {
        dst[pos..][0..2].* = digits2[x * 2 ..][0..2].*;
        return pos + 2;
    }

    const n = countDigits64(x);
    const total = pos + n;
    var i = total;
    while (x >= 100) {
        const q = x / 100;
        const r: usize = @intCast(x - q * 100);
        x = q;
        i -= 2;
        dst[i..][0..2].* = digits2[r * 2 ..][0..2].*;
    }
    if (x < 10) {
        dst[i - 1] = '0' + @as(u8, @intCast(x));
    } else {
        const r: usize = @intCast(x);
        dst[i - 2 ..][0..2].* = digits2[r * 2 ..][0..2].*;
    }
    return total;
}

inline fn writeInt(comptime T: type, noalias w: *std.Io.Writer, value: T) WriterError!void {
    const max_len = comptime maxIntBytes(T);
    if (w.buffer.len - w.end >= max_len) {
        @branchHint(.likely);
        w.end += formatIntUnchecked(T, w.buffer.ptr + w.end, value);
        return;
    }
    var tmp: [max_len]u8 = undefined;
    const n = formatIntUnchecked(T, &tmp, value);
    return writeAllSlow(w, tmp[0..n]);
}

// ============================================================================
// Float formatting (via zmij.zig directly into w.buffer)
// ============================================================================

inline fn writeFloat(comptime T: type, noalias w: *std.Io.Writer, value: T) EncodeError!void {
    if (!std.math.isFinite(value)) return error.NonFinite;
    if (w.buffer.len - w.end >= zmij.min_buf_len) {
        @branchHint(.likely);
        w.end += zmij.formatFinite(T, w.buffer.ptr + w.end, value);
        return;
    }
    var tmp: [zmij.min_buf_len]u8 = undefined;
    const n = zmij.formatFinite(T, &tmp, value);
    return writeAllSlow(w, tmp[0..n]);
}

// ============================================================================
// SIMD UTF-8 validation (Keiser & Lemire 2020, simdjson / simdutf, Apache-2.0)
// ============================================================================

const kl_too_short: u8 = 1 << 0;
const kl_too_long: u8 = 1 << 1;
const kl_overlong_3: u8 = 1 << 2;
const kl_too_large: u8 = 1 << 3;
const kl_surrogate: u8 = 1 << 4;
const kl_overlong_2: u8 = 1 << 5;
const kl_overlong_4: u8 = 1 << 6;
const kl_two_conts: u8 = 1 << 7;
const kl_carry: u8 = kl_too_long | kl_two_conts | kl_too_short;

const kl_b1_hi_16: [16]u8 = .{
    kl_too_long,                  kl_too_long,  kl_too_long,                                 kl_too_long,
    kl_too_long,                  kl_too_long,  kl_too_long,                                 kl_too_long,
    kl_two_conts,                 kl_two_conts, kl_two_conts,                                kl_two_conts,
    kl_too_short | kl_overlong_2, kl_too_short, kl_too_short | kl_overlong_3 | kl_surrogate, kl_too_short | kl_overlong_4 | kl_too_large,
};

const kl_b1_lo_16: [16]u8 = .{
    kl_carry | kl_overlong_2 | kl_overlong_3 | kl_overlong_4,
    kl_carry | kl_overlong_2,
    kl_carry,
    kl_carry,
    kl_carry | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_surrogate | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
    kl_carry | kl_overlong_4 | kl_too_large,
};

const kl_b2_hi_16: [16]u8 = .{
    kl_too_short,                                                               kl_too_short,                                                              kl_too_short,                                                             kl_too_short,
    kl_too_short,                                                               kl_too_short,                                                              kl_too_short,                                                             kl_too_short,
    kl_too_long | kl_overlong_2 | kl_two_conts | kl_overlong_3 | kl_overlong_4, kl_too_long | kl_overlong_2 | kl_two_conts | kl_overlong_3 | kl_too_large, kl_too_long | kl_overlong_2 | kl_two_conts | kl_surrogate | kl_too_large, kl_too_long | kl_overlong_2 | kl_two_conts | kl_surrogate | kl_too_large,
    kl_too_short,                                                               kl_too_short,                                                              kl_too_short,                                                             kl_too_short,
};

inline fn vpshufb32(table: @Vector(32, u8), idx: @Vector(32, u8)) @Vector(32, u8) {
    return asm ("vpshufb %[idx], %[tbl], %[ret]"
        : [ret] "=x" (-> @Vector(32, u8)),
        : [tbl] "x" (table),
          [idx] "x" (idx),
    );
}

inline fn pshufb16(table: @Vector(16, u8), idx: @Vector(16, u8)) @Vector(16, u8) {
    if (comptime has_ssse3) {
        return asm ("pshufb %[idx], %[ret]"
            : [ret] "=x" (-> @Vector(16, u8)),
            : [tbl] "0" (table),
              [idx] "x" (idx),
        );
    } else if (comptime has_neon) {
        return asm ("tbl %[ret].16b, {%[tbl].16b}, %[idx].16b"
            : [ret] "=w" (-> @Vector(16, u8)),
            : [tbl] "w" (table),
              [idx] "w" (idx),
        );
    } else {
        unreachable;
    }
}

inline fn klStepAvx2Prevs(
    prev1: @Vector(32, u8),
    prev2: @Vector(32, u8),
    prev3: @Vector(32, u8),
    cur: @Vector(32, u8),
) @Vector(32, u8) {
    const V32 = @Vector(32, u8);
    const tbl_b1_hi: V32 = kl_b1_hi_16 ++ kl_b1_hi_16;
    const tbl_b1_lo: V32 = kl_b1_lo_16 ++ kl_b1_lo_16;
    const tbl_b2_hi: V32 = kl_b2_hi_16 ++ kl_b2_hi_16;

    const shift4: @Vector(32, u3) = @splat(4);
    const lo_mask: V32 = @splat(0x0f);
    const b1_hi = vpshufb32(tbl_b1_hi, prev1 >> shift4);
    const b1_lo = vpshufb32(tbl_b1_lo, prev1 & lo_mask);
    const b2_hi = vpshufb32(tbl_b2_hi, cur >> shift4);
    const special = b1_hi & b1_lo & b2_hi;

    const is_3_4 = (prev2 -| @as(V32, @splat(0xdf))) | (prev3 -| @as(V32, @splat(0xef)));
    const must23: V32 = @select(u8, is_3_4 > @as(V32, @splat(0)), @as(V32, @splat(kl_two_conts)), @as(V32, @splat(0)));
    return special ^ must23;
}

inline fn klStep16LookupPrevs(
    prev1: @Vector(16, u8),
    prev2: @Vector(16, u8),
    prev3: @Vector(16, u8),
    cur: @Vector(16, u8),
) @Vector(16, u8) {
    const V16 = @Vector(16, u8);
    const tbl_b1_hi: V16 = kl_b1_hi_16;
    const tbl_b1_lo: V16 = kl_b1_lo_16;
    const tbl_b2_hi: V16 = kl_b2_hi_16;

    const shift4: @Vector(16, u3) = @splat(4);
    const lo_mask: V16 = @splat(0x0f);
    const b1_hi = pshufb16(tbl_b1_hi, prev1 >> shift4);
    const b1_lo = pshufb16(tbl_b1_lo, prev1 & lo_mask);
    const b2_hi = pshufb16(tbl_b2_hi, cur >> shift4);
    const special = b1_hi & b1_lo & b2_hi;

    const is_3_4 = (prev2 -| @as(V16, @splat(0xdf))) | (prev3 -| @as(V16, @splat(0xef)));
    const must23: V16 = @select(u8, is_3_4 > @as(V16, @splat(0)), @as(V16, @splat(kl_two_conts)), @as(V16, @splat(0)));
    return special ^ must23;
}

/// Pure portable 16-byte SIMD RFC 3629 UTF-8 step (SSE2-friendly: uses only
/// saturating unsigned sub, signed byte compare, equality, and bitwise ops —
/// zero `pshufb` / SSSE3 required).
inline fn klStep16PortablePrevs(
    prev1: @Vector(16, u8),
    prev2: @Vector(16, u8),
    prev3: @Vector(16, u8),
    cur: @Vector(16, u8),
) @Vector(16, u8) {
    const V16 = @Vector(16, u8);
    const I16 = @Vector(16, i8);
    const zero: V16 = @splat(0);
    const cur_s: I16 = @bitCast(cur);

    // Rule 1: Forbidden byte values 0xC0, 0xC1, and 0xF5..0xFF.
    const bad_c0c1 = (cur & @as(V16, @splat(0xfe))) == @as(V16, @splat(0xc0));
    const bad_f5ff_u8 = cur -| @as(V16, @splat(0xf4));

    // Rule 2: Exact continuation position check (too short, too long, stray
    // continuation, two continuations, and overlapping lead bytes).
    const expected_cont_u8 = (prev1 -| @as(V16, @splat(0xbf))) |
        (prev2 -| @as(V16, @splat(0xdf))) |
        (prev3 -| @as(V16, @splat(0xef)));
    const expected_zero = expected_cont_u8 == zero;
    const is_cont = cur_s < @as(I16, @splat(-64));
    const cont_err = expected_zero == is_cont;

    // Rule 3: Special 2nd-byte range bounds for E0 (overlong 3B), ED (surrogates),
    // F0 (overlong 4B), and F4 (> U+10FFFF). Signed i8 maps 0x80..0x8F -> -128..-113,
    // 0x90..0x9F -> -112..-97, 0xA0..0xBF -> -96..-65.
    // XOR-select trick: `0xed ^ 0x0d == 0xe0` and `0xf4 ^ 0x04 == 0xf0`, turning
    // four lead-byte compares into two `pcmpeqb`s and reusing the `0xf4` constant.
    const lt_a0_diff: V16 = @select(u8, cur_s < @as(I16, @splat(-96)), @as(V16, @splat(0x0d)), zero);
    const lt_90_diff: V16 = @select(u8, cur_s < @as(I16, @splat(-112)), @as(V16, @splat(0x04)), zero);
    const target_e = @as(V16, @splat(0xed)) ^ lt_a0_diff;
    const target_f = @as(V16, @splat(0xf4)) ^ lt_90_diff;
    const special_err = (prev1 == target_e) | (prev1 == target_f);

    const bool_err = bad_c0c1 | cont_err | special_err;
    const err_mask: V16 = @select(u8, bool_err, @as(V16, @splat(0xff)), zero);
    return err_mask | bad_f5ff_u8;
}

inline fn klStepPrevs(
    prev1: @Vector(vec_len, u8),
    prev2: @Vector(vec_len, u8),
    prev3: @Vector(vec_len, u8),
    cur: @Vector(vec_len, u8),
) @Vector(vec_len, u8) {
    if (comptime has_avx2) return klStepAvx2Prevs(prev1, prev2, prev3, cur);
    if (comptime has_ssse3 or has_neon) return klStep16LookupPrevs(prev1, prev2, prev3, cur);
    return klStep16PortablePrevs(prev1, prev2, prev3, cur);
}

inline fn klStepFirst(cur: @Vector(vec_len, u8)) @Vector(vec_len, u8) {
    const V = @Vector(vec_len, u8);
    const zero: V = @splat(0);
    const prev1 = @shuffle(u8, zero, cur, blk: {
        var m: [vec_len]i32 = undefined;
        m[0] = 0;
        for (1..vec_len) |j| m[j] = ~@as(i32, @intCast(j - 1));
        break :blk m;
    });
    const prev2 = @shuffle(u8, zero, cur, blk: {
        var m: [vec_len]i32 = undefined;
        m[0] = 0;
        m[1] = 0;
        for (2..vec_len) |j| m[j] = ~@as(i32, @intCast(j - 2));
        break :blk m;
    });
    const prev3 = @shuffle(u8, zero, cur, blk: {
        var m: [vec_len]i32 = undefined;
        m[0] = 0;
        m[1] = 0;
        m[2] = 0;
        for (3..vec_len) |j| m[j] = ~@as(i32, @intCast(j - 3));
        break :blk m;
    });
    return klStepPrevs(prev1, prev2, prev3, cur);
}

/// Strictly validate UTF-8 across the entire slice `s`.
/// Uses 32-byte AVX2 Keiser–Lemire on AVX2 targets, 16-byte SSSE3/NEON
/// Keiser–Lemire when hardware byte-shuffle lookup is available, and 16-byte
/// portable SSE2 SIMD range validation elsewhere.
/// Peels block 0 so all subsequent blocks load `prev1/prev2/prev3` directly
/// from `s[i-1..]` / `s[i-2..]` / `s[i-3..]` with zero cross-lane shuffles.
noinline fn validateUtf8(s: []const u8) bool {
    const V = @Vector(vec_len, u8);
    const zero: V = @splat(0);

    if (s.len < vec_len) {
        if (s.len == 0) return true;
        var tail_buf: [vec_len + 3]u8 = @splat(0);
        @memcpy(tail_buf[3..][0..s.len], s);
        const tail_cur: V = tail_buf[3..][0..vec_len].*;
        if (isAscii(vec_len, tail_cur)) return true;
        const err = klStepPrevs(
            tail_buf[2..][0..vec_len].*,
            tail_buf[1..][0..vec_len].*,
            tail_buf[0..][0..vec_len].*,
            tail_cur,
        );
        return vectorMask(vec_len, err != zero) == 0;
    }

    var err_acc: V = zero;
    const cur0: V = s[0..vec_len].*;
    var prev_ascii = isAscii(vec_len, cur0);
    if (!prev_ascii) {
        err_acc = klStepFirst(cur0);
    }

    var i: usize = vec_len;
    while (i + vec_len <= s.len) : (i += vec_len) {
        const cur: V = s[i..][0..vec_len].*;
        if (comptime has_neon) {
            // A leading ASCII byte may still interrupt a sequence from the
            // previous vector. Only skip validation if both are ASCII.
            const ascii = isAscii(vec_len, cur);
            const skip = ascii and prev_ascii;
            prev_ascii = ascii;
            if (skip) continue;
        } else if (isAscii(vec_len, cur)) {
            if (prev_ascii) {
                @branchHint(.likely);
                continue;
            }
            err_acc |= klStepPrevs(
                s[i - 1 ..][0..vec_len].*,
                s[i - 2 ..][0..vec_len].*,
                s[i - 3 ..][0..vec_len].*,
                cur,
            );
            prev_ascii = true;
            continue;
        } else {
            prev_ascii = false;
        }
        err_acc |= klStepPrevs(
            s[i - 1 ..][0..vec_len].*,
            s[i - 2 ..][0..vec_len].*,
            s[i - 3 ..][0..vec_len].*,
            cur,
        );
    }

    const rem = s.len - i;
    if (rem > 0) {
        // Zero-pad the remaining 1..(vec_len - 1) bytes with 3-byte overlap from `s[i-3..i]`.
        // Any truncated 2/3/4-byte sequence at the end is immediately caught
        // against the trailing 0x00 ASCII byte at index `3 + rem`.
        var tail_buf: [vec_len + 3]u8 = @splat(0);
        tail_buf[0..3].* = s[i - 3 ..][0..3].*;
        @memcpy(tail_buf[3..][0..rem], s[i..]);
        const tail_cur: V = tail_buf[3..][0..vec_len].*;
        if (!prev_ascii or !isAscii(vec_len, tail_cur)) {
            err_acc |= klStepPrevs(
                tail_buf[2..][0..vec_len].*,
                tail_buf[1..][0..vec_len].*,
                tail_buf[0..][0..vec_len].*,
                tail_cur,
            );
        }
    } else if (!prev_ascii) {
        // Exact multiple of vec_len: check for incomplete sequence straddling EOF.
        if (s[s.len - 1] >= 0xc0 or s[s.len - 2] >= 0xe0 or s[s.len - 3] >= 0xf0) return false;
    }

    return vectorMask(vec_len, err_acc != zero) == 0;
}

// ============================================================================
// Single-pass SIMD JSON string escaping + UTF-8 validation
// ============================================================================

inline fn vectorMask(comptime n: usize, v: @Vector(n, bool)) @Int(.unsigned, n) {
    const Mask = @Int(.unsigned, n);
    const reversed = comptime @as(Mask, @bitCast(std.simd.iota(u8, n) == @as(@Vector(n, u8), @splat(0)))) != 1;
    const mask: Mask = @bitCast(v);
    return if (reversed) @bitReverse(mask) else mask;
}

/// NEON can test the maximum byte directly. Keep the movemask on x86.
inline fn isAscii(comptime n: usize, v: @Vector(n, u8)) bool {
    if (comptime has_neon) return @reduce(.Max, v) < 0x80;
    const signed: @Vector(n, i8) = @bitCast(v);
    return vectorMask(n, signed < @as(@Vector(n, i8), @splat(0))) == 0;
}

/// Escape / classification lookup table:
/// - 0: printable ASCII not needing escaping (`0x20..0x7f` except `"` and `\`)
/// - 1: non-ASCII byte (`0x80..0xff`) requiring UTF-8 validation when `validate_utf8` is true
/// - 2: control char needing 6-byte `\u00xx` escape
/// - 'b','f','n','r','t','"','\\': 2-byte escape `\` + byte (all >= 34, i.e. >= 2)
///
/// Crucially, bitwise-ORing `escape_kind[c]` across a short string gives:
/// - `acc == 0` => 100% plain unescaped ASCII (valid UTF-8 for free, direct memcpy!)
/// - `acc == 1` => unescaped non-ASCII (validate UTF-8, direct memcpy!)
/// - `acc >= 2` => contains at least one escape character.
const escape_kind: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..0x20) |c| t[c] = 2;
    for (0x80..256) |c| t[c] = 1;
    t['"'] = '"';
    t['\\'] = '\\';
    t[0x08] = 'b';
    t[0x0c] = 'f';
    t['\n'] = 'n';
    t['\r'] = 'r';
    t['\t'] = 't';
    break :blk t;
};

inline fn writeControlHex(dst: [*]u8, c: u8) void {
    const hex = "0123456789abcdef";
    dst[0..6].* = .{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
}

/// Fast scalar UTF-8 validator for short strings (<= 16 bytes), avoiding AVX2
/// stack-buffer setup on short multilingual labels like `"café"`, `"río"`, `"🚲"`.
fn validateUtf8Short(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const c0 = s[i];
        if (c0 < 0x80) {
            i += 1;
            continue;
        }
        if (c0 <= 0xdf) {
            if (c0 < 0xc2 or i + 1 >= s.len) return false;
            if ((s[i + 1] & 0xc0) != 0x80) return false;
            i += 2;
        } else if (c0 <= 0xef) {
            if (i + 2 >= s.len) return false;
            const c1 = s[i + 1];
            const c2 = s[i + 2];
            if ((c1 & 0xc0) != 0x80 or (c2 & 0xc0) != 0x80) return false;
            if ((c0 == 0xe0 and c1 < 0xa0) or (c0 == 0xed and c1 >= 0xa0)) return false;
            i += 3;
        } else {
            if (c0 > 0xf4 or i + 3 >= s.len) return false;
            const c1 = s[i + 1];
            const c2 = s[i + 2];
            const c3 = s[i + 3];
            if ((c1 & 0xc0) != 0x80 or (c2 & 0xc0) != 0x80 or (c3 & 0xc0) != 0x80) return false;
            if ((c0 == 0xf0 and c1 < 0x90) or (c0 == 0xf4 and c1 >= 0x90)) return false;
            i += 4;
        }
    }
    return true;
}

noinline fn writeStringShortEscaped(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8) (if (validate_utf8) EncodeError else WriterError)!void {
    @branchHint(.cold);
    if (comptime validate_utf8) {
        if (!validateUtf8Short(s)) return error.InvalidText;
    }
    const avail = w.buffer.len - w.end;
    if (avail < s.len * 6 + 2) return writeStringSlow(false, w, s);
    const dst = w.buffer.ptr + w.end;
    dst[0] = '"';
    var d: usize = 1;
    for (s) |c| {
        const ek = escape_kind[c];
        if (ek <= 1) {
            dst[d] = c;
            d += 1;
        } else if (ek != 2) {
            dst[d] = '\\';
            dst[d + 1] = ek;
            d += 2;
        } else {
            writeControlHex(dst + d, c);
            d += 6;
        }
    }
    dst[d] = '"';
    w.end += d + 1;
}

noinline fn writeStringShortSlow(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8) (if (validate_utf8) EncodeError else WriterError)!void {
    @branchHint(.cold);
    var acc: u8 = 0;
    for (s) |c| acc |= escape_kind[c];
    if (acc <= 1) {
        if (comptime validate_utf8) {
            if (acc != 0 and !validateUtf8Short(s)) return error.InvalidText;
        }
        return writeQuotedRawSlow(w, s);
    }
    return writeStringShortEscaped(validate_utf8, w, s);
}

inline fn writeKeyedString(
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    comptime prefix: []const u8,
    s: []const u8,
    comptime suffix: []const u8,
) (if (validate_utf8) EncodeError else WriterError)!void {
    // Ultra-compact inline fast path for short strings (<= 16 bytes):
    // single-pass speculative copy into w.buffer while OR-reducing escape_kind[c].
    // Proves unescaped ASCII (acc == 0) or unescaped UTF-8 (acc == 1) with zero
    // per-byte branches and zero second pass / variable-length memcpy!
    if (s.len <= 16) {
        const total = prefix.len + s.len + 2 + suffix.len;
        if (w.buffer.len - w.end >= total) {
            @branchHint(.likely);
            const dst = w.buffer.ptr + w.end;
            if (comptime prefix.len > 0) {
                dst[0..prefix.len].* = prefix.*;
            }
            dst[prefix.len] = '"';
            const body = dst + prefix.len + 1;
            var acc: u8 = 0;
            for (s, 0..) |c, idx| {
                acc |= escape_kind[c];
                body[idx] = c;
            }
            if (comptime validate_utf8) {
                if (acc == 0) {
                    @branchHint(.likely);
                    body[s.len] = '"';
                    if (comptime suffix.len > 0) {
                        body[s.len + 1 ..][0..suffix.len].* = suffix.*;
                    }
                    w.end += total;
                    return;
                }
                if (acc == 1) {
                    if (!validateUtf8Short(s)) return error.InvalidText;
                    body[s.len] = '"';
                    if (comptime suffix.len > 0) {
                        body[s.len + 1 ..][0..suffix.len].* = suffix.*;
                    }
                    w.end += total;
                    return;
                }
            } else {
                if (acc <= 1) {
                    @branchHint(.likely);
                    body[s.len] = '"';
                    if (comptime suffix.len > 0) {
                        body[s.len + 1 ..][0..suffix.len].* = suffix.*;
                    }
                    w.end += total;
                    return;
                }
            }
            if (comptime prefix.len > 0) {
                w.end += prefix.len;
            }
            try writeStringShortEscaped(validate_utf8, w, s);
            if (comptime suffix.len > 0) {
                try writeAll(w, suffix);
            }
            return;
        }
        if (comptime prefix.len > 0) {
            try writeAllOrValidate(validate_utf8, w, s, prefix);
        }
        try writeStringShortSlow(validate_utf8, w, s);
        if (comptime suffix.len > 0) {
            try writeAll(w, suffix);
        }
        return;
    }

    if (comptime prefix.len > 0) {
        try writeAllOrValidate(validate_utf8, w, s, prefix);
    }
    try writeStringLong(validate_utf8, w, s);
    if (comptime suffix.len > 0) {
        try writeAll(w, suffix);
    }
}

inline fn writeString(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8) (if (validate_utf8) EncodeError else WriterError)!void {
    return writeKeyedString(validate_utf8, w, "", s, "");
}

/// Fused single-pass SIMD copy + escape + Keiser-Lemire UTF-8 validation for
/// Fast branchless-tier inline copy for short slices (`<= 32` bytes),
/// avoiding out-of-line `memcpyFast` calls and byte-by-byte scalar loops.
inline fn copySmall32(dst: [*]u8, src: []const u8) void {
    const n = src.len;
    if (n >= 16) {
        dst[0..16].* = src[0..16].*;
        dst[n - 16 ..][0..16].* = src[n - 16 ..][0..16].*;
    } else if (n >= 8) {
        dst[0..8].* = src[0..8].*;
        dst[n - 8 ..][0..8].* = src[n - 8 ..][0..8].*;
    } else if (n >= 4) {
        dst[0..4].* = src[0..4].*;
        dst[n - 4 ..][0..4].* = src[n - 4 ..][0..4].*;
    } else if (n >= 2) {
        dst[0..2].* = src[0..2].*;
        dst[n - 1] = src[n - 1];
    } else if (n == 1) {
        dst[0] = src[0];
    }
}

/// Fused single-pass SIMD copy + escape + Keiser-Lemire UTF-8 validation for
/// `writeStringLong` once the first non-ASCII byte is encountered.
/// Marked `inline` so UTF-8 prose pays zero secondary prologue/stack-realign/
/// constant-reload overhead inside `writeStringLong`.
inline fn writeStringLongUtf8(
    noalias w: *std.Io.Writer,
    s: []const u8,
    dst: [*]u8,
    start_d: usize,
    start_i: usize,
    start_slack: usize,
    first_chunk: @Vector(vec_len, u8),
    first_esc_hits: @Int(.unsigned, vec_len),
) EncodeError!void {
    const V = @Vector(vec_len, u8);
    const quote: V = @splat('"');
    const backslash: V = @splat('\\');
    const space: V = @splat(0x20);
    const zero: V = @splat(0);

    var d = start_d;
    var i = start_i;
    var slack = start_slack;

    // Validate first non-ASCII chunk (s[0..start_i] is pure ASCII).
    var err_acc: V = if (start_i < 3)
        klStepFirst(first_chunk)
    else
        klStepPrevs(
            s[start_i - 1 ..][0..vec_len].*,
            s[start_i - 2 ..][0..vec_len].*,
            s[start_i - 3 ..][0..vec_len].*,
            first_chunk,
        );
    var prev_ascii = false;

    // Process escapes (if any) in `first_chunk`, advancing `i` by `vec_len`.
    if (first_esc_hits == 0) {
        @branchHint(.likely);
        d += vec_len;
        i += vec_len;
    } else {
        var rem_hits = first_esc_hits;
        const k0: usize = @ctz(rem_hits);
        d += k0;
        var prev_end: usize = k0;
        while (true) {
            const c = s[i + prev_end];
            const ek = escape_kind[c];
            if (ek != 2) {
                if (slack < 1) {
                    @branchHint(.unlikely);
                    return writeStringSlow(true, w, s);
                }
                slack -= 1;
                dst[d] = '\\';
                dst[d + 1] = ek;
                d += 2;
            } else {
                if (slack < 5) {
                    @branchHint(.unlikely);
                    return writeStringSlow(true, w, s);
                }
                slack -= 5;
                writeControlHex(dst + d, c);
                d += 6;
            }
            prev_end += 1;
            rem_hits &= rem_hits - 1;
            if (rem_hits == 0) break;
            const next_k: usize = @ctz(rem_hits);
            const gap = next_k - prev_end;
            if (gap > 0) {
                if (i + prev_end + vec_len <= s.len) {
                    dst[d..][0..vec_len].* = s[i + prev_end ..][0..vec_len].*;
                } else {
                    copySmall32(dst + d, s[i + prev_end ..][0..gap]);
                }
                d += gap;
            }
            prev_end = next_k;
        }
        const tail_gap = vec_len - prev_end;
        if (tail_gap > 0) {
            if (i + prev_end + vec_len <= s.len) {
                dst[d..][0..vec_len].* = s[i + prev_end ..][0..vec_len].*;
            } else {
                copySmall32(dst + d, s[i + prev_end ..][0..tail_gap]);
            }
            d += tail_gap;
        }
        i += vec_len;
    }

    // Fused main loop: ONE pass copies, escapes, and validates UTF-8.
    while (i + vec_len <= s.len) {
        const chunk: V = s[i..][0..vec_len].*;
        dst[d..][0..vec_len].* = chunk;

        const cur_ascii = isAscii(vec_len, chunk);
        if (!cur_ascii or !prev_ascii) {
            @branchHint(.likely);
            err_acc |= klStepPrevs(
                s[i - 1 ..][0..vec_len].*,
                s[i - 2 ..][0..vec_len].*,
                s[i - 3 ..][0..vec_len].*,
                chunk,
            );
        }
        prev_ascii = cur_ascii;

        const esc_hits = vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk < space));
        if (esc_hits == 0) {
            @branchHint(.likely);
            d += vec_len;
            i += vec_len;
            continue;
        }

        var rem_hits = esc_hits;
        const k0: usize = @ctz(rem_hits);
        d += k0;
        var prev_end: usize = k0;
        while (true) {
            const c = s[i + prev_end];
            const ek = escape_kind[c];
            if (ek != 2) {
                if (slack < 1) {
                    @branchHint(.unlikely);
                    return writeStringSlow(true, w, s);
                }
                slack -= 1;
                dst[d] = '\\';
                dst[d + 1] = ek;
                d += 2;
            } else {
                if (slack < 5) {
                    @branchHint(.unlikely);
                    return writeStringSlow(true, w, s);
                }
                slack -= 5;
                writeControlHex(dst + d, c);
                d += 6;
            }
            prev_end += 1;
            rem_hits &= rem_hits - 1;
            if (rem_hits == 0) break;
            const next_k: usize = @ctz(rem_hits);
            const gap = next_k - prev_end;
            if (gap > 0) {
                if (i + prev_end + vec_len <= s.len) {
                    dst[d..][0..vec_len].* = s[i + prev_end ..][0..vec_len].*;
                } else {
                    copySmall32(dst + d, s[i + prev_end ..][0..gap]);
                }
                d += gap;
            }
            prev_end = next_k;
        }
        const tail_gap = vec_len - prev_end;
        if (tail_gap > 0) {
            if (i + prev_end + vec_len <= s.len) {
                dst[d..][0..vec_len].* = s[i + prev_end ..][0..vec_len].*;
            } else {
                copySmall32(dst + d, s[i + prev_end ..][0..tail_gap]);
            }
            d += tail_gap;
        }
        i += vec_len;
    }

    // Tail handling (i >= vec_len is guaranteed).
    if (i < s.len) {
        if (s.len >= vec_len + 3) {
            const tail_start = s.len - vec_len;
            const tail_chunk: V = s[tail_start..][0..vec_len].*;
            if (!prev_ascii or !isAscii(vec_len, tail_chunk)) {
                err_acc |= klStepPrevs(
                    s[tail_start - 1 ..][0..vec_len].*,
                    s[tail_start - 2 ..][0..vec_len].*,
                    s[tail_start - 3 ..][0..vec_len].*,
                    tail_chunk,
                );
            }
            if (s[s.len - 1] >= 0xc0 or s[s.len - 2] >= 0xe0 or s[s.len - 3] >= 0xf0) {
                return error.InvalidText;
            }

            const Mask = @Int(.unsigned, vec_len);
            const Shift = std.math.Log2Int(Mask);
            const skip: Shift = @intCast(i - tail_start);
            const tail_esc = vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_chunk < space));
            if ((tail_esc >> skip) == 0) {
                @branchHint(.likely);
                if (d == i + 1) {
                    dst[1 + tail_start ..][0..vec_len].* = tail_chunk;
                    d = 1 + s.len;
                } else {
                    const rem = s.len - i;
                    copySmall32(dst + d, s[i..]);
                    d += rem;
                }
                i = s.len;
            }
        } else {
            var tail_buf: [vec_len + 3]u8 = @splat(0);
            tail_buf[0..3].* = s[i - 3 ..][0..3].*;
            const rem = s.len - i;
            @memcpy(tail_buf[3..][0..rem], s[i..]);
            const tail_cur: V = tail_buf[3..][0..vec_len].*;
            if (!prev_ascii or !isAscii(vec_len, tail_cur)) {
                err_acc |= klStepPrevs(
                    tail_buf[2..][0..vec_len].*,
                    tail_buf[1..][0..vec_len].*,
                    tail_buf[0..][0..vec_len].*,
                    tail_cur,
                );
            }
        }

        while (i < s.len) : (i += 1) {
            const c = s[i];
            const ek = escape_kind[c];
            if (ek <= 1) {
                @branchHint(.likely);
                dst[d] = c;
                d += 1;
            } else if (ek != 2) {
                if (slack < 1) {
                    @branchHint(.unlikely);
                    return writeStringSlow(true, w, s);
                }
                slack -= 1;
                dst[d] = '\\';
                dst[d + 1] = ek;
                d += 2;
            } else {
                if (slack < 5) {
                    @branchHint(.unlikely);
                    return writeStringSlow(true, w, s);
                }
                slack -= 5;
                writeControlHex(dst + d, c);
                d += 6;
            }
        }
    } else if (!prev_ascii) {
        if (s[s.len - 1] >= 0xc0 or s[s.len - 2] >= 0xe0 or s[s.len - 3] >= 0xf0) {
            return error.InvalidText;
        }
    }

    if (vectorMask(vec_len, err_acc != zero) != 0) {
        return error.InvalidText;
    }

    dst[d] = '"';
    w.end += d + 1;
}

noinline fn writeStringLong(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8) (if (validate_utf8) EncodeError else WriterError)!void {
    const avail = w.buffer.len - w.end;
    if (avail < s.len + 2) {
        @branchHint(.unlikely);
        return writeStringSlow(validate_utf8, w, s);
    }

    // Invariant throughout loop: `d + (s.len - i) + 1 + slack == avail`.
    // Therefore whenever `s.len - i >= vec_len`, `d + vec_len < avail` is guaranteed,
    // making speculative `vec_len`-byte direct stores into `dst[d..]` 100% in-bounds.
    var slack: usize = avail - (s.len + 2);
    const dst = w.buffer.ptr + w.end;
    dst[0] = '"';
    var d: usize = 1;
    var i: usize = 0;

    const V = @Vector(vec_len, u8);
    const IV = @Vector(vec_len, i8);
    const quote: V = @splat('"');
    const backslash: V = @splat('\\');
    const space: V = @splat(0x20);
    const space_s: IV = @splat(0x20);

    // Pure-ASCII fast loop: when `validate_utf8` is true, signed `chunk_s < 0x20`
    // simultaneously catches C0 controls (0x00..0x1f) AND all non-ASCII bytes
    // (0x80..0xff) in a single `vpcmpgtb` / `pcmpgtb` instruction!
    while (i + vec_len <= s.len) {
        const chunk: V = s[i..][0..vec_len].*;
        dst[d..][0..vec_len].* = chunk;

        const hits = if (comptime validate_utf8) blk: {
            const chunk_s: IV = @bitCast(chunk);
            break :blk vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk_s < space_s));
        } else vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk < space));

        if (hits == 0) {
            @branchHint(.likely);
            i += vec_len;
            d += vec_len;
            continue;
        }

        const esc_hits = if (comptime validate_utf8)
            vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk < space))
        else
            hits;

        if (comptime validate_utf8) {
            if (hits != esc_hits) {
                return writeStringLongUtf8(w, s, dst, d, i, slack, chunk, esc_hits);
            }
        }

        // Prefix `s[i..i+k]` is already stored at `dst[d..d+k]` by the speculative store;
        // emit the escape and let the next SIMD iteration copy the subsequent run in 1 op!
        const k: usize = @ctz(esc_hits);
        d += k;
        i += k;
        const c = s[i];
        const ek = escape_kind[c];
        if (ek != 2) {
            if (slack < 1) {
                @branchHint(.unlikely);
                // s[0..i] is guaranteed pure ASCII (valid UTF-8): commit progress & continue streaming!
                w.end += d;
                try writeEscapeOrValidate(validate_utf8, w, s[i + 1 ..], c, ek);
                return writeStringSlowResume(validate_utf8, w, s, i + 1);
            }
            slack -= 1;
            dst[d] = '\\';
            dst[d + 1] = ek;
            d += 2;
            i += 1;
        } else {
            if (slack < 5) {
                @branchHint(.unlikely);
                w.end += d;
                try writeEscapeOrValidate(validate_utf8, w, s[i + 1 ..], c, ek);
                return writeStringSlowResume(validate_utf8, w, s, i + 1);
            }
            slack -= 5;
            writeControlHex(dst + d, c);
            d += 6;
            i += 1;
        }
    }

    // All bytes in `s[0..i]` are guaranteed pure ASCII when `validate_utf8` is true!
    // Overlapping final SIMD chunk for ANY string with `s.len >= vec_len`:
    // handles BOTH plain ASCII tails AND non-ASCII escape-free tails (even after earlier
    // escapes!) in one SIMD check with zero `tail_buf` copy or scalar loop!
    if (i < s.len and s.len >= vec_len) {
        const tail_start = s.len - vec_len;
        const tail_chunk: V = s[tail_start..][0..vec_len].*;
        const Mask = @Int(.unsigned, vec_len);
        const Shift = std.math.Log2Int(Mask);
        const skip: Shift = @intCast(i - tail_start);
        const hits = if (comptime validate_utf8) blk: {
            const tail_s: IV = @bitCast(tail_chunk);
            break :blk vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_s < space_s));
        } else vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_chunk < space));
        if ((hits >> skip) == 0) {
            @branchHint(.likely);
            if (d == i + 1) {
                dst[1 + tail_start ..][0..vec_len].* = tail_chunk;
                d = 1 + s.len;
            } else {
                const rem = s.len - i;
                copySmall32(dst + d, s[i..]);
                d += rem;
            }
            dst[d] = '"';
            w.end += d + 1;
            return;
        }
        if (comptime validate_utf8) {
            const esc_hits = vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_chunk < space));
            if ((esc_hits >> skip) == 0 and tail_start >= 3) {
                // Non-ASCII in tail, zero escapes in `s[i..s.len]`: validate inline in 1 KL step!
                // Note `s[0..i]` is pure ASCII, so `s[tail_start - 3 .. i]` is all ASCII too.
                const err = klStepPrevs(
                    s[tail_start - 1 ..][0..vec_len].*,
                    s[tail_start - 2 ..][0..vec_len].*,
                    s[tail_start - 3 ..][0..vec_len].*,
                    tail_chunk,
                );
                if (vectorMask(vec_len, err != @as(V, @splat(0))) != 0 or
                    s[s.len - 1] >= 0xc0 or s[s.len - 2] >= 0xe0 or s[s.len - 3] >= 0xf0)
                {
                    return error.InvalidText;
                }
                if (d == i + 1) {
                    dst[1 + tail_start ..][0..vec_len].* = tail_chunk;
                    d = 1 + s.len;
                } else {
                    const rem = s.len - i;
                    copySmall32(dst + d, s[i..]);
                    d += rem;
                }
                dst[d] = '"';
                w.end += d + 1;
                return;
            }
        }
    }

    // Overlapping 16-byte SIMD fast path for 17..31 byte plain ASCII strings on AVX2 targets.
    if (comptime vec_len == 32) {
        if (i == 0 and s.len >= 16 and s.len < 32) {
            const V16 = @Vector(16, u8);
            const I16 = @Vector(16, i8);
            const q16: V16 = @splat('"');
            const b16: V16 = @splat('\\');
            const sp16: V16 = @splat(0x20);
            const sp16_s: I16 = @splat(0x20);
            const c0: V16 = s[0..16].*;
            const t_start = s.len - 16;
            const c1: V16 = s[t_start..][0..16].*;
            const h0 = if (comptime validate_utf8)
                vectorMask(16, (c0 == q16) | (c0 == b16) | (@as(I16, @bitCast(c0)) < sp16_s))
            else
                vectorMask(16, (c0 == q16) | (c0 == b16) | (c0 < sp16));
            const h1 = if (comptime validate_utf8)
                vectorMask(16, (c1 == q16) | (c1 == b16) | (@as(I16, @bitCast(c1)) < sp16_s))
            else
                vectorMask(16, (c1 == q16) | (c1 == b16) | (c1 < sp16));
            if ((h0 | h1) == 0) {
                @branchHint(.likely);
                dst[1..][0..16].* = c0;
                dst[1 + t_start ..][0..16].* = c1;
                dst[1 + s.len] = '"';
                w.end += 2 + s.len;
                return;
            }
        }
    }

    const tail_valid_start = i;
    var tail_acc: u8 = 0;

    // 16-byte SIMD step for remaining 16..31 byte tails on AVX2 targets.
    if (comptime vec_len == 32) {
        if (i + 16 <= s.len) {
            const V16 = @Vector(16, u8);
            const chunk16: V16 = s[i..][0..16].*;
            const hits16 = vectorMask(16, (chunk16 == @as(V16, @splat('"'))) |
                (chunk16 == @as(V16, @splat('\\'))) |
                (chunk16 < @as(V16, @splat(0x20))));
            if (hits16 == 0) {
                dst[d..][0..16].* = chunk16;
                if (comptime validate_utf8) {
                    if (!isAscii(16, chunk16)) tail_acc |= 0x80;
                }
                i += 16;
                d += 16;
            }
        }
    }

    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (comptime validate_utf8) tail_acc |= c;
        const ek = escape_kind[c];
        if (ek <= 1) {
            @branchHint(.likely);
            dst[d] = c;
            d += 1;
        } else if (ek != 2) {
            if (slack < 1) {
                @branchHint(.unlikely);
                return writeStringSlow(validate_utf8, w, s);
            }
            slack -= 1;
            dst[d] = '\\';
            dst[d + 1] = ek;
            d += 2;
        } else {
            if (slack < 5) {
                @branchHint(.unlikely);
                return writeStringSlow(validate_utf8, w, s);
            }
            slack -= 5;
            writeControlHex(dst + d, c);
            d += 6;
        }
    }

    if (comptime validate_utf8) {
        if ((tail_acc & 0x80) != 0) {
            @branchHint(.unlikely);
            const seg = s[tail_valid_start..];
            const ok = if (seg.len <= 16) validateUtf8Short(seg) else validateUtf8(seg);
            if (!ok) return error.InvalidText;
        }
    }

    dst[d] = '"';
    w.end += d + 1;
}

noinline fn writeQuotedRawSlow(w: *std.Io.Writer, s: []const u8) WriterError!void {
    try writeByte(w, '"');
    try writeAll(w, s);
    try writeByte(w, '"');
}

noinline fn mapWriteError(err: WriterError, remaining_s: []const u8) EncodeError {
    @branchHint(.cold);
    if (!validateUtf8(remaining_s)) return error.InvalidText;
    return err;
}

inline fn writeAllOrValidate(
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    remaining_s: []const u8,
    bytes: []const u8,
) (if (validate_utf8) EncodeError else WriterError)!void {
    writeAll(w, bytes) catch |err| {
        if (comptime validate_utf8) return mapWriteError(err, remaining_s);
        return err;
    };
}

inline fn writeByteOrValidate(
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    remaining_s: []const u8,
    byte: u8,
) (if (validate_utf8) EncodeError else WriterError)!void {
    writeByte(w, byte) catch |err| {
        if (comptime validate_utf8) return mapWriteError(err, remaining_s);
        return err;
    };
}

inline fn writeEscapeOrValidate(
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    remaining_s: []const u8,
    c: u8,
    ek: u8,
) (if (validate_utf8) EncodeError else WriterError)!void {
    if (ek != 2) {
        if (w.buffer.len - w.end >= 2) {
            @branchHint(.likely);
            w.buffer[w.end] = '\\';
            w.buffer[w.end + 1] = ek;
            w.end += 2;
            return;
        }
        writeAllSlow(w, &[_]u8{ '\\', ek }) catch |err| {
            if (comptime validate_utf8) return mapWriteError(err, remaining_s);
            return err;
        };
    } else {
        var esc_buf: [6]u8 = undefined;
        writeControlHex(&esc_buf, c);
        try writeAllOrValidate(validate_utf8, w, remaining_s, &esc_buf);
    }
}

/// Fused gap + 2-byte escape write under ONE buffer bounds check, using
/// branchless-tier `copySmall32` to avoid `memcpyFast` and byte-by-byte loops.
inline fn writeGapAndEscape(
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    remaining_s: []const u8,
    gap: []const u8,
    c: u8,
    ek: u8,
) (if (validate_utf8) EncodeError else WriterError)!void {
    if (ek != 2) {
        if (w.buffer.len - w.end >= gap.len + 2) {
            @branchHint(.likely);
            const dst = w.buffer.ptr + w.end;
            if (gap.len <= 32) {
                copySmall32(dst, gap);
            } else {
                @memcpy(dst[0..gap.len], gap);
            }
            dst[gap.len] = '\\';
            dst[gap.len + 1] = ek;
            w.end += gap.len + 2;
            return;
        }
    }
    if (gap.len > 0) {
        try writeAllOrValidate(validate_utf8, w, remaining_s, gap);
    }
    try writeEscapeOrValidate(validate_utf8, w, remaining_s, c, ek);
}

/// Finish streaming string encoding from `(start_cursor, start_i)` without
/// UTF-8 validation (either trusted-UTF-8 mode or after UTF-8 validity of
/// `s[start_cursor..]` has already been proven).
inline fn finishWriteStringSlowUncheckedInline(
    noalias w: *std.Io.Writer,
    s: []const u8,
    start_cursor: usize,
    start_i: usize,
) WriterError!void {
    const V = @Vector(vec_len, u8);
    const quote: V = @splat('"');
    const backslash: V = @splat('\\');
    const space: V = @splat(0x20);

    var cursor = start_cursor;
    var i = start_i;

    while (i + vec_len <= s.len) : (i += vec_len) {
        const chunk: V = s[i..][0..vec_len].*;
        var rem_hits = vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk < space));
        if (rem_hits == 0) {
            @branchHint(.likely);
            continue;
        }
        while (rem_hits != 0) {
            const k: usize = @ctz(rem_hits);
            const at = i + k;
            const c = s[at];
            try writeGapAndEscape(false, w, "", s[cursor..at], c, escape_kind[c]);
            cursor = at + 1;
            rem_hits &= rem_hits - 1;
        }
    }

    if (i < s.len and s.len >= vec_len) {
        const tail_start = s.len - vec_len;
        const tail_chunk: V = s[tail_start..][0..vec_len].*;
        const Mask = @Int(.unsigned, vec_len);
        const Shift = std.math.Log2Int(Mask);
        const skip: Shift = @intCast(i - tail_start);
        const hits = vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_chunk < space));
        if ((hits >> skip) == 0) {
            @branchHint(.likely);
            if (cursor < s.len) {
                const tail = s[cursor..];
                if (w.buffer.len - w.end >= tail.len) {
                    @memcpy(w.buffer[w.end..][0..tail.len], tail);
                    w.end += tail.len;
                } else {
                    try w.writeAll(tail);
                }
            }
            try writeByte(w, '"');
            return;
        }
    }

    if (comptime vec_len == 32) {
        if (i + 16 <= s.len) {
            const V16 = @Vector(16, u8);
            const chunk16: V16 = s[i..][0..16].*;
            const hits16 = vectorMask(16, (chunk16 == @as(V16, @splat('"'))) |
                (chunk16 == @as(V16, @splat('\\'))) |
                (chunk16 < @as(V16, @splat(0x20))));
            if (hits16 == 0) i += 16;
        }
    }

    while (i < s.len) : (i += 1) {
        const c = s[i];
        const ek = escape_kind[c];
        if (ek <= 1) continue;
        try writeGapAndEscape(false, w, "", s[cursor..i], c, ek);
        cursor = i + 1;
    }

    if (cursor < s.len) {
        const tail = s[cursor..];
        if (w.buffer.len - w.end >= tail.len) {
            @memcpy(w.buffer[w.end..][0..tail.len], tail);
            w.end += tail.len;
        } else {
            try w.writeAll(tail);
        }
    }
    try writeByte(w, '"');
}

/// Out-of-line wrapper for strict-mode fallback paths so `writeStringSlow(true, ...)`
/// stays compact while `writeStringSlow(false, ...)` inlines directly.
noinline fn finishWriteStringSlowUnchecked(
    noalias w: *std.Io.Writer,
    s: []const u8,
    start_cursor: usize,
    start_i: usize,
) WriterError!void {
    return finishWriteStringSlowUncheckedInline(w, s, start_cursor, start_i);
}

/// Fused single-pass streaming SIMD UTF-8 + escape scan once the first non-ASCII
/// escape-free chunk is encountered in `writeStringSlow`.
/// Marked `inline` so `stream_256_raw_utf8_prose` pays zero secondary call/prologue overhead.
inline fn finishWriteStringSlowUtf8(
    noalias w: *std.Io.Writer,
    s: []const u8,
    cursor: usize,
    start_i: usize,
    first_chunk: @Vector(vec_len, u8),
) EncodeError!void {
    const V = @Vector(vec_len, u8);
    const quote: V = @splat('"');
    const backslash: V = @splat('\\');
    const space: V = @splat(0x20);
    const zero: V = @splat(0);

    var err_acc: V = if (start_i < 3)
        klStepFirst(first_chunk)
    else
        klStepPrevs(
            s[start_i - 1 ..][0..vec_len].*,
            s[start_i - 2 ..][0..vec_len].*,
            s[start_i - 3 ..][0..vec_len].*,
            first_chunk,
        );
    var prev_ascii = false;
    var i: usize = start_i + vec_len;

    while (i + vec_len <= s.len) : (i += vec_len) {
        const chunk: V = s[i..][0..vec_len].*;
        const esc_hits = vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk < space));
        if (esc_hits != 0) {
            @branchHint(.unlikely);
            if (vectorMask(vec_len, err_acc != zero) != 0 or !validateUtf8(s[cursor..])) {
                return error.InvalidText;
            }
            return finishWriteStringSlowUnchecked(w, s, cursor, i);
        }
        const cur_ascii = isAscii(vec_len, chunk);
        if (!cur_ascii or !prev_ascii) {
            @branchHint(.likely);
            err_acc |= klStepPrevs(
                s[i - 1 ..][0..vec_len].*,
                s[i - 2 ..][0..vec_len].*,
                s[i - 3 ..][0..vec_len].*,
                chunk,
            );
        }
        prev_ascii = cur_ascii;
    }

    if (i < s.len) {
        if (s.len >= vec_len + 3) {
            const tail_start = s.len - vec_len;
            const tail_chunk: V = s[tail_start..][0..vec_len].*;
            const tail_esc = vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_chunk < space));
            if (tail_esc != 0) {
                @branchHint(.unlikely);
                if (vectorMask(vec_len, err_acc != zero) != 0 or !validateUtf8(s[cursor..])) {
                    return error.InvalidText;
                }
                return finishWriteStringSlowUnchecked(w, s, cursor, i);
            }
            if (!prev_ascii or !isAscii(vec_len, tail_chunk)) {
                err_acc |= klStepPrevs(
                    s[tail_start - 1 ..][0..vec_len].*,
                    s[tail_start - 2 ..][0..vec_len].*,
                    s[tail_start - 3 ..][0..vec_len].*,
                    tail_chunk,
                );
            }
            if (s[s.len - 1] >= 0xc0 or s[s.len - 2] >= 0xe0 or s[s.len - 3] >= 0xf0) {
                return error.InvalidText;
            }
        } else {
            for (s[i..]) |c| {
                if (escape_kind[c] >= 2) {
                    if (vectorMask(vec_len, err_acc != zero) != 0 or !validateUtf8(s[cursor..])) {
                        return error.InvalidText;
                    }
                    return finishWriteStringSlowUnchecked(w, s, cursor, i);
                }
            }
            var tail_buf: [vec_len + 3]u8 = @splat(0);
            tail_buf[0..3].* = s[i - 3 ..][0..3].*;
            const rem = s.len - i;
            @memcpy(tail_buf[3..][0..rem], s[i..]);
            const tail_cur: V = tail_buf[3..][0..vec_len].*;
            if (!prev_ascii or !isAscii(vec_len, tail_cur)) {
                err_acc |= klStepPrevs(
                    tail_buf[2..][0..vec_len].*,
                    tail_buf[1..][0..vec_len].*,
                    tail_buf[0..][0..vec_len].*,
                    tail_cur,
                );
            }
        }
    } else if (!prev_ascii) {
        if (s[s.len - 1] >= 0xc0 or s[s.len - 2] >= 0xe0 or s[s.len - 3] >= 0xf0) {
            return error.InvalidText;
        }
    }

    if (vectorMask(vec_len, err_acc != zero) != 0) {
        return error.InvalidText;
    }
    if (cursor < s.len) {
        if (cursor == 0) {
            // Entered writeStringSlow because `avail < s.len + 2`, so draining is expected.
            try w.writeAll(s);
        } else {
            try writeAll(w, s[cursor..]);
        }
    }
    try writeByte(w, '"');
}

/// Streaming SIMD fallback when `w.buffer` does not have enough free space to hold
/// the entire encoded string in one speculative pass.
/// Uses signed `chunk_s < 0x20` for single-op ASCII escape+UTF-8 screening,
/// transitions to fused single-pass Keiser-Lemire validation on non-ASCII chunks,
/// never emits invalid UTF-8 bytes before failing, and ensures `error.InvalidText`
/// always takes precedence over `error.WriteFailed` on tiny fixed buffers.
/// Intentionally NOT marked `.cold` so small streaming buffers (64B/256B) compile
/// at full optimization speed.
noinline fn writeStringSlow(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8) (if (validate_utf8) EncodeError else WriterError)!void {
    try writeByteOrValidate(validate_utf8, w, s, '"');
    return writeStringSlowBody(validate_utf8, w, s, 0);
}

noinline fn writeStringSlowResume(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8, start_pos: usize) (if (validate_utf8) EncodeError else WriterError)!void {
    @branchHint(.cold);
    return writeStringSlowBody(validate_utf8, w, s, start_pos);
}

inline fn writeStringSlowBody(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8, start_pos: usize) (if (validate_utf8) EncodeError else WriterError)!void {
    if (comptime !validate_utf8) {
        return finishWriteStringSlowUncheckedInline(w, s, start_pos, start_pos);
    }

    const V = @Vector(vec_len, u8);
    const IV = @Vector(vec_len, i8);
    const quote: V = @splat('"');
    const backslash: V = @splat('\\');
    const space: V = @splat(0x20);
    const space_s: IV = @splat(0x20);

    var cursor: usize = start_pos;
    var i: usize = start_pos;

    while (i + vec_len <= s.len) : (i += vec_len) {
        const chunk: V = s[i..][0..vec_len].*;
        const chunk_s: IV = @bitCast(chunk);
        const hits = vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk_s < space_s));
        if (hits == 0) {
            @branchHint(.likely);
            continue;
        }

        const esc_hits = vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk < space));
        if (hits != esc_hits) {
            // First non-ASCII byte encountered; s[0..i] is pure ASCII!
            if (esc_hits == 0) {
                return finishWriteStringSlowUtf8(w, s, cursor, i, chunk);
            }
            // Both non-ASCII and escape(s) in this chunk: validate remaining tail ONCE
            // before emitting anything further, emit this chunk's escapes immediately,
            // then finish unchecked from `i + vec_len`!
            if (!validateUtf8(s[cursor..])) return error.InvalidText;
            var rem_hits = esc_hits;
            while (rem_hits != 0) {
                const k: usize = @ctz(rem_hits);
                const at = i + k;
                const c = s[at];
                try writeGapAndEscape(false, w, "", s[cursor..at], c, escape_kind[c]);
                cursor = at + 1;
                rem_hits &= rem_hits - 1;
            }
            return finishWriteStringSlowUnchecked(w, s, cursor, i + vec_len);
        }

        // Pure-ASCII escape(s) in this chunk: zero UTF-8 work needed!
        var rem_hits = esc_hits;
        while (rem_hits != 0) {
            const k: usize = @ctz(rem_hits);
            const at = i + k;
            const c = s[at];
            const ek = escape_kind[c];
            try writeGapAndEscape(true, w, s[at + 1 ..], s[cursor..at], c, ek);
            cursor = at + 1;
            rem_hits &= rem_hits - 1;
        }
    }

    // All bytes in `s[0..i]` are guaranteed pure ASCII!
    // Overlapping final SIMD check when `s.len >= vec_len`: finishes plain ASCII
    // OR non-ASCII escape-free tails without calling `validateUtf8` or scalar loop!
    if (i < s.len and s.len >= vec_len) {
        const tail_start = s.len - vec_len;
        const tail_chunk: V = s[tail_start..][0..vec_len].*;
        const Mask = @Int(.unsigned, vec_len);
        const Shift = std.math.Log2Int(Mask);
        const skip: Shift = @intCast(i - tail_start);
        const tail_s: IV = @bitCast(tail_chunk);
        const hits = vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_s < space_s));
        if ((hits >> skip) == 0) {
            @branchHint(.likely);
            if (cursor < s.len) try writeAll(w, s[cursor..]);
            try writeByte(w, '"');
            return;
        }
        const esc_hits = vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_chunk < space));
        if ((esc_hits >> skip) == 0 and tail_start >= 3) {
            const err = klStepPrevs(
                s[tail_start - 1 ..][0..vec_len].*,
                s[tail_start - 2 ..][0..vec_len].*,
                s[tail_start - 3 ..][0..vec_len].*,
                tail_chunk,
            );
            if (vectorMask(vec_len, err != @as(V, @splat(0))) != 0 or
                s[s.len - 1] >= 0xc0 or s[s.len - 2] >= 0xe0 or s[s.len - 3] >= 0xf0)
            {
                return error.InvalidText;
            }
            if (cursor < s.len) try writeAll(w, s[cursor..]);
            try writeByte(w, '"');
            return;
        }
    }

    const tail_valid_start = i;
    var tail_acc: u8 = 0;

    // 16-byte SIMD step for 16..31 byte tails on AVX2 targets.
    if (comptime vec_len == 32) {
        if (i + 16 <= s.len) {
            const V16 = @Vector(16, u8);
            const chunk16: V16 = s[i..][0..16].*;
            const hits16 = vectorMask(16, (chunk16 == @as(V16, @splat('"'))) |
                (chunk16 == @as(V16, @splat('\\'))) |
                (chunk16 < @as(V16, @splat(0x20))));
            if (hits16 == 0) {
                if (!isAscii(16, chunk16)) tail_acc |= 0x80;
                i += 16;
            }
        }
    }

    while (i < s.len) : (i += 1) {
        const c = s[i];
        const ek = escape_kind[c];
        if (ek <= 1) {
            tail_acc |= c;
            continue;
        }
        if ((tail_acc & 0x80) != 0) {
            @branchHint(.unlikely);
            const seg = s[tail_valid_start..];
            const ok = if (seg.len <= 16) validateUtf8Short(seg) else validateUtf8(seg);
            if (!ok) return error.InvalidText;
            return finishWriteStringSlowUnchecked(w, s, cursor, i);
        }
        try writeGapAndEscape(true, w, s[i + 1 ..], s[cursor..i], c, ek);
        cursor = i + 1;
    }

    // Strictly validate the final non-ASCII tail BEFORE emitting it.
    if ((tail_acc & 0x80) != 0) {
        @branchHint(.unlikely);
        const seg = s[tail_valid_start..];
        const ok = if (seg.len <= 16) validateUtf8Short(seg) else validateUtf8(seg);
        if (!ok) return error.InvalidText;
    }

    if (cursor < s.len) {
        try writeAll(w, s[cursor..]);
    }
    try writeByte(w, '"');
}

// ============================================================================
// Comptime literal escaping & shape bounds for zero-check fixed-struct fast path
// ============================================================================

fn escapedLiteral(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var len: usize = 0;
        for (s) |c| {
            len += switch (c) {
                '"', '\\', 0x08, 0x0c, '\n', '\r', '\t' => 2,
                0x00...0x07, 0x0b, 0x0e...0x1f => 6,
                else => 1,
            };
        }
        var buf: [len]u8 = undefined;
        var i: usize = 0;
        const hex = "0123456789abcdef";
        for (s) |c| {
            switch (c) {
                '"' => {
                    buf[i..][0..2].* = "\\\"".*;
                    i += 2;
                },
                '\\' => {
                    buf[i..][0..2].* = "\\\\".*;
                    i += 2;
                },
                0x08 => {
                    buf[i..][0..2].* = "\\b".*;
                    i += 2;
                },
                0x0c => {
                    buf[i..][0..2].* = "\\f".*;
                    i += 2;
                },
                '\n' => {
                    buf[i..][0..2].* = "\\n".*;
                    i += 2;
                },
                '\r' => {
                    buf[i..][0..2].* = "\\r".*;
                    i += 2;
                },
                '\t' => {
                    buf[i..][0..2].* = "\\t".*;
                    i += 2;
                },
                0x00...0x07, 0x0b, 0x0e...0x1f => {
                    buf[i..][0..6].* = .{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                    i += 6;
                },
                else => {
                    buf[i] = c;
                    i += 1;
                },
            }
        }
        const final = buf;
        return &final;
    }
}

fn enumHasSequentialTags(comptime E: type) bool {
    const info = @typeInfo(E).@"enum";
    for (info.field_values, 0..) |v, i| {
        if (v != i) return false;
    }
    return true;
}

fn enumLiteralTable(comptime E: type) [(@typeInfo(E).@"enum").field_names.len][]const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const info = @typeInfo(E).@"enum";
        var tbl: [info.field_names.len][]const u8 = undefined;
        for (info.field_names, 0..) |name, i| {
            tbl[i] = "\"" ++ escapedLiteral(name) ++ "\"";
        }
        return tbl;
    }
}

inline fn enumJsonLiteral(comptime E: type, value: E) []const u8 {
    if (comptime enumHasSequentialTags(E)) {
        const tbl = comptime enumLiteralTable(E);
        return tbl[@intCast(@backingInt(value))];
    }
    return switch (value) {
        inline else => |tag| comptime "\"" ++ escapedLiteral(@tagName(tag)) ++ "\"",
    };
}

/// Returns a compile-time upper bound on encoded bytes if `T` is a small fixed
/// shape (no slices, no strings, no unions), or `null` otherwise.
fn maxFixedBytes(comptime T: type) ?usize {
    comptime {
        @setEvalBranchQuota(1_000_000);
        return switch (@typeInfo(T)) {
            .bool => 5,
            .int => maxIntBytes(T),
            .float => zmij.min_buf_len,
            .@"enum" => |e| blk: {
                var m: usize = 0;
                for (e.field_names) |name| {
                    m = @max(m, escapedLiteral(name).len + 2);
                }
                break :blk m;
            },
            .optional => |o| blk: {
                const c = maxFixedBytes(o.child) orelse break :blk null;
                break :blk @max(4, c);
            },
            .array => |a| blk: {
                if (a.len == 0) break :blk 2;
                const c = maxFixedBytes(a.child) orelse break :blk null;
                if (a.len > 64) break :blk null;
                break :blk 2 + a.len * (c + 1);
            },
            .@"struct" => |s| blk: {
                if (meta.isMap(T)) break :blk null;
                if (s.field_names.len > 32) break :blk null;
                var total: usize = 2;
                for (s.field_names, s.field_types) |fname, F| {
                    const c = maxFixedBytes(F) orelse break :blk null;
                    total += escapedLiteral(fname).len + 4 + c;
                }
                break :blk if (total <= 512) total else null;
            },
            else => null,
        };
    }
}

fn maxFixedContainerDepth(comptime T: type) usize {
    comptime {
        return switch (@typeInfo(T)) {
            .bool, .int, .float, .@"enum" => 0,
            .optional => |o| maxFixedContainerDepth(o.child),
            .array => |a| 1 + maxFixedContainerDepth(a.child),
            .@"struct" => |s| blk: {
                var d: usize = 0;
                for (s.field_types) |F| d = @max(d, maxFixedContainerDepth(F));
                break :blk 1 + d;
            },
            else => diag.max_depth + 1,
        };
    }
}

fn fixedCanFail(comptime T: type) bool {
    comptime {
        return switch (@typeInfo(T)) {
            .float => true,
            .optional => |o| fixedCanFail(o.child),
            .array => |a| a.len > 0 and fixedCanFail(a.child),
            .@"struct" => |s| blk: {
                for (s.field_types) |F| if (fixedCanFail(F)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }
}

/// Encode a fixed-bound value directly into `dst` with zero per-field buffer
/// bounds checks or `w.end` memory reloads.
/// Returns plain `usize` (no error union) for float-free types so LLVM never
/// emits dead `error.NonFinite` checks on `bool`/`int`/`enum` fields.
/// Caller guarantees `dst` has at least `maxFixedBytes(T).?` bytes and
/// `depth + maxFixedContainerDepth(T) <= diag.max_depth`.
inline fn encodeFixedUnchecked(comptime T: type, dst: [*]u8, value: T) (if (fixedCanFail(T)) error{NonFinite}!usize else usize) {
    switch (@typeInfo(T)) {
        .bool => {
            if (value) {
                dst[0..4].* = "true".*;
                return 4;
            } else {
                dst[0..5].* = "false".*;
                return 5;
            }
        },
        .int => return formatIntUnchecked(T, dst, value),
        .float => {
            if (!std.math.isFinite(value)) return error.NonFinite;
            return zmij.formatFinite(T, dst, value);
        },
        .@"enum" => {
            const info = @typeInfo(T).@"enum";
            if (comptime info.field_names.len <= 16) {
                switch (value) {
                    inline else => |tag| {
                        const lit = comptime "\"" ++ escapedLiteral(@tagName(tag)) ++ "\"";
                        dst[0..lit.len].* = lit.*;
                        return lit.len;
                    },
                }
            }
            const lit = enumJsonLiteral(T, value);
            @memcpy(dst[0..lit.len], lit);
            return lit.len;
        },
        .optional => |o| {
            if (value) |v| {
                return encodeFixedUnchecked(o.child, dst, v);
            } else {
                dst[0..4].* = "null".*;
                return 4;
            }
        },
        .array => |a| {
            dst[0] = '[';
            var pos: usize = 1;
            for (value, 0..) |item, i| {
                if (i != 0) {
                    dst[pos] = ',';
                    pos += 1;
                }
                pos += if (comptime fixedCanFail(a.child))
                    try encodeFixedUnchecked(a.child, dst + pos, item)
                else
                    encodeFixedUnchecked(a.child, dst + pos, item);
            }
            dst[pos] = ']';
            return pos + 1;
        },
        .@"struct" => |s| {
            comptime @setEvalBranchQuota(1_000_000);
            if (s.field_names.len == 0) {
                dst[0..2].* = "{}".*;
                return 2;
            }
            const sm = comptime meta.structMeta(T);
            const first_req_idx: usize = comptime blk: {
                for (sm.fields, 0..) |fm, idx| {
                    if (fm.required) break :blk idx;
                }
                break :blk s.field_names.len;
            };
            var pos: usize = 0;
            if (comptime first_req_idx == 0) {
                inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
                    const fval = @field(value, fname);
                    if (comptime sm.fields[i].required) {
                        const prefix = comptime (if (i == 0) "{\"" else ",\"") ++ escapedLiteral(fname) ++ "\":";
                        dst[pos..][0..prefix.len].* = prefix.*;
                        pos += prefix.len;
                        pos += if (comptime fixedCanFail(F))
                            try encodeFixedUnchecked(F, dst + pos, fval)
                        else
                            encodeFixedUnchecked(F, dst + pos, fval);
                    } else {
                        if (fval) |v| {
                            const Child = @typeInfo(F).optional.child;
                            const prefix = comptime ",\"" ++ escapedLiteral(fname) ++ "\":";
                            dst[pos..][0..prefix.len].* = prefix.*;
                            pos += prefix.len;
                            pos += if (comptime fixedCanFail(Child))
                                try encodeFixedUnchecked(Child, dst + pos, v)
                            else
                                encodeFixedUnchecked(Child, dst + pos, v);
                        }
                    }
                }
            } else {
                dst[0] = '{';
                pos = 1;
                var first = true;
                inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
                    const fval = @field(value, fname);
                    if (comptime i < first_req_idx) {
                        if (fval) |v| {
                            const Child = @typeInfo(F).optional.child;
                            if (!first) {
                                dst[pos] = ',';
                                pos += 1;
                            }
                            first = false;
                            const prefix = comptime "\"" ++ escapedLiteral(fname) ++ "\":";
                            dst[pos..][0..prefix.len].* = prefix.*;
                            pos += prefix.len;
                            pos += if (comptime fixedCanFail(Child))
                                try encodeFixedUnchecked(Child, dst + pos, v)
                            else
                                encodeFixedUnchecked(Child, dst + pos, v);
                        }
                    } else if (comptime i == first_req_idx) {
                        if (!first) {
                            dst[pos] = ',';
                            pos += 1;
                        }
                        const prefix = comptime "\"" ++ escapedLiteral(fname) ++ "\":";
                        dst[pos..][0..prefix.len].* = prefix.*;
                        pos += prefix.len;
                        pos += if (comptime fixedCanFail(F))
                            try encodeFixedUnchecked(F, dst + pos, fval)
                        else
                            encodeFixedUnchecked(F, dst + pos, fval);
                    } else if (comptime sm.fields[i].required) {
                        const prefix = comptime ",\"" ++ escapedLiteral(fname) ++ "\":";
                        dst[pos..][0..prefix.len].* = prefix.*;
                        pos += prefix.len;
                        pos += if (comptime fixedCanFail(F))
                            try encodeFixedUnchecked(F, dst + pos, fval)
                        else
                            encodeFixedUnchecked(F, dst + pos, fval);
                    } else {
                        if (fval) |v| {
                            const Child = @typeInfo(F).optional.child;
                            const prefix = comptime ",\"" ++ escapedLiteral(fname) ++ "\":";
                            dst[pos..][0..prefix.len].* = prefix.*;
                            pos += prefix.len;
                            pos += if (comptime fixedCanFail(Child))
                                try encodeFixedUnchecked(Child, dst + pos, v)
                            else
                                encodeFixedUnchecked(Child, dst + pos, v);
                        }
                    }
                }
            }
            dst[pos] = '}';
            return pos + 1;
        },
        else => unreachable,
    }
}

// ============================================================================
// General recursive encoder with comptime pre-escaped headers, all-runs fixed
// batching, register-resident writer cursor, and hot slice loops
// ============================================================================

inline fn writeLitReg(
    noalias w: *std.Io.Writer,
    buf: *[*]u8,
    end: *usize,
    cap: *usize,
    comptime lit: []const u8,
) WriterError!void {
    if (cap.* - end.* >= lit.len) {
        @branchHint(.likely);
        buf.*[end.*..][0..lit.len].* = lit.*;
        end.* += lit.len;
        return;
    }
    w.end = end.*;
    try writeAllSlow(w, lit);
    buf.* = w.buffer.ptr;
    end.* = w.end;
    cap.* = w.buffer.len;
}

inline fn writeKeyedStringReg(
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    buf: *[*]u8,
    end: *usize,
    cap: *usize,
    comptime prefix: []const u8,
    s: []const u8,
    comptime suffix: []const u8,
) (if (validate_utf8) EncodeError else WriterError)!void {
    if (s.len <= 16) {
        const total = prefix.len + s.len + 2 + suffix.len;
        if (cap.* - end.* >= total) {
            @branchHint(.likely);
            const dst = buf.* + end.*;
            if (comptime prefix.len > 0) {
                dst[0..prefix.len].* = prefix.*;
            }
            dst[prefix.len] = '"';
            const body = dst + prefix.len + 1;
            var acc: u8 = 0;
            for (s, 0..) |c, idx| {
                acc |= escape_kind[c];
                body[idx] = c;
            }
            if (comptime validate_utf8) {
                if (acc == 0) {
                    @branchHint(.likely);
                    body[s.len] = '"';
                    if (comptime suffix.len > 0) {
                        body[s.len + 1 ..][0..suffix.len].* = suffix.*;
                    }
                    end.* += total;
                    return;
                }
                if (acc == 1) {
                    if (!validateUtf8Short(s)) {
                        w.end = end.*;
                        return error.InvalidText;
                    }
                    body[s.len] = '"';
                    if (comptime suffix.len > 0) {
                        body[s.len + 1 ..][0..suffix.len].* = suffix.*;
                    }
                    end.* += total;
                    return;
                }
            } else {
                if (acc <= 1) {
                    @branchHint(.likely);
                    body[s.len] = '"';
                    if (comptime suffix.len > 0) {
                        body[s.len + 1 ..][0..suffix.len].* = suffix.*;
                    }
                    end.* += total;
                    return;
                }
            }
            w.end = end.* + prefix.len;
            try writeStringShortEscaped(validate_utf8, w, s);
            if (comptime suffix.len > 0) {
                try writeAll(w, suffix);
            }
            buf.* = w.buffer.ptr;
            end.* = w.end;
            cap.* = w.buffer.len;
            return;
        }
        w.end = end.*;
        if (comptime prefix.len > 0) {
            try writeAllOrValidate(validate_utf8, w, s, prefix);
        }
        try writeStringShortSlow(validate_utf8, w, s);
        if (comptime suffix.len > 0) {
            try writeAll(w, suffix);
        }
        buf.* = w.buffer.ptr;
        end.* = w.end;
        cap.* = w.buffer.len;
        return;
    }

    w.end = end.*;
    if (comptime prefix.len > 0) {
        try writeAllOrValidate(validate_utf8, w, s, prefix);
    }
    try writeStringLong(validate_utf8, w, s);
    if (comptime suffix.len > 0) {
        try writeAll(w, suffix);
    }
    buf.* = w.buffer.ptr;
    end.* = w.end;
    cap.* = w.buffer.len;
}

inline fn emitFieldValueReg(
    comptime F: type,
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    buf: *[*]u8,
    end: *usize,
    cap: *usize,
    comptime prefix: []const u8,
    fval: F,
    depth: usize,
    comptime suffix: []const u8,
) EncodeError!void {
    if (comptime meta.isText(F)) {
        return writeKeyedStringReg(validate_utf8, w, buf, end, cap, prefix, fval, suffix);
    }
    switch (@typeInfo(F)) {
        .optional => |o| {
            if (fval) |v| {
                if (comptime meta.isText(o.child)) {
                    return writeKeyedStringReg(validate_utf8, w, buf, end, cap, prefix, v, suffix);
                }
                if (comptime prefix.len > 0) try writeLitReg(w, buf, end, cap, prefix);
                w.end = end.*;
                try encodeValue(o.child, validate_utf8, w, v, depth);
                buf.* = w.buffer.ptr;
                end.* = w.end;
                cap.* = w.buffer.len;
                if (comptime suffix.len > 0) try writeLitReg(w, buf, end, cap, suffix);
            } else {
                try writeLitReg(w, buf, end, cap, comptime prefix ++ "null" ++ suffix);
            }
        },
        .pointer => |p| {
            if (fval.len == 0) {
                if (depth >= diag.max_depth) {
                    w.end = end.*;
                    return error.DepthLimit;
                }
                return writeLitReg(w, buf, end, cap, comptime prefix ++ "[]" ++ suffix);
            }
            if (comptime prefix.len > 0) try writeLitReg(w, buf, end, cap, prefix);
            w.end = end.*;
            try encodeSliceNonEmpty(p.child, validate_utf8, w, fval, depth, suffix);
            buf.* = w.buffer.ptr;
            end.* = w.end;
            cap.* = w.buffer.len;
        },
        else => {
            if (comptime prefix.len > 0) try writeLitReg(w, buf, end, cap, prefix);
            w.end = end.*;
            try encodeValue(F, validate_utf8, w, fval, depth);
            buf.* = w.buffer.ptr;
            end.* = w.end;
            cap.* = w.buffer.len;
            if (comptime suffix.len > 0) try writeLitReg(w, buf, end, cap, suffix);
        },
    }
}

inline fn emitFieldValue(
    comptime F: type,
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    comptime prefix: []const u8,
    fval: F,
    depth: usize,
    comptime suffix: []const u8,
) EncodeError!void {
    if (comptime meta.isText(F)) {
        return writeKeyedString(validate_utf8, w, prefix, fval, suffix);
    }
    switch (@typeInfo(F)) {
        .optional => |o| {
            if (fval) |v| {
                if (comptime meta.isText(o.child)) {
                    return writeKeyedString(validate_utf8, w, prefix, v, suffix);
                }
                if (comptime prefix.len > 0) try writeAll(w, prefix);
                try encodeValue(o.child, validate_utf8, w, v, depth);
                if (comptime suffix.len > 0) try writeAll(w, suffix);
            } else {
                try writeAll(w, comptime prefix ++ "null" ++ suffix);
            }
        },
        .pointer => |p| {
            if (fval.len == 0) {
                if (depth >= diag.max_depth) return error.DepthLimit;
                return writeAll(w, comptime prefix ++ "[]" ++ suffix);
            }
            if (comptime prefix.len > 0) try writeAll(w, prefix);
            try encodeSliceNonEmpty(p.child, validate_utf8, w, fval, depth, suffix);
        },
        else => {
            if (comptime prefix.len > 0) try writeAll(w, prefix);
            try encodeValue(F, validate_utf8, w, fval, depth);
            if (comptime suffix.len > 0) try writeAll(w, suffix);
        },
    }
}

noinline fn encodeStructRunSlow(
    comptime S: type,
    noalias w: *std.Io.Writer,
    noalias value: *const S,
    depth: usize,
    comptime idx: usize,
    comptime end_idx: usize,
    comptime start_idx: usize,
    comptime first_prefix: []const u8,
    comptime close_fused: bool,
    comptime next_key_fused: bool,
) EncodeError!void {
    @branchHint(.cold);
    comptime @setEvalBranchQuota(2_000_000);
    const s = @typeInfo(S).@"struct";
    inline for (idx..end_idx) |fi| {
        const fname = s.field_names[fi];
        const F = s.field_types[fi];
        try writeAll(w, comptime (if (fi == start_idx) first_prefix else ",\"") ++ escapedLiteral(fname) ++ "\":");
        // Fixed-size runs (`maxFixedBytes(F) != null`) never contain strings.
        try encodeValue(F, true, w, @field(value.*, fname), depth);
    }
    if (comptime close_fused) {
        try writeByte(w, '}');
        return;
    }
    if (comptime next_key_fused) {
        try writeAll(w, comptime ",\"" ++ escapedLiteral(s.field_names[end_idx]) ++ "\":");
    }
}

/// Emit fields `start_idx..field_names.len` of `S` where all fields from `start_idx`
/// onward have comptime-known leading separator (either `start_idx == 0` with `first_prefix`,
/// or a prior required field / union discriminator has already been written).
/// Partitions fields at comptime into maximal contiguous runs of required fixed-size
/// fields (up to 256 worst-case bytes each) and keeps `(buf, end, cap)` in local
/// registers across all runs and inline short strings!
inline fn encodeStructFields(
    comptime S: type,
    comptime validate_utf8: bool,
    noalias w: *std.Io.Writer,
    noalias value: *const S,
    depth: usize,
    comptime start_idx: usize,
    comptime first_prefix: []const u8,
    comptime emit_close_brace: bool,
) EncodeError!void {
    comptime @setEvalBranchQuota(2_000_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";

    // Keep compile times and memory bounded for ultra-wide (>64 field) structs like Wide256.
    if (comptime s.field_names.len - start_idx > 64) {
        inline for (s.field_names[start_idx..], s.field_types[start_idx..], start_idx..) |fname, F, i| {
            const pfx = comptime (if (i == start_idx) first_prefix else ",\"") ++ escapedLiteral(fname) ++ "\":";
            if (comptime sm.fields[i].required) {
                try writeAll(w, pfx);
                try encodeValue(F, validate_utf8, w, @field(value.*, fname), depth);
            } else {
                if (@field(value.*, fname)) |v| {
                    try writeAll(w, pfx);
                    try encodeValue(@typeInfo(F).optional.child, validate_utf8, w, v, depth);
                }
            }
        }
        if (comptime emit_close_brace) try writeByte(w, '}');
        return;
    }

    var buf = w.buffer.ptr;
    var end = w.end;
    var cap = w.buffer.len;

    comptime var idx: usize = start_idx;
    inline while (idx < s.field_names.len) {
        // Check if `idx` starts a run of >= 1 consecutive required fixed-size fields.
        const run = comptime blk: {
            var count: usize = 0;
            var bytes: usize = 0;
            var rdepth: usize = 0;
            var k: usize = idx;
            while (k < s.field_names.len) : (k += 1) {
                if (!sm.fields[k].required) break;
                const fb = maxFixedBytes(s.field_types[k]) orelse break;
                const pfx_len = (if (k == start_idx) first_prefix.len else 2) + escapedLiteral(s.field_names[k]).len + 2;
                if (count > 0 and bytes + pfx_len + fb > 256) break;
                if (bytes + pfx_len + fb > 512) break;
                bytes += pfx_len + fb;
                rdepth = @max(rdepth, maxFixedContainerDepth(s.field_types[k]));
                count += 1;
            }
            const end_idx = idx + count;
            var close_fused = false;
            var next_key_fused = false;
            if (count > 0) {
                if (end_idx == s.field_names.len and emit_close_brace) {
                    bytes += 1;
                    close_fused = true;
                } else if (end_idx < s.field_names.len and sm.fields[end_idx].required) {
                    const next_F = s.field_types[end_idx];
                    // Fuse next required field's key into this run unless it's the final
                    // optional/slice field where fusing key+null}/key+[]} directly is cleaner.
                    const is_last_opt_or_slice = (end_idx + 1 == s.field_names.len) and emit_close_brace and
                        (@typeInfo(next_F) == .optional or (@typeInfo(next_F) == .pointer and !meta.isText(next_F)));
                    if (!is_last_opt_or_slice) {
                        bytes += 2 + escapedLiteral(s.field_names[end_idx]).len + 2;
                        next_key_fused = true;
                    }
                }
            }
            break :blk .{
                .count = count,
                .end_idx = end_idx,
                .bytes = bytes,
                .depth = rdepth,
                .close_fused = close_fused,
                .next_key_fused = next_key_fused,
            };
        };

        if (comptime run.count > 0) {
            const depth_ok = (comptime run.depth == 0) or (depth + run.depth <= diag.max_depth);
            if (depth_ok and cap - end >= run.bytes) {
                @branchHint(.likely);
                const dst = buf + end;
                var pos: usize = 0;
                inline for (idx..run.end_idx) |fi| {
                    const fname = s.field_names[fi];
                    const F = s.field_types[fi];
                    const pfx = comptime (if (fi == start_idx) first_prefix else ",\"") ++ escapedLiteral(fname) ++ "\":";
                    dst[pos..][0..pfx.len].* = pfx.*;
                    pos += pfx.len;
                    if (comptime fixedCanFail(F)) {
                        pos += encodeFixedUnchecked(F, dst + pos, @field(value.*, fname)) catch |err| {
                            w.end = end;
                            return err;
                        };
                    } else {
                        pos += encodeFixedUnchecked(F, dst + pos, @field(value.*, fname));
                    }
                }
                if (comptime run.close_fused) {
                    dst[pos] = '}';
                    w.end = end + pos + 1;
                    return;
                }
                if (comptime run.next_key_fused) {
                    const next_pfx = comptime ",\"" ++ escapedLiteral(s.field_names[run.end_idx]) ++ "\":";
                    dst[pos..][0..next_pfx.len].* = next_pfx.*;
                    pos += next_pfx.len;
                }
                end += pos;
            } else {
                @branchHint(.unlikely);
                w.end = end;
                try encodeStructRunSlow(
                    S,
                    w,
                    value,
                    depth,
                    idx,
                    run.end_idx,
                    start_idx,
                    first_prefix,
                    run.close_fused,
                    run.next_key_fused,
                );
                if (comptime run.close_fused) return;
                buf = w.buffer.ptr;
                end = w.end;
                cap = w.buffer.len;
            }

            if (comptime run.next_key_fused) {
                const next_name = s.field_names[run.end_idx];
                const next_F = s.field_types[run.end_idx];
                const is_last = (run.end_idx + 1 == s.field_names.len) and emit_close_brace;
                try emitFieldValueReg(next_F, validate_utf8, w, &buf, &end, &cap, "", @field(value.*, next_name), depth, if (is_last) "}" else "");
                if (comptime is_last) {
                    w.end = end;
                    return;
                }
                idx = run.end_idx + 1;
            } else {
                idx = run.end_idx;
            }
        } else {
            const fname = s.field_names[idx];
            const F = s.field_types[idx];
            const is_last = (idx + 1 == s.field_names.len) and emit_close_brace;
            const pfx = comptime (if (idx == start_idx) first_prefix else ",\"") ++ escapedLiteral(fname) ++ "\":";
            if (comptime sm.fields[idx].required) {
                try emitFieldValueReg(F, validate_utf8, w, &buf, &end, &cap, pfx, @field(value.*, fname), depth, if (is_last) "}" else "");
                if (comptime is_last) {
                    w.end = end;
                    return;
                }
            } else {
                if (@field(value.*, fname)) |v| {
                    try emitFieldValueReg(@typeInfo(F).optional.child, validate_utf8, w, &buf, &end, &cap, pfx, v, depth, if (is_last) "}" else "");
                    if (comptime is_last) {
                        w.end = end;
                        return;
                    }
                } else if (comptime is_last) {
                    try writeLitReg(w, &buf, &end, &cap, "}");
                    w.end = end;
                    return;
                }
            }
            idx += 1;
        }
    }

    if (comptime emit_close_brace) {
        try writeLitReg(w, &buf, &end, &cap, "}");
    }
    w.end = end;
}

fn encodeMap(comptime M: type, comptime validate_utf8: bool, noalias w: *std.Io.Writer, noalias value: *const M, depth: usize) EncodeError!void {
    if (value.entries.len > M.max_entries) return error.MaxItemsExceeded;
    for (value.entries, 0..) |entry, i| {
        if (comptime validate_utf8) {
            if (!std.unicode.utf8ValidateSlice(entry.key)) return error.InvalidText;
        }
        for (value.entries[0..i]) |prev| {
            if (prev.key.len == entry.key.len and std.mem.eql(u8, prev.key, entry.key)) {
                return error.DuplicateKey;
            }
        }
    }
    try writeByte(w, '{');
    for (value.entries, 0..) |entry, i| {
        if (i != 0) try writeByte(w, ',');
        try writeString(false, w, entry.key);
        try writeByte(w, ':');
        try encodeValue(M.Value, validate_utf8, w, entry.value, depth + 1);
    }
    try writeByte(w, '}');
}

fn encodeStruct(comptime S: type, comptime validate_utf8: bool, noalias w: *std.Io.Writer, noalias value: *const S, depth: usize) EncodeError!void {
    if (depth >= diag.max_depth) return error.DepthLimit;
    if (comptime meta.isMap(S)) {
        return encodeMap(S, validate_utf8, w, value, depth);
    }
    comptime @setEvalBranchQuota(2_000_000);

    // Fast path for bounded fixed-shape structs (e.g. FixedTelemetry): single
    // buffer check, zero per-field bounds checks or w.end reloads.
    if (comptime maxFixedBytes(S)) |max_bytes| {
        const fixed_depth = comptime maxFixedContainerDepth(S);
        if (depth + fixed_depth <= diag.max_depth and w.buffer.len - w.end >= max_bytes) {
            @branchHint(.likely);
            w.end += if (comptime fixedCanFail(S))
                try encodeFixedUnchecked(S, w.buffer.ptr + w.end, value.*)
            else
                encodeFixedUnchecked(S, w.buffer.ptr + w.end, value.*);
            return;
        }
    }

    const s = @typeInfo(S).@"struct";
    if (comptime s.field_names.len == 0) {
        try writeAll(w, "{}");
        return;
    }

    const sm = comptime meta.structMeta(S);
    const first_req_idx: usize = comptime blk: {
        for (sm.fields, 0..) |fm, idx| {
            if (fm.required) break :blk idx;
        }
        break :blk s.field_names.len;
    };

    if (comptime first_req_idx == 0) {
        return encodeStructFields(S, validate_utf8, w, value, depth + 1, 0, "{\"", true);
    }

    try writeByte(w, '{');
    var first = true;
    inline for (s.field_names[0..first_req_idx], s.field_types[0..first_req_idx]) |fname, F| {
        if (@field(value.*, fname)) |v| {
            if (!first) try writeByte(w, ',');
            first = false;
            try emitFieldValue(@typeInfo(F).optional.child, validate_utf8, w, comptime "\"" ++ escapedLiteral(fname) ++ "\":", v, depth + 1, "");
        }
    }
    if (comptime first_req_idx < s.field_names.len) {
        const fname = s.field_names[first_req_idx];
        const F = s.field_types[first_req_idx];
        const is_last = first_req_idx + 1 == s.field_names.len;
        if (!first) try writeByte(w, ',');
        try emitFieldValue(F, validate_utf8, w, comptime "\"" ++ escapedLiteral(fname) ++ "\":", @field(value.*, fname), depth + 1, if (is_last) "}" else "");
        if (comptime is_last) return;
        return encodeStructFields(S, validate_utf8, w, value, depth + 1, first_req_idx + 1, ",\"", true);
    }
    try writeByte(w, '}');
}

/// Hot register-resident loop for slices of floats, ints, or bools.
/// Keeps `buf`, `end`, and `cap` in registers across all elements, avoiding
/// per-element `w.end` memory reloads and separate comma bounds checks.
fn encodeFlatScalarSlice(comptime Child: type, noalias w: *std.Io.Writer, items: []const Child, comptime close_suffix: []const u8) EncodeError!void {
    if (items.len == 0) {
        try writeAll(w, comptime "[" ++ close_suffix);
        return;
    }

    const elem_max: usize = comptime switch (@typeInfo(Child)) {
        .bool => 5,
        .int => maxIntBytes(Child),
        .float => zmij.min_buf_len,
        else => unreachable,
    };

    try writeByte(w, '[');
    var buf = w.buffer.ptr;
    var end = w.end;
    var cap = w.buffer.len;

    for (items, 0..) |item, i| {
        if (comptime @typeInfo(Child) == .float) {
            if (!std.math.isFinite(item)) {
                w.end = end;
                return error.NonFinite;
            }
        }

        if (cap - end >= elem_max + 1) {
            @branchHint(.likely);
            if (i != 0) {
                buf[end] = ',';
                end += 1;
            }
            switch (@typeInfo(Child)) {
                .bool => {
                    if (item) {
                        buf[end..][0..4].* = "true".*;
                        end += 4;
                    } else {
                        buf[end..][0..5].* = "false".*;
                        end += 5;
                    }
                },
                .int => {
                    end += formatIntUnchecked(Child, buf + end, item);
                },
                .float => {
                    end += @call(.always_inline, zmij.formatFinite, .{ Child, buf + end, item });
                },
                else => unreachable,
            }
        } else {
            @branchHint(.unlikely);
            w.end = end;
            if (i != 0) try writeByte(w, ',');
            switch (@typeInfo(Child)) {
                .bool => {
                    if (item) {
                        try writeAll(w, "true");
                    } else {
                        try writeAll(w, "false");
                    }
                },
                .int => try writeInt(Child, w, item),
                .float => try writeFloat(Child, w, item),
                else => unreachable,
            }
            buf = w.buffer.ptr;
            end = w.end;
            cap = w.buffer.len;
        }
    }

    if (cap - end >= close_suffix.len) {
        @branchHint(.likely);
        buf[end..][0..close_suffix.len].* = close_suffix.*;
        w.end = end + close_suffix.len;
        return;
    }
    w.end = end;
    return writeAllSlow(w, close_suffix);
}

fn encodeSliceNonEmpty(comptime Child: type, comptime validate_utf8: bool, noalias w: *std.Io.Writer, items: []const Child, depth: usize, comptime suffix: []const u8) EncodeError!void {
    if (depth >= diag.max_depth) return error.DepthLimit;

    const close_suffix = comptime "]" ++ suffix;
    if (comptime meta.isFlatScalar(Child)) {
        return encodeFlatScalarSlice(Child, w, items, close_suffix);
    }

    try writeByte(w, '[');
    if (comptime @typeInfo(Child) == .@"struct") {
        try encodeStruct(Child, validate_utf8, w, &items[0], depth + 1);
        for (items[1..]) |*item| {
            try writeByte(w, ',');
            try encodeStruct(Child, validate_utf8, w, item, depth + 1);
        }
    } else {
        try encodeValue(Child, validate_utf8, w, items[0], depth + 1);
        for (items[1..]) |item| {
            try writeByte(w, ',');
            try encodeValue(Child, validate_utf8, w, item, depth + 1);
        }
    }
    try writeAll(w, close_suffix);
}

fn encodeSlice(comptime Child: type, comptime validate_utf8: bool, noalias w: *std.Io.Writer, items: []const Child, depth: usize) EncodeError!void {
    if (depth >= diag.max_depth) return error.DepthLimit;

    if (comptime meta.isFlatScalar(Child)) {
        return encodeFlatScalarSlice(Child, w, items, "]");
    }

    if (items.len == 0) {
        try writeAll(w, "[]");
        return;
    }

    try writeByte(w, '[');
    if (comptime @typeInfo(Child) == .@"struct") {
        try encodeStruct(Child, validate_utf8, w, &items[0], depth + 1);
        for (items[1..]) |*item| {
            try writeByte(w, ',');
            try encodeStruct(Child, validate_utf8, w, item, depth + 1);
        }
    } else {
        try encodeValue(Child, validate_utf8, w, items[0], depth + 1);
        for (items[1..]) |item| {
            try writeByte(w, ',');
            try encodeValue(Child, validate_utf8, w, item, depth + 1);
        }
    }
    try writeByte(w, ']');
}

fn encodeValue(comptime T: type, comptime validate_utf8: bool, noalias w: *std.Io.Writer, value: T, depth: usize) EncodeError!void {
    switch (@typeInfo(T)) {
        .bool => {
            if (value) {
                try writeAll(w, "true");
            } else {
                try writeAll(w, "false");
            }
        },
        .int => try writeInt(T, w, value),
        .float => try writeFloat(T, w, value),
        .@"enum" => {
            const info = @typeInfo(T).@"enum";
            if (comptime info.field_names.len <= 16) {
                switch (value) {
                    inline else => |tag| try writeAll(w, comptime "\"" ++ escapedLiteral(@tagName(tag)) ++ "\""),
                }
            } else {
                try writeAll(w, enumJsonLiteral(T, value));
            }
        },
        .optional => |o| {
            if (value) |v| {
                try encodeValue(o.child, validate_utf8, w, v, depth);
            } else {
                try writeAll(w, "null");
            }
        },
        .pointer => |p| {
            if (comptime meta.isText(T)) return writeString(validate_utf8, w, value);
            try encodeSlice(p.child, validate_utf8, w, value, depth);
        },
        .array => |a| {
            if (comptime maxFixedBytes(T)) |max_bytes| {
                const fixed_depth = comptime maxFixedContainerDepth(T);
                if (depth + fixed_depth <= diag.max_depth and w.buffer.len - w.end >= max_bytes) {
                    @branchHint(.likely);
                    w.end += if (comptime fixedCanFail(T))
                        try encodeFixedUnchecked(T, w.buffer.ptr + w.end, value)
                    else
                        encodeFixedUnchecked(T, w.buffer.ptr + w.end, value);
                    return;
                }
            }
            try encodeSlice(a.child, validate_utf8, w, &value, depth);
        },
        .@"struct" => try encodeStruct(T, validate_utf8, w, &value, depth),
        .@"union" => {
            if (depth >= diag.max_depth) return error.DepthLimit;
            comptime @setEvalBranchQuota(2_000_000);
            const um = comptime meta.unionMeta(T);
            switch (value) {
                inline else => |payload, tag| {
                    const Payload = @TypeOf(payload);
                    const ps = @typeInfo(Payload).@"struct";
                    const psm = comptime meta.structMeta(Payload);
                    const tag_hdr = comptime "{\"" ++ escapedLiteral(um.discriminator) ++ "\":\"" ++ escapedLiteral(@tagName(tag)) ++ "\"";
                    if (comptime ps.field_names.len == 0) {
                        try writeAll(w, tag_hdr ++ "}");
                    } else if (comptime psm.fields[0].required) {
                        try encodeStructFields(Payload, validate_utf8, w, &payload, depth + 1, 0, tag_hdr ++ ",\"", true);
                    } else {
                        try writeAll(w, tag_hdr);
                        try encodeStructFields(Payload, validate_utf8, w, &payload, depth + 1, 0, ",\"", true);
                    }
                },
            }
        },
        else => unreachable,
    }
}

// ============================================================================
// Unit tests for UTF-8 validation, odd-width ints, SIMD escapes, and tiny buffers
// ============================================================================

test "Keiser-Lemire SIMD UTF-8 validator matches std.unicode.utf8ValidateSlice on edge cases" {
    const testing = std.testing;

    // Valid strings of various lengths straddling 16/32/64 byte boundaries
    const valid_samples = [_][]const u8{
        "",
        "a",
        "hello world",
        "café",
        "東京 notes 🚲",
        "0123456789abcdef0123456789abcdeé", // 2-byte straddling 32B boundary (at 31..32)
        "0123456789abcdef0123456789abcd東", // 3-byte straddling 32B boundary (at 30..32)
        "0123456789abcdef0123456789abcde東", // 3-byte straddling 32B boundary (at 31..33)
        "0123456789abcdef0123456789abc🚲", // 4-byte straddling 32B boundary (at 29..32)
        "0123456789abcdef0123456789abcd🚲", // 4-byte straddling 32B boundary (at 30..33)
        "0123456789abcdef0123456789abcde🚲", // 4-byte straddling 32B boundary (at 31..34)
        "Line one \"quoted\" \\path\\to\\file\nLine two\twith café and 東京 notes 🚲.",
        "Another paragraph with \"nested\" escapes\\n\\t and multilingual text: Débora, Aimée, 橋本.",
        "\x7f\xc2\x80\xdf\xbf\xe0\xa0\x80\xed\x9f\xbf\xee\x80\x80\xef\xbf\xbf\xf0\x90\x80\x80\xf4\x8f\xbf\xbf",
    };
    for (valid_samples) |s| {
        try testing.expect(validateUtf8(s));
        try testing.expectEqual(std.unicode.utf8ValidateSlice(s), validateUtf8(s));
    }

    // Invalid sequences at start, middle, 32-byte boundary, and EOF
    const bad_seqs = [_][]const u8{
        "\x80",
        "\xbf",
        "\xc0\x80",
        "\xc1\xbf",
        "\xc2",
        "\xc2\x00",
        "\xc2\xc2\x80",
        "\xe0\x80\x80",
        "\xe0\x9f\xbf",
        "\xe1\x80",
        "\xe1\x80\x80\x80",
        "\xed\xa0\x80",
        "\xed\xbf\xbf",
        "\xf0\x80\x80\x80",
        "\xf0\x8f\xbf\xbf",
        "\xf0\x90\x80",
        "\xf0\x90\x80\x80\x80",
        "\xf4\x90\x80\x80",
        "\xf5\x80\x80\x80",
        "\xfe",
        "\xff",
    };

    var pad_buf: [128]u8 = undefined;
    for (bad_seqs) |bad| {
        try testing.expect(!validateUtf8(bad));
        for ([_]usize{ 0, 1, 15, 16, 29, 30, 31, 32, 33, 63, 64 }) |prefix| {
            for ([_]usize{ 0, 1, 3, 16, 32 }) |suffix| {
                @memset(pad_buf[0..prefix], 'a');
                @memcpy(pad_buf[prefix..][0..bad.len], bad);
                @memset(pad_buf[prefix + bad.len ..][0..suffix], 'b');
                const slice = pad_buf[0 .. prefix + bad.len + suffix];
                try testing.expectEqual(std.unicode.utf8ValidateSlice(slice), validateUtf8(slice));
                try testing.expect(!validateUtf8(slice));
            }
        }
    }
}

test "odd-width integers and tiny streaming buffer fallback" {
    const testing = std.testing;
    var buf: [32]u8 = undefined;

    // 1-bit signed/unsigned, odd widths, minInt/maxInt
    try testing.expectEqualStrings("0", buf[0..formatIntUnchecked(u1, &buf, 0)]);
    try testing.expectEqualStrings("1", buf[0..formatIntUnchecked(u1, &buf, 1)]);
    try testing.expectEqualStrings("0", buf[0..formatIntUnchecked(i1, &buf, 0)]);
    try testing.expectEqualStrings("-1", buf[0..formatIntUnchecked(i1, &buf, -1)]);
    try testing.expectEqualStrings("-64", buf[0..formatIntUnchecked(i7, &buf, -64)]);
    try testing.expectEqualStrings("63", buf[0..formatIntUnchecked(i7, &buf, 63)]);
    try testing.expectEqualStrings("127", buf[0..formatIntUnchecked(u7, &buf, 127)]);
    try testing.expectEqualStrings("-128", buf[0..formatIntUnchecked(i8, &buf, -128)]);
    try testing.expectEqualStrings("255", buf[0..formatIntUnchecked(u8, &buf, 255)]);
    try testing.expectEqualStrings("-4294967296", buf[0..formatIntUnchecked(i33, &buf, -4294967296)]);
    try testing.expectEqualStrings("-9223372036854775808", buf[0..formatIntUnchecked(i64, &buf, std.math.minInt(i64))]);
    try testing.expectEqualStrings("9223372036854775807", buf[0..formatIntUnchecked(i64, &buf, std.math.maxInt(i64))]);
    try testing.expectEqualStrings("18446744073709551615", buf[0..formatIntUnchecked(u64, &buf, std.math.maxInt(u64))]);

    // Tiny fixed buffers: test WriteFailed vs exact fit and slow path UTF-8 rejection
    const sample = "Line one \"quoted\" \\path\x01\nwith café and 東京 🚲 and 0123456789abcdef0123456789abcdef";
    var alloc_w = std.Io.Writer.Allocating.init(testing.allocator);
    defer alloc_w.deinit();
    try writeJsonString(&alloc_w.writer, sample);

    // Exact-sized fixed buffer should succeed via fast or slow path identically
    const exact_buf = try testing.allocator.alloc(u8, alloc_w.written().len);
    defer testing.allocator.free(exact_buf);
    var exact_w = std.Io.Writer.fixed(exact_buf);
    try writeJsonString(&exact_w, sample);
    try testing.expectEqualStrings(alloc_w.written(), exact_w.buffered());

    // 1 byte too short must return WriteFailed
    var short_w = std.Io.Writer.fixed(exact_buf[0 .. alloc_w.written().len - 1]);
    try testing.expectError(error.WriteFailed, writeJsonString(&short_w, sample));

    // Invalid UTF-8 on tiny buffer must still return InvalidText (not WriteFailed)
    var tiny_buf: [2]u8 = undefined;
    var tiny_w = std.Io.Writer.fixed(&tiny_buf);
    try testing.expectError(error.InvalidText, writeJsonString(&tiny_w, "0123456789abcdef0123456789abcdef\xff"));
}

test "sequential and non-sequential enums with signed and wide backing ints" {
    const testing = std.testing;

    const SeqI8 = enum(i8) { a = 0, b = 1, c = 2 };
    const SeqI32 = enum(i32) { alpha = 0, beta = 1, gamma = 2 };
    const SeqU128 = enum(u128) { zero = 0, one = 1, two = 2 };
    const SeqI128 = enum(i128) { first = 0, second = 1 };
    const SeqU0 = enum(u0) { only = 0 };
    const SeqI1 = enum(i1) { z = 0 };
    const NegI8 = enum(i8) { neg = -1, zero = 0, pos = 1 };
    const WideNonSeq = enum(u128) { low = 0, high = (@as(u128, 1) << 100) };

    const Box = struct {
        a: SeqI8,
        b: SeqI32,
        c: SeqU128,
        d: SeqI128,
        e: SeqU0,
        f: SeqI1,
        g: NegI8,
        h: WideNonSeq,
    };

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();

    // Test standalone enum encoding
    try encode(SeqI8, &out.writer, .b);
    try testing.expectEqualStrings("\"b\"", out.written());
    out.clearRetainingCapacity();

    try encode(SeqI32, &out.writer, .gamma);
    try testing.expectEqualStrings("\"gamma\"", out.written());
    out.clearRetainingCapacity();

    try encode(SeqU128, &out.writer, .two);
    try testing.expectEqualStrings("\"two\"", out.written());
    out.clearRetainingCapacity();

    try encode(NegI8, &out.writer, .neg);
    try testing.expectEqualStrings("\"neg\"", out.written());
    out.clearRetainingCapacity();

    // Test inside a fixed-shape struct (exercises encodeFixedUnchecked too)
    try encode(Box, &out.writer, .{
        .a = .c,
        .b = .beta,
        .c = .one,
        .d = .second,
        .e = .only,
        .f = .z,
        .g = .neg,
        .h = .high,
    });
    try testing.expectEqualStrings(
        "{\"a\":\"c\",\"b\":\"beta\",\"c\":\"one\",\"d\":\"second\",\"e\":\"only\",\"f\":\"z\",\"g\":\"neg\",\"h\":\"high\"}",
        out.written(),
    );
}

test "exhaustive 1-byte, 2-byte, and boundary 3/4-byte UTF-8 SIMD parity" {
    const testing = std.testing;

    // All 256 single bytes at multiple offsets straddling 16B and 32B boundaries
    var buf: [64]u8 = undefined;
    for ([_]usize{ 0, 15, 16, 31, 32 }) |off| {
        for (0..256) |b0| {
            @memset(buf[0..off], 'x');
            buf[off] = @intCast(b0);
            const s = buf[0 .. off + 1];
            try testing.expectEqual(std.unicode.utf8ValidateSlice(s), validateUtf8(s));
        }
    }

    // All 65,536 2-byte pairs (both standalone and straddling boundary at offset 15 & 31)
    for ([_]usize{ 0, 15, 31 }) |off| {
        @memset(buf[0..off], 'a');
        for (0..256) |b0| {
            buf[off] = @intCast(b0);
            for (0..256) |b1| {
                buf[off + 1] = @intCast(b1);
                const s = buf[0 .. off + 2];
                try testing.expectEqual(std.unicode.utf8ValidateSlice(s), validateUtf8(s));
            }
        }
    }

    // All (b0, b1) prefixes with representative 3rd and 4th bytes for 3B/4B leads
    for ([_]usize{ 0, 14, 15, 30, 31 }) |off| {
        @memset(buf[0..off], 'a');
        for (0xe0..0xf6) |b0| {
            buf[off] = @intCast(b0);
            for (0..256) |b1| {
                buf[off + 1] = @intCast(b1);
                for ([_]u8{ 0x00, 0x7f, 0x80, 0xbf, 0xc0 }) |b2| {
                    buf[off + 2] = b2;
                    const s3 = buf[0 .. off + 3];
                    try testing.expectEqual(std.unicode.utf8ValidateSlice(s3), validateUtf8(s3));

                    buf[off + 3] = 0x80;
                    const s4 = buf[0 .. off + 4];
                    try testing.expectEqual(std.unicode.utf8ValidateSlice(s4), validateUtf8(s4));
                }
            }
        }
    }
}

test "small streaming buffers preserve exact output and UTF-8 safety invariants" {
    const testing = std.testing;

    const CapturingStream = struct {
        const Self = @This();
        out: std.ArrayList(u8) = .empty,
        alloc: std.mem.Allocator,
        interface: std.Io.Writer = undefined,

        fn init(self: *Self, buf: []u8) void {
            self.interface = .{
                .vtable = &.{
                    .drain = drain,
                    .flush = std.Io.Writer.defaultFlush,
                    .rebase = std.Io.Writer.defaultRebase,
                },
                .buffer = buf,
                .end = 0,
            };
        }

        fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Self = @fieldParentPtr("interface", io_w);
            if (io_w.end > 0) {
                self.out.appendSlice(self.alloc, io_w.buffer[0..io_w.end]) catch return error.WriteFailed;
                io_w.end = 0;
            }
            var written: usize = 0;
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |slice| {
                    self.out.appendSlice(self.alloc, slice) catch return error.WriteFailed;
                    written += slice.len;
                }
                const last = data[data.len - 1];
                for (0..splat) |_| {
                    self.out.appendSlice(self.alloc, last) catch return error.WriteFailed;
                    written += last.len;
                }
            }
            return written;
        }
    };

    const valid_cases = [_][]const u8{
        "",
        "a",
        "\"",
        "\"leading escape and long ASCII tail 0123456789abcdef0123456789abcdef",
        "The quick brown fox jumps over the lazy dog while scanning clean ASCII bytes at full SIMD throughput.",
        "Line one \"quoted\" \\path\\to\\file\nLine two\twith café and 東京 notes 🚲 and \x00\x07\x0b\x1f controls.",
        "東京のカフェでDéboraとAiméeが橋本と日本語テキストを検証する — café, naïve, résumé, über, 東京, 大阪, 🚲🚀✨.",
        "é\"quoted\"東京\\slash\n🚲",
    };

    var backing: [256]u8 = undefined;
    for (valid_cases) |sample| {
        var expected = std.Io.Writer.Allocating.init(testing.allocator);
        defer expected.deinit();
        try writeJsonString(&expected.writer, sample);

        for ([_]usize{ 0, 1, 2, 3, 4, 7, 15, 16, 31, 32, 33, 64, 256 }) |cap| {
            var stream = CapturingStream{ .alloc = testing.allocator };
            defer stream.out.deinit(testing.allocator);
            stream.init(backing[0..cap]);
            try writeJsonString(&stream.interface, sample);
            try stream.interface.flush();
            try testing.expectEqualStrings(expected.written(), stream.out.items);

            stream.out.clearRetainingCapacity();
            stream.init(backing[0..cap]);
            try writeValidatedJsonString(&stream.interface, sample);
            try stream.interface.flush();
            try testing.expectEqualStrings(expected.written(), stream.out.items);
        }
    }

    // Invalid UTF-8 cases: never emit invalid UTF-8 bytes to streaming sink,
    // and always return error.InvalidText (never error.WriteFailed) on tiny fixed buffers.
    const invalid_cases = [_][]const u8{
        "\xff",
        "\"\xff",
        "a\xff\"b",
        "0123456789abcdef0123456789abcdef\xff",
        "0123456789abcdef0123456789abcde\xc2\"after",
        "hello \"world\" and then 0123456789abcdef0123456789abcdef\xed\xa0\x80tail",
        "é\"quoted\" \xf4\x90\x80\x80 0123456789abcdef0123456789abcdef",
        "\"0123456789abcdef0123456789abcdef\" \x80",
    };

    for (invalid_cases) |bad| {
        // Streaming writers with small buffers must reject with InvalidText and
        // never emit any invalid UTF-8 bytes before failing.
        for ([_]usize{ 0, 1, 2, 4, 16, 32, 64 }) |cap| {
            var stream = CapturingStream{ .alloc = testing.allocator };
            defer stream.out.deinit(testing.allocator);
            stream.init(backing[0..cap]);
            try testing.expectError(error.InvalidText, writeJsonString(&stream.interface, bad));
            // Any already-emitted bytes (both drained and buffered) must be valid UTF-8.
            try testing.expect(std.unicode.utf8ValidateSlice(stream.out.items));
            try testing.expect(std.unicode.utf8ValidateSlice(stream.interface.buffered()));
        }

        // Tiny fixed buffers must return InvalidText (not WriteFailed).
        for ([_]usize{ 0, 1, 2, 4, 8, 16, 32 }) |cap| {
            var fixed_w = std.Io.Writer.fixed(backing[0..cap]);
            try testing.expectError(error.InvalidText, writeJsonString(&fixed_w, bad));
        }

        // Large fixed buffer (exercises writeStringLong & writeStringLongUtf8):
        // MUST reject with InvalidText and leave w.end untouched!
        var big_buf: [512]u8 = undefined;
        var big_w = std.Io.Writer.fixed(&big_buf);
        try big_w.writeAll("prefix:");
        const saved_end = big_w.end;
        try testing.expectError(error.InvalidText, writeJsonString(&big_w, bad));
        try testing.expectEqual(saved_end, big_w.end);
    }
}

test "fused SIMD UTF-8 boundary lengths and multi-run struct error/fallback invariants" {
    const testing = std.testing;

    // Lengths 16..37 and 63..66 straddling 16B/32B boundaries with & without escapes
    const bad_tails = [_][]const u8{
        "\xc2",
        "\xe0\xa0",
        "\xf0\x90\x80",
        "\xed\xa0\x80",
        "\xf4\x90\x80\x80",
        "\x80",
        "\xff",
    };
    var scratch: [128]u8 = undefined;
    var out_buf: [512]u8 = undefined;
    for ([_]usize{ 0, 1, 2, 15, 16, 17, 18, 30, 31, 32, 33, 34, 35, 63, 64, 65 }) |pfx_len| {
        for (bad_tails) |bt| {
            // Plain prefix + bad tail
            @memset(scratch[0..pfx_len], 'a');
            @memcpy(scratch[pfx_len..][0..bt.len], bt);
            const s1 = scratch[0 .. pfx_len + bt.len];
            var w1 = std.Io.Writer.fixed(&out_buf);
            try testing.expectError(error.InvalidText, writeJsonString(&w1, s1));
            try testing.expectEqual(@as(usize, 0), w1.end);

            // Escaped prefix + bad tail
            if (pfx_len >= 4) {
                scratch[1] = '"';
                scratch[3] = '\n';
                var w2 = std.Io.Writer.fixed(&out_buf);
                try testing.expectError(error.InvalidText, writeJsonString(&w2, s1));
                try testing.expectEqual(@as(usize, 0), w2.end);
            }

            // Valid UTF-8 prefix (`é`) + ASCII + bad tail
            if (pfx_len >= 4) {
                @memset(scratch[0..pfx_len], 'a');
                scratch[0] = 0xc3;
                scratch[1] = 0xa9;
                @memcpy(scratch[pfx_len..][0..bt.len], bt);
                var w3 = std.Io.Writer.fixed(&out_buf);
                try testing.expectError(error.InvalidText, writeJsonString(&w3, s1));
                try testing.expectEqual(@as(usize, 0), w3.end);
            }
        }
    }

    // Multi-run struct with floats, strings, optionals, and empty slices:
    // test NonFinite, InvalidText, and small-buffer fallback (encodeStructRunSlow).
    const MultiRun = struct {
        a: u32,
        b: i16,
        c: bool,
        s1: []const u8,
        d: f64,
        e: enum { x, y, z },
        s2: ?[]const u8,
        items: []const u32,
    };

    const good = MultiRun{
        .a = 42,
        .b = -7,
        .c = true,
        .s1 = "café",
        .d = 3.5,
        .e = .y,
        .s2 = null,
        .items = &.{},
    };
    var alloc_w = std.Io.Writer.Allocating.init(testing.allocator);
    defer alloc_w.deinit();
    try encode(MultiRun, &alloc_w.writer, good);
    try testing.expectEqualStrings(
        "{\"a\":42,\"b\":-7,\"c\":true,\"s1\":\"café\",\"d\":3.5,\"e\":\"y\",\"s2\":null,\"items\":[]}",
        alloc_w.written(),
    );

    // NonFinite inside second fixed run returns error.NonFinite
    var bad_float = good;
    bad_float.d = std.math.nan(f64);
    var wf = std.Io.Writer.fixed(&out_buf);
    try testing.expectError(error.NonFinite, encode(MultiRun, &wf, bad_float));

    // Invalid UTF-8 in short string after first fixed run returns error.InvalidText
    var bad_str = good;
    bad_str.s1 = "ok\xff";
    var ws = std.Io.Writer.fixed(&out_buf);
    try testing.expectError(error.InvalidText, encode(MultiRun, &ws, bad_str));

    // Exact-size fixed buffer exercises encodeStructRunSlow fallback cleanly
    const exact = try testing.allocator.alloc(u8, alloc_w.written().len);
    defer testing.allocator.free(exact);
    var we = std.Io.Writer.fixed(exact);
    try encode(MultiRun, &we, good);
    try testing.expectEqualStrings(alloc_w.written(), we.buffered());
}

test "encodeWithMode trusted UTF-8 vs strict UTF-8 across short, long, and tiny buffers" {
    const testing = std.testing;

    const Payload = struct {
        opt_lead: ?[]const u8 = null,
        short_s: []const u8,
        long_s: []const u8,
        mut_s: []u8,
        items: []const []const u8,
        score: f64,
    };

    var mut_valid = "café\t\"ok\"".*;
    const valid = Payload{
        .opt_lead = "東京🚲",
        .short_s = "café",
        .long_s = "東京の夜行列車で旅をしながら、美しい海岸線と古い街並みを眺める時間は格別です。 \"quoted\" \\path\n\t\x00\x1f 🚲🚆✨",
        .mut_s = &mut_valid,
        .items = &.{
            "",
            "plain ascii",
            "0123456789abcdef0123456789abcdef",
            "Débora, Aimée, 橋本 — 0123456789abcdef0123456789abcdef",
            "\"esc\"\\\x01\x08\x0c\n\r\t\x1f",
        },
        .score = 42.5,
    };

    var strict_default = std.Io.Writer.Allocating.init(testing.allocator);
    defer strict_default.deinit();
    try encode(Payload, &strict_default.writer, valid);

    var strict_mode = std.Io.Writer.Allocating.init(testing.allocator);
    defer strict_mode.deinit();
    try encodeWithMode(Payload, true, &strict_mode.writer, valid);
    try testing.expectEqualStrings(strict_default.written(), strict_mode.written());

    var trusted_mode = std.Io.Writer.Allocating.init(testing.allocator);
    defer trusted_mode.deinit();
    try encodeWithMode(Payload, false, &trusted_mode.writer, valid);
    try testing.expectEqualStrings(strict_default.written(), trusted_mode.written());

    // Exact-size fixed buffer exercises streaming fallback identically in both modes
    const exact = try testing.allocator.alloc(u8, strict_default.written().len);
    defer testing.allocator.free(exact);
    var wf_trusted = std.Io.Writer.fixed(exact);
    try encodeWithMode(Payload, false, &wf_trusted, valid);
    try testing.expectEqualStrings(strict_default.written(), wf_trusted.buffered());

    // Raw high bytes + all control chars < 0x20, '"', '\\' in trusted mode:
    // strict mode rejects with InvalidText; trusted mode passes raw high bytes through
    // while strictly escaping every control char, quote, and backslash.
    const invalid_cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = "\xff", .expected = "\"\xff\"" },
        .{ .raw = "\xed\xa0\x80", .expected = "\"\xed\xa0\x80\"" },
        .{ .raw = "\xc0\x80", .expected = "\"\xc0\x80\"" },
        .{ .raw = "a\xff\"\\\n\x00\x1fb", .expected = "\"a\xff\\\"\\\\\\n\\u0000\\u001fb\"" },
        .{
            .raw = "0123456789abcdef0123456789abcdef\xff\xfe\"\\\t\x07tail",
            .expected = "\"0123456789abcdef0123456789abcdef\xff\xfe\\\"\\\\\\t\\u0007tail\"",
        },
        .{
            .raw = "0123456789abcdef0123456789abcdef\xed\xa0\x80_0123456789abcdef",
            .expected = "\"0123456789abcdef0123456789abcdef\xed\xa0\x80_0123456789abcdef\"",
        },
    };
    const StrBox = struct { s: []const u8 };
    for (invalid_cases) |tc| {
        var w_strict = std.Io.Writer.Allocating.init(testing.allocator);
        defer w_strict.deinit();
        try testing.expectError(error.InvalidText, encodeWithMode([]const u8, true, &w_strict.writer, tc.raw));
        try testing.expectError(error.InvalidText, encodeWithMode(StrBox, true, &w_strict.writer, .{ .s = tc.raw }));

        var w_trusted = std.Io.Writer.Allocating.init(testing.allocator);
        defer w_trusted.deinit();
        try encodeWithMode([]const u8, false, &w_trusted.writer, tc.raw);
        try testing.expectEqualStrings(tc.expected, w_trusted.written());

        // Tiny fixed buffers: strict returns InvalidText, trusted returns WriteFailed (never calls validateUtf8).
        var tiny_backing: [64]u8 = undefined;
        for ([_]usize{ 0, 1, 2, 4, 8, 16 }) |cap| {
            if (cap >= tc.expected.len) continue;
            var fw_strict = std.Io.Writer.fixed(tiny_backing[0..cap]);
            try testing.expectError(error.InvalidText, encodeWithMode([]const u8, true, &fw_strict, tc.raw));
            var fw_trusted = std.Io.Writer.fixed(tiny_backing[0..cap]);
            try testing.expectError(error.WriteFailed, encodeWithMode([]const u8, false, &fw_trusted, tc.raw));
        }
    }

    // NonFinite still strictly enforced in trusted UTF-8 mode
    var bad_float = valid;
    bad_float.score = std.math.inf(f64);
    var nf_buf: [512]u8 = undefined;
    var nf_w = std.Io.Writer.fixed(&nf_buf);
    try testing.expectError(error.NonFinite, encodeWithMode(Payload, false, &nf_w, bad_float));
}
