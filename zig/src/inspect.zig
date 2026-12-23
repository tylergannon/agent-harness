//! Read-only discovery of saved sessions, catalog models and configured roles.
//!
//! Nothing here takes or touches a session's `owner.lock`, so a running turn
//! never blocks a reader. The store replaces its JSON files atomically, so each
//! read sees one whole checkpoint. A listing is not a snapshot across files.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = agent.codec.Codec;

pub const SessionState = enum { open, closing, closed };

pub const SessionSummary = struct {
    id: []const u8,
    state: SessionState,
    release: store.Release,
    provider: store.Provider,
    transport: store.Transport,
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    workdir: []const u8,
    pending: ?[]const u8 = null,
    native_bound: bool,
    /// When the first run started.
    created_ms: ?i64 = null,
    /// The last run activity of a closed session. The store does not record
    /// when the session itself was closed.
    closed_ms: ?i64 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionList = struct { sessions: []const SessionSummary };

pub const RunSummary = struct {
    id: []const u8,
    forked_from: ?[]const u8 = null,
    access: agent.Access,
    started_ms: i64,
    finished_ms: ?i64 = null,
    diagnostic: ?[]const u8 = null,
    output_bytes: usize = 0,
    has_output: bool = false,
    storage_warning: bool = false,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionInspection = struct {
    session: SessionSummary,
    provider_home: []const u8,
    native_id: ?[]const u8 = null,
    session_total: ?agent.Tokens = null,
    run_count: usize,
    latest_run: ?RunSummary = null,

    pub const json_schema = .{ .require_nullable_fields = false };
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

pub const RoleSummary = struct {
    name: []const u8,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    access: ?[]const u8 = null,
    has_tool_filters: bool = false,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const RoleList = struct { roles: []const RoleSummary };

/// Sessions under `state_root`, most recently active first. Sessions that never
/// ran come last. The result belongs to `arena`.
pub fn listSessions(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8) !SessionList {
    const sessions = try openSessions(io, gpa, state_root) orelse return .{ .sessions = &.{} };
    defer sessions.close(io);
    var reader: Reader = .init(io, gpa);
    defer reader.deinit();

    const Entry = struct {
        summary: SessionSummary,
        last_active_ms: ?i64,

        fn before(_: void, a: @This(), b: @This()) bool {
            // Every real timestamp sorts above the stand-in for "never ran".
            const a_ms = a.last_active_ms orelse std.math.minInt(i64);
            const b_ms = b.last_active_ms orelse std.math.minInt(i64);
            if (a_ms != b_ms) return a_ms > b_ms;
            return std.mem.lessThan(u8, a.summary.id, b.summary.id);
        }
    };
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);

    var iterator = sessions.iterate();
    while (try iterator.next(io)) |item| {
        if (item.kind != .directory) continue;
        // One damaged session must not hide the healthy ones.
        const dir, const session = reader.open(sessions, item.name) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => continue,
        } orelse continue;
        defer dir.close(io);
        var summary = try summarize(arena, session);
        const activity = try reader.runs(dir, null);
        summary.created_ms = activity.first_started_ms;
        if (summary.state == .closed) summary.closed_ms = activity.last_active_ms;
        try entries.append(gpa, .{ .summary = summary, .last_active_ms = activity.last_active_ms });
    }

    std.mem.sort(Entry, entries.items, {}, Entry.before);
    const summaries = try arena.alloc(SessionSummary, entries.items.len);
    for (summaries, entries.items) |*summary, entry| summary.* = entry.summary;
    return .{ .sessions = summaries };
}

/// One session and its latest run. The result belongs to `arena`.
pub fn inspectSession(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8, id: []const u8) !SessionInspection {
    if (!validSessionId(id)) return error.InvalidSessionId;
    const sessions = try openSessions(io, gpa, state_root) orelse return error.SessionNotFound;
    defer sessions.close(io);
    const dir = sessions.openDir(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    defer dir.close(io);
    var reader: Reader = .init(io, gpa);
    defer reader.deinit();

    const session = try reader.session(dir, id) orelse return error.SessionNotFound;
    var info: SessionInspection = .{
        .session = try summarize(arena, session),
        .provider_home = try arena.dupe(u8, session.selection.provider_home),
        .native_id = try dupeOptional(arena, session.nativeId()),
        .session_total = session.session_total,
        .run_count = 0,
    };
    var latest: Latest = .{ .arena = .init(gpa) };
    defer latest.arena.deinit();
    const activity = try reader.runs(dir, &latest);
    info.session.created_ms = activity.first_started_ms;
    if (info.session.state == .closed) info.session.closed_ms = activity.last_active_ms;
    info.run_count = activity.count;
    if (latest.run) |run| {
        var owned = run;
        owned.id = try arena.dupe(u8, run.id);
        owned.forked_from = try dupeOptional(arena, run.forked_from);
        owned.diagnostic = try dupeOptional(arena, run.diagnostic);
        info.latest_run = owned;
    }
    return info;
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

pub fn formatSessions(writer: *Io.Writer, list: SessionList) !void {
    if (list.sessions.len == 0) try writer.writeAll("No sessions.\n");
    for (list.sessions) |session| {
        try writer.print("{s}  {t}  {t}  {s}", .{ session.id, session.state, session.provider, session.model orelse "(provider default)" });
        if (session.effort) |effort| try writer.print("  effort={t}", .{effort});
        if (session.pending) |run| try writer.print("  pending={s}", .{run});
        try writer.writeAll("\n  created ");
        try writeTime(writer, session.created_ms);
        if (session.closed_ms != null) {
            try writer.writeAll("  closed ");
            try writeTime(writer, session.closed_ms);
        }
        try writer.print("  {s}\n", .{session.workdir});
    }
    try writer.flush();
}

pub fn formatInspection(writer: *Io.Writer, info: SessionInspection) !void {
    const session = info.session;
    try writer.print(
        \\Session:       {s}
        \\State:         {t}
        \\Release:       {t}
        \\Provider:      {t} ({t})
        \\Model:         {s}
        \\Effort:        {s}
        \\Workdir:       {s}
        \\Provider home: {s}
        \\Native ID:     {s}
        \\
    , .{
        session.id,
        session.state,
        session.release,
        session.provider,
        session.transport,
        session.model orelse "(provider default)",
        if (session.effort) |effort| @tagName(effort) else "(provider default)",
        session.workdir,
        info.provider_home,
        info.native_id orelse "(not bound)",
    });
    if (session.pending) |run| try writer.print("Pending run:   {s}\n", .{run});
    try writer.writeAll("Created:       ");
    try writeTime(writer, session.created_ms);
    if (session.closed_ms != null) {
        try writer.writeAll("\nClosed:        ");
        try writeTime(writer, session.closed_ms);
    }
    if (info.session_total) |total| {
        try writer.writeAll("\nSession total: ");
        try writer.print("input {d}, output {d}, reasoning {d}, cache read {d}, cache write {d}", .{ total.input, total.output, total.reasoning, total.cache.read, total.cache.write });
    }
    try writer.print("\nRuns:          {d}\n", .{info.run_count});
    if (info.latest_run) |run| {
        try writer.print("Latest run:    {s} ({t})\n  started      ", .{ run.id, run.access });
        try writeTime(writer, run.started_ms);
        try writer.writeAll("\n  finished     ");
        try writeTime(writer, run.finished_ms);
        if (run.has_output) {
            try writer.print("\n  output       {d} bytes\n", .{run.output_bytes});
        } else try writer.writeAll("\n  output       none\n");
        if (run.forked_from) |parent| try writer.print("  forked from  {s}\n", .{parent});
        if (run.diagnostic) |diagnostic| try writer.print("  diagnostic   {s}\n", .{diagnostic});
        if (run.storage_warning) try writer.writeAll("  warning      some run records could not be stored\n");
    }
    try writer.flush();
}

pub fn formatModels(writer: *Io.Writer, list: ModelList) !void {
    for (list.families) |family| {
        const is_historical = for (family.members) |member| {
            if (std.mem.eql(u8, member.version, family.latest)) break member.historical;
        } else false;
        try writer.print("{s} (latest {s})", .{ family.name, family.latest });
        if (is_historical) try writer.writeAll("  [historical — name a version]");
        if (family.active_pin) |pin| try writer.print("  pinned to {s}", .{pin});
        try writer.writeByte('\n');
        for (family.members) |member| {
            try writer.print("  {s}  {s}  {t} via {s}", .{ member.version, member.id, member.provider, member.transport });
            if (member.historical) try writer.writeAll("  [historical]");
            try writer.writeByte('\n');
        }
    }
    try writer.flush();
}

pub fn formatRoles(writer: *Io.Writer, list: RoleList) !void {
    if (list.roles.len == 0) try writer.writeAll("No roles configured.\n");
    for (list.roles) |role| {
        try writer.writeAll(role.name);
        if (role.model) |model| try writer.print("  model={s}", .{model});
        if (role.effort) |effort| try writer.print("  effort={s}", .{effort});
        if (role.access) |access| try writer.print("  access={s}", .{access});
        if (role.has_tool_filters) try writer.writeAll("  [tool filters]");
        try writer.writeByte('\n');
    }
    try writer.flush();
}

/// UTC to the second. A missing or pre-1970 time prints as `-`.
fn writeTime(writer: *Io.Writer, ms: ?i64) !void {
    const value = ms orelse return writer.writeByte('-');
    if (value < 0) return writer.writeByte('-');
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(value, std.time.ms_per_s)) };
    const year = seconds.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = seconds.getDaySeconds();
    try writer.print("{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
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

/// The same shape `store.zig` accepts.
fn validSessionId(id: []const u8) bool {
    const prefix = "session_";
    if (id.len != prefix.len + 32 or !std.mem.startsWith(u8, id, prefix)) return false;
    for (id[prefix.len..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn dupeOptional(arena: Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |text| try arena.dupe(u8, text) else null;
}

/// Copies what a summary keeps. Run times are filled in by the caller.
fn summarize(arena: Allocator, session: store.Session) !SessionSummary {
    const selection = session.selection;
    return .{
        .id = try arena.dupe(u8, session.id),
        .state = switch (session.state) {
            .open => .open,
            .closing => .closing,
            .closed => .closed,
        },
        .release = session.release,
        .provider = selection.provider,
        .transport = selection.transport,
        .model = try dupeOptional(arena, selection.model),
        .effort = selection.effort,
        .workdir = try arena.dupe(u8, selection.workdir),
        .pending = try dupeOptional(arena, session.pending),
        .native_bound = session.nativeId() != null,
    };
}

/// `store.Run` as any release has written it. Early records lack
/// `diagnostic_details` and `usage.models`, and the codec only lets an optional
/// field be absent.
const SavedRun = struct {
    version: u8,
    id: []const u8,
    session_id: []const u8,
    forked_from: ?[]const u8 = null,
    selection: store.Selection,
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
        models: ?[]const LegacyModelUsage = null,
        turn: ?agent.Tokens = null,
        session_total: ?agent.Tokens = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    storage_warning: bool,
    preamble: ?[]const u8 = null,
    board: ?[]const u8 = null,
    peer: ?[]const u8 = null,

    const LegacyModelUsage = struct {
        model: []const u8,
        tokens: agent.Tokens,
        cost_usd: ?f64 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    };

    pub const json_schema = .{ .require_nullable_fields = false };

    comptime {
        for (@typeInfo(store.Run).@"struct".field_names) |name| {
            if (!@hasField(SavedRun, name)) @compileError("SavedRun lacks store.Run." ++ name);
        }
    }
};

const Activity = struct {
    count: usize = 0,
    first_started_ms: ?i64 = null,
    last_active_ms: ?i64 = null,
};

/// The newest run seen so far. Its strings live in `arena`, which is reset when
/// a newer run replaces it.
const Latest = struct {
    arena: std.heap.ArenaAllocator,
    run: ?RunSummary = null,

    fn offer(self: *Latest, run: SavedRun) !void {
        if (self.run) |best| {
            if (run.started_ms < best.started_ms) return;
            if (run.started_ms == best.started_ms and !std.mem.lessThan(u8, best.id, run.id)) return;
        }
        self.run = null;
        _ = self.arena.reset(.{ .retain_with_limit = 64 * 1024 });
        const arena = self.arena.allocator();
        self.run = .{
            .id = try arena.dupe(u8, run.id),
            .forked_from = try dupeOptional(arena, run.forked_from),
            .access = run.access,
            .started_ms = run.started_ms,
            .finished_ms = run.finished_ms,
            .diagnostic = try dupeOptional(arena, run.diagnostic),
            .output_bytes = if (run.output) |output| output.len else 0,
            .has_output = run.output != null,
            .storage_warning = run.storage_warning,
        };
    }
};

/// Decodes one saved file at a time. Each result is valid until the next read.
const Reader = struct {
    io: Io,
    gpa: Allocator,
    scratch: std.heap.ArenaAllocator,
    run_workspace: Codec(SavedRun).Workspace,

    fn init(io: Io, gpa: Allocator) Reader {
        const Workspace = Codec(SavedRun).Workspace;
        return .{
            .io = io,
            .gpa = gpa,
            .scratch = .init(gpa),
            .run_workspace = if (@hasDecl(Workspace, "init")) .init(gpa) else .{},
        };
    }

    fn deinit(self: *Reader) void {
        self.run_workspace.deinit();
        self.scratch.deinit();
    }

    /// The whole file, which the caller frees, with `scratch` cleared to decode
    /// it into. Null when `name` does not exist in `dir`.
    fn readFile(self: *Reader, dir: Io.Dir, name: []const u8) !?[]u8 {
        const bytes = dir.readFileAlloc(self.io, name, self.gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        return bytes;
    }

    /// A session directory, which the caller closes, and its checkpoint. Null
    /// when `session` is.
    fn open(self: *Reader, sessions: Io.Dir, id: []const u8) !?struct { Io.Dir, store.Session } {
        const dir = try sessions.openDir(self.io, id, .{ .follow_symlinks = false });
        errdefer dir.close(self.io);
        const saved = try self.session(dir, id) orelse {
            dir.close(self.io);
            return null;
        };
        return .{ dir, saved };
    }

    /// Null for a directory whose first checkpoint has not been written.
    fn session(self: *Reader, dir: Io.Dir, id: []const u8) !?store.Session {
        const bytes = try self.readFile(dir, "session.json") orelse return null;
        defer self.gpa.free(bytes);
        const saved = try store.decodeSession(self.scratch.allocator(), self.gpa, bytes);
        if (!std.mem.eql(u8, id, saved.id)) return error.InvalidSession;
        return saved;
    }

    /// Null for a run directory without a record yet.
    fn run(self: *Reader, dir: Io.Dir) !?SavedRun {
        const bytes = try self.readFile(dir, "run.json") orelse return null;
        defer self.gpa.free(bytes);
        return try Codec(SavedRun).decodeWithWorkspace(self.scratch.allocator(), &self.run_workspace, bytes, null);
    }

    fn openRun(self: *Reader, runs_dir: Io.Dir, name: []const u8) !?SavedRun {
        const dir = try runs_dir.openDir(self.io, name, .{ .follow_symlinks = false });
        defer dir.close(self.io);
        return self.run(dir);
    }

    fn runs(self: *Reader, session_dir: Io.Dir, latest: ?*Latest) !Activity {
        var activity: Activity = .{};
        const dir = session_dir.openDir(self.io, "runs", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return activity,
            else => return err,
        };
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (try iterator.next(self.io)) |item| {
            if (item.kind != .directory) continue;
            // One damaged run must not hide the rest of the session.
            const saved = self.openRun(dir, item.name) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => continue,
            } orelse continue;
            const active_ms = saved.finished_ms orelse saved.started_ms;
            activity.count += 1;
            activity.first_started_ms = @min(saved.started_ms, activity.first_started_ms orelse saved.started_ms);
            activity.last_active_ms = @max(active_ms, activity.last_active_ms orelse active_ms);
            if (latest) |best| try best.offer(saved);
        }
        return activity;
    }
};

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
    try Codec(@TypeOf(value)).encode(&out.writer, value);
    try testing.expect(try std.json.validate(arena, out.written()));
    return out.written();
}

fn writeJson(arena: Allocator, dir: Io.Dir, path: []const u8, value: anytype) !void {
    try dir.createDirPath(testing.io, std.fs.path.dirname(path).?);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = try encoded(arena, value) });
}

test "reading succeeds while a turn holds the session lock" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });

    var owner = try store.Owner.create(io, arena, root, test_selection);
    defer owner.deinit();
    const id = owner.session.id;
    var first = try owner.begin(arena, .{ .prompt = "first", .access = .full }, null);
    defer first.dir.close(io);
    try first.bind("01234567-89ab-cdef-0123-456789abcdef");

    // The lock is really held: the store's own reader is refused.
    try testing.expectError(error.SessionBusy, store.Owner.open(io, arena, gpa, root, id));

    const running = try inspectSession(io, gpa, arena, state, id);
    try testing.expectEqualStrings(first.run.id, running.session.pending.?);
    try testing.expectEqualStrings(first.run.id, running.latest_run.?.id);
    try testing.expect(running.latest_run.?.finished_ms == null);
    try testing.expect(!running.latest_run.?.has_output);

    try first.finish(.{ .output = "done", .usage = .{ .session_total = .{
        .input = 3,
        .output = 4,
        .reasoning = 1,
        .cache = .{ .read = 2, .write = 0 },
    } } });

    const list = try listSessions(io, gpa, arena, state);
    try testing.expectEqual(1, list.sessions.len);
    const summary = list.sessions[0];
    try testing.expectEqualStrings(id, summary.id);
    try testing.expectEqual(SessionState.open, summary.state);
    try testing.expect(summary.native_bound);
    try testing.expect(summary.pending == null);
    try testing.expectEqual(first.run.started_ms, summary.created_ms.?);
    try testing.expect(summary.closed_ms == null);

    const info = try inspectSession(io, gpa, arena, state, id);
    try testing.expectEqual(SessionState.open, info.session.state);
    try testing.expect(info.session.native_bound);
    try testing.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", info.native_id.?);
    try testing.expectEqualStrings("/account", info.provider_home);
    try testing.expectEqual(3, info.session_total.?.input);
    try testing.expectEqual(1, info.run_count);
    try testing.expectEqual(4, info.latest_run.?.output_bytes);
    try testing.expect(info.latest_run.?.has_output);
    try testing.expectEqual(first.run.started_ms, info.session.created_ms.?);
}

test "run history sets the order, the times and the latest run" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const Fixture = struct { id: []const u8, state: @FieldType(store.Session, "state") };
    const never_ran = "session_" ++ @as([32]u8, @splat('0'));
    const older = "session_" ++ @as([32]u8, @splat('1'));
    const newer_b = "session_" ++ @as([32]u8, @splat('b'));
    const newer_a = "session_" ++ @as([32]u8, @splat('a'));
    for ([_]Fixture{
        .{ .id = never_ran, .state = .open },
        .{ .id = older, .state = .open },
        .{ .id = newer_b, .state = .open },
        .{ .id = newer_a, .state = .closed },
    }) |fixture| {
        const path = try std.fmt.allocPrint(arena, "zig/sessions/{s}/session.json", .{fixture.id});
        try writeJson(arena, tmp.dir, path, store.Session{ .id = fixture.id, .selection = test_selection, .continuation = .init(.claude, null), .state = fixture.state });
    }
    const Saved = struct { session: []const u8, run: []const u8, started: i64, finished: ?i64 };
    for ([_]Saved{
        .{ .session = older, .run = "run_1", .started = 100, .finished = 200 },
        .{ .session = newer_b, .run = "run_1", .started = 400, .finished = 900 },
        .{ .session = newer_a, .run = "run_1", .started = 300, .finished = 900 },
        .{ .session = newer_a, .run = "run_3", .started = 500, .finished = null },
        .{ .session = newer_a, .run = "run_2", .started = 500, .finished = 600 },
    }) |saved| {
        const path = try std.fmt.allocPrint(arena, "zig/sessions/{s}/runs/{s}/run.json", .{ saved.session, saved.run });
        try writeJson(arena, tmp.dir, path, store.Run{
            .id = saved.run,
            .session_id = saved.session,
            .forked_from = null,
            .selection = test_selection,
            .prompt = "prompt",
            .access = .full,
            .idle_timeout_ms = null,
            .schema_path = null,
            .started_ms = saved.started,
            .finished_ms = saved.finished,
        });
    }
    // Neither a stray file nor a directory without a checkpoint is a session.
    try tmp.dir.writeFile(io, .{ .sub_path = "zig/sessions/notes", .data = "" });
    try tmp.dir.createDirPath(io, "zig/sessions/session_" ++ @as([32]u8, @splat('f')));
    try tmp.dir.createDirPath(io, "zig/sessions/" ++ older ++ "/runs/run_unwritten");

    const list = try listSessions(io, gpa, arena, state);
    try testing.expectEqual(4, list.sessions.len);
    for (list.sessions, [_][]const u8{ newer_a, newer_b, older, never_ran }) |summary, id| {
        try testing.expectEqualStrings(id, summary.id);
    }
    try testing.expectEqual(300, list.sessions[0].created_ms.?);
    try testing.expectEqual(900, list.sessions[0].closed_ms.?);
    try testing.expect(list.sessions[1].closed_ms == null);
    try testing.expect(list.sessions[3].created_ms == null);

    const info = try inspectSession(io, gpa, arena, state, newer_a);
    try testing.expectEqual(3, info.run_count);
    try testing.expectEqualStrings("run_3", info.latest_run.?.id);
    try testing.expectEqual(900, info.session.closed_ms.?);
}

