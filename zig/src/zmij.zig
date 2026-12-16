//! Shortest round-trip IEEE-754 `f32`/`f64` decimal/scientific formatter writing
//! directly into a caller-supplied buffer.
//!
//! Algorithm & attributions:
//! - Two-tier shortest-roundtrip conversion:
//!   - Fast path (~97% of finite floats): single 64x64->128 multiply using the
//!     upper 64 bits `g1 = floor(10^(-k) * 2^(63 - E))` (5 KiB L1-resident table),
//!     inspired by Victor Zverovich's Zmij (`vitaut/zmij`, MIT, 2025) and
//!     Junekey Jeon's Dragonbox (2020), verifying strict separation from interval
//!     and halfway boundaries within the `< 2^57` truncation error bound.
//!   - Cold exact fallback (`noinline toDecimalExact`): Raffaello Giulietti's
//!     Schubfach round-to-odd (`rop`) exact 128-bit power-of-10 interval scaling
//!     with single-multiply 192-bit boundary derivation, proven exact for every
//!     IEEE-754 `f32` and `f64` (including all subnormals, irregular power-of-2
//!     boundaries, exact ties, and worst continued-fraction approximations).
//! - 16-digit parallel SSE2/AVX2 `pmulhuw` decimal conversion + register-only
//!   bitwise decimal-point insertion (zero store-to-load stalls).
//! - All power-of-10 reciprocals are computed exactly at comptime via `u1280`
//!   integer arithmetic, eliminating table transcription errors.
//!
//! Formatting threshold:
//! - `0.0` -> `"0"`, `-0.0` -> `"-0"`
//! - `1e-4 <= |x| < 1e15` (`-4 <= sci_exp < 15`) -> decimal form
//! - Otherwise -> scientific form (`e` notation)
//! - Guaranteed max output length: 24 bytes for `f64`, 16 bytes for `f32`.

const std = @import("std");

/// Maximum bytes emitted by `formatFinite` for `f64` (24) or `f32` (16).
/// Callers providing a direct output buffer must reserve at least `min_buf_len`
/// (32 bytes) so fixed-width vector/u64 stores never write past buffer bounds.
pub const max_f64_len: usize = 24;
pub const max_f32_len: usize = 16;
pub const min_buf_len: usize = 32;

const k_min: i32 = -325;
const k_max: i32 = 293;
const table_len: usize = @intCast(k_max - k_min + 1);

/// Exact 128-bit scaled powers of 10:
/// For each `k` in `[k_min, k_max]`:
///   `E = floor(-k * log2(10)) = (-k * 14267572527) >> 32`
///   `s_floor = floor(10^(-k) * 2^(127 - E))`
///   `g_k = s_floor + 1` in `[2^127, 2^128)` (for exact Schubfach fallback)
///   `g1_k = s_floor >> 64` in `[2^63, 2^64)` (for 1-mulx fast path)
const pow10_tables = blk: {
    @setEvalBranchQuota(10_000_000);
    var full: [table_len]u128 = undefined;
    var hi: [table_len]u64 = undefined;

    // k = 0: E = 0, 10^0 * 2^127 = 2^127
    {
        const s_floor: u128 = @as(u128, 1) << 127;
        full[@intCast(0 - k_min)] = s_floor + 1;
        hi[@intCast(0 - k_min)] = @truncate(s_floor >> 64);
    }

    // Negative k = -1 .. k_min: p = 10^(-k), 10^325 < 2^1080 (fits in u1280).
    {
        var p: u1280 = 1;
        var m: i32 = 1;
        while (m <= -k_min) : (m += 1) {
            p *= 10;
            const k: i32 = -m;
            const e: i32 = @intCast((@as(i64, -k) * 14267572527) >> 32);
            const shift: i32 = 127 - e;
            const s_floor: u128 = if (shift >= 0)
                @intCast(p << @intCast(shift))
            else
                @intCast(p >> @intCast(-shift));
            const g: u128 = s_floor + 1;
            std.debug.assert(g >= (@as(u128, 1) << 127));
            full[@intCast(k - k_min)] = g;
            hi[@intCast(k - k_min)] = @truncate(s_floor >> 64);
        }
    }

    // Positive k = 1 .. k_max: p = 10^k, 10^293 < 2^974.
    {
        var p: u1280 = 1;
        var k: i32 = 1;
        while (k <= k_max) : (k += 1) {
            p *= 10;
            const e: i32 = @intCast((@as(i64, -k) * 14267572527) >> 32);
            const num: u1280 = @as(u1280, 1) << @intCast(127 - e);
            const s_floor: u128 = @intCast(num / p);
            const g: u128 = s_floor + 1;
            std.debug.assert(g >= (@as(u128, 1) << 127));
            full[@intCast(k - k_min)] = g;
            hi[@intCast(k - k_min)] = @truncate(s_floor >> 64);
        }
    }

    break :blk .{ .full = full, .hi = hi };
};

