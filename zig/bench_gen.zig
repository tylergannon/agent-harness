const std = @import("std");
const Allocator = std.mem.Allocator;
const Text = []const u8;
pub const read = @import("src/read.zig");
const shape = @import("src/shape.zig");

// --- Schema families (reusing shapes from zig/tests/fixtures.zig and zig/tests/public.zig) ---

pub const Finding = struct {
    message: Text,
    line: u32,
};

pub const Verdict = enum { accept, revise };

pub const Review = struct {
    summary: Text,
    recommendation: ?Text,
    confidence: ?f32,
    verdict: Verdict,
    approved: bool,
    findings: []const Finding,
    pub const json_schema = .{
        .description = "A code review",
        .fields = .{ .recommendation = .{ .description = "Suggested course of action" } },
    };
};

pub const BatchEvent = union(enum) {
    Created: struct {
        name: Text,
        pub const json_schema = .{ .description = "Created is a value implementation of Event." };
    },
    Deleted: struct {
        id: Text,
        pub const json_schema = .{ .description = "Deleted is a pointer implementation of Event." };
    },
    pub const json_schema = .{ .discriminator = "!kind" };
};

pub const Batch = struct {
    events: []const BatchEvent,
    pub const json_schema = .{ .description = "Batch is the desired supported shape." };
};

pub const Person = struct {
    name: Text,
    age: i64,
    email: ?Text = null,
    pub const json_schema = .{
        .description = "Person represents a person with basic information",
        .fields = .{
            .name = .{ .description = "Name is the person's full name" },
            .age = .{ .description = "Age is the person's age in years" },
            .email = .{ .description = "Email is an optional email address", .required = false },
        },
    };
};

pub const Team = struct {
    teamName: Text,
    members: []const Person,
    pub const json_schema = .{
        .description = "Team represents a team of people",
        .fields = .{
            .teamName = .{ .description = "TeamName is the name of the team" },
            .members = .{ .description = "Members is a list of people in the team" },
        },
    };
};

pub const ConfigDetail = struct { message: Text };

pub const ConfigPet = union(enum) {
    Cat: struct { lives: i64 },
    Dog: struct { name: Text },
    pub const json_schema = .{ .discriminator = "!kind" };
};

pub const Config = struct {
    name: Text,
    max_retries: ?i64,
    nickname: ?Text,
    metadata: ?ConfigDetail,
    backup: ?ConfigDetail,
    tags: ?[]const Text,
    pet: ?ConfigPet,
    timeout: ?i64,
    detail: ?ConfigDetail,
    pub const json_schema = .{
        .require_nullable_fields = false,
        .fields = .{ .timeout = .{ .required = true }, .detail = .{ .required = true } },
    };
};

// --- Profile ---

pub const max_total_bytes: usize = 16 * 1024 * 1024;

pub const Band = enum {
    review_small,
    review_typical,
    batch,
    record_person,
    record_team,
    record_config,
    record_list,
    integers,
    text_prose,
    text_code,

    pub fn Type(comptime self: Band) type {
        return switch (self) {
            .review_small, .review_typical => Review,
            .batch => Batch,
            .record_person => Person,
            .record_team => Team,
            .record_config => Config,
            .record_list => []const Person,
            .integers => []const i32,
            .text_prose, .text_code => Text,
        };
    }

    pub fn caseCount(self: Band) usize {
        return switch (self) {
            .review_small => 64,
            .review_typical => 32,
            .batch => 32,
            .record_person => 24,
            .record_team => 20,
            .record_config => 20,
            .record_list => 16,
            .integers => 16,
            .text_prose => 32,
            .text_code => 32,
        };
    }

    pub fn byteCeiling(self: Band) usize {
        return switch (self) {
            .review_small => 4 * 1024,
            .review_typical => 32 * 1024,
            .batch => 16 * 1024,
            .record_person => 2 * 1024,
            .record_team => 16 * 1024,
            .record_config => 8 * 1024,
            .record_list => 64 * 1024,
            .integers => 8 * 1024,
            .text_prose => 8 * 1024,
            .text_code => 8 * 1024,
        };
    }

    pub fn label(self: Band) Text {
        return @tagName(self);
    }
};

pub const all_bands = std.enums.values(Band);

// --- Choice sources ---

pub const PrngSource = struct {
    prng: std.Random.DefaultPrng,

    pub fn init(seed: u64) PrngSource {
        return .{ .prng = std.Random.DefaultPrng.init(seed) };
    }

    pub fn forCase(seed: u64, band: Band, case_index: usize) PrngSource {
        return forLabel(seed, band.label(), case_index);
    }

    pub fn forLabel(seed: u64, label: Text, case_index: usize) PrngSource {
        var h = std.hash.Wyhash.init(seed);
        h.update(label);
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, @intCast(case_index), .little);
        h.update(&buf);
        return init(h.final());
    }

    pub fn intRange(self: *PrngSource, comptime T: type, min: T, max: T) T {
        if (min == max) return min;
        return self.prng.random().intRangeAtMost(T, min, max);
    }

    pub fn boolean(self: *PrngSource) bool {
        return self.prng.random().boolean();
    }

    pub fn index(self: *PrngSource, len: usize) usize {
        if (len <= 1) return 0;
        return self.prng.random().uintLessThan(usize, len);
    }
};

