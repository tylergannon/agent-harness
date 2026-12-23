//! One invocation owns the lock, decoded strings and paths until the turn returns.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = agent.codec.Codec;
const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);

pub const Provider = enum { codex, claude, agy, pi };

/// Saved in session.json and run.json, so these names stay stable.
pub const Transport = enum { codex_exec, codex_app_server, claude, agy, pi };

pub fn providerTransport(provider: Provider) Transport {
    return switch (provider) {
        .codex => .codex_exec,
        .claude => .claude,
        .agy => .agy,
        .pi => .pi,
    };
}

/// A provider may offer transports besides its default.
pub fn validProviderTransport(provider: Provider, transport: Transport) bool {
    return switch (provider) {
        .codex => transport == .codex_exec or transport == .codex_app_server,
        .claude => transport == .claude,
        .agy => transport == .agy,
        .pi => transport == .pi,
    };
}

pub const Selection = struct {
    provider: Provider,
    transport: Transport,
    provider_home: []const u8,
    workdir: []const u8,
    model: ?[]const u8,
    effort: ?agent.Effort,
    harness_args: ?[]const []const u8 = null,

    pub const json_schema = .{
        .fields = .{
            .harness_args = .{ .required = false },
        },
    };
};

pub fn validateHarnessArgsContinuation(saved: Selection, access: agent.Access, has_new_harness_args: bool) !void {
    const args = saved.harness_args orelse return;
    if (args.len == 0) return;
    if (has_new_harness_args) return error.HarnessArgsConflict;
    if (access != .full) return error.HarnessArgsAccessConflict;
}

pub const Release = agent.Release;

/// The router a Pi session keeps. It names the variable or keyring secret
/// holding the API key, and never the key itself.
pub const SavedRouter = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: ?[]const u8 = null,
    base_url: []const u8,
    api_key_env: ?[]const u8 = null,
    secret_name: ?[]const u8 = null,
    context_window: ?u32 = null,
    max_tokens: ?u32 = null,

    pub fn from(router: agent.PiRouter) SavedRouter {
        return .{
            .name = router.name,
            .base_url = router.base_url,
            .api_key_env = router.api_key_env,
            .secret_name = router.secret_name,
            .context_window = router.context_window,
            .max_tokens = router.max_tokens,
        };
    }

    pub fn toRouter(self: SavedRouter) agent.PiRouter {
        return .{
            .name = self.name,
            .base_url = self.base_url,
            .api_key_env = self.api_key_env,
            .secret_name = self.secret_name,
            .context_window = self.context_window,
            .max_tokens = self.max_tokens,
        };
    }
};

