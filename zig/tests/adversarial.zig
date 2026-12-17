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

test "short enum tokens preserve escaped values and diagnostics at every truncation" {
    const Status = enum { ready, busy, failed };
    const Fast = codec.Codec(struct { status: Status });
    // Five tags force the general name reader without changing the longest name.
    const General = codec.Codec(struct { status: enum { ready, busy, failed, idle, done } });
    const tags = [_][]const u8{
        "ready", "busy",  "failed", "\\u0072eady", "\\u0062usy", "fa\\u0069led",
        "Busy",  "busyx", "bus",    "\\uD800",     "bad\\q",     "\xff",
        "",
    };
    for (tags) |tag| {
        var buf: [64]u8 = undefined;
        const wire = try std.fmt.bufPrint(&buf, "{{\"status\":  \"{s}\" }}", .{tag});
        for (0..wire.len + 1) |len| {
            const input = wire[0..len];
            var a: [2]codec.Segment = undefined;
            var b: [2]codec.Segment = undefined;
            var expected = codec.Diagnostic{ .storage = &a };
            var actual = codec.Diagnostic{ .storage = &b };
            if (General.decode(testing.allocator, input, &expected)) |value| {
                const plain = try Fast.decode(testing.allocator, input, null);
                const tracked = try Fast.decode(testing.allocator, input, &actual);
                try testing.expectEqualStrings(@tagName(value.status), @tagName(plain.status));
                try testing.expectEqual(plain.status, tracked.status);
            } else |err| {
                try testing.expectError(err, Fast.decode(testing.allocator, input, null));
                try testing.expectError(err, Fast.decode(testing.allocator, input, &actual));
                try testing.expectEqual(expected.reason, actual.reason);
                try testing.expectEqual(expected.offset, actual.offset);
                try testing.expectEqual(expected.depth, actual.depth);
                try testing.expectEqualDeep(expected.path, actual.path);
            }
        }
    }
}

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

// ============================================================================
// 9. UTF-8 invalid-sequence boundary sweep (offsets 0..68, 16B/32B/64B straddling)
//    across encode (0..64B buffers) and decode (Pass 1/2, text-only, decodeName)
// ============================================================================

fn testEncodeWithSmallBuf(allocator: std.mem.Allocator, s: []const u8, buf_size: usize, expect_valid: bool) !void {
    const Sink = struct {
        out: std.ArrayList(u8) = .empty,
        alloc: std.mem.Allocator,
        writer: std.Io.Writer,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", w);
            self.out.appendSlice(self.alloc, w.buffered()) catch return error.WriteFailed;
            w.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |d| {
                self.out.appendSlice(self.alloc, d) catch return error.WriteFailed;
                written += d.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                self.out.appendSlice(self.alloc, last) catch return error.WriteFailed;
                written += last.len;
            }
            return written;
        }
    };

    const backing = try allocator.alloc(u8, buf_size);
    defer allocator.free(backing);
    var sink: Sink = .{
        .alloc = allocator,
        .writer = .{
            .vtable = &.{ .drain = Sink.drain },
            .buffer = backing,
        },
    };
    defer sink.out.deinit(allocator);

    const res = codec.Codec([]const u8).encode(&sink.writer, s);
    if (!expect_valid) {
        try testing.expectError(error.InvalidText, res);
    } else {
        try res;
        try sink.writer.flush();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var ews = codec.ExpandableWorkspace(usize).init(allocator);
        defer ews.deinit();
        const decoded = try codec.Codec([]const u8).decodeWithWorkspace(arena.allocator(), &ews, sink.out.items, null);
        try testing.expectEqualStrings(s, decoded);
    }
}

