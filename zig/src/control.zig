//! Steering and interrupting a turn while it runs.
//!
//! `Steering` hands one command at a time to the provider running a turn, which
//! answers it on its own thread. `Server` offers that to other processes over a
//! private Unix socket for as long as the turn lasts, and `send` is its client.
const std = @import("std");
const agent = @import("root.zig");
const process = @import("process.zig");
const ws = @import("ws.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = agent.codec.Codec;
const Deadline = Io.Clock.Timestamp;
const posix = std.posix;

pub const ControlAction = union(enum) {
    steer: struct { text: []const u8 },
    interrupt: struct {},
};

pub const ReceiptStatus = enum { steered, interrupted, idle, unsupported, uncertain };

/// What became of a command. `steered` means that the provider was handed the
/// text, and not that the model has read it.
pub const ControlReceipt = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    status: ReceiptStatus,
    detail: ?[]const u8 = null,
};

/// Saved as `control.json` in the session directory while a turn runs.
pub const ControlEndpoint = struct {
    socket_path: []const u8,
    transport: []const u8,
};

const idle_receipt: ControlReceipt = .{ .status = .idle, .detail = "Session is idle; use --resume ID or --board B --to NAME to start a turn." };
const unsupported_receipt: ControlReceipt = .{ .status = .unsupported, .detail = "Mid-turn steering and interrupts are not supported on this provider." };
const unreachable_receipt: ControlReceipt = .{ .status = .uncertain, .detail = "Session has a pending run but no reachable control socket." };

/// The commands for one turn. Keep it in place while anything can use it, and
/// close it as soon as the turn returns so that no caller is left waiting.
pub const Steering = struct {
    /// Held by a caller from posting its command until it has the receipt.
    turnstile: Io.Mutex = .init,
    /// Guards the fields below it.
    mutex: Io.Mutex = .init,
    slot: Slot = .empty,
    state: enum { open, closed, declined } = .open,
    detail: [max_detail]u8 = undefined,
    replied: Io.Event = .unset,
    wake: process.Wake,

    /// A longer detail is cut short.
    pub const max_detail = 512;

    const Slot = union(enum) {
        empty,
        /// The text belongs to the caller, who waits until there is a receipt.
        posted: ControlAction,
        claimed,
        /// The detail is in `detail`.
        receipt: ControlReceipt,
    };

    pub fn init() !Steering {
        return .{ .wake = try .init() };
    }

    pub fn deinit(self: *Steering) void {
        self.wake.deinit();
        self.* = undefined;
    }

    /// Hands a command to the running turn and waits for its receipt. Callers
    /// on several threads take turns. The receipt's detail is in `buffer`.
    pub fn request(self: *Steering, io: Io, action: ControlAction, buffer: *[max_detail]u8) Io.Cancelable!ControlReceipt {
        try self.turnstile.lock(io);
        defer self.turnstile.unlock(io);
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            switch (self.state) {
                .open => {},
                .closed => return idle_receipt,
                .declined => return unsupported_receipt,
            }
            self.replied.reset();
            self.slot = .{ .posted = action };
        }
        self.wake.trigger();
        self.replied.wait(io) catch |err| if (self.retract(io)) return err else {
            // The provider is using the text, and answers before it returns.
            self.replied.waitUncancelable(io);
        };

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var receipt = self.slot.receipt;
        self.slot = .empty;
        if (receipt.detail) |detail| {
            @memcpy(buffer[0..detail.len], detail);
            receipt.detail = buffer[0..detail.len];
        }
        return receipt;
    }

    fn retract(self: *Steering, io: Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.slot != .posted) return false;
        self.slot = .empty;
        return true;
    }

    /// For the provider: claims the waiting command, if there is one. Its text
    /// stays valid until `respond`, which has to follow.
    pub fn take(self: *Steering, io: Io) ?ControlAction {
        self.wake.drain();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.slot != .posted) return null;
        const action = self.slot.posted;
        self.slot = .claimed;
        return action;
    }

    /// For the provider: answers the claimed command. Copies the detail.
    pub fn respond(self: *Steering, io: Io, receipt: ControlReceipt) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(self.slot == .claimed);
        self.settle(io, receipt);
    }

    fn settle(self: *Steering, io: Io, receipt: ControlReceipt) void {
        var saved = receipt;
        if (receipt.detail) |detail| {
            const len = utf8Prefix(detail, max_detail);
            @memcpy(self.detail[0..len], detail[0..len]);
            saved.detail = self.detail[0..len];
        }
        self.slot = .{ .receipt = saved };
        self.replied.set(io);
    }

    /// Ends the turn's control. Whoever is waiting, or asks later, hears that
    /// the session is idle. Call this after the provider has returned.
    pub fn close(self: *Steering, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.state == .open) self.state = .closed;
        switch (self.slot) {
            .posted, .claimed => self.settle(io, if (self.state == .declined) unsupported_receipt else idle_receipt),
            .empty, .receipt => {},
        }
    }

    /// Refuses mid-turn control on providers that do not support steering or
    /// interrupts. Any waiting or subsequent caller receives `unsupported` at once.
    pub fn decline(self: *Steering, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.state == .open) self.state = .declined;
        switch (self.slot) {
            .posted, .claimed => self.settle(io, unsupported_receipt),
            .empty, .receipt => {},
        }
    }
};

