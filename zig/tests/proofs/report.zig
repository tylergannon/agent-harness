//! Two separate report fixtures. One stops at seal, the other starts with
//! hand-authored bytes and counts. Neither feeds an answer to the other.
const std = @import("std");
const t = std.testing;
const s = @import("workspace.zig");
const v = @import("visit.zig");
const Rows = @import("layout.zig").Rows;
const Codec = @import("../../src/root.zig").Codec;
const Text = []const u8;
const Finding = struct { line: u32, message: Text };
const Note = struct { message: Text };
const Code = enum { @"12", @"34", @"56" };
const TaggedReport = struct {
    title: Text,
    revision: u32,
    findings: []const Finding,
    recommendations: []const Finding,
    note: union(enum) { info: Note, warning: Note },
    evidence: union(enum) { labels: struct { payload: []const Text }, codes: struct { payload: []const Code } },
};
const prefix =
    \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"\u0063d","type":"warning"},"evidence":{"payload":["12","34"],"type":"
;
const title =
    \\"title":"gh",
;
const findings =
    \\"findings":[{"message":"ef","line":8}],
;
fn wire(comptime labels: bool, comptime reorder: bool) Text {
    return prefix ++ (if (labels) "labels" else "codes") ++ "\"}," ++ (if (reorder) title ++ findings else findings ++ title) ++ "\"revision\":1}";
}
const Case = struct {
    labels: bool,
    reorder: bool,
    input: Text,
    pool: Text,
    cells: Text,
    used: usize,
    fn example(comptime labels: bool, comptime reorder: bool) Case {
        const last = if (reorder) [_]u8{ 4, 2, 1, 4, 2 } else [_]u8{ 1, 4, 2, 4, 2 };
        const mid = if (labels) [_]u8{ 0, 2, 4, 2, 4, 2 } else [_]u8{ 1, 2 };
        return .{
            .labels = labels,
            .reorder = reorder,
            .input = wire(labels, reorder),
            .pool = (if (labels) "abcd1234" else "abcd") ++ (if (reorder) "ghef" else "efgh"),
            .cells = &([_]u8{ 1, 4, 2, 1, 9, 2 } ++ mid ++ last),
            .used = if (labels) 96 else 58,
        };
    }
    fn totals(a: Case) [3]usize {
        return if (a.labels) .{ 2, 2, 0 } else .{ 2, 0, 2 };
    }
    fn encode(a: Case, out: []u8, compact: bool) Text {
        // Every expected value fits in the low byte, at even and odd slots.
        @memset(out, 0);
        var pos: usize = 0;
        for (a.cells, 0..) |value, i| {
            out[pos] = value;
            pos += if (!compact) @as(usize, 8) else if (i == 3 or i == 6) @as(usize, 1) else 2;
        }
        return out[0..pos];
    }
    fn peak(a: Case, mode: usize) usize {
        const table = [2][2][3]usize{ .{ .{ 104, 24, 24 }, .{ 112, 25, 26 } }, .{ .{ 136, 32, 32 }, .{ 144, 33, 34 } } };
        return table[@intFromBool(a.labels)][@intFromBool(a.reorder)][mode];
    }
};
const cases = [_]Case{ Case.example(true, false), Case.example(false, false), Case.example(true, true), Case.example(false, true) };
const widths = [_]s.Widths{ .{}, s.Widths.packedFor(209, 200), s.Widths.packedFor(209, 512) };

fn inspect(a: Case, trace: v.Trace, base: usize, producer: bool, compact: bool) !void {
    var n: usize = 0;
    var tags: usize = 0;
    var claims: usize = 0;
    const delta: usize = @intFromBool(!a.labels);
    const tail = if (a.reorder) [_]usize{ 152 - delta, 180 - delta } else [_]usize{ 167 - delta, 191 - delta };
    const opens = [_]usize{ 40, 65, 116, 121, tail[0], tail[1] };
    // Verify the physical byte addresses independently of the values.
    // Each open owns exactly one later patch. The other events are in
    // encounter order even when the two final fields trade places.
    var next: usize = 0;
    var pending: ?usize = null;
    var owner: usize = 0;
    for (trace.events[0..trace.n]) |e| {
        if (e.kind == .patch) {
            try t.expectEqual(owner, e.source);
            try t.expectEqual(pending.?, e.slot);
            pending = null;
            continue;
        }
        if (e.kind == .claim) continue;
        const is_tag = e.source == 54 or e.source == 104;
        const single: usize = if (!compact) 8 else if (is_tag) @as(usize, 1) else 2;
        const span = if (e.kind == .pair or e.kind == .bind) 2 * single else single;
        try t.expectEqual(next, e.slot);
        try t.expectEqual(span, e.width);
        if (e.kind == .open) {
            try t.expectEqual(null, pending);
            pending = next;
            owner = e.source;
        }
        next += span;
    }
    try t.expectEqual(null, pending);
    try t.expectEqual(if (compact) 2 * a.cells.len - 2 else 8 * a.cells.len, next);
    for (trace.events[0..trace.n]) |e| switch (e.kind) {
        .pair, .bind => {
            try t.expect(if (producer) e.kind == .pair else e.kind == .bind);
            try t.expectEqual(opens[if (!a.labels and n >= 2) n + 2 else n], e.source);
            try t.expectEqual(base + 2 * n, e.address);
            try t.expectEqual(2, e.value);
            if (n == 0 or n == a.pool.len / 2 - 1 - @as(usize, @intFromBool(!a.reorder))) {
                try t.expectEqual(3, e.depth);
                try t.expectEqualStrings(if (n == 0) "recommendations" else "findings", e.path[0].field);
                try t.expectEqual(0, e.path[1].index);
                try t.expectEqualStrings("message", e.path[2].field);
            } else if (n == 1) {
                try t.expectEqualStrings("note", e.path[0].field);
                try t.expectEqualStrings("message", e.path[1].field);
            } else if (a.labels and (n == 2 or n == 3)) {
                try t.expectEqualStrings("evidence", e.path[0].field);
                try t.expectEqualStrings("payload", e.path[1].field);
                try t.expectEqual(n - 2, e.path[2].index);
            } else try t.expectEqualStrings("title", e.path[0].field);
            n += 1;
        },
        .tag, .patch => if (e.source == 54 or e.source == 104) {
            try t.expectEqual(if (tags == 0) @as(usize, 54) else 104, e.source);
            try t.expectEqual(if (tags == 0) @as(usize, 1) else delta, e.value);
            tags += 1;
        },
        .claim => {
            const relative = if (a.labels) [_]usize{ 16, 64, 40 } else [_]usize{ 8, 56, 32 };
            try t.expectEqual(base + relative[claims], e.address);
            claims += 1;
        },
        else => {},
    };
    try t.expectEqual(2, tags);
    try t.expectEqual(a.pool.len / 2, n);
    try t.expectEqual(if (producer) @as(usize, 0) else 3, claims);
}

test "producer only: full golden vectors and every shorter strict scratch size" {
    var buf: [144]u8 = undefined;
    var expected: [144]u8 = undefined;
    var pool: [12]u8 = undefined;
    var events: [32]v.Event = undefined;
    for (cases) |a| for (widths, 0..) |w, mode| {
        try t.expectEqual(if (a.labels) @as(usize, 209) else 208, a.input.len);
        const need = a.peak(mode);
        const golden = a.encode(&expected, mode != 0);
        for (0..need + 1) |n| {
            @memset(&buf, 0xa5);
            @memset(&pool, 0xcc);
            var work = s.Work.fixed(buf[0..n], w);
            var p = v.Visit(TaggedReport, .capture).producer(&work, pool[0..a.pool.len]);
            var trace: v.Trace = .{ .events = &events };
            p.trace = &trace;
            if (n < need) {
                try t.expectError(error.PlanFull, p.capture(a.input));
                try t.expectEqual(.dead, work.phase);
                try t.expectEqual(0xa5, buf[n]);
            } else {
                const sealed = try p.capture(a.input);
                try t.expectEqualSlices(u8, golden, sealed);
                try t.expectEqualStrings(a.pool, pool[0..p.sink.used]);
                try t.expectEqual(a.pool.len, p.sink.copied + p.sink.unescaped);
                try t.expectEqual(1, p.sink.unescaped);
                try t.expectEqual(need, work.peak);
                try t.expectEqual(1, p.probes);
                try t.expectEqual(0, work.depth);
                try t.expectEqualSlices(usize, &a.totals(), &p.rows.totals);
                try inspect(a, trace, @intFromPtr(&pool), true, mode != 0);
            }
        }
    };
}
test "growth with last count open never relocates text" {
    for (cases[2..]) |a| {
        var store: [12]u8 = undefined;
        const limit = a.peak(0);
        var work = s.Work.growing(t.allocator, limit, .{});
        defer work.deinit();
        try work.ensure(limit - 8);
        var p = v.Visit(TaggedReport, .capture).producer(&work, &store);
        var expected: [144]u8 = undefined;
        try t.expectEqualSlices(u8, a.encode(&expected, false), try p.capture(a.input));
        try t.expectEqual(2, work.migrations);
        try t.expectEqual(limit - 16, work.copied);
        try t.expectEqualStrings(a.pool, store[0..p.sink.used]);
    }
}
test "consumer only: independent bytes, destinations, values and retained lifetimes" {
    for (cases) |a| for (widths, 0..) |w, mode| {
        var result: [104]u8 align(8) = @splat(0xcd);
        var source: [209]u8 = undefined;
        @memcpy(source[0..a.input.len], a.input);
        var scratch: [144]u8 = undefined;
        const golden = a.encode(&scratch, mode != 0);
        const pool = result[0..a.pool.len];
        @memcpy(pool, a.pool);
        var rows: Rows(TaggedReport) = .{ .totals = a.totals() };
        try t.expectError(error.DestinationFull, rows.place(result[0 .. a.used - 1], pool.len));
        try rows.place(result[0..a.used], pool.len);
        try t.expectEqual(a.used, rows.used);
        var r = v.Visit(TaggedReport, .replay).consumer(golden, pool, w, rows);
        var events: [32]v.Event = undefined;
        var trace: v.Trace = .{ .events = &events };
        r.trace = &trace;
        const value = try r.replay(source[0..a.input.len]);
        @memset(&source, 0xee);
        @memset(&scratch, 0xff);
        try t.expectEqual(0, r.probes);
        try t.expectEqual(3, r.claims);
        try inspect(a, trace, @intFromPtr(&result), false, mode != 0);
        try t.expectEqualStrings(a.pool, pool);
        try t.expectEqual(0xcd, result[a.used]);
        try t.expectEqual(1, value.revision);
        try t.expectEqualStrings("gh", value.title);
        try t.expectEqualStrings("cd", value.note.warning.message);
        try t.expectEqual(1, value.recommendations.len);
        try t.expectEqual(1, value.findings.len);
        try t.expectEqual(7, value.recommendations[0].line);
        try t.expectEqual(8, value.findings[0].line);
        try t.expectEqualStrings("ab", value.recommendations[0].message);
        try t.expectEqualStrings("ef", value.findings[0].message);
        if (a.labels) {
            const labels = value.evidence.labels.payload;
            try t.expectEqual(2, labels.len);
            try t.expectEqualStrings("12", labels[0]);
            try t.expectEqualStrings("34", labels[1]);
        } else try t.expectEqualSlices(Code, &.{ .@"12", .@"34" }, value.evidence.codes.payload);
        var data: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&data);
        try Codec(TaggedReport).encode(&out, value);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const control = try Codec(TaggedReport).decode(arena.allocator(), a.input, null);
        var other: [256]u8 = undefined;
        var canonical = std.Io.Writer.fixed(&other);
        try Codec(TaggedReport).encode(&canonical, control);
        try t.expectEqualStrings(canonical.buffered(), out.buffered());
    };
}
