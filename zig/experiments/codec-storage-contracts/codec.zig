//! Storage proof for the required-field subset used by the shared fixtures.
const std = @import("std");
const ws = @import("workspace.zig");
const Bounds = ws.Bounds;
const Error = ws.Error;
const Text = []const u8;
const Scratch = union(enum) { auto, bounded, expandable, max_bytes: usize };

fn schema(comptime T: type) type {
    const rules = switch (@typeInfo(T)) {
        .@"struct", .@"union" => if (@hasDecl(T, "json_schema")) T.json_schema else .{},
        else => .{},
    };
    for (std.meta.fieldNames(@TypeOf(rules))) |name| {
        if (!std.mem.eql(u8, name, "scratch") and !std.mem.eql(u8, name, "fields"))
            @compileError("unsupported rule " ++ name);
    }
    if (@hasField(@TypeOf(rules), "fields")) {
        for (std.meta.fieldNames(@TypeOf(rules.fields))) |name| {
            if (@typeInfo(T) != .@"struct" or !@hasField(T, name))
                @compileError("unknown list field " ++ name);
            const F = @FieldType(T, name);
            const attr = @field(rules.fields, name);
            if (@typeInfo(F) != .pointer or F == Text or !@hasField(@TypeOf(attr), "max_items") or
                std.meta.fieldNames(@TypeOf(attr)).len != 1)
                @compileError("expected max_items on a list field " ++ name);
        }
    }
    return struct {
        const claim: Scratch = if (!@hasField(@TypeOf(rules), "scratch")) .auto else switch (@typeInfo(@TypeOf(rules.scratch))) {
            .@"struct" => if (std.meta.fieldNames(@TypeOf(rules.scratch)).len == 1)
                .{ .max_bytes = rules.scratch.max_bytes }
            else
                @compileError("expected a single max_bytes budget"),
            else => rules.scratch,
        };

        fn limit(comptime name: Text) ?usize {
            return if (@hasField(@TypeOf(rules), "fields") and @hasField(@TypeOf(rules.fields), name))
                @as(usize, @field(rules.fields, name).max_items)
            else
                null;
        }
    };
}

fn longest(comptime T: type) usize {
    var n: usize = 0;
    for (std.meta.fieldNames(T)) |key| n = @max(n, key.len);
    return n;
}

