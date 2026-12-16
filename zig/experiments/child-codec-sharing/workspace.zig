//! One concrete writer per root call. Only the sealed prefix crosses into
//! construction. No pointer into movable cells survives a child visit.
const std = @import("std");
pub const Error = error{ SizeOverflow, PlanFull, OutOfMemory, Inconsistent, LimitExceeded };
pub const Pending = enum { frame, suffix };

pub fn Fixed(comptime Cell: type, comptime placement: Pending) type {
    return Writer(Cell, placement, struct {
        cells: []Cell,

        fn span(b: @This()) []Cell {
            return b.cells;
        }

        fn grow(_: @This(), _: usize, _: usize) Error!bool {
            return error.PlanFull;
        }
    });
}

pub fn Expandable(comptime Cell: type, comptime placement: Pending) type {
    return Writer(Cell, placement, struct {
        list: *std.ArrayList(Cell),
        allocator: std.mem.Allocator,

        fn span(b: @This()) []Cell {
            return b.list.items;
        }

        // Both ends are inside items. Reacquire after growth, then move
        // live indices to the new right edge, even after in-place growth.
        fn grow(b: @This(), need: usize, held: usize) Error!bool {
            const old = b.span().len;
            const max = std.math.maxInt(usize) / @sizeOf(Cell);
            if (need > max) return error.SizeOverflow;
            const next = @max(need, @min(old *| 2, max));
            const before = @intFromPtr(b.span().ptr);
            try b.list.ensureTotalCapacityPrecise(b.allocator, next);
            b.list.items.len = next;
            const buf = b.span();
            if (held != 0) @memmove(buf[next - held ..], buf[old - held .. old]);
            return @intFromPtr(buf.ptr) != before;
        }
    });
}

fn Writer(comptime Cell: type, comptime placement: Pending, comptime Buffer: type) type {
    const suffix = placement == .suffix;
    return struct {
        const Self = @This();
        buffer: Buffer,
        used: usize = 0,
        pending: usize = 0,
        peak: usize = 0,
        moved_with_pending: usize = 0,

        pub fn reset(w: *Self) void {
            w.* = .{ .buffer = w.buffer };
        }

        // A frame keeps the returned index. A suffix writer keeps it
        // itself and ignores the token on resolve.
        pub fn open(w: *Self) Error!usize {
            const index = w.used;
            const saved = if (suffix) std.math.cast(Cell, index) orelse return error.SizeOverflow else {};
            const held = if (suffix) w.pending else 0;
            // used + held already fits in the current buffer.
            const need = std.math.add(usize, w.used + held, if (suffix) 2 else 1) catch return error.SizeOverflow;
            if (need > w.buffer.span().len and try w.buffer.grow(need, held))
                w.moved_with_pending = @max(w.moved_with_pending, w.pending);
            const buf = w.buffer.span();
            buf[index] = 0;
            w.used += 1;
            w.pending += 1;
            if (suffix) buf[buf.len - w.pending] = saved;
            w.peak = @max(w.peak, need);
            return if (suffix) 0 else index;
        }

        pub fn resolve(w: *Self, slot: usize, count: usize) Error!void {
            if (w.pending == 0) return error.Inconsistent;
            const buf = w.buffer.span();
            const index = if (suffix) buf[buf.len - w.pending] else slot;
            if (index >= w.used) return error.Inconsistent;
            buf[index] = std.math.cast(Cell, count) orelse return error.SizeOverflow;
            w.pending -= 1;
        }

        pub fn peakCells(w: *const Self) usize {
            return w.peak;
        }

        pub fn seal(w: *const Self) Error!Reader(Cell) {
            if (w.pending != 0) return error.Inconsistent;
            return .{ .remaining = w.buffer.span()[0..w.used] };
        }
    };
}

// Construction cannot grow scratch or patch a count. The slice lives
// until the root reuses or releases the writer's buffer.
pub fn Reader(comptime Cell: type) type {
    return struct {
        remaining: []const Cell,

        pub fn left(r: *const @This()) usize {
            return r.remaining.len;
        }

        pub fn read(r: *@This()) Error!usize {
            if (r.remaining.len == 0) return error.Inconsistent;
            const n = r.remaining[0];
            r.remaining = r.remaining[1..];
            return n;
        }
    };
}