pub const SmithSource = struct {
    smith: *std.testing.Smith,

    pub fn init(smith: *std.testing.Smith) SmithSource {
        return .{ .smith = smith };
    }

    pub fn intRange(self: *SmithSource, comptime T: type, min: T, max: T) T {
        if (min == max) return min;
        if (T == usize) {
            return @intCast(self.smith.valueRangeAtMost(u64, @intCast(min), @intCast(max)));
        }
        return self.smith.valueRangeAtMost(T, min, max);
    }

    pub fn boolean(self: *SmithSource) bool {
        return self.smith.value(bool);
    }

    pub fn index(self: *SmithSource, len: usize) usize {
        if (len <= 1) return 0;
        return @intCast(self.smith.valueRangeLessThan(u64, 0, @intCast(len)));
    }
};

// --- Render options (for pairs mode or randomized rendering) ---

pub const KeyOrder = enum { declared, reversed, shuffled };
pub const TagPos = enum { first, middle, last };
pub const Whitespace = enum { compact, spaced, indented };
pub const EscapeMode = enum { normal, none, heavy };

pub const RenderOptions = struct {
    key_order: ?KeyOrder = null,
    tag_pos: ?TagPos = null,
    whitespace: ?Whitespace = null,
    escape_mode: ?EscapeMode = null,
};

// --- String generation ---

const StringKind = enum { ascii, unicode, code };

const ascii_words = [_]Text{
    "check",  "return", "value",   "buffer", "offset", "stream", "decode", "alloc",
    "slice",  "field",  "missing", "valid",  "cursor", "token",  "schema", "review",
    "change", "caller", "scratch", "result", "owner",  "memory", "stable", "branch",
};

const unicode_chunks = [_]Text{
    "café", "naïve", "résumé", "日本語", "Ελληνικά", "😀", "🚀", "—", "…", "§",
};

const code_chunks = [_]Text{
    "const x = \"hello\\nworld\";\n",
    "if (a < b && c != '\\t') {\n\treturn \"ok\";\n}\n",
    "path = \"C:\\\\Users\\\\dev\\\\file.zig\";\n",
    "fmt(\"{s}: {d}\", .{ name, count });\n",
    "/* note: \"quoted\" & \\escaped */\n",
};

fn genString(source: anytype, arena: Allocator, min_len: usize, max_len: usize, kind_override: ?StringKind) !Text {
    const kind: StringKind = kind_override orelse switch (source.intRange(u8, 0, 5)) {
        0, 1, 2 => .ascii,
        3 => .unicode,
        else => .code,
    };
    const target_len = source.intRange(usize, min_len, max_len);
    if (target_len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, target_len + 16);
    while (out.items.len < target_len) {
        const chunk: Text = switch (kind) {
            .ascii => ascii_words[source.index(ascii_words.len)],
            .unicode => if (source.boolean()) unicode_chunks[source.index(unicode_chunks.len)] else ascii_words[source.index(ascii_words.len)],
            .code => code_chunks[source.index(code_chunks.len)],
        };
        if (out.items.len > 0 and kind != .code) {
            if (out.items.len + 1 >= target_len) break;
            try out.append(arena, ' ');
        }
        if (out.items.len + chunk.len > max_len and out.items.len >= min_len) break;
        if (out.items.len + chunk.len > max_len) {
            // Trim safely on ASCII fallback
            const rem = max_len - out.items.len;
            for (0..rem) |_| try out.append(arena, 'a');
            break;
        }
        try out.appendSlice(arena, chunk);
    }
    return out.items;
}

// --- Value generation ---

fn genPerson(source: anytype, arena: Allocator) !Person {
    const name = try genString(source, arena, 2, 24, null);
    const age: i64 = switch (source.intRange(u8, 0, 4)) {
        0 => 0,
        1 => source.intRange(i64, -100, -1),
        2 => source.intRange(i64, 1, 120),
        3 => source.intRange(i64, 1000, 1_000_000),
        else => source.intRange(i64, -1_000_000_000, 1_000_000_000),
    };
    const email: ?Text = if (source.boolean()) try genString(source, arena, 4, 28, .ascii) else null;
    return .{ .name = name, .age = age, .email = email };
}

fn genConfigDetail(source: anytype, arena: Allocator) !ConfigDetail {
    return .{ .message = try genString(source, arena, 0, 48, null) };
}

fn genConfig(source: anytype, arena: Allocator) !Config {
    const name = try genString(source, arena, 1, 24, null);
    const max_retries: ?i64 = if (source.boolean()) source.intRange(i64, -5, 100) else null;
    const nickname: ?Text = if (source.boolean()) try genString(source, arena, 0, 24, null) else null;
    const metadata: ?ConfigDetail = if (source.boolean()) try genConfigDetail(source, arena) else null;
    const backup: ?ConfigDetail = if (source.boolean()) try genConfigDetail(source, arena) else null;
    const tags: ?[]const Text = if (source.boolean()) blk: {
        const n = source.intRange(usize, 0, 6);
        const list = try arena.alloc(Text, n);
        for (list) |*item| item.* = try genString(source, arena, 1, 16, null);
        break :blk list;
    } else null;
    const pet: ?ConfigPet = if (source.boolean()) blk: {
        if (source.boolean()) {
            break :blk .{ .Cat = .{ .lives = source.intRange(i64, 0, 9) } };
        } else {
            break :blk .{ .Dog = .{ .name = try genString(source, arena, 1, 16, null) } };
        }
    } else null;
    const timeout: ?i64 = if (source.boolean()) source.intRange(i64, 0, 60_000) else null;
    const detail: ?ConfigDetail = if (source.boolean()) try genConfigDetail(source, arena) else null;
    return .{
        .name = name,
        .max_retries = max_retries,
        .nickname = nickname,
        .metadata = metadata,
        .backup = backup,
        .tags = tags,
        .pet = pet,
        .timeout = timeout,
        .detail = detail,
    };
}

