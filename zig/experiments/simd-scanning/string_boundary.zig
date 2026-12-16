//! Find the exclusive end of a quoted token, without interpreting escapes.
const b = @import("common.zig");
const ref = @import("scalar.zig");
const t = @import("std").testing;

fn stringEnd(src: []const u8) ?usize {
    if (src.len == 0 or src[0] != '"') return null;
    var escapes: b.Escapes = .{};
    var i: usize = 1;
    while (i < src.len) {
        const quotes = escapes.quotes(b.load(src[i..]));
        if (quotes != 0) return i + @ctz(quotes) + 1;
        i += @min(src.len - i, b.width);
    }
    return null;
}

test "all 65536 backslash masks with both incoming parities" {
    for (0..2) |incoming| for (0..65536) |bits| {
        const slashes: u16 = @intCast(bits);
        var state: b.Escapes = .{ .carry = @intCast(incoming) };
        var pending = incoming != 0;
        var expected: u16 = 0;
        for (0..16) |lane| {
            const bit = @as(u16, 1) << @intCast(lane);
            if (pending) expected |= bit;
            pending = !pending and slashes & bit != 0;
        }
        try t.expectEqual(expected, state.escaped(slashes));
        try t.expectEqual(@intFromBool(pending), state.carry);
    };
}

test "odd and even runs span multiple blocks, including every final lane" {
    var buf: [160]u8 align(16) = undefined;
    for (0..16) |offset| for (0..32) |prefix| for (0..66) |run| {
        const src = buf[offset..];
        src[0] = '"';
        @memset(src[1..][0..prefix], 'x');
        @memset(src[1 + prefix ..][0..run], '\\');
        const q = 1 + prefix + run;
        const tail = "\"!\", \"next\"";
        @memcpy(src[q..][0..tail.len], tail);
        const end = q + 1 + 2 * (run % 2);
        try t.expectEqual(end, stringEnd(src[0..end]).?);
        try t.expectEqual(ref.stringEnd(src[0 .. q + tail.len]), stringEnd(src[0 .. q + tail.len]));
        try t.expectEqual(null, stringEnd(src[0 .. end - 1]));
    };
}

test "every truncation of several escapes and a following token" {
    const src = "\"a\\\"b\\\\\\\"c\\u0000" ++ @as([40]u8, @splat('x')) ++ "\\\\\", \"sibling\"";
    for (0..src.len + 1) |end| try t.expectEqual(ref.stringEnd(src[0..end]), stringEnd(src[0..end]));
}
