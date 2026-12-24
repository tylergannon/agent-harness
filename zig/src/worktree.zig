//! Git worktrees for board peers, driven through the `git` executable.
//! Every returned string belongs to the caller's arena.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Worktree = @import("board.zig").Worktree;

/// Where a directory sits in a Git checkout.
pub const Checkout = struct {
    /// Top level of the checkout.
    top: []const u8,
    /// The common Git directory, which every linked worktree shares.
    repo: []const u8,
    /// The directory below `top`, empty at the top level.
    prefix: []const u8,
};

/// What `git` said when it refused.
pub const Refusal = struct { message: []const u8 };

const Output = struct { ok: bool, stdout: []const u8, stderr: []const u8 };

fn git(io: Io, arena: Allocator, dir: []const u8, args: []const []const u8) !Output {
    return run(io, arena, try std.mem.concat(arena, []const u8, &.{ &.{ "git", "-C", dir }, args }));
}

/// Null when `dir` is outside a Git checkout.
pub fn discover(io: Io, arena: Allocator, dir: []const u8) !?Checkout {
    const out = try git(io, arena, dir, &.{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--show-prefix" });
    if (!out.ok) return null;
    var lines = std.mem.splitScalar(u8, out.stdout, '\n');
    const top = lines.next() orelse return null;
    const repo = lines.next() orelse return null;
    return .{ .top = top, .repo = repo, .prefix = std.mem.trimEnd(u8, lines.next() orelse "", "/") };
}

/// The commit `dir` has checked out. Null in a repository with no commit yet.
pub fn head(io: Io, arena: Allocator, dir: []const u8) !?[]const u8 {
    const out = try git(io, arena, dir, &.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" });
    return if (out.ok) out.stdout else null;
}

/// Creates `worktree.path` on a new branch at `worktree.base`.
pub fn create(io: Io, arena: Allocator, worktree: Worktree) !?Refusal {
    const out = try git(io, arena, worktree.origin, &.{ "worktree", "add", "--quiet", "-b", worktree.branch, worktree.path, worktree.base });
    return if (out.ok) null else .{ .message = out.stderr };
}

pub const State = struct {
    presence: enum {
        /// Nothing is at the path any more.
        gone,
        /// Git reads the path as the seat's checkout.
        checkout,
        /// Something is at the path that Git cannot read as that checkout.
        unreadable,
    } = .unreadable,
    /// The branch HEAD is on, even before its first commit. Empty when HEAD
    /// is detached.
    head: []const u8 = "",
    /// Changed and untracked paths.
    dirty: usize = 0,
    /// Whether the seat's branch still exists.
    branch_exists: bool = false,
    /// Commits on the branch that the origin checkout does not have. Null
    /// when Git cannot compare them.
    ahead: ?usize = null,

    pub fn onBranch(self: State, worktree: Worktree) bool {
        return std.mem.eql(u8, self.head, worktree.branch);
    }

    fn merged(self: State) bool {
        return if (self.ahead) |count| count == 0 else false;
    }

    /// True only on positive evidence that removing the worktree and its
    /// branch loses nothing.
    pub fn disposable(self: State, worktree: Worktree) bool {
        return switch (self.presence) {
            .gone => !self.branch_exists or self.merged(),
            .checkout => self.onBranch(worktree) and self.dirty == 0 and self.merged(),
            .unreadable => false,
        };
    }
};

pub fn inspect(io: Io, arena: Allocator, worktree: Worktree) !State {
    var state: State = .{};
    const git_dir = try std.fmt.allocPrint(arena, "--git-dir={s}", .{worktree.repo});
    const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{worktree.branch});
    state.branch_exists = (try run(io, arena, &.{ "git", git_dir, "show-ref", "--verify", "--quiet", ref })).ok;
    const range = try std.fmt.allocPrint(arena, "HEAD..{s}", .{ref});
    const ahead = try git(io, arena, worktree.origin, &.{ "rev-list", "--count", range });
    if (ahead.ok) state.ahead = std.fmt.parseInt(usize, ahead.stdout, 10) catch null;

    Io.Dir.cwd().access(io, worktree.path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            state.presence = .gone;
            return state;
        },
        else => return state,
    };
    const top = try git(io, arena, worktree.path, &.{ "rev-parse", "--show-toplevel" });
    if (!top.ok or !std.mem.eql(u8, top.stdout, worktree.path)) return state;
    const status = try git(io, arena, worktree.path, &.{ "status", "--porcelain", "--untracked-files=all" });
    if (!status.ok) return state;
    var lines = std.mem.tokenizeScalar(u8, status.stdout, '\n');
    while (lines.next()) |_| state.dirty += 1;
    // Names the branch even when it has no commit yet, and fails when detached.
    const current = try git(io, arena, worktree.path, &.{ "symbolic-ref", "--quiet", "--short", "HEAD" });
    if (current.ok) state.head = current.stdout;
    state.presence = .checkout;
    return state;
}

/// Removes the worktree and its branch. Each step counts as done when there
/// is nothing left for it to do, so a second call finishes a first that
/// stopped halfway. The caller decides whether work would be lost.
pub fn remove(io: Io, arena: Allocator, worktree: Worktree) !?Refusal {
    const git_dir = try std.fmt.allocPrint(arena, "--git-dir={s}", .{worktree.repo});
    const present = if (Io.Dir.cwd().access(io, worktree.path, .{})) |_| true else |_| false;
    if (present) {
        const removed = try run(io, arena, &.{ "git", git_dir, "worktree", "remove", "--force", worktree.path });
        if (!removed.ok) return .{ .message = removed.stderr };
    } else {
        _ = try run(io, arena, &.{ "git", git_dir, "worktree", "prune" });
    }
    const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{worktree.branch});
    const known = try run(io, arena, &.{ "git", git_dir, "show-ref", "--verify", "--quiet", ref });
    if (!known.ok) return null;
    const deleted = try run(io, arena, &.{ "git", git_dir, "branch", "-D", worktree.branch });
    return if (deleted.ok) null else .{ .message = deleted.stderr };
}

