const std = @import("std");
const testing = std.testing;
const codec = @import("codec");
const fixtures = @import("fixtures");
const types = fixtures.types;

// ============================================================================
// Counting Allocator: proves exact single allocation, zero resizes/remaps,
// in-block slice containment, and errdefer single-block reclamation.
// ============================================================================

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    alloc_count: usize = 0,
    resize_count: usize = 0,
    remap_count: usize = 0,
    free_count: usize = 0,
    live_bytes: usize = 0,
    last_ptr: usize = 0,
    last_len: usize = 0,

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
        self.live_bytes += len;
        self.last_ptr = @intFromPtr(ptr);
        self.last_len = len;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resize_count += 1;
        const ok = self.backing.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.live_bytes = self.live_bytes - memory.len + new_len;
        }
        return ok;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remap_count += 1;
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.live_bytes = self.live_bytes - memory.len + new_len;
        self.last_ptr = @intFromPtr(ptr);
        self.last_len = new_len;
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.free_count += 1;
        self.live_bytes -= memory.len;
        self.backing.rawFree(memory, alignment, ret_addr);
    }

    fn expectSliceInLastBlock(self: CountingAllocator, slice: anytype) !void {
        const T = @TypeOf(slice);
        const Child = @typeInfo(T).pointer.child;
        if (slice.len == 0 or @sizeOf(Child) == 0) return;
        const start = @intFromPtr(slice.ptr);
        const end = start + slice.len * @sizeOf(Child);
        try testing.expect(start >= self.last_ptr);
        try testing.expect(end <= self.last_ptr + self.last_len);
    }
};

fn encodeToSlice(comptime T: type, allocator: std.mem.Allocator, value: T) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).encode(&out.writer, value);
    return try out.toOwnedSlice();
}

fn encodeWithOptionsToSlice(comptime T: type, allocator: std.mem.Allocator, value: T, opts: codec.EncodeOptions) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).encodeWithOptions(&out.writer, value, opts);
    return try out.toOwnedSlice();
}

fn schemaToSlice(comptime T: type, allocator: std.mem.Allocator, opts: codec.SchemaOptions) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).writeSchema(&out.writer, opts);
    return try out.toOwnedSlice();
}

fn makeSentinelDiag(storage: []codec.Segment) codec.Diagnostic {
    for (storage) |*s| s.* = .{ .index = 0xdeadbeef };
    return .{
        .storage = storage,
        .reason = .UnknownTag,
        .offset = 0x12345678,
        .path = storage[0..1],
        .depth = 999,
    };
}

fn expectDiagUntouched(diag: codec.Diagnostic, storage: []const codec.Segment) !void {
    try testing.expectEqual(codec.Reason.UnknownTag, diag.reason);
    try testing.expectEqual(@as(usize, 0x12345678), diag.offset);
    try testing.expectEqual(@as(usize, 999), diag.depth);
    try testing.expectEqual(@as(usize, 1), diag.path.len);
    for (storage) |s| {
        try testing.expectEqual(codec.Segment{ .index = 0xdeadbeef }, s);
    }
}

// ============================================================================
// 1. TaggedReport: labels & codes, single exact allocation, field orders,
//    first/middle/last tags, escaped keys & tags
// ============================================================================

test "TaggedReport labels and codes exact decode, single block, all slices contained" {
    const labels_json =
        \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"\u0063d","type":"warning"},"evidence":{"payload":["12","34"],"type":"labels"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
    ;
    const codes_json =
        \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"\u0063d","type":"warning"},"evidence":{"payload":["12","34"],"type":"codes"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
    ;

    const C = codec.Codec(types.TaggedReport);
    var ws: C.Workspace = .{};
    defer ws.deinit();

    // Labels case
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var counter = CountingAllocator{ .backing = arena.allocator() };
        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);

        const r = try C.decodeWithWorkspace(counter.allocator(), &ws, labels_json, &diag);
        try expectDiagUntouched(diag, &segs);

        try testing.expectEqual(@as(usize, 1), counter.alloc_count);
        try testing.expectEqual(@as(usize, 0), counter.resize_count);
        try testing.expectEqual(@as(usize, 0), counter.remap_count);
        // 2 Findings (48B) + 2 []const u8 (32B) + text "ab"+"cd"+"12"+"34"+"ef"+"gh" (12B) = 92B
        try testing.expectEqual(@as(usize, 92), counter.last_len);

        try testing.expectEqualStrings("gh", r.title);
        try testing.expectEqual(@as(u32, 1), r.revision);
        try testing.expectEqual(@as(usize, 1), r.findings.len);
        try testing.expectEqual(@as(u32, 8), r.findings[0].line);
        try testing.expectEqualStrings("ef", r.findings[0].message);
        try testing.expectEqual(@as(usize, 1), r.recommendations.len);
        try testing.expectEqual(@as(u32, 7), r.recommendations[0].line);
        try testing.expectEqualStrings("ab", r.recommendations[0].message);
        try testing.expectEqualStrings("cd", r.note.warning.message);
        try testing.expectEqual(@as(usize, 2), r.evidence.labels.payload.len);
        try testing.expectEqualStrings("12", r.evidence.labels.payload[0]);
        try testing.expectEqualStrings("34", r.evidence.labels.payload[1]);

        try counter.expectSliceInLastBlock(r.title);
        try counter.expectSliceInLastBlock(r.findings);
        try counter.expectSliceInLastBlock(r.findings[0].message);
        try counter.expectSliceInLastBlock(r.recommendations);
        try counter.expectSliceInLastBlock(r.recommendations[0].message);
        try counter.expectSliceInLastBlock(r.note.warning.message);
        try counter.expectSliceInLastBlock(r.evidence.labels.payload);
        try counter.expectSliceInLastBlock(r.evidence.labels.payload[0]);
        try counter.expectSliceInLastBlock(r.evidence.labels.payload[1]);
    }

    // Codes case (same workspace reused!)
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var counter = CountingAllocator{ .backing = arena.allocator() };

        const r = try C.decodeWithWorkspace(counter.allocator(), &ws, codes_json, null);
        try testing.expectEqual(@as(usize, 1), counter.alloc_count);
        try testing.expectEqual(@as(usize, 0), counter.resize_count);
        try testing.expectEqual(@as(usize, 0), counter.remap_count);
        // 2 Findings (48B) + 2 CodeKind (2B) + text "ab"+"cd"+"ef"+"gh" (8B) = 58B (0 padding!)
        try testing.expectEqual(@as(usize, 58), counter.last_len);

        try testing.expectEqual(@as(usize, 2), r.evidence.codes.payload.len);
        try testing.expectEqual(types.CodeKind.@"12", r.evidence.codes.payload[0]);
        try testing.expectEqual(types.CodeKind.@"34", r.evidence.codes.payload[1]);
        try counter.expectSliceInLastBlock(r.evidence.codes.payload);
    }
}

test "TaggedReport all field orders, first/middle/last tags, escaped keys and tags" {
    const C = codec.Codec(types.TaggedReport);
    var ws: C.Workspace = .{};
    defer ws.deinit();

    var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer gen_arena.deinit();

    for ([_]fixtures.TagPosition{ .first, .middle, .last, .random }) |pos| {
        for ([_]bool{ false, true }) |uni| {
            for (0..8) |seed| {
                _ = gen_arena.reset(.retain_capacity);
                const ex = try fixtures.emit(types.TaggedReport, gen_arena.allocator(), .{
                    .seed = seed * 31 + @backingInt(pos),
                    .max_array_length = 4,
                    .escapes = true,
                    .unicode_escapes = uni,
                    .tag_position = pos,
                });
                var out_arena = std.heap.ArenaAllocator.init(testing.allocator);
                defer out_arena.deinit();
                const got = try C.decodeWithWorkspace(out_arena.allocator(), &ws, ex.json, null);
                try testing.expectEqualDeep(ex.value, got);
            }
        }
    }
}

// ============================================================================
// 2. Fixed 1-pass fast path & zero-allocation guarantee
// ============================================================================

const MixedUnion = union(enum) {
    fixed_arm: struct { a: i32, b: bool },
    dyn_arm: struct { label: []const u8, items: []const u16 },
};

const PureFixedUnion = union(enum) {
    one: struct { x: i16, y: i16 },
    two: struct { flag: bool, count: u32 },
};

test "Fixed structs and fixed union arms make zero allocations" {
    var counter = CountingAllocator{ .backing = testing.allocator };

    // Fixed struct via decode()
    const pt = try codec.Codec(types.Point).decode(counter.allocator(), "{\"y\":2.5,\"visible\":true,\"x\":-1.25}", null);
    try testing.expectEqual(@as(f64, -1.25), pt.x);
    try testing.expectEqual(@as(f64, 2.5), pt.y);
    try testing.expect(pt.visible);
    try testing.expectEqual(@as(usize, 0), counter.alloc_count);

    // PureFixedUnion tag-first and tag-last
    const pf1 = try codec.Codec(PureFixedUnion).decode(counter.allocator(), "{\"type\":\"one\",\"x\":10,\"y\":-20}", null);
    try testing.expectEqual(PureFixedUnion{ .one = .{ .x = 10, .y = -20 } }, pf1);
    const pf2 = try codec.Codec(PureFixedUnion).decode(counter.allocator(), "{\"count\":99,\"flag\":false,\"type\":\"two\"}", null);
    try testing.expectEqual(PureFixedUnion{ .two = .{ .flag = false, .count = 99 } }, pf2);
    try testing.expectEqual(@as(usize, 0), counter.alloc_count);

    // MixedUnion: tag-first fixed arm takes 1-pass fast path -> 0 allocs!
    var ws: codec.Codec(MixedUnion).Workspace = .{};
    defer ws.deinit();

    const m1 = try codec.Codec(MixedUnion).decodeWithWorkspace(counter.allocator(), &ws, "{\"type\":\"fixed_arm\",\"a\":7,\"b\":true}", null);
    try testing.expectEqual(MixedUnion{ .fixed_arm = .{ .a = 7, .b = true } }, m1);
    try testing.expectEqual(@as(usize, 0), counter.alloc_count);

    // MixedUnion: late-tag fixed arm also produces 0-byte dynamic block -> 0 allocs!
    const m2 = try codec.Codec(MixedUnion).decodeWithWorkspace(counter.allocator(), &ws, "{\"b\":false,\"a\":-3,\"type\":\"fixed_arm\"}", null);
    try testing.expectEqual(MixedUnion{ .fixed_arm = .{ .a = -3, .b = false } }, m2);
    try testing.expectEqual(@as(usize, 0), counter.alloc_count);

    // MixedUnion: duplicate discriminator inside tag-first fixed arm must return DuplicateKey
    var segs: [4]codec.Segment = undefined;
    var diag = codec.Diagnostic{ .storage = &segs };
    try testing.expectError(
        error.DuplicateKey,
        codec.Codec(MixedUnion).decodeWithWorkspace(counter.allocator(), &ws, "{\"type\":\"fixed_arm\",\"a\":1,\"type\":\"fixed_arm\",\"b\":true}", &diag),
    );
    try testing.expectEqual(codec.Reason.DuplicateKey, diag.reason);

    // MixedUnion: tag-first dynamic arm falls back cleanly to 2-pass and makes 1 alloc
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dyn_counter = CountingAllocator{ .backing = arena.allocator() };
    const m3 = try codec.Codec(MixedUnion).decodeWithWorkspace(dyn_counter.allocator(), &ws, "{\"type\":\"dyn_arm\",\"label\":\"hi\",\"items\":[1,2,3]}", null);
    try testing.expectEqualStrings("hi", m3.dyn_arm.label);
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, m3.dyn_arm.items);
    try testing.expectEqual(@as(usize, 1), dyn_counter.alloc_count);

    // Zero-byte dynamic result (empty string + empty slice) makes 0 allocations!
    var zero_counter = CountingAllocator{ .backing = testing.allocator };
    const m4 = try codec.Codec(MixedUnion).decodeWithWorkspace(zero_counter.allocator(), &ws, "{\"type\":\"dyn_arm\",\"label\":\"\",\"items\":[]}", null);
    try testing.expectEqualStrings("", m4.dyn_arm.label);
    try testing.expectEqual(@as(usize, 0), m4.dyn_arm.items.len);
    try testing.expectEqual(@as(usize, 0), zero_counter.alloc_count);
}

