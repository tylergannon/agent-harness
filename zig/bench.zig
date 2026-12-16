const std = @import("std");
const codec = @import("codec");
const fixtures = @import("fixtures");
const types = fixtures.types;

const SmallAnswer = struct {
    verdict: enum { accept, revise, reject },
    confidence: f64,
    line: u32,
    rationale: []const u8,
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
    report: types.TaggedReport,
};

const TaggedBatch = struct {
    items: []const TaggedBatchItem,
};

fn benchWorkload(
    comptime T: type,
    name: []const u8,
    input: []const u8,
    gpa: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
) !void {
    const C = codec.Codec(T);
    var ws = if (comptime C.Workspace.is_fixed) C.Workspace{} else C.Workspace.init(gpa);
    defer ws.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // Warmup & verify decode + encode
    const sample = try C.decodeWithWorkspace(arena.allocator(), &ws, input, null);
    var enc_buf = std.Io.Writer.Allocating.init(gpa);
    defer enc_buf.deinit();
    try C.encode(&enc_buf.writer, sample);
    const enc_len = enc_buf.written().len;
    std.mem.doNotOptimizeAway(enc_len);

    // Calibrate iteration count so each workload takes ~50ms (clamped to [64, 50_000])
    const cal_start = std.Io.Clock.awake.now(io);
    var cal_iters: usize = 0;
    while (cal_iters < 50_000) {
        _ = arena.reset(.retain_capacity);
        const v = try C.decodeWithWorkspace(arena.allocator(), &ws, input, null);
        std.mem.doNotOptimizeAway(&v);
        cal_iters += 1;
        if (cal_iters >= 16 and (cal_iters & (cal_iters - 1)) == 0) {
            const elapsed = cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
            if (elapsed >= 15 * std.time.ns_per_ms) break;
        }
    }
    const cal_ns = @max(@as(i96, 1), cal_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    const target_ns: i96 = 50 * std.time.ns_per_ms;
    const raw_est = @divTrunc(@as(i128, cal_iters) * target_ns, cal_ns);
    const iters: usize = @intCast(std.math.clamp(raw_est, 64, 50_000));

    // Timed decode
    const dec_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        _ = arena.reset(.retain_capacity);
        const v = try C.decodeWithWorkspace(arena.allocator(), &ws, input, null);
        std.mem.doNotOptimizeAway(&v);
    }
    const dec_total_ns = @max(@as(i96, 1), dec_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);

    // Decode once into arena for encode timing
    _ = arena.reset(.retain_capacity);
    const decoded = try C.decodeWithWorkspace(arena.allocator(), &ws, input, null);

    // Timed encode
    const enc_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        enc_buf.clearRetainingCapacity();
        try C.encode(&enc_buf.writer, decoded);
        std.mem.doNotOptimizeAway(enc_buf.written().ptr);
    }
    const enc_total_ns = @max(@as(i96, 1), enc_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);

    const iters_f: f64 = @floatFromInt(iters);
    const dec_ns: f64 = @as(f64, @floatFromInt(dec_total_ns)) / iters_f;
    const enc_ns: f64 = @as(f64, @floatFromInt(enc_total_ns)) / iters_f;
    const in_bytes_f: f64 = @floatFromInt(input.len);
    const enc_bytes_f: f64 = @floatFromInt(enc_buf.written().len);
    const dec_mb_s: f64 = (in_bytes_f / dec_ns) * (1e9 / (1024.0 * 1024.0));
    const enc_mb_s: f64 = (enc_bytes_f / enc_ns) * (1e9 / (1024.0 * 1024.0));

    try stdout.print("{s}\t{d}\t{d}\t{d:.1}\t{d:.1}\t{d:.1}\t{d:.1}\n", .{
        name,
        input.len,
        iters,
        dec_ns,
        dec_mb_s,
        enc_ns,
        enc_mb_s,
    });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var gen_arena = std.heap.ArenaAllocator.init(gpa);
    defer gen_arena.deinit();
    const ga = gen_arena.allocator();

    // 1. Small answer
    const small_ex = try fixtures.emit(SmallAnswer, ga, .{
        .seed = 11,
        .max_string_length = 48,
    });

    // 2. Typical report
    const report_ex = try fixtures.emit(types.Report, ga, .{
        .seed = 22,
        .max_array_length = 12,
        .max_nodes = 200,
    });

    // 3. Escaped prose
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

    // 4. Numeric array (SIMD flat scalar array)
    const num_vals = try ga.alloc(f64, 1024);
    const num_flags = try ga.alloc(bool, 256);
    var prng = std.Random.DefaultPrng.init(44);
    const rng = prng.random();
    for (num_vals) |*v| v.* = rng.float(f64) * 2000.0 - 1000.0;
    for (num_flags) |*f| f.* = rng.boolean();
    var num_out = std.Io.Writer.Allocating.init(ga);
    try fixtures.render(NumericArray{ .values = num_vals, .flags = num_flags }, &num_out.writer, .{ .seed = 44 });

    // 5. Tagged batch
    const batch_ex = try fixtures.emit(TaggedBatch, ga, .{
        .seed = 55,
        .max_array_length = 16,
        .max_nodes = 300,
        .escapes = true,
        .tag_position = .random,
    });

    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &stdout_w.interface;

    try w.writeAll("workload\tinput_bytes\titers\tdecode_ns\tdecode_mb_s\tencode_ns\tencode_mb_s\n");
    try benchWorkload(SmallAnswer, "small_answer", small_ex.json, gpa, io, w);
    try benchWorkload(types.Report, "typical_report", report_ex.json, gpa, io, w);
    try benchWorkload(EscapedProse, "escaped_prose", prose_out.written(), gpa, io, w);
    try benchWorkload(NumericArray, "numeric_array", num_out.written(), gpa, io, w);
    try benchWorkload(TaggedBatch, "tagged_batch", batch_ex.json, gpa, io, w);
    try w.flush();
}
