const std = @import("std");
const f = @import("fixtures");
const t = std.testing;
const Text = []const u8;
const Scanner = std.json.Scanner;

const Header = struct { revision: u32 };
const Code = enum { open, done };
const Evidence = union(enum) {
    labels: struct { payload: Text },
    codes: struct { payload: Code },
};
const Report = struct { header: Header, findings: []const u7, evidence: Evidence };

const Work = struct {
    fixed: ?[]usize = null,
    list: std.ArrayList(usize) = .empty,
    used: usize = 0,
    read: usize = 0,

    fn put(w: *Work, n: usize) !void {
        if (w.fixed) |buf| {
            if (w.used == buf.len) return error.PlanFull;
            buf[w.used] = n;
        } else try w.list.append(t.allocator, n);
        w.used += 1;
    }
    fn take(w: *Work) !usize {
        if (w.read == w.used) return error.InvalidPlan;
        defer w.read += 1;
        return (w.fixed orelse w.list.items)[w.read];
    }
    fn reset(w: *Work) void {
        w.used = 0;
        w.read = 0;
        w.list.clearRetainingCapacity();
    }
};
const Region = struct {
    bytes: [512]u8 = undefined,
    committed: usize = 0,
};
const Range = struct { start: usize, end: usize };
const Failure = struct { offset: usize, field: Text, index: usize };
const Trace = struct {
    header: ?Range = null,
    skipped: ?Range = null,
    probe: ?Range = null,
    header_conversions: usize = 0,
    row_conversions: usize = 0,
    sibling: usize = 0,
    order: [3]u8 = undefined,
    failure: ?Failure = null,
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

const Cursor = struct {
    input: Text,
    at: usize = 0,

    fn space(c: *Cursor) void {
        while (c.at < c.input.len and std.mem.findScalar(u8, " \r\n\t", c.input[c.at]) != null) c.at += 1;
    }
    fn take(c: *Cursor, b: u8) bool {
        c.space();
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
        const result = try string(&s, buf);
        c.at += s.cursor;
        return result;
    }
    fn key(c: *Cursor, buf: []u8) !Text {
        const name = try c.quoted(buf);
        try c.need(':');
        c.space();
        return name;
    }
    fn number(c: *Cursor) !Text {
        var s = Scanner.initCompleteInput(t.failing_allocator, c.input[c.at..]);
        defer s.deinit();
        const token = try s.next();
        if (token != .number) return error.Type;
        c.at += s.cursor;
        return token.number;
    }
    fn jump(c: *Cursor, extent: usize) !void {
        if (extent > c.input.len - c.at) return error.InvalidPlan;
        c.at += extent;
    }
};

fn unsigned(comptime T: type, raw: Text) !T {
    if (std.mem.eql(u8, raw, "-0")) return 0;
    return std.fmt.parseInt(T, raw, 10);
}

const Phase = enum { capture, replay };
const Call = struct {
    w: *Work,
    tail: []u8,
    text: usize = 0,
    rows: usize = 0,
    tr: *Trace,
    root: Report = undefined,

    fn header(a: *Call, comptime phase: Phase, c: *Cursor) !void {
        const start = c.at;
        if (phase == .capture) {
            var buf: [32]u8 = undefined;
            try c.need('{');
            if (!std.mem.eql(u8, try c.key(&buf), "revision")) return error.UnknownField;
            a.tr.header_conversions += 1;
            a.root.header = .{ .revision = try unsigned(u32, try c.number()) };
            try c.need('}');
            a.tr.header = .{ .start = start, .end = c.at };
            try a.w.put(c.at - start);
        } else {
            try c.jump(try a.w.take());
            a.tr.skipped = .{ .start = start, .end = c.at };
        }
    }

    fn findings(a: *Call, comptime phase: Phase, c: *Cursor) !void {
        try c.need('[');
        if (phase == .capture) {
            var count: usize = 0;
            while (!c.take(']')) : (count += 1) {
                if (count != 0) try c.need(',');
                _ = try c.number();
            }
            // No per-item facts, so this count needs no pending index.
            return a.w.put(count);
        }
        const n = try a.w.take();
        comptime {
            std.debug.assert(@sizeOf(u7) == 1 and @alignOf(u7) == 1);
        }
        if (n > a.tail.len - a.text) return error.DestinationFull;
        const run: []u7 = @ptrCast(a.tail[a.text..][0..n]);
        a.rows = n;
        for (run, 0..) |*dest, i| {
            if (i != 0) try c.need(',');
            c.space();
            const at = c.at;
            const raw = try c.number();
            a.tr.row_conversions += 1;
            dest.* = unsigned(u7, raw) catch |err| {
                a.tr.failure = .{ .offset = at, .field = "findings", .index = i };
                return err;
            };
        }
        try c.need(']');
        a.root.findings = run;
    }

    fn tag(c: *Cursor) !usize {
        var buf: [32]u8 = undefined;
        const name = try c.quoted(&buf);
        if (std.mem.eql(u8, name, "labels")) return 0;
        if (std.mem.eql(u8, name, "codes")) return 1;
        return error.UnknownTag;
    }

    fn evidence(a: *Call, comptime phase: Phase, c: *Cursor) !void {
        var buf: [32]u8 = undefined;
        try c.need('{');
        const first = try c.key(&buf);
        const early = std.mem.eql(u8, first, "type");
        if (!early and !std.mem.eql(u8, first, "payload")) return error.UnknownField;
        const choice = if (phase == .replay) try a.w.take() else if (early) try tag(c) else blk: {
            // Only the ambiguous string and remaining tag in this two-key object.
            var look = c.*;
            var s = Scanner.initCompleteInput(t.failing_allocator, look.input[look.at..]);
            defer s.deinit();
            try s.skipValue();
            look.at += s.cursor;
            try look.need(',');
            if (!std.mem.eql(u8, try look.key(&buf), "type")) return error.MissingTag;
            const k = try tag(&look);
            try look.need('}');
            a.tr.probe = .{ .start = c.at, .end = look.at };
            break :blk k;
        };
        if (phase == .capture) try a.w.put(choice);
        if (early) {
            if (phase == .replay and try tag(c) != choice) return error.InvalidPlan;
            try c.need(',');
            if (!std.mem.eql(u8, try c.key(&buf), "payload")) return error.MissingField;
        }
        if (phase == .capture) {
            const start = c.at;
            if (choice == 0) {
                a.text = (try c.quoted(a.tail)).len;
                try a.w.put(c.at - start);
            } else {
                var s = Scanner.initCompleteInput(t.failing_allocator, c.input[c.at..]);
                defer s.deinit();
                try s.skipValue();
                c.at += s.cursor;
            }
        } else if (choice == 0) {
            try c.jump(try a.w.take());
            a.root.evidence = .{ .labels = .{ .payload = a.tail[0..a.text] } };
        } else {
            const code = std.meta.stringToEnum(Code, try c.quoted(&buf)) orelse return error.BadCode;
            a.root.evidence = .{ .codes = .{ .payload = code } };
        }
        if (!early) {
            try c.need(',');
            if (!std.mem.eql(u8, try c.key(&buf), "type") or try tag(c) != choice) return error.InvalidTag;
        }
        try c.need('}');
    }

    fn walk(a: *Call, comptime phase: Phase, input: Text) !void {
        var c = Cursor{ .input = input };
        try c.need('[');
        try c.need('{');
        const s = @typeInfo(Report).@"struct";
        var seen: [3]bool = @splat(false);
        members: for (0..3) |i| {
            if (i != 0) try c.need(',');
            var buf: [32]u8 = undefined;
            const key = try c.key(&buf);
            inline for (s.field_names, s.field_types, 0..) |name, T, j| {
                if (std.mem.eql(u8, key, name)) {
                    if (seen[j]) return error.Duplicate;
                    seen[j] = true;
                    if (phase == .capture) a.tr.order[i] = j;
                    if (T == Header) {
                        try a.header(phase, &c);
                    } else if (T == Evidence) {
                        try a.evidence(phase, &c);
                    } else if (T == []const u7) {
                        try a.findings(phase, &c);
                    } else @compileError("unsupported field");
                    continue :members;
                }
            }
            return error.UnknownField;
        }
        try c.need('}');
        try c.need(',');
        c.space();
        if (!std.mem.startsWith(u8, input[c.at..], "true")) return error.BadSibling;
        a.tr.sibling += 1;
        c.at += 4;
        try c.need(']');
        c.space();
        if (c.at != input.len) return error.Trailing;
    }
};

fn decode(input: Text, r: *Region, w: *Work, tr: *Trace) !Report {
    defer w.reset();
    var a = Call{ .tail = r.bytes[r.committed..], .w = w, .tr = tr };
    try a.walk(.capture, input);
    try a.walk(.replay, input);
    if (w.read != w.used) return error.InvalidPlan;
    r.committed += a.text + a.rows;
    return a.root;
}

test "all six orders, both meanings and workspace policies, then poison input" {
    var coverage: [2][6]bool = @splat(@splat(false));
    var early = false;
    var late = false;
    for (0..192) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const value = try f.generate(Report, arena.allocator(), .{ .seed = seed, .escapes = true });
        for ([_]bool{ true, false }) |fixed| {
            var writer = std.Io.Writer.Allocating.init(arena.allocator());
            try writer.writer.writeByte('[');
            try f.render(value, &writer.writer, .{ .seed = seed + 45, .unicode_escapes = seed % 2 == 0 });
            try writer.writer.writeAll(",true]");
            const input = writer.written();
            var r: Region = .{};
            var cells: [4]usize = undefined;
            var work = Work{ .fixed = if (fixed) &cells else null };
            defer work.list.deinit(t.allocator);
            var tr: Trace = .{};
            const result = try decode(input, &r, &work, &tr);
            try t.expectEqual(1, tr.header_conversions);
            try t.expectEqual(tr.header.?, tr.skipped.?);
            try t.expectEqual(value.findings.len, tr.row_conversions);
            try t.expectEqual(2, tr.sibling);
            try t.expectEqual(!fixed, work.list.capacity != 0);
            if (tr.probe) |p| {
                late = true;
                try t.expectEqual('"', input[p.start]);
                try t.expectEqual('}', input[p.end - 1]);
                try t.expect(p.end <= tr.header.?.start or p.start >= tr.header.?.end);
            } else early = true;
            const rank = tr.order[0] * 2 + @as(u8, @intFromBool(tr.order[1] > tr.order[2]));
            coverage[@intFromBool(value.evidence == .codes)][rank] = true;
            const len = if (value.evidence == .labels) value.evidence.labels.payload.len else 0;
            try t.expectEqual(len + value.findings.len, r.committed);
            try t.expectEqual(@intFromPtr(&r.bytes) + len, @intFromPtr(result.findings.ptr));
            @memset(input, 0xa5);
            @memset(&cells, 0);
            work.list.clearAndFree(t.allocator);
            try t.expectEqualDeep(value, result);
        }
    }
    for (coverage) |row| for (row) |ok| try t.expect(ok);
    try t.expect(early and late);
}

