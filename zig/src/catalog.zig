//! Offline 16-family model catalog matching `crates/agent-harness/catalog/go-catalog.json`.
//!
//! Pure Zig, zero heap allocation for all static lookups and model resolution.
//! Returned `Model` slices borrow either static comptime literals from the
//! embedded catalog or the caller's `name` / `pins` slices.

const std = @import("std");
const codec = @import("codec");
const types = @import("types.zig");

pub const Provider = types.Provider;
pub const Transport = types.Transport;

/// Where the embedded offline catalog baseline originated.
pub const Provenance = struct {
    repository: []const u8,
    commit: []const u8,
    package: []const u8,
};

pub const provenance: Provenance = .{
    .repository = "https://github.com/tylergannon/agent-harness-go",
    .commit = "ba037125f8fc0b9edf81c5d40245c9078fce58b8",
    .package = "modelcatalog",
};

/// Starter default shorthand model for shell invocations.
pub const default_model: []const u8 = "sol";

/// A versioned member within a model family.
pub const Member = struct {
    version: []const u8,
    provider: Provider,
    id: []const u8,
    historical: bool = false,
};

/// A built-in model family entry.
pub const Family = struct {
    name: []const u8,
    latest: []const u8,
    members: []const Member,

    /// Returns the newest member of this family.
    pub fn latestMember(self: Family) Member {
        for (self.members) |m| {
            if (std.mem.eql(u8, m.version, self.latest)) return m;
        }
        unreachable;
    }

    /// Returns the member matching `version`, or `null` if unknown.
    pub fn findVersion(self: Family, version: []const u8) ?Member {
        if (version.len == 0) return self.latestMember();
        for (self.members) |m| {
            if (std.mem.eql(u8, m.version, version)) return m;
        }
        return null;
    }
};

/// A resolved provider-native model selection.
pub const Model = struct {
    /// Family shorthand, or `""` for a direct native ID outside the catalog.
    family: []const u8 = "",
    /// Family version, or `""` when unknown or pinned to a non-catalog ID.
    version: []const u8 = "",
    /// Selected provider route.
    provider: Provider,
    /// Provider-native model identifier.
    id: []const u8,
    /// Whether the member lacks a verified current native target.
    historical: bool = false,
};

/// Why a model name could not be resolved.
pub const ResolveError = error{
    /// Name is empty or contains whitespace or NUL.
    InvalidName,
    /// An unversioned Antigravity family has no verified current target.
    HistoricalAlias,
    /// A catalog shorthand selects a provider incompatible with `--provider`.
    ProviderConflict,
    /// Name is not a catalog shorthand and has no recognized native prefix.
    AmbiguousModel,
};

/// Optional zero-allocation diagnostic populated on `ResolveError`.
pub const ResolveFailure = struct {
    pub const Kind = enum {
        invalid_name,
        historical_alias,
        provider_conflict,
        ambiguous_model,
    };

    kind: Kind,
    name: []const u8,
    selected_provider: ?Provider = null,
    requested_provider: ?Provider = null,

    pub fn formatMessage(self: ResolveFailure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.kind) {
            .invalid_name => try writer.writeAll("expected a model name without whitespace"),
            .historical_alias => try writer.print(
                "Antigravity alias \"{s}\" has no verified current target; choose an exact ID from agy models or pin the family in aliases",
                .{self.name},
            ),
            .provider_conflict => try writer.print(
                "model alias \"{s}\" selects {s}, conflicting with --provider {s}",
                .{
                    self.name,
                    if (self.selected_provider) |p| providerName(p) else "unknown",
                    if (self.requested_provider) |p| providerName(p) else "unknown",
                },
            ),
            .ambiguous_model => try writer.print(
                "ambiguous model \"{s}\": choose --provider codex, codex-app-server, claude, agy, or pi, or select a configured --router",
                .{self.name},
            ),
        }
    }
};

