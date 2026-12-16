//! The same typed steps run on native calls or a caller's explicit stack.
const std = @import("std");
const storage = @import("storage.zig");
pub const Facts = storage.Facts;
const Scanner = std.json.Scanner;
const Text = []const u8;
const Failure = Scanner.NextError || error{
    Unexpected,
    Duplicate,
    Missing,
    Unknown,
    Contradiction,
    NameTooLong,
    Range,
    DepthLimit,
    FramesFull,
    PlanFull,
    Overflow,
    Inconsistent,
};

pub const Mode = enum { calls, frames };
pub const Segment = union(enum) { field: Text, index: usize };

/// Test observations. The path is a bounded prefix for deferred numeric errors.
pub const Trace = struct {
    tokens: [2]usize = .{ 0, 0 },
    ends: [2]usize = .{ 0, 0 },
    peaks: [2]usize = .{ 0, 0 },
    conversions: [2]usize = .{ 0, 0 },
    offset: usize = 0,
    depth: usize = 0,
    path: [12]Segment = undefined,
};

const State = struct {
    slot: usize = 0,
    index: usize = 0,
    seen: u64 = 0,
    choice: ?usize = null,
    tagged: bool = false,
};

pub fn Reader(comptime Root: type, comptime requested: Mode) type {
    const description = comptime storage.Graph.of(Root);
    const recursive = description.recursive;
    const iterative = recursive and requested == .frames;

    return struct {
        const Self = @This();
        pub const graph = description;
        pub const Frame = if (iterative) struct {
            state: State,
            dest: ?*anyopaque,
            advance: *const fn (*Self, *@This()) Failure!bool,
        } else void;
        pub const Limits = if (recursive) struct {
            depth: usize,
            frames: if (iterative) []Frame else void = if (iterative) &.{} else {},
        } else void;
        // Experimental ceilings in simultaneously open objects and arrays.
        pub const ceiling = if (iterative) 4096 else 64;

        limits: Limits,
        facts: *Facts,
        trace: *Trace,
        layout: storage.Storage(description.alignments) = .{},
        scanner: Scanner = undefined,
        pass: usize = 0,
        pos: usize = 0,

        pub fn decode(a: std.mem.Allocator, input: Text, facts: *Facts, limits: Limits, trace: *Trace) Failure!Root {
            facts.list.clearRetainingCapacity();
            errdefer facts.list.clearRetainingCapacity();
            trace.* = .{};
            var r = Self{ .limits = limits, .trace = trace, .facts = facts };
            try r.walk(input, null);
            try r.layout.allocate(a);
            r.pass = 1;
            var result: Root = undefined;
            try r.walk(input, &result);
            if (r.pos != facts.list.items.len) return error.Inconsistent;
            try r.layout.finish();
            return result;
        }

        fn walk(r: *Self, input: Text, out: ?*Root) Failure!void {
            var bits: [1024]u8 = undefined;
            var scratch = std.heap.FixedBufferAllocator.init(&bits);
            r.scanner = Scanner.initCompleteInput(scratch.allocator(), input);
            defer r.scanner.deinit();
            if (recursive) try r.scanner.ensureTotalStackCapacity(@min(ceiling, r.limits.depth));
            // A frame may point into the unpublished root. Drop those
            // references even if a child's conversion fails halfway through.
            defer if (iterative) {
                for (r.limits.frames[0..r.trace.peaks[r.pass]]) |*f| f.dest = null;
            };
            try r.visit(Root, out);
            if (iterative) {
                while (r.scanner.stackHeight() != 0) {
                    const top = &r.limits.frames[r.scanner.stackHeight() - 1];
                    _ = try top.advance(r, top);
                }
            }
            if (try r.next() != .end_of_document) return error.Unexpected;
            r.trace.ends[r.pass] = r.scanner.cursor;
        }

        fn next(r: *Self) Failure!std.json.Token {
            r.trace.tokens[r.pass] += 1;
            return r.scanner.next();
        }

        fn segment(r: *Self, part: Segment) void {
            const depth = r.scanner.stackHeight();
            r.trace.depth = depth;
            if (depth <= r.trace.path.len) r.trace.path[depth - 1] = part;
        }

        fn string(r: *Self, out: ?[]u8) Failure!usize {
            var n: usize = 0;
            while (true) {
                const token = try r.next();
                const bytes: Text = switch (token) {
                    .string, .partial_string => |s| s,
                    inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |*s| s,
                    else => return error.Unexpected,
                };
                const end = try std.math.add(usize, n, bytes.len);
                if (out) |dest| {
                    if (end > dest.len) return error.NameTooLong;
                    @memcpy(dest[n..end], bytes);
                }
                n = end;
                if (token == .string) return n;
            }
        }

        fn visit(r: *Self, comptime T: type, dest: ?*T) Failure!void {
            if (T == Text) {
                if (dest) |d| {
                    const text = r.layout.text;
                    const n = r.string(text) catch |err| return if (err == error.NameTooLong) error.Inconsistent else err;
                    d.* = text[0..n];
                    r.layout.text = text[n..];
                } else {
                    r.layout.text_bytes = try std.math.add(usize, r.layout.text_bytes, try r.string(null));
                }
                return;
            }
            if (T == f64 or T == u32) {
                if (try r.scanner.peekNextTokenType() != .number) return error.Unexpected;
                r.trace.offset = r.scanner.cursor;
                const tok = try r.next();
                if (tok != .number) return error.Unexpected;
                if (dest) |d| {
                    r.trace.conversions[r.pass] += 1;
                    if (T == u32) {
                        d.* = std.fmt.parseUnsigned(T, tok.number, 10) catch return error.Range;
                    } else {
                        d.* = std.fmt.parseFloat(T, tok.number) catch return error.Range;
                        if (!std.math.isFinite(d.*)) return error.Range;
                    }
                }
                return;
            }

            const depth = r.scanner.stackHeight();
            if (recursive and depth >= @min(ceiling, r.limits.depth)) return error.DepthLimit;
            if (iterative and depth == r.limits.frames.len) return error.FramesFull;
            const list = @typeInfo(T) == .pointer;
            if (list) {
                if (try r.next() != .array_begin) return error.Unexpected;
            } else if (try r.next() != .object_begin) return error.Unexpected;
            r.trace.peaks[r.pass] = @max(depth + 1, r.trace.peaks[r.pass]);

            var state: State = .{};
            if (list or @typeInfo(T) == .@"union") {
                if (dest) |d| {
                    if (r.pos >= r.facts.list.items.len) return error.Inconsistent;
                    const fact = r.facts.list.items[r.pos];
                    r.pos += 1;
                    if (list) {
                        // Claim every sibling before the first descendant.
                        d.* = try r.layout.claim(@typeInfo(T).pointer.child, fact);
                    } else try select(T, &state, d, fact);
                } else state.slot = try r.facts.open();
            }

            if (iterative) {
                const Driver = struct {
                    fn advance(reader: *Self, f: *Frame) Failure!bool {
                        const typed: ?*T = if (f.dest) |p| @ptrCast(@alignCast(p)) else null;
                        return reader.step(T, typed, &f.state);
                    }
                };
                // Only this T's continuation casts its own destination back.
                r.limits.frames[depth] = .{ .state = state, .dest = @ptrCast(dest), .advance = Driver.advance };
            } else {
                while (try r.step(T, dest, &state)) {}
            }
        }

        fn select(comptime U: type, s: *State, dest: ?*U, k: usize) Failure!void {
            if (s.choice) |old| {
                if (old != k) return error.Contradiction;
                return;
            }
            inline for (@typeInfo(U).@"union".field_names, 0..) |name, i| {
                if (k == i) {
                    s.choice = i;
                    if (dest) |d| d.* = @unionInit(U, name, undefined);
                    return;
                }
            }
            return error.Inconsistent;
        }

        // One step visits a field/element or closes this container. All
        // parent state advances before the (possibly suspended) child visit.
        fn step(r: *Self, comptime T: type, dest: ?*T, s: *State) Failure!bool {
            const token = try r.scanner.peekNextTokenType();
            if (@typeInfo(T) == .pointer) {
                const E = @typeInfo(T).pointer.child;
                if (token == .array_end) {
                    _ = try r.next();
                    if (dest) |d| {
                        if (s.index != d.len) return error.Inconsistent;
                    } else {
                        r.facts.list.items[s.slot] = s.index;
                        try r.layout.count(E, s.index);
                    }
                    return false;
                }
                const i = s.index;
                if (dest) |d| if (i >= d.len) return error.Inconsistent;
                s.index += 1;
                r.segment(.{ .index = i });
                // The list is exposed as []const E in T, but all its rows
                // came from our exclusive mutable claim in this pass.
                try r.visit(E, if (dest) |d| @constCast(&d.*[i]) else null);
                return true;
            }

            const tagged = @typeInfo(T) == .@"union";
            if (token == .object_end) {
                _ = try r.next();
                if (tagged) {
                    if (!s.tagged) return error.Missing;
                    inline for (@typeInfo(T).@"union".field_types, 0..) |P, k| {
                        if (s.choice.? == k) try complete(P, s);
                    }
                    if (dest == null) r.facts.list.items[s.slot] = s.choice.?;
                } else try complete(T, s);
                return false;
            }
            var buf: [64]u8 = undefined;
            const key = buf[0..try r.string(&buf)];
            if (tagged) {
                const u = @typeInfo(T).@"union";
                if (std.mem.eql(u8, key, "type")) {
                    if (s.tagged) return error.Duplicate;
                    s.tagged = true;
                    const name = buf[0..try r.string(&buf)];
                    inline for (u.field_names, 0..) |variant, k| {
                        if (std.mem.eql(u8, variant, name)) {
                            try select(T, s, dest, k);
                            return true;
                        }
                    }
                    return error.Unknown;
                }
                inline for (u.field_names, u.field_types, 0..) |variant, P, k| {
                    inline for (@typeInfo(P).@"struct".field_names, 0..) |name, i| {
                        if (std.mem.eql(u8, name, key)) {
                            try select(T, s, dest, k);
                            try r.field(P, if (dest) |d| &@field(d, variant) else null, s, i);
                            return true;
                        }
                    }
                }
            } else {
                inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| {
                    if (std.mem.eql(u8, name, key)) {
                        try r.field(T, dest, s, i);
                        return true;
                    }
                }
            }
            return error.Unknown;
        }

        fn field(r: *Self, comptime P: type, dest: ?*P, s: *State, comptime i: usize) Failure!void {
            const name = @typeInfo(P).@"struct".field_names[i];
            const bit = @as(u64, 1) << i;
            if (s.seen & bit != 0) return error.Duplicate;
            s.seen |= bit;
            r.segment(.{ .field = name });
            try r.visit(@FieldType(P, name), if (dest) |d| &@field(d, name) else null);
        }

        fn complete(comptime P: type, s: *State) Failure!void {
            if (@popCount(s.seen) != @typeInfo(P).@"struct".field_names.len) return error.Missing;
        }
    };
}
