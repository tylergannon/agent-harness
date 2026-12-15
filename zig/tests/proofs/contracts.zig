//! Grammar and protocol boundaries exercised without a coordinator.
const std = @import("std");
const t = std.testing;
const Visit = @import("visit.zig").Visit;
const Rows = @import("layout.zig").Rows;
const s = @import("workspace.zig");
const Codec = @import("../../src/root.zig").Codec;
const Shape = @import("../../src/facts.zig").Shape;
const Text = []const u8;
const Numbers = union(enum) {
    exact: struct { xs: []const u64 },
    rounded: struct { xs: []const f64 },
};
test "incompatible numeric protocols wait for selection and preserve destination precision" {
    const gold = [_]u64{ 0, 1 };
    var data: [32]u8 align(8) = undefined;
    var rows: Rows(Numbers) = .{ .totals = .{ 1, 0 } };
    try rows.place(&data, 0);
    var r = Visit(Numbers, .replay).consumer(std.mem.sliceAsBytes(&gold), &.{}, .{}, rows);
    const v = try r.replay("{\"xs\":[9007199254740993],\"type\":\"exact\"}");
    try t.expectEqual(9007199254740993, v.exact.xs[0]);
    const other = [_]u64{ 1, 3 };
    rows = .{ .totals = .{ 0, 3 } };
    try rows.place(&data, 0);
    r = Visit(Numbers, .replay).consumer(std.mem.sliceAsBytes(&other), &.{}, .{}, rows);
    const f = try r.replay("{\"xs\":[9007199254740993,-0,1e0],\"type\":\"rounded\"}");
    try t.expectEqual(9007199254740992.0, f.rounded.xs[0]);
    try t.expectEqual(@as(u64, 1) << 63, @as(u64, @bitCast(f.rounded.xs[1])));
    try t.expectEqual(1.0, f.rounded.xs[2]);
    var work = s.Work.fixed(&data, .{});
    var p = Visit(Numbers, .capture).producer(&work, &.{});
    try t.expectError(error.InvalidNumber, p.capture("{\"xs\":[1e0],\"type\":\"exact\"}"));
    try t.expectEqual(1, p.probes);
    try t.expectEqual(0, p.sink.used);
    try t.expectEqual(.dead, work.phase);
}
const Inner = union(enum) { item: struct { message: Text }, other: struct {} };
const Outer = union(enum) {
    group: struct { child: Inner },
    halt: struct { why: Text },
    pub const json_schema = .{ .discriminator = "op" };
};
test "probe ignores escaped tag-looking text and child tags, stops before sibling" {
    const T = struct { u: Outer, after: Text };
    const wire =
        \\{"u":{"child":{"message":"\"op\":\"halt\"}","type":"item"},"\u006fp":"group"},"after":"ok"}
    ;
    var buf: [64]u8 = undefined;
    var data: [24]u8 = undefined;
    var w = s.Work.fixed(&buf, .{});
    var p = Visit(T, .capture).producer(&w, &data);
    const cells = try p.capture(wire);
    try t.expectEqualStrings("\"op\":\"halt\"}ok", data[0..p.sink.used]);
    try t.expectEqual(2, p.probes);
    try t.expectEqual(2, p.sink.visits);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&[_]u64{ 0, 0, 18, 12, 4, 2 }), cells);
    try t.expectEqual(1, Shape(Outer).variants("child"));
    try t.expectEqual(2, Shape(Outer).variants("why"));
    try t.expectEqual(0, Shape(Outer).variants("unknown"));
}
test "absence, bad identity, duplicate, contradiction, malformed nesting and bounded lookahead" {
    var buf: [64]u8 = undefined;
    var data: [16]u8 = undefined;
    const cases = [_]struct { Text, anyerror }{
        .{ "{\"why\":\"x\"}", error.MissingKey },
        .{ "{\"why\":\"x\",\"op\":\"bad\"}", error.UnknownTag },
        .{ "{\"why\":\"x\",\"op\":\"halt\",\"\\u006fp\":\"halt\"}", error.DuplicateKey },
        .{ "{\"why\":\"x\",\"op\":\"group\"}", error.UnknownKey },
        .{ "{\"why\":\"x\",\"op\":false}", error.Syntax },
        .{ "{\"why\":[},\"op\":\"halt\"}", error.Syntax },
        .{ "{\"why\":" ++ @as([4096]u8, @splat('[')), error.DepthExceeded },
    };
    for (cases) |case| {
        var work = s.Work.fixed(&buf, .{});
        @memset(&data, 0xcc);
        var p = Visit(Outer, .capture).producer(&work, &data);
        try t.expectError(case[1], p.capture(case[0]));
        try t.expectEqual(0, p.sink.used);
        try t.expectEqual(0xcc, data[0]);
    }
}

