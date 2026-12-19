//! Wave 2B: private session store, flock, statx/O_NOFOLLOW, dir fsync, torn-tail,
//! stale atomic temp cleanup, crash recovery, P0 final-checkpoint safety, and close tests.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");
const store = agent.store;

fn tmpRootPath(tmp: *testing.TmpDir, gpa: std.mem.Allocator) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
}

fn readDiskRecord(
    io: std.Io,
    gpa: std.mem.Allocator,
    session_dir_path: []const u8,
) !struct { arena: std.heap.ArenaAllocator, record: store.SessionRecord } {
    var dir = try std.Io.Dir.cwd().openDir(io, session_dir_path, .{ .iterate = true });
    defer dir.close(io);

    const raw = try dir.readFileAlloc(io, store.SESSION_JSON_NAME, gpa, .limited(store.MAX_SESSION_JSON_BYTES));
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();

    var ws = store.SessionRecordCodec.Workspace.init(gpa);
    defer ws.deinit();

    const rec = try store.SessionRecordCodec.decodeWithWorkspace(arena.allocator(), &ws, raw, null);
    return .{ .arena = arena, .record = rec };
}

fn defaultCreateParams(workdir: []const u8, codex_home: []const u8) store.CreateSessionParams {
    return .{
        .provider = .codex,
        .transport = .@"codex-exec",
        .model = "gpt-6.2-sol",
        .effort = .high,
        .workdir = workdir,
        .continuation = .{
            .codex_exec = .{
                .codex_home = codex_home,
            },
        },
    };
}

test "store: declarations compile" {
    testing.refAllDecls(store);
}

test "store: CSPRNG session/request IDs and RFC 3339 timestamps" {
    const io = testing.io;

    const id1 = try store.generateSessionId(io);
    const id2 = try store.generateSessionId(io);
    try testing.expect(agent.types.isValidSessionId(&id1));
    try testing.expect(agent.types.isValidSessionId(&id2));
    try testing.expect(!std.mem.eql(u8, &id1, &id2));

    const req1 = try store.generateRequestId(io);
    const req2 = try store.generateRequestId(io);
    try testing.expect(std.mem.startsWith(u8, &req1, "req_"));
    for (req1[4..]) |c| try testing.expect(agent.types.isLowerHex(c));
    try testing.expect(!std.mem.eql(u8, &req1, &req2));

    // Epoch 0 -> 1970-01-01T00:00:00Z
    const epoch_ts = store.formatTimestampUtc(std.Io.Timestamp.fromNanoseconds(0));
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", &epoch_ts);

    // Negative pre-epoch clamps safely to epoch 0
    const neg_ts = store.formatTimestampUtc(std.Io.Timestamp.fromNanoseconds(-10_000_000_000));
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", &neg_ts);

    // Known UTC timestamp: 2021-06-05T20:28:26Z == 1622924906s
    const known_ts = store.formatTimestampUtc(std.Io.Timestamp.fromNanoseconds(@as(i96, 1622924906) * std.time.ns_per_s));
    try testing.expectEqualStrings("2021-06-05T20:28:26Z", &known_ts);

    // Current wall clock timestamp shape
    const now_ts = store.nowRfc3339(io);
    try testing.expectEqual(@as(u8, '-'), now_ts[4]);
    try testing.expectEqual(@as(u8, '-'), now_ts[7]);
    try testing.expectEqual(@as(u8, 'T'), now_ts[10]);
    try testing.expectEqual(@as(u8, ':'), now_ts[13]);
    try testing.expectEqual(@as(u8, ':'), now_ts[16]);
    try testing.expectEqual(@as(u8, 'Z'), now_ts[19]);
}

test "store: resolveStateRoot precedence" {
    const gpa = testing.allocator;

    // 1. Explicit --state-dir wins over env and home
    {
        const p = try store.resolveStateRoot(gpa, .{
            .state_dir = "/explicit/state",
            .env_state_dir = "/env/state",
            .home_dir = "/home/alice",
        });
        defer gpa.free(p);
        try testing.expectEqualStrings("/explicit/state", p);
    }

    // 2. Empty explicit --state-dir fails rather than silently falling back
    try testing.expectError(error.MissingStateRoot, store.resolveStateRoot(gpa, .{
        .state_dir = "",
        .env_state_dir = "/env/state",
        .home_dir = "/home/alice",
    }));

    // 3. AGENT_STATE_DIR wins over HOME
    {
        const p = try store.resolveStateRoot(gpa, .{
            .state_dir = null,
            .env_state_dir = "/env/state",
            .home_dir = "/home/alice",
        });
        defer gpa.free(p);
        try testing.expectEqualStrings("/env/state", p);
    }

    // 4. Empty AGENT_STATE_DIR falls back to $HOME/.agent
    {
        const p = try store.resolveStateRoot(gpa, .{
            .state_dir = null,
            .env_state_dir = "",
            .home_dir = "/home/alice",
        });
        defer gpa.free(p);
        try testing.expectEqualStrings("/home/alice/.agent", p);
    }

    // 5. All missing/empty -> MissingStateRoot
    try testing.expectError(error.MissingStateRoot, store.resolveStateRoot(gpa, .{
        .state_dir = null,
        .env_state_dir = "",
        .home_dir = "",
    }));
}

test "store: writeFileAtomic replace=true and replace=false + O_PATH vs iterate dir fsync" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Non-iterate dir on Linux uses O_PATH, so fsyncDir returns BadFileDescriptor.
    {
        var non_iter = try tmp.dir.openDir(io, ".", .{ .iterate = false });
        defer non_iter.close(io);
        try testing.expectError(error.BadFileDescriptor, store.fsyncDir(io, non_iter));
    }

    // .iterate = true dir allows real Linux fsyncDir.
    var dir = try store.openSyncableDir(io, tmp.dir, ".", false);
    defer dir.close(io);
    try store.fsyncDir(io, dir);

    // replace = false creates file with 0600 and refuses to overwrite existing file.
    try store.writeFileAtomic(io, dir, "config.json", "{\"v\":1}\n", .{ .replace = false });
    const st = try store.statxPathNoFollow(dir, "config.json");
    try store.verifyPrivateFileStat(st);
    try testing.expectEqual(@as(u16, 0o600), st.mode & 0o777);

    try testing.expectError(
        error.PathAlreadyExists,
        store.writeFileAtomic(io, dir, "config.json", "{\"v\":2}\n", .{ .replace = false }),
    );
    const content1 = try dir.readFileAlloc(io, "config.json", gpa, .limited(1024));
    defer gpa.free(content1);
    try testing.expectEqualStrings("{\"v\":1}\n", content1);

    // replace = false refuses to overwrite existing symlink (even dangling) or directory.
    try dir.symLink(io, "/nonexistent/target", "link.json", .{});
    try testing.expectError(
        error.PathAlreadyExists,
        store.writeFileAtomic(io, dir, "link.json", "x", .{ .replace = false }),
    );
    try dir.createDir(io, "existing_dir", .fromMode(0o700));
    try testing.expectError(
        error.PathAlreadyExists,
        store.writeFileAtomic(io, dir, "existing_dir", "x", .{ .replace = false }),
    );

    // replace = true atomically replaces file with 0600 and leaves zero temp files.
    try store.writeFileAtomic(io, dir, "config.json", "{\"v\":2}\n", .{ .replace = true });
    const content2 = try dir.readFileAlloc(io, "config.json", gpa, .limited(1024));
    defer gpa.free(content2);
    try testing.expectEqualStrings("{\"v\":2}\n", content2);

    const st2 = try store.statxPathNoFollow(dir, "config.json");
    try store.verifyPrivateFileStat(st2);

    // Verify no leftover 16-hex temp files exist in dir.
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try testing.expect(!store.isAtomicTempName(entry.name));
    }
}

