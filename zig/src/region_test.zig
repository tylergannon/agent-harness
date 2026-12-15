const lib = @import("internal");
const std = @import("std");
const t = std.testing;
const Text = []const u8;

test "one measurement and direct fixed children" {
    var trace: lib.Cursor.Trace = .{};
    lib.Cursor.Monitor.active = &trace;
    defer lib.Cursor.Monitor.active = null;
    _ = try lib.Codec([1]u16).decode(t.failing_allocator, "[4]", null);
    _ = try lib.Codec([0][]u16).decode(t.failing_allocator, "[]", null);
    try t.expect(lib.facts.Shape([0][]u16).depth == 1 and trace.measures == 0);
    var buf: [100]u8 align(8) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    const T = struct { a: [1]u16, b: Text, c: []const bool };
    const v = try lib.Codec(T).decode(arena.allocator(),
        \\{"a":[5],"b":"A","c":[true]}
    , null);
    try t.expect(v.a[0] == 5 and v.c[0] and trace.measures == 1 and trace.during_fill == 0 and trace.direct == 2);
}

const Guard = @import("guard");
fn verify(comptime T: type, buf: []u8, input: Text, counts: []const usize, offsets: []const usize, text: usize, alignment: usize, total: usize) !T {
    var c: lib.Cursor = .{ .input = input };
    const p = try lib.region.measure(T, &c);
    try t.expectEqualSlices(usize, counts, &p.counts);
    try t.expectEqualSlices(usize, offsets, &p.offsets);
    // Descending power-of-two alignment leaves no internal padding here.
    for (p.padding) |n| try t.expect(n == 0);
    try t.expect(p.text == text and p.total == total and lib.region.Plan(T).alignment == alignment);
    var arena = std.heap.FixedBufferAllocator.init(buf);
    var guard: Guard = .{ .backing = arena.allocator() };
    var ends: [lib.facts.Shape(T).classes.len]usize = undefined;
    var trace: lib.Cursor.Trace = .{ .ends = &ends };
    lib.Cursor.Monitor.active = &trace;
    defer lib.Cursor.Monitor.active = null;
    const v = try lib.Codec(T).decode(guard.allocator(), input, null);
    try t.expect(guard.requests == @intFromBool(total != 0) and guard.size == total);
    if (total != 0) try t.expectEqual(alignment, guard.alignment);
    try t.expectEqualSlices(usize, counts, &ends);
    try t.expect(trace.text_end == text and trace.measures == 1 and trace.during_fill == 0);
    return v;
}
test "baseline report and conversation layouts on Bob" {
    var buf: [136]u8 align(8) = undefined;
    const Finding = struct { line: u32, message: Text };
    const Section = struct { title: Text, findings: []const Finding };
    const report = try verify(struct { sections: []const Section }, &buf,
        \\{"sections":[{"title":"A","findings":[{"line":7,"message":"x\ny"},{"message":"","line":9}]},{"findings":[],"title":"\u03b2"}]}
    , &.{ 2, 2 }, &.{ 0, 64 }, 6, 8, 118);
    try t.expectEqualStrings("β", report.sections[1].title);
    try t.expectEqualStrings("x\ny", report.sections[0].findings[0].message);
    const Call = struct { name: Text, args: Text };
    const Message = struct { text: Text, calls: []Call };
    const conversation = try verify(struct { messages: []Message }, &buf,
        \\{"messages":[{"text":"Hi","calls":[{"name":"f","args":"a\nb"},{"name":"g","args":""}]},{"calls":[],"text":"!"}]}
    , &.{ 2, 2 }, &.{ 0, 64 }, 8, 8, 136);
    try t.expectEqualStrings("a\nb", conversation.messages[0].calls[0].args);
    try t.expect(conversation.messages[1].calls.len == 0);
}
test "baseline zero bytes, escape-heavy text, mixed alignment and zero-sized elements" {
    var buf: [64]u8 align(8) = undefined;
    _ = try verify([]const Text, &buf, "[]", &.{0}, &.{0}, 0, 8, 0);
    const s = try verify(Text, &buf, "\"\\u0041\\n\\u03b2\\ud83d\\ude00\"", &.{}, &.{}, 8, 1, 8);
    try t.expectEqualStrings("A\nβ😀", s);
    _ = try verify(struct { a: []u16, b: []u64, c: []bool }, &buf,
        \\{"c":[false,true],"a":[1,2,3],"b":[9]}
    , &.{ 3, 1, 2 }, &.{ 8, 0, 14 }, 0, 8, 16);
    _ = try verify(struct { empty: [0][]u16, b: []u16 }, &buf, "{\"empty\":[],\"b\":[4]}", &.{1}, &.{0}, 0, 2, 2);
    const z = try verify([]const struct {}, &buf, "[{},{},{}]", &.{3}, &.{0}, 0, 1, 0);
    try t.expectEqual(3, z.len);
}
test "baseline interleaved classes share storage without overlap" {
    const Row = struct { items: []const u16 };
    const T = struct { a: []const u16, b: []const u16, rows: []const Row };
    var buf: [48]u8 align(8) = undefined;
    const v = try verify(T, &buf,
        \\{"b":[6,7,8],"rows":[{"items":[3]},{"items":[4,5]}],"a":[1,2]}
    , &.{ 8, 2 }, &.{ 32, 0 }, 0, 8, 48);
    try t.expect(@intFromPtr(v.rows.ptr) == @intFromPtr(&buf));
    inline for (.{ v.b, v.rows[0].items, v.rows[1].items, v.a }, .{ 32, 38, 40, 44 }, .{ &[_]u16{ 6, 7, 8 }, &[_]u16{3}, &[_]u16{ 4, 5 }, &[_]u16{ 1, 2 } }) |run, offset, want| {
        try t.expect(@intFromPtr(run.ptr) == @intFromPtr(&buf) + offset);
        try t.expectEqualSlices(u16, want, run);
    }
}

