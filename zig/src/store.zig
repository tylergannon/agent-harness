//! One invocation owns the lock, decoded strings and paths until the turn returns.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = agent.codec.Codec;
const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);

pub const Provider = enum { codex, claude };
pub const Selection = struct {
    provider: Provider,
    transport: std.meta.Tag(agent.AgentHarness),
    provider_home: []const u8,
    workdir: []const u8,
    model: ?[]const u8,
    effort: ?agent.Effort,
};

pub const Release = enum { none, archived, local, unconfirmed };

pub const Session = struct {
    version: u8 = 1,
    id: []const u8,
    selection: Selection,
    native_id: ?[]const u8 = null,
    session_total: ?agent.Tokens = null,
    pending: ?[]const u8 = null,
    state: enum { open, closing, closed } = .open,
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

/// Reads and validates `session.json` in a session directory. The result
/// belongs to `arena`; `gpa` only holds the file while it is decoded.
fn readSession(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, id: []const u8) !Session {
    const bytes = try dir.readFileAlloc(io, "session.json", gpa, .unlimited);
    defer gpa.free(bytes);
    const session = try Codec(Session).decode(arena, bytes, null);
    if (session.version != 1 or !std.mem.eql(u8, id, session.id)) return error.InvalidSession;
    if ((session.selection.provider == .codex) != (session.selection.transport == .codex_exec)) return error.InvalidSession;
    if (session.pending) |run_id| if (!validId(run_id, "run_")) return error.InvalidRunId;
    if (session.native_id) |native| _ = try agent.nativeId(native);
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
    try line(&writer.interface, value);
    try file.file.sync(io);
    try file.replace(io);
}

pub const Owner = struct {
    io: Io,
    dir: Io.Dir,
    lock: Io.File,
    session: Session,
    /// Backs `session.native_id` once a turn binds. Keep the owner in place after that.
    binding: [36]u8 = undefined,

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
        return .{ .io = io, .dir = dir, .lock = lock, .session = .{ .id = id, .selection = selection } };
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

    pub fn retire(self: *Owner, environ_map: ?*const std.process.Environ.Map) !void {
        const s = &self.session;
        if (s.state == .closed) return;
        var uncertain = s.pending != null or s.native_id == null;
        if (s.selection.provider == .codex) {
            if (s.native_id) |id| {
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
        } else s.release = .local;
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
        self.owner.binding = try agent.nativeId(native);
        self.owner.session.native_id = &self.owner.binding;
        try self.owner.checkpoint();
    }

    pub fn finish(self: *Attempt, result: agent.Result) !void {
        self.run.output = result.output;
        self.run.usage = result.usage;
        try self.publish();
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
        if (self.owner.session.native_id == null) {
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