const Answer = struct {
    absent: ?Text,
    needed: ?Text,
    bytes: [2]u8,
    items: []const Text,
    choice: ?union(enum) { a: struct {}, b: struct {} },
    pub const json_schema = .{ .require_nullable_fields = false, .fields = .{ .needed = .{ .required = true, .description = "required nullable" } } };
};
test "one declaration governs presence, nullable fixed choice, fixed array, encoding and schema" {
    const wire =
        \\ { "ch\u006fice":{"type":"b"}, "bytes" : [0,255],"items":["","xy"],"needed":null }
    ;
    const expected = [_]u64{ 1, 2, 2, 0, 4, 2 };
    var data: [40]u8 align(8) = undefined;
    var buf: [64]u8 = undefined;
    var w = s.Work.fixed(&buf, .{});
    var p = Visit(Answer, .capture).producer(&w, &data);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected), try p.capture(wire));
    try t.expectEqual(0, p.probes);
    var rows: Rows(Answer) = .{ .totals = .{2} };
    @memcpy(data[0..2], "xy");
    try rows.place(&data, 2);
    var r = Visit(Answer, .replay).consumer(std.mem.sliceAsBytes(&expected), data[0..2], .{}, rows);
    const a = try r.replay(wire);
    try t.expect(a.absent == null and a.needed == null and a.choice.? == .b);
    try t.expectEqualStrings("", a.items[0]);
    try t.expectEqualStrings("xy", a.items[1]);
    var bytes: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try Codec(Answer).encode(&out, a);
    try t.expectEqualStrings("{\"needed\":null,\"bytes\":[0,255],\"items\":[\"\",\"xy\"],\"choice\":{\"type\":\"b\"}}", out.buffered());
    out.end = 0;
    try Codec(Answer).writeSchema(&out);
    for ([_]Text{ "\"required\":[\"needed\",\"bytes\",\"items\"]", "\"additionalProperties\":false", "\"minItems\":2,\"maxItems\":2", "\"const\":\"b\"", "required nullable" }) |needle| try t.expect(std.mem.find(u8, out.buffered(), needle) != null);
    var tiny = std.Io.Writer.fixed(bytes[0..1]);
    try t.expectError(error.WriteFailed, Codec(Answer).encode(&tiny, a));
    try t.expectError(error.WriteFailed, Codec(Answer).writeSchema(&tiny));
}