pub fn generate(comptime T: type, comptime band: Band, source: anytype, arena: Allocator) !T {
    switch (band) {
        .review_small => {
            const n = source.intRange(usize, 0, 2);
            const findings = try arena.alloc(Finding, n);
            for (findings) |*f| {
                f.* = .{
                    .message = try genString(source, arena, 8, 80, null),
                    .line = source.intRange(u32, 0, 10_000),
                };
            }
            const conf: ?f32 = if (source.boolean()) blk: {
                const raw: f32 = @floatFromInt(source.intRange(i32, -100, 100));
                break :blk raw / 100.0;
            } else null;
            return .{
                .summary = try genString(source, arena, 8, 96, null),
                .recommendation = if (source.boolean()) try genString(source, arena, 4, 64, null) else null,
                .confidence = conf,
                .verdict = if (source.boolean()) .accept else .revise,
                .approved = source.boolean(),
                .findings = findings,
            };
        },
        .review_typical => {
            const n = source.intRange(usize, 5, 20);
            const findings = try arena.alloc(Finding, n);
            for (findings) |*f| {
                f.* = .{
                    .message = try genString(source, arena, 80, 320, null),
                    .line = source.intRange(u32, 1, 100_000),
                };
            }
            const conf: ?f32 = if (source.boolean()) blk: {
                const raw: f32 = @floatFromInt(source.intRange(i32, 0, 1000));
                break :blk raw / 1000.0;
            } else null;
            return .{
                .summary = try genString(source, arena, 40, 200, null),
                .recommendation = if (source.boolean()) try genString(source, arena, 20, 160, null) else null,
                .confidence = conf,
                .verdict = if (source.boolean()) .accept else .revise,
                .approved = source.boolean(),
                .findings = findings,
            };
        },
        .batch => {
            const n = source.intRange(usize, 3, 30);
            const events = try arena.alloc(BatchEvent, n);
            for (events) |*ev| {
                if (source.boolean()) {
                    ev.* = .{ .Created = .{ .name = try genString(source, arena, 2, 48, null) } };
                } else {
                    ev.* = .{ .Deleted = .{ .id = try genString(source, arena, 2, 32, .ascii) } };
                }
            }
            return .{ .events = events };
        },
        .record_person => return genPerson(source, arena),
        .record_team => {
            const n = source.intRange(usize, 0, 12);
            const members = try arena.alloc(Person, n);
            for (members) |*m| m.* = try genPerson(source, arena);
            return .{
                .teamName = try genString(source, arena, 2, 32, null),
                .members = members,
            };
        },
        .record_config => return genConfig(source, arena),
        .record_list => {
            const n = source.intRange(usize, 10, 200);
            const list = try arena.alloc(Person, n);
            for (list) |*m| m.* = try genPerson(source, arena);
            return list;
        },
        .integers => {
            const n = source.intRange(usize, 100, 500);
            const list = try arena.alloc(i32, n);
            for (list) |*v| {
                v.* = switch (source.intRange(u8, 0, 3)) {
                    0 => 0,
                    1 => source.intRange(i32, -1000, 1000),
                    2 => source.intRange(i32, 0, 65535),
                    else => source.intRange(i32, -1_000_000, 1_000_000),
                };
            }
            return list;
        },
        .text_prose => return genString(source, arena, 64, 2048, if (source.boolean()) .ascii else .unicode),
        .text_code => return genString(source, arena, 64, 1536, .code),
    }
}

// --- JSON rendering with varied spellings ---

fn writeIndent(w: *std.Io.Writer, ws: Whitespace, depth: usize) !void {
    if (ws != .indented) return;
    try w.writeByte('\n');
    for (0..depth) |_| try w.writeAll("  ");
}

fn writeColon(w: *std.Io.Writer, ws: Whitespace) !void {
    switch (ws) {
        .compact => try w.writeByte(':'),
        .spaced, .indented => try w.writeAll(": "),
    }
}

fn writeComma(w: *std.Io.Writer, ws: Whitespace, depth: usize) !void {
    switch (ws) {
        .compact => try w.writeByte(','),
        .spaced => try w.writeAll(", "),
        .indented => {
            try w.writeByte(',');
            try writeIndent(w, ws, depth);
        },
    }
}

fn writeJsonString(w: *std.Io.Writer, s: Text, source: anytype, esc_mode: EscapeMode) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp = std.unicode.utf8Decode(s[i .. i + cp_len]) catch s[i];
        i += cp_len;

        switch (cp) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{cp}),
            else => {
                if (esc_mode == .heavy and cp < 0x10000 and source.intRange(u8, 0, 3) == 0) {
                    try w.print("\\u{x:0>4}", .{cp});
                } else if (cp >= 0x10000 and (esc_mode == .heavy or (esc_mode == .normal and source.boolean()))) {
                    // Emit UTF-16 surrogate pair
                    const adj = cp - 0x10000;
                    const hi: u16 = @intCast(0xD800 + (adj >> 10));
                    const lo: u16 = @intCast(0xDC00 + (adj & 0x3FF));
                    try w.print("\\u{x:0>4}\\u{x:0>4}", .{ hi, lo });
                } else {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                    try w.writeAll(buf[0..n]);
                }
            },
        }
    }
    try w.writeByte('"');
}

