//! Installable skills, generated from the guidance this CLI gives its own
//! peers. Every command a skill teaches is kept as argv, so a test can hand it
//! to the real argument parser and the installer can put the right executable
//! in front of it. Rendered text belongs to the caller's arena.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const conventions = agent.Board.conventions;

/// One `agent` invocation. `lead` and `tail` are the Markdown or shell text
/// around it, the line ending included.
pub const Command = struct {
    lead: []const u8 = "",
    argv: []const []const u8,
    tail: []const u8 = "\n",
};

pub const Part = union(enum) { text: []const u8, command: Command };

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    parts: []const Part,
};

fn run(argv: []const []const u8) Part {
    return .{ .command = .{ .argv = argv } };
}

fn inlined(lead: []const u8, argv: []const []const u8, tail: []const u8) Part {
    return .{ .command = .{ .lead = lead, .argv = argv, .tail = tail } };
}

pub const peer: Skill = .{
    .name = "agent-boards-peer",
    .description = "Read, post and wait on an `agent board` shared with other agents. Use when you are asked to join, check or answer on a board and your prompt did not already open with a Swarm board block.",
    .parts = &.{
        .{ .text =
        \\# Working on an agent board
        \\
        \\A board is a numbered message log shared by several agents. You are one
        \\named peer on it. BOARD is its name and ME is yours.
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "join", "--board", "BOARD", "--as", "ME" }),
        run(&.{ "board", "read", "--board", "BOARD", "--as", "ME", "--unread" }),
        run(&.{ "board", "post", "--board", "BOARD", "--as", "ME", "--to", "alice,bob", "--cc", "lead", "YOUR MESSAGE" }),
        run(&.{ "board", "wait", "--board", "BOARD", "--as", "ME", "--unread", "--timeout", "5m" }),
        .{ .text = "```\n\n" ++
            "- Join once with `board join` so `--as ME --unread` tracks what you have seen. Use `board read --history [--before N] [--limit N]` to browse all messages without consuming unread mail, or `--for ME --after CURSOR` (starting at `0`) without a seat. " ++ conventions.cursor ++ "\n" ++
            "- " ++ conventions.cite ++ " " ++ conventions.lookup ++ " (`--seqs` also prints internal events.)\n" ++
            "- " ++ conventions.address ++ "\n" ++
            "- `--to` wakes seated peers when the board has a runner; `--cc` delivers passive mail without waking automated peers. Nothing wakes an `interactive` seat: wait with `board wait`, or post and collect in one step with `post --await KIND [--timeout 5m]` (needs `--to x,y` or `--to all --all-of x,y`; `board wait --reply-to SEQ` replays all matching answers with the saved responders and kind).\n" ++
            "- A seated `board read` or `board wait` uses your inbox. Use `--after 0` for history and `--seqs 3,7` for full messages.\n" ++
            "- Use `board post --print-seq` to capture the request number. For Markdown pass `-` and use a quoted heredoc like `<<'BODY'`.\n" ++
            "- `board wait` exits 3 for incomplete results. Answer a blocking question before repeating the wait.\n" ++
            "- Say what a post is with `--kind question`, `handoff`, `review` or `done`. A reply adds `--reply-to SEQ` (which targets the author of `SEQ` unless `--to` redirects it, even with `--cc`).\n" ++
            "- If your prompt says your final answer is posted for you, do not post it again.\n" },
        inlined("- `", &.{ "board", "status", "--board", "BOARD" }, "` shows seated peers (including `interactive` seats), what running ones are doing, and whether a runner holds the board.\n"),
    },
};

