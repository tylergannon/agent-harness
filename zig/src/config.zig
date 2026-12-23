//! The CLI's shared home file. Decoded maps and strings belong to the invocation arena.
const std = @import("std");
const agent = @import("agent");
const codec = agent.codec;
const Catalog = @import("catalog.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Role = struct {
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    access: ?[]const u8 = null,
    tools: ?struct {
        allow: ?[]const []const u8 = null,
        deny: ?[]const []const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    } = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Router = struct {
    baseURL: []const u8,
    apiKeyEnv: ?[]const u8 = null,
    secret: ?[]const u8 = null,
    contextWindow: ?u64 = null,
    maxTokens: ?u64 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

const Compaction = struct {
    enabled: ?bool = null,
    reserveTokens: ?u64 = null,
    keepRecentTokens: ?u64 = null,
    modelOverrides: ?codec.Map(struct {
        reserveTokens: ?u64 = null,
        keepRecentTokens: ?u64 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    }) = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

const Config = @This();
default: ?[]const u8 = null,
providers: ?codec.Map([]const u8) = null,
callers: ?codec.Map([]const u8) = null,
roles: ?codec.Map(Role) = null,
aliases: ?codec.Map([]const u8) = null,
access: ?[]const u8 = null,
router: ?[]const u8 = null,
routers: ?codec.Map(Router) = null,
compaction: ?Compaction = null,

pub const json_schema = .{ .require_nullable_fields = false };

const Codec = codec.Codec(Config);

// The starter shared with Go and Rust.
const starter =
    \\{
    \\  "default": "sol",
    \\  "providers": {
    \\    "agy": "gemini-4-neon-low",
    \\    "claude": "sonnet",
    \\    "codex": "sol",
    \\    "codex-app-server": "sol",
    \\    "pi": "deepseek-flash"
    \\  },
    \\  "callers": {
    \\    "claude": "sol",
    \\    "codex": "opus"
    \\  },
    \\  "roles": {
    \\    "df-sprint-plan/claude": {
    \\      "model": "fable"
    \\    },
    \\    "df-sprint-plan/codex": {
    \\      "model": "sol"
    \\    }
    \\  },
    \\  "aliases": {},
    \\  "router": "diffusion",
    \\  "routers": {
    \\    "diffusion": {
    \\      "baseURL": "https://router.diffusion.io/v1",
    \\      "apiKeyEnv": "DIFFUSION_API_KEY"
    \\    }
    \\  }
    \\}
    \\
;

pub const File = struct {
    path: []const u8,
    arena: Allocator,
    diagnostic: *?[]const u8,

    pub fn init(home: []const u8, arena: Allocator, diagnostic: *?[]const u8) !File {
        return .{
            .path = try std.fs.path.join(arena, &.{ home, ".agent", "config.json" }),
            .arena = arena,
            .diagnostic = diagnostic,
        };
    }

    pub fn key(self: File, section: []const u8, name: []const u8, suffix: []const u8) ![]const u8 {
        var location: Io.Writer.Allocating = .init(self.arena);
        const writer = &location.writer;
        try writer.writeAll(section);
        try writeKey(writer, name);
        try writer.writeAll(suffix);
        return location.toOwnedSlice();
    }

    pub fn fail(self: File, err: anyerror, field: []const u8, comptime fmt: []const u8, args: anytype) anyerror {
        self.diagnostic.* = if (std.mem.startsWith(u8, field, "--"))
            try std.fmt.allocPrint(self.arena, "{s}: " ++ fmt, .{field} ++ args)
        else if (field.len != 0)
            try std.fmt.allocPrint(self.arena, "{s}: {s}: " ++ fmt, .{ self.path, field } ++ args)
        else
            try std.fmt.allocPrint(self.arena, "{s}: " ++ fmt, .{self.path} ++ args);
        return err;
    }

    pub fn create(self: File, io: Io) !bool {
        return self.publish(io) catch |err| return self.fail(err, "", "{s}", .{@errorName(err)});
    }

    fn publish(self: File, io: Io) !bool {
        const dir = try Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(self.path).?, .{ .permissions = .fromMode(0o700) });
        defer dir.close(io);
        const name = std.fs.path.basename(self.path);
        if (dir.statFile(io, name, .{ .follow_symlinks = false })) |_| {
            return false;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        var file = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600) });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, starter);
        try file.file.sync(io);
        file.link(io) catch |err| switch (err) {
            error.PathAlreadyExists => return false,
            else => return err,
        };
        return true;
    }

    pub fn load(self: File, io: Io, gpa: Allocator) !Config {
        const data = Io.Dir.cwd().readFileAlloc(io, self.path, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return self.fail(err, "", "{s}", .{@errorName(err)}),
        };
        defer gpa.free(data);
        var workspace: Codec.Workspace = .init(gpa);
        defer workspace.deinit();
        var segments: [codec.max_depth]codec.Segment = undefined;
        var diagnostic: codec.Diagnostic = .{ .storage = &segments };
        return Codec.decodeWithWorkspace(self.arena, &workspace, data, &diagnostic) catch |err| switch (err) {
            error.Syntax,
            error.TrailingData,
            error.InvalidText,
            error.InvalidNumber,
            error.OutOfRange,
            error.UnknownKey,
            error.DuplicateKey,
            error.MissingKey,
            error.InvalidLength,
            error.MaxItemsExceeded,
            error.UnknownEnum,
            error.UnknownTag,
            => return self.decodeError(data, diagnostic, @errorCast(err)),
            else => return self.fail(err, "", "{s}", .{@errorName(err)}),
        };
    }

    fn decodeError(self: File, data: []const u8, diagnostic: codec.Diagnostic, err: codec.WireError) anyerror {
        var location: Io.Writer.Allocating = .init(self.arena);
        const writer = &location.writer;
        var scanner = std.json.Scanner.initCompleteInput(self.arena, data);
        defer scanner.deinit();
        var scanning = true;
        for (diagnostic.path) |segment| {
            // The codec reports map entries by ordinal. Recover their keys
            // for display by following the reported path through the input.
            const key_name = if (scanning) pathKey(&scanner, self.arena, segment) catch blk: {
                scanning = false;
                break :blk null;
            } else null;
            switch (segment) {
                .field => |name| try writeField(writer, name),
                .index => |i| if (key_name) |name| {
                    try writeKey(writer, name);
                } else {
                    try writer.print("[{d}]", .{i});
                },
            }
        }
        if (err == error.UnknownKey or (err == error.DuplicateKey and (!scanning or diagnostic.path.len == 0))) {
            var key_scanner = std.json.Scanner.initCompleteInput(self.arena, data[diagnostic.offset..]);
            defer key_scanner.deinit();
            const token = key_scanner.nextAlloc(self.arena, .alloc_if_needed) catch .end_of_document;
            switch (token) {
                .string, .allocated_string => |name| {
                    if (err == error.UnknownKey) try writeField(writer, name) else try writeKey(writer, name);
                },
                else => {},
            }
        }
        // Codec uses Syntax for both malformed input and unexpected value types.
        // Keep Codec authoritative and inspect JSON syntax only to explain a failure.
        const reason: []const u8 = switch (err) {
            error.Syntax => if (try std.json.validate(self.arena, data))
                "unexpected JSON value type"
            else
                "invalid JSON syntax",
            error.UnknownKey => "unknown key",
            error.DuplicateKey => "duplicate key",
            error.MissingKey => "missing required key",
            error.TrailingData => "trailing data after JSON document",
            error.InvalidText => "invalid string",
            error.InvalidNumber => "invalid number",
            error.OutOfRange => "number out of range",
            error.InvalidLength => "invalid length",
            error.MaxItemsExceeded => "too many items",
            error.UnknownEnum => "unknown value",
            error.UnknownTag => "unknown type tag",
        };
        const pos = lineAndColumn(data, diagnostic.offset);
        const field = writer.buffered();
        self.diagnostic.* = if (field.len != 0)
            try std.fmt.allocPrint(self.arena, "{s}:{d}:{d}: {s}: {s}", .{ self.path, pos.line, pos.col, field, reason })
        else
            try std.fmt.allocPrint(self.arena, "{s}:{d}:{d}: {s}", .{ self.path, pos.line, pos.col, reason });
        return err;
    }
};

