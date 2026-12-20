//! `Workflow` proving binary: ONE generic workflow function run against two drivers.
//!
//!   workflow-demo --mode tape   offline replay through `TapeDriver` (no credentials or network)
//!   workflow-demo --mode live   real 2-turn warm `codex exec` conversation through `LiveDriver`
//!
//! Options: `--model <id>`, `--access <full|workspace|read-only>` (default `read-only`),
//! `--evidence-dir <dir>` (default `.zig-cache/workflow-demo/<mode>/<optimization>`).
//!
//! Both modes run under `std.heap.DebugAllocator` and fail unless it reports zero leaks and
//! `run.jsonl` holds the expected lifecycle records.

const std = @import("std");
const agent = @import("agent");

const Workflow = agent.Workflow;
const codec = agent.codec;

const marker = "ZEBRA-7421";

const DemoMarker = struct { token: []const u8 };

pub const DemoReply = struct {
    summary: []const u8,
    items: []const []const u8,
    marker_echo: []const u8,
};

/// The workflow under test. Identical compiled code for every driver.
pub fn runTwoTurnDemo(comptime Driver: type, run: *Workflow(Driver).Run, io: std.Io) !void {
    _ = io;
    const root = run.root();
    try root.set("topic", "Three practical benefits of append-only logs.");

    const scope = try root.child("demo");
    defer scope.end();
    try scope.setJson(DemoMarker, "marker", .{ .token = marker });

    const writer = try scope.session("writer");

    // Turn 1: prose, with all visible context (`topic`, `marker`) rendered after the prompt.
    const ack = try writer.prompt(
        scope,
        "Acknowledge the marker token and the topic below in one short sentence. Do not use any tools.",
        .{},
    );
    std.debug.print("turn 1 (prompt): {s}\n", .{ack});
    if (ack.len == 0) return error.EmptyAcknowledgement;

    // Turn 2: typed, warm continuation on the same session. Context is withheld, so the
    // marker can only come from the conversation so far.
    var detail: agent.workflow.TurnDetail = .{};
    const reply = try writer.generate(
        DemoReply,
        scope,
        "Now answer as JSON: `summary` is one sentence on the topic, `items` lists exactly three " ++
            "short benefits, and `marker_echo` repeats the marker token from earlier in this conversation exactly.",
        .{ .context = .none, .detail_out = &detail },
    );
    std.debug.print("turn 2 (generate): summary={s}\n", .{reply.summary});
    for (reply.items) |item| std.debug.print("  - {s}\n", .{item});
    std.debug.print("  marker_echo={s} attempts={d} generation={d}\n", .{ reply.marker_echo, detail.attempts, detail.generation });

    if (reply.items.len != 3) return error.ExpectedThreeItems;
    if (!std.mem.eql(u8, reply.marker_echo, marker)) return error.MarkerNotEchoed;
    if (detail.generation != 2 or detail.outcome != .completed) return error.UnexpectedTurnDetail;
}

const Mode = enum { tape, live };

const Args = struct {
    mode: Mode = .tape,
    model: []const u8 = "gpt-6.2-sol",
    access: agent.Access = .@"read-only",
    evidence_dir: ?[]const u8 = null,
};

fn parseArgs(argv: []const []const u8) ?Args {
    var args: Args = .{};
    var i: usize = 1;
    while (i + 1 < argv.len) : (i += 2) {
        const value = argv[i + 1];
        if (std.mem.eql(u8, argv[i], "--mode")) {
            args.mode = std.meta.stringToEnum(Mode, value) orelse return null;
        } else if (std.mem.eql(u8, argv[i], "--model")) {
            args.model = value;
        } else if (std.mem.eql(u8, argv[i], "--access")) {
            args.access = std.meta.stringToEnum(agent.Access, value) orelse return null;
        } else if (std.mem.eql(u8, argv[i], "--evidence-dir")) {
            args.evidence_dir = value;
        } else return null;
    }
    return if (i == argv.len) args else null;
}