test "a run saved before diagnostic details and model usage still reads" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const id = "session_" ++ @as([32]u8, @splat('0'));

    try writeJson(arena, tmp.dir, "zig/sessions/" ++ id ++ "/session.json", store.Session{ .id = id, .selection = test_selection, .continuation = .init(.claude, null) });
    try tmp.dir.createDirPath(io, "zig/sessions/" ++ id ++ "/runs/run_1");
    try tmp.dir.writeFile(io, .{ .sub_path = "zig/sessions/" ++ id ++ "/runs/run_1/run.json", .data =
        \\{"version":1,"id":"run_1","session_id":"s","forked_from":null,
        \\"selection":{"provider":"claude","transport":"claude","provider_home":"/account","workdir":"/project","model":null,"effort":null},
        \\"prompt":"hi","access":"full","idle_timeout_ms":600000,"schema_path":null,"started_ms":5,"finished_ms":6,
        \\"output":"ok","diagnostic":null,"usage":{"turn":null,"session_total":null},"storage_warning":false}
    });

    const info = try inspectSession(io, gpa, arena, state, id);
    try testing.expectEqual(2, info.latest_run.?.output_bytes);
}

test "a damaged session is left out of the listing but still reported by inspect" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const healthy = "session_" ++ @as([32]u8, @splat('0'));
    const corrupt = "session_" ++ @as([32]u8, @splat('1'));
    const mismatched = "session_" ++ @as([32]u8, @splat('2'));
    const unreadable = "session_" ++ @as([32]u8, @splat('3'));

    const saved: store.Session = .{ .id = healthy, .selection = test_selection, .continuation = .init(.claude, null) };
    try writeJson(arena, tmp.dir, "zig/sessions/" ++ healthy ++ "/session.json", saved);
    try writeJson(arena, tmp.dir, "zig/sessions/" ++ mismatched ++ "/session.json", saved);
    try tmp.dir.createDirPath(io, "zig/sessions/" ++ corrupt);
    try tmp.dir.writeFile(io, .{ .sub_path = "zig/sessions/" ++ corrupt ++ "/session.json", .data = "{BROKEN JSON" });
    // A directory where the file belongs cannot be read, whoever runs the test.
    try tmp.dir.createDirPath(io, "zig/sessions/" ++ unreadable ++ "/session.json");

    const list = try listSessions(io, gpa, arena, state);
    try testing.expectEqual(1, list.sessions.len);
    try testing.expectEqualStrings(healthy, list.sessions[0].id);
    try testing.expectError(error.InvalidSession, inspectSession(io, gpa, arena, state, mismatched));
    if (inspectSession(io, gpa, arena, state, corrupt)) |_| return error.TestUnexpectedResult else |_| {}
}