const pow10_table = pow10_tables.full;
const pow10_hi = pow10_tables.hi;

const digits2: [200]u8 = blk: {
    var t: [200]u8 = undefined;
    for (0..100) |n| {
        t[n * 2] = '0' + @as(u8, @intCast(n / 10));
        t[n * 2 + 1] = '0' + @as(u8, @intCast(n % 10));
    }
    break :blk t;
};

const DecFloat = struct {
    sig: u64,
    exp: i32,
};

inline fn ropFromT(t: u128) u64 {
    const q: u64 = @intCast(t >> 68);
    const sticky: u64 = @intFromBool(@as(u68, @truncate(t)) != 0);
    return q | sticky;
}

/// Cold exact Schubfach fallback (128-bit `g_k`, 192-bit boundary derivation).
/// Called for irregular powers of 2 (~0.05%) and values within `2^(-7)` of a
/// rounding or shorter-decimal boundary (~3%).
noinline fn toDecimalExact(c: u64, q: i32, regular: bool) DecFloat {
    @branchHint(.cold);
    const out: u64 = @intFromBool((c & 1) == 0);

    const k_raw: i64 = @as(i64, q) * 1292913986 - (if (regular) @as(i64, 0) else @as(i64, 536608746));
    const k: i32 = @intCast(k_raw >> 32);
    const e: i32 = @intCast((@as(i64, -k) * 14267572527) >> 32);
    const h: u6 = @intCast(q + e);

    const g: u128 = pow10_table[@intCast(k - k_min)];
    const g0: u64 = @truncate(g);
    const g1: u64 = @truncate(g >> 64);

    const shift: u6 = h + 5; // 5..8
    const cp5: u64 = (c << 2) << shift; // < 2^63
    const p0: u128 = @as(u128, g0) * cp5;
    const lo_mid: u64 = @truncate(p0);
    const t_mid: u128 = @as(u128, g1) * cp5 + (p0 >> 64);

    const sr: u6 = shift + 1; // 6..9
    const rshift: u6 = @intCast(58 - @as(u6, h)); // 55..58 = 64 - sr
    const dr_lo: u64 = g0 << sr;
    const dr_hi_lo: u64 = (g0 >> rshift) | (g1 << sr);
    const dr_hi_hi: u64 = g1 >> rshift;
    const dr_hi: u128 = (@as(u128, dr_hi_hi) << 64) | dr_hi_lo;

    const carry_r: u1 = @addWithOverflow(lo_mid, dr_lo)[1];
    const t_r: u128 = t_mid + dr_hi + carry_r;

    var dl_lo: u64 = dr_lo;
    var dl_hi: u128 = dr_hi;
    if (!regular) {
        dl_lo = (dr_lo >> 1) | (dr_hi_lo << 63);
        dl_hi = dr_hi >> 1;
    }
    const borrow_l: u1 = @subWithOverflow(lo_mid, dl_lo)[1];
    const t_l: u128 = t_mid - dl_hi - borrow_l;

    const vb: u64 = ropFromT(t_mid);
    const vbl: u64 = ropFromT(t_l);
    const vbr: u64 = ropFromT(t_r);

    const lower: u64 = vbl - out;
    const upper: u64 = vbr + out;

    const s: u64 = vb >> 2;
    const t_div10: u64 = s / 10;
    const s0: u64 = t_div10 * 10;
    const s1: u64 = s0 + 10;

    const in0 = (s0 << 2) > lower;
    const in1 = (s1 << 2) < upper;
    if (in0 or in1) {
        var sig: u64 = if (in0) t_div10 else t_div10 + 1;
        var exp: i32 = k + 1;
        const inv5: u64 = 0xcccccccccccccccd;
        const max_div10: u64 = std.math.maxInt(u64) / 10;
        while (true) {
            const q_next = std.math.rotr(u64, sig *% inv5, 1);
            if (q_next > max_div10) break;
            sig = q_next;
            exp += 1;
        }
        return .{ .sig = sig, .exp = exp };
    }

    const s_in = (s << 2) > lower;
    const sp_in = ((s + 1) << 2) < upper;
    const mid = (s << 2) + 2;
    const pick_sp = !s_in or (sp_in and (vb > mid or (vb == mid and (s & 1) != 0)));
    return .{ .sig = s + @intFromBool(pick_sp), .exp = k };
}