// ============================================================================
// 3. Workspaces: Fixed, Expandable, PlanFull, OutOfMemory, scratch contracts
// ============================================================================

const BoundedList = struct {
    pub const json_schema = .{
        .scratch = .bounded,
        .fields = .{
            .items = .{ .max_items = 4 },
        },
    };
    items: []const u32,
};

const ExpandableChild = struct {
    pub const json_schema = .{ .scratch = .expandable };
    x: u32,
};

const PropagatesExpandable = struct {
    child: ExpandableChild,
};

test "Codec Workspace fixed/expandable contracts, FixedWorkspace PlanFull, ExpandableWorkspace OOM" {
    const CB = codec.Codec(BoundedList);
    try testing.expect(CB.Workspace.is_fixed);
    var bws: CB.Workspace = .{};
    defer bws.deinit(); // no-op

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bl = try CB.decodeWithWorkspace(arena.allocator(), &bws, "{\"items\":[10,20,30]}", null);
    try testing.expectEqualSlices(u32, &.{ 10, 20, 30 }, bl.items);

    // Also works via automatic stack decode()
    const bl2 = try CB.decode(arena.allocator(), "{\"items\":[1,2,3,4]}", null);
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, bl2.items);

    // .scratch = .expandable propagates upward
    const CP = codec.Codec(PropagatesExpandable);
    try testing.expect(!CP.Workspace.is_fixed);

    // External FixedWorkspace: cells too small -> PlanFull (diag untouched!)
    const CRep = codec.Codec(types.TaggedReport);
    var segs: [8]codec.Segment = undefined;
    var diag = makeSentinelDiag(&segs);
    var tiny_cells: [2]usize = undefined;
    var ok_names: [64]u8 = undefined;
    var fws_cells = codec.FixedWorkspace(usize){ .cells = &tiny_cells, .names = &ok_names };
    const report_json =
        \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"cd","type":"warning"},"evidence":{"payload":["12","34"],"type":"labels"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
    ;
    try testing.expectError(
        error.PlanFull,
        CRep.decodeWithWorkspace(arena.allocator(), &fws_cells, report_json, &diag),
    );
    try expectDiagUntouched(diag, &segs);

    // External FixedWorkspace: names buffer too small -> PlanFull (diag untouched!)
    var ok_cells: [16]usize = undefined;
    var tiny_names: [3]u8 = undefined;
    var fws_names = codec.FixedWorkspace(usize){ .cells = &ok_cells, .names = &tiny_names };
    try testing.expectError(
        error.PlanFull,
        CRep.decodeWithWorkspace(arena.allocator(), &fws_names, report_json, &diag),
    );
    try expectDiagUntouched(diag, &segs);

    // External FixedWorkspace with sufficient capacity succeeds
    var fws_ok = codec.FixedWorkspace(usize){ .cells = &ok_cells, .names = &ok_names };
    const r = try CRep.decodeWithWorkspace(arena.allocator(), &fws_ok, report_json, null);
    try testing.expectEqualStrings("gh", r.title);

    // External ExpandableWorkspace: reusable and handles OOM cleanly with diag untouched
    var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
    defer ews.deinit();
    const r2 = try CRep.decodeWithWorkspace(arena.allocator(), &ews, report_json, null);
    try testing.expectEqualStrings("gh", r2.title);

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var oom_ws = codec.ExpandableWorkspace(usize).init(failing.allocator());
    defer oom_ws.deinit();
    try testing.expectError(
        error.OutOfMemory,
        CRep.decodeWithWorkspace(arena.allocator(), &oom_ws, report_json, &diag),
    );
    try expectDiagUntouched(diag, &segs);

    // Result allocator OOM leaves diag untouched
    try testing.expectError(
        error.OutOfMemory,
        CRep.decodeWithWorkspace(failing.allocator(), &ews, report_json, &diag),
    );
    try expectDiagUntouched(diag, &segs);
}

// ============================================================================
// 4. errdefer single-block reclamation AND Arena/FixedBufferAllocator rewind
//    on pass-2 wire errors
// ============================================================================

test "errdefer frees single block and rewinds FixedBufferAllocator and ArenaAllocator on pass-2 errors" {
    // Pass-2 error cases where Pass 1 succeeds and allocates the single block:
    // (a) "99" unknown enum in TaggedReport codes arm
    const bad_enum_json =
        \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"cd","type":"warning"},"evidence":{"payload":["12","99"],"type":"codes"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
    ;
    // (b) 999 in u7 (OutOfRange in pass 2)
    const U7List = struct { vals: []const u7, tag: []const u8 };
    const bad_u7_json = "{\"vals\":[1,999,2],\"tag\":\"hello\"}";
    // (c) [01,1e+] (InvalidNumber in pass 2)
    const F64List = struct { vals: []const f64, tag: []const u8 };
    const bad_num_json = "{\"vals\":[01,1e+],\"tag\":\"hello\"}";
    // (d) [1,2,] trailing comma (pass-1 SIMD overcount caught in pass 2)
    const bad_trail_json = "{\"vals\":[1,2,],\"tag\":\"hello\"}";
    // (e) [1 2] missing comma (pass-1 SIMD undercount caught in pass 2)
    const bad_space_json = "{\"vals\":[1 2],\"tag\":\"hello\"}";

    // Check TaggedReport ("99" enum)
    {
        const C = codec.Codec(types.TaggedReport);
        var ws: C.Workspace = .{};
        defer ws.deinit();

        var counter = CountingAllocator{ .backing = testing.allocator };
        try testing.expectError(error.UnknownEnum, C.decodeWithWorkspace(counter.allocator(), &ws, bad_enum_json, null));
        try testing.expectEqual(@as(usize, 0), counter.live_bytes);
        try testing.expectEqual(counter.alloc_count, counter.free_count);

        var fba_buf: [1024]u8 align(64) = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
        _ = try fba.allocator().alloc(u8, 16); // prior allocation stays intact
        const before_idx = fba.end_index;
        try testing.expectError(error.UnknownEnum, C.decodeWithWorkspace(fba.allocator(), &ws, bad_enum_json, null));
        try testing.expectEqual(before_idx, fba.end_index);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(error.UnknownEnum, C.decodeWithWorkspace(arena.allocator(), &ws, bad_enum_json, null));
    }

    // Check U7List (999 in u7)
    {
        const C = codec.Codec(U7List);
        var ws: C.Workspace = .{};
        defer ws.deinit();

        var counter = CountingAllocator{ .backing = testing.allocator };
        try testing.expectError(error.OutOfRange, C.decodeWithWorkspace(counter.allocator(), &ws, bad_u7_json, null));
        try testing.expectEqual(@as(usize, 0), counter.live_bytes);
        try testing.expectEqual(counter.alloc_count, counter.free_count);

        var fba_buf: [1024]u8 align(64) = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
        const before_idx = fba.end_index;
        try testing.expectError(error.OutOfRange, C.decodeWithWorkspace(fba.allocator(), &ws, bad_u7_json, null));
        try testing.expectEqual(before_idx, fba.end_index);
    }

    // Check F64List ([01,1e+], [1,2,], [1 2])
    {
        const C = codec.Codec(F64List);
        var ws: C.Workspace = .{};
        defer ws.deinit();

        const cases = [_]struct { json: []const u8, err: codec.WireError }{
            .{ .json = bad_num_json, .err = error.InvalidNumber },
            .{ .json = bad_trail_json, .err = error.Syntax },
            .{ .json = bad_space_json, .err = error.Syntax },
        };
        for (cases) |tc| {
            var counter = CountingAllocator{ .backing = testing.allocator };
            try testing.expectError(tc.err, C.decodeWithWorkspace(counter.allocator(), &ws, tc.json, null));
            try testing.expectEqual(@as(usize, 0), counter.live_bytes);
            try testing.expectEqual(counter.alloc_count, counter.free_count);

            var fba_buf: [1024]u8 align(64) = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
            const before_idx = fba.end_index;
            try testing.expectError(tc.err, C.decodeWithWorkspace(fba.allocator(), &ws, tc.json, null));
            try testing.expectEqual(before_idx, fba.end_index);
        }
    }
}

// ============================================================================
// 5. Exact Diagnostics (every WireError reason, offset, path, depth truncation)
// ============================================================================