test "late within late selects before typing and counts only active positions" {
    const Inner = union(enum) { x: struct { items: []const u16 }, y: struct { items: []const f64 } };
    const U = union(enum) { a: struct { child: Inner }, b: struct { items: []bool } };
    const input =
        \\{"child":{"items":[7,8],"type":"x"},"type":"a"}
    ;
    const span = try lib.node.probe(U, .{ .input = "  " ++ input ++ ",{}", .pos = 2 });
    try t.expectEqual(input.len + 2, span.end);
    var buf: [32]u8 align(8) = undefined;
    const v = try verify(U, &buf, input, &.{ 2, 0, 0 }, &.{ 0, 0, 4 }, 0, 8, 4);
    try t.expectEqualSlices(u16, &.{ 7, 8 }, v.a.child.x.items);
    var trace: lib.Cursor.Trace = .{};
    lib.Cursor.Monitor.active = &trace;
    defer lib.Cursor.Monitor.active = null;
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    _ = try lib.Codec(U).decode(arena.allocator(), input, null);
    try t.expectError(error.MissingKey, lib.Codec(U).decode(t.failing_allocator, "{}", null));
    try t.expect(trace.choosing == 0);
    try t.expect(trace.selections == 4 and trace.premature == 0);
}
test "omitted payload member is initialized on both paths" {
    const U = union(enum) { v: struct {
        a: bool,
        b: ?u16,
        pub const json_schema = .{ .require_nullable_fields = false };
    } };
    for ([_]Text{ "{\"type\":\"v\",\"a\":true}", "{\"a\":true,\"type\":\"v\"}" }) |s| {
        const v = try lib.Codec(U).decode(t.failing_allocator, s, null);
        try t.expect(v.v.a and v.v.b == null);
    }
    try t.expectError(error.DuplicateKey, lib.Codec(U).decode(t.failing_allocator,
        \\{"a":true,"type":"v","ty\u0070e":"v"}
    , null));
}

test "optional slices have a present payload even in zeroed storage" {
    var buf: [80]u8 align(8) = @splat(0);
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    const Z = lib.Codec(?[]const struct {});
    try t.expect(try Z.decode(t.failing_allocator, "null", null) == null);
    try t.expect((try Z.decode(t.failing_allocator, "[]", null)).?.len == 0);
    try t.expect((try Z.decode(t.failing_allocator, "[{}]", null)).?.len == 1);
    const v = try lib.Codec([]?[]const u8).decode(arena.allocator(), "[\"x\",null,\"\"]", null);
    try t.expectEqualStrings("x", v[0].?);
    try t.expect(v[1] == null and v[2].?.len == 0);
    try t.expect((try lib.Codec(?[]const u16).decode(t.failing_allocator, "[]", null)).?.len == 0);
}

