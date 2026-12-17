//! User configuration (`~/.agent/config.json`), atomic starter config creation,
//! fresh selection & preflight validation, `--explain` JSON, and `--timeout` parsing.
//!
//! Ownership contract (Three Promises):
//! - `LoadedConfig` and `Selection` each own an `ArenaAllocator` backed by the
//!   caller's allocator (never storing a self-referential `arena.allocator()`).
//! - Scratch decode workspaces (`Codec(UserConfig).Workspace`) are freed before
//!   `parseConfig` / `loadHomeConfig` returns.
//! - Optional diagnostic strings (`err_msg: ?*[]const u8`) are allocated from
//!   the caller-supplied allocator on error (empty slice `""` on success).

const std = @import("std");
const builtin = @import("builtin");
const codec = @import("codec");
const types = @import("types.zig");
const catalog = @import("catalog.zig");

pub const Access = types.Access;
pub const Provider = types.Provider;
pub const Transport = types.Transport;
pub const Caller = types.Caller;
pub const Effort = types.Effort;
pub const Capabilities = types.Capabilities;

/// Maximum size of `~/.agent/config.json` read by `loadHomeConfig` (1 MiB).
pub const max_config_bytes: usize = 1024 * 1024;

/// Built-in Diffusion router endpoint.
pub const diffusion_url: []const u8 = "https://router.diffusion.io/v1";

/// Built-in Diffusion router credential environment variable name.
pub const diffusion_api_key_env: []const u8 = "DIFFUSION_API_KEY";

/// Default turn timeout (`20m` = 1200 seconds).
pub const default_timeout_seconds: u64 = 20 * 60;
pub const default_timeout: std.Io.Duration = std.Io.Duration.fromSeconds(@intCast(default_timeout_seconds));

/// Human summary printed alongside `--create-config`.
pub const created_summary: []const u8 =
    "Shell default: sol. Configured defaults for Codex, Claude, Antigravity, and Pi. Planner roles: fable and sol. Pi router: diffusion.";

/// A role's native tool filter: at most one of `allow` or `deny`.
pub const ToolFilter = struct {
    allow: ?[]const []const u8 = null,
    deny: ?[]const []const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };

    pub const Kind = enum { allow, deny };
    pub const List = struct {
        kind: Kind,
        names: []const []const u8,
    };

    pub fn isEmpty(self: ToolFilter) bool {
        return self.allow == null and self.deny == null;
    }

    pub fn list(self: ToolFilter) ?List {
        if (self.allow) |names| return .{ .kind = .allow, .names = names };
        if (self.deny) |names| return .{ .kind = .deny, .names = names };
        return null;
    }

    /// Applies this filter to `available` tool names, preserving order.
    pub fn apply(self: ToolFilter, gpa: std.mem.Allocator, available: []const []const u8) std.mem.Allocator.Error![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        const active = self.list();
        for (available) |name| {
            const keep = if (active) |f| switch (f.kind) {
                .allow => sliceContains(f.names, name),
                .deny => !sliceContains(f.names, name),
            } else true;
            if (keep) try out.append(gpa, name);
        }
        return try out.toOwnedSlice(gpa);
    }
};

