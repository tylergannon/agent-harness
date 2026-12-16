//! Print caller-facing bounds. No measurements or samples enter this report.
const std = @import("std");
const types = @import("fixtures").types;
const s = @import("sizing.zig");

pub fn main() void {
    @setEvalBranchQuota(500_000);
    const print = std.debug.print;
    print("Two-ended metadata only. '-' means no declaration-only bound.\n", .{});
    print("{s:<17} {s:>8} {s:>8} {s:>9} | 4096-byte JSON limit\n", .{ "type", "sealed", "peak", "bytes" });
    inline for (types.all) |T| {
        const name = if (T == types.Matrix) "Matrix" else if (T == types.Tensor) "Tensor" else @typeName(T);
        const start = if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| i + 1 else 0;
        const A = s.Plan(T, .{}, .suffix);
        const B = s.Plan(T, .{ .input_bytes = 4096 }, .suffix);
        print("{s:<17} ", .{name[start..]});
        if (A.bytes) |b| {
            print("{d:>8} {d:>8} {d:>9}", .{ A.bounds.sealed.?, A.bounds.peak.?, b });
        } else print("       -        -         -", .{});
        print(" | {d:>4} cells, {d:>2} bits, {d:>5} bytes\n", .{ B.bounds.peak.?, if (B.bytes.? == 0) 0 else @bitSizeOf(B.Cell), B.bytes.? });
    }
    print("\nGuaranteed outer rows with all inner counts capped at cell maximum\n", .{});
    print("bytes   cell   Group   Employee   Article\n", .{});
    for ([_]usize{ 16, 32, 64, 128, 256, 512, 1024, 4096 }) |budget| {
        inline for (.{ u8, u16 }) |C| {
            const contract = s.Limits{ .items_per_list = std.math.maxInt(C) };
            print("{d:>5}   {s:>4}", .{ budget, @typeName(C) });
            inline for (.{ types.Group, types.Employee, types.Article }) |E|
                print(" {d:>7} ", .{s.listCapacity(E, contract, C, budget, .suffix).?});
            print("\n", .{});
        }
    }
}
