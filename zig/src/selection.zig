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
    /// A configured router's name, or a base URL.
    router: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    secret: ?[]const u8 = null,

    /// The flag that asks for a Pi router, which only a fresh Pi session takes.
    fn routerFlag(self: Request) ?[]const u8 {
        if (self.router != null) return "--router";
        if (self.api_key_env != null) return "--api-key-env";
        return if (self.secret != null) "--secret" else null;
    }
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

/// The codec writes each list as a named field after the union discriminator.
pub const ToolFilter = union(enum) {
    allow: struct { names: []const []const u8 },
    deny: struct { names: []const []const u8 },
};

pub const Decision = struct {
    provider: store.Provider,
    transport: store.Transport,
    /// Pi only. The router's name, or its URL when it has none.
    router: ?[]const u8 = null,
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
    tools: ?ToolFilter = null,

    pub const json_schema = .{
        .require_nullable_fields = false,
        .fields = .{ .effort = .{ .required = true } },
    };
};

fn Setting(comptime T: type) type {
    return struct { value: T, source: []const u8 };
}

const Text = Setting([]const u8);
pub const Access = Setting(agent.Access);
const Effort = Setting(?agent.Effort);

const Model = struct {
    provider: store.Provider,
    transport: store.Transport,
    id: []const u8,
    provider_source: []const u8,
    pin_source: ?[]const u8,
    from_catalog: bool = false,
};