test "empty record validates malformed key before unknown key" {
    try t.expectError(error.InvalidText, lib.Codec(struct {}).decode(t.failing_allocator, "{\"\\u00zz\":1}", null));
}

fn KeepFlip(comptime depth: usize, comptime flipped: bool) type {
    if (depth == 0) return if (flipped) []const f64 else []const u32;
    return union(enum) {
        keep: struct { inner: KeepFlip(depth - 1, flipped) },
        flip: struct { inner: KeepFlip(depth - 1, !flipped) },
    };
}

test "keep/flip depths 1, 4, 7, 8, 10 and 16 compile and decode with constant class plan" {
    const expected_plan_size = @sizeOf(lib.region.Plan(KeepFlip(1, false)));
    inline for (.{ 1, 4, 7, 8, 10, 16 }) |depth| {
        const T = KeepFlip(depth, false);
        try t.expectEqual(2, lib.facts.Shape(T).classes.len);
        try t.expectEqual(expected_plan_size, @sizeOf(lib.region.Plan(T)));

        // All keep -> u32 leaf
        var wire_buf: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&wire_buf);
        for (0..depth) |_| try w.writeAll("{\"inner\":");
        try w.writeAll("[1,2]");
        for (0..depth) |_| try w.writeAll(",\"type\":\"keep\"}");
        var res_buf: [64]u8 align(8) = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&res_buf);
        const keep_val = try lib.Codec(T).decode(fba.allocator(), w.buffered(), null);
        try t.expectEqual(8, fba.end_index);
        std.mem.doNotOptimizeAway(&keep_val);

        // Single flip at root -> f64 leaf
        w = std.Io.Writer.fixed(&wire_buf);
        for (0..depth) |_| try w.writeAll("{\"inner\":");
        try w.writeAll("[3.5]");
        for (0..depth - 1) |_| try w.writeAll(",\"type\":\"keep\"}");
        try w.writeAll(",\"type\":\"flip\"}");
        fba.reset();
        const flip_val = try lib.Codec(T).decode(fba.allocator(), w.buffered(), null);
        try t.expectEqual(8, fba.end_index);
        std.mem.doNotOptimizeAway(&flip_val);
    }
}

fn WideSplit(comptime n: usize) type {
    @setEvalBranchQuota(500000);
    var names: [n][]const u8 = undefined;
    var types: [n]type = undefined;
    for (&names, &types, 0..) |*name, *T, i| {
        name.* = std.fmt.comptimePrint("x{d}", .{i});
        T.* = if (i < n / 2) []const u16 else []const u64;
    }
    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}

fn DistinctClass(comptime i: usize) type {
    const a: usize = @as(usize, 1) << @intCast(i % 4);
    return struct {
        v: u8 align(a),
        pub const tag_id = i;
    };
}

fn WideDistinct(comptime n: usize) type {
    @setEvalBranchQuota(500000);
    var names: [n][]const u8 = undefined;
    var types: [n]type = undefined;
    for (&names, &types, 0..) |*name, *T, i| {
        name.* = std.fmt.comptimePrint("c{d}", .{i});
        T.* = []const DistinctClass(i);
    }
    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}

test "wide 64/256 split lists and 64 distinct alignment-bucketed classes" {
    const W64 = WideSplit(64);
    try t.expectEqual(2, lib.facts.Shape(W64).classes.len);
    try t.expectError(error.MissingKey, lib.Codec(W64).decode(t.failing_allocator, "{}", null));

    const W256 = WideSplit(256);
    try t.expectEqual(2, lib.facts.Shape(W256).classes.len);
    try t.expectError(error.MissingKey, lib.Codec(W256).decode(t.failing_allocator, "{}", null));

    const D64 = WideDistinct(64);
    try t.expectEqual(64, lib.facts.Shape(D64).classes.len);
    const order = lib.region.Plan(D64).order;
    const classes = lib.facts.Shape(D64).classes;
    // Verify descending alignment and stability within each bucket.
    inline for (1..64) |idx| {
        const prev_align = @alignOf(classes[order[idx - 1]]);
        const cur_align = @alignOf(classes[order[idx]]);
        try t.expect(prev_align >= cur_align);
        if (prev_align == cur_align) try t.expect(order[idx - 1] < order[idx]);
    }
    try t.expectError(error.MissingKey, lib.Codec(D64).decode(t.failing_allocator, "{}", null));
}

