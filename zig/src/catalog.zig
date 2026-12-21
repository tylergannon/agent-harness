//! Model spellings from the shared, embedded catalog.
const std = @import("std");
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

pub const Route = enum { codex, claude, @"codex-app-server", agy, pi };

const Member = struct {
    version: []const u8,
    provider: Route,
    id: []const u8,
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

const Catalog = @This();
families: []const Family,

pub fn load(arena: std.mem.Allocator) !Catalog {
    return std.json.parseFromSliceLeaky(Catalog, arena, @embedFile("catalog"), .{ .ignore_unknown_fields = true });
}

pub const Shorthand = struct {
    member: Member,
    family: []const u8,
    unversioned: bool,
};

pub fn shorthand(self: Catalog, name: []const u8) ?Shorthand {
    for (self.families) |family| {
        const latest = family.member(family.latest) orelse @panic("catalog family has no latest member");
        const claude_short = latest.provider == .claude and startsWith(u8, name, "claude-") and
            eql(u8, name["claude-".len..], family.name);
        if (eql(u8, name, family.name) or claude_short) {
            return .{ .member = latest, .family = family.name, .unversioned = true };
        }
        if (name.len <= family.name.len or name[family.name.len] != '-' or !startsWith(u8, name, family.name)) continue;
        if (family.member(name[family.name.len + 1 ..])) |exact| {
            return .{ .member = exact, .family = family.name, .unversioned = false };
        }
    }
    return null;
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
