const std = @import("std");
const testing = std.testing;
const codec = @import("codec");
const fixtures = @import("fixtures");
const types = fixtures.types;

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    alloc_count: usize = 0,
    resize_count: usize = 0,
    remap_count: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resize_count += 1;
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remap_count += 1;
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

fn encodeToSlice(comptime T: type, allocator: std.mem.Allocator, value: T) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).encode(&out.writer, value);
    return try out.toOwnedSlice();
}

fn fuzzType(comptime T: type, seeds: usize, max_depth: usize, max_nodes: usize) !void {
    const C = codec.Codec(T);
    var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer gen_arena.deinit();

    var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
    defer ews.deinit();

    for (0..seeds) |i| {
        _ = gen_arena.reset(.retain_capacity);
        const opts = fixtures.Options{
            .seed = (@as(u64, i) *% 0x9e3779b97f4a7c15) ^ 0x517cc1b727220a95,
            .max_array_length = 6,
            .max_string_length = 48,
            .max_depth = max_depth,
            .max_nodes = max_nodes,
            .escapes = (i & 1) != 0,
            .unicode_escapes = (i & 2) != 0,
            .edge_values = (i & 4) != 0,
            .negative_zero = (i & 8) != 0,
            .scientific_floats = (i & 16) != 0,
            .tag_position = switch (i % 4) {
                0 => .random,
                1 => .first,
                2 => .middle,
                else => .last,
            },
        };

        const ex = try fixtures.emit(T, gen_arena.allocator(), opts);

        // Copy JSON into an exact-sized mutable heap buffer so we test unpadded tails
        // AND can poison it completely after decode.
        const wire_copy = try testing.allocator.dupe(u8, ex.json);
        defer testing.allocator.free(wire_copy);

        var out_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer out_arena.deinit();
        var counter = CountingAllocator{ .backing = out_arena.allocator() };

        const got = blk: {
            if (comptime C.Workspace.is_fixed) {
                var fws: C.Workspace = .{};
                defer fws.deinit();
                const val = if (i % 2 == 0)
                    try C.decodeWithWorkspace(counter.allocator(), &fws, wire_copy, null)
                else
                    try C.decodeWithWorkspace(counter.allocator(), &ews, wire_copy, null);
                // Poison local fixed workspace bytes before checking result
                @memset(std.mem.asBytes(&fws), 0xCD);
                break :blk val;
            } else {
                const val = try C.decodeWithWorkspace(counter.allocator(), &ews, wire_copy, null);
                break :blk val;
            }
        };

        // Verify <= 1 allocation, 0 resizes, 0 remaps
        try testing.expect(counter.alloc_count <= 1);
        try testing.expectEqual(@as(usize, 0), counter.resize_count);
        try testing.expectEqual(@as(usize, 0), counter.remap_count);

        // Poison the source input buffer and workspace scratch memory!
        @memset(wire_copy, 0xAA);
        if (ews.facts.items.len > 0) @memset(ews.facts.items, 0x55555555);
        if (ews.names.items.len > 0) @memset(ews.names.items, 0xBB);

        // Decoded value must survive source + scratch poisoning and deeply match expected value
        try testing.expectEqualDeep(ex.value, got);

        // Canonical encode -> decode -> encode stability
        const enc1 = try encodeToSlice(T, testing.allocator, got);
        defer testing.allocator.free(enc1);

        var out_arena2 = std.heap.ArenaAllocator.init(testing.allocator);
        defer out_arena2.deinit();
        const got2 = try C.decodeWithWorkspace(out_arena2.allocator(), &ews, enc1, null);
        try testing.expectEqualDeep(got, got2);

        const enc2 = try encodeToSlice(T, testing.allocator, got2);
        defer testing.allocator.free(enc2);
        try testing.expectEqualStrings(enc1, enc2);
    }
}

const FuzzMixedAlign = struct {
    a: u8,
    b: u64,
    c: []const u16,
    d: []const u8,
    e: []const i128_fallback,
    f: ?[]const u32,
    g: [3]u8,
    h: []const types.ZstUnit,
};
const i128_fallback = struct { x: f64, y: u64, z: u8 };

const FuzzBatchItem = union(enum) {
    empty_note: struct { code: u8 },
    message: struct { text: []const u8, scores: []const f32 },
    articles: types.Publication,
    department: types.Department,
};
const FuzzBatch = struct { results: []const FuzzBatchItem };

const FuzzMutable = struct {
    text: []u8,
    nums: []i17,
    opt_text: ?[]u8,
};

test "fuzz scalars, structs, fixed arrays, optionals, enums, mixed alignments, ZSTs" {
    try fuzzType(types.Point, 64, 4, 80);
    try fuzzType(types.Person, 64, 4, 80);
    try fuzzType(types.OddInts, 64, 4, 80);
    try fuzzType(types.Floats, 64, 4, 80);
    try fuzzType(types.Polygon, 48, 4, 80);
    try fuzzType(types.Tags, 48, 4, 80);
    try fuzzType(types.Article, 48, 4, 80);
    try fuzzType(types.Publication, 48, 4, 80);
    try fuzzType(types.WeeklyDigest, 32, 4, 80);
    try fuzzType(types.ZstHolder, 48, 4, 80);
    try fuzzType(types.SchemaRecord, 64, 4, 80);
    try fuzzType(FuzzMixedAlign, 48, 4, 80);
    try fuzzType(FuzzMutable, 48, 4, 80);
}

test "fuzz nested collections, matrices, unions, and TaggedReport" {
    try fuzzType(types.Employee, 48, 4, 80);
    try fuzzType(types.Department, 40, 4, 80);
    try fuzzType(types.Company, 40, 4, 80);
    try fuzzType(types.Committee, 40, 4, 80);
    try fuzzType(types.Matrix, 48, 4, 80);
    try fuzzType(types.Tensor, 32, 4, 80);
    try fuzzType(types.Report, 48, 4, 80);
    try fuzzType(types.Result, 64, 4, 80);
    try fuzzType(types.Batch, 48, 4, 80);
    try fuzzType(types.CustomTagged, 64, 4, 80);
    try fuzzType(types.TaggedReport, 64, 4, 80);
    try fuzzType(FuzzBatch, 48, 4, 80);
}

test "fuzz recursive types (Node, Expression, Left/Right) and Wide64" {
    try fuzzType(types.Node, 64, 5, 60);
    try fuzzType(types.Expression, 64, 5, 60);
    try fuzzType(types.Left, 64, 5, 60);
    try fuzzType(types.Right, 64, 5, 60);
    try fuzzType(types.Wide64, 24, 3, 40);
}
