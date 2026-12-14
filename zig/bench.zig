const std = @import("std");
const p = @import("fixtures/provider.zig");
const equal = @import("fixtures/equal.zig").equal;
const lib = @import("internal");
const Guard = @import("guard");
const Text = []const u8;
const seed = 0xf01016;
const count = 64;
const repeats = 128;

fn elapsed(io: std.Io, start: std.Io.Timestamp) f64 {
    return @floatFromInt(start.durationTo(.now(io, .awake)).toNanoseconds());
}

fn run(comptime T: type, io: std.Io, g: *p.Stream, label: Text) !void {
    const C = lib.Codec(T);
    var inputs: [count][16384]u8 = undefined;
    var wires: [count]Text = undefined;
    var staging: [8192]u8 align(16) = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&staging);
    var storage: [16384]u8 align(16) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    var guard: Guard = .{ .backing = region.allocator() };
    var bytes: usize = 0;
    for (&inputs, &wires) |*buf, *wire| {
        scratch.reset();
        var w = std.Io.Writer.fixed(buf);
        const expected = try g.next(T, scratch.allocator(), &w);
        wire.* = w.buffered();
        bytes += wire.len;
        region.reset();
        const v = try C.decode(guard.allocator(), wire.*, null);
        if (!equal(T, v, expected)) return error.BadFixture;
    }

    const start = std.Io.Timestamp.now(io, .awake);
    for (0..repeats) |_| {
        for (wires) |wire| {
            region.reset();
            const value = try C.decode(region.allocator(), wire, null);
            std.mem.doNotOptimizeAway(&value);
        }
    }
    const ns = elapsed(io, start);
    const rate = @as(f64, @floatFromInt(bytes * repeats)) * 1000 / ns;
    const calls = @as(f64, @floatFromInt(guard.requests)) / count;
    std.debug.print("{s:<16} {d:>10.1} {d:>10.1} {d:>12.3}", .{ label, ns / (count * repeats), rate, calls });
    if (lib.facts.Shape(T).mode == .size_and_fill) {
        const before = std.Io.Timestamp.now(io, .awake);
        for (0..repeats) |_| {
            for (wires) |wire| {
                var c: lib.Cursor = .{ .input = wire };
                const plan = try lib.region.measure(T, &c);
                std.mem.doNotOptimizeAway(&plan);
            }
        }
        std.debug.print(" {d:>16.1}\n", .{elapsed(io, before) / (count * repeats)});
    } else std.debug.print("                -\n", .{});
}
pub fn main(init: std.process.Init) !void {
    var stream: p.Stream = .{ .seed = seed };
    std.debug.print("ReleaseSafe, includes allocation and region reset per value\n", .{});
    std.debug.print("workload           ns/value       MB/s  alloc/value measure ns/value\n", .{});
    try run(p.Small, init.io, &stream, "small review");
    try run(p.Review, init.io, &stream, "typical review");
    try run(p.Batch, init.io, &stream, "tagged batch");
    try run(p.Dense, init.io, &stream, "dense numbers");
    try run(p.Prose, init.io, &stream, "escaped prose");
}
