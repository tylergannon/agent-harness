//! The host: one background process per run.
//!
//! It runs every member's turn as a child `agent` process and reads that
//! child's `--events` output, so sessions, stopping and idle limits are the
//! CLI's own. It is the only writer of the run's state. A few times a second
//! it looks at the requests commands have left, at what its children wrote and
//! at whether they have exited, and then moves the step along.
//!
//! A message never races a turn's end: the host writes it to the reader's inbox,
//! the plugin hook hands them over while the turn runs, and once the child has
//! exited the host starts the reader's next turn with whatever is still there.
const std = @import("std");
const agent = @import("agent");
const main_mod = @import("../main.zig");
const dispatch = @import("../dispatch.zig");
const pb = @import("playbook.zig");
const run = @import("run.zig");
const prompts = @import("prompts.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const Text = []const u8;

const pass_interval: Io.Duration = .fromMilliseconds(200);
/// How long workers keep working before a stopped watcher is shown what they did.
const watch_interval_ms = 3 * 60 * 1000;
const stop_grace: Io.Duration = .fromSeconds(30);
const Turn = struct {
    child: std.process.Child,
    /// The child's process, kept apart because `child` belongs to its waiter.
    pid: std.process.Child.Id,
    exited: std.atomic.Value(bool) = .init(false),
    /// Set before `exited`.
    code: ?u8 = null,
    events: Io.File,
    offset: u64 = 0,
    /// The start of a line whose end has not been written yet.
    partial: std.ArrayList(u8) = .empty,
    /// The label of each tool call in flight, by its ID.
    tools: std.StringHashMapUnmanaged(Text) = .empty,
};

fn awaitExit(turn: *Turn, io: Io) void {
    if (turn.child.wait(io)) |term| {
        turn.code = switch (term) {
            .exited => |code| code,
            else => null,
        };
    } else |_| {}
    turn.exited.store(true, .release);
}

const Member = struct {
    name: Text,
    model: Text,
    charter: Text = "",
    session: ?Text = null,
    in_step: bool = false,
    kind: run.Kind = .worker,
    task: Text = "",
    turn: ?*Turn = null,
    unconfirmed_turn_pid: ?i64 = null,
    /// How many turns it has been given. Each prompt is kept under its number.
    turns: u32 = 0,
    since_ms: i64 = 0,
    doing: Text = "",
    doing_buffer: [160]u8 = undefined,
    /// Everything it wrote in the turn that is running.
    written: std.ArrayList(u8) = .empty,
    /// Where the latest thing it wrote starts in `written`.
    latest: usize = 0,
    /// A worker: everything it wrote in this round, over every turn it had
    /// in it. A watcher: what it wrote in its last finished turn.
    report: Text = "",
    /// A watcher: how much of the stream it has been shown.
    seen: u64 = 0,
    /// A watcher: a worker stopped since it last looked.
    nudge: bool = false,
    /// A watcher: its last turn of this round was a last look.
    last_look: bool = false,
};

fn setDoing(m: *Member, text: Text) void {
    const kept = agent.text.truncateUtf8Prefix(text, m.doing_buffer.len);
    @memcpy(m.doing_buffer[0..kept.len], kept);
    m.doing = m.doing_buffer[0..kept.len];
}

const Verdict = struct {
    verdict: enum { done, not_yet },
    reason: Text,
};

/// What a finished child turn printed with `--json`.
const TurnResult = struct {
    session_id: ?Text = null,
    output: ?Text = null,
    @"error": ?Text = null,
};

/// The fields of a child's event lines that the host reads.
const Line = struct {
    type: Text,
    session_id: ?Text = null,
    text: ?Text = null,
    id: ?Text = null,
    name: ?Text = null,
    ok: ?bool = null,
    parent: ?Text = null,
};

const Host = struct {
    io: Io,
    gpa: Allocator,
    /// Lives as long as the host.
    keep: Allocator,
    /// Emptied after every pass.
    scratch: Allocator,
    scratch_state: *std.heap.ArenaAllocator,
    environ: *const std.process.Environ.Map,
    /// How the session that started the run hears from it.
    wake: run.Wake,
    dir_path: Text,
    dir: Io.Dir,
    state: Text,
    exe: Text,
    playbook: pb.Playbook,
    name: Text,
    workdir: Text,
    started_ms: i64,
    status: run.Status = .running,
    detail: ?Text = null,
    step: usize = 0,
    round: u32 = 1,
    phase: run.Phase = .working,
    phase_since_ms: i64 = 0,
    members: []Member,
    gate: Member,
    /// The gate is to look once no earlier look of its is still running.
    gate_due: bool = false,
    /// A worker was woken while the gate was deciding, so its ruling is dropped.
    gate_set_aside: bool = false,
    /// How many rounds running the model gate has said not yet.
    not_yets: u32 = 0,
    /// The gate's last reason, while the step waits on the user for it.
    asks: ?Text = null,
    /// What was said on purpose in this step.
    said: std.ArrayList(Text) = .empty,
    events: usize = 0,
    stream: Io.File,
    stream_len: u64 = 0,
    waiters: Io.Group = .init,
    written_ms: i64 = 0,
    dirty: bool = true,

    fn now(self: *Host) i64 {
        return Io.Timestamp.now(self.io, .real).toMilliseconds();
    }

    fn current(self: *Host) pb.Step {
        return self.playbook.steps[self.step];
    }

    fn userJudges(self: *Host) bool {
        return eql(u8, self.current().gate.judge, pb.user);
    }

    fn gateName(self: *Host) Text {
        return if (self.userJudges()) "the user" else "the gate";
    }

    fn member(self: *Host, name: Text) ?*Member {
        for (self.members) |*m| if (eql(u8, m.name, name)) return m;
        return null;
    }

    fn anyWorkerWorking(self: *Host) bool {
        for (self.members) |m| if (m.in_step and m.kind == .worker and m.turn != null) return true;
        return false;
    }

    fn names(self: *Host, kind: ?run.Kind, except: ?Text) !Text {
        var list: std.ArrayList(Text) = .empty;
        for (self.members) |m| {
            if (!m.in_step or (kind != null and m.kind != kind.?)) continue;
            if (except != null and eql(u8, m.name, except.?)) continue;
            try list.append(self.scratch, m.name);
        }
        return run.listNames(self.scratch, list.items);
    }

    // ------------------------------------------------------------ the stream

    fn note(self: *Host, who: Text, comptime fmt: Text, args: anytype) !void {
        var stamp: [8]u8 = undefined;
        const what = try run.flatten(self.scratch, try std.fmt.allocPrint(self.scratch, fmt, args));
        const line = try std.fmt.allocPrint(self.scratch, "{s} {s} {s}\n", .{ run.clock(&stamp, self.now()), who, what });
        try self.stream.writePositionalAll(self.io, line, self.stream_len);
        self.stream_len += line.len;
        self.events += 1;
        self.dirty = true;
    }

    fn snapshot(self: *Host, starting: bool) !run.Snapshot {
        var team: std.ArrayList(run.MemberRow) = .empty;
        for (self.members) |m| if (m.in_step) try team.append(self.scratch, .{
            .name = m.name,
            .kind = m.kind,
            .model = m.model,
            .charter = m.charter,
            .task = if (m.kind == .worker) m.task else null,
            .working = starting or m.turn != null,
            .since_ms = m.since_ms,
            .doing = if (starting) "starting" else m.doing,
            .session = m.session,
            .unconfirmed_turn_pid = m.unconfirmed_turn_pid,
        });
        const step = self.current();
        return .{
            .name = self.name,
            .workdir = self.workdir,
            .goal = self.playbook.goal,
            .status = self.status,
            .detail = self.detail,
            .started_ms = self.started_ms,
            .beat_ms = self.now(),
            .step = self.step,
            .steps = self.playbook.steps.len,
            .step_name = step.name,
            .round = self.round,
            .done_means = step.gate.done,
            .judge = step.gate.judge,
            .phase = self.phase,
            .phase_since_ms = self.phase_since_ms,
            .asks = self.asks,
            .team = team.items,
            .events = self.events,
            .gate_unconfirmed_turn_pid = self.gate.unconfirmed_turn_pid,
        };
    }

    fn save(self: *Host) !void {
        try run.writeSnapshot(self.io, self.scratch, self.dir, try self.snapshot(false));
        self.written_ms = self.now();
        self.dirty = false;
    }

    fn setPhase(self: *Host, phase: run.Phase) void {
        self.phase = phase;
        self.phase_since_ms = self.now();
        self.dirty = true;
    }

    // ----------------------------------------------------------------- turns

    fn memberPath(self: *Host, m: *const Member, file: Text) !Text {
        return std.fs.path.join(self.scratch, &.{ self.dir_path, "members", m.name, file });
    }

    /// Starts `m`'s next turn on `prompt`: a first turn, or `--resume`.
    fn start(self: *Host, m: *Member, prompt: Text, schema: ?Text) !void {
        std.debug.assert(m.turn == null);
        const io = self.io;
        const folder = try self.dir.createDirPathOpen(io, try std.fs.path.join(self.scratch, &.{ "members", m.name, "inbox" }), .{ .permissions = .fromMode(0o700) });
        folder.close(io);
        const home = try self.dir.openDir(io, try std.fs.path.join(self.scratch, &.{ "members", m.name }), .{});
        defer home.close(io);
        m.turns += 1;
        const prompt_name = try std.fmt.allocPrint(self.scratch, "prompt-{d}.md", .{m.turns});
        try run.writeWhole(io, home, prompt_name, prompt);
        const result_file = try home.createFile(io, "turn.json", .{});
        defer result_file.close(io);
        const events = try home.createFile(io, "events.jsonl", .{ .read = true });
        errdefer events.close(io);

        var argv: std.ArrayList(Text) = .empty;
        try argv.appendSlice(self.scratch, &.{ self.exe, "--state-dir", self.state, "--json", "--events", "--prompt-file", try self.memberPath(m, prompt_name) });
        if (m.session) |id| {
            try argv.appendSlice(self.scratch, &.{ "--resume", id });
        } else {
            try argv.appendSlice(self.scratch, &.{ "--model", m.model });
        }
        if (schema) |json| try argv.appendSlice(self.scratch, &.{ "--output-schema", json });

        var env = try self.environ.clone(self.gpa);
        defer env.deinit();
        _ = env.swapRemove(dispatch.admission_variable);
        for ([_]Text{ run.collab_variable, run.member_variable, run.launch_variable }) |name| _ = env.swapRemove(name);
        // The gate is not a member: it is told everything and types nothing.
        if (m != &self.gate) {
            try env.put(run.collab_variable, self.dir_path);
            try env.put(run.member_variable, m.name);
            try env.put(run.launch_variable, "1");
            // A member's `agent` has to be this build, whatever is installed.
            if (std.fs.path.dirname(self.exe)) |bin|
                try env.put("PATH", if (env.get("PATH")) |path| try std.fmt.allocPrint(self.scratch, "{s}:{s}", .{ bin, path }) else bin);
        }

        const turn = try self.gpa.create(Turn);
        errdefer self.gpa.destroy(turn);
        const child = try std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = &env,
            .cwd = .{ .path = self.workdir },
            .stdin = .ignore,
            .stdout = .{ .file = result_file },
            .stderr = .{ .file = events },
        });
        turn.* = .{ .events = events, .child = child, .pid = child.id.? };
        try self.waiters.concurrent(io, awaitExit, .{ turn, io });
        m.turn = turn;
        m.since_ms = self.now();
        m.doing = "starting";
        m.written.clearRetainingCapacity();
        m.latest = 0;
        self.dirty = true;
    }

    /// Reads what `m`'s child has written since the last pass.
    fn pump(self: *Host, m: *Member) !void {
        const turn = m.turn.?;
        var buffer: [16 * 1024]u8 = undefined;
        while (true) {
            const got = try turn.events.readPositionalAll(self.io, &buffer, turn.offset);
            if (got == 0) break;
            turn.offset += got;
            var rest: Text = buffer[0..got];
            while (std.mem.findScalar(u8, rest, '\n')) |end| {
                try turn.partial.appendSlice(self.gpa, rest[0..end]);
                rest = rest[end + 1 ..];
                try self.heard(m, turn, turn.partial.items);
                turn.partial.clearRetainingCapacity();
            }
            try turn.partial.appendSlice(self.gpa, rest);
        }
    }

    fn heard(self: *Host, m: *Member, turn: *Turn, bytes: Text) !void {
        const line = std.json.parseFromSliceLeaky(Line, self.scratch, bytes, .{ .ignore_unknown_fields = true }) catch return;
        // What a subagent of the member writes is not the member's own.
        if (line.parent != null) return;
        if (eql(u8, line.type, "run_started")) {
            if (line.session_id) |id| if (m.session == null) {
                m.session = try self.keep.dupe(u8, id);
            };
        } else if (eql(u8, line.type, "text")) {
            const text = std.mem.trim(u8, line.text orelse return, &std.ascii.whitespace);
            if (text.len == 0) return;
            if (m.written.items.len != 0) try m.written.appendSlice(self.gpa, "\n\n");
            m.latest = m.written.items.len;
            try m.written.appendSlice(self.gpa, text);
            m.doing = "writing";
        } else if (eql(u8, line.type, "tool_started")) {
            const id = line.id orelse return;
            const name = line.name orelse "tool";
            if (eql(u8, name, "StructuredOutput")) return;
            // Tool inputs belong to the member's events. Shared activity only
            // names the tool, so shell quoting cannot expose a directed message.
            const label = try self.gpa.dupe(u8, name);
            try turn.tools.put(self.gpa, try self.gpa.dupe(u8, id), label);
            setDoing(m, label);
        } else if (eql(u8, line.type, "tool_finished")) {
            const label = turn.tools.get(line.id orelse return) orelse return;
            try self.note(m.name, "ran {s}{s}", .{ label, if (line.ok orelse true) "" else " (failed)" });
            m.doing = "thinking";
        } else return;
        self.dirty = true;
    }

    /// Frees `m`'s turn once its waiter is done, and returns its exit status.
    fn release(self: *Host, m: *Member) u8 {
        const turn = m.turn.?;
        turn.events.close(self.io);
        turn.partial.deinit(self.gpa);
        var labels = turn.tools.iterator();
        while (labels.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        turn.tools.deinit(self.gpa);
        if (turn.code == null) m.unconfirmed_turn_pid = @intCast(turn.pid);
        const code = turn.code orelse 1;
        self.gpa.destroy(turn);
        m.turn = null;
        m.since_ms = self.now();
        m.doing = "";
        self.dirty = true;
        return code;
    }

    /// Frees a finished turn and returns what the child printed.
    fn reap(self: *Host, m: *Member) !struct { code: u8, result: TurnResult } {
        try self.pump(m);
        const code = self.release(m);
        const bytes = self.dir.readFileAlloc(self.io, try std.fs.path.join(self.scratch, &.{ "members", m.name, "turn.json" }), self.scratch, .limited(16 * 1024 * 1024)) catch "";
        const result = std.json.parseFromSliceLeaky(TurnResult, self.scratch, bytes, .{ .ignore_unknown_fields = true }) catch TurnResult{};
        if (m.session == null) if (result.session_id) |id| {
            m.session = try self.keep.dupe(u8, id);
        };
        return .{ .code = code, .result = result };
    }

    /// A member's turn has ended. Its report is everything it wrote in it.
    fn stopped(self: *Host, m: *Member) !void {
        const ended = try self.reap(m);
        if (ended.code != 0)
            return self.fail("{s}'s turn failed: {s}", .{ m.name, ended.result.@"error" orelse "its process ended without a result" });
        const wrote = if (m.written.items.len != 0) m.written.items else ended.result.output orelse "";
        // A worker woken with a message writes a short follow-up. The gate still
        // needs the report that came before it.
        m.report = if (m.kind == .worker and m.report.len != 0)
            try std.fmt.allocPrint(self.keep, "{s}\n\n(It was then woken with a message, and wrote:)\n\n{s}", .{ m.report, wrote })
        else
            try self.keep.dupe(u8, wrote);
        const home = try self.dir.openDir(self.io, try std.fs.path.join(self.scratch, &.{ "members", m.name }), .{});
        defer home.close(self.io);
        try run.writeWhole(self.io, home, "last.md", m.report);
        // The line shows where its closing message starts, not its first aside.
        const closing = if (m.written.items.len != 0) m.written.items[m.latest..] else wrote;
        try self.note(m.name, "stopped: {s}", .{try run.cut(self.scratch, try run.flatten(self.scratch, closing), 240, try std.fmt.allocPrint(self.scratch, "members/{s}/last.md beside this file", .{m.name}))});
        // A worker with a message waiting is about to be woken, so it has not
        // stopped in any sense a watcher cares about.
        if (m.kind == .worker and !try self.waiting(m)) for (self.members) |*w| {
            if (w.in_step and w.kind == .watcher) w.nudge = true;
        };
    }

    /// Takes everything out of `m`'s inbox. Only between its turns.
    fn drain(self: *Host, m: *Member) !?Text {
        std.debug.assert(m.turn == null);
        const path = try run.inboxPath(self.scratch, self.dir_path, m.name);
        const files = try run.list(self.io, self.scratch, path, ".msg");
        if (files.len == 0) return null;
        const inbox = try Io.Dir.cwd().openDir(self.io, path, .{});
        defer inbox.close(self.io);
        var all: Io.Writer.Allocating = .init(self.scratch);
        for (files) |file| {
            const body = try inbox.readFileAlloc(self.io, file, self.scratch, .limited(1024 * 1024));
            try inbox.deleteFile(self.io, file);
            if (all.written().len != 0) try all.writer.writeAll("\n\n");
            try all.writer.writeAll(std.mem.trim(u8, body, &std.ascii.whitespace));
        }
        return all.written();
    }

    /// A member of the step that is working, or is about to be woken with
    /// messages. No step passes while there is one.
    fn stirring(self: *Host) !?*const Member {
        for (self.members) |*m| {
            if (m.in_step and (m.turn != null or try self.waiting(m))) return m;
        }
        return null;
    }

    fn waiting(self: *Host, m: *const Member) !bool {
        return (try run.list(self.io, self.scratch, try run.inboxPath(self.scratch, self.dir_path, m.name), ".msg")).len != 0;
    }

    /// The stream since `m` last looked, without its own lines. Empty when
    /// nothing has happened.
    fn news(self: *Host, m: *const Member) !Text {
        const lines = try run.linesFrom(self.io, self.scratch, self.dir_path, m.seen);
        var out: Io.Writer.Allocating = .init(self.scratch);
        var others: usize = 0;
        for (lines) |line| {
            if (!eql(u8, line.who, m.name)) others += 1;
        }
        const shown = 40;
        if (others > shown) try out.writer.print("  ({d} earlier lines are in {s}/stream.log)\n", .{ others - shown, self.dir_path });
        var index: usize = 0;
        for (lines) |line| {
            if (eql(u8, line.who, m.name)) continue;
            index += 1;
            if (index + shown > others) try out.writer.print("  {s} {s} {s}\n", .{ line.at, line.who, line.what });
        }
        return out.written();
    }

    fn look(self: *Host, m: *Member) !void {
        const said = try self.drain(m);
        const what = try self.news(m);
        const last = !self.anyWorkerWorking();
        var reports: Io.Writer.Allocating = .init(self.scratch);
        for (self.members) |w| if (w.in_step and w.kind == .worker)
            try reports.writer.print("{s}'s report is in {s}.\n", .{ w.name, try self.memberPath(&w, "last.md") });
        const prompt = try prompts.look(self.scratch, said, if (what.len == 0) "  nothing new\n" else what, last, try self.names(.worker, null), self.gateName(), reports.written());
        m.seen = self.stream_len;
        m.nudge = false;
        m.last_look = last;
        try self.start(m, prompt, null);
    }

    // ----------------------------------------------------------------- steps

    fn begin(self: *Host, index: usize) !void {
        const earlier: ?Text = if (index == 0) null else self.current().name;
        self.step = index;
        self.round = 1;
        self.said.clearRetainingCapacity();
        self.gate.written.deinit(self.gpa);
        self.gate = .{ .name = "gate", .model = self.current().gate.judge, .turns = self.gate.turns };
        self.gate_due = false;
        self.not_yets = 0;
        self.asks = null;
        self.setPhase(.working);
        const step = self.current();
        for (self.members) |*m| m.in_step = false;
        for (step.workerList()) |worker| {
            const m = self.member(worker.role).?;
            m.in_step = true;
            m.kind = .worker;
            m.task = worker.task;
            m.report = "";
        }
        for (step.watcherList()) |watcher| {
            const m = self.member(watcher).?;
            m.in_step = true;
            m.kind = .watcher;
            m.task = "";
            m.nudge = false;
            m.last_look = false;
        }
        try self.note("collab", "step {s} ({d} of {d}) started", .{ step.name, index + 1, self.playbook.steps.len });
        const at = self.now();
        for (self.members) |*m| if (m.in_step) {
            m.since_ms = at;
        };
        // Everyone's first prompt shows the whole team at work.
        const shown = try self.snapshot(true);
        try run.writeSnapshot(self.io, self.scratch, self.dir, shown);
        for (self.members) |*m| if (m.in_step) {
            const picture = try run.picture(self.io, self.scratch, self.dir_path, shown, .{ .member = m.name }, at, self.environ.get("HOME"));
            const prompt = try prompts.first(self.scratch, picture, m.name, m.kind, self.workdir, try self.names(.worker, m.name), self.gateName(), if (m.session != null) earlier else null);
            m.seen = self.stream_len;
            try self.start(m, prompt, null);
        };
    }

    fn judge(self: *Host) !void {
        const step = self.current();
        var tasks: Io.Writer.Allocating = .init(self.scratch);
        var reports: Io.Writer.Allocating = .init(self.scratch);
        var said: Io.Writer.Allocating = .init(self.scratch);
        for (self.members) |m| if (m.in_step and m.kind == .worker) {
            try tasks.writer.print("- {s}: {s}\n", .{ m.name, m.task });
            try reports.writer.print("--- {s} ---\n{s}\n--- end of {s} ---\n", .{ m.name, if (m.report.len == 0) "(it wrote nothing)" else m.report, m.name });
        };
        if (tasks.written().len == 0) try tasks.writer.writeAll("(this step has no workers)\n");
        if (reports.written().len == 0) try reports.writer.writeAll("(none)\n");
        for (self.said.items) |line| try said.writer.print("- {s}\n", .{line});
        for (self.members) |m| if (m.in_step and m.kind == .watcher and m.last_look and m.report.len != 0)
            try said.writer.print("- {s} (watcher), in its last look: {s}\n", .{ m.name, m.report });
        if (said.written().len == 0) try said.writer.writeAll("(nothing was said)\n");
        const input: prompts.GateInput = .{
            .goal = self.playbook.goal,
            .step = step.name,
            .position = try std.fmt.allocPrint(self.scratch, "{d} of {d}", .{ self.step + 1, self.playbook.steps.len }),
            .round = self.round,
            .done = step.gate.done,
            .workdir = self.workdir,
            .stream = try std.fs.path.join(self.scratch, &.{ self.dir_path, "stream.log" }),
            .tasks = tasks.written(),
            .reports = reports.written(),
            .said = said.written(),
        };
        const prompt = if (self.gate.session == null) try prompts.gateFirst(self.scratch, input) else try prompts.gateAgain(self.scratch, input);
        try self.start(&self.gate, prompt, prompts.verdict_schema);
    }

    fn ruled(self: *Host) !void {
        const ended = try self.reap(&self.gate);
        if (self.gate.unconfirmed_turn_pid != null)
            return self.fail("the gate's turn ended without confirming cleanup", .{});
        // A ruling made without what a woken member is about to do or say
        // would pass a step that is still moving.
        if (self.gate_set_aside or try self.stirring() != null) {
            self.gate_set_aside = false;
            return self.note("gate", "ruling set aside: a member was woken with a message while it was deciding, so it looks again", .{});
        }
        if (ended.code != 0)
            return self.fail("the gate's turn failed: {s}", .{ended.result.@"error" orelse "its process ended without a result"});
        const verdict = std.json.parseFromSliceLeaky(Verdict, self.scratch, ended.result.output orelse "", .{ .ignore_unknown_fields = true }) catch
            return self.fail("the gate did not answer with a verdict: {s}", .{agent.text.truncateUtf8Prefix(ended.result.output orelse "", 300)});
        switch (verdict.verdict) {
            .done => try self.passed("gate", verdict.reason),
            .not_yet => {
                self.not_yets += 1;
                if (self.not_yets < run.rounds_before_asking or self.current().workerList().len == 0)
                    return self.sentBack("gate", "The gate", verdict.reason);
                // Sending it back again would spend another round on the same
                // answer. The user can say what is missing.
                try self.note("gate", "not yet: {s}", .{verdict.reason});
                self.asks = try self.keep.dupe(u8, verdict.reason);
                self.setPhase(.gate);
                try self.note("collab", "step {s} waits on the user: its gate has said not yet {d} rounds running", .{ self.current().name, self.not_yets });
                try self.tellUser();
            },
        }
    }

    /// Called when a step starts waiting on the user, and when
    /// the run ends by itself. Every other session is in `agent collab wait`.
    fn tellUser(self: *Host) !void {
        const thread = switch (self.wake) {
            .message => |thread| thread,
            .background, .foreground => return,
        };
        const shown = try self.snapshot(false);
        const picture = try run.picture(self.io, self.scratch, self.dir_path, shown, .{ .user = self.wake }, self.now(), self.environ.get("HOME"));
        const message = try std.fmt.allocPrint(self.scratch, "From agent collab, about the run you started in {s}:\n\n{s}", .{ self.workdir, picture });
        const sent = if (std.process.run(self.scratch, self.io, .{
            .argv = &.{ "codex", "queue", "--thread", thread, "--message", message },
            .environ_map = self.environ,
        })) |result| result.term == .exited and result.term.exited == 0 else |_| false;
        if (!sent) return self.note("collab", "could not send the user's Codex session a message. It is told at its next prompt", .{});
        try run.markSeen(self.io, self.scratch, self.dir_path, shown);
        try self.note("collab", "sent the user's Codex session a message", .{});
    }

    /// The step no longer waits on the user for its model gate.
    fn released(self: *Host) void {
        self.asks = null;
        self.not_yets = 0;
    }

    fn passed(self: *Host, who: Text, reason: Text) !void {
        try self.note(who, "done: {s}", .{if (reason.len == 0) "no reason given" else reason});
        if (self.step + 1 < self.playbook.steps.len) return self.begin(self.step + 1);
        self.status = .done;
        try self.note("collab", "ended: every step passed its gate", .{});
    }

    fn sentBack(self: *Host, who: Text, judge_name: Text, reason: Text) !void {
        try self.note(who, "not yet: {s}", .{reason});
        const step = self.current();
        if (step.workerList().len == 0)
            return self.fail("the gate of step {s} said not yet, and the step has no workers to send it back to: {s}", .{ step.name, reason });
        self.round += 1;
        self.setPhase(.working);
        for (self.members) |*m| {
            if (!m.in_step) continue;
            m.last_look = false;
            if (m.kind != .worker) continue;
            m.report = "";
            // Messages that were waiting go with the reason.
            const waiting_words = try self.drain(m);
            const reason_prompt = try prompts.notYet(self.scratch, judge_name, step.name, self.round, reason, step.gate.done, m.task, self.playbook.goal);
            try self.start(m, if (waiting_words) |text| try std.fmt.allocPrint(self.scratch, "{s}\n\n{s}", .{ text, reason_prompt }) else reason_prompt, null);
        }
    }

    /// Moves the step along. Called on every pass, after requests and turns.
    fn advance(self: *Host) !void {
        // Only a message sent on purpose wakes a stopped member.
        for (self.members) |*m| {
            if (!m.in_step or m.turn != null or !try self.waiting(m)) continue;
            switch (m.kind) {
                .worker => {
                    const said = (try self.drain(m)).?;
                    try self.note("collab", "woke {s} with a message", .{m.name});
                    try self.start(m, try prompts.woken(self.scratch, m.name, said, self.gateName()), null);
                },
                .watcher => try self.look(m),
            }
        }
        if (self.phase != .working and self.anyWorkerWorking()) {
            if (self.gate.turn != null) self.gate_set_aside = true;
            self.gate_due = false;
            self.released();
            self.setPhase(.working);
        }
        // A watcher woken with a message at the gate has another last look, and
        // the gate waits for it.
        if (self.phase == .gate) for (self.members) |m| if (m.in_step and m.kind == .watcher and m.turn != null) {
            if (self.gate.turn != null) self.gate_set_aside = true;
            self.gate_due = false;
            self.asks = null;
            self.setPhase(.last_look);
            break;
        };
        switch (self.phase) {
            .working => {
                const working = self.anyWorkerWorking();
                for (self.members) |*m| {
                    if (!m.in_step or m.kind != .watcher or m.turn != null) continue;
                    const due = m.nudge or (working and self.now() - m.since_ms >= watch_interval_ms);
                    if (due and (try self.news(m)).len != 0) try self.look(m);
                }
                if (!working) {
                    for (self.members) |*m| {
                        if (m.in_step and m.kind == .watcher and m.turn == null) m.nudge = true;
                    }
                    self.setPhase(.last_look);
                }
            },
            .last_look => {
                var looking = false;
                for (self.members) |*m| {
                    if (!m.in_step or m.kind != .watcher) continue;
                    if (m.turn == null and m.nudge) {
                        if ((try self.news(m)).len != 0) try self.look(m) else m.nudge = false;
                    }
                    if (m.turn != null) looking = true;
                }
                if (!looking) {
                    self.setPhase(.gate);
                    if (self.userJudges()) {
                        try self.note("collab", "step {s} waits on the user", .{self.current().name});
                        try self.tellUser();
                    } else self.gate_due = true;
                }
            },
            .gate => if (self.gate_due and self.gate.turn == null) {
                self.gate_due = false;
                try self.judge();
            },
        }
    }

    // -------------------------------------------------------------- requests

    const Heard = struct { name: Text, state: Text, gets_it: Text };

    fn reply(self: *Host, stem: Text, code: u8, value: anytype, help: []const Text) !void {
        const text = try run.document(self.scratch, value, help);
        var out: Io.Writer.Allocating = .init(self.scratch);
        try agent.codec.Json(run.Reply).encode(&out.writer, .{ .code = code, .text = text });
        const requests = try self.dir.openDir(self.io, "requests", .{});
        defer requests.close(self.io);
        try run.writeWhole(self.io, requests, try std.fmt.allocPrint(self.scratch, "{s}.reply", .{stem}), out.written());
    }

    fn serve(self: *Host) !void {
        const path = try std.fs.path.join(self.scratch, &.{ self.dir_path, "requests" });
        for (try run.list(self.io, self.scratch, path, ".req")) |file| {
            const stem = file[0 .. file.len - ".req".len];
            const bytes = try self.dir.readFileAlloc(self.io, try std.fs.path.join(self.scratch, &.{ "requests", file }), self.scratch, .limited(4 * 1024 * 1024));
            try self.dir.deleteFile(self.io, try std.fs.path.join(self.scratch, &.{ "requests", file }));
            const request = std.json.parseFromSliceLeaky(run.Request, self.scratch, bytes, .{}) catch continue;
            switch (request.ask) {
                .say => try self.say(stem, request),
                .done, .not_yet => try self.answer(stem, request),
                .stop => {
                    try self.stop("the user stopped it");
                    if (self.status == .stopped) {
                        try self.reply(stem, 0, struct { collab: Text }{ .collab = try std.fmt.allocPrint(self.scratch, "{s} stopped. Its turn controllers exited", .{self.name}) }, &.{});
                    } else {
                        try self.reply(stem, 1, struct { @"error": Text }{ .@"error" = self.detail.? }, &.{});
                    }
                },
            }
            if (self.status != .running) return;
        }
    }

    fn say(self: *Host, stem: Text, request: run.Request) !void {
        const Refusal = struct { @"error": Text };
        const speaker: ?*Member = if (request.from) |name| self.member(name) else null;
        const from = if (speaker) |m| try std.fmt.allocPrint(self.scratch, "{s} ({t})", .{ m.name, m.kind }) else "The user";
        const command: Text = if (speaker == null) "agent collab say" else "agent say";
        var audience: std.ArrayList(*Member) = .empty;
        var to_gate = false;
        const watcher = speaker != null and speaker.?.kind == .watcher;
        // Once every worker has stopped, a watcher's messages go to the gate
        // and wake nobody, whoever they name.
        const gate_only = watcher and !self.anyWorkerWorking();
        if (request.to) |name| {
            const target = self.member(name);
            if (target == null or !target.?.in_step or target == speaker) {
                const valid = try self.names(null, if (speaker) |m| m.name else null);
                return self.reply(stem, 2, Refusal{
                    .@"error" = if (target != null and target == speaker)
                        "--to names you. Name another member, or leave --to out. Nothing was delivered"
                    else
                        try std.fmt.allocPrint(self.scratch, "nobody named '{s}' is in step {s}. Nothing was delivered", .{ name, self.current().name }),
                }, &.{
                    if (valid.len == 0) "Nobody else is in this step" else try std.fmt.allocPrint(self.scratch, "{s} --to NAME MESSAGE, where NAME is one of: {s}", .{ command, valid }),
                    try std.fmt.allocPrint(self.scratch, "{s} MESSAGE, without --to, reaches everyone your role speaks to", .{command}),
                });
            }
            if (gate_only) return self.reply(stem, 1, Refusal{
                .@"error" = "the workers have stopped. A watcher can send its findings to the gate",
            }, &.{"Use agent say MESSAGE to tell the gate"});
            try audience.append(self.scratch, target.?);
        } else {
            // A watcher speaks to the workers while any is working, and always to the gate.
            to_gate = watcher;
            for (self.members) |*m| {
                if (!m.in_step or m == speaker) continue;
                if (watcher and (m.kind != .worker or gate_only)) continue;
                try audience.append(self.scratch, m);
            }
        }
        const named = request.to;
        if (speaker == null and audience.items.len == 0)
            return self.reply(stem, 0, struct { heard: Text }{ .heard = try std.fmt.allocPrint(self.scratch, "nobody is in step {s}, so nothing was delivered", .{self.current().name}) }, &.{});
        const message = std.mem.trim(u8, request.text, &std.ascii.whitespace);
        var rows: std.ArrayList(Heard) = .empty;
        const inbox_stamp: u64 = @intCast(self.now());
        for (audience.items) |m| {
            const inbox = try self.dir.createDirPathOpen(self.io, try std.fs.path.join(self.scratch, &.{ "members", m.name, "inbox" }), .{ .permissions = .fromMode(0o700) });
            defer inbox.close(self.io);
            // What the member reads in the middle of its work. Its first
            // prompt told it to expect exactly these openings.
            const text = if (speaker) |teammate|
                try std.fmt.allocPrint(self.scratch, "Your teammate @{s} says{s}: {s}\n", .{ teammate.name, if (named != null) ", to you only" else "", message })
            else
                try std.fmt.allocPrint(self.scratch, "The user says{s}: {s}\n", .{ if (named != null) ", to you only" else "", message });
            // Names sort by the time said. The host alone writes them, one at a time.
            try run.writeWhole(self.io, inbox, try std.fmt.allocPrint(self.scratch, "{d:0>15}-{d:0>6}.msg", .{ inbox_stamp, self.events }), text);
            try rows.append(self.scratch, .{
                .name = m.name,
                .state = if (m.turn != null) "working" else "stopped",
                .gets_it = if (m.turn != null) "after its current command" else "woken now",
            });
        }
        if (to_gate or audience.items.len == 0) try rows.append(self.scratch, .{
            .name = if (self.userJudges()) pb.user else "gate",
            .state = if (self.phase == .gate) "deciding" else "waiting",
            .gets_it = "reads it before it rules",
        });
        const who = if (speaker) |m| m.name else pb.user;
        if (named) |name| {
            try self.note(who, "sent a message to {s}", .{name});
        } else {
            try self.said.append(self.keep, try std.fmt.allocPrint(self.keep, "{s}: {s}", .{ from, message }));
            try self.note(who, "said: {s}", .{message});
        }
        try self.reply(stem, 0, struct { heard: []const Heard }{ .heard = rows.items }, &.{});
    }

    fn answer(self: *Host, stem: Text, request: run.Request) !void {
        const Done = struct { collab: Text };
        const step = self.current();
        const stirring_member = try self.stirring();
        if (stirring_member != null or !(self.phase == .gate and (self.userJudges() or self.asks != null))) {
            const asks_you = self.userJudges() or self.asks != null;
            return self.reply(stem, 0, Done{ .collab = try std.fmt.allocPrint(self.scratch, "step {s} is not waiting on you, so nothing changed. {s}", .{
                step.name,
                if (!asks_you)
                    try std.fmt.allocPrint(self.scratch, "Its gate is a model, and asks you only after {d} rounds of not yet", .{run.rounds_before_asking})
                else if (stirring_member) |m|
                    try std.fmt.allocPrint(self.scratch, "{s} is working. It asks you when everyone in it has stopped", .{m.name})
                else
                    "It asks you when everyone in it has stopped",
            }) }, &.{if (asks_you) self.wake.help() else "agent collab shows where the run stands"});
        }
        const text = std.mem.trim(u8, request.text, &std.ascii.whitespace);
        if (request.ask == .not_yet and step.workerList().len == 0) {
            return self.reply(stem, 1, struct { @"error": Text }{
                .@"error" = try std.fmt.allocPrint(self.scratch, "step {s} has no workers, so there is nobody to send a reason back to", .{step.name}),
            }, &.{ "agent collab done ['TEXT'] passes the step", "agent collab stop ends the run" });
        }
        self.released();
        switch (request.ask) {
            .done => try self.passed(pb.user, if (text.len == 0) "accepted" else text),
            .not_yet => try self.sentBack(pb.user, "The user", text),
            else => unreachable,
        }
        const what: Text = switch (self.status) {
            .done => try std.fmt.allocPrint(self.scratch, "step {s} passed. That was the last step: {s} is done", .{ step.name, self.name }),
            else => if (request.ask == .done)
                try std.fmt.allocPrint(self.scratch, "step {s} passed. Step {s} has started", .{ step.name, self.current().name })
            else
                try std.fmt.allocPrint(self.scratch, "step {s} went back to {s} with your reason. This is round {d}", .{ step.name, try self.names(.worker, null), self.round }),
        };
        try self.reply(stem, 0, Done{ .collab = what }, if (self.status == .running) &.{self.wake.help()} else &.{});
    }

    // ---------------------------------------------------------------- ending

    /// Lets the turn owners clean up their provider groups. If an owner dies
    /// or does not finish within the grace period, cleanup is unconfirmed.
    fn halt(self: *Host) !void {
        var all: std.ArrayList(*Turn) = .empty;
        for (self.members) |m| if (m.turn) |turn| try all.append(self.scratch, turn);
        if (self.gate.turn) |turn| try all.append(self.scratch, turn);
        for (all.items) |turn| if (!turn.exited.load(.acquire)) {
            std.posix.kill(turn.pid, .TERM) catch {};
            // A suspended turn still owns its provider group. Let it handle
            // termination and finish cleaning up that group.
            std.posix.kill(turn.pid, .CONT) catch {};
        };
        const deadline = Io.Clock.Timestamp.fromNow(self.io, .{ .raw = stop_grace, .clock = .awake });
        while (true) {
            var left = false;
            for (all.items) |turn| if (!turn.exited.load(.acquire)) {
                left = true;
            };
            if (!left) break;
            if (deadline.durationFromNow(self.io).raw.nanoseconds <= 0) {
                self.waiters.cancel(self.io);
                break;
            }
            if (self.now() - self.written_ms >= 1000) try self.save();
            try self.io.sleep(.fromMilliseconds(50), .awake);
        }
        for (self.members) |*m| if (m.turn != null) {
            _ = self.release(m);
        };
        if (self.gate.turn != null) _ = self.release(&self.gate);
    }

    fn stop(self: *Host, reason: Text) !void {
        try self.halt();
        if (try self.unconfirmedCleanup()) |detail| {
            self.status = .failed;
            self.detail = detail;
            return self.note("collab", "failed: {s}", .{detail});
        }
        self.status = .stopped;
        self.detail = try self.keep.dupe(u8, reason);
        try self.note("collab", "stopped: {s}", .{reason});
    }

    fn fail(self: *Host, comptime fmt: Text, args: anytype) !void {
        try self.halt();
        self.status = .failed;
        self.detail = try std.fmt.allocPrint(self.keep, fmt, args);
        if (try self.unconfirmedCleanup()) |detail|
            self.detail = try std.fmt.allocPrint(self.keep, "{s}; {s}", .{ self.detail.?, detail });
        try self.note("collab", "failed: {s}", .{self.detail.?});
    }

    fn unconfirmedCleanup(self: *Host) !?Text {
        var affected: std.ArrayList(Text) = .empty;
        for (self.members) |m| if (m.unconfirmed_turn_pid != null) try affected.append(self.scratch, m.name);
        if (self.gate.unconfirmed_turn_pid != null) try affected.append(self.scratch, "gate");
        if (affected.items.len == 0) return null;
        return try std.fmt.allocPrint(self.keep, "provider cleanup is unconfirmed for {s}; see the turn controller PIDs in the team view", .{
            try run.listNames(self.scratch, affected.items),
        });
    }
};