test "sessions saved by either version read, whatever their transport" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const uuid = "01234567-89ab-cdef-0123-456789abcdef";

    const Case = struct {
        digit: u8,
        transport: store.Transport,
        native: ?[]const u8,
        harness_args: ?[]const []const u8 = null,
        json: []const u8,
    };
    const cases = [_]Case{
        .{ .digit = '0', .transport = .codex_exec, .native = uuid, .harness_args = &.{ "--color", "never" }, .json =
        \\{"version":1,"id":"ID","selection":{"provider":"codex","transport":"codex_exec","provider_home":"/account","workdir":"/project","model":"m","effort":null,"harness_args":["--color","never"]},"native_id":"01234567-89ab-cdef-0123-456789abcdef","session_total":null,"pending":null,"state":"open","release":"none"}
        },
        .{ .digit = '1', .transport = .claude, .native = null, .json =
        \\{"version":1,"id":"ID","selection":{"provider":"claude","transport":"claude","provider_home":"/account","workdir":"/project","model":"m","effort":"high"},"native_id":null,"session_total":null,"pending":null,"state":"closed","release":"local"}
        },
        .{ .digit = '2', .transport = .claude, .native = uuid, .json =
        \\{"version":2,"id":"ID","selection":{"provider":"claude","transport":"claude","provider_home":"/account","workdir":"/project","model":"m","effort":"high"},"continuation":{"type":"claude","session_id":"01234567-89ab-cdef-0123-456789abcdef"},"session_total":null,"pending":null,"state":"open","release":"none"}
        },
        .{ .digit = '3', .transport = .agy, .native = "conv/opaque:7", .harness_args = &.{"--native-flag"}, .json =
        \\{"version":2,"id":"ID","selection":{"provider":"agy","transport":"agy","provider_home":"/account","workdir":"/project","model":"gemini-helium-low","effort":null,"harness_args":["--native-flag"]},"continuation":{"type":"agy","conversation_id":"conv/opaque:7"},"session_total":null,"pending":null,"state":"open","release":"none"}
        },
        .{ .digit = '4', .transport = .codex_app_server, .native = uuid, .json =
        \\{"version":2,"id":"ID","selection":{"provider":"codex","transport":"codex_app_server","provider_home":"/account","workdir":"/project","model":"m","effort":"low"},"continuation":{"type":"codex_app_server","thread_id":"01234567-89ab-cdef-0123-456789abcdef"},"session_total":null,"pending":null,"state":"open","release":"none"}
        },
    };
    for (cases) |case| {
        const digits: [32]u8 = @splat(case.digit);
        const id = try std.fmt.allocPrint(arena, "session_{s}", .{&digits});
        const dir = try std.fs.path.join(arena, &.{ "zig/sessions", id });
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ dir, "session.json" }),
            .data = try std.mem.replaceOwned(u8, arena, case.json, "ID", id),
        });
    }

    const list = try listSessions(io, gpa, arena, state);
    try testing.expectEqual(cases.len, list.sessions.len);
    // None has run, so the listing is in ID order.
    for (cases, list.sessions) |case, summary| {
        try testing.expectEqual(case.digit, summary.id[summary.id.len - 1]);
        try testing.expectEqual(case.transport, summary.transport);
        try testing.expectEqual(case.native != null, summary.native_bound);
        const info = try inspectSession(io, gpa, arena, state, summary.id);
        try testing.expectEqual(case.transport, info.session.transport);
        try testing.expectEqualDeep(case.native, info.native_id);
        const saved = try store.readSessionSnapshot(io, gpa, arena, state, summary.id);
        try testing.expectEqualDeep(case.harness_args, saved.selection.harness_args);
    }
}

