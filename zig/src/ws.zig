//! Discovery and WebSocket transport for the shared Codex app-server daemon.
const std = @import("std");
const process = @import("process.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Deadline = Io.Clock.Timestamp;
const Cancel = process.Cancel;
const posix = std.posix;

const swarm_env_keys = .{ "AGENT_BOARD", "AGENT_BOARD_DIR", "AGENT_PEER", "AGENT_SESSION_ID" };
const daemon_poll_interval: Io.Duration = .fromMilliseconds(10);

pub const DaemonStatus = struct { socket_path: []const u8, running: bool };

/// The caller owns the returned map.
pub fn cleanDaemonEnv(gpa: Allocator, environ_map: *const Environ.Map) !Environ.Map {
    var result = try environ_map.clone(gpa);
    stripSwarmEnv(&result);
    return result;
}

fn stripSwarmEnv(env: *Environ.Map) void {
    inline for (swarm_env_keys) |key| _ = env.orderedRemove(key);
}

fn inheritedDaemonEnv(io: Io, gpa: Allocator) !Environ.Map {
    // std.Io allows inheriting the process environment but does not expose its
    // entries for filtering. The no-libc Linux build reads the process block.
    var env = if (posix.system == std.c) env: {
        const entries: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
        const inherited: Environ = .{ .block = .{ .slice = std.mem.span(entries) } };
        break :env try inherited.createMap(gpa);
    } else env: {
        const file = try Io.Dir.openFileAbsolute(io, "/proc/self/environ", .{});
        defer file.close(io);
        var reader = file.readerStreaming(io, &.{});
        const raw = reader.interface.allocRemaining(gpa, .unlimited) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            else => |e| return e,
        };
        defer gpa.free(raw);
        var result: Environ.Map = .init(gpa);
        errdefer result.deinit();
        var entries = std.mem.splitScalar(u8, raw, 0);
        while (entries.next()) |entry| {
            if (std.mem.cutScalar(u8, entry, '=')) |pair| try result.put(pair[0], pair[1]);
        }
        break :env result;
    };
    stripSwarmEnv(&env);
    return env;
}

/// The returned socket path is owned by arena.
pub fn parseDaemonVersion(arena: Allocator, stdout: []const u8, stderr: []const u8, exited_ok: bool) !DaemonStatus {
    if (exited_ok) {
        const Version = struct { status: []const u8, socketPath: []const u8 };
        const version = try std.json.parseFromSliceLeaky(Version, arena, stdout, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (version.socketPath.len == 0) return error.DaemonVersionFailed;
        return .{
            .socket_path = version.socketPath,
            .running = std.mem.eql(u8, version.status, "running") or
                std.mem.eql(u8, version.status, "alreadyRunning"),
        };
    }

    const message = try std.mem.replaceOwned(u8, arena, stderr, "\r\n", "\n");
    const first, const cause = std.mem.cutScalar(u8, trimWhitespace(message), '\n') orelse
        return error.DaemonVersionFailed;
    const socket = std.mem.cutPrefix(u8, first, "Error: failed to connect to ") orelse
        return error.DaemonVersionFailed;
    if (!std.fs.path.isAbsolute(socket) or
        !std.mem.eql(u8, trimWhitespace(cause), "Caused by:\n    No such file or directory (os error 2)"))
        return error.DaemonVersionFailed;
    return .{ .socket_path = socket, .running = false };
}

fn trimWhitespace(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, &std.ascii.whitespace);
}

/// The lock stays on disk so all starters continue to contend on one inode.
pub fn startupLockPath(arena: Allocator, io: Io, socket_path: []const u8) ![]const u8 {
    const path = std.fs.path;
    const cwd = if (path.isAbsolute(socket_path)) "" else try std.process.currentPathAlloc(io, arena);
    const absolute = try path.resolveAlloc(arena, &.{ cwd, socket_path });
    const parent = path.dirname(absolute) orelse return error.InvalidSocketPath;
    const dir = try openStartupDir(io, parent);
    defer dir.close(io);
    var canonical: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &canonical);
    const basename = try std.fmt.allocPrint(arena, "{s}.gimbal-start.lock", .{path.basename(absolute)});
    return path.join(arena, &.{ canonical[0..len], basename });
}

fn openStartupDir(io: Io, path: []const u8) !Io.Dir {
    return Io.Dir.openDirAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            // Open follows symlinks, including when only an ancestor exists.
            const parent = std.fs.path.dirname(path) orelse return err;
            (try openStartupDir(io, parent)).close(io);
            Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |mkdir_err| switch (mkdir_err) {
                error.PathAlreadyExists => {},
                else => return mkdir_err,
            };
            return Io.Dir.openDirAbsolute(io, path, .{});
        },
        else => return err,
    };
}

