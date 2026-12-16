//! Seeded test values and JSON for the reader experiments. Use a scratch arena.
const std = @import("std");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
pub const types = @import("types.zig");

pub const TagPosition = enum { random, first, middle, last };

pub const Options = struct {
    seed: u64 = 17,
    max_array_length: usize = 8,
    max_string_length: usize = 64,
    max_depth: usize = 5,
    /// Root plus elements of all non-text slices. Inline fields cost no nodes.
    max_nodes: usize = 1000,
    /// Include a quote, backslash, newline or tab in generated text.
    escapes: bool = false,
    /// Spell Unicode as UTF-16 escapes. Also exercise escaped ASCII keys.
    unicode_escapes: bool = false,
    /// Sample extreme finite int/float edge values (minInt, maxInt, subnormals, -0.0).
    edge_values: bool = false,
    /// Render integer zero as `-0` on the wire when true.
    negative_zero: bool = false,
    /// Render floats in scientific notation (`{e}`) when true.
    scientific_floats: bool = false,
    /// Control where the union discriminator appears in rendered JSON objects.
    tag_position: TagPosition = .random,
};

fn unionDiscriminator(comptime U: type) Text {
    if (@hasDecl(U, "json_schema")) {
        const js = U.json_schema;
        if (@hasField(@TypeOf(js), "discriminator")) return js.discriminator;
    }
    return "type";
}

fn fieldMaxItems(comptime S: type, comptime field_name: Text) ?usize {
    if (@hasDecl(S, "json_schema")) {
        const js = S.json_schema;
        if (@hasField(@TypeOf(js), "fields")) {
            const fields = js.fields;
            if (@hasField(@TypeOf(fields), field_name)) {
                const fd = @field(fields, field_name);
                if (@hasField(@TypeOf(fd), "max_items")) return fd.max_items;
            }
        }
    }
    return null;
}

fn fieldRequired(comptime S: type, comptime field_name: Text) bool {
    const default_req = if (@hasDecl(S, "json_schema") and @hasField(@TypeOf(S.json_schema), "require_nullable_fields"))
        S.json_schema.require_nullable_fields
    else
        true;
    if (@hasDecl(S, "json_schema") and @hasField(@TypeOf(S.json_schema), "fields")) {
        const fields = S.json_schema.fields;
        if (@hasField(@TypeOf(fields), field_name)) {
            const fd = @field(fields, field_name);
            if (@hasField(@TypeOf(fd), "required")) return fd.required;
        }
    }
    return default_req;
}

pub fn Fixture(comptime T: type) type {
    return struct { value: T, json: Text };
}

pub fn emit(comptime T: type, arena: Allocator, options: Options) !Fixture(T) {
    const value = try generate(T, arena, options);
    var out = Writer.Allocating.init(arena);
    try render(value, &out.writer, options);
    return .{ .value = value, .json = out.written() };
}

pub fn generate(comptime T: type, arena: Allocator, options: Options) !T {
    if (options.max_nodes == 0) return error.EmptyBudget;
    var prng = std.Random.DefaultPrng.init(options.seed);
    var g = Generator{
        .arena = arena,
        .rng = prng.random(),
        .options = options,
        .left = options.max_nodes - 1,
    };
    return g.make(T, "", options.max_depth, null);
}