test "Exact byte offset, path segments, and depth for all WireErrors" {
    const DiagTarget = struct {
        pub const json_schema = .{
            .fields = .{
                .limited = .{ .max_items = 2 },
            },
        };
        num: u7,
        text: []const u8,
        status: types.Status,
        pair: [2]u8,
        limited: []const u16,
        tag_u: types.CommonNote,
    };

    const C = codec.Codec(DiagTarget);
    var ws: C.Workspace = .{};
    defer ws.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var segs: [8]codec.Segment = undefined;

    // UnknownKey
    {
        const input = "{\"bogus\":1}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.UnknownKey, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.UnknownKey, diag.reason);
        try testing.expectEqual(@as(usize, 1), diag.offset);
        try testing.expectEqual(@as(usize, 0), diag.depth);
    }

    // DuplicateKey
    {
        const input = "{\"num\":1,\"num\":2}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.DuplicateKey, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.DuplicateKey, diag.reason);
        try testing.expectEqual(@as(usize, 9), diag.offset);
    }

    // MissingKey
    {
        const input = "{\"num\":1}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.MissingKey, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.MissingKey, diag.reason);
    }

    // TrailingData
    {
        const ok = "{\"num\":1,\"text\":\"a\",\"status\":\"done\",\"pair\":[1,2],\"limited\":[1],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}} extra";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.TrailingData, C.decodeWithWorkspace(arena.allocator(), &ws, ok, &diag));
        try testing.expectEqual(codec.Reason.TrailingData, diag.reason);
        try testing.expectEqual(ok.len - 5, diag.offset);
    }

    // OutOfRange with path
    {
        const input = "{\"num\":200,\"text\":\"a\",\"status\":\"done\",\"pair\":[1,2],\"limited\":[1],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.OutOfRange, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.OutOfRange, diag.reason);
        try testing.expectEqual(@as(usize, 7), diag.offset);
        try testing.expectEqual(@as(usize, 1), diag.depth);
        try testing.expectEqualStrings("num", diag.path[0].field);
    }

    // InvalidNumber
    {
        const input = "{\"num\":01,\"text\":\"a\",\"status\":\"done\",\"pair\":[1,2],\"limited\":[1],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.InvalidNumber, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.InvalidNumber, diag.reason);
        try testing.expectEqual(@as(usize, 7), diag.offset);
    }

    // InvalidText (lone surrogate inside escape) -> offset points to escape start
    {
        const input = "{\"num\":1,\"text\":\"ab\\uD800\",\"status\":\"done\",\"pair\":[1,2],\"limited\":[1],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.InvalidText, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.InvalidText, diag.reason);
        try testing.expectEqual(@as(usize, 1), diag.depth);
        try testing.expectEqualStrings("text", diag.path[0].field);
    }

    // UnknownEnum
    {
        const input = "{\"num\":1,\"text\":\"a\",\"status\":\"nope\",\"pair\":[1,2],\"limited\":[1],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.UnknownEnum, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.UnknownEnum, diag.reason);
        try testing.expectEqual(@as(usize, 29), diag.offset);
        try testing.expectEqualStrings("status", diag.path[0].field);
    }

    // InvalidLength on fixed array [2]u8
    {
        const input = "{\"num\":1,\"text\":\"a\",\"status\":\"done\",\"pair\":[1],\"limited\":[1],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.InvalidLength, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.InvalidLength, diag.reason);
        try testing.expectEqualStrings("pair", diag.path[0].field);
    }

    // MaxItemsExceeded with exact element offset and index
    {
        const input = "{\"num\":1,\"text\":\"a\",\"status\":\"done\",\"pair\":[1,2],\"limited\":[10,20,30],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.MaxItemsExceeded, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.MaxItemsExceeded, diag.reason);
        const expected_off = std.mem.find(u8, input, "30").?;
        try testing.expectEqual(expected_off, diag.offset);
        try testing.expectEqual(@as(usize, 2), diag.depth);
        try testing.expectEqualStrings("limited", diag.path[0].field);
        try testing.expectEqual(@as(usize, 2), diag.path[1].index);
    }

    // UnknownTag
    {
        const input = "{\"num\":1,\"text\":\"a\",\"status\":\"done\",\"pair\":[1,2],\"limited\":[1],\"tag_u\":{\"type\":\"other\",\"message\":\"x\"}}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.UnknownTag, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.UnknownTag, diag.reason);
        try testing.expectEqualStrings("tag_u", diag.path[0].field);
    }

    // Truncated diag.storage records prefix while reporting full depth
    {
        const input = "{\"num\":1,\"text\":\"a\",\"status\":\"done\",\"pair\":[1,2],\"limited\":[10,20,30],\"tag_u\":{\"type\":\"info\",\"message\":\"x\"}}";
        var tiny: [1]codec.Segment = undefined;
        var diag = codec.Diagnostic{ .storage = &tiny };
        try testing.expectError(error.MaxItemsExceeded, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(@as(usize, 1), diag.path.len);
        try testing.expectEqual(@as(usize, 2), diag.depth);
        try testing.expectEqualStrings("limited", diag.path[0].field);
    }

    // Overlong escaped key with invalid surrogate must return InvalidText, NOT UnknownKey
    {
        const input = "{\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\uD800\":1}";
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.InvalidText, C.decodeWithWorkspace(arena.allocator(), &ws, input, &diag));
        try testing.expectEqual(codec.Reason.InvalidText, diag.reason);
    }
}

// ============================================================================
// 6. SIMD edge cases, unpadded input tails, max_items (0, exact, +1)
// ============================================================================

test "SIMD string_delivery, numeric_array, nested_array, and unpadded tails" {
    const StrBox = struct { s: []const u8 };
    const CS = codec.Codec(StrBox);

    // Test every string length 0..64 in an exact heap-allocated (unpadded) input buffer
    for (0..65) |len| {
        const raw = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(raw);
        for (raw, 0..) |*b, i| b.* = @intCast('a' + (i % 26));

        const json = try std.fmt.allocPrint(testing.allocator, "{{\"s\":\"{s}\"}}", .{raw});
        defer testing.allocator.free(json);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const got = try CS.decode(arena.allocator(), json, null);
        try testing.expectEqualStrings(raw, got.s);
    }

    // Escapes at every position around 16-byte chunk boundaries (13..19, 30..34)
    for ([_]usize{ 0, 1, 14, 15, 16, 17, 31, 32, 33 }) |prefix_len| {
        var buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer buf.deinit();
        try buf.writer.writeAll("{\"s\":\"");
        for (0..prefix_len) |_| try buf.writer.writeByte('x');
        try buf.writer.writeAll("\\n\\t\\\"\\\\\\u00e9\\uD83D\\uDE00");
        for (0..prefix_len) |_| try buf.writer.writeByte('y');
        try buf.writer.writeAll("\"}");
        const wire = try buf.toOwnedSlice();
        defer testing.allocator.free(wire);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const got = try CS.decode(arena.allocator(), wire, null);
        try testing.expectEqual(prefix_len * 2 + 4 + 2 + 4, got.s.len);
        try testing.expect(std.mem.find(u8, got.s, "\n\t\"\\é😀") != null);
    }

    // SIMD flat numeric_array edge cases
    const NumBox = struct { a: []const i32 };
    const CN = codec.Codec(NumBox);
    var nws: CN.Workspace = .{};
    defer nws.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const n0 = try CN.decodeWithWorkspace(arena.allocator(), &nws, "{\"a\":[]}", null);
    try testing.expectEqual(@as(usize, 0), n0.a.len);
    const n1 = try CN.decodeWithWorkspace(arena.allocator(), &nws, "{\"a\":[-0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17]}", null);
    try testing.expectEqual(@as(usize, 18), n1.a.len);
    try testing.expectEqual(@as(i32, 0), n1.a[0]);
    try testing.expectEqual(@as(i32, 17), n1.a[17]);

    for ([_][]const u8{
        "{\"a\":[,1]}",
        "{\"a\":[1,,2]}",
        "{\"a\":[1,2,]}",
        "{\"a\":[1 2]}",
        "{\"a\":[[1]]}",
        "{\"a\":[\"1\"]}",
        "{\"a\":[1,true]}",
    }) |bad| {
        const res = CN.decodeWithWorkspace(arena.allocator(), &nws, bad, null);
        try testing.expect(std.meta.isError(res));
    }

    // SIMD nested_array (unbounded slice of fixed struct Point)
    const CP = codec.Codec(types.Polygon);
    var pws: CP.Workspace = .{};
    defer pws.deinit();
    const poly = try CP.decodeWithWorkspace(
        arena.allocator(),
        &pws,
        "{\"vertices\":[{\"x\":1,\"y\":2,\"visible\":true},{\"x\":3.5,\"y\":-4.5,\"visible\":false}]}",
        null,
    );
    try testing.expectEqual(@as(usize, 2), poly.vertices.len);
    try testing.expectEqual(@as(f64, 3.5), poly.vertices[1].x);

    // Bare backslash outside quotes inside nested_array must fail with Syntax
    try testing.expectError(
        error.Syntax,
        CP.decodeWithWorkspace(
            arena.allocator(),
            &pws,
            "{\"vertices\":[{\"x\":1,\"y\":2,\"visible\":true}\\ ]}",
            null,
        ),
    );

    // max_items = 0 allows only [] and rejects [x] at index 0
    const ZeroMax = struct {
        pub const json_schema = .{ .fields = .{ .items = .{ .max_items = 0 } } };
        items: []const u16,
    };
    const CZ = codec.Codec(ZeroMax);
    const z0 = try CZ.decode(arena.allocator(), "{\"items\":[]}", null);
    try testing.expectEqual(@as(usize, 0), z0.items.len);
    var segs: [4]codec.Segment = undefined;
    var diag = codec.Diagnostic{ .storage = &segs };
    try testing.expectError(error.MaxItemsExceeded, CZ.decode(arena.allocator(), "{\"items\":[42]}", &diag));
    try testing.expectEqual(@as(usize, 10), diag.offset);
    try testing.expectEqual(@as(usize, 0), diag.path[1].index);
}

// ============================================================================
// 7. Recursion (direct, union + ProbeLimit, mutual), 32-level keep/flip DAG,
//    64/256-field structs, ZST slices, odd-width ints, exact f32/f64
// ============================================================================

