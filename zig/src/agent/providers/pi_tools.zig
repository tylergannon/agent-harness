//! Pi's built-in tools. A tool that fails reports back to the model; only
//! cancellation, the idle timeout, exhausted memory and the sink end the turn.
//!
//! Reading tools may look anywhere. `write` and `edit` are confined to the
//! workdir under `.workspace`. `bash` is not a sandbox.
const std = @import("std");
const agent = @import("../root.zig");
const process = @import("../process.zig");
const pi_http = @import("pi_http.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;

pub const Tool = enum { read, grep, find, ls, bash, edit, write };

pub const max_output_bytes: usize = 64 * 1024;
const truncation_marker = "\n[output truncated]";
/// Largest file `grep` searches and `edit` rewrites.
const max_text_file_bytes = 8 * 1024 * 1024;
/// Directory entries one `find` or `grep` visits.
const max_walk_entries = 100_000;
const poll_interval: Io.Duration = .fromMilliseconds(20);

const Property = pi_http.ToolProperty;
const Properties = pi_http.ToolProperties;
const Parameters = pi_http.ToolParameters;
const Function = pi_http.ToolFunction;
const Definition = pi_http.ToolDef;

fn string(comptime name: []const u8, description: []const u8) Properties.Entry {
    return .{ .key = name, .value = .{ .type = "string", .description = description } };
}

fn integer(comptime name: []const u8, description: []const u8) Properties.Entry {
    return .{ .key = name, .value = .{ .type = "integer", .description = description } };
}

/// What a seated peer gets on top of its own tools.
pub const board_tool_defs = [_]Definition{
    .{ .function = .{
        .name = agent.Board.SeatTools.post_name,
        .description = agent.Board.SeatTools.post_description,
        .parameters = .{
            .properties = .{ .entries = &.{
                string("to", "Comma-separated peer names or all."),
                string("cc", "Comma-separated names for passive copies."),
                string("text", "The message."),
                string("kind", "brief, note (default), question, answer, review, handoff or done. Use answer with reply_to for a reply, review for findings and done for a final result."),
                integer("reply_to", "The seq this answers."),
            } },
            .required = &.{"text"},
            .additionalProperties = false,
        },
    } },
    .{ .function = .{
        .name = agent.Board.SeatTools.read_name,
        .description = agent.Board.SeatTools.read_description,
        .parameters = .{
            .properties = .{ .entries = &.{ integer("after", "Only unread mail above this seq."), integer("before", "Upper bound for history previews."), integer("limit", "History page size."), .{ .key = "history", .value = .{ .type = "boolean", .description = "Browse discussion." } }, .{ .key = "seqs", .value = .{ .type = "array", .description = "Full messages or events.", .items = .{ .type = "integer" } } } } },
            .required = &.{},
            .additionalProperties = false,
        },
    } },
};

/// Comptime only: the definitions borrow their property lists.
fn describe(tool: Tool) Definition {
    const spec: struct { []const u8, []const Properties.Entry, []const []const u8 } = switch (tool) {
        .read => .{ "Read a text file. Output is capped at 64 KiB; use offset and limit for more.", &.{
            string("path", "File path, absolute or relative to the working directory."),
            integer("offset", "First line to return, counting from 1."),
            integer("limit", "Maximum number of lines to return."),
        }, &.{"path"} },
        .grep => .{ "Search files for a literal string. Returns path:line:text.", &.{
            string("pattern", "Literal text to find. Not a regular expression."),
            string("path", "File or directory to search. Defaults to the working directory."),
        }, &.{"pattern"} },
        .find => .{ "List files and directories recursively, skipping .git.", &.{
            string("path", "Directory to search. Defaults to the working directory."),
            string("pattern", "Glob using * and ?, or a substring of the path."),
        }, &.{} },
        .ls => .{ "List one directory. Directories end in /.", &.{
            string("path", "Directory to list. Defaults to the working directory."),
        }, &.{} },
        .bash => .{ "Run a shell command in the working directory.", &.{
            string("command", "Command passed to /bin/sh -c."),
        }, &.{"command"} },
        .edit => .{ "Replace one exact, unique occurrence of text in a file.", &.{
            string("path", "File to edit."),
            string("old_text", "Text to replace. Must occur exactly once."),
            string("new_text", "Replacement text."),
        }, &.{ "path", "old_text", "new_text" } },
        .write => .{ "Create or overwrite a file.", &.{
            string("path", "File to write."),
            string("content", "Complete new content."),
        }, &.{ "path", "content" } },
    };
    return .{ .function = .{
        .name = @tagName(tool),
        .description = spec[0],
        .parameters = .{
            .properties = .{ .entries = spec[1] },
            .required = spec[2],
            .additionalProperties = false,
        },
    } };
}

fn definition(tool: Tool) Definition {
    return switch (tool) {
        inline else => |known| comptime describe(known),
    };
}

pub const ToolSet = struct {
    tools: std.EnumSet(Tool) = .empty,

    pub fn isEnabled(self: ToolSet, tool: Tool) bool {
        return self.tools.contains(tool);
    }

    pub fn count(self: ToolSet) usize {
        return self.tools.count();
    }

    pub fn parseName(name: []const u8) ?Tool {
        return std.meta.stringToEnum(Tool, name);
    }

    pub fn isMutating(tool: Tool) bool {
        return switch (tool) {
            .bash, .edit, .write => true,
            .read, .grep, .find, .ls => false,
        };
    }

    /// The enabled tools for a completion request. Everything allocated belongs
    /// to `arena`.
    pub fn toolDefs(self: ToolSet, arena: Allocator) ![]const pi_http.ToolDef {
        var defs: std.ArrayList(pi_http.ToolDef) = .empty;
        for (std.enums.values(Tool)) |tool| {
            if (!self.isEnabled(tool)) continue;
            try defs.append(arena, definition(tool));
        }
        return defs.items;
    }

    /// The enabled tools as an OpenAI Chat Completions `tools` array.
    pub fn definitionsJson(self: ToolSet, gpa: Allocator) ![]u8 {
        var defs: [std.enums.values(Tool).len]Definition = undefined;
        var count_enabled: usize = 0;
        for (std.enums.values(Tool)) |tool| {
            if (!self.isEnabled(tool)) continue;
            defs[count_enabled] = definition(tool);
            count_enabled += 1;
        }
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try Json([]const Definition).encode(&out.writer, defs[0..count_enabled]);
        return out.toOwnedSlice();
    }
};

pub fn resolveTools(access: agent.Access, filter: ?agent.ToolFilter) !ToolSet {
    var set: ToolSet = .{ .tools = switch (access) {
        .full, .workspace => .full,
        .@"read-only" => .initMany(&.{ .read, .grep, .find, .ls }),
    } };
    switch (filter orelse return set) {
        .allow => |names| {
            var allowed: std.EnumSet(Tool) = .empty;
            for (names) |name| {
                const tool = ToolSet.parseName(name) orelse return error.UnsupportedToolFilter;
                if (!set.isEnabled(tool)) return error.UnsupportedToolFilter;
                allowed.insert(tool);
            }
            set.tools = allowed;
        },
        .deny => |names| for (names) |name| {
            set.tools.remove(ToolSet.parseName(name) orelse return error.UnsupportedToolFilter);
        },
    }
    return set;
}

pub const ExecutionResult = struct {
    ok: bool,
    exit_code: ?i32 = null,
    output: []const u8,

    pub fn deinit(self: ExecutionResult, gpa: Allocator) void {
        gpa.free(self.output);
    }
};

/// What a tool did, before its output is bounded. Slices live in the call arena.
const Outcome = struct {
    ok: bool = true,
    exit_code: ?i32 = null,
    output: []const u8,
    truncated: bool = false,
    change: ?agent.FileChange = null,
};

fn failure(output: []const u8) Outcome {
    return .{ .ok = false, .output = output };
}

const Context = struct {
    io: Io,
    gpa: Allocator,
    /// Lives for one call.
    arena: Allocator,
    workdir: []const u8,
    access: agent.Access,
    idle_timeout: ?Io.Duration,
    cancel: ?*const process.Cancel,
    environ_map: ?*const std.process.Environ.Map,

    /// Joins without collapsing `..`, so the kernel resolves symlinks first.
    fn locate(self: Context, path: []const u8) ![]const u8 {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        if (std.fs.path.isAbsolute(path)) return path;
        return std.fs.path.join(self.arena, &.{ self.workdir, path });
    }
};

/// `environ_map` is what `bash` commands see. Null inherits this process's.
pub fn execute(
    io: Io,
    gpa: Allocator,
    workdir: []const u8,
    access: agent.Access,
    tool_set: ToolSet,
    call_id: []const u8,
    name: []const u8,
    args_json: []const u8,
    idle_timeout: ?Io.Duration,
    cancel: ?*const process.Cancel,
    environ_map: ?*const std.process.Environ.Map,
    sink: anytype,
) !ExecutionResult {
    try process.checkCancelled(cancel);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const context: Context = .{
        .io = io,
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .workdir = workdir,
        .access = access,
        .idle_timeout = idle_timeout,
        .cancel = cancel,
        .environ_map = environ_map,
    };
    const outcome = try dispatch(context, tool_set, name, args_json);
    if (outcome.change) |change| {
        try sink.onEvent(agent.Event{ .file_change = .{ .id = call_id, .status = "completed", .changes = &.{change} } });
    }
    return .{
        .ok = outcome.ok,
        .exit_code = outcome.exit_code,
        .output = try bounded(gpa, context.arena, outcome.output, outcome.truncated),
    };
}

fn dispatch(context: Context, tool_set: ToolSet, name: []const u8, args_json: []const u8) !Outcome {
    const arena = context.arena;
    const tool = ToolSet.parseName(name) orelse
        return failure(try std.fmt.allocPrint(arena, "Unknown tool: {s}", .{name}));
    if (!tool_set.isEnabled(tool) or (context.access == .@"read-only" and ToolSet.isMutating(tool)))
        return failure(try std.fmt.allocPrint(arena, "Tool {t} is not enabled for this turn.", .{tool}));
    const result = switch (tool) {
        .read => call(ReadArgs, readTool, context, args_json),
        .grep => call(GrepArgs, grepTool, context, args_json),
        .find => call(FindArgs, findTool, context, args_json),
        .ls => call(LsArgs, lsTool, context, args_json),
        .bash => call(BashArgs, bashTool, context, args_json),
        .edit => call(EditArgs, editTool, context, args_json),
        .write => call(WriteArgs, writeTool, context, args_json),
    };
    return result catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled, error.Canceled, error.IdleTimeout => return err,
        else => failure(try std.fmt.allocPrint(arena, "{t} failed: {t}", .{ tool, err })),
    };
}

