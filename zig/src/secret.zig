//! Native OS keyring secret vault.
//!
//! Stores a single base64-encoded JSON vault under service "agent-harness" and
//! account "vault". Secret values are never passed on command-line arguments,
//! never included in errors or `list` output, and scrubbed from temporary
//! buffers before freeing.
const std = @import("std");
const builtin = @import("builtin");
const codec = @import("root.zig").codec;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = codec.Codec;

pub const service = "agent-harness";
pub const account = "vault";
pub const current_version: u32 = 1;
pub const max_name_len: usize = 64;
pub const max_secret_input_bytes: usize = 16 * 1024;
const max_vault_bytes: usize = 512 * 1024;
const max_stderr_bytes: usize = 16 * 1024;

const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);

pub const ApiKey = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    value: []const u8,
    updated_at_ms: ?i64 = null,
};

pub const OAuth = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    expires_at_ms: ?i64 = null,
    updated_at_ms: ?i64 = null,
};

pub const Entry = union(enum) {
    api_key: ApiKey,
    oauth: OAuth,

    /// Extracts the bearer token string used for API requests.
    pub fn tokenValue(self: Entry) []const u8 {
        return switch (self) {
            .api_key => |k| k.value,
            .oauth => |o| o.access_token,
        };
    }

    pub fn updatedAtMs(self: Entry) ?i64 {
        return switch (self) {
            .api_key => |k| k.updated_at_ms,
            .oauth => |o| o.updated_at_ms,
        };
    }

    pub fn expiresAtMs(self: Entry) ?i64 {
        return switch (self) {
            .api_key => null,
            .oauth => |o| o.expires_at_ms,
        };
    }
};

pub const Vault = struct {
    version: u32 = current_version,
    secrets: codec.Map(Entry) = .{},
};

/// Metadata returned by `list`. Never holds secret values.
pub const Summary = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: []const u8,
    kind: std.meta.Tag(Entry),
    updated_at_ms: ?i64 = null,
    expires_at_ms: ?i64 = null,
};

pub fn scrub(buf: []u8) void {
    std.crypto.secureZero(u8, buf);
}

pub fn scrubAndFree(gpa: Allocator, buf: []u8) void {
    scrub(buf);
    gpa.free(buf);
}

/// Validates a secret name: 1..64 ASCII characters in `[A-Za-z0-9._-]`.
pub fn validateName(name: []const u8) error{InvalidSecretName}!void {
    if (name.len == 0 or name.len > max_name_len) return error.InvalidSecretName;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
        if (!ok) return error.InvalidSecretName;
    }
}

/// Validates a secret value: nonempty after trimming whitespace and free of
/// ASCII control characters (`< 0x20` or `0x7f`).
pub fn validateValue(value: []const u8) error{ EmptySecretValue, InvalidSecretValue }!void {
    if (std.mem.trim(u8, value, &std.ascii.whitespace).len == 0) return error.EmptySecretValue;
    for (value) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidSecretValue;
    }
}

/// Looks up `name` in the native OS keyring vault. Returns an owned token
/// string that the caller must release with `scrubAndFree`, or `null` if absent.
pub fn get(io: Io, gpa: Allocator, name: []const u8, environ_map: ?*const std.process.Environ.Map) !?[]u8 {
    try validateName(name);
    const lock = try LockGuard.acquireRead(io, gpa, environ_map);
    defer if (lock) |guard| guard.release(io);
    return getWith(io, gpa, NativeBackend{ .environ_map = environ_map }, name);
}

/// Stores or replaces an API key secret in the native OS keyring vault.
pub fn setApiKey(io: Io, gpa: Allocator, name: []const u8, value: []const u8, environ_map: ?*const std.process.Environ.Map) !void {
    try validateName(name);
    try validateValue(value);
    const lock = try LockGuard.acquireWrite(io, gpa, environ_map);
    defer lock.release(io);
    const entry: Entry = .{ .api_key = .{
        .value = value,
        .updated_at_ms = nowMs(io),
    } };
    return setEntryWith(io, gpa, NativeBackend{ .environ_map = environ_map }, name, entry);
}

/// Stores or replaces any `Entry` variant in the native OS keyring vault.
pub fn setEntry(io: Io, gpa: Allocator, name: []const u8, entry: Entry, environ_map: ?*const std.process.Environ.Map) !void {
    try validateName(name);
    try validateEntry(entry);
    const lock = try LockGuard.acquireWrite(io, gpa, environ_map);
    defer lock.release(io);
    return setEntryWith(io, gpa, NativeBackend{ .environ_map = environ_map }, name, entry);
}

