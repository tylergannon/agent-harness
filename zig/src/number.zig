//! Strict JSON integer (1-64 bit) and exact f32/f64 number parsers and single-pass scanners.
//!
//! Fast-path algorithms and tables adapted from:
//! - `fast_float` (commit `7b546290044a3ad1f44ca7a36f42356048cc4f57`):
//!   - `include/fast_float/ascii_number.h:L149-L200` (SWAR 8-digit & 4-digit check/parse, credit @aqrit / Daniel Lemire)
//!   - `include/fast_float/decimal_to_binary.h:L20-L240` (Eisel-Lemire 128-bit decimal-to-binary conversion)
//!   - `include/fast_float/fast_table.h:L41-L693` (651-entry 128-bit powers of five, `5^-342 .. 5^308`)
//!   - `include/fast_float/float_common.h:L677-L856` (Clinger exact power-of-ten tables & binary format parameters)
//! - Daniel Lemire, "SWAR explained: parsing eight digits" (2022-01-21)
//! - Zig 0.17.1 standard library `std/fmt/parse_float/convert_eisel_lemire.zig` & `FloatInfo.zig`
const std = @import("std");

pub const NumberError = error{ InvalidNumber, OutOfRange };
pub const ScanError = error{ Syntax, InvalidNumber, OutOfRange };

pub fn ScanResult(comptime T: type) type {
    return struct {
        value: T,
        len: usize,
    };
}

/// Bare JSON token stop characters matching `Cursor.isBareStop` (`cursor.zig:L75-L85`):
/// whitespace (` `, `\t`, `\r`, `\n`), delimiters (`,`, `]`, `}`, `:`),
/// and structural starters (`{`, `[`, `"`, `\\`).
const bare_stop_lut: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for ([_]u8{ ' ', '\t', '\r', '\n', ',', ']', '}', ':', '{', '[', '"', '\\' }) |c| {
        table[c] = true;
    }
    break :blk table;
};

/// Cold classifier when `src` does not start with `'-'` or `'0'..'9'`.
/// Matches `Cursor.readRawNumber` (`cursor.zig:L203-L214`) exact error semantics:
/// - Empty `src` or leading bare stop char -> `error.Syntax`
/// - Bare JSON literals `"true"`, `"false"`, `"null"` followed by EOF or bare stop -> `error.Syntax`
/// - Everything else (`+1`, `.5`, `NaN`, `true1`, `abc`, ...) -> `error.InvalidNumber`
noinline fn rejectLeading(src: []const u8) ScanError {
    @branchHint(.cold);
    if (src.len == 0) return error.Syntax;
    const ch = src[0];
    if (bare_stop_lut[ch]) return error.Syntax;
    if (ch == 't' and src.len >= 4 and std.mem.eql(u8, src[0..4], "true") and
        (src.len == 4 or bare_stop_lut[src[4]]))
    {
        return error.Syntax;
    }
    if (ch == 'f' and src.len >= 5 and std.mem.eql(u8, src[0..5], "false") and
        (src.len == 5 or bare_stop_lut[src[5]]))
    {
        return error.Syntax;
    }
    if (ch == 'n' and src.len >= 4 and std.mem.eql(u8, src[0..4], "null") and
        (src.len == 4 or bare_stop_lut[src[4]]))
    {
        return error.Syntax;
    }
    return error.InvalidNumber;
}

/// Cold tail validator after integer `u64` overflow: verifies remaining token bytes
/// up to EOF or bare stop char are all digits so e.g. `999...999abc` or `999...999.5`
/// reports `error.InvalidNumber` (matching `Cursor.readRawNumber` + `parseInt`).
noinline fn finishOverflowInt(src: []const u8, start: usize) ScanError {
    @branchHint(.cold);
    var j = start;
    while (j < src.len and (src[j] -% '0') <= 9) : (j += 1) {}
    if (j < src.len and !bare_stop_lut[src[j]]) return error.InvalidNumber;
    return error.OutOfRange;
}

/// Cold fallback for `scanFloat` on validated RFC 8259 tokens with `> 19` digits or
/// exact Eisel-Lemire midpoint ambiguity.
noinline fn parseFloatSlow(comptime T: type, raw: []const u8) ScanError!T {
    @branchHint(.cold);
    const val = std.fmt.parseFloat(T, raw) catch return error.InvalidNumber;
    if (!std.math.isFinite(val)) return error.OutOfRange;
    return val;
}

// ============================================================================
// SWAR 8-digit and 4-digit ASCII helpers
// ============================================================================

inline fn readU64Le(bytes: *const [8]u8) u64 {
    return std.mem.readInt(u64, bytes, .little);
}

inline fn readU32Le(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}

/// Returns true iff all 8 bytes are ASCII decimal digits `'0'..'9'`.
/// Credit: @aqrit / Daniel Lemire (`fast_float` `7b546290` `ascii_number.h:L184-L188`).
inline fn isEightDigits(v: u64) bool {
    return (((v +% 0x4646_4646_4646_4646) | (v -% 0x3030_3030_3030_3030)) & 0x8080_8080_8080_8080) == 0;
}

/// Parses 8 verified little-endian ASCII decimal digits into `0..99_999_999`.
/// Credit: @aqrit / Daniel Lemire (`fast_float` `7b546290` `ascii_number.h:L149-L158`,
/// Lemire blog "SWAR explained: parsing eight digits" 2022-01-21).
inline fn parseEightDigits(v_in: u64) u32 {
    const mask: u64 = 0x0000_00FF_0000_00FF;
    const mul1: u64 = 0x000F_4240_0000_0064; // 100 + (1_000_000 << 32)
    const mul2: u64 = 0x0000_2710_0000_0001; // 1 + (10_000 << 32)
    var v = v_in -% 0x3030_3030_3030_3030;
    v = (v *% 10) +% (v >> 8);
    const v1 = (v & mask) *% mul1;
    const v2 = ((v >> 16) & mask) *% mul2;
    return @truncate((v1 +% v2) >> 32);
}

/// Returns true iff all 4 bytes are ASCII decimal digits `'0'..'9'`.
/// Credit: `fast_float` `7b546290` `ascii_number.h:L190-L193`.
inline fn isFourDigits(v: u32) bool {
    return (((v +% 0x4646_4646) | (v -% 0x3030_3030)) & 0x8080_8080) == 0;
}

/// Parses 4 verified little-endian ASCII decimal digits into `0..9_999`.
/// Credit: `fast_float` `7b546290` `ascii_number.h:L195-L200`.
inline fn parseFourDigits(v_in: u32) u32 {
    var v = v_in -% 0x3030_3030;
    v = (v *% 10) +% (v >> 8);
    return (((v & 0x00FF_00FF) *% 0x0064_0001) >> 16) & 0xFFFF;
}

// ============================================================================
// Single-pass strict RFC 8259 scanners
// ============================================================================

/// Single-pass strict RFC 8259 JSON integer scanner for 1-64 bit signed/unsigned integers.
/// `src` must start at the first non-whitespace byte of the token.
/// Consumes up to EOF or a bare JSON stop character and returns `{ .value, .len }`.
pub fn scanInt(comptime T: type, src: []const u8) ScanError!ScanResult(T) {
    const info = @typeInfo(T).int;
    comptime {
        if (info.bits == 0 or info.bits > 64) {
            @compileError("scanInt only supports 1..64 bit integers");
        }
    }
    if (src.len == 0) {
        @branchHint(.unlikely);
        return error.Syntax;
    }

    const neg = src[0] == '-';
    var i: usize = @intFromBool(neg);
    if (i == src.len) {
        @branchHint(.unlikely);
        return error.InvalidNumber;
    }

    const first = src[i];
    if (first == '0') {
        i += 1;
        if (i < src.len and !bare_stop_lut[src[i]]) {
            @branchHint(.unlikely);
            return error.InvalidNumber;
        }
        return .{ .value = 0, .len = i };
    }
    if (first < '1' or first > '9') {
        @branchHint(.unlikely);
        return if (neg) error.InvalidNumber else rejectLeading(src);
    }

    const digit_start = i;
    var mag: u64 = first - '0';
    i += 1;

    // SWAR 8-digit chunks for wide integer types (never overflows u64: 1 + 8 + 8 = 17 <= 19 digits).
    if (comptime info.bits >= 27) {
        if (src.len - i >= 8) {
            const c1 = readU64Le(src[i..][0..8]);
            if (isEightDigits(c1)) {
                mag = mag * 100_000_000 + parseEightDigits(c1);
                i += 8;
                if (comptime info.bits >= 54) {
                    if (src.len - i >= 8) {
                        const c2 = readU64Le(src[i..][0..8]);
                        if (isEightDigits(c2)) {
                            mag = mag * 100_000_000 + parseEightDigits(c2);
                            i += 8;
                        }
                    }
                }
            }
        }
    }

    // First 19 digits never overflow u64 (10^19 - 1 < 2^64 - 1).
    const safe_end = @min(src.len, digit_start + 19);
    while (i < safe_end) {
        const d = src[i] -% '0';
        if (d > 9) break;
        mag = mag * 10 + d;
        i += 1;
    }

    // 20th digit (only valid up to maxInt(u64) = 18_446_744_073_709_551_615) or 21st+ overflow.
    if (i < src.len and (src[i] -% '0') <= 9) {
        @branchHint(.unlikely);
        const d: u64 = src[i] - '0';
        if (mag > 1_844_674_407_370_955_161 or (mag == 1_844_674_407_370_955_161 and d > 5)) {
            return finishOverflowInt(src, i + 1);
        }
        mag = mag * 10 + d;
        i += 1;
        if (i < src.len and (src[i] -% '0') <= 9) {
            return finishOverflowInt(src, i + 1);
        }
    }

    if (i < src.len and !bare_stop_lut[src[i]]) {
        @branchHint(.unlikely);
        return error.InvalidNumber;
    }

    if (comptime info.signedness == .unsigned) {
        if (neg) {
            @branchHint(.unlikely);
            return error.OutOfRange;
        }
        const max_u: u64 = std.math.maxInt(T);
        if (mag > max_u) {
            @branchHint(.unlikely);
            return error.OutOfRange;
        }
        return .{ .value = @intCast(mag), .len = i };
    }

    const U = @Int(.unsigned, info.bits);
    const max_pos: u64 = @intCast(std.math.maxInt(T));
    const limit: u64 = max_pos + @intFromBool(neg);
    if (mag > limit) {
        @branchHint(.unlikely);
        return error.OutOfRange;
    }
    const signed_mag: u64 = if (neg) 0 -% mag else mag;
    return .{ .value = @bitCast(@as(U, @truncate(signed_mag))), .len = i };
}

/// Exact signed powers of ten for Clinger fast path (positive `10^0..10^k`, then `-10^0..-10^k`).
/// Credit: `fast_float` `7b546290` `float_common.h:L680-L737`.
const signed_pow10_f64 = [46]f64{
    1e0,   1e1,   1e2,   1e3,   1e4,   1e5,   1e6,   1e7,   1e8,   1e9,   1e10,  1e11,
    1e12,  1e13,  1e14,  1e15,  1e16,  1e17,  1e18,  1e19,  1e20,  1e21,  1e22,  -1e0,
    -1e1,  -1e2,  -1e3,  -1e4,  -1e5,  -1e6,  -1e7,  -1e8,  -1e9,  -1e10, -1e11, -1e12,
    -1e13, -1e14, -1e15, -1e16, -1e17, -1e18, -1e19, -1e20, -1e21, -1e22,
};

const signed_pow10_f32 = [22]f32{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10,
    -1e0, -1e1, -1e2, -1e3, -1e4, -1e5, -1e6, -1e7, -1e8, -1e9, -1e10,
};

fn FloatParams(comptime T: type) type {
    return switch (T) {
        f64 => struct {
            const Uint = u64;
            const mantissa_explicit_bits: comptime_int = 52;
            const minimum_exponent: comptime_int = -1023;
            const infinite_power: comptime_int = 0x7ff;
            const sign_shift: comptime_int = 63;
            const max_mantissa_fast: u64 = @as(u64, 1) << 53;
            const min_exp_fast: i64 = -22;
            const max_exp_fast: i64 = 22;
            const smallest_pow10: i64 = -342;
            const largest_pow10: i64 = 308;
            const min_exp_round_to_even: i64 = -4;
            const max_exp_round_to_even: i64 = 23;
            const signed_pow10 = &signed_pow10_f64;
        },
        f32 => struct {
            const Uint = u32;
            const mantissa_explicit_bits: comptime_int = 23;
            const minimum_exponent: comptime_int = -127;
            const infinite_power: comptime_int = 0xff;
            const sign_shift: comptime_int = 31;
            const max_mantissa_fast: u64 = @as(u64, 1) << 24;
            const min_exp_fast: i64 = -10;
            const max_exp_fast: i64 = 10;
            const smallest_pow10: i64 = -64;
            const largest_pow10: i64 = 38;
            const min_exp_round_to_even: i64 = -17;
            const max_exp_round_to_even: i64 = 10;
            const signed_pow10 = &signed_pow10_f32;
        },
        else => @compileError("scanFloat only supports f32 and f64"),
    };
}

/// Inline Eisel-Lemire 128-bit decimal-to-binary conversion for exact `w * 10^q` (`w < 2^64`).
/// Returns `null` only on the astronomically rare midpoint-approximation edge case requiring
/// arbitrary-precision fallback, or `error.OutOfRange` on overflow to infinity.
/// Credit: `fast_float` `7b546290` `decimal_to_binary.h:L20-L240` and
/// Zig 0.17.1 `std/fmt/parse_float/convert_eisel_lemire.zig:L26-L186`.
inline fn convertEiselLemire(comptime T: type, q: i64, w_in: u64, neg: bool) ScanError!?T {
    const P = FloatParams(T);
    const sign_bit: P.Uint = @as(P.Uint, @intFromBool(neg)) << P.sign_shift;

    if (w_in == 0 or q < P.smallest_pow10) {
        return @bitCast(sign_bit);
    }
    if (q > P.largest_pow10) {
        @branchHint(.unlikely);
        return error.OutOfRange;
    }

    const lz: u6 = @intCast(@clz(w_in));
    const w: u64 = w_in << lz;

    const idx: usize = @intCast(q - pow5_min_exp);
    const pow5 = pow5_table_128[idx];
    const prod1: u128 = @as(u128, w) * @as(u128, pow5.hi);
    var prod_hi: u64 = @truncate(prod1 >> 64);
    var prod_lo: u64 = @truncate(prod1);

    const precision_mask: u64 = std.math.maxInt(u64) >> (P.mantissa_explicit_bits + 3);
    if ((prod_hi & precision_mask) == precision_mask) {
        @branchHint(.unlikely);
        const prod2: u128 = @as(u128, w) * @as(u128, pow5.lo);
        const prod2_hi: u64 = @truncate(prod2 >> 64);
        const sum = @addWithOverflow(prod_lo, prod2_hi);
        prod_lo = sum[0];
        prod_hi += sum[1];
    }

    if (prod_lo == std.math.maxInt(u64) and (q < -27 or q > 55)) {
        @branchHint(.unlikely);
        return null;
    }

    const q32: i32 = @intCast(q);
    const upper_bit: u1 = @intCast(prod_hi >> 63);
    const shift: u6 = @as(u6, 64 - P.mantissa_explicit_bits - 3) + upper_bit;
    var mantissa: u64 = prod_hi >> shift;
    var power2: i32 = ((q32 *% 217706) >> 16) + 63 + @as(i32, upper_bit) - @as(i32, lz) - P.minimum_exponent;

    if (power2 <= 0) {
        @branchHint(.unlikely);
        if (-power2 + 1 >= 64) {
            return @bitCast(sign_bit);
        }
        const sub_shift: u6 = @intCast(-power2 + 1);
        mantissa >>= sub_shift;
        mantissa += mantissa & 1;
        mantissa >>= 1;
        const promoted: P.Uint = @intFromBool(mantissa >= (@as(u64, 1) << P.mantissa_explicit_bits));
        const frac: P.Uint = @truncate(mantissa & ((@as(u64, 1) << P.mantissa_explicit_bits) - 1));
        return @bitCast(sign_bit | (promoted << P.mantissa_explicit_bits) | frac);
    }

    if (prod_lo <= 1 and
        q >= P.min_exp_round_to_even and
        q <= P.max_exp_round_to_even and
        (mantissa & 3) == 1)
    {
        @branchHint(.unlikely);
        if ((mantissa << shift) == prod_hi) {
            mantissa &= ~@as(u64, 1);
        }
    }

    mantissa += mantissa & 1;
    mantissa >>= 1;
    if (mantissa >= (@as(u64, 2) << P.mantissa_explicit_bits)) {
        @branchHint(.unlikely);
        mantissa = @as(u64, 1) << P.mantissa_explicit_bits;
        power2 += 1;
    }

    mantissa &= ~(@as(u64, 1) << P.mantissa_explicit_bits);
    if (power2 >= P.infinite_power) {
        @branchHint(.unlikely);
        return error.OutOfRange;
    }

    const bits: P.Uint = sign_bit | (@as(P.Uint, @intCast(power2)) << P.mantissa_explicit_bits) | @as(P.Uint, @truncate(mantissa));
    return @bitCast(bits);
}

