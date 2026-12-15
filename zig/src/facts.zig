//! Zig interns Shape(T) by the type and its declarations. A field's presence
//! belongs to the parent. Position offsets travel separately from code identity.
const std = @import("std");
const Str = []const u8;

pub const Mode = enum { place_now, size_and_fill, finish_locally };
pub const Kind = enum { boolean, integer, float, text, enumeration, optional, array, list, record, tagged };
pub const Count = struct {
    kind: enum { exact, maximum, unbounded } = .exact,
    n: usize = 0,

    fn plus(a: Count, b: Count) Count {
        if (a.kind == .unbounded or b.kind == .unbounded) return unlimited;
        const n = std.math.add(usize, a.n, b.n) catch return unlimited;
        return .{ .kind = if (a.kind == .exact and b.kind == .exact) .exact else .maximum, .n = n };
    }
    fn either(a: Count, b: Count) Count {
        if (a.kind == .unbounded or b.kind == .unbounded) return unlimited;
        if (a.n == b.n and a.kind == .exact and b.kind == .exact) return a;
        return .{ .kind = .maximum, .n = @max(a.n, b.n) };
    }
};
const unlimited: Count = .{ .kind = .unbounded };

fn reject(comptime path: Str, comptime message: Str) noreturn {
    @compileError("JSON " ++ path ++ ": " ++ message);
}

pub fn checkNames(comptime names: []const Str, comptime path: Str) void {
    for (names, 0..) |name, i| {
        if (!std.unicode.utf8ValidateSlice(name)) reject(path, "invalid wire name");
        for (names[0..i]) |prev| if (std.mem.eql(u8, name, prev)) reject(path ++ "." ++ name, "duplicate wire name");
    }
}

fn metadata(comptime T: type) if (@hasDecl(T, "json_schema")) @TypeOf(T.json_schema) else @TypeOf(.{}) {
    return if (@hasDecl(T, "json_schema")) T.json_schema else .{};
}

fn validString(comptime v: anytype, comptime path: Str) void {
    switch (@typeInfo(@TypeOf(v))) {
        .pointer => |p| switch (p.size) {
            .slice => if (p.child != u8) reject(path, "bad metadata"),
            .one => if (@typeInfo(p.child) != .array or @typeInfo(p.child).array.child != u8) reject(path, "bad metadata"),
            else => reject(path, "bad metadata"),
        },
        else => reject(path, "bad metadata"),
    }
    if (!std.unicode.utf8ValidateSlice(v)) reject(path, "bad metadata");
}

fn validateMetadata(comptime T: type, comptime path: Str) void {
    const m = metadata(T);
    if (@typeInfo(@TypeOf(m)) != .@"struct") reject(path, "bad metadata");
    for (@typeInfo(@TypeOf(m)).@"struct".field_names) |k| {
        const v = @field(m, k);
        if (std.mem.eql(u8, k, "description")) {
            validString(v, path);
        } else if (@typeInfo(T) == .@"union" and std.mem.eql(u8, k, "discriminator")) {
            validString(v, path);
        } else if (@typeInfo(T) == .@"struct" and std.mem.eql(u8, k, "require_nullable_fields")) {
            if (@TypeOf(v) != bool) reject(path, "bad metadata");
        } else if (@typeInfo(T) == .@"struct" and std.mem.eql(u8, k, "fields")) {
            if (@typeInfo(@TypeOf(v)) != .@"struct") reject(path, "bad metadata");
            for (@typeInfo(@TypeOf(v)).@"struct".field_names) |field| {
                const rule = @field(v, field);
                const at = path ++ "." ++ field;
                if (!@hasField(T, field) or @typeInfo(@TypeOf(rule)) != .@"struct") reject(at, "bad metadata");
                for (@typeInfo(@TypeOf(rule)).@"struct".field_names) |option| {
                    if (std.mem.eql(u8, option, "description")) {
                        validString(rule.description, at);
                    } else if (std.mem.eql(u8, option, "required")) {
                        if (@TypeOf(rule.required) != bool) reject(at, "bad metadata");
                        if (!rule.required and @typeInfo(@FieldType(T, field)) != .optional) reject(at, "omittable non-nullable field");
                    } else reject(at, "bad metadata");
                }
            }
        } else reject(path, "bad metadata");
    }
}

fn tagKey(comptime T: type) Str {
    const m = metadata(T);
    return if (@hasField(@TypeOf(m), "discriminator")) m.discriminator else "type";
}

pub fn validate(comptime T: type) void {
    comptime {
        @setEvalBranchQuota(10000000);
        _ = visit(T, "$", &.{}, &.{});
    }
}

