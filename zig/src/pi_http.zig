//! Chat Completions transport for the embedded Pi provider.
const std = @import("std");
const agent = @import("root.zig");
const secret = @import("secret.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Json = agent.codec.Json;
const Cancel = agent.Cancel;
const Steering = agent.Steering;
const steeringFd = @import("control.zig").steeringFd;

pub const default_diffusion_base_url: []const u8 = "https://router.diffusion.io/v1";
pub const default_diffusion_api_key_env: []const u8 = "DIFFUSION_API_KEY";
pub const default_diffusion_secret_name: []const u8 = "diffusion";

pub const RouterError = error{ InvalidBaseUrl, InvalidApiKeyEnv, InvalidSecretName, MissingAuthSource, InvalidTokenLimits };
pub const ApiKeyError = error{ MissingApiKey, InvalidApiKey };

pub const Router = struct {
    name: ?[]const u8 = null,
    base_url: []const u8 = default_diffusion_base_url,
    /// Optional environment variable holding the API key. At least one of
    /// `api_key_env` or `secret_name` is required so no router receives another
    /// router's credentials by default.
    api_key_env: ?[]const u8 = null,
    /// Optional secret name in the native OS keyring vault, consulted when
    /// `api_key_env` is unset or empty.
    secret_name: ?[]const u8 = null,
    context_window: ?u32 = null,
    max_tokens: ?u32 = null,

    pub const diffusion: Router = .{
        .name = "diffusion",
        .base_url = default_diffusion_base_url,
        .api_key_env = default_diffusion_api_key_env,
        .secret_name = default_diffusion_secret_name,
    };

    pub fn validate(self: Router) RouterError!void {
        _ = try parseRouterUrl(self.base_url);
        if (self.api_key_env == null and self.secret_name == null) return error.MissingAuthSource;
        if (self.api_key_env) |env| {
            if (env.len == 0 or (!std.ascii.isAlphabetic(env[0]) and env[0] != '_'))
                return error.InvalidApiKeyEnv;
            for (env[1..]) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidApiKeyEnv;
            }
        }
        if (self.secret_name) |name| {
            secret.validateName(name) catch return error.InvalidSecretName;
        }
        if (self.context_window) |window| {
            if (window == 0 or (self.max_tokens orelse 0) > window) return error.InvalidTokenLimits;
        }
        if (self.max_tokens == 0) return error.InvalidTokenLimits;
    }

    pub fn isDiffusion(self: Router) bool {
        return std.mem.eql(u8, std.mem.trimEnd(u8, self.base_url, "/"), default_diffusion_base_url);
    }

    /// Model ID sent on the wire. Diffusion Router expects bare model IDs
    /// without the local `diffusion/` routing prefix; custom routers keep
    /// their model ID verbatim.
    pub fn wireModel(self: Router, model: []const u8) []const u8 {
        const prefix = "diffusion/";
        if (self.isDiffusion() and std.mem.startsWith(u8, model, prefix) and model.len > prefix.len) {
            return model[prefix.len..];
        }
        return model;
    }

    /// Resolves the API key: environment variable first, then OS keyring vault.
    /// Caller owns the returned slice and must release it with `secret.scrubAndFree`.
    pub fn resolveApiKey(self: Router, io: Io, gpa: Allocator, environ_map: ?*const std.process.Environ.Map) ![]u8 {
        if (self.api_key_env) |env_name| {
            if (environ_map) |map| {
                if (map.get(env_name)) |raw| {
                    if (std.mem.trim(u8, raw, &std.ascii.whitespace).len != 0) {
                        try validateApiKey(raw);
                        return try gpa.dupe(u8, raw);
                    }
                }
            }
        }
        if (self.secret_name) |name| {
            if (try secret.get(io, gpa, name, environ_map)) |value| {
                errdefer secret.scrubAndFree(gpa, value);
                try validateApiKey(value);
                return value;
            }
        }
        return error.MissingApiKey;
    }

    pub fn missingApiKeyMessage(self: Router, gpa: Allocator, keyring_unavailable: bool) Allocator.Error![]u8 {
        const router_label = self.name orelse self.base_url;
        if (self.api_key_env) |env_name| {
            if (self.secret_name) |sec_name| {
                if (keyring_unavailable) {
                    return std.fmt.allocPrint(
                        gpa,
                        "Environment variable {s} is not set and the OS keyring is unavailable (required by Pi router '{s}'). Set {s}, or configure your OS keyring and run: agent secret set {s}",
                        .{ env_name, router_label, env_name, sec_name },
                    );
                }
                return std.fmt.allocPrint(
                    gpa,
                    "Environment variable {s} is not set and secret '{s}' was not found in the OS keyring (required by Pi router '{s}'). Set {s} or run: agent secret set {s}",
                    .{ env_name, sec_name, router_label, env_name, sec_name },
                );
            }
            return std.fmt.allocPrint(
                gpa,
                "Environment variable {s} is not set (required by Pi router '{s}'). Set it or pass --router URL --api-key-env VAR / --secret NAME.",
                .{ env_name, router_label },
            );
        }
        if (self.secret_name) |sec_name| {
            if (keyring_unavailable) {
                return std.fmt.allocPrint(
                    gpa,
                    "OS keyring is unavailable to read secret '{s}' (required by Pi router '{s}'). Pass --api-key-env VAR to provide the key via an environment variable, or configure your OS keyring.",
                    .{ sec_name, router_label },
                );
            }
            return std.fmt.allocPrint(
                gpa,
                "Secret '{s}' was not found in the OS keyring (required by Pi router '{s}'). Run: agent secret set {s}",
                .{ sec_name, router_label, sec_name },
            );
        }
        return std.fmt.allocPrint(
            gpa,
            "No API key source configured for Pi router '{s}'. Pass --api-key-env VAR or --secret NAME.",
            .{router_label},
        );
    }

    pub fn invalidApiKeyMessage(self: Router, gpa: Allocator) Allocator.Error![]u8 {
        const router_label = self.name orelse self.base_url;
        if (self.api_key_env) |env_name| {
            return std.fmt.allocPrint(gpa, "API key from {s} contains invalid control characters (required by Pi router '{s}').", .{
                env_name, router_label,
            });
        }
        return std.fmt.allocPrint(gpa, "API key for Pi router '{s}' contains invalid control characters.", .{router_label});
    }
};

fn validateApiKey(key: []const u8) ApiKeyError!void {
    if (std.mem.trim(u8, key, &std.ascii.whitespace).len == 0) return error.MissingApiKey;
    for (key) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidApiKey;
    }
}

