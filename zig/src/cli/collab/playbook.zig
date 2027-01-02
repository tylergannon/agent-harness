//! The playbook: a goal, roles and ordered steps, read from one JSON file.
//!
//! A playbook with a mistake in it is refused before any model is called. The
//! refusal names the field and what would be accepted there.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const codec = agent.codec;

/// The judge of a gate that the run's user answers: the session that started
/// the run, which is who the team works for.
pub const user = "user";

pub const Role = struct {
    name: []const u8,
    model: []const u8,
    charter: []const u8,
};

pub const Worker = struct {
    role: []const u8,
    task: []const u8,
};

pub const Gate = struct {
    /// A model, or `user`.
    judge: []const u8,
    /// The step's definition of done.
    done: []const u8,
};

pub const Step = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: []const u8,
    workers: ?[]const Worker = null,
    watchers: ?[]const []const u8 = null,
    gate: Gate,

    pub fn workerList(self: Step) []const Worker {
        return self.workers orelse &.{};
    }

    pub fn watcherList(self: Step) []const []const u8 {
        return self.watchers orelse &.{};
    }
};

pub const Playbook = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    goal: []const u8,
    roles: ?[]const Role = null,
    steps: []const Step,

    pub fn roleList(self: Playbook) []const Role {
        return self.roles orelse &.{};
    }

    pub fn role(self: Playbook, name: []const u8) ?Role {
        for (self.roleList()) |r| if (eql(u8, r.name, name)) return r;
        return null;
    }
};

/// A whole small playbook, printed by the help for `start` and with a refusal.
pub const example =
    \\{
    \\  "goal": "Write the quickstart for agent collab.",
    \\  "roles": [
    \\    { "name": "writer", "model": "sol", "charter": "Write what a newcomer needs and no more." },
    \\    { "name": "tester", "model": "sol", "charter": "Run every command you are shown before you believe it." },
    \\    { "name": "scope-cop", "model": "sol", "charter": "Speak up when the work takes on more than done needs." }
    \\  ],
    \\  "steps": [
    \\    {
    \\      "name": "draft",
    \\      "workers": [
    \\        { "role": "writer", "task": "Write docs/quickstart.md." },
    \\        { "role": "tester", "task": "Run each command in the draft and say what fails." }
    \\      ],
    \\      "watchers": ["scope-cop"],
    \\      "gate": { "judge": "sol", "done": "Every command in the quickstart was run and its output matches." }
    \\    },
    \\    {
    \\      "name": "accept",
    \\      "gate": { "judge": "user", "done": "The person who asked has read the quickstart and accepts it." }
    \\    }
    \\  ]
    \\}
;

pub const rules =
    \\A playbook is one JSON object: goal, roles, steps. No loops, no conditions.
    \\  goal    what the whole team is working towards
    \\  roles   name (lowercase letters, digits, -), model (listed below), charter
    \\  steps   in order. Each has a name and exactly one gate, usually workers,
    \\          sometimes watchers
    \\  workers  [{ "role": NAME, "task": one line for this step }]
    \\  watchers [NAME, ...] watch the step's workers and speak up
    \\  gate    { "judge": a model or "user", "done": what done means }
    \\The user is the session that starts the run. A gate it judges waits for
    \\agent collab done or not-yet.
    \\A role keeps its session from step to step. A model gate starts fresh each step.
    \\Members run on Claude Code, Codex and Antigravity models.
;

/// Every mistake found in a playbook: which field, and what would be accepted.
pub const Mistakes = std.ArrayList([]const u8);

pub const Loaded = struct {
    playbook: Playbook,
    bytes: []const u8,
};

/// Reads and checks `path`. On `error.Refused`, `mistakes` holds every
/// mistake that could be found in one pass.
pub fn load(io: Io, arena: Allocator, gpa: Allocator, path: []const u8, mistakes: *Mistakes) !Loaded {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| {
        try mistakes.append(arena, switch (err) {
            error.FileNotFound => try std.fmt.allocPrint(arena, "there is no file '{s}'; give the path of a playbook", .{path}),
            else => try std.fmt.allocPrint(arena, "cannot read '{s}' ({s}); give the path of a playbook", .{ path, @errorName(err) }),
        });
        return error.Unreadable;
    };
    return .{ .playbook = try parse(arena, gpa, bytes, mistakes), .bytes = bytes };
}