fn call(
    comptime Args: type,
    comptime run: anytype,
    context: Context,
    args_json: []const u8,
) anyerror!Outcome {
    const Workspace = Json(Args).Workspace;
    var ws: Workspace = if (@hasDecl(Workspace, "init")) .init(context.arena) else .{};
    defer ws.deinit();
    const args = Json(Args).decodeWithWorkspace(context.arena, &ws, args_json, null) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return failure(try std.fmt.allocPrint(context.arena, "Invalid arguments: {t}", .{err}));
    };
    return run(context, args);
}

/// Copies output into gpa as valid UTF-8 of at most `max_output_bytes`.
fn bounded(gpa: Allocator, arena: Allocator, raw: []const u8, truncated: bool) ![]const u8 {
    const text = try process.sanitizeUtf8(arena, raw);
    if (!truncated and text.len <= max_output_bytes) return gpa.dupe(u8, text);
    var end = @min(text.len, max_output_bytes - truncation_marker.len);
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.concat(gpa, u8, &.{ text[0..end], truncation_marker });
}

/// Keeps the first `max_output_bytes` and remembers whether there was more.
const Capture = struct {
    bytes: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    fn add(self: *Capture, arena: Allocator, data: []const u8) !void {
        const kept = @min(data.len, max_output_bytes - self.bytes.items.len);
        try self.bytes.appendSlice(arena, data[0..kept]);
        if (kept < data.len) self.truncated = true;
    }

    fn line(self: *Capture, arena: Allocator, parts: []const []const u8) !void {
        for (parts) |part| try self.add(arena, part);
        try self.add(arena, "\n");
    }

    fn outcome(self: Capture, empty: []const u8) Outcome {
        return .{ .output = if (self.bytes.items.len == 0) empty else self.bytes.items, .truncated = self.truncated };
    }
};

