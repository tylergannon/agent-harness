//! A root owns the concrete storage. Its children borrow one interface for
//! both visits. No pointer into movable cells crosses an operation.
const std = @import("std");
pub const Error = error{ SizeOverflow, PlanFull, OutOfMemory, Inconsistent, LimitExceeded };

pub const Pending = enum { frame, suffix };

pub const Workspace = struct {
    ptr: *anyopaque,
    ops: *const Operations,

    const Operations = struct {
        open: *const fn (*anyopaque) Error!usize,
        resolve: *const fn (*anyopaque, usize, usize) Error!void,
        read: *const fn (*anyopaque) Error!usize,
    };

    pub fn open(w: Workspace) Error!usize {
        return w.ops.open(w.ptr);
    }
    pub fn resolve(w: Workspace, slot: usize, count: usize) Error!void {
        return w.ops.resolve(w.ptr, slot, count);
    }
    pub fn read(w: Workspace) Error!usize {
        return w.ops.read(w.ptr);
    }
};

pub fn Storage(comptime Cell: type, comptime placement: Pending) type {
    const suffix = placement == .suffix;
    const List = std.ArrayList(Cell);
    return struct {
        const Self = @This();
        backing: union(enum) {
            fixed: []Cell,
            expandable: struct { list: *List, allocator: std.mem.Allocator },
        },
        used: usize = 0,
        pending: usize = 0,
        pos: usize = 0,
        peak: usize = 0,
        moved_with_pending: usize = 0,

        pub fn interface(self: *Self) Workspace {
            const Adapter = struct {
                fn cast(ptr: *anyopaque) *Self {
                    return @ptrCast(@alignCast(ptr));
                }
                fn open(ptr: *anyopaque) Error!usize {
                    return cast(ptr).open();
                }
                fn resolve(ptr: *anyopaque, slot: usize, n: usize) Error!void {
                    return cast(ptr).resolve(slot, n);
                }
                fn read(ptr: *anyopaque) Error!usize {
                    return cast(ptr).read();
                }
            };
            return .{ .ptr = self, .ops = &.{ .open = Adapter.open, .resolve = Adapter.resolve, .read = Adapter.read } };
        }

        fn span(w: *Self) []Cell {
            return switch (w.backing) {
                .fixed => |buf| buf,
                .expandable => |e| e.list.items,
            };
        }

        pub fn facts(w: *Self) []const Cell {
            return w.span()[0..w.used];
        }

        // The visitor carries a usize token. A suffix workspace stores
        // the actual index itself and returns a dummy token.
        pub fn open(w: *Self) Error!usize {
            const index = w.used;
            const saved = if (suffix) std.math.cast(Cell, index) orelse return error.SizeOverflow else {};
            const held = if (suffix) w.pending else 0;
            const old = w.span().len;
            const need = std.math.add(usize, w.used + held, if (suffix) 2 else 1) catch return error.SizeOverflow;
            if (need > old) {
                const e = switch (w.backing) {
                    .fixed => return error.PlanFull,
                    .expandable => |e| e,
                };
                const max = std.math.maxInt(usize) / @sizeOf(Cell);
                if (need > max) return error.SizeOverflow;
                const next = @max(need, @min(old *| 2, max));
                const before = @intFromPtr(e.list.items.ptr);
                try e.list.ensureTotalCapacityPrecise(e.allocator, next);
                e.list.items.len = next;
                const buf = e.list.items;
                if (suffix) @memmove(buf[next - held ..], buf[old - held .. old]);
                if (@intFromPtr(buf.ptr) != before)
                    w.moved_with_pending = @max(w.moved_with_pending, w.pending);
            }
            const buf = w.span();
            buf[w.used] = 0;
            w.used += 1;
            w.pending += 1;
            if (suffix) buf[buf.len - w.pending] = saved;
            w.peak = @max(w.peak, need);
            return if (suffix) 0 else index;
        }

        pub fn resolve(w: *Self, slot: usize, count: usize) Error!void {
            if (w.pending == 0) return error.Inconsistent;
            const buf = w.span();
            const index = if (suffix) buf[buf.len - w.pending] else slot;
            if (index >= w.used) return error.Inconsistent;
            buf[index] = std.math.cast(Cell, count) orelse return error.SizeOverflow;
            w.pending -= 1;
        }

        pub fn read(w: *Self) Error!usize {
            if (w.pending != 0 or w.pos == w.used) return error.Inconsistent;
            defer w.pos += 1;
            return w.facts()[w.pos];
        }
    };
}