fn parseRouterUrl(url: []const u8) error{InvalidBaseUrl}!std.Uri {
    // std.Uri accepts some malformed URLs for interoperability with Location headers.
    for (url, 0..) |c, i| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', ':', '/', '@', '[', ']' => {},
        '%' => if (url.len - i < 3 or !std.ascii.isHex(url[i + 1]) or !std.ascii.isHex(url[i + 2]))
            return error.InvalidBaseUrl,
        else => return error.InvalidBaseUrl,
    };

    const scheme_end = std.mem.findScalar(u8, url, ':') orelse return error.InvalidBaseUrl;
    const scheme = url[0..scheme_end];
    const rest = url[scheme_end + 1 ..];
    if (!std.mem.startsWith(u8, rest, "//")) return error.InvalidBaseUrl;
    const authority_and_path = rest[2..];
    const authority_end = std.mem.findScalar(u8, authority_and_path, '/') orelse authority_and_path.len;
    const authority = authority_and_path[0..authority_end];

    var uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null)
        return error.InvalidBaseUrl;

    // An unbracketed ::1 is unambiguous when the entire authority is the literal.
    const bare_loopback = std.mem.eql(u8, authority, "::1");
    if (bare_loopback) {
        uri.host = .{ .percent_encoded = "[::1]" };
        uri.port = null;
    }
    const component = uri.host orelse return error.InvalidBaseUrl;
    const host = component.percent_encoded;
    if (host.len == 0) return error.InvalidBaseUrl;
    if (!bare_loopback) {
        const suffix = authority[host.len..];
        if (suffix.len != 0) {
            if (suffix[0] != ':' or uri.port == null) return error.InvalidBaseUrl;
            for (suffix[1..]) |c| {
                if (!std.ascii.isDigit(c)) return error.InvalidBaseUrl;
            }
        }
    }
    if (host[0] == '[') {
        _ = Io.net.IpAddress.parseLiteral(host) catch return error.InvalidBaseUrl;
    } else {
        var buffer: [Io.net.HostName.max_len]u8 = undefined;
        _ = Io.net.HostName.fromUri(uri, &buffer) catch return error.InvalidBaseUrl;
    }
    if (std.mem.findAny(u8, uri.path.percent_encoded, "[]") != null) return error.InvalidBaseUrl;

    if (std.ascii.eqlIgnoreCase(scheme, "https")) {
        uri.scheme = "https";
    } else if (std.ascii.eqlIgnoreCase(scheme, "http") and
        (std.ascii.eqlIgnoreCase(host, "localhost") or
            std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]")))
    {
        uri.scheme = "http";
    } else return error.InvalidBaseUrl;
    return uri;
}

pub fn endpointUrl(gpa: Allocator, base_url: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(gpa, u8, &.{ std.mem.trimEnd(u8, base_url, "/"), "/chat/completions" });
}

/// Strings in a returned tool call belong to the completion result.
pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,

    pub fn deinit(self: ToolCall, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.arguments);
    }
};

pub const WireToolCall = struct {
    id: []const u8,
    type: []const u8 = "function",
    function: struct { name: []const u8, arguments: []const u8 },
};

pub const Message = union(enum) {
    pub const json_schema = .{ .discriminator = "role" };

    system: struct {
        pub const json_schema = .{ .require_nullable_fields = false };
        content: ?[]const u8 = null,
    },
    user: struct {
        pub const json_schema = .{ .require_nullable_fields = false };
        content: ?[]const u8 = null,
    },
    assistant: struct {
        pub const json_schema = .{
            .fields = .{
                .reasoning_content = .{ .required = false },
                .tool_calls = .{ .required = false },
            },
        };
        content: ?[]const u8 = null,
        reasoning_content: ?[]const u8 = null,
        tool_calls: ?[]const WireToolCall = null,
    },
    tool: struct {
        pub const json_schema = .{ .require_nullable_fields = false };
        content: ?[]const u8 = null,
        tool_call_id: ?[]const u8 = null,
        name: ?[]const u8 = null,
    },
};

pub const ToolProperty = struct {
    pub const json_schema = .{ .require_nullable_fields = false };
    type: []const u8,
    description: []const u8,
    items: ?struct { type: []const u8 } = null,
};
pub const ToolProperties = agent.codec.Map(ToolProperty);
pub const ToolParameters = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    type: []const u8 = "object",
    properties: ToolProperties = .{},
    required: ?[]const []const u8 = null,
    additionalProperties: ?bool = null,
};
pub const ToolFunction = struct {
    name: []const u8,
    description: []const u8,
    parameters: ToolParameters,
};
pub const ToolDef = struct {
    type: []const u8 = "function",
    function: ToolFunction,
};

pub const CompletionRequest = struct {
    router: Router,
    api_key: []const u8,
    model: []const u8,
    messages: []const Message,
    tools: []const ToolDef = &.{},
    /// Validated JSON Schema document. Sent as native `response_format` when
    /// targeting Diffusion Router.
    response_schema_json: ?[]const u8 = null,
    max_tokens: ?u32 = null,
    step: u32 = 1,
    max_retries: u8 = 2,
    idle_timeout: ?Io.Duration = null,
    cancel: ?*const Cancel = null,
    steering: ?*Steering = null,
};

pub const CompletionResult = struct {
    content: []u8,
    reasoning: []u8,
    tool_calls: []ToolCall,
    finish_reason: ?[]u8,
    usage: ?agent.Tokens,

    pub fn deinit(self: *CompletionResult, gpa: Allocator) void {
        gpa.free(self.content);
        gpa.free(self.reasoning);
        for (self.tool_calls) |call| call.deinit(gpa);
        gpa.free(self.tool_calls);
        if (self.finish_reason) |reason| gpa.free(reason);
        self.* = undefined;
    }
};

const StreamOptions = struct { include_usage: bool = true };

const WireRequest = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    model: []const u8,
    messages: []const Message,
    tools: ?[]const ToolDef = null,
    stream: bool = true,
    stream_options: StreamOptions = .{},
    max_tokens: ?u32 = null,
};

pub fn encodeRequestBody(out: *Io.Writer.Allocating, req: CompletionRequest) !void {
    const wire: WireRequest = .{
        .model = req.router.wireModel(req.model),
        .messages = req.messages,
        .tools = if (req.tools.len == 0) null else req.tools,
        .stream = true,
        .stream_options = .{},
        .max_tokens = req.max_tokens orelse req.router.max_tokens,
    };
    try Json(WireRequest).encode(&out.writer, wire);
    if (req.router.isDiffusion()) {
        if (req.response_schema_json) |schema| {
            // The pinned codec has no raw-JSON leaf type (L2), so splice the
            // already-validated schema right before the closing object brace.
            const written = out.written();
            std.debug.assert(written.len > 0 and written[written.len - 1] == '}');
            out.writer.end -= 1;
            try out.writer.writeAll(",\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":\"response\",\"schema\":");
            try out.writer.writeAll(schema);
            try out.writer.writeAll("}}}");
        }
    }
}

const UsageChunk = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
    cached_tokens: ?u64 = null,
    prompt_cache_hit_tokens: ?u64 = null,
    prompt_tokens_details: ?PromptDetails = null,
    completion_tokens_details: ?CompletionDetails = null,

    const PromptDetails = struct {
        cached_tokens: ?u64 = null,
        cache_write_tokens: ?u64 = null,
        created_cache_tokens: ?u64 = null,
    };
    const CompletionDetails = struct { reasoning_tokens: ?u64 = null };

    fn tokens(self: UsageChunk) agent.Tokens {
        const prompt: PromptDetails = self.prompt_tokens_details orelse .{};
        const completion: CompletionDetails = self.completion_tokens_details orelse .{};
        const read = prompt.cached_tokens orelse self.prompt_cache_hit_tokens orelse self.cached_tokens orelse 0;
        const write = prompt.cache_write_tokens orelse prompt.created_cache_tokens orelse 0;
        const reasoning = completion.reasoning_tokens orelse self.reasoning_tokens orelse 0;
        return .{
            .input = (self.prompt_tokens orelse 0) -| read -| write,
            .output = (self.completion_tokens orelse 0) -| reasoning,
            .reasoning = reasoning,
            .cache = .{ .read = read, .write = write },
        };
    }
};

const ToolDelta = struct {
    index: ?usize = null,
    id: ?[]const u8 = null,
    function: ?Function = null,
    custom: ?Custom = null,

    const Function = struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null };
    const Custom = struct { name: ?[]const u8 = null, input: ?[]const u8 = null };
};

const Delta = struct {
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    reasoning_text: ?[]const u8 = null,
    tool_calls: ?[]const ToolDelta = null,
};

const Choice = struct {
    delta: ?Delta = null,
    finish_reason: ?[]const u8 = null,
    usage: ?UsageChunk = null,
};

const Chunk = struct {
    choices: ?[]const Choice = null,
    usage: ?UsageChunk = null,
    @"error": ?std.json.Value = null,
};

