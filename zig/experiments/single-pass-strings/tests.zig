const std = @import("std");
const f = @import("fixtures");
const t = std.testing;
const Text = []const u8;
const Scanner = std.json.Scanner;

fn string(s: *Scanner, dest: []u8) !Text {
    var w = std.Io.Writer.fixed(dest);
    while (true) switch (try s.next()) {
        .partial_string => |b| try w.writeAll(b),
        inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |b| try w.writeAll(&b),
        .string => |b| {
            try w.writeAll(b);
            return w.buffered();
        },
        else => return error.ExpectedString,
    };
}

// The only input to binding is the permanent prefix and the stack lengths.
fn bind(rows: []Text, text: Text, lengths: []const usize) void {
    var at: usize = 0;
    for (rows, lengths) |*slot, len| {
        slot.* = text[at..][0..len];
        at += len;
    }
    std.debug.assert(at == text.len);
}

const Trace = struct {
    dynamic_entries: usize = 0,
    visits: usize = 0,
    last_end: usize = 0,
    bytes: usize = 0,
    used: usize = 0,
    excess_at: ?usize = null,
};

const Rules = struct { maximum: ?usize = null, hint: usize = 0 };

fn Reader(comptime T: type, comptime rules: Rules) type {
    const exact = @typeInfo(T) == .array;
    const limit: ?usize = if (exact) @typeInfo(T).array.len else rules.maximum;
    const n = limit orelse 0;
    const small = limit != null and n <= 32; // size chosen for this demonstration
    if (T != [n]Text and T != []const Text) @compileError("expected string array or slice");
    return struct {
        const Table = [if (small) n else 0]usize;

        fn decode(json: Text, tail: []u8, trace: *Trace) !T {
            var lengths: Table = undefined;
            var dynamic: std.ArrayList(usize) = .empty;
            defer if (!small) dynamic.deinit(t.allocator);
            if (!small) try dynamic.ensureTotalCapacityPrecise(t.allocator, @min(32, rules.hint));
            var stack: [1]u8 = undefined;
            var scratch = std.heap.FixedBufferAllocator.init(&stack);
            var s = Scanner.initCompleteInput(scratch.allocator(), json);
            defer s.deinit();
            // One nesting bit. Avoid ArrayList geometric growth for the scanner.
            try s.stack.bytes.ensureTotalCapacityPrecise(1);
            if (try s.next() != .array_begin) return error.ExpectedArray;
            var count: usize = 0;
            var end: usize = 0;
            while (try s.peekNextTokenType() != .array_end) : (count += 1) {
                if (limit != null and count == n) {
                    trace.excess_at = s.cursor;
                    return error.TooMany;
                }
                if (s.cursor <= trace.last_end) return error.Revisited;
                trace.visits += 1;
                const body = string(&s, tail[end..]) catch |err| switch (err) {
                    error.WriteFailed => return error.DestinationFull,
                    else => return err,
                };
                trace.last_end = s.cursor;
                if (small) {
                    if (n > 0) lengths[count] = body.len;
                } else {
                    try dynamic.append(t.allocator, body.len);
                    trace.dynamic_entries += 1;
                }
                end += body.len;
            }
            _ = try s.next();
            if (try s.next() != .end_of_document) return error.Trailing;
            trace.bytes = end;
            const sizes = if (small) lengths[0..count] else dynamic.items;
            if (exact) {
                if (count != n) return error.TooFew;
                var rows: T = undefined;
                bind(&rows, tail[0..end], sizes);
                trace.used = end;
                return rows;
            }
            if (count == 0) return &.{};
            const addr = @intFromPtr(tail.ptr) + end;
            const pad = (0 -% addr) % @alignOf(Text);
            const size = try std.math.mul(usize, count, @sizeOf(Text));
            if (pad > tail.len - end or size > tail.len - end - pad) return error.DestinationFull;
            const rows = std.mem.bytesAsSlice(Text, @as([]align(@alignOf(Text)) u8, @alignCast(tail[end + pad ..][0..size])));
            bind(rows, tail[0..end], sizes);
            trace.used = end + pad + size;
            return rows;
        }
    };
}

