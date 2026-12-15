const std = @import("std");
const t = std.testing;
const h = @import("agent_harness");
const p = @import("provider.zig");
const Guard = @import("guard");
const Text = []const u8;
const W = std.Io.Writer;

const equal = @import("equal.zig").equal;
fn exercise(comptime T: type, wire: Text, expected: ?T) !void {
    errdefer std.debug.print("shape {s}, input ({d} bytes) [{s}]\n", .{ @typeName(T), wire.len, wire });
    var memory: [65536]u8 align(16) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&memory);
    var guard: Guard = .{ .backing = arena.allocator() };
    const C = h.Codec(T);
    const v = C.decode(guard.allocator(), wire, null) catch |err| {
        try t.expect(guard.requests == 0);
        if (expected != null or err == error.OutOfMemory or err == error.SizeOverflow) return err;
        return;
    };
    if (expected) |known| try t.expect(equal(T, known, v));
    try t.expect(try std.json.validate(arena.allocator(), wire));
    var first: [32768]u8 = undefined;
    var second: [32768]u8 = undefined;
    var w = W.fixed(&first);
    try C.encode(&w, v);
    try t.expect(try std.json.validate(arena.allocator(), w.buffered()));
    const again = try C.decode(guard.allocator(), w.buffered(), null);
    try t.expect(equal(T, v, again));
    var other = W.fixed(&second);
    try C.encode(&other, again);
    try t.expectEqualStrings(w.buffered(), other.buffered());
}
const Mutation = enum { delete, insert, flip, truncate, duplicate, closer };
fn mutate(g: *p.Stream, kind: Mutation, s: Text, w: *W) !void {
    const i = g.pick(s.len);
    switch (kind) {
        .truncate => try w.writeAll(s[0..i]),
        .duplicate => {
            const start = std.mem.findScalar(u8, s, '{').? + 1;
            var end = s.len - 1;
            while (s[end] != '}') end -= 1;
            try w.writeAll(s[0..end]);
            try w.writeByte(',');
            try w.writeAll(s[start..]);
        },
        .closer => {
            var end = s.len - 1;
            while (s[end] != '}' and s[end] != ']') end -= 1;
            try w.writeAll(s[0..end]);
            try w.writeByte(if (s[end] == '}') ']' else '}');
            try w.writeAll(s[end + 1 ..]);
        },
        else => {
            try w.writeAll(s[0..i]);
            if (kind == .insert) try w.writeByte(@intCast(g.pick(256)));
            if (kind == .flip) try w.writeByte(s[i] ^ (@as(u8, 1) << @intCast(g.pick(8))));
            try w.writeAll(s[i + @intFromBool(kind != .insert) ..]);
        },
    }
}
fn batch(comptime T: type, g: *p.Stream) !void {
    var memory: [8192]u8 align(16) = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&memory);
    var input: [16384]u8 = undefined;
    var changed: [32768]u8 = undefined;
    for (0..8) |_| {
        scratch.reset();
        var w = W.fixed(&input);
        const known = try g.next(T, scratch.allocator(), &w);
        const wire = w.buffered();
        try exercise(T, wire, known);
        for ([_]Mutation{ .delete, .insert, .flip, .truncate, .duplicate, .closer }) |kind| {
            var m = W.fixed(&changed);
            try mutate(g, kind, wire, &m);
            try exercise(T, m.buffered(), null);
        }
    }
}
pub fn batches(n: usize) !void {
    var stream: p.Stream = .{ .seed = 0x167a0465 };
    for (0..n) |_| inline for (p.shapes) |T| try batch(T, &stream);
}