test "store: createSession permissions (0700/0600), O_CLOEXEC on owner.lock, unrelated parent untouched" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;
    const linux = std.os.linux;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create an unrelated parent directory with 0755 and verify createSession never chmods it.
    try tmp.dir.createDir(io, "unrelated_parent", .fromMode(0o755));
    var parent_dir = try tmp.dir.openDir(io, "unrelated_parent", .{ .iterate = true });
    defer parent_dir.close(io);
    try parent_dir.setPermissions(io, .fromMode(0o755));
    const parent_before = try store.statDir(parent_dir);
    try testing.expectEqual(@as(u16, 0o755), parent_before.mode & 0o777);

    const tmp_path = try tmpRootPath(&tmp, gpa);
    defer gpa.free(tmp_path);
    const state_root = try std.fs.path.join(gpa, &.{ tmp_path, "unrelated_parent", "state" });
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    var sess = try st.createSession(io, gpa, defaultCreateParams("/work/repo", "/home/u/.codex"));
    defer sess.deinit(io);

    // Unrelated parent directory must keep its exact 0755 mode.
    const parent_after = try store.statDir(parent_dir);
    try testing.expectEqual(@as(u16, 0o755), parent_after.mode & 0o777);

    // Verify `sessions/` is 0700.
    var state_dir = try std.Io.Dir.cwd().openDir(io, state_root, .{ .iterate = true });
    defer state_dir.close(io);
    const sessions_stat = try store.statxPathNoFollow(state_dir, store.SESSIONS_SUBDIR);
    try store.verifyPrivateDirStat(sessions_stat);
    try testing.expectEqual(@as(u16, 0o700), sessions_stat.mode & 0o777);

    // Verify `sessions/<id>/` is 0700.
    const sess_dir_stat = try store.statDir(sess.sessionDir());
    try store.verifyPrivateDirStat(sess_dir_stat);
    try testing.expectEqual(@as(u16, 0o700), sess_dir_stat.mode & 0o777);

    // Verify `owner.lock`, `session.json`, `events.jsonl` are 0600, regular, uid == geteuid(), nlink == 1.
    for ([_][]const u8{ store.OWNER_LOCK_NAME, store.SESSION_JSON_NAME, store.EVENTS_JSONL_NAME }) |fname| {
        const fst = try store.statxPathNoFollow(sess.sessionDir(), fname);
        try store.verifyPrivateFileStat(fst);
        try testing.expectEqual(@as(u16, 0o600), fst.mode & 0o777);
    }

    // Verify explicit single-process O_CLOEXEC contract on `owner.lock` (FD_CLOEXEC bit == 1).
    const fd_flags = linux.fcntl(sess.lock_file.handle, linux.F.GETFD, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_flags));
    try testing.expect((fd_flags & linux.FD_CLOEXEC) != 0);
}

test "store: full start, checkpoint, identity, events, settle, reopen/resume, usage & rollout_relpath" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    var sid: store.SessionId = undefined;

    // Turn 1: create -> beginTurn -> recordNativeIdentity -> appendEvent -> settleTurn(.idle)
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/work/repo", "/tmp/codex"));
        defer sess.deinit(io);
        sid = sess.session_id;

        try testing.expectEqual(store.Lifecycle.open, sess.record.lifecycle);
        try testing.expectEqual(store.TurnState.idle, sess.record.state);
        try testing.expectEqual(@as(u64, 0), sess.record.turn_count);
        try testing.expect(sess.record.native_id == null);
        try testing.expect(sess.record.rolloutRelpath() == null);

        // Verify session.json never stores an "access" policy field.
        {
            const sjson_path = try std.fs.path.join(gpa, &.{ sess.sessionDirPath(), store.SESSION_JSON_NAME });
            defer gpa.free(sjson_path);
            const raw_json = try std.Io.Dir.cwd().readFileAlloc(io, sjson_path, gpa, .limited(store.MAX_SESSION_JSON_BYTES));
            defer gpa.free(raw_json);
            try testing.expect(std.mem.indexOf(u8, raw_json, "\"access\"") == null);
        }

        const active = try sess.beginTurn(io, null);
        try testing.expectEqual(@as(u64, 1), active.turn);
        try testing.expectEqual(store.TurnState.running, sess.record.state);
        try testing.expectEqualStrings(active.request_id, sess.record.last_turn_id.?);

        // Verify disk already shows `state = .running` BEFORE provider runs!
        {
            var disk = try readDiskRecord(io, gpa, sess.sessionDirPath());
            defer disk.arena.deinit();
            try testing.expectEqual(store.TurnState.running, disk.record.state);
            try testing.expectEqual(@as(u64, 1), disk.record.turn_count);
            try testing.expect(disk.record.active_turn != null);
        }

        const native_uuid = "550e8400-e29b-41d4-a716-446655440000";
        const relpath = "sessions/2026/12/17/rollout-2026-12-17-550e8400-e29b-41d4-a716-446655440000.jsonl";

        try sess.appendEvent(io, .{
            .turn = 1,
            .seq = 1,
            .ts_rfc3339 = "2026-12-17T01:00:00Z",
            .event = .{ .session_bound = .{ .native_id = native_uuid } },
        });
        try sess.recordNativeIdentity(io, native_uuid, relpath);
        try sess.markTurnAccepted(io);

        try testing.expectEqualStrings(native_uuid, sess.record.native_id.?);
        try testing.expectEqualStrings(relpath, sess.record.rolloutRelpath().?);
        try testing.expect(sess.record.active_turn.?.accepted);

        try sess.appendEvent(io, .{
            .turn = 1,
            .seq = 2,
            .ts_rfc3339 = "2026-12-17T01:00:01Z",
            .event = .{ .step_ended = .{ .status = .completed } },
        });

        const turn1_usage: agent.Usage = .{
            .models = .{
                .entries = &.{
                    .{
                        .key = "gpt-6.2-sol",
                        .value = .{
                            .tokens = .{
                                .input = 100,
                                .output = 40,
                                .reasoning = 10,
                                .cache = .{ .read = 20, .write = 5 },
                            },
                            .cost_usd = 0.025,
                        },
                    },
                },
            },
        };

        const res = try sess.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .accepted = true,
            .usage = turn1_usage,
        });
        try testing.expectEqual(store.SettleResult{ .persisted = .idle }, res);
        try testing.expectEqual(store.TurnState.idle, sess.record.state);
        try testing.expect(sess.record.active_turn == null);
    }

    // Turn 2: reopen via openForResume, verify persisted fields, run second turn, verify cumulative usage
    {
        var sess = try st.openForResume(io, gpa, &sid);
        defer sess.deinit(io);

        try testing.expect(!sess.recovered_from_crash);
        try testing.expect(!sess.truncated_torn_tail);
        try testing.expectEqual(store.TurnState.idle, sess.record.state);
        try testing.expectEqual(@as(u64, 1), sess.record.turn_count);
        try testing.expectEqualStrings("550e8400-e29b-41d4-a716-446655440000", sess.record.native_id.?);
        try testing.expectEqualStrings(
            "sessions/2026/12/17/rollout-2026-12-17-550e8400-e29b-41d4-a716-446655440000.jsonl",
            sess.record.rolloutRelpath().?,
        );

        // Reject unsafe rollout_relpath updates
        try testing.expectError(error.UnsafePath, sess.updateRolloutRelpath(io, "../escape.jsonl"));
        try testing.expectError(error.UnsafePath, sess.updateRolloutRelpath(io, "/etc/passwd"));

        const active2 = try sess.beginTurn(io, "req_custom_turn_2");
        try testing.expectEqual(@as(u64, 2), active2.turn);
        try testing.expectEqualStrings("req_custom_turn_2", active2.request_id);

        try sess.appendEvent(io, .{
            .turn = 2,
            .seq = 1,
            .ts_rfc3339 = "2026-12-17T01:02:00Z",
            .event = .{ .step_ended = .{ .status = .completed } },
        });

        const turn2_usage: agent.Usage = .{
            .models = .{
                .entries = &.{
                    .{
                        .key = "gpt-6.2-sol",
                        .value = .{
                            .tokens = .{ .input = 50, .output = 25, .reasoning = 5, .cache = .{ .read = 10, .write = 0 } },
                            .cost_usd = 0.015,
                        },
                    },
                },
            },
        };
        const res2 = try sess.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .accepted = true,
            .usage = turn2_usage,
        });
        try testing.expectEqual(store.SettleResult{ .persisted = .idle }, res2);

        // Verify cumulative usage vs last_outcome usage.
        const total_m = sess.record.usage.?.models.get("gpt-6.2-sol").?;
        try testing.expectEqual(@as(u64, 150), total_m.tokens.input);
        try testing.expectEqual(@as(u64, 65), total_m.tokens.output);
        try testing.expectEqual(@as(u64, 15), total_m.tokens.reasoning);
        try testing.expectEqual(@as(u64, 30), total_m.tokens.cache.read);
        try testing.expectEqual(@as(u64, 5), total_m.tokens.cache.write);
        try testing.expectApproxEqAbs(@as(f64, 0.04), total_m.cost_usd.?, 1e-9);

        const last_m = sess.record.last_outcome.?.usage.?.models.get("gpt-6.2-sol").?;
        try testing.expectEqual(@as(u64, 50), last_m.tokens.input);

        // Verify events.jsonl has 3 valid newline-terminated JSON lines.
        const raw_events = try sess.readEventsRaw(io, gpa);
        defer gpa.free(raw_events);
        try testing.expectEqual(@as(usize, 3), std.mem.countScalar(u8, raw_events, '\n'));
    }
}

