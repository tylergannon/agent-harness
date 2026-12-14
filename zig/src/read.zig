const std = @import("std");
const shape = @import("shape.zig");
const json = std.json;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const DiagnosticSegment = union(enum) { field: Text, index: usize };

/// Only schema names, array indices and byte positions. No input or arena borrows.
/// Path storage is sized at comptime from `T`.
pub fn Diagnostic(comptime T: type) type {
    const cap = comptime shape.maxDepth(T);
    return struct {
        pub const Segment = DiagnosticSegment;
        byte_offset: ?usize = null,
        segments: [cap]Segment = undefined,
        start: usize = cap,

        pub fn path(self: *const @This()) []const Segment {
            return self.segments[self.start..];
        }

        // A single segment per JSON container, collected as the failure unwinds.
        fn prepend(self: *@This(), segment: Segment) void {
            if (self.start == 0) return;
            self.start -= 1;
            self.segments[self.start] = segment;
        }
    };
}

pub fn release(comptime T: type, a: Allocator, v: T) void {
    if (T == Text) return a.free(v);
    switch (@typeInfo(T)) {
        .optional => |o| if (v) |x| release(o.child, a, x),
        .pointer => |p| {
            for (v) |x| release(p.child, a, x);
            a.free(v);
        },
        .@"union" => switch (v) {
            inline else => |x| release(@TypeOf(x), a, x),
        },
        .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| release(F, a, @field(v, name)),
        else => {},
    }
}

const Scanner = json.Scanner;
const eq = std.mem.eql;
pub const Path = enum { direct, scanned };

/// Compact `u32` metadata applies up to `maxInt(u32)` input bytes.
/// Oversized inputs route through `direct` before narrowing or allocation.
pub const compact_max_input_len: u64 = std.math.maxInt(u32);

pub fn selectPath(requested: Path, input_len: u64) Path {
    return if (requested == .scanned and input_len > compact_max_input_len) .direct else requested;
}

pub fn checkedOffset(cursor: u64) error{Overflow}!u32 {
    return std.math.cast(u32, cursor) orelse error.Overflow;
}

pub fn checkedIncrement(count: u32) error{Overflow}!u32 {
    return std.math.add(u32, count, 1) catch error.Overflow;
}
pub const Stats = struct {
    scan_bytes: usize = 0,
    lookahead_bytes: usize = 0,
    array_records: usize = 0,
    object_records: usize = 0,
    metadata_bytes: usize = 0,
};
pub const Info = struct {
    has_lists: bool = false,
    names: []const Text = &.{},
    fn merge(comptime a: Info, comptime b: Info) Info {
        var c = a;
        c.has_lists = a.has_lists or b.has_lists;
        outer: for (b.names) |s| {
            for (c.names) |n| if (eq(u8, s, n)) continue :outer;
            c.names = c.names ++ [_]Text{s};
        }
        return c;
    }
    fn slot(comptime self: Info, comptime name: Text) usize {
        for (self.names, 0..) |n, i| if (eq(u8, n, name)) return i;
        unreachable;
    }
    /// Payload bytes for the scanned records, excluding list capacity,
    /// scanner state, temporary keys, and allocator overhead. Counts refer
    /// to actual JSON containers, not the number of types in the schema.
    pub fn metadataBytes(comptime self: Info, arrays: usize, objects: usize) error{Overflow}!usize {
        const tag_slots = try std.math.mul(usize, objects, self.names.len);
        const total = try std.math.add(usize, tag_slots, if (self.has_lists) arrays else 0);
        return std.math.mul(usize, total, @sizeOf(u32));
    }
};
pub fn inspect(comptime T: type) Info {
    @setEvalBranchQuota(500000);
    if (T == Text) return .{};
    var v: Info = .{};
    switch (@typeInfo(T)) {
        .optional => |o| return inspect(o.child),
        .pointer => |p| {
            v = inspect(p.child);
            v.has_lists = true;
        },
        .@"struct" => |s| for (s.field_types) |F| {
            v = v.merge(inspect(F));
        },
        .@"union" => |u| {
            v.names = &.{shape.discriminator(T)};
            for (u.field_types) |F| {
                v = v.merge(inspect(F));
            }
        },
        else => {},
    }
    return v;
}
const Key = struct {
    bytes: Text,
    owned: bool,
    fn get(s: *Scanner, a: Allocator) !Key {
        if (try s.peekNextTokenType() != .string) return error.WrongType;
        return switch (try s.nextAllocMax(a, .alloc_if_needed, s.input.len)) {
            .string => |b| .{ .bytes = b, .owned = false },
            .allocated_string => |b| .{ .bytes = b, .owned = true },
            else => error.WrongType,
        };
    }
    fn drop(k: Key, a: Allocator) void {
        if (k.owned) a.free(k.bytes);
    }
};

