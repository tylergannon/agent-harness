//! Independent test oracles. No block masks or shared lexical state.
const std = @import("std");
const Array = @import("common.zig").Array;
const t = std.testing;

pub fn stringEnd(src: []const u8) ?usize {
    if (src.len == 0 or src[0] != '"') return null;
    var i: usize = 1;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '"' => return i + 1,
            '\\' => {
                i += 1;
                if (i == src.len) return null;
            },
            else => {},
        }
    }
    return null;
}

// Count elements by consuming complete values with Zig's JSON state machine.
pub fn array(src: []const u8) !Array {
    var scanner = std.json.Scanner.initCompleteInput(t.allocator, src);
    defer scanner.deinit();
    try t.expectEqual(.array_begin, try scanner.next());
    var n: usize = 0;
    while (try scanner.peekNextTokenType() != .array_end) : (n += 1)
        try scanner.skipValue();
    try t.expectEqual(.array_end, try scanner.next());
    return .{ .count = n, .end = scanner.cursor };
}

// Move the source pointer and closing bracket independently. Every proper
// prefix must be incomplete, even when the missing bytes are still in memory.
pub fn checkArray(comptime scan: anytype, body: []const u8, count: usize) !void {
    const tail = ",\"next\":[4,5,6]]";
    var buf: [512]u8 align(16) = undefined;
    for (0..16) |offset| {
        const src = buf[offset..];
        src[0] = '[';
        for (0..32) |pad| {
            @memset(src[1..][0..pad], ' ');
            @memcpy(src[1 + pad ..][0..body.len], body);
            const end = 2 + pad + body.len;
            src[end - 1] = ']';
            @memcpy(src[end..][0..tail.len], tail);
            const expected = try array(src[0 .. end + tail.len]);
            try t.expectEqual(Array{ .count = count, .end = end }, expected);
            try t.expectEqual(expected, try scan(src[0..end]));
            try t.expectEqual(expected, try scan(src[0 .. end + tail.len]));
            if (offset == 0) {
                for (0..end) |cut| try t.expectError(error.Incomplete, scan(src[0..cut]));
            }
        }
    }
}

// The reference can stage bytes. It never sees the candidate's destination.
pub fn decode(src: []const u8, scratch: []u8) ![]const u8 {
    const end = stringEnd(src) orelse return error.InvalidString;
    var arena = std.heap.FixedBufferAllocator.init(scratch);
    return std.json.parseFromSliceLeaky([]const u8, arena.allocator(), src[0..end], .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidString,
    };
}