test "store: exclusive owner.lock contention returns SessionBusy" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    var sess = try st.createSession(io, gpa, defaultCreateParams("/work", "/codex"));
    const sid = sess.session_id;

    // While `sess` holds exclusive lock, second open in any mode returns SessionBusy.
    try testing.expectError(error.SessionBusy, st.openForResume(io, gpa, &sid));
    try testing.expectError(error.SessionBusy, st.openForClose(io, gpa, &sid));
    try testing.expectError(error.SessionBusy, st.openSession(io, gpa, &sid, .inspect));

    // Releasing `sess` releases lock without unlinking `owner.lock`.
    sess.deinit(io);

    var reopened = try st.openForResume(io, gpa, &sid);
    defer reopened.deinit(io);
    try testing.expectEqualStrings(&sid, reopened.idSlice());
}

test "store: cross-process owner.lock contention and SIGKILL automatic lock release" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;
    const linux = std.os.linux;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    var sid: store.SessionId = undefined;
    var lock_path_z: [std.Io.Dir.max_path_bytes]u8 = undefined;
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/work", "/codex"));
        defer sess.deinit(io);
        sid = sess.session_id;
        const lock_path = try std.fs.path.joinZ(gpa, &.{ sess.sessionDirPath(), store.OWNER_LOCK_NAME });
        defer gpa.free(lock_path);
        @memcpy(lock_path_z[0 .. lock_path.len + 1], lock_path[0 .. lock_path.len + 1]);
    }

    // Create a pipe so child signals parent once it holds flock(LOCK_EX).
    var pipe_fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe_fds, .{ .CLOEXEC = true })));
    defer _ = linux.close(pipe_fds[0]);

    const fork_rc = linux.fork();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fork_rc));
    const child_pid: linux.pid_t = @intCast(fork_rc);

    if (child_pid == 0) {
        // Child process: raw syscalls only — open owner.lock, flock(LOCK_EX|LOCK_NB), write 'R' to pipe, sleep.
        _ = linux.close(pipe_fds[0]);
        const fd_rc = linux.openat(linux.AT.FDCWD, @ptrCast(&lock_path_z), .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(fd_rc) != .SUCCESS) linux.exit_group(10);
        const fd: linux.fd_t = @intCast(fd_rc);

        const flock_rc = linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
        if (linux.errno(flock_rc) != .SUCCESS) linux.exit_group(11);

        const ready: [1]u8 = .{'R'};
        _ = linux.write(pipe_fds[1], &ready, 1);
        _ = linux.close(pipe_fds[1]);

        // Hold lock until parent sends SIGKILL.
        var ts: linux.timespec = .{ .sec = 30, .nsec = 0 };
        _ = linux.nanosleep(&ts, null);
        linux.exit_group(0);
    }

    // Parent process: close write end, wait for child 'R' byte.
    _ = linux.close(pipe_fds[1]);
    var ch: [1]u8 = undefined;
    const read_rc = linux.read(pipe_fds[0], &ch, 1);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(read_rc));
    try testing.expectEqual(@as(usize, 1), read_rc);
    try testing.expectEqual(@as(u8, 'R'), ch[0]);

    // While child holds lock, parent open MUST fail with SessionBusy.
    try testing.expectError(error.SessionBusy, st.openForResume(io, gpa, &sid));

    // SIGKILL child and reap it.
    const kill_rc = linux.kill(child_pid, linux.SIG.KILL);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(kill_rc));
    var wait_status: i32 = 0;
    const wait_rc = linux.wait4(child_pid, &wait_status, 0, null);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(wait_rc));

    // Kernel immediately released flock on child SIGKILL -> parent can now open cleanly.
    var reopened = try st.openForResume(io, gpa, &sid);
    defer reopened.deinit(io);
    try testing.expectEqualStrings(&sid, reopened.idSlice());
}

test "store: invalid session IDs rejected before filesystem access" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    const bad_ids = [_][]const u8{
        "",
        "..",
        "../etc/passwd",
        "session_short",
        "session_0123456789ABCDEF0123456789abcdef",
        "session_0123456789abcdef0123456789abcd/f",
        "other___0123456789abcdef0123456789abcdef",
    };
    for (bad_ids) |bad| {
        try testing.expectError(error.InvalidSessionId, st.openForResume(io, gpa, bad));
        try testing.expectError(error.InvalidSessionId, st.openForClose(io, gpa, bad));
    }

    // Valid format but nonexistent -> SessionNotFound
    try testing.expectError(
        error.SessionNotFound,
        st.openForResume(io, gpa, "session_0123456789abcdef0123456789abcdef"),
    );
}