/// Returns the socket path in arena. Cancellation only terminates the CLI
/// command being awaited. The shared daemon has its own lifetime.
pub fn discoverDaemon(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    environ_map: ?*const Environ.Map,
    start_daemon: bool,
    cancel: ?*const Cancel,
) ![]const u8 {
    try checkCancelled(cancel);
    var env = if (environ_map) |map| try cleanDaemonEnv(gpa, map) else try inheritedDaemonEnv(io, gpa);
    defer env.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const temporary = scratch.allocator();

    const status = try daemonVersion(io, temporary, &env, null, cancel);
    if (status.running) return arena.dupe(u8, status.socket_path);
    if (!start_daemon) return error.DaemonNotRunning;

    const selected_lock = try startupLockPath(arena, io, status.socket_path);
    const lock = try Io.Dir.createFileAbsolute(io, selected_lock, .{
        .permissions = .fromMode(0o600),
        .read = true,
        .truncate = false,
    });
    defer lock.close(io);
    while (true) {
        try checkCancelled(cancel);
        // Threaded's POSIX implementation uses flock(LOCK_EX | LOCK_NB).
        if (try lock.tryLock(io, .exclusive)) break;
        try io.sleep(daemon_poll_interval, .awake);
    }
    defer lock.unlock(io);

    var deadline: ?Deadline = null;
    while (true) {
        _ = scratch.reset(.free_all);
        const current = daemonVersion(io, temporary, &env, deadline, cancel) catch |err| switch (err) {
            error.Timeout => return error.DaemonStartTimeout,
            else => return err,
        };
        const current_lock = try startupLockPath(temporary, io, current.socket_path);
        if (!std.mem.eql(u8, current_lock, selected_lock)) return error.DaemonEndpointChanged;
        if (current.running) return arena.dupe(u8, current.socket_path);

        if (deadline) |end| {
            const remaining = end.durationFromNow(io).raw.nanoseconds;
            if (remaining <= 0) return error.DaemonStartTimeout;
            try checkCancelled(cancel);
            try io.sleep(.fromNanoseconds(@min(remaining, Io.Duration.fromMilliseconds(100).nanoseconds)), .awake);
        } else {
            _ = scratch.reset(.free_all);
            const result = try runDaemonCommand(io, temporary, &env, "start", null, cancel);
            if (!exitedOk(result.term)) return error.DaemonStartFailed;
            deadline = makeDeadline(io, .fromSeconds(10));
        }
    }
}

fn daemonVersion(io: Io, arena: Allocator, env: *const Environ.Map, deadline: ?Deadline, cancel: ?*const Cancel) !DaemonStatus {
    const result = try runDaemonCommand(io, arena, env, "version", deadline, cancel);
    return parseDaemonVersion(arena, result.stdout, result.stderr, exitedOk(result.term));
}

fn exitedOk(term: std.process.Child.Term) bool {
    return term == .exited and term.exited == 0;
}

fn runDaemonCommand(
    io: Io,
    arena: Allocator,
    env: *const Environ.Map,
    command: []const u8,
    deadline: ?Deadline,
    cancel: ?*const Cancel,
) !std.process.RunResult {
    try checkCancelled(cancel);
    try checkDeadline(io, deadline);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "codex", "app-server", "daemon", command },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer {
        if (child.id) |pid| Posix.killCommand(pid);
        child.kill(io);
    }

    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: Io.File.MultiReader = undefined;
    pipes.init(arena, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();
    while (true) {
        try checkCancelled(cancel);
        try checkDeadline(io, deadline);
        const end: ?Deadline = if (cancel != null) daemonPollDeadline(io, deadline) else deadline;
        pipes.fill(4096, if (end) |d| .{ .deadline = d } else .none) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => continue,
            else => return err,
        };
        try pipes.checkAnyError();
    }
    try pipes.checkAnyError();

    const term = while (true) {
        try checkCancelled(cancel);
        try checkDeadline(io, deadline);
        if (cancel == null and deadline == null) break try child.wait(io);
        if (try Posix.tryReap(io, &child)) |term| break term;
        try daemonPollDeadline(io, deadline).wait(io);
    };
    try checkCancelled(cancel);
    return .{
        .term = term,
        .stdout = try pipes.toOwnedSlice(0),
        .stderr = try pipes.toOwnedSlice(1),
    };
}

fn daemonPollDeadline(io: Io, deadline: ?Deadline) Deadline {
    const next: Deadline = .fromNow(io, .{ .clock = .awake, .raw = daemon_poll_interval });
    if (deadline) |end| if (end.compare(.lt, next)) return end;
    return next;
}

pub const max_message_bytes: usize = 64 * 1024 * 1024;
pub const shrink_threshold_bytes: usize = 256 * 1024;

/// RFC 6455's HTTP Upgrade challenge response.
pub fn computeAcceptKey(key: []const u8, out: *[28]u8) void {
    var hash: std.crypto.hash.Sha1 = .init(.{});
    hash.update(key);
    hash.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    _ = std.base64.standard.Encoder.encode(out, &hash.finalResult());
}