const ReadArgs = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    path: []const u8,
    offset: ?usize = null,
    limit: ?usize = null,
};

/// Opening a FIFO or device could block the turn with no way to cancel it.
fn requireRegularFile(io: Io, path: []const u8) !Io.File.Stat {
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    return switch (stat.kind) {
        .file => stat,
        .directory => error.IsDir,
        else => error.NotRegularFile,
    };
}

fn readTool(context: Context, args: ReadArgs) !Outcome {
    const io = context.io;
    const path = try context.locate(args.path);
    _ = try requireRegularFile(io, path);
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);

    var skip = (args.offset orelse 1) -| 1;
    var remaining = args.limit orelse std.math.maxInt(usize);
    var capture: Capture = .{};
    var chunk: [4096]u8 = undefined;
    while (remaining > 0 and !capture.truncated) {
        try process.checkCancelled(context.cancel);
        const n = reader.interface.readSliceShort(&chunk) catch return reader.err.?;
        if (n == 0) break;
        var rest: []const u8 = chunk[0..n];
        while (rest.len > 0 and remaining > 0) {
            const newline = std.mem.findScalar(u8, rest, '\n');
            const end = if (newline) |at| at + 1 else rest.len;
            if (skip == 0) {
                try capture.add(context.arena, rest[0..end]);
                if (newline != null) remaining -= 1;
            } else if (newline != null) skip -= 1;
            rest = rest[end..];
        }
    }
    return capture.outcome("");
}

const Entry = struct {
    name: []const u8,
    kind: Io.File.Kind,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }

    fn suffix(self: Entry) []const u8 {
        return if (self.kind == .directory) "/" else "";
    }
};

fn sortedEntries(context: Context, dir: Io.Dir) ![]Entry {
    const io = context.io;
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |found| {
        try process.checkCancelled(context.cancel);
        const kind = if (found.kind != .unknown) found.kind else (try dir.statFile(io, found.name, .{ .follow_symlinks = false })).kind;
        try entries.append(context.arena, .{ .name = try context.arena.dupe(u8, found.name), .kind = kind });
    }
    std.mem.sort(Entry, entries.items, {}, Entry.lessThan);
    return entries.items;
}

const LsArgs = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    path: ?[]const u8 = null,
};

fn lsTool(context: Context, args: LsArgs) !Outcome {
    const dir = try Io.Dir.cwd().openDir(context.io, try context.locate(args.path orelse "."), .{ .iterate = true });
    defer dir.close(context.io);
    var capture: Capture = .{};
    for (try sortedEntries(context, dir)) |entry| try capture.line(context.arena, &.{ entry.name, entry.suffix() });
    return capture.outcome("Empty directory.");
}

/// A depth-first walk in name order. It skips `.git` and unreadable
/// directories and does not follow symlinks below the root.
const Walk = struct {
    context: Context,
    capture: Capture = .{},
    visited: usize = 0,

    /// `shown` is how the model would name `dir`; empty for the workdir.
    fn run(self: *Walk, dir: Io.Dir, shown: []const u8, visitor: anytype) anyerror!void {
        const context = self.context;
        for (try sortedEntries(context, dir)) |entry| {
            if (std.mem.eql(u8, entry.name, ".git")) continue;
            if (self.visited == max_walk_entries) self.capture.truncated = true;
            if (self.capture.truncated) return;
            self.visited += 1;
            try process.checkCancelled(context.cancel);
            const path = if (shown.len == 0) entry.name else try std.fs.path.join(context.arena, &.{ shown, entry.name });
            try visitor.visit(self, dir, entry, path);
            if (entry.kind != .directory) continue;
            const child = dir.openDir(context.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied, error.FileNotFound => continue,
                else => return err,
            };
            defer child.close(context.io);
            try self.run(child, path, visitor);
        }
    }
};

const FindArgs = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    path: ?[]const u8 = null,
    pattern: ?[]const u8 = null,
};

