const std = @import("std");
const t = std.testing;
const fixtures = @import("fixtures");
const types = fixtures.types;
const cases = @import("cases.zig");
const Case = cases.Case;
const ws = @import("workspace.zig");
const Workspace = ws.Workspace;
const placements = [_]ws.Placement{ .frame, .suffix };

fn check(work: anytype, c: *const Case, expected_peak: usize) !void {
    work.stats.targets = c.targets[0..c.patches];
    const facts = try work.record(c.events[0..c.len]);
    try t.expectEqual(c.count, facts.len);
    for (facts, c.facts[0..c.count]) |actual, expected| try t.expectEqual(expected, actual);
    try t.expectEqual(0, work.pending);
    try t.expectEqual(c.patches, work.stats.patches);
    try t.expectEqual(c.len, work.stats.steps);
    try t.expectEqual(c.max_depth, work.stats.max_pending);
    try t.expectEqual(expected_peak, work.stats.peak);
}

fn compare(c: *const Case) !void {
    inline for (placements) |p| {
        const peak = if (p == .frame) c.count else c.suffix_peak;
        var cells: [2048]u16 = undefined;
        const Fixed = Workspace(u16, p, .fixed, true);
        // Exhaust the full capacity range for small traces.
        for (0..peak) |size| {
            if (peak > 32 and size != 0 and size != peak - 1) continue;
            var w = Fixed{ .storage = cells[0..size] };
            w.stats.targets = c.targets[0..c.patches];
            try t.expectError(error.PlanFull, w.record(c.events[0..c.len]));
            try t.expectEqual(0, w.used);
            try t.expectEqual(0, w.pending);
            try t.expectEqual(0, (try w.record(&.{})).len);
        }
        for ([_]usize{ peak, peak + 1 }) |size| {
            var w = Fixed{ .storage = cells[0..size] };
            try check(&w, c, peak);
            try t.expectEqual(0, w.stats.growths);
        }

        var fail = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
        const a = fail.allocator();
        var list: std.ArrayList(u16) = .empty;
        defer list.deinit(a);
        var w = Workspace(u16, p, .expandable, true){ .storage = .{ .list = &list, .allocator = a } };
        try check(&w, c, peak);
        try t.expectEqual(fail.allocations, w.stats.growths);
        @memset(list.items, 0xdead);
        try check(&w, c, peak);
        try t.expectEqual(0, w.stats.growths);
    }
}

test "Alice and Bob: physical slots, live cells and growth traffic" {
    var c: Case = .{};
    c.add(cases.report, false);
    try t.expectEqualSlices(usize, &.{ 2, 3, 2 }, c.facts[0..c.count]);
    try t.expectEqualSlices(usize, &.{ 1, 2, 0 }, c.targets[0..c.patches]);
    try t.expectEqual(5, c.suffix_peak);
    try compare(&c);
    inline for (placements) |p| {
        const W = Workspace(u16, p, .expandable, true);
        var fail = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
        const a = fail.allocator();
        var list: std.ArrayList(u16) = .empty;
        defer list.deinit(a);
        var w = W{ .storage = .{ .list = &list, .allocator = a } };
        try check(&w, &c, if (p == .frame) 3 else 5);
        try t.expectEqual(2, w.stats.max_pending);
        try t.expectEqual(3, w.stats.growths);
        try t.expectEqual(2, w.stats.relocations);
        try t.expectEqual(if (p == .frame) 6 else 12, w.stats.copied_bytes);
        try t.expectEqual(if (p == .frame) 0 else 4, w.stats.shifted_bytes);
        try t.expectEqual(if (p == .frame) 4 else 8, list.items.len);
        try t.expectEqual(if (p == .frame) 16 else 0, @sizeOf(W.Slot) * w.stats.max_pending);
    }
}

test "shared bounded fixtures: nested lists, records and early or late tags" {
    inline for (.{ types.Point, types.Report, types.Tensor, types.Batch, types.Expression }) |T| {
        for (0..64) |seed| {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const value = try fixtures.generate(T, arena.allocator(), .{
                .seed = seed,
                .max_nodes = 96,
                .max_depth = 5,
                .escapes = true,
            });
            for ([_]bool{ false, true }) |late| {
                var c: Case = .{};
                c.add(value, late);
                try compare(&c);
            }
        }
    }
}

test "a union resolved between fields releases its index before the next list" {
    var c: Case = .{};
    const list = c.begin(1);
    const tag = c.begin(2);
    const first = c.begin(0);
    c.end(first);
    c.end(tag);
    const second = c.begin(7);
    c.end(second);
    c.end(list);
    try t.expectEqual(6, c.suffix_peak);
    try compare(&c);
}

// The first three holes are at 0, 2 and 4. The fourth is opened after
// closing the third. Every growth after the initial request must relocate.
fn nested() Case {
    var c: Case = .{};
    const outer = c.begin(5);
    c.known(1);
    const tag = c.begin(2);
    c.known(4);
    const child = c.begin(3);
    for (0..9) |n| c.known(n);
    c.end(child);
    c.end(tag);
    const last = c.begin(7);
    c.end(last);
    c.end(outer);
    return c;
}

