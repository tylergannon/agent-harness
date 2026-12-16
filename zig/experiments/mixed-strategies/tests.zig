const std = @import("std");
const f = @import("fixtures");
const r = @import("reader");
const t = std.testing;
const Text = []const u8;

const Header = struct { revision: u32 };
const Finding = struct { line: u32, message: Text };
const Code = enum { @"12", @"34", @"56" };
const Evidence = union(enum) {
    labels: struct { payload: []const Text },
    codes: struct { payload: []const Code },
};
const Report = struct { header: Header, findings: []const Finding, evidence: Evidence };

const Region = struct {
    bytes: [8192]u8 align(8) = undefined,
    committed: usize = 0,
    capacity: usize = 8192,
};

// The parent can fill its inline fields now. A variable list first needs a
// contiguous run. Its children see their destinations only in construction.
fn immediate(comptime T: type, comptime destination: bool) bool {
    const caps = r.Codec(T).caps;
    return destination and !caps.lists and !caps.tags;
}

const FieldTrace = struct {
    source: r.Range = undefined,
    jump: ?r.Range = null,
    early_numbers: usize = 0,
    late_numbers: usize = 0,
};

const Trace = struct {
    ops: r.Trace = .{},
    fields: [3]FieldTrace = @splat(.{}),
    order: [3]usize = undefined,
    failure: ?struct { offset: usize, field: Text, index: ?usize, child: ?Text } = null,
    sealed_bytes: usize = 0,
    sealed_cells: usize = 0,
    peak: usize = 0,
    growths: usize = 0,
    sibling: ?Text = null,
};

const Phase = enum { capture, replay };

// Fixture framing [report, text] gives us a following sibling that needs
// its own pair of facts and a real interval in the same permanent pool.
fn walk(comptime T: type, comptime early: bool, comptime phase: Phase, root: *T, input: Text, a: *r.Call, tr: *Trace) !void {
    const fields = @typeInfo(T).@"struct";
    var c = r.Cursor{ .input = input };
    try c.need('[');
    try c.need('{');
    var seen: [3]bool = @splat(false);
    var n: usize = 0;
    loop: while (try c.more('}', n == 0)) : (n += 1) {
        var buf: [96]u8 = undefined;
        const key = try c.key(&buf);
        inline for (fields.field_names, fields.field_types, 0..) |name, Child, i| {
            if (std.mem.eql(u8, name, key)) {
                if (seen[i]) return error.Duplicate;
                seen[i] = true;
                const field = &tr.fields[i];
                const start = c.at;
                const before = tr.ops.numbers;
                const dest = &@field(root.*, name);
                const ready = comptime early and immediate(Child, true);
                const text = comptime r.Codec(Child).caps.text;
                errdefer tr.failure = .{ .field = name, .offset = c.at, .index = tr.ops.last_index, .child = tr.ops.bad_field };
                if (phase == .capture) {
                    tr.order[n] = i;
                    if (ready) {
                        try a.work.ensure(if (text) 2 else 1);
                        const begin = a.written;
                        try a.fill(Child, &c, dest, .direct);
                        try a.work.put(c.at - start);
                        if (text) try a.work.put(a.written - begin);
                    } else try a.capture(Child, &c);
                    field.source = .{ .start = start, .end = c.at };
                    field.early_numbers = tr.ops.numbers - before;
                } else {
                    if (ready) {
                        const extent = try a.work.take();
                        if (extent > input.len - c.at) return error.BadExtent;
                        c.at += extent;
                        field.jump = .{ .start = start, .end = c.at };
                        if (text) {
                            const bytes = try a.work.take();
                            if (bytes > a.written - a.bound) return error.BadExtent;
                            a.bound += bytes;
                        }
                    } else try a.fill(Child, &c, dest, .replay);
                    field.late_numbers = tr.ops.numbers - before;
                }
                continue :loop;
            }
        }
        return error.UnknownField;
    }
    if (n != fields.field_names.len) return error.MissingField;
    try c.need(',');
    if (phase == .capture) {
        try a.capture(Text, &c);
    } else {
        var next: Text = undefined;
        try a.fill(Text, &c, &next, .replay);
        tr.sibling = next;
    }
    try c.need(']');
    try c.finish();
}