fn run(io: Io, arena: Allocator, argv: []const []const u8) !Output {
    const result = std.process.run(arena, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return error.GitNotFound,
        else => return err,
    };
    return .{
        .ok = result.term.success(),
        .stdout = std.mem.trimEnd(u8, result.stdout, "\r\n"),
        .stderr = std.mem.trim(u8, result.stderr, " \r\n"),
    };
}

/// A claimed path as the board stores it: relative to `top`, `.` for `top`
/// itself. `cwd` and `top` are canonical; `raw` need not exist.
pub fn claimPath(arena: Allocator, top: []const u8, cwd: []const u8, raw: []const u8) error{ OutOfMemory, OutsideRepository }![]const u8 {
    const absolute = try std.fs.path.resolve(arena, &.{ cwd, raw });
    if (std.mem.eql(u8, absolute, top)) return ".";
    if (std.mem.startsWith(u8, absolute, top) and absolute[top.len] == '/') return absolute[top.len + 1 ..];
    return error.OutsideRepository;
}

test "claim paths are relative to the checkout and cannot leave it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("zig/src/store.zig", try claimPath(arena, "/r", "/r/zig", "src/store.zig"));
    try std.testing.expectEqualStrings("zig/src", try claimPath(arena, "/r", "/r", "zig/src/"));
    try std.testing.expectEqualStrings("a", try claimPath(arena, "/r", "/r/zig", "../a"));
    try std.testing.expectEqualStrings(".", try claimPath(arena, "/r", "/r/zig", ".."));
    try std.testing.expectEqualStrings("new/file", try claimPath(arena, "/r", "/elsewhere", "/r/new/file"));
    try std.testing.expectError(error.OutsideRepository, claimPath(arena, "/r", "/r", "../x"));
    try std.testing.expectError(error.OutsideRepository, claimPath(arena, "/r", "/r", "/rx/y"));
}