test "malformed keys, separators and missing required nullable field abort capture" {
    var buf: [64]u8 = undefined;
    const T = struct { a: ?bool, b: [1]u8 };
    const cases = [_]struct { Text, anyerror }{
        .{ "{\"b\":[0]}", error.MissingKey },
        .{ "{\"b\":[0,]}", error.Syntax },
        .{ "{\"b\":[]}", error.InvalidLength },
        .{ "{\"b\":[1,2]}", error.InvalidLength },
        .{ "{\"a\":null \"b\":[0]}", error.Syntax },
        .{ "{\"a\":null,\"b\":[0]}false", error.TrailingData },
        .{ "{\"a\":null,\"\\u0061\":false}", error.DuplicateKey },
        .{ "{\"A\":null}", error.UnknownKey },
        .{ "{\"" ++ @as([2048]u8, @splat('x')) ++ "\\q\":false}", error.InvalidText },
    };
    for (cases) |case| {
        var w = s.Work.fixed(&buf, .{});
        var p = Visit(T, .capture).producer(&w, &.{});
        try t.expectError(case[1], p.capture(case[0]));
        try t.expectEqual(.dead, w.phase);
    }
}
test "consumer rejects every independent unresolved end and invalid count" {
    const T = []const u32;
    var storage: [12]u8 align(4) = undefined;
    var single: Rows(T) = .{ .totals = .{1} };
    try single.place(&storage, 0);
    const gold = std.mem.sliceAsBytes(&[_]u64{ 1, 0 });
    var extra = [_]u8{'x'};
    for ([_]struct { Text, Text, []u8 }{
        .{ "[1]!", gold[0..8], &.{} },
        .{ "[1]", gold, &.{} },
        .{ "[1]", gold[0..7], &.{} },
        .{ "[1]", gold[0..8], &extra },
        .{ "[1]", gold[8..], &.{} },
        .{ "[]", gold[0..8], &.{} },
        .{ "[1,2]", gold[0..8], &.{} },
        .{ "[]", gold[8..], &.{} },
    }) |case| {
        var r = Visit(T, .replay).consumer(case[1], case[2], .{}, single);
        try t.expectError(error.Invariant, r.replay(case[0]));
    }
}
test "saved choice must be local, in range and confirmed at the actual tag" {
    const T = union(enum) { a: struct {}, b: struct {} };
    for ([_]Text{ "{\"type\":\"a\"}", "{\"type\":\"a\",\"type\":\"a\"}", "{}" }) |wire| {
        for ([_]u64{ 1, 2 }) |bad| {
            var rows: Rows(T) = .{};
            try rows.place(&.{}, 0);
            var r = Visit(T, .replay).consumer(std.mem.sliceAsBytes(&[_]u64{bad}), &.{}, .{}, rows);
            try t.expectError(error.Invariant, r.replay(wire));
        }
    }
    const B = struct { n: u32 };
    const U = union(enum) { a: B, b: B };
    var rows: Rows(U) = .{};
    try rows.place(&.{}, 0);
    var r = Visit(U, .replay).consumer(std.mem.sliceAsBytes(&[_]u64{0}), &.{}, .{}, rows);
    try t.expectError(error.Invariant, r.replay("{\"n\":1,\"type\":\"b\"}"));
    r = Visit(U, .replay).consumer(&.{}, &.{}, .{}, rows);
    try t.expectError(error.Invariant, r.replay("{\"type\":\"a\",\"n\":1}"));
}

test "a real enclosing union, list and nested late choice reach three pending offsets" {
    const Child = struct { message: Text };
    const Parent = struct { children: []const union(enum) { info: Child, warning: Child } };
    const U = union(enum) { empty: Parent, summary: Parent, report: Parent };
    const input =
        \\{"children":[{"message":"hello","type":"warning"}],"type":"report"}
    ;
    var buf: [64]u8 = undefined;
    var data: [5]u8 = undefined;
    var work = s.Work.fixed(&buf, .{});
    var p = Visit(U, .capture).producer(&work, &data);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&[_]u64{ 2, 1, 1, 7, 5 }), try p.capture(input));
    try t.expectEqualStrings("hello", &data);
    try t.expectEqual(64, work.peak);
    try t.expectEqual(3, @import("bounds.zig").Graph(U).pending);
    try t.expectEqual(0, p.probes);
}
test "large ordinary scalar list only needs a count and one pending offset" {
    const n = 32768;
    var bytes: [2 * n + 1]u8 = undefined;
    bytes[0] = '[';
    for (0..n) |j| @memcpy(bytes[1 + j * 2 ..][0..2], "1,");
    bytes[2 * n] = ']';
    var buf: [5]u8 = undefined;
    const w = s.Widths.packedFor(bytes.len, buf.len);
    var work = s.Work.fixed(&buf, w);
    var p = Visit([]const u32, .capture).producer(&work, &.{});
    try t.expectEqualSlices(u8, &.{ 0, 128, 0, 0 }, try p.capture(&bytes));
    try t.expectEqual(n, p.rows.totals[0]);
    try t.expectEqual(5, work.peak);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try Codec([]const u32).decode(arena.allocator(), &bytes, null);
    try t.expectEqual(n, result.len);
    for (result) |x| try t.expectEqual(1, x);
}
test "fixed first arm uses no result storage, dynamic arms map to root classes" {
    const T = union(enum) { fixed: struct { ok: bool }, wide: struct { rows: []const u64 }, small: struct { rows: []const u16 } };
    var buf: [2]u8 align(2) = undefined;
    var rows: Rows(T) = .{ .totals = .{ 0, 1 } };
    try rows.place(&buf, 0);
    var r = Visit(T, .replay).consumer(std.mem.sliceAsBytes(&[_]u64{ 2, 1 }), &.{}, .{}, rows);
    const result = try r.replay("{\"type\":\"small\",\"rows\":[65535]}");
    try t.expectEqual(65535, result.small.rows[0]);
    const fixed = try Codec(T).decode(t.failing_allocator, "{\"type\":\"fixed\",\"ok\":true}", null);
    try t.expect(fixed.fixed.ok);
}
test "wide reversed decoded keys count actual comparisons, failed prediction leaves cursor alone" {
    const key = @import("../../src/key.zig");
    const Cursor = @import("../../src/cursor.zig");
    var names: [256][8]u8 = undefined;
    var keys: [256]Text = undefined;
    for (&keys, 0..) |*k, i| k.* = try std.fmt.bufPrint(&names[i], "x{d}", .{i});
    var comparisons: usize = 0;
    for (0..256) |j| {
        var buf: [16]u8 = undefined;
        const token = try std.fmt.bufPrint(&buf, "\"\\u0078{d}\" : ", .{255 - j});
        var c: Cursor = .{ .input = token };
        // A recovery scan from the beginning, deliberately measuring the
        // linear search strategy independently of native field dispatch.
        for (keys, 0..) |name, i| {
            comparisons += 1;
            if (try key.match(&c, name)) {
                try t.expectEqual(255 - j, i);
                try key.colon(&c);
                break;
            }
            try t.expectEqual(0, c.pos);
        }
        try c.finish();
    }
    try t.expectEqual(32896, comparisons);
}