fn nonEmpty(text: ?[]const u8) ?[]const u8 {
    const bytes = text orelse return null;
    return if (bytes.len == 0) null else bytes;
}

/// Owns the accumulating result. Events borrow their slices until onEvent returns.
pub const SseParser = struct {
    gpa: Allocator,
    scratch: std.heap.ArenaAllocator,
    step: u32,
    api_key: ?[]const u8 = null,
    next_index: usize = 0,
    text: Part = .{},
    reasoning: Part = .{},
    calls: std.AutoArrayHashMapUnmanaged(usize, ToolSlot) = .empty,
    finish_reason: ?[]u8 = null,
    usage: ?agent.Tokens = null,

    const Part = struct {
        index: ?usize = null,
        bytes: std.ArrayList(u8) = .empty,
    };

    const ToolSlot = struct {
        index: usize,
        id: ?[]u8 = null,
        name: ?[]u8 = null,
        arguments: std.ArrayList(u8) = .empty,
    };

    pub fn init(gpa: Allocator, step: u32) SseParser {
        return .{ .gpa = gpa, .scratch = .init(gpa), .step = step };
    }

    pub fn deinit(self: *SseParser) void {
        const gpa = self.gpa;
        self.scratch.deinit();
        self.text.bytes.deinit(gpa);
        self.reasoning.bytes.deinit(gpa);
        for (self.calls.values()) |*slot| {
            if (slot.id) |id| gpa.free(id);
            if (slot.name) |name| gpa.free(name);
            slot.arguments.deinit(gpa);
        }
        self.calls.deinit(gpa);
        if (self.finish_reason) |reason| gpa.free(reason);
        self.* = undefined;
    }

    /// Returns true on the terminal SSE marker.
    pub fn parseDataLine(self: *SseParser, line: []const u8, sink: anytype) !bool {
        defer _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) return false;
        const field = trimmed["data:".len..];
        const data = if (std.mem.startsWith(u8, field, " ")) field[1..] else field;
        if (data.len == 0) return false;
        if (std.mem.eql(u8, data, "[DONE]")) return true;
        try sink.onEvent(agent.Event{ .raw_native = .{ .json = data } });

        const scratch = self.scratch.allocator();
        const chunk = try std.json.parseFromSliceLeaky(Chunk, scratch, data, .{ .ignore_unknown_fields = true });
        if (chunk.@"error") |failure| {
            var message: []const u8 = "Router returned an error in the completion stream.";
            if (failure == .object) {
                if (failure.object.get("message")) |value| {
                    if (value == .string) message = nonEmpty(value.string) orelse message;
                }
            } else if (failure == .string) {
                message = nonEmpty(failure.string) orelse message;
            }
            try diagnose(scratch, self.api_key, message, sink);
            return error.PiFailed;
        }

        const choices = chunk.choices orelse &.{};
        const choice = if (choices.len > 0) choices[0] else Choice{};
        if (chunk.usage orelse choice.usage) |usage| self.usage = usage.tokens();
        if (nonEmpty(choice.finish_reason)) |reason| {
            const owned = try self.gpa.dupe(u8, reason);
            if (self.finish_reason) |previous| self.gpa.free(previous);
            self.finish_reason = owned;
        }

        const delta = choice.delta orelse return false;
        if (nonEmpty(delta.content)) |content| try self.appendPart(&self.text, .text, content, sink);
        if (nonEmpty(delta.reasoning_content) orelse nonEmpty(delta.reasoning) orelse nonEmpty(delta.reasoning_text)) |reasoning|
            try self.appendPart(&self.reasoning, .reasoning, reasoning, sink);
        for (delta.tool_calls orelse &.{}) |tool| try self.appendTool(tool, sink);
        return false;
    }

    fn startPart(self: *SseParser, kind: agent.PartKind, id: ?[]const u8, name: ?[]const u8, sink: anytype) !usize {
        const index = self.next_index;
        self.next_index += 1;
        try sink.onEvent(agent.Event{ .part_started = .{
            .step = self.step,
            .index = index,
            .kind = kind,
            .id = id,
            .name = name,
        } });
        return index;
    }

    fn appendPart(self: *SseParser, part: *Part, kind: agent.PartKind, delta: []const u8, sink: anytype) !void {
        const index = part.index orelse try self.startPart(kind, null, null, sink);
        part.index = index;
        try self.appendDelta(&part.bytes, index, kind, delta, sink);
    }

    fn appendDelta(self: *const SseParser, bytes: *std.ArrayList(u8), index: usize, kind: agent.PartKind, delta: []const u8, sink: anytype) !void {
        try bytes.appendSlice(self.gpa, delta);
        try sink.onEvent(agent.Event{ .part_delta = .{
            .step = self.step,
            .index = index,
            .kind = kind,
            .delta = delta,
        } });
    }

    fn appendTool(self: *SseParser, tool: ToolDelta, sink: anytype) !void {
        const function: ToolDelta.Function = tool.function orelse .{};
        const custom: ToolDelta.Custom = tool.custom orelse .{};
        const id = nonEmpty(tool.id);
        const name = nonEmpty(function.name) orelse nonEmpty(custom.name);
        const entry = try self.calls.getOrPut(self.gpa, tool.index orelse 0);
        const slot = entry.value_ptr;
        if (!entry.found_existing) slot.* = .{ .index = self.next_index };
        if (slot.id == null) {
            if (id) |value| slot.id = try self.gpa.dupe(u8, value);
        }
        if (slot.name == null) {
            if (name) |value| slot.name = try self.gpa.dupe(u8, value);
        }
        if (!entry.found_existing) slot.index = try self.startPart(.tool_input, id, name, sink);
        if (nonEmpty(function.arguments) orelse nonEmpty(custom.input)) |args|
            try self.appendDelta(&slot.arguments, slot.index, .tool_input, args, sink);
    }

    /// Moves the accumulated content into an independently owned result. Deinit the parser afterward.
    pub fn finish(self: *SseParser) !CompletionResult {
        const gpa = self.gpa;
        const content = try self.text.bytes.toOwnedSlice(gpa);
        errdefer gpa.free(content);
        const reasoning = try self.reasoning.bytes.toOwnedSlice(gpa);
        errdefer gpa.free(reasoning);
        const calls = try gpa.alloc(ToolCall, self.calls.count());
        errdefer gpa.free(calls);
        var filled: usize = 0;
        errdefer for (calls[0..filled]) |call| call.deinit(gpa);
        for (self.calls.values(), calls) |*slot, *call| {
            const arguments = try slot.arguments.toOwnedSlice(gpa);
            call.* = .{ .id = slot.id orelse "", .name = slot.name orelse "", .arguments = arguments };
            slot.id = null;
            slot.name = null;
            filled += 1;
        }
        const reason = self.finish_reason;
        self.finish_reason = null;
        return .{
            .content = content,
            .reasoning = reasoning,
            .tool_calls = calls,
            .finish_reason = reason,
            .usage = self.usage,
        };
    }
};

fn diagnose(gpa: Allocator, api_key: ?[]const u8, message: []const u8, sink: anytype) !void {
    const redacted = if (nonEmpty(api_key)) |key|
        if (std.mem.find(u8, message, key) != null)
            try std.mem.replaceOwned(u8, gpa, message, key, "[redacted]")
        else
            null
    else
        null;
    defer if (redacted) |bytes| gpa.free(bytes);
    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = redacted orelse message, .failure = true } });
}

