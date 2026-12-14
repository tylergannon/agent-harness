const std = @import("std");
const h = @import("agent_harness");
const t = std.testing;
const Text = []const u8;

fn reject(comptime T: type, s: Text, comptime err: h.DecodeError, at: usize) !void {
    var d: h.Diagnostic = .{ .storage = &.{} };
    try t.expectError(err, h.Codec(T).decode(t.failing_allocator, s, &d));
    try t.expect(d.reason == @field(h.Reason, @errorName(err)));
    try t.expectEqual(at, d.offset);
}

test "strict separators and single root" {
    try reject(bool, "", error.Syntax, 0);
    try reject(bool, "true false", error.TrailingData, 5);
    try reject(bool, "true\x0b", error.TrailingData, 4);
    try reject([]bool, "[true,]", error.Syntax, 6);
    try reject([1]bool, "[]", error.InvalidLength, 1);
    try reject([1]bool, "[true,false]", error.InvalidLength, 6);
    try reject([2]u8, "[1 2]", error.Syntax, 3);
    try reject(struct { a: bool }, "{\"a\" true}", error.Syntax, 5);
    try reject(struct { a: bool }, "{\"\\u0041\":true}", error.UnknownKey, 1);
    try reject(struct { a: bool }, "{\"a\":false \"a\":true}", error.Syntax, 11);
    try reject(enum { a, b }, "\"A\"", error.UnknownEnum, 0);
    const long = @as([2048]u8, @splat('a'));
    try reject(struct { a: bool }, "{\"" ++ long ++ "\":1}", error.UnknownKey, 1);
}
test "application review and presence rules override both ways" {
    const Finding = struct { line: u32, message: Text };
    const Review = struct {
        ok: bool = true,
        findings: []const Finding,
        summary: ?Text,
        author: ?Text,
        pub const json_schema = .{ .require_nullable_fields = false, .fields = .{ .summary = .{ .required = true } } };
    };
    var buf: [128]u8 align(8) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    const v = try h.Codec(Review).decode(arena.allocator(),
        \\{"findings":[{"message":"\u03b2 · 日本語 🌴","line":42}],"summary":null,"ok":false}
    , null);
    try t.expect(!v.ok and v.summary == null and v.author == null and v.findings.len == 1 and v.findings[0].line == 42);
    try t.expectEqualStrings("β · 日本語 🌴", v.findings[0].message);
    try reject(Review, "{\"ok\":true,\"findings\":[]}", error.MissingKey, 24);
    try reject(Review, "{\"summary\":null,\"findings\":[]}", error.MissingKey, 29);
    const Report = struct { sections: []const struct { title: Text, rows: []const [2]u8 } };
    const report = try h.Codec(Report).decode(arena.allocator(),
        \\{"sections":[{"title":"Q\u0022","rows":[[0,255],[7,1]]}]}
    , null);
    try t.expectEqualStrings("Q\"", report.sections[0].title);
    try t.expectEqual([2]u8{ 7, 1 }, report.sections[0].rows[1]);
}

test "integer wire edges at every width" {
    inline for (.{
        .{ u1, "0", "1", "-1", "2" },                                        .{ i1, "-1", "0", "-2", "1" },
        .{ u7, "0", "127", "-1", "128" },                                    .{ i7, "-64", "63", "-65", "64" },
        .{ u13, "0", "8191", "-1", "8192" },                                 .{ i13, "-4096", "4095", "-4097", "4096" },
        .{ u63, "0", "9223372036854775807", "-1", "9223372036854775808" },   .{ i63, "-4611686018427387904", "4611686018427387903", "-4611686018427387905", "4611686018427387904" },
        .{ u64, "0", "18446744073709551615", "-1", "18446744073709551616" }, .{ i64, "-9223372036854775808", "9223372036854775807", "-9223372036854775809", "9223372036854775808" },
    }) |row| {
        const T = row[0];
        const C = h.Codec(T);
        try t.expect(try C.decode(t.failing_allocator, row[1], null) == std.math.minInt(T));
        try t.expect(try C.decode(t.failing_allocator, row[2], null) == std.math.maxInt(T));
        try reject(T, row[3], error.OutOfRange, 0);
        try reject(T, row[4], error.OutOfRange, 0);
    }
}