/// `*` matches any run of bytes and `?` one UTF-8 character.
fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = n;
            p += 1;
        } else if (p < pattern.len and pattern[p] == '?') {
            p += 1;
            n += 1;
            while (n < name.len and name[n] & 0xc0 == 0x80) n += 1;
        } else if (p < pattern.len and pattern[p] == name[n]) {
            p += 1;
            n += 1;
        } else if (star) |at| {
            p = at + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// A glob applies to the name, or to the whole path if it contains `/`.
fn matches(pattern: []const u8, name: []const u8, path: []const u8) bool {
    if (std.mem.findAny(u8, pattern, "*?") == null) return std.mem.find(u8, path, pattern) != null;
    return globMatch(pattern, if (std.mem.findScalar(u8, pattern, '/') == null) name else path);
}

const FindVisitor = struct {
    pattern: ?[]const u8,

    fn visit(self: FindVisitor, walk: *Walk, _: Io.Dir, entry: Entry, path: []const u8) !void {
        if (self.pattern) |pattern| if (!matches(pattern, entry.name, path)) return;
        try walk.capture.line(walk.context.arena, &.{ path, entry.suffix() });
    }
};

fn findTool(context: Context, args: FindArgs) !Outcome {
    const dir = try Io.Dir.cwd().openDir(context.io, try context.locate(args.path orelse "."), .{ .iterate = true });
    defer dir.close(context.io);
    var walk: Walk = .{ .context = context };
    try walk.run(dir, args.path orelse "", FindVisitor{ .pattern = args.pattern });
    return walk.capture.outcome("No matches.");
}

const GrepArgs = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    pattern: []const u8,
    path: ?[]const u8 = null,
};

const GrepVisitor = struct {
    pattern: []const u8,

    fn visit(self: GrepVisitor, walk: *Walk, dir: Io.Dir, entry: Entry, path: []const u8) !void {
        if (entry.kind != .file) return;
        self.search(walk, dir, entry.name, path) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied, error.FileNotFound => {},
            else => return err,
        };
    }

    fn search(self: GrepVisitor, walk: *Walk, dir: Io.Dir, sub_path: []const u8, shown: []const u8) !void {
        const context = walk.context;
        const bytes = dir.readFileAlloc(context.io, sub_path, context.gpa, .limited(max_text_file_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return walk.capture.line(context.arena, &.{ shown, ": skipped, larger than 8 MiB" }),
            else => return err,
        };
        defer context.gpa.free(bytes);
        if (std.mem.findScalar(u8, bytes, 0) != null) return;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var number: usize = 1;
        while (lines.next()) |line| : (number += 1) {
            if (std.mem.find(u8, line, self.pattern) == null) continue;
            var digits: [24]u8 = undefined;
            const at = std.fmt.bufPrint(&digits, ":{d}:", .{number}) catch unreachable;
            try walk.capture.line(context.arena, &.{ shown, at, line });
            if (walk.capture.truncated) return;
        }
    }
};

fn grepTool(context: Context, args: GrepArgs) !Outcome {
    if (args.pattern.len == 0) return failure("pattern must not be empty.");
    const io = context.io;
    const path = try context.locate(args.path orelse ".");
    const visitor: GrepVisitor = .{ .pattern = args.pattern };
    var walk: Walk = .{ .context = context };
    if ((try Io.Dir.cwd().statFile(io, path, .{})).kind == .directory) {
        const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        try walk.run(dir, args.path orelse "", visitor);
    } else {
        _ = try requireRegularFile(io, path);
        try visitor.search(&walk, Io.Dir.cwd(), path, args.path.?);
    }
    return walk.capture.outcome("No matches.");
}

/// Where a write to `path` would land, with every symlink resolved. Missing
/// trailing components are kept as plain names.
fn resolveTarget(context: Context, path: []const u8) ![]const u8 {
    const io = context.io;
    const arena = context.arena;
    var current = try context.locate(path);
    if (std.mem.endsWith(u8, current, "/")) return error.IsDir;
    var missing: std.ArrayList([]const u8) = .empty;
    while (true) {
        if (Io.Dir.cwd().statFile(io, current, .{ .follow_symlinks = false })) |_| break else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const name = std.fs.path.basename(current);
        if (std.mem.eql(u8, name, "..")) return error.BadPathName;
        if (!std.mem.eql(u8, name, ".")) try missing.append(arena, name);
        current = std.fs.path.dirname(current) orelse ".";
    }
    // Fails on a dangling symlink, which could otherwise point anywhere.
    var resolved: []const u8 = try Io.Dir.cwd().realPathFileAlloc(io, current, arena);
    var i = missing.items.len;
    while (i > 0) {
        i -= 1;
        resolved = try std.fs.path.join(arena, &.{ resolved, missing.items[i] });
    }
    return resolved;
}

/// Resolves a path `write` or `edit` may change, or null if access forbids it.
fn writableTarget(context: Context, path: []const u8) !?[]const u8 {
    const target = try resolveTarget(context, path);
    switch (context.access) {
        .full => return target,
        .@"read-only" => return null,
        .workspace => {
            const root = try Io.Dir.cwd().realPathFileAlloc(context.io, context.workdir, context.arena);
            const prefix = std.mem.trimEnd(u8, root, "/");
            const inside = target.len > prefix.len + 1 and std.mem.startsWith(u8, target, prefix) and target[prefix.len] == '/';
            return if (inside) target else null;
        },
    }
}

const outside_workspace = "Refused: the path resolves outside the working directory.";

