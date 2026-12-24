//! Read-only discovery of saved sessions, catalog models and configured roles.
//!
//! Nothing here waits for a session's `owner.lock`, so a running turn never
//! blocks a reader. A session with a pending turn has its lock probed, which
//! tells a running turn from one whose process is gone. The store replaces its
//! files atomically, so each read sees one whole checkpoint. A listing reads
//! one `session.json` per session and is not a snapshot across sessions.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const Filter = agent.worktree.Filter;

pub const SessionState = store.State;

/// `interrupted` means that the latest turn was stopped before it ended.
pub const Status = enum { running, idle, interrupted, closed };

pub const SessionSummary = struct {
    id: []const u8,
    state: SessionState,
    release: store.Release,
    provider: store.Provider,
    transport: store.Transport,
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    workdir: []const u8,
    /// The top of the worktree that `workdir` is in, or `workdir` outside Git.
    worktree: []const u8,
    /// The Git common directory shared by the repository's worktrees.
    repo: ?[]const u8 = null,
    /// The ID of a turn that has not settled.
    pending: ?[]const u8 = null,
    native_bound: bool,
    created_ms: ?i64 = null,
    /// When the last turn of a closed session ended. The store does not record
    /// when the session itself was closed.
    closed_ms: ?i64 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionList = struct { sessions: []const SessionSummary };

pub const SessionRow = struct {
    id: []const u8,
    status: Status,
    provider: Catalog.Route,
    model: ?[]const u8,
    created: ?[]const u8,
    workdir: []const u8,
};

pub const SessionTable = struct { sessions: []const SessionRow };

/// The same sessions in the same order: `list` for JSON, `table` for text.
pub const Sessions = struct { list: SessionList, table: SessionTable };

/// The latest turn. `ended_ms` and `outcome` are null while it has not settled.
pub const TurnSummary = struct {
    run_id: []const u8,
    access: agent.Access,
    started_ms: i64,
    ended_ms: ?i64 = null,
    outcome: ?store.Outcome = null,
    diagnostic: ?[]const u8 = null,
    /// The provider's own failure message.
    detail: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// What a running turn was last seen doing, from its advisory `progress.json`.
pub const Progress = store.Progress;

pub const SessionInspection = struct {
    status: Status,
    /// Present while a turn runs and its advisory progress file can be read.
    progress: ?Progress = null,
    session: SessionSummary,
    provider_home: []const u8,
    native_id: ?[]const u8 = null,
    session_total: ?agent.Tokens = null,
    forked_from: ?[]const u8 = null,
    /// Finished turns.
    turn_count: usize,
    /// The first prompt.
    asked: ?[]const u8 = null,
    latest_turn: ?TurnSummary = null,
    /// The latest answer in full, when the latest turn completed with one.
    answer: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// One session as the home view lists it.
pub const HomeSession = struct {
    id: []const u8,
    provider: Catalog.Route,
    model: ?[]const u8,
    /// Absolute.
    workdir: []const u8,
    status: Status,
    /// The access of the latest turn, which a resume command repeats.
    access: agent.Access,
    /// The first prompt on one line, shortened. Null for a session that never ran.
    asked: ?[]const u8,
    /// How the latest finished turn ended: the first line of its answer, or
    /// else the provider's failure message, or else the outcome's name.
    ended: ?[]const u8,
    /// When the latest turn ended, or when the running one started.
    active_ms: ?i64,
    /// Open, bound to a provider conversation, and with nothing pending.
    resumable: bool,
};

pub const HomeSessions = struct {
    /// All local bindings, including sessions outside the preview.
    native_ids: std.EnumArray(store.Provider, std.StringHashMapUnmanaged(void)) = .initFill(.empty),
    /// Sessions whose turn lock is held, newest first.
    running: []const HomeSession,
    /// Idle sessions that can take another turn, newest first, at most `limit`.
    resumable: []const HomeSession,
    resumable_total: usize,
    /// Sessions that are closed or closing.
    closed: usize,
};

pub const ModelMember = struct {
    version: []const u8,
    provider: Catalog.Route,
    transport: []const u8,
    id: []const u8,
    historical: bool = false,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ModelFamily = struct {
    name: []const u8,
    latest: []const u8,
    active_pin: ?[]const u8 = null,
    members: []const ModelMember,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ModelList = struct { families: []const ModelFamily };

pub const ModelRow = struct {
    family: []const u8,
    version: []const u8,
    id: []const u8,
    provider: Catalog.Route,
    /// The bare family name selects this version.
    default: bool,
};

pub const ModelTable = struct { models: []const ModelRow };

pub const RoleSummary = struct {
    name: []const u8,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    access: ?[]const u8 = null,
    has_tool_filters: bool = false,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const RoleList = struct { roles: []const RoleSummary };

pub const RoleRow = struct {
    name: []const u8,
    model: ?[]const u8,
    effort: ?[]const u8,
    access: ?[]const u8,
};

pub const RoleTable = struct { roles: []const RoleRow };

const Entry = struct {
    session: store.Session,
    status: Status,
    active_ms: ?i64,

    fn before(_: void, a: Entry, b: Entry) bool {
        // Every real timestamp sorts above the stand-in for "never ran".
        const a_ms = a.active_ms orelse std.math.minInt(i64);
        const b_ms = b.active_ms orelse std.math.minInt(i64);
        if (a_ms != b_ms) return a_ms > b_ms;
        return std.mem.lessThan(u8, a.session.id, b.session.id);
    }
};

/// The sessions under `state_root` that `filter` admits, most recently active
/// first. Sessions that never ran come last. Only `session.json` is read for
/// each. A missing store has no sessions.
fn collect(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8, filter: Filter) ![]const Entry {
    const sessions = try openSessions(io, gpa, state_root) orelse return &.{};
    defer sessions.close(io);
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = sessions.iterate();
    while (try iterator.next(io)) |item| {
        if (item.kind != .directory) continue;
        // One damaged session must not hide the healthy ones.
        const dir = sessions.openDir(io, item.name, .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        const entry = readEntry(io, gpa, arena, dir, item.name) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => continue,
        };
        if (filter.admits(entry.session.scope)) try entries.append(arena, entry);
    }
    std.mem.sort(Entry, entries.items, {}, Entry.before);
    return entries.items;
}

/// A session and whether its turn is running. The strings belong to `arena`.
fn readEntry(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, id: []const u8) !Entry {
    // Read again if a turn ends in the meantime, so that the status and the
    // checkpoint belong together.
    for ([_]bool{ false, true }) |again| {
        const session = (try store.load(io, gpa, arena, dir, id)).session;
        const status = try statusOf(io, gpa, dir, session, again) orelse continue;
        const last: ?store.Turn = if (session.turns.len > 0) session.turns[session.turns.len - 1] else null;
        const active_ms: ?i64 = if (session.pending) |pending|
            pending.started_ms
        else if (last) |turn|
            turn.ended_ms
        else if (session.created_ms != 0) session.created_ms else null;
        return .{ .session = session, .status = status, .active_ms = active_ms };
    }
    unreachable;
}

/// Whether a turn is in progress comes from the lock, which the kernel frees
/// however its process ends. Null means that the turn ended after `session`
/// was read, so it has to be read again. The second reading, with `again` set,
/// always has an answer: a turn that is still pending then belongs to a process
/// that died.
fn statusOf(io: Io, gpa: Allocator, dir: Io.Dir, session: store.Session, again: bool) !?Status {
    if (session.state != .open) return .closed;
    if (session.pending == null) {
        const stopped = session.turns.len > 0 and session.turns[session.turns.len - 1].outcome == .interrupted;
        return if (stopped) .interrupted else .idle;
    }
    const lock = try dir.openFile(io, "owner.lock", .{ .follow_symlinks = false });
    defer lock.close(io);
    if (!try lock.tryLock(io, .shared)) return .running;
    if (again) return .interrupted;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const settled = (try store.load(io, gpa, scratch.allocator(), dir, session.id)).session;
    return if (settled.pending != null) .interrupted else null;
}

fn route(transport: store.Transport) Catalog.Route {
    return switch (transport) {
        .codex_exec => .codex,
        .codex_app_server => .@"codex-app-server",
        .claude => .claude,
        .agy => .agy,
        .pi => .pi,
    };
}

fn summarize(session: store.Session) SessionSummary {
    const selection = session.selection;
    const closed = session.state == .closed and session.turns.len > 0;
    return .{
        .id = session.id,
        .state = session.state,
        .release = session.release,
        .provider = selection.provider,
        .transport = selection.transport,
        .model = selection.model,
        .effort = selection.effort,
        .workdir = selection.workdir,
        .worktree = session.scope.root,
        .repo = session.scope.repo,
        .pending = if (session.pending) |pending| pending.run_id else null,
        .native_bound = session.nativeId() != null,
        .created_ms = if (session.created_ms != 0) session.created_ms else null,
        .closed_ms = if (closed) session.turns[session.turns.len - 1].ended_ms else null,
    };
}

/// The sessions that `filter` admits. The result belongs to `arena`.
pub fn listSessions(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8, filter: Filter) !Sessions {
    const entries = try collect(io, gpa, arena, state_root, filter);
    const summaries = try arena.alloc(SessionSummary, entries.len);
    const rows = try arena.alloc(SessionRow, entries.len);
    for (summaries, rows, entries) |*summary, *row, entry| {
        summary.* = summarize(entry.session);
        row.* = .{
            .id = summary.id,
            .status = entry.status,
            .provider = route(summary.transport),
            .model = summary.model,
            .created = try formatTime(arena, summary.created_ms),
            .workdir = summary.workdir,
        };
    }
    return .{ .list = .{ .sessions = summaries }, .table = .{ .sessions = rows } };
}

/// What the home view shows of the sessions that `filter` admits. A missing
/// store has none. The result belongs to `arena`.
pub fn homeSessions(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8, filter: Filter, limit: usize) !HomeSessions {
    const entries = try collect(io, gpa, arena, state_root, filter);
    var running: std.ArrayList(HomeSession) = .empty;
    var resumable: std.ArrayList(HomeSession) = .empty;
    var home: HomeSessions = .{ .running = &.{}, .resumable = &.{}, .resumable_total = 0, .closed = 0 };
    for (entries) |entry| {
        const session = entry.session;
        const last: ?store.Turn = if (session.turns.len > 0) session.turns[session.turns.len - 1] else null;
        if (session.nativeId()) |id| try home.native_ids.getPtr(session.selection.provider).put(arena, id, {});
        const can_resume = session.state == .open and session.nativeId() != null and session.pending == null;
        const list = switch (entry.status) {
            .closed => {
                home.closed += 1;
                continue;
            },
            .running => &running,
            .idle, .interrupted => list: {
                if (!can_resume) continue;
                home.resumable_total += 1;
                if (resumable.items.len == limit) continue;
                break :list &resumable;
            },
        };
        try list.append(arena, .{
            .id = session.id,
            .provider = route(session.selection.transport),
            .model = session.selection.model,
            .workdir = session.selection.workdir,
            .status = entry.status,
            .access = if (session.pending) |pending| pending.access else if (last) |turn| turn.access else .full,
            .asked = if (session.asked.len != 0) try preview(arena, session.asked) else null,
            .ended = if (entry.status == .running) null else if (last) |turn|
                if (turn.outcome == .completed and session.answer_head != null)
                    session.answer_head
                else if (turn.detail orelse turn.error_name) |said|
                    try preview(arena, said)
                else
                    @tagName(turn.outcome)
            else
                null,
            .active_ms = entry.active_ms,
            .resumable = can_resume,
        });
    }
    home.running = running.items;
    home.resumable = resumable.items;
    return home;
}

/// Whether a session's turn is running, by its lock. Null when the session
/// cannot be read.
pub fn sessionStatus(io: Io, gpa: Allocator, state_root: []const u8, id: []const u8) !?Status {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const info = inspectSession(io, gpa, scratch.allocator(), state_root, id) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    return info.status;
}

/// One session, its latest turn and its latest answer. The result belongs to `arena`.
pub fn inspectSession(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8, id: []const u8) !SessionInspection {
    if (!store.validSessionId(id)) return error.InvalidSessionId;
    const sessions = try openSessions(io, gpa, state_root) orelse return error.SessionNotFound;
    defer sessions.close(io);
    const dir = sessions.openDir(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    defer dir.close(io);

    // Read again if a turn ends in the meantime, so that the status and the
    // answer belong together.
    for ([_]bool{ false, true }) |again| {
        const loaded = store.load(io, gpa, arena, dir, id) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return err,
        };
        const session = loaded.session;
        const status = try statusOf(io, gpa, dir, session, again) orelse continue;
        const last: ?store.Turn = if (session.turns.len > 0) session.turns[session.turns.len - 1] else null;
        const settled = if (session.pending) |pending| if (last) |turn| std.mem.eql(u8, turn.run_id, pending.run_id) else false else true;
        return .{
            .status = status,
            .progress = if (status == .running) try store.readProgress(io, gpa, arena, dir) else null,
            .session = summarize(session),
            .provider_home = session.selection.provider_home,
            .native_id = session.nativeId(),
            .session_total = session.session_total,
            .forked_from = session.forked_from,
            .turn_count = session.turns.len,
            .asked = if (session.asked.len != 0) session.asked else null,
            .latest_turn = if (!settled) .{
                .run_id = session.pending.?.run_id,
                .access = session.pending.?.access,
                .started_ms = session.pending.?.started_ms,
            } else if (last) |turn| .{
                .run_id = turn.run_id,
                .access = turn.access,
                .started_ms = turn.started_ms,
                .ended_ms = turn.ended_ms,
                .outcome = turn.outcome,
                .diagnostic = turn.error_name,
                .detail = turn.detail,
            } else null,
            .answer = if (session.answered()) try loaded.answer(io, arena, dir) else null,
        };
    }
    unreachable;
}

const max_preview = 200;

/// `text` on one line, shortened to fit a list.
fn preview(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
    while (words.next()) |word| {
        if (out.items.len != 0) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
        if (out.items.len > max_preview) break;
    }
    if (out.items.len <= max_preview) return out.items;
    const kept = agent.Board.truncateUtf8Prefix(out.items, max_preview);
    return std.fmt.allocPrint(arena, "{s}…", .{kept});
}

/// Every catalog family in catalog order. Aliases are borrowed from `cfg`.
pub fn listModels(gpa: Allocator, arena: Allocator, cfg: *const Config) !ModelList {
    const catalog = try Catalog.load(arena, gpa);
    const families = try arena.alloc(ModelFamily, catalog.families.len);
    for (families, catalog.families) |*family, source| {
        const members = try arena.alloc(ModelMember, source.members.len);
        for (members, source.members) |*member, entry| {
            member.* = .{
                .version = entry.version,
                .provider = entry.provider,
                .transport = switch (entry.provider) {
                    .codex => @tagName(store.Transport.codex_exec),
                    .@"codex-app-server" => @tagName(store.Transport.codex_app_server),
                    else => @tagName(entry.provider),
                },
                .id = entry.id,
                .historical = entry.historical orelse false,
            };
        }
        family.* = .{
            .name = source.name,
            .latest = source.latest,
            .active_pin = if (Config.map(cfg.aliases).get(source.name)) |pin| pin.* else null,
            .members = members,
        };
    }
    return .{ .families = families };
}

/// Configured roles by name. Strings are borrowed from `cfg`.
pub fn listRoles(arena: Allocator, cfg: *const Config) !RoleList {
    const entries = Config.map(cfg.roles).entries;
    const roles = try arena.alloc(RoleSummary, entries.len);
    for (roles, entries) |*role, entry| {
        const value = entry.value;
        role.* = .{
            .name = entry.key,
            .model = Config.nonempty(value.model),
            .effort = Config.nonempty(value.effort),
            .access = Config.nonempty(value.access),
            .has_tool_filters = if (value.tools) |tools| tools.allow != null or tools.deny != null else false,
        };
    }
    std.mem.sort(RoleSummary, roles, {}, struct {
        fn before(_: void, a: RoleSummary, b: RoleSummary) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.before);
    return .{ .roles = roles };
}

/// One row per version. A historical family has no default: its bare name
/// selects nothing.
pub fn modelTable(arena: Allocator, list: ModelList) !ModelTable {
    var rows: std.ArrayList(ModelRow) = .empty;
    for (list.families) |family| {
        const selected = family.active_pin orelse for (family.members) |member| {
            if (std.mem.eql(u8, member.version, family.latest)) break if (member.historical) null else member.id;
        } else null;
        for (family.members) |member| try rows.append(arena, .{
            .family = family.name,
            .version = member.version,
            .id = member.id,
            .provider = member.provider,
            .default = if (selected) |id| std.mem.eql(u8, id, member.id) else false,
        });
    }
    return .{ .models = rows.items };
}

pub fn roleTable(arena: Allocator, list: RoleList) !RoleTable {
    const rows = try arena.alloc(RoleRow, list.roles.len);
    for (rows, list.roles) |*row, role| {
        row.* = .{ .name = role.name, .model = role.model, .effort = role.effort, .access = role.access };
    }
    return .{ .roles = rows };
}

/// One TOON document. A missing value prints as `null`, so rows keep the same
/// columns and a list stays a table.
pub fn writeTable(writer: *Io.Writer, value: anytype) !void {
    try agent.codec.Toon(@TypeOf(value)).encodeWithOptions(writer, value, .{ .absent_as_null = true });
    try writer.writeByte('\n');
    try writer.flush();
}

/// UTC to the second. Null for a missing or pre-1970 time.
pub fn formatTime(arena: Allocator, ms: ?i64) !?[]const u8 {
    const value = ms orelse return null;
    if (value < 0) return null;
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(value, std.time.ms_per_s)) };
    const year = seconds.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = seconds.getDaySeconds();
    return try std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year.year,             month.month.numeric(),    month.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
    });
}

/// Null when no session has been saved under this root.
fn openSessions(io: Io, gpa: Allocator, state_root: []const u8) !?Io.Dir {
    const path = try std.fs.path.join(gpa, &.{ state_root, "zig/sessions" });
    defer gpa.free(path);
    return Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

const testing = std.testing;
const test_selection: store.Selection = .{
    .provider = .claude,
    .transport = .claude,
    .provider_home = "/account",
    .workdir = "/project",
    .model = "claude-fable-5-2",
    .effort = .high,
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// Encodes through the codec and checks the result is one JSON document.
fn encoded(arena: Allocator, value: anytype) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try Json(@TypeOf(value)).encode(&out.writer, value);
    try testing.expect(try std.json.validate(arena, out.written()));
    return out.written();
}

const Fixture = struct {
    tmp: testing.TmpDir,
    scratch: std.heap.ArenaAllocator,
    state: []const u8 = "",
    root: []const u8 = "",

    fn init(self: *Fixture) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .scratch = .init(testing.allocator) };
        const arena = self.scratch.allocator();
        self.state = try self.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        self.root = try std.fs.path.join(arena, &.{ self.state, "zig/sessions" });
    }

    fn deinit(self: *Fixture) void {
        self.scratch.deinit();
        self.tmp.cleanup();
    }

    /// A session in `scope` that has finished one turn.
    fn finished(self: *Fixture, scope: agent.worktree.Identity, prompt: []const u8, answer: []const u8) ![]const u8 {
        const arena = self.scratch.allocator();
        var selection = test_selection;
        selection.workdir = scope.root;
        var owner = try store.Owner.create(testing.io, arena, self.root, selection);
        defer owner.deinit();
        owner.session.scope = scope;
        var attempt = try owner.begin(arena, .{ .prompt = prompt, .access = .workspace }, null);
        try attempt.bind("01234567-89ab-cdef-0123-456789abcdef");
        try attempt.finish(.{ .output = answer, .usage = .{} });
        return owner.session.id;
    }
};

test "reading succeeds while a turn holds the session lock" {
    const io = testing.io;
    const gpa = testing.allocator;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.scratch.allocator();

    var owner = try store.Owner.create(io, arena, f.root, test_selection);
    defer owner.deinit();
    const id = owner.session.id;
    var first = try owner.begin(arena, .{ .prompt = "Write\n  fib.py", .access = .workspace }, null);
    try first.bind("01234567-89ab-cdef-0123-456789abcdef");

    // The lock is really held: the store's own reader is refused.
    try testing.expectError(error.SessionBusy, store.Owner.open(io, arena, gpa, f.root, id));

    const running = try inspectSession(io, gpa, arena, f.state, id);
    try testing.expectEqual(Status.running, running.status);
    try testing.expectEqual(Status.running, (try listSessions(io, gpa, arena, f.state, .all)).table.sessions[0].status);
    try testing.expectEqual(Status.running, (try sessionStatus(io, gpa, f.state, id)).?);
    try testing.expectEqualStrings(first.pending.run_id, running.session.pending.?);
    try testing.expectEqualStrings(first.pending.run_id, running.latest_turn.?.run_id);
    try testing.expect(running.latest_turn.?.ended_ms == null and running.answer == null);
    var home = try homeSessions(io, gpa, arena, f.state, .all, 5);
    try testing.expectEqual(1, home.running.len);
    try testing.expectEqual(0, home.resumable.len);
    try testing.expectEqualStrings("Write fib.py", home.running[0].asked.?);
    try testing.expect(home.running[0].ended == null);
    try testing.expectEqual(agent.Access.workspace, home.running[0].access);

    try first.finish(.{ .output = "Wrote fib.py.\nIt prints ten numbers.", .usage = .{ .session_total = .{
        .input = 3,
        .output = 4,
        .reasoning = 1,
        .cache = .{ .read = 2, .write = 0 },
    } } });

    const list = (try listSessions(io, gpa, arena, f.state, .all)).list;
    try testing.expectEqual(1, list.sessions.len);
    const summary = list.sessions[0];
    try testing.expectEqualStrings(id, summary.id);
    try testing.expectEqual(SessionState.open, summary.state);
    try testing.expect(summary.native_bound and summary.pending == null and summary.closed_ms == null);
    try testing.expectEqual(owner.session.created_ms, summary.created_ms.?);
    try testing.expectEqualStrings("/project", summary.worktree);

    const info = try inspectSession(io, gpa, arena, f.state, id);
    try testing.expectEqual(Status.idle, info.status);
    try testing.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", info.native_id.?);
    try testing.expectEqualStrings("/account", info.provider_home);
    try testing.expectEqual(3, info.session_total.?.input);
    try testing.expectEqual(1, info.turn_count);
    try testing.expectEqualStrings("Write\n  fib.py", info.asked.?);
    try testing.expectEqual(store.Outcome.completed, info.latest_turn.?.outcome.?);
    try testing.expectEqualStrings("Wrote fib.py.\nIt prints ten numbers.", info.answer.?);

    home = try homeSessions(io, gpa, arena, f.state, .all, 5);
    try testing.expectEqual(0, home.running.len);
    try testing.expectEqual(1, home.resumable.len);
    try testing.expectEqualStrings("Wrote fib.py. …", home.resumable[0].ended.?);
    try testing.expect(home.resumable[0].resumable);
    try testing.expectEqual(info.latest_turn.?.ended_ms.?, home.resumable[0].active_ms.?);

    var second = try owner.begin(arena, .{ .prompt = "Run it again", .access = .workspace }, null);
    home = try homeSessions(io, gpa, arena, f.state, .all, 5);
    try testing.expectEqual(1, home.running.len);
    try testing.expect(home.running[0].ended == null);
    try second.finish(.{ .output = "Done", .usage = .{} });
}

test "a failed turn shows its failure, and a turn whose process died is interrupted" {
    const io = testing.io;
    const gpa = testing.allocator;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.scratch.allocator();

    const failed = try f.finished(.{ .root = "/project" }, "Review it", "Looks fine.");
    {
        var owner = try store.Owner.open(io, arena, gpa, f.root, failed);
        defer owner.deinit();
        var attempt = try owner.begin(arena, .{ .prompt = "Again", .access = .full }, null);
        attempt.detail = "You have hit\nyour usage limit.";
        try attempt.fail(error.ClaudeFailed, .{ .refused = null });
    }
    const info = try inspectSession(io, gpa, arena, f.state, failed);
    try testing.expectEqual(Status.idle, info.status);
    try testing.expectEqual(2, info.turn_count);
    try testing.expectEqualStrings("ClaudeFailed", info.latest_turn.?.diagnostic.?);
    // The earlier answer is not how the session last ended.
    try testing.expect(info.answer == null);
    try testing.expectEqualStrings("Review it", info.asked.?);

    const dead = try f.finished(.{ .root = "/project" }, "Start", "Started.");
    {
        var owner = try store.Owner.open(io, arena, gpa, f.root, dead);
        defer owner.deinit();
        _ = try owner.begin(arena, .{ .prompt = "Continue", .access = .full }, null);
    }
    try testing.expectEqual(Status.interrupted, (try sessionStatus(io, gpa, f.state, dead)).?);
    try testing.expect((try inspectSession(io, gpa, arena, f.state, dead)).latest_turn.?.outcome == null);

    const home = try homeSessions(io, gpa, arena, f.state, .all, 5);
    try testing.expectEqual(0, home.running.len);
    // The dead turn left its session pending, so only the other can be resumed.
    try testing.expectEqual(1, home.resumable.len);
    try testing.expectEqualStrings(failed, home.resumable[0].id);
    try testing.expectEqualStrings("You have hit your usage limit.", home.resumable[0].ended.?);
    try testing.expectEqual(agent.Access.full, home.resumable[0].access);
}

test "sessions are listed by worktree, by repository or all together" {
    const io = testing.io;
    const gpa = testing.allocator;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.scratch.allocator();

    const main: agent.worktree.Identity = .{ .root = "/repo", .repo = "/repo/.git" };
    const side: agent.worktree.Identity = .{ .root = "/repo-side", .repo = "/repo/.git" };
    const other: agent.worktree.Identity = .{ .root = "/other", .repo = "/other/.git" };
    const plain: agent.worktree.Identity = .{ .root = "/plain" };
    const in_main = try f.finished(main, "a", "A");
    const in_side = try f.finished(side, "b", "B");
    _ = try f.finished(other, "c", "C");
    const in_plain = try f.finished(plain, "d", "D");
    const closed = try f.finished(main, "e", "E");
    {
        var owner = try store.Owner.open(io, arena, gpa, f.root, closed);
        defer owner.deinit();
        try owner.retire(gpa, null);
    }

    const here = (try listSessions(io, gpa, arena, f.state, .{ .worktree = main })).list.sessions;
    try testing.expectEqual(2, here.len);
    for (here) |session| try testing.expectEqualStrings("/repo", session.worktree);
    const project = (try listSessions(io, gpa, arena, f.state, .{ .repo = main })).table.sessions;
    try testing.expectEqual(3, project.len);
    try testing.expectEqual(5, (try listSessions(io, gpa, arena, f.state, .all)).list.sessions.len);
    const directory = (try listSessions(io, gpa, arena, f.state, .{ .worktree = plain })).list.sessions;
    try testing.expectEqual(1, directory.len);
    try testing.expectEqualStrings(in_plain, directory[0].id);
    try testing.expectEqual(0, (try listSessions(io, gpa, arena, f.state, .{ .worktree = .{ .root = "/plain/sub" } })).list.sessions.len);

    const home = try homeSessions(io, gpa, arena, f.state, .{ .worktree = main }, 5);
    try testing.expectEqual(1, home.resumable.len);
    try testing.expectEqualStrings(in_main, home.resumable[0].id);
    try testing.expectEqual(1, home.closed);
    const sibling = try homeSessions(io, gpa, arena, f.state, .{ .worktree = side }, 5);
    try testing.expectEqualStrings(in_side, sibling.resumable[0].id);
    try testing.expectEqual(0, sibling.closed);
    // The limit shortens the list and not the count.
    const everything = try homeSessions(io, gpa, arena, f.state, .all, 2);
    try testing.expectEqual(2, everything.resumable.len);
    try testing.expectEqual(4, everything.resumable_total);
}

test "a damaged session is left out of the listing but still reported by status" {
    const io = testing.io;
    const gpa = testing.allocator;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.scratch.allocator();

    const healthy = try f.finished(.{ .root = "/project" }, "a", "A");
    const damaged = "session_" ++ @as([32]u8, @splat('d'));
    try f.tmp.dir.createDirPath(io, "zig/sessions/" ++ damaged);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "zig/sessions/" ++ damaged ++ "/session.json", .data = "{" });
    // A directory whose first checkpoint has not been written yet.
    try f.tmp.dir.createDirPath(io, "zig/sessions/session_" ++ @as([32]u8, @splat('e')));

    const list = (try listSessions(io, gpa, arena, f.state, .all)).list.sessions;
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings(healthy, list[0].id);
    if (inspectSession(io, gpa, arena, f.state, damaged)) |_| return error.TestUnexpectedResult else |err| try testing.expect(err != error.SessionNotFound);
    try testing.expect(try sessionStatus(io, gpa, f.state, damaged) == null);
    try testing.expectError(error.SessionNotFound, inspectSession(io, gpa, arena, f.state, "session_" ++ @as([32]u8, @splat('e'))));
}

