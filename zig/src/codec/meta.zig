const std = @import("std");
const math = std.math;
const layout = @import("layout.zig");

pub const SchemaOptions = struct { emit_max_items: bool = false };
pub const ScratchClaim = union(enum) { auto, bounded, expandable, max_bytes: usize };

pub const Bounds = struct {
    cells: ?usize = 0,
    largest_value: usize = 0,
    pub const unbounded: Bounds = .{ .cells = null, .largest_value = math.maxInt(usize) };

    pub fn Cell(comptime self: Bounds) type {
        if (self.largest_value <= 255) return u8;
        if (self.largest_value <= 65535) return u16;
        if (self.largest_value <= math.maxInt(u32)) return u32;
        return usize;
    }
    pub fn isBounded(comptime self: Bounds) bool {
        return self.cells != null and self.cells.? <= math.maxInt(usize) / @sizeOf(self.Cell());
    }
    pub fn seq(a: Bounds, b: Bounds) Bounds {
        return .{ .cells = if (a.cells != null and b.cells != null) math.add(usize, a.cells.?, b.cells.?) catch null else null, .largest_value = @max(a.largest_value, b.largest_value) };
    }
    pub fn alt(a: Bounds, b: Bounds) Bounds {
        return .{ .cells = if (a.cells != null and b.cells != null) @max(a.cells.?, b.cells.?) else null, .largest_value = @max(a.largest_value, b.largest_value) };
    }
    pub fn repeat(child: Bounds, n: ?usize) Bounds {
        if (n) |k| return if (k == 0) .{} else .{ .cells = if (child.cells) |c| math.mul(usize, k, c) catch null else null, .largest_value = child.largest_value };
        return .{ .cells = if (child.cells == 0) 0 else null, .largest_value = child.largest_value };
    }
    pub fn withFact(self: Bounds, max_val: usize) Bounds {
        return self.seq(.{ .cells = 1, .largest_value = max_val });
    }
};

pub const FieldMeta = struct { name: []const u8, description: ?[]const u8 = null, required: bool = true, max_items: ?usize = null };
pub const StructMeta = struct { description: ?[]const u8 = null, require_nullable_fields: bool = true, scratch: ScratchClaim = .auto, fields: []const FieldMeta };
pub const UnionMeta = struct { description: ?[]const u8 = null, discriminator: []const u8 = "type", scratch: ScratchClaim = .auto };
pub const EnumMeta = struct { description: ?[]const u8 = null, scratch: ScratchClaim = .auto };
pub const DefEntry = struct { Type: type, name: []const u8 };

pub const TypeInfo = struct {
    bounds: Bounds,
    Cell: type,
    max_name_bytes: usize,
    max_align: usize,
    active_buckets: u7,
    is_fixed_shape: bool,
    text_only_fields: ?usize,
    defs: []const DefEntry,

    pub fn defName(comptime self: TypeInfo, comptime T: type) ?[]const u8 {
        return comptime blk: {
            for (self.defs) |d| if (d.Type == T) break :blk d.name;
            break :blk null;
        };
    }
};

pub const max_text_only_fields: usize = 64;

pub fn isText(comptime T: type) bool {
    return T == []const u8 or T == []u8;
}

pub fn isMap(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__codec_map_marker");
}

pub fn isOptionalText(comptime T: type) bool {
    return @typeInfo(T) == .optional and isText(@typeInfo(T).optional.child);
}

/// True iff `T` is a leaf JSON value (no nested `{}` or `[]` frames needed on error path).
pub fn isLeaf(comptime T: type) bool {
    if (isText(T)) return true;
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => true,
        .optional => |o| isLeaf(o.child),
        else => false,
    };
}