/// The effort spelled at the end of a native model ID such as `gemini-4-neon-low`.
pub fn modelEffortSuffix(model_id: []const u8) ?agent.Effort {
    const dash = std.mem.findScalarLast(u8, model_id, '-') orelse return null;
    if (dash == 0) return null;
    const effort = std.meta.stringToEnum(agent.Effort, model_id[dash + 1 ..]) orelse return null;
    return switch (effort) {
        .none, .minimal, .max => null,
        .low, .medium, .high, .xhigh => effort,
    };
}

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

    pub fn role(self: Resolver, requested: ?[]const u8) !Config.Role {
        const name = requested orelse return .{};
        const selected = Config.map(self.config.roles).get(name) orelse
            return self.file.fail(error.MissingRole, try self.file.key("roles", name, ""), "no such role", .{});
        return selected.*;
    }

    pub fn roleTools(self: Resolver, requested: ?[]const u8, provider: store.Provider, access: agent.Access) !?ToolFilter {
        const name = requested orelse return null;
        const selected = try self.role(name);
        const tools = selected.tools orelse return null;
        const names = tools.allow orelse tools.deny orelse return null;
        const allow = tools.allow != null;
        const suffix = if (allow) ".tools.allow" else ".tools.deny";
        switch (provider) {
            .claude => {},
            .pi => {
                try self.checkPiTools(try self.file.key("roles", name, suffix), names, allow, access);
                return if (allow) .{ .allow = .{ .names = names } } else .{ .deny = .{ .names = names } };
            },
            .codex, .agy => return self.file.fail(error.UnsupportedToolFilter, try self.file.key("roles", name, suffix), "role tool filters are supported only on claude and pi", .{}),
        }
        for (names) |tool| {
            if (std.mem.startsWith(u8, tool, "mcp__")) {
                return self.file.fail(error.UnsupportedToolFilter, try self.file.key("roles", name, suffix), "MCP tool {s} is unsupported", .{tool});
            }
            if (allow and access == .@"read-only" and
                !std.mem.eql(u8, tool, "Read") and !std.mem.eql(u8, tool, "Glob") and !std.mem.eql(u8, tool, "Grep"))
            {
                return self.file.fail(error.UnsupportedToolFilter, try self.file.key("roles", name, suffix), "cannot allow {s} with read-only access; choose Read, Glob or Grep", .{tool});
            }
        }
        return if (allow) .{ .allow = .{ .names = names } } else .{ .deny = .{ .names = names } };
    }

    /// Checks one name at a time so that the diagnostic can say which is wrong.
    fn checkPiTools(self: Resolver, field: []const u8, names: []const []const u8, allow: bool, access: agent.Access) !void {
        for (names) |*name| {
            const one = name[0..1];
            agent.Pi.validateToolFilter(access, if (allow) .{ .allow = one } else .{ .deny = one }) catch |err| {
                if (!agent.Pi.isKnownTool(name.*))
                    return self.file.fail(err, field, "unknown Pi tool {s}; choose read, grep, find, ls, bash, edit or write", .{name.*});
                return self.file.fail(err, field, "cannot allow {s} with read-only access; choose read, grep, find or ls", .{name.*});
            };
        }
    }

    /// The router for a fresh Pi session. The API key is only looked up when a
    /// turn starts.
    pub fn router(self: Resolver, req: Request) !agent.PiRouter {
        return self.routerForModel(req, null);
    }

    pub fn routerForModel(self: Resolver, req: Request, model_id: ?[]const u8) !agent.PiRouter {
        const name = req.router orelse Config.nonempty(self.config.router) orelse "diffusion";
        const source: []const u8 = if (req.router != null) "--router" else "router";
        const is_url = std.ascii.startsWithIgnoreCase(name, "http://") or std.ascii.startsWithIgnoreCase(name, "https://");
        const custom_url = req.router != null and is_url;
        var chosen: agent.PiRouter = if (custom_url) blk: {
            // Only Diffusion's own URL may default to Diffusion's credentials.
            const probe: agent.PiRouter = .{ .base_url = name };
            break :blk if (probe.isDiffusion()) .{
                .base_url = name,
                .api_key_env = agent.PiRouter.diffusion.api_key_env,
                .secret_name = agent.PiRouter.diffusion.secret_name,
            } else probe;
        } else if (Config.map(self.config.routers).get(name)) |entry| .{
            .name = name,
            .base_url = entry.baseURL,
            .api_key_env = entry.apiKeyEnv,
            .secret_name = entry.secret orelse if (agent.secret.validateName(name)) |_| name else |_| null,
            .context_window = try self.tokenLimit(name, ".contextWindow", entry.contextWindow),
            .max_tokens = try self.tokenLimit(name, ".maxTokens", entry.maxTokens),
        } else if (std.mem.eql(u8, name, "diffusion"))
            .diffusion
        else
            return self.file.fail(error.UnknownRouter, source, "unknown router '{f}'; name an entry under routers in {s}, or pass an http(s) URL", .{ std.ascii.hexEscape(name, .lower), self.file.path });
        if (req.api_key_env) |variable| chosen.api_key_env = variable;
        if (req.secret) |sec| chosen.secret_name = sec;
        if (chosen.context_window == null and chosen.isDiffusion()) {
            if (model_id) |id| {
                const info = self.catalog.modelInfo("pi", id) orelse blk: {
                    if (!std.mem.startsWith(u8, id, "diffusion/")) {
                        const prefixed = try std.mem.concat(self.file.arena, u8, &.{ "diffusion/", id });
                        break :blk self.catalog.modelInfo("pi", prefixed);
                    }
                    break :blk null;
                };
                if (info) |entry| {
                    if (entry.context_window) |window| {
                        if (window > 0) chosen.context_window = std.math.cast(u32, window);
                    }
                }
            }
        }
        chosen.validate() catch |err| return switch (err) {
            error.InvalidBaseUrl => self.file.fail(err, source, "expected an https router URL, or http on localhost, without credentials, query or fragment", .{}),
            error.MissingAuthSource => self.file.fail(error.MissingApiKeyEnv, "--router", "a custom router URL requires --api-key-env VAR or --secret NAME.", .{}),
            error.InvalidApiKeyEnv => self.file.fail(err, if (req.api_key_env != null) "--api-key-env" else source, "expected the name of an environment variable, and never the key itself", .{}),
            error.InvalidSecretName => self.file.fail(err, if (req.secret != null) "--secret" else source, "expected a secret name (1..64 ASCII letters, digits, ., _ or -), and never the key itself", .{}),
            error.InvalidTokenLimits => self.file.fail(err, source, "router '{s}' has a maxTokens above its contextWindow", .{name}),
        };
        return chosen;
    }

    /// The router of a resumed or forked session. It was saved by an earlier
    /// run, so it is checked again. The diagnostic repeats none of its values,
    /// since a damaged record could hold a secret.
    pub fn savedRouter(self: Resolver, saved: store.SavedRouter) !agent.PiRouter {
        const chosen = saved.toRouter();
        chosen.validate() catch |err| {
            const problem = switch (err) {
                error.InvalidBaseUrl => "base URL",
                error.InvalidApiKeyEnv, error.MissingAuthSource => "API key variable",
                error.InvalidSecretName => "secret name",
                error.InvalidTokenLimits => "token limits",
            };
            self.file.diagnostic.* = try std.fmt.allocPrint(self.file.arena, "This session's saved Pi router has an invalid {s}, so it cannot be continued. Start a new session with --router URL --api-key-env VAR or --secret NAME.", .{problem});
            return err;
        };
        return chosen;
    }

    /// Zero leaves a limit unset, as it does in the shared configuration.
    fn tokenLimit(self: Resolver, name: []const u8, suffix: []const u8, value: ?u64) !?u32 {
        const limit = value orelse return null;
        if (limit == 0) return null;
        return std.math.cast(u32, limit) orelse
            self.file.fail(error.InvalidTokenLimits, try self.file.key("routers", name, suffix), "{d} is too large", .{limit});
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
        return (try self.defaultModelSetting(caller)) orelse
            self.file.fail(error.MissingDefaultModel, "default", "no configured default model; pass --model or run agent --create-config", .{});
    }

    fn defaultModelSetting(self: Resolver, caller: Caller) !?Text {
        const caller_name = @tagName(caller);
        if (Config.map(self.config.callers).get(caller_name)) |entry| {
            return .{ .value = entry.*, .source = try self.file.key("callers", caller_name, "") };
        }
        if (Config.nonempty(self.config.default)) |value| return .{ .value = value, .source = "default" };
        return null;
    }

    pub const Defaults = struct {
        model: ?struct { name: []const u8, id: []const u8, provider: store.Provider },
        access: agent.Access,
    };

    /// The caller's selections before provider capabilities or credentials are checked.
    pub fn defaults(self: Resolver, caller: Caller) !Defaults {
        const setting = try self.defaultModelSetting(caller);
        return .{
            .model = if (setting) |value| blk: {
                const chosen = try self.model(value, null, "");
                break :blk .{ .name = value.value, .id = chosen.id, .provider = chosen.provider };
            } else null,
            .access = (try self.accessSetting(.{}, .{})).value,
        };
    }

    fn unknownModel(self: Resolver, setting: Text) anyerror {
        const name = std.ascii.hexEscape(setting.value, .lower);
        if (!std.mem.eql(u8, setting.source, "--model"))
            return self.file.fail(error.UnknownModel, setting.source, "unknown model '{f}'. Run agent models.", .{name});
        self.file.diagnostic.* = try std.fmt.allocPrint(self.file.arena, "Unknown model '{f}'. Run agent models.", .{name});
        return error.UnknownModel;
    }

    /// `explicit_source` is the flag that chose the explicit route.
    fn model(self: Resolver, setting: Text, explicit: ?Catalog.Route, explicit_source: []const u8) !Model {
        const name = setting.value;
        if (!Config.validName(name)) {
            return self.file.fail(error.InvalidModel, setting.source, "expected a model name without whitespace", .{});
        }
        var route = explicit;
        var id = name;
        var pin_source: ?[]const u8 = null;
        var provider_source: []const u8 = if (explicit != null) explicit_source else "native ID";
        var from_catalog = false;
        if (self.catalog.historicalFamily(name)) |hist| {
            return self.file.fail(error.UnknownModel, setting.source, "{s} is historical; name a version such as {s}-{s}", .{ hist.name, hist.name, hist.latest });
        }
        if (self.catalog.shorthand(name)) |short| {
            const inferred = short.member.provider;
            if (explicit) |p| {
                if (p != inferred and !(p == .@"codex-app-server" and inferred == .codex)) {
                    return self.file.fail(error.ModelProviderMismatch, setting.source, "model shorthand {s} selects {t}, conflicting with {s}, which selects {t}", .{ name, inferred, explicit_source, p });
                }
            } else provider_source = "catalog";
            route = explicit orelse inferred;
            id = short.member.id;
            from_catalog = true;
            if (short.unversioned) {
                if (Config.map(self.config.aliases).get(short.family)) |pin| {
                    id = pin.*;
                    pin_source = try self.file.key("aliases", short.family, "");
                    from_catalog = false;
                }
            }
        }
        const chosen = route orelse self.catalog.nativeRoute(id) orelse
            return self.unknownModel(setting);
        const provider: store.Provider = switch (chosen) {
            .codex, .@"codex-app-server" => .codex,
            .claude => .claude,
            .agy => .agy,
            .pi => .pi,
        };
        const transport: store.Transport = if (chosen == .@"codex-app-server") .codex_app_server else store.providerTransport(provider);
        return .{ .provider = provider, .transport = transport, .id = id, .provider_source = provider_source, .pin_source = pin_source, .from_catalog = from_catalog };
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

    fn validateTurn(self: Resolver, provider: store.Provider, model_id: ?[]const u8, access: Access, effort: Effort) !void {
        switch (provider) {
            .codex => {},
            .claude => agent.Claude.validate(access.value, effort.value) catch |err| switch (err) {
                error.ClaudeWorkspaceUnsupported => return self.file.fail(err, access.source, "workspace access is available only on Codex and Pi", .{}),
                error.InvalidEffort => return self.file.fail(err, effort.source, "Claude does not support {t} effort", .{effort.value.?}),
            },
            .agy => {
                if (access.value == .workspace) {
                    return self.file.fail(error.AgyWorkspaceUnsupported, access.source, "workspace access is available only on Codex and Pi", .{});
                }
                _ = try self.validateAgyEffort(model_id, false, effort);
            },
            .pi => try self.validatePiEffort(effort),
        }
    }

    fn validatePiEffort(self: Resolver, effort: Effort) !void {
        const value = effort.value orelse return;
        return self.file.fail(error.InvalidEffort, effort.source, "pi does not support effort levels (requested {t})", .{value});
    }

    fn validateAgyEffort(self: Resolver, model_id: ?[]const u8, from_catalog: bool, effort: Effort) !?[]const u8 {
        const value = effort.value orelse return model_id;
        switch (value) {
            .low, .medium, .high, .xhigh => {},
            .none, .minimal, .max => return self.file.fail(error.InvalidEffort, effort.source, "agy does not support {t} effort", .{value}),
        }
        const id = model_id orelse return null;
        const suffix = modelEffortSuffix(id) orelse return id;
        if (value == suffix) return id;
        const base = id[0 .. id.len - @tagName(suffix).len - 1];
        if (from_catalog) return try std.fmt.allocPrint(self.file.arena, "{s}-{t}", .{ base, value });
        return self.file.fail(error.EffortConflict, effort.source, "Model '{s}' already includes effort '{t}' (conflicts with --effort {t}). Use the matching native ID (e.g. '{s}-{t}') or omit --effort.", .{ id, suffix, value, base, value });
    }

    pub fn fresh(self: Resolver, request: Request, caller: Caller) !Decision {
        var req = request;
        var provider_flag: []const u8 = "--provider";
        if (request.routerFlag()) |flag| {
            if (request.provider) |provider| {
                if (provider != .pi) return self.file.fail(error.ProviderConflict, flag, "only pi uses a router, but --provider selects {t}", .{provider});
            } else provider_flag = flag;
            req.provider = .pi;
        }
        const selected = try self.role(req.role);
        const setting = try self.modelSetting(req, selected, caller);
        const chosen = try self.model(setting, req.provider, provider_flag);
        const access = try self.accessSetting(req, selected);
        const effort = try self.requestedEffort(req, selected) orelse Effort{ .value = null, .source = "provider" };
        var model_id = chosen.id;
        if (chosen.provider == .agy and chosen.from_catalog) {
            if (try self.validateAgyEffort(model_id, true, effort)) |swapped| model_id = swapped;
        }
        try self.validateTurn(chosen.provider, model_id, access, effort);
        const tools = try self.roleTools(req.role, chosen.provider, access.value);
        const chosen_router: ?agent.PiRouter = if (chosen.provider == .pi) try self.routerForModel(req, model_id) else null;
        return .{
            .provider = chosen.provider,
            .transport = chosen.transport,
            .router = if (chosen_router) |r| r.name orelse r.base_url else null,
            .model = model_id,
            .effort = effort.value,
            .access = access.value,
            .caller = caller,
            .role = req.role,
            .source = setting.source,
            .provider_source = chosen.provider_source,
            .effort_source = effort.source,
            .access_source = access.source,
            .pin_source = chosen.pin_source,
            .tools = tools,
        };
    }

    /// Resolve this turn's access and check only the identity settings supplied
    /// for this turn. The caller continues to use the saved selection.
    pub fn continued(self: Resolver, req: Request, saved: store.Selection) !Access {
        if (req.routerFlag()) |flag| {
            return self.file.fail(error.RouterConflict, flag, "resumed and forked Pi sessions keep their saved router. Omit --router, --api-key-env and --secret, or start a new session", .{});
        }
        const selected = try self.role(req.role);
        const saved_route: Catalog.Route = switch (saved.transport) {
            .codex_exec => .codex,
            .codex_app_server => .@"codex-app-server",
            .claude => .claude,
            .agy => .agy,
            .pi => .pi,
        };
        if (req.provider) |requested| {
            if (requested != saved_route) {
                return self.file.fail(error.ProviderConflict, "--provider", "requested {t}, but the session uses {t}", .{ requested, saved_route });
            }
        }
        if (try self.requestedModel(req, selected)) |setting| {
            var requested = self.model(setting, saved_route, "the saved route") catch |err| switch (err) {
                error.ModelProviderMismatch => return self.file.fail(error.ModelConflict, setting.source, "{s} conflicts with the saved {t} route", .{ setting.value, saved_route }),
                else => return err,
            };
            if (requested.provider == .agy and requested.from_catalog) {
                if (try self.requestedEffort(req, selected)) |effort| {
                    if (try self.validateAgyEffort(requested.id, true, effort)) |swapped| requested.id = swapped;
                }
            }
            if (saved.model == null or !std.mem.eql(u8, requested.id, saved.model.?)) {
                return self.file.fail(error.ModelConflict, setting.source, "{s} conflicts with the saved model {s}", .{ requested.id, saved.model orelse "(provider default)" });
            }
        }
        if (try self.requestedEffort(req, selected)) |effort| {
            // Naming the model's own effort helps more than naming the saved one.
            if (saved.provider == .agy) _ = try self.validateAgyEffort(saved.model, false, effort);
            if (saved.provider == .pi) try self.validatePiEffort(effort);
            if (effort.value != saved.effort) {
                const requested = if (effort.value) |value| @tagName(value) else "(provider default)";
                const previous = if (saved.effort) |value| @tagName(value) else "(provider default)";
                return self.file.fail(error.EffortConflict, effort.source, "{s} conflicts with the saved effort {s}", .{ requested, previous });
            }
        }
        const access = try self.accessSetting(req, selected);
        try self.validateTurn(saved.provider, saved.model, access, .{ .value = saved.effort, .source = "saved effort" });
        _ = try self.roleTools(req.role, saved.provider, access.value);
        return access;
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
    try std.testing.expectEqual(agent.Access.full, (try resolver.continued(.{}, saved)).value);
    try std.testing.expectEqualStrings("built-in", (try resolver.continued(.{}, saved)).source);
    try std.testing.expectEqual(agent.Access.@"read-only", (try resolver.continued(.{ .role = "reader" }, saved)).value);
    try std.testing.expectEqualStrings("roles[\"reader\"].access", (try resolver.continued(.{ .role = "reader" }, saved)).source);
    try std.testing.expectError(error.ModelConflict, resolver.continued(.{ .role = "planner" }, saved));
    try std.testing.expectError(error.EffortConflict, resolver.continued(.{ .role = "planner", .model = "fable-5.2" }, saved));
    try std.testing.expectError(error.EffortConflict, resolver.continued(.{ .effort = "" }, saved));
    try std.testing.expectEqual(agent.Access.@"read-only", (try resolver.continued(.{
        .role = "planner",
        .model = "fable-5.2",
        .effort = "high",
    }, saved)).value);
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

fn testResolver(arena: std.mem.Allocator, diagnostic: *?[]const u8) !Resolver {
    return .{
        .file = .{ .path = "config.json", .arena = arena, .diagnostic = diagnostic },
        .catalog = try Catalog.load(arena, std.testing.allocator),
        .config = .{},
    };
}

fn expectDiagnostic(diagnostic: ?[]const u8, parts: []const []const u8) !void {
    const text = diagnostic orelse return error.MissingDiagnostic;
    for (parts) |part| {
        if (std.mem.find(u8, text, part) != null) continue;
        std.debug.print("missing \"{s}\" in: {s}\n", .{ part, text });
        return error.TestExpectedContains;
    }
}

test "Claude role tool lists resolve and encode in an explain decision" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    var resolver = try testResolver(arena, &diagnostic);
    const read_tools: []const []const u8 = &.{ "Read", "Glob", "Grep" };
    resolver.config.roles = .{ .entries = &.{
        .{ .key = "reader", .value = .{ .access = "read-only", .tools = .{ .allow = read_tools } } },
        .{ .key = "deny", .value = .{ .tools = .{ .deny = &.{"Bash"} } } },
        .{ .key = "text", .value = .{ .tools = .{ .allow = &.{} } } },
        .{ .key = "no-denials", .value = .{ .tools = .{ .deny = &.{} } } },
        .{ .key = "no-lists", .value = .{ .tools = .{} } },
        .{ .key = "no-tools", .value = .{} },
    } };
    try testing.expectEqualDeep(read_tools, (try resolver.role("reader")).tools.?.allow.?);
    try testing.expectEqualDeep(read_tools, (try resolver.roleTools("reader", .claude, .@"read-only")).?.allow.names);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Bash"}), (try resolver.roleTools("deny", .claude, .full)).?.deny.names);
    try testing.expectEqual(0, (try resolver.roleTools("text", .claude, .@"read-only")).?.allow.names.len);
    try testing.expectEqual(0, (try resolver.roleTools("no-denials", .claude, .full)).?.deny.names.len);
    try testing.expectEqual(null, try resolver.roleTools("no-lists", .codex, .full));
    try testing.expectEqual(null, try resolver.roleTools("no-tools", .agy, .full));

    const Json = agent.codec.Json(Decision);
    var out: std.Io.Writer.Allocating = .init(arena);
    const decision = try resolver.fresh(.{ .provider = .claude, .model = "claude-native", .role = "reader" }, .shell);
    try Json.encode(&out.writer, decision);
    try testing.expectEqualStrings(
        \\{"provider":"claude","transport":"claude","model":"claude-native","effort":null,"access":"read-only","caller":"shell","role":"reader","source":"--model","provider_source":"--provider","effort_source":"provider","access_source":"roles[\"reader\"].access","tools":{"type":"allow","names":["Read","Glob","Grep"]}}
    , out.written());

    out.clearRetainingCapacity();
    const unfiltered = try resolver.fresh(.{ .provider = .claude, .model = "claude-native" }, .shell);
    try Json.encode(&out.writer, unfiltered);
    try testing.expectEqualStrings(
        \\{"provider":"claude","transport":"claude","model":"claude-native","effort":null,"access":"full","caller":"shell","source":"--model","provider_source":"--provider","effort_source":"provider","access_source":"built-in"}
    , out.written());
}

test "fresh and continued role tool filters reject unsupported providers and tools" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    var resolver = try testResolver(scratch.allocator(), &diagnostic);
    resolver.config.roles = .{ .entries = &.{
        .{ .key = "read", .value = .{ .tools = .{ .allow = &.{"Read"} } } },
        .{ .key = "bash", .value = .{ .tools = .{ .allow = &.{"Bash"} } } },
        .{ .key = "allow-mcp", .value = .{ .tools = .{ .allow = &.{"mcp__server__tool"} } } },
        .{ .key = "deny-mcp", .value = .{ .tools = .{ .deny = &.{"mcp__server__tool"} } } },
    } };
    var saved: store.Selection = .{
        .provider = .claude,
        .transport = .claude,
        .provider_home = "/account",
        .workdir = "/project",
        .model = "claude-native",
        .effort = null,
    };
    for ([_][]const u8{ "allow-mcp", "deny-mcp" }) |role_name| {
        try testing.expectError(error.UnsupportedToolFilter, resolver.fresh(.{ .provider = .claude, .model = "claude-native", .role = role_name }, .shell));
        try testing.expectError(error.UnsupportedToolFilter, resolver.continued(.{ .role = role_name }, saved));
        try expectDiagnostic(diagnostic, &.{ role_name, "mcp__server__tool" });
    }
    try testing.expectError(error.UnsupportedToolFilter, resolver.fresh(.{ .provider = .claude, .model = "claude-native", .role = "bash", .access = .@"read-only" }, .shell));
    try testing.expectError(error.UnsupportedToolFilter, resolver.continued(.{ .role = "bash", .access = .@"read-only" }, saved));
    try expectDiagnostic(diagnostic, &.{ "Bash", "read-only" });
    try testing.expectEqual(agent.Access.@"read-only", (try resolver.continued(.{ .role = "read", .access = .@"read-only" }, saved)).value);
    try testing.expectEqual(agent.Access.@"read-only", (try resolver.continued(.{ .access = .@"read-only" }, saved)).value);
    try testing.expectEqual(agent.Access.full, (try resolver.continued(.{ .role = "bash" }, saved)).value);

    const Case = struct { route: Catalog.Route, provider: store.Provider, transport: store.Transport };
    for ([_]Case{
        .{ .route = .codex, .provider = .codex, .transport = .codex_exec },
        .{ .route = .@"codex-app-server", .provider = .codex, .transport = .codex_app_server },
        .{ .route = .agy, .provider = .agy, .transport = .agy },
    }) |case| {
        saved.provider = case.provider;
        saved.transport = case.transport;
        try testing.expectError(error.UnsupportedToolFilter, resolver.fresh(.{ .provider = case.route, .model = "native-model", .role = "read" }, .shell));
        try testing.expectError(error.UnsupportedToolFilter, resolver.continued(.{ .role = "read" }, saved));
        try expectDiagnostic(diagnostic, &.{ "roles[\"read\"].tools.allow", "role tool filters are supported only on claude and pi" });
    }
}