pub fn parse(arena: Allocator, gpa: Allocator, bytes: []const u8, mistakes: *Mistakes) !Playbook {
    const Json = codec.Json(Playbook);
    var workspace: Json.Workspace = .init(gpa);
    defer workspace.deinit();
    var segments: [codec.max_depth]codec.Segment = undefined;
    var diagnostic: codec.Diagnostic = .{ .storage = &segments };
    const playbook = Json.decodeWithWorkspace(arena, &workspace, bytes, &diagnostic) catch |err| {
        switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
        var where: Io.Writer.Allocating = .init(arena);
        for (diagnostic.path, 0..) |segment, i| switch (segment) {
            .field => |name| try where.writer.print("{s}{s}", .{ if (i == 0) "" else ".", name }),
            .index => |n| try where.writer.print("[{d}]", .{n}),
        };
        const field = if (where.written().len == 0) "the playbook" else where.written();
        const at = @min(diagnostic.offset, bytes.len);
        const line = 1 + std.mem.count(u8, bytes[0..at], "\n");
        // The line itself, so the reader sees which field is meant.
        const from = if (std.mem.findScalarLast(u8, bytes[0..at], '\n')) |i| i + 1 else 0;
        const to = std.mem.findScalarPos(u8, bytes, at, '\n') orelse bytes.len;
        const text = agent.text.truncateUtf8Prefix(std.mem.trim(u8, bytes[from..to], &std.ascii.whitespace), 80);
        // The decoder stops at the first thing it cannot read.
        try mistakes.append(arena, switch (err) {
            error.Syntax, error.TrailingData, error.InvalidText => try std.fmt.allocPrint(arena, "the playbook is not valid JSON at line {d}: {s}; it must be one JSON object with goal, roles and steps", .{ line, text }),
            error.MissingKey => try std.fmt.allocPrint(arena, "{s} is missing a field (line {d}); {s}", .{ field, line, accepted(diagnostic.path) }),
            error.UnknownKey => try std.fmt.allocPrint(arena, "{s} has a field that is not part of a playbook, at line {d}: {s}; {s}", .{ field, line, text, accepted(diagnostic.path) }),
            error.DuplicateKey => try std.fmt.allocPrint(arena, "{s} names a field twice, at line {d}: {s}; name it once", .{ field, line, text }),
            else => try std.fmt.allocPrint(arena, "{s} has the wrong kind of value, at line {d}: {s}; {s}", .{ field, line, text, accepted(diagnostic.path) }),
        });
        return error.Refused;
    };
    try check(arena, playbook, mistakes);
    if (mistakes.items.len != 0) return error.Refused;
    return playbook;
}

/// What an object at `path` holds, by the name of the field that leads to it.
fn accepted(path: []const codec.Segment) []const u8 {
    var last: []const u8 = "";
    var i = path.len;
    while (i > 0) : (i -= 1) switch (path[i - 1]) {
        .field => |name| {
            last = name;
            break;
        },
        .index => {},
    };
    const Shape = struct { []const u8, []const u8 };
    for ([_]Shape{
        .{ "", "accepted: \"goal\" (text), \"roles\" (list), \"steps\" (list)" },
        .{ "goal", "accepted: text" },
        .{ "roles", "a role is { \"name\": text, \"model\": text, \"charter\": text }" },
        .{ "steps", "a step is { \"name\": text, \"workers\": [...], \"watchers\": [...], \"gate\": {...} }; workers and watchers may be left out" },
        .{ "workers", "a worker is { \"role\": a role's name, \"task\": text }" },
        .{ "watchers", "watchers is a list of role names, such as [\"scope-cop\"]" },
        .{ "gate", "a gate is { \"judge\": a model or \"user\", \"done\": text }" },
    }) |shape| if (eql(u8, shape[0], last)) return shape[1];
    return "accepted: text";
}

