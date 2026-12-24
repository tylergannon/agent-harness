//! Read-only discovery of saved sessions, catalog models and configured roles.
//!
//! Nothing here waits for a session's `owner.lock`, so a running turn never
//! blocks a reader. A session with an unresolved run has its lock probed, which
//! tells a running turn from one whose process is gone. The store replaces its JSON files atomically, so each
//! read sees one whole checkpoint. A listing is not a snapshot across files.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;

pub const SessionState = enum { open, closing, closed };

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

pub const RunSummary = struct {
    id: []const u8,
    forked_from: ?[]const u8 = null,
    access: agent.Access,
    started_ms: i64,
    finished_ms: ?i64 = null,
    diagnostic: ?[]const u8 = null,
    /// The provider's own last error message.
    detail: ?[]const u8 = null,
    output_bytes: usize = 0,
    has_output: bool = false,
    storage_warning: bool = false,
    prompt: []const u8,
    output: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// What a running turn was last seen doing, from the end of its event log.
pub const Progress = struct {
    /// When the provider last reported anything at all.
    last_event_ms: i64,
    /// The tool that is running, or else the latest thing the model did. Null
    /// before the provider has reported a step.
    doing: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionInspection = struct {
    status: Status,
    /// Present while a turn runs and its event log can be read.
    progress: ?Progress = null,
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

/// Sessions under `state_root`, most recently active first. Sessions that never
/// ran come last. The result belongs to `arena`.
pub fn listSessions(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8) !Sessions {
    const sessions = try openSessions(io, gpa, state_root) orelse
        return .{ .list = .{ .sessions = &.{} }, .table = .{ .sessions = &.{} } };
    defer sessions.close(io);
    var reader: Reader = .init(io, gpa);
    defer reader.deinit();

    const Entry = struct {
        summary: SessionSummary,
        status: Status,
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
        const entry = for ([_]bool{ false, true }) |again| {
            const dir, const session = reader.open(sessions, item.name) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => break null,
            } orelse break null;
            defer dir.close(io);
            var summary = try summarize(arena, session);
            const activity = try reader.runs(dir, null);
            summary.created_ms = activity.first_started_ms;
            if (summary.state == .closed) summary.closed_ms = activity.last_active_ms;
            const status = reader.status(dir, summary, activity, again) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => break null,
            } orelse continue;
            break Entry{ .summary = summary, .status = status, .last_active_ms = activity.last_active_ms };
        } else null;
        try entries.append(gpa, entry orelse continue);
    }

    std.mem.sort(Entry, entries.items, {}, Entry.before);
    const summaries = try arena.alloc(SessionSummary, entries.items.len);
    const rows = try arena.alloc(SessionRow, entries.items.len);
    for (summaries, rows, entries.items) |*summary, *row, entry| {
        summary.* = entry.summary;
        row.* = .{
            .id = entry.summary.id,
            .status = entry.status,
            .provider = switch (entry.summary.transport) {
                .codex_exec => .codex,
                .codex_app_server => .@"codex-app-server",
                .claude => .claude,
                .agy => .agy,
                .pi => .pi,
            },
            .model = entry.summary.model,
            .created = try formatTime(arena, entry.summary.created_ms),
            .workdir = entry.summary.workdir,
        };
    }
    return .{ .list = .{ .sessions = summaries }, .table = .{ .sessions = rows } };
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

    // Read again if a turn ends in the meantime, so that the status and the
    // answer belong together.
    return try reader.inspect(arena, dir, id, false) orelse (try reader.inspect(arena, dir, id, true)).?;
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
fn formatTime(arena: Allocator, ms: ?i64) !?[]const u8 {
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

/// Enough of an event log to hold the latest step, short of one that prints
/// megabytes.
const progress_tail_bytes = 256 * 1024;
const doing_detail_bytes = 300;

/// The latest step of an event log, in a phrase: the tool that has started and
/// not finished, or else the last thing that ended. `events` is whole lines.
fn doing(arena: Allocator, scratch: Allocator, events: []const u8) !?[]const u8 {
    var finished: std.ArrayList([]const u8) = .empty;
    var latest: ?[]const u8 = null;
    var lines = std.mem.splitBackwardsScalar(u8, events, '\n');
    while (lines.next()) |line| {
        const wanted = for ([_][]const u8{ "step_started", "tool_started", "tool_finished", "text", "reasoning" }) |name| {
            if (std.mem.startsWith(u8, line, "{\"type\":\"") and std.mem.startsWith(u8, line[9..], name) and
                std.mem.startsWith(u8, line[9 + name.len ..], "\"")) break true;
        } else false;
        if (!wanted) continue;
        // The line being written when the file was read can be incomplete.
        const event = Json(agent.Event).decode(scratch, line, null) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        switch (event) {
            .step_started => return latest orelse try arena.dupe(u8, "thinking"),
            .tool_finished => |result| try finished.append(scratch, result.id),
            .tool_started => |call| {
                const done = for (finished.items) |id| {
                    if (std.mem.eql(u8, id, call.id)) break true;
                } else false;
                if (done and latest != null) continue;
                const detail = agent.Board.truncateUtf8Prefix(try toolDetail(scratch, call), doing_detail_bytes);
                const phrase = try std.fmt.allocPrint(arena, "{s} {s}{s}{s}", .{ if (done) "ran" else "running", call.name, if (detail.len == 0) "" else ": ", detail });
                if (!done) return phrase;
                latest = phrase;
            },
            .text, .reasoning => |said| if (latest == null and said.text.len != 0) {
                latest = try std.fmt.allocPrint(arena, "{s}: {s}", .{ if (event == .text) "wrote" else "thought", agent.Board.truncateUtf8Prefix(said.text, doing_detail_bytes) });
            },
            else => unreachable,
        }
    }
    return latest;
}

/// What a tool call acts on, the same way for every provider: its path or the
/// command itself, and the model's own label only when there is neither.
fn toolDetail(scratch: Allocator, call: agent.ToolCall) ![]const u8 {
    if (call.path) |path| return path;
    if (call.input_json) |json| {
        // The first string of the input is the command or the path.
        if (std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{})) |input| {
            if (input == .object) for (input.object.values()) |value| {
                if (value == .string) return value.string;
            };
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    const label = call.description orelse return "";
    // Codex reports the command inside the login shell that runs it.
    const flag = " -lc ";
    const at = std.mem.find(u8, label, flag) orelse return label;
    if (std.mem.findAny(u8, label[0..at], " '\"") != null) return label;
    const command = label[at + flag.len ..];
    if (command.len >= 2 and (command[0] == '\'' or command[0] == '"') and command[command.len - 1] == command[0])
        return command[1 .. command.len - 1];
    return command;
}

test "doing names the running tool, or else the latest thing that ended" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const step = "{\"type\":\"step_started\",\"ts_ms\":1,\"step\":2}\n";
    const read = "{\"type\":\"tool_started\",\"ts_ms\":1,\"id\":\"a\",\"name\":\"Read\",\"path\":\"/src/main.zig\"}\n";
    const build = "{\"type\":\"tool_started\",\"ts_ms\":1,\"id\":\"b\",\"name\":\"Bash\",\"description\":\"Build it\",\"input_json\":\"{\\\"timeout\\\":5,\\\"command\\\":\\\"zig build\\\"}\"}\n";
    const shell = "{\"type\":\"tool_started\",\"ts_ms\":1,\"id\":\"c\",\"name\":\"command\",\"description\":\"/usr/bin/bash -lc 'sleep 45'\"}\n";
    const labelled = "{\"type\":\"tool_started\",\"ts_ms\":1,\"id\":\"d\",\"name\":\"Task\",\"description\":\"Review the diff\"}\n";
    const read_done = "{\"type\":\"tool_finished\",\"ts_ms\":1,\"id\":\"a\",\"ok\":true,\"output\":\"\"}\n";
    const build_done = "{\"type\":\"tool_finished\",\"ts_ms\":1,\"id\":\"b\",\"ok\":true,\"output\":\"\"}\n";
    const text = "{\"type\":\"text\",\"ts_ms\":1,\"text\":\"Two left.\"}\n";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "", null },
        .{ step, "thinking" },
        .{ read ++ read_done ++ step, "thinking" },
        .{ step ++ read ++ build ++ build_done, "running Read: /src/main.zig" },
        .{ step ++ read ++ build ++ read_done ++ build_done, "ran Bash: zig build" },
        .{ step ++ read ++ read_done ++ text, "wrote: Two left." },
        .{ step ++ shell, "running command: sleep 45" },
        .{ step ++ labelled, "running Task: Review the diff" },
        .{ step ++ text ++ build ++ "{\"type\":\"tool_fin", "running Bash: zig build" },
    }) |case| {
        const actual = try doing(arena, arena, case[0]);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, actual.?) else try std.testing.expect(actual == null);
    }
}