/// Checks run when Codec(T) is requested, even if decode is never called.
pub fn Codec(comptime T: type) type {
    const Rules = schema(T);
    const info = @typeInfo(T);
    const insists = Rules.claim == .bounded or Rules.claim == .max_bytes;
    const Impl = struct {
        pub const storage: Bounds = if (Rules.claim == .expandable) .unknown else describe();
        pub const Workspace = ws.Workspace(storage);

        // Only the enclosing field owns a max_items restriction. The
        // element's independent summary never contains that context.
        fn list(comptime limit: ?usize) Bounds {
            const E = info.pointer.child;
            if (T != []const E or @sizeOf(E) == 0 or @alignOf(E) > 8)
                @compileError("expected ordinary fixture slice");
            var b = Codec(E).storage.repeat(limit);
            b.min_cells = 0;
            b.alignments |= @alignOf(E);
            return b.withFact(limit orelse std.math.maxInt(usize));
        }

        fn describe() Bounds {
            if (T == Text) return .{};
            switch (info) {
                .bool, .int, .float => return .{},
                .@"enum" => return .{ .names = longest(T) },
                .optional => |o| return (Bounds{}).together(Codec(o.child).storage, true),
                .array => |a| return Codec(a.child).storage.repeat(a.len),
                .pointer => return list(null),
                .@"struct" => |s| {
                    var b = Bounds{ .names = longest(T) };
                    for (s.field_names, s.field_types) |name, F| {
                        // Direct recursion is visible locally. No unfolding.
                        const child = if (F == []const T) Bounds.unknown else if (Rules.limit(name)) |n|
                            Codec(F).list(n)
                        else
                            Codec(F).storage;
                        if (insists and !child.fixed())
                            @compileError(@typeName(T) ++ "." ++ name ++ " requires expandable scratch under a bounded claim");
                        b = b.together(child, false);
                    }
                    return b;
                },
                .@"union" => |u| {
                    var arms = Codec(u.field_types[0]).storage;
                    for (u.field_types[1..]) |P| arms = arms.together(Codec(P).storage, true);
                    const own = Bounds{ .names = @max("type".len, longest(T)) };
                    return own.together(arms, false).withFact(u.field_names.len - 1);
                },
                else => @compileError("outside the proof: " ++ @typeName(T)),
            }
        }

        /// The caller keeps the result allocator alive. Scratch is exclusive
        /// for this call and may be reused immediately after success or error.
        pub fn decode(w: *Workspace, input: Text, result: std.mem.Allocator) Error!T {
            w.reset();
            errdefer w.reset();
            if (w.trace) |trace| trace.* = .{};
            try pass(w, input, null);
            try w.layout.allocate(result);
            var value: T = undefined;
            try pass(w, input, &value);
            if (w.pos != w.used) return error.Inconsistent;
            try w.layout.finish();
            return value;
        }

        fn pass(w: *Workspace, input: Text, out: ?*T) Error!void {
            try w.start(input);
            defer w.scanner.deinit();
            try visit(w, out, null);
            if (try w.scanner.next() != .end_of_document) return error.Unexpected;
        }

        // The visitor specializes on the concrete caller's workspace.
        // A null destination measures. A supplied destination constructs.
        fn visit(w: anytype, out: ?*T, comptime limit: ?usize) Error!void {
            if (w.busy) return error.BufferBusy;
            if (T == Text) {
                if (out) |d| {
                    const text = w.layout.text;
                    const n = try w.string(text);
                    d.* = text[0..n];
                    w.layout.text = text[n..];
                } else {
                    w.layout.text_bytes = try std.math.add(usize, w.layout.text_bytes, try w.string(null));
                }
                return;
            }
            switch (info) {
                .bool => {
                    const tok = try w.scanner.next();
                    if (tok != .true and tok != .false) return error.Unexpected;
                    if (out) |d| d.* = tok == .true;
                },
                .int, .float => {
                    const tok = try w.scanner.next();
                    if (tok != .number) return error.Unexpected;
                    if (out) |d| {
                        if (info == .int) {
                            d.* = std.fmt.parseInt(T, tok.number, 10) catch return error.Range;
                        } else {
                            d.* = std.fmt.parseFloat(T, tok.number) catch return error.Range;
                            if (!std.math.isFinite(d.*)) return error.Range;
                        }
                    }
                },
                .@"enum" => {
                    const name = try match(w, true, null);
                    inline for (info.@"enum".field_names, 0..) |key, i| {
                        if (name.index == i) {
                            if (out) |d| d.* = @field(T, key);
                        }
                    }
                },
                .optional => |o| {
                    if (try w.scanner.peekNextTokenType() == .null) {
                        _ = try w.scanner.next();
                        if (out) |d| d.* = null;
                    } else {
                        // A slice's pointer can represent null. Install only
                        // a fully initialized payload in an optional.
                        var value: o.child = undefined;
                        try Codec(o.child).visit(w, if (out != null) &value else null, null);
                        if (out) |d| d.* = value;
                    }
                },
                .array => |a| {
                    try w.enter(.array_begin);
                    for (0..a.len) |i| try Codec(a.child).visit(w, if (out) |d| &d.*[i] else null, null);
                    if (try w.scanner.next() != .array_end) return error.Unexpected;
                },
                .pointer => |p| {
                    try w.enter(.array_begin);
                    const slot = if (out == null) try w.open() else 0;
                    const rows = if (out != null) try w.layout.claim(p.child, try w.read()) else null;
                    var i: usize = 0;
                    while (try w.scanner.peekNextTokenType() != .array_end) : (i += 1) {
                        if (limit) |n| if (i >= n) {
                            if (w.trace) |trace| {
                                trace.item_offset = w.scanner.cursor;
                                trace.item_index = i;
                            }
                            return error.ItemLimit;
                        };
                        if (rows) |r| if (i >= r.len) return error.Inconsistent;
                        try Codec(p.child).visit(w, if (rows) |r| &r[i] else null, null);
                    }
                    _ = try w.scanner.next();
                    if (out) |d| {
                        if (rows.?.len != i) return error.Inconsistent;
                        d.* = rows.?;
                    } else {
                        try w.patch(slot, i);
                        try w.layout.count(p.child, i);
                    }
                },
                .@"struct" => {
                    try w.enter(.object_begin);
                    var seen: u64 = 0;
                    while (try w.scanner.peekNextTokenType() != .object_end) {
                        const key = try match(w, false, null);
                        try field(w, out, &seen, key.index);
                    }
                    _ = try w.scanner.next();
                    try complete(seen);
                },
                .@"union" => try tagged(w, out),
                else => @compileError("unsupported fixture"),
            }
        }

        fn index(name: Text) ?usize {
            inline for (comptime std.meta.fieldNames(T), 0..) |key, i| {
                if (std.mem.eql(u8, name, key)) return i;
            }
            return null;
        }

        fn field(w: anytype, out: ?*T, seen: *u64, i: usize) Error!void {
            const s = info.@"struct";
            if (s.field_names.len > 64) @compileError("fixture mask supports at most 64 fields");
            inline for (s.field_names, s.field_types, 0..) |key, F, k| {
                if (i == k) {
                    const bit = @as(u64, 1) << @intCast(k);
                    if (seen.* & bit != 0) return error.Duplicate;
                    seen.* |= bit;
                    return Codec(F).visit(w, if (out) |d| &@field(d.*, key) else null, Rules.limit(key));
                }
            }
            unreachable;
        }

        fn complete(seen: u64) Error!void {
            if (@popCount(seen) != info.@"struct".field_names.len) return error.Missing;
        }

        const Match = struct { index: usize = 0, arm: ?usize = null, discriminator: bool = false };

        // Only indices leave this function. A key can be overwritten by its
        // own tag, enum value or first child before any other key is read.
        fn match(w: anytype, comptime value: bool, selected: ?usize) Error!Match {
            const n = comptime if (info == .@"union" and !value) blk: {
                var size: usize = "type".len;
                for (info.@"union".field_types) |P| size = @max(size, Codec(P).key_bytes);
                break :blk size;
            } else longest(T);
            const buf = try w.borrow(n);
            defer w.release(buf);
            const name = buf[0..try w.string(buf)];
            if (w.trace) |t| t.longest = @max(t.longest, name.len);
            if (info != .@"union" or value) return .{ .index = index(name) orelse return error.Unknown };
            if (std.mem.eql(u8, name, "type")) return .{ .discriminator = true };
            var found: ?Match = null;
            inline for (info.@"union".field_types, 0..) |P, k| {
                if (Codec(P).index(name)) |i| {
                    if (selected == k) return .{ .index = i, .arm = k };
                    if (selected == null and found != null) return error.TagRequired;
                    found = .{ .index = i, .arm = k };
                }
            }
            return found orelse error.Unknown;
        }

        const key_bytes = longest(T);

        fn tagged(w: anytype, out: ?*T) Error!void {
            try w.enter(.object_begin);
            const slot = if (out == null) try w.open() else 0;
            var choice: ?usize = if (out != null) try w.read() else null;
            var seen: u64 = 0;
            var has_tag = false;
            if (out) |d| {
                inline for (info.@"union".field_names, 0..) |name, i| {
                    if (choice == i) d.* = @unionInit(T, name, undefined);
                }
            }
            while (try w.scanner.peekNextTokenType() != .object_end) {
                const key = try match(w, false, choice);
                if (key.discriminator) {
                    if (has_tag) return error.Duplicate;
                    const k = (try match(w, true, null)).index;
                    if (choice != null and choice != k) return error.WrongTag;
                    choice = k;
                    has_tag = true;
                } else {
                    if (choice != null and choice != key.arm) return error.WrongTag;
                    choice = key.arm;
                    inline for (info.@"union".field_names, info.@"union".field_types, 0..) |name, P, k| {
                        if (choice == k) try Codec(P).field(w, if (out) |d| &@field(d.*, name) else null, &seen, key.index);
                    }
                }
            }
            _ = try w.scanner.next();
            if (!has_tag) return error.Missing;
            inline for (info.@"union".field_types, 0..) |P, k| {
                if (choice == k) try Codec(P).complete(seen);
            }
            if (out == null) try w.patch(slot, choice.?);
        }
    };
    if (insists) {
        if (!Impl.Workspace.bounded) @compileError(@typeName(T) ++ " requires bounded scratch but needs expandable storage");
        if (Rules.claim == .max_bytes and @sizeOf(Impl.Workspace) > Rules.claim.max_bytes)
            @compileError(std.fmt.comptimePrint("{s} needs {d} scratch bytes, budget is {d}", .{
                @typeName(T), @sizeOf(Impl.Workspace), Rules.claim.max_bytes,
            }));
    }
    return Impl;
}
