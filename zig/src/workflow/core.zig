//! `Workflow(Driver)`: `Run`, lexical `Scope` tree, and lazily started `Session`s.
//!
//! ## Three promises
//! 1. **Allocate by lifetime:** tiny `Scope` / `Session` headers live in the run's header arena
//!    until `Run.deinit()` so stale pointers fail with `error.ScopeEnded` / `error.SessionClosed`
//!    instead of dangling. Each scope's heavy `ScopeState` (context values, default turn results)
//!    is freed the moment `scope.end()` returns.
//! 2. **Communicate by value:** context values, results, turn detail, and close-error messages
//!    are copied into their owner's allocator before any per-turn scratch or report unwinds.
//! 3. **Join before returning:** `scope.end()` is cancel-protected and finishes child scopes and
//!    session closes under one shared deadline before it returns.
//!
//! ## Concurrency
//! Tree mutations, headers, usage, and close errors are guarded by one run-wide mutex, and a
//! session admits one turn at a time. Teardown drains child scopes and active turns before
//! releasing sessions and arena storage. Concurrent closers wait for the same teardown.
//! Use an external result allocator for data needed after scope exit. Join callers before deinit.
//!
//! `gpa` MUST be thread-safe when a run is shared across tasks.

const std = @import("std");
const codec = @import("codec");
const shared = @import("../types.zig");
const ah = @import("../agent_harness.zig");
const types = @import("types.zig");
const Journal = @import("journal.zig").Journal;

const Allocator = std.mem.Allocator;

const follow_up_fmt = "Your previous JSON response failed schema validation at {s} (byte {d}): {s}. " ++
    "Reply with ONLY a corrected JSON object matching the schema.";

/// Rejected provider output is logged to `run.jsonl` up to this many bytes.
pub const max_rejected_log_bytes: usize = 4 * 1024;