/// Single-pass strict RFC 8259 JSON floating-point scanner for `f32` and `f64`.
/// `src` must start at the first non-whitespace byte of the token.
/// Fuses RFC 8259 grammar validation, SWAR 8/4-digit mantissa accumulation,
/// Clinger fast path, inline Eisel-Lemire 128-bit multiply, and cold `std.fmt.parseFloat`
/// fallback for `> 19`-digit or midpoint cases. Preserves `-0.0`, subnormals, and
/// bit-exact round-to-nearest-even rounding; rejects non-finite results as `error.OutOfRange`.
pub fn scanFloat(comptime T: type, src: []const u8) ScanError!ScanResult(T) {
    const P = FloatParams(T);
    if (src.len == 0) {
        @branchHint(.unlikely);
        return error.Syntax;
    }

    const neg = src[0] == '-';
    var i: usize = @intFromBool(neg);
    if (i == src.len) {
        @branchHint(.unlikely);
        return error.InvalidNumber;
    }

    const first = src[i];
    if (first < '0' or first > '9') {
        @branchHint(.unlikely);
        return if (neg) error.InvalidNumber else rejectLeading(src);
    }

    const start_digits = i;
    var mantissa: u64 = first - '0';
    i += 1;

    if (first == '0') {
        // RFC 8259 forbids leading zeros (`01`, `-01`, `00`).
        if (i < src.len and (src[i] -% '0') <= 9) {
            @branchHint(.unlikely);
            return error.InvalidNumber;
        }
    } else {
        // Straight-line peel for common 1-4 digit integer parts, then SWAR 8-digit loop.
        if (i < src.len and (src[i] -% '0') <= 9) {
            mantissa = mantissa *% 10 +% (src[i] - '0');
            i += 1;
            if (i < src.len and (src[i] -% '0') <= 9) {
                mantissa = mantissa *% 10 +% (src[i] - '0');
                i += 1;
                if (i < src.len and (src[i] -% '0') <= 9) {
                    mantissa = mantissa *% 10 +% (src[i] - '0');
                    i += 1;
                    while (src.len - i >= 8) {
                        const chunk = readU64Le(src[i..][0..8]);
                        if (!isEightDigits(chunk)) break;
                        mantissa = mantissa *% 100_000_000 +% parseEightDigits(chunk);
                        i += 8;
                    }
                    while (i < src.len) {
                        const d = src[i] -% '0';
                        if (d > 9) break;
                        mantissa = mantissa *% 10 +% d;
                        i += 1;
                    }
                }
            }
        }
    }
    var digit_count: usize = i - start_digits;

    var exponent: i64 = 0;
    if (i < src.len and src[i] == '.') {
        i += 1;
        const frac_start = i;
        while (src.len - i >= 8) {
            const chunk = readU64Le(src[i..][0..8]);
            if (!isEightDigits(chunk)) break;
            mantissa = mantissa *% 100_000_000 +% parseEightDigits(chunk);
            i += 8;
        }
        if (src.len - i >= 4) {
            const chunk4 = readU32Le(src[i..][0..4]);
            if (isFourDigits(chunk4)) {
                mantissa = mantissa *% 10_000 +% parseFourDigits(chunk4);
                i += 4;
            }
        }
        while (i < src.len) {
            const d = src[i] -% '0';
            if (d > 9) break;
            mantissa = mantissa *% 10 +% d;
            i += 1;
        }
        const frac_digits = i - frac_start;
        if (frac_digits == 0) {
            @branchHint(.unlikely);
            return error.InvalidNumber;
        }
        exponent = -@as(i64, @intCast(frac_digits));
        digit_count += frac_digits;
    }

    if (i < src.len and (src[i] | 0x20) == 'e') {
        i += 1;
        if (i == src.len) {
            @branchHint(.unlikely);
            return error.InvalidNumber;
        }
        const exp_neg = src[i] == '-';
        if (exp_neg or src[i] == '+') {
            i += 1;
            if (i == src.len) {
                @branchHint(.unlikely);
                return error.InvalidNumber;
            }
        }
        const first_exp = src[i] -% '0';
        if (first_exp > 9) {
            @branchHint(.unlikely);
            return error.InvalidNumber;
        }
        var exp_val: i64 = first_exp;
        i += 1;
        while (i < src.len) {
            const d = src[i] -% '0';
            if (d > 9) break;
            if (exp_val < (@as(i64, 1) << 58)) {
                exp_val = exp_val * 10 + d;
            }
            i += 1;
        }
        exponent += if (exp_neg) -exp_val else exp_val;
    }

    if (i < src.len and !bare_stop_lut[src[i]]) {
        @branchHint(.unlikely);
        return error.InvalidNumber;
    }

    if (digit_count > 19) {
        @branchHint(.unlikely);
        return .{ .value = try parseFloatSlow(T, src[0..i]), .len = i };
    }

    // Clinger fast path for exact mantissa and exact power-of-10 exponents.
    if (mantissa <= P.max_mantissa_fast and exponent >= P.min_exp_fast and exponent <= P.max_exp_fast) {
        const sign_off: usize = @as(usize, @intFromBool(neg)) * (P.max_exp_fast + 1);
        const f_mant: T = @floatFromInt(mantissa);
        const val = if (exponent < 0)
            f_mant / P.signed_pow10[@as(usize, @intCast(-exponent)) + sign_off]
        else
            f_mant * P.signed_pow10[@as(usize, @intCast(exponent)) + sign_off];
        return .{ .value = val, .len = i };
    }

    if (try convertEiselLemire(T, exponent, mantissa, neg)) |val| {
        return .{ .value = val, .len = i };
    } else {
        @branchHint(.unlikely);
        return .{ .value = try parseFloatSlow(T, src[0..i]), .len = i };
    }
}

// ============================================================================
// Existing slice-based API (preserved intact)
// ============================================================================

/// Validate RFC 8259 JSON number grammar:
///   number = [ minus ] int [ frac ] [ exp ]
///   int    = zero / ( digit1-9 *DIGIT )
///   frac   = decimal-point 1*DIGIT
///   exp    = e [ minus / plus ] 1*DIGIT
pub fn validateJsonNumber(raw: []const u8) bool {
    if (raw.len == 0) return false;
    var i: usize = 0;
    if (raw[i] == '-') {
        i += 1;
        if (i == raw.len) return false;
    }
    if (raw[i] == '0') {
        i += 1;
        if (i < raw.len and raw[i] >= '0' and raw[i] <= '9') return false;
    } else if (raw[i] >= '1' and raw[i] <= '9') {
        i += 1;
        while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
    } else {
        return false;
    }
    if (i < raw.len and raw[i] == '.') {
        i += 1;
        if (i == raw.len or raw[i] < '0' or raw[i] > '9') return false;
        while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
    }
    if (i < raw.len and (raw[i] == 'e' or raw[i] == 'E')) {
        i += 1;
        if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) i += 1;
        if (i == raw.len or raw[i] < '0' or raw[i] > '9') return false;
        while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
    }
    return i == raw.len;
}

/// Strict JSON integer parser for 1-64 bit signed/unsigned integers.
/// Accepts `-0` for both signed and unsigned types and handles explicit `minInt`.
/// Rejects leading zeros, `+`, `.`, exponents, and non-digit characters.
pub fn parseInt(comptime T: type, raw: []const u8) NumberError!T {
    const info = @typeInfo(T).int;
    comptime {
        if (info.bits == 0 or info.bits > 64) {
            @compileError("parseInt only supports 1..64 bit integers");
        }
    }
    if (raw.len == 0) return error.InvalidNumber;
    const neg = raw[0] == '-';
    var i: usize = @intFromBool(neg);
    if (i == raw.len) return error.InvalidNumber;

    if (raw[i] == '0') {
        if (i + 1 == raw.len) return 0;
        return error.InvalidNumber;
    }
    if (raw[i] < '1' or raw[i] > '9') return error.InvalidNumber;

    var mag: u64 = 0;
    var overflow = false;
    while (i < raw.len) : (i += 1) {
        const b = raw[i];
        if (b < '0' or b > '9') return error.InvalidNumber;
        if (!overflow) {
            const d: u64 = b - '0';
            if (std.math.mul(u64, mag, 10)) |m10| {
                if (std.math.add(u64, m10, d)) |sum| {
                    mag = sum;
                } else |_| overflow = true;
            } else |_| overflow = true;
        }
    }
    if (overflow) return error.OutOfRange;

    if (info.signedness == .unsigned) {
        if (neg) return error.OutOfRange;
        const max_u: u64 = std.math.maxInt(T);
        if (mag > max_u) return error.OutOfRange;
        return @intCast(mag);
    }

    const max_pos: u64 = @intCast(std.math.maxInt(T));
    const max_neg: u64 = @as(u64, 1) << (info.bits - 1);
    if (neg) {
        if (mag > max_neg) return error.OutOfRange;
        if (mag == max_neg) return std.math.minInt(T);
        return -@as(T, @intCast(mag));
    }
    if (mag > max_pos) return error.OutOfRange;
    return @intCast(mag);
}

/// Exact JSON floating-point parser for `f32` and `f64`.
/// Preserves signed zero, subnormals, exact rounding (including long-decimal
/// fallback), and rejects non-finite results as `error.OutOfRange`.
pub fn parseFloat(comptime T: type, raw: []const u8) NumberError!T {
    comptime {
        if (T != f32 and T != f64) @compileError("parseFloat only supports f32 and f64");
    }
    if (!validateJsonNumber(raw)) return error.InvalidNumber;
    const val = std.fmt.parseFloat(T, raw) catch return error.InvalidNumber;
    if (!std.math.isFinite(val)) return error.OutOfRange;
    return val;
}

// ============================================================================
// Eisel-Lemire 128-bit powers of five table (`5^-342 .. 5^308`, 651 entries)
// Credit: `fast_float` `7b546290044a3ad1f44ca7a36f42356048cc4f57` `fast_table.h:L41-L693`
// (identical to Zig 0.17.1 `std/fmt/parse_float/convert_eisel_lemire.zig:L189-L843`).
// ============================================================================

