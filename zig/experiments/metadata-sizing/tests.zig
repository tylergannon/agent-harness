const std = @import("std");
const t = std.testing;
const fixtures = @import("fixtures");
const types = fixtures.types;
const s = @import("sizing.zig");
const Plan = s.Plan;
const analyze = s.analyze;
const Text = []const u8;

const Decision = struct { approved: bool, confidence: f32, reasoning: Text };
const Message = union(enum) {
    approve: struct { reasoning: Text },
    reject: struct { reasoning: Text },
    defer_action: struct { reasoning: Text },
};
const Finding = struct {
    line: u32,
    severity: enum { low, high },
    message: Text,
    suggestions: []const Text,
};
const Review = struct { findings: []const Finding };

test "construct actual arrays at comptime without a training set" {
    const A = Plan(Decision, .{}, .suffix);
    const B = Plan(Message, .{}, .suffix);
    const C = Plan(types.WeeklyDigest, .{}, .suffix);
    const D = Plan(types.Publication, .{}, .suffix);
    const none: A.Fixed(0).? = undefined;
    const tiny: B.Fixed(2).? = undefined;
    const weekly: C.Fixed(64).? = undefined;
    try t.expectEqual(0, @sizeOf(@TypeOf(none)));
    try t.expectEqual(2, @sizeOf(@TypeOf(tiny)));
    try t.expectEqual(8, weekly.len);
    try t.expectEqual(64, @sizeOf(@TypeOf(weekly)));
    comptime {
        std.debug.assert(B.Cell == u2 and B.Fixed(1) == null);
        std.debug.assert(C.Cell == usize and C.bounds.sealed == 7);
        std.debug.assert(D.Fixed(4096) == null and D.Cell == usize);
    }
}

test "array cardinality, pending position and physical stride are independent" {
    const Many = [1000][]const f64;
    const A = Plan(Many, .{ .items_per_list = 10 }, .suffix);
    const B = Plan(Many, .{ .items_per_list = 10 }, .frames);
    try t.expect(A.Cell == u10 and A.bytes == 2002);
    try t.expect(B.Cell == u4 and B.bytes == 1000);
    try t.expectEqual(1, B.bounds.pending.?);
    try t.expectEqual(0, analyze([0]types.Node, .{}).peak.?);
    try t.expectEqual(0, analyze(?[1000]Text, .{}).peak.?);
}

test "wire budget reserves punctuation, required fields and minimum siblings" {
    try t.expectEqual(@as(usize, "{\"name\":\"\",\"scores\":[]}".len), s.minWire(types.Group));
    try t.expectEqual(@as(usize, "{\"type\":\"stop\"}".len), s.minWire(types.Result));
    try t.expectEqual(@as(usize, "{\"type\":\"reject\",\"reasoning\":\"\"}".len), s.minWire(Message));
    try t.expectEqual(5, s.minWire([2]i32));
    try t.expectEqual(4, s.minWire(?types.Group));
    const b = analyze(Review, .{ .input_bytes = 16384 });
    try t.expect(b.fits(u16, 1024, .suffix));
    try t.expect(!b.fits(u8, 1024, .suffix));
    const small = Plan(types.Tags, .{ .input_bytes = 779 }, .suffix);
    try t.expectEqual(255, small.bounds.count);
    try small.contract.checkInput(779);
    try t.expectError(error.InputLimit, small.contract.checkInput(780));
}

test "caller can ask how many findings are guaranteed under a nested list limit" {
    for ([_]usize{ 32, 64, 128, 256 }) |budget| {
        try t.expectEqual(budget - 3, s.listCapacity(Finding, .{ .items_per_list = 255 }, u8, budget, .suffix).?);
    }
    try t.expectEqual(509, s.listCapacity(Finding, .{ .items_per_list = 65535 }, u16, 1024, .suffix).?);
    try t.expectEqual(255, s.listCapacity(Finding, .{ .items_per_list = 255 }, u8, 1024, .suffix).?);
    try t.expectEqual(31, s.listCapacity(Finding, .{ .items_per_list = 255 }, u8, 32, .frames).?);
    try t.expectEqual(null, s.listCapacity(Finding, .{}, u8, 128, .suffix));
    try t.expectEqual(null, s.listCapacity(Finding, .{ .items_per_list = 256 }, u8, 128, .suffix));
    try t.expectEqual(null, s.listCapacity(Finding, .{ .items_per_list = 255 }, u8, 1, .suffix));
}