const Generator = struct {
    arena: Allocator,
    rng: std.Random,
    options: Options,
    left: usize,

    fn pick(g: Generator, choices: []const Text) Text {
        return choices[g.rng.uintLessThan(usize, choices.len)];
    }

    fn text(g: Generator, field: Text) !Text {
        // Small offline sample from Faker 40.69.0, seed 17.
        const first = [_]Text{ "Alejandra", "Lindsay", "Keith", "Katie", "Liliana", "Débora", "Santiago", "Thibaut", "Aimée", "加奈", "洋介" };
        const last = [_]Text{ "Padilla", "Stanley", "Johnson", "Cruz", "Delgado", "Toledo", "Carmona", "Charpentier", "Fischer", "田中", "橋本" };
        const word = if (std.mem.eql(u8, field, "last_name"))
            g.pick(&last)
        else if (std.mem.endsWith(u8, field, "name") or std.mem.eql(u8, field, "aliases"))
            g.pick(&first)
        else
            g.pick(&.{ "Field notes", "coast", "café", "río", "東京", "Night train 🚲", "research", "map", "spring" });
        // Draw even when disabled so the switch preserves later fields and list lengths.
        const special = g.pick(&.{ "\n", "\t", "\"", "\\" });
        const cap = g.options.max_string_length;
        if (cap == 0) return "";
        const extra: usize = @intFromBool(g.options.escapes);
        var n = @min(word.len, cap - extra);
        while (n < word.len and word[n] & 0xc0 == 0x80) n -= 1;
        if (!g.options.escapes) return word[0..n];
        return std.mem.concat(g.arena, u8, &.{ word[0..n], special });
    }

    fn makeInt(g: *Generator, comptime T: type) T {
        if (g.options.edge_values and g.rng.uintLessThan(u8, 4) == 0) {
            const min_v: T = std.math.minInt(T);
            const max_v: T = std.math.maxInt(T);
            const one: T = if (max_v >= 1) 1 else 0;
            const neg_one: T = if (min_v < 0) -1 else 0;
            const edges = [_]T{ min_v, max_v, 0, one, neg_one };
            return edges[g.rng.uintLessThan(usize, edges.len)];
        }
        return g.rng.int(T);
    }

    fn makeFloat(g: *Generator, comptime T: type) T {
        if (g.options.edge_values and g.rng.uintLessThan(u8, 3) == 0) {
            const edges = [_]T{
                0.0,
                -0.0,
                1.0,
                -1.0,
                std.math.floatTrueMin(T),
                -std.math.floatTrueMin(T),
                std.math.floatMin(T),
                -std.math.floatMin(T),
                1e-20,
                -1e-20,
                1e20,
                -1e20,
                std.math.floatMax(T) * 0.25,
                -std.math.floatMax(T) * 0.25,
            };
            return edges[g.rng.uintLessThan(usize, edges.len)];
        }
        return g.rng.float(T) * 2000 - 1000;
    }

    fn make(g: *Generator, comptime T: type, field: Text, depth: usize, max_items_limit: ?usize) Allocator.Error!T {
        @setEvalBranchQuota(100_000);
        switch (@typeInfo(T)) {
            .bool => return g.rng.boolean(),
            .int => return g.makeInt(T),
            .float => return g.makeFloat(T),
            .@"enum" => return g.rng.enumValue(T),
            .optional => |o| return if (g.rng.boolean()) try g.make(o.child, field, depth, max_items_limit) else null,
            .@"struct" => |s| {
                var v: T = undefined;
                inline for (s.field_names, s.field_types) |name, Child| {
                    const lim = comptime fieldMaxItems(T, name);
                    @field(v, name) = try g.make(Child, name, depth, lim);
                }
                return v;
            },
            .@"union" => |u| {
                switch (g.rng.enumValue(u.tag_type.?)) {
                    inline else => |tag| {
                        const name = @tagName(tag);
                        return @unionInit(T, name, try g.make(@FieldType(T, name), name, depth, null));
                    },
                }
            },
            .array => |a| {
                var items: T = undefined;
                for (&items) |*item| item.* = try g.make(a.child, field, depth, null);
                return items;
            },
            .pointer => |p| {
                if (T != []const p.child and T != []p.child)
                    @compileError("fixtures expect ordinary slices");
                if (p.child == u8) {
                    const s = try g.text(field);
                    if (T == []const u8) return s;
                    return try g.arena.dupe(u8, s);
                }
                const cap0 = @min(g.left, g.options.max_array_length);
                const cap = if (max_items_limit) |m| @min(cap0, m) else cap0;
                if (depth == 0 or cap == 0) {
                    if (T == []const p.child) return &.{};
                    return try g.arena.alloc(p.child, 0);
                }
                const n = g.rng.uintAtMost(usize, cap);
                g.left -= n; // Reserve all siblings before descending.
                const items = try g.arena.alloc(p.child, n);
                for (items) |*item| item.* = try g.make(p.child, field, depth - 1, null);
                return items;
            },
            else => @compileError("unsupported fixture type " ++ @typeName(T)),
        }
    }
};

/// A separate stream lets callers vary field order without regenerating the value.
pub fn render(value: anytype, writer: *Writer, options: Options) Writer.Error!void {
    var prng = std.Random.DefaultPrng.init(options.seed);
    const r = Renderer{
        .w = writer,
        .rng = prng.random(),
        .unicode = options.unicode_escapes,
        .negative_zero = options.negative_zero,
        .scientific_floats = options.scientific_floats,
        .tag_position = options.tag_position,
    };
    try r.write(value);
}

