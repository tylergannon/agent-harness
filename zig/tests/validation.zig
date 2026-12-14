const std = @import("std");
const t = std.testing;
const Codec = @import("agent_harness").Codec;
const c = @import("common.zig");
const Text = c.Text;

const Variant = struct {
    summary: Text,
    recommendation: ?Text = null,
    confidence: ?f32,
    pub const json_schema = .{ .fields = .{ .confidence = .{ .required = false } } };
};
const Event = union(enum) { answer: Variant, done: struct {} };

test "omission, explicit null, zero and nonzero" {
    try c.schema(Variant, @embedFile("../testdata/local/Variant.json"));
    const absent = "{\"summary\":\"ok\",\"recommendation\":null}";
    try c.roundTrip(Variant, absent, absent);
    try c.roundTrip(Variant, "{\"summary\":\"ok\",\"recommendation\":null,\"confidence\":null}", absent);
    try c.reject(Variant, "{\"summary\":\"ok\"}", error.MissingField);
    try c.reject(Variant, "{\"recommendation\":null}", error.MissingField);
    try c.reject(Variant, "{\"summary\":null,\"recommendation\":null}", error.WrongType);
    inline for (.{ "0", "0.25" }, .{ 0, 0.25 }) |spelling, n| {
        var a = std.heap.ArenaAllocator.init(t.allocator);
        defer a.deinit();
        const v = try Codec(Variant).decode(a.allocator(), t.allocator, "{\"summary\":\"ok\",\"recommendation\":null,\"confidence\":" ++ spelling ++ "}");
        try t.expectEqual(@as(f32, n), v.confidence.?);
    }
    inline for (.{ struct { n: ?u32 }, struct { n: ?u32 = null } }) |T| {
        try t.expect(Codec(T).strict_shape);
        try c.reject(T, "{}", error.MissingField);
        for ([_]Text{ "{\"n\":null}", "{\"n\":0}", "{\"n\":1}" }) |s| try c.roundTrip(T, s, s);
    }
}

test "strict structural flag checks roots, lists, nested objects and union branches" {
    try t.expect(!Codec(bool).strict_shape);
    try t.expect(!Codec(union(enum) { a: struct {} }).strict_shape);
    try t.expect(!Codec(Variant).strict_shape);
    try t.expect(!Codec(struct { value: []const Variant }).strict_shape);
    try t.expect(!Codec(struct { event: Event }).strict_shape);
    try c.roundTrip(Event, "{\"type\":\"done\"}", "{\"type\":\"done\"}");
}

test "one description per object with sparse field overrides" {
    const Inner = struct {
        ok: bool,
        pub const json_schema = .{ .description = "nested" };
    };
    const Outer = struct {
        a: Inner,
        b: Inner,
        pub const json_schema = .{ .fields = .{ .a = .{ .description = "override" } } };
    };
    try c.schema(Outer,
        \\{"type":"object","properties":{
        \\ "a":{"description":"override","type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"],"additionalProperties":false},
        \\ "b":{"description":"nested","type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"],"additionalProperties":false}},
        \\ "required":["a","b"],"additionalProperties":false}
    );
}

test "numeric tokens go directly into the declared width" {
    const Usage = struct { tokens: u32, cost: f32, total: u64, delta: i16, precise: f64 };
    const v = try Codec(Usage).decode(t.allocator, t.allocator,
        \\{"tokens":4294967295,"cost":0.1,"total":18446744073709551615,"delta":-32768,"precise":1.0000000000000002}
    );
    try t.expectEqual(std.math.maxInt(u32), v.tokens);
    try t.expectEqual(@as(f32, 0.1), v.cost);
    try t.expectEqual(std.math.maxInt(u64), v.total);
    try t.expectEqual(std.math.minInt(i16), v.delta);
    try t.expectEqual(@as(f64, 1.0000000000000002), v.precise);
    try c.roundTrip(u64, "18446744073709551615", "18446744073709551615");
    try c.roundTrip(i16, "32767", "32767");
    try c.reject(u32, "4294967296", error.Overflow);
    try c.reject(u64, "18446744073709551616", error.Overflow);
    try c.reject(u32, "-1", error.Overflow);
    try c.roundTrip(u32, "-0", "0");
    try c.roundTrip(i16, "-0", "0");
    try c.reject(i16, "1.0", error.ExpectedInteger);
    try c.reject(i16, "-32769", error.Overflow);
    try c.reject(i16, "32768", error.Overflow);
    try c.reject(i16, "1.5", error.ExpectedInteger);
    try c.reject(i16, "1e2", error.ExpectedInteger);
    inline for (.{ f32, f64 }, .{ "3.4028235e38", "1.7976931348623157e308" }, .{ "1e39", "1e309" }) |T, max, overflow| {
        try t.expectEqual(std.math.floatMax(T), try Codec(T).decode(t.allocator, t.allocator, max));
        try c.reject(T, overflow, error.Overflow);
        try c.roundTrip(T, "0.1", "0.1");
        try t.expectEqual(@as(T, 0), try Codec(T).decode(t.allocator, t.allocator, if (T == f32) "1e-60" else "1e-400"));
        var buf: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        var w: std.json.Stringify = .{ .writer = &out };
        try t.expectError(error.NonFinite, Codec(T).encode(&w, std.math.inf(T)));
        try t.expectError(error.NonFinite, Codec(T).encode(&w, std.math.nan(T)));
        try Codec(T).encode(&w, std.math.floatMax(T));
        try t.expectEqual(std.math.floatMax(T), try Codec(T).decode(t.allocator, t.allocator, out.buffered()));
    }
}

