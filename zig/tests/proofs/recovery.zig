//! Transaction and retry policy, parameterized over an attempt. The fixtures
//! use a direct text result, or stop a producer at a real resource boundary.
const std = @import("std");
const t = std.testing;
const Cursor = @import("../../src/cursor.zig");
const d = @import("../../src/diag.zig");
const region = @import("../../src/region.zig");
const Codec = @import("../../src/root.zig").Codec;
const Guard = @import("../../src/guard_test.zig");
const s = @import("workspace.zig");
const layout = @import("layout.zig");
const Visit = @import("visit.zig").Visit;
const Error = @import("text.zig").Error;
const automatic = @import("bounds.zig").automatic;
const Text = []const u8;
const Route = struct {
    recording: usize = 0,
    retries: usize = 0,
    diagnostics: usize = 0,
    inline_bytes: usize = 0,
};
pub fn Candidate(comptime T: type) type {
    return struct { value: T, used: usize };
}

// No reference to the failed attempt, including its workspace, crosses here.
fn aggregate(comptime T: type, tail: []u8, input: Text, diag: ?*d.Diagnostic) Error!Candidate(T) {
    var c: Cursor = .{ .input = input, .diag = diag };
    const plan = try region.measure(T, &c);
    const gap = if (plan.total == plan.text) 0 else try layout.padding(@intFromPtr(tail.ptr), 0, region.Plan(T).alignment);
    const end = try s.add(gap, plan.total);
    if (end > tail.len) return error.DestinationFull;
    var result: T = undefined;
    c.pos = 0;
    region.construct(T, &c, &plan, tail[gap..end], &result);
    return .{ .value = result, .used = end };
}

pub fn transaction(comptime T: type, r: *layout.Region, w: *s.Work, input: Text, diag: ?*d.Diagnostic, route: *Route, retry: bool, comptime attempt: anytype) Error!T {
    var lease = try r.begin();
    defer lease.release();
    try w.reset();
    defer w.abort();
    route.recording += 1;
    const result = attempt(lease.tail, w, input) catch |failure| blk: {
        w.abort();
        switch (failure) {
            error.PlanFull, error.DestinationFull => {
                if (!retry) return failure;
                route.retries += 1;
                break :blk try aggregate(T, lease.tail, input, diag);
            },
            error.ScratchAllocation, error.SizeOverflow, error.Invariant => return failure,
            else => {
                // Discard speculative precedence. A validator accepting this
                // input would contradict the attempt, so never publish it.
                route.diagnostics += 1;
                var c: Cursor = .{ .input = input, .diag = diag };
                _ = try region.measure(T, &c);
                return error.Invariant;
            },
        }
    };
    try lease.commit(result.used);
    return result.value;
}

pub fn auto(comptime T: type, comptime limit: usize, r: *layout.Region, input: Text, diag: ?*d.Diagnostic, route: *Route, comptime attempt: anytype) Error!T {
    if (input.len <= 65535) return budgeted(T, limit, 65535, r, input, diag, route, attempt);
    return budgeted(T, limit, std.math.maxInt(usize), r, input, diag, route, attempt);
}
fn budgeted(comptime T: type, comptime limit: usize, comptime max: usize, r: *layout.Region, input: Text, diag: ?*d.Diagnostic, route: *Route, comptime attempt: anytype) Error!T {
    const b = comptime automatic(T, limit, max);
    var scratch: [b.bytes]u8 = undefined;
    route.inline_bytes = b.bytes;
    var w = s.Work.fixed(&scratch, b.widths);
    return transaction(T, r, &w, input, diag, route, true, attempt);
}