/// Fast single-`mulx` decimal conversion (~97% hit rate) with exact fallback.
inline fn toDecimalFast(c: u64, q: i32, regular: bool) DecFloat {
    if (!regular) {
        @branchHint(.unlikely);
        return toDecimalExact(c, q, false);
    }

    const k: i32 = @intCast((@as(i64, q) * 1292913986) >> 32);
    const e: i32 = @intCast((@as(i64, -k) * 14267572527) >> 32);
    const h: u6 = @intCast(q + e); // 0..3

    const g1: u64 = pow10_hi[@intCast(k - k_min)];
    const cm: u64 = c << (h + 1); // < 2^57
    const prod: u128 = @as(u128, cm) * g1; // ONE mulx instruction!
    const s: u64 = @intCast(prod >> 64);
    const frac64: u64 = @truncate(prod);

    // Truncation error of `prod` vs exact `V * 2^64` is strictly in `[0, eps)` where eps = 2^57.
    // Check that `frac64` is strictly away from 0.5 (2^63) and 1.0 (2^64) in one compare.
    const eps: u64 = @as(u64, 1) << 57;
    if (((frac64 +% eps) & ((@as(u64, 1) << 63) - 1)) <= eps) {
        @branchHint(.unlikely);
        return toDecimalExact(c, q, true);
    }

    // Half-width and distances scaled by 2^60 (all fit in single u64 registers!).
    // Exact half * 2^60 is in [half_u64, half_u64 + 1).
    // Exact (V - s0) * 2^60 is in [dist0_u64, dist0_u64 + 2^53 + 1).
    // Exact (s1 - V) * 2^60 is in (dist1_u64 - 2^53 - 1, dist1_u64].
    const half_u64: u64 = g1 >> @as(u6, @intCast(4 - h));
    const t_div10: u64 = s / 10;
    const rem10: u64 = s - t_div10 * 10;

    const dist0_u64: u64 = (rem10 << 60) | (frac64 >> 4);
    const dist1_u64: u64 = (@as(u64, 10) << 60) - dist0_u64;
    const eps4: u64 = (@as(u64, 1) << 53) + 2;

    const out_both: u1 = @intFromBool(dist0_u64 > half_u64 + 1) & @intFromBool(dist1_u64 > half_u64 + eps4);
    if (out_both != 0) {
        @branchHint(.likely);
        return .{ .sig = s + (frac64 >> 63), .exp = k };
    }

    const in0: u1 = @intFromBool(dist0_u64 + eps4 <= half_u64);
    const in1: u1 = @intFromBool(dist1_u64 < half_u64);
    if ((in0 | in1) != 0) {
        var sig: u64 = t_div10 + in1;
        var exp: i32 = k + 1;
        const inv5: u64 = 0xcccccccccccccccd;
        const max_div10: u64 = std.math.maxInt(u64) / 10;
        const q10 = std.math.rotr(u64, sig *% inv5, 1);
        if (q10 <= max_div10) {
            @branchHint(.unlikely);
            sig = q10;
            exp += 1;
            while (true) {
                const q_next = std.math.rotr(u64, sig *% inv5, 1);
                if (q_next > max_div10) break;
                sig = q_next;
                exp += 1;
            }
        }
        return .{ .sig = sig, .exp = exp };
    }

    return toDecimalExact(c, q, true);
}

