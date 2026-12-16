const std = @import("std");
const testing = std.testing;
const codec = @import("codec");
const fixtures = @import("fixtures");
const types = fixtures.types;

fn isResourceError(err: codec.DecodeError) bool {
    return switch (err) {
        error.OutOfMemory,
        error.PlanFull,
        error.DepthLimit,
        error.ProbeLimit,
        error.SizeOverflow,
        error.Inconsistent,
        => true,
        else => false,
    };
}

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

fn expectDiagUntouched(diag: codec.Diagnostic, storage: []const codec.Segment) !void {
    try testing.expectEqual(codec.Reason.UnknownTag, diag.reason);
    try testing.expectEqual(@as(usize, 0xabcdef01), diag.offset);
    try testing.expectEqual(@as(usize, 777), diag.depth);
    try testing.expectEqual(@as(usize, 1), diag.path.len);
    for (storage) |s| {
        try testing.expectEqual(codec.Segment{ .index = 0xfeedface }, s);
    }
}

fn expectDepthLimit(comptime T: type, input: []const u8) !void {
    const C = codec.Codec(T);
    var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
    defer ews.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var segs: [8]codec.Segment = undefined;
    var diag = makeSentinelDiag(&segs);

    try testing.expectError(
        error.DepthLimit,
        C.decodeWithWorkspace(arena.allocator(), &ews, input, &diag),
    );
    try expectDiagUntouched(diag, &segs);
}

// ============================================================================
// 1. 10,000-deep nesting bombs (must return DepthLimit, never stack overflow)
// ============================================================================

