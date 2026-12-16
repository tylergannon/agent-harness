//! Each set bit is a reachable native alignment in bytes. Inline values
//! already live in the root or their parent's stride. Text has its own tail.
const std = @import("std");
const t = std.testing;
const math = std.math;

fn discover(comptime T: type, comptime ancestors: []const type) usize {
    for (ancestors) |A| if (A == T) return 0;
    const path = ancestors ++ .{T};
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice or p.sentinel_ptr != null or
                (p.attrs.@"align" orelse @alignOf(p.child)) != @alignOf(p.child))
                @compileError("expected ordinary slices");
            if (p.child == u8 or @sizeOf(p.child) == 0) return 0;
            return @alignOf(p.child) | discover(p.child, path);
        },
        .array => |a| return if (a.len == 0) 0 else discover(a.child, path),
        .optional => |o| return discover(o.child, path),
        inline .@"struct", .@"union" => |info| {
            var mask: usize = 0;
            for (info.field_types) |F| mask |= discover(F, path);
            return mask;
        },
        else => return 0,
    }
}

pub fn Layout(comptime Root: type) type {
    const mask = comptime discover(Root, &.{});
    const n = @popCount(mask);
    return struct {
        const Self = @This();
        pub const alignments = blk: {
            var a: [n]usize = undefined;
            var remaining = mask;
            for (&a) |*item| {
                item.* = std.math.floorPowerOfTwo(usize, remaining);
                remaining ^= item.*;
            }
            break :blk a;
        };
        const max_align = if (n == 0) 1 else alignments[0];

        fn index(comptime E: type) usize {
            for (alignments, 0..) |a, i| if (a == @alignOf(E)) return i;
            @compileError("alignment absent from " ++ @typeName(Root));
        }

        pub const Budget = struct {
            bytes: [n]usize = @splat(0),
            text: usize = 0,

            pub fn count(b: *Budget, comptime E: type, len: usize) !void {
                if (@sizeOf(E) == 0) return;
                const i = comptime index(E);
                b.bytes[i] = try math.add(usize, b.bytes[i], try math.mul(usize, len, @sizeOf(E)));
            }

            pub fn total(b: Budget) !usize {
                var size = b.text;
                for (b.bytes) |len| size = try math.add(usize, size, len);
                return size;
            }

            pub fn allocate(b: Budget, allocator: std.mem.Allocator) !Self {
                const size = try b.total();
                const block = try allocator.alignedAlloc(u8, .fromByteUnits(max_align), size);
                var result: Self = .{ .block = block, .runs = undefined, .text = block };
                for (b.bytes, alignments, 0..) |len, a, i| {
                    if (len % a != 0) return error.Inconsistent;
                    result.runs[i] = result.text[0..len];
                    result.text = result.text[len..];
                }
                return result;
            }
        };

        // The test harness retains the base for independent address checks.
        block: []align(max_align) u8,
        runs: [n][]u8,
        text: []u8,

        pub fn claim(self: *Self, comptime E: type, count: usize) ![]E {
            if (count == 0) return &.{};
            if (@sizeOf(E) == 0) {
                const ptr: [*]E = undefined;
                return ptr[0..count];
            }
            const remaining = &self.runs[comptime index(E)];
            const bytes = try math.mul(usize, count, @sizeOf(E));
            if (bytes > remaining.len or @intFromPtr(remaining.ptr) % @alignOf(E) != 0)
                return error.Inconsistent;
            const start: [*]E = @ptrCast(@alignCast(remaining.ptr));
            remaining.* = remaining.*[bytes..];
            return start[0..count];
        }

        pub fn finish(self: Self) !void {
            for (self.runs) |run| if (run.len != 0) return error.Inconsistent;
            if (self.text.len != 0) return error.Inconsistent;
        }
    };
}

const Node = struct { children: []const Node };

test "only reachable slice element alignments need counters" {
    const Inline = struct { data: [128]u32, text: []const u8, empty: [0][]const f64 };
    const Variant = union(enum) { small: [2]?[]const u7, large: []const u32 };
    try t.expectEqual(0, Layout(Inline).alignments.len);
    try t.expectEqualSlices(usize, &.{ 4, 1 }, &Layout(Variant).alignments);
    try t.expectEqualSlices(usize, &.{8}, &Layout(Node).alignments);
    try t.expectEqualSlices(usize, &.{8}, &Layout([]const []const u8).alignments);
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const empty = try (Layout([2]u64).Budget{}).allocate(fail.allocator());
    try empty.finish();
    try t.expect(!fail.has_induced_failure);
}

