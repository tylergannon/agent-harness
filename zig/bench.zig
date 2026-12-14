const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const gen = @import("bench_gen.zig");
const read = gen.read;

const Allocator = std.mem.Allocator;
const Text = []const u8;

// --- Counting allocator ---

const CountingAllocator = struct {
    child: Allocator,
    current_bytes: usize = 0,
    peak_bytes: usize = 0,
    alloc_count: usize = 0,

    pub fn init(child: Allocator) CountingAllocator {
        return .{ .child = child };
    }

    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.current_bytes += len;
        if (self.current_bytes > self.peak_bytes) self.peak_bytes = self.current_bytes;
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len >= memory.len) {
            self.current_bytes += new_len - memory.len;
            if (self.current_bytes > self.peak_bytes) self.peak_bytes = self.current_bytes;
        } else {
            self.current_bytes -= memory.len - new_len;
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            self.current_bytes += new_len - memory.len;
            if (self.current_bytes > self.peak_bytes) self.peak_bytes = self.current_bytes;
        } else {
            self.current_bytes -= memory.len - new_len;
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.current_bytes -|= memory.len;
    }
};

// --- Timing & stats helpers ---

const Mode = enum { common, pairs, stress, all };

const ByteStats = struct {
    total: usize,
    min: usize,
    median: usize,
    max: usize,
};

fn computeByteStats(inputs: []const Text, scratch: Allocator) !ByteStats {
    if (inputs.len == 0) return .{ .total = 0, .min = 0, .median = 0, .max = 0 };
    const lens = try scratch.alloc(usize, inputs.len);
    defer scratch.free(lens);
    var total: usize = 0;
    for (inputs, 0..) |inp, i| {
        lens[i] = inp.len;
        total += inp.len;
    }
    std.mem.sort(usize, lens, {}, std.sort.asc(usize));
    return .{
        .total = total,
        .min = lens[0],
        .median = lens[lens.len / 2],
        .max = lens[lens.len - 1],
    };
}

const MemStats = struct {
    result_retained: usize = 0,
    result_peak: usize = 0,
    scratch_peak: usize = 0,
    alloc_count: usize = 0,
};

