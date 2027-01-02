//! A run's folder under the state root, and the picture made from it.
//!
//!   playbook.json            the playbook the run was started with
//!   run.json                 the snapshot, replaced whole by the host
//!   stream.log               one plain line for everything that happens
//!   members/NAME/inbox/      messages waiting for NAME, one `.msg` file each
//!   members/NAME/last.md     NAME's report: all it wrote in its last turn
//!   requests/                what a command asks of the host, and its reply
//!
//! The host is the only writer of all of it except `requests/*.req`. A command
//! reads the snapshot and the stream, and to change anything leaves a request.
const std = @import("std");
const agent = @import("agent");
const output_mod = @import("../output.zig");
const Config = @import("../config.zig");
const selection = @import("../selection.zig");
const views = @import("../board/views.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const Text = []const u8;

pub const collab_variable = "AGENT_COLLAB";
pub const member_variable = "AGENT_COLLAB_MEMBER";
pub const launch_variable = "AGENT_COLLAB_LAUNCH";

pub const Status = enum { running, done, stopped, failed };
pub const Kind = enum { worker, watcher };
pub const Phase = enum {
    /// Workers are working, or have been woken.
    working,
    /// Every worker has stopped and the watchers take one last look.
    last_look,
    /// The gate is deciding.
    gate,
};

pub const MemberRow = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: Text,
    kind: Kind,
    model: Text,
    charter: Text,
    task: ?Text = null,
    working: bool,
    /// When it started working, or stopped.
    since_ms: i64,
    doing: Text = "",
    session: ?Text = null,
    unconfirmed_turn_pid: ?i64 = null,
};

pub const Snapshot = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: Text,
    workdir: Text,
    goal: Text,
    status: Status,
    /// Why a run failed or was stopped.
    detail: ?Text = null,
    started_ms: i64,
    /// Rewritten every second while the host lives.
    beat_ms: i64,
    step: usize,
    steps: usize,
    step_name: Text,
    round: u32,
    done_means: Text,
    judge: Text,
    phase: Phase,
    phase_since_ms: i64,
    /// A model gate's last reason, once it has said not yet `rounds_before_asking`
    /// rounds running. The step then waits on the user.
    asks: ?Text = null,
    team: []const MemberRow,
    events: usize,
    gate_unconfirmed_turn_pid: ?i64 = null,

    pub fn userJudges(self: Snapshot) bool {
        return eql(u8, self.judge, "user");
    }

    pub fn waitsOnUser(self: Snapshot) bool {
        return self.status == .running and self.phase == .gate and (self.userJudges() or self.asks != null);
    }

    pub fn member(self: Snapshot, name: Text) ?MemberRow {
        for (self.team) |row| if (eql(u8, row.name, name)) return row;
        return null;
    }

    pub fn anyWorking(self: Snapshot) bool {
        for (self.team) |row| if (row.kind == .worker and row.working) return true;
        return false;
    }
};

/// A step whose model gate says not yet this many rounds running is not
/// converging on its own, so it waits on the user.
pub const rounds_before_asking = 3;

/// A host that has not rewritten the snapshot for this long is gone.
pub const beat_limit_ms = 15 * 1000;

pub fn readSnapshot(io: Io, arena: Allocator, dir: Text) !Snapshot {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ dir, "run.json" }), arena, .limited(1024 * 1024));
    return std.json.parseFromSliceLeaky(Snapshot, arena, bytes, .{ .ignore_unknown_fields = true });
}

/// The file appears whole or not at all. It is not synced: the host rewrites
/// it every second.
pub fn writeWhole(io: Io, dir: Io.Dir, name: Text, bytes: Text) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

pub fn writeSnapshot(io: Io, arena: Allocator, dir: Io.Dir, snapshot: Snapshot) !void {
    var out: Io.Writer.Allocating = .init(arena);
    try agent.codec.Json(Snapshot).encode(&out.writer, snapshot);
    try writeWhole(io, dir, "run.json", out.written());
}

pub fn collabsRoot(arena: Allocator, state: Text) !Text {
    return std.fs.path.join(arena, &.{ state, "zig/collabs" });
}

pub const Found = struct { dir: Text, snapshot: Snapshot };