test "adversarial 10,000 consecutive '[' and '{' and alternating nesting bombs return DepthLimit" {
    const n: usize = 10_000;

    // 10,000 consecutive '['
    const brackets = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(brackets);
    @memset(brackets, '[');

    // 10,000 consecutive '{'
    const braces = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(braces);
    @memset(braces, '{');

    // 10,000 alternating "[{[{..."
    const alt = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(alt);
    for (alt, 0..) |*b, i| b.* = if (i % 2 == 0) '[' else '{';

    // 10,000 repeated "{\"a\":"
    const obj_chain = try testing.allocator.alloc(u8, n * 5);
    defer testing.allocator.free(obj_chain);
    for (0..n) |i| @memcpy(obj_chain[i * 5 .. i * 5 + 5], "{\"a\":");

    // 10,000 repeated "{\"children\":[" (matches Node schema!)
    const node_pat = "{\"children\":[";
    const node_bomb = try testing.allocator.alloc(u8, n * node_pat.len);
    defer testing.allocator.free(node_bomb);
    for (0..n) |i| @memcpy(node_bomb[i * node_pat.len .. (i + 1) * node_pat.len], node_pat);

    // 10,000 repeated "{\"arguments\":[" (matches Expression late-tag probe!)
    const expr_pat = "{\"arguments\":[";
    const expr_bomb = try testing.allocator.alloc(u8, n * expr_pat.len);
    defer testing.allocator.free(expr_bomb);
    for (0..n) |i| @memcpy(expr_bomb[i * expr_pat.len .. (i + 1) * expr_pat.len], expr_pat);

    // SIMD nested_array bomb inside Polygon.vertices
    const poly_prefix = "{\"vertices\":";
    const poly_bomb = try testing.allocator.alloc(u8, poly_prefix.len + n);
    defer testing.allocator.free(poly_bomb);
    @memcpy(poly_bomb[0..poly_prefix.len], poly_prefix);
    @memset(poly_bomb[poly_prefix.len..], '[');

    const poly_brace_bomb = try testing.allocator.alloc(u8, poly_prefix.len + 1 + n);
    defer testing.allocator.free(poly_brace_bomb);
    @memcpy(poly_brace_bomb[0..poly_prefix.len], poly_prefix);
    poly_brace_bomb[poly_prefix.len] = '[';
    @memset(poly_brace_bomb[poly_prefix.len + 1 ..], '{');

    // 10,000 alternating valid "[{\"a\":[{\"a\":..."
    const alt_pat = "[{\"a\":";
    const valid_alt = try testing.allocator.alloc(u8, n * alt_pat.len);
    defer testing.allocator.free(valid_alt);
    for (0..n) |i| @memcpy(valid_alt[i * alt_pat.len .. (i + 1) * alt_pat.len], alt_pat);

    // Deep nested array type (recursive array of arrays via wrapper)
    const RecArr = struct {
        const Self = @This();
        a: []const Self,
    };
    const rec_arr_pat = "{\"a\":[";
    const rec_arr_bomb = try testing.allocator.alloc(u8, n * rec_arr_pat.len);
    defer testing.allocator.free(rec_arr_bomb);
    for (0..n) |i| @memcpy(rec_arr_bomb[i * rec_arr_pat.len .. (i + 1) * rec_arr_pat.len], rec_arr_pat);

    try expectDepthLimit(types.Node, node_bomb);
    try expectDepthLimit(types.Expression, expr_bomb);
    try expectDepthLimit(types.Expression, obj_chain);
    try expectDepthLimit(types.Polygon, poly_bomb);
    try expectDepthLimit(types.Polygon, poly_brace_bomb);
    try expectDepthLimit(RecArr, rec_arr_bomb);

    // Late-tag union probe skipping 10,000-deep valid '[', '{"a":', and '[{"a":' bombs -> MUST return DepthLimit
    const LateProbeTarget = union(enum) {
        a: struct { x: []const u8, junk: u32 },
        b: struct { y: u32 },
    };
    const skip_brackets = try std.fmt.allocPrint(testing.allocator, "{{\"junk\":{s}", .{brackets});
    defer testing.allocator.free(skip_brackets);
    try expectDepthLimit(LateProbeTarget, skip_brackets);

    const skip_obj_chain = try std.fmt.allocPrint(testing.allocator, "{{\"junk\":{s}", .{obj_chain});
    defer testing.allocator.free(skip_obj_chain);
    try expectDepthLimit(LateProbeTarget, skip_obj_chain);

    const skip_valid_alt = try std.fmt.allocPrint(testing.allocator, "{{\"junk\":{s}", .{valid_alt});
    defer testing.allocator.free(skip_valid_alt);
    try expectDepthLimit(LateProbeTarget, skip_valid_alt);

    // Raw 10,000 '[' / '{' / '[{[{' / '{"a":' on every representative type: never panics or overflows stack!
    inline for (.{ types.Point, types.Matrix, types.Tensor, types.Node, types.Expression, types.TaggedReport, types.Polygon, LateProbeTarget }) |T| {
        const C = codec.Codec(T);
        var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
        defer ews.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        for ([_][]const u8{ brackets, braces, alt, obj_chain, valid_alt }) |bomb| {
            var segs: [4]codec.Segment = undefined;
            var diag = makeSentinelDiag(&segs);
            const res = C.decodeWithWorkspace(arena.allocator(), &ews, bomb, &diag);
            try testing.expect(std.meta.isError(res));
            if (res) |_| unreachable else |err| {
                if (isResourceError(err)) try expectDiagUntouched(diag, &segs);
            }
        }
    }
}

// ============================================================================
// 2. Depth boundary cases (depth 63/64 valid vs 65 -> DepthLimit)
// ============================================================================