/// Becomes readable when a command arrives. Only for the providers' own poll
/// loops, which follow up with `take`. Not exported by root.zig.
pub fn steeringFd(steering: *const Steering) posix.fd_t {
    return steering.wake.pollFd();
}

/// The length of the longest prefix within `max` that splits no character.
fn utf8Prefix(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var len = max;
    while (len > 0 and text[len] & 0xc0 == 0x80) len -= 1;
    return len;
}

const client_io_timeout: Io.Duration = .fromSeconds(5);
/// Covers the providers' 3s interrupt grace and 2s termination.
const send_timeout: Io.Duration = .fromSeconds(8);
/// sockaddr_un holds 104 bytes on macOS and 108 on Linux.
const max_socket_path = 100;
const endpoint_name = "control.json";

/// Takes commands from other processes while a turn runs.
pub const Server = struct {
    gpa: Allocator,
    session_dir: Io.Dir,
    steering: ?*Steering,
    cancel: ?*const agent.Cancel,
    socket_buf: [max_socket_path]u8,
    socket_len: usize,
    listener: Io.net.Server,
    stop: agent.Cancel,
    tasks: Io.Group = .init,

    pub const Options = struct {
        /// Where `control.json` goes.
        session_dir: []const u8,
        transport: []const u8,
        /// Null for a transport without mid-turn steering. Interrupts then
        /// trigger `cancel`.
        steering: ?*Steering = null,
        cancel: ?*const agent.Cancel = null,
        /// Supplies XDG_RUNTIME_DIR and TMPDIR. The socket goes in /tmp without them.
        environ_map: ?*const std.process.Environ.Map = null,
    };

    /// Deinit the server before `steering` and `cancel`.
    pub fn init(io: Io, gpa: Allocator, options: Options) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .session_dir = undefined,
            .steering = options.steering,
            .cancel = options.cancel,
            .socket_buf = undefined,
            .socket_len = 0,
            .listener = undefined,
            .stop = undefined,
        };
        self.session_dir = try Io.Dir.cwd().openDir(io, options.session_dir, .{});
        errdefer self.session_dir.close(io);
        self.stop = try .init();
        errdefer self.stop.deinit();
        try self.createSocketDir(io, options.environ_map);
        errdefer Io.Dir.deleteDirAbsolute(io, self.socketDir()) catch {};
        // The directory was private from the start, so nobody else can reach
        // the socket at any point.
        self.listener = try (try Io.net.UnixAddress.init(self.socketPath())).listen(io, .{});
        errdefer {
            self.listener.deinit(io);
            Io.Dir.deleteFileAbsolute(io, self.socketPath()) catch {};
        }
        try self.publish(io, options.transport);
        errdefer self.session_dir.deleteFile(io, endpoint_name) catch {};
        try self.tasks.concurrent(io, serve, .{ self, io });
        return self;
    }

    /// Waits for no client. Removes everything `init` put on disk.
    pub fn deinit(self: *Server, io: Io) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        self.stop.trigger();
        self.tasks.cancel(io);
        self.listener.deinit(io);
        self.session_dir.deleteFile(io, endpoint_name) catch {};
        Io.Dir.deleteFileAbsolute(io, self.socketPath()) catch {};
        Io.Dir.deleteDirAbsolute(io, self.socketDir()) catch {};
        self.session_dir.close(io);
        self.stop.deinit();
        self.gpa.destroy(self);
    }

    pub fn socketPath(self: *const Server) []const u8 {
        return self.socket_buf[0..self.socket_len];
    }

    fn socketDir(self: *const Server) []const u8 {
        return std.fs.path.dirname(self.socketPath()).?;
    }

    /// Uses the first base directory that works and leaves the path short
    /// enough for a socket address.
    fn createSocketDir(self: *Server, io: Io, environ_map: ?*const std.process.Environ.Map) !void {
        const env = environ_map;
        const bases = [_]?[]const u8{
            if (env) |map| map.get("XDG_RUNTIME_DIR") else null,
            if (env) |map| map.get("TMPDIR") else null,
            "/tmp",
        };
        for (bases, 1..) |candidate, n| {
            const base = std.mem.trimEnd(u8, candidate orelse continue, "/");
            if (!std.fs.path.isAbsolute(base)) continue;
            self.createSocketDirIn(io, base) catch |err| switch (err) {
                error.Canceled => return err,
                else => if (n == bases.len) return err else continue,
            };
            return;
        }
        unreachable; // The last base either works or returns its error.
    }

    fn createSocketDirIn(self: *Server, io: Io, base: []const u8) !void {
        while (true) {
            var nonce: [8]u8 = undefined;
            io.random(&nonce);
            const path = std.fmt.bufPrint(&self.socket_buf, "{s}/agent-ctl-{x}/s", .{ base, &nonce }) catch return error.NameTooLong;
            self.socket_len = path.len;
            Io.Dir.createDirAbsolute(io, self.socketDir(), .fromMode(0o700)) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            return;
        }
    }

    fn publish(self: *Server, io: Io, transport: []const u8) !void {
        var file = try self.session_dir.createFileAtomic(io, endpoint_name, .{ .replace = true, .permissions = .fromMode(0o600) });
        defer file.deinit(io);
        var buf: [1024]u8 = undefined;
        var writer = file.file.writer(io, &buf);
        try writeLine(&writer.interface, ControlEndpoint{ .socket_path = self.socketPath(), .transport = transport });
        try file.replace(io);
    }

    fn serve(self: *Server, io: Io) void {
        while (true) {
            ws.Posix.waitReady(self.listener.socket.handle, io, posix.POLL.IN, null, &self.stop) catch return;
            const stream = self.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return,
                else => {
                    // Out of descriptors, or the client has already left.
                    io.sleep(.fromMilliseconds(100), .awake) catch return;
                    continue;
                },
            };
            defer stream.close(io);
            // The client learns of a failure from the closed connection.
            self.answer(io, stream) catch |err| if (err == error.Canceled) return;
        }
    }

    fn answer(self: *Server, io: Io, stream: Io.net.Stream) !void {
        const fd = stream.socket.handle;
        try ws.Posix.setNonblocking(fd);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const line = try readLine(io, arena.allocator(), fd, within(io, client_io_timeout), &self.stop);
        var detail: [Steering.max_detail]u8 = undefined;
        const receipt: ControlReceipt = if (Codec(ControlAction).decode(arena.allocator(), line, null)) |action|
            try self.dispatch(io, action, &detail)
        else |err| switch (err) {
            error.OutOfMemory => return err,
            else => .{ .status = .unsupported, .detail = "The control request was not understood." },
        };
        // This turn may be ending because of the very command answered here, so
        // the stop signal does not apply. A receipt fits in the socket's buffer.
        try ws.Posix.writeAll(fd, io, try encodeLine(arena.allocator(), receipt), within(io, client_io_timeout), null);
    }

    fn dispatch(self: *Server, io: Io, action: ControlAction, detail: *[Steering.max_detail]u8) !ControlReceipt {
        if (self.steering) |steering| return steering.request(io, action, detail);
        switch (action) {
            .steer => return .{ .status = .unsupported, .detail = "This transport does not support mid-turn steering." },
            .interrupt => {
                const cancel = self.cancel orelse
                    return .{ .status = .unsupported, .detail = "This transport does not support interrupts." };
                cancel.trigger();
                return .{ .status = .interrupted, .detail = "Cancellation signal sent." };
            },
        }
    }
};