const Pow5Entry = struct { hi: u64, lo: u64 };
const pow5_min_exp: i64 = -342;
const pow5_table_128 = [651]Pow5Entry{
    .{ .hi = 0xeef453d6923bd65a, .lo = 0x113faa2906a13b3f }, // 5^-342
    .{ .hi = 0x9558b4661b6565f8, .lo = 0x4ac7ca59a424c507 }, // 5^-341
    .{ .hi = 0xbaaee17fa23ebf76, .lo = 0x5d79bcf00d2df649 }, // 5^-340
    .{ .hi = 0xe95a99df8ace6f53, .lo = 0xf4d82c2c107973dc }, // 5^-339
    .{ .hi = 0x91d8a02bb6c10594, .lo = 0x79071b9b8a4be869 }, // 5^-338
    .{ .hi = 0xb64ec836a47146f9, .lo = 0x9748e2826cdee284 }, // 5^-337
    .{ .hi = 0xe3e27a444d8d98b7, .lo = 0xfd1b1b2308169b25 }, // 5^-336
    .{ .hi = 0x8e6d8c6ab0787f72, .lo = 0xfe30f0f5e50e20f7 }, // 5^-335
    .{ .hi = 0xb208ef855c969f4f, .lo = 0xbdbd2d335e51a935 }, // 5^-334
    .{ .hi = 0xde8b2b66b3bc4723, .lo = 0xad2c788035e61382 }, // 5^-333
    .{ .hi = 0x8b16fb203055ac76, .lo = 0x4c3bcb5021afcc31 }, // 5^-332
    .{ .hi = 0xaddcb9e83c6b1793, .lo = 0xdf4abe242a1bbf3d }, // 5^-331
    .{ .hi = 0xd953e8624b85dd78, .lo = 0xd71d6dad34a2af0d }, // 5^-330
    .{ .hi = 0x87d4713d6f33aa6b, .lo = 0x8672648c40e5ad68 }, // 5^-329
    .{ .hi = 0xa9c98d8ccb009506, .lo = 0x680efdaf511f18c2 }, // 5^-328
    .{ .hi = 0xd43bf0effdc0ba48, .lo = 0x0212bd1b2566def2 }, // 5^-327
    .{ .hi = 0x84a57695fe98746d, .lo = 0x014bb630f7604b57 }, // 5^-326
    .{ .hi = 0xa5ced43b7e3e9188, .lo = 0x419ea3bd35385e2d }, // 5^-325
    .{ .hi = 0xcf42894a5dce35ea, .lo = 0x52064cac828675b9 }, // 5^-324
    .{ .hi = 0x818995ce7aa0e1b2, .lo = 0x7343efebd1940993 }, // 5^-323
    .{ .hi = 0xa1ebfb4219491a1f, .lo = 0x1014ebe6c5f90bf8 }, // 5^-322
    .{ .hi = 0xca66fa129f9b60a6, .lo = 0xd41a26e077774ef6 }, // 5^-321
    .{ .hi = 0xfd00b897478238d0, .lo = 0x8920b098955522b4 }, // 5^-320
    .{ .hi = 0x9e20735e8cb16382, .lo = 0x55b46e5f5d5535b0 }, // 5^-319
    .{ .hi = 0xc5a890362fddbc62, .lo = 0xeb2189f734aa831d }, // 5^-318
    .{ .hi = 0xf712b443bbd52b7b, .lo = 0xa5e9ec7501d523e4 }, // 5^-317
    .{ .hi = 0x9a6bb0aa55653b2d, .lo = 0x47b233c92125366e }, // 5^-316
    .{ .hi = 0xc1069cd4eabe89f8, .lo = 0x999ec0bb696e840a }, // 5^-315
    .{ .hi = 0xf148440a256e2c76, .lo = 0xc00670ea43ca250d }, // 5^-314
    .{ .hi = 0x96cd2a865764dbca, .lo = 0x380406926a5e5728 }, // 5^-313
    .{ .hi = 0xbc807527ed3e12bc, .lo = 0xc605083704f5ecf2 }, // 5^-312
    .{ .hi = 0xeba09271e88d976b, .lo = 0xf7864a44c633682e }, // 5^-311
    .{ .hi = 0x93445b8731587ea3, .lo = 0x7ab3ee6afbe0211d }, // 5^-310
    .{ .hi = 0xb8157268fdae9e4c, .lo = 0x5960ea05bad82964 }, // 5^-309
    .{ .hi = 0xe61acf033d1a45df, .lo = 0x6fb92487298e33bd }, // 5^-308
    .{ .hi = 0x8fd0c16206306bab, .lo = 0xa5d3b6d479f8e056 }, // 5^-307
    .{ .hi = 0xb3c4f1ba87bc8696, .lo = 0x8f48a4899877186c }, // 5^-306
    .{ .hi = 0xe0b62e2929aba83c, .lo = 0x331acdabfe94de87 }, // 5^-305
    .{ .hi = 0x8c71dcd9ba0b4925, .lo = 0x9ff0c08b7f1d0b14 }, // 5^-304
    .{ .hi = 0xaf8e5410288e1b6f, .lo = 0x07ecf0ae5ee44dd9 }, // 5^-303
    .{ .hi = 0xdb71e91432b1a24a, .lo = 0xc9e82cd9f69d6150 }, // 5^-302
    .{ .hi = 0x892731ac9faf056e, .lo = 0xbe311c083a225cd2 }, // 5^-301
    .{ .hi = 0xab70fe17c79ac6ca, .lo = 0x6dbd630a48aaf406 }, // 5^-300
    .{ .hi = 0xd64d3d9db981787d, .lo = 0x092cbbccdad5b108 }, // 5^-299
    .{ .hi = 0x85f0468293f0eb4e, .lo = 0x25bbf56008c58ea5 }, // 5^-298
    .{ .hi = 0xa76c582338ed2621, .lo = 0xaf2af2b80af6f24e }, // 5^-297
    .{ .hi = 0xd1476e2c07286faa, .lo = 0x1af5af660db4aee1 }, // 5^-296
    .{ .hi = 0x82cca4db847945ca, .lo = 0x50d98d9fc890ed4d }, // 5^-295
    .{ .hi = 0xa37fce126597973c, .lo = 0xe50ff107bab528a0 }, // 5^-294
    .{ .hi = 0xcc5fc196fefd7d0c, .lo = 0x1e53ed49a96272c8 }, // 5^-293
    .{ .hi = 0xff77b1fcbebcdc4f, .lo = 0x25e8e89c13bb0f7a }, // 5^-292
    .{ .hi = 0x9faacf3df73609b1, .lo = 0x77b191618c54e9ac }, // 5^-291
    .{ .hi = 0xc795830d75038c1d, .lo = 0xd59df5b9ef6a2417 }, // 5^-290
    .{ .hi = 0xf97ae3d0d2446f25, .lo = 0x4b0573286b44ad1d }, // 5^-289
    .{ .hi = 0x9becce62836ac577, .lo = 0x4ee367f9430aec32 }, // 5^-288
    .{ .hi = 0xc2e801fb244576d5, .lo = 0x229c41f793cda73f }, // 5^-287
    .{ .hi = 0xf3a20279ed56d48a, .lo = 0x6b43527578c1110f }, // 5^-286
    .{ .hi = 0x9845418c345644d6, .lo = 0x830a13896b78aaa9 }, // 5^-285
    .{ .hi = 0xbe5691ef416bd60c, .lo = 0x23cc986bc656d553 }, // 5^-284
    .{ .hi = 0xedec366b11c6cb8f, .lo = 0x2cbfbe86b7ec8aa8 }, // 5^-283
    .{ .hi = 0x94b3a202eb1c3f39, .lo = 0x7bf7d71432f3d6a9 }, // 5^-282
    .{ .hi = 0xb9e08a83a5e34f07, .lo = 0xdaf5ccd93fb0cc53 }, // 5^-281
    .{ .hi = 0xe858ad248f5c22c9, .lo = 0xd1b3400f8f9cff68 }, // 5^-280
    .{ .hi = 0x91376c36d99995be, .lo = 0x23100809b9c21fa1 }, // 5^-279
    .{ .hi = 0xb58547448ffffb2d, .lo = 0xabd40a0c2832a78a }, // 5^-278
    .{ .hi = 0xe2e69915b3fff9f9, .lo = 0x16c90c8f323f516c }, // 5^-277
    .{ .hi = 0x8dd01fad907ffc3b, .lo = 0xae3da7d97f6792e3 }, // 5^-276
    .{ .hi = 0xb1442798f49ffb4a, .lo = 0x99cd11cfdf41779c }, // 5^-275
    .{ .hi = 0xdd95317f31c7fa1d, .lo = 0x40405643d711d583 }, // 5^-274
    .{ .hi = 0x8a7d3eef7f1cfc52, .lo = 0x482835ea666b2572 }, // 5^-273
    .{ .hi = 0xad1c8eab5ee43b66, .lo = 0xda3243650005eecf }, // 5^-272
    .{ .hi = 0xd863b256369d4a40, .lo = 0x90bed43e40076a82 }, // 5^-271
    .{ .hi = 0x873e4f75e2224e68, .lo = 0x5a7744a6e804a291 }, // 5^-270
    .{ .hi = 0xa90de3535aaae202, .lo = 0x711515d0a205cb36 }, // 5^-269
    .{ .hi = 0xd3515c2831559a83, .lo = 0x0d5a5b44ca873e03 }, // 5^-268
    .{ .hi = 0x8412d9991ed58091, .lo = 0xe858790afe9486c2 }, // 5^-267
    .{ .hi = 0xa5178fff668ae0b6, .lo = 0x626e974dbe39a872 }, // 5^-266
    .{ .hi = 0xce5d73ff402d98e3, .lo = 0xfb0a3d212dc8128f }, // 5^-265
    .{ .hi = 0x80fa687f881c7f8e, .lo = 0x7ce66634bc9d0b99 }, // 5^-264
    .{ .hi = 0xa139029f6a239f72, .lo = 0x1c1fffc1ebc44e80 }, // 5^-263
    .{ .hi = 0xc987434744ac874e, .lo = 0xa327ffb266b56220 }, // 5^-262
    .{ .hi = 0xfbe9141915d7a922, .lo = 0x4bf1ff9f0062baa8 }, // 5^-261
    .{ .hi = 0x9d71ac8fada6c9b5, .lo = 0x6f773fc3603db4a9 }, // 5^-260
    .{ .hi = 0xc4ce17b399107c22, .lo = 0xcb550fb4384d21d3 }, // 5^-259
    .{ .hi = 0xf6019da07f549b2b, .lo = 0x7e2a53a146606a48 }, // 5^-258
    .{ .hi = 0x99c102844f94e0fb, .lo = 0x2eda7444cbfc426d }, // 5^-257
    .{ .hi = 0xc0314325637a1939, .lo = 0xfa911155fefb5308 }, // 5^-256
    .{ .hi = 0xf03d93eebc589f88, .lo = 0x793555ab7eba27ca }, // 5^-255
    .{ .hi = 0x96267c7535b763b5, .lo = 0x4bc1558b2f3458de }, // 5^-254
    .{ .hi = 0xbbb01b9283253ca2, .lo = 0x9eb1aaedfb016f16 }, // 5^-253
    .{ .hi = 0xea9c227723ee8bcb, .lo = 0x465e15a979c1cadc }, // 5^-252
    .{ .hi = 0x92a1958a7675175f, .lo = 0x0bfacd89ec191ec9 }, // 5^-251
    .{ .hi = 0xb749faed14125d36, .lo = 0xcef980ec671f667b }, // 5^-250
    .{ .hi = 0xe51c79a85916f484, .lo = 0x82b7e12780e7401a }, // 5^-249
    .{ .hi = 0x8f31cc0937ae58d2, .lo = 0xd1b2ecb8b0908810 }, // 5^-248
    .{ .hi = 0xb2fe3f0b8599ef07, .lo = 0x861fa7e6dcb4aa15 }, // 5^-247
    .{ .hi = 0xdfbdcece67006ac9, .lo = 0x67a791e093e1d49a }, // 5^-246
    .{ .hi = 0x8bd6a141006042bd, .lo = 0xe0c8bb2c5c6d24e0 }, // 5^-245
    .{ .hi = 0xaecc49914078536d, .lo = 0x58fae9f773886e18 }, // 5^-244
    .{ .hi = 0xda7f5bf590966848, .lo = 0xaf39a475506a899e }, // 5^-243
    .{ .hi = 0x888f99797a5e012d, .lo = 0x6d8406c952429603 }, // 5^-242
    .{ .hi = 0xaab37fd7d8f58178, .lo = 0xc8e5087ba6d33b83 }, // 5^-241
    .{ .hi = 0xd5605fcdcf32e1d6, .lo = 0xfb1e4a9a90880a64 }, // 5^-240
    .{ .hi = 0x855c3be0a17fcd26, .lo = 0x5cf2eea09a55067f }, // 5^-239
    .{ .hi = 0xa6b34ad8c9dfc06f, .lo = 0xf42faa48c0ea481e }, // 5^-238
    .{ .hi = 0xd0601d8efc57b08b, .lo = 0xf13b94daf124da26 }, // 5^-237
    .{ .hi = 0x823c12795db6ce57, .lo = 0x76c53d08d6b70858 }, // 5^-236
    .{ .hi = 0xa2cb1717b52481ed, .lo = 0x54768c4b0c64ca6e }, // 5^-235
    .{ .hi = 0xcb7ddcdda26da268, .lo = 0xa9942f5dcf7dfd09 }, // 5^-234
    .{ .hi = 0xfe5d54150b090b02, .lo = 0xd3f93b35435d7c4c }, // 5^-233
    .{ .hi = 0x9efa548d26e5a6e1, .lo = 0xc47bc5014a1a6daf }, // 5^-232
    .{ .hi = 0xc6b8e9b0709f109a, .lo = 0x359ab6419ca1091b }, // 5^-231
    .{ .hi = 0xf867241c8cc6d4c0, .lo = 0xc30163d203c94b62 }, // 5^-230
    .{ .hi = 0x9b407691d7fc44f8, .lo = 0x79e0de63425dcf1d }, // 5^-229
    .{ .hi = 0xc21094364dfb5636, .lo = 0x985915fc12f542e4 }, // 5^-228
    .{ .hi = 0xf294b943e17a2bc4, .lo = 0x3e6f5b7b17b2939d }, // 5^-227
    .{ .hi = 0x979cf3ca6cec5b5a, .lo = 0xa705992ceecf9c42 }, // 5^-226
    .{ .hi = 0xbd8430bd08277231, .lo = 0x50c6ff782a838353 }, // 5^-225
    .{ .hi = 0xece53cec4a314ebd, .lo = 0xa4f8bf5635246428 }, // 5^-224
    .{ .hi = 0x940f4613ae5ed136, .lo = 0x871b7795e136be99 }, // 5^-223
    .{ .hi = 0xb913179899f68584, .lo = 0x28e2557b59846e3f }, // 5^-222
    .{ .hi = 0xe757dd7ec07426e5, .lo = 0x331aeada2fe589cf }, // 5^-221
    .{ .hi = 0x9096ea6f3848984f, .lo = 0x3ff0d2c85def7621 }, // 5^-220
    .{ .hi = 0xb4bca50b065abe63, .lo = 0x0fed077a756b53a9 }, // 5^-219
    .{ .hi = 0xe1ebce4dc7f16dfb, .lo = 0xd3e8495912c62894 }, // 5^-218
    .{ .hi = 0x8d3360f09cf6e4bd, .lo = 0x64712dd7abbbd95c }, // 5^-217
    .{ .hi = 0xb080392cc4349dec, .lo = 0xbd8d794d96aacfb3 }, // 5^-216
    .{ .hi = 0xdca04777f541c567, .lo = 0xecf0d7a0fc5583a0 }, // 5^-215
    .{ .hi = 0x89e42caaf9491b60, .lo = 0xf41686c49db57244 }, // 5^-214
    .{ .hi = 0xac5d37d5b79b6239, .lo = 0x311c2875c522ced5 }, // 5^-213
    .{ .hi = 0xd77485cb25823ac7, .lo = 0x7d633293366b828b }, // 5^-212
    .{ .hi = 0x86a8d39ef77164bc, .lo = 0xae5dff9c02033197 }, // 5^-211
    .{ .hi = 0xa8530886b54dbdeb, .lo = 0xd9f57f830283fdfc }, // 5^-210
    .{ .hi = 0xd267caa862a12d66, .lo = 0xd072df63c324fd7b }, // 5^-209
    .{ .hi = 0x8380dea93da4bc60, .lo = 0x4247cb9e59f71e6d }, // 5^-208
    .{ .hi = 0xa46116538d0deb78, .lo = 0x52d9be85f074e608 }, // 5^-207
    .{ .hi = 0xcd795be870516656, .lo = 0x67902e276c921f8b }, // 5^-206
    .{ .hi = 0x806bd9714632dff6, .lo = 0x00ba1cd8a3db53b6 }, // 5^-205
    .{ .hi = 0xa086cfcd97bf97f3, .lo = 0x80e8a40eccd228a4 }, // 5^-204
    .{ .hi = 0xc8a883c0fdaf7df0, .lo = 0x6122cd128006b2cd }, // 5^-203
    .{ .hi = 0xfad2a4b13d1b5d6c, .lo = 0x796b805720085f81 }, // 5^-202
    .{ .hi = 0x9cc3a6eec6311a63, .lo = 0xcbe3303674053bb0 }, // 5^-201
    .{ .hi = 0xc3f490aa77bd60fc, .lo = 0xbedbfc4411068a9c }, // 5^-200
    .{ .hi = 0xf4f1b4d515acb93b, .lo = 0xee92fb5515482d44 }, // 5^-199
    .{ .hi = 0x991711052d8bf3c5, .lo = 0x751bdd152d4d1c4a }, // 5^-198
    .{ .hi = 0xbf5cd54678eef0b6, .lo = 0xd262d45a78a0635d }, // 5^-197
    .{ .hi = 0xef340a98172aace4, .lo = 0x86fb897116c87c34 }, // 5^-196
    .{ .hi = 0x9580869f0e7aac0e, .lo = 0xd45d35e6ae3d4da0 }, // 5^-195
    .{ .hi = 0xbae0a846d2195712, .lo = 0x8974836059cca109 }, // 5^-194
    .{ .hi = 0xe998d258869facd7, .lo = 0x2bd1a438703fc94b }, // 5^-193
    .{ .hi = 0x91ff83775423cc06, .lo = 0x7b6306a34627ddcf }, // 5^-192
    .{ .hi = 0xb67f6455292cbf08, .lo = 0x1a3bc84c17b1d542 }, // 5^-191
    .{ .hi = 0xe41f3d6a7377eeca, .lo = 0x20caba5f1d9e4a93 }, // 5^-190
    .{ .hi = 0x8e938662882af53e, .lo = 0x547eb47b7282ee9c }, // 5^-189
    .{ .hi = 0xb23867fb2a35b28d, .lo = 0xe99e619a4f23aa43 }, // 5^-188
    .{ .hi = 0xdec681f9f4c31f31, .lo = 0x6405fa00e2ec94d4 }, // 5^-187
    .{ .hi = 0x8b3c113c38f9f37e, .lo = 0xde83bc408dd3dd04 }, // 5^-186
    .{ .hi = 0xae0b158b4738705e, .lo = 0x9624ab50b148d445 }, // 5^-185
    .{ .hi = 0xd98ddaee19068c76, .lo = 0x3badd624dd9b0957 }, // 5^-184
    .{ .hi = 0x87f8a8d4cfa417c9, .lo = 0xe54ca5d70a80e5d6 }, // 5^-183
    .{ .hi = 0xa9f6d30a038d1dbc, .lo = 0x5e9fcf4ccd211f4c }, // 5^-182
    .{ .hi = 0xd47487cc8470652b, .lo = 0x7647c3200069671f }, // 5^-181
    .{ .hi = 0x84c8d4dfd2c63f3b, .lo = 0x29ecd9f40041e073 }, // 5^-180
    .{ .hi = 0xa5fb0a17c777cf09, .lo = 0xf468107100525890 }, // 5^-179
    .{ .hi = 0xcf79cc9db955c2cc, .lo = 0x7182148d4066eeb4 }, // 5^-178
    .{ .hi = 0x81ac1fe293d599bf, .lo = 0xc6f14cd848405530 }, // 5^-177
    .{ .hi = 0xa21727db38cb002f, .lo = 0xb8ada00e5a506a7c }, // 5^-176
    .{ .hi = 0xca9cf1d206fdc03b, .lo = 0xa6d90811f0e4851c }, // 5^-175
    .{ .hi = 0xfd442e4688bd304a, .lo = 0x908f4a166d1da663 }, // 5^-174
    .{ .hi = 0x9e4a9cec15763e2e, .lo = 0x9a598e4e043287fe }, // 5^-173
    .{ .hi = 0xc5dd44271ad3cdba, .lo = 0x40eff1e1853f29fd }, // 5^-172
    .{ .hi = 0xf7549530e188c128, .lo = 0xd12bee59e68ef47c }, // 5^-171
    .{ .hi = 0x9a94dd3e8cf578b9, .lo = 0x82bb74f8301958ce }, // 5^-170
    .{ .hi = 0xc13a148e3032d6e7, .lo = 0xe36a52363c1faf01 }, // 5^-169
    .{ .hi = 0xf18899b1bc3f8ca1, .lo = 0xdc44e6c3cb279ac1 }, // 5^-168
    .{ .hi = 0x96f5600f15a7b7e5, .lo = 0x29ab103a5ef8c0b9 }, // 5^-167
    .{ .hi = 0xbcb2b812db11a5de, .lo = 0x7415d448f6b6f0e7 }, // 5^-166
    .{ .hi = 0xebdf661791d60f56, .lo = 0x111b495b3464ad21 }, // 5^-165
    .{ .hi = 0x936b9fcebb25c995, .lo = 0xcab10dd900beec34 }, // 5^-164
    .{ .hi = 0xb84687c269ef3bfb, .lo = 0x3d5d514f40eea742 }, // 5^-163
    .{ .hi = 0xe65829b3046b0afa, .lo = 0x0cb4a5a3112a5112 }, // 5^-162
    .{ .hi = 0x8ff71a0fe2c2e6dc, .lo = 0x47f0e785eaba72ab }, // 5^-161
    .{ .hi = 0xb3f4e093db73a093, .lo = 0x59ed216765690f56 }, // 5^-160
    .{ .hi = 0xe0f218b8d25088b8, .lo = 0x306869c13ec3532c }, // 5^-159
    .{ .hi = 0x8c974f7383725573, .lo = 0x1e414218c73a13fb }, // 5^-158
    .{ .hi = 0xafbd2350644eeacf, .lo = 0xe5d1929ef90898fa }, // 5^-157
    .{ .hi = 0xdbac6c247d62a583, .lo = 0xdf45f746b74abf39 }, // 5^-156
    .{ .hi = 0x894bc396ce5da772, .lo = 0x6b8bba8c328eb783 }, // 5^-155
    .{ .hi = 0xab9eb47c81f5114f, .lo = 0x066ea92f3f326564 }, // 5^-154
    .{ .hi = 0xd686619ba27255a2, .lo = 0xc80a537b0efefebd }, // 5^-153
    .{ .hi = 0x8613fd0145877585, .lo = 0xbd06742ce95f5f36 }, // 5^-152
    .{ .hi = 0xa798fc4196e952e7, .lo = 0x2c48113823b73704 }, // 5^-151
    .{ .hi = 0xd17f3b51fca3a7a0, .lo = 0xf75a15862ca504c5 }, // 5^-150
    .{ .hi = 0x82ef85133de648c4, .lo = 0x9a984d73dbe722fb }, // 5^-149
    .{ .hi = 0xa3ab66580d5fdaf5, .lo = 0xc13e60d0d2e0ebba }, // 5^-148
    .{ .hi = 0xcc963fee10b7d1b3, .lo = 0x318df905079926a8 }, // 5^-147
    .{ .hi = 0xffbbcfe994e5c61f, .lo = 0xfdf17746497f7052 }, // 5^-146
    .{ .hi = 0x9fd561f1fd0f9bd3, .lo = 0xfeb6ea8bedefa633 }, // 5^-145
    .{ .hi = 0xc7caba6e7c5382c8, .lo = 0xfe64a52ee96b8fc0 }, // 5^-144
    .{ .hi = 0xf9bd690a1b68637b, .lo = 0x3dfdce7aa3c673b0 }, // 5^-143
    .{ .hi = 0x9c1661a651213e2d, .lo = 0x06bea10ca65c084e }, // 5^-142
    .{ .hi = 0xc31bfa0fe5698db8, .lo = 0x486e494fcff30a62 }, // 5^-141
    .{ .hi = 0xf3e2f893dec3f126, .lo = 0x5a89dba3c3efccfa }, // 5^-140
    .{ .hi = 0x986ddb5c6b3a76b7, .lo = 0xf89629465a75e01c }, // 5^-139
    .{ .hi = 0xbe89523386091465, .lo = 0xf6bbb397f1135823 }, // 5^-138
    .{ .hi = 0xee2ba6c0678b597f, .lo = 0x746aa07ded582e2c }, // 5^-137
    .{ .hi = 0x94db483840b717ef, .lo = 0xa8c2a44eb4571cdc }, // 5^-136
    .{ .hi = 0xba121a4650e4ddeb, .lo = 0x92f34d62616ce413 }, // 5^-135
    .{ .hi = 0xe896a0d7e51e1566, .lo = 0x77b020baf9c81d17 }, // 5^-134
    .{ .hi = 0x915e2486ef32cd60, .lo = 0x0ace1474dc1d122e }, // 5^-133
    .{ .hi = 0xb5b5ada8aaff80b8, .lo = 0x0d819992132456ba }, // 5^-132
    .{ .hi = 0xe3231912d5bf60e6, .lo = 0x10e1fff697ed6c69 }, // 5^-131
    .{ .hi = 0x8df5efabc5979c8f, .lo = 0xca8d3ffa1ef463c1 }, // 5^-130
    .{ .hi = 0xb1736b96b6fd83b3, .lo = 0xbd308ff8a6b17cb2 }, // 5^-129
    .{ .hi = 0xddd0467c64bce4a0, .lo = 0xac7cb3f6d05ddbde }, // 5^-128
    .{ .hi = 0x8aa22c0dbef60ee4, .lo = 0x6bcdf07a423aa96b }, // 5^-127
    .{ .hi = 0xad4ab7112eb3929d, .lo = 0x86c16c98d2c953c6 }, // 5^-126
    .{ .hi = 0xd89d64d57a607744, .lo = 0xe871c7bf077ba8b7 }, // 5^-125
    .{ .hi = 0x87625f056c7c4a8b, .lo = 0x11471cd764ad4972 }, // 5^-124
    .{ .hi = 0xa93af6c6c79b5d2d, .lo = 0xd598e40d3dd89bcf }, // 5^-123
    .{ .hi = 0xd389b47879823479, .lo = 0x4aff1d108d4ec2c3 }, // 5^-122
    .{ .hi = 0x843610cb4bf160cb, .lo = 0xcedf722a585139ba }, // 5^-121
    .{ .hi = 0xa54394fe1eedb8fe, .lo = 0xc2974eb4ee658828 }, // 5^-120
    .{ .hi = 0xce947a3da6a9273e, .lo = 0x733d226229feea32 }, // 5^-119
    .{ .hi = 0x811ccc668829b887, .lo = 0x0806357d5a3f525f }, // 5^-118
    .{ .hi = 0xa163ff802a3426a8, .lo = 0xca07c2dcb0cf26f7 }, // 5^-117
    .{ .hi = 0xc9bcff6034c13052, .lo = 0xfc89b393dd02f0b5 }, // 5^-116
    .{ .hi = 0xfc2c3f3841f17c67, .lo = 0xbbac2078d443ace2 }, // 5^-115
    .{ .hi = 0x9d9ba7832936edc0, .lo = 0xd54b944b84aa4c0d }, // 5^-114
    .{ .hi = 0xc5029163f384a931, .lo = 0x0a9e795e65d4df11 }, // 5^-113
    .{ .hi = 0xf64335bcf065d37d, .lo = 0x4d4617b5ff4a16d5 }, // 5^-112
    .{ .hi = 0x99ea0196163fa42e, .lo = 0x504bced1bf8e4e45 }, // 5^-111
    .{ .hi = 0xc06481fb9bcf8d39, .lo = 0xe45ec2862f71e1d6 }, // 5^-110
    .{ .hi = 0xf07da27a82c37088, .lo = 0x5d767327bb4e5a4c }, // 5^-109
    .{ .hi = 0x964e858c91ba2655, .lo = 0x3a6a07f8d510f86f }, // 5^-108
    .{ .hi = 0xbbe226efb628afea, .lo = 0x890489f70a55368b }, // 5^-107
    .{ .hi = 0xeadab0aba3b2dbe5, .lo = 0x2b45ac74ccea842e }, // 5^-106
    .{ .hi = 0x92c8ae6b464fc96f, .lo = 0x3b0b8bc90012929d }, // 5^-105
    .{ .hi = 0xb77ada0617e3bbcb, .lo = 0x09ce6ebb40173744 }, // 5^-104
    .{ .hi = 0xe55990879ddcaabd, .lo = 0xcc420a6a101d0515 }, // 5^-103
    .{ .hi = 0x8f57fa54c2a9eab6, .lo = 0x9fa946824a12232d }, // 5^-102
    .{ .hi = 0xb32df8e9f3546564, .lo = 0x47939822dc96abf9 }, // 5^-101
    .{ .hi = 0xdff9772470297ebd, .lo = 0x59787e2b93bc56f7 }, // 5^-100
    .{ .hi = 0x8bfbea76c619ef36, .lo = 0x57eb4edb3c55b65a }, // 5^-99
    .{ .hi = 0xaefae51477a06b03, .lo = 0xede622920b6b23f1 }, // 5^-98
    .{ .hi = 0xdab99e59958885c4, .lo = 0xe95fab368e45eced }, // 5^-97
    .{ .hi = 0x88b402f7fd75539b, .lo = 0x11dbcb0218ebb414 }, // 5^-96
    .{ .hi = 0xaae103b5fcd2a881, .lo = 0xd652bdc29f26a119 }, // 5^-95
    .{ .hi = 0xd59944a37c0752a2, .lo = 0x4be76d3346f0495f }, // 5^-94
    .{ .hi = 0x857fcae62d8493a5, .lo = 0x6f70a4400c562ddb }, // 5^-93
    .{ .hi = 0xa6dfbd9fb8e5b88e, .lo = 0xcb4ccd500f6bb952 }, // 5^-92
    .{ .hi = 0xd097ad07a71f26b2, .lo = 0x7e2000a41346a7a7 }, // 5^-91
    .{ .hi = 0x825ecc24c873782f, .lo = 0x8ed400668c0c28c8 }, // 5^-90
    .{ .hi = 0xa2f67f2dfa90563b, .lo = 0x728900802f0f32fa }, // 5^-89
    .{ .hi = 0xcbb41ef979346bca, .lo = 0x4f2b40a03ad2ffb9 }, // 5^-88
    .{ .hi = 0xfea126b7d78186bc, .lo = 0xe2f610c84987bfa8 }, // 5^-87
    .{ .hi = 0x9f24b832e6b0f436, .lo = 0x0dd9ca7d2df4d7c9 }, // 5^-86
    .{ .hi = 0xc6ede63fa05d3143, .lo = 0x91503d1c79720dbb }, // 5^-85
    .{ .hi = 0xf8a95fcf88747d94, .lo = 0x75a44c6397ce912a }, // 5^-84
    .{ .hi = 0x9b69dbe1b548ce7c, .lo = 0xc986afbe3ee11aba }, // 5^-83
    .{ .hi = 0xc24452da229b021b, .lo = 0xfbe85badce996168 }, // 5^-82
    .{ .hi = 0xf2d56790ab41c2a2, .lo = 0xfae27299423fb9c3 }, // 5^-81
    .{ .hi = 0x97c560ba6b0919a5, .lo = 0xdccd879fc967d41a }, // 5^-80
    .{ .hi = 0xbdb6b8e905cb600f, .lo = 0x5400e987bbc1c920 }, // 5^-79
    .{ .hi = 0xed246723473e3813, .lo = 0x290123e9aab23b68 }, // 5^-78
    .{ .hi = 0x9436c0760c86e30b, .lo = 0xf9a0b6720aaf6521 }, // 5^-77
    .{ .hi = 0xb94470938fa89bce, .lo = 0xf808e40e8d5b3e69 }, // 5^-76
    .{ .hi = 0xe7958cb87392c2c2, .lo = 0xb60b1d1230b20e04 }, // 5^-75
    .{ .hi = 0x90bd77f3483bb9b9, .lo = 0xb1c6f22b5e6f48c2 }, // 5^-74
    .{ .hi = 0xb4ecd5f01a4aa828, .lo = 0x1e38aeb6360b1af3 }, // 5^-73
    .{ .hi = 0xe2280b6c20dd5232, .lo = 0x25c6da63c38de1b0 }, // 5^-72
    .{ .hi = 0x8d590723948a535f, .lo = 0x579c487e5a38ad0e }, // 5^-71
    .{ .hi = 0xb0af48ec79ace837, .lo = 0x2d835a9df0c6d851 }, // 5^-70
    .{ .hi = 0xdcdb1b2798182244, .lo = 0xf8e431456cf88e65 }, // 5^-69
    .{ .hi = 0x8a08f0f8bf0f156b, .lo = 0x1b8e9ecb641b58ff }, // 5^-68
    .{ .hi = 0xac8b2d36eed2dac5, .lo = 0xe272467e3d222f3f }, // 5^-67
    .{ .hi = 0xd7adf884aa879177, .lo = 0x5b0ed81dcc6abb0f }, // 5^-66
    .{ .hi = 0x86ccbb52ea94baea, .lo = 0x98e947129fc2b4e9 }, // 5^-65
    .{ .hi = 0xa87fea27a539e9a5, .lo = 0x3f2398d747b36224 }, // 5^-64
    .{ .hi = 0xd29fe4b18e88640e, .lo = 0x8eec7f0d19a03aad }, // 5^-63
    .{ .hi = 0x83a3eeeef9153e89, .lo = 0x1953cf68300424ac }, // 5^-62
    .{ .hi = 0xa48ceaaab75a8e2b, .lo = 0x5fa8c3423c052dd7 }, // 5^-61
    .{ .hi = 0xcdb02555653131b6, .lo = 0x3792f412cb06794d }, // 5^-60
    .{ .hi = 0x808e17555f3ebf11, .lo = 0xe2bbd88bbee40bd0 }, // 5^-59
    .{ .hi = 0xa0b19d2ab70e6ed6, .lo = 0x5b6aceaeae9d0ec4 }, // 5^-58
    .{ .hi = 0xc8de047564d20a8b, .lo = 0xf245825a5a445275 }, // 5^-57
    .{ .hi = 0xfb158592be068d2e, .lo = 0xeed6e2f0f0d56712 }, // 5^-56
    .{ .hi = 0x9ced737bb6c4183d, .lo = 0x55464dd69685606b }, // 5^-55
    .{ .hi = 0xc428d05aa4751e4c, .lo = 0xaa97e14c3c26b886 }, // 5^-54
    .{ .hi = 0xf53304714d9265df, .lo = 0xd53dd99f4b3066a8 }, // 5^-53
    .{ .hi = 0x993fe2c6d07b7fab, .lo = 0xe546a8038efe4029 }, // 5^-52
    .{ .hi = 0xbf8fdb78849a5f96, .lo = 0xde98520472bdd033 }, // 5^-51
    .{ .hi = 0xef73d256a5c0f77c, .lo = 0x963e66858f6d4440 }, // 5^-50
    .{ .hi = 0x95a8637627989aad, .lo = 0xdde7001379a44aa8 }, // 5^-49
    .{ .hi = 0xbb127c53b17ec159, .lo = 0x5560c018580d5d52 }, // 5^-48
    .{ .hi = 0xe9d71b689dde71af, .lo = 0xaab8f01e6e10b4a6 }, // 5^-47
    .{ .hi = 0x9226712162ab070d, .lo = 0xcab3961304ca70e8 }, // 5^-46
    .{ .hi = 0xb6b00d69bb55c8d1, .lo = 0x3d607b97c5fd0d22 }, // 5^-45
    .{ .hi = 0xe45c10c42a2b3b05, .lo = 0x8cb89a7db77c506a }, // 5^-44
    .{ .hi = 0x8eb98a7a9a5b04e3, .lo = 0x77f3608e92adb242 }, // 5^-43
    .{ .hi = 0xb267ed1940f1c61c, .lo = 0x55f038b237591ed3 }, // 5^-42
    .{ .hi = 0xdf01e85f912e37a3, .lo = 0x6b6c46dec52f6688 }, // 5^-41
    .{ .hi = 0x8b61313bbabce2c6, .lo = 0x2323ac4b3b3da015 }, // 5^-40
    .{ .hi = 0xae397d8aa96c1b77, .lo = 0xabec975e0a0d081a }, // 5^-39
    .{ .hi = 0xd9c7dced53c72255, .lo = 0x96e7bd358c904a21 }, // 5^-38
    .{ .hi = 0x881cea14545c7575, .lo = 0x7e50d64177da2e54 }, // 5^-37
    .{ .hi = 0xaa242499697392d2, .lo = 0xdde50bd1d5d0b9e9 }, // 5^-36
    .{ .hi = 0xd4ad2dbfc3d07787, .lo = 0x955e4ec64b44e864 }, // 5^-35
    .{ .hi = 0x84ec3c97da624ab4, .lo = 0xbd5af13bef0b113e }, // 5^-34
    .{ .hi = 0xa6274bbdd0fadd61, .lo = 0xecb1ad8aeacdd58e }, // 5^-33
    .{ .hi = 0xcfb11ead453994ba, .lo = 0x67de18eda5814af2 }, // 5^-32
    .{ .hi = 0x81ceb32c4b43fcf4, .lo = 0x80eacf948770ced7 }, // 5^-31
    .{ .hi = 0xa2425ff75e14fc31, .lo = 0xa1258379a94d028d }, // 5^-30
    .{ .hi = 0xcad2f7f5359a3b3e, .lo = 0x096ee45813a04330 }, // 5^-29
    .{ .hi = 0xfd87b5f28300ca0d, .lo = 0x8bca9d6e188853fc }, // 5^-28
    .{ .hi = 0x9e74d1b791e07e48, .lo = 0x775ea264cf55347e }, // 5^-27
    .{ .hi = 0xc612062576589dda, .lo = 0x95364afe032a819e }, // 5^-26
    .{ .hi = 0xf79687aed3eec551, .lo = 0x3a83ddbd83f52205 }, // 5^-25
    .{ .hi = 0x9abe14cd44753b52, .lo = 0xc4926a9672793543 }, // 5^-24
    .{ .hi = 0xc16d9a0095928a27, .lo = 0x75b7053c0f178294 }, // 5^-23
    .{ .hi = 0xf1c90080baf72cb1, .lo = 0x5324c68b12dd6339 }, // 5^-22
    .{ .hi = 0x971da05074da7bee, .lo = 0xd3f6fc16ebca5e04 }, // 5^-21
    .{ .hi = 0xbce5086492111aea, .lo = 0x88f4bb1ca6bcf585 }, // 5^-20
    .{ .hi = 0xec1e4a7db69561a5, .lo = 0x2b31e9e3d06c32e6 }, // 5^-19
    .{ .hi = 0x9392ee8e921d5d07, .lo = 0x3aff322e62439fd0 }, // 5^-18
    .{ .hi = 0xb877aa3236a4b449, .lo = 0x09befeb9fad487c3 }, // 5^-17
    .{ .hi = 0xe69594bec44de15b, .lo = 0x4c2ebe687989a9b4 }, // 5^-16
    .{ .hi = 0x901d7cf73ab0acd9, .lo = 0x0f9d37014bf60a11 }, // 5^-15
    .{ .hi = 0xb424dc35095cd80f, .lo = 0x538484c19ef38c95 }, // 5^-14
    .{ .hi = 0xe12e13424bb40e13, .lo = 0x2865a5f206b06fba }, // 5^-13
    .{ .hi = 0x8cbccc096f5088cb, .lo = 0xf93f87b7442e45d4 }, // 5^-12
    .{ .hi = 0xafebff0bcb24aafe, .lo = 0xf78f69a51539d749 }, // 5^-11
    .{ .hi = 0xdbe6fecebdedd5be, .lo = 0xb573440e5a884d1c }, // 5^-10
    .{ .hi = 0x89705f4136b4a597, .lo = 0x31680a88f8953031 }, // 5^-9
    .{ .hi = 0xabcc77118461cefc, .lo = 0xfdc20d2b36ba7c3e }, // 5^-8
    .{ .hi = 0xd6bf94d5e57a42bc, .lo = 0x3d32907604691b4d }, // 5^-7
    .{ .hi = 0x8637bd05af6c69b5, .lo = 0xa63f9a49c2c1b110 }, // 5^-6
    .{ .hi = 0xa7c5ac471b478423, .lo = 0x0fcf80dc33721d54 }, // 5^-5
    .{ .hi = 0xd1b71758e219652b, .lo = 0xd3c36113404ea4a9 }, // 5^-4
    .{ .hi = 0x83126e978d4fdf3b, .lo = 0x645a1cac083126ea }, // 5^-3
    .{ .hi = 0xa3d70a3d70a3d70a, .lo = 0x3d70a3d70a3d70a4 }, // 5^-2
    .{ .hi = 0xcccccccccccccccc, .lo = 0xcccccccccccccccd }, // 5^-1
    .{ .hi = 0x8000000000000000, .lo = 0x0000000000000000 }, // 5^0
    .{ .hi = 0xa000000000000000, .lo = 0x0000000000000000 }, // 5^1
    .{ .hi = 0xc800000000000000, .lo = 0x0000000000000000 }, // 5^2
    .{ .hi = 0xfa00000000000000, .lo = 0x0000000000000000 }, // 5^3
    .{ .hi = 0x9c40000000000000, .lo = 0x0000000000000000 }, // 5^4
    .{ .hi = 0xc350000000000000, .lo = 0x0000000000000000 }, // 5^5
    .{ .hi = 0xf424000000000000, .lo = 0x0000000000000000 }, // 5^6
    .{ .hi = 0x9896800000000000, .lo = 0x0000000000000000 }, // 5^7
    .{ .hi = 0xbebc200000000000, .lo = 0x0000000000000000 }, // 5^8
    .{ .hi = 0xee6b280000000000, .lo = 0x0000000000000000 }, // 5^9
    .{ .hi = 0x9502f90000000000, .lo = 0x0000000000000000 }, // 5^10
    .{ .hi = 0xba43b74000000000, .lo = 0x0000000000000000 }, // 5^11
    .{ .hi = 0xe8d4a51000000000, .lo = 0x0000000000000000 }, // 5^12
    .{ .hi = 0x9184e72a00000000, .lo = 0x0000000000000000 }, // 5^13
    .{ .hi = 0xb5e620f480000000, .lo = 0x0000000000000000 }, // 5^14
    .{ .hi = 0xe35fa931a0000000, .lo = 0x0000000000000000 }, // 5^15
    .{ .hi = 0x8e1bc9bf04000000, .lo = 0x0000000000000000 }, // 5^16
    .{ .hi = 0xb1a2bc2ec5000000, .lo = 0x0000000000000000 }, // 5^17
    .{ .hi = 0xde0b6b3a76400000, .lo = 0x0000000000000000 }, // 5^18
    .{ .hi = 0x8ac7230489e80000, .lo = 0x0000000000000000 }, // 5^19
    .{ .hi = 0xad78ebc5ac620000, .lo = 0x0000000000000000 }, // 5^20
    .{ .hi = 0xd8d726b7177a8000, .lo = 0x0000000000000000 }, // 5^21
    .{ .hi = 0x878678326eac9000, .lo = 0x0000000000000000 }, // 5^22
    .{ .hi = 0xa968163f0a57b400, .lo = 0x0000000000000000 }, // 5^23
    .{ .hi = 0xd3c21bcecceda100, .lo = 0x0000000000000000 }, // 5^24
    .{ .hi = 0x84595161401484a0, .lo = 0x0000000000000000 }, // 5^25
    .{ .hi = 0xa56fa5b99019a5c8, .lo = 0x0000000000000000 }, // 5^26
    .{ .hi = 0xcecb8f27f4200f3a, .lo = 0x0000000000000000 }, // 5^27
    .{ .hi = 0x813f3978f8940984, .lo = 0x4000000000000000 }, // 5^28
    .{ .hi = 0xa18f07d736b90be5, .lo = 0x5000000000000000 }, // 5^29
    .{ .hi = 0xc9f2c9cd04674ede, .lo = 0xa400000000000000 }, // 5^30
    .{ .hi = 0xfc6f7c4045812296, .lo = 0x4d00000000000000 }, // 5^31
    .{ .hi = 0x9dc5ada82b70b59d, .lo = 0xf020000000000000 }, // 5^32
    .{ .hi = 0xc5371912364ce305, .lo = 0x6c28000000000000 }, // 5^33
    .{ .hi = 0xf684df56c3e01bc6, .lo = 0xc732000000000000 }, // 5^34
    .{ .hi = 0x9a130b963a6c115c, .lo = 0x3c7f400000000000 }, // 5^35
    .{ .hi = 0xc097ce7bc90715b3, .lo = 0x4b9f100000000000 }, // 5^36
    .{ .hi = 0xf0bdc21abb48db20, .lo = 0x1e86d40000000000 }, // 5^37
    .{ .hi = 0x96769950b50d88f4, .lo = 0x1314448000000000 }, // 5^38
    .{ .hi = 0xbc143fa4e250eb31, .lo = 0x17d955a000000000 }, // 5^39
    .{ .hi = 0xeb194f8e1ae525fd, .lo = 0x5dcfab0800000000 }, // 5^40
    .{ .hi = 0x92efd1b8d0cf37be, .lo = 0x5aa1cae500000000 }, // 5^41
    .{ .hi = 0xb7abc627050305ad, .lo = 0xf14a3d9e40000000 }, // 5^42
    .{ .hi = 0xe596b7b0c643c719, .lo = 0x6d9ccd05d0000000 }, // 5^43
    .{ .hi = 0x8f7e32ce7bea5c6f, .lo = 0xe4820023a2000000 }, // 5^44
    .{ .hi = 0xb35dbf821ae4f38b, .lo = 0xdda2802c8a800000 }, // 5^45
    .{ .hi = 0xe0352f62a19e306e, .lo = 0xd50b2037ad200000 }, // 5^46
    .{ .hi = 0x8c213d9da502de45, .lo = 0x4526f422cc340000 }, // 5^47
    .{ .hi = 0xaf298d050e4395d6, .lo = 0x9670b12b7f410000 }, // 5^48
    .{ .hi = 0xdaf3f04651d47b4c, .lo = 0x3c0cdd765f114000 }, // 5^49
    .{ .hi = 0x88d8762bf324cd0f, .lo = 0xa5880a69fb6ac800 }, // 5^50
    .{ .hi = 0xab0e93b6efee0053, .lo = 0x8eea0d047a457a00 }, // 5^51
    .{ .hi = 0xd5d238a4abe98068, .lo = 0x72a4904598d6d880 }, // 5^52
    .{ .hi = 0x85a36366eb71f041, .lo = 0x47a6da2b7f864750 }, // 5^53
    .{ .hi = 0xa70c3c40a64e6c51, .lo = 0x999090b65f67d924 }, // 5^54
    .{ .hi = 0xd0cf4b50cfe20765, .lo = 0xfff4b4e3f741cf6d }, // 5^55
    .{ .hi = 0x82818f1281ed449f, .lo = 0xbff8f10e7a8921a4 }, // 5^56
    .{ .hi = 0xa321f2d7226895c7, .lo = 0xaff72d52192b6a0d }, // 5^57
    .{ .hi = 0xcbea6f8ceb02bb39, .lo = 0x9bf4f8a69f764490 }, // 5^58
    .{ .hi = 0xfee50b7025c36a08, .lo = 0x02f236d04753d5b4 }, // 5^59
    .{ .hi = 0x9f4f2726179a2245, .lo = 0x01d762422c946590 }, // 5^60
    .{ .hi = 0xc722f0ef9d80aad6, .lo = 0x424d3ad2b7b97ef5 }, // 5^61
    .{ .hi = 0xf8ebad2b84e0d58b, .lo = 0xd2e0898765a7deb2 }, // 5^62
    .{ .hi = 0x9b934c3b330c8577, .lo = 0x63cc55f49f88eb2f }, // 5^63
    .{ .hi = 0xc2781f49ffcfa6d5, .lo = 0x3cbf6b71c76b25fb }, // 5^64
    .{ .hi = 0xf316271c7fc3908a, .lo = 0x8bef464e3945ef7a }, // 5^65
    .{ .hi = 0x97edd871cfda3a56, .lo = 0x97758bf0e3cbb5ac }, // 5^66
    .{ .hi = 0xbde94e8e43d0c8ec, .lo = 0x3d52eeed1cbea317 }, // 5^67
    .{ .hi = 0xed63a231d4c4fb27, .lo = 0x4ca7aaa863ee4bdd }, // 5^68
    .{ .hi = 0x945e455f24fb1cf8, .lo = 0x8fe8caa93e74ef6a }, // 5^69
    .{ .hi = 0xb975d6b6ee39e436, .lo = 0xb3e2fd538e122b44 }, // 5^70
    .{ .hi = 0xe7d34c64a9c85d44, .lo = 0x60dbbca87196b616 }, // 5^71
    .{ .hi = 0x90e40fbeea1d3a4a, .lo = 0xbc8955e946fe31cd }, // 5^72
    .{ .hi = 0xb51d13aea4a488dd, .lo = 0x6babab6398bdbe41 }, // 5^73
    .{ .hi = 0xe264589a4dcdab14, .lo = 0xc696963c7eed2dd1 }, // 5^74
    .{ .hi = 0x8d7eb76070a08aec, .lo = 0xfc1e1de5cf543ca2 }, // 5^75
    .{ .hi = 0xb0de65388cc8ada8, .lo = 0x3b25a55f43294bcb }, // 5^76
    .{ .hi = 0xdd15fe86affad912, .lo = 0x49ef0eb713f39ebe }, // 5^77
    .{ .hi = 0x8a2dbf142dfcc7ab, .lo = 0x6e3569326c784337 }, // 5^78
    .{ .hi = 0xacb92ed9397bf996, .lo = 0x49c2c37f07965404 }, // 5^79
    .{ .hi = 0xd7e77a8f87daf7fb, .lo = 0xdc33745ec97be906 }, // 5^80
    .{ .hi = 0x86f0ac99b4e8dafd, .lo = 0x69a028bb3ded71a3 }, // 5^81
    .{ .hi = 0xa8acd7c0222311bc, .lo = 0xc40832ea0d68ce0c }, // 5^82
    .{ .hi = 0xd2d80db02aabd62b, .lo = 0xf50a3fa490c30190 }, // 5^83
    .{ .hi = 0x83c7088e1aab65db, .lo = 0x792667c6da79e0fa }, // 5^84
    .{ .hi = 0xa4b8cab1a1563f52, .lo = 0x577001b891185938 }, // 5^85
    .{ .hi = 0xcde6fd5e09abcf26, .lo = 0xed4c0226b55e6f86 }, // 5^86
    .{ .hi = 0x80b05e5ac60b6178, .lo = 0x544f8158315b05b4 }, // 5^87
    .{ .hi = 0xa0dc75f1778e39d6, .lo = 0x696361ae3db1c721 }, // 5^88
    .{ .hi = 0xc913936dd571c84c, .lo = 0x03bc3a19cd1e38e9 }, // 5^89
    .{ .hi = 0xfb5878494ace3a5f, .lo = 0x04ab48a04065c723 }, // 5^90
    .{ .hi = 0x9d174b2dcec0e47b, .lo = 0x62eb0d64283f9c76 }, // 5^91
    .{ .hi = 0xc45d1df942711d9a, .lo = 0x3ba5d0bd324f8394 }, // 5^92
    .{ .hi = 0xf5746577930d6500, .lo = 0xca8f44ec7ee36479 }, // 5^93
    .{ .hi = 0x9968bf6abbe85f20, .lo = 0x7e998b13cf4e1ecb }, // 5^94
    .{ .hi = 0xbfc2ef456ae276e8, .lo = 0x9e3fedd8c321a67e }, // 5^95
    .{ .hi = 0xefb3ab16c59b14a2, .lo = 0xc5cfe94ef3ea101e }, // 5^96
    .{ .hi = 0x95d04aee3b80ece5, .lo = 0xbba1f1d158724a12 }, // 5^97
    .{ .hi = 0xbb445da9ca61281f, .lo = 0x2a8a6e45ae8edc97 }, // 5^98
    .{ .hi = 0xea1575143cf97226, .lo = 0xf52d09d71a3293bd }, // 5^99
    .{ .hi = 0x924d692ca61be758, .lo = 0x593c2626705f9c56 }, // 5^100
    .{ .hi = 0xb6e0c377cfa2e12e, .lo = 0x6f8b2fb00c77836c }, // 5^101
    .{ .hi = 0xe498f455c38b997a, .lo = 0x0b6dfb9c0f956447 }, // 5^102
    .{ .hi = 0x8edf98b59a373fec, .lo = 0x4724bd4189bd5eac }, // 5^103
    .{ .hi = 0xb2977ee300c50fe7, .lo = 0x58edec91ec2cb657 }, // 5^104
    .{ .hi = 0xdf3d5e9bc0f653e1, .lo = 0x2f2967b66737e3ed }, // 5^105
    .{ .hi = 0x8b865b215899f46c, .lo = 0xbd79e0d20082ee74 }, // 5^106
    .{ .hi = 0xae67f1e9aec07187, .lo = 0xecd8590680a3aa11 }, // 5^107
    .{ .hi = 0xda01ee641a708de9, .lo = 0xe80e6f4820cc9495 }, // 5^108
    .{ .hi = 0x884134fe908658b2, .lo = 0x3109058d147fdcdd }, // 5^109
    .{ .hi = 0xaa51823e34a7eede, .lo = 0xbd4b46f0599fd415 }, // 5^110
    .{ .hi = 0xd4e5e2cdc1d1ea96, .lo = 0x6c9e18ac7007c91a }, // 5^111
    .{ .hi = 0x850fadc09923329e, .lo = 0x03e2cf6bc604ddb0 }, // 5^112
    .{ .hi = 0xa6539930bf6bff45, .lo = 0x84db8346b786151c }, // 5^113
    .{ .hi = 0xcfe87f7cef46ff16, .lo = 0xe612641865679a63 }, // 5^114
    .{ .hi = 0x81f14fae158c5f6e, .lo = 0x4fcb7e8f3f60c07e }, // 5^115
    .{ .hi = 0xa26da3999aef7749, .lo = 0xe3be5e330f38f09d }, // 5^116
    .{ .hi = 0xcb090c8001ab551c, .lo = 0x5cadf5bfd3072cc5 }, // 5^117
    .{ .hi = 0xfdcb4fa002162a63, .lo = 0x73d9732fc7c8f7f6 }, // 5^118
    .{ .hi = 0x9e9f11c4014dda7e, .lo = 0x2867e7fddcdd9afa }, // 5^119
    .{ .hi = 0xc646d63501a1511d, .lo = 0xb281e1fd541501b8 }, // 5^120
    .{ .hi = 0xf7d88bc24209a565, .lo = 0x1f225a7ca91a4226 }, // 5^121
    .{ .hi = 0x9ae757596946075f, .lo = 0x3375788de9b06958 }, // 5^122
    .{ .hi = 0xc1a12d2fc3978937, .lo = 0x0052d6b1641c83ae }, // 5^123
    .{ .hi = 0xf209787bb47d6b84, .lo = 0xc0678c5dbd23a49a }, // 5^124
    .{ .hi = 0x9745eb4d50ce6332, .lo = 0xf840b7ba963646e0 }, // 5^125
    .{ .hi = 0xbd176620a501fbff, .lo = 0xb650e5a93bc3d898 }, // 5^126
    .{ .hi = 0xec5d3fa8ce427aff, .lo = 0xa3e51f138ab4cebe }, // 5^127
    .{ .hi = 0x93ba47c980e98cdf, .lo = 0xc66f336c36b10137 }, // 5^128
    .{ .hi = 0xb8a8d9bbe123f017, .lo = 0xb80b0047445d4184 }, // 5^129
    .{ .hi = 0xe6d3102ad96cec1d, .lo = 0xa60dc059157491e5 }, // 5^130
    .{ .hi = 0x9043ea1ac7e41392, .lo = 0x87c89837ad68db2f }, // 5^131
    .{ .hi = 0xb454e4a179dd1877, .lo = 0x29babe4598c311fb }, // 5^132
    .{ .hi = 0xe16a1dc9d8545e94, .lo = 0xf4296dd6fef3d67a }, // 5^133
    .{ .hi = 0x8ce2529e2734bb1d, .lo = 0x1899e4a65f58660c }, // 5^134
    .{ .hi = 0xb01ae745b101e9e4, .lo = 0x5ec05dcff72e7f8f }, // 5^135
    .{ .hi = 0xdc21a1171d42645d, .lo = 0x76707543f4fa1f73 }, // 5^136
    .{ .hi = 0x899504ae72497eba, .lo = 0x6a06494a791c53a8 }, // 5^137
    .{ .hi = 0xabfa45da0edbde69, .lo = 0x0487db9d17636892 }, // 5^138
    .{ .hi = 0xd6f8d7509292d603, .lo = 0x45a9d2845d3c42b6 }, // 5^139
    .{ .hi = 0x865b86925b9bc5c2, .lo = 0x0b8a2392ba45a9b2 }, // 5^140
    .{ .hi = 0xa7f26836f282b732, .lo = 0x8e6cac7768d7141e }, // 5^141
    .{ .hi = 0xd1ef0244af2364ff, .lo = 0x3207d795430cd926 }, // 5^142
    .{ .hi = 0x8335616aed761f1f, .lo = 0x7f44e6bd49e807b8 }, // 5^143
    .{ .hi = 0xa402b9c5a8d3a6e7, .lo = 0x5f16206c9c6209a6 }, // 5^144
    .{ .hi = 0xcd036837130890a1, .lo = 0x36dba887c37a8c0f }, // 5^145
    .{ .hi = 0x802221226be55a64, .lo = 0xc2494954da2c9789 }, // 5^146
    .{ .hi = 0xa02aa96b06deb0fd, .lo = 0xf2db9baa10b7bd6c }, // 5^147
    .{ .hi = 0xc83553c5c8965d3d, .lo = 0x6f92829494e5acc7 }, // 5^148
    .{ .hi = 0xfa42a8b73abbf48c, .lo = 0xcb772339ba1f17f9 }, // 5^149
    .{ .hi = 0x9c69a97284b578d7, .lo = 0xff2a760414536efb }, // 5^150
    .{ .hi = 0xc38413cf25e2d70d, .lo = 0xfef5138519684aba }, // 5^151
    .{ .hi = 0xf46518c2ef5b8cd1, .lo = 0x7eb258665fc25d69 }, // 5^152
    .{ .hi = 0x98bf2f79d5993802, .lo = 0xef2f773ffbd97a61 }, // 5^153
    .{ .hi = 0xbeeefb584aff8603, .lo = 0xaafb550ffacfd8fa }, // 5^154
    .{ .hi = 0xeeaaba2e5dbf6784, .lo = 0x95ba2a53f983cf38 }, // 5^155
    .{ .hi = 0x952ab45cfa97a0b2, .lo = 0xdd945a747bf26183 }, // 5^156
    .{ .hi = 0xba756174393d88df, .lo = 0x94f971119aeef9e4 }, // 5^157
    .{ .hi = 0xe912b9d1478ceb17, .lo = 0x7a37cd5601aab85d }, // 5^158
    .{ .hi = 0x91abb422ccb812ee, .lo = 0xac62e055c10ab33a }, // 5^159
    .{ .hi = 0xb616a12b7fe617aa, .lo = 0x577b986b314d6009 }, // 5^160
    .{ .hi = 0xe39c49765fdf9d94, .lo = 0xed5a7e85fda0b80b }, // 5^161
    .{ .hi = 0x8e41ade9fbebc27d, .lo = 0x14588f13be847307 }, // 5^162
    .{ .hi = 0xb1d219647ae6b31c, .lo = 0x596eb2d8ae258fc8 }, // 5^163
    .{ .hi = 0xde469fbd99a05fe3, .lo = 0x6fca5f8ed9aef3bb }, // 5^164
    .{ .hi = 0x8aec23d680043bee, .lo = 0x25de7bb9480d5854 }, // 5^165
    .{ .hi = 0xada72ccc20054ae9, .lo = 0xaf561aa79a10ae6a }, // 5^166
    .{ .hi = 0xd910f7ff28069da4, .lo = 0x1b2ba1518094da04 }, // 5^167
    .{ .hi = 0x87aa9aff79042286, .lo = 0x90fb44d2f05d0842 }, // 5^168
    .{ .hi = 0xa99541bf57452b28, .lo = 0x353a1607ac744a53 }, // 5^169
    .{ .hi = 0xd3fa922f2d1675f2, .lo = 0x42889b8997915ce8 }, // 5^170
    .{ .hi = 0x847c9b5d7c2e09b7, .lo = 0x69956135febada11 }, // 5^171
    .{ .hi = 0xa59bc234db398c25, .lo = 0x43fab9837e699095 }, // 5^172
    .{ .hi = 0xcf02b2c21207ef2e, .lo = 0x94f967e45e03f4bb }, // 5^173
    .{ .hi = 0x8161afb94b44f57d, .lo = 0x1d1be0eebac278f5 }, // 5^174
    .{ .hi = 0xa1ba1ba79e1632dc, .lo = 0x6462d92a69731732 }, // 5^175
    .{ .hi = 0xca28a291859bbf93, .lo = 0x7d7b8f7503cfdcfe }, // 5^176
    .{ .hi = 0xfcb2cb35e702af78, .lo = 0x5cda735244c3d43e }, // 5^177
    .{ .hi = 0x9defbf01b061adab, .lo = 0x3a0888136afa64a7 }, // 5^178
    .{ .hi = 0xc56baec21c7a1916, .lo = 0x088aaa1845b8fdd0 }, // 5^179
    .{ .hi = 0xf6c69a72a3989f5b, .lo = 0x8aad549e57273d45 }, // 5^180
    .{ .hi = 0x9a3c2087a63f6399, .lo = 0x36ac54e2f678864b }, // 5^181
    .{ .hi = 0xc0cb28a98fcf3c7f, .lo = 0x84576a1bb416a7dd }, // 5^182
    .{ .hi = 0xf0fdf2d3f3c30b9f, .lo = 0x656d44a2a11c51d5 }, // 5^183
    .{ .hi = 0x969eb7c47859e743, .lo = 0x9f644ae5a4b1b325 }, // 5^184
    .{ .hi = 0xbc4665b596706114, .lo = 0x873d5d9f0dde1fee }, // 5^185
    .{ .hi = 0xeb57ff22fc0c7959, .lo = 0xa90cb506d155a7ea }, // 5^186
    .{ .hi = 0x9316ff75dd87cbd8, .lo = 0x09a7f12442d588f2 }, // 5^187
    .{ .hi = 0xb7dcbf5354e9bece, .lo = 0x0c11ed6d538aeb2f }, // 5^188
    .{ .hi = 0xe5d3ef282a242e81, .lo = 0x8f1668c8a86da5fa }, // 5^189
    .{ .hi = 0x8fa475791a569d10, .lo = 0xf96e017d694487bc }, // 5^190
    .{ .hi = 0xb38d92d760ec4455, .lo = 0x37c981dcc395a9ac }, // 5^191
    .{ .hi = 0xe070f78d3927556a, .lo = 0x85bbe253f47b1417 }, // 5^192
    .{ .hi = 0x8c469ab843b89562, .lo = 0x93956d7478ccec8e }, // 5^193
    .{ .hi = 0xaf58416654a6babb, .lo = 0x387ac8d1970027b2 }, // 5^194
    .{ .hi = 0xdb2e51bfe9d0696a, .lo = 0x06997b05fcc0319e }, // 5^195
    .{ .hi = 0x88fcf317f22241e2, .lo = 0x441fece3bdf81f03 }, // 5^196
    .{ .hi = 0xab3c2fddeeaad25a, .lo = 0xd527e81cad7626c3 }, // 5^197
    .{ .hi = 0xd60b3bd56a5586f1, .lo = 0x8a71e223d8d3b074 }, // 5^198
    .{ .hi = 0x85c7056562757456, .lo = 0xf6872d5667844e49 }, // 5^199
    .{ .hi = 0xa738c6bebb12d16c, .lo = 0xb428f8ac016561db }, // 5^200
    .{ .hi = 0xd106f86e69d785c7, .lo = 0xe13336d701beba52 }, // 5^201
    .{ .hi = 0x82a45b450226b39c, .lo = 0xecc0024661173473 }, // 5^202
    .{ .hi = 0xa34d721642b06084, .lo = 0x27f002d7f95d0190 }, // 5^203
    .{ .hi = 0xcc20ce9bd35c78a5, .lo = 0x31ec038df7b441f4 }, // 5^204
    .{ .hi = 0xff290242c83396ce, .lo = 0x7e67047175a15271 }, // 5^205
    .{ .hi = 0x9f79a169bd203e41, .lo = 0x0f0062c6e984d386 }, // 5^206
    .{ .hi = 0xc75809c42c684dd1, .lo = 0x52c07b78a3e60868 }, // 5^207
    .{ .hi = 0xf92e0c3537826145, .lo = 0xa7709a56ccdf8a82 }, // 5^208
    .{ .hi = 0x9bbcc7a142b17ccb, .lo = 0x88a66076400bb691 }, // 5^209
    .{ .hi = 0xc2abf989935ddbfe, .lo = 0x6acff893d00ea435 }, // 5^210
    .{ .hi = 0xf356f7ebf83552fe, .lo = 0x0583f6b8c4124d43 }, // 5^211
    .{ .hi = 0x98165af37b2153de, .lo = 0xc3727a337a8b704a }, // 5^212
    .{ .hi = 0xbe1bf1b059e9a8d6, .lo = 0x744f18c0592e4c5c }, // 5^213
    .{ .hi = 0xeda2ee1c7064130c, .lo = 0x1162def06f79df73 }, // 5^214
    .{ .hi = 0x9485d4d1c63e8be7, .lo = 0x8addcb5645ac2ba8 }, // 5^215
    .{ .hi = 0xb9a74a0637ce2ee1, .lo = 0x6d953e2bd7173692 }, // 5^216
    .{ .hi = 0xe8111c87c5c1ba99, .lo = 0xc8fa8db6ccdd0437 }, // 5^217
    .{ .hi = 0x910ab1d4db9914a0, .lo = 0x1d9c9892400a22a2 }, // 5^218
    .{ .hi = 0xb54d5e4a127f59c8, .lo = 0x2503beb6d00cab4b }, // 5^219
    .{ .hi = 0xe2a0b5dc971f303a, .lo = 0x2e44ae64840fd61d }, // 5^220
    .{ .hi = 0x8da471a9de737e24, .lo = 0x5ceaecfed289e5d2 }, // 5^221
    .{ .hi = 0xb10d8e1456105dad, .lo = 0x7425a83e872c5f47 }, // 5^222
    .{ .hi = 0xdd50f1996b947518, .lo = 0xd12f124e28f77719 }, // 5^223
    .{ .hi = 0x8a5296ffe33cc92f, .lo = 0x82bd6b70d99aaa6f }, // 5^224
    .{ .hi = 0xace73cbfdc0bfb7b, .lo = 0x636cc64d1001550b }, // 5^225
    .{ .hi = 0xd8210befd30efa5a, .lo = 0x3c47f7e05401aa4e }, // 5^226
    .{ .hi = 0x8714a775e3e95c78, .lo = 0x65acfaec34810a71 }, // 5^227
    .{ .hi = 0xa8d9d1535ce3b396, .lo = 0x7f1839a741a14d0d }, // 5^228
    .{ .hi = 0xd31045a8341ca07c, .lo = 0x1ede48111209a050 }, // 5^229
    .{ .hi = 0x83ea2b892091e44d, .lo = 0x934aed0aab460432 }, // 5^230
    .{ .hi = 0xa4e4b66b68b65d60, .lo = 0xf81da84d5617853f }, // 5^231
    .{ .hi = 0xce1de40642e3f4b9, .lo = 0x36251260ab9d668e }, // 5^232
    .{ .hi = 0x80d2ae83e9ce78f3, .lo = 0xc1d72b7c6b426019 }, // 5^233
    .{ .hi = 0xa1075a24e4421730, .lo = 0xb24cf65b8612f81f }, // 5^234
    .{ .hi = 0xc94930ae1d529cfc, .lo = 0xdee033f26797b627 }, // 5^235
    .{ .hi = 0xfb9b7cd9a4a7443c, .lo = 0x169840ef017da3b1 }, // 5^236
    .{ .hi = 0x9d412e0806e88aa5, .lo = 0x8e1f289560ee864e }, // 5^237
    .{ .hi = 0xc491798a08a2ad4e, .lo = 0xf1a6f2bab92a27e2 }, // 5^238
    .{ .hi = 0xf5b5d7ec8acb58a2, .lo = 0xae10af696774b1db }, // 5^239
    .{ .hi = 0x9991a6f3d6bf1765, .lo = 0xacca6da1e0a8ef29 }, // 5^240
    .{ .hi = 0xbff610b0cc6edd3f, .lo = 0x17fd090a58d32af3 }, // 5^241
    .{ .hi = 0xeff394dcff8a948e, .lo = 0xddfc4b4cef07f5b0 }, // 5^242
    .{ .hi = 0x95f83d0a1fb69cd9, .lo = 0x4abdaf101564f98e }, // 5^243
    .{ .hi = 0xbb764c4ca7a4440f, .lo = 0x9d6d1ad41abe37f1 }, // 5^244
    .{ .hi = 0xea53df5fd18d5513, .lo = 0x84c86189216dc5ed }, // 5^245
    .{ .hi = 0x92746b9be2f8552c, .lo = 0x32fd3cf5b4e49bb4 }, // 5^246
    .{ .hi = 0xb7118682dbb66a77, .lo = 0x3fbc8c33221dc2a1 }, // 5^247
    .{ .hi = 0xe4d5e82392a40515, .lo = 0x0fabaf3feaa5334a }, // 5^248
    .{ .hi = 0x8f05b1163ba6832d, .lo = 0x29cb4d87f2a7400e }, // 5^249
    .{ .hi = 0xb2c71d5bca9023f8, .lo = 0x743e20e9ef511012 }, // 5^250
    .{ .hi = 0xdf78e4b2bd342cf6, .lo = 0x914da9246b255416 }, // 5^251
    .{ .hi = 0x8bab8eefb6409c1a, .lo = 0x1ad089b6c2f7548e }, // 5^252
    .{ .hi = 0xae9672aba3d0c320, .lo = 0xa184ac2473b529b1 }, // 5^253
    .{ .hi = 0xda3c0f568cc4f3e8, .lo = 0xc9e5d72d90a2741e }, // 5^254
    .{ .hi = 0x8865899617fb1871, .lo = 0x7e2fa67c7a658892 }, // 5^255
    .{ .hi = 0xaa7eebfb9df9de8d, .lo = 0xddbb901b98feeab7 }, // 5^256
    .{ .hi = 0xd51ea6fa85785631, .lo = 0x552a74227f3ea565 }, // 5^257
    .{ .hi = 0x8533285c936b35de, .lo = 0xd53a88958f87275f }, // 5^258
    .{ .hi = 0xa67ff273b8460356, .lo = 0x8a892abaf368f137 }, // 5^259
    .{ .hi = 0xd01fef10a657842c, .lo = 0x2d2b7569b0432d85 }, // 5^260
    .{ .hi = 0x8213f56a67f6b29b, .lo = 0x9c3b29620e29fc73 }, // 5^261
    .{ .hi = 0xa298f2c501f45f42, .lo = 0x8349f3ba91b47b8f }, // 5^262
    .{ .hi = 0xcb3f2f7642717713, .lo = 0x241c70a936219a73 }, // 5^263
    .{ .hi = 0xfe0efb53d30dd4d7, .lo = 0xed238cd383aa0110 }, // 5^264
    .{ .hi = 0x9ec95d1463e8a506, .lo = 0xf4363804324a40aa }, // 5^265
    .{ .hi = 0xc67bb4597ce2ce48, .lo = 0xb143c6053edcd0d5 }, // 5^266
    .{ .hi = 0xf81aa16fdc1b81da, .lo = 0xdd94b7868e94050a }, // 5^267
    .{ .hi = 0x9b10a4e5e9913128, .lo = 0xca7cf2b4191c8326 }, // 5^268
    .{ .hi = 0xc1d4ce1f63f57d72, .lo = 0xfd1c2f611f63a3f0 }, // 5^269
    .{ .hi = 0xf24a01a73cf2dccf, .lo = 0xbc633b39673c8cec }, // 5^270
    .{ .hi = 0x976e41088617ca01, .lo = 0xd5be0503e085d813 }, // 5^271
    .{ .hi = 0xbd49d14aa79dbc82, .lo = 0x4b2d8644d8a74e18 }, // 5^272
    .{ .hi = 0xec9c459d51852ba2, .lo = 0xddf8e7d60ed1219e }, // 5^273
    .{ .hi = 0x93e1ab8252f33b45, .lo = 0xcabb90e5c942b503 }, // 5^274
    .{ .hi = 0xb8da1662e7b00a17, .lo = 0x3d6a751f3b936243 }, // 5^275
    .{ .hi = 0xe7109bfba19c0c9d, .lo = 0x0cc512670a783ad4 }, // 5^276
    .{ .hi = 0x906a617d450187e2, .lo = 0x27fb2b80668b24c5 }, // 5^277
    .{ .hi = 0xb484f9dc9641e9da, .lo = 0xb1f9f660802dedf6 }, // 5^278
    .{ .hi = 0xe1a63853bbd26451, .lo = 0x5e7873f8a0396973 }, // 5^279
    .{ .hi = 0x8d07e33455637eb2, .lo = 0xdb0b487b6423e1e8 }, // 5^280
    .{ .hi = 0xb049dc016abc5e5f, .lo = 0x91ce1a9a3d2cda62 }, // 5^281
    .{ .hi = 0xdc5c5301c56b75f7, .lo = 0x7641a140cc7810fb }, // 5^282
    .{ .hi = 0x89b9b3e11b6329ba, .lo = 0xa9e904c87fcb0a9d }, // 5^283
    .{ .hi = 0xac2820d9623bf429, .lo = 0x546345fa9fbdcd44 }, // 5^284
    .{ .hi = 0xd732290fbacaf133, .lo = 0xa97c177947ad4095 }, // 5^285
    .{ .hi = 0x867f59a9d4bed6c0, .lo = 0x49ed8eabcccc485d }, // 5^286
    .{ .hi = 0xa81f301449ee8c70, .lo = 0x5c68f256bfff5a74 }, // 5^287
    .{ .hi = 0xd226fc195c6a2f8c, .lo = 0x73832eec6fff3111 }, // 5^288
    .{ .hi = 0x83585d8fd9c25db7, .lo = 0xc831fd53c5ff7eab }, // 5^289
    .{ .hi = 0xa42e74f3d032f525, .lo = 0xba3e7ca8b77f5e55 }, // 5^290
    .{ .hi = 0xcd3a1230c43fb26f, .lo = 0x28ce1bd2e55f35eb }, // 5^291
    .{ .hi = 0x80444b5e7aa7cf85, .lo = 0x7980d163cf5b81b3 }, // 5^292
    .{ .hi = 0xa0555e361951c366, .lo = 0xd7e105bcc332621f }, // 5^293
    .{ .hi = 0xc86ab5c39fa63440, .lo = 0x8dd9472bf3fefaa7 }, // 5^294
    .{ .hi = 0xfa856334878fc150, .lo = 0xb14f98f6f0feb951 }, // 5^295
    .{ .hi = 0x9c935e00d4b9d8d2, .lo = 0x6ed1bf9a569f33d3 }, // 5^296
    .{ .hi = 0xc3b8358109e84f07, .lo = 0x0a862f80ec4700c8 }, // 5^297
    .{ .hi = 0xf4a642e14c6262c8, .lo = 0xcd27bb612758c0fa }, // 5^298
    .{ .hi = 0x98e7e9cccfbd7dbd, .lo = 0x8038d51cb897789c }, // 5^299
    .{ .hi = 0xbf21e44003acdd2c, .lo = 0xe0470a63e6bd56c3 }, // 5^300
    .{ .hi = 0xeeea5d5004981478, .lo = 0x1858ccfce06cac74 }, // 5^301
    .{ .hi = 0x95527a5202df0ccb, .lo = 0x0f37801e0c43ebc8 }, // 5^302
    .{ .hi = 0xbaa718e68396cffd, .lo = 0xd30560258f54e6ba }, // 5^303
    .{ .hi = 0xe950df20247c83fd, .lo = 0x47c6b82ef32a2069 }, // 5^304
    .{ .hi = 0x91d28b7416cdd27e, .lo = 0x4cdc331d57fa5441 }, // 5^305
    .{ .hi = 0xb6472e511c81471d, .lo = 0xe0133fe4adf8e952 }, // 5^306
    .{ .hi = 0xe3d8f9e563a198e5, .lo = 0x58180fddd97723a6 }, // 5^307
    .{ .hi = 0x8e679c2f5e44ff8f, .lo = 0x570f09eaa7ea7648 }, // 5^308
};