test "adversarial depth boundary across Node, probe skipValue, and SIMD nested_array" {
    // 32 nested Nodes = 32 objects + 31 non-empty arrays + 1 leaf empty array = 64 containers -> VALID!
    // Wait: let's check exact depth for Node:
    // Node 0 `{` (depth 1) -> `children: [` (depth 2) -> Node 1 `{` (depth 3) -> ...
    // Node 31 `{` (depth 63) -> `children: [` (depth 64) -> `]` -> VALID!
    // Node 32 `{` (depth 65) -> DepthLimit!
    {
        const C = codec.Codec(types.Node);
        var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
        defer ews.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        // Depth 64 (32 Nodes: leaf array enters at depth 63 -> 64): MUST SUCCEED
        var ok_buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer ok_buf.deinit();
        for (0..31) |_| try ok_buf.writer.writeAll("{\"name\":\"a\",\"children\":[");
        try ok_buf.writer.writeAll("{\"name\":\"leaf\",\"children\":[]}");
        for (0..31) |_| try ok_buf.writer.writeAll("]}");
        const ok_wire = try ok_buf.toOwnedSlice();
        defer testing.allocator.free(ok_wire);
        const ok_node = try C.decodeWithWorkspace(arena.allocator(), &ews, ok_wire, null);
        try testing.expectEqualStrings("a", ok_node.name);

        // Depth 65 (33 Nodes): MUST return DepthLimit
        var bad_buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer bad_buf.deinit();
        for (0..32) |_| try bad_buf.writer.writeAll("{\"name\":\"a\",\"children\":[");
        try bad_buf.writer.writeAll("{\"name\":\"leaf\",\"children\":[]}");
        for (0..32) |_| try bad_buf.writer.writeAll("]}");
        const bad_wire = try bad_buf.toOwnedSlice();
        defer testing.allocator.free(bad_wire);
        try expectDepthLimit(types.Node, bad_wire);
    }

    // Probe skipValue boundary: outer union object is depth 1, skipped array adds 64 -> depth 65 -> DepthLimit
    {
        const ProbeU = union(enum) {
            a: struct { v: u32 },
            b: struct { w: u32 },
        };
        var bad = std.Io.Writer.Allocating.init(testing.allocator);
        defer bad.deinit();
        try bad.writer.writeAll("{\"v\":");
        for (0..64) |_| try bad.writer.writeByte('[');
        for (0..64) |_| try bad.writer.writeByte(']');
        try bad.writer.writeAll(",\"type\":\"a\"}");
        const wire = try bad.toOwnedSlice();
        defer testing.allocator.free(wire);
        try expectDepthLimit(ProbeU, wire);
    }

    // SIMD nested_array depth boundary: Polygon root `{` (depth 1) -> `vertices: [` (depth 2) -> 63 nested `[` -> depth 65 -> DepthLimit
    {
        var bad = std.Io.Writer.Allocating.init(testing.allocator);
        defer bad.deinit();
        try bad.writer.writeAll("{\"vertices\":[");
        for (0..63) |_| try bad.writer.writeByte('[');
        for (0..63) |_| try bad.writer.writeByte(']');
        try bad.writer.writeAll("]}");
        const wire = try bad.toOwnedSlice();
        defer testing.allocator.free(wire);
        try expectDepthLimit(types.Polygon, wire);
    }
}

// ============================================================================
// 3. Truncated prefixes at EVERY byte offset
// ============================================================================

fn testAllTruncations(comptime T: type, seed: u64) !void {
    var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer gen_arena.deinit();
    const ex = try fixtures.emit(T, gen_arena.allocator(), .{
        .seed = seed,
        .max_depth = 3,
        .max_nodes = 16,
        .max_array_length = 3,
        .escapes = true,
        .unicode_escapes = (seed & 1) != 0,
    });

    const C = codec.Codec(T);
    var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
    defer ews.deinit();

    for (0..ex.json.len) |cut| {
        // Exact-sized allocation for each prefix so unpadded SIMD tail loads are exercised!
        const prefix = try testing.allocator.dupe(u8, ex.json[0..cut]);
        defer testing.allocator.free(prefix);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);
        const res = C.decodeWithWorkspace(arena.allocator(), &ews, prefix, &diag);
        try testing.expect(std.meta.isError(res));
        if (res) |_| unreachable else |err| {
            if (isResourceError(err)) try expectDiagUntouched(diag, &segs);
        }
    }
}

test "adversarial truncated prefixes at every byte offset across representative shapes" {
    try testAllTruncations(types.Point, 1);
    try testAllTruncations(types.OddInts, 2);
    try testAllTruncations(types.TaggedReport, 3);
    try testAllTruncations(types.Node, 4);
    try testAllTruncations(types.Expression, 5);
    try testAllTruncations(types.Polygon, 6);
    try testAllTruncations(types.SchemaRecord, 7);
    try testAllTruncations(types.ZstHolder, 8);
}

// ============================================================================
// 4. Systematic seeded mutation generator (invalid/adversarial byte & structure mutations)
// ============================================================================

