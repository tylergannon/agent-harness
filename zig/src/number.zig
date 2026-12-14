const std = @import("std");
const Cursor = @import("cursor.zig");
const E = @import("diag.zig").WireError;
const Str = []const u8;
fn digit(b: u8) bool {
    return b >= '0' and b <= '9';
}
fn digits(c: *Cursor) E!void {
    if (!digit(c.peek())) return c.fail(error.InvalidNumber, c.pos);
    while (digit(c.peek())) c.pos += 1;
}
pub fn lex(c: *Cursor) E!Str {
    const start = c.pos;
    _ = c.take('-');
    if (!c.take('0')) try digits(c);
    if (c.take('.')) try digits(c);
    if (c.take('e') or c.take('E')) {
        if (!c.take('-')) _ = c.take('+');
        try digits(c);
    }
    if (c.pos < c.input.len) switch (c.peek()) {
        ' ', '\t', '\n', '\r', ',', '}', ']' => {},
        else => return c.fail(error.InvalidNumber, c.pos),
    };
    return c.input[start..c.pos];
}
pub fn integer(comptime T: type, c: *Cursor) E!T {
    const start = c.pos;
    const s = try lex(c);
    const neg = s[0] == '-';
    const limit: u64 = if (neg) -std.math.minInt(T) else std.math.maxInt(T);
    var n: u64 = 0;
    for (s[@intFromBool(neg)..]) |b| {
        if (!digit(b)) return c.fail(error.InvalidNumber, start);
        const d = b - '0';
        if (n > limit / 10 or (n == limit / 10 and d > limit % 10)) return c.fail(error.OutOfRange, start);
        n = n * 10 + d;
    }
    if (neg and n == limit) return std.math.minInt(T);
    const value: T = @intCast(n);
    return if (std.math.minInt(T) < 0 and neg) -value else value;
}

pub fn float(comptime T: type, c: *Cursor) E!T {
    const start = c.pos;
    const s = try lex(c);
    const value = if (s.len > 768) long(T, s) else std.fmt.parseFloat(T, s) catch unreachable;
    if (!std.math.isFinite(value)) return c.fail(error.OutOfRange, start);
    return value;
}

// Pinned decimal fallback saturates the explicit exponent before cancellation.
// Keep the first 768 significant digits plus a sticky digit. All binary64
// rounding boundaries terminate in this prefix. Rebase the point first.
fn long(comptime T: type, s: Str) T {
    const neg = s[0] == '-';
    var i: usize = @intFromBool(neg);
    var buf: [784]u8 = undefined;
    var n: usize = 0;
    var exponent: i128 = 0;
    var fraction = false;
    var sticky = false;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (b == '.') {
            fraction = true;
            continue;
        }
        if (!digit(b)) break;
        if (fraction) exponent -= 1;
        if (n == 0 and b == '0') continue;
        if (n < 768) {
            buf[n] = b;
            n += 1;
        } else {
            exponent += 1;
            sticky = sticky or b != '0';
        }
    }
    if (n == 0) return if (neg) -0.0 else 0.0;
    if (sticky) {
        buf[n] = '1';
        n += 1;
        exponent -= 1;
    }
    if (i < s.len) {
        i += 1;
        const minus = s[i] == '-';
        if (minus or s[i] == '+') i += 1;
        var e: i128 = 0;
        for (s[i..]) |b| if (e < 1 << 80) {
            e = e * 10 + (b - '0');
        };
        exponent += if (minus) -e else e;
    }
    const e: i32 = @intCast(@min(2000, @max(-2000, exponent)));
    const suffix = std.mem.print(buf[n..], "e{d}", .{e}) catch unreachable;
    const result = std.fmt.parseFloat(T, buf[0 .. n + suffix.len]) catch unreachable;
    return if (neg) -result else result;
}