fn decode(comptime T: type, comptime early: bool, input: Text, region: *Region, work: *r.Work, tr: *Trace) !T {
    tr.* = .{};
    defer work.reset();
    var value: T = undefined;
    var a = r.Call{ .work = work, .tail = region.bytes[region.committed..region.capacity], .tr = &tr.ops };
    try walk(T, early, .capture, &value, input, &a, tr);
    try a.seal();
    tr.sealed_bytes = a.written;
    tr.sealed_cells = work.left;
    tr.peak = work.peak;
    tr.growths = work.growths;
    const writes = tr.ops.writes;
    const probes = tr.ops.probes;
    try walk(T, early, .replay, &value, input, &a, tr);
    try a.finish();
    if (writes != tr.ops.writes or probes != tr.ops.probes) return error.RepeatedWork;
    region.committed += a.used;
    return value;
}

fn checkText(base: usize, offset: *usize, s: Text) !void {
    try t.expectEqual(base + offset.*, @intFromPtr(s.ptr));
    offset.* += s.len;
}

fn checkRun(comptime E: type, base: usize, offset: *usize, run: []const E) !void {
    if (run.len == 0) return;
    while ((base + offset.*) % @alignOf(E) != 0) offset.* += 1;
    try t.expectEqual(base + offset.*, @intFromPtr(run.ptr));
    offset.* += run.len * @sizeOf(E);
}

fn checkReport(result: Report, region: *Region, start: usize, tr: Trace) !void {
    const header = tr.fields[0];
    try t.expectEqual(1, header.early_numbers);
    try t.expectEqual(0, header.late_numbers);
    try t.expectEqual(header.source, header.jump.?);
    try t.expectEqual(0, tr.fields[1].early_numbers);
    try t.expectEqual(result.findings.len, tr.fields[1].late_numbers);
    const labels: []const Text = if (result.evidence == .labels) result.evidence.labels.payload else &.{};
    const retained = labels.len + result.findings.len + 1;
    try t.expectEqual(retained, tr.ops.writes);
    try t.expectEqual(retained, tr.ops.bindings);
    try t.expectEqual(4 + 2 * retained, tr.sealed_cells); // header extent, two lists, ordinal
    try t.expectEqual(@as(usize, if (result.evidence == .codes) result.evidence.codes.payload.len else 0), tr.ops.enums);
    const base = @intFromPtr(&region.bytes) + start;
    var pos: usize = 0;
    for (tr.order) |i| switch (i) {
        1 => for (result.findings) |v| try checkText(base, &pos, v.message),
        2 => for (labels) |label| try checkText(base, &pos, label),
        else => {},
    };
    try checkText(base, &pos, tr.sibling.?);
    try t.expectEqualStrings("Z", tr.sibling.?);
    try t.expectEqual(tr.sealed_bytes, pos);
    for (tr.order) |i| switch (i) {
        1 => try checkRun(Finding, base, &pos, result.findings),
        2 => switch (result.evidence) {
            .labels => try checkRun(Text, base, &pos, labels),
            .codes => |v| try checkRun(Code, base, &pos, v.payload),
        },
        else => {},
    };
    try t.expectEqual(start + pos, region.committed);
}

test "six field orders, both tags and tag positions, two workspaces, shared text and native rows" {
    var coverage: [2][2][6]bool = @splat(@splat(@splat(false)));
    for (0..192) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const value = try f.generate(Report, arena.allocator(), .{ .seed = seed, .max_array_length = 4, .escapes = true });
        var writer = std.Io.Writer.Allocating.init(arena.allocator());
        try writer.writer.writeByte('[');
        try f.render(value, &writer.writer, .{ .seed = seed + 45, .unicode_escapes = seed % 2 == 0 });
        try writer.writer.writeAll(",\"Z\"]");
        const input = writer.written();
        var fixed_result: Report = undefined;
        var fixed_region = Region{ .committed = seed % 8 };
        var growing_region = Region{ .committed = seed % 8 };
        for ([_]bool{ true, false }) |fixed| {
            var cells: [32]usize = undefined;
            var w = r.Work{ .allocator = t.allocator, .fixed = if (fixed) &cells else null };
            defer w.deinit();
            const region = if (fixed) &fixed_region else &growing_region;
            var tr: Trace = .{};
            const got = try decode(Report, true, input, region, &w, &tr);
            try checkReport(got, region, seed % 8, tr);
            try t.expectEqualDeep(value, got);
            try t.expectEqual(!fixed, tr.growths != 0);
            if (tr.ops.last_probe) |p| try t.expectEqual(tr.fields[2].source, p);
            const rank = tr.order[0] * 2 + @as(usize, @intFromBool(tr.order[1] > tr.order[2]));
            coverage[@intFromBool(value.evidence == .codes)][tr.ops.probes][rank] = true;
            @memset(&cells, 0);
            @memset(w.list.items, 0);
            if (fixed) {
                fixed_result = got;
            } else {
                try t.expectEqual(fixed_region.committed, growing_region.committed);
                @memset(input, 0xa5);
                try t.expectEqualDeep(value, got);
                try t.expectEqualDeep(value, fixed_result);
            }
        }
    }
    for (coverage) |arm| for (arm) |row| for (row) |ok| try t.expect(ok);
}

