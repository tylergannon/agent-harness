//! A two-ended, reusable byte buffer. Only offsets survive ensure().
const std = @import("std");
const t = std.testing;
pub const Error = error{ PlanFull, ScratchAllocation, SizeOverflow, Invariant };

pub fn add(a: usize, b: usize) Error!usize {
    return std.math.add(usize, a, b) catch error.SizeOverflow;
}
pub fn mul(a: usize, b: usize) Error!usize {
    return std.math.mul(usize, a, b) catch error.SizeOverflow;
}
pub const Width = enum(usize) {
    byte = 1,
    short = 2,
    word = 4,
    wide = 8,
    pub fn forMax(n: usize) Width {
        return if (n <= 255) .byte else if (n <= 65535) .short else if (n <= 0xffffffff) .word else .wide;
    }
    pub fn size(w: Width) usize {
        return @backingInt(w);
    }
    pub fn check(w: Width, n: usize) Error!void {
        if (forMax(n).size() > w.size()) return error.SizeOverflow;
    }
    fn put(w: Width, b: []u8, n: usize) void {
        switch (w) {
            inline else => |k| std.mem.writeInt(@Int(.unsigned, k.size() * 8), b[0..comptime k.size()], @intCast(n), .little),
        }
    }
    fn get(w: Width, b: []const u8) usize {
        return switch (w) {
            inline else => |k| std.mem.readInt(@Int(.unsigned, k.size() * 8), b[0..comptime k.size()], .little),
        };
    }
};

pub const Widths = struct {
    quoted: Width = .wide,
    decoded: Width = .wide,
    count: Width = .wide,
    offset: Width = .wide,
    compact: bool = false,
    pub fn packedFor(input: usize, ceiling: usize) Widths {
        const q: Width = if (input <= 65535) .short else Width.forMax(input);
        return .{ .quoted = q, .decoded = q, .count = q, .offset = Width.forMax(ceiling -| 1), .compact = true };
    }
    pub fn ordinal(w: Widths, variants: usize) Width {
        return if (w.compact) Width.forMax(variants - 1) else .wide;
    }
    pub fn pair(w: Widths) usize {
        return w.quoted.size() + w.decoded.size();
    }
};

pub const Slot = struct { owner: *const Work, generation: usize, at: usize, width: Width, depth: usize };
pub const Work = struct {
    buf: []u8,
    allocator: ?std.mem.Allocator = null,
    owned: bool = false,
    ceiling: usize,
    left: usize = 0,
    right: usize,
    widths: Widths,
    depth: usize = 0,
    generation: usize = 1,
    phase: enum { writing, sealed, dead } = .writing,
    peak: usize = 0,
    copied: usize = 0,
    transient: usize = 0,
    migrations: usize = 0,
    last_patch: ?usize = null,
    last_store: ?usize = null,
    pub fn fixed(buf: []u8, w: Widths) Work {
        return .{ .buf = buf, .right = buf.len, .widths = w, .ceiling = buf.len };
    }
    pub fn growing(a: std.mem.Allocator, ceiling: usize, w: Widths) Work {
        var work = fixed(&.{}, w);
        work.allocator = a;
        work.ceiling = ceiling;
        return work;
    }
    pub fn deinit(self: *Work) void {
        if (self.owned) self.allocator.?.free(self.buf);
        self.* = undefined;
    }
    pub fn abort(self: *Work) void {
        self.phase = .dead;
        self.left = 0;
        self.right = self.buf.len;
        self.depth = 0;
    }
    pub fn reset(self: *Work) Error!void {
        self.abort();
        self.generation = try add(self.generation, 1);
        self.phase = .writing;
        self.peak = 0;
        self.transient = 0;
        self.copied = 0;
        self.migrations = 0;
        self.last_patch = null;
        self.last_store = null;
    }
    pub fn live(self: Work) usize {
        return self.left + (self.buf.len - self.right);
    }
    pub fn ensure(self: *Work, n: usize) Error!void {
        if (self.phase != .writing or self.left > self.right or self.right > self.buf.len) return error.Invariant;
        if (n <= self.right - self.left) return;
        const need = try add(self.live(), n);
        if (need > self.ceiling) return error.PlanFull;
        const a = self.allocator orelse return error.PlanFull;
        const old = self.buf;
        const cap = @min(self.ceiling, @max(need, old.len *| 2));
        const transient = try add(cap, old.len);
        const copied = try add(self.copied, self.live());
        const next = a.alloc(u8, cap) catch return error.ScratchAllocation;
        const r = cap - (old.len - self.right);
        @memcpy(next[0..self.left], old[0..self.left]);
        @memcpy(next[r..], old[self.right..]);
        self.buf = next;
        self.right = r;
        if (self.owned) a.free(old);
        self.owned = true;
        self.transient = @max(self.transient, transient);
        self.copied = copied;
        self.migrations += 1;
    }
    fn advance(self: *Work, n: usize) void {
        self.left += n;
        self.peak = @max(self.peak, self.live());
    }
    pub fn append(self: *Work, w: Width, n: usize) Error!void {
        try w.check(n);
        try self.ensure(w.size());
        const dest = self.buf[self.left..];
        w.put(dest, n);
        self.last_store = @intFromPtr(dest.ptr) - @intFromPtr(self.buf.ptr);
        self.advance(w.size());
    }
    pub fn pair(self: *Work, q: usize, d: usize) Error!void {
        const w = self.widths;
        try w.quoted.check(q);
        try w.decoded.check(d);
        try self.ensure(w.pair());
        const dest = self.buf[self.left..];
        w.quoted.put(dest, q);
        self.last_store = @intFromPtr(dest.ptr) - @intFromPtr(self.buf.ptr);
        w.decoded.put(self.buf[self.left + w.quoted.size() ..], d);
        self.advance(w.pair());
    }
    pub fn open(self: *Work, w: Width) Error!Slot {
        const i = self.widths.offset;
        try i.check(self.ceiling -| 1);
        try self.ensure(w.size() + i.size());
        const at = self.left;
        self.right -= i.size();
        i.put(self.buf[self.right..], at);
        @memset(self.buf[at..][0..w.size()], 0);
        self.advance(w.size());
        self.depth += 1;
        return .{ .owner = self, .generation = self.generation, .at = at, .width = w, .depth = self.depth };
    }
    pub fn resolve(self: *Work, s: Slot, value: usize) Error!void {
        const i = self.widths.offset;
        if (self.phase != .writing or s.owner != self or s.generation != self.generation or self.depth == 0 or s.depth != self.depth or
            self.right > self.buf.len or self.buf.len - self.right < i.size()) return error.Invariant;
        const at = i.get(self.buf[self.right..]);
        if (at != s.at or at > self.left or s.width.size() > self.left - at) return error.Invariant;
        try s.width.check(value);
        const dest = self.buf[at..][0..s.width.size()];
        s.width.put(dest, value);
        self.last_patch = @intFromPtr(dest.ptr) - @intFromPtr(self.buf.ptr);
        self.right += i.size();
        self.depth -= 1;
    }
    pub fn seal(self: *Work) Error![]const u8 {
        if (self.phase != .writing or self.depth != 0 or self.right != self.buf.len) return error.Invariant;
        self.phase = .sealed;
        return self.buf[0..self.left];
    }
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,
    last: ?usize = null,
    pub fn take(self: *Reader, w: Width) Error!usize {
        if (self.pos > self.bytes.len or w.size() > self.bytes.len - self.pos) return error.Invariant;
        const src = self.bytes[self.pos..][0..w.size()];
        self.last = @intFromPtr(src.ptr) - @intFromPtr(self.bytes.ptr);
        self.pos += w.size();
        return w.get(src);
    }
};