/// Atomically replaces `target`, keeping the mode of a file already there.
fn save(context: Context, target: []const u8, content: []const u8, existing: ?Io.File.Permissions) !agent.FileChange {
    const io = context.io;
    if (std.fs.path.dirname(target)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    var file = try Io.Dir.cwd().createFileAtomic(io, target, .{ .replace = true, .permissions = existing orelse .default_file });
    defer file.deinit(io);
    // The umask applies at creation.
    if (existing) |permissions| try file.file.setPermissions(io, permissions);
    try file.file.writeStreamingAll(io, content);
    try file.file.sync(io);
    try file.replace(io);
    return .{
        .path = try process.sanitizeUtf8(context.arena, target),
        .kind = if (existing != null) "update" else "add",
    };
}

const WriteArgs = struct { path: []const u8, content: []const u8 };

fn writeTool(context: Context, args: WriteArgs) !Outcome {
    const target = try writableTarget(context, args.path) orelse return failure(outside_workspace);
    const existing: ?Io.File.Permissions = if (requireRegularFile(context.io, target)) |stat| stat.permissions else |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const change = try save(context, target, args.content, existing);
    return .{
        .output = try std.fmt.allocPrint(context.arena, "Wrote {d} bytes to {s}", .{ args.content.len, args.path }),
        .change = change,
    };
}

const EditArgs = struct { path: []const u8, old_text: []const u8, new_text: []const u8 };

fn editTool(context: Context, args: EditArgs) !Outcome {
    if (args.old_text.len == 0) return failure("old_text must not be empty.");
    const target = try writableTarget(context, args.path) orelse return failure(outside_workspace);
    const stat = try requireRegularFile(context.io, target);
    const before = try Io.Dir.cwd().readFileAlloc(context.io, target, context.arena, .limited(max_text_file_bytes));
    const at = std.mem.find(u8, before, args.old_text) orelse return failure("old_text was not found. The file is unchanged.");
    if (std.mem.findPos(u8, before, at + 1, args.old_text) != null)
        return failure("old_text occurs more than once. Include more context. The file is unchanged.");
    const after = try std.mem.concat(context.arena, u8, &.{ before[0..at], args.new_text, before[at + args.old_text.len ..] });
    const change = try save(context, target, after, stat.permissions);
    return .{ .output = try std.fmt.allocPrint(context.arena, "Edited {s}", .{args.path}), .change = change };
}

const BashArgs = struct { command: []const u8 };

fn bashTool(context: Context, args: BashArgs) !Outcome {
    const io = context.io;
    const arena = context.arena;
    if (std.mem.findScalar(u8, args.command, 0) != null) return failure("command must not contain NUL.");
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", args.command },
        .cwd = .{ .path = context.workdir },
        .environ_map = context.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pgid = child.id.?;
    var finished = false;
    defer process.cleanup(io, &child, if (finished) null else pgid);

    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: Io.File.MultiReader = undefined;
    pipes.init(arena, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();

    var capture: Capture = .{};
    var idle = process.idleDeadline(io, context.idle_timeout);
    var open = true;
    while (open) {
        try process.checkCancelled(context.cancel);
        if (idle) |d| if (d.durationFromNow(io).raw.nanoseconds <= 0) return error.IdleTimeout;
        var deadline = idle;
        if (context.cancel != null) {
            const next = Io.Clock.Timestamp.fromNow(io, .{ .raw = poll_interval, .clock = .awake });
            if (deadline == null or next.raw.nanoseconds < deadline.?.raw.nanoseconds) deadline = next;
        }
        pipes.fill(4096, if (deadline) |d| .{ .deadline = d } else .none) catch |err| switch (err) {
            error.EndOfStream => open = false,
            error.Timeout => continue,
            else => return err,
        };
        // Draining everything keeps the child unblocked and memory bounded.
        for (0..2) |index| {
            const reader = pipes.reader(index);
            const data = reader.buffered();
            if (data.len == 0) continue;
            try capture.add(arena, data);
            reader.toss(data.len);
            idle = process.idleDeadline(io, context.idle_timeout);
        }
    }
    try pipes.checkAnyError();
    const term = try process.waitForExit(io, &child, idle, context.cancel);
    finished = true;

    var outcome = capture.outcome("");
    switch (term) {
        .exited => |code| outcome.exit_code = code,
        else => {},
    }
    outcome.ok = outcome.exit_code == 0;
    return outcome;
}

const testing = std.testing;

const TestSink = struct {
    changes: usize = 0,
    kind: []const u8 = "",
    path_buffer: [Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,

    pub fn onEvent(self: *TestSink, event: agent.Event) !void {
        const change = event.file_change;
        try testing.expectEqualStrings("call-1", change.id);
        try testing.expectEqualStrings("completed", change.status);
        try testing.expectEqual(1, change.changes.len);
        self.changes += 1;
        self.kind = change.changes[0].kind;
        self.path_len = change.changes[0].path.len;
        @memcpy(self.path_buffer[0..self.path_len], change.changes[0].path);
    }

    fn path(self: *const TestSink) []const u8 {
        return self.path_buffer[0..self.path_len];
    }
};

/// A workdir `work` with a sibling outside it.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    work: []const u8,
    access: agent.Access = .workspace,
    idle_timeout: ?Io.Duration = .fromSeconds(30),
    cancel: ?*const process.Cancel = null,
    environ_map: ?*const std.process.Environ.Map = null,
    sink: TestSink = .{},

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        try tmp.dir.createDirPath(testing.io, "work");
        try tmp.dir.createDirPath(testing.io, "outside");
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
        const work = try std.fs.path.join(arena.allocator(), &.{ root, "work" });
        return .{ .tmp = tmp, .arena = arena, .root = root, .work = work };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn put(self: *Fixture, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn get(self: *Fixture, sub_path: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(testing.io, sub_path, self.arena.allocator(), .unlimited);
    }

    fn missing(self: *Fixture, sub_path: []const u8) !void {
        try testing.expectError(error.FileNotFound, self.tmp.dir.statFile(testing.io, sub_path, .{}));
    }

    fn repeat(self: *Fixture, piece: []const u8, times: usize) ![]const u8 {
        const out = try self.arena.allocator().alloc(u8, piece.len * times);
        for (0..times) |i| @memcpy(out[i * piece.len ..][0..piece.len], piece);
        return out;
    }

    fn print(self: *Fixture, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), format, args);
    }

    fn run(self: *Fixture, name: []const u8, args_json: []const u8) !ExecutionResult {
        const set = try resolveTools(self.access, null);
        const result = try execute(testing.io, testing.allocator, self.work, self.access, set, "call-1", name, args_json, self.idle_timeout, self.cancel, self.environ_map, &self.sink);
        defer result.deinit(testing.allocator);
        try testing.expect(result.output.len <= max_output_bytes);
        try testing.expect(std.unicode.utf8ValidateSlice(result.output));
        return .{ .ok = result.ok, .exit_code = result.exit_code, .output = try self.arena.allocator().dupe(u8, result.output) };
    }

    fn expect(self: *Fixture, name: []const u8, args_json: []const u8, output: []const u8) !void {
        const result = try self.run(name, args_json);
        try testing.expectEqualStrings(output, result.output);
        try testing.expect(result.ok);
    }

    fn refused(self: *Fixture, name: []const u8, args_json: []const u8) !void {
        const result = try self.run(name, args_json);
        try testing.expect(!result.ok);
    }
};

test "pi_tools: access defaults and filters" {
    for ([_]agent.Access{ .full, .workspace }) |access| try testing.expectEqual(7, (try resolveTools(access, null)).count());
    const read_only = try resolveTools(.@"read-only", null);
    try testing.expectEqual(4, read_only.count());
    for (std.enums.values(Tool)) |tool| try testing.expectEqual(!ToolSet.isMutating(tool), read_only.isEnabled(tool));

    const allowed = try resolveTools(.full, .{ .allow = &.{ "read", "bash", "read" } });
    try testing.expectEqual(2, allowed.count());
    try testing.expect(allowed.isEnabled(.bash) and allowed.isEnabled(.read));
    try testing.expectEqual(0, (try resolveTools(.full, .{ .allow = &.{} })).count());
    try testing.expectEqual(4, (try resolveTools(.@"read-only", .{ .deny = &.{} })).count());
    const denied = try resolveTools(.workspace, .{ .deny = &.{ "bash", "write" } });
    try testing.expectEqual(5, denied.count());
    try testing.expect(!denied.isEnabled(.bash));
    try testing.expectEqual(4, (try resolveTools(.@"read-only", .{ .deny = &.{"write"} })).count());

    try testing.expectError(error.UnsupportedToolFilter, resolveTools(.full, .{ .allow = &.{"Read"} }));
    try testing.expectError(error.UnsupportedToolFilter, resolveTools(.full, .{ .deny = &.{"bsah"} }));
    for ([_][]const u8{ "write", "edit", "bash" }) |name| {
        try testing.expectError(error.UnsupportedToolFilter, resolveTools(.@"read-only", .{ .allow = &.{name} }));
    }
    try testing.expectEqual(null, ToolSet.parseName("rm"));
}

test "pi_tools: definitions list only enabled tools" {
    const Probe = struct {
        type: []const u8,
        function: struct {
            name: []const u8,
            description: []const u8,
            parameters: Parameters,
        },
    };
    for ([_]ToolSet{ try resolveTools(.full, null), try resolveTools(.@"read-only", null), .{} }) |set| {
        const json = try set.definitionsJson(testing.allocator);
        defer testing.allocator.free(json);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var ws: Json([]const Probe).Workspace = .init(testing.allocator);
        defer ws.deinit();
        const parsed = try Json([]const Probe).decodeWithWorkspace(arena.allocator(), &ws, json, null);
        try testing.expectEqual(set.count(), parsed.len);
        for (parsed) |item| {
            try testing.expectEqualStrings("function", item.type);
            try testing.expect(set.isEnabled(ToolSet.parseName(item.function.name).?));
            for (item.function.parameters.required orelse &.{}) |key| try testing.expect(item.function.parameters.properties.get(key) != null);
        }

        const defs = try set.toolDefs(arena.allocator());
        try testing.expectEqual(parsed.len, defs.len);
        for (parsed, defs) |item, def| {
            try testing.expectEqualStrings(item.function.name, def.function.name);
            try testing.expectEqualStrings(item.function.description, def.function.description);
            try testing.expectEqualDeep(item.function.parameters.required, def.function.parameters.required);
        }
    }
}

test "pi_tools: bad calls are diagnostics" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.refused("rm", "{}");
    try f.refused("read", "not json");
    try f.refused("read", "{}");
    try f.refused("read", "{\"path\":\"a\",\"extra\":1}");
    try f.refused("read", "{\"path\":\"absent\"}");
    try f.refused("read", "{\"path\":\".\"}");
    try f.refused("read", "{\"path\":\"\"}");
    const set: ToolSet = .{};
    const result = try execute(testing.io, testing.allocator, f.work, .full, set, "call-1", "ls", "{}", null, null, null, &f.sink);
    defer result.deinit(testing.allocator);
    try testing.expect(!result.ok);
}

