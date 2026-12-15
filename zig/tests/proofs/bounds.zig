//! Summaries are cached per Zig type. Edges (including presence) stay in the
//! existing declaration validator. No ancestry, field position or list index
//! is part of a summary key.
const std = @import("std");
const facts = @import("../../src/facts.zig");
const Shape = facts.Shape;
const s = @import("workspace.zig");
const Widths = s.Widths;
const t = std.testing;

pub const Bound = struct {
    final: usize = 0,
    peak: usize = 0,
    pub fn known(n: usize) Bound {
        return .{ .final = n, .peak = n };
    }
    pub fn then(a: Bound, b: Bound) !Bound {
        return .{ .final = try s.add(a.final, b.final), .peak = @max(a.peak, try s.add(a.final, b.peak)) };
    }
    pub fn hold(child: Bound, w: usize, i: usize) !Bound {
        return .{ .final = try s.add(w, child.final), .peak = try s.add(try s.add(w, i), child.peak) };
    }
    pub fn repeat(child: Bound, n: usize) !Bound {
        if (n == 0) return .{};
        return .{ .final = try s.mul(n, child.final), .peak = try s.add(try s.mul(n - 1, child.final), child.peak) };
    }
    pub fn either(a: Bound, b: Bound) Bound {
        return .{ .final = @max(a.final, b.final), .peak = @max(a.peak, b.peak) };
    }
    pub fn unordered(a: Bound, b: Bound) !Bound {
        const total = try s.add(a.final, b.final);
        return .{ .final = total, .peak = try s.add(total, @max(a.peak - a.final, b.peak - b.final)) };
    }
};
fn merge(comptime a: []const type, comptime b: []const type) []const type {
    var result = a;
    outer: for (b) |E| {
        for (result) |T| if (E == T) continue :outer;
        result = result ++ .{E};
    }
    return result;
}
pub fn common(comptime U: type) bool {
    const fields = @typeInfo(U).@"union".field_types;
    for (fields) |P| if (P != fields[0]) return false;
    return true;
}
pub fn Graph(comptime T: type) type {
    return struct {
        const F = Shape(T);
        pub const classes: []const type = switch (F.kind) {
            .list => merge(&.{F.child}, Graph(F.child).classes),
            .array => if (F.length == 0) &.{} else Graph(F.child).classes,
            .optional => Graph(F.child).classes,
            .record, .tagged => blk: {
                var all: []const type = &.{};
                for (if (F.kind == .record) @typeInfo(T).@"struct".field_types else @typeInfo(T).@"union".field_types) |field| all = merge(all, Graph(field).classes);
                break :blk all;
            },
            else => &.{},
        };
        pub const pending: usize = switch (F.kind) {
            .list => 1 + Graph(F.child).pending,
            .array => if (F.length == 0) 0 else Graph(F.child).pending,
            .optional => Graph(F.child).pending,
            .record, .tagged => blk: {
                var max: usize = 0;
                for (if (F.kind == .record) @typeInfo(T).@"struct".field_types else @typeInfo(T).@"union".field_types) |field| max = @max(max, Graph(field).pending);
                break :blk max + @as(usize, @intFromBool(F.kind == .tagged and common(T)));
            },
            else => 0,
        };
        pub fn estimate(comptime w: Widths) ?Bound {
            return compute(w) catch null;
        }
        fn compute(comptime w: Widths) s.Error!?Bound {
            return switch (F.kind) {
                .text => Bound.known(w.pair()),
                .optional => Graph(F.child).estimate(w),
                .array => if (F.length == 0) Bound{} else try (Graph(F.child).estimate(w) orelse return null).repeat(F.length),
                .list => blk: {
                    const child = Graph(F.child).estimate(w) orelse return null;
                    if (child.final != 0) return null;
                    break :blk try child.hold(w.count.size(), w.offset.size());
                },
                .record, .tagged => blk: {
                    var total: Bound = .{};
                    const fields = if (F.kind == .record) @typeInfo(T).@"struct".field_types else @typeInfo(T).@"union".field_types;
                    for (fields) |field| {
                        const b = Graph(field).estimate(w) orelse return null;
                        total = if (F.kind == .record) try total.unordered(b) else total.either(b);
                    }
                    if (F.kind == .record) break :blk total;
                    break :blk try total.hold(w.ordinal(fields.len).size(), if (common(T)) w.offset.size() else 0);
                },
                else => Bound{},
            };
        }
    };
}