fn lineAndColumn(data: []const u8, offset: usize) struct { line: usize, col: usize } {
    const end = @min(offset, data.len);
    var line: usize = 1;
    var col: usize = 1;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        if (data[i] == '\n') {
            line += 1;
            col = 1;
        } else if (data[i] == '\r') {
            line += 1;
            col = 1;
            if (i + 1 < end and data[i + 1] == '\n') i += 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

fn writeField(writer: *Io.Writer, name: []const u8) !void {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return writeKey(writer, name);
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return writeKey(writer, name);
    }
    if (writer.end != 0) try writer.writeByte('.');
    try writer.writeAll(name);
}

fn writeKey(writer: *Io.Writer, name: []const u8) !void {
    try writer.writeByte('[');
    try codec.Codec([]const u8).encode(writer, name);
    try writer.writeByte(']');
}

fn pathKey(scanner: *std.json.Scanner, arena: Allocator, segment: codec.Segment) !?[]const u8 {
    switch (try scanner.next()) {
        .object_begin => {
            var i: usize = 0;
            while (true) : (i += 1) {
                const name = switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
                    .string, .allocated_string => |name| name,
                    else => return error.InvalidPath,
                };
                const matches = switch (segment) {
                    .field => |field| std.mem.eql(u8, name, field),
                    .index => |index| i == index,
                };
                if (matches) return name;
                try scanner.skipValue();
            }
        },
        .array_begin => {
            if (segment != .index) return error.InvalidPath;
            for (0..segment.index) |_| {
                if (try scanner.peekNextTokenType() == .array_end) return error.InvalidPath;
                try scanner.skipValue();
            }
            return null;
        },
        else => return error.InvalidPath,
    }
}

