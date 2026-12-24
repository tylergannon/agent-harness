//! One invocation owns the lock, decoded strings and paths until the turn returns.
//!
//! A session directory holds `session.json`, the latest answer in `answer`, the
//! turn lock `owner.lock` and, while a turn runs, its control socket pointer.
//! The provider keeps the transcript. Pi has no other store, so its history
//! stays here too.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const Identity = agent.worktree.Identity;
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

pub const Outcome = enum { completed, failed, interrupted, unknown };

/// One finished turn. The answer itself is not here: only the latest one is
/// kept, in the session's `answer` file.
pub const Turn = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    run_id: []const u8,
    started_ms: i64,
    ended_ms: i64,
    outcome: Outcome,
    access: agent.Access,
    /// Our name for the failure.
    error_name: ?[]const u8 = null,
    /// The provider's own failure message.
    detail: ?[]const u8 = null,
};

/// The turn in progress, or one whose process died or whose outcome is unknown.
pub const Pending = struct {
    run_id: []const u8,
    started_ms: i64,
    access: agent.Access,
};

pub const State = enum { open, closing, closed };

/// Advisory state of a running turn, written to `progress.json` without fsync
/// and deleted when the turn ends.
pub const Progress = struct {
    /// When the provider last reported a step, tool, text or reasoning event.
    last_event_ms: i64,
    /// The tool that is running, or else the latest thing the model did. Null
    /// before the provider has reported a step.
    doing: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Session = struct {
    version: u8 = 3,
    id: []const u8,
    selection: Selection,
    continuation: Continuation,
    session_total: ?agent.Tokens = null,
    pending: ?Pending = null,
    state: State = .open,
    release: Release = .none,
    /// The worktree of `selection.workdir`, resolved when the session was created.
    scope: Identity,
    created_ms: i64,
    forked_from: ?[]const u8 = null,
    /// The first prompt. Empty until the first turn begins.
    asked: []const u8 = "",
    turns: []const Turn = &.{},
    /// The first line of the `answer` file.
    answer_head: ?[]const u8 = null,

    pub fn nativeId(self: Session) ?[]const u8 {
        return self.continuation.nativeId();
    }

    pub fn transport(self: Session) Transport {
        return self.continuation.transport();
    }

    /// The latest answer belongs to the latest turn, and that turn is over.
    pub fn answered(self: Session) bool {
        if (self.pending != null or self.turns.len == 0) return false;
        return self.turns[self.turns.len - 1].outcome == .completed;
    }
};

/// `session.json` as written while each run had its own directory.
const SessionV2 = struct {
    version: u8,
    id: []const u8,
    selection: Selection,
    continuation: Continuation,
    session_total: ?agent.Tokens = null,
    pending: ?[]const u8 = null,
    state: State = .open,
    release: Release = .none,
};

/// `session.json` as written before continuations were typed.
const SessionV1 = struct {
    version: u8,
    id: []const u8,
    selection: Selection,
    native_id: ?[]const u8 = null,
    session_total: ?agent.Tokens = null,
    pending: ?[]const u8 = null,
    state: State = .open,
    release: Release = .none,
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

pub fn validSessionId(id: []const u8) bool {
    return validId(id, "session_");
}

fn decodeAs(comptime T: type, arena: Allocator, gpa: Allocator, bytes: []const u8) !T {
    const Workspace = Json(T).Workspace;
    var ws: Workspace = if (@hasDecl(Workspace, "init")) .init(gpa) else .{};
    defer ws.deinit();
    return Json(T).decodeWithWorkspace(arena, &ws, bytes, null);
}

/// Decodes any version of `session.json`. An older record comes back with
/// `version` 2 and without what its run directories hold, which `load` adds.
/// The result belongs to `arena`.
pub fn decodeSession(arena: Allocator, gpa: Allocator, bytes: []const u8) !Session {
    const session: Session = if (decodeAs(Session, arena, gpa, bytes)) |v3| v3: {
        if (v3.version != 3) return error.InvalidSession;
        break :v3 v3;
    } else |err3| older: {
        if (err3 == error.OutOfMemory) return error.OutOfMemory;
        const old: SessionV2 = if (decodeAs(SessionV2, arena, gpa, bytes)) |v2| v2: {
            if (v2.version != 2) return error.InvalidSession;
            break :v2 v2;
        } else |err2| v1: {
            if (err2 == error.OutOfMemory) return error.OutOfMemory;
            const v1 = try decodeAs(SessionV1, arena, gpa, bytes);
            if (v1.version != 1) return error.InvalidSession;
            break :v1 .{
                .version = 2,
                .id = v1.id,
                .selection = v1.selection,
                .continuation = .init(v1.selection.transport, v1.native_id),
                .session_total = v1.session_total,
                .pending = v1.pending,
                .state = v1.state,
                .release = v1.release,
            };
        };
        break :older .{
            .version = 2,
            .id = old.id,
            .selection = old.selection,
            .continuation = old.continuation,
            .session_total = old.session_total,
            .pending = if (old.pending) |run_id| .{ .run_id = run_id, .started_ms = 0, .access = .full } else null,
            .state = old.state,
            .release = old.release,
            .scope = .{ .root = old.selection.workdir },
            .created_ms = 0,
        };
    };
    if (!validProviderTransport(session.selection.provider, session.selection.transport)) return error.InvalidSession;
    if (session.transport() != session.selection.transport) return error.InvalidSession;
    if (session.nativeId()) |native| try validateBinding(session.transport(), native);
    return session;
}

/// A session as any release saved it, in the current layout.
pub const Loaded = struct {
    session: Session,
    /// Set when the session still has run directories on disk. `Owner.open`
    /// rewrites such a session in the current layout.
    legacy: ?struct {
        /// The answer of the latest completed run.
        answer: ?[]const u8,
    } = null,

    /// The latest answer in full, or null when no turn has completed.
    pub fn answer(self: Loaded, io: Io, arena: Allocator, dir: Io.Dir) !?[]const u8 {
        if (self.legacy) |old| return old.answer;
        return dir.readFileAlloc(io, "answer", arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }
};

/// Reads and validates the session in `dir`. The result belongs to `arena`;
/// `gpa` holds files and decode workspaces temporarily.
pub fn load(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, id: []const u8) !Loaded {
    const bytes = try dir.readFileAlloc(io, "session.json", gpa, .unlimited);
    defer gpa.free(bytes);
    var session = try decodeSession(arena, gpa, bytes);
    if (!std.mem.eql(u8, id, session.id)) return error.InvalidSession;
    if (session.pending) |pending| if (!validId(pending.run_id, "run_")) return error.InvalidRunId;
    if (session.version == 3) return .{ .session = session };
    const answer = try foldLegacyRuns(io, gpa, arena, dir, &session);
    session.version = 3;
    return .{ .session = session, .legacy = .{ .answer = answer } };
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
    return (try load(io, gpa, arena, dir, id)).session;
}

/// `runs/<id>/run.json` as any release wrote it. Early records lack
/// `diagnostic_details` and `usage.models`, and the codec only lets an optional
/// field be absent.
const LegacyRun = struct {
    version: u8,
    id: []const u8,
    session_id: []const u8,
    forked_from: ?[]const u8 = null,
    selection: Selection,
    prompt: []const u8,
    access: agent.Access,
    idle_timeout_ms: ?i64 = null,
    schema_path: ?[]const u8 = null,
    started_ms: i64,
    finished_ms: ?i64 = null,
    output: ?[]const u8 = null,
    diagnostic: ?[]const u8 = null,
    diagnostic_details: ?[]const []const u8 = null,
    usage: struct {
        models: ?[]const ModelUsage = null,
        turn: ?agent.Tokens = null,
        session_total: ?agent.Tokens = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    storage_warning: bool,
    preamble: ?[]const u8 = null,
    board: ?[]const u8 = null,
    peer: ?[]const u8 = null,

    const ModelUsage = struct {
        model: []const u8,
        tokens: agent.Tokens,
        cost_usd: ?f64 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    };

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub fn wasStopped(error_name: ?[]const u8) bool {
    const name = error_name orelse return false;
    for ([_]anyerror{ error.TurnInterrupted, error.Cancelled, error.Canceled }) |err| {
        if (std.mem.eql(u8, name, @errorName(err))) return true;
    }
    return false;
}

/// The first nonblank line, with a marker when more text follows it.
fn answerHead(answer: []const u8, buffer: *[max_answer_head]u8) ?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, answer, "\r\n");
    while (lines.next()) |raw| {
        const text = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (text.len == 0) continue;
        const suffix = if (std.mem.trim(u8, lines.rest(), &std.ascii.whitespace).len != 0) " …" else "";
        const prefix = agent.Board.truncateUtf8Prefix(text, buffer.len - suffix.len);
        @memcpy(buffer[0..prefix.len], prefix);
        @memcpy(buffer[prefix.len..][0..suffix.len], suffix);
        return buffer[0 .. prefix.len + suffix.len];
    }
    return null;
}

const max_answer_head = 200;

fn dupeOptional(arena: Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |text| try arena.dupe(u8, text) else null;
}

/// Fills in what an older session keeps in its run directories: the first
/// prompt, one record per finished run, and where the session ran. Returns the
/// answer of the latest completed run. A damaged run is skipped.
fn foldLegacyRuns(io: Io, gpa: Allocator, arena: Allocator, session_dir: Io.Dir, session: *Session) !?[]const u8 {
    session.scope = agent.worktree.resolve(io, arena, session.selection.workdir) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        // The directory is gone. The session keeps its exact old path.
        else => .{ .root = session.selection.workdir },
    };
    const dir = session_dir.openDir(io, "runs", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    var turns: std.ArrayList(Turn) = .empty;
    var first_ms: ?i64 = null;
    var answered_ms: ?i64 = null;
    var answer: ?[]const u8 = null;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |item| {
        if (item.kind != .directory) continue;
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const path = try std.fs.path.join(scratch.allocator(), &.{ item.name, "run.json" });
        const bytes = dir.readFileAlloc(io, path, scratch.allocator(), .unlimited) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => continue,
        };
        const run = decodeAs(LegacyRun, scratch.allocator(), gpa, bytes) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        if (run.started_ms < first_ms orelse std.math.maxInt(i64)) {
            first_ms = run.started_ms;
            session.asked = try arena.dupe(u8, run.prompt);
            session.forked_from = try dupeOptional(arena, run.forked_from);
        }
        const unsettled = if (session.pending) |*pending| unsettled: {
            if (!std.mem.eql(u8, pending.run_id, run.id)) break :unsettled false;
            pending.started_ms = run.started_ms;
            pending.access = run.access;
            break :unsettled true;
        } else false;
        // A run with no end is the one in progress, or died with its process.
        const ended_ms = run.finished_ms orelse continue;
        const completed = run.diagnostic == null and run.output != null;
        if (completed and run.started_ms >= answered_ms orelse run.started_ms) {
            answered_ms = run.started_ms;
            answer = try arena.dupe(u8, run.output.?);
        }
        const details = run.diagnostic_details orelse &.{};
        try turns.append(arena, .{
            .run_id = try arena.dupe(u8, run.id),
            .started_ms = run.started_ms,
            .ended_ms = ended_ms,
            .outcome = if (completed) .completed else if (wasStopped(run.diagnostic)) .interrupted else if (unsettled) .unknown else .failed,
            .access = run.access,
            .error_name = try dupeOptional(arena, run.diagnostic),
            .detail = if (details.len > 0) try arena.dupe(u8, details[details.len - 1]) else null,
        });
    }
    std.mem.sort(Turn, turns.items, {}, struct {
        fn before(_: void, a: Turn, b: Turn) bool {
            if (a.started_ms != b.started_ms) return a.started_ms < b.started_ms;
            return std.mem.lessThan(u8, a.run_id, b.run_id);
        }
    }.before);
    session.turns = turns.items;
    session.created_ms = first_ms orelse 0;
    var head: [max_answer_head]u8 = undefined;
    session.answer_head = if (answer) |text| try dupeOptional(arena, answerHead(text, &head)) else null;
    return answer;
}

pub fn line(writer: *Io.Writer, value: anytype) !void {
    try Json(@TypeOf(value)).encode(writer, value);
    try writer.writeByte('\n');
    try writer.flush();
}

/// Replaces `name` with what `write` produces, so a reader sees the old file or
/// the whole new one.
fn replaceFile(io: Io, dir: Io.Dir, name: []const u8, context: anytype, comptime write: fn (@TypeOf(context), *Io.Writer) anyerror!void) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = private_file });
    defer file.deinit(io);
    var buf: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buf);
    write(context, &writer.interface) catch |err| return if (err == error.WriteFailed) writer.err orelse err else err;
    try file.file.sync(io);
    try file.replace(io);
}

