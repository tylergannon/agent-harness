const std = @import("std");
const Cursor = @import("cursor.zig");
const Shape = @import("facts.zig").Shape;
const node = @import("node.zig");
const E = @import("diag.zig").WireError;

fn plus(c: *Cursor, x: usize, y: usize) E!usize {
    return std.math.add(usize, x, y) catch return c.fail(error.SizeOverflow, c.pos);
}

pub fn Plan(comptime T: type) type {
    const types = Shape(T).positions;
    const N = types.len;
    return struct {
        counts: [N]usize = @splat(0),
        offsets: [N]usize = undefined,
        padding: [N]usize = undefined,
        text: usize = 0,
        total: usize = 0,
        pub const order = blk: {
            var ids: [N]usize = undefined;
            for (types, 0..) |Child, i| {
                var j = i;
                while (j > 0 and @alignOf(Child) > @alignOf(types[ids[j - 1]])) : (j -= 1) ids[j] = ids[j - 1];
                ids[j] = i;
            }
            break :blk ids;
        };
        pub const alignment = if (N == 0) 1 else @max(1, @alignOf(types[order[0]]));
        fn layout(p: *@This(), c: *Cursor) E!void {
            inline for (order) |i| {
                const Child = types[i];
                const mask: usize = @max(1, @alignOf(Child)) - 1;
                p.padding[i] = (0 -% p.total) & mask;
                p.offsets[i] = try plus(c, p.total, p.padding[i]);
                const bytes = std.math.mul(usize, p.counts[i], @sizeOf(Child)) catch return c.fail(error.SizeOverflow, c.pos);
                p.total = try plus(c, p.offsets[i], bytes);
            }
            p.total = try plus(c, p.total, p.text);
        }
    };
}

// Keep the parent's type and position out of generated child code.
const Counts = struct {
    items: []usize,
    text: *usize,
    pub fn add(self: Counts, c: *Cursor, pos: usize) E!void {
        self.items[pos] = try plus(c, self.items[pos], 1);
    }
    pub fn bytes(self: Counts, c: *Cursor, n: usize) E!void {
        self.text.* = try plus(c, self.text.*, n);
    }
};
pub fn measure(comptime T: type, c: *Cursor) E!Plan(T) {
    if (Cursor.Monitor.active) |trace| {
        trace.measures += 1;
        if (trace.filling) trace.during_fill += 1;
    }
    var p: Plan(T) = .{};
    const counts: Counts = .{ .items = &p.counts, .text = &p.text };
    try node.read(T, .measure, c, counts, 0, {});
    try c.finish();
    try p.layout(c);
    return p;
}
const Fill = struct {
    storage: []u8,
    counts: []const usize,
    offsets: []const usize,
    ends: []usize,
    pool: []u8,
    used: usize = 0,
    fn elements(self: *Fill, comptime Child: type, pos: usize) []Child {
        const n = self.counts[pos];
        if (n == 0) return &.{};
        if (@sizeOf(Child) == 0) {
            // Preserve the non-null pointer even inside an optional slice.
            var run: []Child = &.{};
            run.len = n;
            return run;
        }
        const ptr: [*]Child = @ptrCast(@alignCast(self.storage.ptr + self.offsets[pos]));
        return ptr[0..n];
    }
    pub fn claim(self: *Fill, comptime Child: type, pos: usize) *Child {
        const i = self.ends[pos];
        if (i >= self.counts[pos]) @panic("measured list exhausted");
        self.ends[pos] += 1;
        return &self.elements(Child, pos)[i];
    }
    pub fn bind(self: *Fill, comptime Child: type, pos: usize, start: usize) []Child {
        const n = self.ends[pos] - start;
        return self.elements(Child, pos)[start..][0..n];
    }
    pub fn string(self: *Fill, c: *Cursor) E![]u8 {
        const start = self.used;
        self.used += try @import("text.zig").emit(c, self.pool[start..]);
        return self.pool[start..self.used];
    }
};
pub fn construct(comptime T: type, c: *Cursor, p: *const Plan(T), storage: []u8, out: *T) void {
    var ends: [Shape(T).positions.len]usize = @splat(0);
    var fill: Fill = .{ .storage = storage, .counts = &p.counts, .offsets = &p.offsets, .ends = &ends, .pool = storage[p.total - p.text ..] };
    if (Cursor.Monitor.active) |trace| trace.filling = true;
    node.read(T, .construct, c, &fill, 0, out) catch @panic("validated input diverged");
    c.finish() catch @panic("root did not finish");
    if (fill.used != p.text or !std.mem.eql(usize, &ends, &p.counts)) @panic("region cursor mismatch");
    if (Cursor.Monitor.active) |trace| {
        trace.filling = false;
        if (trace.ends.len != 0) @memcpy(trace.ends, &ends);
        trace.text_end = fill.used;
    }
}