// One count per list and one offset per distinct possible tag key per object.
// Object records are reserved when the object opens, populated when a key
// appears. A parent tag may therefore follow every one of its descendants.
fn Plan(comptime info: Info, comptime max_depth: usize) type {
    const Offsets = [info.names.len]u32;
    return struct {
        const Self = @This();
        arrays: std.ArrayList(u32) = .empty,
        tags: std.ArrayList(Offsets) = .empty,
        fn deinit(p: *Self, a: Allocator) void {
            p.arrays.deinit(a);
            if (info.names.len != 0) p.tags.deinit(a);
        }
        fn visit(p: *Self, s: *Scanner, a: Allocator) anyerror!void {
            const t = try s.next();
            if (s.stackHeight() > max_depth) return error.TooDeep;
            switch (t) {
                .array_begin => {
                    const idx = p.arrays.items.len;
                    if (info.has_lists) try p.arrays.append(a, 0);
                    while (try s.peekNextTokenType() != .array_end) {
                        try p.visit(s, a);
                        if (info.has_lists) {
                            p.arrays.items[idx] = try checkedIncrement(p.arrays.items[idx]);
                        }
                    }
                    if (try s.next() != .array_end) return error.SyntaxError;
                },
                .object_begin => {
                    const idx = p.tags.items.len;
                    if (info.names.len != 0) try p.tags.append(a, @splat(0));
                    while (try s.peekNextTokenType() != .object_end) {
                        if (try s.peekNextTokenType() != .string) return error.SyntaxError;
                        if (info.names.len == 0) {
                            try s.skipValue();
                        } else {
                            const key = try Key.get(s, a);
                            defer key.drop(a);
                            _ = try s.peekNextTokenType();
                            inline for (info.names, 0..) |name, i| {
                                if (eq(u8, name, key.bytes) and p.tags.items[idx][i] == 0)
                                    p.tags.items[idx][i] = try checkedOffset(s.cursor);
                            }
                        }
                        try p.visit(s, a);
                    }
                    if (try s.next() != .object_end) return error.SyntaxError;
                },
                .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => {
                    while (true) switch (try s.next()) {
                        .string => break,
                        .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => continue,
                        else => return error.SyntaxError,
                    };
                },
                .string, .number, .true, .false, .null => {},
                else => return error.SyntaxError,
            }
        }
    };
}