test "a model's effort suffix needs a known effort and a name before it" {
    const cases = [_]struct { []const u8, ?agent.Effort }{
        .{ "gemini-helium-low", .low },
        .{ "gemini-3.8-flash-medium", .medium },
        .{ "m-high", .high },
        .{ "m-xhigh", .xhigh },
        .{ "m-max", null },
        .{ "m-minimal", null },
        .{ "m-none", null },
        .{ "-low", null },
        .{ "low", null },
        .{ "gemini-yellow", null },
        .{ "gemini-low-preview", null },
        .{ "", null },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], modelEffortSuffix(case[0]));
}

test "agy routes resolve and reject settings agy cannot honour" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    const resolver = try testResolver(scratch.allocator(), &diagnostic);

    const Resolved = struct { req: Request, id: []const u8, effort: ?agent.Effort = null };
    for ([_]Resolved{
        .{ .req = .{ .model = "gemini-helium-low" }, .id = "gemini-helium-low" },
        .{ .req = .{ .model = "gemini-helium-low", .provider = .agy }, .id = "gemini-helium-low" },
        .{ .req = .{ .model = "gemini-helium-low", .effort = "low" }, .id = "gemini-helium-low", .effort = .low },
        .{ .req = .{ .model = "gemini-helium", .effort = "high" }, .id = "gemini-helium", .effort = .high },
        .{ .req = .{ .model = "neon", .effort = "high" }, .id = "gemini-4-neon-high", .effort = .high },
        .{ .req = .{ .model = "flash-3.8" }, .id = "gemini-3.8-flash-medium" },
        .{ .req = .{ .model = "flash-3.8", .effort = "high" }, .id = "gemini-3.8-flash-high", .effort = .high },
    }) |case| {
        const decision = try resolver.fresh(case.req, .shell);
        try testing.expectEqual(store.Provider.agy, decision.provider);
        try testing.expectEqual(store.Transport.agy, decision.transport);
        try testing.expectEqualStrings(case.id, decision.model);
        try testing.expectEqual(case.effort, decision.effort);
    }

    const Rejected = struct { req: Request, err: anyerror, message: []const []const u8 };
    for ([_]Rejected{
        .{
            .req = .{ .model = "gemini-helium-low", .access = .workspace },
            .err = error.AgyWorkspaceUnsupported,
            .message = &.{"--access: workspace access is available only on Codex and Pi"},
        },
        .{
            .req = .{ .model = "gemini-helium-low", .effort = "minimal" },
            .err = error.InvalidEffort,
            .message = &.{"--effort: agy does not support minimal effort"},
        },
        .{
            .req = .{ .model = "gemini-helium-low", .effort = "none" },
            .err = error.InvalidEffort,
            .message = &.{"--effort: agy does not support none effort"},
        },
        .{
            .req = .{ .model = "gemini-helium-low", .effort = "max" },
            .err = error.InvalidEffort,
            .message = &.{"--effort: agy does not support max effort"},
        },
        .{
            .req = .{ .model = "gemini-helium-low", .effort = "high" },
            .err = error.EffortConflict,
            .message = &.{ "'gemini-helium-low'", "'low'", "--effort high", "'gemini-helium-high'" },
        },
        .{
            .req = .{ .model = "gemini-4-neon-low", .effort = "high" },
            .err = error.EffortConflict,
            .message = &.{ "'gemini-4-neon-low'", "'low'", "--effort high", "'gemini-4-neon-high'" },
        },
        .{
            .req = .{ .model = "flash" },
            .err = error.UnknownModel,
            .message = &.{ "flash is historical", "flash-3.8" },
        },
    }) |case| {
        diagnostic = null;
        try testing.expectError(case.err, resolver.fresh(case.req, .shell));
        try expectDiagnostic(diagnostic, case.message);
    }
}

