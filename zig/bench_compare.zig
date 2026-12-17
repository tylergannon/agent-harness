const std = @import("std");
const codec = @import("codec");
const fixtures = @import("fixtures");
const build_options = @import("build_options");
const lalinsky = if (build_options.has_lalinsky) @import("lalinsky") else struct {};

const FixedTelemetry = struct {
    timestamp: u64,
    seq: u32,
    ok: bool,
    status: enum { ready, busy, failed },
    lat_ms: f64,
    scores: [4]i32,
};

const SmallAnswer = struct {
    verdict: enum { accept, revise, reject },
    confidence: f64,
    line: u32,
    rationale: []const u8,
};

const Finding = struct {
    severity: u8,
    line: u32,
    message: []const u8,
    note: ?[]const u8,

    pub fn jsonFormat() if (build_options.has_lalinsky) lalinsky.StructOptions else void {
        if (comptime build_options.has_lalinsky) return .{ .omit_null_fields = false };
    }
};

const Report = struct {
    ok: bool,
    summary: []const u8,
    findings: []const Finding,
    scores: [3]i16,
};

const EscapedProse = struct {
    title: []const u8,
    paragraphs: []const []const u8,
};

const NumericArray = struct {
    values: []const f64,
    flags: []const bool,
};

const MixedInts = struct {
    i64s: []const i64,
    u32s: []const u32,
};

const ApiItem = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    active: bool,
    score: f64,
    role: enum { admin, editor, viewer },
    bio: ?[]const u8,

    pub fn jsonFormat() if (build_options.has_lalinsky) lalinsky.StructOptions else void {
        if (comptime build_options.has_lalinsky) return .{ .omit_null_fields = false };
    }
};

const ApiList = struct {
    total: u32,
    items: []const ApiItem,
};

const TaggedBatchItem = union(enum) {
    note: struct { code: u16, message: []const u8 },
    metrics: struct { tag: []const u8, samples: []const u32 },
    report: Report,

    pub fn jsonFormat() if (build_options.has_lalinsky) lalinsky.UnionFormat else void {
        if (comptime build_options.has_lalinsky) return .{ .as_tagged = .{} };
    }
};

const TaggedBatch = struct {
    items: []const TaggedBatchItem,
};

const Wide64 = fixtures.types.Wide64;
const TreeNode = fixtures.types.Node;

// ============================================================================
// Custom JSON renderer for formatting & field-order sensitivity workloads
// ============================================================================

const KeyOrder = enum { inorder, shuffled, reversed };
const WsMode = enum { minified, pretty_2 };

const CustomRenderOpts = struct {
    seed: u64 = 17,
    order: KeyOrder = .inorder,
    ws: WsMode = .minified,
    tag_first: bool = true,
};

fn writeIndent(w: *std.Io.Writer, depth: usize) !void {
    try w.writeByte('\n');
    for (0..depth) |_| try w.writeAll("  ");
}

fn writeQuoted(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    try std.json.Stringify.encodeJsonStringChars(s, .{}, w);
    try w.writeByte('"');
}

fn renderCustom(value: anytype, w: *std.Io.Writer, opts: CustomRenderOpts) !void {
    var prng = std.Random.DefaultPrng.init(opts.seed);
    try renderVal(value, w, prng.random(), opts, 0);
}

fn renderObj(
    v: anytype,
    w: *std.Io.Writer,
    rng: std.Random,
    opts: CustomRenderOpts,
    depth: usize,
    comptime tag: ?[]const u8,
) !void {
    @setEvalBranchQuota(200_000);
    const S = @TypeOf(v);
    const names = @typeInfo(S).@"struct".field_names;
    const total = names.len + @intFromBool(tag != null);
    var order: [total]usize = undefined;
    if (tag != null) {
        if (opts.tag_first) {
            order[0] = names.len;
            for (0..names.len) |i| {
                order[1 + i] = switch (opts.order) {
                    .inorder, .shuffled => i,
                    .reversed => names.len - 1 - i,
                };
            }
            if (opts.order == .shuffled) rng.shuffle(usize, order[1..]);
        } else {
            for (0..total) |i| order[i] = i;
            rng.shuffle(usize, &order);
        }
    } else {
        for (0..names.len) |i| {
            order[i] = switch (opts.order) {
                .inorder, .shuffled => i,
                .reversed => names.len - 1 - i,
            };
        }
        if (opts.order == .shuffled) rng.shuffle(usize, &order);
    }

    try w.writeByte('{');
    if (total == 0) {
        try w.writeByte('}');
        return;
    }
    var wrote_any = false;
    for (order) |slot| {
        if (tag) |tname| {
            if (slot == names.len) {
                if (wrote_any) try w.writeByte(',');
                wrote_any = true;
                if (opts.ws == .pretty_2) try writeIndent(w, depth + 1);
                try writeQuoted(w, "type");
                try w.writeAll(if (opts.ws == .pretty_2) ": " else ":");
                try writeQuoted(w, tname);
                continue;
            }
        }
        if (names.len > 0) switch (slot) {
            inline 0...names.len - 1 => |idx| {
                const name = names[idx];
                if (wrote_any) try w.writeByte(',');
                wrote_any = true;
                if (opts.ws == .pretty_2) try writeIndent(w, depth + 1);
                try writeQuoted(w, name);
                try w.writeAll(if (opts.ws == .pretty_2) ": " else ":");
                try renderVal(@field(v, name), w, rng, opts, depth + 1);
            },
            else => unreachable,
        };
    }
    if (opts.ws == .pretty_2) try writeIndent(w, depth);
    try w.writeByte('}');
}

fn renderVal(v: anytype, w: *std.Io.Writer, rng: std.Random, opts: CustomRenderOpts, depth: usize) !void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .@"struct" => try renderObj(v, w, rng, opts, depth, null),
        .@"union" => switch (v) {
            inline else => |payload, tag| try renderObj(payload, w, rng, opts, depth, @tagName(tag)),
        },
        .optional => if (v) |c| try renderVal(c, w, rng, opts, depth) else try w.writeAll("null"),
        .@"enum" => try writeQuoted(w, @tagName(v)),
        .array, .pointer => {
            if (T == []const u8 or T == []u8) return writeQuoted(w, v);
            try w.writeByte('[');
            if (v.len == 0) {
                try w.writeByte(']');
                return;
            }
            for (v, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                if (opts.ws == .pretty_2) try writeIndent(w, depth + 1);
                try renderVal(item, w, rng, opts, depth + 1);
            }
            if (opts.ws == .pretty_2) try writeIndent(w, depth);
            try w.writeByte(']');
        },
        .int => try w.print("{d}", .{v}),
        .float => try w.print("{d}", .{v}),
        .bool => try w.writeAll(if (v) "true" else "false"),
        else => @compileError("unsupported " ++ @typeName(T)),
    }
}