test "over-aligned class, sibling zero-sized runs and size overflow without diagnostic" {
    const Z = struct {};
    const OverAligned = struct { x: u8 align(64) };
    const Mixed = struct {
        z1: []const Z,
        z2: []const Z,
        o: []const OverAligned,
        u: []const u16,
    };
    var buf: [128]u8 align(64) = undefined;
    const v = try verify(Mixed, &buf,
        \\{"z1":[{},{}],"z2":[{}],"o":[{"x":9}],"u":[7]}
    , &.{ 3, 1, 1 }, &.{ 66, 0, 64 }, 0, 64, 66);
    try t.expectEqual(2, v.z1.len);
    try t.expectEqual(1, v.z2.len);
    try t.expectEqual(9, v.o[0].x);
    try t.expectEqual(7, v.u[0]);
    try t.expect(@intFromPtr(v.o.ptr) % 64 == 0);

    // Forced arithmetic overflow in Plan.layout returns SizeOverflow and does not touch diagnostics.
    var p: lib.region.Plan([]const u64) = .{};
    p.counts[0] = std.math.maxInt(usize) / @sizeOf(u64) + 1;
    try t.expectError(error.SizeOverflow, p.layout());
}

test "early fixed mixed root dispatches once without measuring or allocating" {
    const U = union(enum) {
        stop: struct {},
        go: struct { rows: []const u16 },
    };
    var trace: lib.Cursor.Trace = .{};
    lib.Cursor.Monitor.active = &trace;
    defer lib.Cursor.Monitor.active = null;

    // Early fixed branch: 1 selection, 0 measures, 0 allocator requests.
    const stopped = try lib.Codec(U).decode(t.failing_allocator, "{\"type\":\"stop\"}", null);
    try t.expect(stopped == .stop);
    try t.expectEqual(0, trace.measures);
    try t.expectEqual(1, trace.selections);

    // Escaped first tag still takes the early fixed path.
    trace = .{};
    const stopped_esc = try lib.Codec(U).decode(t.failing_allocator, "{\"ty\\u0070e\":\"stop\"}", null);
    try t.expect(stopped_esc == .stop);
    try t.expectEqual(0, trace.measures);
    try t.expectEqual(1, trace.selections);

    // Early dynamic branch: 1 selection, 1 measure, 1 allocator request.
    trace = .{};
    var buf: [16]u8 align(8) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    var guard: Guard = .{ .backing = arena.allocator() };
    const gone = try lib.Codec(U).decode(guard.allocator(), "{\"type\":\"go\",\"rows\":[4,5]}", null);
    try t.expectEqualSlices(u16, &.{ 4, 5 }, gone.go.rows);
    try t.expectEqual(1, trace.measures);
    try t.expectEqual(1, trace.selections);
    try t.expectEqual(1, guard.requests);
}

