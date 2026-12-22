//! Local selection for the CLI. The harness library receives resolved options.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Config = @import("config.zig");
const Catalog = @import("catalog.zig");

pub const Request = struct {
    provider: ?Catalog.Route = null,
    model: ?[]const u8 = null,
    role: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    access: ?agent.Access = null,
};

pub const Caller = enum {
    claude,
    codex,
    agy,
    pi,
    shell,
    @"conflicting-markers",

    pub fn detect(env: *const std.process.Environ.Map) Caller {
        if (env.get("AGENT_CALLER")) |name| {
            if (std.meta.stringToEnum(Caller, name)) |caller| {
                if (caller != .@"conflicting-markers") return caller;
            }
        }
        const claude = flagged(env, "CLAUDECODE") or
            Config.nonempty(env.get("CLAUDE_CODE_SESSION_ID")) != null;
        const codex = Config.nonempty(env.get("CODEX_THREAD_ID")) != null;
        const agy = flagged(env, "ANTIGRAVITY_AGENT");
        const active = @as(u2, @intFromBool(claude)) + @intFromBool(codex) + @intFromBool(agy);
        if (active > 1) return .@"conflicting-markers";
        if (claude) return .claude;
        if (codex) return .codex;
        if (agy) return .agy;
        return .shell;
    }

    fn flagged(env: *const std.process.Environ.Map, name: []const u8) bool {
        const value = Config.nonempty(env.get(name)) orelse return false;
        return !std.mem.eql(u8, value, "0");
    }
};

pub const Decision = struct {
    provider: store.Provider,
    transport: std.meta.Tag(agent.AgentHarness),
    model: []const u8,
    effort: ?agent.Effort,
    access: agent.Access,
    caller: Caller,
    role: ?[]const u8,
    source: []const u8,
    provider_source: []const u8,
    effort_source: []const u8,
    access_source: []const u8,
    pin_source: ?[]const u8,

    pub const json_schema = .{
        .require_nullable_fields = false,
        .fields = .{ .effort = .{ .required = true } },
    };
};

fn Setting(comptime T: type) type {
    return struct { value: T, source: []const u8 };
}

const Text = Setting([]const u8);
const Access = Setting(agent.Access);
const Effort = Setting(?agent.Effort);

const Model = struct {
    provider: store.Provider,
    id: []const u8,
    provider_source: []const u8,
    pin_source: ?[]const u8,
};

