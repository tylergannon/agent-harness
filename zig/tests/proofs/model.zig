//! An independent renderer knows the semantic lengths, order and choice
//! before writing anything. No decoder, reservation or width helper is used
//! to derive its expected prefix or high-water mark.
const std = @import("std");
const t = std.testing;
const s = @import("workspace.zig");
const Visit = @import("visit.zig").Visit;
const Cursor = @import("../../src/cursor.zig");
const Frozen = @import("text.zig").Frozen;
const Text = []const u8;
const Body = struct { xs: []const Text, tail: Text };
const Item = union(enum) { a: Body, b: Body };
const Model = struct {
    wire: [512]u8 = undefined,
    input: usize = 0,
    pool: [32]u8 = undefined,
    text: usize = 0,
    facts: [256]u8 = @splat(0),
    len: usize = 0,
    pending: usize = 0,
    peak: usize = 0,
    strings: usize = 0,
    items: usize = 0,
    fn emit(self: *Model, b: Text) void {
        @memcpy(self.wire[self.input..][0..b.len], b);
        self.input += b.len;
    }
    fn fact(self: *Model, n: u8, width: usize) void {
        self.facts[self.len] = n;
        self.len += width;
        self.peak = @max(self.peak, self.len + self.pending);
    }
    fn string(self: *Model, style: usize) void {
        const token = ([_]Text{ "\"\"", "\"a\"", "\"\\u0061\"", "\"b\"" })[style];
        self.emit(token);
        const d: u8 = @intFromBool(style != 0);
        self.fact(@intCast(token.len), 2);
        self.fact(d, 1);
        if (d != 0) self.pool[self.text] = if (style == 3) 'b' else 'a';
        self.text += d;
    }
    fn render(n: u8, seed: usize, omit: bool, offset: usize) Model {
        var m: Model = .{ .items = n };
        m.emit("[");
        m.pending = offset;
        m.fact(n, 2);
        var bits = seed;
        for (0..n) |i| {
            if (i != 0) m.emit(", ");
            const position = bits % 3;
            const count: u8 = @intCast((bits / 3) % 3);
            const k: u8 = @intCast((bits / 9) % 2);
            const reverse = bits / 18 % 2 != 0;
            bits /= 36;
            m.emit("{");
            if (position != 0) m.pending += offset;
            if (!omit or position != 0) m.fact(k, 1);
            for (0..3) |j| {
                if (j != 0) m.emit(",");
                if (j == position) {
                    m.emit(if (k == 0) "\"type\":\"a\"" else "\"t\\u0079pe\":\"b\"");
                    if (j != 0) m.pending -= offset;
                } else if ((j == @as(usize, @intFromBool(position == 0))) != reverse) {
                    m.emit("\"xs\":[");
                    m.pending += offset;
                    m.fact(count, 2);
                    for (0..count) |p| {
                        if (p != 0) m.emit(",");
                        m.string((p + i + seed) % 4);
                    }
                    m.strings += count;
                    m.emit("]");
                    m.pending -= offset;
                } else {
                    m.emit("\"tail\":");
                    m.string((seed + i + 1) % 4);
                }
            }
            m.emit("}");
        }
        m.emit("]");
        return m;
    }
};
test "independent mixed-width schedules with middle resolution, omissions, reuse and exact growth caps" {
    var cases: usize = 0;
    for ([_]usize{ 1, 2 }) |i| for ([_]bool{ true, false }) |omit| {
        var widths = s.Widths.packedFor(512, 256);
        widths.offset = if (i == 1) .byte else .short;
        widths.decoded = .byte;
        var buf: [256]u8 = undefined;
        var pool: [32]u8 = undefined;
        for (0..3) |n| {
            const permutations = ([_]usize{ 1, 36, 1296 })[n];
            for (0..permutations) |seed| {
                const m = Model.render(@intCast(n), seed, omit, i);
                const input = m.wire[0..m.input];
                var w = if (seed % 2 == 0) s.Work.fixed(buf[0..m.peak], widths) else s.Work.growing(t.allocator, m.peak, widths);
                defer w.deinit();
                var p = Visit([]const Item, .capture).producer(&w, &pool);
                p.omit_first = omit;
                try t.expectEqualSlices(u8, m.facts[0..m.len], try p.capture(input));
                try t.expectEqual(m.peak, w.peak);
                try t.expectEqualStrings(m.pool[0..m.text], pool[0..p.sink.used]);
                try t.expectEqualSlices(usize, &.{ m.items, m.strings }, &p.rows.totals);
                var short = s.Work.fixed(buf[0 .. m.peak - 1], widths);
                var interrupted = Visit([]const Item, .capture).producer(&short, &pool);
                interrupted.omit_first = omit;
                try t.expectError(error.PlanFull, interrupted.capture(input));
                try t.expectEqual(.dead, short.phase);
                cases += 1;
            }
        }
    };
    try t.expectEqual(5332, cases);
}

