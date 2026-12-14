//! Comptime checks and the metadata shared by all three operations.
const std = @import("std");
const Text = []const u8;

fn metadata(comptime T: type) @TypeOf(if (@hasDecl(T, "json_schema")) T.json_schema else .{}) {
    return if (@hasDecl(T, "json_schema")) T.json_schema else .{};
}

pub fn description(comptime T: type) ?Text {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => {
            const m = metadata(T);
            if (@hasField(@TypeOf(m), "description")) return m.description;
        },
        else => {},
    }
    return null;
}

pub fn discriminator(comptime T: type) Text {
    const m = metadata(T);
    return if (@hasField(@TypeOf(m), "discriminator")) m.discriminator else "type";
}

pub const Field = struct { required: bool = true, description: ?Text = null };

pub fn field(comptime T: type, comptime name: Text) Field {
    const m = metadata(T);
    const nullable = @typeInfo(@FieldType(T, name)) == .optional;
    var f: Field = .{};
    if (nullable and @hasField(@TypeOf(m), "require_nullable_fields"))
        f.required = m.require_nullable_fields;
    if (@hasField(@TypeOf(m), "fields") and @hasField(@TypeOf(m.fields), name)) {
        const options = @field(m.fields, name);
        if (@typeInfo(@TypeOf(options)) != .@"struct") @compileError(@typeName(T) ++ "." ++ name ++ ": field metadata must be a struct");
        for (@typeInfo(@TypeOf(options)).@"struct".field_names) |key| {
            if (!@hasField(Field, key)) @compileError(@typeName(T) ++ "." ++ name ++ ": unknown metadata " ++ key);
            @field(f, key) = @field(options, key);
        }
    }
    if (!nullable and !f.required) @compileError(@typeName(T) ++ "." ++ name ++ ": only nullable fields may be omitted");
    return f;
}

fn checkText(comptime s: Text, comptime path: Text) void {
    if (!std.unicode.utf8ValidateSlice(s)) @compileError(path ++ ": invalid UTF-8");
}

fn checkMetadata(comptime T: type) void {
    const m = metadata(T);
    if (@typeInfo(@TypeOf(m)) != .@"struct") @compileError(@typeName(T) ++ ": json_schema must be a struct");
    for (@typeInfo(@TypeOf(m)).@"struct".field_names) |key| {
        if (std.mem.eql(u8, key, "description")) continue;
        if (@typeInfo(T) == .@"union" and std.mem.eql(u8, key, "discriminator")) continue;
        if (@typeInfo(T) == .@"struct") {
            if (std.mem.eql(u8, key, "require_nullable_fields")) {
                if (@TypeOf(m.require_nullable_fields) != bool) @compileError(@typeName(T) ++ ": require_nullable_fields must be bool");
                continue;
            }
            if (std.mem.eql(u8, key, "fields")) {
                if (@typeInfo(@TypeOf(m.fields)) != .@"struct") @compileError(@typeName(T) ++ ": fields must be a struct");
                for (@typeInfo(@TypeOf(m.fields)).@"struct".field_names) |name|
                    if (!@hasField(T, name)) @compileError(@typeName(T) ++ ": unknown field " ++ name);
                continue;
            }
        }
        @compileError(@typeName(T) ++ ": unsupported metadata " ++ key);
    }
    if (description(T)) |s| checkText(s, @typeName(T));
}

fn containsType(comptime list: []const type, comptime T: type) bool {
    for (list) |item| {
        if (item == T) return true;
    }
    return false;
}

/// Exact container nesting depth of `T` derived at comptime.
pub fn maxDepth(comptime T: type) usize {
    @setEvalBranchQuota(500_000);
    if (T == Text) return 0;
    return switch (@typeInfo(T)) {
        .optional => |o| maxDepth(o.child),
        .pointer => |p| 1 + maxDepth(p.child),
        .@"struct" => |s| blk: {
            var best: usize = 0;
            for (s.field_types) |F| {
                best = @max(best, maxDepth(F));
            }
            break :blk 1 + best;
        },
        .@"union" => |u| blk: {
            var best: usize = 0;
            for (u.field_types) |F| {
                best = @max(best, maxDepth(F));
            }
            break :blk best;
        },
        else => 0,
    };
}

/// Validate every branch even after discovering an omittable field.
pub fn check(comptime T: type, comptime path: Text, comptime ancestors: []const type) bool {
    @setEvalBranchQuota(500_000);
    if (T == Text) return true;
    if (containsType(ancestors, T))
        @compileError(path ++ ": recursive type " ++ @typeName(T));
    var strict = true;
    switch (@typeInfo(T)) {
        .bool => {},
        .int => |i| if (i.bits == 0 or i.bits > 64) @compileError(path ++ ": expected 1 to 64 bits"),
        .float => if (T != f32 and T != f64) @compileError(path ++ ": expected f32 or f64"),
        .optional => |o| {
            if (@typeInfo(o.child) == .optional) @compileError(path ++ ": ambiguous nested optional");
            return check(o.child, path, ancestors);
        },
        .pointer => |p| {
            if (T != []const p.child) @compileError(path ++ ": unsupported pointer " ++ @typeName(T));
            return check(p.child, path, ancestors ++ .{T});
        },
        .@"enum" => |e| {
            checkMetadata(T);
            if (e.mode != .exhaustive or e.field_names.len == 0) @compileError(path ++ ": expected a nonempty exhaustive enum");
            for (e.field_names) |name| checkText(name, path);
        },
        .@"struct" => |s| {
            checkMetadata(T);
            if (s.is_tuple) @compileError(path ++ ": tuple unsupported");
            const next_ancestors = ancestors ++ .{T};
            for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
                const child = path ++ "." ++ name;
                if (attrs.@"comptime") @compileError(child ++ ": comptime field");
                checkText(name, child);
                const f = field(T, name);
                if (f.description) |d| checkText(d, child);
                if (!check(F, child, next_ancestors) or !f.required) strict = false;
            }
        },
        .@"union" => |u| {
            checkMetadata(T);
            if (u.tag_type == null or u.field_names.len == 0) @compileError(path ++ ": expected tagged union");
            checkText(discriminator(T), path);
            const next_ancestors = ancestors ++ .{T};
            for (u.field_names, u.field_types) |name, F| {
                checkText(name, path);
                if (@typeInfo(F) != .@"struct" or @hasField(F, discriminator(T)))
                    @compileError(path ++ "." ++ name ++ ": expected object without discriminator field");
                if (!check(F, path ++ "." ++ name, next_ancestors)) strict = false;
            }
        },
        else => @compileError(path ++ ": unsupported type " ++ @typeName(T)),
    }
    return strict;
}