pub const Resolver = struct {
    file: Config.File,
    config: Config,
    catalog: Catalog,

    pub fn load(file: Config.File, io: std.Io, gpa: std.mem.Allocator) !Resolver {
        const config = try file.load(io, gpa);
        const catalog = try Catalog.load(file.arena, gpa);
        try config.validate(file, catalog);
        return .{ .file = file, .config = config, .catalog = catalog };
    }

    fn role(self: Resolver, requested: ?[]const u8) !Config.Role {
        const name = requested orelse return .{};
        const selected = Config.map(self.config.roles).get(name) orelse
            return self.file.fail(error.MissingRole, try self.file.key("roles", name, ""), "no such role", .{});
        if (selected.tools) |tools| {
            const suffix = if (tools.allow != null) ".tools.allow" else if (tools.deny != null) ".tools.deny" else return selected.*;
            return self.file.fail(error.UnsupportedToolFilter, try self.file.key("roles", name, suffix), "Zig cannot enforce role tool filters", .{});
        }
        return selected.*;
    }

    fn requestedModel(self: Resolver, req: Request, selected: Config.Role) !?Text {
        if (req.model) |value| return .{ .value = value, .source = "--model" };
        if (Config.nonempty(selected.model)) |value| {
            return .{ .value = value, .source = try self.file.key("roles", req.role.?, ".model") };
        }
        return null;
    }

    fn modelSetting(self: Resolver, req: Request, selected: Config.Role, caller: Caller) !Text {
        if (try self.requestedModel(req, selected)) |setting| return setting;
        if (req.provider) |provider| {
            const name = @tagName(provider);
            const source = try self.file.key("providers", name, "");
            const entry = Config.map(self.config.providers).get(name) orelse
                return self.file.fail(error.MissingProviderDefault, source, "missing provider default; pass --model or set this entry (--create-config creates a starter)", .{});
            return .{ .value = entry.*, .source = source };
        }
        const caller_name = @tagName(caller);
        if (Config.map(self.config.callers).get(caller_name)) |entry| {
            return .{ .value = entry.*, .source = try self.file.key("callers", caller_name, "") };
        }
        if (Config.nonempty(self.config.default)) |value| return .{ .value = value, .source = "default" };
        return self.file.fail(error.MissingDefaultModel, "default", "no configured default model; pass --model or run agent --create-config", .{});
    }

    fn model(self: Resolver, setting: Text, explicit: ?Catalog.Route) !Model {
        const name = setting.value;
        if (!Config.validName(name)) {
            return self.file.fail(error.InvalidModel, setting.source, "expected a model name without whitespace", .{});
        }
        var route = explicit;
        var id = name;
        var pin_source: ?[]const u8 = null;
        var provider_source: []const u8 = if (explicit != null) "--provider" else "native ID";
        if (self.catalog.shorthand(name)) |short| {
            const inferred = short.member.provider;
            if (explicit) |p| {
                if (p != inferred and !(p == .@"codex-app-server" and inferred == .codex)) {
                    return self.file.fail(error.ModelProviderMismatch, setting.source, "model shorthand {s} selects {t}, conflicting with --provider {t}", .{ name, inferred, p });
                }
            } else provider_source = "catalog";
            route = explicit orelse inferred;
            id = short.member.id;
            if (short.unversioned) {
                if (Config.map(self.config.aliases).get(short.family)) |pin| {
                    id = pin.*;
                    pin_source = try self.file.key("aliases", short.family, "");
                }
            }
        }
        const chosen = route orelse self.catalog.nativeRoute(id) orelse
            return self.file.fail(error.UnknownModel, setting.source, "unknown model '{f}'. Use a catalog family or version, or specify --provider for a native model ID.", .{std.ascii.hexEscape(name, .lower)});
        const provider: store.Provider = switch (chosen) {
            .codex => .codex,
            .claude => .claude,
            else => return self.file.fail(error.UnsupportedRoute, if (explicit != null) "--provider" else setting.source, "route {t} is unavailable in Zig; choose codex or claude", .{chosen}),
        };
        return .{ .provider = provider, .id = id, .provider_source = provider_source, .pin_source = pin_source };
    }

    fn accessSetting(self: Resolver, req: Request, selected: Config.Role) !Access {
        if (req.access) |value| return .{ .value = value, .source = "--access" };
        if (Config.nonempty(selected.access)) |value| {
            return .{
                .value = std.meta.stringToEnum(agent.Access, value).?,
                .source = try self.file.key("roles", req.role.?, ".access"),
            };
        }
        if (Config.nonempty(self.config.access)) |value| {
            return .{ .value = std.meta.stringToEnum(agent.Access, value).?, .source = "access" };
        }
        return .{ .value = .full, .source = "built-in" };
    }

    fn requestedEffort(self: Resolver, req: Request, selected: Config.Role) !?Effort {
        const setting: Text = if (req.effort) |value|
            .{ .value = value, .source = "--effort" }
        else if (Config.nonempty(selected.effort)) |value|
            .{ .value = value, .source = try self.file.key("roles", req.role.?, ".effort") }
        else
            return null;
        const value = if (setting.value.len == 0) null else std.meta.stringToEnum(agent.Effort, setting.value) orelse
            return self.file.fail(error.InvalidEffort, setting.source, "unknown effort {s}", .{setting.value});
        return .{ .value = value, .source = setting.source };
    }

    fn validateTurn(self: Resolver, provider: store.Provider, access: Access, effort: Effort) !void {
        if (provider != .claude) return;
        agent.Claude.validate(access.value, effort.value) catch |err| switch (err) {
            error.ClaudeWorkspaceUnsupported => return self.file.fail(err, access.source, "workspace access is available only on Codex", .{}),
            error.InvalidEffort => return self.file.fail(err, effort.source, "Claude does not support {t} effort", .{effort.value.?}),
        };
    }

    pub fn fresh(self: Resolver, req: Request, caller: Caller) !Decision {
        const selected = try self.role(req.role);
        const setting = try self.modelSetting(req, selected, caller);
        const chosen = try self.model(setting, req.provider);
        const access = try self.accessSetting(req, selected);
        const effort = try self.requestedEffort(req, selected) orelse Effort{ .value = null, .source = "provider" };
        try self.validateTurn(chosen.provider, access, effort);
        return .{
            .provider = chosen.provider,
            .transport = switch (chosen.provider) {
                .codex => .codex_exec,
                .claude => .claude,
            },
            .model = chosen.id,
            .effort = effort.value,
            .access = access.value,
            .caller = caller,
            .role = req.role,
            .source = setting.source,
            .provider_source = chosen.provider_source,
            .effort_source = effort.source,
            .access_source = access.source,
            .pin_source = chosen.pin_source,
        };
    }

    /// Resolve this turn's access and check only the identity settings supplied
    /// for this turn. The caller continues to use the saved selection.
    pub fn continued(self: Resolver, req: Request, saved: store.Selection) !agent.Access {
        const selected = try self.role(req.role);
        const saved_route: Catalog.Route = switch (saved.provider) {
            .codex => .codex,
            .claude => .claude,
        };
        if (req.provider) |requested| {
            if (requested != saved_route) {
                return self.file.fail(error.ProviderConflict, "--provider", "requested {t}, but the session uses {t}", .{ requested, saved_route });
            }
        }
        if (try self.requestedModel(req, selected)) |setting| {
            const requested = self.model(setting, saved_route) catch |err| switch (err) {
                error.ModelProviderMismatch => return self.file.fail(error.ModelConflict, setting.source, "{s} conflicts with the saved {t} route", .{ setting.value, saved_route }),
                else => return err,
            };
            if (saved.model == null or !std.mem.eql(u8, requested.id, saved.model.?)) {
                return self.file.fail(error.ModelConflict, setting.source, "{s} conflicts with the saved model {s}", .{ requested.id, saved.model orelse "(provider default)" });
            }
        }
        if (try self.requestedEffort(req, selected)) |effort| {
            if (effort.value != saved.effort) {
                const requested = if (effort.value) |value| @tagName(value) else "(provider default)";
                const previous = if (saved.effort) |value| @tagName(value) else "(provider default)";
                return self.file.fail(error.EffortConflict, effort.source, "{s} conflicts with the saved effort {s}", .{ requested, previous });
            }
        }
        const access = try self.accessSetting(req, selected);
        try self.validateTurn(saved.provider, access, .{ .value = saved.effort, .source = "saved effort" });
        return access.value;
    }
};

