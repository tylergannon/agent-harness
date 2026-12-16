//! One workspace per synchronous call. Pending indices live in ordinary
//! calls. Nothing in this workspace is borrowed by the finished value.
const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const Scanner = std.json.Scanner;
const Storage = @import("layout").Storage;
const max = math.maxInt(usize);

pub const Error = Scanner.NextError || error{
    DepthLimit,
    Unexpected,
    Duplicate,
    Missing,
    Unknown,
    TagRequired,
    WrongTag,
    Range,
    ItemLimit,
    Overflow,
    SizeOverflow,
    Inconsistent,
    BufferBusy,
};

/// Null means we decline to prove a bound. A count without an enforced
/// maximum needs usize even when the number of cells is constant.
pub const Bounds = struct {
    min_cells: usize = 0,
    cells: ?usize = 0,
    largest: usize = 0,
    names: ?usize = 0,
    alignments: usize = 0,

    // The experiment supports row alignments 1, 2, 4 and 8 on Bob.
    pub const unknown: Bounds = .{ .cells = null, .largest = max, .names = null, .alignments = 15 };

    pub fn together(a: Bounds, b: Bounds, comptime alternatives: bool) Bounds {
        return .{
            .min_cells = if (alternatives) @min(a.min_cells, b.min_cells) else a.min_cells +| b.min_cells,
            .cells = if (a.cells != null and b.cells != null)
                if (alternatives) @max(a.cells.?, b.cells.?) else math.add(usize, a.cells.?, b.cells.?) catch null
            else
                null,
            .largest = @max(a.largest, b.largest),
            .names = if (a.names != null and b.names != null) @max(a.names.?, b.names.?) else null,
            .alignments = a.alignments | b.alignments,
        };
    }

    pub fn repeat(child: Bounds, n: ?usize) Bounds {
        if (n == 0) return .{};
        var b = child;
        b.min_cells = child.min_cells *| (n orelse 0);
        if (child.cells != 0) b.cells = if (n != null and child.cells != null)
            math.mul(usize, n.?, child.cells.?) catch null
        else
            null;
        return b;
    }

    pub fn withFact(b: Bounds, largest: usize) Bounds {
        return b.together(.{ .min_cells = 1, .cells = 1, .largest = largest }, false);
    }

    pub fn cell(comptime b: Bounds) type {
        return if (b.largest == max) usize else math.IntFittingRange(0, @max(1, b.largest));
    }

    pub fn fixed(comptime b: Bounds) bool {
        return b.cells != null and b.names != null and
            b.cells.? <= max / @sizeOf(b.cell());
    }
};

/// Test-only observations kept outside the workspace.
pub const Trace = struct {
    first: ?usize = null,
    moved: bool = false,
    borrows: usize = 0,
    longest: usize = 0,
    depth: usize = 0,
    item_offset: usize = 0,
    item_index: usize = 0,
};

pub const max_depth = 64;

pub fn Workspace(comptime b: Bounds) type {
    const C = b.cell();
    const fixed = b.fixed();
    return struct {
        const Self = @This();
        pub const Cell = C;
        pub const bounded = fixed;

        facts: if (fixed) [b.cells.?]C else std.ArrayList(C) = if (fixed) undefined else .empty,
        names: if (b.names) |n| [n]u8 else std.ArrayList(u8) = if (b.names != null) undefined else .empty,
        used: usize = 0,
        pos: usize = 0,
        busy: bool = false,
        layout: Storage(b.alignments) = .{},

        // Include the scanner, its allocator and backing, even for zero facts.
        scanner: Scanner = undefined,
        nesting: [(max_depth + 7) / 8]u8 = undefined,
        arena: std.heap.FixedBufferAllocator = undefined,
        allocator: Allocator,
        trace: ?*Trace = null,

        pub fn deinit(w: *Self) void {
            if (!fixed) w.facts.deinit(w.allocator);
            if (b.names == null) w.names.deinit(w.allocator);
            w.* = undefined;
        }

        pub fn reset(w: *Self) void {
            if (!fixed) w.facts.clearRetainingCapacity();
            w.used = 0;
            w.pos = 0;
            w.layout = .{};
        }

        pub fn start(w: *Self, input: []const u8) !void {
            w.arena = .init(&w.nesting);
            w.scanner = .initCompleteInput(w.arena.allocator(), input);
            // The ordinary BitStack reservation rounds up to an ArrayList growth step.
            try w.scanner.stack.bytes.ensureTotalCapacityPrecise(w.nesting.len);
        }

        pub fn open(w: *Self) !usize {
            const i = w.used;
            if (fixed) {
                if (i == w.facts.len) return error.Inconsistent;
                w.facts[i] = 0;
            } else try w.facts.append(w.allocator, 0);
            w.used += 1;
            return i;
        }

        pub fn patch(w: *Self, i: usize, n: usize) !void {
            const cells = if (fixed) &w.facts else w.facts.items;
            cells[i] = math.cast(C, n) orelse return error.SizeOverflow;
        }

        pub fn sealed(w: *const Self) []const C {
            return if (fixed) w.facts[0..w.used] else w.facts.items;
        }

        pub fn read(w: *Self) !usize {
            if (w.pos >= w.used) return error.Inconsistent;
            defer w.pos += 1;
            return w.sealed()[w.pos];
        }

        pub fn enter(w: *Self, comptime token: std.meta.Tag(std.json.Token)) !void {
            if (w.busy) return error.BufferBusy;
            if (w.scanner.stackHeight() >= max_depth) return error.DepthLimit;
            if (try w.scanner.next() != token) return error.Unexpected;
            if (w.trace) |t| t.depth = @max(t.depth, w.scanner.stackHeight());
        }

        /// Only a name matcher borrows this region. Finish the comparison
        /// before reading another name or invoking any child.
        pub fn borrow(w: *Self, n: usize) ![]u8 {
            if (w.busy) return error.BufferBusy;
            if (b.names == null) try w.names.resize(w.allocator, n);
            const buf = if (b.names != null) w.names[0..n] else w.names.items;
            w.busy = true;
            if (w.trace) |t| {
                const address = @intFromPtr(buf.ptr);
                if (t.first == null) t.first = address;
                t.moved = t.moved or t.first.? != address;
                t.borrows += 1;
            }
            return buf;
        }

        pub fn release(w: *Self, buf: []u8) void {
            if (w.trace != null) @memset(buf, 0xa5);
            w.busy = false;
        }

        /// null measures retained text. A supplied slice is either a bounded
        /// name buffer or a run of final text bytes.
        pub fn string(w: *Self, out: ?[]u8) Error!usize {
            var n: usize = 0;
            while (true) {
                const tok = try w.scanner.next();
                const bytes: []const u8 = switch (tok) {
                    .string, .partial_string => |s| s,
                    inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |*s| s,
                    else => return error.Unexpected,
                };
                const end = try math.add(usize, n, bytes.len);
                if (out) |dest| {
                    if (end > dest.len) return error.Unknown;
                    @memcpy(dest[n..end], bytes);
                }
                n = end;
                if (tok == .string) return n;
            }
        }
    };
}
