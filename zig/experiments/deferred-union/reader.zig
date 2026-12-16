//! Standalone proof for acyclic declarations. Local counts, default "type" tag.
const std = @import("std");
pub const Work = @import("work.zig");
pub const Cursor = @import("cursor.zig");
const Text = []const u8;
const eq = std.mem.eql;

pub const Caps = struct {
    text: bool = false,
    enums: bool = false,
    tags: bool = false,
    fixed_arrays: bool = false,
    lists: bool = false,

    fn include(a: *Caps, b: Caps) void {
        inline for (@typeInfo(Caps).@"struct".field_names) |name|
            @field(a, name) = @field(a, name) or @field(b, name);
    }

    pub fn uniform(a: Caps) bool {
        return !a.tags and !(a.text and a.enums);
    }
};

pub fn capabilities(comptime T: type) Caps {
    return Codec(T).caps;
}

pub fn Codec(comptime T: type) type {
    return struct {
        pub const caps = describe(T);
    };
}

fn describe(comptime T: type) Caps {
    if (T == Text) return .{ .text = true };
    var result: Caps = .{};
    switch (@typeInfo(T)) {
        .bool, .int, .float => {},
        .@"enum" => result.enums = true,
        .optional => |o| return capabilities(o.child),
        .array => |a| {
            result = capabilities(a.child);
            result.fixed_arrays = true;
        },
        .pointer => |p| {
            result = capabilities(p.child);
            result.lists = true;
        },
        inline .@"struct", .@"union" => |s| {
            for (s.field_types) |Child| result.include(capabilities(Child));
            if (@typeInfo(T) == .@"union") result.tags = true;
        },
        else => @compileError(@typeName(T)),
    }
    return result;
}

pub const Route = enum { shared, copy_strings, skip_strings, lookup };

pub fn route(comptime U: type) Route {
    const payloads = @typeInfo(U).@"union".field_types;
    var common = true;
    var caps: Caps = .{};
    for (payloads) |P| {
        common = common and P == payloads[0];
        caps.include(capabilities(P));
    }
    if (common) return .shared;
    if (!caps.uniform()) return .lookup;
    return if (caps.text) .copy_strings else .skip_strings;
}

pub const Range = struct { start: usize, end: usize };
pub const Trace = struct {
    probes: usize = 0,
    last_probe: ?Range = null,
    writes: usize = 0,
    bindings: usize = 0,
    enums: usize = 0,
    numbers: usize = 0,
    claims: usize = 0,
    last_index: ?usize = null,
    bad_field: ?Text = null,
};

fn tag(comptime U: type, c: *Cursor) !usize {
    var buf: [96]u8 = undefined;
    const key = try c.string(&buf);
    inline for (@typeInfo(U).@"union".field_names, 0..) |name, i|
        if (eq(u8, name, key)) return i;
    return error.UnknownTag;
}

// Consume only this object's keys in the copy. A tag in a child is opaque.
fn probe(comptime U: type, start: Cursor, tr: *Trace) !struct { ordinal: usize, end: usize } {
    var look = start;
    try look.need('{');
    var first = true;
    var k: ?usize = null;
    while (try look.more('}', first)) : (first = false) {
        var buf: [96]u8 = undefined;
        if (eq(u8, try look.key(&buf), "type")) {
            if (k != null) return error.Duplicate;
            k = try tag(U, &look);
        } else try look.skip(32);
    }
    tr.probes += 1;
    tr.last_probe = .{ .start = start.at, .end = look.at };
    return .{ .ordinal = k orelse return error.MissingTag, .end = look.at };
}