/// A named selection profile under `roles` in `~/.agent/config.json`.
pub const RoleConfig = struct {
    model: ?[]const u8 = null,
    effort: ?Effort = null,
    access: ?Access = null,
    tools: ?ToolFilter = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// OpenAI-compatible router profile for Pi sessions.
/// Never carries credential values — only the environment variable name.
pub const RouterConfig = struct {
    baseURL: []const u8,
    apiKeyEnv: []const u8,
    contextWindow: ?u64 = null,
    maxTokens: ?u64 = null,

    pub const json_schema = .{ .require_nullable_fields = false };

    pub fn isDiffusion(self: RouterConfig) bool {
        const trimmed = std.mem.trimEnd(u8, self.baseURL, "/");
        return std.mem.eql(u8, trimmed, diffusion_url);
    }
};

/// Built-in Diffusion router profile.
pub const diffusion_router: RouterConfig = .{
    .baseURL = diffusion_url,
    .apiKeyEnv = diffusion_api_key_env,
};

/// Per-model Pi compaction limit override.
pub const CompactionOverride = struct {
    reserveTokens: ?u64 = null,
    keepRecentTokens: ?u64 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// Pi compaction settings stored in `~/.agent/config.json`.
pub const CompactionConfig = struct {
    enabled: ?bool = null,
    reserveTokens: ?u64 = null,
    keepRecentTokens: ?u64 = null,
    modelOverrides: ?codec.Map(CompactionOverride) = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// Typed `~/.agent/config.json` schema decoded directly via `codec.Codec(UserConfig)`.
pub const UserConfig = struct {
    default: ?[]const u8 = null,
    providers: ?codec.Map([]const u8) = null,
    callers: ?codec.Map([]const u8) = null,
    roles: ?codec.Map(RoleConfig) = null,
    aliases: ?codec.Map([]const u8) = null,
    router: ?[]const u8 = null,
    routers: ?codec.Map(RouterConfig) = null,
    access: ?Access = null,
    compaction: ?CompactionConfig = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const UserConfigCodec = codec.Codec(UserConfig);

/// Comptime starter configuration matching `starter-config.json`.
/// Guaranteed to round-trip cleanly through `Codec(UserConfig)`.
pub const starter_config: UserConfig = .{
    .default = "sol",
    .providers = .{
        .entries = &.{
            .{ .key = "agy", .value = "gemini-4-neon-low" },
            .{ .key = "claude", .value = "sonnet" },
            .{ .key = "codex", .value = "sol" },
            .{ .key = "codex-app-server", .value = "sol" },
            .{ .key = "pi", .value = "deepseek-flash" },
        },
    },
    .callers = .{
        .entries = &.{
            .{ .key = "claude", .value = "sol" },
            .{ .key = "codex", .value = "opus" },
        },
    },
    .roles = .{
        .entries = &.{
            .{ .key = "df-sprint-plan/claude", .value = .{ .model = "fable" } },
            .{ .key = "df-sprint-plan/codex", .value = .{ .model = "sol" } },
        },
    },
    .aliases = .{ .entries = &.{} },
    .router = "diffusion",
    .routers = .{
        .entries = &.{
            .{ .key = "diffusion", .value = diffusion_router },
        },
    },
};

/// Arena-owned decoded user configuration.
pub const LoadedConfig = struct {
    arena: std.heap.ArenaAllocator,
    config: UserConfig = .{},
    path: ?[]const u8 = null,

    pub fn deinit(self: *LoadedConfig) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Provenance of each resolved selection field in `--explain` output.
pub const ExplainSources = struct {
    provider: []const u8,
    model: []const u8,
    effort: ?[]const u8 = null,
    access: []const u8,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// Public router summary emitted in `--explain` output (never carries secrets).
pub const ExplainRouter = struct {
    baseURL: []const u8,
    apiKeyEnv: []const u8,
    contextWindow: ?u64 = null,
    maxTokens: ?u64 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// Deterministic declaration-order `--explain` JSON payload serialized via `Codec(Explanation)`.
/// Never contains credentials or `--harness-args`.
pub const Explanation = struct {
    provider: Provider,
    transport: Transport,
    model: []const u8,
    effort: ?Effort = null,
    access: Access,
    workdir: ?[]const u8 = null,
    role: ?[]const u8 = null,
    caller: Caller,
    sources: ExplainSources,
    capabilities: Capabilities,
    tools: ?ToolFilter = null,
    router: ?ExplainRouter = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Explain = Explanation;
pub const ExplanationCodec = codec.Codec(Explanation);

/// Inputs for fresh selection and preflight validation.
pub const SelectRequest = struct {
    provider: ?Provider = null,
    model: ?[]const u8 = null,
    role: ?[]const u8 = null,
    router: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    /// Raw `--effort` value if provided.
    /// - `null`: omitted (inherit role effort or provider default).
    /// - `""`: explicitly clear role effort (`null`).
    /// - non-empty: validated against `types.Effort` enum (rejects arbitrary strings).
    effort: ?[]const u8 = null,
    access: ?Access = null,
    /// Raw `--harness-args` string if provided (shell-quoted split without expansion).
    harness_args: ?[]const u8 = null,
    /// Optional workdir included in `--explain`.
    workdir: ?[]const u8 = null,
};

/// Inputs for per-turn access resolution and route compatibility validation.
pub const TurnAccessRequest = struct {
    access: ?Access = null,
    role: ?[]const u8 = null,
};

pub const ResolveAccessError = error{
    MissingRole,
    UnsupportedAccess,
    InvalidToolFilter,
    UnsupportedToolFilter,
    InvalidClaudeTool,
    OutOfMemory,
};

pub const DispatchSupportError = error{
    UnsupportedProvider,
};

/// Arena-owned resolved selection validated for native preflight constraints.
pub const Selection = struct {
    arena: std.heap.ArenaAllocator,
    provider: Provider,
    transport: Transport,
    model: []const u8,
    effort: ?Effort = null,
    access: Access,
    source: []const u8,
    provider_source: []const u8,
    effort_source: ?[]const u8 = null,
    access_source: []const u8,
    role: ?[]const u8 = null,
    caller: Caller,
    workdir: ?[]const u8 = null,
    tools: ?ToolFilter = null,
    router: ?RouterConfig = null,
    harness_args: []const []const u8 = &.{},
    capabilities: Capabilities,

    pub fn deinit(self: *Selection) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Rejects provider routes not implemented for execution in Sprint 0019
    /// before any session directory or child process is created.
    pub fn ensureDispatchSupported(self: *const Selection) DispatchSupportError!void {
        if (self.transport != .@"codex-exec") return error.UnsupportedProvider;
    }

    /// Builds a borrowed `Explanation` view (valid for the lifetime of `self`).
    pub fn toExplanation(self: *const Selection) Explanation {
        const active_tools: ?ToolFilter = if (self.tools) |t|
            (if (t.isEmpty()) null else t)
        else
            null;
        const explain_router: ?ExplainRouter = if (self.router) |r| .{
            .baseURL = r.baseURL,
            .apiKeyEnv = r.apiKeyEnv,
            .contextWindow = if (r.contextWindow) |cw| (if (cw == 0) null else cw) else null,
            .maxTokens = if (r.maxTokens) |mt| (if (mt == 0) null else mt) else null,
        } else null;

        return .{
            .provider = self.provider,
            .transport = self.transport,
            .model = self.model,
            .effort = self.effort,
            .access = self.access,
            .workdir = self.workdir,
            .role = self.role,
            .caller = self.caller,
            .sources = .{
                .provider = self.provider_source,
                .model = self.source,
                .effort = self.effort_source,
                .access = self.access_source,
            },
            .capabilities = self.capabilities,
            .tools = active_tools,
            .router = explain_router,
        };
    }

    /// Writes the deterministic `--explain` JSON object (without trailing newline)
    /// directly through `Codec(Explanation).encode`.
    pub fn writeExplanationJson(self: *const Selection, writer: *std.Io.Writer) codec.EncodeError!void {
        return ExplanationCodec.encode(writer, self.toExplanation());
    }
};

// ---------------------------------------------------------------------------
// Error sets
// ---------------------------------------------------------------------------

pub const RouterError = error{
    InvalidRouterUrl,
    InvalidRouterScheme,
    InvalidApiKeyEnv,
    InvalidRouterLimits,
};

pub const ValidateConfigError = RouterError || error{
    InvalidAlias,
    InvalidProvider,
    InvalidCaller,
    InvalidRoleName,
    InvalidModelName,
    InvalidToolFilter,
    InvalidToolName,
    InvalidRouterName,
    UnknownRouter,
    InvalidCompactionModel,
    OutOfMemory,
};

pub const ParseConfigError = codec.DecodeError || ValidateConfigError;

pub const LoadConfigError = ParseConfigError || error{
    MissingHome,
    ConfigTooLarge,
    IoFailed,
};

pub const CreateConfigError = error{
    MissingHome,
    ExistingConfig,
    IoFailed,
    OutOfMemory,
};

pub const HarnessArgsError = error{
    NulInHarnessArgs,
    TrailingEscape,
    UnclosedQuote,
    EmptyHarnessArgs,
};

pub const ResolveError = catalog.ResolveError || RouterError || HarnessArgsError || error{
    MissingRole,
    MissingProviderDefault,
    NoDefaultModel,
    InvalidModelName,
    UnknownRouter,
    RouterUrlRequiresApiKeyEnv,
    ApiKeyEnvRequiresRouter,
    InvalidEffort,
    UnsupportedEffort,
    EffortConflict,
    UnsupportedAccess,
    InvalidToolFilter,
    UnsupportedToolFilter,
    InvalidClaudeTool,
    UnsupportedHarnessArgs,
    HarnessArgsRequiresFullAccess,
    ForbiddenHarnessArg,
    OutOfMemory,
};

pub const TimeoutError = error{
    InvalidTimeout,
    NonPositiveTimeout,
    TimeoutOverflow,
};

// ---------------------------------------------------------------------------
// Enum parsers & helpers
// ---------------------------------------------------------------------------

pub fn parseAccess(raw: []const u8) ?Access {
    return std.meta.stringToEnum(Access, raw);
}

pub fn parseEffort(raw: []const u8) ?Effort {
    return std.meta.stringToEnum(Effort, raw);
}

pub fn parseProvider(raw: []const u8) ?Provider {
    return catalog.parseProvider(raw);
}

pub fn parseCaller(raw: []const u8) ?Caller {
    return std.meta.stringToEnum(Caller, raw);
}

/// Returns whether `name` is a valid POSIX environment variable identifier (`[A-Za-z_][A-Za-z0-9_]*`).
pub fn isValidEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!((first >= 'A' and first <= 'Z') or (first >= 'a' and first <= 'z') or first == '_')) {
        return false;
    }
    for (name[1..]) |b| {
        if (!((b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '_')) {
            return false;
        }
    }
    return true;
}

/// Capabilities supported by each transport in Sprint 0019.
pub fn capabilitiesFor(transport: Transport) Capabilities {
    return switch (transport) {
        .@"codex-exec" => .{
            .resume_session = true,
            .fork = false,
            .steer = false,
            .output_schema = true,
        },
        .@"codex-app-server", .claude, .agy, .pi => .{
            .resume_session = false,
            .fork = false,
            .steer = false,
            .output_schema = false,
        },
    };
}

/// Returns `<home>/.agent/config.json` (trimming redundant trailing slashes on `home`).
pub fn configPath(gpa: std.mem.Allocator, home: []const u8) (error{ MissingHome, OutOfMemory })![]u8 {
    if (home.len == 0) return error.MissingHome;
    const trimmed = trimTrailingSlashes(home);
    if (std.mem.eql(u8, trimmed, "/")) {
        return try gpa.dupe(u8, "/.agent/config.json");
    }
    return try std.fmt.allocPrint(gpa, "{s}/.agent/config.json", .{trimmed});
}

fn agentDirPath(gpa: std.mem.Allocator, home: []const u8) (error{ MissingHome, OutOfMemory })![]u8 {
    if (home.len == 0) return error.MissingHome;
    const trimmed = trimTrailingSlashes(home);
    if (std.mem.eql(u8, trimmed, "/")) {
        return try gpa.dupe(u8, "/.agent");
    }
    return try std.fmt.allocPrint(gpa, "{s}/.agent", .{trimmed});
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') {
        end -= 1;
    }
    return path[0..end];
}

// ---------------------------------------------------------------------------
// Router validation
// ---------------------------------------------------------------------------

/// Validates a Pi router profile's URL, scheme, credential env name, and token limits.
/// Plain HTTP is accepted only for literal loopback hosts `localhost`, `127.0.0.1`, or `[::1]`.
pub fn validateRouter(r: RouterConfig) RouterError!void {
    try validateRouterUrl(r.baseURL);
    if (!isValidEnvName(r.apiKeyEnv)) return error.InvalidApiKeyEnv;
    if (r.contextWindow) |cw| {
        if (cw > 0) {
            if (r.maxTokens) |mt| {
                if (mt > cw) return error.InvalidRouterLimits;
            }
        }
    }
}

pub fn routerErrorMessage(err: RouterError) []const u8 {
    return switch (err) {
        error.InvalidRouterUrl => "baseURL must be an absolute URL without credentials, query, or fragment",
        error.InvalidRouterScheme => "baseURL requires HTTPS or loopback HTTP",
        error.InvalidApiKeyEnv => "apiKeyEnv must name an environment variable",
        error.InvalidRouterLimits => "contextWindow and maxTokens must describe positive limits when supplied, with maxTokens at most contextWindow",
    };
}

fn validateRouterUrl(raw: []const u8) RouterError!void {
    if (raw.len == 0) return error.InvalidRouterUrl;
    for (raw) |b| {
        if (b < 0x20 or b == 0x7f) return error.InvalidRouterUrl;
        if (b == '?' or b == '#') return error.InvalidRouterUrl;
    }

    const sep = std.mem.indexOf(u8, raw, "://") orelse return error.InvalidRouterUrl;
    if (sep == 0) return error.InvalidRouterUrl;
    const scheme = raw[0..sep];
    // Scheme must start with ASCII letter and contain only [A-Za-z0-9+.-].
    if (!std.ascii.isAlphabetic(scheme[0])) return error.InvalidRouterUrl;
    for (scheme[1..]) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '+' or b == '-' or b == '.')) {
            return error.InvalidRouterUrl;
        }
    }

    const after_scheme = raw[sep + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after_scheme, '/');
    const authority = if (slash) |i| after_scheme[0..i] else after_scheme;
    if (authority.len == 0) return error.InvalidRouterUrl;

    // Reject credentials, percent-encoding, or whitespace inside authority.
    for (authority) |b| {
        if (b == '@' or b == '%' or b == ' ' or b == '\t') return error.InvalidRouterUrl;
    }

    const hostname: []const u8 = if (authority[0] == '[') blk: {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidRouterUrl;
        if (close <= 1) return error.InvalidRouterUrl;
        const tail = authority[close + 1 ..];
        if (tail.len > 0) {
            if (tail[0] != ':' or tail.len == 1) return error.InvalidRouterUrl;
            for (tail[1..]) |d| {
                if (!std.ascii.isDigit(d)) return error.InvalidRouterUrl;
            }
        }
        break :blk authority[1..close];
    } else blk: {
        if (std.mem.indexOfAny(u8, authority, "[]") != null) return error.InvalidRouterUrl;
        if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
            const port = authority[colon + 1 ..];
            if (port.len == 0) return error.InvalidRouterUrl;
            for (port) |d| {
                if (!std.ascii.isDigit(d)) return error.InvalidRouterUrl;
            }
            break :blk authority[0..colon];
        }
        break :blk authority;
    };

    if (hostname.len == 0) return error.InvalidRouterUrl;

    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
    const is_http = std.ascii.eqlIgnoreCase(scheme, "http");
    const is_loopback = std.mem.eql(u8, hostname, "localhost") or
        std.mem.eql(u8, hostname, "127.0.0.1") or
        std.mem.eql(u8, hostname, "::1");

    if (!is_https and !(is_http and is_loopback)) {
        return error.InvalidRouterScheme;
    }
}

// ---------------------------------------------------------------------------
// Config decode, validation, loading & atomic starter creation
// ---------------------------------------------------------------------------

/// Decodes and validates a `UserConfig` JSON document directly via `Codec(UserConfig)`.
///
/// The returned `LoadedConfig` owns its own arena; scratch decode state is freed
/// before this function returns. When `err_msg` is non-null and an error occurs,
/// `*err_msg` is populated with an actionable diagnostic allocated from `gpa`.
pub fn parseConfig(
    gpa: std.mem.Allocator,
    input: []const u8,
    err_msg: ?*[]const u8,
) ParseConfigError!LoadedConfig {
    resetErrMsg(err_msg);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();

    var ws = UserConfigCodec.Workspace.init(gpa);
    defer ws.deinit();

    var seg_buf: [codec.max_depth]codec.Segment = undefined;
    var diag: codec.Diagnostic = .{ .storage = &seg_buf };

    const cfg = UserConfigCodec.decodeWithWorkspace(arena.allocator(), &ws, input, &diag) catch |err| {
        if (err_msg) |out| {
            out.* = formatDecodeDiagnostic(gpa, input, err, &diag) catch "";
        }
        return err;
    };

    try validateConfig(cfg, gpa, err_msg);

    return .{
        .arena = arena,
        .config = cfg,
        .path = null,
    };
}

/// Semantically validates a decoded `UserConfig`.
pub fn validateConfig(
    cfg: UserConfig,
    err_alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
) ValidateConfigError!void {
    resetErrMsg(err_msg);

    // 1. Aliases: single-hop unversioned built-in family -> same-provider native ID.
    if (cfg.aliases) |aliases| {
        for (aliases.entries) |entry| {
            const fam = catalog.findFamily(entry.key) orelse {
                setErrFmt(err_alloc, err_msg, "aliases[\"{s}\"] must name an unversioned built-in family", .{entry.key});
                return error.InvalidAlias;
            };
            if (!catalog.isValidName(entry.value)) {
                setErrFmt(err_alloc, err_msg, "aliases[\"{s}\"] must be nonblank and contain no whitespace", .{entry.key});
                return error.InvalidAlias;
            }
            const fam_provider = fam.latestMember().provider;
            if (catalog.alias(entry.value) != null or catalog.nativeProvider(entry.value) != fam_provider) {
                setErrFmt(err_alloc, err_msg, "aliases[\"{s}\"] must pin a native {s} model ID (single-hop only)", .{
                    entry.key,
                    catalog.providerName(fam_provider),
                });
                return error.InvalidAlias;
            }
        }
    }

    // 2. Provider defaults.
    if (cfg.providers) |providers| {
        for (providers.entries) |entry| {
            if (catalog.parseProvider(entry.key) == null) {
                setErrFmt(err_alloc, err_msg, "providers[\"{s}\"] is not a supported provider", .{entry.key});
                return error.InvalidProvider;
            }
            if (!catalog.isValidName(entry.value)) {
                setErrFmt(err_alloc, err_msg, "providers[\"{s}\"] must be nonblank and contain no whitespace", .{entry.key});
                return error.InvalidModelName;
            }
        }
    }

    // 3. Caller defaults (configurable agent callers: claude, codex).
    if (cfg.callers) |callers| {
        for (callers.entries) |entry| {
            if (!std.mem.eql(u8, entry.key, "claude") and !std.mem.eql(u8, entry.key, "codex")) {
                setErrFmt(err_alloc, err_msg, "callers[\"{s}\"] is not a supported caller (expected \"claude\" or \"codex\")", .{entry.key});
                return error.InvalidCaller;
            }
            if (!catalog.isValidName(entry.value)) {
                setErrFmt(err_alloc, err_msg, "callers[\"{s}\"] must be nonblank and contain no whitespace", .{entry.key});
                return error.InvalidModelName;
            }
        }
    }

    // 4. Roles.
    if (cfg.roles) |roles| {
        for (roles.entries) |entry| {
            if (!catalog.isValidName(entry.key)) {
                setErrFmt(err_alloc, err_msg, "role name \"{s}\" must be nonblank and contain no whitespace", .{entry.key});
                return error.InvalidRoleName;
            }
            const role = entry.value;
            if (role.model) |model| {
                if (model.len > 0 and !catalog.isValidName(model)) {
                    setErrFmt(err_alloc, err_msg, "roles[\"{s}\"].model must be nonblank and contain no whitespace", .{entry.key});
                    return error.InvalidModelName;
                }
            }
            if (role.tools) |tools| {
                if (tools.allow != null and tools.deny != null) {
                    setErrFmt(err_alloc, err_msg, "roles[\"{s}\"].tools may set allow or deny, not both", .{entry.key});
                    return error.InvalidToolFilter;
                }
                if (tools.list()) |active| {
                    const key_name = @tagName(active.kind);
                    for (active.names) |tool| {
                        if (!catalog.isValidName(tool)) {
                            setErrFmt(err_alloc, err_msg, "roles[\"{s}\"].tools.{s} contains invalid tool name \"{s}\"", .{
                                entry.key,
                                key_name,
                                tool,
                            });
                            return error.InvalidToolName;
                        }
                    }
                }
            }
        }
    }

    // 5. Global default model.
    if (cfg.default) |def| {
        if (def.len > 0 and !catalog.isValidName(def)) {
            setErrFmt(err_alloc, err_msg, "default must be nonblank and contain no whitespace", .{});
            return error.InvalidModelName;
        }
    }

    // 6. Routers & default router reference.
    if (cfg.routers) |routers| {
        for (routers.entries) |entry| {
            if (!catalog.isValidName(entry.key)) {
                setErrFmt(err_alloc, err_msg, "router name \"{s}\" must be nonblank and contain no whitespace", .{entry.key});
                return error.InvalidRouterName;
            }
            validateRouter(entry.value) catch |err| {
                setErrFmt(err_alloc, err_msg, "routers[\"{s}\"].{s}", .{ entry.key, routerErrorMessage(err) });
                return err;
            };
        }
    }
    if (cfg.router) |router_name| {
        if (router_name.len > 0 and !std.mem.eql(u8, router_name, "diffusion")) {
            const exists = if (cfg.routers) |routers| routers.get(router_name) != null else false;
            if (!exists) {
                setErrFmt(err_alloc, err_msg, "router \"{s}\" has no entry in routers", .{router_name});
                return error.UnknownRouter;
            }
        }
    }

    // 7. Pi compaction overrides.
    if (cfg.compaction) |comp| {
        if (comp.modelOverrides) |overrides| {
            for (overrides.entries) |entry| {
                if (!catalog.isValidName(entry.key)) {
                    setErrFmt(err_alloc, err_msg, "compaction.modelOverrides[\"{s}\"] must be a nonblank model name without whitespace", .{entry.key});
                    return error.InvalidCompactionModel;
                }
            }
        }
    }
}

/// Loads `~/.agent/config.json` from `home` (independent of session state dir).
/// - Missing or empty `home` returns `error.MissingHome`.
/// - Missing file returns an empty `LoadedConfig`.
/// - Files exceeding `max_config_bytes` (1 MiB) return `error.ConfigTooLarge`.
pub fn loadHomeConfig(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    err_msg: ?*[]const u8,
) LoadConfigError!LoadedConfig {
    resetErrMsg(err_msg);

    const home_slice = home orelse {
        setErrFmt(gpa, err_msg, "$HOME is not defined", .{});
        return error.MissingHome;
    };
    if (home_slice.len == 0) {
        setErrFmt(gpa, err_msg, "$HOME is not defined", .{});
        return error.MissingHome;
    }

    const path = try configPath(gpa, home_slice);
    defer gpa.free(path);

    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const owned_path = try arena.allocator().dupe(u8, path);
            return .{
                .arena = arena,
                .config = .{},
                .path = owned_path,
            };
        },
        else => {
            setErrFmt(gpa, err_msg, "failed to open {s}: {s}", .{ path, @errorName(err) });
            return error.IoFailed;
        },
    };
    defer file.close(io);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);

    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => {
                setErrFmt(gpa, err_msg, "failed to read {s}: {s}", .{ path, @errorName(err) });
                return error.IoFailed;
            },
        };
        if (n == 0) break;
        if (raw.items.len + n > max_config_bytes) {
            setErrFmt(gpa, err_msg, "{s}: config file exceeds {d} byte limit", .{ path, max_config_bytes });
            return error.ConfigTooLarge;
        }
        try raw.appendSlice(gpa, chunk[0..n]);
    }

    var parse_err: []const u8 = "";
    var loaded = parseConfig(gpa, raw.items, if (err_msg != null) &parse_err else null) catch |err| {
        if (err_msg) |out| {
            if (parse_err.len > 0) {
                defer gpa.free(parse_err);
                out.* = std.fmt.allocPrint(gpa, "{s}: {s}", .{ path, parse_err }) catch "";
            } else {
                out.* = std.fmt.allocPrint(gpa, "{s}: {s}", .{ path, @errorName(err) }) catch "";
            }
        }
        return err;
    };
    errdefer loaded.deinit();

    loaded.path = try loaded.arena.allocator().dupe(u8, path);
    return loaded;
}

