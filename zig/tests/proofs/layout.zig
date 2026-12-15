//! Stable caller storage, independent of the workspace allocator.
const std = @import("std");
const s = @import("workspace.zig");
const Graph = @import("bounds.zig").Graph;
const t = std.testing;
pub const Error = s.Error || error{DestinationFull};
pub const Region = struct {
    storage: []u8,
    end: usize = 0,
    busy: bool = false,
    pub fn begin(r: *Region) Error!Lease {
        if (r.end > r.storage.len or r.busy) return error.Invariant;
        r.busy = true;
        return .{ .owner = r, .tail = r.storage[r.end..] };
    }
};
pub const Lease = struct {
    owner: *Region,
    tail: []u8,
    active: bool = true,
    pub fn release(self: *Lease) void {
        if (self.active) self.owner.busy = false;
        self.active = false;
    }
    pub fn commit(self: *Lease, n: usize) Error!void {
        if (!self.active or n > self.tail.len) return error.Invariant;
        self.owner.end = try s.add(self.owner.end, n);
        self.release();
    }
};
pub fn padding(address: usize, offset: usize, alignment: usize) !usize {
    const pos = try s.add(address, offset);
    return (alignment - pos % alignment) % alignment;
}
pub fn Rows(comptime Root: type) type {
    return Classes(Graph(Root).classes);
}
pub fn Classes(comptime types: []const type) type {
    const N = types.len;
    return struct {
        const Self = @This();
        pub const order = blk: {
            var ids: [N]usize = undefined;
            for (types, 0..) |E, i| {
                var j = i;
                while (j > 0 and @alignOf(types[ids[j - 1]]) < @alignOf(E)) : (j -= 1) ids[j] = ids[j - 1];
                ids[j] = i;
            }
            break :blk ids;
        };
        pub fn id(comptime E: type) usize {
            for (types, 0..) |T, i| if (E == T) return i;
            @compileError("missing element class");
        }
        totals: [N]usize = @splat(0),
        starts: [N]usize = @splat(0),
        next: [N]usize = @splat(0),
        storage: []u8 = &.{},
        used: usize = 0,
        placed: bool = false,
        pub fn count(self: *Self, comptime E: type, n: usize) Error!void {
            if (self.placed) return error.Invariant;
            const k = comptime id(E);
            self.totals[k] = try s.add(self.totals[k], n);
        }
        pub fn place(self: *Self, tail: []u8, text: usize) Error!void {
            if (self.placed) return error.Invariant;
            if (text > tail.len) return error.DestinationFull;
            var end = text;
            inline for (order) |k| {
                const E = types[k];
                const n = self.totals[k];
                if (n != 0 and @sizeOf(E) != 0) {
                    const pad = try padding(@intFromPtr(tail.ptr), end, @alignOf(E));
                    const start = try s.add(end, pad);
                    const size = try s.mul(n, @sizeOf(E));
                    end = try s.add(start, size);
                    if (end > tail.len) return error.DestinationFull;
                    self.starts[k] = start;
                }
            }
            self.storage = tail[0..end];
            self.used = end;
            self.placed = true;
        }
        pub fn claim(self: *Self, comptime E: type, n: usize) Error![]E {
            const k = comptime id(E);
            const j = self.next[k];
            if (!self.placed or j > self.totals[k] or n > self.totals[k] - j) return error.Invariant;
            self.next[k] += n;
            if (n == 0) return &.{};
            if (@sizeOf(E) == 0) {
                var run: []E = &.{};
                run.len = n;
                return run;
            }
            const base: [*]E = @ptrCast(@alignCast(self.storage.ptr + self.starts[k]));
            return base[j..][0..n];
        }
        pub fn finish(self: *const Self) Error!void {
            if (!self.placed or !std.mem.eql(usize, &self.next, &self.totals)) return error.Invariant;
        }
    };
}

test "actual tail residue determines exact capacity, ties keep discovery order" {
    var data: [80]u8 align(8) = @splat(0xaa);
    const T = struct { a: []u16, b: []f64, c: []u64, d: []u16 };
    try t.expectEqualSlices(usize, &.{ 1, 2, 0 }, &Rows(T).order);
    for (0..8) |residue| {
        var rows: Rows(T) = .{};
        try rows.count(u16, 2);
        try rows.count(u64, 1);
        try rows.count(f64, 1);
        const first = if (residue <= 5) @as(usize, 8) else 16;
        const end = first + 20;
        try t.expectError(error.DestinationFull, rows.place(data[residue .. end - 1], 3));
        try rows.place(data[residue..end], 3);
        const a = try rows.claim(f64, 1);
        try t.expectEqual(@intFromPtr(data[first..].ptr), @intFromPtr(a.ptr));
        try t.expectError(error.Invariant, rows.finish());
        _ = try rows.claim(u64, 1);
        _ = try rows.claim(u16, 2);
        try rows.finish();
        try t.expectEqual(end - residue, rows.used);
    }
}
test "zero-byte classes, no alignment for empty runs, checked totals and addresses" {
    const Empty = struct {};
    var rows: Classes(&.{ u64, Empty }) = .{};
    try rows.count(Empty, 4);
    try rows.place(&.{}, 0);
    try t.expectEqual(4, (try rows.claim(Empty, 4)).len);
    try t.expectEqual(0, (try rows.claim(u64, 0)).len);
    try t.expectError(error.Invariant, rows.claim(Empty, 1));
    try rows.finish();
    const max = std.math.maxInt(usize);
    try t.expectError(error.SizeOverflow, padding(max, 1, 8));
    var large: Rows([]u64) = .{};
    try large.count(u64, max);
    try t.expectError(error.SizeOverflow, large.count(u64, 1));
    try t.expectError(error.SizeOverflow, large.place(&.{}, 0));
}
test "claim siblings before a same-class descendant, independent of recursion policy" {
    const Node = struct { children: []const @This(), id: u32 };
    var data: [3 * @sizeOf(Node)]u8 align(@alignOf(Node)) = undefined;
    var rows: Classes(&.{Node}) = .{};
    try rows.count(Node, 3);
    try rows.place(&data, 0);
    const ab = try rows.claim(Node, 2);
    const c = try rows.claim(Node, 1);
    c[0] = .{ .id = 3, .children = &.{} };
    ab[0] = .{ .id = 1, .children = c };
    ab[1] = .{ .id = 2, .children = &.{} };
    try rows.finish();
    try t.expect(ab[0].children[0].id == 3 and ab[1].id == 2);
    try t.expectEqual(@intFromPtr(ab.ptr + 2), @intFromPtr(c.ptr));
}
test "exclusive tail, dirty rollback, repeated commit and text-first 12 versus 11" {
    var data: [16]u8 align(4) = @splat(0);
    var region: Region = .{ .storage = &data, .end = 4 };
    var lease = try region.begin();
    try t.expectError(error.Invariant, region.begin());
    @memcpy(lease.tail[0..3], "abc");
    var rows: Rows([]u32) = .{};
    try rows.count(u32, 2);
    try t.expectError(error.DestinationFull, rows.place(lease.tail[0..11], 3));
    lease.release();
    try t.expectEqual(4, region.end);
    var next = try region.begin();
    try rows.place(next.tail, 3);
    @memcpy(try rows.claim(u32, 2), &[_]u32{ 7, 8 });
    try rows.finish();
    try next.commit(rows.used);
    try t.expectError(error.Invariant, next.commit(0));
    try t.expectEqual(16, region.end);
    try t.expectEqualStrings("abc", data[4..7]);
}