const Watchdog = struct {
    const interval: Io.Clock.Duration = .{ .raw = .fromMilliseconds(20), .clock = .awake };

    last_activity_ns: std.atomic.Value(i64),
    done: Io.Event = .unset,

    fn now(io: Io) i64 {
        return @intCast(Io.Clock.awake.now(io).nanoseconds);
    }

    fn touch(self: *Watchdog, io: Io) void {
        self.last_activity_ns.store(now(io), .monotonic);
    }

    fn check(self: *const Watchdog, io: Io, req: CompletionRequest) !void {
        if (req.cancel) |cancel| {
            if (try cancel.isTriggered()) return error.Cancelled;
        }
        if (req.steering) |steering| {
            var poll_fds = [1]std.posix.pollfd{.{
                .fd = steeringFd(steering),
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            _ = try std.posix.poll(&poll_fds, 0);
            if (poll_fds[0].revents & std.posix.POLL.IN != 0) return error.SteeringPending;
        }
        if (req.idle_timeout) |timeout| {
            const last_activity_ns = self.last_activity_ns.load(.monotonic);
            if (@as(i96, now(io)) - last_activity_ns >= timeout.nanoseconds) return error.IdleTimeout;
        }
    }
};

/// Delivers borrowed events on the HTTP worker. The caller keeps the request,
/// sink and client alive until this function joins the worker.
pub fn streamCompletion(client: *std.http.Client, gpa: Allocator, req: CompletionRequest, sink: anytype) !CompletionResult {
    try req.router.validate();
    try validateApiKey(req.api_key);

    const io = client.io;
    var watchdog: Watchdog = .{ .last_activity_ns = .init(Watchdog.now(io)) };
    try watchdog.check(io, req);
    const Worker = struct {
        fn run(http: *std.http.Client, allocator: Allocator, request: CompletionRequest, output: @TypeOf(sink), activity: *Watchdog) anyerror!CompletionResult {
            defer activity.done.set(http.io);
            return streamHttp(http, allocator, request, output, activity);
        }
    };
    var future = try io.concurrent(Worker.run, .{ client, gpa, req, sink, &watchdog });
    errdefer if (future.cancel(io)) |completed| {
        // A successful result may race the decision to stop.
        var result = completed;
        result.deinit(gpa);
    } else |_| {};
    while (!watchdog.done.isSet()) {
        try watchdog.check(io, req);
        watchdog.done.waitTimeout(io, .{ .duration = Watchdog.interval }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return error.Cancelled,
        };
    }
    return future.await(io);
}

fn isRetryableStatus(status: std.http.Status) bool {
    return switch (status) {
        .too_many_requests, .bad_gateway, .service_unavailable, .gateway_timeout => true,
        else => false,
    };
}

fn isRetryablePreStreamError(err: anyerror) bool {
    return switch (err) {
        error.OutOfMemory,
        error.Canceled,
        error.Cancelled,
        error.IdleTimeout,
        error.SteeringPending,
        error.TooManyHttpRedirects,
        error.InvalidBaseUrl,
        error.PiFailed,
        => false,
        else => true,
    };
}

fn retryBackoff(io: Io, req: CompletionRequest, activity: *Watchdog, attempt: u8) !void {
    const delay_ms: i64 = if (attempt == 0) 250 else 750;
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(delay_ms), .clock = .awake });
    while (true) {
        try activity.check(io, req);
        const remaining = deadline.durationFromNow(io).raw;
        if (remaining.nanoseconds <= 0) return;
        const step = @min(remaining.nanoseconds, Watchdog.interval.raw.nanoseconds);
        io.sleep(.{ .nanoseconds = step }, .awake) catch |err| switch (err) {
            error.Canceled => return error.Cancelled,
        };
    }
}

fn streamHttp(client: *std.http.Client, gpa: Allocator, req: CompletionRequest, sink: anytype, activity: *Watchdog) !CompletionResult {
    const io = client.io;
    var payload: Io.Writer.Allocating = .init(gpa);
    defer payload.deinit();
    try encodeRequestBody(&payload, req);
    const endpoint = try endpointUrl(gpa, req.router.base_url);
    defer gpa.free(endpoint);
    const uri = try parseRouterUrl(endpoint);
    const authorization = try std.fmt.allocPrint(gpa, "Bearer {s}", .{req.api_key});
    defer secret.scrubAndFree(gpa, authorization);

    const ipv6_loopback = std.mem.eql(u8, uri.scheme, "http") and
        std.mem.eql(u8, uri.host.?.percent_encoded, "[::1]");

    var attempt: u8 = 0;
    while (true) {
        const can_retry = attempt < req.max_retries;
        var response_started = false;
        const outcome = streamHttpOnce(client, gpa, req, sink, activity, uri, ipv6_loopback, authorization, payload.written(), can_retry, &response_started) catch |err| {
            if (!response_started and can_retry and isRetryablePreStreamError(err)) {
                try retryBackoff(io, req, activity, attempt);
                attempt += 1;
                continue;
            }
            return err;
        };
        switch (outcome) {
            .completed => |result| return result,
            .retry_http => {
                try retryBackoff(io, req, activity, attempt);
                attempt += 1;
            },
        }
    }
}

const AttemptOutcome = union(enum) {
    completed: CompletionResult,
    retry_http,
};

fn streamHttpOnce(
    client: *std.http.Client,
    gpa: Allocator,
    req: CompletionRequest,
    sink: anytype,
    activity: *Watchdog,
    uri: std.Uri,
    ipv6_loopback: bool,
    authorization: []const u8,
    body: []u8,
    can_retry: bool,
    response_started: *bool,
) !AttemptOutcome {
    const io = client.io;
    activity.touch(io);
    // Client.request's hostname validator rejects IPv6 literals. Connect to the
    // validated HTTP loopback address while preserving the bracketed Host header.
    const connection = if (ipv6_loopback)
        try client.connectTcp(.{ .bytes = "::1" }, uri.port orelse 80, .plain)
    else
        null;
    var http_req = client.request(.POST, uri, .{
        .connection = connection,
        .redirect_behavior = .not_allowed,
        .keep_alive = false,
        .headers = .{
            .authorization = .{ .override = authorization },
            .accept_encoding = .{ .override = "identity" },
            .content_type = .{ .override = "application/json" },
        },
        .extra_headers = &.{.{ .name = "accept", .value = "text/event-stream" }},
    }) catch |err| {
        if (connection) |conn| {
            conn.closing = true;
            client.connection_pool.release(conn, io);
        }
        return err;
    };
    defer http_req.deinit();
    defer if (http_req.connection) |conn| {
        conn.closing = true;
    };

    try http_req.sendBodyComplete(body);
    var response = http_req.receiveHead(&.{}) catch |err| switch (err) {
        error.TooManyHttpRedirects => {
            try diagnose(gpa, null, "Router returned an HTTP redirect; redirects are disallowed to avoid leaking credentials.", sink);
            return error.PiFailed;
        },
        else => return err,
    };
    activity.touch(io);
    const status = response.head.status;
    var transfer_buffer: [4096]u8 = undefined;
    if (status.class() != .success) {
        var excerpt: [16 * 1024]u8 = undefined;
        var len: usize = 0;
        // These responses are terminated by the header, regardless of framing headers.
        if (status != .not_modified and status.class() != .informational) {
            const reader = response.reader(&transfer_buffer);
            while (len < excerpt.len) {
                len += readAvailable(reader, excerpt[len..], io, activity) catch break;
            }
        }
        if (can_retry and isRetryableStatus(status)) return .retry_http;
        const message = try std.fmt.allocPrint(gpa, "Pi router returned HTTP {d} {s}. {s}", .{
            @backingInt(status), status.phrase() orelse "", excerpt[0..len],
        });
        defer gpa.free(message);
        try diagnose(gpa, req.api_key, message, sink);
        return error.PiFailed;
    }

    response_started.* = true;
    const SinkType = switch (@typeInfo(@TypeOf(sink))) {
        .pointer => |p| p.child,
        else => @TypeOf(sink),
    };
    if (comptime @hasDecl(SinkType, "onResponseStarted")) try sink.onResponseStarted();

    var parser: SseParser = .init(gpa, req.step);
    defer parser.deinit();
    parser.api_key = req.api_key;
    if (status != .no_content) {
        const reader = response.reader(&transfer_buffer);
        readSse(reader, &parser, sink, io, activity) catch |err| switch (err) {
            error.ReadFailed => if (response.bodyErr()) |body_err| return body_err else return err,
            else => return err,
        };
    }
    return .{ .completed = try parser.finish() };
}

