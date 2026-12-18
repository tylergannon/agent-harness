//! Workflow runtime: runs, lexical scopes, lazy scope-owned sessions, prose and
//! typed turns with bounded workflow-owned correction, and exhaustive `fanOut`.
//!
//! Ownership (Three Promises, zig/README.md):
//! - Session records are run-owned (freed in `Run.deinit`), so a handle used
//!   after its owner scope exits returns `error.SessionClosed`, never a UAF.
//! - Every turn renders into a turn arena and receives raw provider bytes in a
//!   per-attempt scratch arena. Accepted values are decoded/copied into
//!   `Ask.result_alloc`; scratch is then freed, so raw bytes of an `.ok` typed
//!   turn are discarded by construction. Rejected raw bytes are copied into the
//!   caller-owned `Inspection` before scratch dies.
//! - `fanOut` joins every started worker on every exit path (`Io.Group` +
//!   `defer group.cancel`). Each branch decodes into its own slot arena, which
//!   the returned `FanOut` owns, so accepted results survive worker and scope
//!   cleanup and late allocations are reclaimed by `FanOut.deinit`.

const std = @import("std");
const codec = @import("codec");
const types = @import("types.zig");
const context = @import("context.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const RunOptions = struct {
    bindings: []const types.RoleBinding,
    max_prompt_bytes: usize = 64 * 1024,
    /// Shared teardown deadline budget passed to `Driver.close` on scope exit.
    close_timeout: Io.Duration = Io.Duration.fromSeconds(10),
};

pub const Ask = struct {
    prompt: []const u8,
    context_keys: []const []const u8 = &.{},
    /// Owner of the accepted value and every returned slice. Should be
    /// arena-like: `codec` exposes no per-value free, and a decoded value later
    /// rejected by a checker is reclaimed only with this allocator.
    result_alloc: Allocator,
    /// Explicit bound on workflow-owned corrective follow-ups (typed turns only).
    max_corrections: u8 = 0,
    max_prompt_bytes: ?usize = null,
};

/// Checker that accepts every structurally valid value.
pub const NoCheck = struct {
    pub fn check(_: @This(), _: anytype, _: Allocator) Allocator.Error!?[]const u8 {
        return null;
    }
};