test "store: confinement rejects symlinks, hardlinks (nlink > 1), and loose permissions" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    // 1. Symlink as `sessions/` directory -> UnsafePath
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        try tmp.dir.createDir(io, "real_target", .fromMode(0o700));
        try tmp.dir.symLink(io, "real_target", store.SESSIONS_SUBDIR, .{ .is_directory = true });

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();
        try testing.expectError(
            error.UnsafePath,
            st.openForResume(io, gpa, "session_0123456789abcdef0123456789abcdef"),
        );
        try testing.expectError(
            error.UnsafePath,
            st.createSession(io, gpa, defaultCreateParams("/w", "/c")),
        );
    }

    // 2. Symlink as `sessions/<id>` -> UnsafePath
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const real_id = sess.session_id;
        sess.deinit(io);

        var sessions_dir = try tmp.dir.openDir(io, store.SESSIONS_SUBDIR, .{ .iterate = true });
        defer sessions_dir.close(io);
        const alias_id = "session_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        try sessions_dir.symLink(io, &real_id, alias_id, .{ .is_directory = true });

        try testing.expectError(error.UnsafePath, st.openForResume(io, gpa, alias_id));
    }

    // 3. Symlink as `owner.lock`, `session.json`, or `events.jsonl` -> UnsafePath
    for ([_][]const u8{ store.OWNER_LOCK_NAME, store.SESSION_JSON_NAME, store.EVENTS_JSONL_NAME }) |victim| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);
        sess.deinit(io);

        var sdir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer sdir.close(io);
        try sdir.rename(victim, sdir, "backup_real", io);
        try sdir.symLink(io, "backup_real", victim, .{});

        try testing.expectError(error.UnsafePath, st.openForResume(io, gpa, &sid));
    }

    // 4. Hardlink (`nlink == 2`) on `owner.lock`, `session.json`, or `events.jsonl` -> UnsafePath
    for ([_][]const u8{ store.OWNER_LOCK_NAME, store.SESSION_JSON_NAME, store.EVENTS_JSONL_NAME }) |victim| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);
        sess.deinit(io);

        var sdir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer sdir.close(io);
        try sdir.hardLink(victim, tmp.dir, "external_hardlink", io, .{});

        try testing.expectError(error.UnsafePath, st.openForResume(io, gpa, &sid));
    }

    // 5. Loose permissions on session dir (0755) or session.json (0644) -> UnsafePath
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);
        sess.deinit(io);

        var sdir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer sdir.close(io);
        try sdir.setFilePermissions(io, store.SESSION_JSON_NAME, .fromMode(0o644), .{});
        try testing.expectError(error.UnsafePath, st.openForResume(io, gpa, &sid));

        try sdir.setFilePermissions(io, store.SESSION_JSON_NAME, .fromMode(0o600), .{});
        try sdir.setPermissions(io, .fromMode(0o755));
        try testing.expectError(error.UnsafePath, st.openForResume(io, gpa, &sid));
    }
}

test "store: stale 16-hex createFileAtomic temp files cleaned up on open under lock" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
    const sid = sess.session_id;
    const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
    defer gpa.free(dir_path);
    sess.deinit(io);

    // Plant two stale 16-hex regular temp files (simulating SIGKILL mid-createFileAtomic)
    // plus one unrelated file that must NOT be deleted.
    {
        var sdir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer sdir.close(io);
        try sdir.writeFile(io, .{ .sub_path = "0123456789abcdef", .data = "partial", .flags = .{ .permissions = .fromMode(0o600) } });
        try sdir.writeFile(io, .{ .sub_path = "deadbeefcafebabe", .data = "partial2", .flags = .{ .permissions = .fromMode(0o600) } });
        try sdir.writeFile(io, .{ .sub_path = "note.txt", .data = "keep", .flags = .{ .permissions = .fromMode(0o600) } });
    }

    // Reopening under exclusive lock succeeds (never rejected by confinement) and cleans both stale temps.
    var reopened = try st.openForResume(io, gpa, &sid);
    defer reopened.deinit(io);
    try testing.expectEqual(@as(usize, 2), reopened.cleaned_stale_temps);

    try testing.expectError(error.FileNotFound, store.statxPathNoFollow(reopened.sessionDir(), "0123456789abcdef"));
    try testing.expectError(error.FileNotFound, store.statxPathNoFollow(reopened.sessionDir(), "deadbeefcafebabe"));
    _ = try store.statxPathNoFollow(reopened.sessionDir(), "note.txt");
}

test "store: torn events.jsonl tail truncation (small, first-line, >4KiB) and clean subsequent append" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    // Case A: valid line + short torn tail
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        try sess.appendEventLine(io, "{\"seq\":1}");
        try sess.syncEvents(io);
        const valid_len = sess.events_offset;
        // Simulate torn crash write directly at offset without trailing '\n'.
        try sess.events_file.writePositionalAll(io, "{\"seq\":2,\"partial\":tr", valid_len);
        sess.deinit(io);

        var reopened = try st.openForResume(io, gpa, &sid);
        defer reopened.deinit(io);
        try testing.expect(reopened.truncated_torn_tail);
        try testing.expectEqual(valid_len, reopened.events_offset);

        // Append a new event and verify no fusion with torn bytes.
        try reopened.appendEventLine(io, "{\"seq\":2,\"clean\":true}");
        try reopened.syncEvents(io);
        const raw = try reopened.readEventsRaw(io, gpa);
        defer gpa.free(raw);
        try testing.expectEqualStrings("{\"seq\":1}\n{\"seq\":2,\"clean\":true}\n", raw);
    }

    // Case B: torn first line with zero newlines -> truncated to 0
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        try sess.events_file.writePositionalAll(io, "{\"truncated_first_line", 0);
        sess.deinit(io);

        var reopened = try st.openForResume(io, gpa, &sid);
        defer reopened.deinit(io);
        try testing.expect(reopened.truncated_torn_tail);
        try testing.expectEqual(@as(u64, 0), reopened.events_offset);

        try reopened.appendEventLine(io, "{\"fresh\":1}");
        const raw = try reopened.readEventsRaw(io, gpa);
        defer gpa.free(raw);
        try testing.expectEqualStrings("{\"fresh\":1}\n", raw);
    }

    // Case C: torn tail > 4 KiB (tests backward chunked scanning)
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        try sess.appendEventLine(io, "{\"ok\":1}");
        const valid_len = sess.events_offset;
        const big_garbage = try gpa.alloc(u8, 10_000);
        defer gpa.free(big_garbage);
        @memset(big_garbage, 'x');
        try sess.events_file.writePositionalAll(io, big_garbage, valid_len);
        sess.deinit(io);

        var reopened = try st.openForResume(io, gpa, &sid);
        defer reopened.deinit(io);
        try testing.expect(reopened.truncated_torn_tail);
        try testing.expectEqual(valid_len, reopened.events_offset);

        const raw = try reopened.readEventsRaw(io, gpa);
        defer gpa.free(raw);
        try testing.expectEqualStrings("{\"ok\":1}\n", raw);
    }
}

test "store: running crash recovery refuses blind replay (SessionUncertain) and allows close" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    var sid: store.SessionId = undefined;
    var dir_path: []u8 = undefined;
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        defer sess.deinit(io);
        sid = sess.session_id;
        dir_path = try gpa.dupe(u8, sess.sessionDirPath());

        _ = try sess.beginTurn(io, "req_crashed_turn_1");
        // Drop handle without settling: simulates harness death mid-turn while `state == .running`.
    }
    defer gpa.free(dir_path);

    // Next resume attempt MUST refuse blind replay with SessionUncertain AND persist `.uncertain` (`crashed_owner`).
    try testing.expectError(error.SessionUncertain, st.openForResume(io, gpa, &sid));

    {
        var disk = try readDiskRecord(io, gpa, dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(store.TurnState.uncertain, disk.record.state);
        try testing.expect(disk.record.active_turn == null);
        try testing.expect(disk.record.last_outcome != null);
        try testing.expectEqual(agent.OutcomeKind.uncertain, disk.record.last_outcome.?.kind);
        try testing.expectEqualStrings(store.CRASHED_OWNER_REASON, disk.record.last_outcome.?.reason.?);
        try testing.expectEqualStrings("req_crashed_turn_1", disk.record.last_outcome.?.request_id);
    }

    // Subsequent resume continues to refuse.
    try testing.expectError(error.SessionUncertain, st.openForResume(io, gpa, &sid));

    // Close still works cleanly via beginClose + finishClose.
    var close_sess = try st.openForClose(io, gpa, &sid);
    defer close_sess.deinit(io);
    try close_sess.beginClose(io);
    try close_sess.finishClose(io, false, "uncertain without native id");
    try testing.expectEqual(store.Lifecycle.closed, close_sess.record.lifecycle);
    try testing.expect(!close_sess.record.release_confirmed);
    try testing.expectEqualStrings("uncertain without native id", close_sess.record.close_warning.?);
}

