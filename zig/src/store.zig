//! Private session directory store: owner.lock, atomic session.json, positional events.jsonl.
//!
//! Layout under `<state_root>/sessions/<id>/`:
//! - `<state_root>/sessions/`          (0700, confined)
//! - `session_<32 lowercase hex>/`     (0700, confined)
//!   - `owner.lock`                    (0600, flock LOCK_EX|LOCK_NB, O_CLOEXEC, never unlinked)
//!   - `session.json`                  (0600, atomic replace + file fsync + dir fsync)
//!   - `events.jsonl`                  (0600, positional append under lock + torn-tail recovery)
//!
//! ## Platform support
//! Linux is the qualified target (using `linux.statx`, `linux.fsync`, `linux.geteuid`).
//! Non-Linux targets compile cleanly and return `error.UnsupportedPlatform`.
//!
//! ## Single-process `O_CLOEXEC` lock contract
//! `owner.lock` is always opened with `O_CLOEXEC` and locked exclusively with
//! `File.tryLock(io, .exclusive)`. Child processes never inherit `owner.lock`.
//! If an owning harness dies mid-turn (`state == .running`), the OS releases the
//! advisory lock and the next open recovers conservatively to `state = .uncertain`
//! (`reason = "crashed_owner"`), refusing blind replay.

const std = @import("std");
const builtin = @import("builtin");
const codec = @import("codec");
const types = @import("types.zig");

pub const is_linux = builtin.os.tag == .linux;

pub const Lifecycle = types.Lifecycle;
pub const TurnState = types.TurnState;
pub const SessionId = types.SessionId;
pub const NativeId = types.NativeId;

/// Canonical turn/request identifier: `"req_" ++ 32 lowercase hex`.
pub const RequestId = [36]u8;

pub const SESSION_RECORD_VERSION: u32 = 1;
pub const MAX_SESSION_JSON_BYTES: usize = 1024 * 1024;
pub const MAX_EVENT_LINE_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_CHECKPOINT_REASON_BYTES: usize = 4 * 1024;
pub const DIR_PERMISSIONS: std.Io.File.Permissions = .fromMode(0o700);
pub const FILE_PERMISSIONS: std.Io.File.Permissions = .fromMode(0o600);

pub const SESSIONS_SUBDIR: []const u8 = "sessions";
pub const OWNER_LOCK_NAME: []const u8 = "owner.lock";
pub const SESSION_JSON_NAME: []const u8 = "session.json";
pub const EVENTS_JSONL_NAME: []const u8 = "events.jsonl";

pub const CRASHED_OWNER_REASON: []const u8 = "crashed_owner";
pub const EVENTS_SYNC_FAILED_REASON: []const u8 = "events_sync_failed";
pub const CHECKPOINT_WRITE_FAILED_REASON: []const u8 = "checkpoint_write_failed";
pub const CHECKPOINT_DIR_SYNC_FAILED_REASON: []const u8 = "checkpoint_dir_sync_failed";
pub const CHECKPOINT_ENCODE_FAILED_REASON: []const u8 = "checkpoint_encode_failed";