const max_header_bytes = 16 * 1024;
const receive_chunk_bytes = 8 * 1024;
const Opcode = enum(u4) { continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

/// Owns one stream and its receive buffer. Use from one caller at a time.
/// After an I/O or protocol error, deinit the client since the frame may be partial.
pub const WsClient = struct {
    stream: Io.net.Stream,
    gpa: Allocator,
    rx_buf: std.ArrayList(u8) = .empty,
    rx_pos: usize = 0,

    pub fn connect(io: Io, gpa: Allocator, socket_path: []const u8, timeout: ?Io.Duration, cancel: ?*const Cancel) !WsClient {
        try checkCancelled(cancel);
        const deadline = makeDeadline(io, timeout);
        const stream = try (try Io.net.UnixAddress.init(socket_path)).connect(io);
        var self: WsClient = .{ .stream = stream, .gpa = gpa };
        errdefer self.deinit(io);
        try self.upgrade(io, deadline, cancel);
        return self;
    }

    fn upgrade(self: *WsClient, io: Io, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        try Posix.setNonblocking(self.stream.socket.handle);

        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        var encoded: [std.base64.standard.Encoder.calcSize(16)]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&encoded, &nonce);
        var request_buf: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buf, "GET / HTTP/1.1\r\n" ++
            "Host: localhost\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n", .{key});
        try Posix.writeAll(self.stream.socket.handle, io, request, deadline, cancel);

        var headers: [max_header_bytes]u8 = undefined;
        try validateUpgrade(try self.readUpgrade(io, &headers, deadline, cancel), key);
    }

    pub fn deinit(self: *WsClient, io: Io) void {
        self.stream.close(io);
        self.rx_buf.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn bufferedLen(self: *const WsClient) usize {
        return self.rx_buf.items.len - self.rx_pos;
    }

    pub fn writeText(self: *WsClient, io: Io, payload: []const u8, timeout: ?Io.Duration, cancel: ?*const Cancel) !void {
        try self.writeFrame(io, .text, payload, makeDeadline(io, timeout), cancel);
    }

    pub fn writePong(self: *WsClient, io: Io, payload: []const u8, timeout: ?Io.Duration, cancel: ?*const Cancel) !void {
        try self.writeFrame(io, .pong, payload, makeDeadline(io, timeout), cancel);
    }

    pub fn writeClose(self: *WsClient, io: Io, code: u16, reason: []const u8, timeout: ?Io.Duration, cancel: ?*const Cancel) !void {
        if (reason.len > 123) return error.ControlPayloadTooLarge;
        var payload: [125]u8 = undefined;
        std.mem.writeInt(u16, payload[0..2], code, .big);
        @memcpy(payload[2..][0..reason.len], reason);
        try self.writeFrame(io, .close, payload[0 .. 2 + reason.len], makeDeadline(io, timeout), cancel);
    }

    /// Reuses out_list for one complete UTF-8 message. Returns false after
    /// handling a ping or pong outside a fragmented message so callers can
    /// re-poll steering or cancellation before waiting for the next frame.
    pub fn readText(self: *WsClient, io: Io, gpa: Allocator, out_list: *std.ArrayList(u8), timeout: ?Io.Duration, cancel: ?*const Cancel) !bool {
        if (out_list.capacity > shrink_threshold_bytes) {
            out_list.shrinkAndFree(gpa, 0);
        } else {
            out_list.clearRetainingCapacity();
        }

        const deadline = makeDeadline(io, timeout);
        var fragmented = false;
        while (true) {
            try checkCancelled(cancel);
            try checkDeadline(io, deadline);
            const frame = try self.readFrameHeader(io, deadline, cancel);
            switch (frame.opcode) {
                .text, .continuation, .binary => {
                    if ((frame.opcode == .continuation) != fragmented) return error.ProtocolError;
                    if (frame.opcode == .binary) return error.UnsupportedOpcode;
                    if (frame.len > max_message_bytes or out_list.items.len > max_message_bytes - frame.len)
                        return error.MessageTooLarge;
                    const payload = try out_list.addManyAsSlice(gpa, @intCast(frame.len));
                    try self.readExact(io, payload, deadline, cancel);
                    if (frame.fin) {
                        if (!std.unicode.utf8ValidateSlice(out_list.items)) return error.InvalidUtf8;
                        return true;
                    }
                    fragmented = true;
                },
                .ping, .pong, .close => {
                    if (frame.opcode == .close and frame.len == 1) return error.ProtocolError;
                    var control: [125]u8 = undefined;
                    const payload = control[0..@intCast(frame.len)];
                    try self.readExact(io, payload, deadline, cancel);
                    switch (frame.opcode) {
                        .ping => {
                            try self.writeFrame(io, .pong, payload, deadline, cancel);
                            if (!fragmented) return false;
                        },
                        .pong => if (!fragmented) return false,
                        .close => {
                            self.writeFrame(io, .close, payload, makeDeadline(io, .fromMilliseconds(100)), null) catch {};
                            return error.Closed;
                        },
                        else => unreachable,
                    }
                },
                else => return error.UnsupportedOpcode,
            }
        }
    }

    fn refill(self: *WsClient, io: Io, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        if (self.bufferedLen() != 0) return;

        try self.rx_buf.ensureTotalCapacity(self.gpa, receive_chunk_bytes);
        const bytes = self.rx_buf.allocatedSlice()[0..receive_chunk_bytes];
        const read_len = try Posix.read(self.stream.socket.handle, io, bytes, deadline, cancel);
        if (read_len == 0) return error.Closed;
        self.rx_buf.items.len = read_len;
        self.rx_pos = 0;
    }

    fn readUpgrade(self: *WsClient, io: Io, headers: *[max_header_bytes]u8, deadline: ?Deadline, cancel: ?*const Cancel) ![]const u8 {
        var len: usize = 0;
        while (len < headers.len) {
            try self.refill(io, deadline, cancel);
            const take = @min(self.bufferedLen(), headers.len - len);
            @memcpy(headers[len..][0..take], self.rx_buf.items[self.rx_pos..][0..take]);

            const scan_start = len -| 3;
            if (std.mem.find(u8, headers[scan_start .. len + take], "\r\n\r\n")) |index| {
                const end = scan_start + index;
                self.rx_pos += end + 4 - len;
                return headers[0..end];
            }
            self.rx_pos += take;
            len += take;
        }
        return error.UpgradeHeadersTooLarge;
    }

    fn readExact(self: *WsClient, io: Io, out: []u8, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        var remaining = out;
        while (remaining.len > 0) {
            try self.refill(io, deadline, cancel);
            const n = @min(self.bufferedLen(), remaining.len);
            @memcpy(remaining[0..n], self.rx_buf.items[self.rx_pos..][0..n]);
            self.rx_pos += n;
            remaining = remaining[n..];
        }
    }

    const FrameHeader = struct { opcode: Opcode, fin: bool, len: u64 };

    fn readFrameHeader(self: *WsClient, io: Io, deadline: ?Deadline, cancel: ?*const Cancel) !FrameHeader {
        var header: [2]u8 = undefined;
        try self.readExact(io, &header, deadline, cancel);
        if (header[0] & 0x70 != 0 or header[1] & 0x80 != 0) return error.ProtocolError;
        const fin = header[0] & 0x80 != 0;
        const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(header[0])));
        const small_len = header[1] & 0x7f;
        if (@backingInt(opcode) >= 8 and (!fin or small_len > 125)) return error.ProtocolError;

        const len: u64 = switch (small_len) {
            126 => long: {
                var bytes: [2]u8 = undefined;
                try self.readExact(io, &bytes, deadline, cancel);
                const value = std.mem.readInt(u16, &bytes, .big);
                if (value < 126) return error.ProtocolError;
                break :long value;
            },
            127 => long: {
                var bytes: [8]u8 = undefined;
                try self.readExact(io, &bytes, deadline, cancel);
                const value = std.mem.readInt(u64, &bytes, .big);
                if (value < 65536 or value >> 63 != 0) return error.ProtocolError;
                break :long value;
            },
            else => small_len,
        };
        return .{ .opcode = opcode, .fin = fin, .len = len };
    }

    fn writeFrame(self: *WsClient, io: Io, opcode: Opcode, payload: []const u8, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        if (@backingInt(opcode) >= 8 and payload.len > 125) return error.ControlPayloadTooLarge;
        if (payload.len > std.math.maxInt(u63)) return error.MessageTooLarge;
        const fd = self.stream.socket.handle;
        var mask: [4]u8 = undefined;
        io.random(&mask);
        var header: [14]u8 = undefined;
        try Posix.writeAll(fd, io, maskedHeader(&header, opcode, payload.len, mask), deadline, cancel);

        var chunk: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const n = @min(chunk.len, payload.len - offset);
            for (chunk[0..n], payload[offset..][0..n], offset..) |*dest, byte, i| {
                dest.* = byte ^ mask[i % mask.len];
            }
            try Posix.writeAll(fd, io, chunk[0..n], deadline, cancel);
            offset += n;
        }
    }
};

