//! `Workflow(Driver, Sink)`: runs, lexical scopes, sessions, and typed turns.
//!
//! Ownership and concurrency:
//!
//! - One `Run` owns one arena. Scope and session headers, context values, paths, and (by
//!   default) turn results live there until `Run.deinit`, so values returned out of a
//!   `defer child.close()` block never dangle, and closed headers stay readable as
//!   tombstones that turn post-close misuse into a clear contract violation.
//! - Scopes are owner-only: the code that `enter`s a scope `close`s it. `close()` blocks
//!   cancellation and tears down owned children and started sessions in reverse creation
//!   order under one shared monotonic deadline. Teardown problems are aggregated on the
//!   `Run` as `CloseError`s and never mask a turn outcome.
//! - A single `std.Io.Mutex` guards all run state (arena, journal, counters). Driver turns
//!   run outside the lock.
//! - Operational failures are Zig errors. Caller contract violations (ended scope, closed
//!   or busy session, out-of-scope session, duplicate or unknown context key, unbound role)
//!   are always-on panics that first log a `contract_violation` row to `run.jsonl`.

const std = @import("std");
const codec = @import("codec");
const shared = @import("../types.zig");
const types = @import("types.zig");
const journal = @import("journal.zig");
const driver = @import("driver.zig");

const Allocator = std.mem.Allocator;
const Journal = journal.Journal;

/// Total attempts per typed turn, including the first (so at most two repair turns).
pub const max_attempts: u32 = 3;