// ============================================================================
// Unit tests
// ============================================================================

test "SWAR isEightDigits, parseEightDigits, isFourDigits, parseFourDigits exhaustive byte checks" {
    const testing = std.testing;

    // Every byte 0..255 at every lane position 0..7
    for (0..8) |lane| {
        for (0..256) |b_usize| {
            const b: u8 = @intCast(b_usize);
            var buf: [8]u8 = "12345678".*;
            buf[lane] = b;
            const expected = (b >= '0' and b <= '9');
            try testing.expectEqual(expected, isEightDigits(readU64Le(&buf)));
        }
    }

    // Every byte 0..255 at every lane position 0..3
    for (0..4) |lane| {
        for (0..256) |b_usize| {
            const b: u8 = @intCast(b_usize);
            var buf: [4]u8 = "1234".*;
            buf[lane] = b;
            const expected = (b >= '0' and b <= '9');
            try testing.expectEqual(expected, isFourDigits(readU32Le(&buf)));
        }
    }

    try testing.expectEqual(@as(u32, 0), parseEightDigits(readU64Le("00000000")));
    try testing.expectEqual(@as(u32, 99_999_999), parseEightDigits(readU64Le("99999999")));
    try testing.expectEqual(@as(u32, 12_345_678), parseEightDigits(readU64Le("12345678")));
    try testing.expectEqual(@as(u32, 87_654_321), parseEightDigits(readU64Le("87654321")));
    try testing.expectEqual(@as(u32, 0), parseFourDigits(readU32Le("0000")));
    try testing.expectEqual(@as(u32, 9999), parseFourDigits(readU32Le("9999")));
    try testing.expectEqual(@as(u32, 1234), parseFourDigits(readU32Le("1234")));
    try testing.expectEqual(@as(u32, 4321), parseFourDigits(readU32Le("4321")));
}