test "store: failed final checkpoint safety (P0) across pre-replace, dir-sync fallback, and CheckpointFailed" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    // 1. Failure during events_file.sync -> latches events_sync_warning without poisoning session.json settlement
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);

        _ = try sess.beginTurn(io, null);
        var faults: store.FaultHooks = .{ .fail_events_sync = true };
        sess.setFaultHooks(&faults);

        var events_sync_warn = false;
        const res = try sess.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .events_sync_warning = &events_sync_warn,
        });
        switch (res) {
            .persisted => |st_out| try testing.expectEqual(store.TurnState.idle, st_out),
            .degraded_to_uncertain => return error.TestUnexpectedResult,
        }
        try testing.expect(events_sync_warn);
        sess.deinit(io);

        // `session.json` settled cleanly to `.idle` without letting `events.jsonl` sync poison the verdict.
        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(store.TurnState.idle, disk.record.state);
        }
        var reopened = try st.openForResume(io, gpa, &sid);
        reopened.deinit(io);
    }

    // 2. Failure during file.sync or replace (before replace succeeds) -> disk stays `.running`, zero stale temp
    for ([_]store.FaultHooks{ .{ .fail_file_sync = true }, .{ .fail_replace = true } }) |fault_cfg| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);

        _ = try sess.beginTurn(io, null);
        var faults = fault_cfg;
        sess.setFaultHooks(&faults);

        const res = try sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed });
        switch (res) {
            .degraded_to_uncertain => |d| try testing.expectEqualStrings(store.CHECKPOINT_WRITE_FAILED_REASON, d.reason),
            .persisted => return error.TestUnexpectedResult,
        }

        // Verify defer af.deinit cleaned up temp file immediately.
        var it = sess.sessionDir().iterate();
        while (try it.next(io)) |entry| {
            try testing.expect(!store.isAtomicTempName(entry.name));
        }
        sess.deinit(io);

        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(store.TurnState.running, disk.record.state);
        }
        try testing.expectError(error.SessionUncertain, st.openForResume(io, gpa, &sid));
    }

    // 3. `replace(.idle)` SUCCEEDS, 1st dir fsync FAILS, fallback atomic `.uncertain` SUCCEEDS ->
    //    disk MUST hold `.uncertain` (NOT `.idle`!) and return degraded_to_uncertain.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);

        _ = try sess.beginTurn(io, null);
        var faults: store.FaultHooks = .{ .fail_dir_sync_mask = 0b01 };
        sess.setFaultHooks(&faults);

        const res = try sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed });
        switch (res) {
            .degraded_to_uncertain => |d| try testing.expectEqualStrings(store.CHECKPOINT_DIR_SYNC_FAILED_REASON, d.reason),
            .persisted => return error.TestUnexpectedResult,
        }
        sess.deinit(io);

        // Disk MUST now hold `.uncertain` (never `.idle`!).
        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(store.TurnState.uncertain, disk.record.state);
            try testing.expectEqualStrings(store.CHECKPOINT_DIR_SYNC_FAILED_REASON, disk.record.last_outcome.?.reason.?);
        }
        try testing.expectError(error.SessionUncertain, st.openForResume(io, gpa, &sid));
    }

    // 4. `replace(.idle)` SUCCEEDS, 1st dir fsync FAILS, fallback `.uncertain` ALSO FAILS ->
    //    MUST return `error.CheckpointFailed` (never silently degrade while `.idle` might remain on disk!).
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        defer sess.deinit(io);

        _ = try sess.beginTurn(io, null);
        var faults: store.FaultHooks = .{ .fail_dir_sync_mask = 0b11 };
        sess.setFaultHooks(&faults);

        try testing.expectError(
            error.CheckpointFailed,
            sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed }),
        );
        // Handle itself refuses further turns.
        try testing.expectError(error.SessionUncertain, sess.beginTurn(io, null));
    }
}

test "store: non-destructive close lifecycle via beginClose/finishClose (dir preserved, closing->closed retry, confirmed, idempotent already_closed)" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    // Case A: beginClose + finishClose(true, null) closes session, preserves dir/files,
    // and repeat close via SessionStore returns `already_closed = true`.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);

        try sess.beginClose(io);
        try testing.expectEqual(store.Lifecycle.closing, sess.record.lifecycle);
        try sess.finishClose(io, true, null);
        try testing.expectEqual(store.Lifecycle.closed, sess.record.lifecycle);
        try testing.expect(sess.record.release_confirmed);
        try testing.expect(sess.record.close_warning == null);
        sess.deinit(io);

        // Session directory and owner.lock are NEVER deleted.
        var sdir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer sdir.close(io);
        _ = try store.statxPathNoFollow(sdir, store.OWNER_LOCK_NAME);
        _ = try store.statxPathNoFollow(sdir, store.SESSION_JSON_NAME);
        _ = try store.statxPathNoFollow(sdir, store.EVENTS_JSONL_NAME);

        // Cannot resume a closed session.
        try testing.expectError(error.SessionClosed, st.openForResume(io, gpa, &sid));

        // Second close is idempotent (`already_closed == true`, skips provider release).
        var sess_store = try agent.SessionStore.init(gpa, state_root, .{ .program = "/nonexistent-must-not-run" });
        defer sess_store.deinit();
        var rep = try sess_store.closeSession(io, gpa, &sid, .{});
        defer rep.deinit();
        try testing.expect(rep.already_closed);
        try testing.expect(rep.release_confirmed);
        try testing.expect(rep.warning == null);
    }

    // Case B: crash during `closing` -> retry -> unconfirmed -> retry -> confirmed -> idempotent already_closed.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state_root = try tmpRootPath(&tmp, gpa);
        defer gpa.free(state_root);

        var st = try store.Store.init(gpa, state_root);
        defer st.deinit();

        const native_uuid = "11111111-2222-3333-4444-555555555555";
        var sid: store.SessionId = undefined;
        var dir_path: []u8 = undefined;
        {
            var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
            defer sess.deinit(io);
            sid = sess.session_id;
            dir_path = try gpa.dupe(u8, sess.sessionDirPath());

            _ = try sess.beginTurn(io, null);
            try sess.recordNativeIdentity(io, native_uuid, null);
            _ = try sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed });

            // Simulate crash right after transitioning `open -> closing`.
            try sess.beginClose(io);
            try testing.expectEqual(store.Lifecycle.closing, sess.record.lifecycle);
        }
        defer gpa.free(dir_path);

        // `closing` refuses resume (`SessionClosed`).
        try testing.expectError(error.SessionClosed, st.openForResume(io, gpa, &sid));

        // Retry 1: provider release fails -> persists `closed` with `release_confirmed = false` + warning.
        {
            var sess = try st.openForClose(io, gpa, &sid);
            defer sess.deinit(io);
            try testing.expectEqual(store.Lifecycle.closing, sess.record.lifecycle);

            try sess.beginClose(io); // idempotent when already .closing
            try sess.finishClose(io, false, "archive command exited 1");
            try testing.expectEqual(store.Lifecycle.closed, sess.record.lifecycle);
            try testing.expect(!sess.record.release_confirmed);
            try testing.expectEqualStrings("archive command exited 1", sess.record.close_warning.?);
        }

        // Retry 2: provider recovers -> re-running beginClose + finishClose confirms!
        {
            var sess = try st.openForClose(io, gpa, &sid);
            defer sess.deinit(io);
            try testing.expectEqual(store.Lifecycle.closed, sess.record.lifecycle);
            try testing.expect(!sess.record.release_confirmed);

            try sess.beginClose(io);
            try sess.finishClose(io, true, null);
            try testing.expectEqual(store.Lifecycle.closed, sess.record.lifecycle);
            try testing.expect(sess.record.release_confirmed);
            try testing.expect(sess.record.close_warning == null);
        }

        // Retry 3: already closed AND confirmed -> skips release and returns `already_closed = true`.
        {
            var sess_store = try agent.SessionStore.init(gpa, state_root, .{ .program = "/nonexistent-must-not-run" });
            defer sess_store.deinit();
            var r3 = try sess_store.closeSession(io, gpa, &sid, .{});
            defer r3.deinit();
            try testing.expect(r3.already_closed);
            try testing.expect(r3.release_confirmed);
            try testing.expect(r3.warning == null);
        }

        // Session directory and history remain intact on disk.
        var disk = try readDiskRecord(io, gpa, dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(store.Lifecycle.closed, disk.record.lifecycle);
        try testing.expect(disk.record.release_confirmed);
        try testing.expect(disk.record.close_warning == null);
    }
}

