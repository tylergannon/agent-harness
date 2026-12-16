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

const Engine = enum { ours, lalinsky_mod, std_json };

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

    var counter = CountingAllocator{ .child = arena.allocator() };
    const sample: T = switch (engine) {
        .ours => try C.decodeWithWorkspace(counter.allocator(), &ws, input, null),
        .lalinsky_mod => try lalinsky.decodeFromSliceLeaky(T, counter.allocator(), input, .{}),
        .std_json => try std.json.parseFromSliceLeaky(T, counter.allocator(), input, .{}),
    };
    std.mem.doNotOptimizeAway(&sample);

    switch (engine) {
        .ours => try C.encode(&enc_buf.writer, sample),
        .lalinsky_mod => try lalinsky.encode(sample, &enc_buf.writer),
        .std_json => try std.json.Stringify.value(sample, .{}, &enc_buf.writer),
    }
    std.mem.doNotOptimizeAway(enc_buf.written().len);

    // Calibrate iteration count to ~80ms per engine/workload
    const cal_start = std.Io.Clock.awake.now(io);
    var cal_iters: usize = 0;
    while (cal_iters < 100_000) {
        _ = arena.reset(.retain_capacity);
        const v: T = switch (engine) {
            .ours => try C.decodeWithWorkspace(arena.allocator(), &ws, input, null),
            .lalinsky_mod => try lalinsky.decodeFromSliceLeaky(T, arena.allocator(), input, .{}),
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
            .ours => try C.decodeWithWorkspace(arena.allocator(), &ws, input, null),
            .lalinsky_mod => try lalinsky.decodeFromSliceLeaky(T, arena.allocator(), input, .{}),
            .std_json => try std.json.parseFromSliceLeaky(T, arena.allocator(), input, .{}),
        };
        std.mem.doNotOptimizeAway(&v);
    }
    const dec_total_ns = @max(@as(i96, 1), dec_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);

    _ = arena.reset(.retain_capacity);
    const decoded: T = switch (engine) {
        .ours => try C.decodeWithWorkspace(arena.allocator(), &ws, input, null),
        .lalinsky_mod => try lalinsky.decodeFromSliceLeaky(T, arena.allocator(), input, .{}),
        .std_json => try std.json.parseFromSliceLeaky(T, arena.allocator(), input, .{}),
    };

    const enc_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        enc_buf.clearRetainingCapacity();
        switch (engine) {
            .ours => try C.encode(&enc_buf.writer, decoded),
            .lalinsky_mod => try lalinsky.encode(decoded, &enc_buf.writer),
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

fn printRow(w: *std.Io.Writer, name: []const u8, bytes: usize, engine: []const u8, s: Stats) !void {
    try w.print("{s}\t{d}\t{s}\t{d:.1}\t{d:.1}\t{d:.1}\t{d:.1}\t{d}\t{d}\n", .{
        name, bytes, engine, s.dec_ns, s.dec_mb_s, s.enc_ns, s.enc_mb_s, s.allocs, s.remaps,
    });
}

fn compare(
    comptime T: type,
    comptime run_lalinsky: bool,
    comptime run_std_json: bool,
    name: []const u8,
    input: []const u8,
    gpa: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
) !void {
    try printRow(w, name, input.len, "ours", try calibrateAndRun(T, .ours, input, gpa, io));
    if (comptime build_options.has_lalinsky and run_lalinsky) {
        try printRow(w, name, input.len, "lalinsky", try calibrateAndRun(T, .lalinsky_mod, input, gpa, io));
    }
    if (comptime run_std_json) {
        try printRow(w, name, input.len, "std.json", try calibrateAndRun(T, .std_json, input, gpa, io));
    }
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
                .lalinsky_mod => try lalinsky.decodeFromSliceLeaky(Report, counter.allocator(), input, .{}),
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
                .lalinsky_mod => try lalinsky.decodeFromSliceLeaky(Report, slab.allocator(), input, .{}),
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

    const fixed_ex = try fixtures.emit(FixedTelemetry, ga, .{ .seed = 7 });
    const small_ex = try fixtures.emit(SmallAnswer, ga, .{ .seed = 11, .max_string_length = 48 });
    const report_ex = try fixtures.emit(Report, ga, .{ .seed = 22, .max_array_length = 12, .max_nodes = 200 });

    const ascii_paras = try ga.alloc([]const u8, 24);
    for (ascii_paras, 0..) |*p, i| {
        p.* = if (i % 2 == 0)
            "The quick brown fox jumps over the lazy dog while scanning clean ASCII bytes at full SIMD throughput."
        else
            "Structured JSON payloads in agent workflows mostly carry plain ASCII identifiers, paths, and status summaries.";
    }
    var ascii_out = std.Io.Writer.Allocating.init(ga);
    try fixtures.render(EscapedProse{
        .title = "Plain ASCII Prose Benchmark Report",
        .paragraphs = ascii_paras,
    }, &ascii_out.writer, .{ .seed = 29, .unicode_escapes = false });

    const prose_paras = try ga.alloc([]const u8, 24);
    for (prose_paras, 0..) |*p, i| {
        p.* = if (i % 2 == 0)
            "Line one \"quoted\" \\path\\to\\file\nLine two\twith café and 東京 notes 🚲."
        else
            "Another paragraph with \"nested\" escapes\\n\\t and multilingual text: Débora, Aimée, 橋本.";
    }
    var prose_out = std.Io.Writer.Allocating.init(ga);
    try fixtures.render(EscapedProse{
        .title = "Escaped \"Prose\" Benchmark\nReport",
        .paragraphs = prose_paras,
    }, &prose_out.writer, .{ .seed = 33, .unicode_escapes = true });

    const num_vals = try ga.alloc(f64, 1024);
    const num_flags = try ga.alloc(bool, 256);
    var prng = std.Random.DefaultPrng.init(44);
    const rng = prng.random();
    for (num_vals) |*v| v.* = rng.float(f64) * 2000.0 - 1000.0;
    for (num_flags) |*f| f.* = rng.boolean();
    var num_out = std.Io.Writer.Allocating.init(ga);
    try fixtures.render(NumericArray{ .values = num_vals, .flags = num_flags }, &num_out.writer, .{ .seed = 44 });

    const batch_first_ex = try fixtures.emit(TaggedBatch, ga, .{
        .seed = 55,
        .max_array_length = 16,
        .max_nodes = 300,
        .escapes = true,
        .tag_position = .first,
    });
    const batch_late_ex = try fixtures.emit(TaggedBatch, ga, .{
        .seed = 55,
        .max_array_length = 16,
        .max_nodes = 300,
        .escapes = true,
        .tag_position = .random,
    });

    if (comptime !build_options.has_lalinsky) {
        var err_buf: [256]u8 = undefined;
        var stderr_w = std.Io.File.stderr().writerStreaming(io, &err_buf);
        try stderr_w.interface.writeAll("note: -Dlalinsky=<path/to/json.zig> not provided; comparing ours vs std.json only\n");
        try stderr_w.interface.flush();
    }

    var out_buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &stdout_w.interface;
    try w.writeAll("workload\tbytes\tengine\tdec_ns\tdec_mb_s\tenc_ns\tenc_mb_s\tallocs\tremaps\n");
    try compare(FixedTelemetry, true, true, "fixed_struct", fixed_ex.json, gpa, io, w);
    try compare(SmallAnswer, true, true, "small_answer", small_ex.json, gpa, io, w);
    try compare(Report, true, true, "typical_report", report_ex.json, gpa, io, w);
    try compare(EscapedProse, true, true, "ascii_prose", ascii_out.written(), gpa, io, w);
    try compare(EscapedProse, true, true, "escaped_prose", prose_out.written(), gpa, io, w);
    try compare(NumericArray, true, true, "numeric_array", num_out.written(), gpa, io, w);
    try compare(TaggedBatch, true, false, "tagged_batch_first", batch_first_ex.json, gpa, io, w);
    try compare(TaggedBatch, false, false, "tagged_batch_late", batch_late_ex.json, gpa, io, w);
    try benchSlab1000(.ours, report_ex.json, gpa, io, w);
    if (comptime build_options.has_lalinsky) {
        try benchSlab1000(.lalinsky_mod, report_ex.json, gpa, io, w);
    }
    try benchSlab1000(.std_json, report_ex.json, gpa, io, w);
    try w.flush();
}
