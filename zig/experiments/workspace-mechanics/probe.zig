//! Inspect with the normal LLVM optimizer. Keep observers out of both paths.
const ws = @import("workspace.zig");
const Frame = ws.Workspace(u16, .frame, .fixed, false);
const Suffix = ws.Workspace(u16, .suffix, .fixed, false);

// One outer list, one count per child. Both initial position and lengths
// are runtime inputs. Use an existing prefix to prevent folding its index.
fn shallow(w: anytype, counts: []const u16) !void {
    const root = try w.open();
    for (counts) |count| {
        const child = try w.open();
        try w.resolve(child, count);
    }
    try w.resolve(root, counts.len);
}

export fn frameShallow(w: *Frame, counts: [*]const u16, n: usize) bool {
    shallow(w, counts[0..n]) catch return false;
    return true;
}

export fn suffixShallow(w: *Suffix, counts: [*]const u16, n: usize) bool {
    shallow(w, counts[0..n]) catch return false;
    return true;
}

export fn frameNested(w: *Frame, events: [*]const ws.Event, n: usize) bool {
    _ = w.record(events[0..n]) catch return false;
    return true;
}

export fn suffixNested(w: *Suffix, events: [*]const ws.Event, n: usize) bool {
    _ = w.record(events[0..n]) catch return false;
    return true;
}

test "unobserved probes patch the same nonzero slots" {
    const t = @import("std").testing;
    const events = [_]ws.Event{ .{ .known = 42 }, .open, .open, .{ .close = 3 }, .open, .{ .close = 2 }, .{ .close = 2 } };
    inline for (.{ Frame, Suffix }) |W| {
        var cells: [6]u16 = @splat(42);
        var w = W{ .storage = &cells, .used = 1 };
        try shallow(&w, &.{ 3, 2 });
        try t.expectEqualSlices(u16, &.{ 42, 2, 3, 2 }, cells[0..w.used]);
        @memset(&cells, 0);
        try t.expectEqualSlices(u16, &.{ 42, 2, 3, 2 }, try w.record(&events));
    }
}