fn readSse(reader: *Io.Reader, parser: *SseParser, sink: anytype, io: Io, activity: *Watchdog) !void {
    var partial: std.ArrayList(u8) = .empty;
    defer partial.deinit(parser.gpa);
    var read_buffer: [4096]u8 = undefined;
    while (true) {
        const n = readAvailable(reader, &read_buffer, io, activity) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) continue;
        var bytes = read_buffer[0..n];
        while (std.mem.findScalar(u8, bytes, '\n')) |end| {
            const line = bytes[0..end];
            if (partial.items.len == 0) {
                if (try parser.parseDataLine(line, sink)) return;
            } else {
                try partial.appendSlice(parser.gpa, line);
                if (try parser.parseDataLine(partial.items, sink)) return;
                partial.clearRetainingCapacity();
            }
            bytes = bytes[end + 1 ..];
        }
        try partial.appendSlice(parser.gpa, bytes);
    }
    if (partial.items.len != 0) _ = try parser.parseDataLine(partial.items, sink);
}

fn readAvailable(reader: *Io.Reader, buffer: []u8, io: Io, activity: *Watchdog) Io.Reader.Error!usize {
    // Forward buffered bytes immediately, including when the response is delimited by EOF.
    var writer: Io.Writer = .fixed(buffer);
    const n = reader.stream(&writer, .limited(buffer.len)) catch |err| switch (err) {
        error.WriteFailed => unreachable,
        else => |read_err| return read_err,
    };
    if (n != 0) activity.touch(io);
    return n;
}

const testing = std.testing;
const test_gpa = testing.allocator;

test "Pi router validates URLs, environment names and token limits" {
    for ([_][]const u8{
        "https://example.com/v1",
        "HTTPS://example.com:443/v1",
        "http://localhost/v1",
        "http://LOCALHOST:8000/v1",
        "http://127.0.0.1:8000/v1",
        "http://[::1]:8000/v1",
        "http://::1/v1",
    }) |url| try (Router{ .base_url = url, .api_key_env = "KEY" }).validate();

    for ([_][]const u8{
        "http://example.com/v1",
        "http://localhost.evil.example/v1",
        "http://127.1/v1",
        "https:///v1",
        "https://",
        "https://user@example.com/v1",
        "https://user:pass@example.com/v1",
        "https://example.com/v1?k=v",
        "https://example.com/v1?",
        "https://example.com/v1#frag",
        "https://example.com/v1#",
        "https://example.com/v1\x1f",
        "https://example.com/\x7f",
        "https://example.com/white space",
        "https://example.com/%2",
        "https://[::1]unexpected/v1",
        "https://example.com:+80/v1",
    }) |url| try testing.expectError(error.InvalidBaseUrl, (Router{ .base_url = url, .api_key_env = "KEY" }).validate());

    try (Router{ .api_key_env = "_ROUTER_2", .context_window = 8, .max_tokens = 8 }).validate();
    try (Router{ .secret_name = "my_secret-1.prod" }).validate();
    try testing.expectError(error.MissingAuthSource, (Router{}).validate());
    for ([_][]const u8{ "", "9TOKEN", "KEY-NAME", "KEY\r", "KEY\x7f", "KEY=value" }) |name|
        try testing.expectError(error.InvalidApiKeyEnv, (Router{ .api_key_env = name }).validate());
    for ([_][]const u8{ "", "bad name", "bad/name" }) |name|
        try testing.expectError(error.InvalidSecretName, (Router{ .secret_name = name }).validate());
    for ([_]Router{
        .{ .api_key_env = "KEY", .context_window = 0 },
        .{ .api_key_env = "KEY", .max_tokens = 0 },
        .{ .api_key_env = "KEY", .context_window = 8, .max_tokens = 9 },
    }) |router| try testing.expectError(error.InvalidTokenLimits, router.validate());

    try testing.expect(Router.diffusion.isDiffusion());
    try testing.expect((Router{ .base_url = default_diffusion_base_url ++ "///", .api_key_env = "KEY" }).isDiffusion());
    try testing.expect(!(Router{ .base_url = "https://router.diffusion.io/v2", .api_key_env = "KEY" }).isDiffusion());
    try testing.expectEqualStrings("deepseek-4.1-flash", Router.diffusion.wireModel("diffusion/deepseek-4.1-flash"));
    try testing.expectEqualStrings("deepseek-4.1-flash", Router.diffusion.wireModel("deepseek-4.1-flash"));
    try testing.expectEqualStrings("diffusion/", Router.diffusion.wireModel("diffusion/"));
    const custom: Router = .{ .base_url = "https://example.com/v1", .api_key_env = "KEY" };
    try testing.expectEqualStrings("diffusion/deepseek-4.1-flash", custom.wireModel("diffusion/deepseek-4.1-flash"));
    const endpoint = try endpointUrl(test_gpa, default_diffusion_base_url ++ "///");
    defer test_gpa.free(endpoint);
    try testing.expectEqualStrings(default_diffusion_base_url ++ "/chat/completions", endpoint);
}

test "Pi router resolves and diagnoses its API key" {
    const io = testing.io;
    const router: Router = .{ .name = "local", .api_key_env = "PI_TEST_KEY" };
    var env: std.process.Environ.Map = .init(test_gpa);
    defer env.deinit();
    try testing.expectError(error.MissingApiKey, router.resolveApiKey(io, test_gpa, null));
    try testing.expectError(error.MissingApiKey, router.resolveApiKey(io, test_gpa, &env));
    for ([_][]const u8{ "", " ", " \t\r\n\x0b\x0c" }) |key| {
        try env.put(router.api_key_env.?, key);
        try testing.expectError(error.MissingApiKey, router.resolveApiKey(io, test_gpa, &env));
    }
    for ([_][]const u8{ "A\rB", "A\nB", "A\x00B", "A\x1fB", "A\x7fB", "A\tB" }) |key| {
        try env.put(router.api_key_env.?, key);
        try testing.expectError(error.InvalidApiKey, router.resolveApiKey(io, test_gpa, &env));
    }
    try env.put(router.api_key_env.?, "test-token");
    const resolved = try router.resolveApiKey(io, test_gpa, &env);
    defer secret.scrubAndFree(test_gpa, resolved);
    try testing.expectEqualStrings("test-token", resolved);

    const missing = try router.missingApiKeyMessage(test_gpa, false);
    defer test_gpa.free(missing);
    try testing.expect(std.mem.find(u8, missing, "PI_TEST_KEY is not set (required by Pi router 'local')") != null);
    const diff_missing = try Router.diffusion.missingApiKeyMessage(test_gpa, true);
    defer test_gpa.free(diff_missing);
    try testing.expect(std.mem.find(u8, diff_missing, "DIFFUSION_API_KEY") != null);
    try testing.expect(std.mem.find(u8, diff_missing, "agent secret set diffusion") != null);
    try testing.expect(std.mem.find(u8, diff_missing, "keyring is unavailable") != null);
    const invalid = try router.invalidApiKeyMessage(test_gpa);
    defer test_gpa.free(invalid);
    try testing.expect(std.mem.find(u8, invalid, "PI_TEST_KEY") != null);
    try testing.expect(std.mem.find(u8, invalid, "test-token") == null);
}

