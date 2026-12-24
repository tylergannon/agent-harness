//! Which Git worktree, and which repository, a directory belongs to.
//!
//! The answer is read from the `.git` entry itself, without running `git`, so
//! `GIT_DIR` and `GIT_WORK_TREE` are not consulted. Two worktrees of one
//! repository have different roots and the same `repo`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Identity = struct {
    /// Canonical. In Git: the worktree's top level. Outside Git: the directory itself.
    root: []const u8,
    /// The canonical Git common directory, equal for every worktree of one
    /// repository. Null outside Git.
    repo: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Filter = union(enum) {
    /// One worktree, or outside Git one exact directory.
    worktree: Identity,
    /// Every worktree of the repository that this identity belongs to.
    repo: Identity,
    all,

    pub fn admits(self: Filter, other: Identity) bool {
        return switch (self) {
            .worktree => |mine| std.mem.eql(u8, mine.root, other.root),
            .repo => |mine| std.mem.eql(u8, mine.repo orelse return false, other.repo orelse return false),
            .all => true,
        };
    }
};

/// The identity of an existing directory. The nearest `.git` above it decides,
/// so a worktree placed inside another checkout is its own worktree. The
/// result belongs to `arena`.
pub fn resolve(io: Io, arena: Allocator, dir: []const u8) !Identity {
    const start = try canonical(io, arena, dir);
    var ancestor: ?[]const u8 = start;
    while (ancestor) |root| : (ancestor = std.fs.path.dirname(root)) {
        const dot_git = try std.fs.path.join(arena, &.{ root, ".git" });
        const stat = Io.Dir.cwd().statFile(io, dot_git, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => continue,
        };
        const repo = switch (stat.kind) {
            .directory => canonical(io, arena, dot_git),
            .file => linkedRepo(io, arena, root, dot_git),
            else => continue,
        } catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            // A `.git` that leads nowhere marks no repository.
            else => continue,
        };
        return .{ .root = root, .repo = repo };
    }
    return .{ .root = start };
}

fn canonical(io: Io, arena: Allocator, path: []const u8) ![]const u8 {
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    return dir.realPathFileAlloc(io, ".", arena);
}

/// Follows a `.git` file, as a linked worktree or a submodule has, to the
/// repository's common directory.
fn linkedRepo(io: Io, arena: Allocator, root: []const u8, dot_git: []const u8) ![]const u8 {
    const prefix = "gitdir:";
    const text = try Io.Dir.cwd().readFileAlloc(io, dot_git, arena, .limited(64 * 1024));
    if (!std.mem.startsWith(u8, text, prefix)) return error.InvalidGitFile;
    const git_dir = try std.fs.path.resolve(arena, &.{ root, std.mem.trim(u8, text[prefix.len..], &std.ascii.whitespace) });
    const common_file = try std.fs.path.join(arena, &.{ git_dir, "commondir" });
    const common = Io.Dir.cwd().readFileAlloc(io, common_file, arena, .limited(64 * 1024)) catch |err| switch (err) {
        // A submodule's Git directory is its own repository.
        error.FileNotFound => return canonical(io, arena, git_dir),
        else => return err,
    };
    return canonical(io, arena, try std.fs.path.resolve(arena, &.{ git_dir, std.mem.trim(u8, common, &std.ascii.whitespace) }));
}

const testing = std.testing;

test "a nested directory resolves to its worktree, and sibling worktrees share a repository" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // A main checkout and a linked worktree inside it.
    try tmp.dir.createDirPath(io, "main/.git/worktrees/side");
    try tmp.dir.createDirPath(io, "main/src/deep");
    try tmp.dir.createDirPath(io, "main/.claude/worktrees/side/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "main/.git/worktrees/side/commondir", .data = "../..\n" });
    const git_file = try std.fmt.allocPrint(arena, "gitdir: {s}/main/.git/worktrees/side\n", .{base});
    try tmp.dir.writeFile(io, .{ .sub_path = "main/.claude/worktrees/side/.git", .data = git_file });

    const main_root = try std.fs.path.join(arena, &.{ base, "main" });
    const side_root = try std.fs.path.join(arena, &.{ base, "main/.claude/worktrees/side" });
    const repo = try std.fs.path.join(arena, &.{ base, "main/.git" });

    const main = try resolve(io, arena, try std.fs.path.join(arena, &.{ base, "main/src/deep" }));
    try testing.expectEqualStrings(main_root, main.root);
    try testing.expectEqualStrings(repo, main.repo.?);

    const side = try resolve(io, arena, try std.fs.path.join(arena, &.{ side_root, "src" }));
    try testing.expectEqualStrings(side_root, side.root);
    try testing.expectEqualStrings(repo, side.repo.?);

    // The test directory may itself sit inside a checkout, so a directory
    // outside Git is built by hand.
    const plain: Identity = .{ .root = "/plain/sub" };

    const here: Filter = .{ .worktree = main };
    try testing.expect(here.admits(main));
    try testing.expect(!here.admits(side));
    try testing.expect(!here.admits(plain));
    const project: Filter = .{ .repo = main };
    try testing.expect(project.admits(side));
    try testing.expect(!project.admits(plain));
    const directory: Filter = .{ .worktree = plain };
    try testing.expect(directory.admits(plain));
    try testing.expect(!directory.admits(.{ .root = "/plain" }));
    try testing.expect((Filter{ .repo = plain }).admits(plain) == false);
    try testing.expect((Filter{ .all = {} }).admits(plain));
}
