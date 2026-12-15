const std = @import("std");
const Cursor = @import("cursor.zig");
const Shape = @import("facts.zig").Shape;
const node = @import("node.zig");
const d = @import("diag.zig");
const E = d.WireError;
pub const MeasureError = d.MeasureError;

fn plus(x: usize, y: usize) error{SizeOverflow}!usize {
    return std.math.add(usize, x, y) catch return error.SizeOverflow;
}

pub fn Plan(comptime T: type) type {
    const types = Shape(T).classes;
    const N = types.len;
    return struct {
        pub const classes = types;
        counts: [N]usize = @splat(0),
        offsets: [N]usize = undefined,
        padding: [N]usize = undefined,
        text: usize = 0,
        total: usize = 0,
        pub fn classOf(comptime Child: type) usize {
            inline for (types, 0..) |C, i| if (C == Child) return i;
            unreachable;
        }
        pub const order: [N]usize = blk: {
            @setEvalBranchQuota(1000 + 32 * N);
            if (N == 0) break :blk .{};
            var max_log2: usize = 0;
            for (types) |Child| {
                const a: usize = @max(1, @alignOf(Child));
                const l: usize = @ctz(a);
                if (l > max_log2) max_log2 = l;
            }
            var bucket_counts: [max_log2 + 1]usize = @splat(0);
            for (types) |Child| {
                const a: usize = @max(1, @alignOf(Child));
                bucket_counts[@ctz(a)] += 1;
            }
            var bucket_starts: [max_log2 + 1]usize = undefined;
            var pos: usize = 0;
            var b: usize = max_log2 + 1;
            while (b > 0) {
                b -= 1;
                bucket_starts[b] = pos;
                pos += bucket_counts[b];
            }
            var ids: [N]usize = undefined;
            for (types, 0..) |Child, i| {
                const a: usize = @max(1, @alignOf(Child));
                const l: usize = @ctz(a);
                ids[bucket_starts[l]] = i;
                bucket_starts[l] += 1;
            }
            break :blk ids;
        };
        pub const alignment = if (N == 0) 1 else @max(1, @alignOf(types[order[0]]));
        pub fn layout(p: *@This()) error{SizeOverflow}!void {
            p.total = 0;
            inline for (order) |i| {
                const Child = types[i];
                const mask: usize = @max(1, @alignOf(Child)) - 1;
                p.padding[i] = (0 -% p.total) & mask;
                p.offsets[i] = try plus(p.total, p.padding[i]);
                const bytes = std.math.mul(usize, p.counts[i], @sizeOf(Child)) catch return error.SizeOverflow;
                p.total = try plus(p.offsets[i], bytes);
            }
            p.total = try plus(p.total, p.text);
        }
    };
}

// Root-specific counts resolve classOf(Child) at comptime from deduplicated list types.
fn Counts(comptime Root: type) type {
    const P = Plan(Root);
    return struct {
        items: *[P.classes.len]usize,
        text: *usize,
        pub fn add(self: @This(), comptime Child: type) error{SizeOverflow}!void {
            const idx = comptime P.classOf(Child);
            self.items[idx] = try plus(self.items[idx], 1);
        }
        pub fn bytes(self: @This(), n: usize) error{SizeOverflow}!void {
            self.text.* = try plus(self.text.*, n);
        }
    };
}

pub fn measure(comptime T: type, c: *Cursor) MeasureError!Plan(T) {
    if (Cursor.Monitor.active) |trace| {
        trace.measures += 1;
        if (trace.filling) trace.during_fill += 1;
    }
    var p: Plan(T) = .{};
    const counts: Counts(T) = .{ .items = &p.counts, .text = &p.text };
    try node.read(T, .measure, c, counts, {});
    try c.finish();
    try p.layout();
    return p;
}

pub fn measureContinuation(comptime T: type, c: *Cursor, comptime tag: []const u8) MeasureError!Plan(T) {
    if (Cursor.Monitor.active) |trace| {
        trace.measures += 1;
        if (trace.filling) trace.during_fill += 1;
    }
    var p: Plan(T) = .{};
    const counts: Counts(T) = .{ .items = &p.counts, .text = &p.text };
    try node.record(T, .measure, c, counts, {}, tag, true);
    try c.finish();
    try p.layout();
    return p;
}