pub const Budget = struct { widths: Widths, bytes: usize, proven: bool };
pub fn automatic(comptime T: type, comptime limit: usize, comptime input_bound: usize) Budget {
    var w = Widths.packedFor(input_bound, limit);
    for ([_]s.Width{ .byte, .short, .word, .wide }) |i| {
        w.offset = i;
        const b = Graph(T).estimate(w) orelse break;
        if (b.peak <= limit and s.Width.forMax(b.peak -| 1).size() <= i.size())
            return .{ .widths = w, .bytes = b.peak, .proven = true };
    }
    return .{ .widths = Widths.packedFor(input_bound, limit), .bytes = limit, .proven = false };
}

test "bounded recording differs from bounded result and direct placement" {
    const Text = []const u8;
    const Two = struct { x: Text, y: Text };
    const Employee = struct { name: Text };
    try t.expectEqual(0, (comptime automatic(u32, 256, 65535)).bytes);
    try t.expectEqual(32, (comptime Graph(Two).estimate(.{})).?.peak);
    const One = struct { name: Text, list: []const f64 };
    try t.expectEqual(32, (comptime Graph(One).estimate(.{})).?.peak);
    try t.expectEqual(1, Graph([]Employee).pending);
    try t.expectEqual(null, comptime Graph([]Employee).estimate(.{}));
    try t.expect(!(comptime automatic([]Employee, 256, 65535)).proven);
    const A = union(enum) { x: struct {}, y: struct {} };
    try t.expectEqual(8, (comptime Graph(?A).estimate(.{})).?.final);
    try t.expectEqual(0, (comptime Graph([0][]Employee).estimate(.{})).?.peak);
    try t.expectEqual(2, (comptime automatic(struct { xs: [64]Text, ys: []u32 }, 512, 400)).widths.offset.size());
}
test "peak algebra distinguishes middle from last, repetition and arithmetic overflow" {
    const a = Bound.known(4);
    const early = try (try a.hold(1, 2)).then(a);
    const late = try (try a.repeat(2)).hold(1, 2);
    try t.expect(early.final == late.final and early.peak == 9 and late.peak == 11);
    const max = std.math.maxInt(usize);
    try t.expectError(error.SizeOverflow, a.repeat(max));
    try t.expectError(error.SizeOverflow, a.hold(max, 1));
    try t.expectEqual(0, (try Bound.known(max).repeat(0)).peak);
}
test "inclusive ceilings, maximum ordinal and maximum slot start" {
    for ([_]usize{ 255, 256, 65535, 65536 }, [_]usize{ 1, 2, 2, 4 }) |n, width| {
        const w = s.Width.forMax(n);
        try t.expectEqual(width, w.size());
        const m = Widths.packedFor(n, n + 1);
        try t.expectEqual(width, m.ordinal(n + 1).size());
        try t.expectEqual(width, m.offset.size());
        try t.expectEqual(@max(2, width), m.quoted.size());
        var buf: [8]u8 = undefined;
        var work = s.Work.fixed(&buf, .{});
        try work.append(w, n);
        var r: s.Reader = .{ .bytes = try work.seal() };
        try t.expectEqual(n, try r.take(w));
    }
}
fn Switch(comptime depth: usize, comptime flipped: bool) type {
    return if (depth == 0) struct { values: []const (if (flipped) f64 else u32) } else struct {
        step: union(enum) { keep: Switch(depth - 1, flipped), flip: Switch(depth - 1, !flipped) },
    };
}
test "ten keep or flip decisions yield two native classes and ten real choices" {
    @setEvalBranchQuota(100000);
    const T = Switch(10, false);
    facts.validate(T);
    try t.expectEqual(2, Graph(T).classes.len);
    try t.expect(Graph(T).classes[0] == u32 and Graph(T).classes[1] == f64);
    try t.expectEqual(88, (comptime Graph(T).estimate(.{})).?.final);
}