fn encodeMinified(comptime T: type, ga: std.mem.Allocator, value: T) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(ga);
    try codec.Codec(T).encode(&out.writer, value);
    return out.written();
}

// ============================================================================
// Deep bit-exact equivalence check across engines
// ============================================================================

fn deepEql(comptime T: type, a: T, b: T) bool {
    @setEvalBranchQuota(200_000);
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum", .void => return a == b,
        .float => |f| {
            const U = @Int(.unsigned, f.bits);
            return @as(U, @bitCast(a)) == @as(U, @bitCast(b));
        },
        .optional => |o| {
            if (a == null and b == null) return true;
            if (a == null or b == null) return false;
            return deepEql(o.child, a.?, b.?);
        },
        .array => |arr| {
            for (a, b) |x, y| if (!deepEql(arr.child, x, y)) return false;
            return true;
        },
        .pointer => |p| {
            if (a.len != b.len) return false;
            if (p.child == u8) return std.mem.eql(u8, a, b);
            for (a, b) |x, y| if (!deepEql(p.child, x, y)) return false;
            return true;
        },
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |fname, FType| {
                if (!deepEql(FType, @field(a, fname), @field(b, fname))) return false;
            }
            return true;
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            const ta: Tag = a;
            const tb: Tag = b;
            if (ta != tb) return false;
            switch (a) {
                inline else => |va, tag| {
                    const vb = @field(b, @tagName(tag));
                    return deepEql(@TypeOf(va), va, vb);
                },
            }
        },
        else => @compileError("deepEql unsupported: " ++ @typeName(T)),
    }
}

fn verifyEquivalence(
    comptime T: type,
    comptime run_lalinsky: bool,
    comptime run_std_json: bool,
    name: []const u8,
    input: []const u8,
    gpa: std.mem.Allocator,
) !void {
    const C = codec.Codec(T);
    var ws = if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(gpa);
    defer ws.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const v_ours = try C.decodeWithWorkspace(a, &ws, input, null);
    var enc_ours = std.Io.Writer.Allocating.init(a);
    try C.encode(&enc_ours.writer, v_ours);
    var enc_ours_valid = std.Io.Writer.Allocating.init(a);
    try C.encodeWithOptions(&enc_ours_valid.writer, v_ours, .{ .validate_utf8 = false });
    if (!std.mem.eql(u8, enc_ours.written(), enc_ours_valid.written())) {
        std.debug.print("EQUIV FAIL [{s}]: ours strict != ours_valid_utf8 encoded bytes\n", .{name});
        return error.EquivalenceCheckFailed;
    }
    const re_ours = try C.decodeWithWorkspace(a, &ws, enc_ours.written(), null);
    if (!deepEql(T, v_ours, re_ours)) {
        std.debug.print("EQUIV FAIL [{s}]: ours encode->decode roundtrip mismatch\n", .{name});
        return error.EquivalenceCheckFailed;
    }

    if (comptime build_options.has_lalinsky and run_lalinsky) {
        const v_lal = try lalinsky.decodeFromSliceLeaky(T, a, input, .{});
        if (!deepEql(T, v_ours, v_lal)) {
            std.debug.print("EQUIV FAIL [{s}]: ours != lalinsky decoded value\n", .{name});
            return error.EquivalenceCheckFailed;
        }
        var enc_lal = std.Io.Writer.Allocating.init(a);
        try lalinsky.encode(v_lal, &enc_lal.writer);
        if (enc_ours.written().len != enc_lal.written().len) {
            std.debug.print("EQUIV FAIL [{s}]: encode len mismatch ours={d} lalinsky={d}\n", .{
                name, enc_ours.written().len, enc_lal.written().len,
            });
            return error.EquivalenceCheckFailed;
        }
        const re_lal = try C.decodeWithWorkspace(a, &ws, enc_lal.written(), null);
        if (!deepEql(T, v_ours, re_lal)) {
            std.debug.print("EQUIV FAIL [{s}]: lalinsky encoded JSON did not roundtrip to equal value\n", .{name});
            return error.EquivalenceCheckFailed;
        }
    }

    if (comptime run_std_json) {
        const v_std = try std.json.parseFromSliceLeaky(T, a, input, .{});
        if (!deepEql(T, v_ours, v_std)) {
            std.debug.print("EQUIV FAIL [{s}]: ours != std.json decoded value\n", .{name});
            return error.EquivalenceCheckFailed;
        }
        var enc_std = std.Io.Writer.Allocating.init(a);
        try std.json.Stringify.value(v_std, .{}, &enc_std.writer);
        const re_std = try C.decodeWithWorkspace(a, &ws, enc_std.written(), null);
        if (!deepEql(T, v_ours, re_std)) {
            std.debug.print("EQUIV FAIL [{s}]: std.json encoded JSON did not roundtrip to equal value\n", .{name});
            return error.EquivalenceCheckFailed;
        }
    }
}

// ============================================================================
// Allocator & streaming sink instrumentation
// ============================================================================