test "configured provider and caller defaults require model names while optional fields inherit" {
    const testing = std.testing;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    const file = try Config.File.init(try home.dir.realPathFileAlloc(io, ".", arena), arena, &diagnostic);
    try home.dir.createDir(io, ".agent", .default_dir);

    const cases = [_]struct { json: []const u8, key: []const u8 }{
        .{ .json = "{\"providers\":{\"claude\":\"\"}}", .key = "providers[\"claude\"]" },
        .{ .json = "{\"callers\":{\"codex\":\"\"}}", .key = "callers[\"codex\"]" },
    };
    for (cases) |case| {
        try home.dir.writeFile(io, .{ .sub_path = ".agent/config.json", .data = case.json });
        try testing.expectError(error.InvalidConfig, Resolver.load(file, io, testing.allocator));
        const location = try std.fmt.allocPrint(arena, "{s}: {s}:", .{ file.path, case.key });
        try testing.expectStringStartsWith(diagnostic orelse return error.MissingDiagnostic, location);
    }

    try home.dir.writeFile(io, .{
        .sub_path = ".agent/config.json",
        .data =
        \\{
        \\  "default": "",
        \\  "providers": {"claude": "claude-fable-5-2"},
        \\  "callers": {"codex": "gpt-6.2-sol"},
        \\  "roles": {"reader": {"model": "", "effort": "", "access": "read-only"}}
        \\}
        ,
    });
    const resolver = try Resolver.load(file, io, testing.allocator);
    const from_caller = try resolver.fresh(.{ .role = "reader" }, .codex);
    try testing.expectEqualStrings("gpt-6.2-sol", from_caller.model);
    try testing.expectEqual(agent.Access.@"read-only", from_caller.access);
    const from_provider = try resolver.fresh(.{ .provider = .claude, .role = "reader" }, .codex);
    try testing.expectEqualStrings("claude-fable-5-2", from_provider.model);
    try testing.expectError(error.MissingDefaultModel, resolver.fresh(.{ .role = "reader" }, .shell));
}

