//! `Workflow` proving binary: ONE generic author/critic review workflow run on two drivers.
//!
//!   workflow-demo --mode tape   offline replay through `TapeDriver` (no credentials or network)
//!   workflow-demo --mode live   real `codex exec` sessions through `LiveDriver`
//!
//! Options: `--model <id>` (default `gpt-6.2-sol`), `--codex-home <dir>` (default `$CODEX_HOME`
//! or `~/.codex`), `--evidence-dir <dir>` (default `.zig-cache/workflow-demo/<mode>-<optimize>`,
//! cleared before each run).
//!
//! The workflow exercises a nested scope, context shadowing, a warm author session reused in
//! the child scope, a typed `Codec(T)` verdict (with one wire repair on tape), explicit
//! verdicts, and `run.finish(.ok)`. Both modes run under `std.heap.DebugAllocator` and fail
//! unless it reports zero leaks and `run.jsonl` holds the expected well-formed records.

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent");

const wf = agent.workflow;

/// The critic's typed verdict, decoded with `Codec(Review)`.
pub const Review = struct {
    approved: bool,
    issues: []const []const u8,
};

pub const Outcome = struct {
    draft: []const u8,
    review: Review,
    revision: ?[]const u8,
};

/// The workflow under test. Identical compiled code for every driver.
pub fn reviewWorkflow(comptime W: type, run: *W.Run) !Outcome {
    const root = run.root();
    try root.set("brief", "A two-sentence product blurb for a pocket weather station that hikers clip to a backpack.");
    try root.set("tone", "plain and factual");

    const author = try root.session("author", .{});
    const draft = try author.prompt(root, "Write the blurb described in the brief. Reply with the blurb only. Do not use any tools.", .{});

    // Review round in a nested scope, closed when this block exits (success or error).
    const review = try root.enter("review");
    defer review.close();
    const round = reviewRound(W, review, author, draft) catch |err| {
        review.fail(@errorName(err));
        return err;
    };
    return .{ .draft = draft, .review = round.review, .revision = round.revision };
}

/// `tone` is shadowed in `review`; the author session is warm (opened at root) and its next
/// turn is attributed to `review`.
fn reviewRound(comptime W: type, review: *W.Scope, author: *W.Session, draft: []const u8) !struct {
    review: Review,
    revision: ?[]const u8,
} {
    try review.set("tone", "punchy, at most 30 words");
    try review.set("draft", draft);

    const critic = try review.session("critic", .{});
    const verdict = try critic.generate(
        Review,
        review,
        "Review the draft against the brief and tone. Set `approved` only if it needs no changes, " ++
            "and list each concrete problem in `issues`. Do not use any tools.",
        .{},
    );
    if (verdict.approved) return .{ .review = verdict, .revision = null };

    try review.setJson("critique", verdict);
    const revision = try author.prompt(
        review,
        "Revise your blurb to address the critique and the tone. Reply with the blurb only.",
        .{ .context = .{ .only = &.{ "critique", "tone" } } },
    );
    return .{ .review = verdict, .revision = revision };
}

const Mode = enum { tape, live };

const Args = struct {
    mode: Mode = .tape,
    model: []const u8 = "gpt-6.2-sol",
    codex_home: ?[]const u8 = null,
    evidence_dir: ?[]const u8 = null,
};

fn parseArgs(argv: []const [:0]const u8) ?Args {
    var args: Args = .{};
    var i: usize = 1;
    while (i + 1 < argv.len) : (i += 2) {
        const flag: []const u8 = argv[i];
        const value: []const u8 = argv[i + 1];
        if (std.mem.eql(u8, flag, "--mode")) {
            args.mode = std.meta.stringToEnum(Mode, value) orelse return null;
        } else if (std.mem.eql(u8, flag, "--model")) {
            args.model = value;
        } else if (std.mem.eql(u8, flag, "--codex-home")) {
            args.codex_home = value;
        } else if (std.mem.eql(u8, flag, "--evidence-dir")) {
            args.evidence_dir = value;
        } else return null;
    }
    return if (i == argv.len) args else null;
}