/// Returns the number of retained text fields (1..=max_text_only_fields) if `T` is a struct
/// whose non-text fields are all fixed-shape (zero variable non-u8 lists, zero dynamic unions).
/// Enables the 1-pass exact-allocation text-only fast path.
pub fn textOnlyFieldCount(comptime T: type) ?usize {
    if (@typeInfo(T) != .@"struct" or isMap(T)) return null;
    const s = @typeInfo(T).@"struct";
    var text_count: usize = 0;
    for (s.field_types) |F| {
        if (isText(F) or isOptionalText(F)) {
            text_count += 1;
            if (text_count > max_text_only_fields) return null;
        } else if (!isFixedShape(F)) {
            return null;
        }
    }
    if (text_count == 0) return null;
    return text_count;
}

pub fn isFlatScalar(comptime E: type) bool {
    return switch (@typeInfo(E)) {
        .bool => true,
        .int => |i| i.bits >= 1 and i.bits <= 64,
        .float => |f| f.bits == 32 or f.bits == 64,
        else => false,
    };
}

pub fn isFixedShape(comptime T: type) bool {
    comptime {
        @setEvalBranchQuota(2_000_000);
        var done: []const type = &.{};
        return checkShape(T, true, &.{}, &done);
    }
}

/// True iff `E` is a struct that transitively contains no retained text, variable lists, or unions.
pub fn isFixedStructForSimd(comptime E: type) bool {
    if (@typeInfo(E) != .@"struct") return false;
    comptime {
        @setEvalBranchQuota(2_000_000);
        var done: []const type = &.{};
        return checkShape(E, false, &.{}, &done);
    }
}

fn checkShape(comptime T: type, comptime allow_unions: bool, comptime active: []const type, comptime done: *[]const type) bool {
    if (containsType(active, T)) return false;
    if (containsType(done.*, T)) return true;
    const next = active ++ &[_]type{T};
    const ok = switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => true,
        .pointer => false,
        .array => |a| if (a.len == 0) true else checkShape(a.child, allow_unions, next, done),
        .optional => |o| checkShape(o.child, allow_unions, next, done),
        .@"struct" => |s| blk: {
            if (isMap(T)) break :blk false;
            for (s.field_types) |F| if (!checkShape(F, allow_unions, next, done)) break :blk false;
            break :blk true;
        },
        .@"union" => |u| blk: {
            if (!allow_unions) break :blk false;
            for (u.field_types) |P| if (!checkShape(P, allow_unions, next, done)) break :blk false;
            break :blk true;
        },
        else => false,
    };
    if (ok) done.* = done.* ++ &[_]type{T};
    return ok;
}

pub fn fixedWorkspaceSize(comptime bounds: Bounds, comptime max_name_bytes: usize) usize {
    const C = bounds.Cell();
    return @sizeOf(struct { facts: [bounds.cells.?]C = undefined, names: [max_name_bytes]u8 = undefined });
}

fn fail(comptime path: []const u8, comptime msg: []const u8) noreturn {
    @compileError(path ++ ": " ++ msg);
}

fn expectUtf8(comptime val: anytype, comptime path: []const u8) []const u8 {
    const s: []const u8 = switch (@typeInfo(@TypeOf(val))) {
        .pointer => |p| if (p.size == .slice and p.child == u8) val else if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8) val[0..] else fail(path, "expected UTF-8 string"),
        else => fail(path, "expected UTF-8 string"),
    };
    if (!std.unicode.utf8ValidateSlice(s)) fail(path, "invalid UTF-8 string");
    return s;
}

fn parseUsize(comptime val: anytype, comptime path: []const u8) usize {
    if (@typeInfo(@TypeOf(val)) != .comptime_int and @typeInfo(@TypeOf(val)) != .int) fail(path, "expected integer");
    if (val < 0 or val > math.maxInt(usize)) fail(path, "integer out of usize range");
    return @intCast(val);
}