pub fn Workflow(comptime D: type, comptime Sink: type) type {
    comptime driver.requireDriver(D);

    return struct {
        const W = @This();

        pub const Driver = D;

        pub const InitError = Allocator.Error || journal.CreateError || types.JournalError;
        pub const EnterError = Allocator.Error || types.JournalError;
        pub const SetError = Allocator.Error || types.JournalError;
        pub const SetJsonError = SetError || error{ InvalidText, NonFinite, DepthLimit, DuplicateKey, MaxItemsExceeded };
        pub const SessionError = types.OpenError || types.JournalError;

        // ====================================================================
        // Run
        // ====================================================================

        pub const Run = struct {
            gpa: Allocator,
            io: std.Io,
            driver: *D,
            sink: Sink,
            run_id: []const u8,
            workdir: []const u8,
            roles: []const types.RoleBinding,
            max_prompt_bytes: usize,
            close_timeout_ms: u64,

            mutex: std.Io.Mutex = .init,
            arena: std.heap.ArenaAllocator,
            journal: Journal,
            root_scope: *Scope = undefined,
            usage_counters: UsageCounters = .{},
            turns: u64 = 0,
            close_errors: std.ArrayList(types.CloseError) = .empty,
            close_error_count: u64 = 0,
            outcome: ?types.RunOutcome = null,

            /// Creates `<evidence_dir>/run.jsonl` exclusively and opens the root scope.
            /// `driver` and `sink` are borrowed for the life of the run.
            pub fn init(gpa: Allocator, io: std.Io, drv: *D, opts: types.RunOptions, sink: Sink) InitError!*Run {
                const self = try gpa.create(Run);
                errdefer gpa.destroy(self);

                self.* = .{
                    .gpa = gpa,
                    .io = io,
                    .driver = drv,
                    .sink = sink,
                    .run_id = undefined,
                    .workdir = undefined,
                    .roles = undefined,
                    .max_prompt_bytes = opts.max_prompt_bytes,
                    .close_timeout_ms = opts.close_timeout_ms,
                    .arena = .init(gpa),
                    .journal = try Journal.create(gpa, io, opts.evidence_dir),
                };
                errdefer self.arena.deinit();
                errdefer self.journal.discard(io);

                // Contract checks run after the journal exists so violations are on record.
                self.validateOptions(opts);

                const a = self.arena.allocator();
                self.run_id = try a.dupe(u8, opts.run_id);
                self.workdir = try a.dupe(u8, opts.workdir);
                self.roles = try dupeRoles(a, opts.roles);

                const top = try a.create(Scope);
                top.* = .{ .run = self, .parent = null, .path = "root" };
                self.root_scope = top;

                const role_rows = try a.alloc(journal.RoleRow, self.roles.len);
                for (self.roles, role_rows) |b, *row| {
                    row.* = .{
                        .role = b.role,
                        .provider = b.provider,
                        .model = b.model,
                        .effort = b.effort,
                        .access = b.access,
                        .idle_timeout_ms = b.idle_timeout_ms,
                        .host = b.host,
                    };
                }
                try self.journal.appendRequired(io, .{ .run_started = .{
                    .run_id = self.run_id,
                    .evidence_dir = opts.evidence_dir,
                    .workdir = self.workdir,
                    .roles = role_rows,
                } }, null);
                try self.journal.appendRequired(io, .{ .scope_began = .{ .scope = top.path } }, null);
                return self;
            }

            /// Records `.aborted` if `finish` was never called, then frees everything.
            pub fn deinit(self: *Run) void {
                if (self.outcome == null) self.finish(.aborted);
                const gpa = self.gpa;
                self.journal.close(self.io);
                self.arena.deinit();
                gpa.destroy(self);
            }

            pub fn root(self: *Run) *Scope {
                return self.root_scope;
            }

            /// Closes the root scope (LIFO teardown of everything still open) and records the
            /// run verdict with aggregate usage. Results stay valid until `deinit`.
            pub fn finish(self: *Run, outcome: types.RunOutcome) void {
                self.lock();
                if (self.outcome != null) self.misuseLocked("RunFinished: finish called twice on run {s}", .{self.run_id});
                self.unlock();

                self.root_scope.closeUntil(deadlineAfter(self.io, self.close_timeout_ms));

                self.lock();
                defer self.unlock();
                self.outcome = outcome;
                self.journal.appendBestEffort(self.io, .{ .run_ended = .{
                    .run_id = self.run_id,
                    .outcome = outcome,
                    .usage = self.usage_counters.view(),
                    .turns = self.turns,
                    .close_error_count = self.close_error_count,
                } }, null);
            }

            /// Billed usage across every dispatched attempt so far.
            pub fn usage(self: *Run) types.Usage {
                self.lock();
                defer self.unlock();
                return self.usage_counters.view();
            }

            /// Session teardown problems recorded so far.
            pub fn closeErrors(self: *Run) []const types.CloseError {
                self.lock();
                defer self.unlock();
                return self.close_errors.items;
            }

            /// Path of this run's `run.jsonl`.
            pub fn journalPath(self: *const Run) []const u8 {
                return self.journal.path;
            }

            fn lock(self: *Run) void {
                self.mutex.lockUncancelable(self.io);
            }

            fn unlock(self: *Run) void {
                self.mutex.unlock(self.io);
            }

            fn validateOptions(self: *Run, opts: types.RunOptions) void {
                self.lock();
                defer self.unlock();
                if (opts.run_id.len == 0) self.misuseLocked("InvalidRunOptions: run_id is empty", .{});
                if (opts.workdir.len == 0) self.misuseLocked("InvalidRunOptions: workdir is empty", .{});
                for (opts.roles, 0..) |b, i| {
                    if (b.role.len == 0) self.misuseLocked("InvalidRoleBinding: role {d} has an empty name", .{i});
                    if (b.model.len == 0) self.misuseLocked("InvalidRoleBinding: role {s} has an empty model", .{b.role});
                    for (opts.roles[0..i]) |prev| {
                        if (std.mem.eql(u8, prev.role, b.role)) {
                            self.misuseLocked("DuplicateRole: role {s} is bound twice", .{b.role});
                        }
                    }
                }
            }

            fn findRole(self: *const Run, role: []const u8) ?*const types.RoleBinding {
                for (self.roles) |*b| {
                    if (std.mem.eql(u8, b.role, role)) return b;
                }
                return null;
            }

            fn misuse(self: *Run, comptime fmt: []const u8, args: anytype) noreturn {
                self.lock();
                self.misuseLocked(fmt, args);
            }

            /// Logs a `contract_violation` row, then panics. Caller holds the lock.
            fn misuseLocked(self: *Run, comptime fmt: []const u8, args: anytype) noreturn {
                var buf: [1024]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
                self.journal.appendBestEffort(self.io, .{ .contract_violation = .{ .message = msg } }, null);
                @panic(msg);
            }

            /// Records one teardown problem. Caller holds the lock.
            fn recordCloseErrorLocked(self: *Run, session: []const u8, kind: types.CloseErrorKind, message: ?[]const u8) void {
                self.close_error_count += 1;
                const a = self.arena.allocator();
                const msg_copy: ?[]const u8 = if (message) |m| a.dupe(u8, m) catch null else null;
                self.close_errors.append(a, .{ .session = session, .kind = kind, .message = msg_copy }) catch {};
            }
        };

        // ====================================================================
        // Scope
        // ====================================================================

        pub const Scope = struct {
            run: *Run,
            parent: ?*Scope,
            path: []const u8,
            ended: bool = false,
            outcome: types.ScopeOutcome = .ok,
            failure: ?[]const u8 = null,
            /// Turns in flight that render this scope or run on a session it owns.
            active_turns: u32 = 0,
            values: std.ArrayList(Value) = .empty,
            /// Children and sessions in creation order (closed in reverse).
            owned: std.ArrayList(Owned) = .empty,
            child_counters: std.ArrayList(Counter) = .empty,
            session_counters: std.ArrayList(Counter) = .empty,

            const Value = struct { key: []const u8, value: []const u8 };
            const Owned = union(enum) { scope: *Scope, session: *Session };
            const Counter = struct { name: []const u8, count: u32 };

            /// Opens a child scope with path `<parent>/<name>.<n>`. Pair with `defer child.close()`.
            pub fn enter(self: *Scope, comptime name: []const u8) EnterError!*Scope {
                comptime checkScopeName(name);
                return self.enterRuntime(name);
            }

            fn enterRuntime(self: *Scope, name: []const u8) EnterError!*Scope {
                const run = self.run;
                run.lock();
                defer run.unlock();
                self.requireOpenLocked("enter");

                const a = run.arena.allocator();
                const counter = try findCounter(&self.child_counters, a, name);
                const ordinal = counter.count + 1;
                const path = try std.fmt.allocPrint(a, "{s}/{s}.{d}", .{ self.path, name, ordinal });
                const child = try a.create(Scope);
                child.* = .{ .run = run, .parent = self, .path = path };
                try self.owned.ensureUnusedCapacity(a, 1);

                try run.journal.appendRequired(run.io, .{ .scope_began = .{ .scope = path, .parent = self.path } }, null);
                counter.count = ordinal;
                self.owned.appendAssumeCapacity(.{ .scope = child });
                return child;
            }

            /// Sets a context value visible to this scope and its descendants. Each key may be
            /// set once per scope; revise a value by shadowing it in a child scope.
            pub fn set(self: *Scope, comptime key: []const u8, value: []const u8) SetError!void {
                comptime checkKey(key);
                return self.setRuntime(key, value);
            }

            /// Encodes `value` with `Codec(@TypeOf(value))` and sets it as context.
            pub fn setJson(self: *Scope, comptime key: []const u8, value: anytype) SetJsonError!void {
                comptime checkKey(key);
                var buf: std.Io.Writer.Allocating = .init(self.run.gpa);
                defer buf.deinit();
                codec.Codec(@TypeOf(value)).encode(&buf.writer, value) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                    else => |e| return e,
                };
                return self.setRuntime(key, buf.written());
            }

            fn setRuntime(self: *Scope, key: []const u8, value: []const u8) SetError!void {
                const run = self.run;
                run.lock();
                defer run.unlock();
                self.requireOpenLocked("set");
                for (self.values.items) |v| {
                    if (std.mem.eql(u8, v.key, key)) {
                        run.misuseLocked("DuplicateContextKey: {s} is already set in {s}", .{ key, self.path });
                    }
                }

                const a = run.arena.allocator();
                const copy = try a.dupe(u8, value);
                try self.values.ensureUnusedCapacity(a, 1);

                const preview = try shared.sanitizeBoundUtf8(run.gpa, value, journal.max_excerpt_bytes);
                defer run.gpa.free(preview);
                try run.journal.appendRequired(run.io, .{ .value_set = .{
                    .scope = self.path,
                    .key = key,
                    .bytes = value.len,
                    .value = preview,
                    .truncated = !std.mem.eql(u8, preview, value),
                } }, null);
                self.values.appendAssumeCapacity(.{ .key = key, .value = copy });
            }

            /// Nearest-wins lookup of a visible context value (borrowed from the `Run` arena).
            pub fn get(self: *Scope, key: []const u8) ?[]const u8 {
                const run = self.run;
                run.lock();
                defer run.unlock();
                self.requireOpenLocked("get");
                var cur: ?*Scope = self;
                while (cur) |s| : (cur = s.parent) {
                    var i = s.values.items.len;
                    while (i > 0) {
                        i -= 1;
                        if (std.mem.eql(u8, s.values.items[i].key, key)) return s.values.items[i].value;
                    }
                }
                return null;
            }

            /// Creates a session for `role`, owned by this scope, at `<scope>/<role>.<n>`.
            pub fn session(self: *Scope, role: []const u8, opts: types.SessionOptions) SessionError!*Session {
                const run = self.run;
                run.lock();
                defer run.unlock();
                self.requireOpenLocked("session");
                const binding = run.findRole(role) orelse
                    run.misuseLocked("UnboundRole: no binding for role {s} in {s}", .{ role, self.path });

                const a = run.arena.allocator();
                const counter = try findCounter(&self.session_counters, a, binding.role);
                const ordinal = counter.count + 1;
                const path = try std.fmt.allocPrint(a, "{s}/{s}.{d}", .{ self.path, binding.role, ordinal });
                const workdir = if (opts.workdir) |w| try a.dupe(u8, w) else run.workdir;
                const sess = try a.create(Session);
                try self.owned.ensureUnusedCapacity(a, 1);

                var inner = try run.driver.openSession(run.gpa, run.io, .{
                    .role = binding.role,
                    .path = path,
                    .binding = binding.*,
                    .workdir = workdir,
                });
                errdefer run.driver.deinitSession(&inner);

                try run.journal.appendRequired(run.io, .{ .session_created = .{
                    .session = path,
                    .scope = self.path,
                    .role = binding.role,
                    .provider = binding.provider,
                    .model = binding.model,
                    .effort = binding.effort,
                    .access = binding.access,
                    .workdir = workdir,
                    .idle_timeout_ms = binding.idle_timeout_ms,
                } }, null);

                sess.* = .{
                    .run = run,
                    .owner = self,
                    .binding = binding,
                    .path = path,
                    .workdir = workdir,
                    .inner = inner,
                };
                counter.count = ordinal;
                self.owned.appendAssumeCapacity(.{ .session = sess });
                return sess;
            }

            /// Records a failed verdict for this scope (written as `scope_ended` on close).
            pub fn fail(self: *Scope, reason: []const u8) void {
                const run = self.run;
                run.lock();
                defer run.unlock();
                self.requireOpenLocked("fail");
                self.outcome = .failed;
                self.failure = run.arena.allocator().dupe(u8, reason) catch "(reason lost: out of memory)";
            }

            /// Closes this scope: blocks cancellation, tears down owned children and started
            /// sessions in reverse creation order under one shared deadline, and records the
            /// scope verdict. The root scope is closed by `Run.finish`.
            pub fn close(self: *Scope) void {
                if (self.parent == null) self.run.misuse("RootScope: the root scope is closed by Run.finish", .{});
                self.closeUntil(deadlineAfter(self.run.io, self.run.close_timeout_ms));
            }

            fn closeUntil(self: *Scope, deadline: std.Io.Timestamp) void {
                const run = self.run;
                const io = run.io;
                const prev = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(prev);

                run.lock();
                self.requireOpenLocked("close");
                if (self.active_turns != 0) {
                    run.misuseLocked("ScopeBusy: close of {s} with {d} active turn(s)", .{ self.path, self.active_turns });
                }
                self.ended = true;
                run.unlock();

                var i = self.owned.items.len;
                while (i > 0) {
                    i -= 1;
                    switch (self.owned.items[i]) {
                        .scope => |child| if (!child.isEnded()) child.closeUntil(deadline),
                        .session => |sess| sess.closeUntil(deadline),
                    }
                }

                run.lock();
                defer run.unlock();
                run.journal.appendBestEffort(io, .{ .scope_ended = .{
                    .scope = self.path,
                    .outcome = self.outcome,
                    .failure = self.failure,
                } }, null);
            }

            fn isEnded(self: *Scope) bool {
                self.run.lock();
                defer self.run.unlock();
                return self.ended;
            }

            fn requireOpenLocked(self: *Scope, comptime op: []const u8) void {
                if (self.ended) self.run.misuseLocked("ScopeEnded: " ++ op ++ " on ended scope {s}", .{self.path});
            }

            /// True when `self` is `ancestor` or one of its descendants.
            fn isWithin(self: *const Scope, ancestor: *const Scope) bool {
                var cur: ?*const Scope = self;
                while (cur) |s| : (cur = s.parent) {
                    if (s == ancestor) return true;
                }
                return false;
            }
        };

        // ====================================================================
        // Session
        // ====================================================================

        pub const Session = struct {
            run: *Run,
            owner: *Scope,
            binding: *const types.RoleBinding,
            path: []const u8,
            workdir: []const u8,
            inner: D.Session,
            generation: u32 = 0,
            /// At least one turn reached the provider (teardown must release it).
            started: bool = false,
            busy: bool = false,
            uncertain: bool = false,
            closed: bool = false,

            /// Runs one prose turn. `scope` is the active scope: its visible context is
            /// rendered after `text`, and the turn is attributed to it.
            pub fn prompt(self: *Session, scope: *Scope, comptime text: []const u8, opts: types.TurnOptions) types.TurnError![]const u8 {
                comptime checkPrompt(text);
                return self.promptRuntime(scope, text, opts);
            }

            /// Runs one typed turn: forwards the `Codec(T)` schema, records billed usage, then
            /// decodes `T`. Wire rejections on a continuable session get concise repair turns
            /// (at most `max_attempts` attempts in total).
            pub fn generate(self: *Session, comptime T: type, scope: *Scope, comptime text: []const u8, opts: types.TurnOptions) types.TurnError!T {
                comptime checkPrompt(text);
                return self.generateTyped(T, scope, text, opts);
            }

            fn promptRuntime(self: *Session, scope: *Scope, text: []const u8, opts: types.TurnOptions) types.TurnError![]const u8 {
                var turn = try Turn.begin(self, scope, text, opts, null, null);
                defer turn.deinit();

                var report = try turn.dispatch(1, turn.base_prompt);
                defer report.deinit();

                const output = switch (report.outcome) {
                    .completed => |c| c.output,
                    else => return turn.failReport(&report),
                };
                const result = turn.dupeResult(output) catch
                    return turn.fail(.@"error", "OutOfMemory", report.interruption, error.OutOfMemory);
                turn.succeed(&report, null, output);
                return result;
            }

            fn generateTyped(self: *Session, comptime T: type, scope: *Scope, text: []const u8, opts: types.TurnOptions) types.TurnError!T {
                const C = codec.Codec(T);
                var schema: std.Io.Writer.Allocating = .init(self.run.gpa);
                defer schema.deinit();
                C.writeSchema(&schema.writer, .{}) catch return error.OutOfMemory;

                var turn = try Turn.begin(self, scope, text, opts, @typeName(T), schema.written());
                defer turn.deinit();

                var next_prompt = turn.base_prompt;
                var attempt: u32 = 1;
                while (true) : (attempt += 1) {
                    var report = try turn.dispatch(attempt, next_prompt);
                    defer report.deinit();

                    const rejected: Rejection = switch (report.outcome) {
                        .completed => |c| blk: {
                            var segments: [16]codec.Segment = undefined;
                            var diag: codec.Diagnostic = .{ .storage = &segments };
                            const value = turn.decode(T, c.output, &diag) catch |err| switch (classifyDecodeError(err)) {
                                .resource => |e| return turn.fail(.@"error", @errorName(e), .none, e),
                                .wire => |e| break :blk .{
                                    .output = c.output,
                                    .diagnostic = formatWireDiagnostic(turn.scratch.allocator(), e, &diag) catch
                                        return turn.fail(.@"error", "OutOfMemory", .none, error.OutOfMemory),
                                },
                            };
                            turn.succeed(&report, encodeResult(T, turn.scratch.allocator(), value), null);
                            return value;
                        },
                        .invalid_output => |x| .{ .output = x.output, .diagnostic = x.reason },
                        else => return turn.failReport(&report),
                    };

                    const repair = attempt < max_attempts and turn.canRepair(&report);
                    turn.reject(attempt, &report, rejected, repair) catch |err|
                        return turn.fail(.@"error", @errorName(err), report.interruption, err);
                    if (!repair) {
                        return turn.fail(.invalid_output, rejected.diagnostic, report.interruption, error.InvalidOutput);
                    }
                    next_prompt = std.fmt.allocPrint(turn.scratch.allocator(), repair_template, .{rejected.diagnostic}) catch
                        return turn.fail(.@"error", "OutOfMemory", .none, error.OutOfMemory);
                }
            }

            fn closeUntil(self: *Session, deadline: std.Io.Timestamp) void {
                const run = self.run;
                const io = run.io;
                run.lock();
                if (self.closed) {
                    run.unlock();
                    return;
                }
                self.closed = true;
                const started = self.started;
                run.unlock();

                var confirmed = true;
                var warning: ?[]const u8 = null;
                var result: ?types.CloseResult = null;
                defer if (result) |*r| r.deinit();

                if (started) {
                    if (run.driver.closeSession(io, &self.inner, .{ .deadline = deadline, .timeout_ms = null })) |r| {
                        result = r;
                        confirmed = r.release_confirmed;
                        warning = r.warning;
                    } else |_| {
                        confirmed = false;
                        warning = "out of memory while releasing the session";
                    }
                }

                run.lock();
                defer run.unlock();
                if (!confirmed) {
                    run.recordCloseErrorLocked(self.path, closeErrorKind(result), warning);
                }
                run.journal.appendBestEffort(io, .{ .session_closed = .{
                    .session = self.path,
                    .started = started,
                    .release_confirmed = confirmed,
                    .warning = warning,
                } }, null);
                run.driver.deinitSession(&self.inner);
            }
        };

        const Rejection = struct {
            output: []const u8,
            diagnostic: []const u8,
        };

        // ====================================================================
        // Turn (one prompt/generate call, possibly several attempts)
        // ====================================================================

        const Turn = struct {
            session: *Session,
            scope: *Scope,
            opts: types.TurnOptions,
            schema: ?[]const u8,
            /// Per-turn storage: rendered prompt, repair prompts, diagnostics, excerpts.
            scratch: std.heap.ArenaAllocator,
            base_prompt: []const u8,
            generation: u32,
            started_at: std.Io.Timestamp,
            attempts: u32 = 0,
            usage: UsageCounters = .{},
            native_id: ?[]const u8 = null,

            /// Validates the call, renders the prompt, and writes the mandatory write-ahead
            /// `turn_started` row. Nothing is dispatched unless this succeeds.
            fn begin(
                sess: *Session,
                scope: *Scope,
                text: []const u8,
                opts: types.TurnOptions,
                output_type: ?[]const u8,
                schema: ?[]const u8,
            ) types.TurnError!Turn {
                const run = sess.run;
                const io = run.io;
                io.checkCancel() catch {
                    io.recancel();
                    return error.Canceled;
                };

                var scratch = std.heap.ArenaAllocator.init(run.gpa);
                errdefer scratch.deinit();

                run.lock();
                defer run.unlock();
                if (sess.closed) run.misuseLocked("SessionClosed: turn on closed session {s}", .{sess.path});
                scope.requireOpenLocked("turn");
                if (sess.busy) run.misuseLocked("SessionBusy: concurrent turns on session {s}", .{sess.path});
                if (!scope.isWithin(sess.owner)) {
                    run.misuseLocked("SessionOutOfScope: session {s} used from scope {s}", .{ sess.path, scope.path });
                }
                if (sess.uncertain or run.driver.isSessionUncertain(&sess.inner)) {
                    sess.uncertain = true;
                    return error.SessionUncertain;
                }

                const rendered = try render(run, scope, text, opts.context, scratch.allocator());
                const generation = sess.generation + 1;
                try run.journal.appendRequired(io, .{ .turn_started = .{
                    .session = sess.path,
                    .scope = scope.path,
                    .generation = generation,
                    .output_type = output_type,
                    .prompt = text,
                    .context = rendered.context,
                    .prompt_bytes = rendered.prompt.len,
                } }, null);

                sess.generation = generation;
                sess.busy = true;
                scope.active_turns += 1;
                if (sess.owner != scope) sess.owner.active_turns += 1;

                return .{
                    .session = sess,
                    .scope = scope,
                    .opts = opts,
                    .schema = schema,
                    .scratch = scratch,
                    .base_prompt = rendered.prompt,
                    .generation = generation,
                    .started_at = std.Io.Clock.awake.now(io),
                };
            }

            /// Releases the session and scopes for further use and frees turn scratch.
            fn deinit(self: *Turn) void {
                const run = self.session.run;
                run.lock();
                self.session.busy = false;
                self.scope.active_turns -= 1;
                if (self.session.owner != self.scope) self.session.owner.active_turns -= 1;
                run.unlock();
                self.scratch.deinit();
            }

            /// Runs one raw attempt and records its billed usage before anything else.
            fn dispatch(self: *Turn, attempt: u32, prompt_text: []const u8) types.TurnError!types.TurnReport {
                const sess = self.session;
                const run = sess.run;
                const io = run.io;
                self.attempts = attempt;
                io.checkCancel() catch {
                    io.recancel();
                    return self.fail(.canceled, "canceled before dispatch", .none, error.Canceled);
                };

                const ref: types.TurnRef = .{
                    .run_id = run.run_id,
                    .scope = self.scope.path,
                    .session = sess.path,
                    .generation = self.generation,
                    .attempt = attempt,
                };
                const req: types.TurnRequest = .{
                    .prompt = prompt_text,
                    .access = sess.binding.access,
                    .output_schema = self.schema,
                    .idle_timeout_ms = sess.binding.idle_timeout_ms,
                };
                var report = run.driver.runTurn(io, run.gpa, &sess.inner, ref, req, run.sink) catch |err| switch (err) {
                    error.OutOfMemory => {
                        // The provider may have been reached before the allocation failed:
                        // conservatively attempt a release at teardown and keep any latch.
                        self.latch(true, run.driver.isSessionUncertain(&sess.inner));
                        return self.fail(.@"error", "OutOfMemory", .none, error.OutOfMemory);
                    },
                    error.SessionUncertain => {
                        self.latch(false, true);
                        return self.fail(.uncertain, "driver refused a turn on an uncertain session", .none, error.SessionUncertain);
                    },
                    error.SessionClosed => run.misuse("SessionClosed: driver session {s} was closed underneath the workflow", .{sess.path}),
                };
                self.settle(&report) catch {
                    const interruption = report.interruption;
                    report.deinit();
                    return self.fail(.@"error", "OutOfMemory", interruption, error.OutOfMemory);
                };
                return report;
            }

            fn latch(self: *Turn, started: bool, uncertain: bool) void {
                const sess = self.session;
                sess.run.lock();
                defer sess.run.unlock();
                if (started) sess.started = true;
                if (uncertain) sess.uncertain = true;
            }

            /// Latches session state and records billed usage first, before any decoding.
            fn settle(self: *Turn, report: *const types.TurnReport) Allocator.Error!void {
                const sess = self.session;
                const run = sess.run;
                run.lock();
                defer run.unlock();
                if (report.dispatched) sess.started = true;
                if (report.outcome == .uncertain) sess.uncertain = true;
                try run.usage_counters.add(run.arena.allocator(), report.usage);
                try self.usage.add(self.scratch.allocator(), report.usage);
                if (report.native_id) |id| self.native_id = try self.scratch.allocator().dupe(u8, id);
            }

            fn canRepair(self: *Turn, report: *const types.TurnReport) bool {
                const sess = self.session;
                return report.accepted and
                    report.interruption == .none and
                    !sess.uncertain and
                    sess.run.driver.canContinue(&sess.inner);
            }

            fn decode(self: *Turn, comptime T: type, raw: []const u8, diag: *codec.Diagnostic) codec.DecodeError!T {
                const run = self.session.run;
                const C = codec.Codec(T);
                var ws: C.Workspace = if (comptime C.Workspace.is_fixed) .{} else C.Workspace.init(run.gpa);
                defer ws.deinit();
                if (self.opts.result_alloc) |alloc| return C.decodeWithWorkspace(alloc, &ws, raw, diag);
                run.lock();
                defer run.unlock();
                return C.decodeWithWorkspace(run.arena.allocator(), &ws, raw, diag);
            }

            fn dupeResult(self: *Turn, bytes: []const u8) Allocator.Error![]const u8 {
                if (self.opts.result_alloc) |alloc| return alloc.dupe(u8, bytes);
                const run = self.session.run;
                run.lock();
                defer run.unlock();
                return run.arena.allocator().dupe(u8, bytes);
            }

            fn durationMs(self: *const Turn) u64 {
                const elapsed = self.started_at.untilNow(self.session.run.io, .awake);
                return @intCast(@max(0, @divTrunc(elapsed.nanoseconds, std.time.ns_per_ms)));
            }

            /// Writes a `turn_attempt_rejected` row. When a repair follows, the row is the
            /// write-ahead record for that dispatch and is therefore required.
            fn reject(self: *Turn, attempt: u32, report: *const types.TurnReport, rejected: Rejection, repair: bool) types.TurnError!void {
                const run = self.session.run;
                const excerpt = try shared.sanitizeBoundUtf8(self.scratch.allocator(), rejected.output, journal.max_excerpt_bytes);
                const event: journal.Event = .{ .turn_attempt_rejected = .{
                    .session = self.session.path,
                    .scope = self.scope.path,
                    .generation = self.generation,
                    .attempt = attempt,
                    .diagnostic = rejected.diagnostic,
                    .usage = report.usage,
                    .output = excerpt,
                    .output_truncated = !std.mem.eql(u8, excerpt, rejected.output),
                    .repair = repair,
                } };
                run.lock();
                defer run.unlock();
                if (repair) {
                    try run.journal.appendRequired(run.io, event, null);
                } else {
                    run.journal.appendBestEffort(run.io, event, null);
                }
            }

            /// Records the accepted result and fills `opts.detail`. Never fails the turn.
            fn succeed(self: *Turn, report: *const types.TurnReport, result_json: ?[]const u8, text: ?[]const u8) void {
                const sess = self.session;
                const run = sess.run;
                const duration_ms = self.durationMs();
                const excerpt: ?[]const u8 = if (text) |t|
                    shared.sanitizeBoundUtf8(self.scratch.allocator(), t, journal.max_excerpt_bytes) catch null
                else
                    null;

                run.lock();
                defer run.unlock();
                run.turns += 1;
                run.journal.appendBestEffort(run.io, .{ .turn_ended = .{
                    .session = sess.path,
                    .scope = self.scope.path,
                    .generation = self.generation,
                    .attempts = self.attempts,
                    .outcome = .completed,
                    .interruption = report.interruption,
                    .duration_ms = duration_ms,
                    .native_id = self.native_id,
                    .usage = self.usage.view(),
                    .text = excerpt,
                    .text_truncated = if (excerpt) |e| !std.mem.eql(u8, e, text.?) else null,
                } }, if (result_json) |json| .{ .name = "result", .json = json } else null);

                if (self.opts.detail) |detail| {
                    const alloc = self.opts.result_alloc orelse run.arena.allocator();
                    detail.* = .{
                        .scope = self.scope.path,
                        .session = sess.path,
                        .generation = self.generation,
                        .attempts = self.attempts,
                        .native_id = if (self.native_id) |id| alloc.dupe(u8, id) catch null else null,
                        .duration_ms = duration_ms,
                        .usage = self.usage.view().clone(alloc) catch .{},
                    };
                }
            }

            /// Maps a non-completed provider outcome to its operational error.
            fn failReport(self: *Turn, report: *const types.TurnReport) types.TurnError {
                const canceled = report.interruption == .canceled;
                return switch (report.outcome) {
                    .completed => unreachable,
                    .invalid_output => |x| self.fail(.invalid_output, x.reason, report.interruption, error.InvalidOutput),
                    .invalid_schema => |x| self.fail(.invalid_schema, x.reason, report.interruption, error.InvalidSchema),
                    .failed => |x| if (canceled)
                        self.fail(.canceled, x.reason, report.interruption, error.Canceled)
                    else
                        self.fail(.failed, x.reason, report.interruption, error.TurnFailed),
                    .uncertain => |x| if (canceled)
                        self.fail(.canceled, x.reason, report.interruption, error.Canceled)
                    else
                        self.fail(.uncertain, x.reason, report.interruption, error.TurnUncertain),
                };
            }

            /// Records `turn_ended` for a failed turn and returns `err`.
            fn fail(
                self: *Turn,
                outcome: journal.TurnEndOutcome,
                reason: []const u8,
                interruption: types.Interruption,
                err: types.TurnError,
            ) types.TurnError {
                const sess = self.session;
                const run = sess.run;
                const duration_ms = self.durationMs();
                run.lock();
                defer run.unlock();
                run.turns += 1;
                if (outcome == .canceled and self.scope.outcome == .ok) self.scope.outcome = .canceled;
                run.journal.appendBestEffort(run.io, .{ .turn_ended = .{
                    .session = sess.path,
                    .scope = self.scope.path,
                    .generation = self.generation,
                    .attempts = self.attempts,
                    .outcome = outcome,
                    .reason = reason,
                    .interruption = interruption,
                    .duration_ms = duration_ms,
                    .native_id = self.native_id,
                    .usage = self.usage.view(),
                } }, null);
                return err;
            }
        };

        // ====================================================================
        // Context rendering
        // ====================================================================

        const Rendered = struct {
            prompt: []const u8,
            context: []const journal.ContextRef,
        };

        const Picked = struct {
            key: []const u8,
            value: []const u8,
            scope: []const u8,
        };

        /// Renders `text` plus every visible, allowed context key as Gimbal sections
        /// (`text\n\n## key\n\nvalue`), outermost scope first and nearest-wins on shadowing,
        /// in one bottom-up pass. Caller holds the run lock.
        fn render(run: *Run, scope: *Scope, text: []const u8, filter: types.ContextFilter, scratch: Allocator) types.TurnError!Rendered {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var picked: std.ArrayList(Picked) = .empty;

            var cur: ?*Scope = scope;
            while (cur) |s| : (cur = s.parent) {
                var i = s.values.items.len;
                while (i > 0) {
                    i -= 1;
                    const v = s.values.items[i];
                    const gop = try seen.getOrPut(scratch, v.key);
                    if (gop.found_existing) continue;
                    if (!filter.allows(v.key)) continue;
                    try picked.append(scratch, .{ .key = v.key, .value = v.value, .scope = s.path });
                }
            }
            for (filter.named()) |key| {
                if (!seen.contains(key)) {
                    run.misuseLocked("UnknownContextKey: {s} is not visible from {s}", .{ key, scope.path });
                }
            }
            std.mem.reverse(Picked, picked.items);

            const section_overhead = "\n\n## ".len + "\n\n".len;
            var total: usize = text.len;
            for (picked.items) |p| {
                const section = std.math.add(usize, section_overhead + p.key.len, p.value.len) catch return error.PromptTooLarge;
                total = std.math.add(usize, total, section) catch return error.PromptTooLarge;
            }
            if (total > run.max_prompt_bytes) return error.PromptTooLarge;

            const out = try scratch.alloc(u8, total);
            const context = try scratch.alloc(journal.ContextRef, picked.items.len);
            var pos: usize = 0;
            pos = put(out, pos, text);
            for (picked.items, context) |p, *ref| {
                pos = put(out, pos, "\n\n## ");
                pos = put(out, pos, p.key);
                pos = put(out, pos, "\n\n");
                pos = put(out, pos, p.value);
                ref.* = .{ .key = p.key, .scope = p.scope };
            }
            std.debug.assert(pos == total);
            return .{ .prompt = out, .context = context };
        }

        fn put(out: []u8, pos: usize, bytes: []const u8) usize {
            @memcpy(out[pos..][0..bytes.len], bytes);
            return pos + bytes.len;
        }

        fn findCounter(list: *std.ArrayList(Scope.Counter), a: Allocator, name: []const u8) Allocator.Error!*Scope.Counter {
            for (list.items) |*c| {
                if (std.mem.eql(u8, c.name, name)) return c;
            }
            try list.append(a, .{ .name = name, .count = 0 });
            return &list.items[list.items.len - 1];
        }
    };
}