/// What a transport needs to resume its conversation. The ID is null until a
/// turn binds.
pub const Continuation = union(enum) {
    codex_exec: struct {
        thread_id: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    codex_app_server: struct {
        thread_id: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    claude: struct {
        session_id: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    agy: struct {
        conversation_id: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    pi: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        session_id: ?[]const u8 = null,
        history_path: ?[]const u8 = null,
        router: ?SavedRouter = null,
    },

    pub fn init(t: Transport, id: ?[]const u8) Continuation {
        return switch (t) {
            .codex_exec => .{ .codex_exec = .{ .thread_id = id } },
            .codex_app_server => .{ .codex_app_server = .{ .thread_id = id } },
            .claude => .{ .claude = .{ .session_id = id } },
            .agy => .{ .agy = .{ .conversation_id = id } },
            .pi => .{ .pi = .{ .session_id = id } },
        };
    }

    /// Records the ID and keeps whatever else the transport saved.
    fn bind(self: *Continuation, id: []const u8) void {
        switch (self.*) {
            .pi => |*c| c.session_id = id,
            else => self.* = .init(self.transport(), id),
        }
    }

    pub fn transport(self: Continuation) Transport {
        return switch (self) {
            .codex_exec => .codex_exec,
            .codex_app_server => .codex_app_server,
            .claude => .claude,
            .agy => .agy,
            .pi => .pi,
        };
    }

    pub fn nativeId(self: Continuation) ?[]const u8 {
        return switch (self) {
            .codex_exec => |c| c.thread_id,
            .codex_app_server => |c| c.thread_id,
            .claude => |c| c.session_id,
            .agy => |c| c.conversation_id,
            .pi => |c| c.session_id,
        };
    }
};

const max_binding = 128;

pub fn isPiSessionId(value: []const u8) bool {
    return agent.Pi.isSessionId(value);
}

/// Codex and Claude IDs are UUIDs. An agy conversation ID is opaque.
pub fn validateBinding(transport: Transport, native: []const u8) !void {
    switch (transport) {
        .codex_exec, .codex_app_server, .claude => _ = try agent.nativeId(native),
        .agy => {
            if (native.len == 0 or native.len > max_binding) return error.InvalidThreadId;
            for (native) |c| if (std.ascii.isWhitespace(c)) return error.InvalidThreadId;
        },
        .pi => if (!isPiSessionId(native)) return error.InvalidThreadId,
    }
}

pub const Session = struct {
    version: u8 = 2,
    id: []const u8,
    selection: Selection,
    continuation: Continuation,
    session_total: ?agent.Tokens = null,
    pending: ?[]const u8 = null,
    state: enum { open, closing, closed } = .open,
    release: Release = .none,

    pub fn nativeId(self: Session) ?[]const u8 {
        return self.continuation.nativeId();
    }

    pub fn transport(self: Session) Transport {
        return self.continuation.transport();
    }
};

/// `session.json` as written before continuations were typed.
const SessionV1 = struct {
    version: u8,
    id: []const u8,
    selection: Selection,
    native_id: ?[]const u8 = null,
    session_total: ?agent.Tokens = null,
    pending: ?[]const u8 = null,
    state: @FieldType(Session, "state") = .open,
    release: Release = .none,
};

pub const Run = struct {
    version: u8 = 1,
    id: []const u8,
    session_id: []const u8,
    forked_from: ?[]const u8,
    selection: Selection,
    prompt: []const u8,
    access: agent.Access,
    idle_timeout_ms: ?i64,
    schema_path: ?[]const u8,
    started_ms: i64,
    finished_ms: ?i64 = null,
    output: ?[]const u8 = null,
    diagnostic: ?[]const u8 = null,
    diagnostic_details: []const []const u8 = &.{},
    usage: agent.Usage = .{},
    storage_warning: bool = false,
    preamble: ?[]const u8 = null,
    board: ?[]const u8 = null,
    peer: ?[]const u8 = null,

    pub const json_schema = .{
        .fields = .{
            .preamble = .{ .required = false },
            .board = .{ .required = false },
            .peer = .{ .required = false },
        },
    };
};

/// Board metadata recorded on a run. The strings are borrowed.
pub const RunMeta = struct {
    preamble: ?[]const u8 = null,
    board: ?[]const u8 = null,
    peer: ?[]const u8 = null,
};

pub fn now(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}

fn newId(arena: Allocator, io: Io, comptime prefix: []const u8) ![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    return std.fmt.allocPrint(arena, prefix ++ "{x}", .{&bytes});
}

fn validId(id: []const u8, comptime prefix: []const u8) bool {
    if (id.len != prefix.len + 32 or !std.mem.startsWith(u8, id, prefix)) return false;
    for (id[prefix.len..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Decodes either version of `session.json`. A v1 record comes back as v2, and
/// is only rewritten by the next checkpoint. The result belongs to `arena`.
pub fn decodeSession(arena: Allocator, gpa: Allocator, bytes: []const u8) !Session {
    const Workspace = Codec(Session).Workspace;
    var ws: Workspace = if (@hasDecl(Workspace, "init")) .init(gpa) else .{};
    defer ws.deinit();
    const session: Session = if (Codec(Session).decodeWithWorkspace(arena, &ws, bytes, null)) |v2| v2: {
        if (v2.version != 2) return error.InvalidSession;
        break :v2 v2;
    } else |err| v1: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const OldWorkspace = Codec(SessionV1).Workspace;
        var old_ws: OldWorkspace = if (@hasDecl(OldWorkspace, "init")) .init(gpa) else .{};
        defer old_ws.deinit();
        const old = try Codec(SessionV1).decodeWithWorkspace(arena, &old_ws, bytes, null);
        if (old.version != 1) return error.InvalidSession;
        break :v1 .{
            .id = old.id,
            .selection = old.selection,
            .continuation = .init(old.selection.transport, old.native_id),
            .session_total = old.session_total,
            .pending = old.pending,
            .state = old.state,
            .release = old.release,
        };
    };
    if (!validProviderTransport(session.selection.provider, session.selection.transport)) return error.InvalidSession;
    if (session.transport() != session.selection.transport) return error.InvalidSession;
    if (session.nativeId()) |native| try validateBinding(session.transport(), native);
    return session;
}

/// Reads and validates `session.json` in a session directory. The result
/// belongs to `arena`; `gpa` holds the file and decode workspace temporarily.
fn readSession(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, id: []const u8) !Session {
    const bytes = try dir.readFileAlloc(io, "session.json", gpa, .unlimited);
    defer gpa.free(bytes);
    const session = try decodeSession(arena, gpa, bytes);
    if (!std.mem.eql(u8, id, session.id)) return error.InvalidSession;
    if (session.pending) |run_id| if (!validId(run_id, "run_")) return error.InvalidRunId;
    return session;
}

/// The last checkpoint of a session, read without its lock so that a running
/// turn does not block the reader. It confers no right to write the session.
pub fn readSessionSnapshot(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8, id: []const u8) !Session {
    if (!validId(id, "session_")) return error.InvalidSessionId;
    const path = try std.fs.path.join(gpa, &.{ state_root, "zig/sessions" });
    defer gpa.free(path);
    const sessions = try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer sessions.close(io);
    const dir = try sessions.openDir(io, id, .{ .follow_symlinks = false });
    defer dir.close(io);
    return readSession(io, gpa, arena, dir, id);
}

pub fn line(writer: *Io.Writer, value: anytype) !void {
    try Codec(@TypeOf(value)).encode(writer, value);
    try writer.writeByte('\n');
    try writer.flush();
}

fn save(io: Io, dir: Io.Dir, name: []const u8, value: anytype) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = private_file });
    defer file.deinit(io);
    var buf: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buf);
    line(&writer.interface, value) catch |err| return if (err == error.WriteFailed) writer.err orelse err else err;
    try file.file.sync(io);
    try file.replace(io);
}

pub const Owner = struct {
    io: Io,
    dir: Io.Dir,
    lock: Io.File,
    session: Session,
    /// Backs `session.continuation` once a turn binds. Keep the owner in place after that.
    binding: [max_binding]u8 = undefined,
    binding_len: u8 = 0,

    pub fn create(io: Io, arena: Allocator, root: []const u8, selection: Selection) !Owner {
        const id = try newId(arena, io, "session_");
        const sessions = try Io.Dir.cwd().createDirPathOpen(io, root, .{ .permissions = private_dir });
        defer sessions.close(io);
        try sessions.createDir(io, id, private_dir);
        const dir = try sessions.openDir(io, id, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        const lock = try dir.createFile(io, "owner.lock", .{ .exclusive = true, .permissions = private_file });
        errdefer lock.close(io);
        if (!try lock.tryLock(io, .exclusive)) return error.SessionBusy;
        try dir.createDir(io, "runs", private_dir);
        return .{ .io = io, .dir = dir, .lock = lock, .session = .{
            .id = id,
            .selection = selection,
            .continuation = .init(selection.transport, null),
        } };
    }

    pub fn open(io: Io, arena: Allocator, gpa: Allocator, root: []const u8, id: []const u8) !Owner {
        if (!validId(id, "session_")) return error.InvalidSessionId;
        const sessions = try Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false });
        defer sessions.close(io);
        const dir = try sessions.openDir(io, id, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        const lock = try dir.openFile(io, "owner.lock", .{ .mode = .read_write, .follow_symlinks = false });
        errdefer lock.close(io);
        if (!try lock.tryLock(io, .exclusive)) return error.SessionBusy;
        const session = try readSession(io, gpa, arena, dir, id);
        return .{ .io = io, .dir = dir, .lock = lock, .session = session };
    }

    pub fn deinit(self: Owner) void {
        self.lock.close(self.io);
        self.dir.close(self.io);
    }

    pub fn checkpoint(self: Owner) !void {
        try save(self.io, self.dir, "session.json", self.session);
    }

    pub fn retire(self: *Owner, gpa: Allocator, environ_map: ?*const std.process.Environ.Map) !void {
        const s = &self.session;
        if (s.state == .closed) return;
        var uncertain = s.pending != null or s.nativeId() == null;
        switch (s.selection.transport) {
            .codex_exec => {
                if (s.nativeId()) |id| {
                    s.state = .closing;
                    s.release = .unconfirmed;
                    try self.checkpoint();
                    var codex: agent.Codex = .{ .thread_id = try agent.nativeId(id), .environ_map = environ_map };
                    codex.archive(self.io) catch |err| switch (err) {
                        // Codex ran and refused, as it does for a thread that is
                        // already archived. Retrying cannot change its answer.
                        error.ArchiveFailed => uncertain = true,
                        // A signal killed Codex before it could answer. The session
                        // stays `.closing` so --close can retry, as it also does
                        // for the spawn errors under `else`.
                        error.ProviderTerminated => return err,
                        else => return err,
                    };
                }
                s.release = .archived;
            },
            .codex_app_server => {
                if (s.nativeId()) |id| {
                    s.state = .closing;
                    s.release = .unconfirmed;
                    try self.checkpoint();
                    var app_server: agent.CodexAppServer = .{ .session = .{ .existing = try agent.nativeId(id) }, .environ_map = environ_map };
                    app_server.archive(self.io, gpa) catch |err| switch (err) {
                        // Codex Desktop or an earlier --close got there first.
                        error.ThreadArchived => {},
                        // The daemon answered and refused.
                        error.ArchiveFailed => uncertain = true,
                        // The daemon is stopped, the thread is busy, or no answer
                        // came. The session stays `.closing` so --close can retry.
                        else => return err,
                    };
                }
                s.release = .archived;
            },
            .claude, .agy, .pi => s.release = .local,
        }
        if (uncertain) s.release = .unconfirmed;
        s.state = .closed;
        try self.checkpoint();
    }

    pub fn begin(self: *Owner, arena: Allocator, turn: agent.Turn, parent: ?[]const u8) !Attempt {
        return self.beginWithMeta(arena, turn, parent, .{});
    }

    pub fn beginWithMeta(self: *Owner, arena: Allocator, turn: agent.Turn, parent: ?[]const u8, meta: RunMeta) !Attempt {
        const id = try newId(arena, self.io, "run_");
        const runs = try self.dir.openDir(self.io, "runs", .{ .follow_symlinks = false });
        defer runs.close(self.io);
        try runs.createDir(self.io, id, private_dir);
        const dir = try runs.openDir(self.io, id, .{ .follow_symlinks = false });
        errdefer dir.close(self.io);
        const run: Run = .{
            .id = id,
            .session_id = self.session.id,
            .forked_from = parent,
            .selection = self.session.selection,
            .prompt = turn.prompt,
            .access = turn.access,
            .idle_timeout_ms = if (turn.idle_timeout) |d| d.toMilliseconds() else null,
            .schema_path = turn.schema_path,
            .started_ms = now(self.io),
            .preamble = meta.preamble,
            .board = meta.board,
            .peer = meta.peer,
        };
        try save(self.io, dir, "run.json", run);
        self.session.pending = id;
        try self.checkpoint();
        return .{ .owner = self, .dir = dir, .run = run };
    }
};

pub const Attempt = struct {
    owner: *Owner,
    dir: Io.Dir,
    run: Run,

    const Delivery = union(enum) {
        not_started,
        /// The provider ended the turn. Retain a usage baseline only when known.
        refused: ?agent.Tokens,
        unknown,
    };

    pub fn openLog(self: *Attempt) !Io.File {
        return self.dir.createFile(self.owner.io, "events.jsonl", .{ .exclusive = true, .permissions = private_file });
    }

    pub fn bind(self: *Attempt, native: []const u8) !void {
        const owner = self.owner;
        try validateBinding(owner.session.transport(), native);
        // A resumed provider can report the ID it was given from this buffer.
        @memmove(owner.binding[0..native.len], native);
        owner.binding_len = @intCast(native.len);
        owner.session.continuation.bind(owner.binding[0..owner.binding_len]);
        try owner.checkpoint();
    }

    pub fn finish(self: *Attempt, result: agent.Result) !void {
        self.run.output = result.output;
        self.run.usage = result.usage;
        try self.publish();
        const prev_total = self.owner.session.session_total;
        const prev_pending = self.owner.session.pending;
        errdefer {
            self.owner.session.session_total = prev_total;
            self.owner.session.pending = prev_pending;
        }
        self.owner.session.session_total = result.usage.session_total;
        self.owner.session.pending = null;
        try self.owner.checkpoint();
    }

    pub fn fail(self: *Attempt, err: anyerror, delivery: Delivery) !void {
        self.run.diagnostic = @errorName(err);
        try self.publish();
        if (delivery == .unknown) return;
        // A provider that refused the turn leaves an existing binding usable.
        self.owner.session.pending = null;
        if (delivery == .refused) self.owner.session.session_total = delivery.refused;
        if (self.owner.session.nativeId() == null) {
            self.owner.session.state = .closed;
            self.owner.session.release = if (delivery == .not_started) .local else .unconfirmed;
        }
        try self.owner.checkpoint();
    }

    fn publish(self: *Attempt) !void {
        self.run.finished_ms = now(self.owner.io);
        try save(self.owner.io, self.dir, "run.json", self.run);
    }
};

const testing = std.testing;
const test_uuid = "01234567-89ab-cdef-0123-456789abcdef";
const test_session_id = "session_" ++ @as([32]u8, @splat('0'));

fn testSelection(provider: Provider) Selection {
    return .{
        .provider = provider,
        .transport = providerTransport(provider),
        .provider_home = "/account",
        .workdir = "/project",
        .model = "model",
        .effort = .high,
    };
}

fn encoded(arena: Allocator, value: anytype) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try Codec(@TypeOf(value)).encode(&out.writer, value);
    return out.written();
}