test "pi_tools: read selects lines and reads outside the workdir" {
    var f = try Fixture.init();
    defer f.deinit();
    f.access = .@"read-only";
    try f.put("work/a.txt", "one\ntwo\nthree\nfour");
    try f.put("outside/log.jsonl", "posted\n");
    try f.expect("read", "{\"path\":\"a.txt\"}", "one\ntwo\nthree\nfour");
    try f.expect("read", "{\"path\":\"a.txt\",\"offset\":2,\"limit\":2}", "two\nthree\n");
    try f.expect("read", "{\"path\":\"a.txt\",\"offset\":4}", "four");
    try f.expect("read", "{\"path\":\"a.txt\",\"offset\":9}", "");
    try f.expect("read", "{\"path\":\"a.txt\",\"limit\":0}", "");
    try f.expect("read", "{\"path\":\"../outside/log.jsonl\"}", "posted\n");
    try f.expect("read", try f.print("{{\"path\":\"{s}/outside/log.jsonl\"}}", .{f.root}), "posted\n");

    // Three-byte characters straddle the cap.
    try f.put("work/big", try f.repeat("€", 40_000));
    const big = try f.run("read", "{\"path\":\"big\"}");
    try testing.expect(big.ok);
    try testing.expect(std.mem.endsWith(u8, big.output, truncation_marker));
    try testing.expect(big.output.len > max_output_bytes - 64);

    // Sanitizing can triple the size.
    try f.put("work/bad", try f.repeat("\xff", 30_000));
    const bad = try f.run("read", "{\"path\":\"bad\"}");
    try testing.expect(std.mem.endsWith(u8, bad.output, truncation_marker));
}