fn parseScratch(comptime val: anytype, comptime path: []const u8) ScratchClaim {
    if (@TypeOf(val) == ScratchClaim) return val;
    return switch (@typeInfo(@TypeOf(val))) {
        .enum_literal => blk: {
            const n = @tagName(val);
            if (std.mem.eql(u8, n, "auto")) break :blk .auto;
            if (std.mem.eql(u8, n, "bounded")) break :blk .bounded;
            if (std.mem.eql(u8, n, "expandable")) break :blk .expandable;
            fail(path, "unsupported scratch mode ." ++ n);
        },
        .@"struct" => |s| blk: {
            if (s.is_tuple or s.field_names.len != 1 or !std.mem.eql(u8, s.field_names[0], "max_bytes"))
                fail(path, "expected .{ .max_bytes = N }");
            break :blk .{ .max_bytes = parseUsize(val.max_bytes, path ++ ".max_bytes") };
        },
        else => fail(path, "invalid scratch specification"),
    };
}

fn requireStructVal(comptime T: type, comptime path: []const u8) void {
    if (@typeInfo(T) != .@"struct" or @typeInfo(T).@"struct".is_tuple) fail(path, "must be a struct");
}

pub fn structMeta(comptime T: type) StructMeta {
    return parseStructMeta(T, @typeName(T));
}

fn parseStructMeta(comptime T: type, comptime path: []const u8) StructMeta {
    const s = @typeInfo(T).@"struct";
    var description: ?[]const u8 = null;
    var require_nullable: bool = true;
    var scratch: ScratchClaim = .auto;
    if (@hasDecl(T, "json_schema")) {
        const rules = T.json_schema;
        requireStructVal(@TypeOf(rules), path ++ ".json_schema");
        for (@typeInfo(@TypeOf(rules)).@"struct".field_names) |k| {
            if (std.mem.eql(u8, k, "description")) {
                description = expectUtf8(rules.description, path ++ ".json_schema.description");
            } else if (std.mem.eql(u8, k, "require_nullable_fields")) {
                if (@TypeOf(rules.require_nullable_fields) != bool) fail(path ++ ".json_schema.require_nullable_fields", "must be bool");
                require_nullable = rules.require_nullable_fields;
            } else if (std.mem.eql(u8, k, "scratch")) {
                scratch = parseScratch(rules.scratch, path ++ ".json_schema.scratch");
            } else if (std.mem.eql(u8, k, "fields")) {
                requireStructVal(@TypeOf(rules.fields), path ++ ".json_schema.fields");
                for (@typeInfo(@TypeOf(rules.fields)).@"struct".field_names) |fnm| {
                    if (!@hasField(T, fnm)) fail(path ++ ".json_schema.fields." ++ fnm, "unknown struct field");
                }
            } else fail(path ++ ".json_schema." ++ k, "unsupported json_schema key on struct");
        }
    }
    var fields: [s.field_names.len]FieldMeta = undefined;
    for (s.field_names, s.field_types, 0..) |fname, F, i| {
        const is_opt = @typeInfo(F) == .optional;
        var fm: FieldMeta = .{ .name = fname, .required = if (is_opt) require_nullable else true };
        if (@hasDecl(T, "json_schema") and @hasField(@TypeOf(T.json_schema), "fields") and @hasField(@TypeOf(T.json_schema.fields), fname)) {
            const attr = @field(T.json_schema.fields, fname);
            const fpath = path ++ ".json_schema.fields." ++ fname;
            requireStructVal(@TypeOf(attr), fpath);
            for (@typeInfo(@TypeOf(attr)).@"struct".field_names) |ak| {
                if (std.mem.eql(u8, ak, "description")) {
                    fm.description = expectUtf8(attr.description, fpath ++ ".description");
                } else if (std.mem.eql(u8, ak, "required")) {
                    if (@TypeOf(attr.required) != bool) fail(fpath ++ ".required", "must be bool");
                    if (!is_opt) fail(fpath ++ ".required", "required is only valid on optional (?Child) fields");
                    fm.required = attr.required;
                } else if (std.mem.eql(u8, ak, "max_items")) {
                    const Inner = if (is_opt) @typeInfo(F).optional.child else F;
                    if (@typeInfo(Inner) != .pointer or @typeInfo(Inner).pointer.size != .slice or @typeInfo(Inner).pointer.child == u8)
                        fail(fpath ++ ".max_items", "max_items only valid on []E / ?[]E (E != u8)");
                    fm.max_items = parseUsize(attr.max_items, fpath ++ ".max_items");
                } else fail(fpath ++ "." ++ ak, "unsupported field json_schema key");
            }
        }
        fields[i] = fm;
    }
    const frozen = fields;
    return .{ .description = description, .require_nullable_fields = require_nullable, .scratch = scratch, .fields = &frozen };
}