test "a missing store, an unknown session and a bad ID are distinct" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const id = "session_" ++ @as([32]u8, @splat('0'));

    try testing.expectEqual(0, (try listSessions(io, gpa, arena, state, .all)).list.sessions.len);
    const home = try homeSessions(io, gpa, arena, state, .all, 5);
    try testing.expect(home.running.len == 0 and home.resumable.len == 0 and home.closed == 0);
    try testing.expectError(error.SessionNotFound, inspectSession(io, gpa, arena, state, id));
    try tmp.dir.createDirPath(io, "zig/sessions");
    try testing.expectError(error.SessionNotFound, inspectSession(io, gpa, arena, state, id));
    try tmp.dir.createDirPath(io, "zig/sessions/" ++ id);
    try testing.expectError(error.SessionNotFound, inspectSession(io, gpa, arena, state, id));
    try testing.expectError(error.InvalidSessionId, inspectSession(io, gpa, arena, state, "../evil"));
}

test "models report the alias pin and historical families, and roles sort by name" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const cfg: Config = .{
        .aliases = .{ .entries = &.{.{ .key = "fable", .value = "claude-fable-5-1" }} },
        .roles = .{ .entries = &.{
            .{ .key = "writer", .value = .{ .model = "sol", .effort = "", .tools = .{ .deny = &.{"Bash"} } } },
            .{ .key = "reader", .value = .{ .access = "read-only", .tools = .{} } },
        } },
    };

    const models = try listModels(testing.allocator, arena, &cfg);
    var pinned: usize = 0;
    for (models.families) |family| {
        if (family.active_pin) |pin| {
            try testing.expectEqualStrings("fable", family.name);
            try testing.expectEqualStrings("claude-fable-5-1", pin);
            pinned += 1;
        }
        for (family.members) |member| {
            if (member.provider == .codex) try testing.expectEqualStrings("codex_exec", member.transport);
            if (member.provider == .pi) try testing.expectEqualStrings("pi", member.transport);
        }
    }
    try testing.expectEqual(1, pinned);
    const json = try encoded(arena, models);
    try testing.expect(std.mem.find(u8, json, "\"available\"") == null);

    const roles = (try listRoles(arena, &cfg)).roles;
    try testing.expectEqual(2, roles.len);
    try testing.expectEqualStrings("reader", roles[0].name);
    try testing.expect(!roles[0].has_tool_filters);
    try testing.expectEqualStrings("writer", roles[1].name);
    try testing.expect(roles[1].has_tool_filters);
    try testing.expect(roles[1].effort == null);
}