test "a session round-trips for every transport, bound and unbound" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const Case = struct { provider: Provider, transport: ?Transport = null, id: ?[]const u8, json: []const u8 };
    for ([_]Case{
        .{ .provider = .codex, .id = null, .json = "\"continuation\":{\"type\":\"codex_exec\"}" },
        .{ .provider = .codex, .id = test_uuid, .json = "\"continuation\":{\"type\":\"codex_exec\",\"thread_id\":\"" ++ test_uuid ++ "\"}" },
        .{ .provider = .codex, .transport = .codex_app_server, .id = null, .json = "\"continuation\":{\"type\":\"codex_app_server\"}" },
        .{ .provider = .codex, .transport = .codex_app_server, .id = test_uuid, .json = "\"continuation\":{\"type\":\"codex_app_server\",\"thread_id\":\"" ++ test_uuid ++ "\"}" },
        .{ .provider = .claude, .id = null, .json = "\"continuation\":{\"type\":\"claude\"}" },
        .{ .provider = .claude, .id = test_uuid, .json = "\"continuation\":{\"type\":\"claude\",\"session_id\":\"" ++ test_uuid ++ "\"}" },
        .{ .provider = .agy, .id = null, .json = "\"continuation\":{\"type\":\"agy\"}" },
        .{ .provider = .agy, .id = "conv/opaque:7", .json = "\"continuation\":{\"type\":\"agy\",\"conversation_id\":\"conv/opaque:7\"}" },
        .{ .provider = .pi, .id = null, .json = "\"continuation\":{\"type\":\"pi\"}" },
        .{ .provider = .pi, .id = "pi_0a", .json = "\"continuation\":{\"type\":\"pi\",\"session_id\":\"pi_0a\"}" },
    }) |case| {
        const transport = case.transport orelse providerTransport(case.provider);
        var selection = testSelection(case.provider);
        selection.transport = transport;
        const json = try encoded(arena, Session{
            .id = test_session_id,
            .selection = selection,
            .continuation = .init(transport, case.id),
            .session_total = .{ .input = 1, .output = 2, .reasoning = 3, .cache = .{ .read = 4, .write = 5 } },
        });
        try testing.expectStringStartsWith(json, "{\"version\":2,");
        try testing.expect(std.mem.find(u8, json, case.json) != null);
        const decoded = try decodeSession(arena, testing.allocator, json);
        try testing.expectEqual(transport, decoded.transport());
        try testing.expectEqualDeep(case.id, decoded.nativeId());
        try testing.expectEqualStrings(json, try encoded(arena, decoded));
    }
}

