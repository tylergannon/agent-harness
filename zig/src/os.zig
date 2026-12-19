//! Comptime-bound OS platform layer for Linux and macOS.
//!
//! Leaf package importing only `std`, `builtin`, and `types.zig`.
//! Every kernel guarantee that Zig 0.17.1 `std.Io` / `std.process` cannot express
//! directly (directory fsync, `statx`/`fstatat` confinement, process-group spawn
//! and teardown, POSIX signal trapping, and `O_NONBLOCK` stdin readability polling)
//! is isolated here behind comptime OS dispatch (`os/linux.zig` or `os/macos.zig`)
//! with zero VTables, zero runtime unsupported-platform stubs, and zero leaked
//! raw OS descriptors in public APIs.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

const backend = switch (builtin.os.tag) {
    .linux => @import("os/linux.zig"),
    .macos => @import("os/macos.zig"),
    else => @compileError("agent os layer only supports Linux and macOS"),
};

pub const DEFAULT_PATH: []const u8 = "/usr/local/bin:/usr/bin:/bin";

// ============================================================================
// Filesystem confinement, durability, and advisory locking (`os.fs`)
// ============================================================================

pub const DirSyncError = fs.DirSyncError;
pub const StatError = fs.StatError;
pub const OpenError = fs.OpenError;
pub const LockError = fs.LockError;
pub const OpenFileOptions = fs.OpenFileOptions;
pub const FileIdentity = fs.FileIdentity;

pub const fs = struct {
    pub const DirSyncError = error{
        InputOutput,
        NoSpaceLeft,
        DiskQuota,
        AccessDenied,
        ReadOnlyFileSystem,
        BadFileDescriptor,
        Unexpected,
        Canceled,
    };

    pub const StatError = error{
        UnsafePath,
        FileNotFound,
        AccessDenied,
        NameTooLong,
        SystemResources,
        Unexpected,
    };

    pub const OpenError = error{
        UnsafePath,
        FileNotFound,
        PathAlreadyExists,
        NotDir,
        IsDir,
        SymLinkLoop,
        AccessDenied,
        NameTooLong,
        SystemResources,
        ReadOnlyFileSystem,
        Unexpected,
    };

    pub const LockError = error{
        LockUnsupported,
        SystemResources,
        Unexpected,
    };

    pub const OpenFileOptions = struct {
        read: bool = true,
        write: bool = false,
        create: bool = false,
        exclusive: bool = false,
        truncate: bool = false,
        mode: u32 = 0o600,
    };

    pub const FileIdentity = struct {
        dev: u64,
        ino: u64,
        mode: u32,
        uid: u32,
        nlink: u32,
        size: u64,
        is_dir: bool,
        is_regular: bool,

        pub fn sameInode(a: @This(), b: @This()) bool {
            return a.dev == b.dev and a.ino == b.ino;
        }
    };

    /// Synchronizes directory metadata to durable storage.
    /// Callers MUST open `dir` with `.iterate = true` so Linux does not open an `O_PATH`
    /// descriptor (which returns `error.BadFileDescriptor`).
    pub fn syncDir(io: std.Io, dir: std.Io.Dir) fs.DirSyncError!void {
        return backend.syncDir(io, dir);
    }

    /// Queries metadata for an already-open directory.
    pub fn statDir(dir: std.Io.Dir) fs.StatError!fs.FileIdentity {
        return backend.statDir(dir);
    }

    /// Queries metadata for an already-open file.
    pub fn statFile(file: std.Io.File) fs.StatError!fs.FileIdentity {
        return backend.statFile(file);
    }

    /// Queries metadata for a single direct child component under `dir` without following symlinks.
    pub fn statPathNoFollow(dir: std.Io.Dir, name: []const u8) fs.StatError!fs.FileIdentity {
        return backend.statPathNoFollow(dir, name);
    }

    /// Returns the process effective user ID.
    pub fn currentUid() u32 {
        return backend.currentUid();
    }

    /// Opens a direct child directory under `parent` with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`.
    pub fn openDirNoFollow(parent: std.Io.Dir, name: []const u8) fs.OpenError!std.Io.Dir {
        return backend.openDirNoFollow(parent, name);
    }

    /// Creates a direct child directory under `parent` with the specified permissions mode.
    pub fn mkdirAt(parent: std.Io.Dir, name: []const u8, mode: u32) fs.OpenError!void {
        return backend.mkdirAt(parent, name, mode);
    }

    /// Opens or creates a direct child file under `dir` with `O_NOFOLLOW | O_CLOEXEC`.
    pub fn openFileNoFollow(dir: std.Io.Dir, name: []const u8, opts: fs.OpenFileOptions) fs.OpenError!std.Io.File {
        return backend.openFileNoFollow(dir, name, opts);
    }

    /// Attempts a non-blocking exclusive advisory `flock` on `file`.
    /// Returns `true` if acquired, `false` if already held by another open file description.
    pub fn lockExclusiveNonBlocking(file: std.Io.File) fs.LockError!bool {
        return backend.lockExclusiveNonBlocking(file);
    }

    /// Releases an advisory `flock` on `file`.
    pub fn unlockFile(file: std.Io.File) void {
        backend.unlockFile(file);
    }
};