test "invalid bytes remain available to the caller" {
    var raw = [_]u8{ '"', 0xff, '"' };
    const saved = raw;
    try c.reject(Text, &raw, error.SyntaxError);
    try t.expectEqualSlices(u8, &saved, &raw);
    try c.reject(bool, "true false", error.SyntaxError);
    try c.reject(struct { a: u32 }, "{\"a\":1,\"\\u0061\":2}", error.DuplicateField);
    var out = std.Io.Writer.fixed(&.{});
    var w: std.json.Stringify = .{ .writer = &out };
    try t.expectError(error.InvalidUtf8, Codec(Text).encode(&w, "\xff"));
    try t.expectError(error.WriteFailed, Codec(bool).writeSchema(&w));
}

test "no arbitrary byte, token or depth caps" {
    const bytes = try t.allocator.alloc(u8, (1 << 20) + 1);
    defer t.allocator.free(bytes);
    @memset(bytes, ' ');
    bytes[0] = '0';
    try t.expectEqual(@as(u32, 0), try Codec(u32).decode(t.allocator, t.allocator, bytes[0 .. 1 << 20]));
    try t.expectEqual(@as(u32, 0), try Codec(u32).decode(t.allocator, t.allocator, bytes));

    // 1 MiB of '[' rejected cleanly with offset and empty path, no panic or leak
    @memset(bytes[0 .. 1 << 20], '[');
    var diag: Codec(u32).Diagnostic = undefined;
    try t.expectError(error.TooDeep, Codec(u32).decodeWithDiagnostic(t.allocator, t.allocator, bytes[0 .. 1 << 20], &diag));
    try t.expect(diag.byte_offset != null);
    try t.expectEqual(@as(usize, 0), diag.path().len);
}

fn DeepType(comptime n: usize) type {
    if (n == 0) return u32;
    return struct { next: DeepType(n - 1) };
}

test "large decodes: 1M integers, 5 MiB string, 40-deep type, and allocator budgets" {
    // 1. 1,000,000 integers
    {
        const n = 1_000_000;
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try out.writer.writeByte('[');
        for (0..n) |i| {
            if (i > 0) try out.writer.writeByte(',');
            try out.writer.print("{d}", .{i % 10});
        }
        try out.writer.writeByte(']');
        const input = out.written();

        const ints = try Codec([]const u32).decode(t.allocator, t.allocator, input);
        defer t.allocator.free(ints);
        try t.expectEqual(@as(usize, n), ints.len);
        try t.expectEqual(@as(u32, 9), ints[999_999]);

        var small_buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&small_buf);
        try t.expectError(error.OutOfMemory, Codec([]const u32).decode(fba.allocator(), t.allocator, input));
    }

    // 2. 5 MiB string
    {
        const len = 5 * 1024 * 1024;
        const input = try t.allocator.alloc(u8, len + 2);
        defer t.allocator.free(input);
        input[0] = '"';
        @memset(input[1 .. len + 1], 'a');
        input[len + 1] = '"';

        const s = try Codec(Text).decode(t.allocator, t.allocator, input);
        defer t.allocator.free(s);
        try t.expectEqual(@as(usize, len), s.len);
        try t.expectEqual(@as(u8, 'a'), s[len - 1]);

        var small_buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&small_buf);
        try t.expectError(error.OutOfMemory, Codec(Text).decode(fba.allocator(), t.allocator, input));
    }

    // 3. 40-deep container type
    {
        const Deep40 = DeepType(40);
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        for (0..40) |_| try out.writer.writeAll("{\"next\":");
        try out.writer.writeAll("42");
        for (0..40) |_| try out.writer.writeByte('}');
        const input = out.written();

        const v = try Codec(Deep40).decode(t.allocator, t.allocator, input);
        try t.expectEqual(@as(u32, 42), v.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next.next);

        var small_buf: [4]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&small_buf);
        try t.expectError(error.OutOfMemory, Codec(Deep40).decode(t.allocator, fba.allocator(), input));
    }
}

test "optional nested description resolves to one override" {
    const Inner = struct {
        pub const json_schema = .{ .description = "inner" };
    };
    const Outer = struct {
        item: ?Inner,
        pub const json_schema = .{ .fields = .{ .item = .{ .description = "outer" } } };
    };
    try c.schema(Outer,
        \\{"type":"object","required":["item"],"additionalProperties":false,
        \\ "properties":{"item":{"anyOf":[
        \\ {"description":"outer","type":"object","properties":{},"required":[],"additionalProperties":false},
        \\ {"type":"null"}]}}}
    );
}

test "reject writer options that change wire types before writing" {
    var out = std.Io.Writer.fixed(&.{});
    var w: std.json.Stringify = .{ .writer = &out, .options = .{ .emit_strings_as_arrays = true } };
    try t.expectError(error.IncompatibleWriter, Codec(Text).writeSchema(&w));
    w.options = .{ .emit_nonportable_numbers_as_strings = true };
    try t.expectError(error.IncompatibleWriter, Codec(u64).encode(&w, std.math.maxInt(u64)));
}

test "escape fragments count as one logical string" {
    const input = try t.allocator.alloc(u8, 2 * 66000 + 2);
    defer t.allocator.free(input);
    input[0] = '"';
    for (0..66000) |i| @memcpy(input[1 + 2 * i ..][0..2], "\\n");
    input[input.len - 1] = '"';
    const v = try Codec(Text).decode(t.allocator, t.allocator, input);
    defer t.allocator.free(v);
    try t.expectEqual(66000, v.len);
    try t.expectEqual(@as(u8, '\n'), v[65999]);
}