test "the agy effort check sees the model an alias pins" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    var resolver = try testResolver(scratch.allocator(), &diagnostic);
    const family = for (resolver.catalog.families) |family| {
        const short = resolver.catalog.shorthand(family.name) orelse continue;
        if (short.member.provider == .agy) break family.name;
    } else return error.NoActiveAgyFamily;
    resolver.config.aliases = .{ .entries = &.{.{ .key = family, .value = "gemini-helium-high" }} };

    const decision = try resolver.fresh(.{ .model = family, .effort = "high" }, .shell);
    try std.testing.expectEqualStrings("gemini-helium-high", decision.model);
    try std.testing.expectError(error.EffortConflict, resolver.fresh(.{ .model = family, .effort = "low" }, .shell));
    try expectDiagnostic(diagnostic, &.{"'gemini-helium-low'"});
}

test "an agy continuation may change access but not effort" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    const resolver = try testResolver(scratch.allocator(), &diagnostic);
    var saved: store.Selection = .{
        .provider = .agy,
        .transport = .agy,
        .model = "gemini-helium-low",
        .effort = null,
        .workdir = "/project",
        .provider_home = "/account",
    };

    for ([_]agent.Access{ .@"read-only", .full }) |access| {
        try testing.expectEqual(access, (try resolver.continued(.{ .access = access }, saved)).value);
    }
    try testing.expectEqual(agent.Access.full, (try resolver.continued(.{ .provider = .agy, .model = "gemini-helium-low" }, saved)).value);
    try testing.expectError(error.AgyWorkspaceUnsupported, resolver.continued(.{ .access = .workspace }, saved));
    try testing.expectError(error.ProviderConflict, resolver.continued(.{ .provider = .claude }, saved));

    for ([_]?agent.Effort{ null, .low }) |effort| {
        saved.effort = effort;
        try testing.expectError(error.EffortConflict, resolver.continued(.{ .effort = "high" }, saved));
        try expectDiagnostic(diagnostic, &.{ "'gemini-helium-low'", "'low'", "--effort high", "'gemini-helium-high'" });
    }
    try testing.expectEqual(agent.Access.full, (try resolver.continued(.{ .effort = "low" }, saved)).value);

    // Without a suffix the saved effort is the only thing to conflict with.
    saved.model = "gemini-helium";
    try testing.expectError(error.EffortConflict, resolver.continued(.{ .effort = "high" }, saved));
    try expectDiagnostic(diagnostic, &.{"high conflicts with the saved effort low"});
}