pub fn Run(comptime Driver: type) type {
    comptime types.assertDriver(Driver);

    return struct {
        const Self = @This();

        gpa: Allocator,
        io: Io,
        driver: *Driver,
        inspection: *types.Inspection,
        opts: RunOptions,
        next_scope_id: std.atomic.Value(u32) = .init(1),
        next_session_id: std.atomic.Value(types.SessionId) = .init(1),
        sessions_mutex: Io.Mutex = .init,
        sessions: std.ArrayList(*SessionRecord) = .empty,

        pub const SessionState = enum(u8) { unstarted, idle, busy, closed };

        /// Run-owned session record. `handle`, `started` and `turns` are only
        /// mutated by the task holding the `.busy` state.
        pub const SessionRecord = struct {
            /// Owning run. Scope ids are only unique within one run, so
            /// reachability must also reject sessions from another run.
            run: *Self,
            id: types.SessionId,
            scope_path: []const u8,
            participant: []const u8,
            binding: types.RoleBinding,
            owner_scope: u32,
            state: std.atomic.Value(SessionState) = .init(.unstarted),
            started: bool = false,
            turns: u32 = 0,
            handle: Driver.Handle = undefined,
        };

        pub const Session = *SessionRecord;

        /// `gpa` must be thread-safe: `fanOut` workers allocate concurrently.
        /// `Run`, `driver` and `inspection` must stay at stable addresses.
        pub fn init(gpa: Allocator, io: Io, driver: *Driver, inspection: *types.Inspection, opts: RunOptions) Self {
            return .{ .gpa = gpa, .io = io, .driver = driver, .inspection = inspection, .opts = opts };
        }

        /// Call after every scope of this run has been deinited.
        pub fn deinit(self: *Self) void {
            for (self.sessions.items) |rec| {
                self.gpa.free(rec.scope_path);
                self.gpa.free(rec.participant);
                self.gpa.destroy(rec);
            }
            self.sessions.deinit(self.gpa);
            self.* = undefined;
        }

        pub fn rootScope(self: *Self, label: []const u8) Allocator.Error!Scope {
            const p = try std.fmt.allocPrint(self.gpa, "/{s}", .{label});
            return .{ .run = self, .parent = null, .id = self.nextScopeId(), .path_bytes = p };
        }

        fn nextScopeId(self: *Self) u32 {
            return self.next_scope_id.fetchAdd(1, .monotonic);
        }

        pub fn FanOut(comptime Body: type) type {
            const BodyRet = @typeInfo(@TypeOf(Body.run)).@"fn".return_type.?;
            const eu = @typeInfo(BodyRet).error_union;
            return struct {
                const FanSelf = @This();
                /// `Body.run`'s result, widened by `OutOfMemory` for a child
                /// scope that could not be created.
                pub const Result = (Allocator.Error || eu.error_set)!eu.payload;
                pub const Slot = struct {
                    label: []const u8,
                    /// Owns every slice in `result`.
                    arena: std.heap.ArenaAllocator,
                    result: Result,
                };

                gpa: Allocator,
                slots: []Slot,
                /// The fan-out was cancelled; accepted slots remain readable.
                cancelled: bool,

                pub fn deinit(self: *FanSelf) void {
                    for (self.slots) |*slot| {
                        slot.arena.deinit();
                        self.gpa.free(slot.label);
                    }
                    self.gpa.free(self.slots);
                    self.* = undefined;
                }
            };
        }

        pub const Scope = struct {
            run: *Self,
            parent: ?*const Scope,
            id: u32,
            path_bytes: []u8,
            local: context.Context = .{},
            /// Immutable view of visible ancestor context (owned or shared).
            inherited: ?*const context.Snapshot = null,
            /// Heap-allocated so `inherited` stays valid when `Scope` moves.
            owned_snapshot: ?*context.Snapshot = null,
            owned_sessions: std.ArrayList(Session) = .empty,

            pub fn path(self: *const Scope) []const u8 {
                return self.path_bytes;
            }

            /// Child scope with an immutable snapshot of this scope's visible
            /// context. `self` must not move while the child is alive.
            pub fn child(self: *const Scope, label: []const u8) Allocator.Error!Scope {
                const gpa = self.run.gpa;
                const snap = try gpa.create(context.Snapshot);
                errdefer gpa.destroy(snap);
                snap.* = try context.buildSnapshot(gpa, self.inherited, &self.local);
                errdefer snap.deinit(gpa);
                return self.initChild(label, snap, snap);
            }

            fn initChild(
                self: *const Scope,
                label: []const u8,
                inherited: *const context.Snapshot,
                owned: ?*context.Snapshot,
            ) Allocator.Error!Scope {
                const p = try std.fmt.allocPrint(self.run.gpa, "{s}/{s}", .{ self.path_bytes, label });
                return .{
                    .run = self.run,
                    .parent = self,
                    .id = self.run.nextScopeId(),
                    .path_bytes = p,
                    .inherited = inherited,
                    .owned_snapshot = owned,
                };
            }

            /// Closes owned started sessions in reverse order under blocked
            /// cancel protection, skipping unstarted lazy sessions. Close
            /// errors go to `Inspection` and never mask the primary outcome.
            pub fn deinit(self: *Scope) void {
                const run = self.run;
                const io = run.io;
                const gpa = run.gpa;
                {
                    const prev = io.swapCancelProtection(.blocked);
                    defer _ = io.swapCancelProtection(prev);
                    const deadline = Io.Clock.Timestamp.fromNow(io, .{
                        .raw = run.opts.close_timeout,
                        .clock = .awake,
                    });
                    var i = self.owned_sessions.items.len;
                    while (i > 0) {
                        i -= 1;
                        const s = self.owned_sessions.items[i];
                        const was = s.state.swap(.closed, .acq_rel);
                        // Structured concurrency: subtree turns finish before owner exit.
                        std.debug.assert(was != .busy);
                        if (was == .idle) {
                            run.driver.close(io, &s.handle, deadline) catch |err| {
                                run.inspection.recordCleanupError(io, s.scope_path, s.participant, @errorName(err));
                            };
                        }
                    }
                }
                self.owned_sessions.deinit(gpa);
                self.local.deinit(gpa);
                if (self.owned_snapshot) |snap| {
                    snap.deinit(gpa);
                    gpa.destroy(snap);
                }
                gpa.free(self.path_bytes);
                self.* = undefined;
            }

            pub fn set(self: *Scope, key: []const u8, value: []const u8) (error{DuplicateContextKey} || Allocator.Error)!void {
                return self.local.set(self.run.gpa, key, value);
            }

            pub fn get(self: *const Scope, key: []const u8) ?[]const u8 {
                return context.lookup(self.inherited, &self.local, key);
            }

            /// Creates a lazy session owned by this scope. No provider work
            /// happens until its first turn.
            pub fn session(self: *Scope, role: types.Role, participant: []const u8) (error{InvalidRole} || Allocator.Error)!Session {
                const run = self.run;
                const gpa = run.gpa;
                const binding = for (run.opts.bindings) |b| {
                    if (std.mem.eql(u8, b.role, role)) break b;
                } else return error.InvalidRole;

                const rec = try gpa.create(SessionRecord);
                errdefer gpa.destroy(rec);
                const sp = try gpa.dupe(u8, self.path_bytes);
                errdefer gpa.free(sp);
                const part = try gpa.dupe(u8, participant);
                errdefer gpa.free(part);
                rec.* = .{
                    .run = run,
                    .id = run.next_session_id.fetchAdd(1, .monotonic),
                    .scope_path = sp,
                    .participant = part,
                    .binding = binding,
                    .owner_scope = self.id,
                };

                try self.owned_sessions.ensureUnusedCapacity(gpa, 1);
                {
                    run.sessions_mutex.lockUncancelable(run.io);
                    defer run.sessions_mutex.unlock(run.io);
                    try run.sessions.append(gpa, rec);
                }
                self.owned_sessions.appendAssumeCapacity(rec);
                return rec;
            }

            /// Schema-free plain prose: no decoding, no schema, no correction.
            pub fn generateText(self: *const Scope, s: Session, ask: Ask) types.GenerateError!types.TurnResult([]const u8) {
                return self.generateCore([]const u8, .prose, s, ask, NoCheck{});
            }

            pub fn generate(self: *const Scope, comptime T: type, s: Session, ask: Ask) types.GenerateError!types.TurnResult(T) {
                return self.generateChecked(T, s, ask, NoCheck{});
            }

            /// `checker.check(value: *const T, alloc) Allocator.Error!?[]const u8`
            /// returns a workflow-level rejection explanation (allocated from
            /// `alloc`) or `null` to accept. Rejections are never auto-corrected.
            pub fn generateChecked(self: *const Scope, comptime T: type, s: Session, ask: Ask, checker: anytype) types.GenerateError!types.TurnResult(T) {
                return self.generateCore(T, .typed, s, ask, checker);
            }

            fn checkSession(self: *const Scope, s: Session) types.PreDispatchError!void {
                // A session from another run may share a scope id with this
                // chain; reject it before touching its state.
                if (s.run != self.run) return error.SessionOutOfScope;
                if (s.state.load(.acquire) == .closed) return error.SessionClosed;
                var cur: ?*const Scope = self;
                while (cur) |sc| : (cur = sc.parent) {
                    if (sc.id == s.owner_scope) return;
                }
                return error.SessionOutOfScope;
            }

            fn acquire(s: Session) types.PreDispatchError!void {
                var cur = s.state.load(.acquire);
                while (true) switch (cur) {
                    .closed => return error.SessionClosed,
                    .busy => return error.SessionBusy,
                    .unstarted, .idle => cur = s.state.cmpxchgWeak(cur, .busy, .acquire, .acquire) orelse return,
                };
            }

            fn release(s: Session) void {
                s.state.store(if (s.started) .idle else .unstarted, .release);
            }

            fn recordTurn(
                self: *const Scope,
                s: Session,
                mode: types.ReplyMode,
                outcome: types.Outcome,
                attempts: []const types.AttemptEvidence,
            ) Allocator.Error!void {
                return self.run.inspection.recordTurn(self.run.io, .{
                    .scope_path = s.scope_path,
                    .participant = s.participant,
                    .role = s.binding.role,
                    .mode = mode,
                    .final_outcome = outcome,
                    .attempts = attempts,
                });
            }

            fn generateCore(
                self: *const Scope,
                comptime T: type,
                comptime mode: types.ReplyMode,
                s: Session,
                ask: Ask,
                checker: anytype,
            ) types.GenerateError!types.TurnResult(T) {
                const run = self.run;
                const io = run.io;
                const gpa = run.gpa;
                const max = ask.max_prompt_bytes orelse run.opts.max_prompt_bytes;

                // Pre-dispatch: reachability, prompt bound, then busy guard.
                try self.checkSession(s);
                _ = try context.measurePrompt(self.inherited, &self.local, ask.prompt, ask.context_keys, max);
                try acquire(s);
                defer release(s);

                // Owns rendered prompts, schema and evidence until recorded.
                var turn_arena = std.heap.ArenaAllocator.init(gpa);
                defer turn_arena.deinit();
                const ta = turn_arena.allocator();

                const base = try context.renderPrompt(ta, self.inherited, &self.local, ask.prompt, ask.context_keys, max);
                const schema: ?[]const u8 = if (mode == .typed) blk: {
                    var w = Io.Writer.Allocating.init(ta);
                    codec.Codec(T).writeSchema(&w.writer, .{}) catch return error.OutOfMemory;
                    break :blk w.written();
                } else null;

                var attempts: std.ArrayList(types.AttemptEvidence) = .empty;

                if (!s.started) {
                    if (io.checkCancel()) |_| {} else |_| {
                        return self.cancelBeforeDispatch(T, s, mode, ta, &attempts, base);
                    }
                    s.handle = run.driver.start(io, .{
                        .session_id = s.id,
                        .scope_path = s.scope_path,
                        .participant = s.participant,
                        .binding = s.binding,
                    }) catch |err| {
                        const canceled = std.mem.eql(u8, @errorName(err), "Canceled");
                        const msg = try std.fmt.allocPrint(ask.result_alloc, "session start failed: {s}", .{@errorName(err)});
                        const outcome: types.Outcome = if (canceled) .cancelled else .provider_error;
                        try attempts.append(ta, .{ .turn = s.turns + 1, .prompt = base, .outcome = outcome, .error_message = msg });
                        if (canceled) io.recancel();
                        try self.recordTurn(s, mode, outcome, attempts.items);
                        return if (canceled) .{ .cancelled = {} } else .{ .provider_error = msg };
                    };
                    s.started = true;
                }

                var prompt: []const u8 = base;
                var attempt: u16 = 0;
                while (true) {
                    // A pending cancellation (including one re-armed after the
                    // previous attempt) stops before any provider work.
                    if (io.checkCancel()) |_| {} else |_| {
                        return self.cancelBeforeDispatch(T, s, mode, ta, &attempts, prompt);
                    }
                    attempt += 1;
                    s.turns += 1;
                    const turn_no = s.turns;

                    // Raw provider bytes live only here.
                    var scratch = std.heap.ArenaAllocator.init(gpa);
                    defer scratch.deinit();

                    const reply = run.driver.turn(io, &s.handle, .{
                        .scope_path = s.scope_path,
                        .participant = s.participant,
                        .role = s.binding.role,
                        .turn = turn_no,
                        .prompt = prompt,
                        .mode = mode,
                        .schema_json = schema,
                    }, scratch.allocator());
                    // Re-arm a cancellation the driver consumed on EVERY exit
                    // path of this attempt (return, error, or correction).
                    // Recording has no cancellation points (uncancelable mutex).
                    defer if (reply.cancel_observed) io.recancel();

                    const result: types.TurnResult(T) = switch (reply.payload) {
                        .ok => |raw| ok: {
                            if (mode == .prose) {
                                const text = try ask.result_alloc.dupe(u8, raw);
                                try attempts.append(ta, .{ .turn = turn_no, .prompt = prompt, .outcome = .ok, .accepted_prose = text });
                                break :ok .{ .ok = text };
                            } else {
                                var ws = codec.ExpandableWorkspace(usize).init(scratch.allocator());
                                defer ws.deinit();
                                var segs: [codec.max_depth]codec.Segment = undefined;
                                var diag: codec.Diagnostic = .{ .storage = &segs };

                                const value = codec.Codec(T).decodeWithWorkspace(ask.result_alloc, &ws, raw, &diag) catch |err| switch (err) {
                                    // Local resource errors: diag is undefined (never read);
                                    // never corrected. Flush evidence for every attempt so
                                    // far, including this one, before failing.
                                    error.OutOfMemory,
                                    error.PlanFull,
                                    error.DepthLimit,
                                    error.ProbeLimit,
                                    error.SizeOverflow,
                                    error.Inconsistent,
                                    => |e| {
                                        self.recordResourceError(s, mode, ta, &attempts, turn_no, prompt, e);
                                        return e;
                                    },
                                    else => {
                                        const wd = try types.WireDiagnostic.fromCodecDiagnostic(ta, &diag);
                                        try attempts.append(ta, .{
                                            .turn = turn_no,
                                            .prompt = prompt,
                                            .outcome = .invalid_output,
                                            .rejected_raw = try ta.dupe(u8, raw),
                                            .wire_diag = wd,
                                        });
                                        // Correct only a continuable session within the bound.
                                        if (attempt <= ask.max_corrections and reply.continuable) {
                                            if (context.renderCorrectionPrompt(ta, base, wd, max)) |next| {
                                                prompt = next;
                                                continue;
                                            } else |e| switch (e) {
                                                error.OutOfMemory => return error.OutOfMemory,
                                                // Correction cannot fit: stop as an attributed wire failure.
                                                error.PromptTooLarge => {},
                                            }
                                        }
                                        break :ok .{ .invalid_output = .{
                                            .kind = .wire,
                                            .attempts = @intCast(@min(attempt, std.math.maxInt(u8))),
                                            .wire_diag = try wd.dupe(ask.result_alloc),
                                            .explanation = try wd.formatExplanation(ask.result_alloc),
                                        } };
                                    },
                                };

                                if (try checker.check(&value, ask.result_alloc)) |why| {
                                    try attempts.append(ta, .{
                                        .turn = turn_no,
                                        .prompt = prompt,
                                        .outcome = .invalid_output,
                                        .rejected_raw = try ta.dupe(u8, raw),
                                        .coverage_explanation = why,
                                    });
                                    break :ok .{ .invalid_output = .{
                                        .kind = .coverage,
                                        .attempts = @intCast(@min(attempt, std.math.maxInt(u8))),
                                        .explanation = why,
                                    } };
                                }

                                // Canonical re-encoding of the validated value; raw bytes are not kept.
                                var canon = Io.Writer.Allocating.init(ta);
                                codec.Codec(T).encodeWithOptions(&canon.writer, value, .{ .validate_utf8 = false }) catch |e| switch (e) {
                                    error.WriteFailed => return error.OutOfMemory,
                                    error.DepthLimit => return error.DepthLimit,
                                    error.InvalidText, error.NonFinite => return error.Inconsistent,
                                };
                                try attempts.append(ta, .{
                                    .turn = turn_no,
                                    .prompt = prompt,
                                    .outcome = .ok,
                                    .accepted_canonical_json = canon.written(),
                                });
                                break :ok .{ .ok = value };
                            }
                        },
                        .provider_error => |m| r: {
                            const msg = try ask.result_alloc.dupe(u8, m);
                            try attempts.append(ta, .{ .turn = turn_no, .prompt = prompt, .outcome = .provider_error, .error_message = msg });
                            break :r .{ .provider_error = msg };
                        },
                        .uncertain => |m| r: {
                            const msg = try ask.result_alloc.dupe(u8, m);
                            try attempts.append(ta, .{ .turn = turn_no, .prompt = prompt, .outcome = .uncertain, .error_message = msg });
                            break :r .{ .uncertain = msg };
                        },
                        .timed_out => r: {
                            try attempts.append(ta, .{ .turn = turn_no, .prompt = prompt, .outcome = .timed_out });
                            break :r .{ .timed_out = {} };
                        },
                        .cancelled => r: {
                            try attempts.append(ta, .{ .turn = turn_no, .prompt = prompt, .outcome = .cancelled });
                            break :r .{ .cancelled = {} };
                        },
                    };

                    try self.recordTurn(s, mode, std.meta.activeTag(result), attempts.items);
                    return result;
                }
            }

            /// Pending cancellation observed before `driver.start`/`driver.turn`:
            /// re-arm it for the caller, record a cancelled attempt that was
            /// never dispatched, and report `.cancelled` with zero provider work.
            fn cancelBeforeDispatch(
                self: *const Scope,
                comptime T: type,
                s: Session,
                mode: types.ReplyMode,
                ta: Allocator,
                attempts: *std.ArrayList(types.AttemptEvidence),
                prompt: []const u8,
            ) Allocator.Error!types.TurnResult(T) {
                self.run.io.recancel();
                try attempts.append(ta, .{ .turn = s.turns + 1, .prompt = prompt, .outcome = .cancelled });
                try self.recordTurn(s, mode, .cancelled, attempts.items);
                return .{ .cancelled = {} };
            }

            /// Best-effort evidence for a local codec resource error: keeps the
            /// earlier attempts (e.g. a rejected wire attempt) plus this one.
            /// The six-state model has no "local error" state, so the attempt
            /// is recorded as `.invalid_output` with `error_message` naming the
            /// resource error and no wire diagnostic or raw bytes. Recording
            /// failures are swallowed so the primary resource error survives.
            fn recordResourceError(
                self: *const Scope,
                s: Session,
                mode: types.ReplyMode,
                ta: Allocator,
                attempts: *std.ArrayList(types.AttemptEvidence),
                turn_no: u32,
                prompt: []const u8,
                err: anyerror,
            ) void {
                attempts.append(ta, .{
                    .turn = turn_no,
                    .prompt = prompt,
                    .outcome = .invalid_output,
                    .error_message = @errorName(err),
                }) catch {};
                self.recordTurn(s, mode, .invalid_output, attempts.items) catch {};
            }

            /// Runs `body.run` once per label in its own child scope, joining
            /// every worker before returning. All children share ONE immutable
            /// snapshot of this scope's visible context, taken before spawn.
            /// Collection is exhaustive: no fail-fast, no quorum. On
            /// cancellation, returns with `cancelled = true` (and the request
            /// re-armed) so accepted slots stay readable until `deinit`.
            ///
            /// `Body` declares `pub const Out: type` and
            /// `pub fn run(self: Body, scope: *Scope, index: usize, result_alloc: Allocator) Err!types.TurnResult(Out)`.
            pub fn fanOut(
                self: *const Scope,
                comptime Body: type,
                body: Body,
                labels: []const []const u8,
            ) (Allocator.Error || Io.ConcurrentError)!FanOut(Body) {
                const F = FanOut(Body);
                const run = self.run;
                const gpa = run.gpa;
                const io = run.io;

                const Task = struct {
                    parent: *const Scope,
                    shared: *const context.Snapshot,
                    body: Body,
                    slot: *F.Slot,
                    index: usize,
                    label: []const u8,

                    fn work(t: *const @This()) Io.Cancelable!void {
                        var scope = t.parent.initChild(t.label, t.shared, null) catch |err| {
                            t.slot.result = err;
                            return;
                        };
                        defer scope.deinit();
                        t.slot.result = t.body.run(&scope, t.index, t.slot.arena.allocator());
                    }
                };

                const slots = try gpa.alloc(F.Slot, labels.len);
                var inited: usize = 0;
                errdefer {
                    for (slots[0..inited]) |*slot| {
                        slot.arena.deinit();
                        gpa.free(slot.label);
                    }
                    gpa.free(slots);
                }
                for (slots, labels) |*slot, label| {
                    slot.* = .{ .label = try gpa.dupe(u8, label), .arena = .init(gpa), .result = undefined };
                    inited += 1;
                }

                const tasks = try gpa.alloc(Task, labels.len);
                defer gpa.free(tasks);

                var shared = try context.buildSnapshot(gpa, self.inherited, &self.local);
                defer shared.deinit(gpa);

                for (tasks, slots, labels, 0..) |*t, *slot, label, i| {
                    t.* = .{ .parent = self, .shared = &shared, .body = body, .slot = slot, .index = i, .label = label };
                }

                var cancelled = false;
                {
                    var group: Io.Group = .init;
                    // Joins every already-started worker on every exit path
                    // (including ConcurrencyUnavailable) BEFORE `shared`,
                    // `tasks`, or `slots` are freed. No-op after `await`.
                    defer group.cancel(io);
                    for (tasks) |*t| {
                        try group.concurrent(io, Task.work, .{t});
                    }
                    group.await(io) catch |err| switch (err) {
                        error.Canceled => cancelled = true,
                    };
                }
                // Every worker has finished; re-arm so the caller's next
                // cancellation point observes the request.
                if (cancelled) io.recancel();

                return .{ .gpa = gpa, .slots = slots, .cancelled = cancelled };
            }
        };
    };
}