pub fn unionMeta(comptime T: type) UnionMeta {
    return parseUnionMeta(T, @typeName(T));
}

fn parseUnionMeta(comptime T: type, comptime path: []const u8) UnionMeta {
    var out: UnionMeta = .{};
    if (@hasDecl(T, "json_schema")) {
        const rules = T.json_schema;
        requireStructVal(@TypeOf(rules), path ++ ".json_schema");
        for (@typeInfo(@TypeOf(rules)).@"struct".field_names) |k| {
            if (std.mem.eql(u8, k, "description")) out.description = expectUtf8(rules.description, path ++ ".json_schema.description") else if (std.mem.eql(u8, k, "discriminator")) out.discriminator = expectUtf8(rules.discriminator, path ++ ".json_schema.discriminator") else if (std.mem.eql(u8, k, "scratch")) out.scratch = parseScratch(rules.scratch, path ++ ".json_schema.scratch") else fail(path ++ ".json_schema." ++ k, "unsupported json_schema key on union");
        }
    }
    return out;
}

pub fn enumMeta(comptime T: type) EnumMeta {
    return parseEnumMeta(T, @typeName(T));
}

fn parseEnumMeta(comptime T: type, comptime path: []const u8) EnumMeta {
    var out: EnumMeta = .{};
    if (@hasDecl(T, "json_schema")) {
        const rules = T.json_schema;
        requireStructVal(@TypeOf(rules), path ++ ".json_schema");
        for (@typeInfo(@TypeOf(rules)).@"struct".field_names) |k| {
            if (std.mem.eql(u8, k, "description")) out.description = expectUtf8(rules.description, path ++ ".json_schema.description") else if (std.mem.eql(u8, k, "scratch")) out.scratch = parseScratch(rules.scratch, path ++ ".json_schema.scratch") else fail(path ++ ".json_schema." ++ k, "unsupported json_schema key on enum");
        }
    }
    return out;
}

fn scratchOf(comptime T: type) ScratchClaim {
    if (isMap(T)) return .auto;
    return switch (@typeInfo(T)) {
        .@"struct" => structMeta(T).scratch,
        .@"union" => unionMeta(T).scratch,
        .@"enum" => enumMeta(T).scratch,
        else => .auto,
    };
}

fn containsType(comptime list: []const type, comptime T: type) bool {
    for (list) |X| if (X == T) return true;
    return false;
}

fn indexOfType(comptime list: []const type, comptime T: type) usize {
    for (list, 0..) |X, i| if (X == T) return i;
    unreachable;
}

fn validateNames(comptime names: []const [:0]const u8, comptime path: []const u8) void {
    for (names, 0..) |n, i| {
        if (!std.unicode.utf8ValidateSlice(n)) fail(path, "invalid UTF-8 wire name");
        for (names[0..i]) |prev| if (std.mem.eql(u8, prev, n)) fail(path, "duplicate wire name: " ++ n);
    }
}