/// The run most recently started from `workdir`, running or ended. A run
/// whose host is gone has failed.
pub fn find(io: Io, arena: Allocator, state: Text, workdir: Text) !?Found {
    const root = try collabsRoot(arena, state);
    const dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    var best: ?Found = null;
    var iter = dir.iterate();
    while (try iter.next(io)) |item| {
        if (item.kind != .directory) continue;
        const path = try std.fs.path.join(arena, &.{ root, item.name });
        const snapshot = readSnapshot(io, arena, path) catch continue;
        if (!eql(u8, snapshot.workdir, workdir)) continue;
        if (best == null or snapshot.started_ms > best.?.snapshot.started_ms) best = .{ .dir = path, .snapshot = snapshot };
    }
    if (best) |*found| found.snapshot = alive(found.snapshot, Io.Timestamp.now(io, .real).toMilliseconds());
    return best;
}

/// `snapshot`, or the same run failed when its host has stopped writing.
pub fn alive(snapshot: Snapshot, now: i64) Snapshot {
    if (snapshot.status != .running or now - snapshot.beat_ms <= beat_limit_ms) return snapshot;
    var gone = snapshot;
    gone.status = .failed;
    gone.detail = "its host stopped without ending the run. Members it started may still be running; agent sessions lists them";
    return gone;
}

// ------------------------------------------- what the user saw

fn seenStamp(arena: Allocator, s: Snapshot) !?Text {
    if (s.waitsOnUser()) return try std.fmt.allocPrint(arena, "{d} {d} {d}", .{ s.step, s.round, s.phase_since_ms });
    if (s.status != .running) return @tagName(s.status);
    return null;
}

/// Records that the user has been shown where `snapshot` stands.
pub fn markSeen(io: Io, arena: Allocator, dir: Text, snapshot: Snapshot) !void {
    const stamp = try seenStamp(arena, snapshot) orelse return;
    const folder = try Io.Dir.cwd().openDir(io, dir, .{});
    defer folder.close(io);
    try writeWhole(io, folder, "seen", stamp);
}

/// One line for a session's next prompt in `workdir`: a step of the run there
/// waits on it, or the run has ended, and no session has been shown that yet.
pub fn unseen(io: Io, arena: Allocator, state: Text, workdir: Text) !?Text {
    const found = try find(io, arena, state, workdir) orelse return null;
    const s = found.snapshot;
    const stamp = try seenStamp(arena, s) orelse return null;
    const seen = Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ found.dir, "seen" }), arena, .limited(256)) catch "";
    if (eql(u8, seen, stamp)) return null;
    try markSeen(io, arena, found.dir, s);
    if (s.status == .running)
        return try std.fmt.allocPrint(arena, "{s}: step {s} ({d} of {d}) waits on you. Run agent collab", .{ s.name, s.step_name, s.step + 1, s.steps });
    return try std.fmt.allocPrint(arena, "{s} has ended: {t}{s}{s}. Run agent collab", .{ s.name, s.status, if (s.detail != null) ", " else "", s.detail orelse "" });
}

// ---------------------------------------------------------------- the stream

pub const Event = struct { at: Text, who: Text, what: Text };

/// `HH:MM:SS`, in UTC.
pub fn clock(buffer: *[8]u8, ms: i64) Text {
    const day: u64 = @intCast(@mod(@divTrunc(ms, 1000), 86400));
    return std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}:{d:0>2}", .{ day / 3600, day % 3600 / 60, day % 60 }) catch unreachable;
}

/// One line: line breaks become spaces.
pub fn flatten(arena: Allocator, text: Text) !Text {
    const out = try arena.dupe(u8, std.mem.trim(u8, text, &std.ascii.whitespace));
    for (out) |*c| if (c.* == '\n' or c.* == '\r' or c.* == '\t') {
        c.* = ' ';
    };
    return out;
}

/// `text` cut to `limit` bytes. When cut, it ends with its full length and
/// where the whole of it is.
pub fn cut(arena: Allocator, text: Text, limit: usize, whole: Text) !Text {
    if (text.len <= limit) return text;
    return std.fmt.allocPrint(arena, "{s}… ({d} chars, whole in {s})", .{ agent.text.truncateUtf8Prefix(text, limit), text.len, whole });
}