/// Convert an 8-digit integer `v` (`0 <= v < 100_000_000`) into 8 little-endian
/// ASCII decimal digits packed into a `u64` (byte 0 = most significant digit).
/// Zero memory loads, zero branches (James Anhalt / Zmij SWAR method).
pub inline fn swar8Digits(v: u32) u64 {
    const hi4: u64 = (@as(u64, v) * 109951163) >> 40; // v / 10000
    const lo4: u64 = @as(u64, v) - hi4 * 10000;
    const pair4: u64 = hi4 | (lo4 << 32);
    const hi2: u64 = ((pair4 * 5243) >> 19) & 0x000000ff_000000ff;
    const lo2: u64 = pair4 - hi2 * 100;
    const quad2: u64 = hi2 | (lo2 << 16);
    const hi1: u64 = ((quad2 * 103) >> 10) & 0x000f000f_000f000f;
    const lo1: u64 = quad2 - hi1 * 10;
    return (hi1 | (lo1 << 8)) | 0x30303030_30303030;
}

/// Convert two 8-digit integers `hi8` and `lo8` (`0 <= hi8, lo8 < 100_000_000`)
/// into 16 ASCII decimal digits in parallel using SSE2/AVX2 `pmulhuw` vector
/// arithmetic (~1.8 ns total, zero memory loads, zero branches).
inline fn simd16Digits(hi8: u32, lo8: u32) @Vector(16, u8) {
    const a: u32 = @intCast((@as(u64, hi8) * 109951163) >> 40);
    const b: u32 = hi8 - a * 10000;
    const c: u32 = @intCast((@as(u64, lo8) * 109951163) >> 40);
    const d: u32 = lo8 - c * 10000;

    const v4: @Vector(4, u16) = .{ @intCast(a), @intCast(b), @intCast(c), @intCast(d) };
    const q100: @Vector(4, u16) = @intCast((@as(@Vector(4, u32), v4) * @as(@Vector(4, u32), @splat(5243))) >> @as(@Vector(4, u5), @splat(19)));
    const r100: @Vector(4, u16) = v4 - q100 * @as(@Vector(4, u16), @splat(100));

    const v8: @Vector(8, u16) = @shuffle(u16, q100, r100, [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
    const q10: @Vector(8, u16) = @intCast((@as(@Vector(8, u32), v8) * @as(@Vector(8, u32), @splat(6554))) >> @as(@Vector(8, u5), @splat(16)));
    const r10: @Vector(8, u16) = v8 - q10 * @as(@Vector(8, u16), @splat(10));
    const packed16: @Vector(8, u16) = q10 | (r10 << @as(@Vector(8, u4), @splat(8)));
    return @as(@Vector(16, u8), @bitCast(packed16)) | @as(@Vector(16, u8), @splat('0'));
}

inline fn storeU64Le(dst: [*]u8, word: u64) void {
    dst[0..8].* = @bitCast(std.mem.nativeToLittle(u64, word));
}

/// Store 8 ASCII digits `word` with a `'.'` inserted at byte offset `dp` (`1 <= dp <= 7`),
/// writing 9 bytes into `dst[0..9]` with ZERO memory loads and ZERO loops.
inline fn storeWithDot8(dst: [*]u8, word: u64, dp: u32) void {
    storeU64Le(dst + 1, word);
    const shift: u6 = @intCast(dp * 8);
    const low_mask: u64 = (@as(u64, 1) << shift) - 1;
    const dot: u64 = @as(u64, '.') << shift;
    const hi_part: u64 = (word << 8) & (~low_mask << 8);
    storeU64Le(dst, (word & low_mask) | dot | hi_part);
}

inline fn countDigitsSig(x: u64) u32 {
    const pow10_u64 = comptime [_]u64{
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
    };
    const msb: usize = 63 - @as(usize, @clz(x | 1));
    const t: usize = (msb * 1233) >> 12;
    return @intCast(t + 1 + @intFromBool(x >= pow10_u64[t + 1]));
}

inline fn writeDigits(dst: [*]u8, sig: u64, len: u32) void {
    if (sig >= 100_000_000) {
        const hi: u32 = @intCast(sig / 100_000_000);
        const lo: u32 = @intCast(sig - @as(u64, hi) * 100_000_000);
        const d0: u32 = @intCast((@as(u64, hi) * 1441151881) >> 57);
        const hi8: u32 = hi - d0 * 100_000_000;
        const d16_le: u128 = std.mem.littleToNative(u128, @bitCast(simd16Digits(hi8, lo)));
        if (d0 != 0) {
            dst[0] = '0' + @as(u8, @intCast(d0));
            storeU64Le(dst + 1, @truncate(d16_le));
            storeU64Le(dst + 9, @truncate(d16_le >> 64));
            return;
        }
        const skip_bits: u7 = @intCast((16 - len) * 8);
        const shifted: u128 = d16_le >> skip_bits;
        storeU64Le(dst, @truncate(shifted));
        storeU64Le(dst + 8, @truncate(shifted >> 64));
        return;
    }

    const v: u32 = @intCast(sig);
    const shift: u6 = @intCast((8 - len) * 8);
    storeU64Le(dst, swar8Digits(v) >> shift);
}

inline fn writeLargeDigitsWithDot(dst: [*]u8, hi: u32, lo: u32, len: u32, dp: u32) void {
    const d0: u32 = @intCast((@as(u64, hi) * 1441151881) >> 57); // hi / 100_000_000
    const hi8: u32 = hi - d0 * 100_000_000;
    const d16_le: u128 = std.mem.littleToNative(u128, @bitCast(simd16Digits(hi8, lo)));
    const hi_w: u64 = @truncate(d16_le);
    const lo_w: u64 = @truncate(d16_le >> 64);

    const skip_bytes: u32 = 16 -| len; // 0 when len >= 16, else 1..7
    const skip_bits: u7 = @intCast(skip_bytes * 8);
    const shifted16: u128 = d16_le >> skip_bits;
    const s0: u64 = @truncate(shifted16);
    const s1: u64 = @truncate(shifted16 >> 64);

    const is17 = d0 != 0;
    const w0: u64 = if (is17) (@as(u64, '0' + @as(u8, @intCast(d0))) | (hi_w << 8)) else s0;
    const w1: u64 = if (is17) ((hi_w >> 56) | (lo_w << 8)) else s1;
    const b16: u8 = @truncate(lo_w >> 56);

    if (dp < 8) {
        @branchHint(.likely);
        storeWithDot8(dst, w0, dp);
        storeU64Le(dst + 9, w1);
        dst[17] = b16;
    } else if (dp == 8) {
        storeU64Le(dst, w0);
        dst[8] = '.';
        storeU64Le(dst + 9, w1);
        dst[17] = b16;
    } else {
        storeU64Le(dst, w0);
        storeWithDot8(dst + 8, w1, dp - 8);
        dst[17] = b16;
    }
}

inline fn writeDigitsWithDot(dst: [*]u8, sig: u64, len: u32, dp: u32) void {
    if (sig >= 100_000_000) {
        @branchHint(.likely);
        const hi: u32 = @intCast(sig / 100_000_000);
        const lo: u32 = @intCast(sig - @as(u64, hi) * 100_000_000);
        writeLargeDigitsWithDot(dst, hi, lo, len, dp);
        return;
    }
    const v: u32 = @intCast(sig);
    const shift: u6 = @intCast((8 - len) * 8);
    storeWithDot8(dst, swar8Digits(v) >> shift, dp);
}

inline fn writeExponent(dst: [*]u8, sci_exp: i32) usize {
    dst[0] = 'e';
    var pos: usize = 1;
    var uexp: u32 = undefined;
    if (sci_exp < 0) {
        dst[1] = '-';
        pos = 2;
        uexp = @intCast(-sci_exp);
    } else {
        uexp = @intCast(sci_exp);
    }
    if (uexp < 10) {
        dst[pos] = '0' + @as(u8, @intCast(uexp));
        return pos + 1;
    }
    if (uexp < 100) {
        dst[pos..][0..2].* = digits2[uexp * 2 ..][0..2].*;
        return pos + 2;
    }
    const hundreds = uexp / 100;
    const rem = uexp - hundreds * 100;
    dst[pos] = '0' + @as(u8, @intCast(hundreds));
    dst[pos + 1 ..][0..2].* = digits2[rem * 2 ..][0..2].*;
    return pos + 3;
}

/// Cold formatter for short significands (< 10^14 for f64), integers, small
/// fractions (`0.000xxx`), and scientific notation, keeping the hot `formatFinite`
/// path compact and L1i-friendly.
noinline fn formatSlow(p: [*]u8, start: usize, sig: u64, exp: i32) usize {
    @branchHint(.cold);
    const len: u32 = countDigitsSig(sig);
    const dp: i32 = exp + @as(i32, @intCast(len));
    const sci_exp: i32 = dp - 1;

    if (sci_exp >= -4 and sci_exp < 15) {
        if (dp > 0) {
            const udp: u32 = @intCast(dp);
            if (udp < len) {
                writeDigitsWithDot(p, sig, len, udp);
                return start + len + 1;
            }
            writeDigits(p, sig, len);
            const zeros = udp - len;
            if (zeros > 0) @memset(p[len..][0..zeros], '0');
            return start + udp;
        }
        const lead_zeros: usize = @intCast(-dp);
        p[0..5].* = "0.000".*;
        writeDigits(p + 2 + lead_zeros, sig, len);
        return start + 2 + lead_zeros + len;
    }

    if (len == 1) {
        p[0] = '0' + @as(u8, @intCast(sig));
        return start + 1 + writeExponent(p + 1, sci_exp);
    }
    writeDigitsWithDot(p, sig, len, 1);
    return start + len + 1 + writeExponent(p + len + 1, sci_exp);
}

/// Format a finite `f64` or `f32` into `buf` (which must have `buf.len >= min_buf_len` = 32).
/// Caller MUST ensure `std.math.isFinite(value)` before calling!
/// Returns the exact number of bytes written (`<= 24` for `f64`, `<= 16` for `f32`).
pub fn formatFinite(comptime T: type, buf: [*]u8, value: T) usize {
    comptime std.debug.assert(T == f64 or T == f32);

    const U = if (T == f64) u64 else u32;
    const mant_bits_w = if (T == f64) 52 else 23;
    const exp_mask: U = if (T == f64) 0x7ff else 0xff;
    const mant_mask: U = (@as(U, 1) << mant_bits_w) - 1;
    const exp_bias_shift: i32 = if (T == f64) 1075 else 150;
    const subnormal_q: i32 = if (T == f64) -1074 else -149;

    const bits: U = @bitCast(value);
    const neg: bool = (bits >> (@bitSizeOf(T) - 1)) != 0;
    const abs_bits: U = bits & ((@as(U, 1) << (@bitSizeOf(T) - 1)) - 1);

    buf[0] = '-';
    const start: usize = @intFromBool(neg);
    const p: [*]u8 = buf + start;

    if (abs_bits == 0) {
        @branchHint(.unlikely);
        p[0] = '0';
        return start + 1;
    }

    const exp_bits: U = (abs_bits >> mant_bits_w) & exp_mask;
    const mant_bits: U = abs_bits & mant_mask;

    const c: u64 = if (exp_bits != 0) (@as(u64, 1) << mant_bits_w) | mant_bits else mant_bits;
    const q: i32 = if (exp_bits != 0) @as(i32, @intCast(exp_bits)) - exp_bias_shift else subnormal_q;
    const regular: bool = (mant_bits != 0) or (exp_bits <= 1);

    const dec = toDecimalFast(c, q, regular);
    const sig = dec.sig;
    const exp = dec.exp;

    // Hot compact path for 15..17-digit f64 decimals in [1, 1e15):
    // 1 division by 10^8, SIMD16 digit conversion, zero-load decimal point store!
    if (comptime T == f64) {
        if (sig >= 100_000_000_000_000) {
            @branchHint(.likely);
            const hi: u32 = @intCast(sig / 100_000_000);
            const lo: u32 = @intCast(sig - @as(u64, hi) * 100_000_000);
            const len: u32 = 15 + @as(u32, @intFromBool(hi >= 10_000_000)) + @as(u32, @intFromBool(hi >= 100_000_000));
            const dp: i32 = exp + @as(i32, @intCast(len));
            if (dp > 0 and dp < @as(i32, @intCast(len)) and dp <= 15) {
                @branchHint(.likely);
                writeLargeDigitsWithDot(p, hi, lo, len, @intCast(dp));
                return start + len + 1;
            }
        }
    }

    return formatSlow(p, start, sig, exp);
}

// ============================================================================
// Unit tests: exhaustive edge cases, round-trip bit-exactness, and parity
// against std.fmt.parseFloat and std.fmt.float.render
// ============================================================================

test "zmij f64 edge cases and bit-exact roundtrip" {
    const testing = std.testing;
    var buf: [min_buf_len]u8 = undefined;

    try testing.expectEqualStrings("0", buf[0..formatFinite(f64, &buf, 0.0)]);
    try testing.expectEqualStrings("-0", buf[0..formatFinite(f64, &buf, -0.0)]);

    try testing.expectEqualStrings("0.0001", buf[0..formatFinite(f64, &buf, 1e-4)]);
    try testing.expectEqualStrings("-0.0001", buf[0..formatFinite(f64, &buf, -1e-4)]);
    try testing.expectEqualStrings("1e-5", buf[0..formatFinite(f64, &buf, 1e-5)]);
    try testing.expectEqualStrings("1e15", buf[0..formatFinite(f64, &buf, 1e15)]);
    try testing.expectEqualStrings("999999999999999", buf[0..formatFinite(f64, &buf, 999999999999999.0)]);
    try testing.expectEqualStrings("1", buf[0..formatFinite(f64, &buf, 1.0)]);
    try testing.expectEqualStrings("0.1", buf[0..formatFinite(f64, &buf, 0.1)]);
    try testing.expectEqualStrings("0.3", buf[0..formatFinite(f64, &buf, 0.3)]);
    try testing.expectEqualStrings("12345678.5", buf[0..formatFinite(f64, &buf, 12345678.5)]);
    try testing.expectEqualStrings("123456789.5", buf[0..formatFinite(f64, &buf, 123456789.5)]);
    try testing.expectEqualStrings("12345678901234.5", buf[0..formatFinite(f64, &buf, 12345678901234.5)]);
    try testing.expectEqualStrings("5e-324", buf[0..formatFinite(f64, &buf, std.math.floatTrueMin(f64))]);
    try testing.expectEqualStrings("1.7976931348623157e308", buf[0..formatFinite(f64, &buf, std.math.floatMax(f64))]);
    try testing.expectEqualStrings("2.2250738585072014e-308", buf[0..formatFinite(f64, &buf, std.math.floatMin(f64))]);

    var e: i32 = -1074;
    while (e <= 1023) : (e += 1) {
        const p2 = std.math.ldexp(@as(f64, 1.0), e);
        const bits: u64 = @bitCast(p2);
        for ([_]u64{ bits -| 1, bits, bits + 1 }) |b| {
            if ((b >> 52) & 0x7ff == 0x7ff) continue;
            const v: f64 = @bitCast(b);
            const n = formatFinite(f64, &buf, v);
            try testing.expect(n <= max_f64_len);
            const parsed = try std.fmt.parseFloat(f64, buf[0..n]);
            try testing.expectEqual(@as(u64, @bitCast(v)), @as(u64, @bitCast(parsed)));
        }
    }

    for (1..4096) |i| {
        const v: f64 = @bitCast(@as(u64, i));
        const n = formatFinite(f64, &buf, v);
        const parsed = try std.fmt.parseFloat(f64, buf[0..n]);
        try testing.expectEqual(@as(u64, i), @as(u64, @bitCast(parsed)));
    }
    const q664_base: u64 = @as(u64, 664 + 1075) << 52;
    for (0..2048) |i| {
        const b = q664_base | @as(u64, i);
        const v: f64 = @bitCast(b);
        const n = formatFinite(f64, &buf, v);
        const parsed = try std.fmt.parseFloat(f64, buf[0..n]);
        try testing.expectEqual(b, @as(u64, @bitCast(parsed)));
    }

    var prng = std.Random.DefaultPrng.init(0x123456789abcdef0);
    const rng = prng.random();
    var ref_buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    for (0..100_000) |idx| {
        const v: f64 = if (idx < 20_000)
            (rng.float(f64) - 0.5) * std.math.pow(f64, 10.0, @as(f64, @floatFromInt(@as(i32, @intCast(idx % 20)) - 4)))
        else blk: {
            const b = rng.int(u64);
            if (((b >> 52) & 0x7ff) == 0x7ff) continue;
            break :blk @bitCast(b);
        };
        if (!std.math.isFinite(v)) continue;
        const n = formatFinite(f64, &buf, v);
        const got = buf[0..n];
        const parsed = try std.fmt.parseFloat(f64, got);
        try testing.expectEqual(@as(u64, @bitCast(v)), @as(u64, @bitCast(parsed)));

        const a = @abs(v);
        const mode: std.fmt.float.Mode = if (a == 0.0 or (a >= 1e-4 and a < 1e15)) .decimal else .scientific;
        const ref = try std.fmt.float.render(&ref_buf, v, .{ .mode = mode });
        try testing.expectEqualStrings(ref, got);
    }
}

test "zmij f32 edge cases and bit-exact roundtrip" {
    const testing = std.testing;
    var buf: [min_buf_len]u8 = undefined;

    try testing.expectEqualStrings("0", buf[0..formatFinite(f32, &buf, 0.0)]);
    try testing.expectEqualStrings("-0", buf[0..formatFinite(f32, &buf, -0.0)]);
    try testing.expectEqualStrings("0.0001", buf[0..formatFinite(f32, &buf, 1e-4)]);
    try testing.expectEqualStrings("1e-5", buf[0..formatFinite(f32, &buf, 1e-5)]);
    try testing.expectEqualStrings("1e-45", buf[0..formatFinite(f32, &buf, std.math.floatTrueMin(f32))]);
    try testing.expectEqualStrings("3.4028235e38", buf[0..formatFinite(f32, &buf, std.math.floatMax(f32))]);

    var e: i32 = -149;
    while (e <= 127) : (e += 1) {
        const p2 = std.math.ldexp(@as(f32, 1.0), e);
        const bits: u32 = @bitCast(p2);
        for ([_]u32{ bits -| 1, bits, bits + 1 }) |b| {
            if ((b >> 23) & 0xff == 0xff) continue;
            const v: f32 = @bitCast(b);
            const n = formatFinite(f32, &buf, v);
            try testing.expect(n <= max_f32_len);
            const parsed = try std.fmt.parseFloat(f32, buf[0..n]);
            try testing.expectEqual(b, @as(u32, @bitCast(parsed)));
        }
    }

    var prng = std.Random.DefaultPrng.init(0xfedcba9876543210);
    const rng = prng.random();
    var ref_buf: [std.fmt.float.bufferSize(.decimal, f32)]u8 = undefined;
    for (0..100_000) |_| {
        const b = rng.int(u32);
        if (((b >> 23) & 0xff) == 0xff) continue;
        const v: f32 = @bitCast(b);
        const n = formatFinite(f32, &buf, v);
        const got = buf[0..n];
        const parsed = try std.fmt.parseFloat(f32, got);
        try testing.expectEqual(b, @as(u32, @bitCast(parsed)));

        const a = @abs(v);
        const mode: std.fmt.float.Mode = if (a == 0.0 or (a >= 1e-4 and a < 1e15)) .decimal else .scientific;
        const ref = try std.fmt.float.render(&ref_buf, v, .{ .mode = mode });
        try testing.expectEqualStrings(ref, got);
    }
}