test "codex-app-server resolves to the codex provider with every access and effort" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    const resolver = try testResolver(scratch.allocator(), &diagnostic);

    for (std.enums.values(agent.Access)) |access| {
        for (std.enums.values(agent.Effort)) |effort| {
            const decision = try resolver.fresh(.{ .provider = .@"codex-app-server", .model = "luna", .access = access, .effort = @tagName(effort) }, .shell);
            try testing.expectEqual(store.Provider.codex, decision.provider);
            try testing.expectEqual(store.Transport.codex_app_server, decision.transport);
            try testing.expectEqualStrings("gpt-6-luna", decision.model);
            try testing.expectEqual(access, decision.access);
            try testing.expectEqual(effort, decision.effort.?);
        }
    }
    const native = try resolver.fresh(.{ .provider = .@"codex-app-server", .model = "gpt-6-luna" }, .shell);
    try testing.expectEqual(store.Transport.codex_app_server, native.transport);
    try testing.expectEqualStrings("gpt-6-luna", native.model);
    const exec = try resolver.fresh(.{ .provider = .codex, .model = "luna" }, .shell);
    try testing.expectEqual(store.Transport.codex_exec, exec.transport);
    try testing.expectError(error.ModelProviderMismatch, resolver.fresh(.{ .provider = .@"codex-app-server", .model = "haiku" }, .shell));
}