fn renderInner(comptime T: type, value: T, source: anytype, w: *std.Io.Writer, ws: Whitespace, esc: EscapeMode, opts: RenderOptions, depth: usize) !void {
    if (T == Text) {
        try writeJsonString(w, value, source, esc);
        return;
    }
    switch (@typeInfo(T)) {
        .bool => try w.writeAll(if (value) "true" else "false"),
        .int => {
            if (value == 0 and source.intRange(u8, 0, 9) == 0) {
                try w.writeAll("-0");
            } else {
                try w.print("{d}", .{value});
            }
        },
        .float => {
            if (source.intRange(u8, 0, 4) == 0) {
                try w.print("{e}", .{value});
            } else {
                try w.print("{d}", .{value});
            }
        },
        .@"enum" => try writeJsonString(w, @tagName(value), source, esc),
        .optional => |o| {
            if (value) |v| {
                try renderInner(o.child, v, source, w, ws, esc, opts, depth);
            } else {
                try w.writeAll("null");
            }
        },
        .pointer => |p| {
            try w.writeByte('[');
            if (value.len > 0) {
                try writeIndent(w, ws, depth + 1);
                for (value, 0..) |item, idx| {
                    if (idx > 0) try writeComma(w, ws, depth + 1);
                    try renderInner(p.child, item, source, w, ws, esc, opts, depth + 1);
                }
                try writeIndent(w, ws, depth);
            }
            try w.writeByte(']');
        },
        .@"union" => |u| {
            const disc = comptime shape.discriminator(T);
            switch (value) {
                inline else => |payload, tag| {
                    const F = @TypeOf(payload);
                    const tag_name = @tagName(tag);
                    try renderStruct(F, payload, disc, tag_name, source, w, ws, esc, opts, depth);
                },
            }
            _ = u;
        },
        .@"struct" => try renderStruct(T, value, null, null, source, w, ws, esc, opts, depth),
        else => @compileError("unsupported type in bench_gen.render"),
    }
}

fn renderStruct(
    comptime T: type,
    value: T,
    comptime disc_name: ?Text,
    disc_value: ?Text,
    source: anytype,
    w: *std.Io.Writer,
    ws: Whitespace,
    esc: EscapeMode,
    opts: RenderOptions,
    depth: usize,
) !void {
    const si = @typeInfo(T).@"struct";
    const max_entries = si.field_names.len + (if (disc_name != null) 1 else 0);
    // Entry index: 0..si.field_names.len-1 are struct fields; si.field_names.len is discriminator
    const tag_sentinel: usize = si.field_names.len;
    var order: [max_entries]usize = undefined;
    var count: usize = 0;

    inline for (si.field_names, si.field_types, 0..) |name, F, i| {
        const req = comptime shape.field(T, name).required;
        const is_null = @typeInfo(F) == .optional and @field(value, name) == null;
        if (!req and is_null) {
            // Randomly omit or emit explicit null
            if (source.boolean()) {
                order[count] = i;
                count += 1;
            }
        } else {
            order[count] = i;
            count += 1;
        }
    }

    const key_order: KeyOrder = opts.key_order orelse switch (source.intRange(u8, 0, 2)) {
        0 => .declared,
        1 => .reversed,
        else => .shuffled,
    };
    switch (key_order) {
        .declared => {},
        .reversed => std.mem.reverse(usize, order[0..count]),
        .shuffled => {
            if (count > 1) {
                var i: usize = count - 1;
                while (i > 0) : (i -= 1) {
                    const j = source.index(i + 1);
                    std.mem.swap(usize, &order[i], &order[j]);
                }
            }
        },
    }

    if (disc_name != null) {
        const tag_pos: TagPos = opts.tag_pos orelse switch (source.intRange(u8, 0, 2)) {
            0 => .first,
            1 => .middle,
            else => .last,
        };
        const insert_at: usize = switch (tag_pos) {
            .first => 0,
            .middle => count / 2,
            .last => count,
        };
        var k: usize = count;
        while (k > insert_at) : (k -= 1) order[k] = order[k - 1];
        order[insert_at] = tag_sentinel;
        count += 1;
    }

    try w.writeByte('{');
    if (count > 0) {
        try writeIndent(w, ws, depth + 1);
        for (order[0..count], 0..) |entry, pos| {
            if (pos > 0) try writeComma(w, ws, depth + 1);
            if (disc_name != null and entry == tag_sentinel) {
                try writeJsonString(w, disc_name.?, source, esc);
                try writeColon(w, ws);
                try writeJsonString(w, disc_value.?, source, esc);
            } else {
                inline for (si.field_names, si.field_types, 0..) |name, F, i| {
                    if (entry == i) {
                        try writeJsonString(w, name, source, esc);
                        try writeColon(w, ws);
                        try renderInner(F, @field(value, name), source, w, ws, esc, opts, depth + 1);
                    }
                }
            }
        }
        try writeIndent(w, ws, depth);
    }
    try w.writeByte('}');
}

pub fn renderWithOptions(comptime T: type, value: T, source: anytype, w: *std.Io.Writer, opts: RenderOptions) !void {
    const ws: Whitespace = opts.whitespace orelse switch (source.intRange(u8, 0, 2)) {
        0 => .compact,
        1 => .spaced,
        else => .indented,
    };
    const esc: EscapeMode = opts.escape_mode orelse switch (source.intRange(u8, 0, 3)) {
        0 => .none,
        1, 2 => .normal,
        else => .heavy,
    };
    try renderInner(T, value, source, w, ws, esc, opts, 0);
}