test "Pi Chat Completions request encoding" {
    var writer: Io.Writer.Allocating = .init(test_gpa);
    defer writer.deinit();
    var req: CompletionRequest = .{
        .router = .{ .base_url = "https://example.com/v1", .api_key_env = "KEY", .max_tokens = 17 },
        .api_key = "test-token",
        .model = "model\"name",
        .messages = &.{.{ .user = .{ .content = "Hello\nworld" } }},
    };
    try encodeRequestBody(&writer, req);
    try testing.expectEqualStrings(
        \\{"model":"model\"name","messages":[{"role":"user","content":"Hello\nworld"}],"stream":true,"stream_options":{"include_usage":true},"max_tokens":17}
    , writer.written());

    writer.clearRetainingCapacity();
    req.messages = &.{
        .{ .assistant = .{
            .reasoning_content = "try lookup",
            .tool_calls = &.{.{ .id = "call-1", .function = .{ .name = "lookup", .arguments = "{\"x\":1}" } }},
        } },
        .{ .tool = .{ .content = "found", .tool_call_id = "call-1", .name = "lookup" } },
    };
    req.tools = &.{.{ .function = .{
        .name = "lookup",
        .description = "Find an item",
        .parameters = .{},
    } }};
    req.max_tokens = 5;
    try encodeRequestBody(&writer, req);
    try testing.expectEqualStrings(
        \\{"model":"model\"name","messages":[{"role":"assistant","content":null,"reasoning_content":"try lookup","tool_calls":[{"id":"call-1","type":"function","function":{"name":"lookup","arguments":"{\"x\":1}"}}]},{"role":"tool","content":"found","tool_call_id":"call-1","name":"lookup"}],"tools":[{"type":"function","function":{"name":"lookup","description":"Find an item","parameters":{"type":"object","properties":{}}}}],"stream":true,"stream_options":{"include_usage":true},"max_tokens":5}
    , writer.written());

    // Diffusion strips leading `diffusion/` and attaches native response_format.
    writer.clearRetainingCapacity();
    req.router = .diffusion;
    req.model = "diffusion/deepseek-4.1-flash";
    req.tools = &.{};
    req.max_tokens = null;
    req.messages = &.{.{ .user = .{ .content = "Hi" } }};
    req.response_schema_json = "{\"type\":\"object\"}";
    try encodeRequestBody(&writer, req);
    try testing.expectEqualStrings(
        \\{"model":"deepseek-4.1-flash","messages":[{"role":"user","content":"Hi"}],"stream":true,"stream_options":{"include_usage":true},"response_format":{"type":"json_schema","json_schema":{"name":"response","schema":{"type":"object"}}}}
    , writer.written());
}

const ExpectedSink = struct {
    events: []const agent.Event,
    seen: usize = 0,
    raw_count: usize = 0,

    fn onEvent(self: *ExpectedSink, event: agent.Event) !void {
        if (event == .raw_native) {
            self.raw_count += 1;
            return;
        }
        try testing.expect(self.seen < self.events.len);
        try testing.expectEqualDeep(self.events[self.seen], event);
        self.seen += 1;
    }
};

test "Pi SSE emits ordered text, reasoning and interleaved tool input" {
    var parser: SseParser = .init(test_gpa, 4);
    defer parser.deinit();
    var sink: ExpectedSink = .{ .events = &.{
        .{ .part_started = .{ .step = 4, .index = 0, .kind = .reasoning } },
        .{ .part_delta = .{ .step = 4, .index = 0, .kind = .reasoning, .delta = "one " } },
        .{ .part_started = .{ .step = 4, .index = 1, .kind = .text } },
        .{ .part_delta = .{ .step = 4, .index = 1, .kind = .text, .delta = "Done" } },
        .{ .part_delta = .{ .step = 4, .index = 0, .kind = .reasoning, .delta = "two " } },
        .{ .part_started = .{ .step = 4, .index = 2, .kind = .tool_input, .id = "b" } },
        .{ .part_delta = .{ .step = 4, .index = 2, .kind = .tool_input, .delta = "{\"" } },
        .{ .part_started = .{ .step = 4, .index = 3, .kind = .tool_input, .name = "second" } },
        .{ .part_delta = .{ .step = 4, .index = 3, .kind = .tool_input, .delta = "raw " } },
        .{ .part_delta = .{ .step = 4, .index = 0, .kind = .reasoning, .delta = "three" } },
        .{ .part_delta = .{ .step = 4, .index = 3, .kind = .tool_input, .delta = "input" } },
        .{ .part_delta = .{ .step = 4, .index = 2, .kind = .tool_input, .delta = "a\":1}" } },
        .{ .part_delta = .{ .step = 4, .index = 1, .kind = .text, .delta = "." } },
    } };
    for ([_][]const u8{
        "",
        ": heartbeat\r",
        "event: ignored",
        "data:{\"object\":\"chat.completion.chunk\",\"choices\":[{\"delta\":{\"reasoning_content\":\"one \",\"reasoning\":\"ignored\"}}]}\r",
        "data: {\"choices\":[{\"delta\":{\"content\":\"Done\",\"reasoning_content\":\"\",\"reasoning\":\"two \"},\"logprobs\":null}, {\"delta\":{\"content\":\"ignored\"}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":7,\"id\":\"b\",\"function\":{\"arguments\":\"{\\\"\"}},{\"custom\":{\"name\":\"second\",\"input\":\"raw \"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"reasoning\":\"\",\"reasoning_text\":\"three\",\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"custom\":{\"input\":\"input\"}},{\"index\":7,\"function\":{\"name\":\"first\",\"arguments\":\"a\\\":1}\"}}]}}]}",
        "data: {\"choices\":[{\"finish_reason\":\"stop\",\"delta\":{\"content\":\".\"}}]}",
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"usage\":{\"prompt_tokens\":40,\"prompt_tokens_details\":{\"cached_tokens\":10,\"cache_write_tokens\":7},\"prompt_cache_hit_tokens\":8,\"cached_tokens\":6,\"completion_tokens\":12,\"completion_tokens_details\":{\"reasoning_tokens\":3}}}]}",
    }) |line| try testing.expect(!try parser.parseDataLine(line, &sink));
    try testing.expect(try parser.parseDataLine("data: [DONE]\r", &sink));
    try testing.expectEqual(sink.events.len, sink.seen);
    var result = try parser.finish();
    defer result.deinit(test_gpa);
    try testing.expectEqualStrings("Done.", result.content);
    try testing.expectEqualStrings("one two three", result.reasoning);
    try testing.expectEqualStrings("tool_calls", result.finish_reason.?);
    try testing.expectEqualDeep(@as([]const ToolCall, &.{
        .{ .id = "b", .name = "first", .arguments = "{\"a\":1}" },
        .{ .id = "a", .name = "second", .arguments = "raw input" },
    }), @as([]const ToolCall, result.tool_calls));
    try testing.expectEqualDeep(agent.Tokens{
        .input = 23,
        .output = 9,
        .reasoning = 3,
        .cache = .{ .read = 10, .write = 7 },
    }, result.usage.?);
}