const good =
    \\[{"header":{"revision":12},"evidence":{"payload":["12","34"],"type":"labels"},"findings":[{"line":1,"message":"a"},{"message":"b","line":2}]},"Z"]
;
const bad =
    \\[{"header":{"revision":87},"evidence":{"payload":["dirty"],"type":"labels"},"findings":[{"line":1,"message":"a"},{"line":2,"message":"b"},{"message":"c","line":4294967296}]},"Z"]
;

test "only the root commits, including after a late finding rejects a number" {
    for ([_]bool{ true, false }) |fixed| {
        var cells: [32]usize = undefined;
        var w = r.Work{ .fixed = if (fixed) &cells else null, .allocator = t.allocator };
        defer w.deinit();
        var region = Region{};
        var tr: Trace = .{};
        const old = try decode(Report, true, good, &region, &w, &tr);
        try checkReport(old, &region, 0, tr);
        const end = region.committed;
        try t.expectError(error.Overflow, decode(Report, true, bad, &region, &w, &tr));
        try t.expectEqual(tr.fields[0].source, tr.fields[0].jump.?);
        try t.expectEqual(1, tr.fields[0].early_numbers);
        try t.expectEqual(4, tr.ops.numbers);
        try t.expectEqualStrings("findings", tr.failure.?.field);
        try t.expectEqualStrings("line", tr.failure.?.child.?);
        try t.expectEqual(2, tr.failure.?.index.?);
        try t.expectEqual(std.mem.find(u8, bad, "4294967296").?, tr.failure.?.offset);
        try t.expectEqualStrings("dirtyabcZ", region.bytes[end..][0..tr.sealed_bytes]);
        try t.expectEqual(end, region.committed);
        try t.expectEqual(0, w.left + w.pending + w.read);
        const again = try decode(Report, true, good, &region, &w, &tr);
        try checkReport(again, &region, end, tr);
        try t.expectEqualDeep(old, again);
        try t.expectEqualStrings("12", old.evidence.labels.payload[0]);
        try t.expectEqualStrings("b", old.findings[1].message);
    }
}

test "direct header versus deferred header costs one extent and saves replay of the record" {
    var w = r.Work{ .allocator = t.allocator };
    defer w.deinit();
    var a = Region{};
    var b = Region{};
    var fast: Trace = .{};
    var control: Trace = .{};
    const first = try decode(Report, true, good, &a, &w, &fast);
    const later = try decode(Report, false, good, &b, &w, &control);
    try t.expectEqualDeep(first, later);
    try t.expectEqual(a.committed, b.committed);
    try t.expectEqual(control.sealed_cells + 1, fast.sealed_cells);
    try t.expectEqual(1, fast.fields[0].early_numbers);
    try t.expectEqual(0, fast.fields[0].late_numbers);
    try t.expectEqual(0, control.fields[0].early_numbers);
    try t.expectEqual(1, control.fields[0].late_numbers);
    try t.expectEqual(null, control.fields[0].jump);
    const jump = fast.fields[0].jump.?;
    try t.expectEqualStrings("{\"revision\":12}", good[jump.start..jump.end]);
    try t.expectEqualStrings("1234abZ", a.bytes[0..fast.sealed_bytes]);
}