const GraphState = struct {
    types: []const type = &.{},
    recursive_types: []const type = &.{},

    fn visit(comptime self: *GraphState, comptime T: type, comptime active: []const type, comptime path: []const u8) void {
        if (containsType(active, T)) {
            if (!containsType(self.recursive_types, T)) self.recursive_types = self.recursive_types ++ &[_]type{T};
            return;
        }
        if (containsType(self.types, T)) return;
        self.types = self.types ++ &[_]type{T};
        const next = active ++ &[_]type{T};
        switch (@typeInfo(T)) {
            .bool => {},
            .int => |i| if (i.bits < 1 or i.bits > 64) fail(path, "integers must be 1..64 bits"),
            .float => |f| if (f.bits != 32 and f.bits != 64) fail(path, "only f32 and f64 are supported"),
            .pointer => |p| {
                if (p.size != .slice or p.sentinel_ptr != null or p.attrs.@"volatile" or p.attrs.@"allowzero")
                    fail(path, "only ordinary non-sentinel non-volatile non-allowzero slices are supported");
                if (p.attrs.@"addrspace" != null and p.attrs.@"addrspace".? != .generic) fail(path, "addrspace slices not supported");
                if ((p.attrs.@"align" orelse @alignOf(p.child)) != @alignOf(p.child)) fail(path, "non-natural-align slices not supported");
                if (@alignOf(p.child) > layout.max_supported_align) fail(path, "slice element alignment > 64");
                if (p.child != u8) self.visit(p.child, next, path ++ "[]");
            },
            .array => |a| {
                if (a.sentinel_ptr != null or @alignOf(a.child) > layout.max_supported_align)
                    fail(path, "sentinel or overaligned (>64) arrays not supported");
                self.visit(a.child, next, path ++ "[N]");
            },
            .optional => |o| {
                if (@typeInfo(o.child) == .optional) fail(path, "nested optionals not supported");
                self.visit(o.child, next, path ++ "?");
            },
            .@"enum" => |e| {
                if (e.mode != .exhaustive or e.field_names.len == 0) fail(path, "enums must be exhaustive and non-empty");
                validateNames(e.field_names, path);
                _ = parseEnumMeta(T, path);
            },
            .@"struct" => |s| {
                if (isMap(T)) {
                    if (@alignOf(T) > layout.max_supported_align or @alignOf(T.Entry) > layout.max_supported_align)
                        fail(path, "map entry alignment > 64");
                    self.visit(T.Value, next, path ++ "{}");
                    return;
                }
                if (s.layout != .auto or s.is_tuple or @alignOf(T) > layout.max_supported_align)
                    fail(path, "only ordinary auto non-tuple structs (align <= 64) are supported");
                validateNames(s.field_names, path);
                for (s.field_names, s.field_types, s.field_attrs) |fnm, F, a| {
                    if (a.@"comptime") fail(path ++ "." ++ fnm, "comptime fields not supported");
                    if ((a.@"align" orelse 0) > layout.max_supported_align or @alignOf(F) > layout.max_supported_align)
                        fail(path ++ "." ++ fnm, "field alignment > 64");
                }
                _ = parseStructMeta(T, path);
                for (s.field_names, s.field_types) |fnm, F| self.visit(F, next, path ++ "." ++ fnm);
            },
            .@"union" => |u| {
                const Tag = u.tag_type orelse fail(path, "untagged unions not supported");
                if (u.layout != .auto or @typeInfo(Tag).@"enum".mode != .exhaustive or u.field_names.len == 0 or @alignOf(T) > layout.max_supported_align)
                    fail(path, "unions must be auto, exhaustive, non-empty, align <= 64");
                validateNames(u.field_names, path);
                const um = parseUnionMeta(T, path);
                for (u.field_names, u.field_types, u.field_attrs) |anm, P, a| {
                    const ap = path ++ "." ++ anm;
                    if ((a.@"align" orelse 0) > layout.max_supported_align or @alignOf(P) > layout.max_supported_align)
                        fail(ap, "union arm alignment > 64");
                    if (@typeInfo(P) != .@"struct" or @typeInfo(P).@"struct".is_tuple or @typeInfo(P).@"struct".layout != .auto or isMap(P))
                        fail(ap, "union payload must be an ordinary struct");
                    for (@typeInfo(P).@"struct".field_names) |pfn| {
                        if (std.mem.eql(u8, pfn, um.discriminator)) fail(ap ++ "." ++ pfn, "collides with discriminator");
                    }
                }
                for (u.field_names, u.field_types) |anm, P| self.visit(P, next, path ++ "." ++ anm);
            },
            else => fail(path, "unsupported type " ++ @typeName(T)),
        }
    }
};