test "Direct recursion (Node), union recursion (Expression + ProbeLimit), mutual recursion (Left/Right)" {
    var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer gen_arena.deinit();
    var out_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer out_arena.deinit();

    // Direct recursion: Node
    {
        const C = codec.Codec(types.Node);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        const ex = try fixtures.emit(types.Node, gen_arena.allocator(), .{
            .seed = 101,
            .max_depth = 5,
            .max_nodes = 40,
            .escapes = true,
        });
        const got = try C.decodeWithWorkspace(out_arena.allocator(), &ws, ex.json, null);
        try testing.expectEqualDeep(ex.value, got);
    }

    // Union recursion: Expression with ALL tags last
    {
        const C = codec.Codec(types.Expression);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        const ex = try fixtures.emit(types.Expression, gen_arena.allocator(), .{
            .seed = 202,
            .max_depth = 5,
            .max_nodes = 50,
            .tag_position = .last,
        });
        const got = try C.decodeWithWorkspace(out_arena.allocator(), &ws, ex.json, null);
        try testing.expectEqualDeep(ex.value, got);
    }

    // Dedicated ProbeLimit test: 40-level nested late-tag union (depth 40 < 64, cumulative probes > 32 * input.len and > 64 KiB)
    {
        const DeepU = comptime blk: {
            var T: type = struct { payload: []const u8 };
            for (0..40) |_| {
                const Inner = T;
                T = union(enum) {
                    a: struct { child: Inner },
                    b: struct { other: u32 },
                };
            }
            break :blk T;
        };
        const CD = codec.Codec(DeepU);
        var ws: CD.Workspace = .{};
        defer ws.deinit();

        var buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer buf.deinit();
        for (0..40) |_| try buf.writer.writeAll("{\"child\":");
        try buf.writer.writeAll("{\"payload\":\"");
        for (0..3000) |_| try buf.writer.writeByte('p');
        try buf.writer.writeAll("\"}");
        for (0..40) |_| try buf.writer.writeAll(",\"type\":\"a\"}");
        const wire = try buf.toOwnedSlice();
        defer testing.allocator.free(wire);

        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);
        try testing.expectError(error.ProbeLimit, CD.decodeWithWorkspace(out_arena.allocator(), &ws, wire, &diag));
        try expectDiagUntouched(diag, &segs);
    }

    // Mutual recursion: Left / Right
    {
        const C = codec.Codec(types.Left);
        var ws = C.Workspace.init(testing.allocator);
        defer ws.deinit();
        const ex = try fixtures.emit(types.Left, gen_arena.allocator(), .{
            .seed = 303,
            .max_depth = 5,
            .max_nodes = 40,
        });
        const got = try C.decodeWithWorkspace(out_arena.allocator(), &ws, ex.json, null);
        try testing.expectEqualDeep(ex.value, got);
    }
}

fn Switch(comptime depth: usize, comptime flipped: bool) type {
    if (depth == 0) {
        return if (flipped)
            struct { leaf_b: i32 }
        else
            struct { leaf_a: u32 };
    }
    return struct {
        step: union(enum) {
            keep: Switch(depth - 1, flipped),
            flip: Switch(depth - 1, !flipped),
        },
    };
}

test "32-level keep/flip DAG compiles fast and decodes cleanly" {
    const Dag32 = Switch(32, false);
    const C = codec.Codec(Dag32);
    try testing.expect(C.Workspace.is_fixed);

    var buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer buf.deinit();

    // Build exact valid JSON for Dag32 (depth = 1 root + 32 flattened union objects = 33 < 64)
    try buf.writer.writeAll("{\"step\":");
    var flipped = false;
    for (0..32) |i| {
        const do_flip = (i % 2 == 1);
        if (do_flip) flipped = !flipped;
        try buf.writer.writeAll("{\"type\":\"");
        try buf.writer.writeAll(if (do_flip) "flip" else "keep");
        try buf.writer.writeAll("\",");
        if (i < 31) {
            try buf.writer.writeAll("\"step\":");
        } else {
            try buf.writer.writeAll(if (flipped) "\"leaf_b\":-42" else "\"leaf_a\":42");
        }
    }
    for (0..32) |_| try buf.writer.writeByte('}');
    try buf.writer.writeByte('}');

    const wire = try buf.toOwnedSlice();
    defer testing.allocator.free(wire);

    const got = try C.decode(testing.allocator, wire, null);
    _ = got;
}

test "64-field and 256-field structs round-trip and reject missing/duplicate keys" {
    var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer gen_arena.deinit();
    var out_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer out_arena.deinit();

    inline for (.{ types.Wide64, types.Wide256 }) |W| {
        const C = codec.Codec(W);
        var ws: C.Workspace = .{};
        defer ws.deinit();

        const ex = try fixtures.emit(W, gen_arena.allocator(), .{ .seed = 77 });
        const got = try C.decodeWithWorkspace(out_arena.allocator(), &ws, ex.json, null);
        try testing.expectEqualDeep(ex.value, got);

        // Missing key (empty object)
        try testing.expectError(error.MissingKey, C.decodeWithWorkspace(out_arena.allocator(), &ws, "{}", null));
        // Duplicate key
        try testing.expectError(error.DuplicateKey, C.decodeWithWorkspace(out_arena.allocator(), &ws, "{\"f000\":1,\"f000\":2}", null));
    }
}

test "ZST slices, [0]E, and [N]u8" {
    const C = codec.Codec(types.ZstHolder);
    var ws: C.Workspace = .{};
    defer ws.deinit();

    // Non-empty ZST slices make 0 allocations and preserve non-null optional slice!
    var counter = CountingAllocator{ .backing = testing.allocator };
    const got = try C.decodeWithWorkspace(
        counter.allocator(),
        &ws,
        "{\"items\":[{},{},{}],\"opt_items\":[{},{}],\"zero_arr\":[],\"fixed_bytes\":[0,1,127,255]}",
        null,
    );
    try testing.expectEqual(@as(usize, 0), counter.alloc_count);
    try testing.expectEqual(@as(usize, 3), got.items.len);
    try testing.expect(got.opt_items != null);
    try testing.expectEqual(@as(usize, 2), got.opt_items.?.len);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 127, 255 }, &got.fixed_bytes);

    // Non-null empty ZST optional slice vs null ZST optional slice
    const got_empty = try C.decodeWithWorkspace(
        counter.allocator(),
        &ws,
        "{\"items\":[],\"opt_items\":[],\"zero_arr\":[],\"fixed_bytes\":[1,2,3,4]}",
        null,
    );
    try testing.expect(got_empty.opt_items != null);
    try testing.expectEqual(@as(usize, 0), got_empty.opt_items.?.len);

    const got_null = try C.decodeWithWorkspace(
        counter.allocator(),
        &ws,
        "{\"items\":[],\"opt_items\":null,\"zero_arr\":[],\"fixed_bytes\":[1,2,3,4]}",
        null,
    );
    try testing.expect(got_null.opt_items == null);

    // [0]u32 rejects non-empty array with InvalidLength
    try testing.expectError(
        error.InvalidLength,
        C.decodeWithWorkspace(counter.allocator(), &ws, "{\"items\":[],\"opt_items\":null,\"zero_arr\":[1],\"fixed_bytes\":[1,2,3,4]}", null),
    );

    // [4]u8 rejects string with Syntax and wrong length with InvalidLength
    try testing.expectError(
        error.Syntax,
        C.decodeWithWorkspace(counter.allocator(), &ws, "{\"items\":[],\"opt_items\":null,\"zero_arr\":[],\"fixed_bytes\":\"abcd\"}", null),
    );
    try testing.expectError(
        error.InvalidLength,
        C.decodeWithWorkspace(counter.allocator(), &ws, "{\"items\":[],\"opt_items\":null,\"zero_arr\":[],\"fixed_bytes\":[1,2,3]}", null),
    );
}