test "Pi SSE reads EOF without a newline and uses usage fallbacks" {
    var parser: SseParser = .init(test_gpa, 1);
    defer parser.deinit();
    var sink: ExpectedSink = .{ .events = &.{} };
    var reader: Io.Reader = .fixed(
        "data: {\"usage\":{\"cached_tokens\":8}}\r\n" ++
            "data: {\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":1,\"prompt_cache_hit_tokens\":2,\"cached_tokens\":1,\"prompt_tokens_details\":{\"cache_write_tokens\":4},\"completion_tokens_details\":{\"reasoning_tokens\":2}}}",
    );
    const io = testing.io;
    var activity: Watchdog = .{ .last_activity_ns = .init(Watchdog.now(io)) };
    try readSse(&reader, &parser, &sink, io, &activity);
    var result = try parser.finish();
    defer result.deinit(test_gpa);
    try testing.expectEqualDeep(agent.Tokens{
        .input = 0,
        .output = 0,
        .reasoning = 2,
        .cache = .{ .read = 2, .write = 4 },
    }, result.usage.?);
    try testing.expectEqualDeep(agent.Tokens{
        .input = 0,
        .output = 0,
        .reasoning = 0,
        .cache = .{ .read = 8, .write = 0 },
    }, (UsageChunk{ .cached_tokens = 8 }).tokens());
    // DeepSeek created_cache_tokens and GLM top-level reasoning_tokens.
    try testing.expectEqualDeep(agent.Tokens{
        .input = 50,
        .output = 7,
        .reasoning = 5,
        .cache = .{ .read = 30, .write = 20 },
    }, (UsageChunk{
        .prompt_tokens = 100,
        .completion_tokens = 12,
        .reasoning_tokens = 5,
        .prompt_tokens_details = .{ .cached_tokens = 30, .created_cache_tokens = 20 },
    }).tokens());
}

test "Pi SSE reports an inline error without exposing the API key" {
    var parser: SseParser = .init(test_gpa, 1);
    defer parser.deinit();
    parser.api_key = "test-token";
    var sink: ExpectedSink = .{ .events = &.{
        .{ .diagnostic = .{ .message = "Router refused [redacted]", .failure = true } },
    } };
    try testing.expectError(error.PiFailed, parser.parseDataLine("data: {\"error\":{\"message\":\"Router refused test-token\",\"type\":\"auth\"}}", &sink));
    try testing.expectEqual(sink.events.len, sink.seen);
}

const HttpTestSink = struct {
    first_delta: Io.Event = .unset,
    started: usize = 0,
    deltas: usize = 0,
    raw_count: usize = 0,
    responses_started: usize = 0,
    diagnostic: ?[]u8 = null,

    pub fn onResponseStarted(self: *HttpTestSink) !void {
        self.responses_started += 1;
    }

    fn onEvent(self: *HttpTestSink, event: agent.Event) !void {
        switch (event) {
            .raw_native => self.raw_count += 1,
            .part_started => self.started += 1,
            .part_delta => {
                self.deltas += 1;
                self.first_delta.set(testing.io);
            },
            .diagnostic => |diag| {
                try testing.expect(diag.failure);
                try testing.expect(self.diagnostic == null);
                self.diagnostic = try test_gpa.dupe(u8, diag.message);
            },
            else => return error.UnexpectedEvent,
        }
    }

    fn deinit(self: *HttpTestSink) void {
        if (self.diagnostic) |message| test_gpa.free(message);
    }
};

const HttpFixture = struct {
    listener: Io.net.Server,
    sink: HttpTestSink = .{},
    returned: Io.Event = .unset,

    const Reply = union(enum) { stream, redirect: []const u8, failure, retry_once_then_stream, hang };
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };

    fn init() !HttpFixture {
        const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .listener = try address.listen(testing.io, .{}) };
    }

    fn deinit(self: *HttpFixture) void {
        self.sink.deinit();
        self.listener.deinit(testing.io);
    }

    fn request(self: *HttpFixture, url: []u8) !CompletionRequest {
        return .{
            .router = .{ .base_url = try std.fmt.bufPrint(url, "http://127.0.0.1:{d}/v1", .{
                self.listener.socket.address.getPort(),
            }), .api_key_env = "KEY" },
            .api_key = "loopback-test-key",
            .model = "fixture",
            .messages = &.{.{ .user = .{ .content = "Please check the weather." } }},
        };
    }

    fn serve(self: *HttpFixture, reply: Reply) !void {
        if (reply == .retry_once_then_stream) {
            try self.serveOnce(.service_unavailable);
            return self.serveOnce(.stream);
        }
        return self.serveOnce(switch (reply) {
            .stream => .stream,
            .redirect => |loc| .{ .redirect = loc },
            .failure => .failure,
            .hang => .hang,
            .retry_once_then_stream => unreachable,
        });
    }

    const SingleReply = union(enum) { stream, redirect: []const u8, failure, service_unavailable, hang };

    fn serveOnce(self: *HttpFixture, reply: SingleReply) !void {
        const io = testing.io;
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var input = stream.reader(io, &read_buffer);
        var output = stream.writer(io, &write_buffer);
        var http: std.http.Server = .init(&input.interface, &output.interface);
        var incoming = try http.receiveHead();
        try testing.expectEqual(.POST, incoming.head.method);
        try testing.expectEqualStrings("/v1/chat/completions", incoming.head.target);

        var authorization: ?[]const u8 = null;
        var encoding: ?[]const u8 = null;
        var accept: ?[]const u8 = null;
        var headers = incoming.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) authorization = header.value;
            if (std.ascii.eqlIgnoreCase(header.name, "accept-encoding")) encoding = header.value;
            if (std.ascii.eqlIgnoreCase(header.name, "accept")) accept = header.value;
        }
        try testing.expectEqualStrings("Bearer loopback-test-key", authorization orelse "");
        try testing.expectEqualStrings("identity", encoding orelse "");
        try testing.expectEqualStrings("text/event-stream", accept orelse "");

        const request_len = incoming.head.content_length orelse return error.MissingContentLength;
        var body_buffer: [1024]u8 = undefined;
        const body = try (try incoming.readerExpectContinue(&body_buffer)).readAllocAll(test_gpa, @intCast(request_len));
        defer test_gpa.free(body);
        try testing.expect(std.mem.find(u8, body, "Please check the weather.") != null);
        try testing.expect(std.mem.find(u8, body, "loopback-test-key") == null);

        switch (reply) {
            .redirect => |location| try incoming.respond("", .{
                .status = .found,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "location", .value = location }},
            }),
            .failure => try incoming.respond("{\"error\":{\"message\":\"rejected loopback-test-key\"}}", .{
                .status = .internal_server_error,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            }),
            .service_unavailable => try incoming.respond("overloaded", .{
                .status = .service_unavailable,
                .keep_alive = false,
            }),
            .stream, .hang => {
                const writer = &output.interface;
                try writer.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n");
                try sendChunk(writer, "data: {\"choices\":[{\"delta\":{\"reas");
                try sendChunk(writer, "oning_content\":\"Checking.\"}}]}\r");
                try sendChunk(writer, "\n\n");
                if (reply == .stream) {
                    try self.sink.first_delta.waitTimeout(io, limit);
                    try sendChunk(writer,
                        \\data: {"choices":[{"delta":{"content":"Forecast"}}]}
                        \\data: {"choices":[{"delta":{"tool_calls":[{"id":"wx","function":{"name":"weather","arguments":"{\"city\":"}}]}}]}
                    ++ "\n");
                    try sendChunk(writer, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"\\\"Lima\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\r\n" ++
                        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":5}}\r\n" ++
                        "data: [DONE]\r\n");
                }
                // Keep the body open so completion depends on the marker or watchdog.
                try self.returned.waitTimeout(io, limit);
            },
        }
    }

    fn sendChunk(writer: *Io.Writer, bytes: []const u8) !void {
        try writer.print("{x}\r\n{s}\r\n", .{ bytes.len, bytes });
        try writer.flush();
    }
};