test "a damaged run is skipped and the healthy run still counts" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });

    var owner = try store.Owner.create(io, arena, root, test_selection);
    defer owner.deinit();
    var healthy = try owner.begin(arena, .{ .prompt = "first", .access = .full }, null);
    defer healthy.dir.close(io);
    try healthy.finish(.{ .output = "done", .usage = .{} });
    try owner.dir.createDirPath(io, "runs/run_broken");
    try owner.dir.writeFile(io, .{ .sub_path = "runs/run_broken/run.json", .data = "{BROKEN RUN" });
    // A directory where the file belongs cannot be read, whoever runs the test.
    try owner.dir.createDirPath(io, "runs/run_unreadable/run.json");

    const list = try listSessions(io, gpa, arena, state);
    try testing.expectEqual(1, list.sessions.len);
    try testing.expectEqual(healthy.run.started_ms, list.sessions[0].created_ms.?);
    const info = try inspectSession(io, gpa, arena, state, owner.session.id);
    try testing.expectEqual(1, info.run_count);
    try testing.expectEqualStrings(healthy.run.id, info.latest_run.?.id);
}

test "runs preserve optional board metadata and harness args with other nulls explicit" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var run: store.Run = .{
        .id = "run_1",
        .session_id = "s",
        .forked_from = null,
        .selection = test_selection,
        .prompt = "hi",
        .access = .full,
        .idle_timeout_ms = null,
        .schema_path = null,
        .started_ms = 5,
    };

    const bare = try encoded(arena, run);
    for ([_][]const u8{ "\"output\":null", "\"diagnostic\":null", "\"finished_ms\":null" }) |text| {
        try expectContains(bare, text);
    }
    for ([_][]const u8{ "\"preamble\"", "\"board\"", "\"peer\"", "\"harness_args\"" }) |key| {
        try testing.expect(std.mem.find(u8, bare, key) == null);
    }

    run.preamble = "You are a peer.";
    run.board = "/boards/one";
    run.peer = "critic";
    run.selection.harness_args = &.{ "--color", "never" };
    const full = try encoded(arena, run);

    var workspace: Codec(store.Run).Workspace = if (@hasDecl(Codec(store.Run).Workspace, "init")) .init(testing.allocator) else .{};
    defer workspace.deinit();
    var saved_workspace: Codec(SavedRun).Workspace = if (@hasDecl(Codec(SavedRun).Workspace, "init")) .init(testing.allocator) else .{};
    defer saved_workspace.deinit();
    for ([_][]const u8{ bare, full }, [_]bool{ false, true }) |json, with_args| {
        const decoded = try Codec(store.Run).decodeWithWorkspace(arena, &workspace, json, null);
        try testing.expectEqualStrings(json, try encoded(arena, decoded));
        const saved = try Codec(SavedRun).decodeWithWorkspace(arena, &saved_workspace, json, null);
        const expected = if (with_args) run.selection.harness_args else null;
        try testing.expectEqualDeep(expected, decoded.selection.harness_args);
        try testing.expectEqualDeep(expected, saved.selection.harness_args);
        inline for (.{ "preamble", "board", "peer" }) |name| {
            if (with_args) {
                try testing.expectEqualStrings(@field(run, name).?, @field(decoded, name).?);
                try testing.expectEqualStrings(@field(run, name).?, @field(saved, name).?);
            } else {
                try testing.expect(@field(decoded, name) == null);
                try testing.expect(@field(saved, name) == null);
            }
        }
    }

    // A v1 record as written before the board fields existed and while usage.models existed.
    const v1 =
        \\{"version":1,"id":"run_1","session_id":"s","forked_from":null,
        \\"selection":{"provider":"claude","transport":"claude","provider_home":"/account","workdir":"/project","model":null,"effort":null},
        \\"prompt":"hi","access":"full","idle_timeout_ms":null,"schema_path":null,"started_ms":5,"finished_ms":null,
        \\"output":null,"diagnostic":null,"diagnostic_details":[],"usage":{"models":[],"turn":null,"session_total":null},"storage_warning":false}
    ;
    const v1_with_args = try std.mem.replaceOwned(u8, arena, v1, "\"effort\":null", "\"effort\":null,\"harness_args\":[\"--color\",\"never\"]");
    for ([_][]const u8{ v1, v1_with_args }, [_]bool{ false, true }) |json, with_args| {
        const expected = if (with_args) run.selection.harness_args else null;
        const old_saved = try Codec(SavedRun).decodeWithWorkspace(arena, &saved_workspace, json, null);
        try testing.expect(old_saved.preamble == null and old_saved.board == null and old_saved.peer == null);
        try testing.expectEqualDeep(expected, old_saved.selection.harness_args);

        const without_models = try std.mem.replaceOwned(u8, arena, json, "\"models\":[],", "");
        const old = try Codec(store.Run).decodeWithWorkspace(arena, &workspace, without_models, null);
        try testing.expect(old.preamble == null and old.board == null and old.peer == null);
        try testing.expectEqualDeep(expected, old.selection.harness_args);
    }
}

