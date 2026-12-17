//! Wave 1A: codec.Map(V) unit, encode-bounds, UAF diagnostic, adversarial & fuzz tests.
const std = @import("std");
const testing = std.testing;
const codec = @import("codec");
const agent = @import("agent");

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    alloc_count: usize = 0,
    resize_count: usize = 0,
    remap_count: usize = 0,
    free_count: usize = 0,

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
        self.free_count += 1;
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

/// Wraps an allocator, poisons every freed slice with `0xFE`, and records freed ranges
/// so tests can prove no Diagnostic segment ever points into freed result memory.
const PoisoningAllocator = struct {
    backing: std.mem.Allocator,
    live_allocs: usize = 0,
    total_allocs: usize = 0,
    freed_ranges: [64]Range = undefined,
    freed_count: usize = 0,

    const Range = struct { start: usize, end: usize };

    fn allocator(self: *PoisoningAllocator) std.mem.Allocator {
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
        const self: *PoisoningAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live_allocs += 1;
        self.total_allocs += 1;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PoisoningAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PoisoningAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PoisoningAllocator = @ptrCast(@alignCast(ctx));
        if (self.freed_count < self.freed_ranges.len) {
            const start = @intFromPtr(memory.ptr);
            self.freed_ranges[self.freed_count] = .{ .start = start, .end = start + memory.len };
            self.freed_count += 1;
        }
        @memset(memory, 0xFE);
        self.live_allocs -= 1;
        self.backing.rawFree(memory, alignment, ret_addr);
    }

    fn overlapsFreed(self: *const PoisoningAllocator, slice: []const u8) bool {
        if (slice.len == 0) return false;
        const s = @intFromPtr(slice.ptr);
        const e = s + slice.len;
        for (self.freed_ranges[0..self.freed_count]) |r| {
            if (s < r.end and e > r.start) return true;
        }
        return false;
    }
};

fn makeSentinelDiag(storage: []codec.Segment) codec.Diagnostic {
    for (storage) |*s| s.* = .{ .index = 0xfeedface };
    return .{
        .storage = storage,
        .reason = .UnknownTag,
        .offset = 0xabcdef01,
        .path = storage[0..1],
        .depth = 777,
    };
}

fn expectDiagUntouched(d: codec.Diagnostic, storage: []const codec.Segment) !void {
    try testing.expectEqual(codec.Reason.UnknownTag, d.reason);
    try testing.expectEqual(@as(usize, 0xabcdef01), d.offset);
    try testing.expectEqual(@as(usize, 777), d.depth);
    try testing.expectEqual(@as(usize, 1), d.path.len);
    for (storage) |s| {
        try testing.expectEqual(codec.Segment{ .index = 0xfeedface }, s);
    }
}

fn encodeToSlice(comptime T: type, allocator: std.mem.Allocator, value: T) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).encode(&out.writer, value);
    return try out.toOwnedSlice();
}

fn schemaToSlice(comptime T: type, allocator: std.mem.Allocator, options: codec.SchemaOptions) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).writeSchema(&out.writer, options);
    return try out.toOwnedSlice();
}

// ============================================================================
// 1. Core Map(V) decode, encode, single-block allocation, and value isolation
// ============================================================================

test "map: empty map performs zero result allocations and round-trips" {
    const M = codec.Map(u32);
    const C = codec.Codec(M);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    var counter = CountingAllocator{ .backing = testing.allocator };
    const decoded = try C.decodeWithWorkspace(counter.allocator(), &ws, "  { \n\t } ", null);

    try testing.expectEqual(@as(usize, 0), counter.alloc_count);
    try testing.expectEqual(@as(usize, 0), decoded.len());
    try testing.expect(decoded.get("anything") == null);

    const encoded = try encodeToSlice(M, testing.allocator, decoded);
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings("{}", encoded);
}

test "map: scalars, escapes, unicode, empty key, long key, single-block & poison isolation" {
    const M = codec.Map([]const u8);
    const C = codec.Codec(M);

    // Build a key > 4 KiB to prove map keys do not rely on struct name_buf.
    const long_key = try testing.allocator.alloc(u8, 4500);
    defer testing.allocator.free(long_key);
    @memset(long_key, 'k');

    const json_buf = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"\":\"empty\",\"z\":\"last\",\"\\u0061\\nb\":\"line\\tbreak\",\"😀\":\"emoji\",\"{s}\":\"big\"}}",
        .{long_key},
    );
    defer testing.allocator.free(json_buf);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var counter = CountingAllocator{ .backing = arena.allocator() };

    var decoded: M = undefined;
    {
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        decoded = try C.decodeWithWorkspace(counter.allocator(), &ws, json_buf, null);
    }

    // Single exact result allocation; zero resizes/remaps.
    try testing.expectEqual(@as(usize, 1), counter.alloc_count);
    try testing.expectEqual(@as(usize, 0), counter.resize_count);
    try testing.expectEqual(@as(usize, 0), counter.remap_count);

    // Poison source JSON buffer after workspace is already freed.
    @memset(json_buf, 0xAA);

    try testing.expectEqual(@as(usize, 5), decoded.len());
    try testing.expectEqualStrings("", decoded.entries[0].key);
    try testing.expectEqualStrings("empty", decoded.entries[0].value);
    try testing.expectEqualStrings("z", decoded.entries[1].key);
    try testing.expectEqualStrings("last", decoded.entries[1].value);
    try testing.expectEqualStrings("a\nb", decoded.entries[2].key);
    try testing.expectEqualStrings("line\tbreak", decoded.entries[2].value);
    try testing.expectEqualStrings("😀", decoded.entries[3].key);
    try testing.expectEqualStrings("emoji", decoded.entries[3].value);
    try testing.expectEqualStrings(long_key, decoded.entries[4].key);
    try testing.expectEqualStrings("big", decoded.entries[4].value);

    // Lookup via .get()
    try testing.expectEqualStrings("empty", decoded.get("").?.*);
    try testing.expectEqualStrings("last", decoded.get("z").?.*);
    try testing.expectEqualStrings("line\tbreak", decoded.get("a\nb").?.*);
    try testing.expectEqualStrings("emoji", decoded.get("😀").?.*);
    try testing.expectEqualStrings("big", decoded.get(long_key).?.*);
    try testing.expect(decoded.get("missing") == null);

    // Deterministic entry-order preserving encode + re-decode round-trip.
    const encoded = try encodeToSlice(M, testing.allocator, decoded);
    defer testing.allocator.free(encoded);

    var ws2 = codec.ExpandableWorkspace(usize).init(testing.allocator);
    defer ws2.deinit();
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const decoded2 = try C.decodeWithWorkspace(arena2.allocator(), &ws2, encoded, null);
    try testing.expectEqual(decoded.len(), decoded2.len());
    for (decoded.entries, decoded2.entries) |a, b| {
        try testing.expectEqualStrings(a.key, b.key);
        try testing.expectEqualStrings(a.value, b.value);
    }
}