fn v1Json(arena: Allocator, version: u8, provider: []const u8, transport: []const u8, native: ?[]const u8) ![]const u8 {
    const id = if (native) |value| try std.fmt.allocPrint(arena, "\"{s}\"", .{value}) else "null";
    return std.fmt.allocPrint(arena,
        \\{{"version":{d},"id":"{s}","selection":{{"provider":"{s}","transport":"{s}","provider_home":"/account","workdir":"/project","model":null,"effort":"low"}},"native_id":{s},"session_total":{{"input":1,"output":2,"reasoning":3,"cache":{{"read":4,"write":5}}}},"pending":null,"state":"closed","release":"unconfirmed"}}
    , .{ version, test_session_id, provider, transport, id });
}

test "a v1 session decodes as v2, and damaged records are refused" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    for ([_]struct { []const u8, []const u8, Transport }{
        .{ "codex", "codex_exec", .codex_exec },
        .{ "codex", "codex_app_server", .codex_app_server },
        .{ "claude", "claude", .claude },
    }) |case| {
        const provider, const name, const transport = case;
        for ([_]?[]const u8{ null, test_uuid }) |native| {
            const session = try decodeSession(arena, testing.allocator, try v1Json(arena, 1, provider, name, native));
            try testing.expectEqual(2, session.version);
            try testing.expectEqualStrings(test_session_id, session.id);
            try testing.expectEqual(transport, session.transport());
            try testing.expectEqual(transport, session.selection.transport);
            try testing.expectEqualDeep(native, session.nativeId());
            try testing.expectEqual(5, session.session_total.?.cache.write);
            try testing.expect(session.state == .closed);
            try testing.expectEqual(Release.unconfirmed, session.release);
        }
        try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try v1Json(arena, 2, provider, name, null)));
        try testing.expectError(error.InvalidThreadId, decodeSession(arena, testing.allocator, try v1Json(arena, 1, provider, name, "not-a-uuid")));
    }
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try v1Json(arena, 1, "codex", "claude", null)));
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try v1Json(arena, 1, "claude", "codex_exec", null)));
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try v1Json(arena, 1, "claude", "codex_app_server", null)));

    const good: Session = .{ .id = test_session_id, .selection = testSelection(.claude), .continuation = .init(.claude, test_uuid) };
    var bad = good;
    bad.version = 1;
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try encoded(arena, bad)));
    bad = good;
    bad.selection.transport = .agy;
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try encoded(arena, bad)));
    bad = good;
    bad.continuation = .init(.agy, "conversation");
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try encoded(arena, bad)));
    bad = good;
    bad.continuation = .init(.claude, "not-a-uuid");
    try testing.expectError(error.InvalidThreadId, decodeSession(arena, testing.allocator, try encoded(arena, bad)));

    bad = good;
    bad.selection.transport = .codex_app_server;
    bad.continuation = .init(.codex_app_server, test_uuid);
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try encoded(arena, bad)));
    bad.selection.provider = .codex;
    bad.continuation = .init(.codex_exec, test_uuid);
    try testing.expectError(error.InvalidSession, decodeSession(arena, testing.allocator, try encoded(arena, bad)));
    bad.continuation = .init(.codex_app_server, "not-a-uuid");
    try testing.expectError(error.InvalidThreadId, decodeSession(arena, testing.allocator, try encoded(arena, bad)));
}