const CountingAllocator = struct {
    child: std.mem.Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    bytes: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };
    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        self.bytes += len;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }
    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resizes += 1;
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remaps += 1;
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// 256-byte draining sink that touches first/last byte on every drain so stores cannot be DCE'd.
const CountingSink = struct {
    count: usize = 0,
    checksum: u64 = 0,
    drains: usize = 0,
    writer: std.Io.Writer,

    fn init(buf: []u8) CountingSink {
        return .{
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CountingSink = @alignCast(@fieldParentPtr("writer", w));
        self.drains += 1;
        if (w.end > 0) {
            self.checksum ^= (@as(u64, w.buffer[0]) << 8) ^ w.buffer[w.end - 1] ^ w.end;
        }
        self.count += w.end;
        w.end = 0;

        const slice = data[0 .. data.len - 1];
        const pattern = data[slice.len];
        var written: usize = 0;
        for (slice) |bytes| {
            if (bytes.len > 0) {
                self.checksum ^= (@as(u64, bytes[0]) << 16) ^ bytes[bytes.len - 1] ^ bytes.len;
            }
            written += bytes.len;
        }
        if (pattern.len > 0 and splat > 0) {
            self.checksum ^= (@as(u64, pattern[0]) << 24) ^ splat;
            written += pattern.len * splat;
        }
        self.count += written;
        return written;
    }
};

// ============================================================================
// Core benchmark runners
// ============================================================================

const Engine = enum { ours, ours_valid_utf8, lalinsky_mod, std_json };

const Stats = struct {
    dec_ns: f64,
    dec_mb_s: f64,
    enc_ns: f64,
    enc_mb_s: f64,
    allocs: usize,
    remaps: usize,
};

fn calibrateAndRun(
    comptime T: type,
    comptime engine: Engine,
    comptime with_diag: bool,
    input: []const u8,
    gpa: std.mem.Allocator,
    io: std.Io,
) !Stats {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var enc_buf = std.Io.Writer.Allocating.init(gpa);
    defer enc_buf.deinit();

    const C = if (engine == .ours) codec.Codec(T) else void;
    var ws = if (engine == .ours)
        (if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(gpa))
    else {};
    defer if (engine == .ours) ws.deinit();

    var segs: [16]codec.Segment = undefined;
    var diag: codec.Diagnostic = .{ .storage = &segs };

    var counter = CountingAllocator{ .child = arena.allocator() };
    const sample: T = switch (engine) {
        .ours => try C.decodeWithWorkspace(counter.allocator(), &ws, input, if (comptime with_diag) &diag else null),
        .ours_valid_utf8 => unreachable,
        .lalinsky_mod => if (comptime build_options.has_lalinsky)
            try lalinsky.decodeFromSliceLeaky(T, counter.allocator(), input, .{})
        else
            unreachable,
        .std_json => try std.json.parseFromSliceLeaky(T, counter.allocator(), input, .{}),
    };
    std.mem.doNotOptimizeAway(&sample);

    switch (engine) {
        .ours => try C.encode(&enc_buf.writer, sample),
        .ours_valid_utf8 => unreachable,
        .lalinsky_mod => if (comptime build_options.has_lalinsky)
            try lalinsky.encode(sample, &enc_buf.writer)
        else
            unreachable,
        .std_json => try std.json.Stringify.value(sample, .{}, &enc_buf.writer),
    }
    std.mem.doNotOptimizeAway(enc_buf.written().len);

    // Calibrate iteration count to ~80ms per engine/workload
    const cal_start = std.Io.Clock.awake.now(io);
    var cal_iters: usize = 0;
    while (cal_iters < 100_000) {
        _ = arena.reset(.retain_capacity);
        const v: T = switch (engine) {
            .ours => try C.decodeWithWorkspace(arena.allocator(), &ws, input, if (comptime with_diag) &diag else null),
            .ours_valid_utf8 => unreachable,
            .lalinsky_mod => if (comptime build_options.has_lalinsky)
                try lalinsky.decodeFromSliceLeaky(T, arena.allocator(), input, .{})
            else
                unreachable,
            .std_json => try std.json.parseFromSliceLeaky(T, arena.allocator(), input, .{}),
        };
        std.mem.doNotOptimizeAway(&v);
        cal_iters += 1;
        if (cal_iters >= 16 and (cal_iters & (cal_iters - 1)) == 0) {
            if (cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 20 * std.time.ns_per_ms) break;
        }
    }
    const cal_ns = @max(@as(i96, 1), cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    const raw_est = @divTrunc(@as(i128, cal_iters) * (80 * std.time.ns_per_ms), cal_ns);
    const iters: usize = @intCast(std.math.clamp(raw_est, 64, 100_000));

    const dec_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        _ = arena.reset(.retain_capacity);
        const v: T = switch (engine) {
            .ours => try C.decodeWithWorkspace(arena.allocator(), &ws, input, if (comptime with_diag) &diag else null),
            .ours_valid_utf8 => unreachable,
            .lalinsky_mod => if (comptime build_options.has_lalinsky)
                try lalinsky.decodeFromSliceLeaky(T, arena.allocator(), input, .{})
            else
                unreachable,
            .std_json => try std.json.parseFromSliceLeaky(T, arena.allocator(), input, .{}),
        };
        std.mem.doNotOptimizeAway(&v);
    }
    const dec_total_ns = @max(@as(i96, 1), dec_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);

    _ = arena.reset(.retain_capacity);
    const decoded: T = switch (engine) {
        .ours => try C.decodeWithWorkspace(arena.allocator(), &ws, input, null),
        .ours_valid_utf8 => unreachable,
        .lalinsky_mod => if (comptime build_options.has_lalinsky)
            try lalinsky.decodeFromSliceLeaky(T, arena.allocator(), input, .{})
        else
            unreachable,
        .std_json => try std.json.parseFromSliceLeaky(T, arena.allocator(), input, .{}),
    };

    const enc_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        enc_buf.clearRetainingCapacity();
        switch (engine) {
            .ours => try C.encode(&enc_buf.writer, decoded),
            .ours_valid_utf8 => unreachable,
            .lalinsky_mod => if (comptime build_options.has_lalinsky)
                try lalinsky.encode(decoded, &enc_buf.writer)
            else
                unreachable,
            .std_json => try std.json.Stringify.value(decoded, .{}, &enc_buf.writer),
        }
        std.mem.doNotOptimizeAway(enc_buf.written().ptr);
    }
    const enc_total_ns = @max(@as(i96, 1), enc_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);

    const iters_f: f64 = @floatFromInt(iters);
    const dec_ns = @as(f64, @floatFromInt(dec_total_ns)) / iters_f;
    const enc_ns = @as(f64, @floatFromInt(enc_total_ns)) / iters_f;
    const in_f: f64 = @floatFromInt(input.len);
    const enc_f: f64 = @floatFromInt(enc_buf.written().len);
    return .{
        .dec_ns = dec_ns,
        .dec_mb_s = (in_f / dec_ns) * (1e9 / (1024.0 * 1024.0)),
        .enc_ns = enc_ns,
        .enc_mb_s = (enc_f / enc_ns) * (1e9 / (1024.0 * 1024.0)),
        .allocs = counter.allocs,
        .remaps = counter.remaps,
    };
}

