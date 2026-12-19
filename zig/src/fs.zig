//! Shared filesystem durability helpers (`fsyncDir` + atomic file creation/replace).
//!
//! Used by both `store.zig` (`.replace = true`) and `config.zig` (`.replace = false`)
//! so `config.zig` never depends on `store.zig`.

const std = @import("std");
const builtin = @import("builtin");

pub const is_linux = builtin.os.tag == .linux;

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
    permissions: std.Io.File.Permissions = .fromMode(0o600),
    /// `true` uses `af.replace(io)` (overwrites target atomically).
    /// `false` uses `af.link(io)` (fails with `error.PathAlreadyExists` if target exists).
    replace: bool = true,
    /// Optional out-flag set to `true` immediately after `replace`/`link` succeeds.
    published: ?*bool = null,
    /// Optional fault-injection hooks for deterministic durability tests (leave default in production).
    fail_file_sync: bool = false,
    fail_replace: bool = false,
    fail_dir_sync: bool = false,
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

/// Synchronizes directory metadata to durable storage.
///
/// - On Linux, invokes `std.os.linux.fsync` directly (zero-libc). Callers MUST open
///   `dir` with `.iterate = true` so Linux does not open an `O_PATH` descriptor
///   (which fails `fsync` with `EBADF` -> `error.BadFileDescriptor`).
/// - On other POSIX platforms (including macOS), invokes POSIX `fsync(dir.handle)`.
/// - On WASI, invokes `fd_sync(dir.handle)`.
/// - On non-POSIX platforms without directory `fsync` (e.g. Windows), checks cancellation
///   and returns cleanly.
pub fn fsyncDir(io: std.Io, dir: std.Io.Dir) DirSyncError!void {
    if (comptime is_linux) {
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
    } else if (comptime (builtin.os.tag != .windows and builtin.os.tag != .wasi and @hasDecl(std.posix.system, "fsync"))) {
        while (true) {
            const rc = std.posix.system.fsync(dir.handle);
            switch (std.posix.errno(rc)) {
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
    } else if (comptime builtin.os.tag == .wasi) {
        while (true) {
            switch (std.os.wasi.fd_sync(dir.handle)) {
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
    } else {
        try io.checkCancel();
        return;
    }
}

/// Atomically writes `data` to `name` in `dir`:
/// `createFileAtomic` -> write + flush -> `file.sync` -> `replace`/`link` -> `fsyncDir`.
/// `dir` MUST be opened with `.iterate = true` (required for Linux `fsyncDir`).
pub fn writeFileAtomic(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    data: []const u8,
    options: AtomicWriteOptions,
) AtomicWriteError!void {
    if (options.published) |p| p.* = false;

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

    if (options.fail_file_sync) return error.InputOutput;
    af.file.sync(io) catch |err| return mapAtomicError(err);

    if (options.fail_replace) return error.InputOutput;
    if (options.replace) {
        af.replace(io) catch |err| return mapAtomicError(err);
    } else {
        af.link(io) catch |err| return mapAtomicError(err);
    }
    if (options.published) |p| p.* = true;

    if (options.fail_dir_sync) return error.InputOutput;
    try fsyncDir(io, dir);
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