test "decoding a session reports exhausted memory instead of trying the older layout" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    var selection = testSelection(.agy);
    selection.harness_args = &.{"--some-native-flag"};
    const json = try encoded(scratch.allocator(), Session{ .id = test_session_id, .selection = selection, .continuation = .init(.agy, "c") });
    try testing.expectError(error.OutOfMemory, decodeSession(testing.failing_allocator, testing.allocator, json));
    const v1 = try v1Json(scratch.allocator(), 1, "codex", "codex_exec", test_uuid);
    try testing.expectError(error.OutOfMemory, decodeSession(testing.failing_allocator, testing.allocator, v1));
}

test "v1 and v2 sessions preserve optional harness args and explicit model and effort nulls" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const harness_args: []const []const u8 = &.{ "--color", "never" };
    const base = "{\"provider\":\"codex\",\"transport\":\"codex_exec\",\"provider_home\":\"/account\",\"workdir\":\"/project\",\"model\":null,\"effort\":null";
    const tail = ",\"session_total\":null,\"pending\":null,\"state\":\"open\",\"release\":\"none\"}";
    inline for (.{ false, true }) |with_args| {
        const selection = base ++ (if (with_args) ",\"harness_args\":[\"--color\",\"never\"]" else "") ++ "}";
        const v1 = "{\"version\":1,\"id\":\"s\",\"selection\":" ++ selection ++ ",\"native_id\":null" ++ tail;
        const v2 = "{\"version\":2,\"id\":\"s\",\"selection\":" ++ selection ++ ",\"continuation\":{\"type\":\"codex_exec\"}" ++ tail;
        for ([_][]const u8{ v1, v2 }) |json| {
            const session = try decodeSession(arena, testing.allocator, json);
            const expected: ?[]const []const u8 = if (with_args) harness_args else null;
            try testing.expectEqualDeep(expected, session.selection.harness_args);
            try testing.expectEqualStrings(v2, try encoded(arena, session));
        }
    }
}