test "Odd-width 1-64 bit integers (-0, minInt, maxInt, OutOfRange, InvalidNumber)" {
    const C = codec.Codec(types.OddInts);

    // minInt + -0 for unsigned
    const min_json =
        \\{"a":-0,"b":-1,"c":-0,"d":-64,"e":0,"f":-4096,"g":0,"h":-4294967296,"i":0,"j":-9223372036854775808,"k":-0}
    ;
    const min_v = try C.decode(testing.allocator, min_json, null);
    try testing.expectEqual(@as(u1, 0), min_v.a);
    try testing.expectEqual(@as(i1, -1), min_v.b);
    try testing.expectEqual(@as(i7, -64), min_v.d);
    try testing.expectEqual(@as(i13, -4096), min_v.f);
    try testing.expectEqual(@as(i33, -4294967296), min_v.h);
    try testing.expectEqual(std.math.minInt(i64), min_v.j);
    try testing.expectEqual(@as(u64, 0), min_v.k);

    // maxInt
    const max_json =
        \\{"a":1,"b":0,"c":7,"d":63,"e":127,"f":4095,"g":131071,"h":4294967295,"i":9007199254740991,"j":9223372036854775807,"k":18446744073709551615}
    ;
    const max_v = try C.decode(testing.allocator, max_json, null);
    try testing.expectEqual(@as(u1, 1), max_v.a);
    try testing.expectEqual(@as(i1, 0), max_v.b);
    try testing.expectEqual(@as(u3, 7), max_v.c);
    try testing.expectEqual(@as(i7, 63), max_v.d);
    try testing.expectEqual(@as(u7, 127), max_v.e);
    try testing.expectEqual(@as(i13, 4095), max_v.f);
    try testing.expectEqual(@as(u17, 131071), max_v.g);
    try testing.expectEqual(@as(i33, 4294967295), max_v.h);
    try testing.expectEqual(@as(u53, 9007199254740991), max_v.i);
    try testing.expectEqual(std.math.maxInt(i64), max_v.j);
    try testing.expectEqual(std.math.maxInt(u64), max_v.k);

    // OutOfRange checks
    const BoxU1 = struct { v: u1 };
    const BoxI1 = struct { v: i1 };
    const BoxI64 = struct { v: i64 };
    const BoxU64 = struct { v: u64 };
    try testing.expectError(error.OutOfRange, codec.Codec(BoxU1).decode(testing.allocator, "{\"v\":2}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(BoxU1).decode(testing.allocator, "{\"v\":-1}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(BoxI1).decode(testing.allocator, "{\"v\":1}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(BoxI1).decode(testing.allocator, "{\"v\":-2}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(BoxI64).decode(testing.allocator, "{\"v\":9223372036854775808}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(BoxI64).decode(testing.allocator, "{\"v\":-9223372036854775809}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(BoxU64).decode(testing.allocator, "{\"v\":18446744073709551616}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(BoxU64).decode(testing.allocator, "{\"v\":-1}", null));

    // InvalidNumber checks
    for ([_][]const u8{ "01", "-01", "+1", "1.0", "1e2", ".5", "1.", "-" }) |bad| {
        const wire = try std.fmt.allocPrint(testing.allocator, "{{\"v\":{s}}}", .{bad});
        defer testing.allocator.free(wire);
        try testing.expectError(error.InvalidNumber, codec.Codec(BoxI64).decode(testing.allocator, wire, null));
    }
}

test "Exact f32 and f64 rounding, signed zero, subnormals, long decimals, overflow" {
    const FBox = struct { a: f32, b: f64 };
    const C = codec.Codec(FBox);

    // Signed zero preserved
    const z = try C.decode(testing.allocator, "{\"a\":-0.0,\"b\":-0}", null);
    try testing.expect(std.math.signbit(z.a));
    try testing.expect(std.math.signbit(z.b));

    // Exact smallest positive subnormals
    const sub = try C.decode(testing.allocator, "{\"a\":1.401298464324817e-45,\"b\":4.9406564584124654e-324}", null);
    try testing.expectEqual(std.math.floatTrueMin(f32), sub.a);
    try testing.expectEqual(std.math.floatTrueMin(f64), sub.b);

    // Exact decimal rounding (known tricky decimals)
    const r = try C.decode(testing.allocator, "{\"a\":16777217.0,\"b\":9007199254740993.0}", null);
    try testing.expectEqual(@as(f32, 16777216.0), r.a); // ties-to-even
    try testing.expectEqual(@as(f64, 9007199254740992.0), r.b); // ties-to-even

    // Long decimal (>300 fractional digits) fallback
    var long_buf = std.Io.Writer.Allocating.init(testing.allocator);
    defer long_buf.deinit();
    try long_buf.writer.writeAll("{\"a\":0.");
    for (0..44) |_| try long_buf.writer.writeByte('0');
    try long_buf.writer.writeAll("140129846432481707092372958328991613128026194187651577175706828388979108268586060148663818836212158203125,\"b\":0.");
    for (0..323) |_| try long_buf.writer.writeByte('0');
    try long_buf.writer.writeAll("4940656458412465441765687928682213723650598026143247644255856825006755072702087518652998363616359923797965646954457177309266567103559397963987747960107818781263007131903114045278458171678489821036887186360569987307230500063874091535649843873124733972731696151400317153853980741262385655911710266585566867681870395603106249319452715914924553293054565444011274801297099995419319894090804165633245247571478690147267801593552386115501348035264934720193790268107107491703332226844753335720832431936092382893458368060106011506169809753078342277318329247904982524730776375927247874656084778203734469699533647017972677717585125660551199131504891101451037862738167250955837389733598993664809941164205702637090279242767544565229087538682506419718265533447265625}");
    const long_wire = try long_buf.toOwnedSlice();
    defer testing.allocator.free(long_wire);
    const long_v = try C.decode(testing.allocator, long_wire, null);
    try testing.expectEqual(std.math.floatTrueMin(f32), long_v.a);
    try testing.expectEqual(std.math.floatTrueMin(f64), long_v.b);

    // Overflow to infinity must fail (OutOfRange)
    try testing.expectError(error.OutOfRange, C.decode(testing.allocator, "{\"a\":1e40,\"b\":1.0}", null));
    try testing.expectError(error.OutOfRange, C.decode(testing.allocator, "{\"a\":1.0,\"b\":1e400}", null));
}

// ============================================================================
// 8. encode: declaration order, discriminator first, null omission,
//    invalid UTF-8, nonfinite float, max_depth = 64 -> error.DepthLimit
// ============================================================================

test "encode declaration order, discriminator first, null omission, error cases" {
    // Struct declaration order & null omission rules
    const rec = types.SchemaRecord{
        .id = 5,
        .status = .active,
        .omittable = null,
        .required_opt = null,
        .tags = &.{"a"},
        .opt_scores = null,
        .empty_only = &.{},
    };
    const encoded = try encodeToSlice(types.SchemaRecord, testing.allocator, rec);
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings(
        "{\"id\":5,\"status\":\"active\",\"required_opt\":null,\"tags\":[\"a\"],\"empty_only\":[]}",
        encoded,
    );

    // Custom union discriminator always written first
    const ct = types.CustomTagged{ .alpha = .{ .count = 9, .label = "hi\n\"\\" } };
    const ct_enc = try encodeToSlice(types.CustomTagged, testing.allocator, ct);
    defer testing.allocator.free(ct_enc);
    try testing.expectEqualStrings("{\"kind\":\"alpha\",\"count\":9,\"label\":\"hi\\n\\\"\\\\\"}", ct_enc);

    // Invalid UTF-8 rejected
    const StrBox = struct { s: []const u8 };
    var dummy_buf: [64]u8 = undefined;
    var dummy_w = std.Io.Writer.fixed(&dummy_buf);
    try testing.expectError(error.InvalidText, codec.Codec(StrBox).encode(&dummy_w, .{ .s = &.{ 0xff, 0xfe } }));

    // Nonfinite floats rejected
    const FBox = struct { x: f64, y: f32 };
    try testing.expectError(error.NonFinite, codec.Codec(FBox).encode(&dummy_w, .{ .x = std.math.nan(f64), .y = 0 }));
    try testing.expectError(error.NonFinite, codec.Codec(FBox).encode(&dummy_w, .{ .x = std.math.inf(f64), .y = 0 }));
    try testing.expectError(error.NonFinite, codec.Codec(FBox).encode(&dummy_w, .{ .x = 0, .y = -std.math.inf(f32) }));

    // max_depth = 64 -> error.DepthLimit on recursive Node
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var node = types.Node{ .name = "leaf", .children = &.{} };
    // Each Node adds 2 container levels (object + children array). 33 levels = depth 66 > 64.
    for (0..33) |_| {
        const kids = try arena.allocator().alloc(types.Node, 1);
        kids[0] = node;
        node = .{ .name = "n", .children = kids };
    }
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.DepthLimit, codec.Codec(types.Node).encode(&out.writer, node));
}

// ============================================================================
// 9. writeSchema: emit_max_items, fixed arrays, $defs/$ref, collision suffixing
// ============================================================================

test "writeSchema emit_max_items false vs true and fixed arrays always minItems/maxItems" {
    const WithArrays = struct {
        pub const json_schema = .{
            .fields = .{
                .dyn_items = .{ .max_items = 5 },
            },
        };
        fixed_arr: [3]u8,
        dyn_items: []const u16,
    };

    // Default (emit_max_items = false): fixed_arr has minItems/maxItems, dyn_items does NOT have maxItems
    const s_default = try schemaToSlice(WithArrays, testing.allocator, .{});
    defer testing.allocator.free(s_default);
    var parsed_def = try std.json.parseFromSlice(std.json.Value, testing.allocator, s_default, .{});
    defer parsed_def.deinit();
    const props_def = parsed_def.value.object.get("properties").?.object;
    const fixed_def = props_def.get("fixed_arr").?.object;
    const dyn_def = props_def.get("dyn_items").?.object;
    try testing.expectEqual(@as(i64, 3), fixed_def.get("minItems").?.integer);
    try testing.expectEqual(@as(i64, 3), fixed_def.get("maxItems").?.integer);
    try testing.expect(dyn_def.get("maxItems") == null);
    try testing.expectEqual(false, parsed_def.value.object.get("additionalProperties").?.bool);

    // emit_max_items = true: dyn_items DOES have maxItems = 5
    const s_emit = try schemaToSlice(WithArrays, testing.allocator, .{ .emit_max_items = true });
    defer testing.allocator.free(s_emit);
    var parsed_emit = try std.json.parseFromSlice(std.json.Value, testing.allocator, s_emit, .{});
    defer parsed_emit.deinit();
    const dyn_emit = parsed_emit.value.object.get("properties").?.object.get("dyn_items").?.object;
    try testing.expectEqual(@as(i64, 5), dyn_emit.get("maxItems").?.integer);
}

const CollideA = struct {
    pub const Dup = struct {
        v: u32,
        next: []const Dup,
    };
};
const CollideB = struct {
    pub const Dup = struct {
        s: []const u8,
        next: []const Dup,
    };
};
const CollisionRoot = struct {
    a: CollideA.Dup,
    b: CollideB.Dup,
};

const DescribedRecursive = struct {
    pub const json_schema = .{
        .description = "Recursive root with description",
        .fields = .{
            .primary = .{ .description = "Optional primary child ref" },
        },
    };
    name: []const u8,
    primary: ?[]const DescribedRecursive,
    children: []const DescribedRecursive,
};

const RefSiblingHolder = struct {
    pub const json_schema = .{
        .fields = .{
            .tree = .{ .description = "Sibling description next to $ref" },
        },
    };
    tree: DescribedRecursive,
};

test "writeSchema $defs/$ref for direct, union, mutual, root recursion, and collision suffixing" {
    // Direct root recursion (DescribedRecursive) emits $defs, root $ref, and type description in $defs
    {
        const s = try schemaToSlice(DescribedRecursive, testing.allocator, .{});
        defer testing.allocator.free(s);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
        defer parsed.deinit();
        const root_obj = parsed.value.object;
        const defs = root_obj.get("$defs").?.object;
        try testing.expect(root_obj.get("$ref") != null);
        const def_obj = defs.get("DescribedRecursive").?.object;
        try testing.expectEqualStrings("Recursive root with description", def_obj.get("description").?.string);
    }

    // Sibling description next to $ref on a field referencing a recursive type
    {
        const s = try schemaToSlice(RefSiblingHolder, testing.allocator, .{});
        defer testing.allocator.free(s);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
        defer parsed.deinit();
        const tree_prop = parsed.value.object.get("properties").?.object.get("tree").?.object;
        try testing.expect(tree_prop.get("$ref") != null);
        try testing.expectEqualStrings("Sibling description next to $ref", tree_prop.get("description").?.string);
    }

    // Union recursion (Expression)
    {
        const s = try schemaToSlice(types.Expression, testing.allocator, .{});
        defer testing.allocator.free(s);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("$defs") != null);
        try testing.expect(parsed.value.object.get("$ref") != null);
    }

    // Mutual recursion (Left/Right)
    {
        const s = try schemaToSlice(types.Left, testing.allocator, .{});
        defer testing.allocator.free(s);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
        defer parsed.deinit();
        const defs = parsed.value.object.get("$defs").?.object;
        try testing.expect(defs.count() >= 1);
    }

    // Deterministic name collision suffixing (_2)
    {
        const s = try schemaToSlice(CollisionRoot, testing.allocator, .{});
        defer testing.allocator.free(s);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
        defer parsed.deinit();
        const defs = parsed.value.object.get("$defs").?.object;
        try testing.expect(defs.get("Dup") != null);
        try testing.expect(defs.get("Dup_2") != null);
    }
}

// ============================================================================
// 10. Red-team regression tests: extreme f32/f64 parse & Zmij round-trip,
//     text-only 1-pass fast path edge cases
// ============================================================================

fn expectFloatZmijRoundTrip(comptime T: type, value: T) !void {
    const U = if (T == f64) u64 else u32;
    const encoded = try encodeToSlice(T, testing.allocator, value);
    defer testing.allocator.free(encoded);

    // Exact shortest formatting parity with std.fmt.float.render
    var ref_buf: [std.fmt.float.bufferSize(.decimal, T)]u8 = undefined;
    const a = @abs(value);
    const mode: std.fmt.float.Mode = if (a == 0.0 or (a >= 1e-4 and a < 1e15)) .decimal else .scientific;
    const ref = try std.fmt.float.render(&ref_buf, value, .{ .mode = mode });
    try testing.expectEqualStrings(ref, encoded);

    // Bit-exact round-trip through codec.decode (preserving -0.0 sign bit)
    const decoded = try codec.Codec(T).decode(testing.allocator, encoded, null);
    try testing.expectEqual(@as(U, @bitCast(value)), @as(U, @bitCast(decoded)));
}

test "Extreme f32/f64 parse midpoints, overflow +1 ULP, 1000-digit, huge exponents, and Zmij round-trip" {
    const C64 = codec.Codec(f64);
    const C32 = codec.Codec(f32);

    // 768-digit exact 2^-1075 midpoint between 0 and f64 min subnormal (ties-to-even -> 0.0)
    const half_f64_min_exact = "2.4703282292062327208828439643411068618252990130716238221279284125033775363510437593264991818081799618989828234772285886546332835517796989819938739800539093906315035659515570226392290858392449105184435931802849936536152500319370457678249219365623669863658480757001585769269903706311928279558551332927834338409351978015531246597263579574622766465272827220056374006485499977096599470454020828166226237857393450736339007967761930577506740176324673600968951340535537458516661134223766678604162159680461914467291840300530057530849048765391711386591646239524912623653881879636239373280423891018672348497668235089863388587925628302755995657524455507255189313690836254779186948667994968324049705821028513185451396213837722826145437693412532098591327667236328125e-324";
    const half_f64_min_above = "2.47032822920623272088284396434110686182529901307162382212792841250337753635104375932649918180817996189898282347722858865463328355177969898199387398005390939063150356595155702263922908583924491051844359318028499365361525003193704576782492193656236698636584807570015857692699037063119282795585513329278343384093519780155312465972635795746227664652728272200563740064854999770965994704540208281662262378573934507363390079677619305775067401763246736009689513405355374585166611342237666786041621596804619144672918403005300575308490487653917113865916462395249126236538818796362393732804238910186723484976682350898633885879256283027559956575244555072551893136908362547791869486679949683240497058210285131854513962138377228261454376934125320985913276672363281251e-324";
    const half_f64_min_below = "2.47032822920623272088284396434110686182529901307162382212792841250337753635104375932649918180817996189898282347722858865463328355177969898199387398005390939063150356595155702263922908583924491051844359318028499365361525003193704576782492193656236698636584807570015857692699037063119282795585513329278343384093519780155312465972635795746227664652728272200563740064854999770965994704540208281662262378573934507363390079677619305775067401763246736009689513405355374585166611342237666786041621596804619144672918403005300575308490487653917113865916462395249126236538818796362393732804238910186723484976682350898633885879256283027559956575244555072551893136908362547791869486679949683240497058210285131854513962138377228261454376934125320985913276672363281249e-324";
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 0.0))), @as(u64, @bitCast(try C64.decode(testing.allocator, half_f64_min_exact, null))));
    try testing.expectEqual(@as(u64, @bitCast(std.math.floatTrueMin(f64))), @as(u64, @bitCast(try C64.decode(testing.allocator, half_f64_min_above, null))));
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 0.0))), @as(u64, @bitCast(try C64.decode(testing.allocator, half_f64_min_below, null))));

    // Exact f32 2^-150 midpoint between 0 and f32 min subnormal
    const half_f32_min_exact = "7.00649232162408535461864791644958065640130970938257885878534141944895541342930300743319094181060791015625e-46";
    const half_f32_min_above = "7.006492321624085354618647916449580656401309709382578858785341419448955413429303007433190941810607910156251e-46";
    const half_f32_min_below = "7.006492321624085354618647916449580656401309709382578858785341419448955413429303007433190941810607910156249e-46";
    try testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.0))), @as(u32, @bitCast(try C32.decode(testing.allocator, half_f32_min_exact, null))));
    try testing.expectEqual(@as(u32, @bitCast(std.math.floatTrueMin(f32))), @as(u32, @bitCast(try C32.decode(testing.allocator, half_f32_min_above, null))));
    try testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.0))), @as(u32, @bitCast(try C32.decode(testing.allocator, half_f32_min_below, null))));

    // +/-0.0 sign preservation & huge exponents
    for ([_][]const u8{ "-0", "-0.0", "-0e0", "-0e-0", "-0e+0", "-1e-400", "-0e99999999999999999999", "-0e-99999999999999999999", "-1e-99999999999999999999" }) |tok| {
        const v64 = try C64.decode(testing.allocator, tok, null);
        try testing.expectEqual(@as(u64, @bitCast(@as(f64, -0.0))), @as(u64, @bitCast(v64)));
        const v32 = try C32.decode(testing.allocator, tok, null);
        try testing.expectEqual(@as(u32, @bitCast(@as(f32, -0.0))), @as(u32, @bitCast(v32)));
    }
    for ([_][]const u8{ "0", "0.0", "0e99999999999999999999", "0e-99999999999999999999", "1e-99999999999999999999" }) |tok| {
        const v64 = try C64.decode(testing.allocator, tok, null);
        try testing.expectEqual(@as(u64, @bitCast(@as(f64, 0.0))), @as(u64, @bitCast(v64)));
        const v32 = try C32.decode(testing.allocator, tok, null);
        try testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.0))), @as(u32, @bitCast(v32)));
    }
    try testing.expectError(error.OutOfRange, C64.decode(testing.allocator, "1e+99999999999999999999", null));
    try testing.expectError(error.OutOfRange, C64.decode(testing.allocator, "-1e+99999999999999999999", null));
    try testing.expectError(error.OutOfRange, C32.decode(testing.allocator, "1e+99999999999999999999", null));
    try testing.expectError(error.InvalidNumber, C64.decode(testing.allocator, "0e99999999999999999999x", null));
    try testing.expectError(error.InvalidNumber, C64.decode(testing.allocator, "1e99999999999999999999x", null));

    // Overflow +1 ULP & exact overflow midpoints
    const f64_ovf_mid = "1.79769313486231580793728971405303415079934132710037826936173778980444968292764750946649017977587207096330286416692887910946555547851940402630657488671505820681908902000708383676273854845817711531764475730270069855571366959622842914819860834936475292719074168444365510704342711559699508093042880177904174497792e308";
    const f64_ovf_below = "1.79769313486231580793728971405303415079934132710037826936173778980444968292764750946649017977587207096330286416692887910946555547851940402630657488671505820681908902000708383676273854845817711531764475730270069855571366959622842914819860834936475292719074168444365510704342711559699508093042880177904174497791e308";
    try testing.expectError(error.OutOfRange, C64.decode(testing.allocator, "1.7976931348623159e308", null));
    try testing.expectError(error.OutOfRange, C64.decode(testing.allocator, "-1.7976931348623159e308", null));
    try testing.expectError(error.OutOfRange, C64.decode(testing.allocator, f64_ovf_mid, null));
    try testing.expectEqual(std.math.floatMax(f64), try C64.decode(testing.allocator, f64_ovf_below, null));
    try testing.expectEqual(std.math.floatMax(f64), try C64.decode(testing.allocator, "1.7976931348623157e308", null));
    try testing.expectEqual(std.math.floatMax(f64), try C64.decode(testing.allocator, "1.7976931348623158e308", null));

    const f32_ovf_mid = "3.40282356779733661637539395458142568448e38";
    const f32_ovf_below = "3.40282356779733661637539395458142568447e38";
    try testing.expectError(error.OutOfRange, C32.decode(testing.allocator, f32_ovf_mid, null));
    try testing.expectEqual(std.math.floatMax(f32), try C32.decode(testing.allocator, f32_ovf_below, null));

    // 1,000-digit numbers (overflow, exact decimal scaling, trailing garbage)
    var buf1000 = try testing.allocator.alloc(u8, 1020);
    defer testing.allocator.free(buf1000);
    @memset(buf1000[0..1000], '9');
    buf1000[0] = '1';
    try testing.expectError(error.OutOfRange, C64.decode(testing.allocator, buf1000[0..1000], null));
    try testing.expectError(error.OutOfRange, C32.decode(testing.allocator, buf1000[0..1000], null));
    @memcpy(buf1000[1000..1006], "e-1000");
    try testing.expectEqual(
        @as(u64, @bitCast(try std.fmt.parseFloat(f64, buf1000[0..1006]))),
        @as(u64, @bitCast(try C64.decode(testing.allocator, buf1000[0..1006], null))),
    );
    try testing.expectEqual(
        @as(u32, @bitCast(try std.fmt.parseFloat(f32, buf1000[0..1006]))),
        @as(u32, @bitCast(try C32.decode(testing.allocator, buf1000[0..1006], null))),
    );
    buf1000[1006] = 'x';
    try testing.expectError(error.InvalidNumber, C64.decode(testing.allocator, buf1000[0..1007], null));
    try testing.expectError(error.InvalidNumber, C32.decode(testing.allocator, buf1000[0..1007], null));

    buf1000[0] = '0';
    buf1000[1] = '.';
    @memset(buf1000[2..1002], '0');
    buf1000[1002] = '5';
    @memcpy(buf1000[1003..1008], "e1001");
    try testing.expectEqual(@as(f64, 5.0), try C64.decode(testing.allocator, buf1000[0..1008], null));
    try testing.expectEqual(@as(f32, 5.0), try C32.decode(testing.allocator, buf1000[0..1008], null));

    // Eisel-Lemire known hard-to-round decimals
    for ([_][]const u8{
        "1e23",
        "2.2250738585072011e-308",
        "2.2250738585072012e-308",
        "2.2250738585072013e-308",
        "2.2250738585072014e-308",
        "1448997445238699e-308",
        "7385950050123456789e-20",
        "9999999999999999999e289",
    }) |tok| {
        const exp64 = try std.fmt.parseFloat(f64, tok);
        const got64 = try C64.decode(testing.allocator, tok, null);
        try testing.expectEqual(@as(u64, @bitCast(exp64)), @as(u64, @bitCast(got64)));
        try expectFloatZmijRoundTrip(f64, got64);
    }

    // Zmij shortest formatting & round-trip across +/-0.0, 1e-4 / 1e15 boundaries +/- ULP, subnormals & extremes
    const f64_edges = [_]f64{
        0.0,
        -0.0,
        std.math.floatTrueMin(f64),
        -std.math.floatTrueMin(f64),
        std.math.floatMin(f64),
        -std.math.floatMin(f64),
        std.math.floatMax(f64),
        -std.math.floatMax(f64),
        1e-4,
        -1e-4,
        std.math.nextAfter(f64, 1e-4, 0.0),
        std.math.nextAfter(f64, 1e-4, 1.0),
        1e15,
        -1e15,
        std.math.nextAfter(f64, 1e15, 0.0),
        std.math.nextAfter(f64, 1e15, 2e15),
        999999999999999.0,
        999999999999999.875,
        0.00010000000000000002,
        0.9999999999999999,
        1.0000000000000002,
    };
    for (f64_edges) |v| try expectFloatZmijRoundTrip(f64, v);

    const f32_edges = [_]f32{
        0.0,
        -0.0,
        std.math.floatTrueMin(f32),
        -std.math.floatTrueMin(f32),
        std.math.floatMin(f32),
        -std.math.floatMin(f32),
        std.math.floatMax(f32),
        -std.math.floatMax(f32),
        1e-4,
        -1e-4,
        std.math.nextAfter(f32, 1e-4, 0.0),
        std.math.nextAfter(f32, 1e-4, 1.0),
        1e15,
        -1e15,
        std.math.nextAfter(f32, 1e15, 0.0),
        std.math.nextAfter(f32, 1e15, 2e15),
    };
    for (f32_edges) |v| try expectFloatZmijRoundTrip(f32, v);
}

