//! Adversarial tests use a separate oracle. A run follows all stricter
//! alignments and exactly the earlier runs of its own alignment.
const std = @import("std");
const t = std.testing;
const Layout = @import("layout.zig").Layout;
const Wide = struct { value: u32 align(32) };
const Root = struct {
    wide: []const Wide,
    integers: []const u64,
    doubles: []const f64,
    odd: []const u17,
    tiny: []const u7,
    empty: []const void,
    title: []const u8,
};
const L = Layout(Root);
const Kind = enum { wide, integers, doubles, odd, tiny, empty };

fn element(comptime kind: Kind) type {
    return @typeInfo(@FieldType(Root, @tagName(kind))).pointer.child;
}

const Event = struct {
    kind: Kind,
    count: usize,
    stride: usize,
    alignment: usize,

    fn bytes(e: Event) usize {
        return e.count * e.stride;
    }
};

const Tree = struct {
    events: [40]Event = undefined, // 1 + 3 + 9 + 27
    len: usize = 0,
    budget: L.Budget = .{},

    fn generate(self: *Tree, rng: std.Random, depth: usize) error{Overflow}!void {
        const count = rng.uintLessThan(usize, 7);
        const kind = rng.enumValue(Kind);
        const slot = self.len;
        self.len += 1;
        if (depth < 3 and count != 0) {
            for (0..rng.uintLessThan(usize, 4)) |_| try self.generate(rng, depth + 1);
        }
        // Learn the count at close, record it at the original opening.
        switch (kind) {
            inline else => |k| {
                const E = element(k);
                self.events[slot] = .{ .kind = k, .count = count, .stride = @sizeOf(E), .alignment = @alignOf(E) };
                try self.budget.count(E, count);
            },
        }
    }

    fn check(self: *const Tree, l: *const L, i: usize, ptr: usize) !void {
        const e = self.events[i];
        var expected = @intFromPtr(l.block.ptr);
        for (self.events[0..self.len], 0..) |other, j| {
            if (other.alignment > e.alignment or (other.alignment == e.alignment and j < i))
                expected += other.bytes();
        }
        if (ptr != expected or ptr % e.alignment != 0) return error.WrongDestination;
    }
};

test "4,096 seeded reservation trees match independent offsets and exact sizes" {
    var prng = std.Random.DefaultPrng.init(0xaced_0017);
    const rng = prng.random();
    var buf: [8192]u8 align(32) = undefined;
    for (0..4096) |_| {
        var tree: Tree = .{};
        try tree.generate(rng, 0);
        tree.budget.text = rng.uintLessThan(usize, 64);
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        var l = try tree.budget.allocate(fba.allocator());
        var total: usize = 0;
        for (tree.events[0..tree.len], 0..) |e, i| {
            switch (e.kind) {
                inline else => |k| {
                    const rows = try l.claim(element(k), e.count);
                    try t.expectEqual(e.count, rows.len);
                    if (e.bytes() != 0) try tree.check(&l, i, @intFromPtr(rows.ptr));
                },
            }
            total += e.bytes();
        }
        try t.expectEqual(total + tree.budget.text, fba.end_index);
        if (tree.budget.text != 0) try t.expectEqual(@intFromPtr(&buf) + total, @intFromPtr(l.text.ptr));
        l.text = l.text[l.text.len..];
        try l.finish();
    }
}

test "bad counts, wrong buckets, shifted cursors and checked arithmetic" {
    var tree: Tree = .{ .len = 2 };
    tree.events[0] = .{ .kind = .integers, .count = 2, .stride = 8, .alignment = 8 };
    tree.events[1] = .{ .kind = .odd, .count = 4, .stride = 4, .alignment = 4 };
    try tree.budget.count(u64, 2);
    try tree.budget.count(u17, 4);
    var l = try tree.budget.allocate(t.allocator);
    defer t.allocator.free(l.block);
    try t.expectError(error.Inconsistent, l.claim(u64, 3));
    try t.expectError(error.Inconsistent, l.finish());
    const max = std.math.maxInt(usize);
    try t.expectError(error.Overflow, l.claim(u64, max));
    try t.expectError(error.Overflow, tree.budget.count(u64, max));
    try t.expectError(error.Overflow, tree.budget.count(u64, max / 8));
    tree.budget.text = max;
    try t.expectError(error.Overflow, tree.budget.total());

    // Swap two real, equally sized, sufficiently aligned runs. Even final
    // exhaustion succeeds. Only the independent address oracle catches it.
    std.mem.swap([]u8, &l.runs[1], &l.runs[2]);
    const wrong = try l.claim(u64, 2);
    try t.expectError(error.WrongDestination, tree.check(&l, 0, @intFromPtr(wrong.ptr)));
    _ = try l.claim(u17, 4);
    try l.finish();
    l.runs[1] = l.block[1..16];
    try t.expectError(error.Inconsistent, l.claim(u64, 1));
}