test "pi_tools: ls, find and grep" {
    var f = try Fixture.init();
    defer f.deinit();
    f.access = .@"read-only";
    try f.put("work/b.zig", "const needle = 1;\nother\nneedle again\n");
    try f.put("work/a/deep/c.txt", "a needle.\n");
    try f.put("work/a/bin", "needle\x00");
    try f.put("work/.git/needle.zig", "needle\n");
    try f.expect("ls", "{}", ".git/\na/\nb.zig\n");
    try f.expect("ls", "{\"path\":\"a\"}", "bin\ndeep/\n");
    try f.expect("find", "{}", "a/\na/bin\na/deep/\na/deep/c.txt\nb.zig\n");
    try f.expect("find", "{\"pattern\":\"*.zig\"}", "b.zig\n");
    try f.expect("find", "{\"pattern\":\"?.t*t\"}", "a/deep/c.txt\n");
    try f.expect("find", "{\"pattern\":\"a/*/c.txt\"}", "a/deep/c.txt\n");
    try f.expect("find", "{\"path\":\"a\",\"pattern\":\"deep/c\"}", "a/deep/c.txt\n");
    try f.expect("find", "{\"pattern\":\"nothing\"}", "No matches.");
    try f.expect("grep", "{\"pattern\":\"needle\"}", "a/deep/c.txt:1:a needle.\nb.zig:1:const needle = 1;\nb.zig:3:needle again\n");
    try f.expect("grep", "{\"pattern\":\"needle.\",\"path\":\"a\"}", "a/deep/c.txt:1:a needle.\n");
    try f.expect("grep", "{\"pattern\":\"again\",\"path\":\"b.zig\"}", "b.zig:3:needle again\n");
    try f.expect("grep", "{\"pattern\":\"need.e\"}", "No matches.");
    try f.refused("grep", "{\"pattern\":\"\"}");

    try f.put("work/many", try f.repeat("needle\n", 20_000));
    try f.put("work/more", try f.repeat("needle\n", 20_000));
    const result = try f.run("grep", "{\"pattern\":\"needle\"}");
    try testing.expect(std.mem.endsWith(u8, result.output, truncation_marker));
}

test "pi_tools: write and edit emit changes" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.expect("write", "{\"path\":\"new/dir/a.txt\",\"content\":\"alpha beta\"}", "Wrote 10 bytes to new/dir/a.txt");
    try testing.expectEqualStrings("alpha beta", try f.get("work/new/dir/a.txt"));
    try testing.expectEqualStrings("add", f.sink.kind);
    try testing.expectEqualStrings(try f.print("{s}/new/dir/a.txt", .{f.work}), f.sink.path());

    try f.tmp.dir.setFilePermissions(testing.io, "work/new/dir/a.txt", .fromMode(0o754), .{});
    try f.expect("write", "{\"path\":\"new/dir/a.txt\",\"content\":\"alpha beta\"}", "Wrote 10 bytes to new/dir/a.txt");
    try testing.expectEqualStrings("update", f.sink.kind);
    try f.expect("edit", "{\"path\":\"new/dir/a.txt\",\"old_text\":\"beta\",\"new_text\":\"gamma\"}", "Edited new/dir/a.txt");
    try testing.expectEqualStrings("alpha gamma", try f.get("work/new/dir/a.txt"));
    try testing.expectEqualStrings("update", f.sink.kind);
    try testing.expectEqual(3, f.sink.changes);
    const stat = try f.tmp.dir.statFile(testing.io, "work/new/dir/a.txt", .{});
    try testing.expectEqual(0o754, stat.permissions.toMode() & 0o777);

    try f.put("work/aaa", "aaa");
    try f.refused("edit", "{\"path\":\"aaa\",\"old_text\":\"aa\",\"new_text\":\"b\"}");
    try f.refused("edit", "{\"path\":\"aaa\",\"old_text\":\"z\",\"new_text\":\"b\"}");
    try f.refused("edit", "{\"path\":\"aaa\",\"old_text\":\"\",\"new_text\":\"b\"}");
    try f.refused("edit", "{\"path\":\"absent\",\"old_text\":\"a\",\"new_text\":\"b\"}");
    try testing.expectEqualStrings("aaa", try f.get("work/aaa"));
    try testing.expectEqual(3, f.sink.changes);
}

test "pi_tools: read-only refuses mutation" {
    var f = try Fixture.init();
    defer f.deinit();
    f.access = .@"read-only";
    try f.put("work/a", "x");
    try f.refused("write", "{\"path\":\"a\",\"content\":\"y\"}");
    try f.refused("edit", "{\"path\":\"a\",\"old_text\":\"x\",\"new_text\":\"y\"}");
    try f.refused("bash", "{\"command\":\"touch made\"}");
    // Even a mismatched tool set cannot widen read-only.
    const result = try execute(testing.io, testing.allocator, f.work, .@"read-only", try resolveTools(.full, null), "call-1", "write", "{\"path\":\"a\",\"content\":\"y\"}", null, null, null, &f.sink);
    defer result.deinit(testing.allocator);
    try testing.expect(!result.ok);
    try testing.expectEqualStrings("x", try f.get("work/a"));
    try f.missing("work/made");
    try testing.expectEqual(0, f.sink.changes);
}