/// Removes `name` from the native OS keyring vault. Returns `true` if removed,
/// or `false` if no such entry existed.
pub fn delete(io: Io, gpa: Allocator, name: []const u8, environ_map: ?*const std.process.Environ.Map) !bool {
    try validateName(name);
    const lock = try LockGuard.acquireWrite(io, gpa, environ_map);
    defer lock.release(io);
    return deleteWith(io, gpa, NativeBackend{ .environ_map = environ_map }, name);
}

/// Lists secret metadata (never values) sorted by name. Returned slices belong
/// to `arena`.
pub fn list(io: Io, gpa: Allocator, arena: Allocator, environ_map: ?*const std.process.Environ.Map) ![]const Summary {
    const lock = try LockGuard.acquireRead(io, gpa, environ_map);
    defer if (lock) |guard| guard.release(io);
    return listWith(io, gpa, arena, NativeBackend{ .environ_map = environ_map });
}

/// Reads a secret value from stdin. When stdin is a TTY, prompts on stderr
/// with echo disabled; when piped, reads until EOF. Strips trailing line
/// endings and validates the value. Caller owns the returned buffer and must
/// release it with `scrubAndFree`.
pub fn readSecretInput(io: Io, gpa: Allocator, stdin: Io.File, stderr: Io.File, prompt: []const u8) ![]u8 {
    if (try stdin.isTty(io)) {
        try stderr.writeStreamingAll(io, prompt);
        const orig = try std.posix.tcgetattr(stdin.handle);
        var no_echo = orig;
        no_echo.lflag.ECHO = false;
        try std.posix.tcsetattr(stdin.handle, .FLUSH, no_echo);
        defer {
            std.posix.tcsetattr(stdin.handle, .FLUSH, orig) catch {};
            stderr.writeStreamingAll(io, "\n") catch {};
        }
        return readSecretLine(io, gpa, stdin);
    }
    return readSecretPipe(io, gpa, stdin);
}

fn readSecretLine(io: Io, gpa: Allocator, file: Io.File) ![]u8 {
    var zeroing: ZeroingAllocator = .{ .child = gpa };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(zeroing.allocator());

    var read_buf: [256]u8 = undefined;
    defer scrub(&read_buf);
    var reader = file.readerStreaming(io, &read_buf);
    while (true) {
        const byte = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return reader.err orelse err,
        };
        if (byte == '\n') break;
        if (out.items.len >= max_secret_input_bytes) return error.StreamTooLong;
        try out.append(zeroing.allocator(), byte);
    }
    return finalizeSecretInput(gpa, out.items);
}

