//! Starting a seated turn in the background.
//!
//! The launcher starts the same command again as a child in its own process
//! group, with nothing of the caller's terminal, and waits only until the child
//! says whether the turn was admitted. The child says so by writing one
//! `Admission` to a file the launcher names in `admission_variable`.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;

pub const admission_variable = "AGENT_ADMISSION_FILE";

pub const State = enum {
    /// The provider was started on unread mail or a prompt.
    running,
    /// Seated, or nothing was unread. No model was called.
    idle,
    /// Another turn holds the session. Nothing was started.
    busy,
    failed,
};

/// What became of a launch. Printed as the receipt of `--detach`.
pub const Admission = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    peer: []const u8,
    session: ?[]const u8 = null,
    run: ?[]const u8 = null,
    state: State,
    detail: ?[]const u8 = null,
    /// The process that goes on in the background, where the caller may want to stop it.
    pid: ?i64 = null,
};

/// Written by the child. The file appears whole or not at all.
pub fn report(io: Io, path: []const u8, admission: Admission) !void {
    const dir_path = std.fs.path.dirname(path) orelse ".";
    const dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, std.fs.path.basename(path), .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    var buf: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buf);
    try Json(Admission).encode(&writer.interface, admission);
    try writer.interface.flush();
    try file.replace(io);
}

fn awaitExit(child: *std.process.Child, io: Io, exited: *std.atomic.Value(bool)) void {
    _ = child.wait(io) catch {};
    exited.store(true, .release);
}

/// Starts `argv` detached and returns what its child reported. The strings
/// belong to `arena`. `error.NoAdmission` means the child ended without a word.
/// A caller whose child is still running has to exit the process once it has
/// printed the receipt: the child's exit is watched from this frame.
pub fn launch(
    io: Io,
    arena: Allocator,
    gpa: Allocator,
    environ_map: *const std.process.Environ.Map,
    argv: []const []const u8,
    /// A private directory for the admission file. Created if missing.
    admissions_dir: []const u8,
) !Admission {
    const dir = try Io.Dir.cwd().createDirPathOpen(io, admissions_dir, .{ .permissions = .fromMode(0o700) });
    defer dir.close(io);
    var random: [12]u8 = undefined;
    io.random(&random);
    const name = try std.fmt.allocPrint(arena, "{s}.json", .{&std.fmt.bytesToHex(random, .lower)});
    const path = try std.fs.path.join(arena, &.{ admissions_dir, name });
    defer dir.deleteFile(io, name) catch {};

    var env = try environ_map.clone(gpa);
    defer env.deinit();
    try env.put(admission_variable, path);

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        // Its own group, so that a signal to the caller's group leaves it be.
        .pgid = 0,
    });
    var exited: std.atomic.Value(bool) = .init(false);
    var waiter: Io.Group = .init;
    try waiter.concurrent(io, awaitExit, .{ &child, io, &exited });
    // The child outlives the launcher, so an admitted turn is not waited for.
    defer if (exited.load(.acquire)) waiter.cancel(io);

    while (true) {
        const gone = exited.load(.acquire);
        if (dir.readFileAlloc(io, name, arena, .limited(64 * 1024))) |bytes| {
            return Json(Admission).decode(arena, bytes, null) catch error.NoAdmission;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        if (gone) return error.NoAdmission;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

pub fn writeReceipt(writer: *Io.Writer, json: bool, admission: Admission) !void {
    if (json) {
        try Json(Admission).encode(writer, admission);
        try writer.writeByte('\n');
    } else {
        try writer.print("peer: {s}\n", .{admission.peer});
        if (admission.session) |id| try writer.print("session: {s}\n", .{id});
        if (admission.run) |id| try writer.print("run: {s}\n", .{id});
        if (admission.pid) |pid| try writer.print("pid: {d}\n", .{pid});
        try writer.print("state: {t}\n", .{admission.state});
        if (admission.detail) |text| try writer.print("detail: {s}\n", .{text});
    }
    try writer.flush();
}