test "continued sessions with saved harness args retain those args and full access" {
    var saved = testSelection(.codex);
    try validateHarnessArgsContinuation(saved, .@"read-only", true);
    saved.harness_args = &.{};
    try validateHarnessArgsContinuation(saved, .workspace, true);
    saved.harness_args = &.{ "--color", "never" };
    try validateHarnessArgsContinuation(saved, .full, false);
    try testing.expectError(error.HarnessArgsConflict, validateHarnessArgsContinuation(saved, .full, true));
    try testing.expectError(error.HarnessArgsAccessConflict, validateHarnessArgsContinuation(saved, .@"read-only", false));
    try testing.expectError(error.HarnessArgsAccessConflict, validateHarnessArgsContinuation(saved, .workspace, false));
}

test "an opaque agy conversation ID survives reopening, and retiring it is local" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });

    const longest: [max_binding]u8 = @splat('x');
    for ([_][]const u8{ "conv/opaque:7", &longest }) |native| {
        const id = id: {
            var owner = try Owner.create(io, arena, root, testSelection(.agy));
            defer owner.deinit();
            try testing.expect(owner.session.nativeId() == null);
            var attempt = try owner.begin(arena, .{ .prompt = "hi", .access = .full }, null);
            defer attempt.dir.close(io);
            for ([_][]const u8{ "", &longest ++ "x", "two words", "line\n" }) |invalid| {
                try testing.expectError(error.InvalidThreadId, attempt.bind(invalid));
            }
            try testing.expect(owner.session.nativeId() == null);
            try attempt.bind(native);
            // A later turn reports the ID it was resumed with.
            try attempt.bind(owner.session.nativeId().?);
            try attempt.finish(.{ .output = "done", .usage = .{} });
            break :id owner.session.id;
        };
        var owner = try Owner.open(io, arena, gpa, root, id);
        defer owner.deinit();
        try testing.expectEqual(Transport.agy, owner.session.transport());
        try testing.expectEqualStrings(native, owner.session.nativeId().?);
        try owner.retire(testing.allocator, null);
        const closed = try readSession(io, gpa, arena, owner.dir, id);
        try testing.expect(closed.state == .closed);
        try testing.expectEqual(Release.local, closed.release);
        try testing.expectEqualStrings(native, closed.nativeId().?);
    }
}