// ---------------------------------------------------------------------------
// Unit tests (standalone local driver)
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestDriver = struct {
    pub const Handle = struct { session_id: types.SessionId };

    pub const Reply = union(enum) {
        ok: []const u8,
        provider_error: []const u8,
        timed_out,
        uncertain: []const u8,
        /// Park on `gate`; reply `ok` on release, `.cancelled` if cancelled.
        hold_ok: []const u8,
        /// Park on `gate`; if cancelled, still deliver this completed answer
        /// with `cancel_observed` (a driver that finished reading the reply).
        hold_reply: []const u8,
        /// Completed answer on a session that cannot continue.
        ok_final: []const u8,
    };
    pub const Step = struct { scope_path: []const u8, participant: []const u8, turn: u32, reply: Reply };

    steps: []const Step,
    gate: ?*types.HoldGate = null,
    fail_close: bool = false,
    ok_target: u32 = std.math.maxInt(u32),

    mutex: Io.Mutex = .init,
    starts: u32 = 0,
    closes: u32 = 0,
    turns: u32 = 0,
    saw_schema: bool = false,
    close_saw_cancel: bool = false,
    ok_done: std.atomic.Value(u32) = .init(0),
    ok_event: Io.Event = .unset,

    pub fn start(self: *TestDriver, io: Io, req: types.StartRequest) error{StartFailed}!Handle {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.starts += 1;
        return .{ .session_id = req.session_id };
    }

    pub fn turn(self: *TestDriver, io: Io, _: *Handle, req: types.TurnRequest, reply_alloc: Allocator) types.DriverReply {
        const step = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.turns += 1;
            if (req.schema_json != null) self.saw_schema = true;
            for (self.steps) |st| {
                if (st.turn == req.turn and std.mem.eql(u8, st.participant, req.participant) and
                    std.mem.eql(u8, st.scope_path, req.scope_path)) break :blk st;
            }
            return .{ .payload = .{ .provider_error = "unscripted" } };
        };
        switch (step.reply) {
            .ok => |t| return self.ok(io, reply_alloc, t),
            .provider_error => |m| return .{ .payload = .{ .provider_error = m } },
            .timed_out => return .{ .payload = .timed_out },
            .uncertain => |m| return .{ .payload = .{ .uncertain = m } },
            .hold_ok => |t| {
                if (self.gate.?.park(io)) {
                    // Late allocation after cancellation: reclaimed with scratch.
                    _ = reply_alloc.dupe(u8, "late worker bytes") catch {};
                    return .{ .payload = .cancelled, .cancel_observed = true };
                }
                return self.ok(io, reply_alloc, t);
            },
            .hold_reply => |t| {
                const cancelled = self.gate.?.park(io);
                var reply = self.ok(io, reply_alloc, t);
                reply.cancel_observed = cancelled;
                return reply;
            },
            .ok_final => |t| {
                var reply = self.ok(io, reply_alloc, t);
                reply.continuable = false;
                return reply;
            },
        }
    }

    fn ok(self: *TestDriver, io: Io, reply_alloc: Allocator, text: []const u8) types.DriverReply {
        // Copy into scratch so ownership mirrors a live driver's read buffer.
        const raw = reply_alloc.dupe(u8, text) catch return .{ .payload = .{ .provider_error = "oom" } };
        if (self.ok_done.fetchAdd(1, .acq_rel) + 1 == self.ok_target) self.ok_event.set(io);
        return .{ .payload = .{ .ok = raw } };
    }

    pub fn close(self: *TestDriver, io: Io, _: *Handle, deadline: Io.Clock.Timestamp) error{ CloseFailed, CloseTimedOut, Canceled }!void {
        const canceled = if (io.checkCancel()) |_| false else |_| true;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (canceled) {
            self.close_saw_cancel = true;
            return error.Canceled;
        }
        self.closes += 1;
        if (self.fail_close) return error.CloseFailed;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.CloseTimedOut;
    }
};