pub fn validate(self: Config, file: File, catalog: Catalog) !void {
    for (map(self.aliases).entries) |entry| {
        const field = try file.key("aliases", entry.key, "");
        if (catalog.historicalFamily(entry.key)) |hist| {
            return file.fail(error.InvalidConfig, field, "{s} is historical and cannot be pinned; name a version such as {s}-{s}", .{ hist.name, hist.name, hist.latest });
        }
        const family = catalog.shorthand(entry.key) orelse
            return invalidFamily(file, field);
        if (!family.unversioned or !std.mem.eql(u8, entry.key, family.family)) return invalidFamily(file, field);
        if (!validName(entry.value) or catalog.shorthand(entry.value) != null or
            catalog.nativeRoute(entry.value) != family.member.provider)
        {
            return file.fail(error.InvalidConfig, field, "must pin a native {t} model ID", .{family.member.provider});
        }
    }
    for (map(self.providers).entries) |entry| {
        const field = try file.key("providers", entry.key, "");
        if (std.meta.stringToEnum(Catalog.Route, entry.key) == null) {
            return file.fail(error.InvalidConfig, field, "unknown provider", .{});
        }
        try validateName(file, field, entry.value);
    }
    for (map(self.callers).entries) |entry| {
        const field = try file.key("callers", entry.key, "");
        const caller = std.meta.stringToEnum(enum { claude, codex, agy }, entry.key);
        if (caller == null) {
            return file.fail(error.InvalidConfig, field, "only claude, codex and agy have caller defaults", .{});
        }
        try validateName(file, field, entry.value);
    }
    if (nonempty(self.default)) |name| try validateName(file, "default", name);
    try validateAccess(file, "access", self.access);
    for (map(self.roles).entries) |entry| {
        if (!validName(entry.key)) return file.fail(error.InvalidConfig, try file.key("roles", entry.key, ""), "invalid role name", .{});
        const role = entry.value;
        if (nonempty(role.model)) |name| if (!validName(name)) {
            return file.fail(error.InvalidConfig, try file.key("roles", entry.key, ".model"), "expected a name without whitespace", .{});
        };
        if (nonempty(role.effort)) |name| if (!validName(name)) {
            return file.fail(error.InvalidConfig, try file.key("roles", entry.key, ".effort"), "expected a name without whitespace", .{});
        };
        if (nonempty(role.access)) |name| if (std.meta.stringToEnum(agent.Access, name) == null) {
            return file.fail(error.InvalidConfig, try file.key("roles", entry.key, ".access"), "expected full, workspace or read-only", .{});
        };
        if (role.tools) |tools| {
            if (tools.allow != null and tools.deny != null) {
                return file.fail(error.InvalidConfig, try file.key("roles", entry.key, ".tools"), "specify allow or deny, not both", .{});
            }
            const names = tools.allow orelse tools.deny orelse continue;
            for (names) |name| if (!validName(name)) {
                const suffix = if (tools.allow != null) ".tools.allow" else ".tools.deny";
                return file.fail(error.InvalidConfig, try file.key("roles", entry.key, suffix), "expected nonempty tool names without whitespace", .{});
            };
        }
    }
    const routers = map(self.routers);
    for (routers.entries) |entry| try validateRouter(file, entry.key, entry.value);
    if (nonempty(self.router)) |name| {
        if (!std.mem.eql(u8, name, "diffusion") and routers.get(name) == null) {
            return file.fail(error.InvalidConfig, "router", "no matching routers entry for {s}", .{name});
        }
    }
    if (self.compaction) |compaction| {
        for (map(compaction.modelOverrides).entries) |entry| {
            if (!validName(entry.key)) {
                return file.fail(error.InvalidConfig, try file.key("compaction.modelOverrides", entry.key, ""), "invalid model name", .{});
            }
        }
    }
}