fn maskedHeader(header: *[14]u8, opcode: Opcode, len: usize, mask: [4]u8) []const u8 {
    header[0] = 0x80 | @as(u8, @backingInt(opcode));
    const mask_pos: usize = switch (len) {
        0...125 => small: {
            header[1] = 0x80 | @as(u8, @intCast(len));
            break :small 2;
        },
        126...65535 => medium: {
            header[1] = 0x80 | 126;
            std.mem.writeInt(u16, header[2..4], @intCast(len), .big);
            break :medium 4;
        },
        else => large: {
            header[1] = 0x80 | 127;
            std.mem.writeInt(u64, header[2..10], @intCast(len), .big);
            break :large 10;
        },
    };
    header[mask_pos..][0..4].* = mask;
    return header[0 .. mask_pos + mask.len];
}

fn validateUpgrade(headers: []const u8, key: []const u8) !void {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    const status = std.mem.cutPrefix(u8, lines.first(), "HTTP/1.1 ") orelse return error.InvalidUpgrade;
    if (!std.mem.eql(u8, status, "101") and !std.mem.startsWith(u8, status, "101 ")) return error.InvalidUpgrade;

    var expected: [28]u8 = undefined;
    computeAcceptKey(key, &expected);
    var upgrade = false;
    var connection = false;
    var accept = false;
    while (lines.next()) |line| {
        const name, const value = std.mem.cutScalar(u8, line, ':') orelse return error.InvalidUpgrade;
        if (std.ascii.eqlIgnoreCase(name, "Upgrade")) {
            upgrade = upgrade or hasToken(value, "websocket");
        } else if (std.ascii.eqlIgnoreCase(name, "Connection")) {
            connection = connection or hasToken(value, "upgrade");
        } else if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Accept")) {
            if (accept or !std.mem.eql(u8, std.mem.trim(u8, value, " \t"), &expected)) return error.InvalidUpgrade;
            accept = true;
        }
    }
    if (!upgrade or !connection or !accept) return error.InvalidUpgrade;
}

fn hasToken(value: []const u8, token: []const u8) bool {
    var values = std.mem.splitScalar(u8, value, ',');
    while (values.next()) |item| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, item, " \t"), token)) return true;
    }
    return false;
}

fn makeDeadline(io: Io, timeout: ?Io.Duration) ?Deadline {
    return if (timeout) |duration| .fromNow(io, .{ .clock = .awake, .raw = duration }) else null;
}

