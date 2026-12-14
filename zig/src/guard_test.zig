//! Test and benchmark result storage observer. Any release or growth is a fault.
const std = @import("std");
const A = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Guard = @This();
backing: A,
requests: usize = 0,
size: usize = 0,
alignment: usize = 0,

pub fn allocator(g: *Guard) A {
    return .{ .ptr = g, .vtable = &.{ .alloc = alloc, .free = free, .remap = remap, .resize = resize } };
}
fn alloc(ptr: *anyopaque, n: usize, a: Alignment, ra: usize) ?[*]u8 {
    const g: *Guard = @ptrCast(@alignCast(ptr));
    g.requests += 1;
    g.size = n;
    g.alignment = a.toByteUnits();
    return g.backing.rawAlloc(n, a, ra);
}
fn free(_: *anyopaque, _: []u8, _: Alignment, _: usize) void {
    @panic("free");
}
fn resize(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) bool {
    @panic("resize");
}
fn remap(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) ?[*]u8 {
    @panic("remap");
}
