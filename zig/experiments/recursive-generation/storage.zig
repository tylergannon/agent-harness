//! Compile-time discovery, pass-one facts and a single exact result request.
const std = @import("std");
const math = std.math;
const Text = []const u8;

pub const Graph = struct {
    types: []const type = &.{},
    recursive: bool = false,
    alignments: usize = 0,

    pub fn of(comptime Root: type) Graph {
        var g: Graph = .{};
        g.visit(Root, &.{});
        return g;
    }

    fn visit(comptime g: *Graph, comptime T: type, comptime path: []const type) void {
        for (path) |P| if (P == T) {
            g.recursive = true;
            return;
        };
        for (g.types) |P| if (P == T) return;
        g.types = g.types ++ .{T};
        const next = path ++ .{T};
        if (T == Text or T == u32 or T == f64) return;
        switch (@typeInfo(T)) {
            .pointer => |p| {
                if (T != []const p.child or @sizeOf(p.child) == 0)
                    @compileError("expected ordinary slices of nonzero-size elements");
                g.alignments |= @alignOf(p.child);
                g.visit(p.child, next);
            },
            .@"struct" => |s| {
                if (s.field_names.len > 63) @compileError("seen mask too small");
                for (s.field_types) |F| g.visit(F, next);
            },
            .@"union" => |u| {
                // A payload key can select the arm even before its tag.
                if (u.tag_type == null) @compileError("expected a tagged union");
                for (u.field_types, 0..) |P, i| {
                    for (@typeInfo(P).@"struct".field_names) |name| {
                        if (std.mem.eql(u8, name, "type")) @compileError("reserved discriminator");
                        for (u.field_types[0..i]) |Earlier| {
                            if (@hasField(Earlier, name)) @compileError("ambiguous payload key: " ++ name);
                        }
                    }
                    g.visit(P, next);
                }
            },
            else => @compileError("outside experiment: " ++ @typeName(T)),
        }
    }
};

/// A frame retains the integer returned by open(), never a pointer into items.
pub const Facts = struct {
    list: std.ArrayList(usize) = .empty,
    allocator: ?std.mem.Allocator = null,

    pub fn fixed(cells: []usize) Facts {
        return .{ .list = .initBuffer(cells) };
    }

    pub fn deinit(f: *Facts) void {
        if (f.allocator) |a| f.list.deinit(a);
    }

    pub fn open(f: *Facts) !usize {
        const i = f.list.items.len;
        if (f.allocator) |a| {
            try f.list.append(a, 0);
        } else {
            f.list.appendBounded(0) catch return error.PlanFull;
        }
        return i;
    }
};

/// A compact version of the alignment-buckets experiment. One bit per
/// distinct alignment. The root stays inline, outside this allocation.
pub fn Storage(comptime mask: usize) type {
    const n = @popCount(mask);
    const alignment = if (n == 0) 1 else math.floorPowerOfTwo(usize, mask);
    return struct {
        const Self = @This();
        bytes: [n]usize = @splat(0),
        text_bytes: usize = 0,
        runs: [n][]u8 = undefined,
        text: []u8 = undefined,

        fn bucket(comptime E: type) usize {
            return @popCount(mask & (@alignOf(E) - 1));
        }

        pub fn count(b: *Self, comptime E: type, len: usize) !void {
            const sum = &b.bytes[comptime bucket(E)];
            sum.* = try math.add(usize, sum.*, try math.mul(usize, len, @sizeOf(E)));
        }

        pub fn allocate(b: *Self, a: std.mem.Allocator) !void {
            var total = b.text_bytes;
            for (b.bytes) |size| total = try math.add(usize, total, size);
            var tail: []u8 = try a.alignedAlloc(u8, .fromByteUnits(alignment), total);
            // Larger alignments first. Each run consumes whole native strides.
            for (0..n) |i| {
                const k = n - 1 - i;
                b.runs[k] = tail[0..b.bytes[k]];
                tail = tail[b.bytes[k]..];
            }
            b.text = tail;
        }

        pub fn claim(b: *Self, comptime E: type, len: usize) ![]E {
            if (len == 0) return &.{};
            const run = &b.runs[comptime bucket(E)];
            const size = try math.mul(usize, len, @sizeOf(E));
            if (size > run.len) return error.Inconsistent;
            const start: [*]E = @ptrCast(@alignCast(run.ptr));
            run.* = run.*[size..];
            return start[0..len];
        }

        pub fn finish(b: Self) !void {
            if (b.text.len != 0) return error.Inconsistent;
            for (b.runs) |r| if (r.len != 0) return error.Inconsistent;
        }
    };
}