test "scanInt exact boundaries across every integer width u1..u64 and i1..i64" {
    comptime @setEvalBranchQuota(100_000);
    const testing = std.testing;
    var buf: [64]u8 = undefined;

    // Test every unsigned width u1..u64
    inline for (1..65) |bits| {
        const U = @Int(.unsigned, bits);
        const max_v: u64 = std.math.maxInt(U);

        // 0 and -0 accepted for every unsigned width
        const z0 = try scanInt(U, "0,");
        try testing.expectEqual(@as(U, 0), z0.value);
        try testing.expectEqual(@as(usize, 1), z0.len);

        const zn0 = try scanInt(U, "-0]");
        try testing.expectEqual(@as(U, 0), zn0.value);
        try testing.expectEqual(@as(usize, 2), zn0.len);

        // -1 is OutOfRange for every unsigned width
        try testing.expectError(error.OutOfRange, scanInt(U, "-1,"));
        // -1abc is InvalidNumber (not OutOfRange)
        try testing.expectError(error.InvalidNumber, scanInt(U, "-1abc"));

        // maxInt(U) at EOF and before bare stop
        const max_s = try std.fmt.bufPrint(&buf, "{d}", .{max_v});
        const got_max = try scanInt(U, max_s);
        try testing.expectEqual(@as(U, @intCast(max_v)), got_max.value);
        try testing.expectEqual(max_s.len, got_max.len);

        const max_comma = try std.fmt.bufPrint(&buf, "{d},next", .{max_v});
        const got_max_c = try scanInt(U, max_comma);
        try testing.expectEqual(@as(U, @intCast(max_v)), got_max_c.value);
        try testing.expectEqual(max_comma.len - 5, got_max_c.len);

        // maxInt(U) + 1 -> OutOfRange
        const over_s = if (bits == 64) "18446744073709551616" else try std.fmt.bufPrint(&buf, "{d}", .{max_v + 1});
        try testing.expectError(error.OutOfRange, scanInt(U, over_s));
    }

    // Test every signed width i1..i64
    inline for (1..65) |bits| {
        const S = @Int(.signed, bits);
        const min_v: i128 = std.math.minInt(S);
        const max_v: i128 = std.math.maxInt(S);

        // 0 and -0 accepted for every signed width
        const z0 = try scanInt(S, "0");
        try testing.expectEqual(@as(S, 0), z0.value);
        try testing.expectEqual(@as(usize, 1), z0.len);

        const zn0 = try scanInt(S, "-0 ");
        try testing.expectEqual(@as(S, 0), zn0.value);
        try testing.expectEqual(@as(usize, 2), zn0.len);

        // minInt(S) exact
        const min_s = try std.fmt.bufPrint(&buf, "{d}", .{min_v});
        const got_min = try scanInt(S, min_s);
        try testing.expectEqual(std.math.minInt(S), got_min.value);
        try testing.expectEqual(min_s.len, got_min.len);

        // maxInt(S) exact
        const max_s = try std.fmt.bufPrint(&buf, "{d}", .{max_v});
        const got_max = try scanInt(S, max_s);
        try testing.expectEqual(std.math.maxInt(S), got_max.value);
        try testing.expectEqual(max_s.len, got_max.len);

        // minInt(S) - 1 -> OutOfRange
        const under_s = try std.fmt.bufPrint(&buf, "{d},", .{min_v - 1});
        try testing.expectError(error.OutOfRange, scanInt(S, under_s));

        // maxInt(S) + 1 -> OutOfRange
        const over_s = try std.fmt.bufPrint(&buf, "{d}]", .{max_v + 1});
        try testing.expectError(error.OutOfRange, scanInt(S, over_s));
    }

    // u64 20-digit boundary and 21+ digit overflow vs invalid suffix
    try testing.expectEqual(@as(u64, 18_446_744_073_709_551_614), (try scanInt(u64, "18446744073709551614")).value);
    try testing.expectEqual(@as(u64, 18_446_744_073_709_551_615), (try scanInt(u64, "18446744073709551615")).value);
    try testing.expectError(error.OutOfRange, scanInt(u64, "18446744073709551616"));
    try testing.expectError(error.OutOfRange, scanInt(u64, "184467440737095516150"));
    try testing.expectError(error.OutOfRange, scanInt(u64, "99999999999999999999999999999999,"));
    try testing.expectError(error.InvalidNumber, scanInt(u64, "18446744073709551616x"));
    try testing.expectError(error.InvalidNumber, scanInt(u64, "184467440737095516150.5"));
    try testing.expectError(error.InvalidNumber, scanInt(u64, "999999999999999999999999999abc"));

    // All 12 bare stop characters terminate cleanly with exact len
    const stops = [_]u8{ ' ', '\t', '\r', '\n', ',', ']', '}', ':', '{', '[', '"', '\\' };
    for (stops) |stop| {
        const s = try std.fmt.bufPrint(&buf, "1234567890{c}tail", .{stop});
        const r = try scanInt(u64, s);
        try testing.expectEqual(@as(u64, 1234567890), r.value);
        try testing.expectEqual(@as(usize, 10), r.len);
    }
}

