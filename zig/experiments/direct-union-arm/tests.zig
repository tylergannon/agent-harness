const std = @import("std");
const f = @import("fixtures");
const t = std.testing;
const Text = []const u8;
const Scanner = std.json.Scanner;

const Response = union(enum) {
    stop: f.types.Point,
    results: struct { items: []const u32 },
};
const Trace = struct {
    selections: usize = 0,
    probes: usize = 0,
    scalars: usize = 0,
    rows: usize = 0,
    end: usize = 0,
};

fn string(s: *Scanner, dest: []u8) !Text {
    if (try s.peekNextTokenType() != .string) return error.ExpectedString;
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

// Own punctuation here so the direct path uses only scalar scanners,
// with an allocator that fails every request, even for escaped keys.
const Cursor = struct {
    input: Text,
    at: usize = 0,

    fn take(c: *Cursor, b: u8) bool {
        while (c.at < c.input.len and std.mem.findScalar(u8, " \r\n\t", c.input[c.at]) != null) c.at += 1;
        if (c.at == c.input.len or c.input[c.at] != b) return false;
        c.at += 1;
        return true;
    }
    fn need(c: *Cursor, b: u8) !void {
        if (!c.take(b)) return error.Syntax;
    }
    fn quoted(c: *Cursor, buf: []u8) !Text {
        var s = Scanner.initCompleteInput(t.failing_allocator, c.input[c.at..]);
        defer s.deinit();
        const name = try string(&s, buf);
        c.at += s.cursor;
        return name;
    }
    fn scalar(c: *Cursor, comptime T: type, tr: *Trace) !T {
        var s = Scanner.initCompleteInput(t.failing_allocator, c.input[c.at..]);
        defer s.deinit();
        const kind = try s.peekNextTokenType();
        if (T == bool) {
            if (kind != .true and kind != .false) return error.Type;
        } else if (kind != .number) return error.Type;
        const token = try s.next();
        c.at += s.cursor;
        tr.scalars += 1;
        if (T == bool) return switch (token) {
            .true => true,
            .false => false,
            else => error.Type,
        };
        if (token != .number) return error.Type;
        if (@typeInfo(T) == .float) {
            const x = try std.fmt.parseFloat(T, token.number);
            if (!std.math.isFinite(x)) return error.Nonfinite;
            return x;
        }
        if (std.mem.eql(u8, token.number, "-0")) return 0;
        return std.fmt.parseInt(T, token.number, 10);
    }
};

// Only the decoded tag selects the arm, regardless of member order.
fn lateTag(input: Text, dest: []u8) !Text {
    var s = Scanner.initCompleteInput(t.allocator, input);
    defer s.deinit();
    _ = try s.next();
    var buf: [64]u8 = undefined;
    while (try s.peekNextTokenType() != .object_end) {
        if (std.mem.eql(u8, try string(&s, &buf), "type")) return string(&s, dest);
        try s.skipValue();
    }
    return error.MissingTag;
}

fn fixed(comptime Arm: type) bool {
    for (@typeInfo(Arm).@"struct".field_types) |Field| switch (@typeInfo(Field)) {
        .float, .int, .bool => {},
        else => return false,
    };
    return true;
}

fn payload(comptime Arm: type, comptime tag: Text, c: *Cursor, rows: []u32, tag_first: bool, tr: *Trace) !Arm {
    const fields = @typeInfo(Arm).@"struct";
    var value: Arm = undefined;
    var seen: [fields.field_names.len]bool = @splat(false);
    var tagged = tag_first;
    var buf: [64]u8 = undefined;
    var need_comma = tag_first;
    members: while (!c.take('}')) {
        if (need_comma) try c.need(',');
        need_comma = true;
        const name = try c.quoted(&buf);
        try c.need(':');
        if (std.mem.eql(u8, name, "type")) {
            if (tagged) return error.Duplicate;
            if (!std.mem.eql(u8, try c.quoted(&buf), tag)) return error.BadTag;
            tagged = true;
            continue;
        }
        inline for (fields.field_names, fields.field_types, 0..) |key, T, i| {
            if (std.mem.eql(u8, key, name)) {
                if (seen[i]) return error.Duplicate;
                seen[i] = true;
                if (comptime fixed(Arm)) {
                    @field(value, key) = try c.scalar(T, tr);
                } else {
                    if (T != []const u32) @compileError("only a single u32 list in this control");
                    try c.need('[');
                    while (!c.take(']')) {
                        if (tr.rows != 0) try c.need(',');
                        if (tr.rows == rows.len) return error.DestinationFull;
                        rows[tr.rows] = try c.scalar(u32, tr);
                        tr.rows += 1;
                    }
                    @field(value, key) = rows[0..tr.rows];
                }
                continue :members;
            }
        }
        return error.UnknownField;
    }
    if (!tagged) return error.MissingTag;
    for (seen) |ok| if (!ok) return error.MissingField;
    return value;
}

fn decode(comptime U: type, input: Text, rows: []u32, tr: *Trace) !U {
    var c = Cursor{ .input = input };
    try c.need('{');
    const start = c.at;
    var buf: [64]u8 = undefined;
    const first = std.mem.eql(u8, try c.quoted(&buf), "type");
    try c.need(':');
    const tag = if (first) try c.quoted(&buf) else blk: {
        tr.probes += 1;
        c.at = start;
        break :blk try lateTag(input, &buf);
    };
    const u = @typeInfo(U).@"union";
    inline for (u.field_names, u.field_types) |name, Arm| {
        if (std.mem.eql(u8, name, tag)) {
            tr.selections += 1;
            const value = try payload(Arm, name, &c, rows, first, tr);
            if (std.mem.trim(u8, input[c.at..], " \t\r\n").len != 0) return error.Trailing;
            tr.end = c.at;
            return @unionInit(U, name, value);
        }
    }
    return error.UnknownTag;
}

test "same point, first and last tags, no result space available" {
    const docs = [_]Text{
        \\{"t\u0079pe":"st\u006fp","visible":true,"x":1,"y":-0.5}
        ,
        \\{"y":-0.5,"visible":true,"x":1,"type":"stop"}
    };
    for (docs, 0..) |doc, i| {
        var tr: Trace = .{};
        const got = try decode(Response, doc, &.{}, &tr);
        try t.expectEqualDeep(Response{ .stop = .{ .x = 1, .y = -0.5, .visible = true } }, got);
        try t.expectEqual(i, tr.probes);
        try t.expectEqual(1, tr.selections);
        try t.expectEqual(0, tr.rows);
        try t.expectEqual(3, tr.scalars);
        try t.expectEqual(doc.len, tr.end);
    }
}

test "seeded fixed and dynamic siblings exercise both continuations" {
    var counts: [2][2]usize = @splat(@splat(0));
    for (0..128) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const value = try f.generate(Response, arena.allocator(), .{ .seed = seed });
        var w = std.Io.Writer.Allocating.init(arena.allocator());
        try f.render(value, &w.writer, .{ .seed = seed + 500, .unicode_escapes = seed % 2 == 1 });
        var tr: Trace = .{};
        var rows: [8]u32 = undefined;
        const got = try decode(Response, w.written(), &rows, &tr);
        try t.expectEqualDeep(value, got);
        try t.expectEqual(1, tr.selections);
        counts[@intFromBool(value == .results)][tr.probes] += 1;
        switch (value) {
            .stop => try t.expectEqual(3, tr.scalars),
            .results => |r| try t.expectEqual(r.items.len, tr.rows),
        }
    }
    for (counts) |arm| for (arm) |count| try t.expect(count > 0);
}

test "a selected arm still checks the entire object" {
    var tr: Trace = .{};
    try t.expectError(error.Duplicate, decode(Response,
        \\{"type":"stop","type":"results"}
    , &.{}, &tr));
    tr = .{};
    try t.expectError(error.MissingField, decode(Response,
        \\{"type":"stop","x":1}
    , &.{}, &tr));
    tr = .{};
    try t.expectError(error.DestinationFull, decode(Response,
        \\{"type":"results","items":[1]}
    , &.{}, &tr));
}

test "direct scalar checks reject the wrong token without allocating" {
    var tr: Trace = .{};
    try t.expectError(error.Type, decode(Response,
        \\{"type":"stop","x":{},"y":1,"visible":false}
    , &.{}, &tr));
    try t.expectEqual(1, tr.selections);
    try t.expectEqual(0, tr.probes);
    try t.expectEqual(0, tr.scalars);
    try t.expectError(error.ExpectedString, decode(Response,
        \\{"type":[]}
    , &.{}, &tr));
}