test "Text-only 1-pass fast path: 0 allocs on empty/trailing, PlanFull/OOM diag untouched, duplicate keys, optional ?[]const u8" {
    const InnerFixed = struct { x: i32, y: f64, flag: bool };
    const TextOnlyComplex = struct {
        a: []const u8,
        b: ?[]const u8,
        c: []u8,
        d: ?[]u8,
        fixed: InnerFixed,
        arr: [2]i64,
        @"k\"esc\n": ?[]const u8,

        pub const json_schema = .{
            .fields = .{
                .b = .{ .required = false },
                .d = .{ .required = false },
                .@"k\"esc\n" = .{ .required = false },
            },
        };
    };

    const C = codec.Codec(TextOnlyComplex);
    var segs: [8]codec.Segment = undefined;

    // 1. Empty strings & omitted optional ?[]const u8 -> ZERO allocations!
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        var counter = CountingAllocator{ .backing = failing.allocator() };
        const json = "{\"a\":\"\",\"c\":\"\",\"fixed\":{\"x\":7,\"y\":-0.5,\"flag\":true},\"arr\":[1,2]}";
        const val = try C.decode(counter.allocator(), json, null);
        try testing.expectEqual(@as(usize, 0), counter.alloc_count);
        try testing.expectEqualStrings("", val.a);
        try testing.expectEqual(@as(?[]const u8, null), val.b);
        try testing.expectEqualStrings("", val.c);
        try testing.expectEqual(@as(?[]u8, null), val.d);
        try testing.expectEqual(@as(?[]const u8, null), val.@"k\"esc\n");
        try testing.expectEqual(@as(i32, 7), val.fixed.x);
    }

    // 2. Trailing garbage -> ZERO allocations and exact TrailingData diag!
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        var counter = CountingAllocator{ .backing = failing.allocator() };
        var diag = codec.Diagnostic{ .storage = &segs };
        const json = "{\"a\":\"hello world\",\"c\":\"xyz\",\"fixed\":{\"x\":1,\"y\":2,\"flag\":false},\"arr\":[3,4]} trailing";
        try testing.expectError(error.TrailingData, C.decode(counter.allocator(), json, &diag));
        try testing.expectEqual(@as(usize, 0), counter.alloc_count);
        try testing.expectEqual(codec.Reason.TrailingData, diag.reason);
    }

    // 3. Result allocator OutOfMemory leaves diag UNTOUCHED!
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        var diag = makeSentinelDiag(&segs);
        const json = "{\"a\":\"hello\",\"c\":\"world\",\"fixed\":{\"x\":1,\"y\":2,\"flag\":false},\"arr\":[3,4]}";
        try testing.expectError(error.OutOfMemory, C.decode(failing.allocator(), json, &diag));
        try expectDiagUntouched(diag, &segs);
    }

    // 4. FixedWorkspace PlanFull (names buffer too small) leaves diag UNTOUCHED!
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var tiny_names: [2]u8 = undefined;
        var fws = codec.FixedWorkspace(u8){ .cells = &.{}, .names = &tiny_names };
        var diag = makeSentinelDiag(&segs);
        try testing.expectError(
            error.PlanFull,
            C.decodeWithWorkspace(arena.allocator(), &fws, "{}", &diag),
        );
        try expectDiagUntouched(diag, &segs);
    }

    // 5. Duplicate keys, missing required key, unknown key -> 0 allocs and exact diag!
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        var counter = CountingAllocator{ .backing = failing.allocator() };
        var diag = codec.Diagnostic{ .storage = &segs };

        const dup = "{\"a\":\"1\",\"a\":\"2\",\"c\":\"\",\"fixed\":{\"x\":1,\"y\":0,\"flag\":true},\"arr\":[0,0]}";
        try testing.expectError(error.DuplicateKey, C.decode(counter.allocator(), dup, &diag));
        try testing.expectEqual(codec.Reason.DuplicateKey, diag.reason);
        try testing.expectEqual(@as(usize, 0), counter.alloc_count);

        const miss = "{\"a\":\"1\",\"fixed\":{\"x\":1,\"y\":0,\"flag\":true},\"arr\":[0,0]}";
        try testing.expectError(error.MissingKey, C.decode(counter.allocator(), miss, &diag));
        try testing.expectEqual(codec.Reason.MissingKey, diag.reason);

        const unk = "{\"a\":\"1\",\"c\":\"\",\"nope\":1,\"fixed\":{\"x\":1,\"y\":0,\"flag\":true},\"arr\":[0,0]}";
        try testing.expectError(error.UnknownKey, C.decode(counter.allocator(), unk, &diag));
        try testing.expectEqual(codec.Reason.UnknownKey, diag.reason);
    }

    // 6. Escaped keys, escaped strings, surrogate pairs, explicit null & present optional -> exact 1 allocation!
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var counter = CountingAllocator{ .backing = arena.allocator() };
        const json =
            \\{"k\"esc\n":"val\uD83D\uDE00","d":null,"arr":[-9223372036854775808,9223372036854775807],"c":"line1\nline2\t\"q\"","fixed":{"flag":true,"y":1.5,"x":-42},"b":"caf\u00e9","a":"plain"}
        ;
        const val = try C.decode(counter.allocator(), json, null);
        try testing.expectEqual(@as(usize, 1), counter.alloc_count);
        try testing.expectEqual(@as(usize, 0), counter.resize_count);
        try testing.expectEqual(@as(usize, 0), counter.remap_count);
        try testing.expectEqualStrings("plain", val.a);
        try testing.expectEqualStrings("café", val.b.?);
        try testing.expectEqualStrings("line1\nline2\t\"q\"", val.c);
        try testing.expectEqual(@as(?[]u8, null), val.d);
        try testing.expectEqualStrings("val😀", val.@"k\"esc\n".?);
        try testing.expectEqual(
            "plain".len + "café".len + "line1\nline2\t\"q\"".len + "val😀".len,
            counter.last_len,
        );
    }

    // 7. Nested diagnostic path accuracy inside text-only struct
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(
            error.InvalidNumber,
            C.decode(arena.allocator(), "{\"a\":\"ok\",\"c\":\"\",\"fixed\":{\"x\":01,\"y\":0,\"flag\":true},\"arr\":[1,2]}", &diag),
        );
        try testing.expectEqual(@as(usize, 2), diag.depth);
        try testing.expectEqualStrings("fixed", diag.path[0].field);
        try testing.expectEqualStrings("x", diag.path[1].field);

        try testing.expectError(
            error.OutOfRange,
            C.decode(arena.allocator(), "{\"a\":\"ok\",\"c\":\"\",\"fixed\":{\"x\":1,\"y\":0,\"flag\":true},\"arr\":[1,99999999999999999999]}", &diag),
        );
        try testing.expectEqual(@as(usize, 2), diag.depth);
        try testing.expectEqualStrings("arr", diag.path[0].field);
        try testing.expectEqual(@as(usize, 1), diag.path[1].index);
    }
}