test "single key walk counts walks separately from comparisons and validates overlong keys" {
    const S = struct { a: bool, b: bool, c: bool, d: bool };
    var trace: lib.Cursor.Trace = .{};
    lib.Cursor.Monitor.active = &trace;
    defer lib.Cursor.Monitor.active = null;

    // Ordered: 0 key walks, 0 comparisons (whole-token prediction hits every time).
    _ = try lib.Codec(S).decode(t.failing_allocator, "{\"a\":true,\"b\":false,\"c\":true,\"d\":false}", null);
    try t.expectEqual(0, trace.key_walks);
    try t.expectEqual(0, trace.key_comparisons);

    // Reversed: 4 key walks (1 per key), comparisons = 4 + 3 + 2 + 1 = 10.
    trace = .{};
    _ = try lib.Codec(S).decode(t.failing_allocator, "{\"d\":false,\"c\":true,\"b\":false,\"a\":true}", null);
    try t.expectEqual(4, trace.key_walks);
    try t.expectEqual(10, trace.key_comparisons);

    // Overlong unknown key with valid suffix -> UnknownKey at byte 1.
    var segs: [4]lib.diag.Segment = undefined;
    var diag: lib.diag.Diagnostic = .{ .storage = &segs };
    try t.expectError(error.UnknownKey, lib.Codec(S).decode(t.failing_allocator, "{\"this_key_is_much_longer_than_any_field\":true}", &diag));
    try t.expectEqual(lib.diag.Reason.UnknownKey, diag.reason);
    try t.expectEqual(1, diag.offset);

    // Overlong unknown key with malformed suffix -> InvalidText.
    try t.expectError(error.InvalidText, lib.Codec(S).decode(t.failing_allocator, "{\"this_key_is_much_longer\\u00zz\":true}", null));
}

test "fallible construct and constructContinuation propagate wire errors and paths" {
    const Box = struct { xs: []const u7 };
    var mc: lib.Cursor = .{ .input = "{\"xs\":[1]}" };
    const plan = try lib.region.measure(Box, &mc);
    var storage: [8]u8 align(8) = undefined;
    var segs: [4]lib.diag.Segment = undefined;
    var diag: lib.diag.Diagnostic = .{ .storage = &segs };
    var out: Box = undefined;

    // OutOfRange at byte 7, path xs[0]
    var bad_c: lib.Cursor = .{ .input = "{\"xs\":[128]}", .diag = &diag };
    try t.expectError(error.OutOfRange, lib.region.construct(Box, &bad_c, &plan, storage[0..plan.total], &out));
    try t.expectEqual(lib.diag.Reason.OutOfRange, diag.reason);
    try t.expectEqual(7, diag.offset);
    try t.expectEqual(2, diag.depth);
    try t.expectEqualStrings("xs", diag.path[0].field);
    try t.expectEqual(0, diag.path[1].index);

    // TrailingData on construct
    var trail_c: lib.Cursor = .{ .input = "{\"xs\":[1]}x", .diag = &diag };
    try t.expectError(error.TrailingData, lib.region.construct(Box, &trail_c, &plan, storage[0..plan.total], &out));
    try t.expectEqual(lib.diag.Reason.TrailingData, diag.reason);
    try t.expectEqual(10, diag.offset);

    // constructContinuation error propagation
    const U = union(enum) { box: Box, empty: struct {} };
    var cont_mc: lib.Cursor = .{ .input = ",\"xs\":[1]}" };
    const cont_plan = try lib.region.measureContinuation(Box, &cont_mc, "type");
    var cont_bad: lib.Cursor = .{ .input = "{\"type\":\"box\",\"xs\":[128]}", .pos = 13, .diag = &diag };
    try t.expectError(error.OutOfRange, lib.region.constructContinuation(U, Box, &cont_bad, &cont_plan, storage[0..cont_plan.total], &out, "type"));
    try t.expectEqual(lib.diag.Reason.OutOfRange, diag.reason);
    try t.expectEqual(20, diag.offset);
}

test "early outer discriminator populates root-indexed ends without length mismatch" {
    const Inner = union(enum) { x: struct { items: []const u16 }, y: struct { items: []const f64 } };
    const U = union(enum) { a: struct { child: Inner }, b: struct { items: []bool } };
    const input =
        \\{"type":"a","child":{"items":[7,8],"type":"x"}}
    ;
    var buf: [32]u8 align(8) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&buf);
    var guard: Guard = .{ .backing = arena.allocator() };
    var ends: [lib.facts.Shape(U).classes.len]usize = undefined;
    var trace: lib.Cursor.Trace = .{ .ends = &ends };
    lib.Cursor.Monitor.active = &trace;
    defer lib.Cursor.Monitor.active = null;
    const v = try lib.Codec(U).decode(guard.allocator(), input, null);
    try t.expectEqualSlices(u16, &.{ 7, 8 }, v.a.child.x.items);
    try t.expectEqualSlices(usize, &.{ 2, 0, 0 }, &ends);
    try t.expectEqual(1, guard.requests);
    try t.expectEqual(8, guard.alignment);
}