test "adversarial UTF-8 invalid-sequence boundary sweep at offsets 0..68 across encode and decode" {
    const allocator = testing.allocator;
    const TextOnly = struct { s: []const u8 };
    const KeyStruct = struct { a: i64 };

    // Representative invalid UTF-8 sequences covering every RFC 3629 failure class
    const bad_utf8_patterns = [_][]const u8{
        // Stray continuation bytes
        "\x80",
        "\xbf",
        // Invalid lead bytes C0, C1, F5..FF
        "\xc0\x80",
        "\xc0\xaf",
        "\xc1\xbf",
        "\xf5\x80\x80\x80",
        "\xfe",
        "\xff",
        // Truncated 2-byte
        "\xc2",
        "\xc2\x41",
        // Overlong 3-byte
        "\xe0\x80\x80",
        "\xe0\x9f\xbf",
        // UTF-8 surrogates ED A0 80 .. ED BF BF
        "\xed\xa0\x80",
        "\xed\xaf\xbf",
        "\xed\xb0\x80",
        "\xed\xbf\xbf",
        // Truncated 3-byte
        "\xe1\x80",
        "\xe2\x82\x41",
        // Overlong 4-byte
        "\xf0\x80\x80\x80",
        "\xf0\x8f\xbf\xbf",
        // > U+10FFFF
        "\xf4\x90\x80\x80",
        "\xf4\xbf\xbf\xbf",
        // Truncated 4-byte
        "\xf0\x90\x80",
        "\xf0\x90\x80\x41",
    };

    const small_buf_sizes = [_]usize{ 0, 1, 2, 7, 15, 16, 31, 32, 33, 64 };
    const boundary_offsets = [_]usize{ 0, 1, 14, 15, 16, 17, 30, 31, 32, 33, 62, 63, 64, 65 };

    var raw_buf: [256]u8 = undefined;
    var json_buf: [512]u8 = undefined;
    var ews = codec.ExpandableWorkspace(usize).init(allocator);
    defer ews.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Sweep EVERY byte offset 0..68 (inclusive) with exact unpadded heap allocations
    for (bad_utf8_patterns) |bad| {
        for (0..69) |offset| {
            const is_boundary = std.mem.indexOfScalar(usize, &boundary_offsets, offset) != null;

            // 1. ASCII prefix + bad + suffix (0 and 17 bytes)
            for ([_]usize{ 0, 17 }) |slen| {
                if (slen != 0 and !is_boundary) continue;
                @memset(raw_buf[0..offset], 'a');
                @memcpy(raw_buf[offset..][0..bad.len], bad);
                @memset(raw_buf[offset + bad.len ..][0..slen], 'z');
                const total = offset + bad.len + slen;

                const unpadded = try allocator.dupe(u8, raw_buf[0..total]);
                defer allocator.free(unpadded);

                // Encode with small streaming buffers
                if (is_boundary) {
                    for (small_buf_sizes) |bs| {
                        try testEncodeWithSmallBuf(allocator, unpadded, bs, false);
                    }
                } else {
                    try testEncodeWithSmallBuf(allocator, unpadded, 16, false);
                    try testEncodeWithSmallBuf(allocator, unpadded, 64, false);
                }

                // Decode Pass 1/2 (`[]const u8`) -> exact diag.offset
                json_buf[0] = '"';
                @memcpy(json_buf[1..][0..total], unpadded);
                json_buf[1 + total] = '"';
                const j_str = try allocator.dupe(u8, json_buf[0 .. total + 2]);
                defer allocator.free(j_str);

                _ = arena.reset(.retain_capacity);
                var segs: [4]codec.Segment = undefined;
                var diag: codec.Diagnostic = .{ .storage = &segs };
                try testing.expectError(
                    error.InvalidText,
                    codec.Codec([]const u8).decodeWithWorkspace(arena.allocator(), &ews, j_str, &diag),
                );
                try testing.expectEqual(1 + offset, diag.offset);
                try testing.expectError(
                    error.InvalidText,
                    codec.Codec([]const u8).decodeWithWorkspace(arena.allocator(), &ews, j_str, null),
                );

                // Decode text-only 1-pass (`{"s":"..."}`) -> exact diag.offset
                const pfx_obj = "{\"s\":\"";
                @memcpy(json_buf[0..pfx_obj.len], pfx_obj);
                @memcpy(json_buf[pfx_obj.len..][0..total], unpadded);
                json_buf[pfx_obj.len + total] = '"';
                json_buf[pfx_obj.len + total + 1] = '}';
                const j_obj = try allocator.dupe(u8, json_buf[0 .. pfx_obj.len + total + 2]);
                defer allocator.free(j_obj);

                try testing.expectError(error.InvalidText, codec.Codec(TextOnly).decode(arena.allocator(), j_obj, &diag));
                try testing.expectEqual(pfx_obj.len + offset, diag.offset);
                try testing.expectError(error.InvalidText, codec.Codec(TextOnly).decode(arena.allocator(), j_obj, null));

                // Decode `decodeName` key path (`{"...":1}`) -> exact diag.offset
                json_buf[0] = '{';
                json_buf[1] = '"';
                @memcpy(json_buf[2..][0..total], unpadded);
                @memcpy(json_buf[2 + total ..][0..4], "\":1}");
                const j_key = try allocator.dupe(u8, json_buf[0 .. total + 6]);
                defer allocator.free(j_key);

                try testing.expectError(error.InvalidText, codec.Codec(KeyStruct).decode(arena.allocator(), j_key, &diag));
                try testing.expectEqual(2 + offset, diag.offset);
                try testing.expectError(error.InvalidText, codec.Codec(KeyStruct).decode(arena.allocator(), j_key, null));
            }

            // 2. Valid multibyte prefix + escaped prefix at SIMD chunk boundaries
            if (is_boundary) {
                // Multibyte prefix of exact byte length `offset`
                var k: usize = 0;
                while (k + 3 <= offset) : (k += 3) raw_buf[k..][0..3].* = "東".*;
                while (k + 2 <= offset) : (k += 2) raw_buf[k..][0..2].* = "é".*;
                while (k < offset) : (k += 1) raw_buf[k] = 'x';
                @memcpy(raw_buf[offset..][0..bad.len], bad);
                const mb_unpadded = try allocator.dupe(u8, raw_buf[0 .. offset + bad.len]);
                defer allocator.free(mb_unpadded);
                try testEncodeWithSmallBuf(allocator, mb_unpadded, 16, false);
                try testEncodeWithSmallBuf(allocator, mb_unpadded, 64, false);

                json_buf[0] = '"';
                @memcpy(json_buf[1..][0 .. offset + bad.len], mb_unpadded);
                json_buf[1 + offset + bad.len] = '"';
                const j_mb = try allocator.dupe(u8, json_buf[0 .. offset + bad.len + 2]);
                defer allocator.free(j_mb);
                _ = arena.reset(.retain_capacity);
                var segs: [4]codec.Segment = undefined;
                var diag: codec.Diagnostic = .{ .storage = &segs };
                try testing.expectError(
                    error.InvalidText,
                    codec.Codec([]const u8).decodeWithWorkspace(arena.allocator(), &ews, j_mb, &diag),
                );
                try testing.expectEqual(1 + offset, diag.offset);

                // Escaped JSON prefix `"a\n...<bad>"`
                const esc_pfx = "\"a\\n";
                @memcpy(json_buf[0..esc_pfx.len], esc_pfx);
                @memset(json_buf[esc_pfx.len..][0..offset], 'a');
                @memcpy(json_buf[esc_pfx.len + offset ..][0..bad.len], bad);
                json_buf[esc_pfx.len + offset + bad.len] = '"';
                const j_esc = try allocator.dupe(u8, json_buf[0 .. esc_pfx.len + offset + bad.len + 1]);
                defer allocator.free(j_esc);
                try testing.expectError(
                    error.InvalidText,
                    codec.Codec([]const u8).decodeWithWorkspace(arena.allocator(), &ews, j_esc, &diag),
                );
                try testing.expectEqual(esc_pfx.len + offset, diag.offset);
            }
        }
    }

    // 3. Valid 2B/3B/4B UTF-8 boundary codepoints straddling EVERY offset 0..68 across small buffers
    const valid_mb = [_][]const u8{
        "\xc2\x80",
        "\xdf\xbf",
        "\xe0\xa0\x80",
        "\xed\x9f\xbf",
        "\xee\x80\x80",
        "\xef\xbf\xbf",
        "\xf0\x90\x80\x80",
        "\xf4\x8f\xbf\xbf",
    };
    for (valid_mb) |mb| {
        for (0..69) |offset| {
            @memset(raw_buf[0..offset], 'a');
            @memcpy(raw_buf[offset..][0..mb.len], mb);
            const unpadded = try allocator.dupe(u8, raw_buf[0 .. offset + mb.len]);
            defer allocator.free(unpadded);
            if (std.mem.indexOfScalar(usize, &boundary_offsets, offset) != null) {
                for (small_buf_sizes) |bs| {
                    try testEncodeWithSmallBuf(allocator, unpadded, bs, true);
                }
            } else {
                try testEncodeWithSmallBuf(allocator, unpadded, 16, true);
                try testEncodeWithSmallBuf(allocator, unpadded, 64, true);
            }
        }
    }
}