fn Fill(comptime Root: type) type {
    const P = Plan(Root);
    return struct {
        storage: []u8,
        counts: *const [P.classes.len]usize,
        offsets: *const [P.classes.len]usize,
        ends: *[P.classes.len]usize,
        pool: []u8,
        used: usize = 0,
        fn elements(self: *@This(), comptime Child: type) []Child {
            const idx = comptime P.classOf(Child);
            const n = self.counts[idx];
            if (n == 0) return &.{};
            if (@sizeOf(Child) == 0) {
                // Preserve the non-null pointer even inside an optional slice.
                var run: []Child = &.{};
                run.len = n;
                return run;
            }
            const ptr: [*]Child = @ptrCast(@alignCast(self.storage.ptr + self.offsets[idx]));
            return ptr[0..n];
        }
        pub fn mark(self: *const @This(), comptime Child: type) usize {
            const idx = comptime P.classOf(Child);
            return self.ends[idx];
        }
        pub fn claim(self: *@This(), comptime Child: type) *Child {
            const idx = comptime P.classOf(Child);
            const i = self.ends[idx];
            if (i >= self.counts[idx]) @panic("measured list exhausted");
            self.ends[idx] += 1;
            return &self.elements(Child)[i];
        }
        pub fn bind(self: *@This(), comptime Child: type, start: usize) []Child {
            const idx = comptime P.classOf(Child);
            const n = self.ends[idx] - start;
            return self.elements(Child)[start..][0..n];
        }
        pub fn string(self: *@This(), c: *Cursor) E![]u8 {
            const start = self.used;
            self.used += try @import("text.zig").emit(c, self.pool[start..]);
            return self.pool[start..self.used];
        }
    };
}

fn verifyStorage(comptime T: type, p: *const Plan(T), storage: []u8) void {
    const types = Plan(T).classes;
    if (p.total > storage.len) @panic("storage slab shorter than plan");
    if (p.text > p.total) @panic("text span exceeds plan total");
    inline for (types, 0..) |Child, i| {
        const n = p.counts[i];
        if (n > 0 and @sizeOf(Child) > 0) {
            const bytes = std.math.mul(usize, n, @sizeOf(Child)) catch @panic("class byte size overflow");
            const off = p.offsets[i];
            if (off > storage.len or bytes > storage.len - off) @panic("class span out of bounds");
            if ((@intFromPtr(storage.ptr) + off) % @alignOf(Child) != 0) @panic("class span misaligned");
        }
    }
}

pub fn construct(comptime T: type, c: *Cursor, p: *const Plan(T), storage: []u8, out: *T) E!void {
    verifyStorage(T, p, storage);
    var ends: [Shape(T).classes.len]usize = @splat(0);
    var fill: Fill(T) = .{ .storage = storage, .counts = &p.counts, .offsets = &p.offsets, .ends = &ends, .pool = storage[p.total - p.text .. p.total] };
    if (Cursor.Monitor.active) |trace| trace.filling = true;
    defer if (Cursor.Monitor.active) |trace| {
        trace.filling = false;
    };
    try node.read(T, .construct, c, &fill, out);
    try c.finish();
    if (fill.used != p.text or !std.mem.eql(usize, &ends, &p.counts)) @panic("region cursor mismatch");
    if (Cursor.Monitor.active) |trace| {
        if (trace.ends.len != 0) @memcpy(trace.ends, &ends);
        trace.text_end = fill.used;
    }
}

pub fn constructContinuation(comptime Root: type, comptime T: type, c: *Cursor, p: *const Plan(T), storage: []u8, out: *T, comptime tag: []const u8) E!void {
    verifyStorage(T, p, storage);
    var ends: [Shape(T).classes.len]usize = @splat(0);
    var fill: Fill(T) = .{ .storage = storage, .counts = &p.counts, .offsets = &p.offsets, .ends = &ends, .pool = storage[p.total - p.text .. p.total] };
    if (Cursor.Monitor.active) |trace| trace.filling = true;
    defer if (Cursor.Monitor.active) |trace| {
        trace.filling = false;
    };
    try node.record(T, .construct, c, &fill, out, tag, true);
    try c.finish();
    if (fill.used != p.text or !std.mem.eql(usize, &ends, &p.counts)) @panic("region cursor mismatch");
    if (Cursor.Monitor.active) |trace| {
        if (trace.ends.len != 0) {
            @memset(trace.ends, 0);
            inline for (Plan(T).classes, 0..) |Child, i| {
                trace.ends[Plan(Root).classOf(Child)] = ends[i];
            }
        }
        trace.text_end = fill.used;
    }
}