test "a codex-app-server continuation keeps its transport" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    const resolver = try testResolver(scratch.allocator(), &diagnostic);
    var saved: store.Selection = .{
        .provider = .codex,
        .transport = .codex_app_server,
        .model = "gpt-6-luna",
        .effort = .high,
        .workdir = "/project",
        .provider_home = "/account",
    };

    try testing.expectEqual(agent.Access.full, (try resolver.continued(.{}, saved)).value);
    try testing.expectEqual(agent.Access.full, (try resolver.continued(.{ .provider = .@"codex-app-server", .model = "luna" }, saved)).value);
    try testing.expectEqual(agent.Access.full, (try resolver.continued(.{ .model = "luna", .effort = "high" }, saved)).value);
    for (std.enums.values(agent.Access)) |access| {
        try testing.expectEqual(access, (try resolver.continued(.{ .access = access }, saved)).value);
    }
    try testing.expectError(error.ProviderConflict, resolver.continued(.{ .provider = .codex }, saved));
    try testing.expectError(error.ModelConflict, resolver.continued(.{ .model = "sol" }, saved));
    try testing.expectError(error.ModelConflict, resolver.continued(.{ .model = "haiku" }, saved));
    try testing.expectError(error.EffortConflict, resolver.continued(.{ .effort = "low" }, saved));

    saved.transport = .codex_exec;
    try testing.expectError(error.ProviderConflict, resolver.continued(.{ .provider = .@"codex-app-server" }, saved));
}