const sample_session: SessionSummary = .{
    .id = "session_" ++ @as([32]u8, @splat('a')),
    .state = .closed,
    .release = .local,
    .provider = .claude,
    .transport = .claude,
    .model = "claude-fable-5-2",
    .workdir = "/project",
    .worktree = "/project",
    .native_bound = true,
    .created_ms = 0,
    .closed_ms = 86_401_000,
};
const sample_inspection: SessionInspection = .{
    .status = .closed,
    .session = sample_session,
    .provider_home = "/account",
    .turn_count = 1,
    .asked = "Review it.",
    .latest_turn = .{ .run_id = "run_1", .access = .@"read-only", .started_ms = 0, .ended_ms = 1, .outcome = .failed, .diagnostic = "ClaudeFailed" },
};
const sample_models: ModelList = .{ .families = &.{
    .{
        .name = "fable",
        .latest = "5.2",
        .members = &.{.{ .version = "5.2", .provider = .claude, .transport = "claude", .id = "claude-fable-5-2" }},
    },
    .{
        .name = "flash",
        .latest = "3.8",
        .members = &.{.{ .version = "3.8", .provider = .agy, .transport = "agy", .id = "gemini-3.8-flash-medium", .historical = true }},
    },
} };
const sample_roles: RoleList = .{ .roles = &.{.{ .name = "reader", .access = "read-only", .has_tool_filters = true }} };