const R = Run(TestDriver);
const bindings = [_]types.RoleBinding{ .{ .role = "critic" }, .{ .role = "editor" } };

const Score = struct { name: []const u8, score: u32 };

const Fixture = struct {
    insp: types.Inspection,
    res: std.heap.ArenaAllocator,

    fn init() Fixture {
        return .{ .insp = .init(testing.allocator), .res = .init(testing.allocator) };
    }
    fn deinit(f: *Fixture) void {
        f.res.deinit();
        f.insp.deinit();
    }
};

test "lazy sessions: unused session costs zero start/close; prose turn bypasses codec" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "writer", .turn = 1, .reply = .{ .ok = "Plain prose, not JSON {" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    {
        var root = try run.rootScope("root");
        defer root.deinit();
        try testing.expectEqualStrings("/root", root.path());
        _ = try root.session("critic", "idle");
        const w = try root.session("critic", "writer");
        const r = try root.generateText(w, .{ .prompt = "Write.", .result_alloc = f.res.allocator(), .max_corrections = 3 });
        try testing.expectEqualStrings("Plain prose, not JSON {", r.ok);
    }
    try testing.expectEqual(@as(u32, 1), drv.starts);
    try testing.expectEqual(@as(u32, 1), drv.closes);
    try testing.expectEqual(@as(u32, 1), drv.turns);
    try testing.expect(!drv.saw_schema);

    const t = f.insp.findTurn("/root", "writer").?;
    try testing.expectEqual(types.ReplyMode.prose, t.mode);
    try testing.expectEqual(@as(usize, 1), t.attempts.len);
    try testing.expectEqualStrings("Write.", t.attempts[0].prompt);
    try testing.expectEqualStrings("Plain prose, not JSON {", t.attempts[0].accepted_prose.?);
    try testing.expect(t.attempts[0].accepted_canonical_json == null);
    try testing.expect(t.attempts[0].rejected_raw == null);
}

