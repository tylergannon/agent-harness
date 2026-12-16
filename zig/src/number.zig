//! Strict JSON integer (1-64 bit) and exact f32/f64 number parsers.
const std = @import("std");

pub const NumberError = error{ InvalidNumber, OutOfRange };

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
