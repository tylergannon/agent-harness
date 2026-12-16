const std = @import("std");
const f = @import("fixtures");
const t = std.testing;
const Text = []const u8;
const Scanner = std.json.Scanner;

const Event = union(enum) {
    created: struct { name: Text, owner: Text },
    updated: struct { name: Text, revision: u32 },
    deleted: struct { revision: u32, owner: enum { open, done } },
};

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

const Mask = u32;
fn bit(comptime i: usize) Mask {
    return @as(Mask, 1) << i;
}

fn select(comptime U: type, name: Text) !Mask {
    inline for (@typeInfo(U).@"union".field_names, 0..) |tag, i|
        if (std.mem.eql(u8, tag, name)) return bit(i);
    return error.UnknownTag;
}

// Own a separate scanner. Never let a key in a nested value select this object.
fn probe(comptime U: type, source: Text) !Mask {
    var s = Scanner.initCompleteInput(t.allocator, source);
    defer s.deinit();
    if (try s.next() != .object_begin) return error.ExpectedObject;
    var tag: ?Mask = null;
    var buf: [64]u8 = undefined;
    while (try s.peekNextTokenType() != .object_end) {
        if (std.mem.eql(u8, try string(&s, &buf), "type")) {
            if (tag != null) return error.Duplicate;
            tag = try select(U, try string(&s, &buf));
        } else try s.skipValue();
    }
    _ = try s.next();
    return tag orelse error.MissingTag;
}

const Trace = struct {
    candidates: [16]Mask = undefined,
    fields: usize = 0,
    tag: Mask = 0,
    probes: usize = 0,
    text: [256]u8 = undefined,
    written: usize = 0,
    kept: usize = 0,
};

fn capture(comptime U: type, source: Text) !Trace {
    const arms = @typeInfo(U).@"union".field_types;
    var possible: Mask = (1 << arms.len) - 1;
    var seen: [arms.len]Mask = @splat(0);
    var trace: Trace = .{};
    var s = Scanner.initCompleteInput(t.allocator, source);
    defer s.deinit();
    if (try s.next() != .object_begin) return error.ExpectedObject;
    var buf: [64]u8 = undefined;
    while (try s.peekNextTokenType() != .object_end) {
        const key = try string(&s, &buf);
        if (std.mem.eql(u8, key, "type")) {
            if (trace.tag != 0) return error.Duplicate;
            trace.tag = try select(U, try string(&s, &buf));
            possible &= trace.tag;
            if (possible == 0) return error.Contradiction;
            continue;
        }
        var accepts: Mask = 0;
        var retain: Mask = 0;
        inline for (arms, 0..) |Arm, i| {
            const a = @typeInfo(Arm).@"struct";
            inline for (a.field_names, a.field_types, 0..) |name, Field, j| {
                if (std.mem.eql(u8, key, name)) {
                    if (seen[i] & bit(j) != 0) return error.Duplicate;
                    seen[i] |= bit(j);
                    accepts |= bit(i);
                    if (Field == Text) retain |= bit(i);
                }
            }
        }
        possible &= accepts;
        if (possible == 0) return error.Contradiction;
        if (trace.fields == trace.candidates.len) return error.Full;
        trace.candidates[trace.fields] = possible;
        trace.fields += 1;
        if (possible & retain != 0 and possible & ~retain != 0) {
            trace.probes += 1;
            possible &= try probe(U, source);
            if (possible == 0) return error.Contradiction;
        }
        if (possible & retain != 0) {
            trace.written += (try string(&s, trace.text[trace.written..])).len;
            trace.kept += 1;
        } else try s.skipValue();
    }
    _ = try s.next();
    if (try s.next() != .end_of_document) return error.Trailing;
    if (trace.tag == 0) return error.MissingTag;
    inline for (arms, 0..) |Arm, i| {
        if (trace.tag == bit(i) and @popCount(seen[i]) != @typeInfo(Arm).@"struct".field_names.len)
            return error.MissingField;
    }
    return trace;
}