pub fn save(io: Io, dir: Io.Dir, name: []const u8, value: anytype) !void {
    return replaceFile(io, dir, name, value, struct {
        fn write(v: @TypeOf(value), writer: *Io.Writer) anyerror!void {
            return line(writer, v);
        }
    }.write);
}

fn saveAnswer(io: Io, dir: Io.Dir, answer: []const u8) !void {
    return replaceFile(io, dir, "answer", answer, struct {
        fn write(text: []const u8, writer: *Io.Writer) anyerror!void {
            try writer.writeAll(text);
            try writer.flush();
        }
    }.write);
}

/// Atomically updates `progress.json` without fsync. Advisory only.
pub fn writeProgress(io: Io, dir: Io.Dir, progress: Progress) !void {
    var file = try dir.createFileAtomic(io, "progress.json", .{ .replace = true, .permissions = private_file });
    defer file.deinit(io);
    var buf: [1024]u8 = undefined;
    var writer = file.file.writer(io, &buf);
    line(&writer.interface, progress) catch |err| return if (err == error.WriteFailed) writer.err orelse err else err;
    try file.replace(io);
}

/// Removes the advisory progress file if present.
pub fn clearProgress(io: Io, dir: Io.Dir) void {
    dir.deleteFile(io, "progress.json") catch {};
}