test "pre-dispatch: InvalidRole, UnknownContextKey, PromptTooLarge, DuplicateContextKey do zero provider work" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{} };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings, .max_prompt_bytes = 32 });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();

    try testing.expectError(error.InvalidRole, root.session("ghost", "x"));
    try root.set("intent", "ship it");
    try testing.expectError(error.DuplicateContextKey, root.set("intent", "again"));
    const s = try root.session("critic", "c");
    const a = f.res.allocator();
    const big: [40]u8 = @splat('x');
    try testing.expectError(error.UnknownContextKey, root.generateText(s, .{ .prompt = "p", .context_keys = &.{"missing"}, .result_alloc = a }));
    try testing.expectError(error.PromptTooLarge, root.generateText(s, .{ .prompt = &big, .result_alloc = a }));
    try testing.expectError(error.PromptTooLarge, root.generateText(s, .{ .prompt = "p", .context_keys = &.{"intent"}, .result_alloc = a, .max_prompt_bytes = 8 }));
    try testing.expectEqual(@as(u32, 0), drv.starts);
    try testing.expectEqual(@as(u32, 0), drv.turns);
    try testing.expectEqual(@as(usize, 0), f.insp.turns().len);
}

test "subtree reachability, shadowing, SessionOutOfScope and SessionClosed after owner exit" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root/a", .participant = "p", .turn = 1, .reply = .{ .ok = "from grandchild" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    try root.set("intent", "v1");
    const a = f.res.allocator();

    var stash: R.Session = undefined;
    {
        var ca = try root.child("a");
        defer ca.deinit();
        try ca.set("intent", "v2");
        try testing.expectEqualStrings("v2", ca.get("intent").?);
        stash = try ca.session("critic", "p");

        var cb = try root.child("b");
        defer cb.deinit();
        try testing.expectEqualStrings("v1", cb.get("intent").?);
        try testing.expectError(error.SessionOutOfScope, cb.generateText(stash, .{ .prompt = "x", .result_alloc = a }));

        var g = try ca.child("g");
        defer g.deinit();
        try testing.expectEqualStrings("/root/a/g", g.path());
        try testing.expectEqualStrings("v2", g.get("intent").?);
        const r = try g.generateText(stash, .{ .prompt = "x", .context_keys = &.{"intent"}, .result_alloc = a });
        try testing.expectEqualStrings("from grandchild", r.ok);
        try testing.expectEqualStrings("x\n\n## intent\n\nv2", f.insp.findTurn("/root/a", "p").?.attempts[0].prompt);
    }
    try testing.expectError(error.SessionClosed, root.generateText(stash, .{ .prompt = "x", .result_alloc = a }));
    try testing.expectEqual(@as(u32, 1), drv.closes);
}

test "competing concurrent turn on the same session is rejected with SessionBusy" {
    var f = Fixture.init();
    defer f.deinit();
    const io = testing.io;
    var gate: types.HoldGate = .{};
    var drv: TestDriver = .{ .gate = &gate, .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .hold_ok = "done" } },
    } };
    var run = R.init(testing.allocator, io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    const s = try root.session("critic", "p");

    const Caller = struct {
        fn call(scope: *const R.Scope, sess: R.Session, alloc: Allocator) types.GenerateError!types.TurnResult([]const u8) {
            return scope.generateText(sess, .{ .prompt = "first", .result_alloc = alloc });
        }
    };
    var fut = try io.concurrent(Caller.call, .{ &root, s, f.res.allocator() });
    gate.waitEntered(io);
    try testing.expectError(error.SessionBusy, root.generateText(s, .{ .prompt = "second", .result_alloc = f.res.allocator() }));
    gate.open(io);
    const r = try fut.await(io);
    try testing.expectEqualStrings("done", r.ok);
    try testing.expectEqual(@as(u32, 1), drv.turns);
}

test "typed repair: invalid then valid on the same session keeps attempt-1 evidence, no raw bytes for accepted turn" {
    var f = Fixture.init();
    defer f.deinit();
    const bad = "{\"name\":\"x\"}";
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok = bad } },
        .{ .scope_path = "/root", .participant = "p", .turn = 2, .reply = .{ .ok = "{\"name\":\"ok\",\"score\":7}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var value: Score = undefined;
    {
        var root = try run.rootScope("root");
        defer root.deinit();
        const s = try root.session("critic", "p");
        const r = try root.generate(Score, s, .{ .prompt = "Rate.", .result_alloc = f.res.allocator(), .max_corrections = 1 });
        value = r.ok;
    }
    // Accepted value is independent of scratch, scope and session cleanup.
    try testing.expectEqualStrings("ok", value.name);
    try testing.expectEqual(@as(u32, 7), value.score);
    try testing.expectEqual(@as(u32, 1), drv.starts);
    try testing.expectEqual(@as(u32, 2), drv.turns);
    try testing.expect(drv.saw_schema);

    const t = f.insp.findTurn("/root", "p").?;
    try testing.expectEqual(types.Outcome.ok, t.final_outcome);
    try testing.expectEqual(@as(usize, 2), t.attempts.len);
    try testing.expectEqualStrings(bad, t.attempts[0].rejected_raw.?);
    try testing.expectEqual(codec.Reason.MissingKey, t.attempts[0].wire_diag.?.reason);
    try testing.expectEqual(@as(u32, 2), t.attempts[1].turn);
    try testing.expect(std.mem.startsWith(u8, t.attempts[1].prompt, "Rate.\n\nYour previous answer failed JSON validation (MissingKey"));
    try testing.expect(t.attempts[1].rejected_raw == null);
    try testing.expectEqualStrings("{\"name\":\"ok\",\"score\":7}", t.attempts[1].accepted_canonical_json.?);
}

test "exhausted correction halts at the bound with attributed wire failure" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok = "not json" } },
        .{ .scope_path = "/root", .participant = "p", .turn = 2, .reply = .{ .ok = "{\"name\":1}" } },
        .{ .scope_path = "/root", .participant = "p", .turn = 3, .reply = .{ .ok = "{\"name\":\"z\",\"score\":1}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    const s = try root.session("critic", "p");
    const r = try root.generate(Score, s, .{ .prompt = "Rate.", .result_alloc = f.res.allocator(), .max_corrections = 1 });
    const inv = r.invalid_output;
    try testing.expectEqual(types.InvalidKind.wire, inv.kind);
    try testing.expectEqual(@as(u8, 2), inv.attempts);
    try testing.expect(inv.wire_diag != null);
    try testing.expect(std.mem.indexOf(u8, inv.explanation, "$.name") != null);
    try testing.expectEqual(@as(u32, 2), drv.turns);
    const t = f.insp.findTurn("/root", "p").?;
    try testing.expectEqual(types.Outcome.invalid_output, t.final_outcome);
    for (t.attempts) |att| try testing.expect(att.rejected_raw != null and att.wire_diag != null);
}

test "codec resource error fails immediately without a corrective turn" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok = "{\"name\":\"long enough\",\"score\":1}" } },
        .{ .scope_path = "/root", .participant = "p", .turn = 2, .reply = .{ .ok = "{\"name\":\"z\",\"score\":1}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    const s = try root.session("critic", "p");
    try testing.expectError(error.OutOfMemory, root.generate(Score, s, .{
        .prompt = "Rate.",
        .result_alloc = testing.failing_allocator,
        .max_corrections = 3,
    }));
    try testing.expectEqual(@as(u32, 1), drv.turns);
    // The failed attempt is still inspectable (no diagnostic, no raw bytes).
    const t = f.insp.findTurn("/root", "p").?;
    try testing.expectEqual(types.Outcome.invalid_output, t.final_outcome);
    try testing.expectEqual(@as(usize, 1), t.attempts.len);
    try testing.expectEqualStrings("OutOfMemory", t.attempts[0].error_message.?);
    try testing.expect(t.attempts[0].wire_diag == null and t.attempts[0].rejected_raw == null);
    // Session is released and reusable after a local resource error.
    const r = try root.generate(Score, s, .{ .prompt = "Rate.", .result_alloc = f.res.allocator() });
    try testing.expectEqualStrings("z", r.ok.name);
}

const NameCheck = struct {
    want: []const u8,
    pub fn check(self: NameCheck, value: *const Score, alloc: Allocator) Allocator.Error!?[]const u8 {
        if (std.mem.eql(u8, value.name, self.want)) return null;
        return try std.fmt.allocPrint(alloc, "missing peer: {s}; unexpected: {s}", .{ self.want, value.name });
    }
};

test "coverage rejection retains evidence and is never auto-corrected" {
    var f = Fixture.init();
    defer f.deinit();
    const raw = "{\"name\":\"zed\",\"score\":3}";
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok = raw } },
        .{ .scope_path = "/root", .participant = "p", .turn = 2, .reply = .{ .ok = "{\"name\":\"codex\",\"score\":3}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    const s = try root.session("critic", "p");
    const r = try root.generateChecked(Score, s, .{ .prompt = "Review.", .result_alloc = f.res.allocator(), .max_corrections = 2 }, NameCheck{ .want = "codex" });
    try testing.expectEqual(types.InvalidKind.coverage, r.invalid_output.kind);
    try testing.expectEqual(@as(u8, 1), r.invalid_output.attempts);
    try testing.expect(r.invalid_output.wire_diag == null);
    try testing.expectEqualStrings("missing peer: codex; unexpected: zed", r.invalid_output.explanation);
    try testing.expectEqual(@as(u32, 1), drv.turns);
    const att = f.insp.findTurn("/root", "p").?.attempts[0];
    try testing.expectEqualStrings(raw, att.rejected_raw.?);
    try testing.expectEqualStrings("missing peer: codex; unexpected: zed", att.coverage_explanation.?);
    try testing.expect(att.accepted_canonical_json == null);
}

test "uncertain, provider_error and timed_out are honest and never retried" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "u", .turn = 1, .reply = .{ .uncertain = "disconnect after dispatch" } },
        .{ .scope_path = "/root", .participant = "e", .turn = 1, .reply = .{ .provider_error = "rate limited" } },
        .{ .scope_path = "/root", .participant = "t", .turn = 1, .reply = .timed_out },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    const ask: Ask = .{ .prompt = "Rate.", .result_alloc = f.res.allocator(), .max_corrections = 2 };
    const ru = try root.generate(Score, try root.session("critic", "u"), ask);
    try testing.expectEqualStrings("disconnect after dispatch", ru.uncertain);
    const re = try root.generate(Score, try root.session("critic", "e"), ask);
    try testing.expectEqualStrings("rate limited", re.provider_error);
    const rt = try root.generate(Score, try root.session("critic", "t"), ask);
    try testing.expectEqual(types.Outcome.timed_out, std.meta.activeTag(rt));
    try testing.expectEqual(@as(u32, 3), drv.turns);
    try testing.expectEqual(types.Outcome.uncertain, f.insp.findTurn("/root", "u").?.final_outcome);
}