test "all truncations interrupt a real nested capture, then the same allocation is reusable" {
    const m = Model.render(2, 8 + 8 * 36, false, 1);
    var widths = s.Widths.packedFor(512, 256);
    widths.decoded = .byte;
    var w = s.Work.growing(t.allocator, 256, widths);
    defer w.deinit();
    var pool: [32]u8 = undefined;
    for (0..m.input) |end| {
        try w.reset();
        var p = Visit([]const Item, .capture).producer(&w, &pool);
        if (p.capture(m.wire[0..end])) |_| return error.AcceptedTruncation else |_| {}
        try t.expectEqual(.dead, w.phase);
        @memset(w.buf, 0xee);
        try w.reset();
        var next = Visit([]const Item, .capture).producer(&w, &pool);
        try t.expectEqualSlices(u8, &.{ 0, 0 }, try next.capture("[]"));
    }
}
test "equal-valued real loads and equal-length bindings can exchange owners despite matching ends" {
    const bytes = [_]u8{ 4, 2, 4, 2 };
    var pool = "aabb".*;
    var r: s.Reader = .{ .bytes = &bytes };
    var f: Frozen = .{ .pool = &pool };
    const w: s.Widths = .{ .quoted = .byte, .decoded = .byte };
    for (0..2) |i| {
        // Redirect the actual load and then, independently, the binding.
        const offset = 2 * (1 - i);
        r.pos = offset;
        var c: Cursor = .{ .input = "\"aa\"" };
        const slice = try f.bind(&c, &r, w);
        try t.expectEqual(2, slice.len);
        try t.expectEqual(offset + 1, r.last.?);
        try t.expect(r.last.? != i * 2 + 1);
    }
    r.pos = 0;
    for (0..2) |i| {
        f.pos = 2 * (1 - i);
        var c: Cursor = .{ .input = if (i == 0) "\"aa\"" else "\"bb\"" };
        const slice = try f.bind(&c, &r, w);
        try t.expectEqual(i * 2 + 1, r.last.?);
        try t.expect(slice.ptr != pool[i * 2 ..].ptr);
        try t.expectEqualStrings(if (i == 0) "bb" else "aa", slice);
    }
    try t.expectEqual(bytes.len, r.pos);
}
test "offset shifted during relocation cannot patch another valid hole" {
    var w = s.Work.growing(t.allocator, 64, .{});
    defer w.deinit();
    _ = try w.open(.wide);
    const second = try w.open(.wide);
    try w.pair(4, 2);
    try t.expectEqual(3, w.migrations);
    try t.expectEqual(8, w.buf[w.right]);
    w.buf[w.right] = 0;
    try t.expectError(error.Invariant, w.resolve(second, 9));
    try t.expectEqual(0, w.buf[0]);
    try t.expectEqual(2, w.depth);
    w.abort();
    try t.expectError(error.Invariant, w.pair(2, 0));
}