fn benchOursValidUtf8Encode(
    comptime T: type,
    input: []const u8,
    gpa: std.mem.Allocator,
    io: std.Io,
) !Stats {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var enc_buf = std.Io.Writer.Allocating.init(gpa);
    defer enc_buf.deinit();

    const C = codec.Codec(T);
    var ws = if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(gpa);
    defer ws.deinit();

    const decoded = try C.decodeWithWorkspace(arena.allocator(), &ws, input, null);

    // Warmup allocation capacity before timing
    try C.encodeWithOptions(&enc_buf.writer, decoded, .{ .validate_utf8 = false });
    std.mem.doNotOptimizeAway(enc_buf.written().len);

    // Calibrate encode iterations to ~80ms
    const cal_start = std.Io.Clock.awake.now(io);
    var cal_iters: usize = 0;
    while (cal_iters < 200_000) {
        enc_buf.clearRetainingCapacity();
        try C.encodeWithOptions(&enc_buf.writer, decoded, .{ .validate_utf8 = false });
        std.mem.doNotOptimizeAway(enc_buf.written().ptr);
        cal_iters += 1;
        if (cal_iters >= 16 and (cal_iters & (cal_iters - 1)) == 0) {
            if (cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 20 * std.time.ns_per_ms) break;
        }
    }
    const cal_ns = @max(@as(i96, 1), cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    const raw_est = @divTrunc(@as(i128, cal_iters) * (80 * std.time.ns_per_ms), cal_ns);
    const iters: usize = @intCast(std.math.clamp(raw_est, 64, 200_000));

    const enc_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        enc_buf.clearRetainingCapacity();
        try C.encodeWithOptions(&enc_buf.writer, decoded, .{ .validate_utf8 = false });
        std.mem.doNotOptimizeAway(enc_buf.written().ptr);
    }
    const enc_total_ns = @max(@as(i96, 1), enc_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);

    const enc_ns = @as(f64, @floatFromInt(enc_total_ns)) / @as(f64, @floatFromInt(iters));
    const enc_f: f64 = @floatFromInt(enc_buf.written().len);
    return .{
        .dec_ns = 0.0,
        .dec_mb_s = 0.0,
        .enc_ns = enc_ns,
        .enc_mb_s = (enc_f / enc_ns) * (1e9 / (1024.0 * 1024.0)),
        .allocs = 0,
        .remaps = 0,
    };
}

fn printRow(w: *std.Io.Writer, name: []const u8, bytes: usize, engine: []const u8, s: Stats) !void {
    try w.print("{s}\t{d}\t{s}\t{d:.1}\t{d:.1}\t{d:.1}\t{d:.1}\t{d}\t{d}\n", .{
        name, bytes, engine, s.dec_ns, s.dec_mb_s, s.enc_ns, s.enc_mb_s, s.allocs, s.remaps,
    });
}

fn compare(
    comptime T: type,
    comptime run_valid_utf8: bool,
    comptime run_lalinsky: bool,
    comptime run_std_json: bool,
    name: []const u8,
    input: []const u8,
    gpa: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
) !void {
    try verifyEquivalence(T, run_lalinsky, run_std_json, name, input, gpa);
    try printRow(w, name, input.len, "ours", try calibrateAndRun(T, .ours, false, input, gpa, io));
    if (comptime run_valid_utf8) {
        try printRow(w, name, input.len, "ours_valid_utf8", try benchOursValidUtf8Encode(T, input, gpa, io));
    }
    if (comptime build_options.has_lalinsky and run_lalinsky) {
        try printRow(w, name, input.len, "lalinsky", try calibrateAndRun(T, .lalinsky_mod, false, input, gpa, io));
    }
    if (comptime run_std_json) {
        try printRow(w, name, input.len, "std.json", try calibrateAndRun(T, .std_json, false, input, gpa, io));
    }
}