test "reserve siblings before children sharing the same byte cursor" {
    const Person = struct { name: []const u8, scores: []const f64 };
    const Team = struct { members: []const Person };
    const Department = struct { teams: []const Team };
    var budget: Layout(Department).Budget = .{ .text = 13 };
    try budget.count(Team, 2);
    try budget.count(Person, 3);
    try budget.count(f64, 9);
    try t.expectEqual(213, try budget.total());
    var layout = try budget.allocate(t.allocator);
    defer t.allocator.free(layout.block);

    const teams = try layout.claim(Team, 2);
    const dept = Department{ .teams = teams };
    const names = [_][]const u8{ "Alice", "Bob", "Carol" };
    const counts = [_]usize{ 3, 2, 4 };
    const offsets = [_]usize{ 96, 120, 168 };
    const base = @intFromPtr(layout.block.ptr);
    var person: usize = 0;
    var score: f64 = 1;
    for (teams, [_]usize{ 2, 1 }) |*team, len| {
        const members = try layout.claim(Person, len);
        team.* = .{ .members = members };
        for (members) |*member| {
            const name = layout.text[0..names[person].len];
            @memcpy(name, names[person]);
            layout.text = layout.text[name.len..];
            const scores = try layout.claim(f64, counts[person]);
            try t.expectEqual(base + offsets[person], @intFromPtr(scores.ptr));
            for (scores) |*s| {
                s.* = score;
                score += 1;
            }
            member.* = .{ .name = name, .scores = scores };
            person += 1;
        }
    }
    try layout.finish();
    try t.expectEqualDeep(Department{ .teams = &.{
        .{ .members = &.{ .{ .name = "Alice", .scores = &.{ 1, 2, 3 } }, .{ .name = "Bob", .scores = &.{ 4, 5 } } } },
        .{ .members = &.{.{ .name = "Carol", .scores = &.{ 6, 7, 8, 9 } }} },
    } }, dept);
}

test "recursive edge terminates discovery, A and B precede C" {
    var budget: Layout(Node).Budget = .{};
    try budget.count(Node, 3);
    var layout = try budget.allocate(t.allocator);
    defer t.allocator.free(layout.block);
    const ab = try layout.claim(Node, 2);
    const root = Node{ .children = ab };
    const c = try layout.claim(Node, 1);
    ab[0] = .{ .children = c };
    ab[1] = .{ .children = &.{} };
    c[0] = .{ .children = &.{} };
    try layout.finish();
    try t.expectEqual(@intFromPtr(&root.children[1]) + @sizeOf(Node), @intFromPtr(root.children[0].children.ptr));
    try t.expectEqual(0, root.children[0].children[0].children.len);
}

test "209 byte example interleaves three types at alignment eight" {
    const Text = []const u8;
    const Finding = struct { line: u32, message: Text };
    const Answer = struct {
        findings: []const Finding,
        indices: []const u32,
        names: []const Text,
        scores: []const f64,
    };
    const pool = "firstsecondthirdAliceBobCarolDave1234";
    var b: Layout(Answer).Budget = .{ .text = pool.len };
    try b.count(Finding, 3);
    try b.count(u32, 5);
    try b.count(Text, 4);
    try b.count(f64, 2);
    try t.expectEqualSlices(usize, &.{ 152, 20 }, &b.bytes);
    try t.expectEqual(209, try b.total());
    var l = try b.allocate(t.allocator);
    defer t.allocator.free(l.block);
    const findings = try l.claim(Finding, 3);
    const indices = try l.claim(u32, 5);
    const names = try l.claim(Text, 4);
    const scores = try l.claim(f64, 2);
    const base = @intFromPtr(l.block.ptr);
    try t.expectEqual(base, @intFromPtr(findings.ptr));
    try t.expectEqual(base + 152, @intFromPtr(indices.ptr));
    try t.expectEqual(base + 72, @intFromPtr(names.ptr));
    try t.expectEqual(base + 136, @intFromPtr(scores.ptr));
    try t.expectEqual(base + 172, @intFromPtr(l.text.ptr));
    @memcpy(l.text, pool);
    const messages = [_]Text{ l.text[0..5], l.text[5..11], l.text[11..16] };
    for (findings, messages, 1..) |*row, message, i| row.* = .{ .line = @intCast(i), .message = message };
    @memcpy(indices, &[_]u32{ 1, 2, 3, 4, 5 });
    @memcpy(names, &[_]Text{ l.text[16..21], l.text[21..24], l.text[24..29], l.text[29..] });
    @memcpy(scores, &[_]f64{ 1.5, 2.5 });
    l.text = l.text[l.text.len..];
    try l.finish();
    const answer = Answer{ .findings = findings, .indices = indices, .names = names, .scores = scores };
    try t.expectEqualDeep(Answer{
        .findings = &.{
            .{ .line = 1, .message = "first" },
            .{ .line = 2, .message = "second" },
            .{ .line = 3, .message = "third" },
        },
        .indices = &.{ 1, 2, 3, 4, 5 },
        .names = &.{ "Alice", "Bob", "Carol", "Dave1234" },
        .scores = &.{ 1.5, 2.5 },
    }, answer);
}