// ============================================================================
// Process-group spawn, signaling, and reaping (`os.ProcessGroup`)
// ============================================================================

pub const ProcessGroup = struct {
    pub const Pid = i32;

    pub const Signal = enum {
        hup,
        int,
        term,
        kill,
    };

    pub const SpawnStage = enum(u8) {
        fork = 0,
        setpgid = 1,
        dup2 = 2,
        chdir = 3,
        execve = 4,
        pipe = 5,
        unknown = 6,
    };

    pub const SpawnFailure = struct {
        stage: SpawnStage,
        errno_code: u32,

        pub fn isNotFound(self: SpawnFailure) bool {
            return backend.isNotFoundErrno(self.errno_code);
        }

        pub fn isPermissionDenied(self: SpawnFailure) bool {
            return backend.isPermissionDeniedErrno(self.errno_code);
        }

        pub fn isAccessDenied(self: SpawnFailure) bool {
            return self.isPermissionDenied();
        }
    };

    pub const SpawnOptions = struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        /// Explicit child environment map. When null, `environ` is used (default empty).
        env_map: ?*const std.process.Environ.Map = null,
        /// Fallback environment block used only when `env_map == null`.
        environ: std.process.Environ = .empty,
        /// Parent `PATH` used ONLY to resolve `argv[0]` when `argv[0]` contains no `'/'`.
        /// Never falls back to the child's allowlisted `PATH`.
        /// When null, `DEFAULT_PATH` is used.
        parent_path: ?[]const u8 = null,
        stdin_pipe: bool = true,
        stdout_pipe: bool = true,
        stderr_pipe: bool = true,
        /// Optional output slot populated when `spawn()` returns `error.SpawnFailed`.
        spawn_failure: ?*SpawnFailure = null,
        /// Optional output slot set to `true` once `fork()` succeeds in the parent and
        /// cleared back to `false` ONLY on a confirmed pre-exec `error.SpawnFailed`.
        dispatched: ?*bool = null,
        /// Optional fault-injection errno triggered in the child immediately before `execve`
        /// (for deterministic exec-failure cleanup tests; leave `null` in production).
        fail_before_exec_errno: ?u32 = null,
        /// Optional fault-injection hook triggered in the parent immediately after `fork()`
        /// (for deterministic post-fork failure tests; leave `false` in production).
        fail_after_fork: bool = false,
    };

    pub const SpawnError = error{
        InvalidArg,
        SpawnFailed,
        OutOfMemory,
        SystemResources,
        Unexpected,
    };

    pub const ChildGroup = struct {
        pid: Pid,
        stdin: ?std.Io.File = null,
        stdout: ?std.Io.File = null,
        stderr: ?std.Io.File = null,
        reaped: bool = false,
        last_term: types.Term = .{ .unknown = 0 },

        /// Spawns a child process as the leader of a fresh POSIX process group (`pgid == pid`).
        ///
        /// Guarantees:
        /// - All returned `std.Io.File` pipes are `O_CLOEXEC` and blocking (no `O_NONBLOCK`),
        ///   so `std.Io.File.readStreaming` / `writeStreamingAll` work natively.
        /// - On any pre-exec or exec failure, the child is reaped via `waitpid` and every
        ///   pipe descriptor is closed before returning `error.SpawnFailed` (zero FD leaks,
        ///   zero zombie processes).
        pub fn spawn(gpa: std.mem.Allocator, io: std.Io, opts: SpawnOptions) SpawnError!ChildGroup {
            return backend.spawnChildGroup(gpa, io, opts);
        }

        /// Sends `sig` to the child's process group (`-pid`), falling back to `pid` on `ESRCH`.
        /// No-op once the child has been reaped or if `pid <= 0`.
        pub fn killGroup(self: *const ChildGroup, sig: Signal) void {
            if (@atomicLoad(bool, &self.reaped, .acquire) or self.pid <= 0) return;
            backend.killProcessGroup(self.pid, sig);
        }

        /// Blocks until the child leader exits WITHOUT reaping it (`waitid(P_PID, pid, ..., WEXITED | WNOWAIT)`).
        /// Keeps `pid` and `pgid` reserved in the kernel so callers can safely escalate `killGroup(.kill)`
        /// against surviving grandchildren before performing the single consuming `wait()` reap.
        pub fn waitExit(self: *const ChildGroup) void {
            if (@atomicLoad(bool, &self.reaped, .acquire) or self.pid <= 0) return;
            backend.waitChildNoReap(self.pid);
        }

        /// Blocking reap of the child leader (retrying `EINTR`). Idempotent after first reap.
        pub fn wait(self: *ChildGroup) types.Term {
            if (@atomicLoad(bool, &self.reaped, .acquire)) return self.last_term;
            const term = backend.waitChild(self.pid);
            self.last_term = term;
            @atomicStore(bool, &self.reaped, true, .release);
            return term;
        }

        /// Non-blocking reap check (`WNOHANG`). Returns `null` if the child leader is still running.
        pub fn tryWait(self: *ChildGroup) ?types.Term {
            if (@atomicLoad(bool, &self.reaped, .acquire)) return self.last_term;
            const maybe_term = backend.tryWaitChild(self.pid);
            if (maybe_term) |term| {
                self.last_term = term;
                @atomicStore(bool, &self.reaped, true, .release);
            }
            return maybe_term;
        }

        /// Closes any still-open parent pipe handles (`stdin`, `stdout`, `stderr`).
        pub fn closePipes(self: *ChildGroup, io: std.Io) void {
            if (self.stdin) |f| {
                f.close(io);
                self.stdin = null;
            }
            if (self.stdout) |f| {
                f.close(io);
                self.stdout = null;
            }
            if (self.stderr) |f| {
                f.close(io);
                self.stderr = null;
            }
        }

        /// Safety cleanup: closes all open pipes and, if the child has not yet been reaped,
        /// sends `SIGKILL` to the process group and reaps the leader.
        pub fn deinit(self: *ChildGroup, io: std.Io) void {
            self.closePipes(io);
            if (!self.reaped) {
                self.killGroup(.kill);
                _ = self.wait();
            }
        }
    };
};