/// Sends a command to whichever process is running the session's turn.
/// `pending_run` comes from session.json. The receipt belongs to `arena`.
pub fn send(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    session_dir: []const u8,
    pending_run: ?[]const u8,
    req: ControlAction,
) !ControlReceipt {
    if (pending_run == null) return idle_receipt;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const end = within(io, send_timeout);
    const line = try encodeLine(scratch, req);
    const stream = connect(io, scratch, session_dir) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return unreachable_receipt,
    };
    defer stream.close(io);

    const reply = exchange(io, scratch, stream, line, end) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Timeout => return .{ .status = .uncertain, .detail = "The running turn did not answer in time, so the outcome of the command is unknown." },
        else => return .{ .status = .uncertain, .detail = "The running turn closed the connection without a receipt, so the outcome of the command is unknown." },
    };
    return Codec(ControlReceipt).decode(arena, reply, null) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return .{ .status = .uncertain, .detail = "The running turn sent a receipt that this version cannot read." },
    };
}

/// Removes a stale `control.json` and its private socket directory left behind
/// by a crashed turn. Call only while holding the session's exclusive lock.
pub fn sweep(io: Io, gpa: Allocator, session_dir: []const u8) void {
    const dir = Io.Dir.cwd().openDir(io, session_dir, .{ .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const bytes = dir.readFileAlloc(io, endpoint_name, scratch, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            dir.deleteFile(io, endpoint_name) catch {};
            return;
        },
    };
    if (Codec(ControlEndpoint).decode(scratch, bytes, null)) |endpoint| {
        if (std.fs.path.isAbsolute(endpoint.socket_path) and
            std.mem.eql(u8, std.fs.path.basename(endpoint.socket_path), "s"))
        {
            if (std.fs.path.dirname(endpoint.socket_path)) |parent| {
                if (std.mem.startsWith(u8, std.fs.path.basename(parent), "agent-ctl-")) {
                    Io.Dir.deleteFileAbsolute(io, endpoint.socket_path) catch {};
                    Io.Dir.deleteDirAbsolute(io, parent) catch {};
                }
            }
        }
    } else |_| {}
    dir.deleteFile(io, endpoint_name) catch {};
}

fn connect(io: Io, scratch: Allocator, session_dir: []const u8) !Io.net.Stream {
    const dir = try Io.Dir.cwd().openDir(io, session_dir, .{});
    defer dir.close(io);
    const bytes = try dir.readFileAlloc(io, endpoint_name, scratch, .limited(64 * 1024));
    const endpoint = try Codec(ControlEndpoint).decode(scratch, bytes, null);
    return (try Io.net.UnixAddress.init(endpoint.socket_path)).connect(io);
}

fn exchange(io: Io, scratch: Allocator, stream: Io.net.Stream, line: []const u8, end: Deadline) ![]const u8 {
    const fd = stream.socket.handle;
    try ws.Posix.setNonblocking(fd);
    try ws.Posix.writeAll(fd, io, line, end, null);
    return readLine(io, scratch, fd, end, null);
}

/// The first line, without its newline. Each side sends just one.
fn readLine(io: Io, arena: Allocator, fd: posix.fd_t, end: Deadline, cancel: ?*const agent.Cancel) ![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    while (true) {
        const free = try line.addManyAsSlice(arena, 4096);
        const start = line.items.len - free.len;
        const n = try ws.Posix.read(fd, io, free, end, cancel);
        if (n == 0) return error.Closed;
        line.shrinkRetainingCapacity(start + n);
        if (std.mem.findScalarPos(u8, line.items, start, '\n')) |newline| return line.items[0..newline];
    }
}

fn writeLine(writer: *Io.Writer, value: anytype) !void {
    try Codec(@TypeOf(value)).encode(writer, value);
    try writer.writeByte('\n');
    try writer.flush();
}

fn encodeLine(arena: Allocator, value: anytype) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    writeLine(&out.writer, value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return out.written();
}

fn within(io: Io, duration: Io.Duration) Deadline {
    return .fromNow(io, .{ .clock = .awake, .raw = duration });
}

const testing = std.testing;

test "control messages have stable JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const actions = [_]struct { ControlAction, []const u8 }{
        .{ .{ .steer = .{ .text = "a \"b\"\n¢" } }, "{\"type\":\"steer\",\"text\":\"a \\\"b\\\"\\n¢\"}\n" },
        .{ .{ .interrupt = .{} }, "{\"type\":\"interrupt\"}\n" },
    };
    for (actions) |case| {
        const json = try encodeLine(arena, case[0]);
        try testing.expectEqualStrings(case[1], json);
        try testing.expectEqualDeep(case[0], try Codec(ControlAction).decode(arena, json, null));
    }
    for (std.enums.values(ReceiptStatus)) |status| for ([_]?[]const u8{ null, "why" }) |detail| {
        const receipt: ControlReceipt = .{ .status = status, .detail = detail };
        const json = try encodeLine(arena, receipt);
        const tail = if (detail == null) "\"}\n" else "\",\"detail\":\"why\"}\n";
        try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "{\"status\":\"", @tagName(status), tail }), json);
        try testing.expectEqualDeep(receipt, try Codec(ControlReceipt).decode(arena, json, null));
    };
    const endpoint: ControlEndpoint = .{ .socket_path = "/tmp/agent-ctl-0/s", .transport = "claude" };
    const json = try encodeLine(arena, endpoint);
    try testing.expectEqualStrings("{\"socket_path\":\"/tmp/agent-ctl-0/s\",\"transport\":\"claude\"}\n", json);
    try testing.expectEqualDeep(endpoint, try Codec(ControlEndpoint).decode(arena, json, null));
}