fn mutateJson(allocator: std.mem.Allocator, rng: std.Random, base: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, base);

    const strategy = rng.uintLessThan(u8, 8);
    if (out.items.len == 0) return out.toOwnedSlice(allocator);

    switch (strategy) {
        0 => {
            // Flip 1..4 random bytes
            const flips = 1 + rng.uintLessThan(usize, 4);
            for (0..flips) |_| {
                const idx = rng.uintLessThan(usize, out.items.len);
                out.items[idx] ^= @as(u8, 1) << rng.int(u3);
            }
        },
        1 => {
            // Delete a structural delimiter (comma, colon, quote, brace, bracket)
            for (out.items, 0..) |b, i| {
                if ((b == ',' or b == ':' or b == '"' or b == '{' or b == '}' or b == '[' or b == ']') and rng.uintLessThan(u8, 3) == 0) {
                    _ = out.orderedRemove(i);
                    break;
                }
            }
        },
        2 => {
            // Insert adversarial byte (NUL, 0xFF, backslash, quote, comma, colon, brace)
            const nasty = [_]u8{ 0x00, 0x1f, 0x80, 0xc0, 0xff, '\\', '"', ',', ':', '{', '}', '[', ']' };
            const pos = rng.uintAtMost(usize, out.items.len);
            try out.insert(allocator, pos, nasty[rng.uintLessThan(usize, nasty.len)]);
        },
        3 => {
            // Splice random escape or malformed surrogate inside first quote
            if (std.mem.findScalar(u8, out.items, '"')) |q| {
                const payloads = [_][]const u8{ "\\uD800", "\\uDC00", "\\u123G", "\\x", "\\", "\x00", "\xff\xfe" };
                const p = payloads[rng.uintLessThan(usize, payloads.len)];
                try out.insertSlice(allocator, q + 1, p);
            }
        },
        4 => {
            // Duplicate a slice of the JSON in the middle
            const start = rng.uintLessThan(usize, out.items.len);
            const len = @min(out.items.len - start, 1 + rng.uintLessThan(usize, 16));
            const dup = try allocator.dupe(u8, out.items[start .. start + len]);
            defer allocator.free(dup);
            const dst = rng.uintAtMost(usize, out.items.len);
            try out.insertSlice(allocator, dst, dup);
        },
        5 => {
            // Append trailing garbage
            const tails = [_][]const u8{ " ", " 0", ",", "}", "]", "\"x\"", "null", "\xff" };
            try out.appendSlice(allocator, tails[rng.uintLessThan(usize, tails.len)]);
        },
        6 => {
            // Replace a value token after ':' with a mismatched JSON type
            if (std.mem.findScalar(u8, out.items, ':')) |colon| {
                const repls = [_][]const u8{ "null", "true", "false", "{}", "[]", "\"bad\"", "1e99999", "01", "-01" };
                const r = repls[rng.uintLessThan(usize, repls.len)];
                try out.insertSlice(allocator, colon + 1, r);
            }
        },
        else => {
            // Truncate to a random length
            const cut = rng.uintLessThan(usize, out.items.len);
            out.shrinkRetainingCapacity(cut);
        },
    }

    return out.toOwnedSlice(allocator);
}

fn runMutations(comptime T: type, count: usize) !void {
    const C = codec.Codec(T);
    var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
    defer ews.deinit();
    var gen_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer gen_arena.deinit();

    var prng = std.Random.DefaultPrng.init(0xbadc0ffee1234567 ^ @sizeOf(T));
    const rng = prng.random();

    for (0..count) |i| {
        _ = gen_arena.reset(.retain_capacity);
        const ex = try fixtures.emit(T, gen_arena.allocator(), .{
            .seed = i + 1000,
            .max_depth = 3,
            .max_nodes = 20,
            .max_array_length = 4,
            .escapes = (i & 1) != 0,
            .unicode_escapes = (i & 2) != 0,
        });
        const mutated = try mutateJson(testing.allocator, rng, ex.json);
        defer testing.allocator.free(mutated);

        var out_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer out_arena.deinit();
        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);

        if (C.decodeWithWorkspace(out_arena.allocator(), &ews, mutated, &diag)) |val| {
            // A benign mutation (e.g., changing a digit or whitespace) succeeded:
            // diag must be untouched and re-encoding must succeed cleanly!
            try expectDiagUntouched(diag, &segs);
            var enc = std.Io.Writer.Allocating.init(testing.allocator);
            defer enc.deinit();
            try C.encode(&enc.writer, val);
        } else |err| {
            if (isResourceError(err)) {
                try expectDiagUntouched(diag, &segs);
            } else {
                // WireError: diag.offset must be <= mutated.len and diag.path.len <= segs.len
                try testing.expect(diag.offset <= mutated.len);
                try testing.expect(diag.path.len <= segs.len);
            }
        }
    }
}