/// Cold owned decode using `std.heap.smp_allocator` (fresh per-call arena / parsed handle).
fn benchColdSmpDecode(
    comptime T: type,
    comptime engine: Engine,
    comptime cold_ws: bool,
    name: []const u8,
    eng_label: []const u8,
    input: []const u8,
    io: std.Io,
    w: *std.Io.Writer,
) !void {
    const smp = std.heap.smp_allocator;
    const C = if (engine == .ours) codec.Codec(T) else void;
    var ws = if (engine == .ours and !cold_ws)
        (if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(smp))
    else {};
    defer if (engine == .ours and !cold_ws) ws.deinit();

    // Count backing allocations on one cold call
    var allocs: usize = 0;
    var remaps: usize = 0;
    {
        var counter = CountingAllocator{ .child = smp };
        switch (engine) {
            .ours => {
                var a = std.heap.ArenaAllocator.init(counter.allocator());
                defer a.deinit();
                if (comptime cold_ws) {
                    var cws = if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(counter.allocator());
                    defer cws.deinit();
                    const v = try C.decodeWithWorkspace(a.allocator(), &cws, input, null);
                    std.mem.doNotOptimizeAway(&v);
                } else {
                    const v = try C.decodeWithWorkspace(a.allocator(), &ws, input, null);
                    std.mem.doNotOptimizeAway(&v);
                }
            },
            .ours_valid_utf8 => unreachable,
            .lalinsky_mod => if (comptime build_options.has_lalinsky) {
                const p = try lalinsky.decodeFromSlice(T, counter.allocator(), input, .{});
                defer p.deinit();
                std.mem.doNotOptimizeAway(&p.value);
            } else unreachable,
            .std_json => {
                const p = try std.json.parseFromSlice(T, counter.allocator(), input, .{});
                defer p.deinit();
                std.mem.doNotOptimizeAway(&p.value);
            },
        }
        allocs = counter.allocs;
        remaps = counter.remaps;
    }

    const cal_start = std.Io.Clock.awake.now(io);
    var cal_iters: usize = 0;
    while (cal_iters < 20_000) {
        switch (engine) {
            .ours => {
                var a = std.heap.ArenaAllocator.init(smp);
                defer a.deinit();
                if (comptime cold_ws) {
                    var cws = if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(smp);
                    defer cws.deinit();
                    const v = try C.decodeWithWorkspace(a.allocator(), &cws, input, null);
                    std.mem.doNotOptimizeAway(&v);
                } else {
                    const v = try C.decodeWithWorkspace(a.allocator(), &ws, input, null);
                    std.mem.doNotOptimizeAway(&v);
                }
            },
            .ours_valid_utf8 => unreachable,
            .lalinsky_mod => if (comptime build_options.has_lalinsky) {
                const p = try lalinsky.decodeFromSlice(T, smp, input, .{});
                defer p.deinit();
                std.mem.doNotOptimizeAway(&p.value);
            } else unreachable,
            .std_json => {
                const p = try std.json.parseFromSlice(T, smp, input, .{});
                defer p.deinit();
                std.mem.doNotOptimizeAway(&p.value);
            },
        }
        cal_iters += 1;
        if (cal_iters >= 8 and (cal_iters & (cal_iters - 1)) == 0) {
            if (cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 20 * std.time.ns_per_ms) break;
        }
    }
    const cal_ns = @max(@as(i96, 1), cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    const raw_est = @divTrunc(@as(i128, cal_iters) * (80 * std.time.ns_per_ms), cal_ns);
    const iters: usize = @intCast(std.math.clamp(raw_est, 32, 20_000));

    const t0 = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        switch (engine) {
            .ours => {
                var a = std.heap.ArenaAllocator.init(smp);
                defer a.deinit();
                if (comptime cold_ws) {
                    var cws = if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(smp);
                    defer cws.deinit();
                    const v = try C.decodeWithWorkspace(a.allocator(), &cws, input, null);
                    std.mem.doNotOptimizeAway(&v);
                } else {
                    const v = try C.decodeWithWorkspace(a.allocator(), &ws, input, null);
                    std.mem.doNotOptimizeAway(&v);
                }
            },
            .ours_valid_utf8 => unreachable,
            .lalinsky_mod => if (comptime build_options.has_lalinsky) {
                const p = try lalinsky.decodeFromSlice(T, smp, input, .{});
                defer p.deinit();
                std.mem.doNotOptimizeAway(&p.value);
            } else unreachable,
            .std_json => {
                const p = try std.json.parseFromSlice(T, smp, input, .{});
                defer p.deinit();
                std.mem.doNotOptimizeAway(&p.value);
            },
        }
    }
    const total_ns = @max(@as(i96, 1), t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    const dec_ns = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(iters));
    const dec_mb_s = (@as(f64, @floatFromInt(input.len)) / dec_ns) * (1e9 / (1024.0 * 1024.0));
    try printRow(w, name, input.len, eng_label, .{
        .dec_ns = dec_ns,
        .dec_mb_s = dec_mb_s,
        .enc_ns = 0.0,
        .enc_mb_s = 0.0,
        .allocs = allocs,
        .remaps = remaps,
    });
}

/// 256-byte draining fixed `std.Io.Writer` streaming encode benchmark.
fn benchStream256Encode(
    comptime T: type,
    comptime engine: Engine,
    name: []const u8,
    value: T,
    io: std.Io,
    w: *std.Io.Writer,
) !void {
    const C = if (engine == .ours or engine == .ours_valid_utf8) codec.Codec(T) else void;

    // Warmup + measure output byte count & drains
    var out_bytes: usize = 0;
    var drains: usize = 0;
    {
        var buf: [256]u8 = undefined;
        var sink = CountingSink.init(&buf);
        switch (engine) {
            .ours => try C.encode(&sink.writer, value),
            .ours_valid_utf8 => try C.encodeWithOptions(&sink.writer, value, .{ .validate_utf8 = false }),
            .lalinsky_mod => if (comptime build_options.has_lalinsky)
                try lalinsky.encode(value, &sink.writer)
            else
                unreachable,
            .std_json => try std.json.Stringify.value(value, .{}, &sink.writer),
        }
        try sink.writer.flush();
        out_bytes = sink.count;
        drains = sink.drains;
        std.mem.doNotOptimizeAway(sink.checksum);
    }

    const cal_start = std.Io.Clock.awake.now(io);
    var cal_iters: usize = 0;
    while (cal_iters < 100_000) {
        var buf: [256]u8 = undefined;
        var sink = CountingSink.init(&buf);
        switch (engine) {
            .ours => try C.encode(&sink.writer, value),
            .ours_valid_utf8 => try C.encodeWithOptions(&sink.writer, value, .{ .validate_utf8 = false }),
            .lalinsky_mod => if (comptime build_options.has_lalinsky)
                try lalinsky.encode(value, &sink.writer)
            else
                unreachable,
            .std_json => try std.json.Stringify.value(value, .{}, &sink.writer),
        }
        try sink.writer.flush();
        std.mem.doNotOptimizeAway(sink.checksum);
        cal_iters += 1;
        if (cal_iters >= 16 and (cal_iters & (cal_iters - 1)) == 0) {
            if (cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 20 * std.time.ns_per_ms) break;
        }
    }
    const cal_ns = @max(@as(i96, 1), cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    const raw_est = @divTrunc(@as(i128, cal_iters) * (80 * std.time.ns_per_ms), cal_ns);
    const iters: usize = @intCast(std.math.clamp(raw_est, 64, 100_000));

    const t0 = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        var buf: [256]u8 = undefined;
        var sink = CountingSink.init(&buf);
        switch (engine) {
            .ours => try C.encode(&sink.writer, value),
            .ours_valid_utf8 => try C.encodeWithOptions(&sink.writer, value, .{ .validate_utf8 = false }),
            .lalinsky_mod => if (comptime build_options.has_lalinsky)
                try lalinsky.encode(value, &sink.writer)
            else
                unreachable,
            .std_json => try std.json.Stringify.value(value, .{}, &sink.writer),
        }
        try sink.writer.flush();
        std.mem.doNotOptimizeAway(sink.checksum);
    }
    const total_ns = @max(@as(i96, 1), t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    const enc_ns = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(iters));
    const enc_mb_s = (@as(f64, @floatFromInt(out_bytes)) / enc_ns) * (1e9 / (1024.0 * 1024.0));
    const eng_name = switch (engine) {
        .ours => "ours",
        .ours_valid_utf8 => "ours_valid_utf8",
        .lalinsky_mod => "lalinsky",
        .std_json => "std.json",
    };
    // Note: drains reported in remaps column for stream_256 rows (allocs=0)
    try printRow(w, name, out_bytes, eng_name, .{
        .dec_ns = 0.0,
        .dec_mb_s = 0.0,
        .enc_ns = enc_ns,
        .enc_mb_s = enc_mb_s,
        .allocs = 0,
        .remaps = drains,
    });
}