/// Stands in for a provider: answers `count` commands, then returns.
fn testProvider(steering: *Steering, count: usize) void {
    const io = testing.io;
    var left = count;
    while (left > 0) : (left -= 1) {
        const action = while (true) {
            ws.Posix.waitReady(steeringFd(steering), io, posix.POLL.IN, null, null) catch unreachable;
            if (steering.take(io)) |action| break action;
        };
        // The receipt has to outlive this buffer.
        var detail: [64]u8 = undefined;
        steering.respond(io, switch (action) {
            .steer => |steer| .{ .status = .steered, .detail = std.fmt.bufPrint(&detail, "got {s}", .{steer.text}) catch unreachable },
            .interrupt => .{ .status = .interrupted },
        });
        @memset(&detail, 'x');
    }
}

fn testCaller(steering: *Steering, text: []const u8, ok: *bool) void {
    for (0..50) |_| {
        var buffer: [Steering.max_detail]u8 = undefined;
        const receipt = steering.request(testing.io, .{ .steer = .{ .text = text } }, &buffer) catch return;
        if (receipt.status != .steered or !std.mem.eql(u8, receipt.detail.?[4..], text)) return;
    }
    ok.* = true;
}

test "callers on several threads each get their own receipt" {
    const io = testing.io;
    var steering: Steering = try .init();
    defer steering.deinit();
    const provider = try std.Thread.spawn(.{}, testProvider, .{ &steering, 101 });
    var ok: [2]bool = @splat(false);
    const first = try std.Thread.spawn(.{}, testCaller, .{ &steering, "first", &ok[0] });
    const second = try std.Thread.spawn(.{}, testCaller, .{ &steering, "the second", &ok[1] });
    first.join();
    second.join();
    var buffer: [Steering.max_detail]u8 = undefined;
    const receipt = try steering.request(io, .{ .interrupt = .{} }, &buffer);
    provider.join();
    try testing.expect(ok[0] and ok[1]);
    try testing.expectEqualDeep(ControlReceipt{ .status = .interrupted }, receipt);
}