test "adversarial seeded byte and structural mutations never panic, leak, or corrupt diag" {
    try runMutations(types.Point, 80);
    try runMutations(types.OddInts, 80);
    try runMutations(types.Floats, 80);
    try runMutations(types.Polygon, 80);
    try runMutations(types.TaggedReport, 100);
    try runMutations(types.Node, 80);
    try runMutations(types.Expression, 80);
    try runMutations(types.SchemaRecord, 80);
}

// ============================================================================
// 5. Malformed UTF-8, lone surrogates, control chars, bad escapes, overlong keys
// ============================================================================

test "adversarial malformed UTF-8, surrogates, control chars, escapes, and overlong keys" {
    const StrBox = struct { s: []const u8 };
    const CS = codec.Codec(StrBox);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const bad_strings = [_][]const u8{
        // Overlong UTF-8
        "{\"s\":\"\xc0\xaf\"}",
        "{\"s\":\"\xe0\x80\xaf\"}",
        "{\"s\":\"\xf0\x80\x80\xaf\"}",
        // Truncated multibyte
        "{\"s\":\"\xc2\"}",
        "{\"s\":\"\xe2\x82\"}",
        "{\"s\":\"\xf0\x9f\x98\"}",
        // Invalid lead/continuation bytes
        "{\"s\":\"\x80\"}",
        "{\"s\":\"\xc0\"}",
        "{\"s\":\"\xc1\"}",
        "{\"s\":\"\xf5\x80\x80\x80\"}",
        "{\"s\":\"\xfe\"}",
        "{\"s\":\"\xff\"}",
        // UTF-8 encoded surrogates
        "{\"s\":\"\xed\xa0\x80\"}",
        "{\"s\":\"\xed\xbf\xbf\"}",
        // Lone/reversed surrogates in \u escapes
        "{\"s\":\"\\uD800\"}",
        "{\"s\":\"\\uDBFF\"}",
        "{\"s\":\"\\uDC00\"}",
        "{\"s\":\"\\uDFFF\"}",
        "{\"s\":\"\\uD800abc\"}",
        "{\"s\":\"\\uD800\\u0041\"}",
        "{\"s\":\"\\uDC00\\uD800\"}",
        // Malformed \u hex
        "{\"s\":\"\\u\"}",
        "{\"s\":\"\\u12\"}",
        "{\"s\":\"\\u123\"}",
        "{\"s\":\"\\u123G\"}",
        "{\"s\":\"\\u-001\"}",
        // Bad escape characters
        "{\"s\":\"\\x41\"}",
        "{\"s\":\"\\a\"}",
        "{\"s\":\"\\0\"}",
        "{\"s\":\"\\'\"}",
        "{\"s\":\"\\",
    };

    for (bad_strings) |wire| {
        const res = CS.decode(arena.allocator(), wire, null);
        try testing.expect(res == error.InvalidText or res == error.Syntax);
    }

    // Raw control characters 0x00..0x1F inside string values MUST fail with InvalidText
    for (0..0x20) |c| {
        var wire = "{\"s\":\"_\"}".*;
        wire[6] = @intCast(c);
        try testing.expectError(error.InvalidText, CS.decode(arena.allocator(), &wire, null));
    }

    // Raw control characters 0x00..0x1F inside object keys MUST fail with InvalidText
    for (0..0x20) |c| {
        var wire = "{\"_\":\"a\"}".*;
        wire[2] = @intCast(c);
        try testing.expectError(error.InvalidText, CS.decode(arena.allocator(), &wire, null));
    }

    // Overlong key (> max_name_bytes) with invalid UTF-8/surrogate MUST return InvalidText, NOT UnknownKey
    {
        var buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer buf.deinit();
        try buf.writer.writeAll("{\"");
        for (0..128) |_| try buf.writer.writeByte('k');
        try buf.writer.writeAll("\\uD800\":1}");
        const wire = try buf.toOwnedSlice();
        defer testing.allocator.free(wire);
        try testing.expectError(error.InvalidText, CS.decode(arena.allocator(), wire, null));
    }

    // Overlong key with valid UTF-8 returns UnknownKey (NOT PlanFull)
    {
        var buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer buf.deinit();
        try buf.writer.writeAll("{\"");
        for (0..128) |_| try buf.writer.writeByte('k');
        try buf.writer.writeAll("\":\"v\"}");
        const wire = try buf.toOwnedSlice();
        defer testing.allocator.free(wire);
        try testing.expectError(error.UnknownKey, CS.decode(arena.allocator(), wire, null));
    }
}