const Recorder = @import("observer.zig").Recorder;
const report = types.Report{ .groups = &.{
    .{ .name = "Alice", .scores = &.{ 1, 2, 3 } },
    .{ .name = "Bob", .scores = &.{ 4, 5 } },
} };

test "shared report hits exact peaks, one short fails under each policy" {
    inline for (.{ s.Pending.suffix, s.Pending.frames }, .{ 5, 3 }) |p, n| {
        var cells: [n]u8 = undefined;
        var r = Recorder(u8, p){ .storage = &cells };
        try r.walk(report);
        try t.expectEqualSlices(u8, &.{ 2, 3, 2 }, cells[0..r.left]);
        try t.expectEqual(n, r.high);
        try t.expectEqual(2, r.depth);
        var short = Recorder(u8, p){ .storage = cells[0 .. n - 1] };
        try t.expectError(error.PlanFull, short.walk(report));
    }
}

test "workspace capacity and range fail independently" {
    const finding = Finding{ .line = 0, .message = "", .severity = .low, .suggestions = &.{} };
    const rows: [126]Finding = @splat(finding);
    var cells: [128]u8 = undefined;
    var exact = Recorder(u8, .suffix){ .storage = &cells };
    try exact.walk(Review{ .findings = rows[0..125] });
    try t.expectEqual(128, exact.high);
    var short = Recorder(u8, .suffix){ .storage = &cells };
    try t.expectError(error.PlanFull, short.walk(Review{ .findings = &rows }));
    const empty: [256]Text = @splat("");
    var huge = finding;
    huge.suggestions = &empty;
    const one = Review{ .findings = &.{huge} };
    var narrow = Recorder(u8, .suffix){ .storage = &cells };
    try t.expectError(error.SizeOverflow, narrow.walk(one));
    var limited = Recorder(u8, .suffix){ .storage = &cells, .contract = .{ .items_per_list = 255 } };
    try t.expectError(error.ItemLimit, limited.walk(one));
    var wide_cells: [4]u16 = undefined;
    var wide = Recorder(u16, .suffix){ .storage = &wide_cells };
    try wide.walk(one);
    try t.expectEqualSlices(u16, &.{ 1, 256 }, wide_cells[0..wide.left]);
}

test "ordinal, not native discriminator, and last sibling order control peak" {
    const Tag = enum(u16) { stop = 999, groups = 5000 };
    const Choice = union(Tag) { stop: struct {}, groups: struct { list: []const types.Group } };
    const T = struct { a: ?Choice, b: [2][]const u32 };
    const b = analyze(T, .{ .items_per_list = 3 });
    const v = T{ .a = .{ .groups = .{ .list = &.{ report.groups[0], report.groups[1], report.groups[0] } } }, .b = .{ &.{}, &.{} } };
    try t.expectEqual(7, b.sealed.?);
    try t.expectEqual(10, b.peak.?);
    try t.expectEqual(1, b.ordinal);
    var cells: [10]u8 = undefined;
    var forward = Recorder(u8, .suffix){ .storage = &cells };
    try forward.walk(v);
    try t.expectEqual(8, forward.high);
    var reverse = Recorder(u8, .suffix){ .storage = &cells, .reverse = true };
    try reverse.walk(v);
    try t.expectEqual(10, reverse.high);
    try t.expectEqualSlices(u8, &.{ 0, 0, 1, 3, 3, 2, 3 }, cells[0..reverse.left]);
}