test "Pi HTTP streams events before the server finishes and assembles the result" {
    const io = testing.io;
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var server = try io.concurrent(HttpFixture.serve, .{ &fixture, .stream });
    defer server.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = test_gpa, .io = io };
    defer client.deinit();
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.idle_timeout = .fromSeconds(1);
    const completion = streamCompletion(&client, test_gpa, req, &fixture.sink);
    fixture.returned.set(io);
    try server.await(io);
    var result = try completion;
    defer result.deinit(test_gpa);
    try testing.expectEqual(@as(usize, 3), fixture.sink.started);
    try testing.expectEqual(@as(usize, 4), fixture.sink.deltas);
    try testing.expectEqualStrings("Forecast", result.content);
    try testing.expectEqualStrings("Checking.", result.reasoning);
    try testing.expectEqualStrings("tool_calls", result.finish_reason.?);
    try testing.expectEqualDeep(ToolCall{ .id = "wx", .name = "weather", .arguments = "{\"city\":\"Lima\"}" }, result.tool_calls[0]);
    try testing.expectEqualDeep(agent.Tokens{
        .input = 9,
        .output = 5,
        .reasoning = 0,
        .cache = .{ .read = 0, .write = 0 },
    }, result.usage.?);
}

fn acceptRedirectTarget(listener: *Io.net.Server) !void {
    const stream = try listener.accept(testing.io);
    stream.close(testing.io);
    return error.RedirectFollowed;
}

test "Pi HTTP emits a redirect diagnostic and never visits the target" {
    const io = testing.io;
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var target = try HttpFixture.init();
    defer target.deinit();
    var target_server = try io.concurrent(acceptRedirectTarget, .{&target.listener});
    defer target_server.cancel(io) catch {};

    var target_url: [128]u8 = undefined;
    const location = try std.fmt.bufPrint(&target_url, "http://127.0.0.1:{d}/redirect-target", .{
        target.listener.socket.address.getPort(),
    });
    var server = try io.concurrent(HttpFixture.serve, .{ &fixture, .{ .redirect = location } });
    defer server.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = test_gpa, .io = io };
    defer client.deinit();
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.idle_timeout = .fromSeconds(1);
    try testing.expectError(error.PiFailed, streamCompletion(&client, test_gpa, req, &fixture.sink));
    try server.await(io);
    try testing.expectEqualStrings("Router returned an HTTP redirect; redirects are disallowed to avoid leaking credentials.", fixture.sink.diagnostic.?);
    try testing.expectError(error.Canceled, target_server.cancel(io));
}

test "Pi HTTP emits the status and redacted error body for a non-success response" {
    const io = testing.io;
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var server = try io.concurrent(HttpFixture.serve, .{ &fixture, .failure });
    defer server.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = test_gpa, .io = io };
    defer client.deinit();
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.idle_timeout = .fromSeconds(1);
    try testing.expectError(error.PiFailed, streamCompletion(&client, test_gpa, req, &fixture.sink));
    try server.await(io);
    try testing.expectEqualStrings("Pi router returned HTTP 500 Internal Server Error. {\"error\":{\"message\":\"rejected [redacted]\"}}", fixture.sink.diagnostic.?);
}

fn cancelAfterDelta(sink: *HttpTestSink, cancel: *const Cancel) !void {
    const io = testing.io;
    try sink.first_delta.waitTimeout(io, HttpFixture.limit);
    try io.sleep(.fromMilliseconds(40), .awake);
    cancel.trigger();
}

fn steerAfterDelta(sink: *HttpTestSink, steering: *Steering) !agent.control.ControlReceipt {
    const io = testing.io;
    try sink.first_delta.waitTimeout(io, HttpFixture.limit);
    try io.sleep(.fromMilliseconds(40), .awake);
    var detail: [Steering.max_detail]u8 = undefined;
    const receipt = try steering.request(io, .{ .steer = .{ .text = "Change course." } }, &detail);
    try testing.expectEqual(@as(?[]const u8, null), receipt.detail);
    return .{ .status = receipt.status };
}

fn expectInterruptedStream(expected: anyerror, fixture: *HttpFixture, req: CompletionRequest) !void {
    const io = testing.io;
    var server = try io.concurrent(HttpFixture.serve, .{ fixture, .hang });
    defer server.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = test_gpa, .io = io };
    defer client.deinit();
    const start = Watchdog.now(io);
    const completion = streamCompletion(&client, test_gpa, req, &fixture.sink);
    fixture.returned.set(io);
    const elapsed = Watchdog.now(io) - start;
    if (completion) |value| {
        var result = value;
        result.deinit(test_gpa);
        return error.ExpectedInterruption;
    } else |err| try testing.expectEqual(expected, err);
    try server.await(io);
    try testing.expect(fixture.sink.first_delta.isSet());
    try testing.expect(elapsed < Io.Duration.fromSeconds(1).nanoseconds);
}

test "Pi HTTP cancels a hanging SSE response promptly" {
    const io = testing.io;
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var cancel: Cancel = try .init();
    defer cancel.deinit();
    var signal = try io.concurrent(cancelAfterDelta, .{ &fixture.sink, &cancel });
    defer signal.cancel(io) catch {};
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.cancel = &cancel;
    try expectInterruptedStream(error.Cancelled, &fixture, req);
    try signal.await(io);
}

test "Pi HTTP stops for steering and leaves the wake and action pending" {
    const io = testing.io;
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var steering: Steering = try .init();
    defer steering.deinit();
    var signal = try io.concurrent(steerAfterDelta, .{ &fixture.sink, &steering });
    defer {
        steering.close(io);
        _ = signal.cancel(io) catch {};
    }
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.steering = &steering;
    try expectInterruptedStream(error.SteeringPending, &fixture, req);

    var ready = [_]std.posix.pollfd{.{ .fd = steeringFd(&steering), .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try std.posix.poll(&ready, 0));
    const action = steering.take(io) orelse return error.LostSteeringAction;
    try testing.expectEqualStrings("Change course.", action.steer.text);
    steering.respond(io, .{ .status = .steered });
    try testing.expectEqual(.steered, (try signal.await(io)).status);
}

test "Pi HTTP times out a hanging SSE response after inactivity" {
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.idle_timeout = .fromMilliseconds(150);
    try expectInterruptedStream(error.IdleTimeout, &fixture, req);
}

test "Pi HTTP retries transient pre-stream HTTP 503 and streams on recovery" {
    const io = testing.io;
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var server = try io.concurrent(HttpFixture.serve, .{ &fixture, .retry_once_then_stream });
    defer server.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = test_gpa, .io = io };
    defer client.deinit();
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.idle_timeout = .fromSeconds(3);
    const completion = streamCompletion(&client, test_gpa, req, &fixture.sink);
    fixture.returned.set(io);
    try server.await(io);
    var result = try completion;
    defer result.deinit(test_gpa);
    try testing.expectEqual(@as(usize, 1), fixture.sink.responses_started);
    try testing.expectEqual(@as(?[]u8, null), fixture.sink.diagnostic);
    try testing.expectEqualStrings("Forecast", result.content);
}

test "Pi HTTP never retries once streaming has started or the sink fails" {
    const FailingSink = struct {
        responses_started: usize = 0,
        events: usize = 0,

        pub fn onResponseStarted(self: *@This()) !void {
            self.responses_started += 1;
        }

        pub fn onEvent(self: *@This(), _: agent.Event) !void {
            self.events += 1;
            return error.BrokenPipe;
        }
    };

    const io = testing.io;
    var fixture = try HttpFixture.init();
    defer fixture.deinit();
    var server = try io.concurrent(HttpFixture.serve, .{ &fixture, .hang });
    defer server.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = test_gpa, .io = io };
    defer client.deinit();
    var url: [128]u8 = undefined;
    var req = try fixture.request(&url);
    req.idle_timeout = .fromSeconds(2);
    var failing_sink: FailingSink = .{};
    const outcome = streamCompletion(&client, test_gpa, req, &failing_sink);
    fixture.returned.set(io);
    try server.await(io);
    try testing.expectError(error.BrokenPipe, outcome);
    try testing.expectEqual(@as(usize, 1), failing_sink.responses_started);
    try testing.expectEqual(@as(usize, 1), failing_sink.events);
}
