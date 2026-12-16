//! Seeded test values and JSON for the reader experiments. Use a scratch arena.
const std = @import("std");
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
pub const types = @import("types.zig");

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
};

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
    return g.make(T, "", options.max_depth);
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

    fn make(g: *Generator, comptime T: type, field: Text, depth: usize) Allocator.Error!T {
        switch (@typeInfo(T)) {
            .bool => return g.rng.boolean(),
            .int => return g.rng.int(T),
            .float => return g.rng.float(T) * 2000 - 1000,
            .@"enum" => return g.rng.enumValue(T),
            .optional => |o| return if (g.rng.boolean()) try g.make(o.child, field, depth) else null,
            .@"struct" => |s| {
                var v: T = undefined;
                inline for (s.field_names, s.field_types) |name, Child|
                    @field(v, name) = try g.make(Child, name, depth);
                return v;
            },
            .@"union" => |u| {
                switch (g.rng.enumValue(u.tag_type.?)) {
                    inline else => |tag| {
                        const name = @tagName(tag);
                        return @unionInit(T, name, try g.make(@FieldType(T, name), name, depth));
                    },
                }
            },
            .array => |a| {
                var items: T = undefined;
                for (&items) |*item| item.* = try g.make(a.child, field, depth);
                return items;
            },
            .pointer => |p| {
                if (T != []const p.child)
                    @compileError("fixtures expect ordinary const slices");
                if (p.child == u8) return g.text(field);
                if (depth == 0 or g.left == 0) return &.{};
                const n = g.rng.uintAtMost(usize, @min(g.left, g.options.max_array_length));
                g.left -= n; // Reserve all siblings before descending.
                const items = try g.arena.alloc(p.child, n);
                for (items) |*item| item.* = try g.make(p.child, field, depth - 1);
                return items;
            },
            else => @compileError("unsupported fixture type " ++ @typeName(T)),
        }
    }
};

/// A separate stream lets callers vary field order without regenerating the value.
pub fn render(value: anytype, writer: *Writer, options: Options) Writer.Error!void {
    var prng = std.Random.DefaultPrng.init(options.seed);
    const r = Renderer{ .w = writer, .rng = prng.random(), .unicode = options.unicode_escapes };
    try r.write(value);
}

const Renderer = struct {
    w: *Writer,
    rng: std.Random,
    unicode: bool,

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

    fn object(r: Renderer, v: anytype, comptime tag: ?Text) Writer.Error!void {
        const names = @typeInfo(@TypeOf(v)).@"struct".field_names;
        var order: [names.len + @intFromBool(tag != null)]usize = undefined;
        for (&order, 0..) |*slot, i| slot.* = i;
        r.rng.shuffle(usize, &order);
        try r.w.writeByte('{');
        for (order, 0..) |slot, i| {
            if (i != 0) try r.w.writeByte(',');
            try r.space();
            if (tag) |name| {
                if (slot == names.len) {
                    try r.quoted("type");
                    try r.w.writeByte(':');
                    try r.quoted(name);
                    continue;
                }
            }
            inline for (names, 0..) |name, index| {
                if (slot == index) {
                    try r.quoted(name);
                    try r.w.writeByte(':');
                    try r.space();
                    try r.write(@field(v, name));
                }
            }
        }
        try r.w.writeByte('}');
    }

    fn write(r: Renderer, v: anytype) Writer.Error!void {
        switch (@typeInfo(@TypeOf(v))) {
            .@"struct" => try r.object(v, null),
            .@"union" => switch (v) {
                inline else => |payload, tag| try r.object(payload, @tagName(tag)),
            },
            .optional => if (v) |child| try r.write(child) else try r.w.writeAll("null"),
            .@"enum" => try r.quoted(@tagName(v)),
            .array, .pointer => {
                if (@TypeOf(v) == Text) return r.quoted(v);
                try r.w.writeByte('[');
                for (v, 0..) |item, i| {
                    if (i != 0) try r.w.writeByte(',');
                    try r.space();
                    try r.write(item);
                }
                try r.w.writeByte(']');
            },
            .int, .float => try r.w.print("{d}", .{v}),
            .bool => try r.w.writeAll(if (v) "true" else "false"),
            else => @compileError("unsupported fixture type " ++ @typeName(@TypeOf(v))),
        }
    }
};