/// 256-byte draining sink that captures the full stream for warmup byte-for-byte equivalence checks.
const CapturingSink256 = struct {
    out: std.ArrayList(u8) = .empty,
    alloc: std.mem.Allocator,
    writer: std.Io.Writer,

    fn init(alloc: std.mem.Allocator, buf: []u8) CapturingSink256 {
        return .{
            .alloc = alloc,
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
            },
        };
    }

    fn deinit(self: *CapturingSink256) void {
        self.out.deinit(self.alloc);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CapturingSink256 = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            self.out.appendSlice(self.alloc, w.buffer[0..w.end]) catch return error.WriteFailed;
            w.end = 0;
        }
        const slice = data[0 .. data.len - 1];
        const pattern = data[slice.len];
        var written: usize = 0;
        for (slice) |bytes| {
            self.out.appendSlice(self.alloc, bytes) catch return error.WriteFailed;
            written += bytes.len;
        }
        for (0..splat) |_| {
            self.out.appendSlice(self.alloc, pattern) catch return error.WriteFailed;
            written += pattern.len;
        }
        return written;
    }
};

fn verifyStream256Equivalence(comptime T: type, name: []const u8, value: T, gpa: std.mem.Allocator) !void {
    const C = codec.Codec(T);
    var buf1: [256]u8 = undefined;
    var s_ours = CapturingSink256.init(gpa, &buf1);
    defer s_ours.deinit();
    try C.encode(&s_ours.writer, value);
    try s_ours.writer.flush();

    var buf2: [256]u8 = undefined;
    var s_valid = CapturingSink256.init(gpa, &buf2);
    defer s_valid.deinit();
    try C.encodeWithOptions(&s_valid.writer, value, .{ .validate_utf8 = false });
    try s_valid.writer.flush();

    if (!std.mem.eql(u8, s_ours.out.items, s_valid.out.items)) {
        std.debug.print("EQUIV FAIL [{s}]: stream_256 ours != ours_valid_utf8\n", .{name});
        return error.EquivalenceCheckFailed;
    }

    if (comptime build_options.has_lalinsky) {
        var buf3: [256]u8 = undefined;
        var s_lal = CapturingSink256.init(gpa, &buf3);
        defer s_lal.deinit();
        try lalinsky.encode(value, &s_lal.writer);
        try s_lal.writer.flush();
        if (s_ours.out.items.len != s_lal.out.items.len) {
            std.debug.print("EQUIV FAIL [{s}]: stream_256 len mismatch ours={d} lalinsky={d}\n", .{
                name, s_ours.out.items.len, s_lal.out.items.len,
            });
            return error.EquivalenceCheckFailed;
        }
    }
}

fn compareStream256(
    comptime T: type,
    name: []const u8,
    value: T,
    gpa: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
) !void {
    try verifyStream256Equivalence(T, name, value, gpa);
    try benchStream256Encode(T, .ours, name, value, io, w);
    try benchStream256Encode(T, .ours_valid_utf8, name, value, io, w);
    if (comptime build_options.has_lalinsky) {
        try benchStream256Encode(T, .lalinsky_mod, name, value, io, w);
    }
    try benchStream256Encode(T, .std_json, name, value, io, w);
}

