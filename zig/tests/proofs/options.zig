//! Optional representations and kernels. None change the reference schedule.
const std = @import("std");
const t = std.testing;
const s = @import("workspace.zig");
const Cursor = @import("../../src/cursor.zig");
const number = @import("../../src/number.zig");
const Text = []const u8;

const Lengths = struct {
    q: usize,
    d: usize,
    fn save(self: Lengths, w: *s.Work) !void {
        if (self.q < 2 or self.d > self.q - 2) return error.Invariant;
        if (self.d > 127) return error.SizeOverflow;
        const extended = self.q != self.d + 2;
        if (extended) try s.Width.short.check(self.q);
        try w.ensure(if (extended) 3 else 1);
        try w.append(.byte, self.d | if (extended) @as(usize, 128) else 0);
        if (extended) try w.append(.short, self.q);
    }
    fn load(r: *s.Reader) !Lengths {
        const first = try r.take(.byte);
        const d = first & 127;
        const q = if (first < 128) d + 2 else try r.take(.short);
        if (q < d + 2) return error.Invariant;
        return .{ .q = q, .d = d };
    }
};
test "flagged plain length and escaped extension spend one value bit" {
    var buf: [8]u8 = undefined;
    var w = s.Work.fixed(&buf, .{});
    const cases = [_]Lengths{ .{ .q = 2, .d = 0 }, .{ .q = 4, .d = 2 }, .{ .q = 9, .d = 2 }, .{ .q = 129, .d = 127 } };
    for (cases) |v| try v.save(&w);
    try t.expectError(error.SizeOverflow, (Lengths{ .q = 130, .d = 128 }).save(&w));
    try t.expectEqual(6, w.left);
    var r: s.Reader = .{ .bytes = try w.seal() };
    for (cases) |v| try t.expectEqual(v, try Lengths.load(&r));
}
const Choices = struct {
    bytes: []u8,
    len: usize = 0,
    fn push(self: *Choices, n: u2) !void {
        const k = self.len / 4;
        if (k >= self.bytes.len) return error.PlanFull;
        if (self.len % 4 == 0) self.bytes[k] = 0;
        self.bytes[k] |= @as(u8, n) << @intCast(2 * (self.len % 4));
        self.len += 1;
    }
    fn at(self: Choices, i: usize) !u2 {
        if (i >= self.len) return error.Invariant;
        return @truncate(self.bytes[i / 4] >> @intCast(2 * (i % 4)));
    }
};
test "one thousand four-way ordinals occupy 250 payload bytes" {
    var buf: [250]u8 = undefined;
    var bits: Choices = .{ .bytes = &buf };
    for (0..1000) |i| try bits.push(@truncate(i * 3));
    try t.expectError(error.PlanFull, bits.push(0));
    for (0..1000) |i| try t.expectEqual(@as(u2, @truncate(i * 3)), try bits.at(i));
}

// Staging knows only descriptors. On overflow hand the prefix and first
// unconsumed index to the caller. Body addresses survive both paths.
fn stage(window: []Text, items: []const Text, dest: []Text) !usize {
    if (items.len > dest.len) return error.DestinationFull;
    var next: usize = 0;
    while (next < items.len and next < window.len) : (next += 1) window[next] = items[next];
    @memcpy(dest[0..next], window[0..next]);
    @memcpy(dest[next..items.len], items[next..]);
    return next;
}
test "descriptor window preserves the first overflow item and stable addresses" {
    var pool = "abcdef".*;
    const items = [_]Text{ pool[0..2], pool[2..2], pool[2..4], pool[4..6] };
    var window: [5]Text = undefined;
    var result: [4]Text = undefined;
    for (0..6) |n| {
        try t.expectEqual(@min(n, items.len), try stage(window[0..n], &items, &result));
        @memset(&window, "poison");
        for (result, items) |a, b| try t.expect(a.ptr == b.ptr and a.len == b.len);
    }
}