pub fn main(init: std.process.Init) u8 {
    const argv = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    const args = parseArgs(argv) orelse {
        std.debug.print("usage: workflow-demo [--mode tape|live] [--model ID] [--codex-home DIR] [--evidence-dir DIR]\n", .{});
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

    const evidence_dir = args.evidence_dir orelse blk: {
        const dir = try std.fmt.allocPrint(arena, ".zig-cache/workflow-demo/{s}-{s}", .{ @tagName(args.mode), @tagName(builtin.mode) });
        // Only the default directory is cleared; `run.jsonl` is created exclusively.
        try std.Io.Dir.cwd().deleteTree(io, dir);
        break :blk dir;
    };
    const workdir = try std.process.currentPathAlloc(io, arena);

    const roles = [_]wf.RoleBinding{
        .{ .role = "author", .provider = .codex, .model = args.model, .access = .@"read-only" },
        .{ .role = "critic", .provider = .codex, .model = args.model, .access = .@"read-only", .effort = .high },
    };
    const opts: wf.RunOptions = .{
        .run_id = "workflow-demo",
        .evidence_dir = evidence_dir,
        .workdir = workdir,
        .roles = &roles,
    };

    var printer: Printer = .{};
    switch (args.mode) {
        .tape => {
            var tape = try wf.TapeDriver.init(gpa, &tape_script);
            defer tape.deinit();
            const outcome = try runOnce(wf.Workflow(wf.TapeDriver, *Printer), gpa, io, &tape, opts, &printer);
            if (outcome.review.approved or outcome.revision == null) return error.UnexpectedTapeOutcome;
            if (tape.remaining() != 0) return error.TapeNotFullyReplayed;
            // The warm author revision is attributed to the review scope.
            const last = tape.calls.items[tape.calls.items.len - 1];
            if (!std.mem.eql(u8, last.ref.session, "root/author.1") or !std.mem.eql(u8, last.ref.scope, "root/review.1")) {
                return error.WarmSessionMisattributed;
            }
        },
        .live => {
            const codex_home = args.codex_home orelse env.get("CODEX_HOME") orelse
                try std.fs.path.join(arena, &.{ env.get("HOME") orelse return error.MissingHome, ".codex" });
            var live = wf.LiveDriver.init(.{ .codex_home = codex_home, .parent_env = env });
            _ = try runOnce(wf.Workflow(wf.LiveDriver, *Printer), gpa, io, &live, opts, &printer);
        },
    }

    try verifyJournal(gpa, io, evidence_dir, args.mode);
}

fn runOnce(comptime W: type, gpa: std.mem.Allocator, io: std.Io, drv: *W.Driver, opts: wf.RunOptions, printer: *Printer) !Outcome {
    const run = try W.Run.init(gpa, io, drv, opts, printer);
    defer run.deinit();

    const outcome = reviewWorkflow(W, run) catch |err| {
        run.finish(.failed);
        return err;
    };
    run.finish(.ok);

    std.debug.print("\ndraft:    {s}\n", .{outcome.draft});
    std.debug.print("approved: {}\n", .{outcome.review.approved});
    for (outcome.review.issues) |issue| std.debug.print("  - {s}\n", .{issue});
    if (outcome.revision) |r| std.debug.print("revision: {s}\n", .{r});
    if (run.closeErrors().len != 0) return error.CloseErrors;
    std.debug.print("run.jsonl: {s}\n", .{run.journalPath()});
    return outcome;
}

/// Inline `EventSink`: prints a one-line trace of each provider event.
const Printer = struct {
    pub fn onEvent(_: *Printer, ev: agent.Event) void {
        switch (ev) {
            .session_bound => |b| std.debug.print("  [session] {s}\n", .{b.native_id}),
            .tool_started => |t| std.debug.print("  [tool] {s}\n", .{t.name}),
            .text_delta => |t| if (t.final) std.debug.print("  [text] {d} bytes\n", .{t.text.len}),
            else => {},
        }
    }
};

fn tokens(comptime input: u64, comptime output: u64) agent.Usage {
    return .{ .models = .{ .entries = &.{.{
        .key = "gpt-6.2-sol",
        .value = .{ .tokens = .{ .input = input, .output = output } },
    }} } };
}

/// Raw responses for the tape run, including one wire rejection that the critic repairs.
const tape_script = [_]wf.TapeDriver.Step{
    .{
        .role = "author",
        .output = "Meet Breeze, a pocket weather station that clips to your pack. It tracks temperature, pressure, and incoming storms.",
        .usage = tokens(180, 40),
    },
    .{
        .role = "critic",
        .attempt = 1,
        .output = "Verdict: not approved. The draft is too long.",
        .usage = tokens(260, 20),
    },
    .{
        .role = "critic",
        .attempt = 2,
        .output = "{\"approved\":false,\"issues\":[\"Reads flat for a punchy tone\",\"Lead with the storm warning\"]}",
        .usage = tokens(40, 30),
    },
    .{
        .role = "author",
        .output = "Storm coming? Breeze knows first. Clip this pocket weather station to your pack and hike ahead of the weather.",
        .usage = tokens(120, 30),
    },
};

/// Checks that `run.jsonl` is well formed and tells the story of the run.
fn verifyJournal(gpa: std.mem.Allocator, io: std.Io, evidence_dir: []const u8, mode: Mode) !void {
    const path = try std.fs.path.join(gpa, &.{ evidence_dir, wf.journal.file_name });
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 * 1024 * 1024));
    defer gpa.free(bytes);

    var counts: std.StringHashMapUnmanaged(usize) = .empty;
    defer counts.deinit(gpa);
    var run_outcome: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var seq: i64 = 0;
    var parse_arena = std.heap.ArenaAllocator.init(gpa);
    defer parse_arena.deinit();
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, parse_arena.allocator(), line, .{});
        const obj = value.object;
        if (obj.get("seq").?.integer != seq) return error.JournalSeqGap;
        seq += 1;
        const event = obj.get("event").?.string;
        const gop = try counts.getOrPut(gpa, event);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        if (std.mem.eql(u8, event, "run_ended")) run_outcome = obj.get("outcome").?.string;
    }

    const expect = struct {
        fn count(c: *const std.StringHashMapUnmanaged(usize), event: []const u8, n: usize) !void {
            const got = c.get(event) orelse 0;
            if (got != n) {
                std.debug.print("run.jsonl: expected {d} {s} row(s), found {d}\n", .{ n, event, got });
                return error.JournalMismatch;
            }
        }
    };
    try expect.count(&counts, "run_started", 1);
    try expect.count(&counts, "scope_began", 2);
    try expect.count(&counts, "session_created", 2);
    try expect.count(&counts, "turn_started", if (counts.get("value_set") == 5) 3 else 2);
    try expect.count(&counts, "scope_ended", 2);
    try expect.count(&counts, "session_closed", 2);
    try expect.count(&counts, "run_ended", 1);
    try expect.count(&counts, "contract_violation", 0);
    if (mode == .tape) {
        try expect.count(&counts, "turn_attempt_rejected", 1);
        try expect.count(&counts, "turn_ended", 3);
    }
    if (run_outcome == null or !std.mem.eql(u8, run_outcome.?, "ok")) return error.RunNotOk;
    std.debug.print("run.jsonl: {d} well-formed rows verified\n", .{seq});
}
