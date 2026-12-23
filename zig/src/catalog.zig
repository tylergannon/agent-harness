//! Model spellings from the shared, embedded catalog.
const std = @import("std");
const codec = @import("agent").codec;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

pub const Route = enum { codex, claude, @"codex-app-server", agy, pi };

const Member = struct {
    version: []const u8,
    provider: Route,
    id: []const u8,
    historical: ?bool = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

const Family = struct {
    name: []const u8,
    latest: []const u8,
    members: []const Member,

    fn member(self: Family, version: []const u8) ?Member {
        for (self.members) |entry| {
            if (eql(u8, entry.version, version)) return entry;
        }
        return null;
    }
};

pub const ModelInfo = struct {
    context_window: ?u64 = null,
    max_input_tokens: ?u64 = null,
    max_output_tokens: ?u64 = null,
    capabilities: ?[]const []const u8 = null,
    price_per_million_tokens: ?struct { input: f64, output: f64 } = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

// The codec rejects unknown keys, so this lists every field of models.json.
const Catalog = @This();
version: u32,
sha256: []const u8,
source: struct { repository: []const u8, commit: []const u8, package: []const u8 },
sources: []const []const u8,
families: []const Family,
models: codec.Map(codec.Map(ModelInfo)),

/// The catalog's strings live in `arena`. `gpa` holds decoding scratch only.
pub fn load(arena: std.mem.Allocator, gpa: std.mem.Allocator) !Catalog {
    const Codec = codec.Codec(Catalog);
    var ws: Codec.Workspace = .init(gpa);
    defer ws.deinit();
    return Codec.decodeWithWorkspace(arena, &ws, @embedFile("catalog"), null);
}

pub const Shorthand = struct {
    member: Member,
    family: []const u8,
    unversioned: bool,
};

pub const HistoricalFamily = struct {
    name: []const u8,
    latest: []const u8,
};

/// Returns the family when `name` refers to an unversioned historical family.
pub fn historicalFamily(self: Catalog, name: []const u8) ?HistoricalFamily {
    for (self.families) |family| {
        const latest = family.member(family.latest) orelse @panic("catalog family has no latest member");
        const claude_short = latest.provider == .claude and startsWith(u8, name, "claude-") and
            eql(u8, name["claude-".len..], family.name);
        if (eql(u8, name, family.name) or claude_short) {
            if (latest.historical orelse false) return .{ .name = family.name, .latest = family.latest };
            return null;
        }
    }
    return null;
}

/// A historical model needs its version spelled out.
pub fn shorthand(self: Catalog, name: []const u8) ?Shorthand {
    for (self.families) |family| {
        const latest = family.member(family.latest) orelse @panic("catalog family has no latest member");
        const claude_short = latest.provider == .claude and startsWith(u8, name, "claude-") and
            eql(u8, name["claude-".len..], family.name);
        if (eql(u8, name, family.name) or claude_short) {
            if (latest.historical orelse false) return null;
            return .{ .member = latest, .family = family.name, .unversioned = true };
        }
        if (name.len <= family.name.len or name[family.name.len] != '-' or !startsWith(u8, name, family.name)) continue;
        if (family.member(name[family.name.len + 1 ..])) |exact| {
            return .{ .member = exact, .family = family.name, .unversioned = false };
        }
    }
    return null;
}

pub fn modelInfo(self: Catalog, provider: []const u8, model_id: []const u8) ?ModelInfo {
    const table = self.models.get(provider) orelse return null;
    const info = table.get(model_id) orelse return null;
    return info.*;
}

pub fn nativeRoute(self: Catalog, id: []const u8) ?Route {
    for (self.families) |family| {
        for (family.members) |member| {
            if (eql(u8, id, member.id)) return member.provider;
        }
    }
    if (startsWith(u8, id, "claude-")) return .claude;
    if (startsWith(u8, id, "gemini-")) return .agy;
    if (startsWith(u8, id, "diffusion/")) return .pi;
    if (startsWith(u8, id, "gpt-")) return .codex;
    inline for (.{ "o1", "o3", "o4" }) |prefix| {
        if (eql(u8, id, prefix) or startsWith(u8, id, prefix ++ "-")) return .codex;
    }
    return null;
}

test "embedded catalog resolves active families and requires a version for historical ones" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const catalog = try load(arena.allocator(), testing.allocator);
    for ([_][]const u8{ "flash", "pro" }) |name| {
        try testing.expect(catalog.shorthand(name) == null);
        const hist = catalog.historicalFamily(name) orelse return error.TestExpectedEqual;
        try testing.expectEqualStrings(name, hist.name);
    }
    try testing.expect(catalog.historicalFamily("sol") == null);
    try testing.expect(catalog.historicalFamily("flash-3.8") == null);

    const flash = catalog.shorthand("flash-3.8").?;
    try testing.expectEqualStrings("gemini-3.8-flash-medium", flash.member.id);
    try testing.expect(!flash.unversioned);
    for ([_][2][]const u8{ .{ "sol", "sol" }, .{ "claude-fable", "fable" } }) |case| {
        const active = catalog.shorthand(case[0]).?;
        try testing.expectEqualStrings(case[1], active.family);
        try testing.expect(active.unversioned);
    }
}