fn directText(tail: []u8, w: *s.Work, input: Text) Error!Candidate(Text) {
    var p = Visit(Text, .capture).producer(w, tail);
    _ = try p.capture(input);
    return .{ .value = tail[0..p.sink.used], .used = p.sink.used };
}
const Pair = struct { title: Text, xs: []const u32 };
const wire = "{\"title\":\"abc\",\"xs\":[7,8]}";
fn untilLayout(tail: []u8, w: *s.Work, input: Text) Error!Candidate(Pair) {
    var p = Visit(Pair, .capture).producer(w, tail);
    _ = try p.capture(input);
    try p.rows.place(tail, p.sink.used);
    // This fixture exercises failure only. Reaching construction is a fault.
    return error.Invariant;
}
test "strict shortage, reclaimed eleven-byte aggregate and no retry on disagreement" {
    var data: [12]u8 align(4) = undefined;
    var r: layout.Region = .{ .storage = data[0..11] };
    var buf: [64]u8 = undefined;
    var w = s.Work.fixed(&buf, .{});
    var route: Route = .{};
    try t.expectError(error.DestinationFull, transaction(Pair, &r, &w, wire, null, &route, false, untilLayout));
    try t.expectEqualStrings("abc", data[0..3]);
    try t.expectEqual(0, r.end);
    route = .{};
    const value = try auto(Pair, 64, &r, wire, null, &route, untilLayout);
    try t.expectEqual(11, r.end);
    try t.expectEqual(1, route.recording);
    try t.expectEqual(1, route.retries);
    try t.expectEqualStrings("abc", value.title);
    try t.expectEqualSlices(u32, &.{ 7, 8 }, value.xs);
    r = .{ .storage = &data };
    route = .{};
    try t.expectError(error.Invariant, auto(Pair, 64, &r, wire, null, &route, untilLayout));
    try t.expectEqual(0, route.retries);
    try t.expectEqual(0, r.end);
}
test "automatic and explicit attempts, poisoned reuse, multiple answers and unaligned retry" {
    var data: [40]u8 align(8) = undefined;
    var r: layout.Region = .{ .storage = &data };
    var buf: [16]u8 = undefined;
    var w = s.Work.fixed(&buf, .{});
    var route: Route = .{};
    var input = "\"one\"".*;
    const a = try transaction(Text, &r, &w, &input, null, &route, false, directText);
    @memset(&input, 0xaa);
    @memset(&buf, 0xbb);
    const b = try transaction(Text, &r, &w, "\"two\"", null, &route, false, directText);
    const third = try auto(Text, 256, &r, "\"x\"", null, &route, directText);
    try t.expectEqual(4, route.inline_bytes);
    try t.expectEqual(7, r.end);
    const pair = try auto(Pair, 0, &r, wire, null, &route, untilLayout);
    try t.expectEqual(19, r.end);
    try t.expectEqual(1, route.retries);
    try t.expectEqual(4, route.recording);
    try t.expectError(error.TrailingData, transaction(Text, &r, &w, "\"rejected\"!", null, &route, false, directText));
    try t.expectEqual(19, r.end);
    try t.expectEqual(.dead, w.phase);
    try t.expectEqualStrings("one", a);
    try t.expectEqualStrings("two", b);
    try t.expectEqualStrings("x", third);
    try t.expectEqualStrings("abc", pair.title);
    try t.expectEqualSlices(u32, &.{ 7, 8 }, pair.xs);
    for ([_]Text{ a, b, third, pair.title }) |str| {
        var bytes: [16]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try Codec(Text).encode(&writer, str);
        try t.expectEqualStrings(str, writer.buffered()[1..][0..str.len]);
    }
}
test "resource errors and success preserve diagnostic and its backing storage" {
    var segs: [2]d.Segment = @splat(.{ .index = 99 });
    var diag: d.Diagnostic = .{ .storage = &segs, .reason = .Syntax, .offset = 55, .depth = 11, .path = &segs };
    var data: [3]u8 = undefined;
    var r: layout.Region = .{ .storage = &data };
    var route: Route = .{};
    var w = s.Work.fixed(&.{}, .{});
    try t.expectError(error.PlanFull, transaction(Text, &r, &w, "\"abc\"!", &diag, &route, false, directText));
    var grow = s.Work.growing(t.failing_allocator, 32, .{});
    defer grow.deinit();
    try t.expectError(error.ScratchAllocation, transaction(Text, &r, &grow, "\"abc\"", &diag, &route, false, directText));
    _ = try auto(Text, 0, &r, "\"abc\"", &diag, &route, directText);
    try t.expectError(error.DestinationFull, auto(Text, 16, &r, "\"extra\"", &diag, &route, directText));
    try t.expect(diag.offset == 55 and diag.depth == 11 and diag.reason == .Syntax and diag.path.ptr == &segs);
    for (segs) |seg| try t.expectEqual(99, seg.index);
    try t.expectError(error.TrailingData, auto(Text, 16, &r, "\"extra\"!", &diag, &route, directText));
    try t.expectEqual(7, diag.offset);
    try t.expectEqual(3, r.end);
}
fn invalidOnly(comptime T: type) type {
    return struct {
        fn run(tail: []u8, w: *s.Work, input: Text) Error!Candidate(T) {
            var p = Visit(T, .capture).producer(w, tail);
            _ = try p.capture(input);
            return error.Invariant;
        }
    };
}
test "invalid final value after text, canonical offset, truncated paths and no diagnostic" {
    const T = struct { events: []const union(enum) { add: struct { scores: []const u7 } } };
    const bad = " {\"events\":[{\"scores\":[2,999],\"type\":\"add\"}]}";
    var data: [128]u8 = undefined;
    var r: layout.Region = .{ .storage = &data };
    var route: Route = .{};
    var segs: [4]d.Segment = undefined;
    inline for (.{ 0, 64 }) |limit| {
        for ([_]usize{ 0, 1, 4 }) |n| {
            var diag: d.Diagnostic = .{ .storage = segs[0..n] };
            try t.expectError(error.OutOfRange, auto(T, limit, &r, bad, &diag, &route, invalidOnly(T).run));
            try t.expect(diag.offset == 25 and diag.depth == 4 and diag.path.len == n and diag.reason == .OutOfRange);
            if (n > 0) try t.expectEqualStrings("events", diag.path[0].field);
            if (n == 4) {
                try t.expectEqual(0, diag.path[1].index);
                try t.expectEqualStrings("scores", diag.path[2].field);
                try t.expectEqual(1, diag.path[3].index);
            }
        }
        try t.expectError(error.OutOfRange, auto(T, limit, &r, bad, null, &route, invalidOnly(T).run));
    }
    try t.expectEqual(4, route.diagnostics);
    try t.expectEqual(4, route.retries);
    const X = struct { a: ?bool };
    var diag: d.Diagnostic = .{ .storage = &segs };
    try t.expectError(error.DuplicateKey, auto(X, 0, &r, "{\"a\":null,\"\\u0061\":false}", &diag, &route, invalidOnly(X).run));
    try t.expectEqual(10, diag.offset);
    const Y = struct { title: Text, revision: u7 };
    const late = "{\"title\":\"" ++ @as([100]u8, @splat('x')) ++ "\",\"revision\":128}";
    try t.expectError(error.OutOfRange, auto(Y, 8, &r, late, &diag, &route, invalidOnly(Y).run));
    try t.expectEqualStrings(late[10..110], data[0..100]);
    try t.expectEqual(0, r.end);
}
test "ordinary allocator control makes one exact request after validation only" {
    var data: [11]u8 align(4) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&data);
    var guard: Guard = .{ .backing = fba.allocator() };
    const a = guard.allocator();
    try t.expectError(error.TrailingData, Codec(Pair).decode(a, wire ++ "!", null));
    _ = try Codec(Text).decode(a, "\"\"", null);
    _ = try Codec(u7).decode(a, "42", null);
    try t.expectEqual(0, guard.requests);
    _ = try Codec(Pair).decode(a, wire, null);
    try t.expect(guard.requests == 1 and guard.size == 11 and guard.alignment == 4);
}
