const std = @import("std");
const t = std.testing;
const f = @import("root.zig");
const types = f.types;

test "every catalog declaration emits valid JSON reproducibly" {
    inline for (types.all) |T| {
        for (0..8) |seed| {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const opts = f.Options{ .seed = seed, .escapes = seed & 1 != 0, .unicode_escapes = seed & 2 != 0 };
            const a = try f.emit(T, arena.allocator(), opts);
            const b = try f.emit(T, arena.allocator(), opts);
            try t.expectEqualStrings(a.json, b.json);
            try t.expect(try std.json.validate(t.allocator, a.json));
        }
    }
}

test "independent short and Unicode escapes preserve the typed value" {
    for ([_]bool{ false, true }) |short| for ([_]bool{ false, true }) |unicode| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const opts = f.Options{ .escapes = short, .unicode_escapes = unicode };
        const a = try f.emit(types.WeeklyDigest, arena.allocator(), opts);
        var parsed = try std.json.parseFromSlice(types.WeeklyDigest, t.allocator, a.json, .{});
        defer parsed.deinit();
        try t.expectEqualDeep(a.value, parsed.value);
        try t.expectEqual(unicode, std.mem.find(u8, a.json, "\\u") != null);
        var found = false;
        for ([_][]const u8{ "\\t", "\\n", "\\\"", "\\\\" }) |s|
            found = found or std.mem.find(u8, a.json, s) != null;
        try t.expectEqual(short, found);
    };
}

test "UTF-8 and surrogate pairs, sparse enums, odd widths and fixed byte arrays" {
    const Sample = struct {
        word: []const u8,
        state: enum(u8) { new = 7, old = 183 },
        ratio: f32,
        count: i13,
        bytes: [3]u8,
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var value = try f.generate(Sample, arena.allocator(), .{});
    value.word = "é😀";
    var buf: [512]u8 = undefined;
    for ([_]bool{ true, false }) |unicode| {
        var w = std.Io.Writer.fixed(&buf);
        try f.render(value, &w, .{ .unicode_escapes = unicode });
        const wire = w.buffered();
        try t.expect(std.mem.find(u8, wire, if (unicode) "\\u00e9\\ud83d\\ude00" else value.word) != null);
        var parsed = try std.json.parseFromSlice(Sample, t.allocator, wire, .{});
        defer parsed.deinit();
        try t.expectEqualDeep(value, parsed.value);
    }
    var short = std.Io.Writer.fixed(buf[0..2]);
    try t.expectError(error.WriteFailed, f.render(value, &short, .{}));
}

test "flattened discriminator can precede or follow the payload" {
    const value = types.Result{ .message = .{ .text = "hello" } };
    var first = false;
    var last = false;
    for (0..24) |seed| {
        var buf: [128]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try f.render(value, &w, .{ .seed = seed });
        const wire = w.buffered();
        const tag = std.mem.find(u8, wire, "\"type\":\"message\"").?;
        const payload = std.mem.find(u8, wire, "\"text\"").?;
        first = first or tag < payload;
        last = last or tag > payload;
        var parsed = try std.json.parseFromSlice(struct { type: []const u8, text: []const u8 }, t.allocator, wire, .{});
        defer parsed.deinit();
        try t.expectEqualStrings("message", parsed.value.type);
        try t.expectEqualStrings(value.message.text, parsed.value.text);
    }
    try t.expect(first and last);
}

fn checkTree(node: types.Node, depth: usize) !usize {
    try t.expect(node.name.len <= 3 and std.unicode.utf8ValidateSlice(node.name));
    try t.expect(node.children.len <= 3);
    if (depth == 0) try t.expectEqual(0, node.children.len);
    var n: usize = 1;
    for (node.children) |child| n += try checkTree(child, depth - 1);
    return n;
}

test "recursion stops at either limit, UTF-8 stays whole under byte caps" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.EmptyBudget, f.generate(types.Node, arena.allocator(), .{ .max_nodes = 0 }));
    var reached = false;
    for (0..64) |seed| {
        _ = arena.reset(.retain_capacity);
        const depth = seed % 4;
        const node = try f.generate(types.Node, arena.allocator(), .{
            .seed = seed,
            .max_depth = depth,
            .max_nodes = 7,
            .max_string_length = 3,
            .max_array_length = 3,
            .escapes = seed % 2 == 0,
        });
        const count = try checkTree(node, depth);
        try t.expect(count <= 7);
        reached = reached or count == 7;
    }
    try t.expect(reached);
}