test "exact 8 and 16 bit boundaries on counts and pending indices" {
    inline for (.{ u8, u16 }) |C| {
        const n = @as(usize, std.math.maxInt(C)) + 1;
        const cap = analyze([]const u32, .{ .input_bytes = 2 * n });
        try t.expect(cap.fits(C, 2 * @sizeOf(C), .suffix));
        try t.expect(!analyze([]const u32, .{ .input_bytes = 2 * n + 1 }).fits(C, 2 * @sizeOf(C), .suffix));
        const values = try t.allocator.alloc(u32, n);
        defer t.allocator.free(values);
        @memset(values, 0);
        var cells = try t.allocator.alloc(C, n + 2);
        defer t.allocator.free(cells);
        var a = Recorder(C, .suffix){ .storage = cells[0..2] };
        try a.walk(@as([]const u32, values[0 .. n - 1]));
        try t.expectEqual(n - 1, cells[0]);
        var b = Recorder(C, .suffix){ .storage = cells };
        try t.expectError(error.SizeOverflow, b.walk(@as([]const u32, values)));
        try t.expect(analyze([n][]const u32, .{ .items_per_list = 1 }).fits(C, (n + 1) * @sizeOf(C), .suffix));
        try t.expect(!analyze([n + 1][]const u32, .{ .items_per_list = 1 }).fits(C, (n + 2) * @sizeOf(C), .suffix));
        const lists = try t.allocator.alloc([]const u32, n + 1);
        defer t.allocator.free(lists);
        @memset(lists, &.{});
        var index = Recorder(C, .suffix){ .storage = cells };
        for (lists[0..n]) |list| try index.walk(list);
        try t.expectEqual(n - 1, index.largest);
        try t.expectError(error.SizeOverflow, index.walk(lists[n]));
    }
}

test "deep and wide trees use different parts of the same budget" {
    const limits = s.Limits{ .input_bytes = 4096 };
    const P = Plan(types.Node, limits, .suffix);
    try t.expectEqual(null, analyze(types.Node, .{ .items_per_list = 1 }).sealed);
    try t.expect(P.Cell == u11);
    var cells: P.Fixed(8192).? = undefined;
    var nodes: [128]types.Node = undefined;
    for (&nodes, 0..) |*node, i| node.* = .{ .name = "", .children = if (i == 0) &.{} else nodes[i - 1 .. i] };
    var deep = Recorder(P.Cell, .suffix){ .storage = &cells };
    try deep.walk(nodes[127]);
    try t.expectEqual(256, deep.high);
    @memset(&nodes, .{ .name = "", .children = &.{} });
    var wide = Recorder(P.Cell, .suffix){ .storage = &cells };
    try wide.walk(types.Node{ .name = "", .children = &nodes });
    try t.expectEqual(131, wide.high);
    try t.expectEqual(128, wide.largest);
}

test "unrepresentable repetition cannot produce a wrapped fixed size" {
    const P = Plan(types.Tensor, .{ .items_per_list = std.math.maxInt(usize) }, .suffix);
    try t.expect(P.bounds.sealed == null and P.bytes == null and P.Fixed(4096) == null);
    try t.expectEqual(null, (s.Bounds{ .peak = std.math.maxInt(usize) }).bytes(u16, .suffix));
}

fn verify(comptime T: type, v: T, json_len: usize, comptime p: s.Pending, reverse: bool) !void {
    const P = Plan(T, .{ .input_bytes = 4096 }, p);
    try P.contract.checkInput(json_len);
    var cells: P.Fixed(8192).? = undefined;
    var r = Recorder(P.Cell, p){ .storage = &cells, .reverse = reverse };
    try r.walk(v);
    try t.expectEqual(0, r.open);
    try t.expect(r.depth <= P.bounds.pending.? and r.high <= cells.len);
    try t.expect(r.left <= P.bounds.sealed.? and r.largest <= P.bounds.largest(p));
    const baseline = comptime analyze(T, .{});
    if (baseline.cells(p)) |n| try t.expect(r.high <= n);
    if (baseline.sealed) |n| try t.expect(r.left <= n);
    if (baseline.pending) |n| try t.expect(r.depth <= n);
}

test "19 declarations, 128 seeds, both storage policies and sibling orders" {
    @setEvalBranchQuota(500_000);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    comptime var bounded = 0;
    inline for (types.all) |T| {
        if (comptime analyze(T, .{}).peak != null) bounded += 1;
        for (0..128) |seed| {
            defer _ = arena.reset(.retain_capacity);
            const f = try fixtures.emit(T, arena.allocator(), .{
                .seed = seed,
                .max_nodes = 20,
                .max_string_length = 10,
                .escapes = seed % 2 == 0,
                .unicode_escapes = seed % 4 < 2,
            });
            try t.expect(f.json.len >= s.minWire(T));
            inline for (.{ s.Pending.frames, s.Pending.suffix }) |p| {
                try verify(T, f.value, f.json.len, p, false);
                try verify(T, f.value, f.json.len, p, true);
            }
        }
    }
    try t.expectEqual(8, bounded);
}