/// Encodes `starter_config` through `Codec(UserConfig)` and formats it as clean,
/// editable 2-space-indented JSON with a trailing newline.
pub fn formatStarterConfigJson(writer: *std.Io.Writer) (codec.EncodeError || std.Io.Writer.Error)!void {
    var compact_buf: [1024]u8 = undefined;
    var compact_w = std.Io.Writer.fixed(&compact_buf);
    try UserConfigCodec.encode(&compact_w, starter_config);
    try prettyPrintJson(writer, compact_w.buffered());
    try writer.writeByte('\n');
}

/// Atomically creates `~/.agent/config.json` (`0600` inside `0700` `~/.agent`)
/// without overwriting any existing file, symlink, or directory.
///
/// Returns the created path allocated from `gpa`. Fails atomically with
/// `error.ExistingConfig` if anything already exists or another creator wins.
pub fn createStarterConfig(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
) CreateConfigError![]u8 {
    if (home.len == 0) return error.MissingHome;

    const dir_path = try agentDirPath(gpa, home);
    defer gpa.free(dir_path);

    const cfg_path = try configPath(gpa, home);
    errdefer gpa.free(cfg_path);

    // Encode starter_config through Codec(UserConfig) before touching the filesystem.
    var json_buf: [2048]u8 = undefined;
    var json_w = std.Io.Writer.fixed(&json_buf);
    formatStarterConfigJson(&json_w) catch return error.IoFailed;
    const content = json_w.buffered();

    // Open or create `~/.agent` with mode 0700 and `.iterate = true` (non-O_PATH for fsync).
    var agent_dir = std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .iterate = true },
    }) catch return error.IoFailed;
    defer agent_dir.close(io);

    // Fast non-following existence check (catches regular files, dirs, and dangling symlinks).
    if (agent_dir.statFile(io, "config.json", .{ .follow_symlinks = false })) |_| {
        return error.ExistingConfig;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.IoFailed,
    }

    // Atomic no-overwrite publish via createFileAtomic(.replace = false) + sync + link + dir fsync.
    var af = agent_dir.createFileAtomic(io, "config.json", .{
        .permissions = .fromMode(0o600),
        .replace = false,
    }) catch return error.IoFailed;
    defer af.deinit(io);

    var wbuf: [1024]u8 = undefined;
    var w = af.file.writer(io, &wbuf);
    w.interface.writeAll(content) catch return error.IoFailed;
    w.interface.flush() catch return error.IoFailed;
    af.file.sync(io) catch return error.IoFailed;

    af.link(io) catch |err| switch (err) {
        error.PathAlreadyExists, error.IsDir => return error.ExistingConfig,
        else => return error.IoFailed,
    };

    try fsyncDir(agent_dir);
    return cfg_path;
}