pub const ActiveTurn = struct {
    turn: u64,
    request_id: []const u8,
    started_at: []const u8,
    accepted: bool = false,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const LastOutcome = struct {
    turn: u64,
    request_id: []const u8,
    kind: types.OutcomeKind,
    accepted: bool = false,
    reason: ?[]const u8 = null,
    finished_at: []const u8,
    usage: ?types.Usage = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionRecord = struct {
    version: u32 = SESSION_RECORD_VERSION,
    id: []const u8,
    lifecycle: Lifecycle = .open,
    state: TurnState = .idle,
    turn_count: u64 = 0,
    last_turn_id: ?[]const u8 = null,
    provider: types.Provider,
    transport: types.Transport,
    model: []const u8,
    effort: ?types.Effort = null,
    access: types.Access,
    workdir: []const u8,
    codex_home: []const u8,
    native_id: ?[]const u8 = null,
    rollout_relpath: ?[]const u8 = null,
    release_confirmed: bool = false,
    close_warning: ?[]const u8 = null,
    usage: ?types.Usage = null,
    created_at: []const u8,
    updated_at: []const u8,
    active_turn: ?ActiveTurn = null,
    last_outcome: ?LastOutcome = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionRecordCodec = codec.Codec(SessionRecord);
pub const EventCodec = codec.Codec(types.Event);

pub const DirSyncError = error{
    UnsupportedPlatform,
    InputOutput,
    NoSpaceLeft,
    DiskQuota,
    AccessDenied,
    ReadOnlyFileSystem,
    BadFileDescriptor,
    Unexpected,
    Canceled,
};

pub const AtomicWriteOptions = struct {
    permissions: std.Io.File.Permissions = FILE_PERMISSIONS,
    /// `true` uses `af.replace(io)` (overwrites target atomically).
    /// `false` uses `af.link(io)` (fails with `error.PathAlreadyExists` if target exists).
    replace: bool = true,
};

pub const AtomicWriteError = error{
    UnsupportedPlatform,
    PathAlreadyExists,
    AccessDenied,
    PermissionDenied,
    InputOutput,
    NoSpaceLeft,
    DiskQuota,
    ReadOnlyFileSystem,
    FileNotFound,
    NotDir,
    IsDir,
    SymLinkLoop,
    BadPathName,
    NameTooLong,
    SystemResources,
    BadFileDescriptor,
    OperationUnsupported,
    Unexpected,
    Canceled,
};

pub const ConfinementError = error{
    UnsupportedPlatform,
    UnsafePath,
    FileNotFound,
    AccessDenied,
    NameTooLong,
    SystemResources,
    Unexpected,
};

pub const StoreError = error{
    UnsupportedPlatform,
    MissingStateRoot,
    InvalidSessionId,
    SessionNotFound,
    SessionAlreadyExists,
    SessionBusy,
    LockUnsupported,
    UnsafePath,
    CorruptSession,
    SessionClosed,
    SessionUncertain,
    TurnAlreadyRunning,
    TurnNotRunning,
    CheckpointFailed,
    EventTooLarge,
    InvalidEventLine,
    EntropyUnavailable,
    OutOfMemory,
    Canceled,
    IoError,
};

pub const VerifiedStat = struct {
    mode: u16,
    uid: u32,
    nlink: u32,
    size: u64,
    dev_major: u32,
    dev_minor: u32,
    ino: u64,

    pub fn sameInode(a: VerifiedStat, b: VerifiedStat) bool {
        return a.dev_major == b.dev_major and
            a.dev_minor == b.dev_minor and
            a.ino == b.ino;
    }
};

/// Optional fault-injection hooks for deterministic crash/durability testing.
/// Leave `null` in production.
pub const FaultHooks = struct {
    fail_events_sync: bool = false,
    fail_file_sync: bool = false,
    fail_replace: bool = false,
    /// Bitmask of `fsyncDir` calls to fail (bit 0 = 1st call, bit 1 = 2nd call, ...).
    /// Shifted right by 1 on each `fsyncDir` attempt.
    fail_dir_sync_mask: u8 = 0,

    fn shouldFailDirSync(self: *FaultHooks) bool {
        const fail = (self.fail_dir_sync_mask & 1) != 0;
        self.fail_dir_sync_mask >>= 1;
        return fail;
    }
};

/// Real Linux directory `fsync`.
/// Callers MUST open `dir` with `.iterate = true` so Linux does not open an `O_PATH`
/// file descriptor (which would fail `fsync` with `EBADF`).
pub fn fsyncDir(io: std.Io, dir: std.Io.Dir) DirSyncError!void {
    if (!is_linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;
    while (true) {
        const rc = linux.fsync(dir.handle);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ACCES, .PERM => return error.AccessDenied,
            .ROFS => return error.ReadOnlyFileSystem,
            .BADF, .INVAL => return error.BadFileDescriptor,
            else => return error.Unexpected,
        }
    }
}

/// Shared atomic-write helper used by both `--create-config` (`.replace = false`)
/// and `session.json` (`.replace = true`).
///
/// Sequence:
/// 1. `dir.createFileAtomic(io, name, .{ .permissions = ..., .replace = ... })`
/// 2. Immediate `defer af.deinit(io)` so temp files are always cleaned up on failure.
/// 3. Write all bytes + flush.
/// 4. `af.file.sync(io)`.
/// 5. `af.replace(io)` (if `replace == true`) or `af.link(io)` (if `replace == false`).
/// 6. `fsyncDir(io, dir)` (`dir` MUST be opened with `.iterate = true`).
pub fn writeFileAtomic(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    data: []const u8,
    options: AtomicWriteOptions,
) AtomicWriteError!void {
    var published = false;
    return writeFileAtomicTracked(io, dir, name, data, options, &published, null);
}

fn writeFileAtomicTracked(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    data: []const u8,
    options: AtomicWriteOptions,
    published: *bool,
    faults: ?*FaultHooks,
) AtomicWriteError!void {
    if (!is_linux) return error.UnsupportedPlatform;
    published.* = false;

    var af = dir.createFileAtomic(io, name, .{
        .permissions = options.permissions,
        .replace = options.replace,
    }) catch |err| return mapAtomicError(err);
    defer af.deinit(io);

    var wbuf: [4096]u8 = undefined;
    var w = af.file.writer(io, &wbuf);
    w.interface.writeAll(data) catch |err| switch (err) {
        error.WriteFailed => return mapAtomicError(w.err orelse error.InputOutput),
    };
    w.interface.flush() catch |err| switch (err) {
        error.WriteFailed => return mapAtomicError(w.err orelse error.InputOutput),
    };

    if (faults) |f| {
        if (f.fail_file_sync) return error.InputOutput;
    }
    af.file.sync(io) catch |err| return mapAtomicError(err);

    if (faults) |f| {
        if (f.fail_replace) return error.InputOutput;
    }
    if (options.replace) {
        af.replace(io) catch |err| return mapAtomicError(err);
    } else {
        af.link(io) catch |err| return mapAtomicError(err);
    }
    published.* = true;

    if (faults) |f| {
        if (f.shouldFailDirSync()) return error.InputOutput;
    }
    fsyncDir(io, dir) catch |err| return mapDirSyncToAtomic(err);
}

fn mapDirSyncToAtomic(err: DirSyncError) AtomicWriteError {
    return switch (err) {
        error.UnsupportedPlatform => error.UnsupportedPlatform,
        error.InputOutput => error.InputOutput,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.DiskQuota => error.DiskQuota,
        error.AccessDenied => error.AccessDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.BadFileDescriptor => error.BadFileDescriptor,
        error.Unexpected => error.Unexpected,
        error.Canceled => error.Canceled,
    };
}

fn mapAtomicError(err: anyerror) AtomicWriteError {
    return switch (err) {
        error.PathAlreadyExists => error.PathAlreadyExists,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.InputOutput, error.HardwareFailure => error.InputOutput,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.DiskQuota => error.DiskQuota,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.FileNotFound => error.FileNotFound,
        error.NotDir => error.NotDir,
        error.IsDir => error.IsDir,
        error.SymLinkLoop => error.SymLinkLoop,
        error.BadPathName => error.BadPathName,
        error.NameTooLong => error.NameTooLong,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => error.SystemResources,
        error.OperationUnsupported => error.OperationUnsupported,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

/// Returns `true` iff `name` matches `Dir.createFileAtomic`'s 16-lowercase-hex temporary file pattern.
pub fn isAtomicTempName(name: []const u8) bool {
    if (name.len != 16) return false;
    for (name) |c| {
        if (!types.isLowerHex(c)) return false;
    }
    return true;
}

/// Validates a single directory entry component (no `/`, NUL, empty, `.`, or `..`).
pub fn isSafeComponent(name: []const u8) bool {
    if (name.len == 0 or name.len >= std.Io.Dir.max_name_bytes) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == 0) return false;
    }
    return true;
}

/// Validates a relative path (such as `rollout_relpath`) against traversal and NUL bytes.
pub fn isSafeRelPath(relpath: []const u8) bool {
    if (relpath.len == 0) return false;
    if (relpath[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, relpath, 0) != null) return false;
    var it = std.mem.splitScalar(u8, relpath, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return false;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

/// Calls Linux `statx(dir.handle, name, AT.SYMLINK_NOFOLLOW, ...)` on a single path component.
pub fn statxPathNoFollow(dir: std.Io.Dir, name: []const u8) ConfinementError!VerifiedStat {
    if (!is_linux) return error.UnsupportedPlatform;
    if (!isSafeComponent(name)) return error.UnsafePath;

    var buf: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    if (name.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;

    const linux = std.os.linux;
    var stx: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(
        dir.handle,
        @ptrCast(&buf),
        linux.AT.SYMLINK_NOFOLLOW,
        .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .INO = true, .SIZE = true },
        &stx,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => statxToVerified(stx),
        .NOENT => error.FileNotFound,
        .NOTDIR, .LOOP => error.UnsafePath,
        .ACCES, .PERM => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

/// Calls Linux `statx(fd, "", AT.EMPTY_PATH, ...)` on an already-open file or directory descriptor.
pub fn statxFd(fd: std.posix.fd_t) ConfinementError!VerifiedStat {
    if (!is_linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;
    var stx: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(
        fd,
        "",
        linux.AT.EMPTY_PATH,
        .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .INO = true, .SIZE = true },
        &stx,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => statxToVerified(stx),
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

fn statxToVerified(stx: std.os.linux.Statx) VerifiedStat {
    return .{
        .mode = stx.mode,
        .uid = stx.uid,
        .nlink = stx.nlink,
        .size = stx.size,
        .dev_major = stx.dev_major,
        .dev_minor = stx.dev_minor,
        .ino = stx.ino,
    };
}

/// Verifies directory confinement: `S.IFDIR`, `uid == geteuid()`, and `mode & 0o077 == 0`.
pub fn verifyPrivateDirStat(st: VerifiedStat) error{ UnsupportedPlatform, UnsafePath }!void {
    if (!is_linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;
    if ((st.mode & linux.S.IFMT) != linux.S.IFDIR) return error.UnsafePath;
    if (st.uid != linux.geteuid()) return error.UnsafePath;
    if ((st.mode & 0o077) != 0) return error.UnsafePath;
}

/// Verifies regular-file confinement: `S.IFREG`, `uid == geteuid()`, `nlink == 1`, `mode & 0o077 == 0`.
pub fn verifyPrivateFileStat(st: VerifiedStat) error{ UnsupportedPlatform, UnsafePath }!void {
    if (!is_linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;
    if ((st.mode & linux.S.IFMT) != linux.S.IFREG) return error.UnsafePath;
    if (st.uid != linux.geteuid()) return error.UnsafePath;
    if (st.nlink != 1) return error.UnsafePath;
    if ((st.mode & 0o077) != 0) return error.UnsafePath;
}

/// Opens a directory with `.iterate = true` so Linux does not open an `O_PATH` fd,
/// enabling real `fsyncDir(io, dir)` without `EBADF`.
pub fn openSyncableDir(
    io: std.Io,
    parent: std.Io.Dir,
    sub_path: []const u8,
    follow_symlinks: bool,
) std.Io.Dir.OpenError!std.Io.Dir {
    return parent.openDir(io, sub_path, .{
        .iterate = true,
        .follow_symlinks = follow_symlinks,
    });
}

/// Ensures a private (`0700`) direct child directory exists under `parent`,
/// opens it with `.iterate = true, .follow_symlinks = false`, verifies confinement
/// via `statx`, and `fsync`s `parent` if newly created.
pub fn ensurePrivateDir(
    io: std.Io,
    parent: std.Io.Dir,
    name: []const u8,
) StoreError!std.Io.Dir {
    if (!is_linux) return error.UnsupportedPlatform;
    if (!isSafeComponent(name)) return error.UnsafePath;

    var created = true;
    parent.createDir(io, name, DIR_PERMISSIONS) catch |err| switch (err) {
        error.PathAlreadyExists => created = false,
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    if (statxPathNoFollow(parent, name)) |pre| {
        try verifyPrivateDirStat(pre);
        const dir = parent.openDir(io, name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.SymLinkLoop, error.NotDir => return error.UnsafePath,
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };
        errdefer dir.close(io);

        const post = statxFd(dir.handle) catch |err| return mapConfinementToStore(err);
        try verifyPrivateDirStat(post);
        if (!pre.sameInode(post)) return error.UnsafePath;

        if (created) {
            fsyncDir(io, parent) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.UnsupportedPlatform => return error.UnsupportedPlatform,
                else => return error.IoError,
            };
        }
        return dir;
    } else |err| return mapConfinementToStore(err);
}

fn openConfinedDir(
    io: std.Io,
    parent: std.Io.Dir,
    name: []const u8,
) StoreError!std.Io.Dir {
    if (!is_linux) return error.UnsupportedPlatform;
    if (!isSafeComponent(name)) return error.UnsafePath;

    const pre = statxPathNoFollow(parent, name) catch |err| return switch (err) {
        error.FileNotFound => error.SessionNotFound,
        else => mapConfinementToStore(err),
    };
    try verifyPrivateDirStat(pre);

    const dir = parent.openDir(io, name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        error.SymLinkLoop, error.NotDir => return error.UnsafePath,
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    errdefer dir.close(io);

    const post = statxFd(dir.handle) catch |err| return mapConfinementToStore(err);
    try verifyPrivateDirStat(post);
    if (!pre.sameInode(post)) return error.UnsafePath;
    return dir;
}

const ConfinedFile = struct {
    file: std.Io.File,
    stat: VerifiedStat,
};

fn createConfinedFile(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
) StoreError!ConfinedFile {
    if (!is_linux) return error.UnsupportedPlatform;
    if (!isSafeComponent(name)) return error.UnsafePath;

    const file = dir.createFile(io, name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = FILE_PERMISSIONS,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.UnsafePath,
        error.SymLinkLoop, error.IsDir => return error.UnsafePath,
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    errdefer file.close(io);

    const post = statxFd(file.handle) catch |err| return mapConfinementToStore(err);
    try verifyPrivateFileStat(post);
    return .{ .file = file, .stat = post };
}

fn openConfinedFile(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) (StoreError || error{FileNotFound})!ConfinedFile {
    if (!is_linux) return error.UnsupportedPlatform;
    if (!isSafeComponent(name)) return error.UnsafePath;

    const pre = statxPathNoFollow(dir, name) catch |err| return switch (err) {
        error.FileNotFound => error.FileNotFound,
        else => mapConfinementToStore(err),
    };
    try verifyPrivateFileStat(pre);

    const file = dir.openFile(io, name, .{
        .mode = mode,
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.SymLinkLoop, error.IsDir => return error.UnsafePath,
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    errdefer file.close(io);

    const post = statxFd(file.handle) catch |err| return mapConfinementToStore(err);
    try verifyPrivateFileStat(post);
    if (!pre.sameInode(post)) return error.UnsafePath;
    return .{ .file = file, .stat = post };
}

fn mapConfinementToStore(err: ConfinementError) StoreError {
    return switch (err) {
        error.UnsupportedPlatform => error.UnsupportedPlatform,
        error.UnsafePath => error.UnsafePath,
        error.FileNotFound => error.SessionNotFound,
        error.AccessDenied, error.NameTooLong, error.SystemResources, error.Unexpected => error.IoError,
    };
}

/// Generates a CSPRNG session identifier (`"session_" ++ 32 lowercase hex`) using `io.randomSecure`.
pub fn generateSessionId(io: std.Io) error{ EntropyUnavailable, Canceled }!SessionId {
    var entropy: [16]u8 = undefined;
    try io.randomSecure(&entropy);

    var out: SessionId = undefined;
    @memcpy(out[0..8], "session_");
    writeLowerHex(out[8..40], &entropy);
    return out;
}

/// Generates a CSPRNG request/turn identifier (`"req_" ++ 32 lowercase hex`) using `io.randomSecure`.
pub fn generateRequestId(io: std.Io) error{ EntropyUnavailable, Canceled }!RequestId {
    var entropy: [16]u8 = undefined;
    try io.randomSecure(&entropy);

    var out: RequestId = undefined;
    @memcpy(out[0..4], "req_");
    writeLowerHex(out[4..36], &entropy);
    return out;
}

fn writeLowerHex(dest: []u8, src: []const u8) void {
    std.debug.assert(dest.len == src.len * 2);
    const hex_chars = "0123456789abcdef";
    for (src, 0..) |b, i| {
        dest[i * 2] = hex_chars[b >> 4];
        dest[i * 2 + 1] = hex_chars[b & 0x0f];
    }
}

/// Formats a UTC `std.Io.Timestamp` as `"YYYY-MM-DDTHH:MM:SSZ"`.
pub fn formatTimestampUtc(ts: std.Io.Timestamp) [20]u8 {
    const raw_secs = ts.toSeconds();
    const secs: u64 = if (raw_secs < 0) 0 else @intCast(raw_secs);
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const ed = es.getEpochDay();
    const ds = es.getDaySeconds();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();

    var buf: [20]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        @as(u8, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable;
    return buf;
}

/// Returns the current wall-clock UTC timestamp as `"YYYY-MM-DDTHH:MM:SSZ"`.
pub fn nowRfc3339(io: std.Io) [20]u8 {
    return formatTimestampUtc(std.Io.Clock.real.now(io));
}

pub const StateRootOptions = struct {
    /// Explicit `--state-dir` flag value (highest precedence).
    state_dir: ?[]const u8 = null,
    /// `AGENT_STATE_DIR` environment variable value.
    env_state_dir: ?[]const u8 = null,
    /// `HOME` environment variable value (resolves to `<HOME>/.agent`).
    home_dir: ?[]const u8 = null,
};

/// Resolves the state root directory with precedence:
/// `--state-dir` -> `AGENT_STATE_DIR` -> `$HOME/.agent`.
/// Caller owns the returned slice and must free it with `gpa.free`.
pub fn resolveStateRoot(
    gpa: std.mem.Allocator,
    opts: StateRootOptions,
) error{ MissingStateRoot, OutOfMemory }![]u8 {
    if (opts.state_dir) |explicit| {
        if (explicit.len == 0) return error.MissingStateRoot;
        return gpa.dupe(u8, explicit);
    }
    if (opts.env_state_dir) |env_dir| {
        if (env_dir.len > 0) return gpa.dupe(u8, env_dir);
    }
    if (opts.home_dir) |home| {
        if (home.len > 0) {
            return std.fs.path.join(gpa, &.{ home, ".agent" });
        }
    }
    return error.MissingStateRoot;
}

pub const CreateSessionParams = struct {
    /// Optional explicit session ID; when `null`, generated via CSPRNG (`io.randomSecure`).
    session_id: ?SessionId = null,
    provider: types.Provider,
    transport: types.Transport,
    model: []const u8,
    effort: ?types.Effort = null,
    access: types.Access,
    workdir: []const u8,
    codex_home: []const u8,
};

pub const OpenMode = enum {
    /// Open to run/resume a turn: refuses closed/closing (`SessionClosed`) and uncertain/crashed (`SessionUncertain`).
    resume_turn,
    /// Open to close or retry closing: permitted on any lifecycle/state (recovering crashed `.running` to `.uncertain`).
    close,
    /// Open under exclusive lock for inspection/testing (recovering crashed `.running` to `.uncertain`, allowing any state).
    inspect,
};

pub const SettleTurnParams = struct {
    /// Target state after settlement (`.idle` or `.uncertain`; never `.running`).
    target_state: TurnState,
    outcome_kind: types.OutcomeKind,
    accepted: bool = false,
    reason: ?[]const u8 = null,
    usage: ?types.Usage = null,
    native_id: ?[]const u8 = null,
    rollout_relpath: ?[]const u8 = null,
    /// Optional lifecycle transition during settlement (e.g., `.closed` on fresh pre-exec spawn failure).
    target_lifecycle: ?Lifecycle = null,
    /// Optional `release_confirmed` flag update paired with `target_lifecycle`.
    release_confirmed: ?bool = null,
};

pub const SettleResult = union(enum) {
    /// Requested `target_state` was durably persisted and directory-synced.
    persisted: TurnState,
    /// Settlement encountered an I/O durability failure while preserving the safety invariant
    /// that disk NEVER holds a resumable `.idle` record (either disk still has `.running`,
    /// or fallback atomic `.uncertain` succeeded).
    degraded_to_uncertain: struct {
        reason: []const u8,
    },
};

pub const ReleaseOutcome = struct {
    release_confirmed: bool,
    warning: ?[]const u8 = null,
};

pub const ReleaseCallback = struct {
    context: *anyopaque,
    release: *const fn (ctx: *anyopaque, native_id: []const u8) ReleaseOutcome,
};

/// Durable session store rooted at `<state_root>`.
pub const Store = struct {
    gpa: std.mem.Allocator,
    state_root: []u8,

    pub fn init(gpa: std.mem.Allocator, state_root: []const u8) error{ MissingStateRoot, OutOfMemory }!Store {
        if (state_root.len == 0) return error.MissingStateRoot;
        return .{
            .gpa = gpa,
            .state_root = try gpa.dupe(u8, state_root),
        };
    }

    pub fn initFromOptions(gpa: std.mem.Allocator, opts: StateRootOptions) error{ MissingStateRoot, OutOfMemory }!Store {
        return .{
            .gpa = gpa,
            .state_root = try resolveStateRoot(gpa, opts),
        };
    }

    pub fn deinit(self: *Store) void {
        self.gpa.free(self.state_root);
        self.* = undefined;
    }

    /// Creates a new private session directory `<state_root>/sessions/<id>/` (`0700`),
    /// acquires the exclusive `O_CLOEXEC` `owner.lock`, creates `events.jsonl`, and
    /// atomically persists and fsyncs the initial `session.json` (`lifecycle = .open`, `state = .idle`).
    pub fn createSession(
        self: *const Store,
        io: std.Io,
        gpa: std.mem.Allocator,
        params: CreateSessionParams,
    ) StoreError!SessionHandle {
        if (!is_linux) return error.UnsupportedPlatform;

        const session_id = if (params.session_id) |sid| blk: {
            if (!types.isValidSessionId(&sid)) return error.InvalidSessionId;
            break :blk sid;
        } else try generateSessionId(io);

        var state_dir = try openOrCreateStateRoot(io, self.state_root, true);
        defer state_dir.close(io);

        var sessions_dir = try ensurePrivateDir(io, state_dir, SESSIONS_SUBDIR);
        defer sessions_dir.close(io);

        // Create private `<id>` directory (0700), failing on collision.
        sessions_dir.createDir(io, &session_id, DIR_PERMISSIONS) catch |err| switch (err) {
            error.PathAlreadyExists => return error.SessionAlreadyExists,
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };

        var session_dir = try openConfinedDir(io, sessions_dir, &session_id);
        errdefer session_dir.close(io);

        // Make the new session directory entry durable in `sessions/`.
        fsyncDir(io, sessions_dir) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.UnsupportedPlatform => return error.UnsupportedPlatform,
            else => return error.IoError,
        };

        // First creation of `owner.lock` uses `.exclusive = true` + `0600` + `statx` verification.
        const lock_cf = try createConfinedFile(io, session_dir, OWNER_LOCK_NAME);
        errdefer lock_cf.file.close(io);

        const locked = lock_cf.file.tryLock(io, .exclusive) catch |err| switch (err) {
            error.FileLocksUnsupported => return error.LockUnsupported,
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };
        if (!locked) return error.SessionBusy;

        lock_cf.file.sync(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };

        // First creation of `events.jsonl` uses `.exclusive = true` + `0600` + `statx` verification.
        const events_cf = try createConfinedFile(io, session_dir, EVENTS_JSONL_NAME);
        errdefer events_cf.file.close(io);

        events_cf.file.sync(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };

        const dir_path = try std.fs.path.join(gpa, &.{ self.state_root, SESSIONS_SUBDIR, &session_id });
        errdefer gpa.free(dir_path);

        const now_buf = nowRfc3339(io);

        var record_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer record_arena.deinit();

        const record = try cloneRecord(record_arena.allocator(), .{
            .version = SESSION_RECORD_VERSION,
            .id = &session_id,
            .lifecycle = .open,
            .state = .idle,
            .turn_count = 0,
            .last_turn_id = null,
            .provider = params.provider,
            .transport = params.transport,
            .model = params.model,
            .effort = params.effort,
            .access = params.access,
            .workdir = params.workdir,
            .codex_home = params.codex_home,
            .native_id = null,
            .rollout_relpath = null,
            .release_confirmed = false,
            .close_warning = null,
            .usage = null,
            .created_at = &now_buf,
            .updated_at = &now_buf,
            .active_turn = null,
            .last_outcome = null,
        });

        const encoded = try encodeSessionRecord(gpa, record);
        defer gpa.free(encoded);

        writeFileAtomic(io, session_dir, SESSION_JSON_NAME, encoded, .{
            .permissions = FILE_PERMISSIONS,
            .replace = true,
        }) catch |err| return mapAtomicToStore(err);

        return .{
            .gpa = gpa,
            .session_id = session_id,
            .dir_path = dir_path,
            .session_dir = session_dir,
            .lock_file = lock_cf.file,
            .events_file = events_cf.file,
            .events_offset = 0,
            .record_arena = record_arena,
            .record = record,
            .recovered_from_crash = false,
            .truncated_torn_tail = false,
            .cleaned_stale_temps = 0,
            .faults = null,
        };
    }

    /// Opens an existing session under exclusive `owner.lock` with full confinement,
    /// stale 16-hex temp cleanup, torn `events.jsonl` tail truncation, and conservative
    /// crash recovery (`running` -> `uncertain`).
    pub fn openSession(
        self: *const Store,
        io: std.Io,
        gpa: std.mem.Allocator,
        id_str: []const u8,
        mode: OpenMode,
    ) StoreError!SessionHandle {
        if (!is_linux) return error.UnsupportedPlatform;

        // Validate SessionId BEFORE touching the filesystem.
        const session_id = types.parseSessionId(id_str) orelse return error.InvalidSessionId;

        var state_dir = try openOrCreateStateRoot(io, self.state_root, false);
        defer state_dir.close(io);

        var sessions_dir = try openConfinedDir(io, state_dir, SESSIONS_SUBDIR);
        defer sessions_dir.close(io);

        var handle: SessionHandle = open_blk: {
            var session_dir = try openConfinedDir(io, sessions_dir, &session_id);
            errdefer session_dir.close(io);

            // Open existing `owner.lock` confined (`O_NOFOLLOW` + `statx` UID/nlink==1/0600) and lock exclusively.
            const lock_cf = openConfinedFile(io, session_dir, OWNER_LOCK_NAME, .read_write) catch |err| switch (err) {
                error.FileNotFound => {
                    // Distinguish missing session vs missing lock in an existing session.
                    _ = statxPathNoFollow(session_dir, SESSION_JSON_NAME) catch return error.SessionNotFound;
                    return error.CorruptSession;
                },
                else => |e| return e,
            };
            errdefer lock_cf.file.close(io);

            const locked = lock_cf.file.tryLock(io, .exclusive) catch |err| switch (err) {
                error.FileLocksUnsupported => return error.LockUnsupported,
                error.Canceled => return error.Canceled,
                else => return error.IoError,
            };
            if (!locked) return error.SessionBusy;

            // Under exclusive lock: clean up stale 16-hex `createFileAtomic` temp files.
            const cleaned_temps = try cleanupStaleAtomicTemps(io, session_dir);

            // Open and verify `session.json` confined.
            const session_cf = openConfinedFile(io, session_dir, SESSION_JSON_NAME, .read_only) catch |err| switch (err) {
                error.FileNotFound => return error.SessionNotFound,
                else => |e| return e,
            };
            const raw_json = blk: {
                defer session_cf.file.close(io);
                if (session_cf.stat.size > MAX_SESSION_JSON_BYTES) return error.CorruptSession;
                var r = session_cf.file.reader(io, &.{});
                break :blk r.interface.allocRemaining(gpa, .limited(MAX_SESSION_JSON_BYTES)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => return error.CorruptSession,
                    error.ReadFailed => return switch (r.err orelse error.InputOutput) {
                        error.Canceled => error.Canceled,
                        else => error.IoError,
                    },
                };
            };
            defer gpa.free(raw_json);

            var record_arena = std.heap.ArenaAllocator.init(gpa);
            errdefer record_arena.deinit();

            const record = blk: {
                var ws = SessionRecordCodec.Workspace.init(gpa);
                defer ws.deinit();
                const decoded = SessionRecordCodec.decodeWithWorkspace(
                    record_arena.allocator(),
                    &ws,
                    raw_json,
                    null,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.CorruptSession,
                };
                if (decoded.version != SESSION_RECORD_VERSION) return error.CorruptSession;
                if (!std.mem.eql(u8, decoded.id, &session_id)) return error.CorruptSession;
                if (decoded.rollout_relpath) |rp| {
                    if (!isSafeRelPath(rp)) return error.UnsafePath;
                }
                break :blk decoded;
            };

            // Open existing `events.jsonl` confined (createSession always creates it before session.json).
            const events_cf = openConfinedFile(io, session_dir, EVENTS_JSONL_NAME, .read_write) catch |err| switch (err) {
                error.FileNotFound => return error.CorruptSession,
                else => |e| return e,
            };
            errdefer events_cf.file.close(io);

            // Truncate any torn trailing partial line in `events.jsonl` cleanly under exclusive lock.
            const tail = try recoverEventsTail(io, events_cf.file, events_cf.stat.size);

            const dir_path = try std.fs.path.join(gpa, &.{ self.state_root, SESSIONS_SUBDIR, &session_id });
            errdefer gpa.free(dir_path);

            break :open_blk .{
                .gpa = gpa,
                .session_id = session_id,
                .dir_path = dir_path,
                .session_dir = session_dir,
                .lock_file = lock_cf.file,
                .events_file = events_cf.file,
                .events_offset = tail.offset,
                .record_arena = record_arena,
                .record = record,
                .recovered_from_crash = false,
                .truncated_torn_tail = tail.truncated,
                .cleaned_stale_temps = cleaned_temps,
                .faults = null,
            };
        };
        errdefer handle.deinit(io);

        // Conservative crash recovery: `state == .running` with a free exclusive lock
        // means the prior owner crashed mid-turn -> transition durably to `.uncertain`.
        if (handle.record.state == .running) {
            try handle.recoverCrashedRunning(io);
            handle.recovered_from_crash = true;
        }

        switch (mode) {
            .resume_turn => {
                if (handle.record.lifecycle != .open) return error.SessionClosed;
                if (handle.record.state != .idle) return error.SessionUncertain;
            },
            .close, .inspect => {},
        }

        return handle;
    }

    pub fn openForResume(
        self: *const Store,
        io: std.Io,
        gpa: std.mem.Allocator,
        id_str: []const u8,
    ) StoreError!SessionHandle {
        return self.openSession(io, gpa, id_str, .resume_turn);
    }

    pub fn openForClose(
        self: *const Store,
        io: std.Io,
        gpa: std.mem.Allocator,
        id_str: []const u8,
    ) StoreError!SessionHandle {
        return self.openSession(io, gpa, id_str, .close);
    }
};

/// Exclusive, locked handle to a single private session directory `<state_root>/sessions/<id>/`.
/// Owns all open file descriptors and the `SessionRecord` arena (`record_arena`).
/// Never stores self-referential allocator pointers, so moving by value is safe.
pub const SessionHandle = struct {
    gpa: std.mem.Allocator,
    session_id: SessionId,
    dir_path: []u8,
    session_dir: std.Io.Dir,
    lock_file: std.Io.File,
    events_file: std.Io.File,
    events_offset: u64,
    record_arena: std.heap.ArenaAllocator,
    record: SessionRecord,
    recovered_from_crash: bool,
    truncated_torn_tail: bool,
    cleaned_stale_temps: usize,
    faults: ?*FaultHooks = null,

    pub fn deinit(self: *SessionHandle, io: std.Io) void {
        self.events_file.close(io);
        // Closing `lock_file` releases the OS advisory `flock` lock without unlinking `owner.lock`.
        self.lock_file.close(io);
        self.session_dir.close(io);
        self.gpa.free(self.dir_path);
        self.record_arena.deinit();
        self.* = undefined;
    }

    pub fn idSlice(self: *const SessionHandle) []const u8 {
        return &self.session_id;
    }

    pub fn sessionDir(self: *const SessionHandle) std.Io.Dir {
        return self.session_dir;
    }

    pub fn sessionDirPath(self: *const SessionHandle) []const u8 {
        return self.dir_path;
    }

    pub fn setFaultHooks(self: *SessionHandle, hooks: ?*FaultHooks) void {
        self.faults = hooks;
    }

    /// Checkpoint-before-dispatch (`idle -> running`):
    /// Syncs `events.jsonl` and atomically persists + fsyncs `session.json` with
    /// `state = .running` and `active_turn` BEFORE launching the provider process.
    pub fn beginTurn(
        self: *SessionHandle,
        io: std.Io,
        explicit_request_id: ?[]const u8,
    ) StoreError!ActiveTurn {
        if (self.record.lifecycle != .open) return error.SessionClosed;
        if (self.record.state == .uncertain) return error.SessionUncertain;
        if (self.record.state == .running) return error.TurnAlreadyRunning;

        var generated_req: RequestId = undefined;
        const req_id: []const u8 = if (explicit_request_id) |r| blk: {
            if (r.len == 0) return error.CorruptSession;
            break :blk r;
        } else blk: {
            generated_req = try generateRequestId(io);
            break :blk &generated_req;
        };

        const now_buf = nowRfc3339(io);
        const next_turn = self.record.turn_count + 1;

        var next_record = self.record;
        next_record.state = .running;
        next_record.turn_count = next_turn;
        next_record.last_turn_id = req_id;
        next_record.updated_at = &now_buf;
        next_record.active_turn = .{
            .turn = next_turn,
            .request_id = req_id,
            .started_at = &now_buf,
            .accepted = false,
        };

        try self.syncEvents(io);
        try self.persistRecordStrict(io, next_record);
        return self.record.active_turn.?;
    }

    /// Persists captured provider native identity (`thread.started`) and optional cached
    /// `rollout_relpath` durably to `session.json` BEFORE forwarding to observers.
    pub fn recordNativeIdentity(
        self: *SessionHandle,
        io: std.Io,
        native_id: []const u8,
        rollout_relpath: ?[]const u8,
    ) StoreError!void {
        if (native_id.len == 0) return error.CorruptSession;
        if (rollout_relpath) |rp| {
            if (!isSafeRelPath(rp)) return error.UnsafePath;
        }

        const now_buf = nowRfc3339(io);
        var next_record = self.record;
        next_record.native_id = native_id;
        if (rollout_relpath) |rp| {
            next_record.rollout_relpath = rp;
        }
        next_record.updated_at = &now_buf;

        try self.syncEvents(io);
        try self.persistRecordStrict(io, next_record);
    }

    /// Marks the currently active turn as accepted (`turn.started`) in `session.json`.
    pub fn markTurnAccepted(self: *SessionHandle, io: std.Io) StoreError!void {
        if (self.record.state != .running) return error.TurnNotRunning;
        var active = self.record.active_turn orelse return error.TurnNotRunning;
        if (active.accepted) return;

        const now_buf = nowRfc3339(io);
        active.accepted = true;

        var next_record = self.record;
        next_record.active_turn = active;
        next_record.updated_at = &now_buf;
        try self.persistRecordStrict(io, next_record);
    }

    /// Updates cached relative rollout path (`rollout_relpath`) durably in `session.json`.
    pub fn updateRolloutRelpath(
        self: *SessionHandle,
        io: std.Io,
        rollout_relpath: []const u8,
    ) StoreError!void {
        if (!isSafeRelPath(rollout_relpath)) return error.UnsafePath;

        const now_buf = nowRfc3339(io);
        var next_record = self.record;
        next_record.rollout_relpath = rollout_relpath;
        next_record.updated_at = &now_buf;
        try self.persistRecordStrict(io, next_record);
    }

    /// Appends one typed `types.Event` to `events.jsonl` via linear positional write under lock.
    pub fn appendEvent(self: *SessionHandle, io: std.Io, event: types.Event) StoreError!void {
        var out = std.Io.Writer.Allocating.init(self.gpa);
        defer out.deinit();

        EventCodec.encode(&out.writer, event) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return error.InvalidEventLine,
        };
        const line = out.written();
        try self.appendEventLine(io, line);
    }

    /// Appends one single-line JSON record (without trailing `\n`) to `events.jsonl`
    /// using positional writes (`writePositionalAll`) at `self.events_offset`.
    pub fn appendEventLine(self: *SessionHandle, io: std.Io, json_line: []const u8) StoreError!void {
        if (json_line.len > MAX_EVENT_LINE_BYTES) return error.EventTooLarge;
        if (std.mem.indexOfAny(u8, json_line, "\r\n") != null) return error.InvalidEventLine;

        const base_offset = self.events_offset;
        self.events_file.writePositionalAll(io, json_line, base_offset) catch |err| {
            // Rewind any partial write so the file length stays aligned to complete lines.
            self.events_file.setLength(io, base_offset) catch {};
            return switch (err) {
                error.Canceled => error.Canceled,
                else => error.IoError,
            };
        };
        self.events_file.writePositionalAll(io, "\n", base_offset + json_line.len) catch |err| {
            self.events_file.setLength(io, base_offset) catch {};
            return switch (err) {
                error.Canceled => error.Canceled,
                else => error.IoError,
            };
        };
        self.events_offset = base_offset + json_line.len + 1;
    }

    /// Calls `fsync` on `events.jsonl` (milestones: checkpoint, identity capture, outcome settlement).
    pub fn syncEvents(self: *SessionHandle, io: std.Io) StoreError!void {
        if (self.faults) |f| {
            if (f.fail_events_sync) return error.IoError;
        }
        self.events_file.sync(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };
    }

    /// Reads the current full contents of `events.jsonl` (caller owns returned slice).
    pub fn readEventsRaw(self: *const SessionHandle, io: std.Io, gpa: std.mem.Allocator) StoreError![]u8 {
        const len: usize = std.math.cast(usize, self.events_offset) orelse return error.OutOfMemory;
        const buf = try gpa.alloc(u8, len);
        errdefer gpa.free(buf);
        if (len == 0) return buf;
        const n = self.events_file.readPositionalAll(io, buf, 0) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };
        if (n == len) return buf;
        const shrunk = try gpa.realloc(buf, n);
        return shrunk;
    }

    /// Final turn settlement (`running -> idle` or `running -> uncertain`) under cancel protection
    /// with P0 failed-final-checkpoint safety (§3.4):
    ///
    /// - Failure BEFORE `af.replace` runs (events sync / write / flush / `file.sync` / `replace` error):
    ///   `session.json` on disk still holds `state = .running` (which recovers conservatively to `.uncertain`).
    ///   Marks in-memory state `.uncertain` and returns `.degraded_to_uncertain`.
    /// - Failure AFTER `af.replace(.idle)` succeeded (only `fsyncDir` failed):
    ///   Attempts ONE fallback atomic write recording `state = .uncertain`.
    ///   If that fallback succeeds, returns `.degraded_to_uncertain`.
    ///   If that fallback ALSO fails, returns `error.CheckpointFailed` so the harness NEVER
    ///   silently returns `.uncertain` while leaving a resumable `.idle` record on disk.
    pub fn settleTurn(
        self: *SessionHandle,
        io: std.Io,
        params: SettleTurnParams,
    ) StoreError!SettleResult {
        if (self.record.state != .running) return error.TurnNotRunning;
        if (params.target_state == .running) return error.TurnAlreadyRunning;
        if (params.rollout_relpath) |rp| {
            if (!isSafeRelPath(rp)) return error.UnsafePath;
        }

        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);

        const active = self.record.active_turn orelse ActiveTurn{
            .turn = self.record.turn_count,
            .request_id = self.record.last_turn_id orelse "unknown",
            .started_at = self.record.updated_at,
            .accepted = false,
        };
        const now_buf = nowRfc3339(io);

        // Step 1: sync events.jsonl before touching session.json.
        self.syncEvents(io) catch {
            // Disk still holds `state = .running` (conservative).
            self.record.state = .uncertain;
            self.record.active_turn = null;
            return .{ .degraded_to_uncertain = .{ .reason = EVENTS_SYNC_FAILED_REASON } };
        };

        // Step 2: build candidate record in a fresh arena (strong exception safety).
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        var next_arena_owned = true;
        defer if (next_arena_owned) next_arena.deinit();

        const merged_usage = try mergeUsage(next_arena.allocator(), self.record.usage, params.usage);
        const bounded_reason: ?[]const u8 = if (params.reason) |r|
            try sanitizeBoundUtf8(next_arena.allocator(), r, MAX_CHECKPOINT_REASON_BYTES)
        else
            null;

        var candidate_src = self.record;
        if (params.target_lifecycle) |lc| candidate_src.lifecycle = lc;
        if (params.release_confirmed) |rc| candidate_src.release_confirmed = rc;
        candidate_src.state = params.target_state;
        candidate_src.active_turn = null;
        candidate_src.updated_at = &now_buf;
        if (params.native_id) |nid| candidate_src.native_id = nid;
        if (params.rollout_relpath) |rp| candidate_src.rollout_relpath = rp;
        candidate_src.usage = merged_usage;
        candidate_src.last_outcome = .{
            .turn = active.turn,
            .request_id = active.request_id,
            .kind = params.outcome_kind,
            .accepted = params.accepted or active.accepted,
            .reason = bounded_reason,
            .finished_at = &now_buf,
            .usage = params.usage,
        };

        const cloned_record = try cloneRecord(next_arena.allocator(), candidate_src);
        const encoded = encodeSessionRecord(self.gpa, cloned_record) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // Non-OOM encode failure must never leave `session.json` stuck in `.running`.
                return self.settleEncodeFallbackUncertain(io, active, &now_buf, params);
            },
        };
        defer self.gpa.free(encoded);

        var published = false;
        if (writeFileAtomicTracked(
            io,
            self.session_dir,
            SESSION_JSON_NAME,
            encoded,
            .{ .permissions = FILE_PERMISSIONS, .replace = true },
            &published,
            self.faults,
        )) {
            self.record_arena.deinit();
            self.record_arena = next_arena;
            next_arena_owned = false;
            self.record = cloned_record;
            return .{ .persisted = params.target_state };
        } else |_| {
            if (!published) {
                // Failed before `af.replace` ran: disk still has `state = .running`
                // (recovers conservatively to `.uncertain` on next open).
                self.record.state = .uncertain;
                self.record.active_turn = null;
                return .{ .degraded_to_uncertain = .{ .reason = CHECKPOINT_WRITE_FAILED_REASON } };
            }

            if (params.target_state != .idle) {
                // `af.replace` already published `.uncertain` (non-resumable); disk cannot be `.idle`.
                self.record.state = .uncertain;
                self.record.active_turn = null;
                return .{ .degraded_to_uncertain = .{ .reason = CHECKPOINT_DIR_SYNC_FAILED_REASON } };
            }

            // CRITICAL P0 PATH: `af.replace(.idle)` succeeded and `fsyncDir` failed.
            // Attempt ONE fallback atomic write recording `state = .uncertain`.
            var fb_arena = std.heap.ArenaAllocator.init(self.gpa);
            var fb_arena_owned = true;
            defer if (fb_arena_owned) fb_arena.deinit();

            var fb_src = self.record;
            fb_src.state = .uncertain;
            fb_src.active_turn = null;
            fb_src.updated_at = &now_buf;
            if (params.native_id) |nid| fb_src.native_id = nid;
            if (params.rollout_relpath) |rp| fb_src.rollout_relpath = rp;
            fb_src.last_outcome = .{
                .turn = active.turn,
                .request_id = active.request_id,
                .kind = .uncertain,
                .accepted = params.accepted or active.accepted,
                .reason = CHECKPOINT_DIR_SYNC_FAILED_REASON,
                .finished_at = &now_buf,
                .usage = params.usage,
            };

            const fb_record = try cloneRecord(fb_arena.allocator(), fb_src);
            const fb_encoded = try encodeSessionRecord(self.gpa, fb_record);
            defer self.gpa.free(fb_encoded);

            var fb_published = false;
            if (writeFileAtomicTracked(
                io,
                self.session_dir,
                SESSION_JSON_NAME,
                fb_encoded,
                .{ .permissions = FILE_PERMISSIONS, .replace = true },
                &fb_published,
                self.faults,
            )) {
                self.record_arena.deinit();
                self.record_arena = fb_arena;
                fb_arena_owned = false;
                self.record = fb_record;
                return .{ .degraded_to_uncertain = .{ .reason = CHECKPOINT_DIR_SYNC_FAILED_REASON } };
            } else |_| {
                self.record.state = .uncertain;
                self.record.active_turn = null;
                return error.CheckpointFailed;
            }
        }
    }

    fn settleEncodeFallbackUncertain(
        self: *SessionHandle,
        io: std.Io,
        active: ActiveTurn,
        now_buf: *const [20]u8,
        params: SettleTurnParams,
    ) StoreError!SettleResult {
        var fb_arena = std.heap.ArenaAllocator.init(self.gpa);
        var fb_arena_owned = true;
        defer if (fb_arena_owned) fb_arena.deinit();

        var fb_src = self.record;
        fb_src.state = .uncertain;
        fb_src.active_turn = null;
        fb_src.updated_at = now_buf;
        if (params.native_id) |nid| fb_src.native_id = nid;
        if (params.rollout_relpath) |rp| fb_src.rollout_relpath = rp;
        fb_src.last_outcome = .{
            .turn = active.turn,
            .request_id = active.request_id,
            .kind = .uncertain,
            .accepted = params.accepted or active.accepted,
            .reason = CHECKPOINT_ENCODE_FAILED_REASON,
            .finished_at = now_buf,
            .usage = null,
        };

        const fb_record = try cloneRecord(fb_arena.allocator(), fb_src);
        const fb_encoded = encodeSessionRecord(self.gpa, fb_record) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.record.state = .uncertain;
                self.record.active_turn = null;
                return .{ .degraded_to_uncertain = .{ .reason = CHECKPOINT_ENCODE_FAILED_REASON } };
            },
        };
        defer self.gpa.free(fb_encoded);

        var fb_published = false;
        if (writeFileAtomicTracked(
            io,
            self.session_dir,
            SESSION_JSON_NAME,
            fb_encoded,
            .{ .permissions = FILE_PERMISSIONS, .replace = true },
            &fb_published,
            self.faults,
        )) {
            self.record_arena.deinit();
            self.record_arena = fb_arena;
            fb_arena_owned = false;
            self.record = fb_record;
            return .{ .degraded_to_uncertain = .{ .reason = CHECKPOINT_ENCODE_FAILED_REASON } };
        } else |_| {
            self.record.state = .uncertain;
            self.record.active_turn = null;
            return .{ .degraded_to_uncertain = .{ .reason = CHECKPOINT_ENCODE_FAILED_REASON } };
        }
    }

    /// Transitions lifecycle to `.closing` durably on disk BEFORE running provider release.
    /// Idempotent when already `.closing` (retryable after interrupted close).
    /// Never deletes the session directory or unlinks `owner.lock`.
    pub fn beginClose(self: *SessionHandle, io: std.Io) StoreError!void {
        if (self.record.lifecycle == .closing) return;

        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);

        const now_buf = nowRfc3339(io);
        var next_record = self.record;
        next_record.lifecycle = .closing;
        next_record.updated_at = &now_buf;
        try self.persistRecordStrict(io, next_record);
    }

    /// Completes close by persisting `lifecycle = .closed`, `release_confirmed`, and optional `warning`.
    /// Never deletes the session directory or unlinks `owner.lock`.
    pub fn finishClose(
        self: *SessionHandle,
        io: std.Io,
        release_confirmed: bool,
        warning: ?[]const u8,
    ) StoreError!void {
        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);

        // Sanitize & duplicate `warning` before replacing `self.record_arena` so a caller
        // warning borrowing from `self.record` (e.g., `native_id`) or containing invalid/oversized
        // UTF-8 is always safe.
        var owned_warning: ?[]u8 = null;
        defer if (owned_warning) |w| self.gpa.free(w);
        if (warning) |w| {
            owned_warning = try sanitizeBoundUtf8(self.gpa, w, MAX_CHECKPOINT_REASON_BYTES);
        }

        const now_buf = nowRfc3339(io);
        var next_record = self.record;
        next_record.lifecycle = .closed;
        next_record.release_confirmed = release_confirmed;
        next_record.close_warning = owned_warning;
        next_record.updated_at = &now_buf;
        try self.persistRecordStrict(io, next_record);
    }

    /// Orchestrates non-destructive close (`open` -> `closing` -> optional provider release -> `closed`):
    /// - If already `closed` and `release_confirmed == true`: skips release and returns `already_closed = true`.
    /// - If `native_id == null`: skips `release_cb` and persists `closed`, `release_confirmed = true`.
    /// - If `closing` or (`closed` with `!release_confirmed`): retries provider release cleanly.
    /// - NEVER deletes the session directory or unlinks `owner.lock`.
    pub fn closeWithRelease(
        self: *SessionHandle,
        io: std.Io,
        gpa: std.mem.Allocator,
        release_cb: ?ReleaseCallback,
    ) StoreError!types.CloseReport {
        var report_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer report_arena.deinit();

        if (self.record.lifecycle == .closed and self.record.release_confirmed) {
            return .{
                .arena = report_arena,
                .session_id = self.session_id,
                .already_closed = true,
                .release_confirmed = true,
                .warning = null,
            };
        }

        try self.beginClose(io);

        const outcome: ReleaseOutcome = if (self.record.native_id) |nid| blk: {
            if (release_cb) |cb| {
                break :blk cb.release(cb.context, nid);
            } else {
                break :blk .{
                    .release_confirmed = false,
                    .warning = "no provider release handler configured",
                };
            }
        } else .{
            // No native session was ever created: skip provider archive and confirm release.
            .release_confirmed = true,
            .warning = null,
        };

        // Duplicate any callback warning BEFORE `finishClose()` destroys `self.record_arena`,
        // because the callback may return a slice borrowing `native_id` from the old record arena.
        const duped_warning: ?[]const u8 = if (outcome.warning) |w|
            try sanitizeBoundUtf8(report_arena.allocator(), w, MAX_CHECKPOINT_REASON_BYTES)
        else
            null;

        try self.finishClose(io, outcome.release_confirmed, duped_warning);

        return .{
            .arena = report_arena,
            .session_id = self.session_id,
            .already_closed = false,
            .release_confirmed = outcome.release_confirmed,
            .warning = duped_warning,
        };
    }

    fn recoverCrashedRunning(self: *SessionHandle, io: std.Io) StoreError!void {
        const now_buf = nowRfc3339(io);
        const active = self.record.active_turn orelse ActiveTurn{
            .turn = self.record.turn_count,
            .request_id = self.record.last_turn_id orelse "unknown",
            .started_at = self.record.updated_at,
            .accepted = false,
        };

        var next_record = self.record;
        next_record.state = .uncertain;
        next_record.active_turn = null;
        next_record.updated_at = &now_buf;
        next_record.last_outcome = .{
            .turn = active.turn,
            .request_id = active.request_id,
            .kind = .uncertain,
            .accepted = active.accepted,
            .reason = CRASHED_OWNER_REASON,
            .finished_at = &now_buf,
            .usage = null,
        };

        try self.persistRecordStrict(io, next_record);
    }

    fn persistRecordStrict(self: *SessionHandle, io: std.Io, src: SessionRecord) StoreError!void {
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next_arena.deinit();

        const cloned = try cloneRecord(next_arena.allocator(), src);
        const encoded = try encodeSessionRecord(self.gpa, cloned);
        defer self.gpa.free(encoded);

        var published = false;
        writeFileAtomicTracked(
            io,
            self.session_dir,
            SESSION_JSON_NAME,
            encoded,
            .{ .permissions = FILE_PERMISSIONS, .replace = true },
            &published,
            self.faults,
        ) catch |err| return mapAtomicToStore(err);

        self.record_arena.deinit();
        self.record_arena = next_arena;
        self.record = cloned;
    }
};

fn openOrCreateStateRoot(
    io: std.Io,
    state_root_path: []const u8,
    create_if_missing: bool,
) StoreError!std.Io.Dir {
    const cwd = std.Io.Dir.cwd();
    return cwd.openDir(io, state_root_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            if (!create_if_missing) return error.SessionNotFound;
            // Creates missing path components with `0700` without `chmod`ing existing parents.
            _ = cwd.createDirPathStatus(io, state_root_path, DIR_PERMISSIONS) catch |cerr| switch (cerr) {
                error.Canceled => return error.Canceled,
                else => return error.IoError,
            };
            return cwd.openDir(io, state_root_path, .{ .iterate = true }) catch |oerr| switch (oerr) {
                error.Canceled => return error.Canceled,
                else => return error.IoError,
            };
        },
        error.NotDir => return error.UnsafePath,
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
}

/// Cleans up stale 16-lowercase-hex `createFileAtomic` temp files inside `session_dir`
/// while holding the exclusive `owner.lock`. Never unlinks symlinks or directories.
fn cleanupStaleAtomicTemps(io: std.Io, session_dir: std.Io.Dir) StoreError!usize {
    if (!is_linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;

    var total_removed: usize = 0;
    while (true) {
        var batch: [32][16]u8 = undefined;
        var batch_len: usize = 0;

        var it = session_dir.iterate();
        while (it.next(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        }) |entry| {
            if (!isAtomicTempName(entry.name)) continue;
            const st = statxPathNoFollow(session_dir, entry.name) catch continue;
            // Only unlink regular files owned by us; ignore symlinks/directories.
            if ((st.mode & linux.S.IFMT) != linux.S.IFREG) continue;
            if (st.uid != linux.geteuid()) continue;

            if (batch_len < batch.len) {
                @memcpy(&batch[batch_len], entry.name);
                batch_len += 1;
            }
        }

        if (batch_len == 0) break;

        var removed_this_pass: usize = 0;
        for (batch[0..batch_len]) |*name| {
            session_dir.deleteFile(io, name) catch continue;
            removed_this_pass += 1;
        }
        total_removed += removed_this_pass;
        if (removed_this_pass == 0 or batch_len < batch.len) break;
    }

    if (total_removed > 0) {
        fsyncDir(io, session_dir) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.UnsupportedPlatform => return error.UnsupportedPlatform,
            else => return error.IoError,
        };
    }

    return total_removed;
}

const TailRecovery = struct {
    offset: u64,
    truncated: bool,
};

/// Inspects `events.jsonl` under exclusive lock. If `size > 0` and the final byte is not `'\n'`,
/// scans backward in 4 KiB chunks to the last `'\n'` (or `0`), truncates via `setLength`,
/// and `fsync`s the file so future appends never fuse with a torn crash tail.
fn recoverEventsTail(io: std.Io, file: std.Io.File, size: u64) StoreError!TailRecovery {
    if (size == 0) return .{ .offset = 0, .truncated = false };

    var last_byte: [1]u8 = undefined;
    const got = file.readPositionalAll(io, &last_byte, size - 1) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    if (got == 1 and last_byte[0] == '\n') {
        return .{ .offset = size, .truncated = false };
    }

    var buf: [4096]u8 = undefined;
    var cursor: u64 = size;
    var clean_len: u64 = 0;

    while (cursor > 0) {
        const chunk_len: usize = @intCast(@min(cursor, @as(u64, buf.len)));
        const chunk_start = cursor - chunk_len;
        const n = file.readPositionalAll(io, buf[0..chunk_len], chunk_start) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };
        if (std.mem.lastIndexOfScalar(u8, buf[0..n], '\n')) |rel_idx| {
            clean_len = chunk_start + rel_idx + 1;
            break;
        }
        cursor = chunk_start;
    }

    file.setLength(io, clean_len) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    file.sync(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    return .{ .offset = clean_len, .truncated = true };
}

fn encodeSessionRecord(gpa: std.mem.Allocator, record: SessionRecord) StoreError![]u8 {
    var out = std.Io.Writer.Allocating.init(gpa);
    errdefer out.deinit();

    SessionRecordCodec.encode(&out.writer, record) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return error.CorruptSession,
    };
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    if (out.written().len > MAX_SESSION_JSON_BYTES) return error.CorruptSession;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// Lossy-UTF-8-sanitizes `bytes` and bounds the result to at most `max_bytes`
/// on a valid UTF-8 codepoint boundary.
pub fn sanitizeBoundUtf8(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    max_bytes: usize,
) error{OutOfMemory}![]u8 {
    if (max_bytes == 0) return try alloc.alloc(u8, 0);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const ellipsis = "...";
    var truncated = false;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        var piece: []const u8 = undefined;
        if (b < 0x80) {
            piece = bytes[i .. i + 1];
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (seq_len > 0 and i + seq_len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                piece = bytes[i .. i + seq_len];
                i += seq_len;
            } else {
                piece = "\u{FFFD}";
                i += 1;
            }
        }
        if (out.items.len + piece.len > max_bytes) {
            truncated = true;
            break;
        }
        try out.appendSlice(alloc, piece);
    }

    if (truncated and max_bytes >= ellipsis.len) {
        while (out.items.len + ellipsis.len > max_bytes) {
            var cut = out.items.len - 1;
            while (cut > 0 and (out.items[cut] & 0xC0) == 0x80) {
                cut -= 1;
            }
            out.items.len = cut;
        }
        try out.appendSlice(alloc, ellipsis);
    }

    return try out.toOwnedSlice(alloc);
}

fn mapAtomicToStore(err: AtomicWriteError) StoreError {
    return switch (err) {
        error.UnsupportedPlatform => error.UnsupportedPlatform,
        error.Canceled => error.Canceled,
        error.SymLinkLoop => error.UnsafePath,
        else => error.IoError,
    };
}

fn cloneOptSlice(alloc: std.mem.Allocator, opt: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    if (opt) |s| return try alloc.dupe(u8, s);
    return null;
}

fn cloneUsage(alloc: std.mem.Allocator, opt: ?types.Usage) error{OutOfMemory}!?types.Usage {
    const u = opt orelse return null;
    const entries = try alloc.alloc(codec.Map(types.ModelUsage).Entry, u.models.entries.len);
    for (u.models.entries, 0..) |e, i| {
        entries[i] = .{
            .key = try alloc.dupe(u8, e.key),
            .value = e.value,
        };
    }
    return .{ .models = .{ .entries = entries } };
}

fn mergeUsage(
    alloc: std.mem.Allocator,
    existing_opt: ?types.Usage,
    delta_opt: ?types.Usage,
) StoreError!?types.Usage {
    if (delta_opt == null) return try cloneUsage(alloc, existing_opt);
    if (existing_opt == null) return try cloneUsage(alloc, delta_opt);

    const existing = existing_opt.?;
    const delta = delta_opt.?;
    const Entry = codec.Map(types.ModelUsage).Entry;
    const max_entries = codec.Map(types.ModelUsage).max_entries;

    var list: std.ArrayList(Entry) = .empty;
    defer list.deinit(alloc);

    for (existing.models.entries) |e| {
        try list.append(alloc, .{
            .key = try alloc.dupe(u8, e.key),
            .value = e.value,
        });
    }

    for (delta.models.entries) |de| {
        var found = false;
        for (list.items) |*cur| {
            if (cur.key.len == de.key.len and std.mem.eql(u8, cur.key, de.key)) {
                cur.value.tokens.input +|= de.value.tokens.input;
                cur.value.tokens.output +|= de.value.tokens.output;
                cur.value.tokens.reasoning +|= de.value.tokens.reasoning;
                cur.value.tokens.cache.read +|= de.value.tokens.cache.read;
                cur.value.tokens.cache.write +|= de.value.tokens.cache.write;
                if (de.value.cost_usd) |dc| {
                    cur.value.cost_usd = (cur.value.cost_usd orelse 0.0) + dc;
                }
                found = true;
                break;
            }
        }
        if (!found) {
            if (list.items.len >= max_entries) return error.CorruptSession;
            try list.append(alloc, .{
                .key = try alloc.dupe(u8, de.key),
                .value = de.value,
            });
        }
    }

    return .{ .models = .{ .entries = try list.toOwnedSlice(alloc) } };
}

fn cloneRecord(alloc: std.mem.Allocator, src: SessionRecord) error{OutOfMemory}!SessionRecord {
    const active: ?ActiveTurn = if (src.active_turn) |a| .{
        .turn = a.turn,
        .request_id = try alloc.dupe(u8, a.request_id),
        .started_at = try alloc.dupe(u8, a.started_at),
        .accepted = a.accepted,
    } else null;

    const outcome: ?LastOutcome = if (src.last_outcome) |o| .{
        .turn = o.turn,
        .request_id = try alloc.dupe(u8, o.request_id),
        .kind = o.kind,
        .accepted = o.accepted,
        .reason = try cloneOptSlice(alloc, o.reason),
        .finished_at = try alloc.dupe(u8, o.finished_at),
        .usage = try cloneUsage(alloc, o.usage),
    } else null;

    return .{
        .version = src.version,
        .id = try alloc.dupe(u8, src.id),
        .lifecycle = src.lifecycle,
        .state = src.state,
        .turn_count = src.turn_count,
        .last_turn_id = try cloneOptSlice(alloc, src.last_turn_id),
        .provider = src.provider,
        .transport = src.transport,
        .model = try alloc.dupe(u8, src.model),
        .effort = src.effort,
        .access = src.access,
        .workdir = try alloc.dupe(u8, src.workdir),
        .codex_home = try alloc.dupe(u8, src.codex_home),
        .native_id = try cloneOptSlice(alloc, src.native_id),
        .rollout_relpath = try cloneOptSlice(alloc, src.rollout_relpath),
        .release_confirmed = src.release_confirmed,
        .close_warning = try cloneOptSlice(alloc, src.close_warning),
        .usage = try cloneUsage(alloc, src.usage),
        .created_at = try alloc.dupe(u8, src.created_at),
        .updated_at = try alloc.dupe(u8, src.updated_at),
        .active_turn = active,
        .last_outcome = outcome,
    };
}