fn wasStopped(diagnostic: ?[]const u8) bool {
    const name = diagnostic orelse return false;
    for ([_]anyerror{ error.TurnInterrupted, error.Cancelled, error.Canceled }) |err| {
        if (std.mem.eql(u8, name, @errorName(err))) return true;
    }
    return false;
}

const Activity = struct {
    count: usize = 0,
    first_started_ms: ?i64 = null,
    last_active_ms: ?i64 = null,
    last_started_ms: ?i64 = null,
    /// The run that started last was stopped by a signal or an interrupt.
    stopped: bool = false,
    /// The run that started last has not recorded how it ended.
    unfinished: bool = false,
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
            .detail = if (run.diagnostic_details) |details| (if (details.len > 0) try arena.dupe(u8, details[details.len - 1]) else null) else null,
            .output_bytes = if (run.output) |output| output.len else 0,
            .has_output = run.output != null,
            .storage_warning = run.storage_warning,
            .prompt = try arena.dupe(u8, run.prompt),
            .output = try dupeOptional(arena, run.output),
        };
    }
};

/// Decodes one saved file at a time. Each result is valid until the next read.
const Reader = struct {
    io: Io,
    gpa: Allocator,
    scratch: std.heap.ArenaAllocator,
    run_workspace: Json(SavedRun).Workspace,

    fn init(io: Io, gpa: Allocator) Reader {
        const Workspace = Json(SavedRun).Workspace;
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
        return try Json(SavedRun).decodeWithWorkspace(self.scratch.allocator(), &self.run_workspace, bytes, null);
    }

    fn openRun(self: *Reader, runs_dir: Io.Dir, name: []const u8) !?SavedRun {
        const dir = try runs_dir.openDir(self.io, name, .{ .follow_symlinks = false });
        defer dir.close(self.io);
        return self.run(dir);
    }

    /// Whether a turn is in progress comes from the lock, which the kernel
    /// frees however its process ends. Null means that the turn ended after
    /// `summary` and `activity` were read, so they have to be read again. The
    /// second reading, with `again` set, always has an answer: a run that still
    /// has no end then belongs to a process that died as it started.
    fn status(self: *Reader, dir: Io.Dir, summary: SessionSummary, activity: Activity, again: bool) !?Status {
        if (summary.state != .open) return .closed;
        // A turn saves its run before it marks the session.
        if (summary.pending == null and !activity.unfinished) return if (activity.stopped) .interrupted else .idle;
        const lock = try dir.openFile(self.io, "owner.lock", .{ .follow_symlinks = false });
        defer lock.close(self.io);
        if (!try lock.tryLock(self.io, .shared)) return .running;
        const settled = try self.session(dir, summary.id) orelse return error.InvalidSession;
        return if (settled.pending != null or again) .interrupted else null;
    }

    /// Null when the session has to be read again. See `status`.
    fn inspect(self: *Reader, arena: Allocator, dir: Io.Dir, id: []const u8, again: bool) !?SessionInspection {
        const saved = try self.session(dir, id) orelse return error.SessionNotFound;
        var info: SessionInspection = .{
            .status = .idle,
            .session = try summarize(arena, saved),
            .provider_home = try arena.dupe(u8, saved.selection.provider_home),
            .native_id = try dupeOptional(arena, saved.nativeId()),
            .session_total = saved.session_total,
            .run_count = 0,
        };
        var latest: Latest = .{ .arena = .init(self.gpa) };
        defer latest.arena.deinit();
        const activity = try self.runs(dir, &latest);
        info.status = try self.status(dir, info.session, activity, again) orelse return null;
        info.session.created_ms = activity.first_started_ms;
        if (info.session.state == .closed) info.session.closed_ms = activity.last_active_ms;
        info.run_count = activity.count;
        if (info.status == .running) if (latest.run) |last| {
            info.progress = try self.progress(arena, dir, last.id);
        };
        if (latest.run) |last| {
            var owned = last;
            owned.id = try arena.dupe(u8, last.id);
            owned.forked_from = try dupeOptional(arena, last.forked_from);
            owned.diagnostic = try dupeOptional(arena, last.diagnostic);
            owned.detail = try dupeOptional(arena, last.detail);
            owned.prompt = try arena.dupe(u8, last.prompt);
            owned.output = try dupeOptional(arena, last.output);
            info.latest_run = owned;
        }
        return info;
    }

    /// Null when the run has no event log.
    fn progress(self: *Reader, arena: Allocator, session_dir: Io.Dir, run_id: []const u8) !?Progress {
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const scratch = self.scratch.allocator();
        const path = try std.fs.path.join(scratch, &.{ "runs", run_id, "events.jsonl" });
        const file = session_dir.openFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        const tail = try scratch.alloc(u8, @intCast(@min(stat.size, progress_tail_bytes)));
        const start = stat.size - tail.len;
        const read = try file.readPositionalAll(self.io, tail, start);
        // A tail that begins mid-file begins mid-line.
        const whole = if (start == 0) tail[0..read] else tail[(std.mem.findScalar(u8, tail[0..read], '\n') orelse read)..read];
        return .{ .last_event_ms = stat.mtime.toMilliseconds(), .doing = try doing(arena, scratch, whole) };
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
            if (saved.started_ms >= activity.last_started_ms orelse saved.started_ms) {
                activity.last_started_ms = saved.started_ms;
                activity.stopped = wasStopped(saved.diagnostic);
                activity.unfinished = saved.finished_ms == null;
            }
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
    try Json(@TypeOf(value)).encode(&out.writer, value);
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
    try testing.expectEqual(Status.running, running.status);
    try testing.expectEqual(Status.running, (try listSessions(io, gpa, arena, state)).table.sessions[0].status);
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

    const list = (try listSessions(io, gpa, arena, state)).list;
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

    const list = (try listSessions(io, gpa, arena, state)).list;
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

    const list = (try listSessions(io, gpa, arena, state)).list;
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

    const list = (try listSessions(io, gpa, arena, state)).list;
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

    const list = (try listSessions(io, gpa, arena, state)).list;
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

    var workspace: Json(store.Run).Workspace = if (@hasDecl(Json(store.Run).Workspace, "init")) .init(testing.allocator) else .{};
    defer workspace.deinit();
    var saved_workspace: Json(SavedRun).Workspace = if (@hasDecl(Json(SavedRun).Workspace, "init")) .init(testing.allocator) else .{};
    defer saved_workspace.deinit();
    for ([_][]const u8{ bare, full }, [_]bool{ false, true }) |json, with_args| {
        const decoded = try Json(store.Run).decodeWithWorkspace(arena, &workspace, json, null);
        try testing.expectEqualStrings(json, try encoded(arena, decoded));
        const saved = try Json(SavedRun).decodeWithWorkspace(arena, &saved_workspace, json, null);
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
        const old_saved = try Json(SavedRun).decodeWithWorkspace(arena, &saved_workspace, json, null);
        try testing.expect(old_saved.preamble == null and old_saved.board == null and old_saved.peer == null);
        try testing.expectEqualDeep(expected, old_saved.selection.harness_args);

        const without_models = try std.mem.replaceOwned(u8, arena, json, "\"models\":[],", "");
        const old = try Json(store.Run).decodeWithWorkspace(arena, &workspace, without_models, null);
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

    try testing.expectEqual(0, (try listSessions(io, gpa, arena, state)).list.sessions.len);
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
    .status = .closed,
    .session = sample_session,
    .provider_home = "/account",
    .run_count = 1,
    .latest_run = .{ .id = "run_1", .access = .@"read-only", .started_ms = 0, .diagnostic = "ClaudeFailed", .prompt = "Review it." },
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