fn fsyncDir(dir: std.Io.Dir) error{IoFailed}!void {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        while (true) {
            const rc = linux.fsync(dir.handle);
            switch (linux.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                else => return error.IoFailed,
            }
        }
    }
}

/// Deterministic 2-space pretty-printer for valid compact JSON produced by `Codec(T).encode`.
fn prettyPrintJson(writer: *std.Io.Writer, compact: []const u8) std.Io.Writer.Error!void {
    var indent: usize = 0;
    var in_string = false;
    var escaped = false;
    var i: usize = 0;

    while (i < compact.len) : (i += 1) {
        const ch = compact[i];
        if (in_string) {
            try writer.writeByte(ch);
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        switch (ch) {
            '"' => {
                in_string = true;
                try writer.writeByte(ch);
            },
            '{', '[' => {
                try writer.writeByte(ch);
                const close: u8 = if (ch == '{') '}' else ']';
                if (i + 1 < compact.len and compact[i + 1] == close) {
                    try writer.writeByte(close);
                    i += 1;
                } else {
                    indent += 1;
                    try writer.writeByte('\n');
                    try writeIndent(writer, indent);
                }
            },
            '}', ']' => {
                indent -= 1;
                try writer.writeByte('\n');
                try writeIndent(writer, indent);
                try writer.writeByte(ch);
            },
            ',' => {
                try writer.writeAll(",\n");
                try writeIndent(writer, indent);
            },
            ':' => {
                try writer.writeAll(": ");
            },
            else => try writer.writeByte(ch),
        }
    }
}

fn writeIndent(writer: *std.Io.Writer, level: usize) std.Io.Writer.Error!void {
    for (0..level) |_| try writer.writeAll("  ");
}

// ---------------------------------------------------------------------------
// Selection & preflight validation
// ---------------------------------------------------------------------------

/// Alias for `resolveSelection`.
pub const resolve = resolveSelection;

/// Resolves provider, transport, model, effort, access, role tools, Pi router,
/// and `--harness-args` in exact precedence order, rejecting invalid or
/// unsupported combinations before any session or process creation.
///
/// Validates all 5 provider routes so `--explain` works for every provider.
/// Call `selection.ensureDispatchSupported()` prior to launching a session.
pub fn resolveSelection(
    gpa: std.mem.Allocator,
    req: SelectRequest,
    cfg: UserConfig,
    caller: Caller,
    err_msg: ?*[]const u8,
) ResolveError!Selection {
    resetErrMsg(err_msg);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    // 1. Provider + --router conflict check.
    var explicit_provider: ?Provider = req.provider;
    const provider_source_str: []const u8 = if (req.provider != null)
        "--provider"
    else if (req.router != null and req.router.?.len > 0)
        "--router"
    else
        "catalog";

    if (req.router) |r| {
        if (r.len > 0) {
            if (explicit_provider) |p| {
                if (p != .pi) {
                    setErrFmt(gpa, err_msg, "--router selects pi, conflicting with --provider {s}", .{
                        catalog.providerName(p),
                    });
                    return error.ProviderConflict;
                }
            }
            explicit_provider = .pi;
        }
    }

    // 2. Role lookup.
    var role_name: ?[]const u8 = null;
    var role_cfg: ?*const RoleConfig = null;
    if (req.role) |rn| {
        if (rn.len > 0) {
            role_name = rn;
            role_cfg = if (cfg.roles) |roles| roles.get(rn) else null;
            if (role_cfg == null) {
                setErrFmt(gpa, err_msg, "missing roles[\"{s}\"]; run agent --create-config or add the role", .{rn});
                return error.MissingRole;
            }
        }
    }

    // 3. Model & source precedence:
    //    explicit --model -> role model -> explicit --provider default -> caller default -> global default
    var raw_model: []const u8 = undefined;
    var model_source: []const u8 = undefined;

    if (req.model != null and req.model.?.len > 0) {
        raw_model = req.model.?;
        model_source = try alloc.dupe(u8, "--model");
    } else if (role_cfg != null and role_cfg.?.model != null and role_cfg.?.model.?.len > 0) {
        raw_model = role_cfg.?.model.?;
        model_source = try std.fmt.allocPrint(alloc, "roles[\"{s}\"].model", .{role_name.?});
    } else if (explicit_provider) |p| {
        const pname = catalog.providerName(p);
        const pval = if (cfg.providers) |provs| provs.get(pname) else null;
        if (pval == null or pval.?.*.len == 0) {
            setErrFmt(gpa, err_msg, "missing providers[\"{s}\"]; run agent --create-config or pass --model", .{pname});
            return error.MissingProviderDefault;
        }
        raw_model = pval.?.*;
        model_source = try std.fmt.allocPrint(alloc, "providers[\"{s}\"]", .{pname});
    } else if (callerDefault(cfg, caller)) |cval| {
        raw_model = cval;
        model_source = try std.fmt.allocPrint(alloc, "callers[\"{s}\"]", .{@tagName(caller)});
    } else if (cfg.default != null and cfg.default.?.len > 0) {
        raw_model = cfg.default.?;
        model_source = try alloc.dupe(u8, "default");
    } else {
        setErrFmt(gpa, err_msg, "no configured default model; run agent --create-config and set default, or pass --model", .{});
        return error.NoDefaultModel;
    }

    // 4. Router & catalog resolution.
    var router_selected: ?RouterConfig = if (explicit_provider == .pi)
        try selectRouter(alloc, gpa, req, cfg, err_msg)
    else
        null;

    var resolved_provider: Provider = undefined;
    var resolved_model_id: []const u8 = undefined;

    if (router_selected != null and !router_selected.?.isDiffusion()) {
        if (!catalog.isValidName(raw_model)) {
            setErrFmt(gpa, err_msg, "{s}: model name must be nonblank and contain no whitespace", .{model_source});
            return error.InvalidModelName;
        }
        resolved_provider = .pi;
        resolved_model_id = raw_model;
    } else {
        var cat_fail: catalog.ResolveFailure = undefined;
        const cat_model = catalog.resolveDetailed(raw_model, explicit_provider, cfg.aliases, &cat_fail) catch |err| {
            if (err_msg) |out| {
                var fbuf: [512]u8 = undefined;
                var fw = std.Io.Writer.fixed(&fbuf);
                cat_fail.formatMessage(&fw) catch {};
                out.* = std.fmt.allocPrint(gpa, "{s}: {s}", .{ model_source, fw.buffered() }) catch "";
            }
            return err;
        };
        resolved_provider = cat_model.provider;
        resolved_model_id = cat_model.id;
    }

    if (router_selected == null and resolved_provider == .pi) {
        const selected = try selectRouter(alloc, gpa, req, cfg, err_msg);
        if (!selected.isDiffusion()) {
            // Custom Pi routers accept exact literal model IDs even if a shorthand selected Pi.
            resolved_model_id = raw_model;
        }
        router_selected = selected;
    }

    if (router_selected == null and req.api_key_env != null and req.api_key_env.?.len > 0) {
        setErrFmt(gpa, err_msg, "--api-key-env requires a Pi router", .{});
        return error.ApiKeyEnvRequiresRouter;
    }

    // 5. Effort resolution & enum validation (prevents TOML injection).
    //    Explicit `--effort ""` clears role effort; non-empty must match `types.Effort`.
    var resolved_effort: ?Effort = null;
    var effort_source: ?[]const u8 = null;

    if (req.effort) |raw_eff| {
        effort_source = try alloc.dupe(u8, "--effort");
        if (raw_eff.len == 0) {
            resolved_effort = null;
        } else {
            resolved_effort = parseEffort(raw_eff) orelse {
                setErrFmt(gpa, err_msg, "invalid --effort \"{s}\" (expected none, minimal, low, medium, high, xhigh, or max)", .{raw_eff});
                return error.InvalidEffort;
            };
        }
    } else if (role_cfg != null and role_cfg.?.effort != null) {
        resolved_effort = role_cfg.?.effort.?;
        effort_source = try std.fmt.allocPrint(alloc, "roles[\"{s}\"].effort", .{role_name.?});
    }

    // 6. Access precedence: explicit --access -> role access -> config access -> built-in full.
    var resolved_access: Access = .full;
    var access_source: []const u8 = undefined;
    if (req.access) |acc| {
        resolved_access = acc;
        access_source = try alloc.dupe(u8, "--access");
    } else if (role_cfg != null and role_cfg.?.access != null) {
        resolved_access = role_cfg.?.access.?;
        access_source = try std.fmt.allocPrint(alloc, "roles[\"{s}\"].access", .{role_name.?});
    } else if (cfg.access) |acc| {
        resolved_access = acc;
        access_source = try alloc.dupe(u8, "access");
    } else {
        resolved_access = .full;
        access_source = try alloc.dupe(u8, "built-in");
    }

    const transport = catalog.defaultTransport(resolved_provider);

    // 7. Role tool filter validation & route support.
    var owned_tools: ?ToolFilter = null;
    var has_tool_filter = false;
    if (role_cfg) |rc| {
        if (rc.tools) |tf| {
            if (tf.allow != null and tf.deny != null) {
                setErrFmt(gpa, err_msg, "roles[\"{s}\"].tools may set allow or deny, not both", .{role_name.?});
                return error.InvalidToolFilter;
            }
            if (tf.list()) |active| {
                has_tool_filter = true;
                try checkToolSupport(transport, role_name.?, active, gpa, err_msg);
                owned_tools = try dupeToolFilter(alloc, tf);
            }
        }
    }

    // 8. Access support check by transport.
    try checkAccessSupport(transport, resolved_access, access_source, gpa, err_msg);

    // 9. Provider-specific effort support check.
    try checkEffortSupport(resolved_provider, resolved_model_id, resolved_effort, effort_source, gpa, err_msg);

    // 10. --harness-args transport gate, full-access gate, splitting & forbidden option checks.
    var owned_harness_args: []const []const u8 = &.{};
    if (req.harness_args) |raw_args| {
        switch (transport) {
            .@"codex-exec", .claude, .agy => {},
            .@"codex-app-server", .pi => {
                setErrFmt(gpa, err_msg, "--harness-args is not supported for {s}; use codex, claude, or agy", .{
                    @tagName(transport),
                });
                return error.UnsupportedHarnessArgs;
            },
        }
        if (resolved_access != .full) {
            setErrFmt(gpa, err_msg, "--harness-args requires full access ({s} selected {s})", .{
                access_source,
                @tagName(resolved_access),
            });
            return error.HarnessArgsRequiresFullAccess;
        }
        const split = splitHarnessArgs(alloc, raw_args) catch |err| {
            setErrFmt(gpa, err_msg, "--harness-args: {s}", .{harnessArgsErrorMessage(err)});
            return err;
        };
        try checkHarnessArgs(transport, split, has_tool_filter, gpa, err_msg);
        owned_harness_args = split;
    }

    // Copy remaining borrowed strings into Selection's arena so Selection is 100% self-contained.
    const owned_model = try alloc.dupe(u8, resolved_model_id);
    const owned_provider_source = try alloc.dupe(u8, provider_source_str);
    const owned_role: ?[]const u8 = if (role_name) |rn| try alloc.dupe(u8, rn) else null;
    const owned_workdir: ?[]const u8 = if (req.workdir) |wd| try alloc.dupe(u8, wd) else null;

    return .{
        .arena = arena,
        .provider = resolved_provider,
        .transport = transport,
        .model = owned_model,
        .effort = resolved_effort,
        .access = resolved_access,
        .source = model_source,
        .provider_source = owned_provider_source,
        .effort_source = effort_source,
        .access_source = access_source,
        .role = owned_role,
        .caller = caller,
        .workdir = owned_workdir,
        .tools = owned_tools,
        .router = router_selected,
        .harness_args = owned_harness_args,
        .capabilities = capabilitiesFor(transport),
    };
}

fn callerDefault(cfg: UserConfig, caller: Caller) ?[]const u8 {
    const callers = cfg.callers orelse return null;
    const entry = callers.get(@tagName(caller)) orelse return null;
    if (entry.*.len == 0) return null;
    return entry.*;
}

fn selectRouter(
    arena_alloc: std.mem.Allocator,
    err_alloc: std.mem.Allocator,
    req: SelectRequest,
    cfg: UserConfig,
    err_msg: ?*[]const u8,
) ResolveError!RouterConfig {
    const selector: []const u8 = if (req.router != null and req.router.?.len > 0)
        req.router.?
    else if (cfg.router != null and cfg.router.?.len > 0)
        cfg.router.?
    else
        "diffusion";

    var selected: RouterConfig = undefined;
    if (std.mem.indexOf(u8, selector, "://") != null) {
        const key_env = req.api_key_env orelse "";
        if (key_env.len == 0) {
            setErrFmt(err_alloc, err_msg, "--router URL requires --api-key-env", .{});
            return error.RouterUrlRequiresApiKeyEnv;
        }
        selected = .{
            .baseURL = selector,
            .apiKeyEnv = key_env,
        };
    } else if (cfg.routers != null and cfg.routers.?.get(selector) != null) {
        selected = cfg.routers.?.get(selector).?.*;
    } else if (std.mem.eql(u8, selector, "diffusion")) {
        selected = diffusion_router;
    } else {
        setErrFmt(err_alloc, err_msg, "missing routers[\"{s}\"]; run agent --create-config or add the router", .{selector});
        return error.UnknownRouter;
    }

    if (req.api_key_env) |override| {
        if (override.len > 0) selected.apiKeyEnv = override;
    }

    selected.baseURL = std.mem.trimEnd(u8, selected.baseURL, "/");
    validateRouter(selected) catch |err| {
        setErrFmt(err_alloc, err_msg, "router selection: {s}", .{routerErrorMessage(err)});
        return err;
    };

    return .{
        .baseURL = try arena_alloc.dupe(u8, selected.baseURL),
        .apiKeyEnv = try arena_alloc.dupe(u8, selected.apiKeyEnv),
        .contextWindow = selected.contextWindow,
        .maxTokens = selected.maxTokens,
    };
}

/// Resolves per-invocation access with identical precedence on every turn (fresh or `--resume`):
///   explicit `--access` -> role `access` -> config `"access"` -> built-in `.full`
/// and validates role existence, role tool filters, and access compatibility against `transport`.
///
/// Sessions never store or enforce an access policy across turns; callers resolve and pass
/// the resulting `Access` explicitly for each turn.
pub fn resolveTurnAccess(
    gpa: std.mem.Allocator,
    req: TurnAccessRequest,
    cfg: UserConfig,
    transport: Transport,
    err_msg: ?*[]const u8,
) ResolveAccessError!Access {
    resetErrMsg(err_msg);

    var role_name: ?[]const u8 = null;
    var role_cfg: ?*const RoleConfig = null;
    if (req.role) |rn| {
        if (rn.len > 0) {
            role_name = rn;
            role_cfg = if (cfg.roles) |roles| roles.get(rn) else null;
            if (role_cfg == null) {
                setErrFmt(gpa, err_msg, "missing roles[\"{s}\"]; run agent --create-config or add the role", .{rn});
                return error.MissingRole;
            }
        }
    }

    if (role_cfg) |rc| {
        if (rc.tools) |tf| {
            if (tf.allow != null and tf.deny != null) {
                setErrFmt(gpa, err_msg, "roles[\"{s}\"].tools may set allow or deny, not both", .{role_name.?});
                return error.InvalidToolFilter;
            }
            if (tf.list()) |active| {
                try checkToolSupport(transport, role_name.?, active, gpa, err_msg);
            }
        }
    }

    var owned_source: ?[]u8 = null;
    defer if (owned_source) |s| gpa.free(s);

    var resolved_access: Access = .full;
    var access_source: []const u8 = "built-in";
    if (req.access) |acc| {
        resolved_access = acc;
        access_source = "--access";
    } else if (role_cfg != null and role_cfg.?.access != null) {
        resolved_access = role_cfg.?.access.?;
        owned_source = try std.fmt.allocPrint(gpa, "roles[\"{s}\"].access", .{role_name.?});
        access_source = owned_source.?;
    } else if (cfg.access) |acc| {
        resolved_access = acc;
        access_source = "access";
    }

    try checkAccessSupport(transport, resolved_access, access_source, gpa, err_msg);
    return resolved_access;
}

fn checkAccessSupport(
    transport: Transport,
    access: Access,
    access_source: []const u8,
    err_alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
) error{UnsupportedAccess}!void {
    if (access == .workspace) {
        switch (transport) {
            .@"codex-exec", .@"codex-app-server" => {},
            .pi, .agy, .claude => {
                setErrFmt(err_alloc, err_msg, "{s} cannot honor access \"workspace\" from {s}: it has no native setting that confines writes to the workdir; choose full or read-only", .{
                    @tagName(transport),
                    access_source,
                });
                return error.UnsupportedAccess;
            },
        }
    }
    if (access == .@"read-only" and transport == .agy) {
        setErrFmt(err_alloc, err_msg, "agy cannot honor access \"read-only\" from {s}: its native modes do not enforce read-only; choose full", .{
            access_source,
        });
        return error.UnsupportedAccess;
    }
}

fn checkEffortSupport(
    provider: Provider,
    model_id: []const u8,
    effort: ?Effort,
    effort_source: ?[]const u8,
    err_alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
) ResolveError!void {
    const eff = effort orelse return;
    const src = effort_source orelse "--effort";
    switch (provider) {
        .pi => {
            setErrFmt(err_alloc, err_msg, "{s}: Pi does not support --effort", .{src});
            return error.UnsupportedEffort;
        },
        .codex, .@"codex-app-server" => {},
        .claude => {
            if (eff == .none or eff == .minimal) {
                setErrFmt(err_alloc, err_msg, "{s}: unsupported Claude effort \"{s}\"", .{ src, @tagName(eff) });
                return error.UnsupportedEffort;
            }
        },
        .agy => {
            if (eff == .none or eff == .minimal) {
                setErrFmt(err_alloc, err_msg, "{s}: unsupported Antigravity effort \"{s}\"", .{ src, @tagName(eff) });
                return error.UnsupportedEffort;
            }
            if (std.mem.lastIndexOfScalar(u8, model_id, '-')) |dash| {
                const suffix = model_id[dash + 1 ..];
                if (isStandardEffortName(suffix) and !std.mem.eql(u8, suffix, @tagName(eff))) {
                    setErrFmt(err_alloc, err_msg, "--effort {s} conflicts with model {s}", .{
                        @tagName(eff),
                        model_id,
                    });
                    return error.EffortConflict;
                }
            }
        },
    }
}

fn isStandardEffortName(s: []const u8) bool {
    return std.mem.eql(u8, s, "low") or
        std.mem.eql(u8, s, "medium") or
        std.mem.eql(u8, s, "high") or
        std.mem.eql(u8, s, "xhigh") or
        std.mem.eql(u8, s, "max");
}

fn checkToolSupport(
    transport: Transport,
    role_name: []const u8,
    active: ToolFilter.List,
    err_alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
) error{ UnsupportedToolFilter, InvalidClaudeTool }!void {
    const kind_str = @tagName(active.kind);
    switch (transport) {
        .pi => {},
        .claude => {
            for (active.names) |name| {
                if (name.len == 0 or !isClaudeLiteralToolName(name)) {
                    setErrFmt(err_alloc, err_msg, "claude cannot honor roles[\"{s}\"].tools.{s}: \"{s}\" is not an exact tool name", .{
                        role_name,
                        kind_str,
                        name,
                    });
                    return error.InvalidClaudeTool;
                }
                if (active.kind == .allow and std.mem.eql(u8, name, "default")) {
                    setErrFmt(err_alloc, err_msg, "claude cannot honor roles[\"{s}\"].tools.allow: --tools reads \"default\" as every built-in tool, not one tool", .{
                        role_name,
                    });
                    return error.InvalidClaudeTool;
                }
                if (active.kind == .allow and std.mem.startsWith(u8, name, "mcp__")) {
                    setErrFmt(err_alloc, err_msg, "claude cannot honor roles[\"{s}\"].tools.allow: cannot keep MCP tool \"{s}\" while selecting built-in tools", .{
                        role_name,
                        name,
                    });
                    return error.InvalidClaudeTool;
                }
            }
        },
        .@"codex-exec", .@"codex-app-server", .agy => {
            setErrFmt(err_alloc, err_msg, "{s} cannot honor roles[\"{s}\"].tools.{s}: it has no native tool selector", .{
                @tagName(transport),
                role_name,
                kind_str,
            });
            return error.UnsupportedToolFilter;
        },
    }
}

fn isClaudeLiteralToolName(name: []const u8) bool {
    for (name) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '-')) return false;
    }
    return true;
}