fn benchSlab1000(
    comptime engine: Engine,
    input: []const u8,
    gpa: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
) !void {
    const count = 1000;
    const C = if (engine == .ours) codec.Codec(Report) else void;
    var ws = if (engine == .ours)
        (if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(gpa))
    else {};
    defer if (engine == .ours) ws.deinit();

    var results: [count]Report = undefined;

    // Count allocations & bytes on one fresh 1000-object slab (no resets between objects!)
    var allocs: usize = 0;
    var remaps: usize = 0;
    var bytes_req: usize = 0;
    {
        var slab = std.heap.ArenaAllocator.init(gpa);
        defer slab.deinit();
        var counter = CountingAllocator{ .child = slab.allocator() };
        for (&results) |*slot| {
            slot.* = switch (engine) {
                .ours => try C.decodeWithWorkspace(counter.allocator(), &ws, input, null),
                .ours_valid_utf8 => unreachable,
                .lalinsky_mod => if (comptime build_options.has_lalinsky)
                    try lalinsky.decodeFromSliceLeaky(Report, counter.allocator(), input, .{})
                else
                    unreachable,
                .std_json => try std.json.parseFromSliceLeaky(Report, counter.allocator(), input, .{}),
            };
        }
        std.mem.doNotOptimizeAway(&results);
        allocs = counter.allocs;
        remaps = counter.remaps;
        bytes_req = counter.bytes;
    }

    // Time 30 fresh 1000-object slabs (real cold/accumulating arena workload)
    const rounds = 30;
    var total_ns: i96 = 0;
    for (0..rounds) |_| {
        var slab = std.heap.ArenaAllocator.init(gpa);
        defer slab.deinit();
        const t0 = std.Io.Clock.awake.now(io);
        for (&results) |*slot| {
            slot.* = switch (engine) {
                .ours => try C.decodeWithWorkspace(slab.allocator(), &ws, input, null),
                .ours_valid_utf8 => unreachable,
                .lalinsky_mod => if (comptime build_options.has_lalinsky)
                    try lalinsky.decodeFromSliceLeaky(Report, slab.allocator(), input, .{})
                else
                    unreachable,
                .std_json => try std.json.parseFromSliceLeaky(Report, slab.allocator(), input, .{}),
            };
        }
        std.mem.doNotOptimizeAway(&results);
        total_ns += @max(@as(i96, 1), t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    }

    const ns_per_slab = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(rounds));
    const total_in = input.len * count;
    const mb_s = (@as(f64, @floatFromInt(total_in)) / ns_per_slab) * (1e9 / (1024.0 * 1024.0));
    const eng_name = switch (engine) {
        .ours => "ours",
        .ours_valid_utf8 => unreachable,
        .lalinsky_mod => "lalinsky",
        .std_json => "std.json",
    };
    try w.print("slab_1000\t{d}\t{s}\t{d:.1}\t{d:.1}\t0.0\t{d:.1}\t{d}\t{d}\n", .{
        total_in,
        eng_name,
        ns_per_slab,
        mb_s,
        @as(f64, @floatFromInt(bytes_req)) / 1024.0, // KiB requested in enc_mb_s column for slab visibility
        allocs,
        remaps,
    });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var gen_arena = std.heap.ArenaAllocator.init(gpa);
    defer gen_arena.deinit();
    const ga = gen_arena.allocator();

    // Generate values deterministically, then serialize primary corpus as strictly
    // minified (0-whitespace) in-order JSON via codec.Codec(T).encode so there is
    // zero artificial whitespace or field-shuffling bias.
    const fixed_val = try fixtures.generate(FixedTelemetry, ga, .{ .seed = 7 });
    const fixed_json = try encodeMinified(FixedTelemetry, ga, fixed_val);

    const small_val = try fixtures.generate(SmallAnswer, ga, .{ .seed = 11, .max_string_length = 48 });
    const small_json = try encodeMinified(SmallAnswer, ga, small_val);

    const report_val = try fixtures.generate(Report, ga, .{ .seed = 22, .max_array_length = 12, .max_nodes = 200 });
    const report_json = try encodeMinified(Report, ga, report_val);

    var report_pretty_buf = std.Io.Writer.Allocating.init(ga);
    try renderCustom(report_val, &report_pretty_buf.writer, .{ .seed = 22, .order = .inorder, .ws = .pretty_2 });
    const report_pretty_json = report_pretty_buf.written();

    var report_shuffled_buf = std.Io.Writer.Allocating.init(ga);
    try renderCustom(report_val, &report_shuffled_buf.writer, .{ .seed = 22, .order = .shuffled, .ws = .minified });
    const report_shuffled_json = report_shuffled_buf.written();

    const ascii_paras = try ga.alloc([]const u8, 24);
    for (ascii_paras, 0..) |*p, i| {
        p.* = if (i % 2 == 0)
            "The quick brown fox jumps over the lazy dog while scanning clean ASCII bytes at full SIMD throughput."
        else
            "Structured JSON payloads in agent workflows mostly carry plain ASCII identifiers, paths, and status summaries.";
    }
    const ascii_val = EscapedProse{
        .title = "Plain ASCII Prose Benchmark Report",
        .paragraphs = ascii_paras,
    };
    const ascii_json = try encodeMinified(EscapedProse, ga, ascii_val);

    const prose_paras = try ga.alloc([]const u8, 24);
    for (prose_paras, 0..) |*p, i| {
        p.* = if (i % 2 == 0)
            "Line one \"quoted\" \\path\\to\\file\nLine two\twith café and 東京 notes 🚲."
        else
            "Another paragraph with \"nested\" escapes\\n\\t and multilingual text: Débora, Aimée, 橋本.";
    }
    const prose_val = EscapedProse{
        .title = "Escaped \"Prose\" Benchmark\nReport",
        .paragraphs = prose_paras,
    };
    const prose_json = try encodeMinified(EscapedProse, ga, prose_val);

    const utf8_paras = try ga.alloc([]const u8, 24);
    for (utf8_paras, 0..) |*p, i| {
        p.* = if (i % 3 == 0)
            "東京の夜行列車で旅をしながら、美しい海岸線と古い街並みを眺める時間は格別です。 café crème et croissants chauds 🚲🚆✨"
        else if (i % 3 == 1)
            "L'équipe française d'ingénierie prépare la nouvelle spécification technique avec Débora, Aimée et Thibaut à Montréal."
        else
            "El análisis multilíngüe incluye caracteres acentuados, kanji 橋本・田中・加奈 y emojis modernos 🌍🔥🚀 sin escapes.";
    }
    const raw_utf8_val = EscapedProse{
        .title = "日本語・Français・Español UTF-8 ベンチマーク 🌏",
        .paragraphs = utf8_paras,
    };
    const raw_utf8_json = try encodeMinified(EscapedProse, ga, raw_utf8_val);

    const num_vals = try ga.alloc(f64, 1024);
    const num_flags = try ga.alloc(bool, 256);
    var prng = std.Random.DefaultPrng.init(44);
    const rng = prng.random();
    for (num_vals) |*v| v.* = rng.float(f64) * 2000.0 - 1000.0;
    for (num_flags) |*f| f.* = rng.boolean();
    const num_val = NumericArray{ .values = num_vals, .flags = num_flags };
    const num_json = try encodeMinified(NumericArray, ga, num_val);

    const i64s = try ga.alloc(i64, 1024);
    const u32s = try ga.alloc(u32, 1024);
    var int_prng = std.Random.DefaultPrng.init(202);
    const irng = int_prng.random();
    for (i64s, 0..) |*x, i| {
        x.* = switch (i % 4) {
            0 => @as(i64, irng.intRangeAtMost(i32, -1000, 1000)),
            1 => irng.int(i64),
            2 => @as(i64, irng.intRangeAtMost(i32, 0, 99)),
            else => -@as(i64, irng.intRangeAtMost(u32, 1, 10_000_000)),
        };
    }
    for (u32s, 0..) |*x, i| {
        x.* = switch (i % 3) {
            0 => irng.intRangeAtMost(u32, 0, 255),
            1 => irng.intRangeAtMost(u32, 0, 100_000),
            else => irng.int(u32),
        };
    }
    const mixed_ints_val = MixedInts{ .i64s = i64s, .u32s = u32s };
    const mixed_ints_json = try encodeMinified(MixedInts, ga, mixed_ints_val);

    const wide64_val = try fixtures.generate(Wide64, ga, .{ .seed = 64 });
    const wide64_inorder_json = try encodeMinified(Wide64, ga, wide64_val);
    var wide64_shuffled_buf = std.Io.Writer.Allocating.init(ga);
    try renderCustom(wide64_val, &wide64_shuffled_buf.writer, .{ .seed = 64, .order = .shuffled, .ws = .minified });
    const wide64_shuffled_json = wide64_shuffled_buf.written();

    const tree_val = try fixtures.generate(TreeNode, ga, .{
        .seed = 77,
        .max_array_length = 4,
        .max_depth = 6,
        .max_nodes = 150,
    });
    const tree_json = try encodeMinified(TreeNode, ga, tree_val);

    const api_items = try ga.alloc(ApiItem, 1000);
    var api_prng = std.Random.DefaultPrng.init(101);
    const arng = api_prng.random();
    const api_names = [_][]const u8{
        "Alice Johnson", "Bob Smith",   "Carlos Rivera",
        "Débora Costa",
        "Emi Takahashi", "Frank Weber",
    };
    const api_emails = [_][]const u8{
        "alice@example.com", "bob@corp.io", "carlos@dev.org", "debora@studio.br", "emi@tokyo.jp", "frank@berlin.de",
    };
    const api_bios = [_][]const u8{
        "Staff systems engineer working on high-throughput networking.",
        "Distributed storage architect and open-source contributor.",
        "ML infrastructure lead focusing on inference latency.",
    };
    for (api_items, 0..) |*it, idx| {
        it.* = .{
            .id = 100_000 + idx,
            .name = api_names[idx % api_names.len],
            .email = api_emails[idx % api_emails.len],
            .active = (idx % 3) != 0,
            .score = arng.float(f64) * 100.0,
            .role = switch (idx % 3) {
                0 => .admin,
                1 => .editor,
                else => .viewer,
            },
            .bio = if (idx % 2 == 0) api_bios[idx % api_bios.len] else null,
        };
    }
    const api_val = ApiList{ .total = 1000, .items = api_items };
    const api_json = try encodeMinified(ApiList, ga, api_val);

    const batch_val = try fixtures.generate(TaggedBatch, ga, .{
        .seed = 55,
        .max_array_length = 16,
        .max_nodes = 300,
        .escapes = true,
    });
    const batch_first_json = try encodeMinified(TaggedBatch, ga, batch_val);
    var batch_late_buf = std.Io.Writer.Allocating.init(ga);
    try renderCustom(batch_val, &batch_late_buf.writer, .{ .seed = 55, .order = .shuffled, .ws = .minified, .tag_first = false });
    const batch_late_json = batch_late_buf.written();

    if (comptime !build_options.has_lalinsky) {
        var err_buf: [256]u8 = undefined;
        var stderr_w = std.Io.File.stderr().writerStreaming(io, &err_buf);
        try stderr_w.interface.writeAll("note: -Dlalinsky=<path/to/json.zig> not provided; comparing ours vs std.json only\n");
        try stderr_w.interface.flush();
    }

    var out_buf: [16384]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &stdout_w.interface;
    try w.writeAll("workload\tbytes\tengine\tdec_ns\tdec_mb_s\tenc_ns\tenc_mb_s\tallocs\tremaps\n");

    // Primary corpus: strictly minified (0-whitespace) in-order JSON
    try compare(FixedTelemetry, false, true, true, "fixed_struct", fixed_json, gpa, io, w);
    try compare(SmallAnswer, true, true, true, "small_answer", small_json, gpa, io, w);
    try compare(Report, true, true, true, "typical_report", report_json, gpa, io, w);

    // Explicit formatting, key-order, and diagnostic sensitivity rows
    try compare(Report, false, true, true, "typical_report_pretty", report_pretty_json, gpa, io, w);
    try compare(Report, false, true, true, "typical_report_shuffled", report_shuffled_json, gpa, io, w);
    try printRow(w, "typical_report_diag", report_json.len, "ours(null)", try calibrateAndRun(Report, .ours, false, report_json, gpa, io));
    try printRow(w, "typical_report_diag", report_json.len, "ours(diag)", try calibrateAndRun(Report, .ours, true, report_json, gpa, io));

    // Prose & numeric workloads (`ours` validates UTF-8 on encode; `ours_valid_utf8` matches `lalinsky.encode`)
    try compare(EscapedProse, true, true, true, "ascii_prose", ascii_json, gpa, io, w);
    try compare(EscapedProse, true, true, true, "escaped_prose", prose_json, gpa, io, w);
    try compare(EscapedProse, true, true, true, "raw_utf8_prose", raw_utf8_json, gpa, io, w);
    try compare(NumericArray, false, true, true, "numeric_array", num_json, gpa, io, w);
    try compare(MixedInts, false, true, true, "mixed_ints", mixed_ints_json, gpa, io, w);

    // Wide structs, recursive trees, and large API list (warm arena + cold smp_allocator)
    try compare(Wide64, true, true, true, "wide64_inorder", wide64_inorder_json, gpa, io, w);
    try compare(Wide64, false, true, true, "wide64_shuffled", wide64_shuffled_json, gpa, io, w);
    try compare(TreeNode, true, true, true, "tree_node", tree_json, gpa, io, w);
    try compare(ApiList, true, true, true, "api_list_1000", api_json, gpa, io, w);

    try benchColdSmpDecode(ApiList, .ours, false, "api_list_1000_cold_smp", "ours", api_json, io, w);
    try benchColdSmpDecode(ApiList, .ours, true, "api_list_1000_cold_smp", "ours(cold_ws)", api_json, io, w);
    if (comptime build_options.has_lalinsky) {
        try benchColdSmpDecode(ApiList, .lalinsky_mod, false, "api_list_1000_cold_smp", "lalinsky", api_json, io, w);
    }
    try benchColdSmpDecode(ApiList, .std_json, false, "api_list_1000_cold_smp", "std.json", api_json, io, w);

    // Tagged unions
    try compare(TaggedBatch, true, true, false, "tagged_batch_first", batch_first_json, gpa, io, w);
    try compare(TaggedBatch, false, false, false, "tagged_batch_late", batch_late_json, gpa, io, w);

    // Accumulating 1000-object slab (minified in-order Report JSON)
    try benchSlab1000(.ours, report_json, gpa, io, w);
    if (comptime build_options.has_lalinsky) {
        try benchSlab1000(.lalinsky_mod, report_json, gpa, io, w);
    }
    try benchSlab1000(.std_json, report_json, gpa, io, w);

    // 256-byte draining streaming writer encode timing
    try compareStream256(Report, "stream_256_typical_report", report_val, gpa, io, w);
    try compareStream256(EscapedProse, "stream_256_ascii_prose", ascii_val, gpa, io, w);
    try compareStream256(EscapedProse, "stream_256_escaped_prose", prose_val, gpa, io, w);
    try compareStream256(EscapedProse, "stream_256_raw_utf8_prose", raw_utf8_val, gpa, io, w);

    try w.flush();
}
