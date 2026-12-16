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
const vec_len: usize = if (has_avx2) 32 else 16;

pub fn encode(comptime T: type, noalias writer: *std.Io.Writer, value: T) EncodeError!void {
    try encodeValue(T, writer, value, 0);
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

inline fn klStepAvx2(prev: @Vector(32, u8), cur: @Vector(32, u8)) @Vector(32, u8) {
    const V32 = @Vector(32, u8);
    const tbl_b1_hi: V32 = kl_b1_hi_16 ++ kl_b1_hi_16;
    const tbl_b1_lo: V32 = kl_b1_lo_16 ++ kl_b1_lo_16;
    const tbl_b2_hi: V32 = kl_b2_hi_16 ++ kl_b2_hi_16;

    const prev1 = @shuffle(u8, prev, cur, blk: {
        var m: [32]i32 = undefined;
        m[0] = 31;
        for (1..32) |j| m[j] = ~@as(i32, @intCast(j - 1));
        break :blk m;
    });
    const prev2 = @shuffle(u8, prev, cur, blk: {
        var m: [32]i32 = undefined;
        m[0] = 30;
        m[1] = 31;
        for (2..32) |j| m[j] = ~@as(i32, @intCast(j - 2));
        break :blk m;
    });
    const prev3 = @shuffle(u8, prev, cur, blk: {
        var m: [32]i32 = undefined;
        m[0] = 29;
        m[1] = 30;
        m[2] = 31;
        for (3..32) |j| m[j] = ~@as(i32, @intCast(j - 3));
        break :blk m;
    });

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

/// Strictly validate UTF-8 across the entire slice `s`.
/// Uses 32-byte AVX2 Keiser–Lemire on AVX2 targets and `std.unicode.utf8ValidateSlice`
/// on other targets.
noinline fn validateUtf8(s: []const u8) bool {
    if (comptime !has_avx2) {
        return std.unicode.utf8ValidateSlice(s);
    }

    const V32 = @Vector(32, u8);
    var prev: V32 = @splat(0);
    var err_acc: V32 = @splat(0);
    var i: usize = 0;

    while (i + 32 <= s.len) : (i += 32) {
        const cur: V32 = s[i..][0..32].*;
        // Skip pure-ASCII chunks with a single vpor + vpmovmskb check.
        const both = prev | cur;
        if (highBitMask(32, both) == 0) {
            prev = cur;
            continue;
        }
        err_acc |= klStepAvx2(prev, cur);
        prev = cur;
    }

    const rem = s.len - i;
    if (rem > 0) {
        // Zero-pad the remaining 1..31 bytes into a 32-byte block.
        // Any truncated 2/3/4-byte sequence at the end is immediately caught
        // against the trailing 0x00 ASCII byte at index `rem`.
        var tail_buf: [32]u8 = @splat(0);
        @memcpy(tail_buf[0..rem], s[i..]);
        const tail: V32 = tail_buf;
        err_acc |= klStepAvx2(prev, tail);
    } else {
        // Exact multiple of 32: check for incomplete sequence straddling EOF.
        const last: [32]u8 = prev;
        if (last[31] >= 0xc0 or last[30] >= 0xe0 or last[29] >= 0xf0) return false;
    }

    return @reduce(.Or, err_acc) == 0;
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

/// Extract MSB of each byte lane (compiles to a single `vpmovmskb` / `pmovmskb` on x86_64).
inline fn highBitMask(comptime n: usize, v: @Vector(n, u8)) @Int(.unsigned, n) {
    const signed: @Vector(n, i8) = @bitCast(v);
    return vectorMask(n, signed < @as(@Vector(n, i8), @splat(0)));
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

inline fn writeString(comptime validate_utf8: bool, noalias w: *std.Io.Writer, s: []const u8) (if (validate_utf8) EncodeError else WriterError)!void {
    // Ultra-compact inline fast path for short strings (<= 16 bytes):
    // branchless OR-reduction across escape_kind[c] proves unescaped ASCII
    // (acc == 0) or unescaped UTF-8 (acc == 1) with zero per-byte branches,
    // followed by a single bulk memcpy into w.buffer!
    if (s.len <= 16) {
        var acc: u8 = 0;
        for (s) |c| acc |= escape_kind[c];
        if (acc <= 1) {
            @branchHint(.likely);
            if (comptime validate_utf8) {
                if (acc != 0) {
                    if (!validateUtf8Short(s)) return error.InvalidText;
                }
            }
            if (w.buffer.len - w.end >= s.len + 2) {
                @branchHint(.likely);
                const dst = w.buffer.ptr + w.end;
                dst[0] = '"';
                @memcpy(dst[1..][0..s.len], s);
                dst[1 + s.len] = '"';
                w.end += s.len + 2;
                return;
            }
            return writeStringSlow(false, w, s);
        }
        return writeStringShortEscaped(validate_utf8, w, s);
    }

    return writeStringLong(validate_utf8, w, s);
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
    const quote: V = @splat('"');
    const backslash: V = @splat('\\');
    const space: V = @splat(0x20);
    var high_or: V = @splat(0);

    while (i + vec_len <= s.len) {
        const chunk: V = s[i..][0..vec_len].*;
        dst[d..][0..vec_len].* = chunk;
        if (comptime validate_utf8) high_or |= chunk;
        const hits = vectorMask(vec_len, (chunk == quote) | (chunk == backslash) | (chunk < space));
        if (hits == 0) {
            @branchHint(.likely);
            i += vec_len;
            d += vec_len;
            continue;
        }
        // Prefix `s[i..i+k]` is already stored into `dst[d..d+k]` by the speculative vector store!
        const k: usize = @ctz(hits);
        d += k;
        i += k;
        const c = s[i];
        const ek = escape_kind[c];
        if (ek != 2) {
            if (slack < 1) {
                @branchHint(.unlikely);
                return writeStringSlow(validate_utf8, w, s);
            }
            slack -= 1;
            dst[d] = '\\';
            dst[d + 1] = ek;
            d += 2;
            i += 1;
        } else {
            if (slack < 5) {
                @branchHint(.unlikely);
                return writeStringSlow(validate_utf8, w, s);
            }
            slack -= 5;
            writeControlHex(dst + d, c);
            d += 6;
            i += 1;
        }
    }

    var tail_acc: u8 = 0;
    // Overlapping final SIMD chunk when no escapes have occurred yet (`d == i + 1`)
    // and `s.len >= vec_len`: finishes plain prose with zero scalar tail iterations!
    if (i < s.len and d == i + 1 and s.len >= vec_len) {
        const tail_start = s.len - vec_len;
        const tail_chunk: V = s[tail_start..][0..vec_len].*;
        const hits = vectorMask(vec_len, (tail_chunk == quote) | (tail_chunk == backslash) | (tail_chunk < space));
        if (hits == 0) {
            @branchHint(.likely);
            if (comptime validate_utf8) high_or |= tail_chunk;
            dst[1 + tail_start ..][0..vec_len].* = tail_chunk;
            d = 1 + s.len;
            i = s.len;
        }
    }

    // 16-byte SIMD step for 16..31 byte tails on AVX2 targets.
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
                    if (highBitMask(16, chunk16) != 0) tail_acc |= 0x80;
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
        if (highBitMask(vec_len, high_or) != 0 or (tail_acc & 0x80) != 0) {
            @branchHint(.unlikely);
            if (!validateUtf8(s)) return error.InvalidText;
        }
    }

    dst[d] = '"';
    w.end += d + 1;
}

/// Streaming fallback when `w.buffer` does not have enough free space to hold
/// the entire encoded string in one pass. Validates UTF-8 upfront before
/// emitting any bytes so invalid text never drains partial output.
noinline fn writeStringSlow(comptime validate_utf8: bool, w: *std.Io.Writer, s: []const u8) (if (validate_utf8) EncodeError else WriterError)!void {
    @branchHint(.cold);
    if (comptime validate_utf8) {
        if (!validateUtf8(s)) return error.InvalidText;
    }
    try writeByte(w, '"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const ek = escape_kind[c];
        if (ek <= 1) continue;
        if (i > start) try writeAll(w, s[start..i]);
        if (ek != 2) {
            try writeAll(w, &[_]u8{ '\\', ek });
        } else {
            var esc_buf: [6]u8 = undefined;
            writeControlHex(&esc_buf, c);
            try writeAll(w, &esc_buf);
        }
        start = i + 1;
    }
    if (start < s.len) try writeAll(w, s[start..]);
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
        return tbl[@backingInt(value)];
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

/// Encode a fixed-bound value directly into `dst` with zero per-field buffer
/// bounds checks or `w.end` memory reloads.
/// Caller guarantees `dst` has at least `maxFixedBytes(T).?` bytes and
/// `depth + maxFixedContainerDepth(T) <= diag.max_depth`.
inline fn encodeFixedUnchecked(comptime T: type, dst: [*]u8, value: T) error{NonFinite}!usize {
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
                pos += try encodeFixedUnchecked(a.child, dst + pos, item);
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
                        pos += try encodeFixedUnchecked(F, dst + pos, fval);
                    } else {
                        if (fval) |v| {
                            const prefix = comptime ",\"" ++ escapedLiteral(fname) ++ "\":";
                            dst[pos..][0..prefix.len].* = prefix.*;
                            pos += prefix.len;
                            pos += try encodeFixedUnchecked(@typeInfo(F).optional.child, dst + pos, v);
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
                            if (!first) {
                                dst[pos] = ',';
                                pos += 1;
                            }
                            first = false;
                            const prefix = comptime "\"" ++ escapedLiteral(fname) ++ "\":";
                            dst[pos..][0..prefix.len].* = prefix.*;
                            pos += prefix.len;
                            pos += try encodeFixedUnchecked(@typeInfo(F).optional.child, dst + pos, v);
                        }
                    } else if (comptime i == first_req_idx) {
                        if (!first) {
                            dst[pos] = ',';
                            pos += 1;
                        }
                        const prefix = comptime "\"" ++ escapedLiteral(fname) ++ "\":";
                        dst[pos..][0..prefix.len].* = prefix.*;
                        pos += prefix.len;
                        pos += try encodeFixedUnchecked(F, dst + pos, fval);
                    } else if (comptime sm.fields[i].required) {
                        const prefix = comptime ",\"" ++ escapedLiteral(fname) ++ "\":";
                        dst[pos..][0..prefix.len].* = prefix.*;
                        pos += prefix.len;
                        pos += try encodeFixedUnchecked(F, dst + pos, fval);
                    } else {
                        if (fval) |v| {
                            const prefix = comptime ",\"" ++ escapedLiteral(fname) ++ "\":";
                            dst[pos..][0..prefix.len].* = prefix.*;
                            pos += prefix.len;
                            pos += try encodeFixedUnchecked(@typeInfo(F).optional.child, dst + pos, v);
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
// General recursive encoder with comptime pre-escaped headers & hot slice loops
// ============================================================================

fn encodeStructFieldsAfter(comptime S: type, noalias w: *std.Io.Writer, value: S, depth: usize, comptime start_idx: usize) EncodeError!void {
    comptime @setEvalBranchQuota(1_000_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    inline for (s.field_names[start_idx..], s.field_types[start_idx..], start_idx..) |fname, F, i| {
        const fval = @field(value, fname);
        if (comptime sm.fields[i].required) {
            try writeAll(w, comptime ",\"" ++ escapedLiteral(fname) ++ "\":");
            try encodeValue(F, w, fval, depth);
        } else {
            if (fval) |v| {
                try writeAll(w, comptime ",\"" ++ escapedLiteral(fname) ++ "\":");
                try encodeValue(@typeInfo(F).optional.child, w, v, depth);
            }
        }
    }
}

fn encodeStruct(comptime S: type, noalias w: *std.Io.Writer, value: S, depth: usize) EncodeError!void {
    if (depth >= diag.max_depth) return error.DepthLimit;
    comptime @setEvalBranchQuota(1_000_000);

    // Fast path for bounded fixed-shape structs (e.g. FixedTelemetry): single
    // buffer check, zero per-field bounds checks or w.end reloads.
    if (comptime maxFixedBytes(S)) |max_bytes| {
        const fixed_depth = comptime maxFixedContainerDepth(S);
        if (depth + fixed_depth <= diag.max_depth and w.buffer.len - w.end >= max_bytes) {
            @branchHint(.likely);
            w.end += try encodeFixedUnchecked(S, w.buffer.ptr + w.end, value);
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
        // Compute longest prefix of consecutive required fixed-size fields (e.g.
        // Finding.{severity, line}, SmallAnswer.{verdict, confidence, line}) so
        // the entire prefix + next field's key emit under ONE buffer check!
        const prefix_info = comptime blk: {
            var count: usize = 0;
            var bytes: usize = 0;
            var pdepth: usize = 1;
            for (s.field_names, s.field_types, 0..) |fname, F, idx| {
                if (!sm.fields[idx].required) break;
                const fb = maxFixedBytes(F) orelse break;
                const key_len = escapedLiteral(fname).len + 4; // `{"k":` or `,"k":`
                if (bytes + key_len + fb > 256) break;
                bytes += key_len + fb;
                pdepth = @max(pdepth, 1 + maxFixedContainerDepth(F));
                count += 1;
            }
            var next_key_fused = false;
            if (count > 0 and count < s.field_names.len and sm.fields[count].required) {
                bytes += escapedLiteral(s.field_names[count]).len + 4;
                next_key_fused = true;
            }
            break :blk .{ .count = count, .bytes = bytes, .depth = pdepth, .next_key_fused = next_key_fused };
        };

        if (comptime prefix_info.count > 0) {
            if (depth + prefix_info.depth <= diag.max_depth and w.buffer.len - w.end >= prefix_info.bytes) {
                @branchHint(.likely);
                const dst = w.buffer.ptr + w.end;
                var pos: usize = 0;
                inline for (s.field_names[0..prefix_info.count], s.field_types[0..prefix_info.count], 0..) |fname, F, i| {
                    const pfx = comptime (if (i == 0) "{\"" else ",\"") ++ escapedLiteral(fname) ++ "\":";
                    dst[pos..][0..pfx.len].* = pfx.*;
                    pos += pfx.len;
                    pos += try encodeFixedUnchecked(F, dst + pos, @field(value, fname));
                }
                if (comptime prefix_info.next_key_fused) {
                    const next_pfx = comptime ",\"" ++ escapedLiteral(s.field_names[prefix_info.count]) ++ "\":";
                    dst[pos..][0..next_pfx.len].* = next_pfx.*;
                    pos += next_pfx.len;
                    w.end += pos;
                    try encodeValue(s.field_types[prefix_info.count], w, @field(value, s.field_names[prefix_info.count]), depth + 1);
                    try encodeStructFieldsAfter(S, w, value, depth + 1, prefix_info.count + 1);
                } else {
                    w.end += pos;
                    try encodeStructFieldsAfter(S, w, value, depth + 1, prefix_info.count);
                }
                try writeByte(w, '}');
                return;
            }
        }

        // Fuse '{' with first required field key; all subsequent fields always have ','.
        try writeAll(w, comptime "{\"" ++ escapedLiteral(s.field_names[0]) ++ "\":");
        try encodeValue(s.field_types[0], w, @field(value, s.field_names[0]), depth + 1);
        try encodeStructFieldsAfter(S, w, value, depth + 1, 1);
        try writeByte(w, '}');
        return;
    }

    try writeByte(w, '{');
    var first = true;
    inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
        const fval = @field(value, fname);
        if (comptime i < first_req_idx) {
            if (fval) |v| {
                if (!first) try writeByte(w, ',');
                first = false;
                try writeAll(w, comptime "\"" ++ escapedLiteral(fname) ++ "\":");
                try encodeValue(@typeInfo(F).optional.child, w, v, depth + 1);
            }
        } else if (comptime i == first_req_idx) {
            if (!first) try writeByte(w, ',');
            try writeAll(w, comptime "\"" ++ escapedLiteral(fname) ++ "\":");
            try encodeValue(F, w, fval, depth + 1);
        } else if (comptime sm.fields[i].required) {
            try writeAll(w, comptime ",\"" ++ escapedLiteral(fname) ++ "\":");
            try encodeValue(F, w, fval, depth + 1);
        } else {
            if (fval) |v| {
                try writeAll(w, comptime ",\"" ++ escapedLiteral(fname) ++ "\":");
                try encodeValue(@typeInfo(F).optional.child, w, v, depth + 1);
            }
        }
    }
    try writeByte(w, '}');
}

/// Hot register-resident loop for slices of floats, ints, or bools.
/// Keeps `buf`, `end`, and `cap` in registers across all elements, avoiding
/// per-element `w.end` memory reloads and separate comma bounds checks.
fn encodeFlatScalarSlice(comptime Child: type, noalias w: *std.Io.Writer, items: []const Child) EncodeError!void {
    if (items.len == 0) {
        try writeAll(w, "[]");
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
                .bool => try writeAll(w, if (item) "true" else "false"),
                .int => try writeInt(Child, w, item),
                .float => try writeFloat(Child, w, item),
                else => unreachable,
            }
            buf = w.buffer.ptr;
            end = w.end;
            cap = w.buffer.len;
        }
    }

    if (end < cap) {
        @branchHint(.likely);
        buf[end] = ']';
        w.end = end + 1;
        return;
    }
    w.end = end;
    return writeAllSlow(w, "]");
}

fn encodeSlice(comptime Child: type, noalias w: *std.Io.Writer, items: []const Child, depth: usize) EncodeError!void {
    if (depth >= diag.max_depth) return error.DepthLimit;

    if (comptime meta.isFlatScalar(Child)) {
        return encodeFlatScalarSlice(Child, w, items);
    }

    if (items.len == 0) {
        try writeAll(w, "[]");
        return;
    }

    try writeByte(w, '[');
    try encodeValue(Child, w, items[0], depth + 1);
    for (items[1..]) |item| {
        try writeByte(w, ',');
        try encodeValue(Child, w, item, depth + 1);
    }
    try writeByte(w, ']');
}

fn encodeValue(comptime T: type, noalias w: *std.Io.Writer, value: T, depth: usize) EncodeError!void {
    switch (@typeInfo(T)) {
        .bool => try writeAll(w, if (value) "true" else "false"),
        .int => try writeInt(T, w, value),
        .float => try writeFloat(T, w, value),
        .@"enum" => try writeAll(w, enumJsonLiteral(T, value)),
        .optional => |o| {
            if (value) |v| {
                try encodeValue(o.child, w, v, depth);
            } else {
                try writeAll(w, "null");
            }
        },
        .pointer => |p| {
            if (comptime meta.isText(T)) return writeString(true, w, value);
            try encodeSlice(p.child, w, value, depth);
        },
        .array => |a| {
            if (comptime maxFixedBytes(T)) |max_bytes| {
                const fixed_depth = comptime maxFixedContainerDepth(T);
                if (depth + fixed_depth <= diag.max_depth and w.buffer.len - w.end >= max_bytes) {
                    @branchHint(.likely);
                    w.end += try encodeFixedUnchecked(T, w.buffer.ptr + w.end, value);
                    return;
                }
            }
            try encodeSlice(a.child, w, &value, depth);
        },
        .@"struct" => try encodeStruct(T, w, value, depth),
        .@"union" => {
            if (depth >= diag.max_depth) return error.DepthLimit;
            comptime @setEvalBranchQuota(1_000_000);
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
                        // Fuse discriminator + consecutive required fixed-size payload fields + next key under ONE buffer check!
                        const upfx = comptime blk: {
                            var count: usize = 0;
                            var bytes: usize = tag_hdr.len;
                            var pdepth: usize = 1;
                            for (ps.field_names, ps.field_types, 0..) |fname, F, idx| {
                                if (!psm.fields[idx].required) break;
                                const fb = maxFixedBytes(F) orelse break;
                                const key_len = escapedLiteral(fname).len + 4;
                                if (bytes + key_len + fb > 256) break;
                                bytes += key_len + fb;
                                pdepth = @max(pdepth, 1 + maxFixedContainerDepth(F));
                                count += 1;
                            }
                            var next_key_fused = false;
                            if (count > 0 and count < ps.field_names.len and psm.fields[count].required) {
                                bytes += escapedLiteral(ps.field_names[count]).len + 4;
                                next_key_fused = true;
                            } else if (count == ps.field_names.len) {
                                bytes += 1; // closing '}'
                            }
                            break :blk .{ .count = count, .bytes = bytes, .depth = pdepth, .next_key_fused = next_key_fused };
                        };

                        if (comptime upfx.count > 0) {
                            if (depth + upfx.depth <= diag.max_depth and w.buffer.len - w.end >= upfx.bytes) {
                                @branchHint(.likely);
                                const dst = w.buffer.ptr + w.end;
                                dst[0..tag_hdr.len].* = tag_hdr.*;
                                var pos: usize = tag_hdr.len;
                                inline for (ps.field_names[0..upfx.count], ps.field_types[0..upfx.count]) |fname, F| {
                                    const pfx = comptime ",\"" ++ escapedLiteral(fname) ++ "\":";
                                    dst[pos..][0..pfx.len].* = pfx.*;
                                    pos += pfx.len;
                                    pos += try encodeFixedUnchecked(F, dst + pos, @field(payload, fname));
                                }
                                if (comptime upfx.count == ps.field_names.len) {
                                    dst[pos] = '}';
                                    w.end += pos + 1;
                                    return;
                                }
                                if (comptime upfx.next_key_fused) {
                                    const next_pfx = comptime ",\"" ++ escapedLiteral(ps.field_names[upfx.count]) ++ "\":";
                                    dst[pos..][0..next_pfx.len].* = next_pfx.*;
                                    pos += next_pfx.len;
                                    w.end += pos;
                                    try encodeValue(ps.field_types[upfx.count], w, @field(payload, ps.field_names[upfx.count]), depth + 1);
                                    try encodeStructFieldsAfter(Payload, w, payload, depth + 1, upfx.count + 1);
                                } else {
                                    w.end += pos;
                                    try encodeStructFieldsAfter(Payload, w, payload, depth + 1, upfx.count);
                                }
                                try writeByte(w, '}');
                                return;
                            }
                        }

                        // Fuse discriminator and first required payload field key into one literal write!
                        try writeAll(w, comptime tag_hdr ++ ",\"" ++ escapedLiteral(ps.field_names[0]) ++ "\":");
                        try encodeValue(ps.field_types[0], w, @field(payload, ps.field_names[0]), depth + 1);
                        try encodeStructFieldsAfter(Payload, w, payload, depth + 1, 1);
                        try writeByte(w, '}');
                    } else {
                        try writeAll(w, tag_hdr);
                        try encodeStructFieldsAfter(Payload, w, payload, depth + 1, 0);
                        try writeByte(w, '}');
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