fn dupeToolFilter(alloc: std.mem.Allocator, tf: ToolFilter) std.mem.Allocator.Error!ToolFilter {
    return .{
        .allow = if (tf.allow) |a| try dupeStringSlice(alloc, a) else null,
        .deny = if (tf.deny) |d| try dupeStringSlice(alloc, d) else null,
    };
}

fn dupeStringSlice(alloc: std.mem.Allocator, src: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    const out = try alloc.alloc([]const u8, src.len);
    for (src, 0..) |s, i| {
        out[i] = try alloc.dupe(u8, s);
    }
    return out;
}

// ---------------------------------------------------------------------------
// --harness-args splitting and forbidden flag validation
// ---------------------------------------------------------------------------

pub fn harnessArgsErrorMessage(err: anytype) []const u8 {
    return switch (err) {
        error.NulInHarnessArgs => "NUL is not valid in an argument",
        error.TrailingEscape => "trailing escape",
        error.UnclosedQuote => "unclosed quote",
        error.EmptyHarnessArgs => "expected at least one argument",
        error.OutOfMemory => "out of memory",
    };
}

/// Splits `--harness-args` using shell-style quoting without variable expansion,
/// command substitution, globbing, or shell operators.
pub fn splitHarnessArgs(
    gpa: std.mem.Allocator,
    raw: []const u8,
) (HarnessArgsError || std.mem.Allocator.Error)![][]u8 {
    var args: std.ArrayList([]u8) = .empty;
    errdefer {
        for (args.items) |item| gpa.free(item);
        args.deinit(gpa);
    }

    var word: std.ArrayList(u8) = .empty;
    defer word.deinit(gpa);

    var quote: ?u8 = null;
    var started = false;
    var i: usize = 0;

    while (i < raw.len) {
        const ch = raw[i];
        if (ch == 0) {
            return error.NulInHarnessArgs;
        } else if (quote != null and quote.? == ch) {
            quote = null;
            i += 1;
        } else if (quote != '\'' and ch == '\\') {
            if (i + 1 >= raw.len) return error.TrailingEscape;
            const next = raw[i + 1];
            if (next == '\n') {
                i += 2;
                continue;
            }
            started = true;
            if (quote == null or next == '"' or next == '\\' or next == '$' or next == '`') {
                if (next == 0) return error.NulInHarnessArgs;
                try word.append(gpa, next);
                i += 2;
            } else {
                try word.append(gpa, '\\');
                i += 1;
            }
        } else if (quote != null) {
            try word.append(gpa, ch);
            i += 1;
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
            started = true;
            i += 1;
        } else if (ch == ' ' or ch == '\t' or ch == '\n') {
            if (started) {
                try args.append(gpa, try word.toOwnedSlice(gpa));
                started = false;
            }
            i += 1;
        } else {
            started = true;
            try word.append(gpa, ch);
            i += 1;
        }
    }

    if (quote != null) return error.UnclosedQuote;
    if (started) {
        try args.append(gpa, try word.toOwnedSlice(gpa));
    }
    if (args.items.len == 0) return error.EmptyHarnessArgs;

    return try args.toOwnedSlice(gpa);
}

