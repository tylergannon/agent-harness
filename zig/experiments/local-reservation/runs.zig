//! One private cursor over caller-owned bytes. No allocator or sizing table.
const std = @import("std");
const Runs = @This();

bytes: []u8,
used: usize = 0,

pub fn claim(r: *Runs, comptime E: type, n: usize) ![]E {
    if (n == 0) return &.{};
    if (@sizeOf(E) == 0) {
        const ptr: [*]E = undefined;
        return ptr[0..n];
    }
    const size = std.math.mul(usize, n, @sizeOf(E)) catch return error.SizeOverflow;
    const rest = r.bytes[r.used..];
    const pad = std.mem.alignPointerOffset(rest.ptr, @alignOf(E)) orelse return error.SizeOverflow;
    if (pad > rest.len or size > rest.len - pad) return error.DestinationFull;
    const run: []align(@alignOf(E)) u8 = @alignCast(rest[pad..][0..size]);
    r.used += pad + size;
    return std.mem.bytesAsSlice(E, run);
}
