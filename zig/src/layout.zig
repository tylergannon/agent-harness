const std = @import("std");
const diag = @import("diag.zig");
const ResourceError = diag.ResourceError;

pub const max_supported_align: usize = 64;
pub const bucket_count: usize = 7; // alignments 1, 2, 4, 8, 16, 32, 64

pub fn bucketIndex(comptime E: type) usize {
    const a: usize = @alignOf(E);
    comptime {
        if (a == 0 or !std.math.isPowerOfTwo(a) or a > max_supported_align) {
            @compileError("unsupported element alignment for " ++ @typeName(E));
        }
    }
    return @ctz(a);
}

/// Non-generic byte accumulator across descending power-of-two alignment buckets + trailing UTF-8 text.
pub const Buckets = struct {
    bytes: [bucket_count]usize = @splat(0),
    text: usize = 0,

    pub fn add(self: *Buckets, comptime E: type, count: usize) ResourceError!void {
        if (@sizeOf(E) == 0 or count == 0) return;
        const idx = comptime bucketIndex(E);
        const sz = std.math.mul(usize, count, @sizeOf(E)) catch return error.SizeOverflow;
        self.bytes[idx] = std.math.add(usize, self.bytes[idx], sz) catch return error.SizeOverflow;
    }

    pub fn addText(self: *Buckets, len: usize) ResourceError!void {
        if (len == 0) return;
        self.text = std.math.add(usize, self.text, len) catch return error.SizeOverflow;
    }

    pub fn total(self: Buckets) ResourceError!usize {
        var sum = self.text;
        for (self.bytes) |b| {
            sum = std.math.add(usize, sum, b) catch return error.SizeOverflow;
        }
        return sum;
    }
};

/// Non-generic sub-slice cursors carved from the single result block in descending alignment order:
/// [ align-64 | align-32 | align-16 | align-8 | align-4 | align-2 | align-1 | trailing UTF-8 text ]
pub const BucketCursors = struct {
    runs: [bucket_count][]u8 = @splat(&.{}),
    text: []u8 = &.{},

    pub fn init(buckets: Buckets, block: []u8) ResourceError!BucketCursors {
        var cursors: BucketCursors = .{};
        var tail = block;
        var k: usize = bucket_count;
        while (k > 0) {
            k -= 1;
            const len = buckets.bytes[k];
            if (len == 0) {
                cursors.runs[k] = &.{};
                continue;
            }
            const a = @as(usize, 1) << @intCast(k);
            if (len > tail.len or len % a != 0 or @intFromPtr(tail.ptr) % a != 0) {
                return error.Inconsistent;
            }
            cursors.runs[k] = tail[0..len];
            tail = tail[len..];
        }
        if (tail.len != buckets.text) return error.Inconsistent;
        cursors.text = tail;
        return cursors;
    }

    pub fn claim(self: *BucketCursors, comptime E: type, n: usize) ResourceError![]E {
        if (n == 0) return &.{};
        if (@sizeOf(E) == 0) {
            var run: []E = &.{};
            run.len = n;
            return run;
        }
        const run = &self.runs[comptime bucketIndex(E)];
        const size = std.math.mul(usize, n, @sizeOf(E)) catch return error.SizeOverflow;
        if (size > run.len or @intFromPtr(run.ptr) % @alignOf(E) != 0) {
            return error.Inconsistent;
        }
        const start: [*]E = @ptrCast(@alignCast(run.ptr));
        run.* = run.*[size..];
        return start[0..n];
    }

    pub fn claimText(self: *BucketCursors, n: usize) ResourceError![]u8 {
        if (n == 0) return &.{};
        if (n > self.text.len) return error.Inconsistent;
        const out = self.text[0..n];
        self.text = self.text[n..];
        return out;
    }

    pub fn finish(self: BucketCursors) ResourceError!void {
        for (self.runs) |r| {
            if (r.len != 0) return error.Inconsistent;
        }
        if (self.text.len != 0) return error.Inconsistent;
    }
};