pub fn map(value: anytype) @typeInfo(@TypeOf(value)).optional.child {
    return value orelse .{};
}

fn invalidFamily(file: File, field: []const u8) anyerror {
    return file.fail(error.InvalidConfig, field, "expected an unversioned built-in family; use a role for a custom name", .{});
}

fn validateName(file: File, field: []const u8, name: []const u8) !void {
    if (!validName(name)) return file.fail(error.InvalidConfig, field, "expected a nonblank model name without whitespace", .{});
}

fn validateAccess(file: File, field: []const u8, value: ?[]const u8) !void {
    if (nonempty(value)) |name| {
        if (std.meta.stringToEnum(agent.Access, name) == null) {
            return file.fail(error.InvalidConfig, field, "expected full, workspace or read-only", .{});
        }
    }
}

fn validateRouter(file: File, name: []const u8, router: Router) !void {
    if (!validName(name)) return file.fail(error.InvalidConfig, try file.key("routers", name, ""), "invalid router name", .{});
    const url = std.Uri.parse(router.baseURL) catch return invalidRouterUrl(file, name);
    const host = if (url.host) |host| host.percent_encoded else return invalidRouterUrl(file, name);
    if (!validName(router.baseURL) or url.user != null or url.password != null or url.query != null or url.fragment != null) {
        return invalidRouterUrl(file, name);
    }
    const loopback = std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]");
    if (!std.ascii.eqlIgnoreCase(url.scheme, "https") and !(std.ascii.eqlIgnoreCase(url.scheme, "http") and loopback)) {
        return file.fail(error.InvalidConfig, try file.key("routers", name, ".baseURL"), "requires HTTPS or loopback HTTP", .{});
    }
    if (router.apiKeyEnv) |env| {
        if (!validEnvName(env)) {
            return file.fail(error.InvalidConfig, try file.key("routers", name, ".apiKeyEnv"), "expected an environment variable name", .{});
        }
    }
    if (router.secret) |sec| {
        agent.secret.validateName(sec) catch {
            return file.fail(error.InvalidConfig, try file.key("routers", name, ".secret"), "expected a secret name (1..64 ASCII letters, digits, ., _ or -)", .{});
        };
    }
    const window = router.contextWindow orelse 0;
    if (window != 0 and (router.maxTokens orelse 0) > window) {
        return file.fail(error.InvalidConfig, try file.key("routers", name, ".maxTokens"), "exceeds contextWindow", .{});
    }
}

fn invalidRouterUrl(file: File, name: []const u8) anyerror {
    return file.fail(error.InvalidConfig, try file.key("routers", name, ".baseURL"), "expected an absolute URL without credentials, query or fragment", .{});
}