// ============================================================================
// POSIX signal trapping (`os.SignalTrap`)
// ============================================================================

pub const SignalTrapError = error{
    SystemResources,
    SigactionFailed,
    Unexpected,
};

pub const SignalTrap = struct {
    inner: backend.SignalTrapState,

    pub const InstallError = SignalTrapError;

    /// Installs handlers for `SIGINT`, `SIGTERM`, and `SIGHUP` backed by a private self-pipe.
    /// Preserves inherited `SIG_IGN` on `SIGINT` and `SIGHUP`, and resets installed signals
    /// to `SIG_DFL` on the first signal so a second signal terminates immediately.
    pub fn install() InstallError!SignalTrap {
        return .{ .inner = try backend.SignalTrapState.install() };
    }

    /// Restores exact previous signal dispositions and closes the self-pipe.
    pub fn deinit(self: *SignalTrap) void {
        self.inner.deinit();
    }

    /// Returns the blocking `std.Io.File` read end of the private self-pipe.
    pub fn wakeFile(self: *const SignalTrap) std.Io.File {
        return self.inner.wakeFile();
    }

    /// Blocks cooperatively on the private self-pipe until a handled signal arrives or
    /// the current `std.Io` task is canceled. Intended for use inside `std.Io.Select`.
    pub fn wait(self: *const SignalTrap, io: std.Io) void {
        if (self.receivedSignal() != null) return;
        const f = self.wakeFile();
        if (f.handle < 0) return;
        var buf: [16]u8 = undefined;
        _ = f.readStreaming(io, &.{&buf}) catch return;
    }

    /// Returns the first triggering signal number (`1`=SIGHUP, `2`=SIGINT, `15`=SIGTERM), or `null`.
    pub fn receivedSignal(self: *const SignalTrap) ?u8 {
        return self.inner.receivedSignal();
    }

    /// Returns POSIX signal exit code (`128 + sig`), or `null` if unsignaled.
    pub fn exitCode(self: *const SignalTrap) ?u8 {
        const sig = self.receivedSignal() orelse return null;
        return 128 + sig;
    }

    pub fn installedInt(self: *const SignalTrap) bool {
        return self.inner.installed_int;
    }

    pub fn installedTerm(self: *const SignalTrap) bool {
        return self.inner.installed_term;
    }

    pub fn installedHup(self: *const SignalTrap) bool {
        return self.inner.installed_hup;
    }
};