test "closing answers a waiting caller and every later one" {
    const io = testing.io;
    var steering: Steering = try .init();
    defer steering.deinit();
    const Waiter = struct {
        fn run(s: *Steering, buffer: *[Steering.max_detail]u8, receipt: *ControlReceipt) void {
            receipt.* = s.request(testing.io, .{ .interrupt = .{} }, buffer) catch unreachable;
        }
    };
    var buffer: [Steering.max_detail]u8 = undefined;
    var receipt: ControlReceipt = undefined;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ &steering, &buffer, &receipt });
    try ws.Posix.waitReady(steeringFd(&steering), io, posix.POLL.IN, within(io, .fromSeconds(5)), null);
    steering.close(io);
    waiter.join();
    try testing.expectEqualDeep(idle_receipt, receipt);
    try testing.expectEqualDeep(idle_receipt, try steering.request(io, .{ .steer = .{ .text = "late" } }, &buffer));
    try testing.expect(steering.take(io) == null);
}

test "a long detail is cut between characters" {
    try testing.expectEqual(3, utf8Prefix("abc", 3));
    try testing.expectEqual(3, utf8Prefix("abc¢", 4));
    try testing.expectEqual(5, utf8Prefix("abc¢d", 5));
}

const TestSession = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,

    fn init(self: *TestSession) !void {
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        self.path = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena.allocator());
    }

    fn deinit(self: *TestSession) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn command(self: *TestSession, action: ControlAction) !ControlReceipt {
        return send(testing.io, testing.allocator, self.arena.allocator(), self.path, "run", action);
    }
};