pub fn render(comptime T: type, value: T, source: anytype, w: *std.Io.Writer) !void {
    try renderWithOptions(T, value, source, w, .{});
}

// --- Shallow deterministic byte mutations ---

pub const MutationKind = enum {
    truncation,
    trailing_junk,
    malformed_escape,
    malformed_utf8,
};

pub fn mutateKind(bytes: Text, kind: MutationKind, source: anytype, a: Allocator) ![]u8 {
    switch (kind) {
        .truncation => {
            if (bytes.len == 0) return try a.dupe(u8, "{");
            const cut = source.intRange(usize, 0, bytes.len - 1);
            return try a.dupe(u8, bytes[0..cut]);
        },
        .trailing_junk => {
            return try std.fmt.allocPrint(a, "{s} null", .{bytes});
        },
        .malformed_escape => {
            const bad_esc: Text = if (source.boolean()) "\\q" else "\\u12";
            if (std.mem.indexOfScalar(u8, bytes, '"')) |pos| {
                return try std.fmt.allocPrint(a, "{s}{s}{s}", .{ bytes[0 .. pos + 1], bad_esc, bytes[pos + 1 ..] });
            }
            if (bytes.len >= 1) {
                return try std.fmt.allocPrint(a, "{s}{s}{s}", .{ bytes[0..1], bad_esc, bytes[1..] });
            }
            return try std.fmt.allocPrint(a, "\"{s}\"", .{bad_esc});
        },
        .malformed_utf8 => {
            if (std.mem.indexOfScalar(u8, bytes, '"')) |pos| {
                return try std.fmt.allocPrint(a, "{s}\xff\xfe{s}", .{ bytes[0 .. pos + 1], bytes[pos + 1 ..] });
            }
            if (bytes.len >= 1) {
                return try std.fmt.allocPrint(a, "{s}\xff\xfe{s}", .{ bytes[0..1], bytes[1..] });
            }
            return try a.dupe(u8, &[_]u8{ '"', 0xff, 0xfe, '"' });
        },
    }
}

pub fn mutate(bytes: Text, source: anytype, a: Allocator) ![]u8 {
    const all_kinds = std.enums.values(MutationKind);
    const kind = all_kinds[source.index(all_kinds.len)];
    return mutateKind(bytes, kind, source, a);
}

// --- Deep value equality ---