fn checkDeadline(io: Io, deadline: ?Deadline) !void {
    if (deadline) |end| if (end.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
}

fn checkCancelled(cancel: ?*const Cancel) !void {
    if (cancel) |handle| if (try handle.isTriggered()) return error.Cancelled;
}

/// Polled descriptor I/O with a deadline and cancellation. Package-internal,
/// also used by control.zig and claude.zig.
pub const Posix = struct {
    pub fn setNonblocking(fd: posix.fd_t) !void {
        const bits = try fcntl(fd, posix.F.GETFL, 0);
        var flags: posix.O = @bitCast(@as(u32, @intCast(bits)));
        flags.NONBLOCK = true;
        _ = try fcntl(fd, posix.F.SETFL, @as(u32, @bitCast(flags)));
    }

    fn fcntl(fd: posix.fd_t, command: i32, arg: u32) !usize {
        while (true) {
            const rc = posix.system.fcntl(fd, command, arg);
            switch (posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }

    fn killCommand(pid: posix.pid_t) void {
        while (posix.errno(posix.system.kill(pid, .KILL)) == .INTR) {}
    }

    fn tryReap(io: Io, child: *std.process.Child) !?std.process.Child.Term {
        var status: c_int = undefined;
        while (true) {
            const rc = posix.system.waitpid(child.id.?, &status, posix.W.NOHANG);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return null;
                    child.id = null;
                    child.stdout.?.close(io);
                    child.stderr.?.close(io);
                    child.stdout = null;
                    child.stderr = null;
                    return Io.Threaded.statusToTerm(@bitCast(status));
                },
                .INTR => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }

    pub fn waitReady(fd: posix.fd_t, io: Io, events: i16, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        var fds: [2]posix.pollfd = .{
            .{ .fd = fd, .events = events, .revents = 0 },
            .{ .fd = if (cancel) |handle| process.cancelFd(handle) else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        const monitored = fds[0..@as(usize, if (cancel == null) 1 else 2)];
        while (true) {
            try checkCancelled(cancel);
            const ms: i32 = if (deadline) |end| remainingMillis(end, io) else -1;
            const ready = try posix.poll(monitored, ms);
            if (fds[1].revents & posix.POLL.IN != 0) return error.Cancelled;
            try checkCancelled(cancel);
            try checkDeadline(io, deadline);
            if (ready == 0) continue;

            const revents = fds[0].revents;
            if (revents & posix.POLL.NVAL != 0) return error.InvalidSocket;
            if (revents & events != 0) return;
            // A final read can still deliver bytes or EOF after hangup.
            if (events == posix.POLL.IN and revents & posix.POLL.HUP != 0) return;
            if (revents & posix.POLL.ERR != 0) return error.SocketError;
            if (revents & posix.POLL.HUP != 0) return error.Closed;
        }
    }

    pub fn read(fd: posix.fd_t, io: Io, bytes: []u8, deadline: ?Deadline, cancel: ?*const Cancel) !usize {
        while (true) {
            try waitReady(fd, io, posix.POLL.IN, deadline, cancel);
            return posix.read(fd, bytes) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
        }
    }

    pub fn writeAll(fd: posix.fd_t, io: Io, bytes: []const u8, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        var remaining = bytes;
        while (remaining.len > 0) {
            try waitReady(fd, io, posix.POLL.OUT, deadline, cancel);
            const iovec: [1]posix.iovec_const = .{.{ .base = remaining.ptr, .len = remaining.len }};
            const message: posix.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iovec,
                .iovlen = iovec.len,
                .control = null,
                .controllen = 0,
                .flags = 0,
            };
            const rc = posix.system.sendmsg(fd, &message, posix.MSG.NOSIGNAL);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.Closed;
                    remaining = remaining[@intCast(rc)..];
                },
                .INTR, .AGAIN => continue,
                .PIPE, .CONNRESET, .NOTCONN => return error.Closed,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }

    fn remainingMillis(end: Deadline, io: Io) i32 {
        const ns = end.durationFromNow(io).raw.nanoseconds;
        if (ns <= 0) return 0;
        const ms = 1 + @divTrunc(ns - 1, std.time.ns_per_ms);
        return @intCast(@min(ms, std.math.maxInt(i32)));
    }
};

const testing = std.testing;
const test_timeout: Io.Duration = .fromSeconds(3);

test "RFC 6455 accept key and HTTP upgrade validation" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const expected = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    var accept: [28]u8 = undefined;
    computeAcceptKey(key, &accept);
    try testing.expectEqualStrings(expected, &accept);

    const headers = "Upgrade: WebSocket\r\nConnection: keep-alive, uPgRaDe\r\n";
    const accept_header = "sec-websocket-accept: " ++ expected;
    try validateUpgrade("HTTP/1.1 101 Switching Protocols\r\n" ++ headers ++ accept_header, key);
    try testing.expectError(error.InvalidUpgrade, validateUpgrade("HTTP/1.0 101\r\n" ++ headers ++ accept_header, key));
    try testing.expectError(error.InvalidUpgrade, validateUpgrade("HTTP/1.1 1010\r\n" ++ headers ++ accept_header, key));
    try testing.expectError(error.InvalidUpgrade, validateUpgrade("HTTP/1.1 101\r\n" ++ headers ++ accept_header ++ "x", key));
    try testing.expectError(error.InvalidUpgrade, validateUpgrade("HTTP/1.1 101\r\n" ++ headers ++ accept_header ++ "\r\n" ++ accept_header, key));
    try testing.expectError(error.InvalidUpgrade, validateUpgrade("HTTP/1.1 101\r\nUpgrade: websocket\r\nConnection: upgraded\r\n" ++ accept_header, key));
}

test "daemon version JSON and exact missing-socket stderr" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    inline for (.{ "running", "alreadyRunning", "stopped" }, .{ true, true, false }) |status, running| {
        const result = try parseDaemonVersion(arena, "{\"status\":\"" ++ status ++ "\",\"socketPath\":\"/tmp/server.sock\",\"extra\":true}", "", true);
        try testing.expectEqual(running, result.running);
        try testing.expectEqualStrings("/tmp/server.sock", result.socket_path);
    }
    try testing.expectError(error.DaemonVersionFailed, parseDaemonVersion(arena, "{\"status\":\"running\",\"socketPath\":\"\"}", "", true));
    const cause = "Caused by:\r\n    No such file or directory (os error 2)";
    const stopped = try parseDaemonVersion(arena, "", " \r\nError: failed to connect to /tmp/server.sock\r\n\r\n" ++ cause ++ "\r\n", false);
    try testing.expect(!stopped.running);
    try testing.expectEqualStrings("/tmp/server.sock", stopped.socket_path);
    try testing.expectError(error.DaemonVersionFailed, parseDaemonVersion(arena, "", "Error: failed to connect to relative.sock\r\n" ++ cause, false));
    try testing.expectError(error.DaemonVersionFailed, parseDaemonVersion(arena, "", "Error: failed to connect to /tmp/server.sock\r\n" ++ cause ++ "\r\nextra", false));
    try testing.expectError(error.DaemonVersionFailed, parseDaemonVersion(arena, "", "Error: failed to connect to /tmp/server.sock\nCaused by:\n    Permission denied (os error 13)", false));
}

test "cleanDaemonEnv strips swarm identity and preserves the caller map" {
    const gpa = testing.allocator;
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    inline for (swarm_env_keys) |key| try env.put(key, "peer-state");
    try env.put("CODEX_HOME", "/codex");
    try env.put("PATH", "/bin");
    var cleaned = try cleanDaemonEnv(gpa, &env);
    defer cleaned.deinit();
    try testing.expectEqual(@as(usize, 2), cleaned.count());
    try testing.expectEqualStrings("/codex", cleaned.get("CODEX_HOME").?);
    try testing.expectEqualStrings("/bin", cleaned.get("PATH").?);
    inline for (swarm_env_keys) |key| {
        try testing.expect(cleaned.get(key) == null);
        try testing.expectEqualStrings("peer-state", env.get(key).?);
    }
}

test "startupLockPath canonicalizes a symlinked parent and preserves the lock inode" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    try tmp.dir.createDir(io, "actual", .fromMode(0o700));
    try tmp.dir.symLink(io, "actual", "alias", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const alias = try std.fs.path.join(arena, &.{ base, "alias", "server.sock" });
    const expected = try std.fs.path.join(arena, &.{ base, "actual", "server.sock.gimbal-start.lock" });
    const lock_path = try startupLockPath(arena, io, alias);
    try testing.expectEqualStrings(expected, lock_path);
    const first = try Io.Dir.createFileAbsolute(io, lock_path, .{ .read = true, .permissions = .fromMode(0o600) });
    defer first.close(io);
    try testing.expect(try first.tryLock(io, .exclusive));
    defer first.unlock(io);

    const second_path = try startupLockPath(arena, io, alias);
    const second = try Io.Dir.openFileAbsolute(io, second_path, .{ .mode = .read_write });
    defer second.close(io);
    try testing.expect(!(try second.tryLock(io, .exclusive)));

    const missing = try std.fs.path.join(arena, &.{ base, "alias", "missing", "nested", "server.sock" });
    _ = try startupLockPath(arena, io, missing);
    const stat = try tmp.dir.statFile(io, "actual/missing/nested", .{});
    try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(stat.permissions.toMode())) & 0o777);
    try testing.expectEqualStrings("/server.sock.gimbal-start.lock", try startupLockPath(arena, io, "/server.sock"));
}