fn Engine(comptime Root: type, comptime info: Info, comptime mode: Path, comptime max_depth: usize) type {
    return struct {
        const Self = @This();
        s: Scanner,
        a: Allocator,
        tmp: Allocator,
        diag: ?*Diagnostic(Root),
        stats: ?*Stats,
        plan: Plan(info, max_depth) = .{},
        arr: usize = 0,
        obj: usize = 0,
        fn next(self: *Self) !json.Token {
            const t = try self.s.next();
            if (mode != .scanned and self.s.stackHeight() > max_depth) return error.TooDeep;
            return t;
        }
        fn objectIndex(self: *Self) usize {
            if (mode == .scanned and info.names.len != 0) {
                self.obj += 1;
                return self.obj - 1;
            }
            return 0;
        }
        fn tag(comptime U: type, s: *Scanner, a: Allocator) !std.meta.FieldEnum(U) {
            const k = try Key.get(s, a);
            defer k.drop(a);
            return std.meta.stringToEnum(std.meta.FieldEnum(U), k.bytes) orelse error.UnknownTag;
        }
        fn look(self: *Self, comptime U: type, start: usize, idx: usize) !std.meta.FieldEnum(U) {
            const name = comptime shape.discriminator(U);
            const pos = if (mode == .scanned) self.plan.tags.items[idx][comptime info.slot(name)] else start;
            if (mode == .scanned and pos == 0) return error.MissingTag;
            var probe = Scanner.initCompleteInput(self.tmp, self.s.input[pos..]);
            defer probe.deinit();
            defer if (self.stats) |st| {
                st.lookahead_bytes += probe.cursor;
            };
            if (mode == .scanned) return tag(U, &probe, self.tmp);
            _ = try probe.next();
            while (try probe.peekNextTokenType() != .object_end) {
                const k = try Key.get(&probe, self.tmp);
                const found = eq(u8, k.bytes, name);
                k.drop(self.tmp);
                if (found) return tag(U, &probe, self.tmp);
                // Advance one sibling while enforcing the original nesting limit.
                while (true) {
                    switch (try probe.next()) {
                        .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4, .partial_number => continue,
                        .end_of_document, .array_end, .object_end => if (probe.stackHeight() < 1) return error.SyntaxError,
                        else => {},
                    }
                    if (probe.stackHeight() - 1 + self.s.stackHeight() > max_depth) return error.TooDeep;
                    if (probe.stackHeight() == 1) break;
                }
            }
            return error.MissingTag;
        }
        fn unionValue(self: *Self, comptime U: type) !U {
            if (try self.s.peekNextTokenType() != .object_begin) return error.WrongType;
            const start = self.s.cursor;
            _ = try self.next();
            const idx = self.objectIndex();
            if (try self.s.peekNextTokenType() == .object_end) return error.MissingTag;
            const first = try Key.get(&self.s, self.tmp);
            defer first.drop(self.tmp);
            const name = comptime shape.discriminator(U);
            const early = eq(u8, first.bytes, name);
            const which = if (early) blk: {
                const v = try tag(U, &self.s, self.tmp);
                break :blk v;
            } else try self.look(U, start, idx);
            switch (which) {
                inline else => |id| {
                    const field = @tagName(id);
                    return @unionInit(U, field, try self.fields(@FieldType(U, field), name, if (early) null else first.bytes));
                },
            }
        }
        // Unknown fields always fail. Keep missing-field priority and keep
        // preorder record cursors aligned when skipping an unknown subtree.
        fn skipUnknown(self: *Self) !void {
            const level = self.s.stackHeight();
            while (true) {
                const tok = try self.next();
                switch (tok) {
                    .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4, .partial_number => continue,
                    .object_begin => _ = self.objectIndex(),
                    .array_begin => if (mode == .scanned) {
                        self.arr += 1;
                    },
                    .end_of_document => return error.SyntaxError,
                    else => {},
                }
                if (self.s.stackHeight() == level) return;
                if (self.s.stackHeight() < level) return error.SyntaxError;
            }
        }
        fn fields(self: *Self, comptime T: type, comptime tagname: ?Text, pending: ?Text) !T {
            const si = @typeInfo(T).@"struct";
            var seen: std.StaticBitSet(si.field_names.len) = .empty;
            var out: T = undefined;
            errdefer inline for (si.field_names, si.field_types, 0..) |name, F, i| {
                if (seen.isSet(i)) release(F, self.a, @field(out, name));
            };
            var first = pending;
            var unknown = false;
            var got_tag = pending == null;
            while (true) {
                const key = if (first) |bytes| Key{ .bytes = bytes, .owned = false } else blk: {
                    if (try self.s.peekNextTokenType() == .object_end) {
                        _ = try self.next();
                        break;
                    }
                    break :blk try Key.get(&self.s, self.tmp);
                };
                first = null;
                defer key.drop(self.tmp);
                if (tagname) |name| {
                    if (eq(u8, name, key.bytes)) {
                        if (got_tag) return error.DuplicateField;
                        got_tag = true;
                        if (try self.s.peekNextTokenType() != .string) return error.WrongType;
                        try self.s.skipValue();
                        continue;
                    }
                }
                if (si.field_names.len == 0) return error.UnknownField;
                const id = std.meta.stringToEnum(std.meta.FieldEnum(T), key.bytes) orelse {
                    unknown = true;
                    try self.skipUnknown();
                    continue;
                };
                const i = @backingInt(id);
                if (seen.isSet(i)) return error.DuplicateField;
                switch (id) {
                    inline else => |f| {
                        const name = @tagName(f);
                        errdefer if (self.diag) |d| d.prepend(.{ .field = name });
                        @field(out, name) = try self.read(@FieldType(T, name));
                    },
                }
                seen.set(i);
            }
            if (tagname != null and !got_tag) return error.MissingTag;
            inline for (si.field_names, 0..) |name, i| {
                if (!seen.isSet(i)) {
                    if (comptime shape.field(T, name).required) {
                        if (self.diag) |d| d.prepend(.{ .field = name });
                        return error.MissingField;
                    } else @field(out, name) = null;
                }
            }
            if (unknown) return error.UnknownField;
            return out;
        }
        fn list(self: *Self, comptime E: type) ![]const E {
            if (try self.next() != .array_begin) return error.WrongType;
            var values: std.ArrayList(E) = .empty;
            errdefer {
                for (values.items) |v| release(E, self.a, v);
                values.deinit(self.a);
            }
            if (mode == .scanned) {
                const n = self.plan.arrays.items[self.arr];
                self.arr += 1;
                values = try .initCapacity(self.a, n);
            }
            while (try self.s.peekNextTokenType() != .array_end) {
                errdefer if (self.diag) |d| d.prepend(.{ .index = values.items.len });
                if (mode != .scanned) try values.ensureUnusedCapacity(self.a, 1);
                values.appendAssumeCapacity(try self.read(E));
            }
            _ = try self.next();
            return values.toOwnedSlice(self.a);
        }
        fn read(self: *Self, comptime T: type) anyerror!T {
            if (T == Text) {
                if (try self.s.peekNextTokenType() != .string) return error.WrongType;
                return switch (try self.s.nextAllocMax(self.a, .alloc_if_needed, self.s.input.len)) {
                    .string => |b| try self.a.dupe(u8, b),
                    .allocated_string => |b| b,
                    else => error.WrongType,
                };
            }
            switch (@typeInfo(T)) {
                .bool => return switch (try self.next()) {
                    .true => true,
                    .false => false,
                    else => error.WrongType,
                },
                .int, .float => {
                    const t = try self.next();
                    if (t != .number) return error.WrongType;
                    const b = t.number;
                    if (@typeInfo(T) == .float) {
                        const v = try std.fmt.parseFloat(T, b);
                        if (!std.math.isFinite(v)) return error.Overflow;
                        return v;
                    }
                    if (std.mem.findAny(u8, b, ".eE") != null) return error.ExpectedInteger;
                    if (@typeInfo(T).int.signedness == .unsigned and b[0] == '-') return if (eq(u8, b, "-0")) 0 else error.Overflow;
                    return std.fmt.parseInt(T, b, 10);
                },
                .@"enum" => {
                    const k = try Key.get(&self.s, self.tmp);
                    defer k.drop(self.tmp);
                    return std.meta.stringToEnum(T, k.bytes) orelse error.UnknownTag;
                },
                .optional => |o| {
                    if (try self.s.peekNextTokenType() == .null) {
                        _ = try self.next();
                        return null;
                    }
                    return try self.read(o.child);
                },
                .pointer => |p| return self.list(p.child),
                .@"struct" => {
                    if (try self.next() != .object_begin) return error.WrongType;
                    _ = self.objectIndex();
                    return self.fields(T, null, null);
                },
                .@"union" => return self.unionValue(T),
                else => unreachable,
            }
        }
    };
}
pub fn run(comptime T: type, comptime path: Path, result: Allocator, scratch: Allocator, input: Text, diag: ?*Diagnostic(T), stats: ?*Stats) !T {
    @setEvalBranchQuota(1_000_000);
    comptime _ = shape.check(T, @typeName(T), &.{});
    if (path == .scanned and selectPath(path, input.len) == .direct) {
        return run(T, .direct, result, scratch, input, diag, stats);
    }
    const max_depth = comptime shape.maxDepth(T);
    if (diag) |d| d.* = .{};
    if (stats) |st| st.* = .{};
    const info = comptime inspect(T);
    var e = Engine(T, info, path, max_depth){ .s = Scanner.initCompleteInput(scratch, input), .a = result, .tmp = scratch, .diag = diag, .stats = stats };
    defer e.s.deinit();
    defer if (path == .scanned) e.plan.deinit(scratch);
    errdefer if (diag) |d| {
        if (d.byte_offset == null) d.byte_offset = e.s.cursor;
    };
    if (path == .scanned) {
        var pass = Scanner.initCompleteInput(scratch, input);
        defer pass.deinit();
        errdefer if (diag) |d| {
            d.byte_offset = pass.cursor;
        };
        try e.plan.visit(&pass, scratch);
        if (try pass.next() != .end_of_document) return error.SyntaxError;
        if (stats) |st| st.* = .{ .scan_bytes = pass.cursor, .array_records = e.plan.arrays.items.len, .object_records = e.plan.tags.items.len, .metadata_bytes = try info.metadataBytes(e.plan.arrays.items.len, e.plan.tags.items.len) };
    }
    const out = e.read(T) catch |err| {
        // Preserve syntax and limit precedence on early type rejection.
        // Never perform another allocation after an OOM.
        if (path != .scanned and err != error.OutOfMemory and err != error.SyntaxError and err != error.TooDeep) {
            var pass = Scanner.initCompleteInput(scratch, input);
            defer pass.deinit();
            var check: Plan(.{}, max_depth) = .{};
            errdefer if (diag) |d| {
                d.byte_offset = pass.cursor;
            };
            try check.visit(&pass, scratch);
            if (try pass.next() != .end_of_document) return error.SyntaxError;
        }
        return err;
    };
    errdefer release(T, result, out);
    if (try e.s.next() != .end_of_document) return error.SyntaxError;
    return out;
}
pub fn decode(comptime T: type, result: Allocator, scratch: Allocator, input: Text, diag: ?*Diagnostic(T)) !T {
    return run(T, .direct, result, scratch, input, diag, null);
}