test "store: corrupt session.json, unsupported/legacy v1 version, and ID mismatch rejected" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
    const sid = sess.session_id;
    const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
    defer gpa.free(dir_path);
    try testing.expectEqual(@as(u32, 2), sess.record.version);
    try testing.expectEqual(store.SESSION_RECORD_VERSION, sess.record.version);
    sess.deinit(io);

    var sdir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer sdir.close(io);

    // 1. Malformed JSON
    try store.writeFileAtomic(io, sdir, store.SESSION_JSON_NAME, "{not json", .{ .replace = true });
    try testing.expectError(error.CorruptSession, st.openForResume(io, gpa, &sid));

    // 2. Unknown key (Codec(SessionRecord) closed object — including removed "access" key)
    const unknown_key_json = try std.fmt.allocPrint(
        gpa,
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"/c\"}},\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\",\"extra\":1}}\n",
        .{&sid},
    );
    defer gpa.free(unknown_key_json);
    try store.writeFileAtomic(io, sdir, store.SESSION_JSON_NAME, unknown_key_json, .{ .replace = true });
    try testing.expectError(error.CorruptSession, st.openForResume(io, gpa, &sid));

    const legacy_access_json = try std.fmt.allocPrint(
        gpa,
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"access\":\"full\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"/c\"}},\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        .{&sid},
    );
    defer gpa.free(legacy_access_json);
    try store.writeFileAtomic(io, sdir, store.SESSION_JSON_NAME, legacy_access_json, .{ .replace = true });
    try testing.expectError(error.CorruptSession, st.openForResume(io, gpa, &sid));

    // 3a. Legacy v1 session.json (top-level codex_home + rollout_relpath) cleanly rejected as UnsupportedVersion
    const legacy_v1_json = try std.fmt.allocPrint(
        gpa,
        "{{\"version\":1,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"codex_home\":\"/c\",\"rollout_relpath\":\"sessions/r.jsonl\",\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        .{&sid},
    );
    defer gpa.free(legacy_v1_json);
    try store.writeFileAtomic(io, sdir, store.SESSION_JSON_NAME, legacy_v1_json, .{ .replace = true });
    try testing.expectError(error.UnsupportedVersion, st.openForResume(io, gpa, &sid));
    try testing.expectError(error.UnsupportedVersion, st.openForClose(io, gpa, &sid));

    // 3b. Unsupported future schema version
    const bad_ver_json = try std.fmt.allocPrint(
        gpa,
        "{{\"version\":99,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"/c\"}},\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        .{&sid},
    );
    defer gpa.free(bad_ver_json);
    try store.writeFileAtomic(io, sdir, store.SESSION_JSON_NAME, bad_ver_json, .{ .replace = true });
    try testing.expectError(error.UnsupportedVersion, st.openForResume(io, gpa, &sid));

    // 4. Mismatched ID inside session.json
    const wrong_id_json =
        "{\"version\":2,\"id\":\"session_00000000000000000000000000000000\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{\"type\":\"codex_exec\",\"codex_home\":\"/c\"},\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}\n";
    try store.writeFileAtomic(io, sdir, store.SESSION_JSON_NAME, wrong_id_json, .{ .replace = true });
    try testing.expectError(error.CorruptSession, st.openForResume(io, gpa, &sid));
}

test "store: writeFileAtomic replace=false 10-way concurrent race yields exactly 1 winner" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = try store.openSyncableDir(io, tmp.dir, ".", false);
    defer dir.close(io);

    const WorkerCtx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        start_gate: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        wins: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        exists: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        other_errors: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    };

    var ctx = WorkerCtx{ .io = io, .dir = dir };

    const ThreadFn = struct {
        fn run(c: *WorkerCtx, idx: usize) void {
            while (!c.start_gate.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
            var payload: [32]u8 = undefined;
            const msg = std.fmt.bufPrint(&payload, "{{\"winner\":{d}}}\n", .{idx}) catch unreachable;
            if (store.writeFileAtomic(c.io, c.dir, "race.json", msg, .{ .replace = false })) {
                _ = c.wins.fetchAdd(1, .acq_rel);
            } else |err| switch (err) {
                error.PathAlreadyExists => _ = c.exists.fetchAdd(1, .acq_rel),
                else => _ = c.other_errors.fetchAdd(1, .acq_rel),
            }
        }
    };

    var threads: [10]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, ThreadFn.run, .{ &ctx, i });
    }
    ctx.start_gate.store(true, .release);
    for (&threads) |t| t.join();

    try testing.expectEqual(@as(usize, 1), ctx.wins.load(.acquire));
    try testing.expectEqual(@as(usize, 9), ctx.exists.load(.acquire));
    try testing.expectEqual(@as(usize, 0), ctx.other_errors.load(.acquire));

    const st = try store.statxPathNoFollow(dir, "race.json");
    try store.verifyPrivateFileStat(st);
    const data = try dir.readFileAlloc(io, "race.json", gpa, .limited(256));
    defer gpa.free(data);
    try testing.expect(std.mem.startsWith(u8, data, "{\"winner\":"));
}

test "store: state-machine guards, event line validation, and FD leak stability" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    const countOpenFds = struct {
        fn count(inner_io: std.Io) !usize {
            var proc_fd = try std.Io.Dir.cwd().openDir(inner_io, "/proc/self/fd", .{ .iterate = true });
            defer proc_fd.close(inner_io);
            var n: usize = 0;
            var it = proc_fd.iterate();
            while (try it.next(inner_io)) |_| n += 1;
            return n;
        }
    }.count;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    // State-machine guards & event line validation
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        defer sess.deinit(io);

        // Cannot settle or mark accepted when not running
        try testing.expectError(error.TurnNotRunning, sess.markTurnAccepted(io));
        try testing.expectError(
            error.TurnNotRunning,
            sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed }),
        );

        // Event line rejects embedded newlines and CR
        try testing.expectError(error.InvalidEventLine, sess.appendEventLine(io, "a\nb"));
        try testing.expectError(error.InvalidEventLine, sess.appendEventLine(io, "a\rb"));

        _ = try sess.beginTurn(io, null);
        // Cannot begin a second turn while running
        try testing.expectError(error.TurnAlreadyRunning, sess.beginTurn(io, null));
        // Cannot settle back to `.running`
        try testing.expectError(
            error.TurnAlreadyRunning,
            sess.settleTurn(io, .{ .target_state = .running, .outcome_kind = .completed }),
        );

        _ = try sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed });
        try sess.beginClose(io);
        try sess.finishClose(io, true, null);
        // Closed handle refuses new turn
        try testing.expectError(error.SessionClosed, sess.beginTurn(io, null));
    }

    // Verify SessionRecord JSON schema emits cleanly
    {
        var out = std.Io.Writer.Allocating.init(gpa);
        defer out.deinit();
        try store.SessionRecordCodec.writeSchema(&out.writer, .{});
        try testing.expect(std.mem.indexOf(u8, out.written(), "\"continuation\"") != null);
        try testing.expect(std.mem.indexOf(u8, out.written(), "\"rollout_relpath\"") != null);
        try testing.expect(std.mem.indexOf(u8, out.written(), "\"lifecycle\"") != null);
    }

    // FD stability across 30 create/open/turn/close cycles + busy rejections
    const fds_before = try countOpenFds(io);
    for (0..30) |_| {
        var s = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = s.session_id;
        try testing.expectError(error.SessionBusy, st.openForResume(io, gpa, &sid));
        _ = try s.beginTurn(io, null);
        try s.appendEventLine(io, "{\"ok\":1}");
        _ = try s.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed });
        s.deinit(io);

        var r = try st.openForClose(io, gpa, &sid);
        try r.beginClose(io);
        try r.finishClose(io, true, null);
        r.deinit(io);
    }
    const fds_after = try countOpenFds(io);
    try testing.expectEqual(fds_before, fds_after);
}