test "cleanup errors are recorded without masking the accepted result" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .fail_close = true, .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok = "prose" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var text: []const u8 = undefined;
    {
        var root = try run.rootScope("root");
        defer root.deinit();
        const s = try root.session("critic", "p");
        text = (try root.generateText(s, .{ .prompt = "x", .result_alloc = f.res.allocator() })).ok;
    }
    try testing.expectEqualStrings("prose", text);
    const errs = f.insp.cleanupErrors();
    try testing.expectEqual(@as(usize, 1), errs.len);
    try testing.expectEqualStrings("/root", errs[0].scope_path);
    try testing.expectEqualStrings("p", errs[0].participant);
    try testing.expectEqualStrings("CloseFailed", errs[0].err_name);
}

const ReviewBody = struct {
    pub const Out = Score;
    /// Set if any child ever observes a sibling-local key.
    leaked: ?*std.atomic.Value(bool) = null,

    pub fn run(self: ReviewBody, scope: *R.Scope, index: usize, result_alloc: Allocator) types.GenerateError!types.TurnResult(Score) {
        const private_keys = [_][]const u8{ "private-0", "private-1", "private-2" };
        var buf: [16]u8 = undefined;
        try scope.set("mine", std.fmt.bufPrint(&buf, "value-{d}", .{index}) catch unreachable);
        try scope.set(private_keys[index], "secret");
        // Siblings run concurrently; none may ever see another's local key.
        for (private_keys, 0..) |key, i| {
            if (i != index and scope.get(key) != null) {
                if (self.leaked) |l| l.store(true, .release);
            }
        }
        const s = try scope.session("critic", "critic");
        return scope.generate(Score, s, .{ .prompt = "Review.", .context_keys = &.{ "intent", "mine" }, .result_alloc = result_alloc });
    }
};