// A flat list may recover its extent by subtracting two cursors. No
// descendant can claim this class between these appends.
fn flat(c: *Cursor, pool: []u32, next: *usize) ![]u32 {
    const start = next.*;
    try c.need('[');
    while (try c.more(next.* == start, ']')) {
        if (next.* >= pool.len) return error.DestinationFull;
        pool[next.*] = try number.integer(u32, c);
        next.* += 1;
    }
    return pool[start..next.*];
}
test "count omission only for exclusive consecutive appends" {
    var pool: [3]u32 = undefined;
    var next: usize = 0;
    var c: Cursor = .{ .input = "[7,8],[],[9]" };
    const a = try flat(&c, &pool, &next);
    try c.need(',');
    try t.expectEqual(0, (try flat(&c, &pool, &next)).len);
    try c.need(',');
    const b = try flat(&c, &pool, &next);
    try c.finish();
    try t.expectEqualSlices(u32, &.{ 7, 8 }, a);
    try t.expectEqualSlices(u32, &.{9}, b);
}

// Only an exactly representable integer is shared by u64 and f64. Leave
// every byte of the first undecided token for the selected typed reader.
fn prefix(c: *Cursor, values: []u64, negative_zero: []bool) !usize {
    var n: usize = 0;
    while (n < values.len and n < negative_zero.len) {
        var copy = c.*;
        const neg = copy.peek() == '-';
        const v = number.integer(u64, &copy) catch break;
        if (v > 1 << 53) break;
        values[n] = v;
        negative_zero[n] = neg and v == 0;
        n += 1;
        c.pos = copy.pos;
        if (!c.take(',')) break;
        c.ws();
    }
    return n;
}
test "exact shared numeric prefix stops before loss and retains minus zero" {
    var values: [4]u64 = undefined;
    var signs: [4]bool = undefined;
    for ([_]Text{ "9007199254740993", "1e0", "1.25" }) |tail| {
        var buf: [64]u8 = undefined;
        const wire = try std.fmt.bufPrint(&buf, "-0, 42, {s}", .{tail});
        var c: Cursor = .{ .input = wire };
        try t.expectEqual(2, try prefix(&c, &values, &signs));
        try t.expect(signs[0] and values[0] == 0 and !signs[1] and values[1] == 42);
        try t.expectEqualStrings(tail, wire[c.pos..]);
    }
}

// Extent kernel only. The scalar Unicode validator still owns meaning.
fn closing(body: Text) ?usize {
    const V = @Vector(16, u8);
    var odd = false;
    var pos: usize = 0;
    while (body.len - pos >= 16) : (pos += 16) {
        const block: V = body[pos..][0..16].*;
        const quotes: u16 = @bitCast(block == @as(V, @splat('"')));
        const slashes: u16 = @bitCast(block == @as(V, @splat('\\')));
        if (quotes == 0 and slashes == 0) {
            odd = false;
            continue;
        }
        for (0..16) |j| {
            const bit = @as(u16, 1) << @intCast(j);
            if (quotes & bit != 0 and !odd) return pos + j;
            odd = slashes & bit != 0 and !odd;
        }
    }
    while (pos < body.len) : (pos += 1) {
        if (body[pos] == '"' and !odd) return pos;
        odd = body[pos] == '\\' and !odd;
    }
    return null;
}
test "vector quote mask carries backslash parity through unpadded final blocks" {
    var buf: [100]u8 = undefined;
    for (0..33) |start| for (0..34) |slashes| {
        @memset(&buf, 'x');
        @memset(buf[start..][0..slashes], '\\');
        const q = start + slashes;
        buf[q] = '"';
        buf[q + 2] = '"';
        try t.expectEqual(null, closing(buf[0..q]));
        try t.expectEqual(q + 2 * (slashes % 2), closing(buf[0 .. q + 3]).?);
    };
}