/// All 16 built-in model families in sorted alphabetical order, matching
/// `crates/agent-harness/catalog/go-catalog.json`.
pub const families: []const Family = &.{
    .{
        .name = "astra",
        .latest = "6.3",
        .members = &.{
            .{ .version = "6", .provider = .codex, .id = "gpt-6-astra" },
            .{ .version = "6.2", .provider = .codex, .id = "gpt-6.2-astra" },
            .{ .version = "6.3", .provider = .codex, .id = "gpt-6.3-astra" },
        },
    },
    .{
        .name = "deepseek-flash",
        .latest = "4.1",
        .members = &.{
            .{ .version = "4.1", .provider = .pi, .id = "diffusion/deepseek-4.1-flash" },
        },
    },
    .{
        .name = "fable",
        .latest = "5.2",
        .members = &.{
            .{ .version = "5", .provider = .claude, .id = "claude-fable-5" },
            .{ .version = "5.1", .provider = .claude, .id = "claude-fable-5-1" },
            .{ .version = "5.2", .provider = .claude, .id = "claude-fable-5-2" },
        },
    },
    .{
        .name = "flash",
        .latest = "3.8",
        .members = &.{
            .{ .version = "3.6", .provider = .agy, .id = "gemini-3.6-flash-medium", .historical = true },
            .{ .version = "3.7", .provider = .agy, .id = "gemini-3.7-flash-medium", .historical = true },
            .{ .version = "3.8", .provider = .agy, .id = "gemini-3.8-flash-medium", .historical = true },
        },
    },
    .{
        .name = "glm",
        .latest = "5.3",
        .members = &.{
            .{ .version = "5.3", .provider = .pi, .id = "diffusion/glm-5.3" },
        },
    },
    .{
        .name = "glm-flash",
        .latest = "5.3",
        .members = &.{
            .{ .version = "5.3", .provider = .pi, .id = "diffusion/glm-5.3-flash" },
        },
    },
    .{
        .name = "glm-vision",
        .latest = "5.3",
        .members = &.{
            .{ .version = "5.3", .provider = .pi, .id = "diffusion/glm-5.3-vision" },
        },
    },
    .{
        .name = "gpt",
        .latest = "6.2",
        .members = &.{
            .{ .version = "5.6", .provider = .codex, .id = "gpt-5.6-sol" },
            .{ .version = "6", .provider = .codex, .id = "gpt-6-sol" },
            .{ .version = "6.1", .provider = .codex, .id = "gpt-6.1-sol" },
            .{ .version = "6.2", .provider = .codex, .id = "gpt-6.2-sol" },
        },
    },
    .{
        .name = "haiku",
        .latest = "5.5",
        .members = &.{
            .{ .version = "4.5", .provider = .claude, .id = "claude-haiku-4-5" },
            .{ .version = "5.5", .provider = .claude, .id = "claude-haiku-5-5" },
        },
    },
    .{
        .name = "luna",
        .latest = "6",
        .members = &.{
            .{ .version = "5.6", .provider = .codex, .id = "gpt-5.6-luna" },
            .{ .version = "6", .provider = .codex, .id = "gpt-6-luna" },
        },
    },
    .{
        .name = "neon",
        .latest = "4",
        .members = &.{
            .{ .version = "4", .provider = .agy, .id = "gemini-4-neon-low" },
        },
    },
    .{
        .name = "opus",
        .latest = "5.5",
        .members = &.{
            .{ .version = "4.5", .provider = .claude, .id = "claude-opus-4-5" },
            .{ .version = "4.6", .provider = .claude, .id = "claude-opus-4-6" },
            .{ .version = "4.7", .provider = .claude, .id = "claude-opus-4-7" },
            .{ .version = "4.8", .provider = .claude, .id = "claude-opus-4-8" },
            .{ .version = "5", .provider = .claude, .id = "claude-opus-5" },
            .{ .version = "5.5", .provider = .claude, .id = "claude-opus-5-5" },
        },
    },
    .{
        .name = "pro",
        .latest = "3.1",
        .members = &.{
            .{ .version = "3.1", .provider = .agy, .id = "gemini-3.1-pro-high", .historical = true },
        },
    },
    .{
        .name = "sol",
        .latest = "6.2",
        .members = &.{
            .{ .version = "5.6", .provider = .codex, .id = "gpt-5.6-sol" },
            .{ .version = "6", .provider = .codex, .id = "gpt-6-sol" },
            .{ .version = "6.1", .provider = .codex, .id = "gpt-6.1-sol" },
            .{ .version = "6.2", .provider = .codex, .id = "gpt-6.2-sol" },
        },
    },
    .{
        .name = "sonnet",
        .latest = "5.5",
        .members = &.{
            .{ .version = "4.6", .provider = .claude, .id = "claude-sonnet-4-6" },
            .{ .version = "5", .provider = .claude, .id = "claude-sonnet-5" },
            .{ .version = "5.5", .provider = .claude, .id = "claude-sonnet-5-5" },
        },
    },
    .{
        .name = "terra",
        .latest = "6.1",
        .members = &.{
            .{ .version = "5.6", .provider = .codex, .id = "gpt-5.6-terra" },
            .{ .version = "6.1", .provider = .codex, .id = "gpt-6.1-terra" },
        },
    },
};