test "fanOut: exhaustive concurrent children, stable shared snapshot, sibling isolation, all sessions closed" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root/a", .participant = "critic", .turn = 1, .reply = .{ .ok = "{\"name\":\"a\",\"score\":1}" } },
        .{ .scope_path = "/root/b", .participant = "critic", .turn = 1, .reply = .{ .ok = "not json" } },
        .{ .scope_path = "/root/c", .participant = "critic", .turn = 1, .reply = .{ .ok = "{\"name\":\"c\",\"score\":3}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    try root.set("intent", "ship");

    var leaked: std.atomic.Value(bool) = .init(false);
    var fo = try root.fanOut(ReviewBody, .{ .leaked = &leaked }, &.{ "a", "b", "c" });
    defer fo.deinit();
    try testing.expect(!fo.cancelled);
    try testing.expect(!leaked.load(.acquire));
    try testing.expect(root.get("private-0") == null);
    try testing.expectEqualStrings("a", (try fo.slots[0].result).ok.name);
    try testing.expectEqual(types.InvalidKind.wire, (try fo.slots[1].result).invalid_output.kind);
    try testing.expectEqual(@as(u32, 3), (try fo.slots[2].result).ok.score);
    try testing.expectEqualStrings("b", fo.slots[1].label);
    try testing.expectEqual(@as(u32, 3), drv.starts);
    try testing.expectEqual(@as(u32, 3), drv.closes);

    try testing.expectEqualStrings(
        "Review.\n\n## intent\n\nship\n\n## mine\n\nvalue-2",
        f.insp.findTurn("/root/c", "critic").?.attempts[0].prompt,
    );
    // Parent may write again after the join.
    try root.set("after", "fine");
}

test "fanOut cancellation waits for the held worker, keeps accepted results and frees late allocations" {
    var f = Fixture.init();
    defer f.deinit();
    const io = testing.io;
    var gate: types.HoldGate = .{};
    var drv: TestDriver = .{ .gate = &gate, .ok_target = 2, .steps = &.{
        .{ .scope_path = "/root/a", .participant = "critic", .turn = 1, .reply = .{ .ok = "{\"name\":\"alpha\",\"score\":1}" } },
        .{ .scope_path = "/root/b", .participant = "critic", .turn = 1, .reply = .{ .ok = "{\"name\":\"beta\",\"score\":2}" } },
        .{ .scope_path = "/root/c", .participant = "critic", .turn = 1, .reply = .{ .hold_ok = "{\"name\":\"never\",\"score\":3}" } },
    } };
    var run = R.init(testing.allocator, io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();

    const Obs = struct {
        cancelled: bool = false,
        ok_names: [2][8]u8 = undefined,
        ok_count: usize = 0,
        held_cancelled: bool = false,
    };
    const Flow = struct {
        fn flow(r: *R, obs: *Obs) error{ Canceled, OutOfMemory, DuplicateContextKey, ConcurrencyUnavailable }!void {
            var root = try r.rootScope("root");
            defer root.deinit();
            try root.set("intent", "ship");
            var fo = try root.fanOut(ReviewBody, .{}, &.{ "a", "b", "c" });
            defer fo.deinit();
            obs.cancelled = fo.cancelled;
            // Read accepted results after every child scope has been cleaned up.
            for (fo.slots) |slot| {
                const res = slot.result catch continue;
                switch (res) {
                    .ok => |v| {
                        @memcpy(obs.ok_names[obs.ok_count][0..v.name.len], v.name);
                        obs.ok_count += 1;
                    },
                    .cancelled => obs.held_cancelled = true,
                    else => {},
                }
            }
            if (fo.cancelled) return error.Canceled;
        }
    };
    const Helper = struct {
        fn help(h_io: Io, g: *types.HoldGate, returned: *std.atomic.Value(bool), premature: *std.atomic.Value(bool)) void {
            g.waitCancelObserved(h_io);
            // The cancelling caller must still be blocked on the held worker.
            if (returned.load(.acquire)) premature.store(true, .release);
            g.open(h_io);
        }
    };

    var obs: Obs = .{};
    var returned: std.atomic.Value(bool) = .init(false);
    var premature: std.atomic.Value(bool) = .init(false);

    var fut = try io.concurrent(Flow.flow, .{ &run, &obs });
    gate.waitEntered(io);
    drv.ok_event.waitUncancelable(io);
    var helper = try io.concurrent(Helper.help, .{ io, &gate, &returned, &premature });
    const outcome = fut.cancel(io);
    returned.store(true, .release);
    helper.await(io);

    try testing.expectError(error.Canceled, outcome);
    try testing.expect(!premature.load(.acquire));
    try testing.expect(obs.cancelled);
    try testing.expect(obs.held_cancelled);
    try testing.expectEqual(@as(usize, 2), obs.ok_count);
    try testing.expectEqualStrings("alpha", obs.ok_names[0][0..5]);
    try testing.expectEqualStrings("beta", obs.ok_names[1][0..4]);
    // Every started session was closed despite cancellation (protection blocked).
    try testing.expectEqual(@as(u32, 3), drv.starts);
    try testing.expectEqual(@as(u32, 3), drv.closes);
    try testing.expect(!drv.close_saw_cancel);
    try testing.expectEqual(types.Outcome.cancelled, f.insp.findTurn("/root/c", "critic").?.final_outcome);
}

// ---------------------------------------------------------------------------
// Polish: cross-run guard, pending cancellation, re-arm on every exit path,
// resource-error evidence, and non-continuable sessions.
// ---------------------------------------------------------------------------

test "a session from another run is SessionOutOfScope before any provider work" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok = "mine" } },
    } };
    var run_a = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run_a.deinit();
    var run_b = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run_b.deinit();
    var root_a = try run_a.rootScope("root");
    defer root_a.deinit();
    var root_b = try run_b.rootScope("root");
    defer root_b.deinit();
    // Same scope id and path in both runs: only the owning run tells them apart.
    try testing.expectEqual(root_a.id, root_b.id);

    const s = try root_a.session("critic", "p");
    const ask: Ask = .{ .prompt = "x", .result_alloc = f.res.allocator() };
    try testing.expectError(error.SessionOutOfScope, root_b.generateText(s, ask));
    try testing.expectEqual(@as(u32, 0), drv.starts);
    try testing.expectEqual(@as(u32, 0), drv.turns);
    try testing.expectEqual(@as(usize, 0), f.insp.turns().len);
    // Untouched and still usable from its own run.
    try testing.expectEqualStrings("mine", (try root_a.generateText(s, ask)).ok);
}

const PendingCancel = struct {
    entered: Io.Event = .unset,
    never: Io.Event = .unset,
    fresh: ?types.Outcome = null,
    warm: ?types.Outcome = null,
    still_pending: bool = false,
    failed: ?anyerror = null,

    fn flow(r: *R, st: *PendingCancel, alloc: Allocator) void {
        st.body(r, alloc) catch |err| {
            st.failed = err;
        };
    }

    fn body(st: *PendingCancel, r: *R, alloc: Allocator) !void {
        const io = r.io;
        var root = try r.rootScope("root");
        defer root.deinit();
        const warm = try root.session("critic", "warm");
        const fresh = try root.session("critic", "fresh");
        _ = (try root.generateText(warm, .{ .prompt = "Warm.", .result_alloc = alloc })).ok;

        st.entered.set(io);
        // Consume the cancellation here and re-arm it, so it is pending (but
        // not yet observed by the runtime) when the next turns are issued.
        st.never.wait(io) catch |err| switch (err) {
            error.Canceled => io.recancel(),
        };
        st.fresh = std.meta.activeTag(try root.generateText(fresh, .{ .prompt = "Fresh.", .result_alloc = alloc }));
        st.warm = std.meta.activeTag(try root.generate(Score, warm, .{ .prompt = "Again.", .result_alloc = alloc }));
        st.still_pending = if (io.checkCancel()) |_| false else |_| true;
    }
};

test "pending cancellation skips driver.start and driver.turn, records .cancelled, stays pending" {
    var f = Fixture.init();
    defer f.deinit();
    const io = testing.io;
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "warm", .turn = 1, .reply = .{ .ok = "hello" } },
        .{ .scope_path = "/root", .participant = "warm", .turn = 2, .reply = .{ .ok = "{\"name\":\"n\",\"score\":1}" } },
        .{ .scope_path = "/root", .participant = "fresh", .turn = 1, .reply = .{ .ok = "never sent" } },
    } };
    var run = R.init(testing.allocator, io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();

    var st: PendingCancel = .{};
    var fut = try io.concurrent(PendingCancel.flow, .{ &run, &st, f.res.allocator() });
    st.entered.waitUncancelable(io);
    fut.cancel(io);

    try testing.expect(st.failed == null);
    try testing.expectEqual(types.Outcome.cancelled, st.fresh.?);
    try testing.expectEqual(types.Outcome.cancelled, st.warm.?);
    try testing.expect(st.still_pending);
    // Only the warm-up turn reached the driver; the fresh session never started.
    try testing.expectEqual(@as(u32, 1), drv.starts);
    try testing.expectEqual(@as(u32, 1), drv.turns);
    try testing.expectEqual(@as(u32, 1), drv.closes);

    const turns = f.insp.turns();
    try testing.expectEqual(@as(usize, 3), turns.len);
    try testing.expectEqualStrings("fresh", turns[1].participant);
    try testing.expectEqual(types.Outcome.cancelled, turns[1].final_outcome);
    try testing.expectEqual(@as(usize, 1), turns[1].attempts.len);
    try testing.expectEqual(types.Outcome.cancelled, turns[1].attempts[0].outcome);
    try testing.expectEqualStrings("Fresh.", turns[1].attempts[0].prompt);
    try testing.expectEqualStrings("warm", turns[2].participant);
    try testing.expectEqual(types.ReplyMode.typed, turns[2].mode);
    try testing.expectEqual(types.Outcome.cancelled, turns[2].final_outcome);
    try testing.expectEqual(@as(u32, 2), turns[2].attempts[0].turn);
}

const HeldFlow = struct {
    err: ?anyerror = null,
    outcome: ?types.Outcome = null,
    rearmed: bool = false,

    fn flow(r: *R, st: *HeldFlow, alloc: Allocator, max_corrections: u8) void {
        const io = r.io;
        var root = r.rootScope("root") catch |err| {
            st.err = err;
            return;
        };
        defer root.deinit();
        const s = root.session("critic", "p") catch |err| {
            st.err = err;
            return;
        };
        if (root.generate(Score, s, .{ .prompt = "Rate.", .result_alloc = alloc, .max_corrections = max_corrections })) |res| {
            st.outcome = std.meta.activeTag(res);
        } else |err| st.err = err;
        st.rearmed = if (io.checkCancel()) |_| false else |_| true;
    }

    fn openOnCancel(io: Io, gate: *types.HoldGate) void {
        gate.waitCancelObserved(io);
        gate.open(io);
    }

    /// Runs `flow` in a worker, cancels it while the driver holds the turn,
    /// and joins it after the driver observed the cancellation.
    fn cancelWhileHeld(r: *R, gate: *types.HoldGate, alloc: Allocator, max_corrections: u8) !HeldFlow {
        const io = r.io;
        var st: HeldFlow = .{};
        var fut = try io.concurrent(flow, .{ r, &st, alloc, max_corrections });
        errdefer {
            gate.open(io);
            fut.cancel(io);
        }
        gate.waitEntered(io);
        var helper = try io.concurrent(openOnCancel, .{ io, gate });
        fut.cancel(io);
        helper.await(io);
        return st;
    }
};

