const std = @import("std");
const t = std.testing;
const fixtures = @import("fixtures");
const types = fixtures.types;
const Node = types.Node;
const Expression = types.Expression;
const reader = @import("reader.zig");
const Reader = reader.Reader;
const Facts = reader.Facts;
const Trace = reader.Trace;
const Text = []const u8;
const modes = [_]reader.Mode{ .calls, .frames };

const tree =
    \\{"name":"R","children":[{"name":"A","children":[{"name":"C","children":[]}]},{"name":"B","children":[]}]}
;
const expression =
    \\{"arguments":[{"value":1,"type":"number"},{"arguments":[{"name":"x","type":"variable"},{"value":2,"type":"number"}],"function":"multiply","type":"call"}],"function":"add","type":"call"}
;

fn limits(comptime R: type, depth: usize, frames: []R.Frame) R.Limits {
    if (!R.graph.recursive) return {};
    if (R.Frame == void) return .{ .depth = depth };
    return .{ .depth = depth, .frames = frames };
}

test "one Node description, four counts, three contiguous rows and four text bytes" {
    inline for (modes) |mode| {
        const R = Reader(Node, mode);
        try t.expect(R.graph.recursive);
        try t.expectEqual(3, R.graph.types.len);
        var frames: [6]R.Frame = undefined;
        var buf: [100]u8 align(8) = undefined;
        var result = std.heap.FixedBufferAllocator.init(&buf);
        var cells: [4]usize = undefined;
        var facts = Facts.fixed(&cells);
        var trace: Trace = undefined;
        const root = try R.decode(result.allocator(), tree, &facts, limits(R, 6, &frames), &trace);
        try t.expectEqualSlices(usize, &.{ 2, 1, 0, 0 }, facts.list.items);
        try t.expectEqual(100, result.end_index);
        try t.expectEqualStrings("RACB", buf[96..]);
        const base = @intFromPtr(&buf);
        try t.expectEqual(base, @intFromPtr(&root.children[0]));
        try t.expectEqual(base + 32, @intFromPtr(&root.children[1]));
        try t.expectEqual(base + 64, @intFromPtr(&root.children[0].children[0]));
        try t.expectEqual([2]usize{ 6, 6 }, trace.peaks);
    }
}

test "recursive union with every tag last" {
    inline for (modes) |mode| {
        const R = Reader(Expression, mode);
        var frames: [5]R.Frame = undefined;
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var facts = Facts{ .allocator = t.allocator };
        defer facts.deinit();
        var trace: Trace = undefined;
        const e = try R.decode(arena.allocator(), expression, &facts, limits(R, 5, &frames), &trace);
        try t.expectEqualSlices(usize, &.{ 2, 2, 0, 2, 2, 1, 0 }, facts.list.items);
        try t.expectEqualStrings("add", e.call.function);
        try t.expectEqualStrings("x", e.call.arguments[1].call.arguments[0].variable.name);
        try t.expectEqual(2, e.call.arguments[1].call.arguments[1].number.value);
        try t.expectEqual([2]usize{ 0, 2 }, trace.conversions);
    }
}

const Left = struct { rights: []const Right, label: Text };
const Right = struct { weight: f64, lefts: []const Left };

/// Independent expectations over native values. Each record in these
/// fixtures has at most one field that emits facts, so wire order is free.
const Expected = struct {
    cells: std.ArrayList(usize) = .empty,
    native: usize = 0,
    text: usize = 0,
    numbers: usize = 0,

    fn add(e: *Expected, a: std.mem.Allocator, value: anytype) error{OutOfMemory}!void {
        const T = @TypeOf(value);
        if (T == Text) {
            e.text += value.len;
            return;
        }
        switch (@typeInfo(T)) {
            .@"struct" => |s| inline for (s.field_names) |key| try e.add(a, @field(value, key)),
            .@"union" => switch (value) {
                inline else => |payload, tag| {
                    try e.cells.append(a, @backingInt(tag));
                    try e.add(a, payload);
                },
            },
            .pointer => |p| {
                try e.cells.append(a, value.len);
                e.native += value.len * @sizeOf(p.child);
                for (value) |child| try e.add(a, child);
            },
            .int, .float => e.numbers += 1,
            else => unreachable,
        }
    }
};