/// Concise follow-up after a wire rejection (the base prompt is not re-sent).
const repair_template =
    "Your previous reply was rejected: {s}. Reply again with only the corrected JSON value " ++
    "that matches the required output schema, with no surrounding prose or code fences.";

// ============================================================================
// Run-owned usage counters (updated in place)
// ============================================================================

const UsageCounters = struct {
    const Entry = codec.Map(types.ModelUsage).Entry;
    const max_models = codec.Map(types.ModelUsage).max_entries;

    entries: std.ArrayList(Entry) = .empty,

    /// Adds `delta` in place (saturating). Models beyond `max_models` are ignored.
    fn add(self: *UsageCounters, a: Allocator, delta: ?types.Usage) Allocator.Error!void {
        const d = delta orelse return;
        for (d.models.entries) |e| {
            if (self.find(e.key)) |cur| {
                accumulate(cur, e.value);
                continue;
            }
            if (self.entries.items.len >= max_models) continue;
            const key = try a.dupe(u8, e.key);
            try self.entries.append(a, .{ .key = key, .value = e.value });
        }
    }

    fn find(self: *UsageCounters, key: []const u8) ?*types.ModelUsage {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.key, key)) return &e.value;
        }
        return null;
    }

    fn view(self: *const UsageCounters) types.Usage {
        return .{ .models = .{ .entries = self.entries.items } };
    }

    fn accumulate(cur: *types.ModelUsage, add_: types.ModelUsage) void {
        cur.tokens.input +|= add_.tokens.input;
        cur.tokens.output +|= add_.tokens.output;
        cur.tokens.reasoning +|= add_.tokens.reasoning;
        cur.tokens.cache.read +|= add_.tokens.cache.read;
        cur.tokens.cache.write +|= add_.tokens.cache.write;
        if (add_.cost_usd) |c| cur.cost_usd = (cur.cost_usd orelse 0) + c;
    }
};