test "scanInt and scanFloat exact Syntax vs InvalidNumber vs OutOfRange classification" {
    const testing = std.testing;

    // Syntax cases: empty, every leading bare stop, bare true/false/null followed by EOF or bare stop
    const syntax_cases = [_][]const u8{
        "",
        " 1",
        "\t1",
        "\r1",
        "\n1",
        ",1",
        "]",
        "}",
        ":1",
        "{}",
        "[]",
        "\"1\"",
        "\\1",
        "true",
        "true,",
        "true]",
        "true}",
        "true ",
        "true[",
        "true\"",
        "true\\",
        "false",
        "false,",
        "false]",
        "false}",
        "false\n",
        "null",
        "null,",
        "null]",
        "null}",
        "null\t",
    };
    for (syntax_cases) |src| {
        try testing.expectError(error.Syntax, scanInt(i64, src));
        try testing.expectError(error.Syntax, scanInt(u64, src));
        try testing.expectError(error.Syntax, scanFloat(f64, src));
        try testing.expectError(error.Syntax, scanFloat(f32, src));
    }

    // InvalidNumber cases common to int and float
    const invalid_both = [_][]const u8{
        "01",
        "-01",
        "00",
        "-00",
        "+1",
        "+0",
        "-",
        "- ",
        "-,",
        "--1",
        "-+1",
        ".5",
        "-.5",
        "1.",
        "-1.",
        "1.,",
        "1e",
        "1E",
        "1e+",
        "1e-",
        "1e+,",
        "1e-]",
        "1.2.3",
        "1e2e3",
        "0x10",
        "1_000",
        "abc",
        "123abc",
        "-0abc",
        "true1",
        "false0",
        "nullx",
        "tru",
        "fals",
        "nul",
        "TRUE",
        "FALSE",
        "NULL",
        "-true",
        "-null",
        "NaN",
        "Infinity",
        "-Infinity",
        "1e400abc",
        "1e40abc",
    };
    for (invalid_both) |src| {
        try testing.expectError(error.InvalidNumber, scanInt(i64, src));
        try testing.expectError(error.InvalidNumber, scanInt(u64, src));
        try testing.expectError(error.InvalidNumber, scanFloat(f64, src));
        try testing.expectError(error.InvalidNumber, scanFloat(f32, src));
    }

    // Valid floats that are InvalidNumber for scanInt
    const float_only = [_][]const u8{ "0.0", "-0.0", "1.0", "-1.5", "1e0", "1e2", "1E+3", "1e-1" };
    for (float_only) |src| {
        try testing.expectError(error.InvalidNumber, scanInt(i64, src));
        try testing.expectError(error.InvalidNumber, scanInt(u64, src));
        _ = try scanFloat(f64, src);
        _ = try scanFloat(f32, src);
    }

    // Non-finite float overflows -> OutOfRange
    for ([_][]const u8{ "1e400", "-1e400", "1e309,", "-1e309]", "1.7976931348623159e308", "-1.7976931348623159e308", "1e999999999999999999999" }) |src| {
        try testing.expectError(error.OutOfRange, scanFloat(f64, src));
    }
    for ([_][]const u8{ "1e40", "-1e40", "1e39,", "3.4028236e38", "-3.4028236e38", "1e400" }) |src| {
        try testing.expectError(error.OutOfRange, scanFloat(f32, src));
    }
}