fn testMode(stat: Io.File.Stat) u32 {
    return @as(u32, @intCast(stat.permissions.toMode())) & 0o777;
}

test "commands reach a turn over a private socket that disappears with it" {
    const io = testing.io;
    var session: TestSession = undefined;
    try session.init();
    defer session.deinit();
    var steering: Steering = try .init();
    defer steering.deinit();
    const provider = try std.Thread.spawn(.{}, testProvider, .{ &steering, 2 });
    var joined = false;
    defer if (!joined) provider.join();

    // Too long for a socket, so /tmp has to do.
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", "/tmp/" ++ @as([100]u8, @splat('x')));
    try env.put("TMPDIR", "");
    const server: *Server = try .init(io, testing.allocator, .{ .session_dir = session.path, .transport = "claude", .steering = &steering, .environ_map = &env });
    const socket_path = try session.arena.allocator().dupe(u8, server.socketPath());
    const socket_dir = std.fs.path.dirname(socket_path).?;
    {
        defer server.deinit(io);
        try testing.expect(socket_path.len <= max_socket_path);
        try testing.expect(std.mem.startsWith(u8, socket_path, "/tmp/agent-ctl-"));
        try testing.expectEqual(0o700, testMode(try Io.Dir.cwd().statFile(io, socket_dir, .{})));
        try testing.expectEqual(0o600, testMode(try session.tmp.dir.statFile(io, endpoint_name, .{})));

        const steered = try session.command(.{ .steer = .{ .text = "turn left" } });
        try testing.expectEqualDeep(ControlReceipt{ .status = .steered, .detail = "got turn left" }, steered);
        try testing.expectEqualDeep(ControlReceipt{ .status = .interrupted }, try session.command(.{ .interrupt = .{} }));
        provider.join();
        joined = true;
        steering.close(io);
        try testing.expectEqualDeep(idle_receipt, try session.command(.{ .interrupt = .{} }));
    }
    try testing.expectError(error.FileNotFound, session.tmp.dir.statFile(io, endpoint_name, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, socket_dir, .{}));
}