test "a Pi session keeps its router and history through binding, reopening and an offline close" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });
    const router: agent.PiRouter = .{ .name = "local", .base_url = "http://127.0.0.1:8000/v1", .api_key_env = "LOCAL_KEY", .context_window = 8192, .max_tokens = 1024 };

    const id = id: {
        var owner = try Owner.create(io, arena, root, testSelection(.pi));
        defer owner.deinit();
        owner.session.continuation = .{ .pi = .{ .history_path = "/s/pi/history.jsonl", .router = .from(router) } };
        var attempt = try owner.begin(arena, .{ .prompt = "hi", .access = .full }, null);
        defer attempt.dir.close(io);
        for ([_][]const u8{ "", "pi_", "pi_xyz", test_uuid }) |invalid| try testing.expectError(error.InvalidThreadId, attempt.bind(invalid));
        try attempt.bind("pi_0123456789abcdef0123456789abcdef");
        try attempt.finish(.{ .output = "done", .usage = .{} });
        break :id owner.session.id;
    };
    var owner = try Owner.open(io, arena, gpa, root, id);
    defer owner.deinit();
    const saved = owner.session.continuation.pi;
    try testing.expectEqualStrings("pi_0123456789abcdef0123456789abcdef", saved.session_id.?);
    try testing.expectEqualStrings("/s/pi/history.jsonl", saved.history_path.?);
    try testing.expectEqualDeep(router, saved.router.?.toRouter());
    try owner.retire(gpa, null);
    try testing.expect(owner.session.state == .closed);
    try testing.expectEqual(Release.local, owner.session.release);
}

