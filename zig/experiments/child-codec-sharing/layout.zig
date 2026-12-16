const std = @import("std");
const Error = @import("workspace.zig").Error;
pub const Text = []const u8;

// This experiment accepts ordinary, acyclic fixture types only.
pub fn mask(comptime T: type) usize {
    if (T == Text) return 0;
    switch (@typeInfo(T)) {
        .pointer => |p| return @alignOf(p.child) | mask(p.child),
        .array => |a| return if (a.len == 0) 0 else mask(a.child),
        .@"struct" => |s| {
            var result: usize = 0;
            for (s.field_types) |F| result |= mask(F);
            return result;
        },
        .int, .float, .bool => return 0,
        else => @compileError("outside experiment: " ++ @typeName(T)),
    }
}

fn index(comptime set: usize, comptime alignment: usize) usize {
    if (set & alignment == 0) @compileError("missing bucket");
    return @popCount(set & ~(alignment | (alignment - 1)));
}

const Cursor = struct {
    bytes: usize = 0,
    remaining: []u8 = &.{},

    pub fn count(c: *Cursor, comptime E: type, n: usize) Error!void {
        const size = std.math.mul(usize, @sizeOf(E), n) catch return error.SizeOverflow;
        c.bytes = std.math.add(usize, c.bytes, size) catch return error.SizeOverflow;
    }

    pub fn claim(c: *Cursor, comptime E: type, n: usize) Error![]E {
        if (n == 0) return &.{};
        const size = std.math.mul(usize, @sizeOf(E), n) catch return error.SizeOverflow;
        if (size > c.remaining.len or @intFromPtr(c.remaining.ptr) % @alignOf(E) != 0)
            return error.Inconsistent;
        const p: [*]E = @ptrCast(@alignCast(c.remaining.ptr));
        c.remaining = c.remaining[size..];
        return p[0..n];
    }
};

// Pointers refer to the root's stable cursors. Two parents with different
// bucket sets can present the same view to a given child.
pub fn View(comptime set: usize, comptime project: bool) type {
    return struct {
        const Self = @This();
        native: [@popCount(set)]*Cursor,
        text: *Cursor,

        pub fn bucket(v: Self, comptime E: type) *Cursor {
            return v.native[comptime index(set, @alignOf(E))];
        }

        pub fn child(v: Self, comptime T: type) if (project) View(mask(T), true) else Self {
            if (!project) return v;
            var sub: View(mask(T), true) = .{ .native = undefined, .text = v.text };
            comptime var bits = mask(T);
            inline for (&sub.native) |*ptr| {
                const a = comptime std.math.floorPowerOfTwo(usize, bits);
                ptr.* = v.native[comptime index(set, a)];
                bits ^= a;
            }
            return sub;
        }
    };
}

pub fn Layout(comptime T: type) type {
    const set = comptime mask(T);
    const alignment = if (set == 0) 1 else std.math.floorPowerOfTwo(usize, set);
    return struct {
        const Self = @This();
        pub const Block = []align(alignment) u8;
        native: [@popCount(set)]Cursor = @splat(.{}),
        text: Cursor = .{},

        pub fn view(l: *Self, comptime project: bool) View(set, project) {
            var v: View(set, project) = .{ .native = undefined, .text = &l.text };
            for (&l.native, &v.native) |*c, *ptr| ptr.* = c;
            return v;
        }

        pub fn allocate(l: *Self, allocator: std.mem.Allocator) Error!Block {
            var total = l.text.bytes;
            for (l.native) |c| total = std.math.add(usize, total, c.bytes) catch return error.SizeOverflow;
            const block = try allocator.alignedAlloc(u8, .fromByteUnits(alignment), total);
            var tail: []u8 = block;
            for (&l.native) |*c| {
                c.remaining = tail[0..c.bytes];
                tail = tail[c.bytes..];
            }
            l.text.remaining = tail;
            return block;
        }

        pub fn finish(l: Self) Error!void {
            for (l.native) |c| if (c.remaining.len != 0) return error.Inconsistent;
            if (l.text.remaining.len != 0) return error.Inconsistent;
        }
    };
}