test "map: nullable, ZST, enum, and high-alignment (32/64) value types" {
    // Nullable values
    {
        const M = codec.Map(?i32);
        const C = codec.Codec(M);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const v = try C.decodeWithWorkspace(arena.allocator(), &ws, "{\"a\":-7,\"b\":null,\"c\":42}", null);
        try testing.expectEqual(@as(?i32, -7), v.get("a").?.*);
        try testing.expectEqual(@as(?i32, null), v.get("b").?.*);
        try testing.expectEqual(@as(?i32, 42), v.get("c").?.*);

        const enc = try encodeToSlice(M, testing.allocator, v);
        defer testing.allocator.free(enc);
        try testing.expectEqualStrings("{\"a\":-7,\"b\":null,\"c\":42}", enc);
    }

    // Zero-sized values (empty struct and [0]u8)
    {
        const Empty = struct {};
        const M = codec.Map(Empty);
        const C = codec.Codec(M);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const v = try C.decodeWithWorkspace(arena.allocator(), &ws, "{\"x\":{},\"y\":{}}", null);
        try testing.expectEqual(@as(usize, 2), v.len());
        try testing.expect(v.get("x") != null);
        try testing.expect(v.get("y") != null);

        const enc = try encodeToSlice(M, testing.allocator, v);
        defer testing.allocator.free(enc);
        try testing.expectEqualStrings("{\"x\":{},\"y\":{}}", enc);
    }

    // High-alignment values (align(32) and align(64))
    {
        const Aligned64 = struct { x: u64 align(64) };
        const M = codec.Map(Aligned64);
        const C = codec.Codec(M);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var counter = CountingAllocator{ .backing = arena.allocator() };

        const v = try C.decodeWithWorkspace(counter.allocator(), &ws, "{\"first\":{\"x\":11},\"second\":{\"x\":22}}", null);
        try testing.expectEqual(@as(usize, 1), counter.alloc_count);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(v.entries.ptr) % 64);
        try testing.expectEqual(@as(u64, 11), v.get("first").?.x);
        try testing.expectEqual(@as(u64, 22), v.get("second").?.x);
    }
}

test "map: FixedWorkspace succeeds when sized and fails with PlanFull without touching Diagnostic" {
    const M = codec.Map(u32);
    const C = codec.Codec(M);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // 0 cells -> PlanFull
    var zero_cells: [0]usize = .{};
    var empty_names: [0]u8 = .{};
    var small_ws = codec.FixedWorkspace(usize).init(&zero_cells, &empty_names);
    var segs: [4]codec.Segment = undefined;
    var d = makeSentinelDiag(&segs);
    try testing.expectError(error.PlanFull, C.decodeWithWorkspace(arena.allocator(), &small_ws, "{\"a\":1}", &d));
    try expectDiagUntouched(d, &segs);

    // 1 cell -> succeeds for flat Map(u32)
    var one_cell: [1]usize = undefined;
    var ok_ws = codec.FixedWorkspace(usize).init(&one_cell, &empty_names);
    const v = try C.decodeWithWorkspace(arena.allocator(), &ok_ws, "{\"a\":1,\"b\":2}", null);
    try testing.expectEqual(@as(usize, 2), v.len());
    try testing.expectEqual(@as(u32, 1), v.get("a").?.*);
    try testing.expectEqual(@as(u32, 2), v.get("b").?.*);
}

// ============================================================================
// 2. Nested structs, Sprint 0019 Usage & UserConfig shapes, unions & recursion
// ============================================================================

test "map: agent.Usage round-trip, single allocation, and schema" {
    const C = codec.Codec(agent.Usage);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var counter = CountingAllocator{ .backing = arena.allocator() };

    const input =
        \\{"models":{"gpt-6.2-sol":{"tokens":{"input":1200,"output":340,"reasoning":80,"cache":{"read":500,"write":0}},"cost_usd":0.0125},"claude-fable-5-2":{"tokens":{"input":50,"output":25,"reasoning":0,"cache":{"read":0,"write":10}}}}}
    ;

    const usage = try C.decodeWithWorkspace(counter.allocator(), &ws, input, null);
    try testing.expectEqual(@as(usize, 1), counter.alloc_count);
    try testing.expectEqual(@as(usize, 2), usage.models.len());

    const sol = usage.models.get("gpt-6.2-sol").?;
    try testing.expectEqual(@as(u64, 1200), sol.tokens.input);
    try testing.expectEqual(@as(u64, 340), sol.tokens.output);
    try testing.expectEqual(@as(u64, 80), sol.tokens.reasoning);
    try testing.expectEqual(@as(u64, 500), sol.tokens.cache.read);
    try testing.expectApproxEqAbs(@as(f64, 0.0125), sol.cost_usd.?, 1e-12);

    const fable = usage.models.get("claude-fable-5-2").?;
    try testing.expectEqual(@as(u64, 50), fable.tokens.input);
    try testing.expect(fable.cost_usd == null);

    const encoded = try encodeToSlice(agent.Usage, testing.allocator, usage);
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings(input, encoded);
}