test "without steering, an interrupt cancels and a steer is unsupported" {
    const io = testing.io;
    var session: TestSession = undefined;
    try session.init();
    defer session.deinit();
    var cancel: agent.Cancel = try .init();
    defer cancel.deinit();
    const server: *Server = try .init(io, testing.allocator, .{ .session_dir = session.path, .transport = "codex_exec", .cancel = &cancel });
    defer server.deinit(io);
    // A request longer than one read.
    const text = try session.arena.allocator().alloc(u8, 300_000);
    @memset(text, 'q');
    try testing.expectEqual(.unsupported, (try session.command(.{ .steer = .{ .text = text } })).status);
    try testing.expect(!try cancel.isTriggered());
    try testing.expectEqual(.interrupted, (try session.command(.{ .interrupt = .{} })).status);
    try testing.expect(try cancel.isTriggered());
}

test "an idle session and an unreachable turn are told apart" {
    const io = testing.io;
    var session: TestSession = undefined;
    try session.init();
    defer session.deinit();
    const arena = session.arena.allocator();
    try testing.expectEqualDeep(idle_receipt, try send(io, testing.allocator, arena, "/nonexistent", null, .{ .interrupt = .{} }));
    try testing.expectEqualDeep(unreachable_receipt, try session.command(.{ .interrupt = .{} }));
    // What a killed process leaves behind, with and without its socket.
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const dead = try std.fmt.allocPrint(arena, "/tmp/agent-ctl-test-{x}", .{&nonce});
    {
        var listener = try (try Io.net.UnixAddress.init(dead)).listen(io, .{});
        listener.deinit(io);
    }
    defer Io.Dir.deleteFileAbsolute(io, dead) catch {};
    for ([_][]const u8{ dead, "/nonexistent/s" }) |path| {
        const endpoint: ControlEndpoint = .{ .socket_path = path, .transport = "claude" };
        try session.tmp.dir.writeFile(io, .{ .sub_path = endpoint_name, .data = try encodeLine(arena, endpoint) });
        try testing.expectEqualDeep(unreachable_receipt, try session.command(.{ .steer = .{ .text = "x" } }));
    }
    try session.tmp.dir.writeFile(io, .{ .sub_path = endpoint_name, .data = "{" });
    try testing.expectEqualDeep(unreachable_receipt, try session.command(.{ .interrupt = .{} }));
}

test "neither a silent client nor an unanswered one holds up deinit" {
    const io = testing.io;
    var session: TestSession = undefined;
    try session.init();
    defer session.deinit();
    for ([_][]const u8{ "", "{\"type\":\"interrupt\"}\n" }) |bytes| {
        var steering: Steering = try .init();
        defer steering.deinit();
        const server: *Server = try .init(io, testing.allocator, .{ .session_dir = session.path, .transport = "claude", .steering = &steering });
        const stream = try (try Io.net.UnixAddress.init(server.socketPath())).connect(io);
        defer stream.close(io);
        try ws.Posix.writeAll(stream.socket.handle, io, bytes, null, null);
        if (bytes.len > 0) {
            try ws.Posix.waitReady(steeringFd(&steering), io, posix.POLL.IN, within(io, .fromSeconds(5)), null);
        } else try io.sleep(.fromMilliseconds(50), .awake);
        const start = Io.Clock.awake.now(io);
        server.deinit(io);
        try testing.expect(start.durationTo(Io.Clock.awake.now(io)).nanoseconds < std.time.ns_per_s);
        try testing.expect(steering.take(io) == null);
    }
}

