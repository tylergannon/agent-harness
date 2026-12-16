//! Run this example by itself with "zig test proof.zig".
//! Both passes below use the actual generated visitor.
const std = @import("std");
const Codec = @import("codec.zig").Codec;
const Layout = @import("layout.zig").Layout;
const Limits = @import("bounds.zig").Limits;
const ws = @import("workspace.zig");
const t = std.testing;

pub const limits = Limits{ .items = 8, .text_bytes = 64 };

// Two rows, with three and two elements. The outer count closes last.
pub const Rows = []const []const u16;
pub const rows: Rows = &.{ &.{ 10, 20, 30 }, &.{ 40, 50 } };

test "the same codec writes the same counts to two concrete workspaces" {
    var cells: [3]u8 = undefined;
    var fixed: ws.Fixed(u8, .frame) = .{ .buffer = .{ .cells = &cells } };

    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(t.allocator);
    var growing: ws.Expandable(u32, .frame) = .{ .buffer = .{ .list = &list, .allocator = t.allocator } };

    const C = Codec(Rows);
    const a = try C.run(&rows, limits, t.allocator, &fixed);
    defer t.allocator.free(a.block);
    const b = try C.run(&rows, limits, t.allocator, &growing);
    defer t.allocator.free(b.block);

    try t.expectEqualSlices(u8, &.{ 2, 3, 2 }, cells[0..a.sealed]);
    try t.expectEqualSlices(u32, &.{ 2, 3, 2 }, list.items[0..b.sealed]);
    try t.expectEqualDeep(rows, a.value);
    try t.expectEqualDeep(rows, b.value);
}

// A measurement observer with no cells. Check each patch as it happens.
pub const Observer = struct {
    opened: usize = 0,
    closed: usize = 0,

    pub fn open(self: *Observer) error{}!usize {
        defer self.opened += 1;
        return self.opened;
    }

    pub fn resolve(self: *Observer, slot: usize, count: usize) error{Inconsistent}!void {
        const slots = [_]usize{ 1, 2, 0 };
        const counts = [_]usize{ 3, 2, 2 };
        if (self.closed == slots.len or slots[self.closed] != slot or counts[self.closed] != count)
            return error.Inconsistent;
        self.closed += 1;
    }
};

// An independent construction oracle. Supply the expected preorder
// counts, regardless of how measurement handled the reservations.
const Replay = struct {
    next: usize = 0,

    pub fn read(self: *Replay) error{Inconsistent}!usize {
        const counts = [_]usize{ 2, 3, 2 };
        if (self.next == counts.len) return error.Inconsistent;
        defer self.next += 1;
        return counts[self.next];
    }
};

test "one visitor accepts unrelated objects with disjoint methods" {
    const C = Codec(Rows);
    var layout: Layout(Rows) = .{};
    const view = layout.view(true);

    var observer: Observer = .{};
    try C.visit(.measure, &rows, &observer, view, limits, {});
    try t.expectEqual(3, observer.opened);
    try t.expectEqual(3, observer.closed);

    const block = try layout.allocate(t.allocator);
    defer t.allocator.free(block);
    var replay: Replay = .{};
    var result: Rows = undefined;
    try C.visit(.construct, &rows, &replay, view, limits, &result);
    try t.expectEqual(3, replay.next);
    try t.expectEqualDeep(rows, result);
    try layout.finish();
}

test "a scalar needs no workspace methods in either pass" {
    const C = Codec(u32);
    const value: u32 = 42;
    var result: u32 = undefined;
    try C.visit(.measure, &value, {}, {}, limits, {});
    try C.visit(.construct, &value, {}, {}, limits, &result);
    try t.expectEqual(value, result);
}