pub const Call = struct {
    work: *Work,
    tail: []u8,
    tr: *Trace,
    written: usize = 0,
    bound: usize = 0,
    used: usize = 0,

    fn deliver(a: *Call, c: *Cursor) !void {
        const start = c.at;
        const w = a.work;
        try w.ensure(2);
        const text = c.string(a.tail[a.written..]) catch |err| switch (err) {
            error.WriteFailed => return error.DestinationFull,
            else => return err,
        };
        a.written += text.len;
        a.tr.writes += 1;
        try w.put(c.at - start);
        try w.put(text.len);
        try w.observe(.text, w.left - 2, a.written);
    }

    // The entire fast loop has one compile-time choice for quoted values.
    // Count EVERY array here, including fixed arrays. Replay knows this rule.
    fn plain(a: *Call, comptime copy: bool, c: *Cursor, depth: usize) anyerror!void {
        if (depth == 0) return error.Depth;
        switch (try c.peek()) {
            '"' => if (copy) try a.deliver(c) else try c.skipQuoted(),
            '[' => {
                c.at += 1;
                const slot = try a.work.open(a.written);
                var count: usize = 0;
                while (try c.more(']', count == 0)) : (count += 1)
                    try a.plain(copy, c, depth - 1);
                try a.work.patch(slot, count, a.written);
            },
            '{' => {
                c.at += 1;
                var first = true;
                while (try c.more('}', first)) : (first = false) {
                    try c.skipQuoted();
                    try c.need(':');
                    try a.plain(copy, c, depth - 1);
                }
            },
            else => try c.scalar(),
        }
    }

    pub fn capture(a: *Call, comptime T: type, c: *Cursor) anyerror!void {
        const b = try c.peek();
        if (T == Text) return a.deliver(c);
        switch (@typeInfo(T)) {
            .optional => |o| if (b == 'n') try c.scalar() else try a.capture(o.child, c),
            .@"enum" => try c.skipQuoted(),
            .bool, .float, .int => try c.scalar(),
            inline .pointer, .array => |p| {
                try c.need('[');
                const variable = @typeInfo(T) == .pointer;
                const slot = if (variable) try a.work.open(a.written) else 0;
                var n: usize = 0;
                while (try c.more(']', n == 0)) : (n += 1) try a.capture(p.child, c);
                if (variable) try a.work.patch(slot, n, a.written);
            },
            .@"struct" => {
                try c.need('{');
                try a.members(T, void, c, null, false);
            },
            .@"union" => try a.captureUnion(T, c),
            else => unreachable,
        }
    }

    fn captureUnion(a: *Call, comptime U: type, c: *Cursor) !void {
        const start = c.*;
        try c.need('{');
        const method = comptime route(U);
        if (method != .lookup) {
            const P = if (method == .shared) @typeInfo(U).@"union".field_types[0] else void;
            return a.members(P, U, c, null, false);
        }

        // The declaration alone selected this continuation. Test only tag position.
        var buf: [96]u8 = undefined;
        if (try c.peek() == '}') return error.MissingTag;
        const first = eq(u8, try c.key(&buf), "type");
        const limit = c.input;
        const k = if (first) try tag(U, c) else blk: {
            const p = try probe(U, start, a.tr);
            c.input = limit[0..p.end];
            c.at = start.at + 1;
            break :blk p.ordinal;
        };
        try a.work.put(k);
        inline for (@typeInfo(U).@"union".field_types, 0..) |P, i| {
            if (k == i) try a.members(P, U, c, k, first);
        }
        if (!first and c.at != c.input.len) return error.BadExtent;
        c.input = limit;
    }

    fn members(a: *Call, comptime P: type, comptime U: type, c: *Cursor, known: ?usize, consumed_tag: bool) anyerror!void {
        var slot: ?usize = null;
        var tagged = consumed_tag;
        var first = !consumed_tag;
        loop: while (try c.more('}', first)) : (first = false) {
            var buf: [96]u8 = undefined;
            const key = try c.key(&buf);
            if (U != void and eq(u8, key, "type")) {
                if (tagged) return error.Duplicate;
                const k = try tag(U, c);
                if (known) |expected| {
                    if (k != expected) return error.TagMismatch;
                } else if (slot) |index| {
                    try a.work.patch(index, k, a.written);
                } else try a.work.put(k); // first tag needs no pending index
                tagged = true;
                continue;
            }
            // Reserve before the first child and keep the hole until this object's tag.
            if (U != void and first and known == null) slot = try a.work.open(a.written);
            if (P == void) {
                try a.plain(comptime route(U) == .copy_strings, c, 32);
            } else {
                const s = @typeInfo(P).@"struct";
                inline for (s.field_names, s.field_types) |name, Field| {
                    if (eq(u8, key, name)) {
                        try a.capture(Field, c);
                        continue :loop;
                    }
                }
                return error.UnknownField;
            }
        }
        if (U != void and !tagged) return error.MissingTag;
    }

    pub fn seal(a: *Call) !void {
        if (a.work.pending != 0) return error.BadSlot;
        a.used = a.written;
    }

    pub fn finish(a: *Call) !void {
        if (a.bound != a.written or a.work.read != a.work.left) return error.Unconsumed;
    }

    fn claim(a: *Call, comptime E: type, n: usize) ![]E {
        if (n == 0) return &.{};
        const base = @intFromPtr(a.tail.ptr) + a.used;
        const pad = (0 -% base) % @alignOf(E);
        const bytes = try std.math.mul(usize, n, @sizeOf(E));
        if (pad > a.tail.len - a.used or bytes > a.tail.len - a.used - pad) return error.DestinationFull;
        const start = a.used + pad;
        a.used = start + bytes;
        a.tr.claims += 1;
        return std.mem.bytesAsSlice(E, @as([]align(@alignOf(E)) u8, @alignCast(a.tail[start..a.used])));
    }

    fn bind(a: *Call, c: *Cursor) !Text {
        const q = try a.work.take();
        const d = try a.work.take();
        if (q < 2 or q > c.input.len - c.at or d > q - 2 or d > a.written - a.bound or
            c.input[c.at] != '"' or c.input[c.at + q - 1] != '"') return error.BadExtent;
        c.at += q;
        a.bound += d;
        a.tr.bindings += 1;
        return a.tail[a.bound - d .. a.bound];
    }

    pub const Mode = enum { replay, count_all, direct };

    pub fn fill(a: *Call, comptime T: type, c: *Cursor, dest: *T, comptime mode: Mode) anyerror!void {
        const b = try c.peek();
        if (T == Text) {
            if (mode == .direct) {
                dest.* = c.string(a.tail[a.written..]) catch |err| switch (err) {
                    error.WriteFailed => return error.DestinationFull,
                    else => return err,
                };
                a.written += dest.len;
                a.tr.writes += 1;
            } else dest.* = try a.bind(c);
            return;
        }
        switch (@typeInfo(T)) {
            .int, .float => {
                a.tr.numbers += 1;
                dest.* = try c.number(T);
            },
            .bool => {
                const start = c.at;
                try c.scalar();
                const raw = c.input[start..c.at];
                dest.* = if (eq(u8, raw, "true")) true else if (eq(u8, raw, "false")) false else return error.BadBool;
            },
            .optional => |o| {
                if (b == 'n') {
                    const start = c.at;
                    try c.scalar();
                    if (!eq(u8, c.input[start..c.at], "null")) return error.BadNull;
                    dest.* = null;
                } else {
                    dest.* = @as(o.child, undefined);
                    try a.fill(o.child, c, &dest.*.?, mode);
                }
            },
            .@"enum" => {
                var buf: [96]u8 = undefined;
                a.tr.enums += 1;
                dest.* = std.meta.stringToEnum(T, try c.string(&buf)) orelse return error.BadEnum;
            },
            inline .pointer, .array => |p| {
                try c.need('[');
                const variable = @typeInfo(T) == .pointer;
                const rows = if (variable) try a.claim(p.child, try a.work.take()) else dest;
                if (!variable and mode == .count_all and try a.work.take() != rows.len) return error.Arity;
                for (rows, 0..) |*item, i| {
                    if (i != 0) try c.need(',');
                    errdefer if (a.tr.last_index == null) {
                        a.tr.last_index = i;
                    };
                    try a.fill(p.child, c, item, mode);
                }
                try c.need(']');
                if (variable) dest.* = rows;
            },
            .@"struct" => try a.record(T, void, c, dest, mode, 0),
            .@"union" => |u| {
                const k = try a.work.take();
                const method = comptime route(T);
                const next = if (method == .copy_strings or method == .skip_strings) Mode.count_all else Mode.replay;
                inline for (u.field_names, u.field_types, 0..) |name, P, i| {
                    if (k == i) {
                        dest.* = @unionInit(T, name, undefined);
                        return a.record(P, T, c, &@field(dest.*, name), next, k);
                    }
                }
                return error.BadOrdinal;
            },
            else => unreachable,
        }
    }

    fn record(a: *Call, comptime P: type, comptime U: type, c: *Cursor, dest: *P, comptime mode: Mode, k: usize) anyerror!void {
        const s = @typeInfo(P).@"struct";
        var seen: [s.field_names.len]bool = @splat(false);
        var tagged = false;
        try c.need('{');
        var first = true;
        loop: while (try c.more('}', first)) : (first = false) {
            var buf: [96]u8 = undefined;
            const key = try c.key(&buf);
            if (U != void and eq(u8, key, "type")) {
                if (tagged) return error.Duplicate;
                if (k != try tag(U, c)) return error.TagMismatch;
                tagged = true;
                continue;
            }
            inline for (s.field_names, s.field_types, 0..) |name, Field, i| {
                if (eq(u8, key, name)) {
                    if (seen[i]) return error.Duplicate;
                    seen[i] = true;
                    errdefer if (a.tr.bad_field == null) {
                        a.tr.bad_field = name;
                    };
                    try a.fill(Field, c, &@field(dest.*, name), mode);
                    continue :loop;
                }
            }
            return error.UnknownField;
        }
        if (U != void and !tagged) return error.MissingTag;
        for (seen) |present| if (!present) return error.MissingField;
    }
};
