//! Metadata for the alignment-bucket reader. Only counts and dense union
//! ordinals survive capture. Assume every slot stays open until its close.
const std = @import("std");
const math = std.math;
const max = math.maxInt(usize);

pub const Pending = enum { suffix, frames };

/// Hard limits on accepted values. Never pass estimates or generator knobs here.
pub const Limits = struct {
    input_bytes: ?usize = null,
    items_per_list: ?usize = null,

    pub fn checkInput(limits: Limits, n: usize) error{InputLimit}!void {
        if (limits.input_bytes) |limit| if (n > limit) return error.InputLimit;
    }

    /// Check before visiting the item, even if the item emits no facts.
    pub fn checkItem(limits: Limits, index: usize) error{ItemLimit}!void {
        if (limits.items_per_list) |limit| if (index >= limit) return error.ItemLimit;
    }
};

const Bound = ?usize; // null means no proof, including arithmetic overflow

fn add(a: Bound, b: Bound) Bound {
    return math.add(usize, a orelse return null, b orelse return null) catch null;
}

fn mul(a: Bound, b: Bound) Bound {
    if (a == 0 or b == 0) return 0;
    return math.mul(usize, a orelse return null, b orelse return null) catch null;
}

fn larger(a: Bound, b: Bound) Bound {
    return @max(a orelse return null, b orelse return null);
}

fn cap(a: Bound, b: Bound) Bound {
    return @min(a orelse return b, b orelse return a);
}

pub const Bounds = struct {
    sealed: Bound = 0,
    peak: Bound = 0, // both ends of the same array
    pending: Bound = 0, // still charged to traversal when using frames
    count: usize = 0,
    ordinal: usize = 0,

    pub fn cells(b: Bounds, p: Pending) Bound {
        return if (p == .suffix) b.peak else b.sealed;
    }

    pub fn largest(b: Bounds, p: Pending) usize {
        const index = if (p == .suffix) (b.sealed orelse max) -| 1 else 0;
        return @max(b.count, b.ordinal, index);
    }

    pub fn bytes(b: Bounds, comptime Cell: type, p: Pending) Bound {
        return mul(b.cells(p), @sizeOf(Cell));
    }

    pub fn fits(b: Bounds, comptime Cell: type, budget: usize, p: Pending) bool {
        if (@typeInfo(Cell) != .int or @typeInfo(Cell).int.signedness != .unsigned or @bitSizeOf(Cell) == 0)
            @compileError("expected a nonzero unsigned cell");
        return b.largest(p) <= math.maxInt(Cell) and (b.bytes(Cell, p) orelse return false) <= budget;
    }

    fn hold(child: Bounds) Bounds {
        var b = child;
        b.sealed = add(1, child.sealed);
        b.peak = add(2, child.peak);
        b.pending = add(1, child.pending);
        return b;
    }

    fn repeat(child: Bounds, n: Bound) Bounds {
        if (n == 0) return .{};
        var b = child;
        b.sealed = mul(n, child.sealed);
        b.peak = add(mul(if (n) |k| k - 1 else null, child.sealed), child.peak);
        return b;
    }

    fn combine(a: Bounds, b: Bounds, alternative: bool) Bounds {
        // In a record either child can be last. In a union only one exists.
        return .{
            .sealed = if (alternative) larger(a.sealed, b.sealed) else add(a.sealed, b.sealed),
            .peak = if (alternative) larger(a.peak, b.peak) else larger(add(a.sealed, b.peak), add(b.sealed, a.peak)),
            .pending = larger(a.pending, b.pending),
            .count = @max(a.count, b.count),
            .ordinal = @max(a.ordinal, b.ordinal),
        };
    }
};

/// Lower bound for the shared fixtures' closed objects with required keys.
/// Escaping can add bytes. Use arbitrary precision before clamping to usize.
pub fn minWire(comptime T: type) comptime_int {
    return switch (@typeInfo(T)) {
        .int, .float => 1,
        .bool => 4,
        .optional => |o| @min(4, minWire(o.child)),
        .pointer => |p| if (T == []const p.child) 2 else @compileError("expected a const slice"),
        .array => |a| if (a.len == 0) 2 else 1 + @as(comptime_int, a.len) * (minWire(a.child) + 1),
        .@"enum" => |e| blk: {
            var shortest: comptime_int = max;
            for (e.field_names) |name| shortest = @min(shortest, 2 + @as(comptime_int, name.len));
            break :blk shortest;
        },
        .@"struct" => |s| blk: {
            var n: comptime_int = 2;
            for (s.field_names, s.field_types, 0..) |name, F, i|
                n += name.len + 3 + @as(usize, @intFromBool(i > 0)) + minWire(F);
            break :blk n;
        },
        .@"union" => |u| blk: {
            var shortest: comptime_int = max;
            for (u.field_names, u.field_types) |tag, P| {
                const comma = @intFromBool(@typeInfo(P).@"struct".field_names.len != 0);
                shortest = @min(shortest, minWire(P) + 9 + tag.len + comma);
            }
            break :blk shortest;
        },
        else => @compileError("unsupported fixture " ++ @typeName(T)),
    };
}

