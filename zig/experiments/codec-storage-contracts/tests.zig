const std = @import("std");
const t = std.testing;
const fixtures = @import("fixtures");
const types = fixtures.types;
const ws = @import("workspace.zig");
const Codec = @import("codec.zig").Codec;

const LimitedGroup = struct {
    name: []const u8,
    scores: []const u32,
    pub const json_schema = .{ .fields = .{ .scores = .{ .max_items = 255 } } };
};
const Limited = struct {
    groups: []const LimitedGroup,
    pub const json_schema = .{ .scratch = .bounded, .fields = .{ .groups = .{ .max_items = 2 } } };
};

const alice =
    \\{"groups":[{"name":"Alice","scores":[1,2,3]},{"scores":[4,5],"name":"Bob"}]}
;

test "real counts and result construction share the published limits" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const C = Codec(Limited);
    var w: C.Workspace = .{ .allocator = t.failing_allocator };
    defer w.deinit();
    const result = try C.decode(&w, alice, arena.allocator());
    try t.expectEqualStrings("Bob", result.groups[1].name);
    try t.expectEqualSlices(u8, &.{ 2, 3, 2 }, w.sealed());
    try t.expectEqual(3, C.storage.cells.?);
    try t.expectEqual(1, C.storage.min_cells);
    try t.expectEqual(6, C.storage.names.?);
}

// Opt out at the root for the indirect cycle through Expression.call.
// The visitor has no need to ask for an unfinished storage description.
const Formula = struct {
    expression: types.Expression,
    pub const json_schema = .{ .scratch = .expandable };
};

test "round trip the shared catalog including the explicitly expandable formula" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    inline for (types.all) |Original| {
        const T = if (Original == types.Expression) Formula else Original;
        const C = Codec(T);
        var w: C.Workspace = .{ .allocator = if (C.Workspace.bounded) t.failing_allocator else t.allocator };
        defer w.deinit();
        for (0..128) |seed| {
            defer _ = arena.reset(.retain_capacity);
            const example = try fixtures.emit(T, arena.allocator(), .{ .seed = seed, .max_nodes = 32, .escapes = seed & 1 != 0, .unicode_escapes = seed & 2 != 0 });
            errdefer std.debug.print("type {s}, seed {d} input {s}\n", .{ @typeName(T), seed, example.json });
            const result = try C.decode(&w, example.json, arena.allocator());
            try t.expectEqualDeep(example.value, result);
            try t.expect(w.used >= C.storage.min_cells);
            if (C.storage.cells) |n| try t.expect(w.used <= n);
        }
    }
}

// Same declaration as zig/tests/proofs/bounds.zig. One answer follows
// one branch at each level. Each specialization has just two children.
fn Switch(comptime depth: usize, comptime flipped: bool) type {
    return if (depth == 0) struct { values: []const (if (flipped) f64 else u32) } else struct {
        step: union(enum) { keep: Switch(depth - 1, flipped), flip: Switch(depth - 1, !flipped) },
    };
}

test "ten and thirty-two keep/flip levels reuse child codec declarations" {
    inline for (.{ 10, 32 }) |n| {
        const A = Switch(n, false);
        const B = Switch(n, true);
        const K = @FieldType(@FieldType(A, "step"), "keep");
        const F = @FieldType(@FieldType(B, "step"), "flip");
        comptime {
            std.debug.assert(Codec(K) == Codec(F));
            std.debug.assert(&Codec(K).storage == &Codec(F).storage);
            const b = Codec(A).storage;
            std.debug.assert(b.cells == n + 1 and b.min_cells == n + 1);
            std.debug.assert(b.largest == std.math.maxInt(usize) and b.names == 6);
        }
    }
}

test "tag-first keep/flip actually writes eleven facts" {
    const C = Codec(Switch(10, false));
    var w: C.Workspace = .{ .allocator = t.failing_allocator };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    defer w.deinit();
    const input = comptime blk: {
        var data: []const u8 = "{";
        for (0..10) |_| data = data ++ "\"step\":{\"type\":\"flip\",";
        break :blk data ++ "\"values\":[42]" ++ @as([11]u8, @splat('}'));
    };
    _ = try C.decode(&w, input, arena.allocator());
    try t.expectEqualSlices(usize, &(@as([11]usize, @splat(1))), w.sealed());
}