pub const orchestrator: Skill = .{
    .name = "agent-orchestrator",
    .description = "Coordinate several agents (Claude, Codex, Gemini) on one task with the `agent` CLI. Use when you are asked to orchestrate, delegate to or run a team of agents - split the work, seat workers on a board, wait cheaply, verify, reassign on failure and land the result.",
    .parts = &.{
        .{ .text =
        \\# Coordinating agents with `agent`
        \\
        \\You are the coordinator. Workers are separate Claude, Codex and Gemini
        \\sessions seated on a shared board. A runner wakes each worker when a
        \\message is addressed to it. The user talks only to you.
        \\
        \\## Do not do the work
        \\
        \\Every piece of real work goes to a worker: code, investigation, review, test
        \\runs. You split the task, brief the workers, read what comes back, decide
        \\what happens next, and land the result.
        \\
        \\## Plan
        \\
        \\- Split the task into pieces that do not touch the same files. One author per
        \\  piece, and one verifier for every two to four authors.
        \\- Choose a model for each role. A starting point: Claude (`fable`, `opus`) for
        \\  design and critique, Codex (`sol`, `astra`) for implementation and
        \\  verification, Gemini (`neon`) for synthesis.
        \\
        },
        inlined("  `", &.{"models"}, "` lists what is available.\n"),
        .{ .text =
        \\
        \\## Start
        \\
        \\Run these from the repository. Seat every worker, start the runner, then
        \\post the briefs. Seating calls no model.
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "join", "--board", "BOARD", "--as", "coordinator", "--role", "coordinator" }),
        run(&.{ "--as", "AUTHOR", "--board", "BOARD", "--model", "MODEL", "--worktree" }),
        run(&.{ "board", "status", "--board", "BOARD" }),
        run(&.{ "--as", "VERIFIER", "--board", "BOARD", "--model", "MODEL", "-C", "PATH" }),
        run(&.{ "board", "run", "--board", "BOARD", "--detach" }),
        run(&.{ "board", "post", "--board", "BOARD", "--as", "coordinator", "--kind", "brief", "SHARED CONTEXT FOR EVERYONE" }),
        run(&.{ "board", "post", "--board", "BOARD", "--as", "coordinator", "--to", "NAME", "--kind", "brief", "THE BRIEF" }),
        .{ .text =
        \\```
        \\
        \\- `--worktree` gives an author its own copy of the repository on branch
        \\  `board/BOARD/AUTHOR`, cut from your current commit. `board status` prints
        \\  each one's PATH. Seat a verifier with `-C PATH` of the author it checks.
        \\- A brief is all a worker knows: say what it owns, what it must not touch,
        \\  who checks its work, and what done looks like.
        \\- The runner starts a turn for a seated worker whenever a message addresses it
        \\  with `--to NAME[,NAME]` or `--to all`. `--cc NAME[,NAME]` delivers passive
        \\  mail without waking automated peers; bare posts stay in the log, and
        \\  `@mentions` are plain text. Workers run at the same time. A worker nobody
        \\  addresses sleeps and costs nothing.
        \\- Tell each worker in its brief to hand its work straight to its verifier with
        \\  `--to VERIFIER` (and `--cc coordinator` for visibility), and to report with
        \\  `--to coordinator --kind done` when the pair agrees. You are then woken only
        \\  for results, questions and failures.
        \\- Give a verifier full access and tell it not to edit. `--access read-only`
        \\  also stops test runs: Claude and Gemini workers get no shell, and Codex
        \\  workers no writable temp directory.
        \\- If the runner does not survive in your shell tool, start it as a background
        \\  task without `--detach`. Optional `--notify NAME` sets who receives runner
        \\  alerts (default `coordinator`), and `--check-in DURATION --council a,b`
        \\  schedules recurring council check-ins when new non-council work arrives.
        \\
        \\## Wait
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "wait", "--board", "BOARD", "--as", "coordinator", "--unread", "--timeout", "10m" }),
        .{ .text = "```\n\n" ++
            "Waiting as a seated peer (`--as coordinator --unread`) prints new mail whole and marks it seen, with no cursor to track. Waiting costs nothing.\n" ++
            "Use `post --await KIND [--timeout 5m]` (with `--to x,y` or `--to all --all-of x,y`) to post and collect in one step, `wait --reply-to SEQ` to resume or collect replies (saved rounds replay all matching answers, even after a read), `--until-idle` to wake on matching mail or when automation goes quiet, `read --history [--before N] [--limit N]` to browse all messages without consuming mail, or `--for NAME --after CURSOR` to observe an inbox without marking it seen. " ++ conventions.cursor ++ "\n\n" ++
            \\Use `board post --print-seq` to capture a brief number. Ask each reviewer
            \\to reply to that number with `--kind review`. A clarification interrupts
            \\the wait. Answer it, then repeat the same wait. Seen reviews still count.
            \\Exit 3 means incomplete. Inspect the rows before retrying.
            \\
            \\In an already connected interactive MCP client, `board_wait` checks
            \\without acknowledging. Use `board_read` to acknowledge. Prefer a CLI
            \\wait for longer work since a timed wait occupies the MCP connection.
            \\
            \\Inspect the team with
            \\
            \\```sh
            \\
        },
        run(&.{ "board", "status", "--board", "BOARD" }),
        .{ .text =
        \\```
        \\
        \\It shows each worker as running or idle, what a running one is doing, whether
        \\the runner is still there, and how many commits and uncommitted paths each
        \\worktree holds. A worker that is idle with its work unfinished needs a
        \\message from you.
        \\
        \\## Keep the work moving
        \\
        ++ "- " ++ conventions.cite ++ " " ++ conventions.lookup ++ "\n" ++
            "  Briefs, handoffs and reviews point at #SEQ and at commits, never at pasted diffs.\n" ++
            \\- To give a worker more to do, post to it. The runner starts its next turn, and
            \\  it keeps its session and what it knows.
            \\- Redirect a running worker without stopping it. This works for Claude,
            \\  codex-app-server and Pi workers only:
            \\
            \\```sh
            \\
        },
        run(&.{ "--board", "BOARD", "--to", "NAME", "--steer", "THE NEW INSTRUCTION" }),
        .{ .text =
        \\```
        \\
        \\- Stop a running worker:
        \\
        \\```sh
        \\
        },
        run(&.{ "--board", "BOARD", "--to", "NAME", "--interrupt" }),
        .{ .text =
        \\```
        \\
        \\  A Claude, codex-app-server or Pi worker can take another turn afterwards. A
        \\  Codex exec or Gemini worker cannot: release it and seat a replacement.
        \\- The runner limits automatic starts with `--max-turns` (default 30)
        \\  between interactive or unseated posts. Notices go to `--notify` (default `coordinator`).
        \\  `board status` shows `used/cap` and any pause reason. Post to the board to
        \\  let it go on.
        \\- Stop your own background jobs. Cleanup varies by provider. Full access
        \\  seats with their own process get $AGENT_SCRATCH across turns until close.
        \\
        \\## When a worker fails or runs out of quota
        \\
        \\The runner reports a failed turn to you once, as a message from `runner`. The
        \\worker's commits and edits are in its worktree and its messages are on the
        \\board, so nothing is lost. Do not redo the work yourself.
        \\
        \\1. Leave the failed worker seated, because its seat holds the worktree, and
        \\   do not address it again. If `board status` still shows it running, stop it
        \\   with `--interrupt`.
        \\2. Seat a replacement under a new name, on another provider or model, with
        \\   `-C PATH` of that worktree.
        \\3. Post it a brief that names the branch, what `git -C PATH status` and
        \\   `git -C PATH log` show as finished and unfinished, and the #SEQ numbers to
        \\   read first. Tell the other workers the new name in the same message or
        \\   another.
        \\
        \\## Land and clean up
        \\
        \\- Look at each result yourself with `git -C PATH log` and `git -C PATH diff`.
        \\  A done message is a claim. Have a verifier run it.
        \\- Merge each author's branch into yours with `git merge board/BOARD/AUTHOR`,
        \\  then run the project's checks on the combined result.
        \\- Drain the runner (`board run --stop --drain`) and let current turns finish
        \\  before closing the board. Closing checks for active turns and unmerged work,
        \\  releases the seats, and archives the board with history intact (`board reopen`
        \\  reopens it without replaying old mail; `board list` shows active boards and
        \\  `--all` includes inactive and archived ones). Keep any evidence you need
        \\  outside the scratch directories.
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "run", "--board", "BOARD", "--stop", "--drain" }),
        run(&.{ "board", "close", "--board", "BOARD" }),
        .{ .text =
        \\```
        \\
        \\  Releasing an author removes its worktree and branch. It refuses while they
        \\  hold work you have not merged, and says how to keep or discard it.
        \\  When close lists blockers, resolve them and retry. A drain leaves mail,
        \\  sessions and worktrees in place for later.
        \\- Tell the user what was built, what was verified, and what is left.
        \\
        },
    },
};

pub const all = [_]Skill{ peer, orchestrator };

pub fn find(name: []const u8) ?Skill {
    for (all) |skill| if (std.mem.eql(u8, skill.name, name)) return skill;
    return null;
}

fn writeShellWord(writer: *Io.Writer, word: []const u8) !void {
    const plain = word.len > 0 and for (word) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/', '=', ':', ',', '@', '+' => {},
        else => break false,
    } else true;
    if (plain) return writer.writeAll(word);
    try writer.writeByte('\'');
    for (word) |c| {
        if (c == '\'') try writer.writeAll("'\\''") else try writer.writeByte(c);
    }
    try writer.writeByte('\'');
}

/// The skill's SKILL.md, with `executable` in front of every command.
pub fn render(arena: Allocator, skill: Skill, executable: []const u8) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.print("---\nname: {s}\ndescription: {s}\n---\n\n", .{ skill.name, skill.description });
    for (skill.parts) |part| switch (part) {
        .text => |text| try writer.writeAll(text),
        .command => |command| {
            try writer.writeAll(command.lead);
            try writeShellWord(writer, executable);
            for (command.argv) |arg| {
                try writer.writeByte(' ');
                try writeShellWord(writer, arg);
            }
            try writer.writeAll(command.tail);
        },
    };
    return out.toOwnedSlice();
}

/// `agent` when that name on PATH is this executable, so an installed skill
/// survives a reinstall. Otherwise this executable's own path, so the skill
/// never runs a different `agent`.
pub fn commandName(io: Io, arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    const self = try std.process.executablePathAlloc(io, arena);
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        const candidate = try std.fs.path.join(arena, &.{ dir, "agent" });
        const real = Io.Dir.cwd().realPathFileAlloc(io, candidate, arena) catch continue;
        return if (std.mem.eql(u8, real, self)) "agent" else self;
    }
    return self;
}

pub const Target = enum {
    claude,
    codex,
    agy,

    /// Where the target's app looks for personal skills.
    pub fn root(self: Target, arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
        const override: ?[]const u8 = switch (self) {
            .claude => env.get("CLAUDE_CONFIG_DIR"),
            .codex => env.get("CODEX_HOME"),
            .agy => null,
        };
        if (override) |dir| if (dir.len > 0) return std.fs.path.join(arena, &.{ dir, "skills" });
        const home = env.get("HOME") orelse return error.MissingHome;
        if (home.len == 0) return error.MissingHome;
        return std.fs.path.join(arena, &.{ home, switch (self) {
            .claude => ".claude/skills",
            .codex => ".codex/skills",
            .agy => ".gemini/config/skills",
        } });
    }
};

pub const State = enum { missing, current, stale };

/// One skill at one target. `wanted` is what an install would write there.
pub const Copy = struct {
    skill: []const u8,
    target: Target,
    path: []const u8,
    wanted: []const u8,
    state: State,

    pub fn find(io: Io, arena: Allocator, skill: Skill, target: Target, executable: []const u8, env: *const std.process.Environ.Map) !Copy {
        const path = try std.fs.path.join(arena, &.{ try target.root(arena, env), skill.name, "SKILL.md" });
        const wanted = try render(arena, skill, executable);
        const state: State = if (Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited)) |found|
            (if (std.mem.eql(u8, found, wanted)) .current else .stale)
        else |err| switch (err) {
            error.FileNotFound => .missing,
            else => return err,
        };
        return .{ .skill = skill.name, .target = target, .path = path, .wanted = wanted, .state = state };
    }

    pub fn write(self: Copy, io: Io) !void {
        const dir = try Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(self.path).?, .{});
        defer dir.close(io);
        var file = try dir.createFileAtomic(io, "SKILL.md", .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, self.wanted);
        try file.replace(io);
    }
};

test "a rendered skill puts the executable in front of commands only" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const text = try render(arena, peer, "/opt/my tools/agent");
    try testing.expect(std.mem.startsWith(u8, text, "---\nname: agent-boards-peer\ndescription: "));
    try testing.expect(std.mem.indexOf(u8, text, "\n'/opt/my tools/agent' board post --board BOARD --as ME --to alice,bob --cc lead 'YOUR MESSAGE'\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- `'/opt/my tools/agent' board status --board BOARD` shows") != null);
    // Prose that names the tool or a board is left alone.
    try testing.expect(std.mem.indexOf(u8, text, "# Working on an agent board\n") != null);
    const playbook = try render(arena, orchestrator, "/opt/my tools/agent");
    try testing.expect(std.mem.indexOf(u8, playbook, "\n'/opt/my tools/agent' board run --board BOARD --detach\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, conventions.address) != null);
}

test "install writes a missing copy, repairs a stale one and leaves a current one" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(io, ".", arena));

    for ([_]Target{ .claude, .codex, .agy }) |target| {
        const missing = try Copy.find(io, arena, orchestrator, target, "agent", &env);
        try testing.expectEqual(State.missing, missing.state);
        try missing.write(io);
        try testing.expectEqual(State.current, (try Copy.find(io, arena, orchestrator, target, "agent", &env)).state);
        // The executable moved, so the installed commands point at the old one.
        const moved = try Copy.find(io, arena, orchestrator, target, "/new/agent", &env);
        try testing.expectEqual(State.stale, moved.state);
        try moved.write(io);
        try testing.expectEqual(State.current, (try Copy.find(io, arena, orchestrator, target, "/new/agent", &env)).state);
    }
    try testing.expectEqualStrings(
        try render(arena, orchestrator, "/new/agent"),
        try tmp.dir.readFileAlloc(io, ".gemini/config/skills/agent-orchestrator/SKILL.md", arena, .unlimited),
    );

    try env.put("CODEX_HOME", "/elsewhere/codex");
    try testing.expectEqualStrings("/elsewhere/codex/skills", try Target.codex.root(arena, &env));
}
