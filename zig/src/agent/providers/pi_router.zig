//! Pi router configuration, URL validation, and API-key resolution.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_diffusion_base_url: []const u8 = "https://router.diffusion.io/v1";
pub const default_diffusion_api_key_env: []const u8 = "DIFFUSION_API_KEY";

pub const RouterError = error{ InvalidBaseUrl, InvalidApiKeyEnv, MissingApiKeyEnv, InvalidTokenLimits };
pub const ApiKeyError = error{ MissingApiKey, InvalidApiKey };

pub const Router = struct {
    name: ?[]const u8 = null,
    base_url: []const u8 = default_diffusion_base_url,
    /// Environment variable holding the API key. Required so no router receives
    /// another router's credentials by default.
    api_key_env: ?[]const u8 = null,
    context_window: ?u32 = null,
    max_tokens: ?u32 = null,

    pub const diffusion: Router = .{
        .name = "diffusion",
        .base_url = default_diffusion_base_url,
        .api_key_env = default_diffusion_api_key_env,
    };

    pub fn validate(self: Router) RouterError!void {
        _ = try parseRouterUrl(self.base_url);
        const env = self.api_key_env orelse return error.MissingApiKeyEnv;
        if (env.len == 0 or (!std.ascii.isAlphabetic(env[0]) and env[0] != '_'))
            return error.InvalidApiKeyEnv;
        for (env[1..]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidApiKeyEnv;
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

    /// Resolves the API key from the configured environment variable.
    /// The returned slice borrows from `environ_map`.
    pub fn resolveApiKey(self: Router, environ_map: ?*const std.process.Environ.Map) ApiKeyError![]const u8 {
        const env_name = self.api_key_env orelse return error.MissingApiKey;
        const map = environ_map orelse return error.MissingApiKey;
        const raw = map.get(env_name) orelse return error.MissingApiKey;
        try validateApiKey(raw);
        return raw;
    }

    pub fn missingApiKeyMessage(self: Router, gpa: Allocator) Allocator.Error![]u8 {
        const router_label = self.name orelse self.base_url;
        if (self.api_key_env) |env_name| {
            return std.fmt.allocPrint(
                gpa,
                "Environment variable {s} is not set (required by Pi router '{s}'). Set {s} or pass --router URL --api-key-env VAR.",
                .{ env_name, router_label, env_name },
            );
        }
        return std.fmt.allocPrint(
            gpa,
            "No API key environment variable configured for Pi router '{s}'. Pass --api-key-env VAR.",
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

pub fn validateApiKey(key: []const u8) ApiKeyError!void {
    if (std.mem.trim(u8, key, &std.ascii.whitespace).len == 0) return error.MissingApiKey;
    for (key) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidApiKey;
    }
}

pub fn parseRouterUrl(url: []const u8) error{InvalidBaseUrl}!std.Uri {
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
    try testing.expectError(error.MissingApiKeyEnv, (Router{}).validate());
    for ([_][]const u8{ "", "9TOKEN", "KEY-NAME", "KEY\r", "KEY\x7f", "KEY=value" }) |name|
        try testing.expectError(error.InvalidApiKeyEnv, (Router{ .api_key_env = name }).validate());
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
    const router: Router = .{ .name = "local", .api_key_env = "PI_TEST_KEY" };
    var env: std.process.Environ.Map = .init(test_gpa);
    defer env.deinit();
    try testing.expectError(error.MissingApiKey, router.resolveApiKey(null));
    try testing.expectError(error.MissingApiKey, router.resolveApiKey(&env));
    for ([_][]const u8{ "", " ", " \t\r\n\x0b\x0c" }) |key| {
        try env.put(router.api_key_env.?, key);
        try testing.expectError(error.MissingApiKey, router.resolveApiKey(&env));
    }
    for ([_][]const u8{ "A\rB", "A\nB", "A\x00B", "A\x1fB", "A\x7fB", "A\tB" }) |key| {
        try env.put(router.api_key_env.?, key);
        try testing.expectError(error.InvalidApiKey, router.resolveApiKey(&env));
    }
    try env.put(router.api_key_env.?, "test-token");
    const resolved = try router.resolveApiKey(&env);
    try testing.expectEqualStrings("test-token", resolved);

    const missing = try router.missingApiKeyMessage(test_gpa);
    defer test_gpa.free(missing);
    try testing.expect(std.mem.find(u8, missing, "PI_TEST_KEY is not set (required by Pi router 'local')") != null);
    const diff_missing = try Router.diffusion.missingApiKeyMessage(test_gpa);
    defer test_gpa.free(diff_missing);
    try testing.expect(std.mem.find(u8, diff_missing, "DIFFUSION_API_KEY is not set") != null);
    const invalid = try router.invalidApiKeyMessage(test_gpa);
    defer test_gpa.free(invalid);
    try testing.expect(std.mem.find(u8, invalid, "PI_TEST_KEY") != null);
    try testing.expect(std.mem.find(u8, invalid, "test-token") == null);
}