// Walk each distinct description once, keeping the error path out of Shape's identity.
fn visit(comptime T: type, comptime path: Str, comptime active: []const type, comptime done: []const type) []const type {
    for (active) |A| if (T == A) reject(path, "cycle");
    for (done) |D| if (T == D) return done;
    const next = active ++ .{T};
    var seen = done;
    switch (@typeInfo(T)) {
        .bool => {},
        .int => |i| if (i.bits == 0 or i.bits > 64) reject(path, "integer width outside 1-64"),
        .float => if (T != f32 and T != f64) reject(path, "unsupported float"),
        .pointer => |p| {
            if (p.size != .slice) reject(path, "unsupported pointer");
            const generic = (p.attrs.@"addrspace" orelse .generic) == .generic;
            const natural = (p.attrs.@"align" orelse @alignOf(p.child)) == @alignOf(p.child);
            if (p.sentinel_ptr != null or p.attrs.@"volatile" or p.attrs.@"allowzero" or !generic or !natural) reject(path, "unsupported pointer");
            seen = visit(p.child, path ++ "[]", next, seen);
        },
        .array => |a| {
            if (a.sentinel_ptr != null) reject(path, "sentinel array");
            seen = visit(a.child, path ++ "[]", next, seen);
        },
        .optional => |o| {
            if (@typeInfo(o.child) == .optional) reject(path, "nested optional");
            seen = visit(o.child, path ++ "?", next, seen);
        },
        inline .@"struct", .@"union", .@"enum" => |c| {
            validateMetadata(T, path);
            var names: [c.field_names.len]Str = undefined;
            for (c.field_names, 0..) |name, i| names[i] = name;
            checkNames(&names, path);
            if (@typeInfo(T) == .@"enum") {
                if (c.mode != .exhaustive or names.len == 0) reject(path, "unsupported enum");
            } else {
                if (c.layout != .auto) reject(path, "unsupported layout");
                if (@typeInfo(T) == .@"union" and (c.tag_type == null or names.len == 0)) reject(path, "expected tagged union");
                if (@typeInfo(T) == .@"struct" and c.is_tuple and names.len != 0) reject(path, "unsupported tuple");
                for (c.field_names, c.field_types, c.field_attrs) |name, Child, attrs| {
                    const at = path ++ "." ++ name;
                    if (@typeInfo(T) == .@"union") {
                        if (@typeInfo(Child) != .@"struct") reject(at, "expected struct payload");
                        if (@hasField(Child, tagKey(T))) reject(at, "discriminator collision");
                    } else if (attrs.@"comptime") reject(at, "comptime field");
                    if ((attrs.@"align" orelse @alignOf(Child)) < @alignOf(Child)) reject(at, "underaligned field");
                    seen = visit(Child, at, next, seen);
                }
            }
        },
        else => reject(path, "unsupported type"),
    }
    return seen ++ .{T};
}

pub fn quoted(comptime s: Str) Str {
    comptime {
        @setEvalBranchQuota(1000 + 10 * s.len);
        const hex = "0123456789abcdef";
        var buf: [2 + 6 * s.len]u8 = undefined;
        var n: usize = 1;
        buf[0] = '"';
        for (s) |b| {
            const bytes: Str = switch (b) {
                '"', '\\' => &.{ '\\', b },
                0...31 => &.{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 15] },
                else => &.{b},
            };
            @memcpy(buf[n..][0..bytes.len], bytes);
            n += bytes.len;
        }
        buf[n] = '"';
        const result = buf[0 .. n + 1].*;
        return &result;
    }
}

const Field = struct {
    name: [:0]const u8,
    T: type,
    required: bool,
    description: ?Str,
    token: Str,
};

fn fieldsOf(comptime T: type) []const Field {
    @setEvalBranchQuota(1000000);
    const m = metadata(T);
    const c = switch (@typeInfo(T)) {
        .@"struct" => |s| s,
        .@"union" => |u| u,
        else => unreachable,
    };
    var fields: [c.field_names.len]Field = undefined;
    for (c.field_names, c.field_types, 0..) |name, Child, i| {
        const rule = if (@hasField(@TypeOf(m), "fields") and @hasField(@TypeOf(m.fields), name)) @field(m.fields, name) else .{};
        const all_required = !@hasField(@TypeOf(m), "require_nullable_fields") or m.require_nullable_fields;
        const required = if (@hasField(@TypeOf(rule), "required")) rule.required else @typeInfo(Child) != .optional or all_required;
        fields[i] = .{
            .name = name,
            .T = Child,
            .required = required,
            .description = if (@hasField(@TypeOf(rule), "description")) rule.description else null,
            .token = quoted(name) ++ ":",
        };
    }
    const frozen = fields;
    return &frozen;
}