// ============================================================================
// 10. Differential Cursor(false) vs Cursor(true) parity across mutated inputs
// ============================================================================

test "adversarial Cursor(false) vs Cursor(true) differential parity across mutated inputs" {
    const TextOnlyShape = struct {
        a: []const u8,
        b: ?[]const u8,
        c: []u8,
        fixed: struct { x: i32, y: f64, flag: bool },
        arr: [2]i64,
        pub const json_schema = .{ .fields = .{ .b = .{ .required = false } } };
    };
    const UnionShape = union(enum) {
        fixed_arm: struct { x: i64, y: f64 },
        text_arm: struct { msg: []const u8, code: u32 },
        empty_arm: struct {},
    };

    const bases = [_][]const u8{
        "{\"a\":\"hello\",\"b\":\"opt\",\"c\":\"world\",\"fixed\":{\"x\":1,\"y\":2.5,\"flag\":true},\"arr\":[1,2]}",
        "{\"type\":\"fixed_arm\",\"x\":10,\"y\":3.14}",
        "{\"type\":\"text_arm\",\"msg\":\"abc\\ndef\",\"code\":9}",
        "[1, 2, 3, -4, 5]",
        "[1.5, -2.5, 3e10, 0.0]",
        "[\"one\", \"two\\n\", \"café\"]",
        "{\"recommendations\":[{\"line\":7,\"message\":\"ab\"}],\"note\":{\"message\":\"cd\",\"type\":\"warning\"},\"evidence\":{\"payload\":[\"12\"],\"type\":\"labels\"},\"findings\":[{\"message\":\"ef\",\"line\":8}],\"title\":\"gh\",\"revision\":1}",
    };

    var prng = std.Random.DefaultPrng.init(0x1337_beef_4242);
    const rng = prng.random();
    var ews = codec.ExpandableWorkspace(usize).init(testing.allocator);
    defer ews.deinit();
    var mut_buf: [512]u8 = undefined;

    for (0..600) |iter| {
        const base = bases[iter % bases.len];
        var len = base.len;
        @memcpy(mut_buf[0..len], base);
        const edits = 1 + rng.uintLessThan(usize, 3);
        for (0..edits) |_| {
            const action = rng.uintLessThan(u8, 4);
            if (action == 0 and len > 0) {
                mut_buf[rng.uintLessThan(usize, len)] = rng.int(u8);
            } else if (action == 1 and len > 0) {
                const pos = rng.uintLessThan(usize, len);
                const special = [_]u8{ '"', '\\', ',', ':', '{', '}', '[', ']', 0x00, 0x1f, 0x80, 0xc0, 0xed, 0xff };
                mut_buf[pos] = special[rng.uintLessThan(usize, special.len)];
            } else if (action == 2 and len > 1) {
                len = rng.uintLessThan(usize, len);
            } else if (action == 3 and len < mut_buf.len) {
                mut_buf[len] = rng.int(u8);
                len += 1;
            }
        }
        const mutated = try testing.allocator.dupe(u8, mut_buf[0..len]);
        defer testing.allocator.free(mutated);

        inline for (.{
            TextOnlyShape,
            UnionShape,
            []const i64,
            []const f64,
            []const []const u8,
            types.TaggedReport,
            types.Point,
        }) |T| {
            var a1 = std.heap.ArenaAllocator.init(testing.allocator);
            defer a1.deinit();
            var a2 = std.heap.ArenaAllocator.init(testing.allocator);
            defer a2.deinit();
            var segs: [8]codec.Segment = undefined;
            var d = makeSentinelDiag(&segs);

            const r1 = codec.Codec(T).decodeWithWorkspace(a1.allocator(), &ews, mutated, &d);
            const r2 = codec.Codec(T).decodeWithWorkspace(a2.allocator(), &ews, mutated, null);

            if (r1) |v1| {
                const v2 = try r2;
                try testing.expectEqualDeep(v1, v2);
                try expectDiagUntouched(d, &segs);
            } else |e1| {
                try testing.expectError(e1, r2);
                if (isResourceError(e1)) {
                    try expectDiagUntouched(d, &segs);
                } else {
                    try testing.expect(d.offset <= mutated.len);
                    try testing.expect(d.path.len <= segs.len);
                }
            }
        }
    }
}