test "daemon discovery checks cancellation before spawning" {
    var cancel: Cancel = try .init();
    defer cancel.deinit();
    cancel.trigger();
    try testing.expectError(error.Cancelled, discoverDaemon(testing.io, testing.allocator, testing.allocator, null, true, &cancel));
}

fn testBufferedClient(bytes: []const u8) !WsClient {
    const gpa = testing.allocator;
    var self: WsClient = .{
        .gpa = gpa,
        .stream = .{ .socket = .{ .handle = -1, .address = .{ .ip4 = .loopback(0) } } },
    };
    try self.rx_buf.appendSlice(gpa, bytes);
    return self;
}

test "seven-, sixteen-, and sixty-four-bit frame lengths are encoded and decoded" {
    const io = testing.io;
    const gpa = testing.allocator;
    const mask = [4]u8{ 1, 2, 3, 4 };
    const lengths = [_]usize{ 0, 125, 126, 65535, 65536 };
    const size_bytes = [_][]const u8{ "\x80", "\xfd", "\xfe\x00\x7e", "\xfe\xff\xff", "\xff\x00\x00\x00\x00\x00\x01\x00\x00" };
    for (lengths, size_bytes) |len, encoded| {
        var header: [14]u8 = undefined;
        const wire = maskedHeader(&header, .text, len, mask);
        try testing.expectEqual(@as(u8, 0x81), wire[0]);
        try testing.expectEqualSlices(u8, encoded, wire[1..][0..encoded.len]);
        try testing.expectEqualSlices(u8, &mask, wire[wire.len - mask.len ..]);

        header[1] &= 0x7f;
        var client = try testBufferedClient(header[0 .. 1 + encoded.len]);
        defer client.rx_buf.deinit(gpa);
        const frame = try client.readFrameHeader(io, makeDeadline(io, test_timeout), null);
        try testing.expectEqual(@as(u64, len), frame.len);
        try testing.expect(frame.fin);
        try testing.expectEqual(Opcode.text, frame.opcode);
    }
}

test "fragmentation, coalescing, and UTF-8 across frame boundaries" {
    const io = testing.io;
    const gpa = testing.allocator;
    var client = try testBufferedClient("\x01\x02h\xc3\x00\x01\xa9\x80\x01!\x81\x03bye");
    defer client.rx_buf.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try testing.expect(try client.readText(io, gpa, &out, test_timeout, null));
    try testing.expectEqualStrings("hé!", out.items);
    try testing.expectEqual(@as(usize, 5), client.bufferedLen());
    try testing.expect(try client.readText(io, gpa, &out, test_timeout, null));
    try testing.expectEqualStrings("bye", out.items);
    try testing.expectEqual(@as(usize, 0), client.bufferedLen());
}

test "unfragmented ping and pong return false so callers can re-poll steering" {
    const io = testing.io;
    const gpa = testing.allocator;
    const streams = try testSocketPair();
    defer streams[1].close(io);
    var client: WsClient = .{ .stream = streams[0], .gpa = gpa };
    defer client.deinit(io);
    try Posix.setNonblocking(streams[0].socket.handle);
    try Posix.setNonblocking(streams[1].socket.handle);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const deadline = makeDeadline(io, test_timeout);
    try Posix.writeAll(streams[1].socket.handle, io, "\x89\x04ping\x8a\x04pong\x81\x02ok", deadline, null);
    try testing.expect(!(try client.readText(io, gpa, &out, test_timeout, null)));
    try TestPeer.expectMasked(streams[1].socket.handle, deadline, .pong, "ping");
    try testing.expect(!(try client.readText(io, gpa, &out, test_timeout, null)));
    try testing.expect(try client.readText(io, gpa, &out, test_timeout, null));
    try testing.expectEqualStrings("ok", out.items);
}