fn verify(comptime T: type, value: T, seed: usize) !void {
    var input: [32768]u8 = undefined;
    var w = std.Io.Writer.fixed(&input);
    try f.render(value, &w, .{ .seed = seed, .unicode_escapes = seed % 2 == 0 });
    var storage: [16384]u8 align(8) = undefined;
    const tail = storage[seed % 8 ..];
    const R = Reader(T, .{ .maximum = 4 });
    try t.expectEqual((if (T == []const Text) 4 else @typeInfo(T).array.len) * @sizeOf(usize), @sizeOf(R.Table));
    var tr: Trace = .{};
    const rows = try R.decode(w.buffered(), tail, &tr);
    try t.expectEqual(value.len, tr.visits);
    try t.expectEqual(0, tr.dynamic_entries);
    var pos: usize = 0;
    for (value, rows) |want, got| {
        try t.expectEqual(@intFromPtr(tail.ptr) + pos, @intFromPtr(got.ptr));
        try t.expectEqualStrings(want, got);
        pos += want.len;
    }
    try t.expectEqual(pos, tr.bytes);
    var need = pos;
    if (T == []const Text and value.len != 0) {
        while ((@intFromPtr(tail.ptr) + need) % @alignOf(Text) != 0) need += 1;
        try t.expectEqual(@intFromPtr(tail.ptr) + need, @intFromPtr(rows.ptr));
        need += value.len * @sizeOf(Text);
    }
    try t.expectEqual(need, tr.used);
    var fresh: Trace = .{};
    if (need > 0) try t.expectError(error.DestinationFull, R.decode(w.buffered(), tail[0 .. need - 1], &fresh));
    fresh = .{};
    const final = try R.decode(w.buffered(), tail[0..need], &fresh);
    @memset(w.buffered(), 0xa5);
    try t.expectEqualDeep(value, final);
}

test "fixed four and bounded zero to four, shuffled whitespace, escapes and unaligned tails" {
    var counts: [5]bool = @splat(false);
    for (0..64) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const opts = f.Options{ .seed = seed, .max_array_length = 4, .escapes = true };
        const tags = try f.generate(f.types.Tags, arena.allocator(), opts);
        counts[tags.values.len] = true;
        try verify([]const Text, tags.values, seed);
        try verify([4]Text, try f.generate([4]Text, arena.allocator(), opts), seed);
    }
    for (counts) |covered| try t.expect(covered);
}

test "long escaped strings at the limit and empty text need no source extents" {
    const unit = "X\n🚲\"";
    const data: [256][unit.len]u8 = @splat(unit.*);
    const long = std.mem.asBytes(&data);
    const values = [_]Text{ long, "", long, long };
    try verify([4]Text, values, 0);
    try verify([]const Text, &values, 3);
    try verify([]const Text, &.{ "", "", "", "" }, 6);
}

test "bounds and arity are enforced before publication" {
    var dest: [64]u8 = undefined;
    var tr: Trace = .{};
    try t.expectError(error.TooMany, Reader([]const Text, .{ .maximum = 1 }).decode("[\"a\", \"b\"]", &dest, &tr));
    try t.expectEqual(6, tr.excess_at.?);
    try t.expectEqual(1, tr.visits);
    tr = .{};
    try t.expectError(error.TooFew, Reader([1]Text, .{}).decode("[]", &dest, &tr));
    try t.expectError(error.SyntaxError, Reader([]const Text, .{ .maximum = 2 }).decode("[\"\\uDC00\"]", &dest, &tr));
}

test "exact count determines the table independently of any prediction" {
    try verify([32]Text, @splat("😃\n"), 4);
    try verify([0]Text, .{}, 1);
    var tr: Trace = .{};
    const empty = try Reader([]const Text, .{ .maximum = 0 }).decode("[]", &.{}, &tr);
    try t.expectEqual(0, empty.len);
}

test "a hint can miss and an unbounded list has no fixed table" {
    inline for (.{ Rules{ .hint = 4 }, Rules{} }) |rules| {
        const R = Reader([]const Text, rules);
        try t.expectEqual(0, @sizeOf(R.Table));
        var region: [256]u8 align(8) = undefined;
        var tr: Trace = .{};
        const value = try R.decode(
            \\["A","B","C","D","\u0045"]
        , &region, &tr);
        try t.expectEqual(5, tr.visits);
        try t.expectEqual(5, tr.dynamic_entries);
        try t.expectEqualStrings("ABCDE", region[0..5]);
        try t.expectEqualStrings("E", value[4]);
        try t.expectEqual(@intFromPtr(&region) + 4, @intFromPtr(value[4].ptr));
    }
}
