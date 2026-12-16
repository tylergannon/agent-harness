//! Exact maxima for this experiment's required fields, declaration order,
//! enforced limits by list depth and no unions. Evaluated at comptime.
const std = @import("std");
const Pending = @import("workspace.zig").Pending;
pub const Limits = struct {
    items: usize,
    text_bytes: usize,
    elements: ?*const Limits = null,

    pub fn child(l: Limits) Limits {
        return if (l.elements) |c| c.* else l;
    }
};

pub const Bounds = struct {
    sealed: usize = 0,
    peak: usize = 0, // Includes the pending suffix. Frames use just sealed cells.
    max_count: usize = 0,
    native: usize = 0,
    text: usize = 0,

    pub fn cell(comptime b: Bounds, comptime placement: Pending) type {
        return std.math.IntFittingRange(0, @max(1, b.max_count, if (placement == .suffix) b.sealed -| 1 else 0));
    }

    fn repeat(b: Bounds, n: usize) Bounds {
        if (n == 0) return .{};
        return .{
            .sealed = n * b.sealed,
            .peak = (n - 1) * b.sealed + b.peak,
            .max_count = b.max_count,
            .native = n * b.native,
            .text = n * b.text,
        };
    }
};

pub fn requirements(comptime T: type, comptime limit: Limits) Bounds {
    if (T == []const u8) return .{ .text = limit.text_bytes };
    switch (@typeInfo(T)) {
        .int, .float, .bool => return .{},
        .array => |a| return requirements(a.child, limit).repeat(a.len),
        .pointer => |p| {
            const children = requirements(p.child, limit.child()).repeat(limit.items);
            return .{
                .sealed = 1 + children.sealed,
                .peak = 2 + children.peak,
                .max_count = @max(limit.items, children.max_count),
                .native = @sizeOf(p.child) * limit.items + children.native,
                .text = children.text,
            };
        },
        .@"struct" => |s| {
            var total: Bounds = .{};
            for (s.field_types) |F| {
                const b = requirements(F, limit);
                total.peak = @max(total.peak, total.sealed + b.peak);
                total.sealed += b.sealed;
                total.max_count = @max(total.max_count, b.max_count);
                total.native += b.native;
                total.text += b.text;
            }
            return total;
        },
        else => @compileError("outside experiment: " ++ @typeName(T)),
    }
}