test "rejects invalid frame sequencing, flags, lengths, opcodes, and UTF-8" {
    const io = testing.io;
    const gpa = testing.allocator;
    const cases: []const struct { wire: []const u8, err: anyerror = error.ProtocolError } = &.{
        .{ .wire = "\x80\x00" },
        .{ .wire = "\x01\x00\x81\x00" },
        .{ .wire = "\x01\x00\x82\x00" },
        .{ .wire = "\x09\x00" },
        .{ .wire = "\x89\x7e" },
        .{ .wire = "\x88\x01x" },
        .{ .wire = "\x81\x80" },
        .{ .wire = "\xc1\x00" },
        .{ .wire = "\xa1\x00" },
        .{ .wire = "\x91\x00" },
        .{ .wire = "\x81\x7e\x00\x7d" },
        .{ .wire = "\x81\x7f\x00\x00\x00\x00\x00\x00\xff\xff" },
        .{ .wire = "\x81\x7f\x80\x00\x00\x00\x00\x00\x00\x00" },
        .{ .wire = "\x82\x00", .err = error.UnsupportedOpcode },
        .{ .wire = "\x83\x00", .err = error.UnsupportedOpcode },
        .{ .wire = "\x8b\x00", .err = error.UnsupportedOpcode },
        .{ .wire = "\x81\x01\xff", .err = error.InvalidUtf8 },
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (cases) |case| {
        var client = try testBufferedClient(case.wire);
        defer client.rx_buf.deinit(gpa);
        try testing.expectError(case.err, client.readText(io, gpa, &out, test_timeout, null));
    }
}

test "aggregate message limit is enforced before growth and large output buffers shrink" {
    const io = testing.io;
    const gpa = testing.allocator;
    var client = try testBufferedClient("\x01\x01x\x80\x7f\x00\x00\x00\x00\x04\x00\x00\x00");
    defer client.rx_buf.deinit(gpa);
    var out = try std.ArrayList(u8).initCapacity(gpa, shrink_threshold_bytes + 1);
    defer out.deinit(gpa);
    try testing.expectError(error.MessageTooLarge, client.readText(io, gpa, &out, test_timeout, null));
    try testing.expectEqualStrings("x", out.items);
    try testing.expect(out.capacity < shrink_threshold_bytes);
}

const TestPeer = struct {
    const request_key_header = "Sec-WebSocket-Key: ";

    fn serve(stream: Io.net.Stream) !void {
        const io = testing.io;
        const fd = stream.socket.handle;
        try Posix.setNonblocking(fd);
        const deadline = makeDeadline(io, test_timeout);
        var request: [1024]u8 = undefined;
        var n: usize = 0;
        while (std.mem.find(u8, request[0..n], "\r\n\r\n") == null) {
            if (n == request.len) return error.InvalidUpgrade;
            const got = try Posix.read(fd, io, request[n..], deadline, null);
            if (got == 0) return error.Closed;
            n += got;
        }
        const headers = request[0..n];
        try testing.expect(std.mem.startsWith(u8, headers, "GET / HTTP/1.1\r\n"));
        try testing.expect(std.mem.find(u8, headers, "\r\nHost: localhost\r\n") != null);
        try testing.expect(std.mem.find(u8, headers, "\r\nUpgrade: websocket\r\n") != null);
        try testing.expect(std.mem.find(u8, headers, "\r\nConnection: Upgrade\r\n") != null);
        try testing.expect(std.mem.find(u8, headers, "\r\nSec-WebSocket-Version: 13\r\n") != null);
        const key_pos = (std.mem.find(u8, headers, request_key_header) orelse return error.InvalidUpgrade) + request_key_header.len;
        const key = (std.mem.cut(u8, headers[key_pos..], "\r\n") orelse return error.InvalidUpgrade)[0];
        try testing.expectEqual(@as(usize, 16), try std.base64.standard.Decoder.calcSizeForSlice(key));
        var accept: [28]u8 = undefined;
        computeAcceptKey(key, &accept);

        var response_buf: [256]u8 = undefined;
        const response = try std.fmt.bufPrint(&response_buf, "HTTP/1.1 101 Switching Protocols\r\n" ++
            "uPGRADE: WebSocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n" ++
            "\x81\x05hello", .{&accept});
        try Posix.writeAll(fd, io, response, deadline, null);

        try expectMasked(fd, deadline, .text, &test_large_payload);
        try Posix.writeAll(fd, io, "\x01\x02he\x89\x01?\x8a\x01!\x80\x03llo\x81\x03one\x81\x03two", deadline, null);
        try expectMasked(fd, deadline, .pong, "?");
        try expectMasked(fd, deadline, .pong, "manual");
        try expectMasked(fd, deadline, .text, "send close");

        try Posix.writeAll(fd, io, "\x88\x05\x03\xe8bye", deadline, null);
        try expectMasked(fd, deadline, .close, "\x03\xe8bye");
    }

    fn expectMasked(fd: posix.fd_t, deadline: ?Deadline, opcode: Opcode, expected: []const u8) !void {
        var head: [2]u8 = undefined;
        try readExact(fd, deadline, &head);
        try testing.expectEqual(0x80 | @as(u8, @backingInt(opcode)), head[0]);
        try testing.expect(head[1] & 0x80 != 0);
        const len: u64 = switch (head[1] & 0x7f) {
            126 => medium: {
                var bytes: [2]u8 = undefined;
                try readExact(fd, deadline, &bytes);
                break :medium std.mem.readInt(u16, &bytes, .big);
            },
            127 => large: {
                var bytes: [8]u8 = undefined;
                try readExact(fd, deadline, &bytes);
                break :large std.mem.readInt(u64, &bytes, .big);
            },
            else => |len| len,
        };
        try testing.expectEqual(@as(u64, expected.len), len);
        var mask: [4]u8 = undefined;
        try readExact(fd, deadline, &mask);
        var bytes: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < expected.len) {
            const chunk = bytes[0..@min(bytes.len, expected.len - offset)];
            try readExact(fd, deadline, chunk);
            for (chunk, offset..) |*byte, i| byte.* ^= mask[i % mask.len];
            try testing.expectEqualSlices(u8, expected[offset..][0..chunk.len], chunk);
            offset += chunk.len;
        }
    }

    fn readExact(fd: posix.fd_t, deadline: ?Deadline, out: []u8) !void {
        var offset: usize = 0;
        while (offset < out.len) {
            const n = try Posix.read(fd, testing.io, out[offset..], deadline, null);
            if (n == 0) return error.Closed;
            offset += n;
        }
    }

    fn withListener(server: *Io.net.Server, result: *anyerror!void) void {
        const io = testing.io;
        result.* = run: {
            Posix.waitReady(server.socket.handle, io, posix.POLL.IN, makeDeadline(io, test_timeout), null) catch |err| break :run err;
            const stream = server.accept(io) catch |err| break :run err;
            defer stream.close(io);
            break :run serve(stream);
        };
    }

    fn withStream(stream: Io.net.Stream, result: *anyerror!void) void {
        defer stream.close(testing.io);
        result.* = serve(stream);
    }
};