const Event = union(enum) { ok: struct {
    n: u32,
    detail: ?Text,
    pub const json_schema = .{ .require_nullable_fields = false };
}, fail: struct { reason: Text } };
const Batch = struct { events: []const Event };
const Envelope = union(enum) {
    batch: Batch,
    stop: struct {},
    pub const json_schema = .{ .discriminator = "op" };
};
test "tags first, middle, last. Escaped names and contradictory members" {
    var buf: [256]u8 align(8) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    const v = try h.Codec(Envelope).decode(arena.allocator(),
        \\{"events":[{"type":"ok","n":1},{"n":2,"ty\u0070e":"o\u006b","detail":null},{"reason":"x","type":"fail"}],"op":"batch"}
    , null);
    const events = v.batch.events;
    try t.expect(events.len == 3 and events[0].ok.n == 1 and events[1].ok.n == 2 and events[1].ok.detail == null);
    try t.expectEqualStrings("x", events[2].fail.reason);
    try reject(Batch, "{}", error.MissingKey, 1);
    try reject(Batch, "{\"events\":null}", error.Syntax, 10);
    try reject(Event, "{\"n\":1}", error.MissingKey, 6);
    try reject(Event, "{\"type\":\"no\"}", error.UnknownTag, 8);
    try reject(Event, "{\"type\":\"ok\",\"type\":\"ok\"}", error.DuplicateKey, 13);
    try reject(Event, "{\"n\":1,\"type\":\"fail\"}", error.UnknownKey, 1);
    try reject(Event, "{\"n\":1,\"type\":\"ok\",\"typ\\u0065\":\"fail\"}", error.DuplicateKey, 19);
}
fn Chain(comptime depth: usize, comptime flipped: bool) type {
    if (depth == 0) return if (flipped) []const f64 else []const u32;
    return union(enum) {
        keep: struct { inner: Chain(depth - 1, flipped) },
        flip: struct { inner: Chain(depth - 1, !flipped) },
    };
}
test "any one late flip changes the identical leaf from unsigned to floating" {
    var buf: [96]u8 align(8) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    const C = h.Codec(Chain(3, false));
    const prefix = "{\"inner\":{\"inner\":{\"inner\":[1,2],\"type\":\"";
    const a = try C.decode(arena.allocator(), prefix ++ "keep\"},\"type\":\"keep\"},\"type\":\"keep\"}", null);
    const b = try C.decode(arena.allocator(), prefix ++ "flip\"},\"type\":\"keep\"},\"type\":\"keep\"}", null);
    const c = try C.decode(arena.allocator(), prefix ++ "keep\"},\"type\":\"flip\"},\"type\":\"keep\"}", null);
    const d = try C.decode(arena.allocator(), prefix ++ "keep\"},\"type\":\"keep\"},\"type\":\"flip\"}", null);
    try t.expectEqualSlices(u32, &.{ 1, 2 }, a.keep.inner.keep.inner.keep.inner);
    for ([_][]const f64{ b.keep.inner.keep.inner.flip.inner, c.keep.inner.flip.inner.keep.inner, d.flip.inner.keep.inner.keep.inner }) |items| try t.expectEqualSlices(f64, &.{ 1, 2 }, items);
}
test "large text, whitespace, row count and empty objects have no fixed ceiling" {
    const n = 4 * 1024 * 1024 + 1;
    const input = try t.allocator.alloc(u8, n + 65538);
    defer t.allocator.free(input);
    const buf = try t.allocator.alloc(u8, n);
    defer t.allocator.free(buf);
    @memset(input[0..65536], ' ');
    input[65536] = '"';
    @memset(input[65537 .. input.len - 1], 'a');
    input[input.len - 1] = '"';
    var arena = std.heap.FixedBufferAllocator.init(buf);
    const s = try h.Codec(Text).decode(arena.allocator(), input, null);
    try t.expect(s.len == n and s[0] == 'a' and s[n - 1] == 'a');
    arena.reset();
    var w = std.Io.Writer.fixed(input);
    try w.writeByte('[');
    for (0..100000) |i| try w.writeAll(if (i == 0) "{\"n\":7}" else ",{\"n\":7}");
    try w.writeByte(']');
    const rows = try h.Codec([]const struct { n: u16 }).decode(arena.allocator(), w.buffered(), null);
    try t.expect(rows.len == 100000 and rows[99999].n == 7);
    w = .fixed(input);
    try w.writeByte('[');
    for (0..32767) |i| try w.writeAll(if (i == 0) "{}" else ",{}");
    try w.writeByte(']');
    const empty = try h.Codec([]const struct {}).decode(t.failing_allocator, w.buffered(), null);
    try t.expectEqual(32767, empty.len);
}

test "same child list in sibling fields and nested rows" {
    const Answer = struct { a: []const u16, b: []const u16, rows: []const struct { items: []const u16 } };
    var buf: [44]u8 align(8) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&buf);
    const answer = try h.Codec(Answer).decode(region.allocator(),
        \\{"b":[1],"rows":[{"items":[2,3]},{"items":[4]}],"a":[5,6]}
    , null);
    try t.expectEqualSlices(u16, &.{1}, answer.b);
    try t.expectEqualSlices(u16, &.{ 2, 3 }, answer.rows[0].items);
    try t.expectEqualSlices(u16, &.{4}, answer.rows[1].items);
    try t.expectEqualSlices(u16, &.{ 5, 6 }, answer.a);
    try t.expectEqual(44, region.end_index);
}

test "late numeric tags preserve integer precision and floating minus zero across siblings" {
    const Measurement = union(enum) {
        Counts: struct { values: []const u64 },
        Ratios: struct { values: []const f64 },
    };
    var buf: [512]u8 align(8) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&buf);
    const v = try h.Codec([]const Measurement).decode(region.allocator(),
        \\[{"values":[9007199254740993,-0,0,-0],"type":"Counts"},
        \\ {"values":[9007199254740993,-0,0,-0],"type":"Ratios"},
        \\ {"values":[18446744073709551615],"type":"Counts"},
        \\ {"values":[1e0,18446744073709551616],"type":"Ratios"},
        \\ {"values":[],"type":"Counts"},{"values":[],"type":"Ratios"}]
    , null);
    try t.expectEqualSlices(u64, &.{ 9007199254740993, 0, 0, 0 }, v[0].Counts.values);
    const bits = [_]u64{ 0x4340000000000000, 0x8000000000000000, 0, 0x8000000000000000 };
    for (v[1].Ratios.values, bits) |x, want| try t.expectEqual(want, @as(u64, @bitCast(x)));
    try t.expectEqualSlices(u64, &.{18446744073709551615}, v[2].Counts.values);
    try t.expectEqualSlices(f64, &.{ 1, 18446744073709551616.0 }, v[3].Ratios.values);
    try t.expect(v[4].Counts.values.len == 0 and v[5].Ratios.values.len == 0);
    try reject(Measurement, "{\"values\":[1e0],\"type\":\"Counts\"}", error.InvalidNumber, 11);
    try reject(Measurement, "{\"values\":[1e+],\"type\":\"Ratios\"}", error.InvalidNumber, 14);
    try reject(Measurement, "{\"values\":[18446744073709551616],\"type\":\"Counts\"}", error.OutOfRange, 11);
}