// ============================================================================
// Decode error classification and diagnostics
// ============================================================================

const DecodeFailure = union(enum) {
    resource: codec.ResourceError,
    wire: codec.WireError,
};

/// Splits a decode error by comptime error-set membership, so a new codec error lands in
/// the right bucket without a hand-maintained list.
fn classifyDecodeError(err: codec.DecodeError) DecodeFailure {
    return switch (err) {
        inline else => |e| if (comptime inErrorSet(codec.ResourceError, e))
            .{ .resource = e }
        else
            .{ .wire = e },
    };
}

fn inErrorSet(comptime Set: type, comptime err: anyerror) bool {
    for (@typeInfo(Set).error_set.error_names.?) |name| {
        if (std.mem.eql(u8, name, @errorName(err))) return true;
    }
    return false;
}

/// Formats a wire rejection as `<Reason> at $.path[0] (byte N)`. Only valid on `WireError`.
fn formatWireDiagnostic(a: Allocator, err: codec.WireError, diag: *const codec.Diagnostic) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    writeWireDiagnostic(w, err, diag) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn writeWireDiagnostic(w: *std.Io.Writer, err: codec.WireError, diag: *const codec.Diagnostic) std.Io.Writer.Error!void {
    try w.print("{s} at $", .{@errorName(err)});
    for (diag.path) |seg| switch (seg) {
        .field => |name| try w.print(".{s}", .{name}),
        .index => |i| try w.print("[{d}]", .{i}),
    };
    if (diag.depth > diag.path.len) try w.writeAll("...");
    try w.print(" (byte {d})", .{diag.offset});
}