test "reversed sibling lengths share one class and keep each complete run" {
    const T = struct { left: []const u16, right: []const u16 };
    var data: [10]u8 align(2) = undefined;
    for ([_]bool{ true, false }) |left_first| {
        var rows: Rows(T) = .{ .totals = .{5} };
        try rows.place(&data, 0);
        const lengths = if (left_first) [_]u64{ 2, 3 } else [_]u64{ 3, 2 };
        var r = Visit(T, .replay).consumer(std.mem.sliceAsBytes(&lengths), &.{}, .{}, rows);
        const answer = try r.replay(if (left_first) "{\"left\":[1,2],\"right\":[3,4,5]}" else "{\"right\":[3,4,5],\"left\":[1,2]}");
        try t.expectEqualSlices(u16, &.{ 1, 2 }, answer.left);
        try t.expectEqualSlices(u16, &.{ 3, 4, 5 }, answer.right);
        try t.expectEqual(@intFromPtr(&data), @intFromPtr(if (left_first) answer.left.ptr else answer.right.ptr));
        try t.expect(if (left_first) answer.left.ptr + 2 == answer.right.ptr else answer.right.ptr + 3 == answer.left.ptr);
    }
}
test "zero-length lists and nullable text preserve absence versus present empty" {
    const T = struct { items: ?[]const u32, label: ?Text, flags: [0]bool };
    const input = "{\"items\":[],\"label\":\"\",\"flags\":[]}";
    const golden = std.mem.sliceAsBytes(&[_]u64{ 0, 2, 0 });
    var buf: [24]u8 = undefined;
    var w = s.Work.fixed(&buf, .{});
    var p = Visit(T, .capture).producer(&w, &.{});
    try t.expectEqualSlices(u8, golden, try p.capture(input));
    var rows: Rows(T) = .{};
    try rows.place(&.{}, 0);
    var r = Visit(T, .replay).consumer(golden, &.{}, .{}, rows);
    const present = try r.replay(input);
    try t.expect(present.items.?.len == 0 and present.label.?.len == 0);
    r = Visit(T, .replay).consumer(&.{}, &.{}, .{}, rows);
    const absent = try r.replay("{\"label\":null,\"items\":null,\"flags\":[]}");
    try t.expect(absent.items == null and absent.label == null);
}