fn remaining(bytes: Bound, comptime spent: comptime_int) Bound {
    return if (bytes) |n| n -| @as(usize, @min(spent, max)) else null;
}

fn visit(comptime T: type, comptime ancestors: []const type, limits: Limits) Bounds {
    for (ancestors) |A| if (A == T) {
        // The first visit already accounts for all reachable ordinal ranges.
        // Repeated edges have no declaration-only depth or occurrence bound.
        return .{ .sealed = null, .peak = null, .pending = null, .count = limits.items_per_list orelse max };
    };
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "json_schema"))
            @compileError("metadata sizing assumes the shared fixture wire rules"),
        else => {},
    }
    const path = ancestors ++ .{T};
    const bytes = limits.input_bytes;
    var sub = limits;
    switch (@typeInfo(T)) {
        .optional => |o| return visit(o.child, path, sub),
        .pointer => |p| {
            if (T != []const p.child) @compileError("expected a const slice");
            if (p.child == u8) return .{};
            // A nonempty array takes at least 1 + n * (1 + minWire(E)).
            const by_bytes: Bound = if (bytes) |n| (n -| 1) / @min(max, minWire(p.child) + 1) else null;
            const n = cap(limits.items_per_list, by_bytes);
            sub.input_bytes = remaining(bytes, 2);
            const child = if (n == 0) Bounds{} else visit(p.child, path, sub);
            var result = child.repeat(n).hold();
            result.count = @max(child.count, n orelse max);
            return result;
        },
        .array => |a| {
            if (a.len == 0) return .{};
            sub.input_bytes = remaining(bytes, minWire(T) - minWire(a.child));
            return visit(a.child, path, sub).repeat(a.len);
        },
        .@"struct" => |s| {
            var result: Bounds = .{};
            for (s.field_types) |F| {
                sub.input_bytes = remaining(bytes, minWire(T) - minWire(F));
                result = result.combine(visit(F, path, sub), false);
            }
            return result;
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("expected a tagged union");
            var result = Bounds{ .ordinal = u.field_types.len - 1 };
            for (u.field_names, u.field_types) |tag, P| {
                const comma = @intFromBool(@typeInfo(P).@"struct".field_names.len != 0);
                sub.input_bytes = remaining(bytes, 9 + tag.len + comma);
                result = result.combine(visit(P, path, sub), true);
            }
            return result.hold();
        },
        .int, .float, .bool, .@"enum" => return .{},
        else => @compileError("unsupported fixture " ++ @typeName(T)),
    }
}

pub fn analyze(comptime T: type, comptime limits: Limits) Bounds {
    @setEvalBranchQuota(100_000);
    return comptime blk: {
        var b = visit(T, &.{}, limits);
        if (limits.input_bytes) |n| {
            // Every opening has a distinct closing byte. Each element costs
            // at least one byte and all but the first need a comma.
            b.sealed = cap(b.sealed, n / 2);
            b.pending = cap(b.pending, b.sealed);
            b.peak = cap(b.peak, add(b.sealed, b.pending));
            b.count = @min(b.count, (n -| 1) / 2);
        }
        break :blk b;
    };
}

/// Only offer a fixed array when both its size and its range are proved.
/// Otherwise an expandable workspace can still use the selected cell type.
pub fn Plan(comptime T: type, comptime limits: Limits, comptime p: Pending) type {
    return struct {
        pub const contract = limits;
        pub const bounds = analyze(T, limits);
        pub const Cell = if (bounds.largest(p) == max) usize else math.IntFittingRange(0, @max(1, bounds.largest(p)));
        pub const bytes = bounds.bytes(Cell, p);
        pub fn Fixed(comptime budget: usize) ?type {
            return if (bounds.fits(Cell, budget, p)) [bounds.cells(p).?]Cell else null;
        }
    };
}

/// Inverse question for a single outer list. All inner lists must obey
/// inner_limits. null means even an empty list lacks a guarantee or the
/// requested inner contract cannot be supported for a single row.
pub fn listCapacity(comptime E: type, comptime inner_limits: Limits, comptime Cell: type, budget: usize, p: Pending) ?usize {
    if (E == u8 or inner_limits.input_bytes != null) @compileError("expected a non-text element and cardinality limits only");
    const row = comptime analyze(E, inner_limits);
    if (!row.fits(Cell, max, p)) return null;
    const empty = (Bounds{}).hold();
    if (!empty.fits(Cell, budget, p)) return null;
    var lo: usize = 0;
    var hi: usize = @min(max, math.maxInt(Cell));
    while (lo < hi) {
        const mid = hi - (hi - lo) / 2;
        var b = row.repeat(mid).hold();
        b.count = @max(mid, b.count);
        if (b.fits(Cell, budget, p)) lo = mid else hi = mid - 1;
    }
    return lo;
}