/// Compact canonical JSON for the journal's `result` field (`null` if it cannot be encoded).
fn encodeResult(comptime T: type, a: Allocator, value: T) ?[]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    codec.Codec(T).encode(&out.writer, value) catch {
        out.deinit();
        return null;
    };
    return out.written();
}

fn closeErrorKind(result: ?types.CloseResult) types.CloseErrorKind {
    const r = result orelse return .out_of_memory;
    const stop = r.stop_reason orelse return .release_unconfirmed;
    return switch (stop) {
        .timed_out => .timed_out,
        .canceled => .canceled,
    };
}

fn deadlineAfter(io: std.Io, ms: u64) std.Io.Timestamp {
    const now = std.Io.Clock.awake.now(io);
    const ns: i96 = @as(i96, @intCast(ms)) * std.time.ns_per_ms;
    return .{ .nanoseconds = now.nanoseconds + ns };
}

fn dupeRoles(a: Allocator, roles: []const types.RoleBinding) Allocator.Error![]const types.RoleBinding {
    const out = try a.alloc(types.RoleBinding, roles.len);
    for (roles, out) |b, *o| {
        o.* = b;
        o.role = try a.dupe(u8, b.role);
        o.model = try a.dupe(u8, b.model);
        o.host = if (b.host) |h| try a.dupe(u8, h) else null;
    }
    return out;
}

fn checkScopeName(comptime name: []const u8) void {
    if (name.len == 0) @compileError("scope name must not be empty");
    if (std.mem.indexOfScalar(u8, name, '/') != null) @compileError("scope name must not contain '/': " ++ name);
}

fn checkKey(comptime key: []const u8) void {
    if (std.mem.trim(u8, key, " \t").len == 0) @compileError("context key must not be blank");
    if (std.mem.indexOfAny(u8, key, "\r\n") != null) @compileError("context key must not contain a line break: " ++ key);
}

fn checkPrompt(comptime text: []const u8) void {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) @compileError("prompt text must not be blank");
}