const test_large_payload: [65536]u8 = @splat('q');

fn checkExchange(client: *WsClient) !void {
    const io = testing.io;
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try testing.expectEqual(@as(usize, 7), client.bufferedLen());
    try testing.expect(try client.readText(io, gpa, &out, test_timeout, null));
    try testing.expectEqualStrings("hello", out.items);

    var payload = test_large_payload;
    try client.writeText(io, &payload, test_timeout, null);
    try testing.expectEqualSlices(u8, &test_large_payload, &payload);

    for ([_][]const u8{ "hello", "one", "two" }) |expected| {
        try testing.expect(try client.readText(io, gpa, &out, test_timeout, null));
        try testing.expectEqualStrings(expected, out.items);
    }
    try testing.expectEqual(@as(usize, 0), client.bufferedLen());
    try testing.expectError(error.Timeout, client.readText(io, gpa, &out, .fromMilliseconds(10), null));

    var cancel: Cancel = try .init();
    defer cancel.deinit();
    {
        const trigger = try std.Thread.spawn(.{}, triggerTestCancel, .{&cancel});
        defer trigger.join();
        try testing.expectError(error.Cancelled, client.readText(io, gpa, &out, test_timeout, &cancel));
    }

    try testing.expectError(error.ControlPayloadTooLarge, client.writePong(io, &@as([126]u8, @splat(0)), test_timeout, null));
    try testing.expectError(error.ControlPayloadTooLarge, client.writeClose(io, 1000, &@as([124]u8, @splat(0)), test_timeout, null));
    try client.writePong(io, "manual", test_timeout, null);
    try client.writeText(io, "send close", test_timeout, null);
    try testing.expectError(error.Closed, client.readText(io, gpa, &out, test_timeout, null));
}

fn triggerTestCancel(cancel: *const Cancel) void {
    testing.io.sleep(.fromMilliseconds(20), .awake) catch unreachable;
    cancel.trigger();
}

fn testSocketPair() ![2]Io.net.Stream {
    var fds: [2]posix.fd_t = undefined;
    const rc = posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds);
    if (posix.errno(rc) != .SUCCESS) return posix.unexpectedErrno(posix.errno(rc));
    return .{
        .{ .socket = .{ .handle = fds[0], .address = .{ .ip4 = .loopback(0) } } },
        .{ .socket = .{ .handle = fds[1], .address = .{ .ip4 = .loopback(0) } } },
    };
}

test "WebSocket exchange over a connected Unix socket pair" {
    const io = testing.io;
    const streams = try testSocketPair();
    var result: anyerror!void = undefined;
    const thread = std.Thread.spawn(.{}, TestPeer.withStream, .{ streams[1], &result }) catch |err| {
        streams[0].close(io);
        streams[1].close(io);
        return err;
    };
    {
        defer thread.join();
        var client: WsClient = .{ .stream = streams[0], .gpa = testing.allocator };
        defer client.deinit(io);
        try client.upgrade(io, makeDeadline(io, test_timeout), null);
        try checkExchange(&client);
    }
    try result;
}

test "masked close and cancellation while a socket write is blocked" {
    const io = testing.io;
    const gpa = testing.allocator;
    const streams = try testSocketPair();
    defer streams[1].close(io);
    var client: WsClient = .{ .stream = streams[0], .gpa = gpa };
    defer client.deinit(io);
    try Posix.setNonblocking(streams[0].socket.handle);
    try Posix.setNonblocking(streams[1].socket.handle);
    try client.writeClose(io, 1000, "bye", test_timeout, null);
    try TestPeer.expectMasked(streams[1].socket.handle, makeDeadline(io, test_timeout), .close, "\x03\xe8bye");

    const payload = try gpa.alloc(u8, 2 * 1024 * 1024);
    defer gpa.free(payload);
    @memset(payload, 'x');
    var cancel: Cancel = try .init();
    defer cancel.deinit();
    const trigger = try std.Thread.spawn(.{}, triggerTestCancel, .{&cancel});
    defer trigger.join();
    try testing.expectError(error.Cancelled, client.writeText(io, payload, test_timeout, &cancel));
}

test "live pathname Unix socket loopback exercises WsClient.connect" {
    const io = testing.io;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    var path_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/ws-{s}.sock", .{&hex});
    const address = try Io.net.UnixAddress.init(path);
    var server = address.listen(io, .{}) catch |err| switch (err) {
        error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    defer Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer server.deinit(io);

    var result: anyerror!void = undefined;
    const thread = try std.Thread.spawn(.{}, TestPeer.withListener, .{ &server, &result });
    {
        defer thread.join();
        var client = try WsClient.connect(io, testing.allocator, path, test_timeout, null);
        defer client.deinit(io);
        try checkExchange(&client);
    }
    try result;
}