test "discovery results encode and decode through the codec" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    inline for (.{
        .{ SessionList{ .sessions = &.{sample_session} }, "{\"sessions\":[{\"id\":\"session_" },
        .{ sample_inspection, "\"latest_turn\":{\"run_id\":\"run_1\"" },
        .{ sample_models, "\"id\":\"claude-fable-5-2\"" },
        .{ sample_roles, "\"has_tool_filters\":true" },
    }) |case| {
        const T = @TypeOf(case[0]);
        const json = try encoded(arena, case[0]);
        try expectContains(json, case[1]);
        // Types without unbounded arrays have an inline workspace.
        var ws: Json(T).Workspace = if (@hasDecl(Json(T).Workspace, "init")) .init(testing.allocator) else .{};
        defer ws.deinit();
        const decoded = try Json(T).decodeWithWorkspace(arena, &ws, json, null);
        try testing.expectEqualStrings(json, try encoded(arena, decoded));
    }
}

test "lists print as tables, with nulls keeping the columns" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var out: Io.Writer.Allocating = .init(arena);

    try writeTable(&out.writer, SessionTable{ .sessions = &.{
        .{ .id = "session_a", .status = .running, .provider = .claude, .model = "claude-fable-5-2", .created = try formatTime(arena, 86_401_000), .workdir = "/project" },
        .{ .id = "session_b", .status = .idle, .provider = .codex, .model = null, .created = null, .workdir = "/project" },
    } });
    try testing.expectEqualStrings(
        \\sessions[2]{id,status,provider,model,created,workdir}:
        \\  session_a,running,claude,claude-fable-5-2,"1970-01-02T00:00:01Z",/project
        \\  session_b,idle,codex,null,null,/project
        \\
    , out.written());
    out.clearRetainingCapacity();
    try writeTable(&out.writer, try modelTable(arena, sample_models));
    try testing.expectEqualStrings(
        \\models[2]{family,version,id,provider,default}:
        \\  fable,"5.2",claude-fable-5-2,claude,true
        \\  flash,"3.8",gemini-3.8-flash-medium,agy,false
        \\
    , out.written());
    out.clearRetainingCapacity();
    try writeTable(&out.writer, try roleTable(arena, sample_roles));
    try testing.expectEqualStrings("roles[1]{name,model,effort,access}:\n  reader,null,null,read-only\n", out.written());
}

test "inspectSession reads progress.json only while the turn lock is held" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const sessions_root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });

    var owner = try store.Owner.create(io, arena, sessions_root, test_selection);
    const id = owner.session.id;
    _ = try owner.begin(arena, .{ .prompt = "build it", .access = .full }, null);
    try store.writeProgress(io, owner.dir, .{ .last_event_ms = 42_000, .doing = "running Bash: zig build" });

    const running = try inspectSession(io, gpa, arena, state, id);
    try testing.expectEqual(Status.running, running.status);
    try testing.expectEqual(@as(i64, 42_000), running.progress.?.last_event_ms);
    try testing.expectEqualStrings("running Bash: zig build", running.progress.?.doing.?);

    // Simulate a crash leaving a stale progress.json behind after the lock drops.
    owner.deinit();
    const dead = try inspectSession(io, gpa, arena, state, id);
    try testing.expectEqual(Status.interrupted, dead.status);
    try testing.expect(dead.progress == null);
}