test "retiring an app-server session keeps it closing until the daemon answers" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });
    // No codex command here, so the daemon cannot be found.
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", root);
    var selection = testSelection(.codex);
    selection.transport = .codex_app_server;

    var bound = try Owner.create(io, arena, root, selection);
    defer bound.deinit();
    bound.session.continuation = .init(.codex_app_server, test_uuid);
    if (bound.retire(testing.allocator, &env)) |_| return error.TestUnexpectedResult else |_| {}
    try testing.expect(bound.session.state == .closing);
    try testing.expectEqual(Release.unconfirmed, bound.session.release);

    var unbound = try Owner.create(io, arena, root, selection);
    defer unbound.deinit();
    try unbound.retire(testing.allocator, &env);
    try testing.expect(unbound.session.state == .closed);
    try testing.expectEqual(Release.unconfirmed, unbound.session.release);
}

test "refused turn retains provided session_total instead of erasing it" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });

    var selection = testSelection(.codex);
    selection.transport = .codex_app_server;
    const baseline: agent.Tokens = .{ .input = 100, .output = 40, .reasoning = 5, .cache = .{ .read = 10, .write = 0 } };
    var owner = try Owner.create(io, arena, root, selection);
    defer owner.deinit();
    {
        var first = try owner.begin(arena, .{ .prompt = "hi", .access = .full }, null);
        defer first.dir.close(io);
        try first.bind(test_uuid);
        try first.finish(.{ .output = "ok", .usage = .{ .turn = baseline, .session_total = baseline } });
    }
    try testing.expectEqualDeep(baseline, owner.session.session_total.?);
    {
        var second = try owner.begin(arena, .{ .prompt = "stop", .access = .full }, null);
        defer second.dir.close(io);
        const kept = second.run.usage.session_total orelse second.owner.session.session_total;
        try second.fail(error.TurnInterrupted, .{ .refused = kept });
    }
    const saved = try readSession(io, gpa, arena, owner.dir, owner.session.id);
    try testing.expect(saved.pending == null);
    try testing.expectEqualDeep(baseline, saved.session_total.?);
}