test "store: settleTurn sanitizes invalid UTF-8, bounds oversized reason, and degrades cleanly on non-OOM encode failure" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    // 1. Raw invalid UTF-8 and mid-character truncated multibyte UTF-8 in reason.
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        _ = try sess.beginTurn(io, null);

        const raw_bad = "bad bytes: " ++ &[_]u8{ 0xFF, 0xFE, 0xE2, 0x82 } ++ " end";
        const res = try sess.settleTurn(io, .{
            .target_state = .uncertain,
            .outcome_kind = .uncertain,
            .reason = raw_bad,
        });
        try testing.expectEqual(store.SettleResult{ .persisted = .uncertain }, res);
        try testing.expect(std.unicode.utf8ValidateSlice(sess.record.last_outcome.?.reason.?));
        try testing.expect(std.mem.indexOf(u8, sess.record.last_outcome.?.reason.?, "\u{FFFD}") != null);
        sess.deinit(io);

        var reopened = try st.openForClose(io, gpa, &sid);
        defer reopened.deinit(io);
        try testing.expectEqual(store.TurnState.uncertain, reopened.record.state);
        try testing.expect(std.unicode.utf8ValidateSlice(reopened.record.last_outcome.?.reason.?));
    }

    // 2. Oversized 2 MiB reason is bounded <= 4 KiB and session.json stays well under 1 MiB.
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        _ = try sess.beginTurn(io, null);

        const huge = try gpa.alloc(u8, 2 * 1024 * 1024);
        defer gpa.free(huge);
        @memset(huge, 'X');

        const res = try sess.settleTurn(io, .{
            .target_state = .uncertain,
            .outcome_kind = .uncertain,
            .reason = huge,
        });
        try testing.expectEqual(store.SettleResult{ .persisted = .uncertain }, res);
        const saved_reason = sess.record.last_outcome.?.reason.?;
        try testing.expect(saved_reason.len <= store.MAX_CHECKPOINT_REASON_BYTES);
        try testing.expect(std.mem.endsWith(u8, saved_reason, "..."));
        sess.deinit(io);

        var reopened = try st.openForClose(io, gpa, &sid);
        defer reopened.deinit(io);
        try testing.expectEqual(store.TurnState.uncertain, reopened.record.state);
        try reopened.beginClose(io);
        try reopened.finishClose(io, false, "uncertain without native id");
        try testing.expect(!reopened.record.release_confirmed);
    }

    // 3. Non-OOM encode failure (e.g. invalid UTF-8 in usage model key) degrades cleanly
    //    to `.uncertain` on disk instead of leaving `.running`!
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);
        _ = try sess.beginTurn(io, null);

        const bad_key = [_]u8{ 'm', 0xFF, 'k' };
        var entries = [_]agent.codec.Map(agent.types.ModelUsage).Entry{
            .{ .key = &bad_key, .value = .{} },
        };
        const bad_usage: agent.types.Usage = .{ .models = .{ .entries = &entries } };

        const res = try sess.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .usage = bad_usage,
        });
        switch (res) {
            .degraded_to_uncertain => |deg| {
                try testing.expectEqualStrings(store.CHECKPOINT_ENCODE_FAILED_REASON, deg.reason);
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(store.TurnState.uncertain, sess.record.state);
        sess.deinit(io);

        // Disk holds `.uncertain` (NOT `.running` and NOT `.idle`!).
        var disk = try readDiskRecord(io, gpa, dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(store.TurnState.uncertain, disk.record.state);
        try testing.expectEqualStrings(store.CHECKPOINT_ENCODE_FAILED_REASON, disk.record.last_outcome.?.reason.?);
        try testing.expectError(error.SessionUncertain, st.openForResume(io, gpa, &sid));
    }
}

test "store: finishClose duplicates warning borrowing native_id before replacing record arena (no UAF)" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    const native_uuid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
    defer sess.deinit(io);

    _ = try sess.beginTurn(io, null);
    try sess.recordNativeIdentity(io, native_uuid, null);
    _ = try sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed });

    // Deliberately pass a warning slice borrowing `sess.record.native_id` from the old `record_arena`!
    try sess.beginClose(io);
    try sess.finishClose(io, false, sess.record.native_id.?);

    try testing.expect(!sess.record.release_confirmed);
    try testing.expectEqualStrings(native_uuid, sess.record.close_warning.?);
}