// ============================================================================
// Cooperative readability polling for inherited `O_NONBLOCK` pipes
// ============================================================================

/// Waits for an inherited `O_NONBLOCK` file (such as a non-blocking stdin pipe)
/// to become readable or hang up without mutating `O_NONBLOCK` on the shared
/// open file description. Checks `io.checkCancel()` on 50 ms poll slices.
///
/// Returns `true` when readable / EOF / error (caller should retry `readStreaming`),
/// `false` if the descriptor is invalid (`POLLNVAL`) or polling failed unexpectedly,
/// or `error.Canceled` if cooperatively canceled.
pub fn waitReadable(io: std.Io, file: std.Io.File) error{Canceled}!bool {
    return backend.waitReadable(io, file);
}

// ============================================================================
// Internal validation helpers shared by backends
// ============================================================================

pub fn isSafeComponent(name: []const u8) bool {
    if (name.len == 0 or name.len >= std.Io.Dir.max_name_bytes) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == 0) return false;
    }
    return true;
}

pub fn buildExecCandidates(
    arena: std.mem.Allocator,
    exe: []const u8,
    parent_path: ?[]const u8,
) std.mem.Allocator.Error![]const [*:0]const u8 {
    if (std.mem.indexOfScalar(u8, exe, '/') != null) {
        const single = try arena.alloc([*:0]const u8, 1);
        single[0] = (try arena.dupeSentinel(u8, exe, 0)).ptr;
        return single;
    }

    const path_env = parent_path orelse DEFAULT_PATH;
    if (path_env.len == 0) return &.{};

    var list: std.ArrayList([*:0]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const cand = if (dir.len == 0)
            try std.fmt.allocPrintSentinel(arena, "./{s}", .{exe}, 0)
        else if (dir[dir.len - 1] == '/')
            try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ dir, exe }, 0)
        else
            try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, exe }, 0);
        try list.append(arena, cand.ptr);
    }
    return list.items;
}