test "map: UserConfig-shaped nested optional maps decode in one allocation and round-trip" {
    const ToolFilter = struct {
        allow: ?[]const []const u8 = null,
        deny: ?[]const []const u8 = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const RoleConfig = struct {
        model: ?[]const u8 = null,
        effort: ?agent.Effort = null,
        access: ?agent.Access = null,
        tools: ?ToolFilter = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const RouterConfig = struct {
        baseURL: []const u8,
        apiKeyEnv: []const u8,
        contextWindow: ?u64 = null,
        maxTokens: ?u64 = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const CompactionOverride = struct {
        reserveTokens: ?u64 = null,
        keepRecentTokens: ?u64 = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const CompactionConfig = struct {
        enabled: ?bool = null,
        reserveTokens: ?u64 = null,
        keepRecentTokens: ?u64 = null,
        modelOverrides: ?codec.Map(CompactionOverride) = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const UserConfig = struct {
        default: ?[]const u8 = null,
        providers: ?codec.Map([]const u8) = null,
        callers: ?codec.Map([]const u8) = null,
        roles: ?codec.Map(RoleConfig) = null,
        aliases: ?codec.Map([]const u8) = null,
        router: ?[]const u8 = null,
        routers: ?codec.Map(RouterConfig) = null,
        access: ?agent.Access = null,
        compaction: ?CompactionConfig = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };

    const C = codec.Codec(UserConfig);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    // 1. Completely empty config `{}` -> all null, 0 allocations.
    {
        var counter = CountingAllocator{ .backing = testing.allocator };
        const cfg = try C.decodeWithWorkspace(counter.allocator(), &ws, "{}", null);
        try testing.expectEqual(@as(usize, 0), counter.alloc_count);
        try testing.expect(cfg.providers == null);
        try testing.expect(cfg.roles == null);
        try testing.expect(cfg.compaction == null);
    }

    // 2. Populated config with multiple nested maps -> single exact allocation!
    const input =
        \\{
        \\  "default": "sol",
        \\  "providers": { "codex": "gpt-6.2-sol", "claude": "fable" },
        \\  "callers": { "shell": "sol" },
        \\  "roles": {
        \\    "reviewer": { "model": "sol", "effort": "high", "access": "read-only", "tools": { "allow": ["read", "grep"] } },
        \\    "builder": { "model": "fable", "access": "workspace" }
        \\  },
        \\  "aliases": { "fast": "sol-6.1" },
        \\  "routers": {
        \\    "local": { "baseURL": "http://127.0.0.1:8080/v1", "apiKeyEnv": "LOCAL_KEY", "maxTokens": 8192 }
        \\  },
        \\  "access": "full",
        \\  "compaction": {
        \\    "enabled": true,
        \\    "modelOverrides": { "gpt-6.2-sol": { "reserveTokens": 4096 } }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var counter = CountingAllocator{ .backing = arena.allocator() };
    const cfg = try C.decodeWithWorkspace(counter.allocator(), &ws, input, null);

    try testing.expectEqual(@as(usize, 1), counter.alloc_count);
    try testing.expectEqual(@as(usize, 0), counter.resize_count);
    try testing.expectEqual(@as(usize, 0), counter.remap_count);

    try testing.expectEqualStrings("gpt-6.2-sol", cfg.providers.?.get("codex").?.*);
    const rev = cfg.roles.?.get("reviewer").?;
    try testing.expectEqual(agent.Effort.high, rev.effort.?);
    try testing.expectEqual(agent.Access.@"read-only", rev.access.?);
    try testing.expectEqual(@as(usize, 2), rev.tools.?.allow.?.len);
    try testing.expectEqualStrings("read", rev.tools.?.allow.?[0]);
    try testing.expectEqual(@as(u64, 4096), cfg.compaction.?.modelOverrides.?.get("gpt-6.2-sol").?.reserveTokens.?);

    const enc = try encodeToSlice(UserConfig, testing.allocator, cfg);
    defer testing.allocator.free(enc);
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const cfg2 = try C.decodeWithWorkspace(arena2.allocator(), &ws, enc, null);
    try testing.expectEqualStrings("gpt-6.2-sol", cfg2.providers.?.get("codex").?.*);
    try testing.expectEqualStrings("http://127.0.0.1:8080/v1", cfg2.routers.?.get("local").?.baseURL);
}

test "map: nested Map(Map), slice of maps, array of maps, union with map arm, and recursive TreeNode" {
    // Nested Map(Map(u32))
    {
        const M = codec.Map(codec.Map(u32));
        const C = codec.Codec(M);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const v = try C.decodeWithWorkspace(arena.allocator(), &ws, "{\"a\":{\"x\":1,\"y\":2},\"b\":{}}", null);
        try testing.expectEqual(@as(u32, 2), v.get("a").?.get("y").?.*);
        try testing.expectEqual(@as(usize, 0), v.get("b").?.len());
    }

    // Slice of maps and fixed array of maps
    {
        const Holder = struct {
            list: []const codec.Map(u32),
            pair: [2]codec.Map(bool),
        };
        const C = codec.Codec(Holder);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var counter = CountingAllocator{ .backing = arena.allocator() };

        const v = try C.decodeWithWorkspace(
            counter.allocator(),
            &ws,
            "{\"list\":[{\"a\":1},{},{\"b\":2}],\"pair\":[{\"ok\":true},{\"no\":false}]}",
            null,
        );
        try testing.expectEqual(@as(usize, 1), counter.alloc_count);
        try testing.expectEqual(@as(usize, 3), v.list.len);
        try testing.expectEqual(@as(u32, 1), v.list[0].get("a").?.*);
        try testing.expectEqual(@as(usize, 0), v.list[1].len());
        try testing.expectEqual(@as(u32, 2), v.list[2].get("b").?.*);
        try testing.expect(v.pair[0].get("ok").?.*);
        try testing.expect(!v.pair[1].get("no").?.*);
    }

    // Tagged union with fixed arm and map arm (both early and late discriminator)
    {
        const U = union(enum) {
            fixed: struct { n: u32 },
            mapped: struct { attrs: codec.Map([]const u8) },
        };
        const C = codec.Codec(U);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const val1 = try C.decodeWithWorkspace(arena.allocator(), &ws, "{\"type\":\"fixed\",\"n\":9}", null);
        try testing.expectEqual(@as(u32, 9), val1.fixed.n);

        // Late discriminator after map payload!
        const val2 = try C.decodeWithWorkspace(
            arena.allocator(),
            &ws,
            "{\"attrs\":{\"k\":\"v\"},\"type\":\"mapped\"}",
            null,
        );
        try testing.expectEqualStrings("v", val2.mapped.attrs.get("k").?.*);
    }

    // Recursive struct through Map(Self)
    {
        const TreeNode = struct {
            const Self = @This();
            label: []const u8,
            children: codec.Map(Self),
        };
        const C = codec.Codec(TreeNode);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var counter = CountingAllocator{ .backing = arena.allocator() };

        const json = "{\"label\":\"root\",\"children\":{\"left\":{\"label\":\"L\",\"children\":{}},\"right\":{\"label\":\"R\",\"children\":{\"leaf\":{\"label\":\"leaf\",\"children\":{}}}}}}";
        const tree = try C.decodeWithWorkspace(counter.allocator(), &ws, json, null);
        try testing.expectEqual(@as(usize, 1), counter.alloc_count);
        try testing.expectEqualStrings("root", tree.label);
        try testing.expectEqualStrings("leaf", tree.children.get("right").?.children.get("leaf").?.label);

        const enc = try encodeToSlice(TreeNode, testing.allocator, tree);
        defer testing.allocator.free(enc);
        try testing.expectEqualStrings(json, enc);
    }
}

// ============================================================================
// 3. Duplicate key detection (Pass 2, plain & escaped) and max_entries bounds
// ============================================================================

test "map: duplicate keys (plain, escaped, unicode surrogate, empty) rejected with exact offset and index path" {
    const M = codec.Map(u32);
    const C = codec.Codec(M);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    const cases = [_]struct {
        input: []const u8,
        expected_index: usize,
        expected_offset: usize,
    }{
        .{ .input = "{\"a\":1,\"a\":2}", .expected_index = 1, .expected_offset = 7 },
        .{ .input = "{\"a\":1,\"b\":2,\"c\":3,\"a\":4}", .expected_index = 3, .expected_offset = 19 },
        .{ .input = "{\"reviewer\":1,\"\\u0072eviewer\":2}", .expected_index = 1, .expected_offset = 14 },
        .{ .input = "{\"a\\nb\":1,\"a\\u000ab\":2}", .expected_index = 1, .expected_offset = 10 },
        .{ .input = "{\"/\":1,\"\\/\":2}", .expected_index = 1, .expected_offset = 7 },
        .{ .input = "{\"😀\":1,\"\\uD83D\\uDE00\":2}", .expected_index = 1, .expected_offset = 10 },
        .{ .input = "{\"\":1,\"\":2}", .expected_index = 1, .expected_offset = 6 },
    };

    for (cases) |tc| {
        var segs: [8]codec.Segment = undefined;
        var d: codec.Diagnostic = .{ .storage = &segs };
        try testing.expectError(
            error.DuplicateKey,
            C.decodeWithWorkspace(testing.allocator, &ws, tc.input, &d),
        );
        try testing.expectEqual(codec.Reason.DuplicateKey, d.reason);
        try testing.expectEqual(tc.expected_offset, d.offset);
        try testing.expectEqual(@as(u8, '"'), tc.input[d.offset]);
        try testing.expectEqual(@as(usize, 1), d.depth);
        try testing.expectEqual(@as(usize, 1), d.path.len);
        try testing.expectEqual(codec.Segment{ .index = tc.expected_index }, d.path[0]);
    }
}

test "map: exact max_entries (256) succeeds; 257 fails MaxItemsExceeded; 256+trailing comma fails Syntax" {
    const M = codec.Map(u32);
    const C = codec.Codec(M);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    // Build 256-entry valid JSON object.
    var buf256 = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf256.deinit();
    try buf256.writer.writeByte('{');
    for (0..M.max_entries) |i| {
        if (i != 0) try buf256.writer.writeByte(',');
        try buf256.writer.print("\"k{d}\":{d}", .{ i, i });
    }
    try buf256.writer.writeByte('}');

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ok256 = try C.decodeWithWorkspace(arena.allocator(), &ws, buf256.written(), null);
    try testing.expectEqual(@as(usize, 256), ok256.len());
    try testing.expectEqual(@as(u32, 0), ok256.get("k0").?.*);
    try testing.expectEqual(@as(u32, 128), ok256.get("k128").?.*);
    try testing.expectEqual(@as(u32, 255), ok256.get("k255").?.*);

    // Round-trip encode of 256 entries succeeds!
    const reencoded = try encodeToSlice(M, testing.allocator, ok256);
    defer testing.allocator.free(reencoded);
    try testing.expectEqualStrings(buf256.written(), reencoded);

    // 257th entry fails with MaxItemsExceeded at index 256 and exact opening quote offset.
    var buf257 = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf257.deinit();
    const without_close = buf256.written()[0 .. buf256.written().len - 1];
    try buf257.writer.writeAll(without_close);
    try buf257.writer.writeByte(',');
    const expected_offset = buf257.written().len;
    try buf257.writer.writeAll("\"k256\":256}");

    var segs: [4]codec.Segment = undefined;
    var d: codec.Diagnostic = .{ .storage = &segs };
    try testing.expectError(
        error.MaxItemsExceeded,
        C.decodeWithWorkspace(testing.allocator, &ws, buf257.written(), &d),
    );
    try testing.expectEqual(codec.Reason.MaxItemsExceeded, d.reason);
    try testing.expectEqual(expected_offset, d.offset);
    try testing.expectEqual(@as(u8, '"'), buf257.written()[d.offset]);
    try testing.expectEqual(@as(usize, 1), d.path.len);
    try testing.expectEqual(codec.Segment{ .index = 256 }, d.path[0]);

    // 256 entries + trailing comma must fail with Syntax (not MaxItemsExceeded).
    var buf_trailing = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf_trailing.deinit();
    try buf_trailing.writer.writeAll(without_close);
    try buf_trailing.writer.writeAll(",}");
    try testing.expectError(
        error.Syntax,
        C.decodeWithWorkspace(testing.allocator, &ws, buf_trailing.written(), &d),
    );
    try testing.expectEqual(codec.Reason.Syntax, d.reason);

    // 256 entries where the 256th duplicates entry 0 fails with DuplicateKey at index 255.
    var buf_dup256 = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf_dup256.deinit();
    try buf_dup256.writer.writeByte('{');
    for (0..M.max_entries - 1) |i| {
        if (i != 0) try buf_dup256.writer.writeByte(',');
        try buf_dup256.writer.print("\"k{d}\":{d}", .{ i, i });
    }
    try buf_dup256.writer.writeByte(',');
    const dup_offset = buf_dup256.written().len;
    try buf_dup256.writer.writeAll("\"k0\":999}");
    try testing.expectError(
        error.DuplicateKey,
        C.decodeWithWorkspace(testing.allocator, &ws, buf_dup256.written(), &d),
    );
    try testing.expectEqual(codec.Reason.DuplicateKey, d.reason);
    try testing.expectEqual(dup_offset, d.offset);
    try testing.expectEqual(codec.Segment{ .index = 255 }, d.path[0]);
}

// ============================================================================
// 4. P0 UAF-free Diagnostic poison test (survives errdefer free + poisoning)
// ============================================================================

test "map: UAF-free Diagnostic survives result-block errdefer poisoning across Pass-2 errors" {
    const Inner = struct { count: u8 };
    const Outer = struct {
        models: codec.Map(Inner),
    };
    const C = codec.Codec(Outer);

    // Case A: Pass-2 DuplicateKey inside struct-nested map.
    {
        const input_copy = try testing.allocator.dupe(
            u8,
            "{\"models\":{\"alpha\":{\"count\":1},\"\\u0061lpha\":{\"count\":2}}}",
        );
        defer testing.allocator.free(input_copy);
        const expected_offset = std.mem.indexOf(u8, input_copy, "\"\\u0061lpha\"").?;

        var poison = PoisoningAllocator{ .backing = testing.allocator };
        var segs: [8]codec.Segment = undefined;
        var d: codec.Diagnostic = .{ .storage = &segs };

        {
            var ws = C.Workspace.init(testing.allocator);
            defer ws.deinit();
            try testing.expectError(
                error.DuplicateKey,
                C.decodeWithWorkspace(poison.allocator(), &ws, input_copy, &d),
            );
        }

        // Result block WAS allocated during Pass 2 and freed + poisoned by errdefer!
        try testing.expect(poison.total_allocs == 1);
        try testing.expectEqual(@as(usize, 0), poison.live_allocs);

        // Poison the input buffer too so no segment can survive via borrowed input memory.
        @memset(input_copy, 0xCC);

        try testing.expectEqual(codec.Reason.DuplicateKey, d.reason);
        try testing.expectEqual(expected_offset, d.offset);
        try testing.expectEqual(@as(usize, 2), d.depth);
        try testing.expectEqual(@as(usize, 2), d.path.len);

        // Path must be [.field("models"), .index(1)] — static comptime field + integer index only.
        try testing.expectEqualStrings("models", d.path[0].field);
        try testing.expect(!poison.overlapsFreed(d.path[0].field));
        try testing.expectEqual(codec.Segment{ .index = 1 }, d.path[1]);
    }

    // Case B: Pass-2 OutOfRange on nested struct field inside map value.
    {
        const input_copy = try testing.allocator.dupe(
            u8,
            "{\"models\":{\"ok\":{\"count\":5},\"overflow\":{\"count\":999}}}",
        );
        defer testing.allocator.free(input_copy);
        const expected_offset = std.mem.indexOf(u8, input_copy, "999").?;

        var poison = PoisoningAllocator{ .backing = testing.allocator };
        var segs: [8]codec.Segment = undefined;
        var d: codec.Diagnostic = .{ .storage = &segs };

        {
            var ws = C.Workspace.init(testing.allocator);
            defer ws.deinit();
            try testing.expectError(
                error.OutOfRange,
                C.decodeWithWorkspace(poison.allocator(), &ws, input_copy, &d),
            );
        }

        try testing.expect(poison.total_allocs == 1);
        try testing.expectEqual(@as(usize, 0), poison.live_allocs);
        @memset(input_copy, 0xDD);

        try testing.expectEqual(codec.Reason.OutOfRange, d.reason);
        try testing.expectEqual(expected_offset, d.offset);
        try testing.expectEqual(@as(usize, 3), d.depth);
        try testing.expectEqual(@as(usize, 3), d.path.len);
        try testing.expectEqualStrings("models", d.path[0].field);
        try testing.expect(!poison.overlapsFreed(d.path[0].field));
        try testing.expectEqual(codec.Segment{ .index = 1 }, d.path[1]);
        try testing.expectEqualStrings("count", d.path[2].field);
        try testing.expect(!poison.overlapsFreed(d.path[2].field));
    }

    // Case C: Truncated Diagnostic.storage on nested Map(Map(u32)) Pass-2 DuplicateKey.
    {
        const Nested = codec.Map(codec.Map(u32));
        const NC = codec.Codec(Nested);
        var poison = PoisoningAllocator{ .backing = testing.allocator };
        var ws = NC.Workspace.init(testing.allocator);
        defer ws.deinit();

        var small_segs: [1]codec.Segment = undefined;
        var d: codec.Diagnostic = .{ .storage = &small_segs };
        const inp = "{\"outer\":{\"k\":1,\"k\":2}}";
        try testing.expectError(
            error.DuplicateKey,
            NC.decodeWithWorkspace(poison.allocator(), &ws, inp, &d),
        );
        try testing.expectEqual(@as(usize, 0), poison.live_allocs);
        try testing.expectEqual(codec.Reason.DuplicateKey, d.reason);
        try testing.expectEqual(@as(usize, 2), d.depth);
        try testing.expectEqual(@as(usize, 1), d.path.len);
        try testing.expectEqual(codec.Segment{ .index = 0 }, d.path[0]);
        try testing.expectEqual(@as(usize, 16), d.offset);
    }
}

// ============================================================================
// 5. Encode-side validation (DuplicateKey, MaxItemsExceeded, InvalidText, NonFinite, DepthLimit)
// ============================================================================

test "map: encode rejects DuplicateKey, MaxItemsExceeded, InvalidText, NonFinite, and DepthLimit" {
    const M = codec.Map(u32);
    const C = codec.Codec(M);

    // DuplicateKey (adjacent, non-adjacent, empty)
    {
        const dup_cases = [_][]const M.Entry{
            &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } },
            &.{ .{ .key = "a", .value = 1 }, .{ .key = "b", .value = 2 }, .{ .key = "a", .value = 3 } },
            &.{ .{ .key = "", .value = 1 }, .{ .key = "", .value = 2 } },
        };
        for (dup_cases) |entries| {
            var buf: [256]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try testing.expectError(error.DuplicateKey, C.encode(&w, .{ .entries = entries }));
            // Map pre-validation catches duplicates before emitting any bytes for this map.
            try testing.expectEqual(@as(usize, 0), w.end);
        }
    }

    // MaxItemsExceeded (> 256 entries)
    {
        var entries: [M.max_entries + 1]M.Entry = undefined;
        var key_storage: [M.max_entries + 1][8]u8 = undefined;
        for (0..entries.len) |i| {
            const k = std.fmt.bufPrint(&key_storage[i], "k{d}", .{i}) catch unreachable;
            entries[i] = .{ .key = k, .value = @intCast(i) };
        }
        var buf: [8192]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try testing.expectError(error.MaxItemsExceeded, C.encode(&w, .{ .entries = &entries }));
        try testing.expectEqual(@as(usize, 0), w.end);
    }

    // InvalidText (invalid UTF-8 key)
    {
        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try testing.expectError(
            error.InvalidText,
            C.encode(&w, .{ .entries = &.{.{ .key = "\xff", .value = 1 }} }),
        );
        try testing.expectEqual(@as(usize, 0), w.end);
    }

    // NonFinite float value
    {
        const MF = codec.Map(f64);
        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try testing.expectError(
            error.NonFinite,
            codec.Codec(MF).encode(&w, .{ .entries = &.{.{ .key = "nan", .value = std.math.nan(f64) }} }),
        );
    }

    // DepthLimit (> max_depth recursive map)
    {
        const Rec = struct {
            const Self = @This();
            m: codec.Map(Self),
        };
        var nodes: [codec.max_depth + 2]Rec = undefined;
        var entry_slots: [codec.max_depth + 2][1]codec.Map(Rec).Entry = undefined;
        nodes[nodes.len - 1] = .{ .m = .{} };
        var idx: usize = nodes.len - 1;
        while (idx > 0) {
            idx -= 1;
            entry_slots[idx] = .{.{ .key = "a", .value = nodes[idx + 1] }};
            nodes[idx] = .{ .m = .{ .entries = &entry_slots[idx] } };
        }
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        try testing.expectError(error.DepthLimit, codec.Codec(Rec).encode(&out.writer, nodes[0]));
    }
}

// ============================================================================
// 6. Schema emission
// ============================================================================

test "map: schema emits exact additionalProperties for root, optional, nested, and recursive maps" {
    // Root Map(u32)
    {
        const s = try schemaToSlice(codec.Map(u32), testing.allocator, .{});
        defer testing.allocator.free(s);
        try testing.expectEqualStrings(
            "{\"type\":\"object\",\"additionalProperties\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":4294967295}}",
            s,
        );
    }

    // Struct with described required map + optional map
    {
        const S = struct {
            pub const json_schema = .{
                .require_nullable_fields = false,
                .fields = .{
                    .env = .{ .description = "Env vars" },
                },
            };
            env: codec.Map([]const u8),
            flags: ?codec.Map(bool) = null,
        };
        const s = try schemaToSlice(S, testing.allocator, .{});
        defer testing.allocator.free(s);
        try testing.expectEqualStrings(
            "{\"type\":\"object\",\"properties\":{\"env\":{\"description\":\"Env vars\",\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}},\"flags\":{\"anyOf\":[{\"type\":\"object\",\"additionalProperties\":{\"type\":\"boolean\"}},{\"type\":\"null\"}]}},\"required\":[\"env\"],\"additionalProperties\":false}",
            s,
        );
    }

    // Nested Map(Map(bool))
    {
        const s = try schemaToSlice(codec.Map(codec.Map(bool)), testing.allocator, .{});
        defer testing.allocator.free(s);
        try testing.expectEqualStrings(
            "{\"type\":\"object\",\"additionalProperties\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"boolean\"}}}",
            s,
        );
    }

    // Recursive TreeNode via Map(Self) emits $defs/$ref
    {
        const TreeNode = struct {
            const Self = @This();
            children: codec.Map(Self),
        };
        const s = try schemaToSlice(TreeNode, testing.allocator, .{});
        defer testing.allocator.free(s);
        // Verify valid JSON and contains "$defs" and "additionalProperties":{"$ref":"#/$defs/
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
        defer parsed.deinit();
        try testing.expect(std.mem.indexOf(u8, s, "\"$defs\"") != null);
        try testing.expect(std.mem.indexOf(u8, s, "\"additionalProperties\":{\"$ref\":\"#/$defs/") != null);
    }

    // agent.Usage schema parses cleanly as valid JSON
    {
        const s = try schemaToSlice(agent.Usage, testing.allocator, .{});
        defer testing.allocator.free(s);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
        defer parsed.deinit();
        const models_schema = parsed.value.object.get("properties").?.object.get("models").?.object;
        try testing.expectEqualStrings("object", models_schema.get("type").?.string);
        try testing.expect(models_schema.get("additionalProperties").? == .object);
    }
}

// ============================================================================
// 7. Adversarial inputs, depth bombs, OOM injection, and randomized fuzzing
// ============================================================================

test "map: adversarial malformed inputs return clean WireErrors with 0 leaks" {
    const M = codec.Map(u32);
    const C = codec.Codec(M);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    const cases = [_]struct { input: []const u8, err: codec.DecodeError }{
        .{ .input = "", .err = error.Syntax },
        .{ .input = "{", .err = error.Syntax },
        .{ .input = "{,}", .err = error.Syntax },
        .{ .input = "{1:2}", .err = error.Syntax },
        .{ .input = "{\"a\":1,}", .err = error.Syntax },
        .{ .input = "{\"a\" 1}", .err = error.Syntax },
        .{ .input = "{\"a\":}", .err = error.Syntax },
        .{ .input = "{\"a\":1 \"b\":2}", .err = error.Syntax },
        .{ .input = "[]", .err = error.Syntax },
        .{ .input = "null", .err = error.Syntax },
        .{ .input = "{\"a\":1} trailing", .err = error.TrailingData },
        .{ .input = "{\"\\q\":1}", .err = error.InvalidText },
        .{ .input = "{\"a\x01\":1}", .err = error.InvalidText },
        .{ .input = "{\"\\uD800\":1}", .err = error.InvalidText },
        .{ .input = "{\"\xff\":1}", .err = error.InvalidText },
        .{ .input = "{\"unterminated", .err = error.Syntax },
        .{ .input = "{\"a\":999999999999999999999}", .err = error.OutOfRange },
    };

    for (cases) |tc| {
        var segs: [4]codec.Segment = undefined;
        var d: codec.Diagnostic = .{ .storage = &segs };
        try testing.expectError(tc.err, C.decodeWithWorkspace(testing.allocator, &ws, tc.input, &d));
    }
}

test "map: 10,000-deep recursive map nesting bomb returns DepthLimit without touching Diagnostic" {
    const Rec = struct {
        const Self = @This();
        m: codec.Map(Self),
    };
    const C = codec.Codec(Rec);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    const pat = "{\"m\":{\"a\":";
    const depth_count: usize = 5000;
    const bomb = try testing.allocator.alloc(u8, pat.len * depth_count);
    defer testing.allocator.free(bomb);
    for (0..depth_count) |i| {
        @memcpy(bomb[i * pat.len .. (i + 1) * pat.len], pat);
    }

    var segs: [8]codec.Segment = undefined;
    var d = makeSentinelDiag(&segs);
    try testing.expectError(error.DepthLimit, C.decodeWithWorkspace(testing.allocator, &ws, bomb, &d));
    try expectDiagUntouched(d, &segs);
}

test "map: OOM fault injection on result and scratch allocators leaks zero bytes and leaves Diagnostic untouched" {
    const M = codec.Map(codec.Map([]const u8));
    const C = codec.Codec(M);
    const input = "{\"a\":{\"k1\":\"v1\",\"k2\":\"v2\"},\"b\":{\"k3\":\"v3\"}}";

    // Result allocator OOM at alloc 0
    {
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        var segs: [4]codec.Segment = undefined;
        var d = makeSentinelDiag(&segs);
        try testing.expectError(error.OutOfMemory, C.decodeWithWorkspace(failing.allocator(), &ws, input, &d));
        try expectDiagUntouched(d, &segs);
    }

    // Scratch workspace allocator OOM at alloc 0
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        var ws = C.Workspace.init(failing.allocator());
        defer ws.deinit();
        var segs: [4]codec.Segment = undefined;
        var d = makeSentinelDiag(&segs);
        try testing.expectError(error.OutOfMemory, C.decodeWithWorkspace(testing.allocator, &ws, input, &d));
        try expectDiagUntouched(d, &segs);
    }
}

test "map: randomized round-trip & mutation fuzzing (200 seeds)" {
    const Val = struct {
        n: i64,
        tag: ?[]const u8 = null,
        nested: codec.Map(u32),
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const Root = codec.Map(Val);
    const C = codec.Codec(Root);

    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    var prng = std.Random.DefaultPrng.init(0x5eed_0019_1a01);
    const rng = prng.random();

    for (0..200) |seed_i| {
        var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer gen_arena.deinit();
        const ga = gen_arena.allocator();

        const outer_len = rng.intRangeAtMost(usize, 0, 16);
        const outer_entries = try ga.alloc(Root.Entry, outer_len);

        for (0..outer_len) |i| {
            // Unique keys with diverse characters (ASCII, escapes, UTF-8, empty on i==0 sometimes).
            const key = if (i == 0 and (seed_i % 5 == 0))
                ""
            else
                try std.fmt.allocPrint(ga, "k{d}_{s}_{d}", .{
                    i,
                    switch (i % 4) {
                        0 => "plain",
                        1 => "q\"\\n\t",
                        2 => "utf8-αβγ-🚀",
                        else => "ctrl\x07end",
                    },
                    seed_i,
                });

            const inner_len = rng.intRangeAtMost(usize, 0, 8);
            const inner_entries = try ga.alloc(codec.Map(u32).Entry, inner_len);
            for (0..inner_len) |j| {
                const ik = try std.fmt.allocPrint(ga, "m{d}_{d}", .{ j, rng.int(u16) });
                inner_entries[j] = .{ .key = ik, .value = rng.int(u32) };
            }

            outer_entries[i] = .{
                .key = key,
                .value = .{
                    .n = rng.int(i64),
                    .tag = if (rng.boolean()) try std.fmt.allocPrint(ga, "t{d}", .{i}) else null,
                    .nested = .{ .entries = inner_entries },
                },
            };
        }

        const expected: Root = .{ .entries = outer_entries };
        const encoded = try encodeToSlice(Root, testing.allocator, expected);
        defer testing.allocator.free(encoded);

        const wire_copy = try testing.allocator.dupe(u8, encoded);
        defer testing.allocator.free(wire_copy);

        var out_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer out_arena.deinit();
        var counter = CountingAllocator{ .backing = out_arena.allocator() };

        const decoded = try C.decodeWithWorkspace(counter.allocator(), &ws, wire_copy, null);
        try testing.expect(counter.alloc_count <= 1);
        try testing.expectEqual(@as(usize, 0), counter.resize_count);
        try testing.expectEqual(@as(usize, 0), counter.remap_count);

        // Poison input buffer before validating decoded structure.
        @memset(wire_copy, 0xAB);

        try testing.expectEqual(expected.len(), decoded.len());
        for (expected.entries, decoded.entries) |exp, got| {
            try testing.expectEqualStrings(exp.key, got.key);
            try testing.expectEqual(exp.value.n, got.value.n);
            if (exp.value.tag) |et| {
                try testing.expectEqualStrings(et, got.value.tag.?);
            } else {
                try testing.expect(got.value.tag == null);
            }
            try testing.expectEqual(exp.value.nested.len(), got.value.nested.len());
            for (exp.value.nested.entries, got.value.nested.entries) |ei, gi| {
                try testing.expectEqualStrings(ei.key, gi.key);
                try testing.expectEqual(ei.value, gi.value);
                try testing.expectEqual(ei.value, got.value.nested.get(ei.key).?.*);
            }
            try testing.expect(decoded.get(exp.key) != null);
        }

        // Re-encoding must be byte-for-byte identical.
        const reencoded = try encodeToSlice(Root, testing.allocator, decoded);
        defer testing.allocator.free(reencoded);
        try testing.expectEqualStrings(encoded, reencoded);

        // Random byte mutation / truncation must never leak or crash.
        if (encoded.len > 0) {
            const mutated = try testing.allocator.dupe(u8, encoded);
            defer testing.allocator.free(mutated);
            const pos = rng.intRangeLessThan(usize, 0, mutated.len);
            mutated[pos] ^= @as(u8, 1) << rng.int(u3);

            var mut_arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer mut_arena.deinit();
            var segs: [8]codec.Segment = undefined;
            var d: codec.Diagnostic = .{ .storage = &segs };
            _ = C.decodeWithWorkspace(mut_arena.allocator(), &ws, mutated, &d) catch {};

            // Also test random prefix truncation.
            const cut = rng.intRangeLessThan(usize, 0, encoded.len);
            _ = C.decodeWithWorkspace(mut_arena.allocator(), &ws, encoded[0..cut], &d) catch {};
        }
    }
}

test "codec.Map: EncodeOptions validate_utf8 applies to keys and values while keeping structural guards" {
    const M = codec.Map([]const u8);
    const C = codec.Codec(M);

    // Default (validate_utf8 = true) rejects invalid UTF-8 in key or value.
    const bad_key: M = .{ .entries = &.{.{ .key = "k\xff\x01", .value = "ok" }} };
    const bad_val: M = .{ .entries = &.{.{ .key = "ok", .value = "v\xff\n" }} };
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try testing.expectError(error.InvalidText, C.encode(&aw.writer, bad_key));
    try testing.expectEqual(@as(usize, 0), aw.written().len);
    try testing.expectError(error.InvalidText, C.encodeWithOptions(&aw.writer, bad_val, .{ .validate_utf8 = true }));

    // Trusted UTF-8 mode skips UTF-8 validation on keys and values while still escaping controls/quotes.
    aw.clearRetainingCapacity();
    try C.encodeWithOptions(&aw.writer, bad_key, .{ .validate_utf8 = false });
    try testing.expectEqualStrings("{\"k\xff\\u0001\":\"ok\"}", aw.written());

    aw.clearRetainingCapacity();
    try C.encodeWithOptions(&aw.writer, bad_val, .{ .validate_utf8 = false });
    try testing.expectEqualStrings("{\"ok\":\"v\xff\\n\"}", aw.written());

    // DuplicateKey and MaxItemsExceeded remain enforced even with validate_utf8 = false.
    const dup: M = .{ .entries = &.{
        .{ .key = "dup", .value = "1" },
        .{ .key = "dup", .value = "2" },
    } };
    aw.clearRetainingCapacity();
    try testing.expectError(error.DuplicateKey, C.encodeWithOptions(&aw.writer, dup, .{ .validate_utf8 = false }));
    try testing.expectEqual(@as(usize, 0), aw.written().len);

    var over_entries: [M.max_entries + 1]M.Entry = undefined;
    for (&over_entries) |*e| e.* = .{ .key = "a", .value = "b" };
    try testing.expectError(
        error.MaxItemsExceeded,
        C.encodeWithOptions(&aw.writer, .{ .entries = &over_entries }, .{ .validate_utf8 = false }),
    );
}