const TimingStats = struct {
    min_ns_per_doc: f64,
    med_ns_per_doc: f64,
    mb_per_s: f64,
    spread_pct: f64,
    samples_per_round: usize,
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn medianF64(sorted: []const u64) f64 {
    const n = sorted.len;
    if (n == 0) return 0.0;
    if (n % 2 == 1) return @floatFromInt(sorted[n / 2]);
    const lo: f64 = @floatFromInt(sorted[n / 2 - 1]);
    const hi: f64 = @floatFromInt(sorted[n / 2]);
    return (lo + hi) / 2.0;
}

/// Measures exact live bytes and raw allocation calls using direct counting
/// allocators (without arena slab slack) and verifies zero leaks on return.
fn measureMemory(comptime T: type, comptime variant: read.Path, inputs: []const Text, gpa: Allocator) !MemStats {
    var total_ret: usize = 0;
    var max_res_pk: usize = 0;
    var max_scr_pk: usize = 0;
    var total_allocs: usize = 0;

    for (inputs) |inp| {
        var res_count = CountingAllocator.init(gpa);
        var scr_count = CountingAllocator.init(gpa);

        const val = try read.run(T, variant, res_count.allocator(), scr_count.allocator(), inp, null, null);
        std.mem.doNotOptimizeAway(&val);

        if (scr_count.current_bytes != 0) return error.ScratchLeak;
        total_ret += res_count.current_bytes;
        if (res_count.peak_bytes > max_res_pk) max_res_pk = res_count.peak_bytes;
        if (scr_count.peak_bytes > max_scr_pk) max_scr_pk = scr_count.peak_bytes;
        total_allocs += res_count.alloc_count + scr_count.alloc_count;

        read.release(T, res_count.allocator(), val);
        if (res_count.current_bytes != 0) return error.ResultLeak;
    }

    const n = @max(inputs.len, 1);
    return .{
        .result_retained = total_ret / n,
        .result_peak = max_res_pk,
        .scratch_peak = max_scr_pk,
        .alloc_count = total_allocs / n,
    };
}

fn timePass(
    comptime T: type,
    comptime variant: read.Path,
    inputs: []const Text,
    io: std.Io,
    res_arena: *std.heap.ArenaAllocator,
    scr_arena: *std.heap.ArenaAllocator,
) !u64 {
    var elapsed_ns: u64 = 0;
    for (inputs) |inp| {
        _ = res_arena.reset(.retain_capacity);
        _ = scr_arena.reset(.retain_capacity);
        const start = nowNs(io);
        const val = try read.run(T, variant, res_arena.allocator(), scr_arena.allocator(), inp, null, null);
        const end = nowNs(io);
        std.mem.doNotOptimizeAway(&val);
        const delta: i96 = end - start;
        elapsed_ns += if (delta > 0) @intCast(delta) else 1;
    }
    return elapsed_ns;
}

fn timeBandInterleaved(
    comptime T: type,
    inputs: []const Text,
    total_bytes: usize,
    io: std.Io,
    gpa: Allocator,
    min_samples: usize,
) ![gen.all_variants.len]TimingStats {
    const num_variants = gen.all_variants.len;
    var res_arenas: [num_variants]std.heap.ArenaAllocator = undefined;
    var scr_arenas: [num_variants]std.heap.ArenaAllocator = undefined;
    for (0..num_variants) |v| {
        res_arenas[v] = std.heap.ArenaAllocator.init(gpa);
        scr_arenas[v] = std.heap.ArenaAllocator.init(gpa);
    }
    defer {
        for (0..num_variants) |v| {
            res_arenas[v].deinit();
            scr_arenas[v].deinit();
        }
    }

    // Warm-up each variant once with its own reusable arenas
    inline for (gen.all_variants, 0..) |variant, v| {
        _ = try timePass(T, variant, inputs, io, &res_arenas[v], &scr_arenas[v]);
    }

    // Calibrate samples per round so each round takes ~15ms (clamped to [min_samples, 64])
    const cal_ns = try timePass(T, gen.all_variants[0], inputs, io, &res_arenas[0], &scr_arenas[0]);
    const target_ns: u64 = 15_000_000;
    const samples_per_round: usize = @max(min_samples, @min(64, @as(usize, @intCast(@max(1, target_ns / @max(cal_ns, 1))))));

    var round_samples: [2][num_variants][]u64 = undefined;
    for (0..2) |r| {
        for (0..num_variants) |v| {
            round_samples[r][v] = try gpa.alloc(u64, samples_per_round);
        }
    }
    defer {
        for (0..2) |r| {
            for (0..num_variants) |v| gpa.free(round_samples[r][v]);
        }
    }

    // Two interleaved rounds on identical input bytes and order; reverse variant order in round 1
    inline for (0..2) |r| {
        for (0..samples_per_round) |s| {
            inline for (0..num_variants) |slot| {
                const v = if (r % 2 == 0) slot else num_variants - 1 - slot;
                const variant = gen.all_variants[v];
                round_samples[r][v][s] = try timePass(T, variant, inputs, io, &res_arenas[v], &scr_arenas[v]);
            }
        }
    }

    var results: [num_variants]TimingStats = undefined;
    const n_docs: f64 = @floatFromInt(@max(inputs.len, 1));
    const bytes_f: f64 = @floatFromInt(total_bytes);

    for (0..num_variants) |v| {
        std.mem.sort(u64, round_samples[0][v], {}, std.sort.asc(u64));
        std.mem.sort(u64, round_samples[1][v], {}, std.sort.asc(u64));

        const r0_med = medianF64(round_samples[0][v]);
        const r1_med = medianF64(round_samples[1][v]);
        const min_pass: f64 = @floatFromInt(@min(round_samples[0][v][0], round_samples[1][v][0]));
        const med_pass: f64 = (r0_med + r1_med) / 2.0;

        const diff = @abs(r0_med - r1_med);
        const denom = @max(@min(r0_med, r1_med), 1.0);
        const spread_pct = (diff / denom) * 100.0;

        // Decimal MB/s = (bytes / 1e6) / (ns / 1e9) = bytes * 1000 / ns
        const mb_per_s = if (med_pass > 0) (bytes_f * 1000.0) / med_pass else 0.0;

        results[v] = .{
            .min_ns_per_doc = min_pass / n_docs,
            .med_ns_per_doc = med_pass / n_docs,
            .mb_per_s = mb_per_s,
            .spread_pct = spread_pct,
            .samples_per_round = samples_per_round,
        };
    }

    return results;
}

fn printTableHeader(w: *std.Io.Writer) !void {
    try w.print(
        "{s:<22} {s:<9} {s:>4} {s:>3} {s:>8} {s:>6} {s:>6} {s:>7} {s:>9} {s:>9} {s:>8} {s:>7} {s:>7} {s:>7} {s:>6} {s:>7}\n",
        .{ "band", "variant", "n", "s/r", "tot_B", "min_B", "med_B", "max_B", "min_ns", "med_ns", "MB/s", "res_ret", "res_pk", "scr_pk", "allocs", "sprd%" },
    );
    try w.splatByteAll('-', 140);
    try w.writeByte('\n');
}

fn printTableRow(
    w: *std.Io.Writer,
    label: Text,
    variant_name: Text,
    n: usize,
    b: ByteStats,
    t: TimingStats,
    m: MemStats,
) !void {
    try w.print(
        "{s:<22} {s:<9} {d:>4} {d:>3} {d:>8} {d:>6} {d:>6} {d:>7} {d:>9.0} {d:>9.0} {d:>8.1} {d:>7} {d:>7} {d:>7} {d:>6} {d:>6.1}%\n",
        .{
            label,
            variant_name,
            n,
            t.samples_per_round,
            b.total,
            b.min,
            b.median,
            b.max,
            t.min_ns_per_doc,
            t.med_ns_per_doc,
            t.mb_per_s,
            m.result_retained,
            m.result_peak,
            m.scratch_peak,
            m.alloc_count,
            t.spread_pct,
        },
    );
}

fn matchesFilter(label: Text, filter: ?Text) bool {
    const f = filter orelse return true;
    return std.mem.indexOf(u8, label, f) != null;
}

// --- Common profile runner ---

fn runCommon(seed: u64, filter: ?Text, io: std.Io, gpa: Allocator, out: *std.Io.Writer, err_out: *std.Io.Writer) !void {
    var gen_arena = std.heap.ArenaAllocator.init(gpa);
    defer gen_arena.deinit();
    const ga = gen_arena.allocator();

    // First pass: generate all common bands and hash all bytes
    var hasher = std.hash.Wyhash.init(seed);
    var total_profile_bytes: usize = 0;

    // Store generated inputs per band
    const BandData = struct {
        inputs: []Text = &.{},
    };
    var band_data: [gen.all_bands.len]BandData = @splat(.{});

    // Generate & check BEFORE timing
    inline for (gen.all_bands, 0..) |band, bi| {
        const T = band.Type();
        const count = band.caseCount();
        const inputs = try ga.alloc(Text, count);

        for (0..count) |i| {
            const c = try gen.generateCaseBytes(T, band, seed, i, ga, .{});
            inputs[i] = c.bytes;
            hasher.update(c.bytes);
            total_profile_bytes += c.bytes.len;

            if (matchesFilter(band.label(), filter)) {
                inline for (gen.all_variants) |variant| {
                    gen.checkCaseVariant(T, variant, c.value, c.bytes, gpa) catch |e| {
                        try err_out.print(
                            "PRE-TIMING CHECK FAILED: seed={d} band={s} index={d} variant={s} err={s}\n",
                            .{ seed, band.label(), i, @tagName(variant), @errorName(e) },
                        );
                        try err_out.flush();
                        return e;
                    };
                }
            }
        }
        band_data[bi].inputs = inputs;
    }

    const input_hash = hasher.final();
    try out.print(
        "seed={d} rev={s} zig={s} cpu={s} input_hash={x:0>16} total_bytes={d}\n",
        .{
            seed,
            build_options.git_rev,
            builtin.zig_version_string,
            builtin.cpu.model.name,
            input_hash,
            total_profile_bytes,
        },
    );
    try out.print(
        "methodology: 2 interleaved rounds (variant order reversed in round 1), per-variant arenas, adaptive s/r [5..64, ~15ms/round]; mem=direct counting allocator (res_ret=mean live B, res_pk/scr_pk=max per-doc peak live B, allocs=mean allocs/doc)\n\n",
        .{},
    );
    try out.print("=== Common Profile ===\n", .{});
    try printTableHeader(out);

    inline for (gen.all_bands, 0..) |band, bi| {
        if (matchesFilter(band.label(), filter)) {
            const T = band.Type();
            const inputs = band_data[bi].inputs;
            const bstats = try computeByteStats(inputs, gpa);
            const tstats = try timeBandInterleaved(T, inputs, bstats.total, io, gpa, 5);

            inline for (gen.all_variants, 0..) |variant, vi| {
                const mstats = try measureMemory(T, variant, inputs, gpa);
                try printTableRow(out, band.label(), @tagName(variant), inputs.len, bstats, tstats[vi], mstats);
            }
        }
    }
    try out.print("\n", .{});
    try out.flush();
}

// --- Focused pairs runner ---

fn runPair(
    comptime T: type,
    comptime band: gen.Band,
    label_a: Text,
    opts_a: gen.RenderOptions,
    label_b: Text,
    opts_b: gen.RenderOptions,
    seed: u64,
    filter: ?Text,
    io: std.Io,
    gpa: Allocator,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !void {
    if (!matchesFilter(label_a, filter) and !matchesFilter(label_b, filter)) return;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ga = arena.allocator();

    const count = band.caseCount();
    const inputs_a = try ga.alloc(Text, count);
    const inputs_b = try ga.alloc(Text, count);

    for (0..count) |i| {
        var src_gen = gen.PrngSource.forCase(seed, band, i);
        const value = try gen.generate(T, band, &src_gen, ga);

        var src_a = gen.PrngSource.forCase(seed ^ 0xA5A5, band, i);
        var buf_a: std.Io.Writer.Allocating = .init(ga);
        try gen.renderWithOptions(T, value, &src_a, &buf_a.writer, opts_a);
        inputs_a[i] = buf_a.written();

        var src_b = gen.PrngSource.forCase(seed ^ 0xA5A5, band, i);
        var buf_b: std.Io.Writer.Allocating = .init(ga);
        try gen.renderWithOptions(T, value, &src_b, &buf_b.writer, opts_b);
        inputs_b[i] = buf_b.written();

        inline for (gen.all_variants) |variant| {
            gen.checkCaseVariant(T, variant, value, inputs_a[i], gpa) catch |e| {
                try err_out.print("PAIR CHECK FAILED: seed={d} pair={s} index={d} variant={s} err={s}\n", .{ seed, label_a, i, @tagName(variant), @errorName(e) });
                try err_out.flush();
                return e;
            };
            gen.checkCaseVariant(T, variant, value, inputs_b[i], gpa) catch |e| {
                try err_out.print("PAIR CHECK FAILED: seed={d} pair={s} index={d} variant={s} err={s}\n", .{ seed, label_b, i, @tagName(variant), @errorName(e) });
                try err_out.flush();
                return e;
            };
        }
    }

    for ([_]struct { label: Text, inputs: []const Text }{
        .{ .label = label_a, .inputs = inputs_a },
        .{ .label = label_b, .inputs = inputs_b },
    }) |side| {
        const bstats = try computeByteStats(side.inputs, gpa);
        const tstats = try timeBandInterleaved(T, side.inputs, bstats.total, io, gpa, 5);
        inline for (gen.all_variants, 0..) |variant, vi| {
            const mstats = try measureMemory(T, variant, side.inputs, gpa);
            try printTableRow(out, side.label, @tagName(variant), side.inputs.len, bstats, tstats[vi], mstats);
        }
    }
}

fn runPairs(seed: u64, filter: ?Text, io: std.Io, gpa: Allocator, out: *std.Io.Writer, err_out: *std.Io.Writer) !void {
    try out.print("=== Focused Pairs (seed={d}) ===\n", .{seed});
    try printTableHeader(out);

    try runPair(
        gen.Review,
        .review_typical,
        "pair:key_declared",
        .{ .key_order = .declared, .whitespace = .compact },
        "pair:key_reversed",
        .{ .key_order = .reversed, .whitespace = .compact },
        seed,
        filter,
        io,
        gpa,
        out,
        err_out,
    );
    try runPair(
        gen.Batch,
        .batch,
        "pair:tag_first",
        .{ .tag_pos = .first, .whitespace = .compact },
        "pair:tag_last",
        .{ .tag_pos = .last, .whitespace = .compact },
        seed,
        filter,
        io,
        gpa,
        out,
        err_out,
    );
    try runPair(
        Text,
        .text_code,
        "pair:esc_none",
        .{ .escape_mode = .none },
        "pair:esc_heavy",
        .{ .escape_mode = .heavy },
        seed,
        filter,
        io,
        gpa,
        out,
        err_out,
    );
    try out.print("\n", .{});
    try out.flush();
}

// --- Stress cases ---

const Measurement = union(enum) {
    Counts: struct { a: i64, b: i64, c: i64 },
    Ratios: struct { a: f64, b: f64, c: f64 },
    pub const json_schema = .{ .discriminator = "kind" };
};

fn NestedUnion(comptime n: usize) type {
    if (n == 0) return struct { leaf: u32 };
    return union(enum) {
        wrap: struct { inner: NestedUnion(n - 1) },
        stop: struct {},
        pub const json_schema = .{ .discriminator = "kind" };
    };
}

fn DeepStruct(comptime n: usize) type {
    if (n == 0) return u32;
    return struct { next: DeepStruct(n - 1) };
}

fn runStressCase(
    comptime T: type,
    label: Text,
    enabled: bool,
    disabled_reason: Text,
    input: Text,
    filter: ?Text,
    io: std.Io,
    gpa: Allocator,
    out: *std.Io.Writer,
) !void {
    if (!matchesFilter(label, filter)) return;
    if (!enabled) {
        try out.print("{s:<22} DISABLED ({s})\n", .{ label, disabled_reason });
        return;
    }
    const inputs = [_]Text{input};
    const bstats = try computeByteStats(&inputs, gpa);
    const tstats = try timeBandInterleaved(T, &inputs, bstats.total, io, gpa, 2);
    inline for (gen.all_variants, 0..) |variant, vi| {
        const mstats = try measureMemory(T, variant, &inputs, gpa);
        try printTableRow(out, label, @tagName(variant), 1, bstats, tstats[vi], mstats);
    }
}

fn runStress(filter: ?Text, io: std.Io, gpa: Allocator, out: *std.Io.Writer) !void {
    try out.print("=== Stress Cases ===\n", .{});
    try printTableHeader(out);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ga = arena.allocator();

    // 1. 65,534 small integers
    {
        var w: std.Io.Writer.Allocating = .init(ga);
        try w.writer.writeByte('[');
        for (0..65_534) |i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.print("{d}", .{i % 1000});
        }
        try w.writer.writeByte(']');
        try runStressCase([]const i32, "stress:ints_65534", true, "", w.written(), filter, io, gpa, out);
    }

    // 2. 1,000,000 small integers
    {
        var w: std.Io.Writer.Allocating = .init(ga);
        try w.writer.writeByte('[');
        for (0..1_000_000) |i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.print("{d}", .{i % 1000});
        }
        try w.writer.writeByte(']');
        try runStressCase([]const i32, "stress:ints_1m", true, "", w.written(), filter, io, gpa, out);
    }

    // 3. 10,000 floats
    {
        var w: std.Io.Writer.Allocating = .init(ga);
        try w.writer.writeByte('[');
        for (0..10_000) |i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.print("{d}.{d:0>3}", .{ i % 500, i % 1000 });
        }
        try w.writer.writeByte(']');
        try runStressCase([]const f64, "stress:floats_10k", true, "", w.written(), filter, io, gpa, out);
    }

    // 4. 1,000 findings
    {
        var w: std.Io.Writer.Allocating = .init(ga);
        try w.writer.writeAll("{\"summary\":\"stress\",\"recommendation\":null,\"confidence\":0.9,\"verdict\":\"accept\",\"approved\":true,\"findings\":[");
        for (0..1000) |i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.print("{{\"message\":\"finding number {d} with a short description\",\"line\":{d}}}", .{ i, i + 1 });
        }
        try w.writer.writeAll("]}");
        try runStressCase(gen.Review, "stress:findings_1k", true, "", w.written(), filter, io, gpa, out);
    }

    // 5. One 5 MiB string
    {
        const len = 5 * 1024 * 1024;
        const buf = try ga.alloc(u8, len + 2);
        buf[0] = '"';
        @memset(buf[1 .. len + 1], 'x');
        buf[len + 1] = '"';
        try runStressCase(Text, "stress:string_5m", true, "", buf, filter, io, gpa, out);
    }

    // 6. Escapes at offsets 31-33 and 63-65
    {
        var w: std.Io.Writer.Allocating = .init(ga);
        try w.writer.writeByte('"');
        for (0..31) |_| try w.writer.writeByte('a');
        try w.writer.writeAll("\\n\\t");
        for (0..28) |_| try w.writer.writeByte('b');
        try w.writer.writeAll("\\\"\\\\");
        for (0..64) |_| try w.writer.writeByte('c');
        try w.writer.writeByte('"');
        try runStressCase(Text, "stress:esc_31_63", true, "", w.written(), filter, io, gpa, out);
    }

    // 7. Every character escaped
    {
        var w: std.Io.Writer.Allocating = .init(ga);
        try w.writer.writeByte('"');
        for (0..1024) |_| try w.writer.writeAll("\\u0061");
        try w.writer.writeByte('"');
        try runStressCase(Text, "stress:all_escaped", true, "", w.written(), filter, io, gpa, out);
    }

    // 8. Ambiguous Measurement (tag last, preceding bytes valid for both Counts and Ratios)
    {
        const input = "{\"a\":1,\"b\":2,\"c\":3,\"kind\":\"Ratios\"}";
        try runStressCase(Measurement, "stress:ambig_meas", true, "", input, filter, io, gpa, out);
    }

    // 9. 32 nested late-tag unions
    {
        const U32 = NestedUnion(32);
        var w: std.Io.Writer.Allocating = .init(ga);
        for (0..32) |_| try w.writer.writeAll("{\"inner\":");
        try w.writer.writeAll("{\"leaf\":1}");
        for (0..32) |_| try w.writer.writeAll(",\"kind\":\"wrap\"}");
        try runStressCase(U32, "stress:unions_32", true, "", w.written(), filter, io, gpa, out);
    }

    // 10. 40-deep container type
    {
        const D40 = DeepStruct(40);
        var w: std.Io.Writer.Allocating = .init(ga);
        for (0..40) |_| try w.writer.writeAll("{\"next\":");
        try w.writer.writeAll("42");
        for (0..40) |_| try w.writer.writeByte('}');
        try runStressCase(D40, "stress:deep_40", true, "", w.written(), filter, io, gpa, out);
    }

    // 11. 1 MiB of '[' (rejection only)
    if (matchesFilter("stress:brackets_1m", filter)) {
        const brackets = try ga.alloc(u8, 1024 * 1024);
        @memset(brackets, '[');
        inline for (gen.all_variants) |variant| {
            var res_a = std.heap.ArenaAllocator.init(gpa);
            defer res_a.deinit();
            var scr_a = std.heap.ArenaAllocator.init(gpa);
            defer scr_a.deinit();
            var diag: read.Diagnostic([]const i32) = undefined;
            const start = nowNs(io);
            const res = read.run([]const i32, variant, res_a.allocator(), scr_a.allocator(), brackets, &diag, null);
            const end = nowNs(io);
            if (res) |_| {
                return error.ExpectedRejection;
            } else |e| {
                const ns: u64 = @intCast(@max(end - start, 1));
                try out.print(
                    "{s:<22} {s:<9} REJECTED err={s} offset={?d} time_ns={d}\n",
                    .{ "stress:brackets_1m", @tagName(variant), @errorName(e), diag.byte_offset, ns },
                );
            }
        }
    }

    try out.print("\n", .{});
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_w.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_w = std.Io.File.stderr().writer(io, &stderr_buf);
    const err_out = &stderr_w.interface;

    var seed_opt: ?u64 = null;
    var mode: Mode = .common;
    var filter: ?Text = null;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next(); // program name

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--seed")) {
            const val = args.next() orelse {
                try err_out.print("missing value for --seed\n", .{});
                try err_out.flush();
                return error.InvalidArgs;
            };
            seed_opt = try std.fmt.parseInt(u64, val, 10);
        } else if (std.mem.eql(u8, arg, "common")) {
            mode = .common;
        } else if (std.mem.eql(u8, arg, "pairs")) {
            mode = .pairs;
        } else if (std.mem.eql(u8, arg, "stress")) {
            mode = .stress;
        } else if (std.mem.eql(u8, arg, "all")) {
            mode = .all;
        } else {
            filter = arg;
        }
    }

    const seed: u64 = seed_opt orelse blk: {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        break :blk std.mem.readInt(u64, &bytes, .little);
    };

    switch (mode) {
        .common => try runCommon(seed, filter, io, gpa, out, err_out),
        .pairs => try runPairs(seed, filter, io, gpa, out, err_out),
        .stress => try runStress(filter, io, gpa, out),
        .all => {
            try runCommon(seed, filter, io, gpa, out, err_out);
            try runPairs(seed, filter, io, gpa, out, err_out);
            try runStress(filter, io, gpa, out);
        },
    }
}