test "pi_tools: workspace confines write and edit" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("outside/secret", "keep");
    try f.put("work/inside", "keep");
    try f.put("work-sibling/x", "keep");
    const io = testing.io;
    try f.tmp.dir.symLink(io, "../outside", "work/dirlink", .{ .is_directory = true });
    try f.tmp.dir.symLink(io, "../outside/secret", "work/filelink", .{});
    try f.tmp.dir.symLink(io, "../outside/created", "work/dangling", .{});
    try f.tmp.dir.symLink(io, "inside", "work/innerlink", .{});

    for ([_][]const u8{
        "../outside/secret",
        "../outside/created",
        "new/../../outside/created",
        "../work-sibling/x",
        "dirlink/secret",
        "dirlink/sub/created",
        "dirlink/../outside/secret",
        "filelink",
        "dangling",
        ".",
        "..",
        try f.print("{s}/outside/secret", .{f.root}),
    }) |path| {
        try f.refused("write", try f.print("{{\"path\":\"{s}\",\"content\":\"gone\"}}", .{path}));
        try f.refused("edit", try f.print("{{\"path\":\"{s}\",\"old_text\":\"keep\",\"new_text\":\"gone\"}}", .{path}));
    }
    try testing.expectEqualStrings("keep", try f.get("outside/secret"));
    try testing.expectEqualStrings("keep", try f.get("work-sibling/x"));
    try f.missing("outside/created");
    try f.missing("outside/sub");
    try testing.expectEqual(0, f.sink.changes);

    // A link that stays inside is written through, not replaced.
    try f.expect("write", "{\"path\":\"innerlink\",\"content\":\"new\"}", "Wrote 3 bytes to innerlink");
    try testing.expectEqualStrings("new", try f.get("work/inside"));
    const link = try f.tmp.dir.statFile(io, "work/innerlink", .{ .follow_symlinks = false });
    try testing.expectEqual(.sym_link, link.kind);

    f.access = .full;
    try f.expect("write", "{\"path\":\"filelink\",\"content\":\"full\"}", "Wrote 4 bytes to filelink");
    try testing.expectEqualStrings("full", try f.get("outside/secret"));
}

test "pi_tools: bash status, cap and sanitizing" {
    var f = try Fixture.init();
    defer f.deinit();
    const ok = try f.run("bash", "{\"command\":\"echo out; echo err >&2; touch here\"}");
    try testing.expect(ok.ok);
    try testing.expectEqual(0, ok.exit_code);
    try testing.expect(std.mem.find(u8, ok.output, "out\n") != null and std.mem.find(u8, ok.output, "err\n") != null);
    _ = try f.get("work/here");

    const failed = try f.run("bash", "{\"command\":\"exit 3\"}");
    try testing.expect(!failed.ok);
    try testing.expectEqual(3, failed.exit_code);

    const signalled = try f.run("bash", "{\"command\":\"kill -KILL $$\"}");
    try testing.expect(!signalled.ok);
    try testing.expectEqual(null, signalled.exit_code);

    const big = try f.run("bash", "{\"command\":\"head -c 3000000 /dev/zero | tr '\\\\0' a; head -c 3000000 /dev/zero >&2; exit 0\"}");
    try testing.expect(big.ok);
    try testing.expect(std.mem.endsWith(u8, big.output, truncation_marker));

    const invalid = try f.run("bash", "{\"command\":\"printf 'a\\\\377b'\"}");
    try testing.expectEqualStrings("a�b", invalid.output);
}

test "pi_tools: bash sees the supplied environment" {
    var f = try Fixture.init();
    defer f.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("AGENT_PEER", "amy");
    f.environ_map = &env;
    try f.expect("bash", "{\"command\":\"printf %s \\\"$AGENT_PEER:$HOME\\\"\"}", "amy:");
}

fn triggerLater(cancel: *const process.Cancel) void {
    testing.io.sleep(.fromMilliseconds(200), .awake) catch {};
    cancel.trigger();
}

test "pi_tools: cancel and idle timeout kill the process group" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    var cancel = try process.Cancel.init();
    defer cancel.deinit();

    f.cancel = &cancel;
    var start = Io.Clock.awake.now(io);
    const thread = try std.Thread.spawn(.{}, triggerLater, .{&cancel});
    defer thread.join();
    try testing.expectError(error.Cancelled, f.run("bash", "{\"command\":\"(sleep 1; touch cancelled) & wait\"}"));
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).nanoseconds < Io.Duration.fromMilliseconds(900).nanoseconds);
    // Already cancelled: nothing starts.
    try testing.expectError(error.Cancelled, f.run("bash", "{\"command\":\"touch started\"}"));

    f.cancel = null;
    f.idle_timeout = .fromMilliseconds(300);
    start = Io.Clock.awake.now(io);
    try testing.expectError(error.IdleTimeout, f.run("bash", "{\"command\":\"(sleep 1; touch idled) & wait\"}"));
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).nanoseconds < Io.Duration.fromMilliseconds(900).nanoseconds);
    // Closing the pipes does not escape the timeout.
    try testing.expectError(error.IdleTimeout, f.run("bash", "{\"command\":\"exec >&- 2>&-; sleep 30\"}"));
    // Keep producing output for twice the idle budget. Leave room for a
    // loaded runner to schedule the shell and start each sleep process.
    f.idle_timeout = .fromMilliseconds(900);
    const chatty = try f.run("bash", "{\"command\":\"for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo $i; sleep 0.15; done\"}");
    try testing.expectEqualStrings("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n", chatty.output);

    try io.sleep(.fromMilliseconds(1200), .awake);
    try f.missing("work/cancelled");
    try f.missing("work/idled");
    try f.missing("work/started");
}