fn parseLine(line: Text) ?Event {
    // `HH:MM:SS who what`
    if (line.len < 10 or line[8] != ' ') return null;
    const rest = line[9..];
    const space = std.mem.findScalar(u8, rest, ' ') orelse return null;
    return .{ .at = line[0..5], .who = rest[0..space], .what = rest[space + 1 ..] };
}

/// The stream's lines from byte `offset` on.
pub fn linesFrom(io: Io, arena: Allocator, dir: Text, offset: u64) ![]const Event {
    const file = Io.Dir.cwd().openFile(io, try std.fs.path.join(arena, &.{ dir, "stream.log" }), .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer file.close(io);
    const size = try file.length(io);
    if (offset >= size) return &.{};
    const bytes = try arena.alloc(u8, size - offset);
    const got = try file.readPositionalAll(io, bytes, offset);
    var events: std.ArrayList(Event) = .empty;
    var lines = std.mem.splitScalar(u8, bytes[0..got], '\n');
    while (lines.next()) |line| if (parseLine(line)) |event| try events.append(arena, event);
    return events.items;
}

/// The last `count` lines of the stream.
pub fn latest(io: Io, arena: Allocator, dir: Text, count: usize) ![]const Event {
    const path = try std.fs.path.join(arena, &.{ dir, "stream.log" });
    const size = (Io.Dir.cwd().statFile(io, path, .{}) catch return &.{}).size;
    const window = 64 * 1024;
    var events = try linesFrom(io, arena, dir, size -| window);
    // A window that starts inside a line loses that line.
    if (size > window and events.len > 0) events = events[1..];
    return events[events.len -| count..];
}

// ------------------------------------------------------------------ inboxes

pub fn inboxPath(arena: Allocator, dir: Text, member: Text) !Text {
    return std.fs.path.join(arena, &.{ dir, "members", member, "inbox" });
}

fn before(_: void, a: Text, b: Text) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The names in `path` that end in `suffix`, in order.
pub fn list(io: Io, arena: Allocator, path: Text, suffix: Text) ![]const Text {
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var names: std.ArrayList(Text) = .empty;
    var iter = dir.iterate();
    while (try iter.next(io)) |item| {
        if (item.kind == .file and std.mem.endsWith(u8, item.name, suffix)) try names.append(arena, try arena.dupe(u8, item.name));
    }
    std.mem.sort(Text, names.items, {}, before);
    return names.items;
}

// ----------------------------------------------------------------- requests

pub const Ask = enum { say, done, not_yet, stop };

pub const Request = struct {
    ask: Ask,
    /// The member that asks. Null for the user.
    from: ?Text = null,
    to: ?Text = null,
    text: Text = "",
};

pub const Reply = struct {
    code: u8,
    /// What the command prints.
    text: Text,
};

pub const Asked = union(enum) {
    reply: Reply,
    /// The host has not written the snapshot for `beat_limit_ms`.
    host_gone,
};

/// Leaves `request` for the host and waits for its reply.
pub fn ask(io: Io, arena: Allocator, dir: Text, request: Request) !Asked {
    const requests = try Io.Dir.cwd().createDirPathOpen(io, try std.fs.path.join(arena, &.{ dir, "requests" }), .{ .permissions = .fromMode(0o700) });
    defer requests.close(io);
    var random: [4]u8 = undefined;
    io.random(&random);
    const now: u64 = @intCast(Io.Timestamp.now(io, .real).toMilliseconds());
    const stem = try std.fmt.allocPrint(arena, "{d:0>15}-{s}", .{ now, &std.fmt.bytesToHex(random, .lower) });
    const request_name = try std.fmt.allocPrint(arena, "{s}.req", .{stem});
    const reply_name = try std.fmt.allocPrint(arena, "{s}.reply", .{stem});
    var out: Io.Writer.Allocating = .init(arena);
    try agent.codec.Json(Request).encode(&out.writer, request);
    try writeWhole(io, requests, request_name, out.written());
    while (true) {
        if (requests.readFileAlloc(io, reply_name, arena, .limited(1024 * 1024))) |bytes| {
            requests.deleteFile(io, reply_name) catch {};
            return .{ .reply = try std.json.parseFromSliceLeaky(Reply, arena, bytes, .{}) };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const snapshot = try readSnapshot(io, arena, dir);
        if (snapshot.status != .running or Io.Timestamp.now(io, .real).toMilliseconds() - snapshot.beat_ms > beat_limit_ms) {
            // The host may have replied as it ended.
            if (requests.readFileAlloc(io, reply_name, arena, .limited(1024 * 1024))) |bytes| {
                requests.deleteFile(io, reply_name) catch {};
                return .{ .reply = try std.json.parseFromSliceLeaky(Reply, arena, bytes, .{}) };
            } else |_| {}
            requests.deleteFile(io, request_name) catch {};
            return .host_gone;
        }
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

// -------------------------------------------------------------- the picture

/// Who is looking: a member, or the user, which is the session that started the run.
pub const Viewer = union(enum) {
    member: Text,
    user: Wake,
};

/// How the user learns that a step waits on it or the run ended.
pub const Wake = union(enum) {
    /// A session open in Claude Code or Antigravity leaves `agent collab wait`
    /// running in the background, and that command's exit wakes it.
    background,
    /// A session open in Codex is not woken by a command that exits, so the
    /// host queues a message in its thread.
    message: Text,
    /// A shell, or a session that ends with its turn, stays in the command.
    foreground,

    pub fn detect(env: *const std.process.Environ.Map) Wake {
        // A turn `agent` itself started ends when the model stops.
        if (env.get("AGENT_HARNESS_SESSION_ID") != null) return .foreground;
        return switch (selection.Caller.detect(env)) {
            .claude, .agy => .background,
            .codex => if (Config.nonempty(env.get("CODEX_THREAD_ID"))) |thread| .{ .message = thread } else .foreground,
            .pi, .shell, .@"conflicting-markers" => .foreground,
        };
    }

    /// What the session does so that it hears of the next thing.
    pub fn help(self: Wake) Text {
        return switch (self) {
            .background => "agent collab wait returns when a step waits on you or the run ends. Run it in the background and do not poll",
            .message => "You are sent a message in this session when a step waits on you or the run ends. End your turn, and do not wait or poll",
            .foreground => "Run agent collab wait now and stay in it: it returns when a step waits on you or the run ends. Do not poll",
        };
    }
};

const TeamRow = struct { name: Text, role: Text, state: Text, doing: Text };

const Picture = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    collab: Text,
    status: ?Text = null,
    goal: Text,
    step: Text,
    round: u32,
    done_means: Text,
    you: ?Text = null,
    role: ?Text = null,
    charter: ?Text = null,
    task: ?Text = null,
    waiting_on_you: ?Text = null,
    team: []const TeamRow,
    events: Text,
    latest: []const Event,
};

/// `value` in TOON, then the next steps, one plain line each.
pub fn document(arena: Allocator, value: anytype, help: []const Text) !Text {
    var out: Io.Writer.Allocating = .init(arena);
    try agent.codec.Toon(@TypeOf(value)).encodeWithOptions(&out.writer, value, output_mod.toon_options);
    try out.writer.writeByte('\n');
    if (help.len != 0) {
        try out.writer.print("help[{d}]:\n", .{help.len});
        for (help) |line| try out.writer.print("  {s}\n", .{line});
    }
    return out.written();
}

/// A list of names as prose: `a`, `a and b`, `a, b and c`.
pub fn listNames(arena: Allocator, names: []const Text) !Text {
    var out: Io.Writer.Allocating = .init(arena);
    for (names, 0..) |name, i| {
        if (i != 0) try out.writer.writeAll(if (i + 1 == names.len) " and " else ", ");
        try out.writer.writeAll(name);
    }
    return out.written();
}

/// The workers and watchers of the step other than `name`.
pub fn others(arena: Allocator, snapshot: Snapshot, name: ?Text, kind: ?Kind) ![]const Text {
    var names: std.ArrayList(Text) = .empty;
    for (snapshot.team) |row| {
        if (name != null and eql(u8, row.name, name.?)) continue;
        if (kind != null and row.kind != kind.?) continue;
        try names.append(arena, row.name);
    }
    return names.items;
}

pub fn gateName(snapshot: Snapshot) Text {
    return if (snapshot.userJudges()) "the user" else "the gate";
}

const shown_events = 5;
/// Longer than a line the stream has already cut, so that a cut line keeps
/// the one pointer it ends with.
const shown_what = 400;

/// The picture: where the run stands, as `viewer` should see it.
pub fn picture(io: Io, arena: Allocator, dir: Text, snapshot: Snapshot, viewer: Viewer, now: i64, home: ?Text) !Text {
    const shown_dir = try views.collapseHome(arena, dir, home);
    var team: std.ArrayList(TeamRow) = .empty;
    var working: std.ArrayList(Text) = .empty;
    for (snapshot.team) |row| {
        if (row.kind == .worker and row.working) try working.append(arena, row.name);
        try team.append(arena, .{
            .name = row.name,
            .role = @tagName(row.kind),
            .state = if (row.unconfirmed_turn_pid != null)
                "cleanup unconfirmed"
            else if (row.working)
                try agent.text.formatDuration(arena, now - row.since_ms, "")
            else
                "stopped",
            .doing = if (row.unconfirmed_turn_pid) |pid|
                try std.fmt.allocPrint(arena, "turn controller PID {d}", .{pid})
            else if (row.working) row.doing else "",
        });
    }
    for (team.items, snapshot.team) |*shown, row| if (row.working) {
        shown.state = try std.fmt.allocPrint(arena, "working {s}", .{shown.state});
    };
    const user_judges = snapshot.userJudges();
    try team.append(arena, .{
        .name = if (user_judges) "user" else "gate",
        .role = "gate",
        .state = if (snapshot.gate_unconfirmed_turn_pid != null)
            "cleanup unconfirmed"
        else if (snapshot.status != .running)
            "stopped"
        else switch (snapshot.phase) {
            .working => if (working.items.len == 0) "waiting" else try std.fmt.allocPrint(arena, "waiting for {s}", .{try listNames(arena, working.items)}),
            .last_look => "waiting for the watchers' last look",
            .gate => if (user_judges)
                try std.fmt.allocPrint(arena, "asked {s} ago", .{try agent.text.formatDuration(arena, now - snapshot.phase_since_ms, "")})
            else if (snapshot.asks != null)
                try std.fmt.allocPrint(arena, "said not yet {d} rounds running, so it waits on the user", .{rounds_before_asking})
            else
                try std.fmt.allocPrint(arena, "deciding {s}", .{try agent.text.formatDuration(arena, now - snapshot.phase_since_ms, "")}),
        },
        .doing = if (snapshot.gate_unconfirmed_turn_pid) |pid|
            try std.fmt.allocPrint(arena, "turn controller PID {d}", .{pid})
        else
            "",
    });

    const stream = try std.fs.path.join(arena, &.{ shown_dir, "stream.log" });
    const recent = try latest(io, arena, dir, shown_events);
    const shown = try arena.alloc(Event, recent.len);
    for (shown, recent) |*event, full| event.* = .{ .at = full.at, .who = full.who, .what = try cut(arena, full.what, shown_what, "stream.log") };

    var help: std.ArrayList(Text) = .empty;
    var doc: Picture = .{
        .collab = snapshot.name,
        .status = switch (snapshot.status) {
            .running => null,
            .done => "done: every step passed its gate",
            .stopped, .failed => try std.fmt.allocPrint(arena, "{t}: {s}", .{ snapshot.status, snapshot.detail orelse "no reason recorded" }),
        },
        .goal = snapshot.goal,
        .step = try std.fmt.allocPrint(arena, "{s} ({d} of {d})", .{ snapshot.step_name, snapshot.step + 1, snapshot.steps }),
        .round = snapshot.round,
        .done_means = snapshot.done_means,
        .team = team.items,
        .events = if (snapshot.events == 0) "nothing has happened yet" else try std.fmt.allocPrint(arena, "{d} of {d}", .{ shown.len, snapshot.events }),
        .latest = shown,
    };
    switch (viewer) {
        .member => |name| {
            const me = snapshot.member(name).?;
            doc.you = name;
            doc.role = @tagName(me.kind);
            doc.charter = me.charter;
            doc.task = me.task;
            const workers = try others(arena, snapshot, name, .worker);
            const everyone = try others(arena, snapshot, name, null);
            switch (me.kind) {
                .worker => {
                    try help.append(arena, if (everyone.len == 0)
                        "Nobody else is in this step, so there is nobody to tell"
                    else
                        try std.fmt.allocPrint(arena, "agent say MESSAGE tells {s}. Use it only for what they need to know now", .{try listNames(arena, everyone)}));
                    try help.append(arena, try std.fmt.allocPrint(arena, "Stop when your task is done. Your last message is your report to {s}. You are woken if the step is not done yet or someone sends you a message", .{gateName(snapshot)}));
                },
                .watcher => {
                    const many = workers.len > 1;
                    try help.append(arena, try std.fmt.allocPrint(arena, "agent say MESSAGE tells {s} while {s} working, and {s} always", .{ try listNames(arena, workers), if (many) "any of them is" else "it is", gateName(snapshot) }));
                    try help.append(arena, try std.fmt.allocPrint(arena, "Stop when you have nothing to add. You are woken when {s}{s} stops or has done more", .{ if (many) "any of " else "", try listNames(arena, workers) }));
                },
            }
            if (everyone.len > 1) try help.append(arena, "agent say --to NAME MESSAGE reaches only that member");
        },
        .user => |wake| if (snapshot.status == .running) {
            if (snapshot.waitsOnUser()) {
                doc.waiting_on_you = if (snapshot.asks) |reason|
                    try std.fmt.allocPrint(arena, "step {s} is in round {d} and its gate still says not yet: {s}", .{ snapshot.step_name, snapshot.round, try cut(arena, reason, 600, "stream.log") })
                else
                    try std.fmt.allocPrint(arena, "you are the gate of step {s}. Read the work against done_means, then answer", .{snapshot.step_name});
                var has_workers = false;
                for (snapshot.team) |row| if (row.kind == .worker) {
                    has_workers = true;
                    try help.append(arena, try std.fmt.allocPrint(arena, "{s}'s report is in {s}/members/{s}/last.md", .{ row.name, shown_dir, row.name }));
                };
                if (snapshot.asks != null) {
                    try help.append(arena, "agent collab say MESSAGE gives the workers what they are missing; the gate looks again when they stop");
                    try help.append(arena, "agent collab not-yet 'REASON' sends it back to the workers with your reason in place of the gate's");
                    try help.append(arena, "agent collab done ['TEXT'] passes the step over its gate");
                } else {
                    try help.append(arena, "agent collab done ['TEXT'] passes the step");
                    // A step with no workers has nobody to send a reason back to.
                    if (has_workers) try help.append(arena, "agent collab not-yet 'REASON' sends it back to the workers with your reason");
                }
            } else {
                try help.append(arena, wake.help());
                if (snapshot.team.len != 0) try help.append(arena, try std.fmt.allocPrint(arena, "agent collab say MESSAGE tells {s}", .{try listNames(arena, try others(arena, snapshot, null, null))}));
            }
            try help.append(arena, "agent collab stop ends the run");
        } else {
            try help.append(arena, "agent collab start FILE starts a new run here");
        },
    }
    try help.append(arena, try std.fmt.allocPrint(arena, "Everything so far is in {s}", .{stream}));
    return document(arena, doc, help.items);
}

/// One line about the run of this directory, for the home view.
pub fn homeLine(io: Io, arena: Allocator, state: Text, workdir: Text) !?Text {
    const found = try find(io, arena, state, workdir) orelse return null;
    const s = found.snapshot;
    if (s.status != .running) return null;
    return try std.fmt.allocPrint(arena, "{s} is running here: step {s} ({d} of {d}), round {d}{s}. See agent collab", .{
        s.name, s.step_name, s.step + 1, s.steps, s.round, if (s.waitsOnUser()) ", waiting on you" else "",
    });
}

test "stream lines parse and long text is cut with its length and place" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const event = parseLine("14:02:11 builder said: the fold stays").?;
    try testing.expectEqualStrings("14:02", event.at);
    try testing.expectEqualStrings("builder", event.who);
    try testing.expectEqualStrings("said: the fold stays", event.what);
    try testing.expect(parseLine("collab plan started") == null);
    try testing.expectEqualStrings("abc… (6 chars, whole in f)", try cut(arena, "abcdef", 3, "f"));
    try testing.expectEqualStrings("a, b and c", try listNames(arena, &.{ "a", "b", "c" }));
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("01:02:03", clock(&buffer, (3600 + 2 * 60 + 3) * 1000));
}