comptime {
    if (families.len != 16) @compileError("expected exactly 16 catalog families");
    for (families, 0..) |fam, i| {
        if (fam.name.len == 0) @compileError("empty family name");
        if (fam.members.len == 0) @compileError("family has no members");
        if (i > 0 and std.mem.order(u8, families[i - 1].name, fam.name) != .lt) {
            @compileError("catalog families must be strictly sorted by name");
        }
        var found_latest = false;
        for (fam.members, 0..) |m, j| {
            if (m.version.len == 0 or m.id.len == 0) @compileError("empty member version or id");
            if (std.mem.eql(u8, m.version, fam.latest)) found_latest = true;
            for (fam.members[0..j]) |prev| {
                if (std.mem.eql(u8, prev.version, m.version)) {
                    @compileError("duplicate member version in family");
                }
            }
        }
        if (!found_latest) @compileError("family latest version missing from members");
    }
}

/// Parses a provider route string (`codex`, `codex-app-server`, `claude`, `agy`, `pi`).
pub fn parseProvider(name: []const u8) ?Provider {
    return std.meta.stringToEnum(Provider, name);
}

/// Canonical string name of `provider`.
pub fn providerName(provider: Provider) []const u8 {
    return @tagName(provider);
}

/// Maps a `Provider` route to its native `Transport`.
pub fn defaultTransport(provider: Provider) Transport {
    return switch (provider) {
        .codex => .@"codex-exec",
        .@"codex-app-server" => .@"codex-app-server",
        .claude => .claude,
        .agy => .agy,
        .pi => .pi,
    };
}

/// Built-in starter default model setting for each provider (matching `starter-config.json`).
pub fn providerDefaultModel(provider: Provider) []const u8 {
    return switch (provider) {
        .codex => "sol",
        .@"codex-app-server" => "sol",
        .claude => "sonnet",
        .agy => "gemini-4-neon-low",
        .pi => "deepseek-flash",
    };
}

/// Returns `true` if `name` contains whitespace or a NUL byte.
pub fn hasInvalidNameChar(name: []const u8) bool {
    for (name) |c| {
        switch (c) {
            ' ', '\t', '\r', '\n', 0 => return true,
            else => {},
        }
    }
    return false;
}

/// Returns `true` if `name` is non-empty and free of whitespace/NUL.
pub fn isValidName(name: []const u8) bool {
    return name.len > 0 and !hasInvalidNameChar(name);
}

/// Looks up a built-in family entry by exact unversioned name.
pub fn findFamily(name: []const u8) ?*const Family {
    for (families) |*fam| {
        if (fam.name.len == name.len and std.mem.eql(u8, fam.name, name)) {
            return fam;
        }
    }
    return null;
}

/// Returns the newest member of `name` when `version` is empty, or the
/// specific versioned member when `version` is non-empty.
pub fn family(name: []const u8, version: []const u8) ?Model {
    const fam = findFamily(name) orelse return null;
    const m = fam.findVersion(version) orelse return null;
    return .{
        .family = fam.name,
        .version = m.version,
        .provider = m.provider,
        .id = m.id,
        .historical = m.historical,
    };
}

/// Returns all static members of `name`, or an empty slice if unknown.
pub fn members(name: []const u8) []const Member {
    const fam = findFamily(name) orelse return &.{};
    return fam.members;
}

/// Looks up a catalog member by exact provider-native ID.
/// If multiple families share a native ID (such as `gpt` and `sol`), returns
/// the first family in sorted alphabetical order.
pub fn findById(id: []const u8) ?Model {
    for (families) |fam| {
        for (fam.members) |m| {
            if (m.id.len == id.len and std.mem.eql(u8, m.id, id)) {
                return .{
                    .family = fam.name,
                    .version = m.version,
                    .provider = m.provider,
                    .id = m.id,
                    .historical = m.historical,
                };
            }
        }
    }
    return null;
}