pub fn Workflow(comptime Driver: type) type {
    return struct {
        pub const Run = struct {
            s: *RunState,

            /// Creates `opts.evidence_dir` if needed, opens `run.jsonl`, and starts the root scope.
            /// `driver` and every slice in `opts` are borrowed and MUST outlive the run.
            pub fn init(gpa: Allocator, io: std.Io, driver: *Driver, opts: types.RunOptions) Journal.OpenError!Run {
                const s = try gpa.create(RunState);
                errdefer gpa.destroy(s);
                var opened = try Journal.open(gpa, io, opts.evidence_dir);
                errdefer opened.close(io);
                s.* = .{ .gpa = gpa, .io = io, .driver = driver, .opts = opts, .journal = opened, .header_arena = .init(gpa), .root = undefined };
                errdefer s.header_arena.deinit();
                s.root = try s.newScope(null, "root");
                s.journal.append(io, .{ .run_started = .{ .evidence_dir = opts.evidence_dir, .workdir = opts.workdir } });
                s.journal.append(io, .{ .scope_began = .{ .scope = "root" } });
                return .{ .s = s };
            }

            pub fn root(self: *const Run) *Scope {
                return self.s.root;
            }

            /// Idempotent: ends the root scope if still active and records `run_ended`.
            pub fn finish(self: *const Run) void {
                const s = self.s;
                s.root.end();
                s.mu.lockUncancelable(s.io);
                defer s.mu.unlock(s.io);
                if (s.finished) return;
                s.finished = true;
                s.journal.append(s.io, .{ .run_ended = .{
                    .usage = s.usage,
                    .close_errors = s.close_errors.items.len,
                    .dropped_close_errors = self.droppedCloseErrors(),
                    .log_errors = s.journal.log_errors.load(.monotonic),
                } });
            }

            /// Finishes the run and frees every header; all `*Scope` / `*Session` become invalid.
            pub fn deinit(self: *Run) void {
                const s = self.s;
                self.finish();
                s.journal.close(s.io);
                freeUsage(s.gpa, s.usage);
                s.close_errors.deinit(s.gpa);
                s.header_arena.deinit();
                s.gpa.destroy(s);
                self.* = undefined;
            }

            /// Summed usage. Borrow only while turns are quiescent.
            pub fn usage(self: *const Run) shared.Usage {
                return self.s.usage;
            }

            /// Borrow only while scope teardown is quiescent and before deinit.
            pub fn closeErrors(self: *const Run) []const types.CloseErrorRecord {
                return self.s.close_errors.items;
            }

            pub fn droppedCloseErrors(self: *const Run) u64 {
                return self.s.dropped_close_errors.load(.monotonic);
            }

            pub fn logErrorCount(self: *const Run) u64 {
                return self.s.journal.log_errors.load(.monotonic);
            }

            /// The run's journal (exposes `fail_writes` fault injection for tests).
            pub fn journal(self: *const Run) *Journal {
                return &self.s.journal;
            }
        };

        /// Heap-pinned run state so headers can point back at it while `Run` moves by value.
        const RunState = struct {
            gpa: Allocator,
            io: std.Io,
            driver: *Driver,
            opts: types.RunOptions,
            journal: Journal,
            mu: std.Io.Mutex = .init,
            cond: std.Io.Condition = .init,
            header_arena: std.heap.ArenaAllocator,
            root: *Scope,
            next_session: u32 = 0,
            usage: shared.Usage = .{},
            close_errors: std.ArrayList(types.CloseErrorRecord) = .empty,
            dropped_close_errors: std.atomic.Value(u64) = .init(0),
            finished: bool = false,

            /// Caller holds `mu` (or is `Run.init`). `path_bytes` must live in `header_arena`.
            fn newScope(rs: *RunState, parent: ?*Scope, path_bytes: []const u8) Allocator.Error!*Scope {
                const state = try rs.gpa.create(ScopeState);
                errdefer rs.gpa.destroy(state);
                state.* = .{ .arena = .init(rs.gpa) };
                const scope = try rs.header_arena.allocator().create(Scope);
                const depth = if (parent) |p| p.depth + 1 else 0;
                scope.* = .{ .run = rs, .parent = parent, .path_bytes = path_bytes, .depth = depth, .state = state };
                return scope;
            }

            fn addUsage(rs: *RunState, delta: ?shared.Usage) void {
                const d = delta orelse return;
                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                // Best effort: an OOM here loses this turn's usage from the summary only.
                const merged = shared.mergeUsageLossy(rs.gpa, rs.usage, d) catch return;
                freeUsage(rs.gpa, rs.usage);
                rs.usage = merged.?;
            }

            fn recordCloseError(rs: *RunState, sess: *const Session, message: []const u8) void {
                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                const copy = rs.header_arena.allocator().dupe(u8, message) catch return rs.dropCloseError();
                const record: types.CloseErrorRecord = .{ .scope = sess.owner_scope.path_bytes, .role = sess.role, .session = sess.id, .message = copy };
                rs.close_errors.append(rs.gpa, record) catch rs.dropCloseError();
            }

            fn dropCloseError(rs: *RunState) void {
                _ = rs.dropped_close_errors.fetchAdd(1, .monotonic);
            }
        };

        /// Freed immediately by `scope.end()`. Lists are guarded by the run mutex.
        const ScopeState = struct {
            arena: std.heap.ArenaAllocator,
            entries: std.array_hash_map.String([]const u8) = .empty,
            child_counts: std.StringHashMapUnmanaged(u32) = .empty,
            children: std.ArrayList(*Scope) = .empty,
            sessions: std.ArrayList(*Session) = .empty,
            active_children: usize = 0,

            fn destroy(st: *ScopeState, gpa: Allocator) void {
                st.entries.deinit(gpa);
                st.child_counts.deinit(gpa);
                st.children.deinit(gpa);
                st.sessions.deinit(gpa);
                st.arena.deinit();
                gpa.destroy(st);
            }
        };

        pub const Scope = struct {
            run: *RunState,
            parent: ?*Scope,
            path_bytes: []const u8,
            depth: u32,
            state_tag: std.atomic.Value(Tag) = .init(.active),
            active_turns: usize = 0,
            /// Access under the run mutex while active, then exclusively by the closer.
            state: ?*ScopeState,

            pub const Tag = enum(u8) { active, ending, ended };

            /// Deterministic ordinal path (`root/critics.1/review.2`); readable even after `end()`.
            pub fn path(self: *const Scope) []const u8 {
                return self.path_bytes;
            }

            /// The scope's arena (context values and default turn results); freed on `end()`.
            /// External users must finish using the arena before calling end().
            pub fn allocator(self: *Scope) error{ScopeEnded}!Allocator {
                const rs = self.run;
                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                return (try self.live()).arena.allocator();
            }

            /// Opens a child scope. While it is active, `set` on any ancestor is `error.ScopeBusy`.
            pub fn child(self: *Scope, name: []const u8) types.ScopeError!*Scope {
                if (isBlank(name) or std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidScopeName;
                const rs = self.run;
                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                const st = try self.live();
                try st.children.ensureUnusedCapacity(rs.gpa, 1);
                try st.child_counts.ensureUnusedCapacity(rs.gpa, 1);
                const ordinal = (st.child_counts.get(name) orelse 0) + 1;
                const child_path = try std.fmt.allocPrint(rs.header_arena.allocator(), "{s}/{s}.{d}", .{ self.path_bytes, name, ordinal });
                const scope = try rs.newScope(self, child_path);
                // Key the count by the name bytes inside the header-owned child path.
                st.child_counts.putAssumeCapacity(child_path[self.path_bytes.len + 1 ..][0..name.len], ordinal);
                st.children.appendAssumeCapacity(scope);
                st.active_children += 1;
                rs.journal.append(rs.io, .{ .scope_began = .{ .scope = scope.path_bytes } });
                return scope;
            }

            /// Single-write context value, copied into the scope. Revise by shadowing in a child.
            pub fn set(self: *Scope, key: []const u8, value: []const u8) types.ScopeError!void {
                if (isBlank(key) or std.mem.indexOfAny(u8, key, "\r\n") != null) return error.InvalidContextKey;
                const rs = self.run;
                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                const st = try self.live();
                if (st.active_children != 0) return error.ScopeBusy;
                if (st.entries.contains(key)) return error.DuplicateContextKey;
                const a = st.arena.allocator();
                try st.entries.putNoClobber(rs.gpa, try a.dupe(u8, key), try a.dupe(u8, value));
                rs.journal.append(rs.io, .{ .value_set = .{ .scope = self.path_bytes, .key = key, .bytes = value.len } });
            }

            /// `set` with `value` encoded as JSON via `Codec(T)`.
            pub fn setJson(self: *Scope, comptime T: type, key: []const u8, value: T) types.ScopeError!void {
                var out = std.Io.Writer.Allocating.init(self.run.gpa);
                defer out.deinit();
                codec.Codec(T).encode(&out.writer, value) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                    else => return error.InvalidContextValue,
                };
                return self.set(key, out.written());
            }

            /// Creates a session owned by this scope. No driver work happens until its first turn.
            pub fn session(self: *Scope, role: []const u8) types.ScopeError!*Session {
                const rs = self.run;
                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                const st = try self.live();
                const entry = for (rs.opts.roles) |*e| {
                    if (std.mem.eql(u8, e.role, role)) break e;
                } else return error.InvalidRole;
                try st.sessions.ensureUnusedCapacity(rs.gpa, 1);
                const sess = try rs.header_arena.allocator().create(Session);
                sess.* = .{ .run = rs, .owner_scope = self, .role = entry.role, .binding = entry.binding, .id = rs.next_session };
                rs.next_session += 1;
                st.sessions.appendAssumeCapacity(sess);
                rs.journal.append(rs.io, .{ .session_created = .{ .scope = self.path_bytes, .session = sess.id, .role = sess.role } });
                return sess;
            }

            /// Idempotent, cancel-protected teardown: ends active child scopes, then closes owned
            /// sessions, both in reverse creation order under one shared monotonic deadline.
            /// Cleanup failures aggregate on the run and never mask the scope body's own outcome.
            pub fn end(self: *Scope) void {
                const rs = self.run;
                const prev = rs.io.swapCancelProtection(.blocked);
                defer _ = rs.io.swapCancelProtection(prev);
                const timeout_ms: i64 = @intCast(@min(rs.opts.close_timeout_ms, std.math.maxInt(i64)));
                self.endBy(std.Io.Clock.awake.now(rs.io).addDuration(.fromMilliseconds(timeout_ms)));
            }

            fn endBy(self: *Scope, deadline: std.Io.Timestamp) void {
                const rs = self.run;
                rs.mu.lockUncancelable(rs.io);
                while (self.state_tag.load(.acquire) == .ending) rs.cond.waitUncancelable(rs.io, &rs.mu);
                if (self.state_tag.load(.acquire) == .ended) {
                    rs.mu.unlock(rs.io);
                    return;
                }
                self.state_tag.store(.ending, .release);
                const st = self.state.?;
                rs.mu.unlock(rs.io);

                // No further additions are permitted. A descendant may be using our session.
                while (st.children.pop()) |child_scope| child_scope.endBy(deadline);
                rs.mu.lockUncancelable(rs.io);
                while (self.active_turns != 0) rs.cond.waitUncancelable(rs.io, &rs.mu);
                rs.mu.unlock(rs.io);
                while (st.sessions.pop()) |sess| sess.close(deadline);
                rs.journal.append(rs.io, .{ .scope_ended = .{ .scope = self.path_bytes } });
                st.destroy(rs.gpa);

                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                self.state = null;
                if (self.parent) |parent| parent.state.?.active_children -= 1;
                self.state_tag.store(.ended, .release);
                rs.cond.broadcast(rs.io);
            }

            /// Caller holds the run mutex.
            fn live(self: *Scope) error{ScopeEnded}!*ScopeState {
                if (self.state_tag.load(.acquire) != .active) return error.ScopeEnded;
                return self.state.?;
            }

            /// Nearest scope defining this key. The run mutex pins the ancestor chain.
            fn definition(self: *Scope, key: []const u8) ?*Scope {
                var cur: ?*Scope = self;
                while (cur) |sc| : (cur = sc.parent) if (sc.state.?.entries.contains(key)) return sc;
                return null;
            }

            /// Measures (`out == null`) or writes the call-site prompt followed by one
            /// `## <key>` section per selected visible key: outermost scope first, with a
            /// shadowed key rendered only at its nearest definition. Walks `parent` pointers
            /// in place (no ancestor copies). Caller holds the run mutex.
            fn render(self: *Scope, text: []const u8, filter: types.ContextFilter, out: ?[]u8) error{ PromptTooLarge, UnknownContextKey }!usize {
                var n = try emit(out, 0, text);
                if (filter == .none) return n;
                if (filter == .only) for (filter.only) |key| {
                    if (self.definition(key) == null) return error.UnknownContextKey;
                };
                for (0..self.depth + 1) |d| {
                    var sc = self;
                    for (0..self.depth - d) |_| sc = sc.parent.?;
                    const entries = sc.state.?.entries;
                    for (entries.keys(), entries.values()) |key, value| {
                        if (self.definition(key) != sc) continue;
                        if (filter == .only) for (filter.only) |k| {
                            if (std.mem.eql(u8, k, key)) break;
                        } else continue;
                        for ([_][]const u8{ "\n\n## ", key, "\n\n", value }) |piece| n = try emit(out, n, piece);
                    }
                }
                return n;
            }
        };

        pub const Session = struct {
            run: *RunState,
            owner_scope: *Scope,
            role: []const u8,
            binding: types.RoleBinding,
            id: u32,
            state: std.atomic.Value(State) = .init(.unstarted),
            /// Logical turn counter; wire-repair attempts never advance it.
            generation: u32 = 0,
            driver_session: ?Driver.Session = null,

            pub const State = enum(u8) { unstarted, idle, busy, uncertain, closed };

            /// Schema-free prose turn. `active` is the scope whose context is rendered and whose
            /// arena receives the result by default; it must be the owning scope or a descendant.
            pub fn prompt(sess: *Session, active: *Scope, prompt_text: []const u8, opts: types.PromptOptions) types.PromptError![]const u8 {
                const rs = sess.run;
                const rendered, const arena = try sess.begin(active, prompt_text, opts.context);
                defer sess.release(active);
                defer rs.gpa.free(rendered);
                const alloc = opts.result_alloc orelse arena;
                rs.journal.append(rs.io, .{ .turn_started = .{ .turn = sess.ref(active, 1), .typed = false, .prompt_bytes = rendered.len } });

                var rep = rs.driver.runTurn(&sess.driver_session.?, rs.io, sess.request(rendered), rs.opts.events) catch |err|
                    return @errorCast(sess.driverError(active, alloc, opts.detail_out, 1, err));
                defer rep.deinit();
                rs.addUsage(rep.usage);

                const end, const reason = classify(rep.outcome);
                const answer = if (rep.outcome == .completed) alloc.dupe(u8, rep.outcome.completed.output) catch |err| {
                    sess.settle(active, alloc, opts.detail_out, .{ .outcome = .resource_error, .attempts = 1, .usage = rep.usage });
                    return err;
                } else null;
                sess.settle(active, alloc, opts.detail_out, .{ .outcome = end, .attempts = 1, .reason = reason, .usage = rep.usage });
                return answer orelse if (end == .uncertain) error.TurnUncertain else error.TurnFailed;
            }

            /// Typed turn decoded by `Codec(T)` straight into the result allocator. Only a wire
            /// rejection (`.invalid_output`) on a continuable session is repaired, with a concise
            /// diagnostic follow-up, up to the attempt cap. Local `codec.ResourceError`,
            /// `.failed`, `.invalid_schema`, and `.uncertain` are never retried.
            pub fn generate(sess: *Session, comptime T: type, active: *Scope, prompt_text: []const u8, opts: types.GenerateOptions) types.GenerateError!T {
                const rs = sess.run;
                var rendered, const arena = try sess.begin(active, prompt_text, opts.context);
                defer sess.release(active);
                defer rs.gpa.free(rendered);
                const alloc = opts.result_alloc orelse arena;
                const max_attempts = opts.max_attempts orelse rs.opts.max_wire_repair_attempts;
                var attempt: u32 = 1;
                while (true) : (attempt += 1) {
                    rs.journal.append(rs.io, .{ .turn_started = .{ .turn = sess.ref(active, attempt), .typed = true, .prompt_bytes = rendered.len } });
                    var rep = rs.driver.runTurnTyped(T, &sess.driver_session.?, rs.io, sess.request(rendered), alloc, rs.opts.events) catch |err|
                        return sess.driverError(active, alloc, opts.detail_out, attempt, err);
                    defer rep.deinit();
                    rs.addUsage(rep.usage);

                    const end, const reason = classify(rep.outcome);
                    var diag: ?ah.WireDiagnostic = null;
                    if (rep.outcome == .invalid_output) {
                        const inv = rep.outcome.invalid_output;
                        diag = inv.diagnostic;
                        sess.logRejected(active, attempt, inv.output, inv.diagnostic);
                        if (attempt < max_attempts and rep.accepted and rep.interruption == .none and
                            rep.continuation.nativeId() != null and
                            (!@hasDecl(Driver, "canContinue") or rs.driver.canContinue(&sess.driver_session.?)))
                        {
                            const follow_up = sess.followUp(inv.diagnostic) catch |err| {
                                sess.settle(active, alloc, opts.detail_out, .{ .outcome = .resource_error, .attempts = attempt, .usage = rep.usage });
                                return err;
                            };
                            if (follow_up) |next| {
                                rs.gpa.free(rendered);
                                rendered = next;
                                continue;
                            }
                        }
                    }
                    sess.settle(active, alloc, opts.detail_out, .{ .outcome = end, .attempts = attempt, .reason = reason, .diagnostic = diag, .usage = rep.usage });
                    return switch (rep.outcome) {
                        .completed => |c| c.value,
                        .uncertain => error.TurnUncertain,
                        .failed => error.TurnFailed,
                        .invalid_schema => error.InvalidSchema,
                        .invalid_output => error.InvalidOutput,
                    };
                }
            }

            /// No report may survive a post-dispatch error. Consult the session before
            /// classifying a local resource failure, which has no wire diagnostic.
            fn driverError(sess: *Session, active: *Scope, alloc: Allocator, out: ?*types.TurnDetail, attempt: u32, err: ah.TypedTurnError) types.GenerateError {
                const uncertain = err == error.SessionUncertain or
                    (@hasDecl(Driver, "isSessionUncertain") and sess.run.driver.isSessionUncertain(&sess.driver_session.?));
                const end: types.TurnEnd = if (uncertain) .uncertain else switch (err) {
                    error.SessionClosed, error.InvalidRequest => .failed,
                    else => .resource_error,
                };
                sess.settle(active, alloc, out, .{ .outcome = end, .attempts = attempt, .reason = @errorName(err) });
                if (uncertain and err != error.SessionUncertain) return error.TurnUncertain;
                return if (err == error.InvalidRequest) error.TurnFailed else @errorCast(err);
            }

            /// Pin the active arena and session before releasing the mutex for lazy open.
            fn begin(sess: *Session, active: *Scope, text: []const u8, filter: types.ContextFilter) types.PromptError!struct { []u8, Allocator } {
                const rs = sess.run;
                rs.mu.lockUncancelable(rs.io);
                const rendered, const arena = blk: {
                    defer rs.mu.unlock(rs.io);
                    if (active.run != rs) return error.SessionOutOfScope;
                    const st = try active.live();
                    // An ended owner has already closed this session, so a live `active`
                    // scope reports the stale session itself rather than a scope fault.
                    const prior = sess.state.load(.acquire);
                    if (prior == .closed) return error.SessionClosed;
                    if (sess.owner_scope.state_tag.load(.acquire) != .active) return error.ScopeEnded;
                    var cur: ?*Scope = active;
                    while (cur != sess.owner_scope) cur = (cur orelse return error.SessionOutOfScope).parent;
                    if (prior == .uncertain) return error.SessionUncertain;
                    if (prior == .busy) return error.SessionBusy;

                    const n = try active.render(text, filter, null);
                    if (n > rs.opts.max_prompt_bytes) return error.PromptTooLarge;
                    const buf = try rs.gpa.alloc(u8, n);
                    errdefer rs.gpa.free(buf);
                    _ = try active.render(text, filter, buf);
                    sess.state.store(.busy, .release);
                    active.active_turns += 1;
                    break :blk .{ buf, st.arena.allocator() };
                };
                errdefer sess.release(active);
                errdefer rs.gpa.free(rendered);

                if (sess.driver_session == null) {
                    const spec: types.OpenSessionSpec = .{ .role = sess.role, .binding = sess.binding, .workdir = rs.opts.workdir };
                    sess.driver_session = try rs.driver.openSession(rs.gpa, rs.io, spec);
                }
                sess.generation += 1;
                return .{ rendered, arena };
            }

            /// Restore idle (unstarted on lazy-open failure) without overriding uncertain or closed.
            fn release(sess: *Session, active: *Scope) void {
                const rs = sess.run;
                rs.mu.lockUncancelable(rs.io);
                defer rs.mu.unlock(rs.io);
                const next: State = if (sess.driver_session == null) .unstarted else .idle;
                _ = sess.state.cmpxchgStrong(.busy, next, .acq_rel, .acquire);
                active.active_turns -= 1;
                if (active.active_turns == 0) rs.cond.broadcast(rs.io);
            }

            fn request(sess: *const Session, rendered: []const u8) ah.TurnRequest {
                const idle_timeout_ms = sess.binding.idle_timeout_ms orelse sess.run.opts.idle_timeout_ms;
                return .{ .prompt = rendered, .access = sess.binding.access, .idle_timeout_ms = idle_timeout_ms };
            }

            fn ref(sess: *const Session, active: *const Scope, attempt: u32) types.RunEvent.TurnRef {
                return .{ .scope = active.path_bytes, .session = sess.id, .generation = sess.generation, .attempt = attempt };
            }

            /// Concise repair prompt built from the structured diagnostic; never re-sends the
            /// base prompt or context. `null` when it cannot be built within `max_prompt_bytes`.
            fn followUp(sess: *const Session, diag: ah.WireDiagnostic) Allocator.Error!?[]u8 {
                const rs = sess.run;
                const args = .{ diag.path, diag.offset, @tagName(diag.reason) };
                if (std.fmt.count(follow_up_fmt, args) > rs.opts.max_prompt_bytes) return null;
                return try std.fmt.allocPrint(rs.gpa, follow_up_fmt, args);
            }

            fn logRejected(sess: *const Session, active: *const Scope, attempt: u32, output: []const u8, diag: ah.WireDiagnostic) void {
                const rs = sess.run;
                const safe = shared.sanitizeBoundUtf8(rs.gpa, output, max_rejected_log_bytes) catch null;
                defer if (safe) |s| rs.gpa.free(s);
                rs.journal.append(rs.io, .{ .turn_attempt_rejected = .{
                    .turn = sess.ref(active, attempt),
                    .reason = @tagName(diag.reason),
                    .offset = diag.offset,
                    .path = diag.path,
                    .output = safe orelse "",
                } });
            }

            /// Records `turn_ended`, poisons the session on `.uncertain`, and copies the borrowed
            /// `turn` detail into `out` using `alloc` (its inputs may unwind right after this returns).
            fn settle(sess: *Session, active: *const Scope, alloc: Allocator, out: ?*types.TurnDetail, turn: types.TurnDetail) void {
                if (turn.outcome == .uncertain) _ = sess.state.cmpxchgStrong(.busy, .uncertain, .acq_rel, .acquire);
                const turn_ref = sess.ref(active, turn.attempts);
                sess.run.journal.append(sess.run.io, .{ .turn_ended = .{ .turn = turn_ref, .outcome = turn.outcome, .usage = turn.usage } });
                const detail = out orelse return;
                detail.* = .{ .outcome = turn.outcome, .generation = sess.generation, .attempts = turn.attempts };
                if (turn.reason) |r| detail.reason = alloc.dupe(u8, r) catch null;
                if (turn.diagnostic) |x| detail.diagnostic = .{ .reason = x.reason, .offset = x.offset, .path = alloc.dupe(u8, x.path) catch "" };
                detail.usage = shared.Usage.cloneOptional(alloc, turn.usage) catch null;
            }

            /// Scope-teardown close. Lazy sessions that never started skip the driver entirely.
            fn close(sess: *Session, deadline: std.Io.Timestamp) void {
                const rs = sess.run;
                sess.state.store(.closed, .release);
                const started = sess.driver_session != null;
                var confirmed = true;
                if (sess.driver_session) |*ds| {
                    if (std.Io.Clock.awake.now(rs.io).nanoseconds >= deadline.nanoseconds) {
                        confirmed = false;
                        rs.recordCloseError(sess, "close deadline expired before native release");
                    } else if (rs.driver.closeSession(ds, rs.io, .{ .deadline = deadline, .timeout_ms = null })) |result| {
                        var res = result;
                        defer res.deinit();
                        confirmed = res.release_confirmed;
                        if (!confirmed or res.warning != null) rs.recordCloseError(sess, res.warning orelse "native session release was not confirmed");
                    } else |_| {
                        confirmed = false;
                        rs.dropCloseError();
                    }
                    rs.driver.deinitSession(ds);
                    sess.driver_session = null;
                }
                rs.journal.append(rs.io, .{ .session_closed = .{ .scope = sess.owner_scope.path_bytes, .session = sess.id, .started = started, .release_confirmed = confirmed } });
            }
        };
    };
}

/// Maps a raw or typed turn outcome to its journal disposition and failure reason.
fn classify(outcome: anytype) struct { types.TurnEnd, ?[]const u8 } {
    return switch (outcome) {
        .completed => .{ .completed, null },
        inline else => |x, tag| .{ @field(types.TurnEnd, @tagName(tag)), x.reason },
    };
}

fn isBlank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\n").len == 0;
}

fn emit(out: ?[]u8, at: usize, bytes: []const u8) error{PromptTooLarge}!usize {
    const end = std.math.add(usize, at, bytes.len) catch return error.PromptTooLarge;
    if (out) |o| @memcpy(o[at..end], bytes);
    return end;
}

fn freeUsage(gpa: Allocator, usage: shared.Usage) void {
    for (usage.models.entries) |e| gpa.free(e.key);
    gpa.free(usage.models.entries);
}