const good =
    \\[{"header":{"revision":12},"evidence":{"payload":"open","type":"labels"},"findings":[1,2]},true]
;
const bad =
    \\[{"header":{"revision":87},"evidence":{"payload":"dirty","type":"labels"},"findings":[1,2, 999]},true]
;

test "late range failure retains absolute coordinates and rolls back everything" {
    for ([_]bool{ true, false }) |fixed| {
        var cells: [4]usize = undefined;
        var work = Work{ .fixed = if (fixed) &cells else null };
        defer work.list.deinit(t.allocator);
        var region: Region = .{};
        var first: Trace = .{};
        const old = try decode(good, &region, &work, &first);
        const end = region.committed;
        var tr: Trace = .{};
        try t.expectError(error.Overflow, decode(bad, &region, &work, &tr));
        try t.expectEqual(1, tr.header_conversions);
        try t.expectEqual(tr.header.?, tr.skipped.?);
        try t.expectEqual(3, tr.row_conversions);
        try t.expectEqual(1, tr.sibling);
        try t.expectEqual(std.mem.find(u8, bad, "999").?, tr.failure.?.offset);
        try t.expectEqualStrings("findings", tr.failure.?.field);
        try t.expectEqual(2, tr.failure.?.index);
        try t.expectEqual(end, region.committed);
        try t.expectEqualStrings("dirty", region.bytes[end..][0..5]);
        try t.expectEqualSlices(u8, &.{ 1, 2 }, region.bytes[end + 5 ..][0..2]);
        try t.expectEqual(0, work.used);
        var again: Trace = .{};
        const next = try decode(good, &region, &work, &again);
        try t.expectEqualDeep(old, next);
        try t.expectEqual(12, old.header.revision);
        try t.expectEqualStrings("open", old.evidence.labels.payload);
        try t.expectEqualSlices(u7, &.{ 1, 2 }, old.findings);
    }
}

test "short fixed workspace cannot trigger a second attempt" {
    var cells: [3]usize = undefined;
    var work = Work{ .fixed = &cells };
    var region: Region = .{};
    var tr: Trace = .{};
    try t.expectError(error.PlanFull, decode(good, &region, &work, &tr));
    try t.expectEqual(1, tr.header_conversions);
    try t.expectEqual(null, tr.skipped);
    try t.expectEqual(0, region.committed);
}