const codex_owned_options = [_][]const u8{
    "-s",
    "--sandbox",
    "-C",
    "--cd",
    "-m",
    "--model",
    "--json",
    "--output-schema",
    "--full-auto",
    "--dangerously-bypass-approvals-and-sandbox",
    "-a",
    "--ask-for-approval",
};

const codex_owned_config_keys = [_][]const u8{
    "sandbox_mode",
    "approval_policy",
    "model",
    "model_reasoning_effort",
};

const claude_owned_options = [_][]const u8{
    "-p",
    "--print",
    "--output-format",
    "--input-format",
    "--model",
    "--effort",
    "--permission-mode",
    "--dangerously-skip-permissions",
    "--allow-dangerously-skip-permissions",
    "--settings",
    "--setting-sources",
    "--json-schema",
    "-r",
    "--resume",
    "-c",
    "--continue",
    "--session-id",
    "--fork-session",
    "--restricted",
};

const claude_tool_options = [_][]const u8{
    "--tools",
    "--allowedTools",
    "--allowed-tools",
    "--disallowedTools",
    "--disallowed-tools",
    "--strict-mcp-config",
    "--mcp-config",
};

const agy_owned_options = [_][]const u8{
    "p",
    "print",
    "prompt",
    "prompt-interactive",
    "i",
    "output-format",
    "input-format",
    "new-project",
    "project",
    "remote-agent",
    "remote-control",
    "json-schema",
    "model",
    "effort",
    "mode",
    "sandbox",
    "settings",
    "print-timeout",
};