fn validEnvName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

pub fn nonempty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

pub fn validName(name: []const u8) bool {
    return name.len != 0 and std.mem.findAny(u8, name, " \t\r\n\x0b\x0c\x00") == null;
}

test "starter config decodes and validates against the embedded catalog" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var ws: Codec.Workspace = .init(testing.allocator);
    defer ws.deinit();
    const config = try Codec.decodeWithWorkspace(arena, &ws, starter, null);
    var diagnostic: ?[]const u8 = null;
    const file: File = .{ .path = "config.json", .arena = arena, .diagnostic = &diagnostic };
    try config.validate(file, try Catalog.load(arena, testing.allocator));
    try testing.expectEqualStrings("sol", config.default.?);
}

test "caller defaults are limited to claude, codex and agy" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var ws: Codec.Workspace = .init(testing.allocator);
    defer ws.deinit();
    const catalog = try Catalog.load(arena, testing.allocator);
    var diagnostic: ?[]const u8 = null;
    const file: File = .{ .path = "config.json", .arena = arena, .diagnostic = &diagnostic };

    const accepted = try Codec.decodeWithWorkspace(arena, &ws, "{\"callers\":{\"claude\":\"sol\",\"codex\":\"opus\",\"agy\":\"sol\"}}", null);
    try accepted.validate(file, catalog);

    const rejected = try Codec.decodeWithWorkspace(arena, &ws, "{\"callers\":{\"pi\":\"sol\"}}", null);
    try testing.expectError(error.InvalidConfig, rejected.validate(file, catalog));
    try testing.expectEqualStrings("config.json: callers[\"pi\"]: only claude, codex and agy have caller defaults", diagnostic.?);
}

test "config decode errors report line, column and plain reasons" {
    const testing = std.testing;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    const file = try File.init(try home.dir.realPathFileAlloc(io, ".", arena), arena, &diagnostic);
    try home.dir.createDir(io, ".agent", .default_dir);

    try home.dir.writeFile(io, .{ .sub_path = ".agent/config.json", .data = "{\n  \"default\": \"sol\",\n  \"access\": }\n" });
    try testing.expectError(error.Syntax, file.load(io, testing.allocator));
    try testing.expect(std.mem.find(u8, diagnostic.?, "config.json:3:13:") != null);
    try testing.expect(std.mem.find(u8, diagnostic.?, "invalid JSON syntax") != null);

    try home.dir.writeFile(io, .{ .sub_path = ".agent/config.json", .data = "{\n  \"default\": \"sol\",\n  \"bogus\": 1\n}\n" });
    try testing.expectError(error.UnknownKey, file.load(io, testing.allocator));
    try testing.expect(std.mem.find(u8, diagnostic.?, "config.json:3:3: bogus: unknown key") != null);

    try home.dir.writeFile(io, .{ .sub_path = ".agent/config.json", .data = "{\n  \"default\": \"sol\",\n  \"default\": \"opus\"\n}\n" });
    try testing.expectError(error.DuplicateKey, file.load(io, testing.allocator));
    try testing.expect(std.mem.find(u8, diagnostic.?, "config.json:3:") != null);
    try testing.expect(std.mem.find(u8, diagnostic.?, "duplicate key") != null);
}

test "pinning a historical family explains that a version is required" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var ws: Codec.Workspace = .init(testing.allocator);
    defer ws.deinit();
    const catalog = try Catalog.load(arena, testing.allocator);
    var diagnostic: ?[]const u8 = null;
    const file: File = .{ .path = "config.json", .arena = arena, .diagnostic = &diagnostic };

    const cfg = try Codec.decodeWithWorkspace(arena, &ws, "{\"default\":\"sol\",\"aliases\":{\"flash\":\"gemini-3.8-flash-medium\"}}", null);
    try testing.expectError(error.InvalidConfig, cfg.validate(file, catalog));
    try testing.expect(std.mem.find(u8, diagnostic.?, "flash is historical") != null);
    try testing.expect(std.mem.find(u8, diagnostic.?, "flash-3.8") != null);
}