pub fn eqlValue(comptime T: type, a: T, b: T) bool {
    if (T == Text) return std.mem.eql(u8, a, b);
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => return a == b,
        .float => return a == b,
        .optional => |o| {
            if (a == null and b == null) return true;
            if (a == null or b == null) return false;
            return eqlValue(o.child, a.?, b.?);
        },
        .pointer => |p| {
            if (a.len != b.len) return false;
            for (a, b) |x, y| {
                if (!eqlValue(p.child, x, y)) return false;
            }
            return true;
        },
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |name, F| {
                if (!eqlValue(F, @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => {
            const tag_a = std.meta.activeTag(a);
            const tag_b = std.meta.activeTag(b);
            if (tag_a != tag_b) return false;
            switch (a) {
                inline else => |va, tag| {
                    const vb = @field(b, @tagName(tag));
                    return eqlValue(@TypeOf(va), va, vb);
                },
            }
        },
        else => @compileError("unsupported type in eqlValue"),
    }
}

// --- Shared correctness & ownership checks ---

pub const all_variants = std.enums.values(read.Path);

pub fn checkCaseWithDecoder(
    comptime T: type,
    expected: T,
    input: Text,
    gpa: Allocator,
    comptime decodeFn: fn (Allocator, Allocator, Text) anyerror!T,
) !void {
    const copy = try gpa.dupe(u8, input);
    defer gpa.free(copy);

    var result_arena = std.heap.ArenaAllocator.init(gpa);
    defer result_arena.deinit();
    var scratch_arena = std.heap.ArenaAllocator.init(gpa);
    defer scratch_arena.deinit();

    const actual = try decodeFn(result_arena.allocator(), scratch_arena.allocator(), copy);
    _ = scratch_arena.reset(.free_all);
    @memset(copy, '?');

    if (!eqlValue(T, expected, actual)) return error.ValueMismatch;
}

pub fn checkCaseVariant(
    comptime T: type,
    comptime variant: read.Path,
    expected: T,
    input: Text,
    gpa: Allocator,
) !void {
    const Adapter = struct {
        fn decode(res: Allocator, scr: Allocator, raw: Text) anyerror!T {
            return read.run(T, variant, res, scr, raw, null, null);
        }
    };
    return checkCaseWithDecoder(T, expected, input, gpa, Adapter.decode);
}

pub fn checkCaseAllVariants(
    comptime T: type,
    expected: T,
    input: Text,
    gpa: Allocator,
) !void {
    inline for (all_variants) |variant| {
        try checkCaseVariant(T, variant, expected, input, gpa);
    }
}

pub fn generateCaseBytes(
    comptime T: type,
    comptime band: Band,
    seed: u64,
    index: usize,
    arena: Allocator,
    opts: RenderOptions,
) !struct { value: T, bytes: Text } {
    var src = PrngSource.forCase(seed, band, index);
    const value = try generate(T, band, &src, arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    try renderWithOptions(T, value, &src, &out.writer, opts);
    return .{ .value = value, .bytes = out.written() };
}

// --- Tests ---

test "replay: same seed gives identical bytes, different seed differs, single case matches" {
    const t = std.testing;
    var a1 = std.heap.ArenaAllocator.init(t.allocator);
    defer a1.deinit();
    var a2 = std.heap.ArenaAllocator.init(t.allocator);
    defer a2.deinit();
    var a3 = std.heap.ArenaAllocator.init(t.allocator);
    defer a3.deinit();

    const seed_a: u64 = 0x1234_5678_9abc_def0;
    const seed_b: u64 = 0xfedc_ba98_7654_3210;

    inline for (all_bands) |band| {
        const T = band.Type();
        const c1 = try generateCaseBytes(T, band, seed_a, 0, a1.allocator(), .{});
        const c2 = try generateCaseBytes(T, band, seed_a, 0, a2.allocator(), .{});
        const c3 = try generateCaseBytes(T, band, seed_b, 0, a3.allocator(), .{});
        try t.expectEqualStrings(c1.bytes, c2.bytes);
        try t.expect(eqlValue(T, c1.value, c2.value));
        // Across the profile, different seeds produce different bytes (at least for non-trivial bands)
        if (band == .review_typical or band == .text_prose) {
            try t.expect(!std.mem.eql(u8, c1.bytes, c3.bytes));
        }
    }

    // Single-case regeneration at index 7 matches
    const single1 = try generateCaseBytes(Review, .review_small, seed_a, 7, a1.allocator(), .{});
    const single2 = try generateCaseBytes(Review, .review_small, seed_a, 7, a2.allocator(), .{});
    try t.expectEqualStrings(single1.bytes, single2.bytes);
}

test "byte bound: total generated bytes stay under max_total_bytes across seeds" {
    const t = std.testing;
    for ([_]u64{ 1, 42, 99999 }) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var total: usize = 0;
        inline for (all_bands) |band| {
            const T = band.Type();
            for (0..band.caseCount()) |i| {
                const c = try generateCaseBytes(T, band, seed, i, arena.allocator(), .{});
                try t.expect(c.bytes.len <= band.byteCeiling());
                total += c.bytes.len;
            }
        }
        try t.expect(total <= max_total_bytes);
    }
}

test "variation coverage: fixed seed hits every varied property at least once" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const seed: u64 = 20261213;

    var saw_empty_array = false;
    var saw_nonempty_array = false;
    var saw_unicode = false;
    var saw_escape = false;
    var saw_surrogate = false;
    var saw_null = false;
    var saw_omitted_email = false;
    var saw_negative = false;
    var saw_exponent = false;
    var saw_late_tag = false;
    var saw_compact = false;
    var saw_indented = false;

    inline for (all_bands) |band| {
        const T = band.Type();
        for (0..band.caseCount()) |i| {
            const c = try generateCaseBytes(T, band, seed, i, arena.allocator(), .{});
            const b = c.bytes;
            if (std.mem.indexOf(u8, b, "[]") != null) saw_empty_array = true;
            if (band == .review_small and c.value.findings.len > 0) saw_nonempty_array = true;
            for (b) |ch| {
                if (ch >= 0x80) saw_unicode = true;
            }
            if (std.mem.indexOf(u8, b, "\\n") != null or std.mem.indexOf(u8, b, "\\\"") != null) saw_escape = true;
            if (std.mem.indexOf(u8, b, "\\ud83") != null or std.mem.indexOf(u8, b, "\\uD83") != null) saw_surrogate = true;
            if (std.mem.indexOf(u8, b, "null") != null) saw_null = true;
            if (band == .record_person and c.value.email == null and std.mem.indexOf(u8, b, "\"email\"") == null) saw_omitted_email = true;
            if (std.mem.indexOf(u8, b, ":-") != null or std.mem.indexOf(u8, b, ": -") != null or std.mem.indexOf(u8, b, "[-") != null) saw_negative = true;
            if (band == .review_small and (std.mem.indexOf(u8, b, "e-") != null or std.mem.indexOf(u8, b, "e+") != null or std.mem.indexOf(u8, b, "e0") != null)) saw_exponent = true;
            if (band == .batch and (std.mem.indexOf(u8, b, ",\"!kind\"") != null or std.mem.indexOf(u8, b, ", \"!kind\"") != null or std.mem.indexOf(u8, b, ",\n    \"!kind\"") != null)) saw_late_tag = true;
            if (std.mem.indexOfScalar(u8, b, '\n') == null and std.mem.indexOf(u8, b, ": ") == null) saw_compact = true;
            if (std.mem.indexOf(u8, b, "\n  ") != null) saw_indented = true;
        }
    }

    try t.expect(saw_empty_array);
    try t.expect(saw_nonempty_array);
    try t.expect(saw_unicode);
    try t.expect(saw_escape);
    try t.expect(saw_surrogate);
    try t.expect(saw_null);
    try t.expect(saw_omitted_email);
    try t.expect(saw_negative);
    try t.expect(saw_exponent);
    try t.expect(saw_late_tag);
    try t.expect(saw_compact);
    try t.expect(saw_indented);
}

test "every variant accepts valid generated cases and rejects shallow byte mutations without leak" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const seed: u64 = 777;

    inline for (all_bands) |band| {
        const T = band.Type();
        for (0..4) |i| {
            const c = try generateCaseBytes(T, band, seed, i, arena.allocator(), .{});
            try checkCaseAllVariants(T, c.value, c.bytes, t.allocator);
        }
        const base = try generateCaseBytes(T, band, seed, 0, arena.allocator(), .{});
        var src = PrngSource.forCase(seed, band, 999);
        inline for (std.enums.values(MutationKind)) |kind| {
            const bad = try mutateKind(base.bytes, kind, &src, t.allocator);
            defer t.allocator.free(bad);
            inline for (all_variants) |variant| {
                var diag: read.Diagnostic(T) = undefined;
                if (read.run(T, variant, t.allocator, t.allocator, bad, &diag, null)) |val| {
                    read.release(T, t.allocator, val);
                    return error.ExpectedMutationFailure;
                } else |_| {}
            }
        }
    }
}