test "continuation ignores fresh defaults and treats supplied identity settings as assertions" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    const resolver: Resolver = .{
        .file = .{ .path = "config.json", .arena = arena, .diagnostic = &diagnostic },
        .catalog = try Catalog.load(arena, std.testing.allocator),
        .config = .{
            .default = "sol",
            .aliases = .{ .entries = &.{.{ .key = "fable", .value = "claude-fable-5-1" }} },
            .roles = .{ .entries = &.{
                .{ .key = "reader", .value = .{ .access = "read-only" } },
                .{ .key = "planner", .value = .{ .model = "fable", .effort = "low", .access = "read-only" } },
            } },
        },
    };
    const saved: store.Selection = .{
        .provider = .claude,
        .transport = .claude,
        .model = "claude-fable-5-2",
        .effort = .high,
        .workdir = "/project",
        .provider_home = "/account",
    };
    try std.testing.expectEqual(agent.Access.full, try resolver.continued(.{}, saved));
    try std.testing.expectEqual(agent.Access.@"read-only", try resolver.continued(.{ .role = "reader" }, saved));
    try std.testing.expectError(error.ModelConflict, resolver.continued(.{ .role = "planner" }, saved));
    try std.testing.expectError(error.EffortConflict, resolver.continued(.{ .role = "planner", .model = "fable-5.2" }, saved));
    try std.testing.expectError(error.EffortConflict, resolver.continued(.{ .effort = "" }, saved));
    try std.testing.expectEqual(agent.Access.@"read-only", try resolver.continued(.{
        .role = "planner",
        .model = "fable-5.2",
        .effort = "high",
    }, saved));
    try std.testing.expectError(error.ClaudeWorkspaceUnsupported, resolver.continued(.{ .role = "reader", .access = .workspace }, saved));
}

test "caller detection covers Antigravity, the override and conflicting markers" {
    const Pair = struct { []const u8, []const u8 };
    const cases = [_]struct { env: []const Pair, caller: Caller }{
        .{ .env = &.{.{ "ANTIGRAVITY_AGENT", "1" }}, .caller = .agy },
        .{ .env = &.{.{ "ANTIGRAVITY_AGENT", "0" }}, .caller = .shell },
        .{ .env = &.{.{ "ANTIGRAVITY_AGENT", "" }}, .caller = .shell },
        .{ .env = &.{ .{ "ANTIGRAVITY_AGENT", "1" }, .{ "AGENT_CALLER", "codex" } }, .caller = .codex },
        .{ .env = &.{ .{ "ANTIGRAVITY_AGENT", "1" }, .{ "CODEX_THREAD_ID", "thread" } }, .caller = .@"conflicting-markers" },
        .{ .env = &.{ .{ "ANTIGRAVITY_AGENT", "1" }, .{ "CLAUDECODE", "1" } }, .caller = .@"conflicting-markers" },
        .{ .env = &.{ .{ "CLAUDECODE", "1" }, .{ "CODEX_THREAD_ID", "thread" }, .{ "ANTIGRAVITY_AGENT", "1" } }, .caller = .@"conflicting-markers" },
    };
    for (cases) |case| {
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        for (case.env) |pair| try env.put(pair[0], pair[1]);
        try std.testing.expectEqual(case.caller, Caller.detect(&env));
    }
}

test "an agy caller default decodes, validates and selects the model" {
    const testing = std.testing;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    const file = try Config.File.init(try home.dir.realPathFileAlloc(io, ".", arena), arena, &diagnostic);
    try home.dir.createDir(io, ".agent", .default_dir);
    try home.dir.writeFile(io, .{ .sub_path = ".agent/config.json", .data = "{\"callers\":{\"agy\":\"sol\"}}" });

    const resolver = try Resolver.load(file, io, testing.allocator);
    const decision = try resolver.fresh(.{}, .agy);
    try testing.expectEqual(store.Provider.codex, decision.provider);
    try testing.expectEqual(Caller.agy, decision.caller);
    try testing.expectEqualStrings("callers[\"agy\"]", decision.source);
}