const agy_conversation_options = [_][]const u8{
    "conversation",
    "resume",
    "r",
    "continue",
    "c",
};

/// Rejects native `--harness-args` tokens that would redirect session routing or
/// override any session-owned flag or Codex `-c`/`--config` key in long, short,
/// attached-short, `=value`, or separate-value form.
pub fn checkHarnessArgs(
    transport: Transport,
    args: []const []const u8,
    has_tool_filter: bool,
    err_alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
) (error{ ForbiddenHarnessArg, OutOfMemory })!void {
    var expect_codex_config_val = false;

    for (args) |arg| {
        if (arg.len == 0) {
            setErrFmt(err_alloc, err_msg, "native harness arguments must not contain empty tokens", .{});
            return error.ForbiddenHarnessArg;
        }
        if (std.mem.indexOfScalar(u8, arg, 0) != null) {
            setErrFmt(err_alloc, err_msg, "native harness arguments must not contain NUL bytes", .{});
            return error.ForbiddenHarnessArg;
        }

        if (transport == .@"codex-exec") {
            const config_val: ?[]const u8 = if (expect_codex_config_val)
                arg
            else if (std.mem.startsWith(u8, arg, "--config="))
                arg["--config=".len..]
            else if (arg.len > 2 and std.mem.startsWith(u8, arg, "-c") and !std.mem.startsWith(u8, arg, "--")) blk: {
                const rest = arg[2..];
                break :blk if (rest.len > 0 and rest[0] == '=') rest[1..] else rest;
            } else null;

            if (config_val) |val| {
                expect_codex_config_val = false;
                const raw_key = if (std.mem.indexOfScalar(u8, val, '=')) |eq| val[0..eq] else val;
                const trimmed = std.mem.trim(u8, raw_key, " \t\r\n");
                const unquoted = std.mem.trim(u8, trimmed, "\"'");
                if (sliceContains(&codex_owned_config_keys, unquoted)) {
                    setErrFmt(err_alloc, err_msg, "Codex exec argument -c {s} overrides a setting the session owns", .{unquoted});
                    return error.ForbiddenHarnessArg;
                }
                continue;
            }

            if (std.mem.eql(u8, arg, "--") or
                std.mem.eql(u8, arg, "resume") or
                std.mem.eql(u8, arg, "fork") or
                std.mem.eql(u8, arg, "review"))
            {
                setErrFmt(err_alloc, err_msg, "Codex exec argument \"{s}\" conflicts with Agent Harness session routing; use --flag=value when passing it as an option value", .{arg});
                return error.ForbiddenHarnessArg;
            }

            if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
                expect_codex_config_val = true;
                continue;
            }
        }

        if (std.mem.eql(u8, arg, "--")) {
            setErrFmt(err_alloc, err_msg, "{s}: native argument -- would turn the options the session owns into operands", .{
                @tagName(transport),
            });
            return error.ForbiddenHarnessArg;
        }

        const name = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[0..eq] else arg;

        if (transport == .agy) {
            if (!std.mem.startsWith(u8, name, "-")) continue;
            var key = name[1..];
            if (std.mem.startsWith(u8, key, "-")) key = key[1..];
            if (sliceContains(&agy_conversation_options, key)) {
                setErrFmt(err_alloc, err_msg, "agy: native argument {s} overrides the retained conversation identity; use agent --resume", .{name});
                return error.ForbiddenHarnessArg;
            }
            if (sliceContains(&agy_owned_options, key)) {
                setErrFmt(err_alloc, err_msg, "agy: native argument {s} overrides a setting the session owns", .{name});
                return error.ForbiddenHarnessArg;
            }
            continue;
        }

        // Attached short option form (`-mVALUE`, `-sread-only`, `-C/tmp`, `-anever`, `-pfoo`).
        const key: []const u8 = if (name.len > 2 and name[0] == '-' and name[1] != '-')
            name[0..2]
        else
            name;

        switch (transport) {
            .@"codex-exec" => {
                if (sliceContains(&codex_owned_options, key)) {
                    setErrFmt(err_alloc, err_msg, "codex-exec: native argument {s} overrides a setting the session owns", .{name});
                    return error.ForbiddenHarnessArg;
                }
            },
            .claude => {
                if (sliceContains(&claude_owned_options, key)) {
                    setErrFmt(err_alloc, err_msg, "claude: native argument {s} overrides a setting the session owns", .{name});
                    return error.ForbiddenHarnessArg;
                }
                if (has_tool_filter and sliceContains(&claude_tool_options, key)) {
                    setErrFmt(err_alloc, err_msg, "claude: native argument {s} overrides the role's tool filter", .{name});
                    return error.ForbiddenHarnessArg;
                }
            },
            else => {},
        }
    }

    if (expect_codex_config_val) {
        setErrFmt(err_alloc, err_msg, "Codex exec argument -c/--config requires a key=value argument", .{});
        return error.ForbiddenHarnessArg;
    }
}