/// Reads `progress.json` when present and valid. Corrupt or missing files
/// return null so advisory progress can never break status inspection.
pub fn readProgress(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir) !?Progress {
    const bytes = dir.readFileAlloc(io, "progress.json", gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    defer gpa.free(bytes);
    return decodeAs(Progress, arena, gpa, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

pub const Owner = struct {
    io: Io,
    dir: Io.Dir,
    lock: Io.File,
    session: Session,
    /// Backs `session.continuation` once a turn binds. Keep the owner in place after that.
    binding: [max_binding]u8 = undefined,
    binding_len: u8 = 0,
    /// Backs `session.answer_head` once a turn finishes.
    head: [max_answer_head]u8 = undefined,

    pub fn create(io: Io, arena: Allocator, root: []const u8, selection: Selection) !Owner {
        const id = try newId(arena, io, "session_");
        const scope = agent.worktree.resolve(io, arena, selection.workdir) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => agent.worktree.Identity{ .root = selection.workdir },
        };
        const sessions = try Io.Dir.cwd().createDirPathOpen(io, root, .{ .permissions = private_dir });
        defer sessions.close(io);
        try sessions.createDir(io, id, private_dir);
        const dir = try sessions.openDir(io, id, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        const lock = try dir.createFile(io, "owner.lock", .{ .exclusive = true, .permissions = private_file });
        errdefer lock.close(io);
        if (!try lock.tryLock(io, .exclusive)) return error.SessionBusy;
        return .{ .io = io, .dir = dir, .lock = lock, .session = .{
            .id = id,
            .selection = selection,
            .continuation = .init(selection.transport, null),
            .scope = scope,
            .created_ms = now(io),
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
        const loaded = try load(io, gpa, arena, dir, id);
        const owner: Owner = .{ .io = io, .dir = dir, .lock = lock, .session = loaded.session };
        if (loaded.legacy) |old| {
            // The run directories go only once everything kept from them is saved.
            if (old.answer) |answer| try saveAnswer(io, dir, answer);
            try owner.checkpoint();
            try dir.deleteTree(io, "runs");
        }
        return owner;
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
        // A closed session has no turn left to settle.
        s.pending = null;
        s.state = .closed;
        try self.checkpoint();
    }

    /// Admits a turn. `turn.prompt` and `parent` are borrowed for as long as
    /// the owner checkpoints.
    pub fn begin(self: *Owner, arena: Allocator, turn: agent.Turn, parent: ?[]const u8) !Attempt {
        const s = &self.session;
        const turns = try arena.alloc(Turn, s.turns.len + 1);
        @memcpy(turns[0..s.turns.len], s.turns);
        if (s.turns.len == 0 and s.pending == null) {
            s.asked = turn.prompt;
            s.forked_from = parent;
        }
        const pending: Pending = .{ .run_id = try newId(arena, self.io, "run_"), .started_ms = now(self.io), .access = turn.access };
        s.pending = pending;
        clearProgress(self.io, self.dir);
        try self.checkpoint();
        return .{ .owner = self, .pending = pending, .turns = turns };
    }
};

pub const Attempt = struct {
    owner: *Owner,
    pending: Pending,
    /// The session's turns, with room for this one at the end.
    turns: []Turn,
    /// The counters the provider has reported so far.
    usage: agent.Usage = .{},
    /// The provider's own failure message, borrowed until the turn is recorded.
    detail: ?[]const u8 = null,
    /// The answer is saved, whether or not the checkpoint after it was.
    answered: bool = false,

    const Delivery = union(enum) {
        not_started,
        /// The provider ended the turn. Retain a usage baseline only when known.
        refused: ?agent.Tokens,
        unknown,
    };

    pub fn bind(self: *Attempt, native: []const u8) !void {
        const owner = self.owner;
        try validateBinding(owner.session.transport(), native);
        // A resumed provider can report the ID it was given from this buffer.
        @memmove(owner.binding[0..native.len], native);
        owner.binding_len = @intCast(native.len);
        owner.session.continuation.bind(owner.binding[0..owner.binding_len]);
        try owner.checkpoint();
    }

    fn record(self: *Attempt, outcome: Outcome, err: ?anyerror) void {
        self.turns[self.turns.len - 1] = .{
            .run_id = self.pending.run_id,
            .started_ms = self.pending.started_ms,
            .ended_ms = now(self.owner.io),
            .outcome = outcome,
            .access = self.pending.access,
            .error_name = if (err) |e| @errorName(e) else null,
            .detail = self.detail,
        };
        self.owner.session.turns = self.turns;
    }

    /// Saves the answer, then the checkpoint that says the turn is over. A
    /// crash in between leaves the delivered answer beside a pending turn.
    pub fn finish(self: *Attempt, result: agent.Result) !void {
        const owner = self.owner;
        self.usage = result.usage;
        try saveAnswer(owner.io, owner.dir, result.output);
        self.answered = true;
        const before = owner.session;
        errdefer owner.session = before;
        self.record(.completed, null);
        var head: [max_answer_head]u8 = undefined;
        owner.session.answer_head = answerHead(result.output, &head);
        owner.session.session_total = result.usage.session_total;
        owner.session.pending = null;
        clearProgress(owner.io, owner.dir);
        try owner.checkpoint();
        if (owner.session.answer_head) |text| {
            @memcpy(owner.head[0..text.len], text);
            owner.session.answer_head = owner.head[0..text.len];
        }
    }

    pub fn fail(self: *Attempt, err: anyerror, delivery: Delivery) !void {
        const session = &self.owner.session;
        const stopped = wasStopped(@errorName(err));
        self.record(if (stopped) .interrupted else if (delivery == .unknown) .unknown else .failed, err);
        // The provider may have acted on a turn of unknown outcome, so it stays pending.
        if (delivery != .unknown) {
            // A provider that refused the turn leaves an existing binding usable.
            session.pending = null;
            if (delivery == .refused) session.session_total = delivery.refused;
            if (session.nativeId() == null) {
                session.state = .closed;
                session.release = if (delivery == .not_started) .local else .unconfirmed;
            }
        }
        clearProgress(self.owner.io, self.owner.dir);
        try self.owner.checkpoint();
    }
};

const testing = std.testing;

test "advisory progress.json round-trips, clears cleanly and ignores corrupt files" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    try testing.expect((try readProgress(io, gpa, arena, tmp.dir)) == null);
    try writeProgress(io, tmp.dir, .{ .last_event_ms = 12345, .doing = "running Bash: zig build" });
    const loaded = (try readProgress(io, gpa, arena, tmp.dir)).?;
    try testing.expectEqual(@as(i64, 12345), loaded.last_event_ms);
    try testing.expectEqualStrings("running Bash: zig build", loaded.doing.?);

    clearProgress(io, tmp.dir);
    try testing.expect((try readProgress(io, gpa, arena, tmp.dir)) == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "progress.json", .data = "{corrupt" });
    try testing.expect((try readProgress(io, gpa, arena, tmp.dir)) == null);
}

test "answer previews mark multiline text and preserve UTF-8 at the byte limit" {
    var buffer: [max_answer_head]u8 = undefined;
    try testing.expectEqualStrings("0 …", answerHead("\r\n 0 \r\n\r\n1\r\n1", &buffer).?);
    try testing.expectEqualStrings("0", answerHead("\n0\r\n  \n", &buffer).?);
    try testing.expect(answerHead(" \r\n\t ", &buffer) == null);
    const wide_line: [70][3]u8 = @splat("界"[0..3].*);
    const wide = try std.fmt.allocPrint(testing.allocator, "{s}\nsecond", .{std.mem.asBytes(&wide_line)});
    defer testing.allocator.free(wide);
    const kept = answerHead(wide, &buffer).?;
    try testing.expectEqualStrings(std.mem.asBytes(&wide_line)[0..195], kept[0..195]);
    try testing.expectEqualStrings(" …", kept[195..]);
    try testing.expect(kept.len <= buffer.len);
}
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
    try Json(@TypeOf(value)).encode(&out.writer, value);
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
            .scope = .{ .root = "/project", .repo = "/project/.git" },
            .created_ms = 7,
            .asked = "Review it.",
            .turns = &.{.{ .run_id = "run_1", .started_ms = 7, .ended_ms = 9, .outcome = .failed, .access = .full, .error_name = "ClaudeFailed" }},
            .session_total = .{ .input = 1, .output = 2, .reasoning = 3, .cache = .{ .read = 4, .write = 5 } },
        });
        try testing.expectStringStartsWith(json, "{\"version\":3,");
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

test "an older session decodes, and damaged records are refused" {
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
            try testing.expectEqualStrings(test_session_id, session.id);
            try testing.expectEqualStrings("/project", session.scope.root);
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

    const good: Session = .{ .id = test_session_id, .selection = testSelection(.claude), .continuation = .init(.claude, test_uuid), .scope = .{ .root = "/project" }, .created_ms = 1 };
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
    const json = try encoded(scratch.allocator(), Session{ .id = test_session_id, .selection = selection, .continuation = .init(.agy, "c"), .scope = .{ .root = "/project" }, .created_ms = 1 });
    try testing.expectError(error.OutOfMemory, decodeSession(testing.failing_allocator, testing.allocator, json));
    const v1 = try v1Json(scratch.allocator(), 1, "codex", "codex_exec", test_uuid);
    try testing.expectError(error.OutOfMemory, decodeSession(testing.failing_allocator, testing.allocator, v1));
}

test "older sessions preserve optional harness args and explicit model and effort nulls" {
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
            try testing.expect(session.selection.model == null and session.selection.effort == null);
            // The next checkpoint writes the current layout.
            const again = try decodeSession(arena, testing.allocator, try encoded(arena, Session{ .id = session.id, .selection = session.selection, .continuation = session.continuation, .scope = session.scope, .created_ms = 0 }));
            try testing.expectEqualDeep(expected, again.selection.harness_args);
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
        const closed = (try load(io, gpa, arena, owner.dir, id)).session;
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
        try first.bind(test_uuid);
        try first.finish(.{ .output = "ok", .usage = .{ .turn = baseline, .session_total = baseline } });
    }
    try testing.expectEqualDeep(baseline, owner.session.session_total.?);
    {
        var second = try owner.begin(arena, .{ .prompt = "stop", .access = .full }, null);
        const kept = second.usage.session_total orelse second.owner.session.session_total;
        try second.fail(error.TurnInterrupted, .{ .refused = kept });
    }
    const saved = (try load(io, gpa, arena, owner.dir, owner.session.id)).session;
    try testing.expect(saved.pending == null);
    try testing.expectEqualDeep(baseline, saved.session_total.?);
}