const ClassCollector = struct {
    done: []const type = &.{},
    classes: []const type = &.{},

    fn contains(comptime list: []const type, comptime T: type) bool {
        for (list) |item| if (item == T) return true;
        return false;
    }

    fn addClass(comptime self: ClassCollector, comptime E: type) ClassCollector {
        if (contains(self.classes, E)) return self;
        return .{ .done = self.done, .classes = self.classes ++ .{E} };
    }

    fn walk(comptime self: ClassCollector, comptime T: type) ClassCollector {
        if (contains(self.done, T)) return self;
        var cur: ClassCollector = .{ .done = self.done ++ .{T}, .classes = self.classes };
        switch (@typeInfo(T)) {
            .pointer => |p| if (p.child != u8) {
                cur = cur.addClass(p.child);
                cur = cur.walk(p.child);
            },
            .array => |a| if (a.len != 0) {
                cur = cur.walk(a.child);
            },
            .optional => |o| cur = cur.walk(o.child),
            inline .@"struct", .@"union" => |c| {
                for (c.field_types) |Child| cur = cur.walk(Child);
            },
            else => {},
        }
        return cur;
    }
};

pub fn Shape(comptime T: type) type {
    return struct {
        const info = @typeInfo(T);
        pub const kind: Kind = switch (info) {
            .bool => .boolean,
            .int => .integer,
            .float => .float,
            .optional => .optional,
            .array => .array,
            .pointer => |p| if (p.child == u8) .text else .list,
            .@"enum" => .enumeration,
            .@"struct" => .record,
            .@"union" => .tagged,
            else => unreachable,
        };
        pub const size = @sizeOf(T);
        pub const alignment = @alignOf(T);
        pub const child = switch (info) {
            inline .array, .pointer, .optional => |x| x.child,
            else => void,
        };
        pub const length = info.array.len;
        pub const fields = fieldsOf(T);
        pub const names = info.@"enum".field_names;
        pub const tag = tagKey(T);
        pub const Tag = info.@"union".tag_type.?;
        pub const description: ?Str = switch (kind) {
            .record, .tagged, .enumeration => if (@hasField(@TypeOf(metadata(T)), "description")) metadata(T).description else null,
            else => null,
        };
        pub const initial: Str = switch (kind) {
            .boolean => "tf",
            .integer, .float => "-0123456789",
            .text, .enumeration => "\"",
            .record, .tagged => "{",
            .list, .array => "[",
            .optional => "n" ++ Shape(child).initial,
        };
        pub const classes: []const type = blk: {
            @setEvalBranchQuota(10000000);
            break :blk (ClassCollector{}).walk(T).classes;
        };
        pub const depth: usize = switch (kind) {
            .list => 1 + Shape(child).depth,
            .array => if (length == 0) 1 else 1 + Shape(child).depth,
            .optional => Shape(child).depth,
            .record, .tagged => blk: {
                @setEvalBranchQuota(1000 + 10 * fields.len);
                var max: usize = 0;
                for (fields) |f| max = @max(max, Shape(f.T).depth);
                break :blk max + @as(usize, @intFromBool(kind == .record));
            },
            else => 0,
        };
        pub const strings: Count = switch (kind) {
            .text => .{ .n = 1 },
            .optional => Count.either(.{}, Shape(child).strings),
            .list => if (Shape(child).strings.n == 0 and Shape(child).strings.kind == .exact) .{} else unlimited,
            .array => blk: {
                const s = Shape(child).strings;
                if (length == 0) break :blk .{};
                if (s.kind == .unbounded) break :blk unlimited;
                const n = std.math.mul(usize, s.n, length) catch break :blk unlimited;
                break :blk .{ .kind = s.kind, .n = n };
            },
            .record, .tagged => blk: {
                @setEvalBranchQuota(1000 + 10 * fields.len);
                var total: Count = .{};
                for (fields, 0..) |f, i| {
                    const s = Shape(f.T).strings;
                    total = if (kind == .record) total.plus(s) else if (i == 0) s else total.either(s);
                }
                break :blk total;
            },
            else => .{},
        };
        pub const mode: Mode = if (classes.len != 0 or strings.kind == .unbounded or strings.n != 0) .size_and_fill else .place_now;
        pub const Mask = @Int(.unsigned, fields.len);
        pub const required: Mask = blk: {
            @setEvalBranchQuota(1000 + 10 * fields.len);
            var bits: Mask = 0;
            for (fields, 0..) |f, i| if (f.required) {
                bits |= @as(Mask, 1) << i;
            };
            break :blk bits;
        };
        pub fn variants(comptime key: Str) Mask {
            var bits: Mask = 0;
            inline for (fields, 0..) |f, i| if (@hasField(f.T, key)) {
                bits |= @as(Mask, 1) << i;
            };
            return bits;
        }
    };
}