// ---------------------------------------------------------------------------
// --timeout parser
// ---------------------------------------------------------------------------

/// Parses a positive turn timeout: integer seconds (`300`) or suffix `s`, `m`, `h`
/// (`300s`, `20m`, `1h`). Rejects zero, signs, fractions, spaces, compound durations,
/// unknown suffixes, and `i64` second overflow.
pub fn parseTimeout(raw: []const u8) TimeoutError!std.Io.Duration {
    if (raw.len == 0) return error.InvalidTimeout;

    const last = raw[raw.len - 1];
    const unit: struct { digits: []const u8, mult: u64 } = switch (last) {
        's' => .{ .digits = raw[0 .. raw.len - 1], .mult = 1 },
        'm' => .{ .digits = raw[0 .. raw.len - 1], .mult = 60 },
        'h' => .{ .digits = raw[0 .. raw.len - 1], .mult = 3600 },
        '0'...'9' => .{ .digits = raw, .mult = 1 },
        else => return error.InvalidTimeout,
    };

    if (unit.digits.len == 0) return error.InvalidTimeout;

    var value: u64 = 0;
    for (unit.digits) |ch| {
        if (ch < '0' or ch > '9') return error.InvalidTimeout;
        value = std.math.mul(u64, value, 10) catch return error.TimeoutOverflow;
        value = std.math.add(u64, value, ch - '0') catch return error.TimeoutOverflow;
    }

    if (value == 0) return error.NonPositiveTimeout;

    const secs = std.math.mul(u64, value, unit.mult) catch return error.TimeoutOverflow;
    if (secs > @as(u64, std.math.maxInt(i64))) return error.TimeoutOverflow;

    return std.Io.Duration.fromSeconds(@intCast(secs));
}

pub fn timeoutErrorMessage(err: TimeoutError) []const u8 {
    return switch (err) {
        error.InvalidTimeout => "invalid --timeout (expected positive integer with optional s, m, or h suffix, e.g. 300s, 20m, 1h)",
        error.NonPositiveTimeout => "--timeout must be greater than zero",
        error.TimeoutOverflow => "--timeout exceeds supported duration range",
    };
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn sliceContains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (item.len == needle.len and std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn resetErrMsg(err_msg: ?*[]const u8) void {
    if (err_msg) |m| m.* = "";
}

fn setErrFmt(
    alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (err_msg) |out| {
        out.* = std.fmt.allocPrint(alloc, fmt, args) catch "";
    }
}

fn formatDecodeDiagnostic(
    gpa: std.mem.Allocator,
    input: []const u8,
    err: codec.DecodeError,
    diag: *const codec.Diagnostic,
) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    switch (err) {
        error.OutOfMemory,
        error.PlanFull,
        error.DepthLimit,
        error.ProbeLimit,
        error.SizeOverflow,
        error.Inconsistent,
        => {
            try out.print(gpa, "config decode failed: {s}", .{@errorName(err)});
            return try out.toOwnedSlice(gpa);
        },
        else => {},
    }

    // Build JSONPath string from diagnostic segments.
    var path_buf: std.ArrayList(u8) = .empty;
    defer path_buf.deinit(gpa);
    try path_buf.append(gpa, '$');
    for (diag.path) |seg| {
        switch (seg) {
            .field => |f| {
                try path_buf.append(gpa, '.');
                try path_buf.appendSlice(gpa, f);
            },
            .index => |idx| {
                try path_buf.print(gpa, "[{d}]", .{idx});
            },
        }
    }
    if (diag.depth > diag.path.len) {
        try path_buf.appendSlice(gpa, ".<...>");
    }

    if (diag.reason == .UnknownKey) {
        if (extractQuotedToken(input, diag.offset)) |key_slice| {
            try out.print(gpa, "unknown key {s} at {s} (byte {d})", .{
                key_slice,
                path_buf.items,
                diag.offset,
            });
            return try out.toOwnedSlice(gpa);
        }
    }

    try out.print(gpa, "invalid config at {s} (byte {d}): {s}", .{
        path_buf.items,
        diag.offset,
        @tagName(diag.reason),
    });
    return try out.toOwnedSlice(gpa);
}

/// Extracts a bounded raw JSON string literal starting at `offset` in `input` for diagnostics.
fn extractQuotedToken(input: []const u8, offset: usize) ?[]const u8 {
    if (offset >= input.len or input[offset] != '"') return null;
    const max_scan = @min(input.len, offset + 128);
    var i = offset + 1;
    var escaped = false;
    while (i < max_scan) : (i += 1) {
        const ch = input[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
        } else if (ch == '"') {
            return input[offset .. i + 1];
        }
    }
    return null;
}