test "a session keeps the first prompt, one record per turn and only the latest answer" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });

    var owner = try Owner.create(io, arena, root, testSelection(.claude));
    defer owner.deinit();
    {
        var first = try owner.begin(arena, .{ .prompt = "Write fib.py", .access = .workspace }, null);
        try first.bind(test_uuid);
        try first.finish(.{ .output = "\n  Wrote fib.py.  \nIt prints ten numbers.", .usage = .{} });
    }
    {
        var second = try owner.begin(arena, .{ .prompt = "Now run it", .access = .full }, null);
        second.detail = "rate limited";
        try second.fail(error.ClaudeFailed, .{ .refused = null });
    }
    var loaded = try load(io, gpa, arena, owner.dir, owner.session.id);
    try testing.expectEqualStrings("Write fib.py", loaded.session.asked);
    try testing.expectEqual(2, loaded.session.turns.len);
    try testing.expectEqual(Outcome.completed, loaded.session.turns[0].outcome);
    try testing.expectEqual(agent.Access.workspace, loaded.session.turns[0].access);
    try testing.expectEqual(Outcome.failed, loaded.session.turns[1].outcome);
    try testing.expectEqualStrings("ClaudeFailed", loaded.session.turns[1].error_name.?);
    try testing.expectEqualStrings("rate limited", loaded.session.turns[1].detail.?);
    try testing.expect(loaded.session.pending == null);
    // The answer stays, but it is no longer how the session last ended.
    try testing.expect(!loaded.session.answered());
    try testing.expectEqualStrings("Wrote fib.py. …", loaded.session.answer_head.?);
    {
        var third = try owner.begin(arena, .{ .prompt = "Again", .access = .full }, null);
        try third.finish(.{ .output = "0 1 1 2 3 5 8 13 21 34", .usage = .{} });
    }
    loaded = try load(io, gpa, arena, owner.dir, owner.session.id);
    try testing.expect(loaded.session.answered());
    try testing.expectEqualStrings("Write fib.py", loaded.session.asked);
    try testing.expectEqualStrings("0 1 1 2 3 5 8 13 21 34", (try loaded.answer(io, arena, owner.dir)).?);

    // Nothing else is kept: no run directories and no event log.
    var names: std.ArrayList([]const u8) = .empty;
    const listing = try owner.dir.openDir(io, ".", .{ .iterate = true });
    defer listing.close(io);
    var iterator = listing.iterate();
    while (try iterator.next(io)) |item| try names.append(arena, try arena.dupe(u8, item.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "answer", "owner.lock", "session.json" }), names.items);

    // A turn of unknown outcome is recorded and stays pending until the session closes.
    {
        var fourth = try owner.begin(arena, .{ .prompt = "More", .access = .full }, null);
        try fourth.fail(error.ProviderTerminated, .unknown);
    }
    try testing.expect(owner.session.pending != null);
    try testing.expectEqual(Outcome.unknown, owner.session.turns[3].outcome);
    try owner.retire(gpa, null);
    const closed = (try load(io, gpa, arena, owner.dir, owner.session.id)).session;
    try testing.expect(closed.state == .closed and closed.pending == null);
}