fn check(comptime T: type, expected: T, json: Text, oracle: Expected, arena: std.mem.Allocator) !void {
    inline for (modes) |mode| {
        const R = Reader(T, mode);
        var frames: [64]R.Frame = undefined;
        var fixed: [512]usize = undefined;
        for ([_]bool{ false, true }) |grow| {
            var facts = if (grow) Facts{ .allocator = t.allocator } else Facts.fixed(fixed[0..oracle.cells.items.len]);
            defer facts.deinit();
            var trace: Trace = undefined;
            var counter = t.FailingAllocator.init(arena, .{});
            const value = try R.decode(counter.allocator(), json, &facts, limits(R, 64, &frames), &trace);
            try t.expectEqualSlices(usize, oracle.cells.items, facts.list.items);
            const bytes = oracle.native + oracle.text;
            try t.expectEqual(@intFromBool(bytes != 0), counter.allocations);
            try t.expectEqual(bytes, counter.allocated_bytes);
            try t.expectEqual([2]usize{ 0, oracle.numbers }, trace.conversions);
            try t.expectEqual([2]usize{ json.len, json.len }, trace.ends);
            try t.expectEqual(trace.tokens[0], trace.tokens[1]);
            try t.expectEqual(trace.peaks[0], trace.peaks[1]);
            @memset(facts.list.items, 0xdead);
            try t.expectEqualDeep(expected, value);
        }
    }
}

test "2,048 seeded documents with shuffled keys, escaped text and bounded recursion" {
    inline for (.{ Node, Expression, Left, types.Report }) |T| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        for (0..512) |seed| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const fixture = try fixtures.emit(T, a, .{
                .seed = seed,
                .escapes = seed & 1 != 0,
                .unicode_escapes = seed & 2 != 0,
                .max_depth = 7,
                .max_array_length = 4,
                .max_nodes = 128,
            });
            var oracle: Expected = .{};
            try oracle.add(a, fixture.value);
            errdefer std.debug.print("{s} seed {d}\n", .{ @typeName(T), seed });
            try check(T, fixture.value, fixture.json, oracle, a);
        }
    }
}

test "mutual back edge terminates analysis, repeated completed type is not a cycle" {
    const R = Reader(Left, .calls);
    try t.expect(R.graph.recursive);
    try t.expectEqual(6, R.graph.types.len);
    const Both = struct { first: types.Report, second: types.Report };
    const B = Reader(Both, .frames);
    try t.expect(!B.graph.recursive);
    try t.expectEqual(0, @sizeOf(B.Frame));
    try t.expectEqual(0, @sizeOf(B.Limits));
}

test "shared acyclic Report with no frame table or recursion limit" {
    const R = Reader(types.Report, .frames);
    var buf: [92]u8 align(8) = undefined;
    var result = std.heap.FixedBufferAllocator.init(&buf);
    var cells: [3]usize = undefined;
    var facts = Facts.fixed(&cells);
    var trace: Trace = undefined;
    const input =
        \\{"groups":[{"name":"Alice","scores":[1,2,3]},{"name":"Bob","scores":[4,5]}]}
    ;
    const report = try R.decode(result.allocator(), input, &facts, {}, &trace);
    try t.expectEqualSlices(usize, &.{ 2, 3, 2 }, facts.list.items);
    try t.expectEqualStrings("AliceBob", buf[84..]);
    try t.expectEqual(92, result.end_index);
    try t.expectEqual(@intFromPtr(&buf) + 64, @intFromPtr(report.groups[0].scores.ptr));
    try t.expectEqual(@intFromPtr(&buf) + 76, @intFromPtr(report.groups[1].scores.ptr));
    try t.expectEqual(5, report.groups[1].scores[1]);
}

fn chain(a: std.mem.Allocator, n: usize) !Text {
    var out = std.Io.Writer.Allocating.init(a);
    for (0..n) |_| try out.writer.writeAll("{\"arguments\":[");
    try out.writer.writeAll("{\"value\":7,\"type\":\"number\"}");
    for (0..n) |_| try out.writer.writeAll("],\"function\":\"f\",\"type\":\"call\"}");
    return out.written();
}