/// `agent collab host DIR`: runs the run in `dir_path` until it ends.
pub fn main(init: std.process.Init, dir_path: Text) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const keep = init.arena.allocator();
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const first = try run.readSnapshot(io, keep, dir_path);
    var mistakes: pb.Mistakes = .empty;
    const loaded = try pb.load(io, keep, gpa, try std.fs.path.join(keep, &.{ dir_path, "playbook.json" }), &mistakes);
    const playbook = loaded.playbook;
    const members = try keep.alloc(Member, playbook.roleList().len);
    for (members, playbook.roleList()) |*m, role| m.* = .{ .name = role.name, .model = role.model, .charter = role.charter };

    const stream = try dir.createFile(io, "stream.log", .{ .truncate = false });
    defer stream.close(io);
    var host: Host = .{
        .io = io,
        .gpa = gpa,
        .keep = keep,
        .scratch = scratch,
        .scratch_state = &scratch_state,
        .environ = init.environ_map,
        .wake = .detect(init.environ_map),
        .dir_path = dir_path,
        .dir = dir,
        // DIR is STATE/zig/collabs/NAME.
        .state = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(dir_path).?).?).?,
        .exe = try std.process.executablePathAlloc(io, keep),
        .playbook = playbook,
        .name = first.name,
        .workdir = first.workdir,
        .started_ms = first.started_ms,
        .members = members,
        .gate = .{ .name = "gate", .model = "" },
        .stream = stream,
        .stream_len = try stream.length(io),
    };
    var signals: main_mod.Signals = .{};
    try signals.install();
    defer signals.restore();

    try host.note("collab", "{s} started in {s}", .{ host.name, host.workdir });
    runLoop(&host, &signals.cancel) catch |err| {
        host.fail("the host failed ({s})", .{@errorName(err)}) catch {};
    };
    host.save() catch {};
    // Whoever stopped a run knows it has ended.
    if (host.status != .stopped) {
        host.tellUser() catch {};
        host.save() catch {};
    }
    host.waiters.cancel(io);
    for (host.members) |*m| m.written.deinit(gpa);
    host.gate.written.deinit(gpa);
    host.said.deinit(keep);
    return if (host.status == .failed) 1 else 0;
}

fn runLoop(host: *Host, cancel: *const agent.Cancel) !void {
    try host.begin(0);
    while (host.status == .running) {
        if (cancel.isTriggered() catch false) {
            try host.stop("the host was told to stop");
            break;
        }
        try host.serve();
        if (host.status != .running) break;
        for (host.members) |*m| if (m.turn) |turn| {
            if (turn.exited.load(.acquire)) try host.stopped(m) else try host.pump(m);
            if (host.status != .running) return;
        };
        if (host.gate.turn) |turn| {
            if (turn.exited.load(.acquire)) try host.ruled() else try host.pump(&host.gate);
        }
        if (host.status != .running) break;
        try host.advance();
        if (host.dirty or host.now() - host.written_ms >= 1000) try host.save();
        _ = host.scratch_state.reset(.retain_capacity);
        try host.io.sleep(pass_interval, .awake);
    }
}