test "store: native_id and continuation validation, settleTurn synchronization, and updateRolloutRelpath null guard" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    // 1. createSession rejects empty / whitespace-only codex_home and invalid thread_id before touching disk.
    try testing.expectError(error.CorruptSession, st.createSession(io, gpa, defaultCreateParams("/w", "")));
    try testing.expectError(error.CorruptSession, st.createSession(io, gpa, defaultCreateParams("/w", "   ")));
    try testing.expectError(error.CorruptSession, st.createSession(io, gpa, .{
        .provider = .codex,
        .transport = .@"codex-exec",
        .model = "m",
        .workdir = "/w",
        .continuation = .{ .codex_exec = .{ .codex_home = "/c", .thread_id = "../escape" } },
    }));

    // 2. openSession rejects empty codex_home, invalid thread_id, and native_id vs continuation.thread_id mismatches.
    var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
    const sid = sess.session_id;
    const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
    defer gpa.free(dir_path);
    sess.deinit(io);

    var sdir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer sdir.close(io);

    const bad_cases = [_][]const u8{
        // Empty codex_home
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"\"}},\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        // Whitespace-only codex_home
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"   \"}},\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        // Conflicting native_id vs continuation.thread_id
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"/c\",\"thread_id\":\"thread-a\"}},\"native_id\":\"thread-b\",\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        // native_id set while continuation.thread_id is null
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"/c\"}},\"native_id\":\"thread-a\",\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        // continuation.thread_id set while native_id is null
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"/c\",\"thread_id\":\"thread-a\"}},\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
        // Invalid thread_id syntax (traversal)
        "{{\"version\":2,\"id\":\"{s}\",\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"m\",\"workdir\":\"/w\",\"continuation\":{{\"type\":\"codex_exec\",\"codex_home\":\"/c\",\"thread_id\":\"../bad\"}},\"native_id\":\"../bad\",\"created_at\":\"2026-01-01T00:00:00Z\",\"updated_at\":\"2026-01-01T00:00:00Z\"}}\n",
    };

    inline for (bad_cases) |fmt| {
        const json_buf = try std.fmt.allocPrint(gpa, fmt, .{&sid});
        defer gpa.free(json_buf);
        try store.writeFileAtomic(io, sdir, store.SESSION_JSON_NAME, json_buf, .{ .replace = true });
        try testing.expectError(error.CorruptSession, st.openForResume(io, gpa, &sid));
    }

    // 3. settleTurn rejects conflicting native_id vs continuation.thread_id and keeps them synchronized.
    {
        var s = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sync_sid = s.session_id;
        _ = try s.beginTurn(io, null);

        // Conflicting params -> rejected before mutating state
        try testing.expectError(error.CorruptSession, s.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .native_id = "thread-1",
            .continuation = .{ .codex_exec = .{ .codex_home = "/c", .thread_id = "thread-2" } },
        }));
        try testing.expectEqual(store.TurnState.running, s.record.state);

        // Empty codex_home in settleTurn continuation -> rejected
        try testing.expectError(error.CorruptSession, s.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .continuation = .{ .codex_exec = .{ .codex_home = "" } },
        }));

        // Only continuation.thread_id provided -> native_id synchronized automatically
        const res1 = try s.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .continuation = .{ .codex_exec = .{ .codex_home = "/c", .thread_id = "thread-sync-1" } },
        });
        try testing.expectEqual(store.SettleResult{ .persisted = .idle }, res1);
        try testing.expectEqualStrings("thread-sync-1", s.record.native_id.?);
        try testing.expectEqualStrings("thread-sync-1", s.record.continuation.?.nativeId().?);

        // Only native_id provided while continuation.thread_id is null -> continuation.thread_id synchronized
        _ = try s.beginTurn(io, null);
        const res2 = try s.settleTurn(io, .{
            .target_state = .idle,
            .outcome_kind = .completed,
            .native_id = "thread-sync-2",
            .continuation = .{ .codex_exec = .{ .codex_home = "/c", .thread_id = null } },
        });
        try testing.expectEqual(store.SettleResult{ .persisted = .idle }, res2);
        try testing.expectEqualStrings("thread-sync-2", s.record.native_id.?);
        try testing.expectEqualStrings("thread-sync-2", s.record.continuation.?.nativeId().?);
        s.deinit(io);

        // Reopening validates the synchronized record cleanly!
        var reopened = try st.openForResume(io, gpa, &sync_sid);
        defer reopened.deinit(io);
        try testing.expectEqualStrings("thread-sync-2", reopened.record.native_id.?);
        try testing.expectEqualStrings("thread-sync-2", reopened.record.continuation.?.nativeId().?);
    }

    // 4. updateRolloutRelpath returns CorruptSession and does NOT rewrite session.json when continuation == null.
    {
        var s = try st.createSession(io, gpa, .{
            .provider = .codex,
            .transport = .@"codex-exec",
            .model = "m",
            .workdir = "/w",
            .continuation = null,
        });
        defer s.deinit(io);

        const before_stat = try store.statxPathNoFollow(s.sessionDir(), store.SESSION_JSON_NAME);
        const before_raw = try s.sessionDir().readFileAlloc(io, store.SESSION_JSON_NAME, gpa, .limited(store.MAX_SESSION_JSON_BYTES));
        defer gpa.free(before_raw);

        try testing.expectError(error.CorruptSession, s.updateRolloutRelpath(io, "sessions/r.jsonl"));

        const after_stat = try store.statxPathNoFollow(s.sessionDir(), store.SESSION_JSON_NAME);
        const after_raw = try s.sessionDir().readFileAlloc(io, store.SESSION_JSON_NAME, gpa, .limited(store.MAX_SESSION_JSON_BYTES));
        defer gpa.free(after_raw);

        try testing.expect(before_stat.sameInode(after_stat));
        try testing.expectEqualStrings(before_raw, after_raw);
    }
}

test "store: abortUnstartedTurn reverts running->idle on disk and memory, and preserves running on write failure" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_root = try tmpRootPath(&tmp, gpa);
    defer gpa.free(state_root);

    var st = try store.Store.init(gpa, state_root);
    defer st.deinit();

    // 1. Happy path: abort turn 1 (restores null last_turn_id), then run turn 1, then abort turn 2 (restores turn 1 ID).
    {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);

        // No-op when already idle.
        try sess.abortUnstartedTurn(io, null);
        try testing.expectEqual(store.TurnState.idle, sess.record.state);
        try testing.expectEqual(@as(u64, 0), sess.record.turn_count);

        _ = try sess.beginTurn(io, "req_aborted_turn_1");
        try testing.expectEqual(store.TurnState.running, sess.record.state);
        try testing.expectEqual(@as(u64, 1), sess.record.turn_count);

        try sess.abortUnstartedTurn(io, null);
        try testing.expectEqual(store.TurnState.idle, sess.record.state);
        try testing.expectEqual(@as(u64, 0), sess.record.turn_count);
        try testing.expect(sess.record.last_turn_id == null);
        try testing.expect(sess.record.active_turn == null);

        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(store.TurnState.idle, disk.record.state);
            try testing.expectEqual(@as(u64, 0), disk.record.turn_count);
            try testing.expect(disk.record.last_turn_id == null);
            try testing.expect(disk.record.active_turn == null);
        }

        // Complete turn 1 normally, then begin & abort turn 2.
        _ = try sess.beginTurn(io, "req_real_turn_1");
        _ = try sess.settleTurn(io, .{ .target_state = .idle, .outcome_kind = .completed });
        try testing.expectEqual(@as(u64, 1), sess.record.turn_count);
        try testing.expectEqualStrings("req_real_turn_1", sess.record.last_turn_id.?);

        _ = try sess.beginTurn(io, "req_aborted_turn_2");
        try testing.expectEqual(@as(u64, 2), sess.record.turn_count);
        try sess.abortUnstartedTurn(io, "req_real_turn_1");
        try testing.expectEqual(store.TurnState.idle, sess.record.state);
        try testing.expectEqual(@as(u64, 1), sess.record.turn_count);
        try testing.expectEqualStrings("req_real_turn_1", sess.record.last_turn_id.?);
        try testing.expect(sess.record.active_turn == null);
        sess.deinit(io);

        // Reopen succeeds cleanly (session is NOT poisoned to uncertain).
        var reopened = try st.openForResume(io, gpa, &sid);
        defer reopened.deinit(io);
        try testing.expect(!reopened.recovered_from_crash);
        try testing.expectEqual(store.TurnState.idle, reopened.record.state);
        try testing.expectEqual(@as(u64, 1), reopened.record.turn_count);
        try testing.expectEqualStrings("req_real_turn_1", reopened.record.last_turn_id.?);
    }

    // 2. Failure path: if abortUnstartedTurn fails to write/replace session.json,
    //    both memory and disk remain `.running` and next open recovers conservatively to `.uncertain`.
    for ([_]store.FaultHooks{ .{ .fail_file_sync = true }, .{ .fail_replace = true } }) |fault_cfg| {
        var sess = try st.createSession(io, gpa, defaultCreateParams("/w", "/c"));
        const sid = sess.session_id;
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);

        _ = try sess.beginTurn(io, "req_abort_fail_1");
        var faults = fault_cfg;
        sess.setFaultHooks(&faults);

        try testing.expectError(error.IoError, sess.abortUnstartedTurn(io, null));
        try testing.expectEqual(store.TurnState.running, sess.record.state);
        try testing.expectEqual(@as(u64, 1), sess.record.turn_count);
        try testing.expect(sess.record.active_turn != null);
        sess.deinit(io);

        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(store.TurnState.running, disk.record.state);
            try testing.expect(disk.record.active_turn != null);
        }
        try testing.expectError(error.SessionUncertain, st.openForResume(io, gpa, &sid));
    }
}