const BigName = @as([512]u8, @splat('p')) ++ "";
const Label = @Enum(u8, .exhaustive, &.{ "a", BigName }, &.{ 0, 1 });

test "a million real enum conversions reuse exactly one 512-byte buffer" {
    const C = Codec([]const Label);
    comptime {
        std.debug.assert(C.storage.names == 512 and C.storage.cells == 1);
        std.debug.assert(Codec(Label).storage.cells == 0);
        std.debug.assert(C.Workspace.Cell == usize);
    }
    var trace: ws.Trace = .{};
    var refuse = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var w: C.Workspace = .{ .allocator = refuse.allocator(), .trace = &trace };
    defer w.deinit();
    const count = 1_000_000;
    const first = "[\"" ++ BigName ++ "\"";
    const more = ",\"a\"";
    const input = try t.allocator.alloc(u8, first.len + (count - 1) * more.len + 1);
    defer t.allocator.free(input);
    @memcpy(input[0..first.len], first);
    var offset: usize = first.len;
    while (offset < input.len - 1) : (offset += more.len) @memcpy(input[offset..][0..more.len], more);
    input[input.len - 1] = ']';

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try C.decode(&w, input, arena.allocator());
    try t.expectEqual(count, result.len);
    try t.expectEqual(@field(Label, BigName), result[0]);
    try t.expectEqual(Label.a, result[count - 1]);
    try t.expectEqualSlices(usize, &.{count}, w.sealed());
    try t.expectEqual(512, trace.longest);
    try t.expectEqual(2 * count, trace.borrows);
    try t.expectEqual(@intFromPtr(&w.names), trace.first.?);
    try t.expect(!trace.moved and !refuse.has_induced_failure);
}

const Answer = union(enum) {
    approved: struct { note: []const u8, level: enum { low, high } },
    deferred: struct { check: bool },
};

const Decision = struct {
    answer: Answer,
    score: f64,
    pub const json_schema = .{ .scratch = .{ .max_bytes = 1024 } };
};

test "nested escaped keys, tags and enum names hand off one buffer" {
    const C = Codec(Decision);
    comptime {
        std.debug.assert(C.storage.cells == 1 and C.storage.names == 8);
        std.debug.assert(@sizeOf(C.Workspace) <= 1024);
    }
    const input =
        \\{"\u0061nswer":{"\u006eote":"\uD83D\uDEB2","level":"h\u0069gh",
        \\ "\u0074ype":"\u0061pproved"},"score":1.25e-1}
    ;
    var trace: ws.Trace = .{};
    var w: C.Workspace = .{ .allocator = t.failing_allocator, .trace = &trace };
    defer w.deinit();
    var result: [4]u8 = undefined;
    var a = std.heap.FixedBufferAllocator.init(&result);
    const value = try C.decode(&w, input, a.allocator());
    try t.expectEqual(0.125, value.score);
    try t.expectEqual(.high, value.answer.approved.level);
    try t.expectEqualStrings("🚲", value.answer.approved.note);
    try t.expectEqual(14, trace.borrows);
    try t.expectEqual(8, trace.longest);
    try t.expect(!trace.moved and !w.busy);
    try t.expectEqual(@intFromPtr(&w.names), trace.first.?);
    try t.expectEqualSlices(u8, &@as([8]u8, @splat(0xa5)), &w.names);

    // Negative controls. Neither acquiring again nor starting another
    // container can be allowed to overwrite a live borrow.
    const held = try w.borrow(4);
    try t.expectError(error.BufferBusy, w.borrow(1));
    try t.expectError(error.BufferBusy, w.enter(.object_begin));
    w.release(held);
    try t.expectError(error.Unknown, C.decode(&w, "{\"unknown_key\":0}", t.failing_allocator));
    try t.expect(!w.busy and w.used == 0);
    const other = try C.decode(&w,
        \\{"score":1,"answer":{"type":"deferred","check":true}}
    , t.failing_allocator);
    try t.expect(other.answer.deferred.check);
    try t.expectEqualStrings("🚲", value.answer.approved.note);
}