test "fixed rows, delayed header destinations and an ordinary record" {
    const Fixed = struct { header: Header, findings: [2]Finding, evidence: Evidence };
    const Moved = struct { header: []const Header, findings: []const Finding, evidence: struct { payload: []const Text } };
    try t.expect(comptime immediate(Header, true));
    try t.expect(!comptime immediate(Header, false));
    var w = r.Work{ .allocator = t.allocator };
    defer w.deinit();
    var region = Region{};
    var tr: Trace = .{};
    const fixed = try decode(Fixed, true, good, &region, &w, &tr);
    try t.expectEqual(2, tr.fields[1].early_numbers);
    try t.expectEqual(0, tr.fields[1].late_numbers);
    try t.expectEqual(tr.fields[1].source, tr.fields[1].jump.?);
    try t.expectEqual(1, tr.ops.claims); // label descriptors only
    try t.expectEqual(3, tr.ops.bindings); // labels and following sibling
    try t.expectEqualStrings("a", fixed.findings[0].message);
    try t.expectEqual(@intFromPtr(&region.bytes) + 4, @intFromPtr(fixed.findings[0].message.ptr));
    try t.expectEqualStrings("Z", tr.sibling.?);
    const moved = try decode(Moved, true,
        \\[{"header":[{"revision":12}],"evidence":{"payload":["12","34"]},"findings":[{"message":"ab","line":1}]},"Z"]
    , &region, &w, &tr);
    try t.expectEqual(0, tr.fields[0].early_numbers);
    try t.expectEqual(1, tr.fields[0].late_numbers);
    try t.expectEqual(null, tr.fields[0].jump);
    try t.expectEqual(12, moved.header[0].revision);
    try t.expectEqual(0, tr.ops.probes);
    try t.expectEqualStrings("34", moved.evidence.payload[1]);
    try t.expectEqualStrings("ab", moved.findings[0].message);
    try t.expectEqualStrings("Z", tr.sibling.?);
}

test "a nested exception searches only its own object and resumes in the same row" {
    const Row = struct { line: u32, message: Text, detail: Evidence };
    const Nested = struct { header: Header, findings: []const Row, evidence: Evidence };
    const head = "[{\"header\":{\"revision\":2},\"findings\":[{\"detail\":";
    const child = "{\"payload\":[\"12\"],\"type\":\"codes\"}";
    const rest = ",\"message\":\"M\",\"line\":3}],\"evidence\":{\"type\":\"labels\",\"payload\":[\"34\"]}},\"Z\"]";
    var w = r.Work{ .allocator = t.allocator };
    defer w.deinit();
    var region = Region{};
    var tr: Trace = .{};
    const got = try decode(Nested, true, head ++ child ++ rest, &region, &w, &tr);
    try t.expectEqual(1, tr.ops.probes);
    try t.expectEqual(r.Range{ .start = head.len, .end = head.len + child.len }, tr.ops.last_probe.?);
    try t.expectEqualStrings("M34Z", region.bytes[0..tr.sealed_bytes]);
    try t.expectEqual(1, tr.fields[0].early_numbers);
    try t.expectEqual(1, tr.fields[1].late_numbers);
    try t.expectEqual(3, got.findings[0].line);
    try t.expectEqual(Code.@"12", got.findings[0].detail.codes.payload[0]);
    try t.expectEqualStrings("34", got.evidence.labels.payload[0]);
}

test "reserve facts before delivery, distinguish result exhaustion and reject bad enum escapes on replay" {
    var cells: [5]usize = undefined;
    var w = r.Work{ .fixed = &cells, .allocator = t.allocator };
    defer w.deinit();
    var region = Region{};
    @memset(&region.bytes, 0xcc);
    var tr: Trace = .{};
    try t.expectError(error.PlanFull, decode(Report, true, good, &region, &w, &tr));
    try t.expectEqual(0xcc, region.bytes[0]);
    try t.expectEqual(1, tr.ops.numbers);
    try t.expectEqual(0, w.left + w.pending + w.read);
    w.fixed = null;
    region.capacity = 1;
    try t.expectError(error.DestinationFull, decode(Report, true, good, &region, &w, &tr));
    region.capacity = region.bytes.len;
    try t.expectError(error.SyntaxError, decode(Report, true,
        \\[{"header":{"revision":1},"evidence":{"payload":["\uDC00"],"type":"codes"},"findings":[]},"Z"]
    , &region, &w, &tr));
    try t.expectEqual(1, tr.ops.enums);
    try t.expectEqual(1, tr.sealed_bytes);
    try t.expectEqual(0, region.committed);
}