test "readKey / readKeyColon length invariance on oversized unknown keys (<16B vs >=16B remaining)" {
    const SmallKey = struct { a: i64 };
    const CS = codec.Codec(SmallKey);
    const SmallKeyText = struct { a: []const u8 };
    const CST = codec.Codec(SmallKeyText);

    var segs: [4]codec.Segment = undefined;

    for ([_][]const u8{
        "{\"bb\" 1}",
        "{\"bb\" 1, \"padding_sixteen\": 0}",
    }) |wire| {
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.UnknownKey, CS.decode(testing.allocator, wire, &diag));
        try testing.expectEqual(codec.Reason.UnknownKey, diag.reason);
        try testing.expectEqual(@as(usize, 1), diag.offset);
        try testing.expectError(error.UnknownKey, CS.decode(testing.allocator, wire, null));
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "{\"bb\" \"x\"}",
        "{\"bb\" \"x\", \"padding_sixteen\": \"y\"}",
    }) |wire| {
        var diag = codec.Diagnostic{ .storage = &segs };
        try testing.expectError(error.UnknownKey, CST.decode(arena.allocator(), wire, &diag));
        try testing.expectEqual(codec.Reason.UnknownKey, diag.reason);
        try testing.expectEqual(@as(usize, 1), diag.offset);
        try testing.expectError(error.UnknownKey, CST.decode(arena.allocator(), wire, null));
    }
}