test "Pi resolves its model and router offline" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    var resolver = try testResolver(arena, &diagnostic);

    var out: std.Io.Writer.Allocating = .init(arena);
    try agent.codec.Json(Decision).encode(&out.writer, try resolver.fresh(.{ .model = "deepseek-flash", .effort = "" }, .shell));
    try testing.expectEqualStrings(
        \\{"provider":"pi","transport":"pi","router":"diffusion","model":"diffusion/deepseek-4.1-flash","effort":null,"access":"full","caller":"shell","source":"--model","provider_source":"catalog","effort_source":"--effort","access_source":"built-in"}
    , out.written());
    try testing.expectEqualDeep(agent.PiRouter.diffusion, try resolver.router(.{}));

    resolver.config.providers = .{ .entries = &.{.{ .key = "pi", .value = "deepseek-flash" }} };
    resolver.config.routers = .{ .entries = &.{
        .{ .key = "local", .value = .{ .baseURL = "http://127.0.0.1:8000/v1", .apiKeyEnv = "LOCAL_KEY", .contextWindow = 8192, .maxTokens = 0 } },
        .{ .key = "local/v1", .value = .{ .baseURL = "http://127.0.0.1:8001/v1", .apiKeyEnv = "LOCAL_V1_KEY" } },
        .{ .key = "huge", .value = .{ .baseURL = "https://example.com/v1", .apiKeyEnv = "HUGE_KEY", .contextWindow = 1 << 32 } },
    } };
    const Case = struct { req: Request, router: agent.PiRouter, provider_source: []const u8 };
    for ([_]Case{
        .{ .req = .{ .provider = .pi }, .router = .diffusion, .provider_source = "--provider" },
        .{
            .req = .{ .router = "local" },
            .router = .{ .name = "local", .base_url = "http://127.0.0.1:8000/v1", .api_key_env = "LOCAL_KEY", .secret_name = "local", .context_window = 8192 },
            .provider_source = "--router",
        },
        .{
            .req = .{ .router = "local/v1" },
            .router = .{ .name = "local/v1", .base_url = "http://127.0.0.1:8001/v1", .api_key_env = "LOCAL_V1_KEY", .secret_name = null },
            .provider_source = "--router",
        },
        .{
            .req = .{ .router = "https://example.com/v1", .api_key_env = "MY_KEY", .model = "gpt-native" },
            .router = .{ .base_url = "https://example.com/v1", .api_key_env = "MY_KEY" },
            .provider_source = "--router",
        },
        .{
            .req = .{ .router = "https://example.com/v1", .secret = "my_secret", .model = "gpt-native" },
            .router = .{ .base_url = "https://example.com/v1", .secret_name = "my_secret" },
            .provider_source = "--router",
        },
        .{
            .req = .{ .router = "https://router.diffusion.io/v1" },
            .router = .{ .base_url = "https://router.diffusion.io/v1", .api_key_env = "DIFFUSION_API_KEY", .secret_name = "diffusion" },
            .provider_source = "--router",
        },
        .{
            .req = .{ .api_key_env = "MY_KEY" },
            .router = .{ .name = "diffusion", .api_key_env = "MY_KEY", .secret_name = "diffusion" },
            .provider_source = "--api-key-env",
        },
        .{
            .req = .{ .secret = "alt-key" },
            .router = .{ .name = "diffusion", .api_key_env = "DIFFUSION_API_KEY", .secret_name = "alt-key" },
            .provider_source = "--secret",
        },
    }) |case| {
        const decision = try resolver.fresh(case.req, .shell);
        try testing.expectEqual(store.Transport.pi, decision.transport);
        try testing.expectEqualStrings(case.provider_source, decision.provider_source);
        try testing.expectEqualStrings(case.router.name orelse case.router.base_url, decision.router.?);
        try testing.expectEqualDeep(case.router, try resolver.router(case.req));
    }

    // Catalog context_window is applied automatically for Diffusion Router.
    const diff_router = try resolver.routerForModel(.{}, "diffusion/deepseek-4.1-flash");
    try testing.expectEqual(@as(?u32, 1048576), diff_router.context_window);
    const bare_diff_router = try resolver.routerForModel(.{}, "deepseek-4.1-flash");
    try testing.expectEqual(@as(?u32, 1048576), bare_diff_router.context_window);

    const Rejected = struct { req: Request, err: anyerror, message: []const []const u8 };
    for ([_]Rejected{
        .{ .req = .{ .provider = .claude, .router = "local" }, .err = error.ProviderConflict, .message = &.{ "--router:", "only pi", "claude" } },
        .{ .req = .{ .provider = .codex, .api_key_env = "MY_KEY" }, .err = error.ProviderConflict, .message = &.{"--api-key-env:"} },
        .{ .req = .{ .provider = .codex, .secret = "my_secret" }, .err = error.ProviderConflict, .message = &.{"--secret:"} },
        .{ .req = .{ .router = "local", .model = "fable" }, .err = error.ModelProviderMismatch, .message = &.{ "fable selects claude", "--router, which selects pi" } },
        .{ .req = .{ .router = "nope" }, .err = error.UnknownRouter, .message = &.{ "--router:", "'nope'" } },
        .{ .req = .{ .router = "http://example.com/v1" }, .err = error.InvalidBaseUrl, .message = &.{"--router:"} },
        .{ .req = .{ .router = "https://example.com/v1" }, .err = error.MissingApiKeyEnv, .message = &.{"--router: a custom router URL requires --api-key-env VAR or --secret NAME."} },
        .{ .req = .{ .router = "https://router.diffusion.io/v2" }, .err = error.MissingApiKeyEnv, .message = &.{ "--api-key-env VAR", "--secret NAME" } },
        .{ .req = .{ .router = "https://example.com/v1", .api_key_env = "" }, .err = error.InvalidApiKeyEnv, .message = &.{"--api-key-env:"} },
        .{ .req = .{ .router = "https://example.com/v1", .secret = "bad/secret" }, .err = error.InvalidSecretName, .message = &.{"--secret:"} },
        .{ .req = .{ .router = "huge" }, .err = error.InvalidTokenLimits, .message = &.{"routers[\"huge\"].contextWindow"} },
        .{ .req = .{ .api_key_env = "sk-secret" }, .err = error.InvalidApiKeyEnv, .message = &.{"--api-key-env:"} },
        .{ .req = .{ .provider = .pi, .effort = "low" }, .err = error.InvalidEffort, .message = &.{"--effort: pi does not support"} },
    }) |case| {
        diagnostic = null;
        try testing.expectError(case.err, resolver.fresh(case.req, .shell));
        try expectDiagnostic(diagnostic, case.message);
        try testing.expect(std.mem.find(u8, diagnostic.?, "sk-secret") == null);
    }

    resolver.config.router = "local";
    try testing.expectEqualStrings("local", (try resolver.fresh(.{ .provider = .pi }, .shell)).router.?);
}