const Renderer = struct {
    w: *Writer,
    rng: std.Random,
    unicode: bool,
    negative_zero: bool,
    scientific_floats: bool,
    tag_position: TagPosition,

    fn space(r: Renderer) Writer.Error!void {
        try r.w.writeAll(([_]Text{ "", " ", "\n", "\t" })[r.rng.uintLessThan(usize, 4)]);
    }

    fn quoted(r: Renderer, s: Text) Writer.Error!void {
        try r.w.writeByte('"');
        // Exercise equivalent escaped spellings even for ASCII-only fixtures.
        const prefix: usize = @intFromBool(r.unicode and s.len != 0 and std.ascii.isAlphanumeric(s[0]));
        if (prefix != 0) try r.w.print("\\u00{x:0>2}", .{s[0]});
        try std.json.Stringify.encodeJsonStringChars(s[prefix..], .{ .escape_unicode = r.unicode }, r.w);
        try r.w.writeByte('"');
    }

    fn object(r: Renderer, v: anytype, comptime disc_key: ?Text, comptime tag: ?Text) Writer.Error!void {
        @setEvalBranchQuota(100_000);
        const S = @TypeOf(v);
        const names = @typeInfo(S).@"struct".field_names;
        const total = names.len + @intFromBool(tag != null);
        var order: [total]usize = undefined;
        for (&order, 0..) |*slot, i| slot.* = i;
        if (tag != null) {
            switch (r.tag_position) {
                .random => r.rng.shuffle(usize, &order),
                .first => {
                    order[0] = names.len;
                    for (order[1..], 0..) |*slot, i| slot.* = i;
                    r.rng.shuffle(usize, order[1..]);
                },
                .last => {
                    r.rng.shuffle(usize, order[0..names.len]);
                    order[names.len] = names.len;
                },
                .middle => {
                    r.rng.shuffle(usize, order[0..names.len]);
                    const mid = total / 2;
                    var j: usize = names.len;
                    while (j > mid) : (j -= 1) order[j] = order[j - 1];
                    order[mid] = names.len;
                },
            }
        } else {
            r.rng.shuffle(usize, &order);
        }
        try r.w.writeByte('{');
        var wrote_any = false;
        for (order) |slot| {
            if (tag) |name| {
                if (slot == names.len) {
                    if (wrote_any) try r.w.writeByte(',');
                    wrote_any = true;
                    try r.space();
                    try r.quoted(disc_key.?);
                    try r.w.writeByte(':');
                    try r.quoted(name);
                    continue;
                }
            }
            if (names.len > 0) switch (slot) {
                inline 0...names.len - 1 => |index| {
                    const name = names[index];
                    const FieldType = @FieldType(S, name);
                    const omittable = comptime (@typeInfo(FieldType) == .optional and !fieldRequired(S, name));
                    const omit = if (omittable) (@field(v, name) == null and r.rng.boolean()) else false;
                    if (!omit) {
                        if (wrote_any) try r.w.writeByte(',');
                        wrote_any = true;
                        try r.space();
                        try r.quoted(name);
                        try r.w.writeByte(':');
                        try r.space();
                        try r.write(@field(v, name));
                    }
                },
                else => unreachable,
            };
        }
        try r.w.writeByte('}');
    }

    fn write(r: Renderer, v: anytype) Writer.Error!void {
        const T = @TypeOf(v);
        switch (@typeInfo(T)) {
            .@"struct" => try r.object(v, null, null),
            .@"union" => {
                const disc = comptime unionDiscriminator(T);
                switch (v) {
                    inline else => |payload, tag| try r.object(payload, disc, @tagName(tag)),
                }
            },
            .optional => if (v) |child| try r.write(child) else try r.w.writeAll("null"),
            .@"enum" => try r.quoted(@tagName(v)),
            .array, .pointer => {
                if (T == []const u8 or T == []u8) return r.quoted(v);
                try r.w.writeByte('[');
                for (v, 0..) |item, i| {
                    if (i != 0) try r.w.writeByte(',');
                    try r.space();
                    try r.write(item);
                }
                try r.w.writeByte(']');
            },
            .int => {
                if (r.negative_zero and v == 0) {
                    try r.w.writeAll("-0");
                } else {
                    try r.w.print("{d}", .{v});
                }
            },
            .float => {
                if (r.scientific_floats) {
                    try r.w.print("{e}", .{v});
                } else {
                    try r.w.print("{d}", .{v});
                }
            },
            .bool => try r.w.writeAll(if (v) "true" else "false"),
            else => @compileError("unsupported fixture type " ++ @typeName(T)),
        }
    }
};