test "Sequential enums backed by i8, i32, u128 (and single-variant / non-sequential signed) encode and decode round-trip" {
    const SignedSeqEnum8 = enum(i8) { a = 0, b = 1, c = 2 };
    const SignedSeqEnum32 = enum(i32) { x = 0, y = 1 };
    const WideSeqEnum128 = enum(u128) { zero = 0, one = 1 };
    const SingleEnum = enum { only };
    const NonSeqSignedEnum = enum(i8) { neg = -1, pos = 5 };

    inline for (.{
        .{ SignedSeqEnum8, SignedSeqEnum8.a, "\"a\"" },
        .{ SignedSeqEnum8, SignedSeqEnum8.b, "\"b\"" },
        .{ SignedSeqEnum8, SignedSeqEnum8.c, "\"c\"" },
        .{ SignedSeqEnum32, SignedSeqEnum32.x, "\"x\"" },
        .{ SignedSeqEnum32, SignedSeqEnum32.y, "\"y\"" },
        .{ WideSeqEnum128, WideSeqEnum128.zero, "\"zero\"" },
        .{ WideSeqEnum128, WideSeqEnum128.one, "\"one\"" },
        .{ SingleEnum, SingleEnum.only, "\"only\"" },
        .{ NonSeqSignedEnum, NonSeqSignedEnum.neg, "\"neg\"" },
        .{ NonSeqSignedEnum, NonSeqSignedEnum.pos, "\"pos\"" },
    }) |case| {
        const E = case[0];
        const val = case[1];
        const expected = case[2];
        const C = codec.Codec(E);

        const encoded = try encodeToSlice(E, testing.allocator, val);
        defer testing.allocator.free(encoded);
        try testing.expectEqualStrings(expected, encoded);

        const decoded = try C.decode(testing.allocator, encoded, null);
        try testing.expectEqual(val, decoded);
    }
}

test "EncodeOptions.validate_utf8 strict vs trusted mode across structs, unions, arrays, escapes, and tiny buffers" {
    // 1. Byte-for-byte parity between encode(), encodeWithOptions(true), and encodeWithOptions(false)
    //    on valid ASCII, escaped, and multilingual UTF-8 structs, unions, arrays, and recursive trees.
    var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer gen_arena.deinit();
    const ga = gen_arena.allocator();

    inline for (.{ types.TaggedReport, types.SchemaRecord, types.CustomTagged, types.Node, types.Wide64 }) |T| {
        const val = try fixtures.generate(T, ga, .{
            .seed = 42,
            .max_array_length = 4,
            .max_depth = 4,
            .max_nodes = 32,
            .escapes = true,
        });
        const enc_default = try encodeToSlice(T, testing.allocator, val);
        defer testing.allocator.free(enc_default);
        const enc_strict = try encodeWithOptionsToSlice(T, testing.allocator, val, .{ .validate_utf8 = true });
        defer testing.allocator.free(enc_strict);
        const enc_trusted = try encodeWithOptionsToSlice(T, testing.allocator, val, .{ .validate_utf8 = false });
        defer testing.allocator.free(enc_trusted);

        try testing.expectEqualStrings(enc_default, enc_strict);
        try testing.expectEqualStrings(enc_default, enc_trusted);
    }

    // 2. Multilingual UTF-8 + every control char 0x00..0x1f + '"' + '\\' in short/long strings,
    //    leading optional fields, mutable []u8, fixed arrays of strings, and unions.
    const MixedText = struct {
        pub const json_schema = .{
            .fields = .{
                .opt_first = .{ .required = false },
            },
        };
        opt_first: ?[]const u8 = null,
        short_utf8: []const u8,
        long_utf8: []const u8,
        controls: []const u8,
        mut_text: []u8,
        fixed_strs: [3][]const u8,
        u: union(enum) {
            opt_arm: struct {
                pub const json_schema = .{
                    .fields = .{
                        .maybe = .{ .required = false },
                    },
                };
                maybe: ?[]const u8 = null,
                body: []const u8,
            },
            req_arm: struct {
                tag: []const u8,
            },
        },
    };

    var all_ctrl: [34]u8 = undefined;
    for (0..32) |i| all_ctrl[i] = @intCast(i);
    all_ctrl[32] = '"';
    all_ctrl[33] = '\\';
    var mut_buf = "Débora & 橋本\n\"\\".*;

    const mixed = MixedText{
        .opt_first = "café",
        .short_utf8 = "東京🚲",
        .long_utf8 = "東京の夜行列車で旅をしながら、美しい海岸線と古い街並みを眺める時間は格別です。 café crème et croissants chauds 🚲🚆✨",
        .controls = &all_ctrl,
        .mut_text = &mut_buf,
        .fixed_strs = .{ "short", "0123456789abcdef0123456789abcdef", "é\"\\\n\x00\x1f" },
        .u = .{ .opt_arm = .{ .maybe = "río", .body = "El análisis multilíngüe 🌍🔥🚀 \"quoted\" \\slash" } },
    };

    const m_def = try encodeToSlice(MixedText, testing.allocator, mixed);
    defer testing.allocator.free(m_def);
    const m_strict = try encodeWithOptionsToSlice(MixedText, testing.allocator, mixed, .{ .validate_utf8 = true });
    defer testing.allocator.free(m_strict);
    const m_trusted = try encodeWithOptionsToSlice(MixedText, testing.allocator, mixed, .{ .validate_utf8 = false });
    defer testing.allocator.free(m_trusted);
    try testing.expectEqualStrings(m_def, m_strict);
    try testing.expectEqualStrings(m_def, m_trusted);

    // 3. Invalid UTF-8 across short/long strings & tiny buffers (0..64B):
    //    strict mode returns error.InvalidText; trusted mode passes raw high bytes through
    //    and still escapes < 0x20, '"', '\\' (and returns WriteFailed on undersized fixed buffers).
    const StrBox = struct { s: []const u8 };
    const CBox = codec.Codec(StrBox);
    const bad_inputs = [_]struct { raw: []const u8, expected_json: []const u8 }{
        .{ .raw = "\xff", .expected_json = "{\"s\":\"\xff\"}" },
        .{ .raw = "\xed\xa0\x80", .expected_json = "{\"s\":\"\xed\xa0\x80\"}" },
        .{ .raw = "\xc0\x80", .expected_json = "{\"s\":\"\xc0\x80\"}" },
        .{ .raw = "\xe0\xa0", .expected_json = "{\"s\":\"\xe0\xa0\"}" },
        .{ .raw = "x\xff\"\\\n\x01\x1fy", .expected_json = "{\"s\":\"x\xff\\\"\\\\\\n\\u0001\\u001fy\"}" },
        .{
            .raw = "0123456789abcdef0123456789abcdef0123456789abcdef\xed\xa0\x80\"\\\r\t\x00end",
            .expected_json = "{\"s\":\"0123456789abcdef0123456789abcdef0123456789abcdef\xed\xa0\x80\\\"\\\\\\r\\t\\u0000end\"}",
        },
        .{
            .raw = "0123456789abcdef0123456789abcdef\xf0\x90\x80",
            .expected_json = "{\"s\":\"0123456789abcdef0123456789abcdef\xf0\x90\x80\"}",
        },
    };

    var tiny_buf: [64]u8 = undefined;
    for (bad_inputs) |tc| {
        const box = StrBox{ .s = tc.raw };

        // Full allocating writer: default & strict reject with InvalidText
        try testing.expectError(error.InvalidText, encodeToSlice(StrBox, testing.allocator, box));
        try testing.expectError(error.InvalidText, encodeWithOptionsToSlice(StrBox, testing.allocator, box, .{ .validate_utf8 = true }));

        // Trusted mode succeeds and emits exact expected bytes (with escapes intact)
        const trusted_out = try encodeWithOptionsToSlice(StrBox, testing.allocator, box, .{ .validate_utf8 = false });
        defer testing.allocator.free(trusted_out);
        try testing.expectEqualStrings(tc.expected_json, trusted_out);

        // Tiny buffers 0..64B: strict ALWAYS rejects with InvalidText;
        // trusted returns WriteFailed when cap < expected_json.len and exact output when cap >= expected_json.len.
        for ([_]usize{ 0, 1, 2, 4, 7, 8, 15, 16, 31, 32, 48, 64 }) |cap| {
            var w_def = std.Io.Writer.fixed(tiny_buf[0..cap]);
            try testing.expectError(error.InvalidText, CBox.encode(&w_def, box));

            var w_strict = std.Io.Writer.fixed(tiny_buf[0..cap]);
            try testing.expectError(error.InvalidText, CBox.encodeWithOptions(&w_strict, box, .{ .validate_utf8 = true }));

            var w_trusted = std.Io.Writer.fixed(tiny_buf[0..cap]);
            if (cap < tc.expected_json.len) {
                try testing.expectError(error.WriteFailed, CBox.encodeWithOptions(&w_trusted, box, .{ .validate_utf8 = false }));
            } else {
                try CBox.encodeWithOptions(&w_trusted, box, .{ .validate_utf8 = false });
                try testing.expectEqualStrings(tc.expected_json, w_trusted.buffered());
            }
        }
    }

    // 4. NonFinite and DepthLimit remain strictly enforced when validate_utf8 = false.
    const FBox = struct { x: f64, y: f32 };
    var err_buf: [64]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);
    try testing.expectError(error.NonFinite, codec.Codec(FBox).encodeWithOptions(&err_w, .{ .x = std.math.nan(f64), .y = 0 }, .{ .validate_utf8 = false }));
    try testing.expectError(error.NonFinite, codec.Codec(FBox).encodeWithOptions(&err_w, .{ .x = std.math.inf(f64), .y = 0 }, .{ .validate_utf8 = false }));
    try testing.expectError(error.NonFinite, codec.Codec(FBox).encodeWithOptions(&err_w, .{ .x = 0, .y = -std.math.inf(f32) }, .{ .validate_utf8 = false }));

    var deep_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer deep_arena.deinit();
    var node = types.Node{ .name = "leaf", .children = &.{} };
    for (0..33) |_| {
        const kids = try deep_arena.allocator().alloc(types.Node, 1);
        kids[0] = node;
        node = .{ .name = "n", .children = kids };
    }
    var deep_out = std.Io.Writer.Allocating.init(testing.allocator);
    defer deep_out.deinit();
    try testing.expectError(error.DepthLimit, codec.Codec(types.Node).encodeWithOptions(&deep_out.writer, node, .{ .validate_utf8 = false }));
}