fn compact(comptime T: type, prefix: Text, row: Text, n: usize, expected_bytes: usize) !void {
    const P = Plan(T, .{ .input_bytes = 4096 }, .suffix);
    var out = std.Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try out.writer.writeAll(prefix);
    for (0..n) |i| {
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.writeAll(row);
    }
    try out.writer.writeAll("]}");
    const input = out.written();
    try t.expectEqual(expected_bytes, input.len);
    try P.contract.checkInput(input.len);
    try t.expectError(error.InputLimit, P.contract.checkInput(input.len + row.len + 1));
    const parsed = try std.json.parseFromSlice(T, t.allocator, input, .{});
    defer parsed.deinit();
    var cells: P.Fixed(512).? = undefined;
    var r = Recorder(P.Cell, .suffix){ .storage = &cells };
    try r.walk(parsed.value);
    try t.expectEqual(cells.len, r.high);
    try t.expectEqual(n, cells[0]);
}

test "compact legal JSON attains the workspace bounds for 4 KiB inputs" {
    try compact(types.Polygon, "{\"vertices\":[", "{\"x\":0,\"y\":0,\"visible\":true}", 140, 4074);
    try compact(types.Report, "{\"groups\":[", "{\"name\":\"\",\"scores\":[]}", 170, 4092);
    const P = Plan(types.Report, .{ .input_bytes = 4096 }, .suffix);
    try t.expectEqual(346, P.bytes.?);
    try t.expect(P.Fixed(345) == null);
    // The widest single count and the most count slots occur on different inputs.
    try t.expect(!P.bounds.fits(u8, 4096, .suffix));
    var scores: [256]u32 = @splat(0);
    const value = types.Report{ .groups = &.{.{ .name = "", .scores = &scores }} };
    const json = try std.json.Stringify.valueAlloc(t.allocator, value, .{});
    defer t.allocator.free(json);
    try P.contract.checkInput(json.len);
    var cells: P.Fixed(346).? = undefined;
    var r = Recorder(P.Cell, .suffix){ .storage = &cells };
    try r.walk(value);
    try t.expectEqual(256, r.largest);
    try t.expectEqual(4, r.high);
}

test "a size prediction only seeds expandable storage" {
    // This shape emits one count for each article's tags, even with no tags.
    const P = Plan(types.Publication, .{}, .frames);
    try t.expect(P.Fixed(4096) == null);
    var list: std.ArrayList(P.Cell) = .empty;
    defer list.deinit(t.allocator);
    const predicted_rows = 4;
    try list.ensureTotalCapacity(t.allocator, 1 + predicted_rows);
    const initial = list.capacity;
    const rows: [4096]types.Article = @splat(.{ .title = "", .tags = &.{} });
    const outer = list.items.len;
    try list.append(t.allocator, 0);
    for (&rows) |*row| try list.append(t.allocator, row.tags.len);
    list.items[outer] = rows.len;
    try t.expect(initial < list.items.len);
    try t.expectEqual(4097, list.items.len);
    try t.expectEqual(4096, list.items[0]);
    try t.expectEqual(0, list.items[4096]);
}

test "an enforced limit stops an extra child before it can reserve a slot" {
    const P = Plan(types.Report, .{ .items_per_list = 2 }, .suffix);
    var cells: P.Fixed(5).? = undefined;
    const g = types.Group{ .name = "", .scores = &.{ 0, 1 } };
    var ok = Recorder(P.Cell, .suffix){ .storage = &cells, .contract = P.contract };
    try ok.walk(types.Report{ .groups = &.{ g, g } });
    try t.expectEqual(cells.len, ok.high);
    var extra = Recorder(P.Cell, .suffix){ .storage = &cells, .contract = P.contract };
    try t.expectError(error.ItemLimit, extra.walk(types.Report{ .groups = &.{ g, g, g } }));
    try t.expectEqual(3, extra.left);
}

test "input budgets alone cover pending indices even across recursive edges" {
    inline for (.{ u8, u16 }) |Cell| {
        const limit = 2 * (@as(usize, std.math.maxInt(Cell)) + 1);
        const b = analyze(types.Expression, .{ .input_bytes = limit });
        try t.expect(b.fits(Cell, limit * @sizeOf(Cell), .suffix));
        try t.expectEqual(limit / 2 - 1, b.largest(.suffix));
    }
}