test "relocate with unfinished counts and ordinals, fail every allocation, reuse after abort" {
    const c = nested();
    inline for (placements) |p| {
        const W = Workspace(u16, p, .expandable, true);
        const peak = if (p == .frame) c.count else c.suffix_peak;
        const growths = blk: {
            var fail = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
            const a = fail.allocator();
            var list: std.ArrayList(u16) = .empty;
            defer list.deinit(a);
            var w = W{ .storage = .{ .list = &list, .allocator = a } };
            try check(&w, &c, peak);
            try t.expectEqualSlices(u16, &.{ 5, 1, 2, 4, 3, 0, 1, 2, 3, 4, 5, 6, 7, 8, 7 }, list.items[0..w.used]);
            try t.expectEqual(3, w.stats.moved_with_pending);
            try t.expectEqual(w.stats.growths - 1, w.stats.relocations);
            break :blk w.stats.growths;
        };
        for (0..growths) |i| {
            var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = i, .resize_fail_index = 0 });
            const a = fail.allocator();
            var list: std.ArrayList(u16) = .empty;
            defer list.deinit(a);
            var w = W{ .storage = .{ .list = &list, .allocator = a } };
            w.stats.targets = c.targets[0..c.patches];
            try t.expectError(error.OutOfMemory, w.record(c.events[0..c.len]));
            try t.expect(fail.has_induced_failure);
            try t.expectEqual(i, w.stats.growths);
            try t.expectEqual(0, w.used);
            try t.expectEqual(0, w.pending);
            try t.expectEqual(list.items.len * 2, fail.allocated_bytes - fail.freed_bytes);

            // Exactly the same event must fail with a fixed span that size.
            var buf: [32]u16 = undefined;
            var fixed = Workspace(u16, p, .fixed, true){ .storage = buf[0..list.items.len] };
            fixed.stats.targets = c.targets[0..c.patches];
            try t.expectError(error.PlanFull, fixed.record(c.events[0..c.len]));
            try t.expectEqual(fixed.stats.steps, w.stats.steps);
            try t.expectEqual(fixed.stats.patches, w.stats.patches);

            // A separate call may reuse the backing after failure.
            fail.fail_index = std.math.maxInt(usize);
            @memset(list.items, 0xbeef);
            var other: Case = .{};
            other.add(cases.report, false);
            try check(&w, &other, if (p == .frame) 3 else 5);
            try check(&w, &c, peak);
        }
    }
}

test "overlap-safe shift inside spare capacity with three open slots" {
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    const a = fail.allocator();
    var list = try std.ArrayList(u16).initCapacity(a, 7);
    defer list.deinit(a);
    try list.resize(a, 6);
    var w = Workspace(u16, .suffix, .expandable, true){ .storage = .{ .list = &list, .allocator = a } };
    w.stats.targets = &.{ 2, 1, 0 };
    const facts = try w.record(&.{ .open, .open, .open, .{ .known = 4 }, .{ .close = 3 }, .{ .close = 2 }, .{ .close = 1 } });
    try t.expectEqualSlices(u16, &.{ 1, 2, 3, 4 }, facts);
    try t.expectEqual(0, w.stats.relocations);
    try t.expectEqual(6, w.stats.shifted_bytes);
    try t.expect(!fail.has_induced_failure);
}

test "1000 bounded lists: widths follow stored values, including suffix indices" {
    var c: Case = .{};
    for (0..1000) |i| c.end(c.begin(i % 101));
    var small: [1000]u7 = undefined;
    var frame = Workspace(u7, .frame, .fixed, true){ .storage = &small };
    try check(&frame, &c, 1000);
    try t.expectEqual(1000, @sizeOf(@TypeOf(small)));
    var large: [1001]u10 = undefined;
    var suffix = Workspace(u10, .suffix, .fixed, true){ .storage = &large };
    try check(&suffix, &c, 1001);
    try t.expectEqual(2002, @sizeOf(@TypeOf(large)));
    try t.expectEqual(1, c.max_depth);
}

test "255 fits, 256 fails: indices and facts have different width constraints" {
    const a = t.allocator;
    inline for (placements) |p| {
        var cells: [258]u8 = undefined;
        var fixed = Workspace(u8, p, .fixed, true){ .storage = &cells };
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(a);
        var growing = Workspace(u8, p, .expandable, true){ .storage = .{ .list = &list, .allocator = a } };
        inline for (.{ &fixed, &growing }) |w| {
            var c: Case = .{};
            for (0..256) |_| c.end(c.begin(255));
            try check(w, &c, if (p == .frame) 256 else 257);
            c.end(c.begin(0));
            if (p == .suffix) {
                try t.expectError(error.SizeOverflow, w.record(c.events[0..c.len]));
                try t.expectEqual(256, w.stats.patches);
            } else try check(w, &c, 257);
            try t.expectError(error.SizeOverflow, w.record(&.{.{ .known = 256 }}));
            w.stats.targets = &.{0};
            try t.expectError(error.SizeOverflow, w.record(&.{ .open, .{ .close = 256 } }));
            try t.expectEqual(0, w.used);
            try t.expectEqual(0, w.pending);
            try t.expectEqualSlices(u8, &.{255}, try w.record(&.{ .open, .{ .close = 255 } }));
        }
    }
}

test "observer catches a redirected live pop even when both counts match" {
    var cells: [4]u8 = undefined;
    var w = Workspace(u8, .suffix, .fixed, true){ .storage = &cells };
    w.stats.targets = &.{ 1, 0 };
    try w.open();
    try w.open();
    cells[2] = 0;
    try t.expectError(error.WrongSlot, w.resolve({}, 1));
    try t.expectEqual(0, cells[0]);
    try t.expectError(error.BadTrace, w.record(&.{.open}));
    try t.expectEqual(0, w.pending);
    try t.expectError(error.BadTrace, w.record(&.{.{ .close = 0 }}));
}

test {
    _ = @import("probe.zig");
}