test "deep late tags consume exactly nine more tokens per call per pass" {
    inline for (modes) |mode| {
        const R = Reader(Expression, mode);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const frames = try a.alloc(R.Frame, R.ceiling);
        var facts = Facts{ .allocator = t.allocator };
        defer facts.deinit();
        var trace: Trace = undefined;
        for ([_]usize{ 1, 8, R.ceiling / 2 - 1 }) |n| {
            const input = try chain(a, n);
            const depth = 2 * n + 1;
            const e = try R.decode(a, input, &facts, limits(R, depth, frames[0..depth]), &trace);
            try t.expectEqual([2]usize{ depth, depth }, trace.peaks);
            try t.expectEqual([2]usize{ 9 * n + 7, 9 * n + 7 }, trace.tokens);
            try t.expectEqual(depth, facts.list.items.len);
            var cursor = e;
            for (0..n) |_| {
                try t.expectEqualStrings("f", cursor.call.function);
                try t.expectEqual(1, cursor.call.arguments.len);
                cursor = cursor.call.arguments[0];
            }
            try t.expectEqual(7, cursor.number.value);
            try t.expectError(error.DepthLimit, R.decode(a, input, &facts, limits(R, depth - 1, frames), &trace));
            try t.expectEqual(depth - 1, trace.peaks[0]);
            try t.expectEqual(0, trace.tokens[1]);
            if (mode == .frames) {
                try t.expectError(error.FramesFull, R.decode(a, input, &facts, limits(R, depth, frames[0 .. depth - 1]), &trace));
                try t.expectEqual(depth - 1, trace.peaks[0]);
            }
        }
        // A larger caller limit cannot bypass the implementation ceiling.
        const over = try chain(a, R.ceiling / 2);
        try t.expectError(error.DepthLimit, R.decode(a, over, &facts, limits(R, 9999, frames), &trace));
        try t.expectEqual(R.ceiling, trace.peaks[0]);
        try t.expectEqual(0, facts.list.items.len);
    }
}

test "4096 siblings need just four open containers" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const children = try a.alloc(Node, 4096);
    for (children) |*child| child.* = .{ .name = "x", .children = &.{} };
    const root = Node{ .name = "r", .children = children };
    var out = std.Io.Writer.Allocating.init(a);
    try fixtures.render(root, &out.writer, .{ .unicode_escapes = true });
    inline for (modes) |mode| {
        const R = Reader(Node, mode);
        var frames: [4]R.Frame = undefined;
        var trace: Trace = undefined;
        var facts = Facts{ .allocator = t.allocator };
        defer facts.deinit();
        const value = try R.decode(a, out.written(), &facts, limits(R, 4, &frames), &trace);
        try t.expectEqual([2]usize{ 4, 4 }, trace.peaks);
        try t.expectEqual(4097, facts.list.items.len);
        try t.expectEqual(4096, facts.list.items[0]);
        for (facts.list.items[1..]) |count| try t.expectEqual(0, count);
        try t.expectEqualDeep(root, value);
    }
}

test "short facts, failed scratch growth, short result and poisoned reuse" {
    inline for (modes) |mode| {
        const R = Reader(Node, mode);
        var trace: Trace = undefined;
        var frames: [6]R.Frame = undefined;
        const config = limits(R, 6, &frames);
        var bytes: [100]u8 align(8) = undefined;
        var fba = std.heap.FixedBufferAllocator.init(bytes[0..99]);
        var cells: [4]usize = undefined;
        for (0..4) |k| {
            var short = Facts.fixed(cells[0..k]);
            try t.expectError(error.PlanFull, R.decode(fba.allocator(), tree, &short, config, &trace));
            try t.expectEqual(0, short.list.items.len);
        }
        var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        var dynamic = Facts{ .allocator = fail.allocator() };
        defer dynamic.deinit();
        try t.expectError(error.OutOfMemory, R.decode(fba.allocator(), tree, &dynamic, config, &trace));
        try t.expectEqual(0, fba.end_index);
        var facts = Facts.fixed(&cells);
        try t.expectError(error.OutOfMemory, R.decode(fba.allocator(), tree, &facts, config, &trace));
        try t.expectEqual(tree.len, trace.ends[0]);
        try t.expectEqual(0, trace.tokens[1]);
        fba = std.heap.FixedBufferAllocator.init(&bytes);
        var input = tree.*;
        const value = try R.decode(fba.allocator(), &input, &facts, config, &trace);
        @memset(&input, 0xcc);
        @memset(&cells, 99);
        frames = undefined;
        try t.expectEqualStrings("C", value.children[0].children[0].name);
        try t.expectEqualStrings("B", value.children[1].name);
    }
}