fn blank(text: []const u8) bool {
    return std.mem.trim(u8, text, &std.ascii.whitespace).len == 0;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 40 or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

const Check = struct {
    arena: Allocator,
    mistakes: *Mistakes,

    fn add(self: Check, comptime fmt: []const u8, args: anytype) !void {
        try self.mistakes.append(self.arena, try std.fmt.allocPrint(self.arena, fmt, args));
    }
};

/// Finds every mistake, so one refusal is enough to fix the playbook.
fn check(arena: Allocator, playbook: Playbook, mistakes: *Mistakes) !void {
    const c: Check = .{ .arena = arena, .mistakes = mistakes };
    if (blank(playbook.goal)) try c.add("goal is empty; say in a sentence what the team is working towards", .{});
    const roles = playbook.roleList();
    var names: Io.Writer.Allocating = .init(arena);
    for (roles, 0..) |role, i| {
        if (!validName(role.name))
            try c.add("roles[{d}].name '{s}' is not accepted; use lowercase letters, digits and -, such as \"writer\" or \"scope-cop\"", .{ i, role.name });
        for ([_][]const u8{ "gate", user, "collab" }) |taken| if (eql(u8, role.name, taken))
            try c.add("roles[{d}].name '{s}' is a name the run uses itself; choose another", .{ i, role.name });
        for (roles[0..i]) |earlier| if (eql(u8, earlier.name, role.name))
            try c.add("roles[{d}].name '{s}' is used twice; every role needs its own name", .{ i, role.name });
        if (blank(role.model)) try c.add("roles[{d}].model is empty; name a model, such as \"fable\" or \"sol\"", .{i});
        if (blank(role.charter)) try c.add("roles[{d}].charter is empty; say in a short plain sentence how '{s}' should work", .{ i, role.name });
        try names.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", role.name });
    }
    const known = if (roles.len == 0) "none; add it under roles" else names.written();
    if (playbook.steps.len == 0) try c.add("steps is empty; a playbook needs at least one step with a gate", .{});
    const used = try arena.alloc(bool, roles.len);
    @memset(used, false);
    var strangers = false;
    for (playbook.steps, 0..) |step, s| {
        if (blank(step.name)) try c.add("steps[{d}].name is empty; give the step a short name, such as \"draft\"", .{s});
        for (playbook.steps[0..s]) |earlier| if (eql(u8, earlier.name, step.name))
            try c.add("steps[{d}].name '{s}' is used twice; every step needs its own name", .{ s, step.name });
        const workers = step.workerList();
        const watchers = step.watcherList();
        for (workers, 0..) |worker, w| {
            if (index(roles, worker.role)) |at| {
                used[at] = true;
            } else {
                strangers = true;
                try c.add("steps[{d}].workers[{d}].role '{s}' is not a role in this playbook; roles: {s}", .{ s, w, worker.role, known });
            }
            for (workers[0..w]) |earlier| if (eql(u8, earlier.role, worker.role))
                try c.add("steps[{d}].workers[{d}].role '{s}' is already a worker in step '{s}'; give one role one task per step", .{ s, w, worker.role, step.name });
            if (blank(worker.task)) try c.add("steps[{d}].workers[{d}].task is empty; say in one line what '{s}' does in step '{s}'", .{ s, w, worker.role, step.name });
        }
        for (watchers, 0..) |watcher, w| {
            if (index(roles, watcher)) |at| {
                used[at] = true;
            } else {
                strangers = true;
                try c.add("steps[{d}].watchers[{d}] '{s}' is not a role in this playbook; roles: {s}", .{ s, w, watcher, known });
            }
            for (workers) |worker| if (eql(u8, worker.role, watcher))
                try c.add("steps[{d}].watchers[{d}] '{s}' is also a worker in step '{s}'; a role is a worker or a watcher in one step, not both", .{ s, w, watcher, step.name });
            for (watchers[0..w]) |earlier| if (eql(u8, earlier, watcher))
                try c.add("steps[{d}].watchers[{d}] '{s}' is listed twice; list it once", .{ s, w, watcher });
        }
        if (watchers.len != 0 and workers.len == 0)
            try c.add("steps[{d}] '{s}' has watchers and no workers; a watcher watches the step's workers, so add a worker or drop the watchers", .{ s, step.name });
        if (blank(step.gate.judge))
            try c.add("steps[{d}].gate.judge is empty; name a model, or \"{s}\" for the session that starts the run", .{ s, user });
        if (blank(step.gate.done))
            try c.add("steps[{d}].gate.done is empty; say what must be true for step '{s}' to be done", .{ s, step.name });
    }
    // A step that names a role nobody defined is the likelier mistake.
    if (!strangers) for (used, roles, 0..) |in_a_step, role, i| if (!in_a_step)
        try c.add("roles[{d}] '{s}' is in no step; add it to a step's workers or watchers, or remove it", .{ i, role.name });
}

fn index(roles: []const Role, name: []const u8) ?usize {
    for (roles, 0..) |role, i| if (eql(u8, role.name, name)) return i;
    return null;
}

test "the example playbook is accepted and mistakes are named" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var mistakes: Mistakes = .empty;
    const playbook = try parse(arena, testing.allocator, example, &mistakes);
    try testing.expectEqual(2, playbook.steps.len);
    try testing.expectEqual(0, playbook.steps[1].workerList().len);

    for ([_]struct { []const u8, []const u8 }{
        .{ "{", "not valid JSON" },
        .{ "{\"goal\":\"g\"}", "is missing a field" },
        .{ "{\"goal\":\"g\",\"steps\":[{\"name\":\"a\",\"gate\":{\"judge\":\"opus\",\"done\":\"d\"},\"loop\":true}]}", "steps[0] has a field that is not part of a playbook" },
        .{ "{\"goal\":\"g\",\"steps\":[{\"name\":\"a\",\"workers\":[{\"role\":\"w\",\"task\":\"t\"}],\"gate\":{\"judge\":\"opus\",\"done\":\"d\"}}]}", "steps[0].workers[0].role 'w' is not a role" },
        .{ "{\"goal\":\"g\",\"roles\":[{\"name\":\"w\",\"model\":\"sol\",\"charter\":\"c\"}],\"steps\":[{\"name\":\"a\",\"gate\":{\"judge\":\"opus\",\"done\":\"d\"}}]}", "roles[0] 'w' is in no step" },
    }) |case| {
        mistakes.clearRetainingCapacity();
        try testing.expectError(error.Refused, parse(arena, testing.allocator, case[0], &mistakes));
        try testing.expect(std.mem.find(u8, mistakes.items[0], case[1]) != null);
    }
    // Every mistake is found in one pass.
    mistakes.clearRetainingCapacity();
    try testing.expectError(error.Refused, parse(arena, testing.allocator, "{\"goal\":\"g\",\"roles\":[{\"name\":\"W\",\"model\":\"sol\",\"charter\":\"c\"}],\"steps\":[{\"name\":\"a\",\"workers\":[{\"role\":\"w\",\"task\":\"t\"}],\"gate\":{\"judge\":\"opus\",\"done\":\"\"}}]}", &mistakes));
    try testing.expectEqual(3, mistakes.items.len);
}
