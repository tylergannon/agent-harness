const facts = @import("facts.zig");
const Shape = facts.Shape;
const d = @import("diag.zig");
const E = d.WireError;
const Cursor = @import("cursor.zig");
const number = @import("number.zig");
const key = @import("key.zig");

pub const Action = enum { decode, measure, construct, skip, capture };
fn ReadError(comptime a: Action) type {
    return if (a == .measure) d.MeasureError else d.WireError;
}
fn Target(comptime T: type, comptime a: Action) type {
    return if (a == .measure) void else *T;
}
fn put(comptime T: type, comptime a: Action, out: Target(T, a), v: T) void {
    if (a != .measure) out.* = v;
}
fn child(comptime T: type, comptime a: Action, c: *Cursor, state: anytype, out: Target(T, a), segment: d.Segment) ReadError(a)!void {
    var frame: d.Frame = undefined;
    c.push(&frame, segment);
    defer c.path = frame.parent;
    try read(T, a, c, state, out);
}
pub fn read(comptime T: type, comptime a: Action, c: *Cursor, state: anytype, out: Target(T, a)) ReadError(a)!void {
    const F = Shape(T);
    if (Cursor.Monitor.active) |trace| if (trace.choosing != 0) {
        trace.premature += 1;
    };
    if (a == .construct and F.mode == .place_now) {
        if (Cursor.Monitor.active) |trace| trace.direct += 1;
        return read(T, .decode, c, {}, out);
    }
    c.ws();
    switch (F.kind) {
        .boolean => {
            const b = c.peek() == 't';
            if (b) try c.literal("true") else try c.literal("false");
            put(T, a, out, b);
        },
        .integer => put(T, a, out, try number.integer(T, c)),
        .float => put(T, a, out, try number.float(T, c)),
        .enumeration => {
            inline for (F.names) |name| if (try key.match(c, name)) return put(T, a, out, @field(T, name));
            return c.fail(error.UnknownEnum, c.pos);
        },
        .optional => {
            if (c.peek() == 'n') {
                try c.literal("null");
                put(T, a, out, null);
            } else {
                // Optional slices encode absence in the pointer itself. Establish
                // a real non-null payload before taking its address.
                if (a != .measure) out.* = switch (Shape(F.child).kind) {
                    .text, .list => @as(F.child, &.{}),
                    else => @as(F.child, undefined),
                };
                try read(F.child, a, c, state, if (a == .measure) {} else &out.*.?);
            }
        },
        .array => {
            try c.need('[');
            var i: usize = 0;
            while (try c.more(i == 0, ']')) : (i += 1) {
                if (i == F.length) return c.fail(error.InvalidLength, c.pos);
                if (F.length != 0) try child(F.child, a, c, state, if (a == .measure) {} else &out[i], .{ .index = i });
            }
            if (i != F.length) return c.fail(error.InvalidLength, c.pos - 1);
        },
        .record => {
            try c.need('{');
            try record(T, a, c, state, out, null, false);
        },
        .text => if (a == .measure) try state.bytes(try @import("text.zig").measure(c)) else {
            out.* = try state.string(c);
        },
        .list => {
            try c.need('[');
            const start = if (a == .measure) {} else state.mark(F.child);
            var i: usize = 0;
            while (try c.more(i == 0, ']')) : (i += 1) {
                if (a == .measure) try state.add(F.child);
                try child(F.child, a, c, state, if (a == .measure) {} else state.claim(F.child), .{ .index = i });
            }
            if (a != .measure) out.* = state.bind(F.child, start);
        },
        .tagged => try tagged(T, a, c, state, out),
    }
}

pub fn record(comptime T: type, comptime a: Action, c: *Cursor, state: anytype, out: Target(T, a), comptime tag: ?[]const u8, first_tag: bool) ReadError(a)!void {
    const F = Shape(T);
    @setEvalBranchQuota(1000 + 32 * F.fields.len);
    var keys: key.Members(T, tag) = .{};
    if (tag != null and first_tag) try keys.mark(c, F.fields.len, c.pos);
    if (a != .measure) inline for (F.fields) |f| if (!f.required) {
        @field(out, f.name) = null;
    };
    while (try c.more(keys.seen == 0, '}')) {
        const id = try keys.next(c);
        if (tag != null and id == F.fields.len) {
            // Probe validated this exact token on the immutable input.
            try @import("text.zig").findEnd(c);
            continue;
        }
        inline for (F.fields, 0..) |f, i| {
            if (i == id) {
                try child(f.T, a, c, state, if (a == .measure) {} else &@field(out, f.name), .{ .field = f.name });
                break;
            }
        }
    }
    try keys.finish(c);
}

const Probe = struct { site: usize, end: usize };
pub fn probe(comptime U: type, source: Cursor) E!Probe {
    const F = Shape(U);
    var c = source;
    try c.need('{');
    var first = true;
    var site: ?usize = null;
    while (try c.more(first, '}')) {
        first = false;
        const at = c.pos;
        const is_tag = try @import("text.zig").matches(&c, F.tag);
        try key.colon(&c);
        if (is_tag) {
            if (site != null) return c.fail(error.DuplicateKey, at);
            site = c.pos;
        }
        try @import("skip.zig").value(F.depth - 1, &c);
    }
    return .{ .site = site orelse return c.fail(error.MissingKey, c.pos - 1), .end = c.pos };
}
pub fn select(comptime U: type, c: *Cursor) E!usize {
    var frame: d.Frame = undefined;
    c.push(&frame, .{ .field = Shape(U).tag });
    defer c.path = frame.parent;
    inline for (Shape(U).fields, 0..) |f, i| if (try key.match(c, f.name)) return i;
    return c.fail(error.UnknownTag, c.pos);
}
fn tagged(comptime U: type, comptime a: Action, c: *Cursor, state: anytype, out: Target(U, a)) ReadError(a)!void {
    const F = Shape(U);
    const open = c.pos;
    var reader: Cursor = undefined;
    var early: bool = undefined;
    const id = selection: {
        if (Cursor.Monitor.active) |trace| trace.choosing += 1;
        defer if (Cursor.Monitor.active) |trace| {
            trace.choosing -= 1;
        };
        var first = c.*;
        try first.need('{');
        first.ws();
        early = first.peek() == '"' and try key.match(&first, F.tag);
        if (early) {
            try key.colon(&first);
            const index = try select(U, &first);
            reader = first;
            break :selection index;
        } else {
            const span = try probe(U, c.*);
            var site = c.bounded(span.site, span.end);
            const index = try select(U, &site);
            reader = c.bounded(open, span.end);
            try reader.need('{');
            break :selection index;
        }
    };
    if (Cursor.Monitor.active) |trace| {
        trace.selections += 1;
    }
    inline for (F.fields, 0..) |f, i| {
        if (i == id) {
            if (a != .measure) out.* = @unionInit(U, f.name, undefined);
            try record(f.T, a, &reader, state, if (a == .measure) {} else &@field(out, f.name), F.tag, early);
            if (!early) try reader.finish();
            c.pos = reader.pos;
            return;
        }
    }
    unreachable;
}