// ============================================================================
// 6. Malformed & extreme numbers
// ============================================================================

test "adversarial malformed and extreme numbers" {
    const FBox = struct { v: f64 };
    const IBox = struct { v: i64 };
    const UBox = struct { v: u64 };

    const bad_nums = [_][]const u8{
        "01",
        "-01",
        "+1",
        ".5",
        "1.",
        "1e",
        "1e+",
        "1e-",
        "NaN",
        "Infinity",
        "-Infinity",
        "1.2.3",
        "--1",
        "0x10",
        "1_000",
        "-",
        "",
    };

    for (bad_nums) |tok| {
        const wire = try std.fmt.allocPrint(testing.allocator, "{{\"v\":{s}}}", .{tok});
        defer testing.allocator.free(wire);
        try testing.expect(std.meta.isError(codec.Codec(FBox).decode(testing.allocator, wire, null)));
        try testing.expect(std.meta.isError(codec.Codec(IBox).decode(testing.allocator, wire, null)));
        try testing.expect(std.meta.isError(codec.Codec(UBox).decode(testing.allocator, wire, null)));
    }

    // Extreme float overflows -> OutOfRange
    try testing.expectError(error.OutOfRange, codec.Codec(FBox).decode(testing.allocator, "{\"v\":1e99999}", null));
    try testing.expectError(error.OutOfRange, codec.Codec(FBox).decode(testing.allocator, "{\"v\":-1e99999}", null));

    // 100-digit integer -> OutOfRange
    var big_int = std.Io.Writer.Allocating.init(testing.allocator);
    defer big_int.deinit();
    try big_int.writer.writeAll("{\"v\":");
    for (0..100) |_| try big_int.writer.writeByte('9');
    try big_int.writer.writeByte('}');
    const big_wire = try big_int.toOwnedSlice();
    defer testing.allocator.free(big_wire);
    try testing.expectError(error.OutOfRange, codec.Codec(IBox).decode(testing.allocator, big_wire, null));
    try testing.expectError(error.OutOfRange, codec.Codec(UBox).decode(testing.allocator, big_wire, null));
}

// ============================================================================
// 7. SIMD array corner cases & unpadded page/tail boundaries
// ============================================================================

