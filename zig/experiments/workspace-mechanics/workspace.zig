//! Start with visit() below. Each call remembers where to write its count.
//! The simple trick is to save an index, which stays valid if the list moves.
//! We keep the more complicated two-ended buffer here for comparison.
const std = @import("std");

pub const Placement = enum {
    /// Keep the index in a local variable in the call that needs it.
    frame,
    /// Store pending indices at the right end of the same buffer as the counts.
    suffix,
};
pub const Policy = enum { fixed, expandable };
pub const Event = union(enum) { open, close: usize, known: usize };
pub const Failure = error{ PlanFull, SizeOverflow, OutOfMemory, BadTrace, WrongSlot };

// Test-only counters. The optimized probes instantiate the unobserved version.
pub const Stats = struct {
    peak: usize = 0,
    max_pending: usize = 0,
    steps: usize = 0,
    growths: usize = 0,
    relocations: usize = 0,
    moved_with_pending: usize = 0,
    copied_bytes: usize = 0,
    shifted_bytes: usize = 0,
    patches: usize = 0,
    // Expected write positions in closing order, even for equal counts.
    targets: []const usize = &.{},
};

// Called only when the free interval is too short. The limit accounts
// for the actual Zig stride, including padding in odd-width integers.
fn nextSpan(comptime Cell: type, old: usize, capacity: usize, live_cells: usize, need: usize) Failure!usize {
    const minimum = std.math.add(usize, live_cells, need) catch return error.SizeOverflow;
    const limit = std.math.maxInt(usize) / @sizeOf(Cell);
    if (minimum > limit) return error.SizeOverflow;
    if (minimum <= capacity) return capacity;
    return @max(minimum, @min(old *| 2, limit));
}

test "growth checks byte and cell ceilings without large allocations" {
    const max = std.math.maxInt(usize);
    try std.testing.expectError(error.SizeOverflow, nextSpan(u8, max, max, max, 1));
    try std.testing.expectError(error.SizeOverflow, nextSpan(u10, max / 2, max / 2, max / 2, 1));
    try std.testing.expectEqual(max, try nextSpan(u8, max - 1, max - 1, max - 1, 1));
    try std.testing.expectEqual(max / 2, try nextSpan(u10, max / 2 - 1, max / 2 - 1, max / 2 - 1, 1));
}

pub fn Workspace(comptime Cell: type, comptime placement: Placement, comptime policy: Policy, comptime observe: bool) type {
    const suffix = placement == .suffix;
    const List = std.ArrayList(Cell);
    return struct {
        const Self = @This();
        pub const Slot = if (suffix) void else usize;
        const Storage = if (policy == .fixed) []Cell else struct {
            list: *List,
            allocator: std.mem.Allocator,
        };

        storage: Storage,
        used: usize = 0,
        pending: usize = 0,
        stats: if (observe) Stats else void = if (observe) .{} else {},

        fn span(self: *const Self) []Cell {
            return if (policy == .fixed) self.storage else self.storage.list.items;
        }

        fn live(self: *const Self) usize {
            return self.used + if (suffix) self.pending else 0;
        }

        fn ensure(self: *Self, need: usize) Failure!void {
            const old = self.span().len;
            if (need <= old - self.live()) return;
            if (policy == .fixed) return error.PlanFull;

            const list = self.storage.list;
            const n = if (suffix) self.pending else 0;
            const next = try nextSpan(Cell, old, list.capacity, self.live(), need);
            const before = if (observe and old != 0) @intFromPtr(list.items.ptr) else 0;
            try list.ensureTotalCapacityPrecise(self.storage.allocator, next);
            list.items.len = next;
            // Let ArrayList move the data. Only the suffix version needs
            // this extra step to slide its indices to the new right edge.
            if (n != 0) @memmove(list.items[next - n ..], list.items[old - n .. old]);
            if (observe) {
                self.stats.growths += 1;
                self.stats.shifted_bytes += n * @sizeOf(Cell);
                if (old != 0 and before != @intFromPtr(list.items.ptr)) {
                    self.stats.relocations += 1;
                    self.stats.moved_with_pending = @max(self.stats.moved_with_pending, self.pending);
                    // For the tests, remap is disabled. ArrayList copies items.
                    self.stats.copied_bytes += old * @sizeOf(Cell);
                }
            }
        }

        fn sample(self: *Self) void {
            if (observe) {
                self.stats.peak = @max(self.stats.peak, self.live());
                self.stats.max_pending = @max(self.stats.max_pending, self.pending);
            }
        }

        fn narrow(value: usize) Failure!Cell {
            return std.math.cast(Cell, value) orelse error.SizeOverflow;
        }

        pub fn open(self: *Self) Failure!Slot {
            const index = self.used;
            const saved = if (suffix) try narrow(index) else index;
            try self.ensure(if (suffix) 2 else 1);
            const cells = self.span();
            cells[index] = 0;
            self.used += 1;
            self.pending += 1;
            if (suffix) cells[cells.len - self.pending] = saved;
            self.sample();
            if (!suffix) return saved;
        }

        pub fn resolve(self: *Self, slot: Slot, value: usize) Failure!void {
            if (self.pending == 0) return error.BadTrace;
            const cells = self.span();
            const index: usize = if (suffix) cells[cells.len - self.pending] else slot;
            if (index >= self.used) return error.BadTrace;
            const fact = try narrow(value);
            if (observe) {
                const s = &self.stats;
                if (s.patches >= s.targets.len or s.targets[s.patches] != index) return error.WrongSlot;
                s.patches += 1;
            }
            cells[index] = fact;
            self.pending -= 1;
        }

        pub fn known(self: *Self, value: usize) Failure!void {
            const fact = try narrow(value);
            try self.ensure(1);
            self.span()[self.used] = fact;
            self.used += 1;
            self.sample();
        }

        // Each call already lasts until its count or union choice is known.
        // Keep the index here and use it once. That simple rule saves us
        // from having to track which indices still belong to which calls.
        // For a late tag, .close means we found the tag. More fields may follow.
        fn visit(self: *Self, events: []const Event, pos: *usize) Failure!void {
            const slot = try self.open();
            while (pos.* < events.len) {
                const event = events[pos.*];
                pos.* += 1;
                if (observe) self.stats.steps += 1;
                switch (event) {
                    .open => try self.visit(events, pos),
                    .known => |v| try self.known(v),
                    .close => |v| return self.resolve(slot, v),
                }
            }
            return error.BadTrace;
        }

        /// Borrow the workspace exclusively for this walk. The returned
        /// slice expires on the next call or when the caller frees storage.
        pub fn record(self: *Self, events: []const Event) Failure![]const Cell {
            self.used = 0;
            self.pending = 0;
            if (observe) self.stats = .{ .targets = self.stats.targets };
            errdefer {
                self.used = 0;
                self.pending = 0;
            }
            var pos: usize = 0;
            while (pos < events.len) {
                const event = events[pos];
                pos += 1;
                if (observe) self.stats.steps += 1;
                switch (event) {
                    .open => try self.visit(events, &pos),
                    .known => |v| try self.known(v),
                    .close => return error.BadTrace,
                }
            }
            if (self.pending != 0) return error.BadTrace;
            return self.span()[0..self.used];
        }
    };
}
