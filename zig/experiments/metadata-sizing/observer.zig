//! Independent test consumer of native values. No JSON parser, sizing
//! formulas or preflight count. Reserve at open, count items, patch at close.
const std = @import("std");
const Pending = @import("sizing.zig").Pending;

pub fn Recorder(comptime Cell: type, comptime pending: Pending) type {
    return struct {
        const Self = @This();
        storage: []Cell,
        left: usize = 0,
        open: usize = 0,
        depth: usize = 0,
        high: usize = 0,
        largest: usize = 0,
        contract: @import("sizing.zig").Limits = .{},
        reverse: bool = false,

        fn narrow(r: *Self, value: usize) !Cell {
            r.largest = @max(r.largest, value);
            return std.math.cast(Cell, value) orelse error.SizeOverflow;
        }

        fn reserve(r: *Self) !usize {
            const suffix = pending == .suffix;
            const right = r.storage.len - if (suffix) r.open else 0;
            if (right - r.left < @as(usize, if (suffix) 2 else 1)) return error.PlanFull;
            const slot = r.left;
            if (suffix) r.storage[right - 1] = try r.narrow(slot);
            r.storage[slot] = 0;
            r.open += 1;
            r.left += 1;
            r.depth = @max(r.depth, r.open);
            r.high = @max(r.high, r.left + if (suffix) r.open else 0);
            return slot;
        }

        fn patch(r: *Self, slot: usize, value: usize) !void {
            const actual = if (pending == .suffix) r.storage[r.storage.len - r.open] else slot;
            if (actual != slot) return error.BadSlot;
            r.storage[actual] = try r.narrow(value);
            r.open -= 1;
        }

        pub fn walk(r: *Self, v: anytype) error{ PlanFull, SizeOverflow, BadSlot, ItemLimit }!void {
            const T = @TypeOf(v);
            switch (@typeInfo(T)) {
                .pointer => |p| {
                    if (p.child == u8) return;
                    const slot = try r.reserve();
                    var n: usize = 0;
                    for (v) |item| {
                        try r.contract.checkItem(n);
                        try r.walk(item);
                        n += 1;
                    }
                    try r.patch(slot, n);
                },
                .array => for (v) |item| try r.walk(item),
                .optional => if (v) |item| try r.walk(item),
                .@"struct" => |info| {
                    const names = info.field_names;
                    inline for (names, 0..) |name, i| {
                        if (r.reverse) {
                            try r.walk(@field(v, names[names.len - 1 - i]));
                        } else try r.walk(@field(v, name));
                    }
                },
                .@"union" => |info| {
                    const slot = try r.reserve();
                    switch (v) {
                        inline else => |payload, tag| {
                            try r.walk(payload);
                            const ordinal = comptime for (info.field_names, 0..) |name, i| {
                                if (std.mem.eql(u8, @tagName(tag), name)) break i;
                            } else unreachable;
                            try r.patch(slot, ordinal);
                        },
                    }
                },
                .bool, .int, .float, .@"enum" => {},
                else => @compileError("unsupported fixture"),
            }
        }
    };
}