test "Pi roles filter its own tools, and a continuation keeps its router" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    var resolver = try testResolver(scratch.allocator(), &diagnostic);
    resolver.config.roles = .{ .entries = &.{
        .{ .key = "reader", .value = .{ .access = "read-only", .tools = .{ .allow = &.{ "read", "grep" } } } },
        .{ .key = "quiet", .value = .{ .tools = .{ .deny = &.{"bash"} } } },
        .{ .key = "claude", .value = .{ .tools = .{ .allow = &.{ "read", "Grep" } } } },
        .{ .key = "shell", .value = .{ .tools = .{ .allow = &.{ "read", "bash" } } } },
    } };
    const saved: store.Selection = .{ .provider = .pi, .transport = .pi, .provider_home = "/state", .workdir = "/project", .model = "diffusion/deepseek-4.1-flash", .effort = null };

    try testing.expectEqual(2, (try resolver.fresh(.{ .model = "deepseek-flash", .role = "reader" }, .shell)).tools.?.allow.names.len);
    try testing.expectEqualStrings("bash", (try resolver.fresh(.{ .model = "deepseek-flash", .role = "quiet" }, .shell)).tools.?.deny.names[0]);
    try testing.expectError(error.UnsupportedToolFilter, resolver.fresh(.{ .model = "deepseek-flash", .role = "claude" }, .shell));
    try expectDiagnostic(diagnostic, &.{ "roles[\"claude\"].tools.allow", "unknown Pi tool Grep" });
    try testing.expectError(error.UnsupportedToolFilter, resolver.continued(.{ .role = "shell", .access = .@"read-only" }, saved));
    try expectDiagnostic(diagnostic, &.{"cannot allow bash with read-only access"});

    try testing.expectEqual(agent.Access.workspace, (try resolver.continued(.{ .provider = .pi, .model = "deepseek-flash", .access = .workspace }, saved)).value);
    try testing.expectError(error.InvalidEffort, resolver.continued(.{ .effort = "high" }, saved));
    for ([_]Request{ .{ .router = "diffusion" }, .{ .api_key_env = "MY_KEY" }, .{ .secret = "my_secret" } }) |req| {
        try testing.expectError(error.RouterConflict, resolver.continued(req, saved));
        try expectDiagnostic(diagnostic, &.{"keep their saved router"});
    }
}

test "a resumed Pi session's saved router is checked again" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    const resolver = try testResolver(scratch.allocator(), &diagnostic);

    const good: store.SavedRouter = .{ .base_url = "https://example.com/v1", .api_key_env = "MY_KEY" };
    try testing.expectEqualDeep(good.toRouter(), try resolver.savedRouter(good));
    try testing.expectEqual(null, diagnostic);

    const Case = struct { saved: store.SavedRouter, err: anyerror, problem: []const u8 };
    for ([_]Case{
        .{ .saved = .{ .base_url = "https://example.com/v1", .api_key_env = "" }, .err = error.InvalidApiKeyEnv, .problem = "API key variable" },
        .{ .saved = .{ .base_url = "https://example.com/v1", .api_key_env = "sk-secret" }, .err = error.InvalidApiKeyEnv, .problem = "API key variable" },
        .{ .saved = .{ .base_url = "http://sk-secret@example.com", .api_key_env = "MY_KEY" }, .err = error.InvalidBaseUrl, .problem = "base URL" },
        .{ .saved = .{ .base_url = "https://example.com/v1", .api_key_env = "MY_KEY", .max_tokens = 0 }, .err = error.InvalidTokenLimits, .problem = "token limits" },
    }) |case| {
        diagnostic = null;
        try testing.expectError(case.err, resolver.savedRouter(case.saved));
        try expectDiagnostic(diagnostic, &.{ case.problem, "Start a new session", "--api-key-env VAR" });
        try testing.expect(std.mem.find(u8, diagnostic.?, "sk-secret") == null);
    }
}