fn expectFloatBitExact(comptime T: type, raw: []const u8) !void {
    const testing = std.testing;
    const U = if (T == f64) u64 else u32;
    const expected = std.fmt.parseFloat(T, raw) catch unreachable;

    // Test at exact EOF and followed by delimiter
    var buf: [1024]u8 = undefined;
    const with_comma = if (raw.len + 2 <= buf.len) blk: {
        @memcpy(buf[0..raw.len], raw);
        buf[raw.len] = ',';
        buf[raw.len + 1] = ' ';
        break :blk buf[0 .. raw.len + 2];
    } else raw;

    if (!std.math.isFinite(expected)) {
        try testing.expectError(error.OutOfRange, scanFloat(T, raw));
        try testing.expectError(error.OutOfRange, scanFloat(T, with_comma));
        return;
    }

    const r1 = try scanFloat(T, raw);
    try testing.expectEqual(raw.len, r1.len);
    try testing.expectEqual(@as(U, @bitCast(expected)), @as(U, @bitCast(r1.value)));

    const r2 = try scanFloat(T, with_comma);
    try testing.expectEqual(raw.len, r2.len);
    try testing.expectEqual(@as(U, @bitCast(expected)), @as(U, @bitCast(r2.value)));
}

test "scanFloat f32 and f64 signed zero, subnormals, Clinger boundaries, ties, and slow fallback" {
    const testing = std.testing;
    const f64_cases = [_][]const u8{
        // Signed zeros & extreme underflows
        "0",
        "-0",
        "0.0",
        "-0.0",
        "0.000000000000000000000000",
        "-0.000000000000000000000000",
        "0e400",
        "-0e400",
        "0e999999999999999999999",
        "-0.0e999999999999999999999",
        "1e-400",
        "-1e-400",
        "1e-999999999999999999999",
        "-1e-999999999999999999999",
        "1e-324",
        "2.4e-324",
        "2.4703282292062327e-324",
        "2.4703282292062328e-324",
        "2.5e-324",
        "4.9406564584124654e-324",
        "-4.9406564584124654e-324",
        // Subnormal -> normal rounding promotion boundary
        "2.2250738585072009e-308",
        "2.2250738585072011e-308",
        "2.2250738585072012e-308",
        "2.2250738585072013e-308",
        "2.2250738585072014e-308",
        "-2.2250738585072013e-308",
        // Max finite / overflow boundary
        "1.7976931348623157e308",
        "-1.7976931348623157e308",
        "1.7976931348623158e308",
        "1.7976931348623159e308",
        "1.797693134862315807937289714053e308",
        "1e308",
        "1e309",
        // Clinger boundaries (2^53 +/- {0,1,2,3}, exp +/- {22,23})
        "9007199254740991",
        "9007199254740992",
        "9007199254740993",
        "9007199254740994",
        "9007199254740995",
        "9007199254740992.0",
        "9007199254740993.0",
        "9007199254740995.0",
        "9007199254740992.5",
        "9007199254740993.5",
        "1e22",
        "1e23",
        "1e-22",
        "1e-23",
        "9007199254740992e22",
        "9007199254740992e-22",
        "9007199254740992e23",
        "9007199254740992e-23",
        // Round-to-even ties across q in [-4, 23]
        "18014398509481984", // 2^54
        "18014398509481986", // 2^54 + 2 (tie -> even)
        "18014398509481988", // 2^54 + 4
        "18014398509481990", // 2^54 + 6 (tie -> even)
        "36028797018963968e-1",
        "36028797018963972e-1",
        "4503599627370496.5",
        "4503599627370497.5",
        "72057594037927936e-1",
        "72057594037927944e-1",
        "1.0000000000000001",
        "1.0000000000000002",
        "1.0000000000000003",
        // 19-digit, 20-digit, and >20-digit exact decimals
        "1234567890123456789",
        "9999999999999999999",
        "12345678901234567890",
        "9007199254740992.00000000000000000001",
        "9007199254740993.00000000000000000001",
        "0.0000000000000000000012345678901234567",
        "123456789012345678901234567890e-25",
        // Leading zeros in exponent (valid RFC 8259)
        "1e00",
        "1e+00",
        "1e-00",
        "3.14e+00005",
        "-3.14E-00005",
    };
    for (f64_cases) |raw| try expectFloatBitExact(f64, raw);

    const f32_cases = [_][]const u8{
        "0",
        "-0",
        "0.0",
        "-0.0",
        "-0e50",
        "1e-50",
        "-1e-50",
        "1.401298464324817e-45",
        "-1.401298464324817e-45",
        "7.006492321624085e-46",
        "7.006492321624086e-46",
        "1.1754942e-38",
        "1.1754943e-38",
        "1.17549435e-38",
        "3.4028234e38",
        "3.4028235e38",
        "3.4028236e38",
        "16777215.0",
        "16777216.0",
        "16777217.0",
        "16777218.0",
        "16777219.0",
        "16777216.5",
        "16777217.5",
        "33554434.0",
        "33554438.0",
        "1e10",
        "1e11",
        "1e-10",
        "1e-11",
        "1e38",
        "1e39",
        "1e-45",
        "1e-46",
        "16777217.0000000000000000001",
    };
    for (f32_cases) |raw| try expectFloatBitExact(f32, raw);

    // 324-digit exact subnormal decimal fallback (matches zig/tests/main.zig)
    const zeros_323: [323]u8 = @splat('0');
    const long_f64_sub = "0." ++ &zeros_323 ++
        "4940656458412465441765687928682213723650598026143247644255856825006755072702087518652998363616359923797965646954457177309266567103559397963987747960107818781263007131903114045278458171678489821036887186360569987307230500063874091535649843873124733972731696151400317153853980741262385655911710266585566867681870395603106249319452715914924553293054565444011274801297099995419319894090804165633245247571478690147267801593552386115501348035264934720193790268107107491703332226844753335720832431936092382893458368060106011506169809753078342277318329247904982524730776375927247874656084778203734469699533647017972677717585125660551199131504891101451037862738167250955837389733598993664809941164205702637090279242767544565229087538682506419718265533447265625";
    const r_long = try scanFloat(f64, long_f64_sub);
    try testing.expectEqual(long_f64_sub.len, r_long.len);
    try testing.expectEqual(@as(u64, @bitCast(std.math.floatTrueMin(f64))), @as(u64, @bitCast(r_long.value)));
}