fn readSecretPipe(io: Io, gpa: Allocator, file: Io.File) ![]u8 {
    var zeroing: ZeroingAllocator = .{ .child = gpa };
    var read_buf: [4096]u8 = undefined;
    defer scrub(&read_buf);
    var reader = file.readerStreaming(io, &read_buf);
    const raw = reader.interface.allocRemaining(zeroing.allocator(), .limited(max_secret_input_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.StreamTooLong,
        else => return reader.err orelse err,
    };
    defer zeroing.allocator().free(raw);
    return finalizeSecretInput(gpa, raw);
}

fn finalizeSecretInput(gpa: Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
    try validateValue(trimmed);
    return gpa.dupe(u8, trimmed);
}

fn validateEntry(entry: Entry) error{ EmptySecretValue, InvalidSecretValue }!void {
    switch (entry) {
        .api_key => |k| try validateValue(k.value),
        .oauth => |o| {
            try validateValue(o.access_token);
            if (o.refresh_token) |refresh| try validateValue(refresh);
        },
    }
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}

/// Allocator wrapper that zeroes every freed or shrunk block before releasing
/// it back to the underlying allocator. Used for temporary vault decode arenas
/// and codec workspaces so decoded secrets never linger on the heap.
const ZeroingAllocator = struct {
    child: Allocator,

    fn allocator(self: *ZeroingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len < memory.len) scrub(memory[new_len..]);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        // Force alloc + copy + free so relocated memory is always zeroed.
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        scrub(memory);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn getWith(io: Io, gpa: Allocator, backend: anytype, name: []const u8) !?[]u8 {
    try validateName(name);
    const raw = try backend.read(io, gpa) orelse return null;
    defer scrubAndFree(gpa, raw);

    var zeroing: ZeroingAllocator = .{ .child = gpa };
    var scratch: std.heap.ArenaAllocator = .init(zeroing.allocator());
    defer scratch.deinit();
    const vault = try decodeVault(zeroing.allocator(), scratch.allocator(), raw);
    const entry = vault.secrets.get(name) orelse return null;
    const token = entry.tokenValue();
    try validateValue(token);
    return try gpa.dupe(u8, token);
}

fn setEntryWith(io: Io, gpa: Allocator, backend: anytype, name: []const u8, entry: Entry) !void {
    try validateName(name);
    try validateEntry(entry);

    var zeroing: ZeroingAllocator = .{ .child = gpa };
    const secure_gpa = zeroing.allocator();
    var scratch: std.heap.ArenaAllocator = .init(secure_gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const existing: Vault = if (try backend.read(io, gpa)) |raw| blk: {
        defer scrubAndFree(gpa, raw);
        break :blk try decodeVault(secure_gpa, arena, raw);
    } else .{};

    const MapEntry = codec.Map(Entry).Entry;
    var updated: std.ArrayList(MapEntry) = .empty;
    var replaced = false;
    for (existing.secrets.entries) |item| {
        if (std.mem.eql(u8, item.key, name)) {
            try updated.append(arena, .{ .key = name, .value = entry });
            replaced = true;
        } else {
            try updated.append(arena, item);
        }
    }
    if (!replaced) {
        if (updated.items.len >= codec.Map(Entry).max_entries) return error.VaultFull;
        try updated.append(arena, .{ .key = name, .value = entry });
    }
    std.mem.sort(MapEntry, updated.items, {}, struct {
        fn lessThan(_: void, a: MapEntry, b: MapEntry) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lessThan);

    const blob = try encodeVault(secure_gpa, .{
        .version = current_version,
        .secrets = .{ .entries = updated.items },
    });
    defer secure_gpa.free(blob);
    try backend.write(io, gpa, blob);
}

fn deleteWith(io: Io, gpa: Allocator, backend: anytype, name: []const u8) !bool {
    try validateName(name);
    const raw = try backend.read(io, gpa) orelse return false;
    defer scrubAndFree(gpa, raw);

    var zeroing: ZeroingAllocator = .{ .child = gpa };
    const secure_gpa = zeroing.allocator();
    var scratch: std.heap.ArenaAllocator = .init(secure_gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const existing = try decodeVault(secure_gpa, arena, raw);
    const MapEntry = codec.Map(Entry).Entry;
    var remaining: std.ArrayList(MapEntry) = .empty;
    var removed = false;
    for (existing.secrets.entries) |item| {
        if (std.mem.eql(u8, item.key, name)) {
            removed = true;
            continue;
        }
        try remaining.append(arena, item);
    }
    if (!removed) return false;
    if (remaining.items.len == 0) {
        try backend.clear(io, gpa);
        return true;
    }
    std.mem.sort(MapEntry, remaining.items, {}, struct {
        fn lessThan(_: void, a: MapEntry, b: MapEntry) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lessThan);
    const blob = try encodeVault(secure_gpa, .{
        .version = current_version,
        .secrets = .{ .entries = remaining.items },
    });
    defer secure_gpa.free(blob);
    try backend.write(io, gpa, blob);
    return true;
}

fn listWith(io: Io, gpa: Allocator, arena: Allocator, backend: anytype) ![]const Summary {
    const raw = try backend.read(io, gpa) orelse return &.{};
    defer scrubAndFree(gpa, raw);

    var zeroing: ZeroingAllocator = .{ .child = gpa };
    const secure_gpa = zeroing.allocator();
    var scratch: std.heap.ArenaAllocator = .init(secure_gpa);
    defer scratch.deinit();

    const vault = try decodeVault(secure_gpa, scratch.allocator(), raw);
    const summaries = try arena.alloc(Summary, vault.secrets.entries.len);
    for (vault.secrets.entries, summaries) |item, *out| {
        out.* = .{
            .name = try arena.dupe(u8, item.key),
            .kind = std.meta.activeTag(item.value),
            .updated_at_ms = item.value.updatedAtMs(),
            .expires_at_ms = item.value.expiresAtMs(),
        };
    }
    std.mem.sort(Summary, summaries, {}, struct {
        fn lessThan(_: void, a: Summary, b: Summary) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return summaries;
}

fn encodeVault(gpa: Allocator, vault: Vault) ![]u8 {
    var json_out: Io.Writer.Allocating = .init(gpa);
    defer {
        scrub(json_out.writer.buffer);
        json_out.deinit();
    }
    try Codec(Vault).encode(&json_out.writer, vault);
    const json_bytes = json_out.written();
    const b64_len = std.base64.standard.Encoder.calcSize(json_bytes.len);
    const b64 = try gpa.alloc(u8, b64_len);
    _ = std.base64.standard.Encoder.encode(b64, json_bytes);
    return b64;
}

fn decodeVault(gpa: Allocator, arena: Allocator, raw_b64: []const u8) !Vault {
    const trimmed = std.mem.trim(u8, raw_b64, &std.ascii.whitespace);
    if (trimmed.len == 0) return error.InvalidVault;
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(trimmed) catch return error.InvalidVault;
    const json_bytes = try gpa.alloc(u8, decoded_len);
    defer scrubAndFree(gpa, json_bytes);
    std.base64.standard.Decoder.decode(json_bytes, trimmed) catch return error.InvalidVault;

    const Workspace = Codec(Vault).Workspace;
    var ws: Workspace = if (@hasDecl(Workspace, "init")) .init(gpa) else .{};
    defer ws.deinit();
    const vault = Codec(Vault).decodeWithWorkspace(arena, &ws, json_bytes, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidVault,
    };
    if (vault.version != current_version) return error.UnsupportedVaultVersion;
    return vault;
}

/// Advisory lock around `~/.agent/secret.lock` for vault read-modify-write.
const LockGuard = struct {
    dir: Io.Dir,
    file: Io.File,

    fn agentDir(gpa: Allocator, environ_map: ?*const std.process.Environ.Map) !?[]u8 {
        const map = environ_map orelse return null;
        const home = map.get("HOME") orelse return null;
        if (home.len == 0) return null;
        return try std.fs.path.join(gpa, &.{ home, ".agent" });
    }

    fn acquireWrite(io: Io, gpa: Allocator, environ_map: ?*const std.process.Environ.Map) !LockGuard {
        const path = try agentDir(gpa, environ_map) orelse return error.MissingHome;
        defer gpa.free(path);
        const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = private_dir });
        errdefer dir.close(io);
        const file = try dir.createFile(io, "secret.lock", .{
            .read = true,
            .truncate = false,
            .permissions = private_file,
        });
        errdefer file.close(io);
        try file.lock(io, .exclusive);
        return .{ .dir = dir, .file = file };
    }

    /// Does not create `~/.agent` or `secret.lock` if absent.
    fn acquireRead(io: Io, gpa: Allocator, environ_map: ?*const std.process.Environ.Map) !?LockGuard {
        const path = try agentDir(gpa, environ_map) orelse return null;
        defer gpa.free(path);
        const dir = Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return err,
        };
        errdefer dir.close(io);
        const file = dir.openFile(io, "secret.lock", .{ .mode = .read_only, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                dir.close(io);
                return null;
            },
            else => return err,
        };
        errdefer file.close(io);
        try file.lock(io, .shared);
        return .{ .dir = dir, .file = file };
    }

    fn release(self: LockGuard, io: Io) void {
        self.file.unlock(io);
        self.file.close(io);
        self.dir.close(io);
    }
};

const NativeBackend = switch (builtin.os.tag) {
    .macos => MacosBackend,
    .linux => LinuxBackend,
    else => UnsupportedBackend,
};

const UnsupportedBackend = struct {
    environ_map: ?*const std.process.Environ.Map = null,

    fn read(_: UnsupportedBackend, _: Io, _: Allocator) !?[]u8 {
        return error.KeyringUnavailable;
    }

    fn write(_: UnsupportedBackend, _: Io, _: Allocator, _: []const u8) !void {
        return error.KeyringUnavailable;
    }

    fn clear(_: UnsupportedBackend, _: Io, _: Allocator) !void {
        return error.KeyringUnavailable;
    }
};

const MacosBackend = struct {
    environ_map: ?*const std.process.Environ.Map = null,

    const err_sec_item_not_found = 44;
    const err_sec_interaction_not_allowed = 36;

    fn read(self: MacosBackend, io: Io, gpa: Allocator) !?[]u8 {
        const res = runSubprocess(io, gpa, &.{
            "/usr/bin/security", "find-generic-password", "-s", service, "-a", account, "-w",
        }, null, self.environ_map, true) catch |err| switch (err) {
            error.FileNotFound => return error.KeyringUnavailable,
            else => return err,
        };
        defer gpa.free(res.stderr);
        switch (res.term) {
            .exited => |code| switch (code) {
                0 => return res.stdout,
                err_sec_item_not_found => {
                    scrubAndFree(gpa, res.stdout);
                    return null;
                },
                err_sec_interaction_not_allowed => {
                    scrubAndFree(gpa, res.stdout);
                    return error.KeyringUnavailable;
                },
                else => {
                    scrubAndFree(gpa, res.stdout);
                    return classifyMacosError(res.stderr);
                },
            },
            else => {
                scrubAndFree(gpa, res.stdout);
                return error.KeyringFailed;
            },
        }
    }

    fn write(self: MacosBackend, io: Io, gpa: Allocator, blob: []const u8) !void {
        assertBase64Ascii(blob);
        const cmd = try std.fmt.allocPrint(gpa, "add-generic-password -U -s {s} -a {s} -w {s}\n", .{ service, account, blob });
        defer scrubAndFree(gpa, cmd);

        const res = runSubprocess(io, gpa, &.{ "/usr/bin/security", "-i" }, cmd, self.environ_map, true) catch |err| switch (err) {
            error.FileNotFound => return error.KeyringUnavailable,
            else => return err,
        };
        defer scrubAndFree(gpa, res.stdout);
        defer gpa.free(res.stderr);

        // `security -i` can exit 0 even when an interactive subcommand fails,
        // so require both exit 0 and empty stderr.
        const err_text = std.mem.trim(u8, res.stderr, &std.ascii.whitespace);
        switch (res.term) {
            .exited => |code| if (code == 0 and err_text.len == 0) return,
            else => {},
        }
        return classifyMacosError(err_text);
    }

    fn clear(self: MacosBackend, io: Io, gpa: Allocator) !void {
        const res = runSubprocess(io, gpa, &.{
            "/usr/bin/security", "delete-generic-password", "-s", service, "-a", account,
        }, null, self.environ_map, false) catch |err| switch (err) {
            error.FileNotFound => return error.KeyringUnavailable,
            else => return err,
        };
        defer scrubAndFree(gpa, res.stdout);
        defer gpa.free(res.stderr);
        switch (res.term) {
            .exited => |code| switch (code) {
                0, err_sec_item_not_found => return,
                err_sec_interaction_not_allowed => return error.KeyringUnavailable,
                else => return classifyMacosError(res.stderr),
            },
            else => return error.KeyringFailed,
        }
    }
};

fn classifyMacosError(stderr: []const u8) error{ KeyringUnavailable, KeyringFailed } {
    if (containsIgnoreCase(stderr, "interaction is not allowed") or
        containsIgnoreCase(stderr, "keychain cannot be accessed") or
        containsIgnoreCase(stderr, "no keychain"))
    {
        return error.KeyringUnavailable;
    }
    return error.KeyringFailed;
}

const LinuxBackend = struct {
    environ_map: ?*const std.process.Environ.Map = null,

    fn read(self: LinuxBackend, io: Io, gpa: Allocator) !?[]u8 {
        const res = runSubprocess(io, gpa, &.{
            "secret-tool", "lookup", "service", service, "account", account,
        }, null, self.environ_map, true) catch |err| switch (err) {
            error.FileNotFound => return error.KeyringUnavailable,
            else => return err,
        };
        defer gpa.free(res.stderr);
        const err_text = std.mem.trim(u8, res.stderr, &std.ascii.whitespace);
        switch (res.term) {
            .exited => |code| switch (code) {
                0 => return res.stdout,
                1 => {
                    scrubAndFree(gpa, res.stdout);
                    if (err_text.len == 0) return null;
                    return classifyLinuxError(err_text);
                },
                else => {
                    scrubAndFree(gpa, res.stdout);
                    return classifyLinuxError(err_text);
                },
            },
            else => {
                scrubAndFree(gpa, res.stdout);
                return error.KeyringFailed;
            },
        }
    }

    fn write(self: LinuxBackend, io: Io, gpa: Allocator, blob: []const u8) !void {
        assertBase64Ascii(blob);
        const res = runSubprocess(io, gpa, &.{
            "secret-tool", "store", "--label=" ++ service, "service", service, "account", account,
        }, blob, self.environ_map, false) catch |err| switch (err) {
            error.FileNotFound => return error.KeyringUnavailable,
            else => return err,
        };
        defer scrubAndFree(gpa, res.stdout);
        defer gpa.free(res.stderr);
        switch (res.term) {
            .exited => |code| if (code == 0) return,
            else => {},
        }
        return classifyLinuxError(res.stderr);
    }

    fn clear(self: LinuxBackend, io: Io, gpa: Allocator) !void {
        const res = runSubprocess(io, gpa, &.{
            "secret-tool", "clear", "service", service, "account", account,
        }, null, self.environ_map, false) catch |err| switch (err) {
            error.FileNotFound => return error.KeyringUnavailable,
            else => return err,
        };
        defer scrubAndFree(gpa, res.stdout);
        defer gpa.free(res.stderr);
        switch (res.term) {
            .exited => |code| if (code == 0) return,
            else => {},
        }
        return classifyLinuxError(res.stderr);
    }
};

fn classifyLinuxError(stderr: []const u8) error{ KeyringUnavailable, KeyringFailed } {
    if (containsIgnoreCase(stderr, "d-bus") or
        containsIgnoreCase(stderr, "dbus") or
        containsIgnoreCase(stderr, "org.freedesktop.secrets") or
        containsIgnoreCase(stderr, "cannot autolaunch") or
        containsIgnoreCase(stderr, "couldn't connect") or
        containsIgnoreCase(stderr, "no such interface") or
        containsIgnoreCase(stderr, "serviceunknown") or
        containsIgnoreCase(stderr, "keyring"))
    {
        return error.KeyringUnavailable;
    }
    return error.KeyringFailed;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn assertBase64Ascii(blob: []const u8) void {
    for (blob) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '+' or c == '/' or c == '=';
        if (!ok) @panic("encoded vault blob contains non-base64 byte");
    }
}

const SubprocessResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

fn writeStdin(io: Io, file: Io.File, bytes: []const u8, result: *Io.File.Writer.Error!void) void {
    defer file.close(io);
    result.* = file.writeStreamingAll(io, bytes) catch |err| switch (err) {
        error.BrokenPipe => {},
        else => err,
    };
}

fn runSubprocess(
    io: Io,
    gpa: Allocator,
    argv: []const []const u8,
    stdin_bytes: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
    scrub_stdout: bool,
) !SubprocessResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = environ_map,
        .stdin = if (stdin_bytes != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer if (child.id != null) child.kill(io);

    var zeroing: ZeroingAllocator = .{ .child = gpa };
    const pipe_gpa = if (scrub_stdout) zeroing.allocator() else gpa;

    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: Io.File.MultiReader = undefined;
    pipes.init(pipe_gpa, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();

    var writes: Io.Group = .init;
    var write_result: Io.File.Writer.Error!void = {};
    if (stdin_bytes) |bytes| {
        try writes.concurrent(io, writeStdin, .{ io, child.stdin.?, bytes, &write_result });
        child.stdin = null;
    }
    defer if (stdin_bytes != null) writes.cancel(io);

    const out = pipes.reader(0);
    const err = pipes.reader(1);
    while (pipes.fill(4096, .none)) |_| {
        if (out.bufferedLen() > max_vault_bytes) return error.InvalidVault;
        if (err.bufferedLen() > max_stderr_bytes) return error.KeyringFailed;
    } else |fill_err| switch (fill_err) {
        error.EndOfStream => {},
        else => return fill_err,
    }
    try pipes.checkAnyError();

    const stdout = try gpa.dupe(u8, out.buffered());
    errdefer scrubAndFree(gpa, stdout);
    const stderr = try gpa.dupe(u8, err.buffered());
    errdefer gpa.free(stderr);

    const term = try child.wait(io);
    if (stdin_bytes != null) {
        writes.cancel(io);
        write_result catch |write_err| switch (write_err) {
            error.Canceled => {},
            else => return write_err,
        };
    }
    return .{ .term = term, .stdout = stdout, .stderr = stderr };
}

const testing = std.testing;

const MemoryBackend = struct {
    blob: ?[]u8 = null,
    clears: usize = 0,
    writes: usize = 0,

    fn deinit(self: *MemoryBackend, gpa: Allocator) void {
        if (self.blob) |b| scrubAndFree(gpa, b);
        self.blob = null;
    }

    fn read(self: *const MemoryBackend, _: Io, gpa: Allocator) !?[]u8 {
        const b = self.blob orelse return null;
        return try gpa.dupe(u8, b);
    }

    fn write(self: *MemoryBackend, _: Io, gpa: Allocator, blob: []const u8) !void {
        const copy = try gpa.dupe(u8, blob);
        if (self.blob) |old| scrubAndFree(gpa, old);
        self.blob = copy;
        self.writes += 1;
    }

    fn clear(self: *MemoryBackend, _: Io, gpa: Allocator) !void {
        if (self.blob) |old| scrubAndFree(gpa, old);
        self.blob = null;
        self.clears += 1;
    }
};

test "secret validates names and values" {
    const max_name: [max_name_len]u8 = @splat('a');
    const too_long: [max_name_len + 1]u8 = @splat('a');
    for ([_][]const u8{ "diffusion", "my_router-1.prod", "A", &max_name }) |good| {
        try validateName(good);
    }
    for ([_][]const u8{ "", &too_long, "bad name", "bad/name", "bad:name", "bad\n", "bad\x00" }) |bad| {
        try testing.expectError(error.InvalidSecretName, validateName(bad));
    }

    try validateValue("sk-live-123");
    for ([_][]const u8{ "", " ", " \t\r\n" }) |empty| {
        try testing.expectError(error.EmptySecretValue, validateValue(empty));
    }
    for ([_][]const u8{ "a\nb", "a\rb", "a\tb", "a\x00b", "a\x1fb", "a\x7fb" }) |ctrl| {
        try testing.expectError(error.InvalidSecretValue, validateValue(ctrl));
    }
}

test "secret vault CRUD, sorting, OAuth entries, and clear on last delete" {
    const io = testing.io;
    const gpa = testing.allocator;
    var backend: MemoryBackend = .{};
    defer backend.deinit(gpa);

    try testing.expectEqual(@as(?[]u8, null), try getWith(io, gpa, &backend, "diffusion"));
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try testing.expectEqual(0, (try listWith(io, gpa, arena_state.allocator(), &backend)).len);
    try testing.expect(!try deleteWith(io, gpa, &backend, "diffusion"));

    try setEntryWith(io, gpa, &backend, "zeta", .{ .api_key = .{ .value = "key-zeta", .updated_at_ms = 100 } });
    try setEntryWith(io, gpa, &backend, "alpha", .{ .oauth = .{
        .access_token = "tok-alpha",
        .refresh_token = "ref-alpha",
        .expires_at_ms = 9999,
        .updated_at_ms = 200,
    } });

    // Stored payload is single-line base64, never plaintext.
    try testing.expect(std.mem.find(u8, backend.blob.?, "key-zeta") == null);
    try testing.expect(std.mem.findScalar(u8, backend.blob.?, '\n') == null);

    const z = (try getWith(io, gpa, &backend, "zeta")).?;
    defer scrubAndFree(gpa, z);
    try testing.expectEqualStrings("key-zeta", z);

    const a = (try getWith(io, gpa, &backend, "alpha")).?;
    defer scrubAndFree(gpa, a);
    try testing.expectEqualStrings("tok-alpha", a);

    // Updating in place replaces the value.
    try setEntryWith(io, gpa, &backend, "zeta", .{ .api_key = .{ .value = "key-zeta-v2", .updated_at_ms = 300 } });
    const z2 = (try getWith(io, gpa, &backend, "zeta")).?;
    defer scrubAndFree(gpa, z2);
    try testing.expectEqualStrings("key-zeta-v2", z2);

    // List returns sorted metadata only.
    const summaries = try listWith(io, gpa, arena_state.allocator(), &backend);
    try testing.expectEqual(2, summaries.len);
    try testing.expectEqualStrings("alpha", summaries[0].name);
    try testing.expectEqual(std.meta.Tag(Entry).oauth, summaries[0].kind);
    try testing.expectEqual(@as(?i64, 9999), summaries[0].expires_at_ms);
    try testing.expectEqual(@as(?i64, 200), summaries[0].updated_at_ms);
    try testing.expectEqualStrings("zeta", summaries[1].name);
    try testing.expectEqual(std.meta.Tag(Entry).api_key, summaries[1].kind);
    try testing.expectEqual(@as(?i64, null), summaries[1].expires_at_ms);
    try testing.expectEqual(@as(?i64, 300), summaries[1].updated_at_ms);

    // Delete first entry keeps the second; delete last clears keyring item.
    try testing.expect(try deleteWith(io, gpa, &backend, "alpha"));
    try testing.expectEqual(@as(usize, 0), backend.clears);
    try testing.expectEqual(@as(?[]u8, null), try getWith(io, gpa, &backend, "alpha"));
    try testing.expect(!try deleteWith(io, gpa, &backend, "alpha"));

    try testing.expect(try deleteWith(io, gpa, &backend, "zeta"));
    try testing.expectEqual(@as(usize, 1), backend.clears);
    try testing.expectEqual(@as(?[]u8, null), backend.blob);
}

test "secret vault rejects corrupted base64, invalid JSON, and unsupported versions" {
    const io = testing.io;
    const gpa = testing.allocator;
    var backend: MemoryBackend = .{};
    defer backend.deinit(gpa);

    backend.blob = try gpa.dupe(u8, "%%%not-base64%%%");
    try testing.expectError(error.InvalidVault, getWith(io, gpa, &backend, "diffusion"));

    const bad_json = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize("not json".len));
    _ = std.base64.standard.Encoder.encode(bad_json, "not json");
    scrubAndFree(gpa, backend.blob.?);
    backend.blob = bad_json;
    try testing.expectError(error.InvalidVault, getWith(io, gpa, &backend, "diffusion"));

    const v2_json = "{\"version\":2,\"secrets\":{}}";
    const v2_b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(v2_json.len));
    _ = std.base64.standard.Encoder.encode(v2_b64, v2_json);
    scrubAndFree(gpa, backend.blob.?);
    backend.blob = v2_b64;
    try testing.expectError(error.UnsupportedVaultVersion, getWith(io, gpa, &backend, "diffusion"));
}

test "secret lock creates 0600 file in 0700 dir on write and skips creation on read" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", home);

    // Read lock does not create ~/.agent.
    try testing.expectEqual(@as(?LockGuard, null), try LockGuard.acquireRead(io, gpa, &env));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".agent", .{}));

    // Write lock creates ~/.agent (0700) and secret.lock (0600).
    const write_lock = try LockGuard.acquireWrite(io, gpa, &env);
    write_lock.release(io);

    const dir_stat = try tmp.dir.statFile(io, ".agent", .{});
    try testing.expectEqual(@as(u32, 0o700), dir_stat.permissions.toMode() & 0o777);
    const file_stat = try tmp.dir.statFile(io, ".agent/secret.lock", .{});
    try testing.expectEqual(@as(u32, 0o600), file_stat.permissions.toMode() & 0o777);

    // Now read lock acquires the existing lock cleanly.
    const read_lock = (try LockGuard.acquireRead(io, gpa, &env)).?;
    read_lock.release(io);
}

test "secret input strips trailing newlines and rejects control characters" {
    const gpa = testing.allocator;
    const clean = try finalizeSecretInput(gpa, "sk-test-token\r\n");
    defer scrubAndFree(gpa, clean);
    try testing.expectEqualStrings("sk-test-token", clean);

    try testing.expectError(error.EmptySecretValue, finalizeSecretInput(gpa, "\n"));
    try testing.expectError(error.InvalidSecretValue, finalizeSecretInput(gpa, "line1\nline2\n"));
}

test "backend error classification maps unavailable keyrings cleanly" {
    try testing.expectEqual(error.KeyringUnavailable, classifyLinuxError("secret-tool: Cannot autolaunch D-Bus without X11 $DISPLAY"));
    try testing.expectEqual(error.KeyringUnavailable, classifyLinuxError("GDBus.Error:org.freedesktop.DBus.Error.ServiceUnknown: The name org.freedesktop.secrets was not provided"));
    try testing.expectEqual(error.KeyringFailed, classifyLinuxError("unexpected failure"));

    try testing.expectEqual(error.KeyringUnavailable, classifyMacosError("security: SecKeychainItemCreateFromContent: User interaction is not allowed."));
    try testing.expectEqual(error.KeyringFailed, classifyMacosError("security: some other error"));
}

test "linux backend reports KeyringUnavailable when D-Bus is absent" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const backend: LinuxBackend = .{ .environ_map = &env };
    try testing.expectError(error.KeyringUnavailable, backend.read(io, gpa));
}