test "a run records the board metadata it began with" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });

    var owner = try store.Owner.create(io, arena, root, test_selection);
    defer owner.deinit();
    var reader: Reader = .init(io, gpa);
    defer reader.deinit();

    var joined = try owner.beginWithMeta(arena, .{ .prompt = "first", .access = .full }, null, .{
        .preamble = "You are a peer.",
        .board = "/boards/one",
        .peer = "critic",
    });
    defer joined.dir.close(io);
    const with = (try reader.run(joined.dir)).?;
    try testing.expectEqualStrings("You are a peer.", with.preamble.?);
    try testing.expectEqualStrings("/boards/one", with.board.?);
    try testing.expectEqualStrings("critic", with.peer.?);

    var plain = try owner.begin(arena, .{ .prompt = "second", .access = .full }, null);
    defer plain.dir.close(io);
    const without = (try reader.run(plain.dir)).?;
    try testing.expect(without.preamble == null and without.board == null and without.peer == null);
}

test "a session snapshot reads while the session lock is held" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const state = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });

    var owner = try store.Owner.create(io, arena, root, test_selection);
    defer owner.deinit();
    const id = owner.session.id;
    var attempt = try owner.begin(arena, .{ .prompt = "first", .access = .full }, null);
    defer attempt.dir.close(io);
    try attempt.bind("01234567-89ab-cdef-0123-456789abcdef");
    try testing.expectError(error.SessionBusy, store.Owner.open(io, arena, gpa, root, id));

    const snapshot = try store.readSessionSnapshot(io, gpa, arena, state, id);
    try testing.expectEqualStrings(id, snapshot.id);
    try testing.expectEqualStrings(attempt.run.id, snapshot.pending.?);
    try testing.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", snapshot.nativeId().?);
    try testing.expectError(error.InvalidSessionId, store.readSessionSnapshot(io, gpa, arena, state, "../evil"));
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

    try testing.expectEqual(0, (try listSessions(io, gpa, arena, state)).sessions.len);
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
    .native_bound = true,
    .created_ms = 0,
    .closed_ms = 86_401_000,
};
const sample_inspection: SessionInspection = .{
    .session = sample_session,
    .provider_home = "/account",
    .run_count = 1,
    .latest_run = .{ .id = "run_1", .access = .@"read-only", .started_ms = 0, .diagnostic = "ClaudeFailed" },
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
        .{ sample_inspection, "\"latest_run\":{\"id\":\"run_1\"" },
        .{ sample_models, "\"id\":\"claude-fable-5-2\"" },
        .{ sample_roles, "\"has_tool_filters\":true" },
    }) |case| {
        const T = @TypeOf(case[0]);
        const json = try encoded(arena, case[0]);
        try expectContains(json, case[1]);
        // Types without unbounded arrays have an inline workspace.
        var ws: Codec(T).Workspace = if (@hasDecl(Codec(T).Workspace, "init")) .init(testing.allocator) else .{};
        defer ws.deinit();
        const decoded = try Codec(T).decodeWithWorkspace(arena, &ws, json, null);
        try testing.expectEqualStrings(json, try encoded(arena, decoded));
    }
}

test "formatters print the key fields" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    var out: Io.Writer.Allocating = .init(scratch.allocator());

    try formatSessions(&out.writer, .{ .sessions = &.{sample_session} });
    for ([_][]const u8{ sample_session.id, "closed", "claude-fable-5-2", "/project", "1970-01-01T00:00:00Z", "1970-01-02T00:00:01Z" }) |text| {
        try expectContains(out.written(), text);
    }
    out.clearRetainingCapacity();
    try formatInspection(&out.writer, sample_inspection);
    for ([_][]const u8{ sample_session.id, "/account", "(not bound)", "Runs:          1", "run_1", "read-only", "ClaudeFailed" }) |text| {
        try expectContains(out.written(), text);
    }
    out.clearRetainingCapacity();
    try formatModels(&out.writer, sample_models);
    for ([_][]const u8{ "fable (latest 5.2)", "claude-fable-5-2", "flash (latest 3.8)  [historical — name a version]" }) |text| try expectContains(out.written(), text);
    out.clearRetainingCapacity();
    try formatRoles(&out.writer, sample_roles);
    for ([_][]const u8{ "reader", "access=read-only", "[tool filters]" }) |text| try expectContains(out.written(), text);
}