pub fn main(init: std.process.Init) u8 {
    const argv = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    const args = parseArgs(argv) orelse {
        std.debug.print("usage: workflow-demo [--mode tape|live] [--model ID] [--access full|workspace|read-only] [--evidence-dir DIR]\n", .{});
        return 2;
    };

    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    const result = runMode(debug_allocator.allocator(), init.io, init.environ_map, args);
    const leaked = debug_allocator.deinit() != .ok;

    result catch |err| {
        std.debug.print("workflow-demo: FAILED: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (leaked) {
        std.debug.print("workflow-demo: FAILED: DebugAllocator reported leaks\n", .{});
        return 1;
    }
    std.debug.print("workflow-demo: OK (mode={s}, 0 leaks)\n", .{@tagName(args.mode)});
    return 0;
}

fn runMode(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: Args) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cwd = std.Io.Dir.cwd();
    const evidence_dir = args.evidence_dir orelse
        try std.fs.path.join(arena, &.{ ".zig-cache", "workflow-demo", @tagName(args.mode), @tagName(@import("builtin").mode) });
    const workdir_rel = try std.fs.path.join(arena, &.{ evidence_dir, "work" });
    try cwd.createDirPath(io, workdir_rel);
    const workdir = try cwd.realPathFileAlloc(io, workdir_rel, arena);
    const journal_path = try std.fs.path.join(arena, &.{ evidence_dir, agent.workflow.journal.file_name });
    if (args.evidence_dir == null) cwd.deleteFile(io, journal_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const opts: agent.RunOptions = .{
        .evidence_dir = evidence_dir,
        .workdir = workdir,
        .roles = &.{.{ .role = "writer", .binding = .{ .model = args.model, .access = args.access, .effort = .low } }},
    };

    switch (args.mode) {
        .tape => {
            var driver = try agent.TapeDriver.init(gpa, &.{
                .{ .output = "Acknowledged marker " ++ marker ++ " and the append-only logs topic." },
                .{ .output =
                \\{"summary":"Append-only logs are simple and auditable.","items":["crash safety","easy replication","cheap audit trail"],"marker_echo":"ZEBRA-7421"}
                },
            });
            defer driver.deinit();
            try runWith(agent.TapeDriver, gpa, io, &driver, opts);
            if (driver.requests().len != 2) return error.UnexpectedTapeRequests;
        },
        .live => {
            const codex_home = env.get("CODEX_HOME") orelse
                try std.fs.path.join(arena, &.{ env.get("HOME") orelse return error.HomeNotSet, ".codex" });
            var driver: agent.LiveDriver = .{ .codex_home = codex_home, .parent_env = env };
            try runWith(agent.LiveDriver, gpa, io, &driver, opts);
        },
    }

    try checkJournal(arena, io, journal_path);
}

fn runWith(comptime Driver: type, gpa: std.mem.Allocator, io: std.Io, driver: *Driver, opts: agent.RunOptions) !void {
    var run = try Workflow(Driver).Run.init(gpa, io, driver, opts);
    defer run.deinit();
    try runTwoTurnDemo(Driver, &run, io);
    run.finish();

    for (run.closeErrors()) |ce| std.debug.print("close error: {s} [{s}]: {s}\n", .{ ce.scope, ce.role, ce.message });
    if (run.closeErrors().len != 0 or run.droppedCloseErrors() != 0) return error.CloseErrors;
    if (run.logErrorCount() != 0) return error.JournalWriteErrors;
}

const DemoJournalRow = agent.workflow.journal.Row;

/// Only the typed turn can add rejection / retry pairs before its final settlement.
fn checkJournal(arena: std.mem.Allocator, io: std.Io, journal_path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, journal_path, arena, .limited(4 * 1024 * 1024));
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') return error.UnexpectedJournal;
    const expected = [_]std.meta.Tag(agent.workflow.RunEvent){
        .run_started,  .scope_began, .value_set,    .scope_began, .value_set,      .session_created,
        .turn_started, .turn_ended,  .turn_started, .turn_ended,  .session_closed, .scope_ended,
        .scope_ended,  .run_ended,
    };
    const C = codec.Codec(DemoJournalRow);
    var ws = codec.ExpandableWorkspace(C.Workspace.Cell).init(arena);
    defer ws.deinit();
    var lines = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], '\n');
    var seq: usize = 0;
    var next: usize = 0;
    var generation: u32 = 1;
    var attempt: u32 = 1;
    while (lines.next()) |line| : (seq += 1) {
        const row = try C.decodeWithWorkspace(arena, &ws, line, null);
        if (row.seq != seq or next >= expected.len) return error.UnexpectedJournal;
        if (row.event == .turn_attempt_rejected) {
            const turn = row.event.turn_attempt_rejected.turn;
            if (generation != 2 or expected[next] != .turn_ended or turn.generation != generation or turn.attempt != attempt)
                return error.UnexpectedJournal;
            attempt += 1;
            next -= 1;
            continue;
        }
        if (std.meta.activeTag(row.event) != expected[next]) return error.UnexpectedJournal;
        switch (row.event) {
            .turn_started => |start| {
                if (start.typed != (generation == 2) or start.turn.generation != generation or start.turn.attempt != attempt)
                    return error.UnexpectedJournal;
            },
            .turn_ended => |end| {
                if (end.outcome != .completed or end.turn.generation != generation or end.turn.attempt != attempt)
                    return error.UnexpectedJournal;
                generation += 1;
            },
            else => {},
        }
        next += 1;
    }
    if (next != expected.len) return error.UnexpectedJournal;
    std.debug.print("run.jsonl: {d} records at {s}\n", .{ seq, journal_path });
}