test "scanned compact selection edge and checked narrow counts (no large allocation)" {
    const t = std.testing;
    const max_u32: u64 = std.math.maxInt(u32);
    const over_u32: u64 = max_u32 + 1;

    comptime {
        if (read.selectPath(.scanned, 0) != .scanned) @compileError("expected .scanned at 0");
        if (read.selectPath(.scanned, max_u32) != .scanned) @compileError("expected .scanned at maxInt(u32)");
        if (read.selectPath(.scanned, over_u32) != .direct) @compileError("expected .direct above maxInt(u32)");
        if (read.selectPath(.direct, max_u32) != .direct) @compileError("expected .direct at maxInt(u32)");
        if (read.selectPath(.direct, over_u32) != .direct) @compileError("expected .direct above maxInt(u32)");
    }

    try t.expectEqual(read.Path.scanned, read.selectPath(.scanned, max_u32));
    try t.expectEqual(read.Path.direct, read.selectPath(.scanned, over_u32));
    try t.expectEqual(read.Path.direct, read.selectPath(.direct, max_u32));
    try t.expectEqual(read.Path.direct, read.selectPath(.direct, over_u32));

    try t.expectEqual(@as(u32, std.math.maxInt(u32)), try read.checkedOffset(max_u32));
    try t.expectError(error.Overflow, read.checkedOffset(over_u32));
    try t.expectEqual(@as(u32, std.math.maxInt(u32)), try read.checkedIncrement(std.math.maxInt(u32) - 1));
    try t.expectError(error.Overflow, read.checkedIncrement(std.math.maxInt(u32)));

    const batch_info = comptime read.inspect(Batch);
    try t.expectEqual(@as(usize, 8), try batch_info.metadataBytes(1, 1));
    try t.expectError(error.Overflow, batch_info.metadataBytes(std.math.maxInt(usize), 1));
}

test "negative control: borrowed input string is caught before timing" {
    const t = std.testing;
    const expected: Text = "borrowed check";
    const input = "\"borrowed check\"";
    const BorrowedDecoder = struct {
        fn decode(_: Allocator, _: Allocator, raw: Text) anyerror!Text {
            return raw[1 .. raw.len - 1];
        }
    };
    try t.expectError(error.ValueMismatch, checkCaseWithDecoder(Text, expected, input, t.allocator, BorrowedDecoder.decode));
}

test "fixed rejection table returns errors with path and offset without panic or leak" {
    const t = std.testing;
    const Case = struct { input: Text, expected_err: anyerror, want_offset: bool, path_len: usize };
    const person_cases = [_]Case{
        .{ .input = "{!}", .expected_err = error.SyntaxError, .want_offset = true, .path_len = 0 },
        .{ .input = "{\"name\":\"a\",\"age\":1} trailing", .expected_err = error.SyntaxError, .want_offset = true, .path_len = 0 },
        .{ .input = "{\"name\":\"a\",\"age\":1,\"age\":2}", .expected_err = error.DuplicateField, .want_offset = true, .path_len = 0 },
        .{ .input = "{\"name\":\"a\",\"\\u0061ge\":1,\"age\":2}", .expected_err = error.DuplicateField, .want_offset = true, .path_len = 0 },
        .{ .input = "{\"name\":\"a\",\"age\":1,\"extra\":true}", .expected_err = error.UnknownField, .want_offset = true, .path_len = 0 },
        .{ .input = "{\"name\":\"a\"}", .expected_err = error.MissingField, .want_offset = true, .path_len = 1 },
        .{ .input = "{\"name\":\"a\",\"age\":\"bad\"}", .expected_err = error.WrongType, .want_offset = true, .path_len = 1 },
        .{ .input = "{\"name\":\"a\",\"age\":999999999999999999999}", .expected_err = error.Overflow, .want_offset = true, .path_len = 1 },
    };
    const review_cases = [_]Case{
        .{
            .input = "{\"summary\":\"s\",\"recommendation\":null,\"confidence\":0.5,\"verdict\":\"accept\",\"approved\":true,\"findings\":[{\"message\":\"m\",\"line\":1}],\"summary\":\"dup\"}",
            .expected_err = error.DuplicateField,
            .want_offset = true,
            .path_len = 0,
        },
        .{
            .input = "{\"summary\":\"s\",\"recommendation\":null,\"confidence\":0.5,\"verdict\":\"accept\",\"approved\":true,\"findings\":[{\"message\":\"ok\",\"line\":1},{\"message\":\"bad\",\"line\":4294967296}]}",
            .expected_err = error.Overflow,
            .want_offset = true,
            .path_len = 3,
        },
        .{
            .input = "{\"summary\":\"s\",\"recommendation\":null,\"confidence\":0.5,\"verdict\":\"accept\",\"approved\":true,\"findings\":[{\"message\":\"ok\",\"line\":1},{\"message\":\"neg\",\"line\":-1}]}",
            .expected_err = error.Overflow,
            .want_offset = true,
            .path_len = 3,
        },
    };
    const batch_cases = [_]Case{
        .{ .input = "{\"events\":[{\"!kind\":\"Created\",\"name\":\"a\",\"!kind\":\"Created\"}]}", .expected_err = error.DuplicateField, .want_offset = true, .path_len = 2 },
        .{ .input = "{\"events\":[{\"name\":\"a\",\"!kind\":\"Created\",\"\\u0021kind\":\"Created\"}]}", .expected_err = error.DuplicateField, .want_offset = true, .path_len = 2 },
        .{ .input = "{\"events\":[{\"name\":\"a\",\"!kind\":\"Created\",\"name\":\"b\"}]}", .expected_err = error.DuplicateField, .want_offset = true, .path_len = 2 },
    };
    const ints_cases = [_]Case{
        .{ .input = "[1,2147483648]", .expected_err = error.Overflow, .want_offset = true, .path_len = 1 },
        .{ .input = "[1,-2147483649]", .expected_err = error.Overflow, .want_offset = true, .path_len = 1 },
    };
    const checkTable = struct {
        fn run(comptime T: type, comptime variant: read.Path, cases: []const Case) !void {
            for (cases) |tc| {
                var diag: read.Diagnostic(T) = undefined;
                const res = read.run(T, variant, t.allocator, t.allocator, tc.input, &diag, null);
                try t.expectError(tc.expected_err, res);
                if (tc.want_offset) try t.expect(diag.byte_offset != null);
                try t.expectEqual(tc.path_len, diag.path().len);
            }
        }
    }.run;
    inline for (all_variants) |variant| {
        try checkTable(Person, variant, &person_cases);
        try checkTable(Review, variant, &review_cases);
        try checkTable(Batch, variant, &batch_cases);
        try checkTable([]const i32, variant, &ints_cases);
    }
}

