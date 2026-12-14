const lib = @import("internal");
const std = @import("std");
const t = std.testing;
const num = lib.number;
const text = lib.text;
const Cursor = lib.Cursor;

test "measure and emit count decoded bytes, advance by encoded length" {
    inline for (.{
        .{ "\"A\"", "A" },                                            .{ "\"\\u0041\"", "A" }, .{ "\"\"", "" },
        .{ "\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"", "\"\\/\x08\x0c\n\r\t" },
        .{ "\"水\\uD83d\\uDe00\"", "水😀" },
    }) |pair| {
        var c: Cursor = .{ .input = pair[0] ++ "," };
        const n = try text.measure(&c);
        try t.expect(n == pair[1].len and c.pos == pair[0].len);
        c.pos = 0;
        var buf: [16]u8 = undefined;
        try t.expect(try text.emit(&c, buf[0..n]) == n and c.pos == pair[0].len);
        try t.expectEqualStrings(pair[1], buf[0..n]);
        c.pos = 0;
        try t.expect(try text.matches(&c, pair[1]));
    }
    for ([_][]const u8{ "\\ud800", "\\ud800\\u0041", "\\udc00", "\\q", "\\u00xx", "\x01", "\xC0\x80", "\xe1\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80" }) |bad| {
        var buf: [32]u8 = undefined;
        var c: Cursor = .{ .input = try std.mem.print(&buf, "\"{s}\"", .{bad}) };
        try t.expectError(error.InvalidText, text.measure(&c));
    }
}
test "strict lexing precedes conversion" {
    for ([_][]const u8{ "+2", "00", "-01", ".", ".2", "0x1", "inf", "nan", "2_2", "0.", "-", "1e", "2e+", "\"1\"" }) |s| {
        var c: Cursor = .{ .input = s };
        try t.expectError(error.InvalidNumber, num.lex(&c));
    }
}
fn int(comptime T: type, s: []const u8) !T {
    var c: Cursor = .{ .input = s };
    return num.integer(T, &c);
}
test "integer boundaries at declared precision" {
    inline for (.{ u1, i1, u7, i7, u13, i13, u63, i63, u64, i64 }) |T| {
        const min = std.math.minInt(T);
        const max = std.math.maxInt(T);
        var b: [30]u8 = undefined;
        inline for (.{ min, max }) |v| try t.expectEqual(@as(T, v), try int(T, try std.mem.print(&b, "{d}", .{@as(i128, v)})));
        inline for (.{ min - 1, max + 1 }) |v| try t.expectError(error.OutOfRange, int(T, try std.mem.print(&b, "{d}", .{@as(i128, v)})));
        try t.expect(try int(T, "-0") == 0);
        inline for (.{ "0.0", "0e1", "\"0\"" }) |s| try t.expectError(error.InvalidNumber, int(T, s));
    }
}
fn bits(comptime T: type, s: []const u8, want: @Int(.unsigned, @bitSizeOf(T))) !void {
    var c: Cursor = .{ .input = s };
    try t.expectEqual(want, @as(@TypeOf(want), @bitCast(try num.float(T, &c))));
}
test "float bit oracles and compensating exponents" {
    try bits(f32, "-0.0", 0x80000000);
    try bits(f64, "-1e-9999", 0x8000000000000000);
    try bits(f32, "1e-45", 1);
    try bits(f64, "5e-324", 1);
    try bits(f32, "1.000000059604644775390625", 0x3f800000);
    try bits(f32, "1.000000059604644775390626", 0x3f800001);
    try bits(f64, "9007199254740995", 0x4340000000000002);
    var buf: [700032]u8 = undefined;
    inline for (.{ f32, f64 }) |T| {
        var c: Cursor = .{ .input = "1e999" };
        try t.expectError(error.OutOfRange, num.float(T, &c));
        const lead = if (T == f32) "16777217" else "9007199254740993";
        const tie = if (T == f32) 0x4b800000 else 0x4340000000000000;
        const n = lead.len + 700000;
        @memcpy(buf[0..lead.len], lead);
        @memset(buf[lead.len..n], '0');
        @memcpy(buf[n..][0..8], "e-700000");
        try bits(T, buf[0 .. n + 8], tie);
        buf[n - 1] = '1';
        try bits(T, buf[0 .. n + 8], tie + 1);
    }
    @memset(&buf, '0');
    @memcpy(buf[0..2], "0.");
    @memcpy(buf[700001..][0..8], "1e700000");
    try bits(f64, buf[0..700009], 0x3ff0000000000000);
}