test "all shorter capacities fail, peak eight cells, five sealed" {
    var buf: [64]u8 = undefined;
    for (0..65) |n| {
        var w = Work.fixed(buf[0..n], .{});
        if (n < 64) {
            try t.expectError(error.PlanFull, nested(&w));
            try t.expect(w.live() <= n);
            w.abort();
            try t.expectError(error.Invariant, w.append(.byte, 1));
        } else {
            try nested(&w);
            try t.expectEqual(64, w.peak);
            var r: Reader = .{ .bytes = try w.seal() };
            for ([_]usize{ 2, 1, 1, 7, 5 }) |v| try t.expectEqual(v, try r.take(.wide));
            try t.expectError(error.Invariant, r.take(.byte));
            try t.expectError(error.Invariant, w.append(.wide, 1));
        }
    }
}
fn nested(w: *Work) !void {
    const a = try w.open(.wide);
    const b = try w.open(.wide);
    const c = try w.open(.wide);
    try w.pair(7, 5);
    try w.resolve(c, 1);
    try w.resolve(b, 1);
    try w.resolve(a, 2);
}
test "misdirected live offsets, crossing resolutions, narrow overflow and abandoned handles" {
    var buf: [16]u8 = undefined;
    var w = Work.fixed(&buf, Widths.packedFor(99, 16));
    const a = try w.open(.byte);
    const b = try w.open(.byte);
    try t.expectError(error.Invariant, w.seal());
    try t.expectError(error.Invariant, w.resolve(a, 1));
    try t.expectError(error.SizeOverflow, w.resolve(b, 256));
    buf[w.right] = 0;
    try t.expectError(error.Invariant, w.resolve(b, 1));
    try t.expectEqual(2, w.depth);
    try t.expectEqual(null, w.last_patch);
    try w.reset();
    const fresh = try w.open(.byte);
    try t.expectError(error.Invariant, w.resolve(a, 0));
    try w.resolve(fresh, 0);
    try t.expectEqual(0, w.last_patch.?);
}
test "clipped 32 to 40 growth relocates only occupied bytes and preserves odd slots" {
    var w = Work.growing(t.allocator, 40, .{});
    defer w.deinit();
    try w.ensure(32);
    const hole = try w.open(.wide);
    try w.pair(4, 2);
    try w.append(.wide, 3);
    try t.expect(w.buf.len == 40 and w.right == 32 and w.transient == 72 and w.copied == 32);
    try t.expectError(error.PlanFull, w.append(.byte, 1));
    try w.resolve(hole, 9);
    var r: Reader = .{ .bytes = try w.seal() };
    for ([_]usize{ 9, 4, 2, 3 }) |v| try t.expectEqual(v, try r.take(.wide));
    try w.reset();
    try w.append(.byte, 0);
    try w.append(.short, 0x1234);
    try t.expectEqualSlices(u8, &.{ 0, 0x34, 0x12 }, try w.seal());
}
test "failed allocations leave the previous prefix, suffix, cursors and owner usable" {
    for (0..3) |fail| {
        var f = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = fail });
        var w = Work.growing(f.allocator(), 64, .{});
        defer w.deinit();
        try t.expectError(error.ScratchAllocation, nested(&w));
        try t.expectEqual(fail, w.migrations);
        try t.expectEqual(fail, w.depth);
        try t.expectEqual(fail * 8, w.left);
        var i = w.depth;
        while (i > 0) : (i -= 1) try w.resolve(.{ .at = (i - 1) * 8, .depth = i, .width = .wide, .owner = &w, .generation = 1 }, i);
        var r: Reader = .{ .bytes = try w.seal() };
        for (0..fail) |j| try t.expectEqual(j + 1, try r.take(.wide));
    }
}