test "exhaustive allocation failure on small allocating cases" {
    const t = std.testing;
    const review_json =
        \\{"summary":"ok","recommendation":"fix","confidence":0.5,"verdict":"accept","approved":true,"findings":[{"message":"m","line":1}]}
    ;
    const batch_json =
        \\{"events":[{"name":"a","!kind":"Created"},{"!kind":"Deleted","id":"b"}]}
    ;
    const ints_json = "[1,2,3,4]";
    const text_json = "\"hello\\nworld\"";

    inline for (all_variants) |variant| {
        try t.checkAllAllocationFailures(t.allocator, struct {
            fn f(a: Allocator) !void {
                const v = try read.run(Review, variant, a, a, review_json, null, null);
                read.release(Review, a, v);
            }
        }.f, .{});
        try t.checkAllAllocationFailures(t.allocator, struct {
            fn f(a: Allocator) !void {
                const v = try read.run(Batch, variant, a, a, batch_json, null, null);
                read.release(Batch, a, v);
            }
        }.f, .{});
        try t.checkAllAllocationFailures(t.allocator, struct {
            fn f(a: Allocator) !void {
                const v = try read.run([]const i32, variant, a, a, ints_json, null, null);
                read.release([]const i32, a, v);
            }
        }.f, .{});
        try t.checkAllAllocationFailures(t.allocator, struct {
            fn f(a: Allocator) !void {
                const v = try read.run(Text, variant, a, a, text_json, null, null);
                read.release(Text, a, v);
            }
        }.f, .{});
    }
}

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    const gpa = std.testing.allocator;
    var src = SmithSource.init(smith);

    // Pick a band (keep fuzz cases small/fast by choosing among the smaller bands)
    const band_idx = src.index(6);
    const do_mutate = src.boolean();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    switch (band_idx) {
        0 => try fuzzBand(Review, .review_small, &src, do_mutate, a, gpa),
        1 => try fuzzBand(Batch, .batch, &src, do_mutate, a, gpa),
        2 => try fuzzBand(Person, .record_person, &src, do_mutate, a, gpa),
        3 => try fuzzBand(Config, .record_config, &src, do_mutate, a, gpa),
        4 => try fuzzBand([]const i32, .integers, &src, do_mutate, a, gpa),
        else => try fuzzBand(Text, .text_prose, &src, do_mutate, a, gpa),
    }
}

fn fuzzBand(
    comptime T: type,
    comptime band: Band,
    src: *SmithSource,
    do_mutate: bool,
    arena: Allocator,
    gpa: Allocator,
) !void {
    const val = try generate(T, band, src, arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render(T, val, src, &out.writer);
    const bytes = out.written();

    if (!do_mutate) {
        try checkCaseAllVariants(T, val, bytes, gpa);
    } else {
        const mutated = try mutate(bytes, src, gpa);
        defer gpa.free(mutated);
        inline for (all_variants) |variant| {
            var diag: read.Diagnostic(T) = undefined;
            if (read.run(T, variant, gpa, gpa, mutated, &diag, null)) |decoded| {
                read.release(T, gpa, decoded);
                return error.ExpectedMutationFailure;
            } else |_| {}
        }
    }
}

test "fuzz decoder on generated valid and mutated cases" {
    try std.testing.fuzz({}, fuzzOne, .{
        .corpus = &.{
            "\x00\x00\x01\x02\x03\x04\x05\x06",
            "\x01\x01\x02\x03\x04\x05\x06\x07",
            "\x02\x00\x03\x04\x05\x06\x07\x08",
            "\x03\x01\x04\x05\x06\x07\x08\x09",
        },
    });
}