fn buildDefs(comptime rec: []const type) []const DefEntry {
    var out: [rec.len]DefEntry = undefined;
    for (rec, 0..) |T, i| {
        const full = @typeName(T);
        const tail = if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| full[dot + 1 ..] else full;
        var buf: [tail.len]u8 = undefined;
        var n: usize = 0;
        for (tail) |c| if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            buf[n] = c;
            n += 1;
        };
        const frozen_base = buf[0..n].*;
        const base: []const u8 = if (n == 0) "Type" else &frozen_base;
        var cand: []const u8 = base;
        var k: usize = 2;
        while (true) : (k += 1) {
            var clash = false;
            for (out[0..i]) |p| if (std.mem.eql(u8, p.name, cand)) {
                clash = true;
                break;
            };
            if (!clash) break;
            cand = std.fmt.comptimePrint("{s}_{d}", .{ base, k });
        }
        out[i] = .{ .Type = T, .name = cand };
    }
    const frozen = out;
    return &frozen;
}

fn ownNameBytes(comptime T: type) usize {
    if (isMap(T)) return 0;
    var m: usize = 0;
    switch (@typeInfo(T)) {
        .@"struct" => |s| for (s.field_names) |n| {
            m = @max(m, n.len);
        },
        .@"union" => |u| {
            m = @max(m, unionMeta(T).discriminator.len);
            for (u.field_names) |n| m = @max(m, n.len);
        },
        .@"enum" => |e| for (e.field_names) |n| {
            m = @max(m, n.len);
        },
        else => {},
    }
    return m;
}

fn maxNamesSubgraph(comptime T: type, comptime types: []const type, comptime vis: *[types.len]bool) usize {
    const idx = indexOfType(types, T);
    if (vis[idx]) return 0;
    vis[idx] = true;
    var m = ownNameBytes(T);
    switch (@typeInfo(T)) {
        .pointer => |p| if (p.child != u8) {
            m = @max(m, maxNamesSubgraph(p.child, types, vis));
        },
        .array => |a| m = @max(m, maxNamesSubgraph(a.child, types, vis)),
        .optional => |o| m = @max(m, maxNamesSubgraph(o.child, types, vis)),
        .@"struct" => |s| {
            if (isMap(T)) {
                m = @max(m, maxNamesSubgraph(T.Value, types, vis));
            } else {
                for (s.field_types) |F| {
                    m = @max(m, maxNamesSubgraph(F, types, vis));
                }
            }
        },
        .@"union" => |u| for (u.field_types) |P| {
            m = @max(m, maxNamesSubgraph(P, types, vis));
        },
        else => {},
    }
    return m;
}