test "3 -> 2 -> 1 candidates, retention before selection, required agreeing tag" {
    const x = try capture(Event,
        \\{"name":"Ada","revision":42,"t\u0079pe":"updated"}
    );
    try t.expectEqualSlices(Mask, &.{ 0b011, 0b010 }, x.candidates[0..x.fields]);
    try t.expectEqual(0b010, x.tag);
    try t.expectEqualStrings("Ada", x.text[0..x.written]);
    try t.expectEqual(0, x.probes);
    try t.expectError(error.Contradiction, capture(Event,
        \\{"name":"Ada","revision":42,"type":"created"}
    ));
    try t.expectError(error.MissingTag, capture(Event,
        \\{"name":"Ada","revision":42}
    ));
    try t.expectError(error.Duplicate, capture(Event,
        \\{"owner":"open","type":"created","type":"deleted"}
    ));
    try t.expectError(error.Duplicate, capture(Event,
        \\{"name":"A","n\u0061me":"B","type":"created"}
    ));
}

test "identical first bytes need opposite capture effects" {
    const label = try capture(Event,
        \\{"owner":"open","type":"created","name":"123"}
    );
    const code = try capture(Event,
        \\{"owner":"open","type":"deleted","revision":123}
    );
    try t.expectEqual(1, label.probes);
    try t.expectEqual(1, code.probes);
    try t.expectEqualStrings("open123", label.text[0..label.written]);
    try t.expectEqual(0, code.written);
    const known = try capture(Event,
        \\{"revision":123,"owner":"open","type":"deleted"}
    );
    try t.expectEqual(0, known.probes);
    try t.expectEqual(0, known.written);
    try t.expectEqual(4, try probe(Event,
        \\{"child":{"type":"created"},"type":"deleted"}
    ));
}

test "seeded permutations include escaped tags, ambiguous and decisive prefixes" {
    var observed: Mask = 0;
    var probes: usize = 0;
    var orders: [3][3]u8 = @splat(@splat(0));
    for (0..192) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const value = try f.generate(Event, arena.allocator(), .{ .seed = seed, .escapes = true });
        // Decouple the variant choice from the first shuffle.
        var out = std.Io.Writer.Allocating.init(arena.allocator());
        try f.render(value, &out.writer, .{ .seed = seed + 1000, .unicode_escapes = seed % 2 == 0 });
        const doc = f.Fixture(Event){ .value = value, .json = out.written() };
        const got = try capture(Event, doc.json);
        const tag = try select(Event, @tagName(doc.value));
        observed |= tag;
        const i = @ctz(tag);
        const body_order = switch (doc.value) {
            .created => [2]Text{ "name", "owner" },
            .updated => [2]Text{ "name", "revision" },
            .deleted => [2]Text{ "revision", "owner" },
        };
        var positions: [3]usize = undefined;
        for ([_]Text{ body_order[0], body_order[1], "type" }, 0..) |name, j| {
            var wbuf: [32]u8 = undefined;
            var w = std.Io.Writer.fixed(&wbuf);
            try f.render(name, &w, .{ .unicode_escapes = seed % 2 == 0 });
            positions[j] = std.mem.find(u8, doc.json, w.buffered()).?;
        }
        const where = @as(usize, @intFromBool(positions[0] < positions[2])) + @intFromBool(positions[1] < positions[2]);
        const name_first = positions[0] < positions[1];
        orders[i][where] |= if (name_first) @as(u8, 1) else 2;
        try t.expectEqual(tag, got.tag);
        try t.expectEqual(@as(usize, @intFromBool(tag != 2 and !name_first and where != 0)), got.probes);
        probes += got.probes;
        const body = got.text[0..got.written];
        switch (doc.value) {
            .deleted => try t.expectEqual(0, got.kept),
            .updated => |u| try t.expectEqualStrings(u.name, body),
            .created => |c| {
                try t.expectEqual(2, got.kept);
                const n = if (name_first) c.name.len else c.owner.len;
                try t.expectEqualStrings(if (name_first) c.name else c.owner, body[0..n]);
                try t.expectEqualStrings(if (name_first) c.owner else c.name, body[n..]);
            },
        }
    }
    try t.expectEqual(7, observed);
    for (orders) |arm| try t.expectEqual([3]u8{ 3, 3, 3 }, arm);
    try t.expect(probes > 0 and probes < 192);
}
