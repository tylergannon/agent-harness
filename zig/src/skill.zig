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

/// A turn detached from the shell that starts it, with its output and exit
/// status in a log.
fn detached(argv: []const []const u8) Part {
    // The inner shell gets the command as its arguments, so a path or brief
    // with spaces or quotes needs no second layer of quoting.
    return .{ .command = .{ .lead = "setsid nohup sh -c '\"$0\" \"$@\" > NAME.log 2>&1; echo \"exit=$?\" >> NAME.log' ", .argv = argv, .tail = " > /dev/null 2>&1 &\n" } };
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
        run(&.{ "board", "read", "--board", "BOARD", "--for", "ME", "--after", "CURSOR" }),
        run(&.{ "board", "post", "--board", "BOARD", "--as", "ME", "--to", "NAME", "YOUR MESSAGE" }),
        run(&.{ "board", "wait", "--board", "BOARD", "--for", "ME", "--after", "CURSOR", "--timeout", "5m" }),
        .{ .text = "```\n\n" ++
            "- Start with `--after 0`. " ++ conventions.cursor ++ "\n" ++
            "- " ++ conventions.cite ++ "\n" ++
            "- " ++ conventions.address ++ "\n" ++
            "- " ++ conventions.mention ++ "\n" ++
            "- `board wait` exits 3 when the timeout passes with nothing for you.\n" ++
            "- Say what a post is with `--kind question`, `handoff` or `done`. A reply adds `--reply-to SEQ`.\n" ++
            "- If your prompt says your final answer is posted for you, do not post it again.\n" },
        inlined("- `", &.{ "board", "status", "--board", "BOARD" }, "` shows the peers this CLI seated as running or idle. A session\n  that joined the way you did is not listed, and a post to one prints `No peer ... has joined`.\n  Neither means nobody is reading: the message is posted all the same.\n"),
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
        \\sessions that you start with `agent`. They report on a shared board. The
        \\user talks only to you.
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
        \\- Give each author its own worktree, so no two authors share a working copy:
        \\
        \\```sh
        \\git worktree add -b BRANCH DIR
        \\```
        \\
        \\## Start
        \\
        \\Post what everyone needs once. Then start each worker's first turn. The
        \\brief is all a worker knows: say what it owns, what it must not touch, and
        \\what done looks like.
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "post", "--board", "BOARD", "--as", "coordinator", "--kind", "brief", "SHARED CONTEXT" }),
        run(&.{ "--as", "NAME", "--board", "BOARD", "--model", "MODEL", "-C", "DIR", "--post-answer=coordinator", "THE BRIEF" }),
        .{ .text =
        \\```
        \\
        \\A turn blocks until the worker finishes, which can take many minutes. Start
        \\every worker before you wait for any of them, each as a background task:
        \\
        \\- Antigravity: run the turn as a command by itself, one command per worker.
        \\  Your shell tool moves a long command to the background and reports its
        \\  output when it ends. Do not add `&`: Antigravity kills such a job as soon as
        \\  the command returns.
        \\- Claude Code: run it with the Bash tool's background option.
        \\- Codex, or a plain shell: detach it, or it dies when your command returns.
        \\  Its output and exit status go to NAME.log:
        \\
        \\```sh
        \\
        },
        detached(&.{ "--as", "NAME", "--board", "BOARD", "--model", "MODEL", "-C", "DIR", "--post-answer=coordinator", "THE BRIEF" }),
        .{ .text =
        \\```
        \\
        \\- A turn's output starts with `session:` and ends with the worker's answer. A
        \\  failed turn ends with `error:` and `status:` lines instead, and posts nothing.
        \\- `--post-answer=coordinator` posts the worker's final answer to you as kind
        \\  done. Put it on every worker turn, first and later. `--access` is also
        \\  chosen again on every turn, so repeat it whenever you set it.
        \\- Killing the command cancels the turn.
        \\- A verifier gets the `-C DIR` of the worktree it checks. Give it full access
        \\  and tell it not to edit. `--access read-only` also stops test runs: Claude
        \\  and Gemini workers get no shell, and Codex workers no writable temp directory.
        \\
        \\## Wait
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "wait", "--board", "BOARD", "--wake-for", "coordinator", "--after", "CURSOR", "--timeout", "5m" }),
        .{ .text = "```\n\n" ++ conventions.cursor ++ " Start with `--after 0`. Waiting costs nothing.\n\n" ++
            \\Antigravity and Claude Code already wake you when a background command ends.
            \\There, wait on the board only for a message that comes before a worker's
            \\turn ends, such as a question. Otherwise you are woken twice.
            \\
            \\
        ++
            \\Exit status 3 means the timeout passed with nothing for you. A worker whose
            \\turn fails posts nothing, so look before you wait again: read the output of
            \\each worker's command, and check who is still running:
            \\
            \\```sh
            \\
        },
        run(&.{ "board", "status", "--board", "BOARD" }),
        .{ .text =
        \\```
        \\
        \\A worker that is not `running` and has not posted needs you: its turn failed
        \\or never started.
        \\
        \\## Keep the work moving
        \\
        ++ "- " ++ conventions.cite ++ "\n" ++
            "  Briefs, handoffs and reviews point at #SEQ and at commits, never at pasted diffs.\n" ++
            "- " ++ conventions.mention ++ "\n" ++
            \\  You are that coordinator. When an author reports done, start the verifier's
            \\  next turn; when the verifier reports, start the author's.
            \\- Start an idle worker's next turn, in the background like the first. It
            \\  keeps its session and what it knows:
            \\
            \\```sh
            \\
        },
        run(&.{ "--to", "NAME", "--board", "BOARD", "--post-answer=coordinator", "WHAT TO DO NEXT, CITING #SEQ" }),
        .{ .text =
        \\```
        \\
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
        \\
        \\## When a worker fails or runs out of quota
        \\
        \\Its commits and edits are in its worktree and its messages are on the board,
        \\so nothing is lost. Do not redo the work yourself.
        \\
        \\1. Read the failure at the end of its command's output.
        \\2. Release its seat:
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "leave", "--board", "BOARD", "--as", "NAME", "--close" }),
        .{ .text =
        \\```
        \\
        \\   If it says the release is unconfirmed, the old worker may still be writing.
        \\   Compare the output of `git -C DIR diff` a minute apart and go on only when
        \\   it has stopped changing.
        \\3. Seat a replacement under a new name, on another provider or model, with the
        \\   same `-C DIR`. Its brief names the branch, what `git -C DIR status` and
        \\   `git -C DIR log` show as finished and unfinished, and the #SEQ numbers to
        \\   read first.
        \\4. Record the change on the board:
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "post", "--board", "BOARD", "--as", "coordinator", "REPLACEMENT TAKES OVER FROM NAME, SEE #SEQ" }),
        .{ .text =
        \\```
        \\
        \\## Land and clean up
        \\
        \\- Look at each result yourself with `git -C DIR log` and `git -C DIR diff`. A
        \\  done message is a claim. Have a verifier run it.
        \\- Merge or cherry-pick each branch into yours, then run the project's checks
        \\  on the combined result.
        \\- Then release every worker and remove its worktree:
        \\
        \\```sh
        \\
        },
        run(&.{ "board", "leave", "--board", "BOARD", "--as", "NAME", "--close" }),
        .{ .text =
        \\git worktree remove DIR
        \\git branch -d BRANCH
        \\```
        \\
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
    try testing.expect(std.mem.indexOf(u8, text, "\n'/opt/my tools/agent' board post --board BOARD --as ME --to NAME 'YOUR MESSAGE'\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- `'/opt/my tools/agent' board status --board BOARD` shows") != null);
    // Prose that names the tool or a board is left alone.
    try testing.expect(std.mem.indexOf(u8, text, "# Working on an agent board\n") != null);
    // A detached turn hands the quoted executable to the inner shell as an argument.
    const playbook = try render(arena, orchestrator, "/opt/my tools/agent");
    try testing.expect(std.mem.indexOf(u8, playbook, "\nsetsid nohup sh -c '\"$0\" \"$@\" > NAME.log 2>&1; echo \"exit=$?\" >> NAME.log' '/opt/my tools/agent' --as NAME ") != null);
    try testing.expect(std.mem.indexOf(u8, text, conventions.mention) != null);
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