fn boundsMemo(comptime T: type, comptime types: []const type, comptime memo: *[types.len]?Bounds, comptime active: *[types.len]bool) Bounds {
    const idx = indexOfType(types, T);
    if (active[idx]) return Bounds.unbounded;
    if (memo[idx]) |c| return c;
    active[idx] = true;
    defer active[idx] = false;
    const res: Bounds = blk: {
        if (scratchOf(T) == .expandable) break :blk Bounds.unbounded;
        if (isText(T)) break :blk .{};
        break :blk switch (@typeInfo(T)) {
            .bool, .int, .float, .@"enum" => .{},
            .optional => |o| (Bounds{}).alt(boundsMemo(o.child, types, memo, active)),
            .array => |a| if (a.len == 0) Bounds{} else boundsMemo(a.child, types, memo, active).repeat(a.len),
            .pointer => |p| boundsMemo(p.child, types, memo, active).repeat(null).withFact(math.maxInt(usize)),
            .@"struct" => |s| if (isMap(T)) Bounds.unbounded else sb: {
                var acc: Bounds = .{};
                for (s.field_types, structMeta(T).fields) |F, fm| {
                    const cb: Bounds = if (fm.max_items) |lim| ml: {
                        const is_opt = @typeInfo(F) == .optional;
                        const Slice = if (is_opt) @typeInfo(F).optional.child else F;
                        const lb = boundsMemo(@typeInfo(Slice).pointer.child, types, memo, active).repeat(lim).withFact(lim);
                        break :ml if (is_opt) (Bounds{}).alt(lb) else lb;
                    } else boundsMemo(F, types, memo, active);
                    acc = acc.seq(cb);
                }
                break :sb acc;
            },
            .@"union" => |u| ub: {
                var arms = boundsMemo(u.field_types[0], types, memo, active);
                for (u.field_types[1..]) |P| arms = arms.alt(boundsMemo(P, types, memo, active));
                break :ub arms.withFact(u.field_names.len - 1);
            },
            else => unreachable,
        };
    };
    memo[idx] = res;
    return res;
}

pub fn analyze(comptime Root: type) TypeInfo {
    comptime {
        @setEvalBranchQuota(2_000_000);
        var g: GraphState = .{};
        g.visit(Root, &.{}, @typeName(Root));

        var max_name_bytes: usize = 0;
        var max_align: usize = 1;
        var active_buckets: u7 = 0;
        for (g.types) |T| {
            max_name_bytes = @max(max_name_bytes, ownNameBytes(T));
            if (isMap(T)) {
                if (@sizeOf(T.Entry) > 0) {
                    max_align = @max(max_align, @alignOf(T.Entry));
                    active_buckets |= @as(u7, 1) << @intCast(layout.bucketIndex(T.Entry));
                }
            } else if (@typeInfo(T) == .pointer) {
                const E = @typeInfo(T).pointer.child;
                if (E != u8 and @sizeOf(E) > 0) {
                    max_align = @max(max_align, @alignOf(E));
                    active_buckets |= @as(u7, 1) << @intCast(layout.bucketIndex(E));
                }
            }
        }

        var memo: [g.types.len]?Bounds = @splat(null);
        var active: [g.types.len]bool = @splat(false);
        const root_bounds = boundsMemo(Root, g.types, &memo, &active);

        for (g.types) |T| {
            const claim = scratchOf(T);
            if (claim == .bounded or claim == .max_bytes) {
                var tm: [g.types.len]?Bounds = @splat(null);
                var ta: [g.types.len]bool = @splat(false);
                const tb = boundsMemo(T, g.types, &tm, &ta);
                if (!tb.isBounded()) fail(@typeName(T), "declares bounded scratch, but requires expandable workspace");
                if (claim == .max_bytes) {
                    var vis: [g.types.len]bool = @splat(false);
                    const actual = fixedWorkspaceSize(tb, maxNamesSubgraph(T, g.types, &vis));
                    if (actual > claim.max_bytes) {
                        @compileError(std.fmt.comptimePrint("{s} workspace requires {d} bytes, budget is {d}", .{ @typeName(T), actual, claim.max_bytes }));
                    }
                }
            }
        }

        return .{
            .bounds = root_bounds,
            .Cell = root_bounds.Cell(),
            .max_name_bytes = max_name_bytes,
            .max_align = max_align,
            .active_buckets = active_buckets,
            .is_fixed_shape = isFixedShape(Root),
            .text_only_fields = textOnlyFieldCount(Root),
            .defs = buildDefs(g.recursive_types),
        };
    }
}
