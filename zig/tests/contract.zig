const std = @import("std");
const h = @import("agent_harness");
const Guard = @import("guard");
const t = std.testing;
const Text = []const u8;
const Event = union(enum) { add: struct { scores: []const u16 }, say: struct { text: Text } };
const Batch = struct { events: []const Event };
const wire =
    \\{"events":[{"text":"\u03b2","type":"say"},{"scores":[4,5],"type":"add"}]}
;
test "permanent: copied input and older answer survive rejection, no release or growth" {
    var buf: [512]u8 align(8) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var guard: Guard = .{ .backing = fba.allocator() };
    const a = guard.allocator();
    const earlier = blk: {
        const input = try t.allocator.dupe(u8, wire);
        defer t.allocator.free(input);
        const answer = try h.Codec(Batch).decode(a, input, null);
        @memset(input, 0xaa);
        break :blk answer;
    };
    try t.expectError(error.TrailingData, h.Codec(Batch).decode(a, wire ++ "!", null));
    try t.expectEqualStrings("β", earlier.events[0].say.text);
    try t.expectEqualSlices(u16, &.{ 4, 5 }, earlier.events[1].add.scores);
}
test "permanent: no requests for fixed, long decimal and zero-byte answers" {
    var guard: Guard = .{ .backing = t.failing_allocator };
    const a = guard.allocator();
    _ = try h.Codec([2]u64).decode(a, "[2,3]", null);
    _ = try h.Codec(Text).decode(a, "\"\"", null);
    _ = try h.Codec([]struct {}).decode(a, "[{},{}]", null);
    const zeros = @as([1000]u8, @splat('0'));
    try t.expectEqual(@as(f64, 1), try h.Codec(f64).decode(a, "1" ++ zeros ++ "e-1000", null));
    try t.expectError(error.InvalidNumber, h.Codec(f64).decode(a, "1" ++ zeros ++ "e+", null));
    try t.expectEqual(0, guard.requests);
}
test "baseline: late errors never allocate, exact fit and one byte short leave guards" {
    var storage: [16]u8 align(8) = @splat(0xcc);
    const C = h.Codec(struct { nums: []u16, text: Text });
    const s = "{\"nums\":[1,2],\"text\":\"\\u03b2\"}";
    inline for (.{ 5, 6 }) |n| {
        var fba = std.heap.FixedBufferAllocator.init(storage[2 .. 2 + n]);
        var guard: Guard = .{ .backing = fba.allocator() };
        const a = guard.allocator();
        try t.expectError(error.TrailingData, C.decode(a, s ++ " true", null));
        try t.expectError(error.InvalidText, C.decode(a, "{\"nums\":[1,2],\"text\":\"\\udfff\"}", null));
        try t.expectError(error.MissingKey, h.Codec(Batch).decode(a, "{\"events\":[{\"scores\":[1]}]}", null));
        try t.expectEqual(0, guard.requests);
        if (n == 5) try t.expectError(error.OutOfMemory, C.decode(a, s, null)) else {
            const v = try C.decode(a, s, null);
            try t.expectEqualStrings("β", v.text);
            try t.expectEqualSlices(u16, &.{ 1, 2 }, v.nums);
        }
        try t.expect(guard.requests == 1 and guard.alignment == 2 and guard.size == 6);
        try t.expect(storage[1] == 0xcc and storage[2 + n] == 0xcc);
    }
}
test "wire diagnostics only, absolute path in late replay even with failing allocator" {
    var segments: [4]h.Segment = @splat(.{ .index = 99 });
    var d: h.Diagnostic = .{ .storage = &segments, .reason = .Syntax, .offset = 55, .depth = 11, .path = &segments };
    const C = h.Codec(Batch);
    var buf: [128]u8 align(8) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    _ = try C.decode(fba.allocator(), wire, &d);
    try t.expectError(error.OutOfMemory, C.decode(t.failing_allocator, wire, &d));
    try t.expect(d.reason == .Syntax and d.offset == 55 and d.depth == 11 and d.path.ptr == &segments);
    for (segments) |s| try t.expectEqual(99, s.index);
    const invalid = " {\"events\":[{\"scores\":[2,999],\"type\":\"add\"}]}";
    // u16 accepts 999. A narrower declared child must reject at byte 25.
    const Narrow = struct { events: []const union(enum) { add: struct { scores: []const u7 } } };
    try t.expectError(error.OutOfRange, h.Codec(Narrow).decode(t.failing_allocator, invalid, &d));
    try t.expect(d.reason == .OutOfRange and d.offset == 25 and d.depth == 4);
    try t.expectEqualStrings("events", d.path[0].field);
    try t.expectEqual(0, d.path[1].index);
    try t.expectEqualStrings("scores", d.path[2].field);
    try t.expectEqual(1, d.path[3].index);
    try t.expectError(error.OutOfRange, h.Codec(Narrow).decode(t.failing_allocator, invalid, null));
}

fn Wide(comptime n: usize) type {
    @setEvalBranchQuota(500000);
    var names: [n][]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("x{d}", .{i});
    return @Struct(.auto, null, &names, &@splat(bool), &@splat(.{}));
}
test "64 and 256 fields compile and reject missing last field" {
    inline for (.{ 64, 256 }) |n| {
        const C = h.Codec(Wide(n));
        var storage: [16384]u8 = undefined;
        var w = std.Io.Writer.fixed(&storage);
        try w.writeByte('{');
        for (0..n - 1) |i| try w.print("\"x{d}\":true,", .{i});
        w.end -= 1;
        try w.writeByte('}');
        try t.expectError(error.MissingKey, C.decode(t.failing_allocator, w.buffered(), null));
        w.end -= 1;
        try w.print(",\"x{d}\":false}}", .{n - 1});
        const value = try C.decode(t.failing_allocator, w.buffered(), null);
        try t.expect(value.x0 and !@field(value, std.fmt.comptimePrint("x{d}", .{n - 1})));
    }
}