test "driver-observed cancellation is re-armed even when decode fails with a resource error" {
    var f = Fixture.init();
    defer f.deinit();
    var gate: types.HoldGate = .{};
    var drv: TestDriver = .{ .gate = &gate, .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .hold_reply = "{\"name\":\"alpha\",\"score\":1}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();

    const st = try HeldFlow.cancelWhileHeld(&run, &gate, testing.failing_allocator, 2);
    try testing.expectEqual(@as(?anyerror, error.OutOfMemory), st.err);
    try testing.expect(st.rearmed);
    try testing.expectEqual(@as(u32, 1), drv.turns);
    try testing.expectEqual(@as(u32, 1), drv.closes);
    try testing.expect(!drv.close_saw_cancel);
    const t = f.insp.findTurn("/root", "p").?;
    try testing.expectEqual(@as(usize, 1), t.attempts.len);
    try testing.expectEqualStrings("OutOfMemory", t.attempts[0].error_message.?);
}

test "cancellation observed on an invalid answer stops correction before the next dispatch" {
    var f = Fixture.init();
    defer f.deinit();
    var gate: types.HoldGate = .{};
    var drv: TestDriver = .{ .gate = &gate, .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .hold_reply = "not json" } },
        .{ .scope_path = "/root", .participant = "p", .turn = 2, .reply = .{ .ok = "{\"name\":\"z\",\"score\":1}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();

    const st = try HeldFlow.cancelWhileHeld(&run, &gate, f.res.allocator(), 2);
    try testing.expect(st.err == null);
    try testing.expectEqual(types.Outcome.cancelled, st.outcome.?);
    try testing.expect(st.rearmed);
    try testing.expectEqual(@as(u32, 1), drv.turns);

    const t = f.insp.findTurn("/root", "p").?;
    try testing.expectEqual(types.Outcome.cancelled, t.final_outcome);
    try testing.expectEqual(@as(usize, 2), t.attempts.len);
    try testing.expectEqualStrings("not json", t.attempts[0].rejected_raw.?);
    try testing.expect(t.attempts[0].wire_diag != null);
    try testing.expectEqual(types.Outcome.cancelled, t.attempts[1].outcome);
    try testing.expectEqual(@as(u32, 2), t.attempts[1].turn);
    try testing.expect(std.mem.startsWith(u8, t.attempts[1].prompt, "Rate.\n\nYour previous answer failed JSON validation"));
}

test "resource error on a repair attempt keeps the earlier wire evidence and its own attempt" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok = "not json" } },
        .{ .scope_path = "/root", .participant = "p", .turn = 2, .reply = .{ .ok = "{\"name\":\"repaired\",\"score\":2}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    const s = try root.session("critic", "p");
    // The wire failure allocates nothing from result_alloc while a correction
    // remains, so the first allocation is the repaired value's decode.
    try testing.expectError(error.OutOfMemory, root.generate(Score, s, .{
        .prompt = "Rate.",
        .result_alloc = testing.failing_allocator,
        .max_corrections = 1,
    }));
    try testing.expectEqual(@as(u32, 2), drv.turns);

    const t = f.insp.findTurn("/root", "p").?;
    try testing.expectEqual(types.Outcome.invalid_output, t.final_outcome);
    try testing.expectEqual(@as(usize, 2), t.attempts.len);
    try testing.expectEqualStrings("not json", t.attempts[0].rejected_raw.?);
    try testing.expect(t.attempts[0].wire_diag != null);
    try testing.expectEqual(@as(u32, 2), t.attempts[1].turn);
    try testing.expectEqualStrings("OutOfMemory", t.attempts[1].error_message.?);
    try testing.expect(t.attempts[1].wire_diag == null and t.attempts[1].rejected_raw == null);
    try testing.expect(std.mem.indexOf(u8, t.attempts[1].prompt, "Your previous answer failed") != null);
}

test "a wire failure on a non-continuable session halts with zero corrective turns" {
    var f = Fixture.init();
    defer f.deinit();
    var drv: TestDriver = .{ .steps = &.{
        .{ .scope_path = "/root", .participant = "p", .turn = 1, .reply = .{ .ok_final = "not json" } },
        .{ .scope_path = "/root", .participant = "p", .turn = 2, .reply = .{ .ok = "{\"name\":\"z\",\"score\":1}" } },
    } };
    var run = R.init(testing.allocator, testing.io, &drv, &f.insp, .{ .bindings = &bindings });
    defer run.deinit();
    var root = try run.rootScope("root");
    defer root.deinit();
    const s = try root.session("critic", "p");
    const r = try root.generate(Score, s, .{ .prompt = "Rate.", .result_alloc = f.res.allocator(), .max_corrections = 3 });
    try testing.expectEqual(types.InvalidKind.wire, r.invalid_output.kind);
    try testing.expectEqual(@as(u8, 1), r.invalid_output.attempts);
    try testing.expect(r.invalid_output.wire_diag != null);
    try testing.expectEqual(@as(u32, 1), drv.turns);
    const t = f.insp.findTurn("/root", "p").?;
    try testing.expectEqual(@as(usize, 1), t.attempts.len);
    try testing.expectEqualStrings("not json", t.attempts[0].rejected_raw.?);
}

test "fanOut cancels and joins started workers with zero leaks on ConcurrencyUnavailable" {
    var f = Fixture.init();
    defer f.deinit();

    var threaded: Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const limited_io = threaded.io();

    var gate: types.HoldGate = .{};
    var drv: TestDriver = .{
        .gate = &gate,
        .steps = &.{
            .{ .scope_path = "/root/a", .participant = "a", .turn = 1, .reply = .{ .hold_ok = "late-a" } },
            .{ .scope_path = "/root/b", .participant = "b", .turn = 1, .reply = .{ .ok = "never-b" } },
        },
    };
    var wf_run = R.init(testing.allocator, limited_io, &drv, &f.insp, .{ .bindings = &bindings });
    defer wf_run.deinit();
    var root = try wf_run.rootScope("root");
    defer root.deinit();

    // If branch `a` enters `gate.park` before `defer group.cancel` runs,
    // unblock it as soon as it observes cancellation. If branch `a` is
    // cancelled before `gate.park`, `defer releaser.cancel` ends cleanly.
    const Releaser = struct {
        fn run(g: *types.HoldGate, target_io: Io, wait_io: Io) Io.Cancelable!void {
            try g.cancel_observed.wait(wait_io);
            g.open(target_io);
        }
    };
    var releaser = try testing.io.concurrent(Releaser.run, .{ &gate, limited_io, testing.io });
    defer {
        gate.open(limited_io);
        _ = releaser.cancel(testing.io) catch {};
    }

    const labels = [_][]const u8{ "a", "b" };
    const Body = struct {
        pub const Out = []const u8;
        pub fn run(_: @This(), scope: *R.Scope, i: usize, res: Allocator) types.GenerateError!types.TurnResult([]const u8) {
            const s = try scope.session("critic", labels[i]);
            return scope.generateText(s, .{ .prompt = "go", .result_alloc = res });
        }
    };

    try testing.expectError(error.ConcurrencyUnavailable, root.fanOut(Body, .{}, &labels));
    try testing.expectEqual(drv.starts, drv.closes);
}