test "scanFloat randomized bit-exact comparison against std.fmt.parseFloat (f64 and f32)" {
    var prng = std.Random.DefaultPrng.init(0x5eed_f10a_7b17_c0de);
    const rng = prng.random();
    var buf: [512]u8 = undefined;

    // 1. 4,000 numeric_array-like 17-digit f64 values in [-1000, 1000]
    for (0..4000) |_| {
        const v = rng.float(f64) * 2000.0 - 1000.0;
        const s = try std.fmt.bufPrint(&buf, "{d}", .{v});
        try expectFloatBitExact(f64, s);
        const se = try std.fmt.bufPrint(&buf, "{e}", .{v});
        try expectFloatBitExact(f64, se);
    }

    // 2. 4,000 full-range finite random f64 bit patterns (including subnormals & extreme exponents)
    for (0..4000) |_| {
        var bits = rng.int(u64);
        if ((bits & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000) {
            bits &= ~@as(u64, 0x0010_0000_0000_0000);
        }
        const v: f64 = @bitCast(bits);
        const s = try std.fmt.bufPrint(&buf, "{d}", .{v});
        try expectFloatBitExact(f64, s);
        const se = try std.fmt.bufPrint(&buf, "{e}", .{v});
        try expectFloatBitExact(f64, se);
    }

    // 3. 4,000 full-range finite random f32 bit patterns
    for (0..4000) |_| {
        var bits = rng.int(u32);
        if ((bits & 0x7f80_0000) == 0x7f80_0000) {
            bits &= ~@as(u32, 0x0080_0000);
        }
        const v: f32 = @bitCast(bits);
        const s = try std.fmt.bufPrint(&buf, "{d}", .{v});
        try expectFloatBitExact(f32, s);
        const se = try std.fmt.bufPrint(&buf, "{e}", .{v});
        try expectFloatBitExact(f32, se);
    }

    // 4. 4,000 synthetic random decimal strings with 1..22 digits & random exponents in [-350, 320]
    for (0..4000) |_| {
        var len: usize = 0;
        if (rng.boolean()) {
            buf[len] = '-';
            len += 1;
        }
        const int_digits = 1 + rng.uintLessThan(usize, 6);
        if (int_digits == 1 and rng.uintLessThan(u8, 4) == 0) {
            buf[len] = '0';
            len += 1;
        } else {
            buf[len] = '1' + rng.uintLessThan(u8, 9);
            len += 1;
            for (1..int_digits) |_| {
                buf[len] = '0' + rng.uintLessThan(u8, 10);
                len += 1;
            }
        }
        if (rng.boolean()) {
            buf[len] = '.';
            len += 1;
            const frac_digits = 1 + rng.uintLessThan(usize, 18);
            for (0..frac_digits) |_| {
                buf[len] = '0' + rng.uintLessThan(u8, 10);
                len += 1;
            }
        }
        if (rng.boolean()) {
            buf[len] = if (rng.boolean()) 'e' else 'E';
            len += 1;
            const exp_v: i32 = rng.intRangeAtMost(i32, -350, 320);
            const exp_slice = try std.fmt.bufPrint(buf[len..], "{d}", .{exp_v});
            len += exp_slice.len;
        }
        const s = buf[0..len];
        try expectFloatBitExact(f64, s);
        try expectFloatBitExact(f32, s);
    }
}

test "scanInt and scanFloat unpadded exact allocations and readRawNumber equivalence" {
    const testing = std.testing;

    // Reference model matching Cursor.readRawNumber + number.parseInt/parseFloat
    const Ref = struct {
        fn refInt(comptime T: type, src: []const u8) ScanError!ScanResult(T) {
            if (src.len == 0 or bare_stop_lut[src[0]]) return error.Syntax;
            var i: usize = 0;
            while (i < src.len and !bare_stop_lut[src[i]]) : (i += 1) {}
            const raw = src[0..i];
            if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "null")) {
                return error.Syntax;
            }
            const ch = src[0];
            if (ch != '-' and ch != '+' and ch != '.' and (ch < '0' or ch > '9')) return error.InvalidNumber;
            const v = parseInt(T, raw) catch |err| return switch (err) {
                error.InvalidNumber => error.InvalidNumber,
                error.OutOfRange => error.OutOfRange,
            };
            return .{ .value = v, .len = i };
        }

        fn refFloat(comptime T: type, src: []const u8) ScanError!ScanResult(T) {
            if (src.len == 0 or bare_stop_lut[src[0]]) return error.Syntax;
            var i: usize = 0;
            while (i < src.len and !bare_stop_lut[src[i]]) : (i += 1) {}
            const raw = src[0..i];
            if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "null")) {
                return error.Syntax;
            }
            const ch = src[0];
            if (ch != '-' and ch != '+' and ch != '.' and (ch < '0' or ch > '9')) return error.InvalidNumber;
            const v = parseFloat(T, raw) catch |err| return switch (err) {
                error.InvalidNumber => error.InvalidNumber,
                error.OutOfRange => error.OutOfRange,
            };
            return .{ .value = v, .len = i };
        }
    };

    const corpus = [_][]const u8{
        "",
        " ",
        ",",
        "]",
        "}",
        "\"",
        "\\",
        "true",
        "true,",
        "true1",
        "false",
        "false]",
        "falsex",
        "null",
        "null}",
        "null0",
        "-",
        "- ",
        "-0",
        "-0,",
        "0",
        "0,",
        "01",
        "-01",
        "+1",
        ".5",
        "1.",
        "1.0",
        "-0.0",
        "1e",
        "1e+",
        "1e-",
        "1e0",
        "1e+0",
        "1e-0",
        "1.2345678901234567",
        "-987.6543210987654",
        "12345678",
        "123456789",
        "12345678901234567",
        "1234567890123456789",
        "9223372036854775807",
        "9223372036854775808",
        "-9223372036854775808",
        "-9223372036854775809",
        "18446744073709551615",
        "18446744073709551616",
        "18446744073709551616x",
        "99999999999999999999999",
        "99999999999999999999999x",
        "1e40",
        "1e400",
        "-1e400",
        "1e400x",
        "123abc",
        "-1abc",
        "-1",
        "NaN",
        "Infinity",
        "-Infinity",
        "0.0000000000000000000001",
        "1.7976931348623157e308",
        "1.7976931348623159e308",
        "2.2250738585072013e-308",
        "4.9406564584124654e-324",
    };

    for (corpus) |tok| {
        // Heap-exact unpadded allocation exercises SWAR tail bounds
        const exact = try testing.allocator.dupe(u8, tok);
        defer testing.allocator.free(exact);

        inline for (.{ i1, u1, i7, u7, i13, u53, i64, u64 }) |I| {
            const expected = Ref.refInt(I, exact);
            const got = scanInt(I, exact);
            if (expected) |ev| {
                const gv = try got;
                try testing.expectEqual(ev.value, gv.value);
                try testing.expectEqual(ev.len, gv.len);
            } else |ee| {
                try testing.expectError(ee, got);
            }
        }

        inline for (.{ f32, f64 }) |F| {
            const U = if (F == f64) u64 else u32;
            const expected = Ref.refFloat(F, exact);
            const got = scanFloat(F, exact);
            if (expected) |ev| {
                const gv = try got;
                try testing.expectEqual(@as(U, @bitCast(ev.value)), @as(U, @bitCast(gv.value)));
                try testing.expectEqual(ev.len, gv.len);
            } else |ee| {
                try testing.expectError(ee, got);
            }
        }
    }

    // Legacy slice API smoke checks
    try testing.expect(validateJsonNumber("-123.45e-6"));
    try testing.expect(!validateJsonNumber("01"));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try parseInt(i64, "-9223372036854775808"));
    try testing.expectEqual(@as(u64, 0), try parseInt(u64, "-0"));
    try testing.expect(std.math.signbit(try parseFloat(f64, "-0.0")));
}