/// Recognizes an unversioned or versioned shorthand (`sol`, `sol-6.1`,
/// `deepseek-flash-4.1`, `sonnet-`). Claude families may also carry the
/// `claude-` prefix (`claude-sonnet`, `claude-fable`).
pub fn alias(name: []const u8) ?Model {
    if (std.mem.startsWith(u8, name, "claude-")) {
        const short = name["claude-".len..];
        const fam = findFamily(short) orelse return null;
        const latest = fam.latestMember();
        if (latest.provider != .claude) return null;
        return .{
            .family = fam.name,
            .version = latest.version,
            .provider = latest.provider,
            .id = latest.id,
            .historical = latest.historical,
        };
    }

    if (family(name, "")) |m| {
        return m;
    }

    // Try each `family-version` split from left to right (zero allocation).
    // An empty version suffix (e.g. `sonnet-`) selects the family's latest member.
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, name, pos, '-')) |dash| {
        const fam_name = name[0..dash];
        const version = name[dash + 1 ..];
        if (family(fam_name, version)) |m| {
            return m;
        }
        pos = dash + 1;
    }
    return null;
}

/// Infers the direct provider route from a recognized native model ID prefix.
pub fn nativeProvider(id: []const u8) ?Provider {
    if (std.mem.startsWith(u8, id, "claude-")) return .claude;
    if (std.mem.startsWith(u8, id, "gemini-")) return .agy;
    if (std.mem.startsWith(u8, id, "diffusion/")) return .pi;
    if (std.mem.startsWith(u8, id, "gpt-")) return .codex;
    for ([_][]const u8{ "o1", "o3", "o4" }) |prefix| {
        if (std.mem.eql(u8, id, prefix)) return .codex;
        if (id.len > prefix.len and std.mem.startsWith(u8, id, prefix) and id[prefix.len] == '-') {
            return .codex;
        }
    }
    return null;
}

/// Resolves a model shorthand or native ID with optional provider constraint
/// and single-hop per-family alias pins.
///
/// An explicit provider passes unrecognized native IDs through for adapter
/// validation; recognized shorthands are reserved to their owning provider
/// (with `codex-app-server` accepted for `codex` shorthands).
pub fn resolve(
    name: []const u8,
    requested_provider: ?Provider,
    pins: ?codec.Map([]const u8),
) ResolveError!Model {
    return resolveDetailed(name, requested_provider, pins, null);
}

/// Like `resolve`, additionally writing structured failure context into
/// `failure` when returning a `ResolveError`.
pub fn resolveDetailed(
    name: []const u8,
    requested_provider: ?Provider,
    pins: ?codec.Map([]const u8),
    failure: ?*ResolveFailure,
) ResolveError!Model {
    if (!isValidName(name)) {
        if (failure) |f| f.* = .{ .kind = .invalid_name, .name = name };
        return error.InvalidName;
    }

    if (alias(name)) |matched| {
        var m = matched;
        const unversioned = std.mem.eql(u8, name, m.family) or
            (std.mem.startsWith(u8, name, "claude-") and std.mem.eql(u8, name["claude-".len..], m.family));

        if (unversioned) {
            if (pins) |pin_map| {
                if (pin_map.get(m.family)) |pin_ptr| {
                    const pin = pin_ptr.*;
                    if (pin.len > 0) {
                        m.id = pin;
                        m.version = "";
                        m.historical = false;
                        for (members(m.family)) |member| {
                            if (std.mem.eql(u8, member.id, pin)) {
                                m.version = member.version;
                                m.historical = member.historical;
                                break;
                            }
                        }
                    }
                }
            }
        }

        if (m.historical and std.mem.eql(u8, name, m.family)) {
            if (failure) |f| f.* = .{ .kind = .historical_alias, .name = name };
            return error.HistoricalAlias;
        }

        if (requested_provider) |req_p| {
            const compatible = (req_p == m.provider) or
                (req_p == .@"codex-app-server" and m.provider == .codex);
            if (!compatible) {
                if (failure) |f| f.* = .{
                    .kind = .provider_conflict,
                    .name = name,
                    .selected_provider = m.provider,
                    .requested_provider = req_p,
                };
                return error.ProviderConflict;
            }
            m.provider = req_p;
        }
        return m;
    }

    const resolved_provider = requested_provider orelse nativeProvider(name) orelse {
        if (failure) |f| f.* = .{ .kind = .ambiguous_model, .name = name };
        return error.AmbiguousModel;
    };

    return .{
        .family = "",
        .version = "",
        .provider = resolved_provider,
        .id = name,
        .historical = false,
    };
}