test "an input restriction is enforced before descending, on the right field" {
    const C = Codec(Limited);
    var trace: ws.Trace = .{};
    var w: C.Workspace = .{ .allocator = t.failing_allocator, .trace = &trace };
    defer w.deinit();
    const before =
        \\{"groups":[{"name":"","scores":[]},{"name":"","scores":[]},
    ;
    try t.expectError(error.ItemLimit, C.decode(&w, before ++ " {}]}", t.failing_allocator));
    try t.expectEqual(before.len + 1, trace.item_offset);
    try t.expectEqual(2, trace.item_index);
    try t.expectEqual(0, w.used);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    _ = try C.decode(&w, alice, arena.allocator());
    try t.expectEqual(3, w.used);
}

fn Numbers(comptime maximum: usize) type {
    return struct {
        values: []const u32,
        pub const json_schema = .{ .scratch = .bounded, .fields = .{ .values = .{ .max_items = maximum } } };
    };
}

test "the same list codec has different edge limits, checked before narrowing" {
    const prefix = "{\"values\":[";
    inline for (.{ 0, 255, 256, 65535, 65536 }, .{ u1, u8, u9, u16, u17 }) |n, Cell| {
        const C = Codec(Numbers(n));
        comptime {
            std.debug.assert(C.Workspace.Cell == Cell);
            std.debug.assert(C.storage.cells == 1);
        }
        var w: C.Workspace = .{ .allocator = t.failing_allocator };
        defer w.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var json = std.Io.Writer.Allocating.init(arena.allocator());
        try json.writer.writeAll(prefix);
        for (0..n) |i| try json.writer.writeAll(if (i == 0) "1" else ",1");
        try json.writer.writeAll("]}");
        const value = try C.decode(&w, json.written(), arena.allocator());
        try t.expectEqual(n, value.values.len);
        try t.expectEqual(n, w.sealed()[0]);
        try t.expectEqual(@sizeOf(Cell), @sizeOf(@TypeOf(w.facts)));
        const short = json.written()[0 .. json.written().len - 2];
        const extra = try std.mem.concat(arena.allocator(), u8, &.{ short, if (n == 0) "1]}" else ",1]}" });
        try t.expectError(error.ItemLimit, C.decode(&w, extra, t.failing_allocator));
    }
}

test "many empty children grow only the facts and keep their parent's slot" {
    const C = Codec(types.Report);
    comptime {
        std.debug.assert(C.storage.cells == null and !C.Workspace.bounded);
        std.debug.assert(C.storage.names == 6);
        std.debug.assert(Codec(types.Group).storage.cells == 1);
        std.debug.assert(Codec(types.WeeklyDigest).storage.cells == 7);
        std.debug.assert(Codec(types.Person).storage.cells == 0);
        std.debug.assert(Codec(types.Polygon).storage.cells == 1);
    }
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var trace: ws.Trace = .{};
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var w: C.Workspace = .{ .allocator = failing.allocator(), .trace = &trace };
    defer w.deinit();
    var json = std.Io.Writer.Allocating.init(arena.allocator());
    const rows: [4096]types.Group = @splat(.{ .name = "", .scores = &.{} });
    try fixtures.render(types.Report{ .groups = &rows }, &json.writer, .{ .unicode_escapes = true });
    try t.expectError(error.OutOfMemory, C.decode(&w, json.written(), t.failing_allocator));
    try t.expect(failing.has_induced_failure and w.used == 0 and !w.busy);
    failing.fail_index = std.math.maxInt(usize);
    const got = try C.decode(&w, json.written(), arena.allocator());
    try t.expectEqual(4096, got.groups.len);
    try t.expectEqual(4097, w.sealed().len);
    try t.expectEqual(4096, w.sealed()[0]);
    for (w.sealed()[1..]) |cell| try t.expectEqual(0, cell);
    try t.expect(failing.allocations > 1 and !trace.moved);
    try t.expectEqual(@intFromPtr(&w.names), trace.first.?);
    try t.expectEqual(6, @sizeOf(@TypeOf(w.names)));
}

test "depth counts containers, not siblings, and scanner capacity is included" {
    const C = Codec(types.Node);
    try t.expect(!C.Workspace.bounded);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var trace: ws.Trace = .{};
    var w: C.Workspace = .{ .allocator = t.allocator, .trace = &trace };
    defer w.deinit();
    const chain = comptime blk: {
        var json: []const u8 = "";
        for (0..ws.max_depth / 2) |_| json = "{\"name\":\"\",\"children\":[" ++ json ++ "]}";
        break :blk json;
    };
    const deep = "{\"name\":\"\",\"children\":[" ++ chain ++ "]}";
    try t.expectError(error.DepthLimit, C.decode(&w, deep, t.failing_allocator));
    try t.expectEqual(ws.max_depth, trace.depth);
    _ = try C.decode(&w, chain, arena.allocator());
    try t.expectEqual(ws.max_depth, trace.depth);
    try t.expectEqual(8, w.nesting.len);
    try t.expectEqual(ws.max_depth / 2, w.used);

    var json = std.Io.Writer.Allocating.init(arena.allocator());
    const leaves = try arena.allocator().alloc(types.Node, 4096);
    @memset(leaves, .{ .name = "", .children = &.{} });
    try fixtures.render(types.Node{ .name = "root", .children = leaves }, &json.writer, .{});
    const root = try C.decode(&w, json.written(), arena.allocator());
    try t.expectEqual(4096, root.children.len);
    try t.expectEqual(4, trace.depth);
    try t.expectEqual(4097, w.used);
}

test "an escaped optional string is delivered once and null stays absent" {
    const C = Codec(types.Person);
    var w: C.Workspace = .{ .allocator = t.failing_allocator };
    defer w.deinit();
    var block: [8]u8 = undefined;
    var a = std.heap.FixedBufferAllocator.init(&block);
    const person = try C.decode(&w,
        \\{"\u0062iography":"\u0072esearch","first_name":"","last_name":""}
    , a.allocator());
    try t.expectEqualStrings("research", person.biography.?);
    try t.expectEqual(8, w.layout.text_bytes);
    const other = try C.decode(&w,
        \\{"biography":null,"first_name":"","last_name":""}
    , t.failing_allocator);
    try t.expect(other.biography == null);
    try t.expectEqualStrings("research", person.biography.?);
}

test "large finite arithmetic never wraps into a fixed workspace" {
    const TooMany = struct {
        groups: []const types.Group,
        pub const json_schema = .{ .fields = .{ .groups = .{ .max_items = std.math.maxInt(usize) } } };
    };
    const C = Codec(TooMany);
    try t.expect(C.storage.cells == null and !C.Workspace.bounded);
    try t.expect(!((ws.Bounds{ .cells = std.math.maxInt(usize), .largest = 256 }).fixed()));
    try t.expect(Codec([0]types.Report).storage.cells == 0);
}

test "physical workspace bytes include scanner, counters and padding" {
    inline for (.{ types.Person, Decision, Numbers(255), Numbers(256), Limited, types.WeeklyDigest, []const Label }, .{ "Person", "Decision", "Numbers(255)", "Numbers(256)", "Limited", "WeeklyDigest", "million labels" }) |T, name| {
        const C = Codec(T);
        const W = C.Workspace;
        const facts = @sizeOf(@FieldType(W, "facts"));
        const names = @sizeOf(@FieldType(W, "names"));
        try t.expect(W.bounded);
        try t.expectEqual(C.storage.cells.? * @sizeOf(W.Cell), facts);
        try t.expectEqual(C.storage.names.?, names);
        try t.expect(@sizeOf(W) >= facts + names + @sizeOf(std.json.Scanner) + @sizeOf(@FieldType(W, "layout")));
        std.debug.print("\n{s}: {d} bytes aligned to {d}, {d} fact bytes, {d} name bytes", .{ name, @sizeOf(W), @alignOf(W), facts, names });
    }
    std.debug.print("\n", .{});
}