test "a session with run directories reads as before and is rewritten when next opened" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });

    const run_a = "run_" ++ @as([32]u8, @splat('a'));
    const run_b = "run_" ++ @as([32]u8, @splat('b'));
    const run_c = "run_" ++ @as([32]u8, @splat('c'));
    const selection = "{\"provider\":\"claude\",\"transport\":\"claude\",\"provider_home\":\"/account\",\"workdir\":\"/gone\",\"model\":null,\"effort\":null}";
    const base = try std.fs.path.join(arena, &.{ "zig/sessions", test_session_id });
    try tmp.dir.createDirPath(io, base);
    const dir = try tmp.dir.openDir(io, base, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "owner.lock", .data = "" });
    try dir.writeFile(io, .{ .sub_path = "session.json", .data = "{\"version\":2,\"id\":\"" ++ test_session_id ++ "\",\"selection\":" ++ selection ++
        ",\"continuation\":{\"type\":\"claude\",\"session_id\":\"" ++ test_uuid ++ "\"},\"session_total\":null,\"pending\":null,\"state\":\"open\",\"release\":\"none\"}" });
    inline for (.{
        // The oldest record predates diagnostic details and board metadata.
        .{ run_a, "\"prompt\":\"first\",\"access\":\"workspace\",\"idle_timeout_ms\":null,\"schema_path\":null,\"started_ms\":10,\"finished_ms\":20,\"output\":\"one\",\"diagnostic\":null,\"usage\":{\"turn\":null,\"session_total\":null},\"storage_warning\":false" },
        .{ run_b, "\"prompt\":\"second\",\"access\":\"full\",\"idle_timeout_ms\":1,\"schema_path\":null,\"started_ms\":30,\"finished_ms\":40,\"output\":\"two\\nlines\",\"diagnostic\":null,\"diagnostic_details\":[],\"usage\":{\"turn\":null,\"session_total\":null},\"storage_warning\":false,\"board\":\"b\",\"peer\":\"p\",\"preamble\":\"x\"" },
        .{ run_c, "\"prompt\":\"third\",\"access\":\"full\",\"idle_timeout_ms\":1,\"schema_path\":null,\"started_ms\":50,\"finished_ms\":60,\"output\":null,\"diagnostic\":\"TurnInterrupted\",\"diagnostic_details\":[\"stopped by user\"],\"usage\":{\"turn\":null,\"session_total\":null},\"storage_warning\":false" },
    }) |run| {
        try dir.createDirPath(io, "runs/" ++ run[0]);
        try dir.writeFile(io, .{ .sub_path = "runs/" ++ run[0] ++ "/run.json", .data = "{\"version\":1,\"id\":\"" ++ run[0] ++ "\",\"session_id\":\"" ++ test_session_id ++
            "\",\"forked_from\":null,\"selection\":" ++ selection ++ "," ++ run[1] ++ "}" });
        try dir.writeFile(io, .{ .sub_path = "runs/" ++ run[0] ++ "/events.jsonl", .data = "{}\n" });
    }
    try dir.createDirPath(io, "runs/damaged");
    try dir.writeFile(io, .{ .sub_path = "runs/damaged/run.json", .data = "{" });

    const before = try load(io, gpa, arena, dir, test_session_id);
    try testing.expect(before.legacy != null);
    try testing.expectEqualStrings("first", before.session.asked);
    try testing.expectEqual(10, before.session.created_ms);
    try testing.expectEqualStrings("/gone", before.session.scope.root);
    try testing.expect(before.session.scope.repo == null);
    try testing.expectEqual(3, before.session.turns.len);
    try testing.expectEqual(Outcome.interrupted, before.session.turns[2].outcome);
    try testing.expectEqualStrings("stopped by user", before.session.turns[2].detail.?);
    try testing.expectEqualStrings("two …", before.session.answer_head.?);
    try testing.expectEqualStrings("two\nlines", (try before.answer(io, arena, dir)).?);

    {
        var owner = try Owner.open(io, arena, gpa, root, test_session_id);
        defer owner.deinit();
        try testing.expectEqual(3, owner.session.turns.len);
    }
    try testing.expectError(error.FileNotFound, dir.statFile(io, "runs", .{}));
    const after = try load(io, gpa, arena, dir, test_session_id);
    try testing.expect(after.legacy == null);
    try testing.expectEqualStrings("first", after.session.asked);
    try testing.expectEqual(3, after.session.turns.len);
    try testing.expectEqualStrings("two\nlines", (try after.answer(io, arena, dir)).?);
}
