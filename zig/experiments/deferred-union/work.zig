const std = @import("std");
const Work = @This();

// One homogeneous workspace. The live suffix contains indices, never pointers.
fixed: ?[]usize = null,
allocator: std.mem.Allocator = std.testing.failing_allocator,
list: std.ArrayList(usize) = .empty,
left: usize = 0,
pending: usize = 0,
read: usize = 0,
peak: usize = 0,
growths: usize = 0,
observer: ?*Log = null,

pub fn deinit(w: *Work) void {
    w.list.deinit(w.allocator);
}

pub fn reset(w: *Work) void {
    w.left = 0;
    w.pending = 0;
    w.read = 0;
    w.peak = 0;
    w.growths = 0;
}

fn cells(w: *Work) []usize {
    return w.fixed orelse w.list.items;
}

pub fn facts(w: *Work) []const usize {
    return w.cells()[0..w.left];
}

pub fn ensure(w: *Work, n: usize) !void {
    const old = w.cells().len;
    if (old - w.left - w.pending >= n) return;
    if (w.fixed != null) return error.PlanFull;
    const size = @max(old * 2, w.left + w.pending + n);
    try w.list.resize(w.allocator, size);
    const a = w.list.items;
    @memmove(a[size - w.pending ..], a[old - w.pending .. old]);
    w.growths += 1;
}

pub fn put(w: *Work, n: usize) !void {
    try w.ensure(1);
    w.cells()[w.left] = n;
    w.left += 1;
    w.peak = @max(w.peak, w.left + w.pending);
}

pub fn open(w: *Work, text_end: usize) !usize {
    try w.ensure(2);
    const slot = w.left;
    w.pending += 1;
    const a = w.cells();
    a[a.len - w.pending] = slot;
    try w.put(0);
    try w.observe(.open, slot, text_end);
    return slot;
}

pub fn patch(w: *Work, owner: usize, n: usize, text_end: usize) !void {
    if (w.pending == 0) return error.BadSlot;
    const a = w.cells();
    const slot = a[a.len - w.pending];
    if (slot != owner or slot >= w.left) return error.BadSlot;
    a[slot] = n;
    w.pending -= 1;
    try w.observe(.patch, slot, text_end);
}

pub fn take(w: *Work) !usize {
    if (w.pending != 0 or w.read >= w.left) return error.BadSlot;
    defer w.read += 1;
    return w.cells()[w.read];
}

// Only the small hand-calculated examples attach this observer.
const Event = enum { open, text, patch };
pub const Log = struct {
    len: usize = 0,
    events: [32]struct {
        event: Event,
        slot: usize,
        text_end: usize,
        prefix: [24]usize,
        n: usize,
        indices: [8]usize,
        depth: usize,
    } = undefined,
};

pub fn observe(w: *Work, event: Event, slot: usize, text_end: usize) !void {
    const log = w.observer orelse return;
    if (log.len == log.events.len or w.left > 24 or w.pending > 8) return error.LogFull;
    const e = &log.events[log.len];
    e.* = .{ .event = event, .slot = slot, .text_end = text_end, .prefix = undefined, .n = w.left, .indices = undefined, .depth = w.pending };
    @memcpy(e.prefix[0..w.left], w.facts());
    const a = w.cells();
    @memcpy(e.indices[0..w.pending], a[a.len - w.pending ..]);
    log.len += 1;
}