test "declining settles a waiting caller and every later one as unsupported" {
    const io = testing.io;
    var steering: Steering = try .init();
    defer steering.deinit();
    const Waiter = struct {
        fn run(s: *Steering, buffer: *[Steering.max_detail]u8, receipt: *ControlReceipt) void {
            receipt.* = s.request(testing.io, .{ .steer = .{ .text = "hi" } }, buffer) catch unreachable;
        }
    };
    var buffer: [Steering.max_detail]u8 = undefined;
    var receipt: ControlReceipt = undefined;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ &steering, &buffer, &receipt });
    try ws.Posix.waitReady(steeringFd(&steering), io, posix.POLL.IN, within(io, .fromSeconds(5)), null);
    steering.decline(io);
    waiter.join();
    try testing.expectEqualDeep(unsupported_receipt, receipt);
    try testing.expectEqualDeep(unsupported_receipt, try steering.request(io, .{ .interrupt = .{} }, &buffer));
    // Closing afterwards keeps the declined status rather than flipping to idle.
    steering.close(io);
    try testing.expectEqualDeep(unsupported_receipt, try steering.request(io, .{ .steer = .{ .text = "late" } }, &buffer));
}

test "sweep removes stale control.json and matching socket dir while sparing unrelated paths" {
    const io = testing.io;
    var session: TestSession = undefined;
    try session.init();
    defer session.deinit();
    const arena = session.arena.allocator();

    // No-op when no control.json exists.
    sweep(io, testing.allocator, session.path);

    // Matching agent-ctl-* dir and socket `s` are both removed.
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const sock_dir = try std.fmt.allocPrint(arena, "/tmp/agent-ctl-sweep-{x}", .{&nonce});
    const sock_path = try std.fmt.allocPrint(arena, "{s}/s", .{sock_dir});
    try Io.Dir.createDirAbsolute(io, sock_dir, .fromMode(0o700));
    defer Io.Dir.deleteDirAbsolute(io, sock_dir) catch {};
    {
        var listener = try (try Io.net.UnixAddress.init(sock_path)).listen(io, .{});
        listener.deinit(io);
    }
    try session.tmp.dir.writeFile(io, .{
        .sub_path = endpoint_name,
        .data = try encodeLine(arena, ControlEndpoint{ .socket_path = sock_path, .transport = "claude" }),
    });
    sweep(io, testing.allocator, session.path);
    try testing.expectError(error.FileNotFound, session.tmp.dir.statFile(io, endpoint_name, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, sock_path, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, sock_dir, .{}));

    // Unrelated path: control.json is deleted, target file stays untouched.
    const keeper = try std.fs.path.join(arena, &.{ session.path, "keep.txt" });
    try session.tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "keep" });
    try session.tmp.dir.writeFile(io, .{
        .sub_path = endpoint_name,
        .data = try encodeLine(arena, ControlEndpoint{ .socket_path = keeper, .transport = "claude" }),
    });
    sweep(io, testing.allocator, session.path);
    try testing.expectError(error.FileNotFound, session.tmp.dir.statFile(io, endpoint_name, .{}));
    _ = try session.tmp.dir.statFile(io, "keep.txt", .{});

    // Corrupt control.json is removed cleanly.
    try session.tmp.dir.writeFile(io, .{ .sub_path = endpoint_name, .data = "{" });
    sweep(io, testing.allocator, session.path);
    try testing.expectError(error.FileNotFound, session.tmp.dir.statFile(io, endpoint_name, .{}));
}