test "reject contradictory and malformed nested objects before any result allocation" {
    inline for (modes) |mode| {
        const R = Reader(Expression, mode);
        var trace: Trace = undefined;
        var frames: [8]R.Frame = undefined;
        const config = limits(R, 8, &frames);
        var facts = Facts{ .allocator = t.allocator };
        defer facts.deinit();
        var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        const a = fail.allocator();
        try t.expectError(error.Contradiction, R.decode(a,
            \\{"arguments":[{"name":"x","type":"number"}],"function":"f","type":"call"}
        , &facts, config, &trace));
        try t.expectError(error.Missing, R.decode(a,
            \\{"function":"f","arguments":[{"name":"x"}],"type":"call"}
        , &facts, config, &trace));
        try t.expectError(error.Duplicate, R.decode(a,
            \\{"name":"x","type":"variable","t\u0079pe":"variable"}
        , &facts, config, &trace));
        try t.expectError(error.Unknown, R.decode(a,
            \\{"value":1,"type":"symbol"}
        , &facts, config, &trace));
        try t.expect(!fail.has_induced_failure);
    }
}

test "deferred number fails at original offset and path, previous answer survives" {
    const bad =
        \\{"arguments":[{"name":"a","type":"variable"},{"value": 1e9999,"type":"number"}],"type":"call","function":"tail"}
    ;
    inline for (modes) |mode| {
        const R = Reader(Expression, mode);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var counter = t.FailingAllocator.init(arena.allocator(), .{});
        const a = counter.allocator();
        var frames: [5]R.Frame = undefined;
        const config = limits(R, 5, &frames);
        var trace: Trace = undefined;
        var fixed: [7]usize = undefined;
        for ([_]bool{ false, true }) |grow| {
            var facts = if (grow) Facts{ .allocator = t.allocator } else Facts.fixed(&fixed);
            defer facts.deinit();
            const first = try R.decode(a, expression, &facts, config, &trace);
            const before = counter.allocations;
            try t.expectError(error.Range, R.decode(a, bad, &facts, config, &trace));
            try t.expectEqual(before + 1, counter.allocations);
            try t.expectEqual(0, facts.list.items.len);
            try t.expectEqual(bad.len, trace.ends[0]);
            if (mode == .frames) {
                for (frames[0..trace.peaks[1]]) |frame| try t.expect(frame.dest == null);
            }
            try t.expectEqual(std.mem.find(u8, bad, "1e9999").?, trace.offset);
            try t.expectEqual(3, trace.depth);
            try t.expectEqualStrings("arguments", trace.path[0].field);
            try t.expectEqual(1, trace.path[1].index);
            try t.expectEqualStrings("value", trace.path[2].field);
            const again = try R.decode(a, expression, &facts, config, &trace);
            try t.expectEqualStrings("multiply", first.call.arguments[1].call.function);
            try t.expectEqualDeep(first, again);
        }
    }
}

test "truncated deeply nested input stops at the configured boundary" {
    const opening = "{\"children\":[";
    const prefix: [300][opening.len]u8 = @splat(opening.*);
    inline for (modes) |mode| {
        const R = Reader(Node, mode);
        var frames: [10]R.Frame = undefined;
        var cells: [5]usize = undefined;
        var facts = Facts.fixed(&cells);
        var trace: Trace = undefined;
        try t.expectError(error.DepthLimit, R.decode(t.allocator, std.mem.asBytes(&prefix), &facts, limits(R, 10, &frames), &trace));
        try t.expectEqual([2]usize{ 10, 0 }, trace.peaks);
        try t.expectEqual([2]usize{ 15, 0 }, trace.tokens);
        try t.expectEqual(0, facts.list.items.len);
    }
}

test "inline root uses no result allocation, facts or explicit frames" {
    const Pair = struct { x: u32, y: f64 };
    const R = Reader(Pair, .frames);
    var trace: Trace = undefined;
    var facts = Facts.fixed(&.{});
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const result = try R.decode(fail.allocator(), "{\"y\":0.5,\"x\":9}", &facts, {}, &trace);
    try t.expectEqualDeep(Pair{ .x = 9, .y = 0.5 }, result);
    try t.expectEqual(0, facts.list.items.len);
    try t.expect(!fail.has_induced_failure);
}