test "adversarial SIMD numeric_array, nested_array corner cases, and unpadded lengths 0..64" {
    const NumArr = struct { a: []const i32 };
    const CN = codec.Codec(NumArr);
    var nws: CN.Workspace = .{};
    defer nws.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for ([_][]const u8{
        "{\"a\":[1,2,]}",
        "{\"a\":[1 2]}",
        "{\"a\":[1,,2]}",
        "{\"a\":[,1]}",
        "{\"a\":[,]}",
        "{\"a\":[1,true]}",
        "{\"a\":[1,null]}",
        "{\"a\":[[1]]}",
        "{\"a\":[\"1\"]}",
        "{\"a\":[1\\ ]}",
        "{\"a\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,]}",
        "{\"a\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15 16]}",
    }) |bad| {
        const exact = try testing.allocator.dupe(u8, bad);
        defer testing.allocator.free(exact);
        try testing.expect(std.meta.isError(CN.decodeWithWorkspace(arena.allocator(), &nws, exact, null)));
    }

    // Bare backslash outside quotes at every offset 0..36 in SIMD nested_array
    const CP = codec.Codec(types.Polygon);
    var pws: CP.Workspace = .{};
    defer pws.deinit();
    for (0..36) |pad| {
        var buf = std.Io.Writer.Allocating.init(testing.allocator);
        defer buf.deinit();
        try buf.writer.writeAll("{\"vertices\":[");
        for (0..pad) |_| try buf.writer.writeByte(' ');
        try buf.writer.writeAll("\\{\"x\":1,\"y\":2,\"visible\":true}]}");
        const wire = try buf.toOwnedSlice();
        defer testing.allocator.free(wire);
        try testing.expectError(error.Syntax, CP.decodeWithWorkspace(arena.allocator(), &pws, wire, null));
    }

    // Exact unpadded tail lengths 0..64 of malformed inputs
    const StrBox = struct { s: []const u8 };
    const CS = codec.Codec(StrBox);
    for (0..65) |len| {
        const buf = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(buf);
        @memset(buf, ' ');
        if (len >= 6) {
            @memcpy(buf[0..6], "{\"s\":\"");
            buf[len - 1] = '\\'; // dangling escape at very last byte of unpadded buffer!
        }
        try testing.expect(std.meta.isError(CS.decode(arena.allocator(), buf, null)));
    }
}

// ============================================================================
// 8. FixedWorkspace PlanFull sweep & FailingAllocator OOM sweep
// ============================================================================

test "adversarial FixedWorkspace PlanFull sweep and FailingAllocator OOM sweep" {
    const C = codec.Codec(types.TaggedReport);
    const wire =
        \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"\u0063d","type":"warning"},"evidence":{"payload":["12","34"],"type":"labels"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // Sweep cell capacities 0..5 (needs 5 cells: 0..4 fail with PlanFull, 5 succeeds)
    var names_ok: [64]u8 = undefined;
    for (0..6) |cap| {
        var cells: [6]usize = undefined;
        var fws = codec.FixedWorkspace(usize){ .cells = cells[0..cap], .names = &names_ok };
        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);
        const res = C.decodeWithWorkspace(arena.allocator(), &fws, wire, &diag);
        if (cap < 5) {
            try testing.expectError(error.PlanFull, res);
            try expectDiagUntouched(diag, &segs);
        } else {
            _ = try res;
            try expectDiagUntouched(diag, &segs);
        }
    }

    // Sweep name capacities 0..16 (longest key is "recommendations" = 15 bytes)
    var cells_ok: [16]usize = undefined;
    for (0..17) |cap| {
        var names: [17]u8 = undefined;
        var fws = codec.FixedWorkspace(usize){ .cells = &cells_ok, .names = names[0..cap] };
        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);
        const res = C.decodeWithWorkspace(arena.allocator(), &fws, wire, &diag);
        if (cap < 15) {
            try testing.expectError(error.PlanFull, res);
            try expectDiagUntouched(diag, &segs);
        } else {
            _ = try res;
            try expectDiagUntouched(diag, &segs);
        }
    }

    // Sweep FailingAllocator on scratch allocator and result allocator
    for (0..5) |fail_idx| {
        var failing_scratch = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        var ews = codec.ExpandableWorkspace(usize).init(failing_scratch.allocator());
        defer ews.deinit();
        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);
        if (C.decodeWithWorkspace(arena.allocator(), &ews, wire, &diag)) |_| {
            try expectDiagUntouched(diag, &segs);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try expectDiagUntouched(diag, &segs);
        }
    }

    // Result allocator OOM at allocation 0
    {
        var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
        defer ews.deinit();
        var failing_res = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        var segs: [8]codec.Segment = undefined;
        var diag = makeSentinelDiag(&segs);
        try testing.expectError(
            error.OutOfMemory,
            C.decodeWithWorkspace(failing_res.allocator(), &ews, wire, &diag),
        );
        try expectDiagUntouched(diag, &segs);
    }
}
