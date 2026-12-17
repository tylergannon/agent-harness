# Sprint 0019 Peer Critique (ChatGPT Astra 6.3)

## 1. Executive verdict

**Neither draft is implementation-ready.** Gemini covers substantially more of the requested product and has the better understanding of the Codex execution contract. Claude has the better instinct for simplifying ownership and isolating protocol parsing, but introduces several serious correctness regressions and explicitly defers required functionality.

The most dangerous defect is shared confidence in process supervision without a complete account of who owns the PID, who owns each pipe, when a child is reaped, and what cancellation does to those resources.

| Dimension | Gemini | Claude |
|---|---|---|
| Sprint intent coverage | Strong, with settlement gaps | Incomplete, several explicit scope violations |
| Zig 0.17.1 API accuracy | Mixed, critical misunderstanding of `Child.wait` cleanup | Mixed, correct `MultiReader` discovery but incorrect lifecycle assumptions |
| Codec design | Better starting point, unsafe diagnostic lifetime | Unnecessary generic extension with an invalid skipping strategy |
| Ownership | Excessive public surface and contradictory event ownership | Cleaner lifetime model, insufficient event and outcome contracts |
| Process supervision | Viable direction after substantial correction | Unbounded retained-pipe behavior and unsafe post-reap signaling |
| Crash safety | Better foundations, incomplete durable outcome and close semantics | Destructive close and insufficient recovery metadata |
| Codex CLI protocol | Substantially closer | Multiple material wire and settlement errors |
| Verification | Better fixture coverage | Better fault-injection and delivery discipline |

**Recommendation:** Use Gemini as the product-coverage baseline. Incorporate Claude's pure protocol fold, simpler lifetime boundaries, failure-injection tests, and delivery requirements. Rewrite process supervision and durable settlement before assigning implementation work.

### Evidence and limits

Draft citations below use **G** for Gemini and **C** for Claude, followed by source line numbers. **STD** refers to `/usr/lib/zig/std/`, verified through `zig env` on the installed `/usr/bin/zig` compiler, version `0.17.1`, targeting `x86_64-linux`.

The pinned `zig-clap` source was checked at commit `16536116d63546662a96e7b8d6111334704206dc`. Product and provider comparisons use the four specified Rust inventory documents. Claims about exact fixture internals, live Codex behavior, and Rex payload syntax remain unverified where those documents do not establish them.

This is a source-level planning review. The proposed implementations have not been compiled or exercised.

## 2. Blocking findings

| Priority | Draft | Finding | Required correction |
|---|---|---|---|
| P0 | Gemini | A canceled `Child.wait` loses the child handle and closes its pipes even when the child remains alive. | Establish a single reap owner and independent pipe ownership. |
| P0 | Claude | Missing `turn.started` is treated as proof that delivery never happened. | Classify interrupted post-dispatch execution conservatively. |
| P0 | Claude | `--close` deletes retained session state and has no release-confirmation report. | Preserve history, persist closure, support retryable archival. |
| P0 | Claude | `MultiReader` waits for pipe completion before checking child exit. | Observe child exit independently and bound post-exit draining. |
| P0 | Claude | Unconditional group `SIGKILL` after reap can target a reused process group. | Finish necessary group signaling before relinquishing PID ownership. |
| P0 | Both | Linux fork/exec contracts leave signal inheritance, descriptor collisions, and spawn-error cleanup underspecified. | Specify the complete parent/child resource transaction. |
| P0 | Both | Directory fsync may operate on an `O_PATH` descriptor. | Open syncable directories explicitly and test actual fsync failures. |
| P0 | Gemini | Dynamic map diagnostic keys can reference a freed result allocation. | Use independently owned diagnostic storage or stable index segments. |
| P0 | Claude | Generic `.unknown_keys = .ignore` reuses a structural probe as a JSON validator. | Remove the extension from this sprint. |
| P0 | Both | Durable outcome and continuation rules do not cover every persistence failure. | Define one fail-closed settlement protocol. |
| P1 | Claude | Required routing flags, tool filtering, schema behavior, and steering API are deferred or altered. | Restore the explicit Sprint 0019 scope. |
| P1 | Gemini | Event ownership is contradictory and the proposed bounded channel lacks enforceable accounting. | Choose one synchronous borrowing contract with explicit duplication. |

## 3. Codec and compiler accuracy

### 3.1 Both correctly identify the missing map feature

G39–40, G104–137 and C73–90 correctly identify that the landed codec cannot represent arbitrary JSON object keys.

The current implementation recognizes ordinary closed structs, supported scalar types, arrays, slices, optionals, exhaustive enums and tagged unions. A struct wrapping `entries: []const Entry` would currently encode as an object containing an `entries` array.

Relevant implementation points:

- `zig/src/meta.zig:287–345` validates supported types.
- `zig/src/meta.zig:419–455` computes workspace bounds.
- `zig/src/meta.zig:458–472` determines maximum allocation alignment.
- `zig/src/decode.zig:137–218,336–405` implement measurement and construction.
- `zig/src/encode.zig:73–113` implements wire encoding.
- `zig/src/schema.zig:57–89,118–147` emits closed object schemas.

Adopt an insertion-ordered entry slice with linear lookup. Configuration maps are small enough that introducing a persistent hash table would complicate both ownership and exact-block allocation for little benefit.

Claude's `get() ?*const V` is preferable for potentially large values, provided the returned pointer explicitly borrows the map's lifetime.

### 3.2 Gemini's dynamic diagnostic path contains a use-after-free

**G135 proposes reporting duplicate keys through `.{ .field = key }`. This is unsafe.**

The key is decoded into the result block during construction. On an error, `zig/src/root.zig:87–99` frees that block through `errdefer`. Meanwhile, `diag.record` copies `Segment` values into caller-provided storage without copying the bytes behind `.field`.

See `zig/src/diag.zig:19–26,38–60`.

A caller inspecting the diagnostic after a failed decode can therefore dereference freed memory. Using workspace scratch for the key merely changes when the dangling reference becomes observable.

The simplest correction is an entry-index diagnostic with a byte offset. For example, the diagnostic could identify `roles`, entry 3, and the offending key's opening quote. If exact decoded dynamic names are required, introduce an explicit caller-owned diagnostic text buffer with documented truncation.

Add a regression that frees or poisons both workspace and result storage before inspecting the diagnostic.

### 3.3 Gemini understates map implementation work

G40 estimates approximately 140 LOC. That estimate has no demonstrated basis.

The design must explicitly address:

- Map recognition before ordinary struct handling.
- Reachable value types, recursive references and fixed-shape classification.
- Entry alignment and checked multiplication.
- Text allocation for decoded keys.
- Measurement facts in precisely the order consumed by construction.
- Depth accounting for the object itself and nested values.
- Schema generation for maps inside optionals, structs and recursive types.
- Duplicate detection on **decoded** keys, including escaped equivalents.
- Encoding invalid UTF-8 keys and manually constructed duplicate entries.
- Diagnostic lifetime on both passes.

`zig/src/layout.zig:46–104` already provides the appropriate bucket cursor machinery. Reuse it.

Gemini's `Bounds.unbounded` decision is a reasonable conservative first implementation. Its statement that this matches all unbounded slices is imprecise. `meta.zig:23–33,425–449` allows some unbounded slices to retain bounded workspace requirements when their elements require no additional facts.

Claude's `max_items` support is additional work. The existing metadata accepts `max_items` only on non-text slices and optional non-text slices (`meta.zig:204–208`). Its bounds computation explicitly accesses the slice pointer child (`meta.zig:436–440`). Teaching the entire mechanism about maps is unnecessary for this slice unless a concrete caller requires it.

**Recommended scope:** unbounded map workspace, explicit practical input limits, and a deterministic bound on duplicate-check work. Preserve existing fixed-shape fast paths.

### 3.4 Gemini's duplicate checking needs an actual bound

G135 leaves a choice between a map-entry guard and probe-budget accounting. That is an unresolved algorithmic decision.

Comparing each decoded key against all previous keys can become expensive with many long, nearly identical keys. A vague promise to use the probe budget is insufficient. In particular, `zig/src/workspace.zig:190–214` initializes construction's `probe_remaining` to zero, and `root.zig:94–98` does not supply a construction budget.

Use a documented entry limit and input-size limit, or explicitly initialize and charge a comparison-byte budget. Test a large common-prefix input, duplicate escaped keys and the exact rejection boundary. Preserve the distinction between wire errors and resource exhaustion.

### 3.5 Claude's `.unknown_keys = .ignore` should be rejected

C11, C75–90 and C375 propose a second generic codec extension for Codex's evolving event format.

The extension is unnecessary, and its proposed implementation is incorrect.

1. `zig/src/meta.zig:170–186` rejects the `unknown_keys` declaration today.
2. `decode.zig:264–291,440–468` rejects unknown and oversized keys in both passes.
3. `cursor.zig:434–487` implements `skipValue` for a bounded discriminator probe. It is a structural skipper.
4. `cursor.zig:196–201` skips bare scalar tokens without validating them.
5. `cursor.zig:217–230` identifies string boundaries without fully validating escapes.
6. Construction's default probe budget is zero, as discussed above.

For example, skipping an unknown member containing `[1,]`, an invalid bare token, or an invalid escaped string through this machinery does not establish valid JSON.

The proposed extension would also require consistent changes to measurement, construction, fixed-root decoding, union handling, metadata, schema emission and adversarial tests.

Claude's further claim at C223 that `error.UnknownTag` can safely be treated as an unknown valid event is false. `decode.zig:83–94,100–132` can reject a discriminator before validating the remainder of the object. A malformed document can therefore produce `UnknownTag`.

**Keep `Codec(T)` closed.** Use a provider-local parser for extensible Codex JSONL.

### 3.6 Neither draft completely specifies strict JSON validation

Gemini's `std.json.Scanner` direction is appropriate. Its approximately 90-line estimate overlooks escaped strings, partial tokens, duplicate keys and nesting limits.

The installed stdlib establishes the following:

| API | Actual behavior |
|---|---|
| `STD/json/Scanner.zig:124–156` | `nextAllocMax` handles both borrowed and allocated string/number tokens. |
| `STD/json/Scanner.zig:252–270` | `skipValue` consumes tokens from complete input. |
| `STD/json/Scanner.zig:1393–1410` | `validate` verifies JSON syntax. It does not enforce unique object keys. |
| `STD/json/Scanner.zig:1571` | The default maximum allocated value length is 4 MiB. |
| `STD/json/static.zig:19–35` | Duplicate fields default to rejection, with explicit parsing options available. |
| `STD/json/dynamic.zig:133–173` | Dynamic object parsing checks duplicate decoded keys through `getOrPut`. |

For schema input and structured answers, a short-lived `std.json.Value` parse with duplicate rejection is a reasonable simple implementation. Bound input and temporary allocations, avoid needless numeric conversion, and preserve the original JSON bytes for output.

For Codex events, use a provider-local parser that validates the complete line, extracts the relevant fields and preserves unknown events. A bounded dynamic parse is acceptable initially if its peak memory is tested. A scanner can replace it when measurements justify the extra complexity.

A 32 MiB event limit combined with `Scanner.nextAlloc`'s 4 MiB default needs an explicit decision. Otherwise a legal large event will unexpectedly fail.

### 3.7 Optional fields and allocation ownership

Gemini is substantially better about declaring `.require_nullable_fields = false`.

Claude's abbreviated `Role`, `Router`, `ToolFilter`, `Compaction`, `Item` and `WireUsage` sketches are dangerous if implemented literally. A nullable Zig field with `= null` does not automatically become optional on this codec's wire. See `zig/src/meta.zig:190–209` and `zig/README.md`, “Typed JSON answers.”

Similarly, Gemini's nullable-field declarations do nothing for nonoptional numeric fields such as `Tokens.input`. Missing provider counts require explicit normalization or genuinely optional wire fields.

Both plans should specify the actual decode lifecycle:

1. Initialize an expandable workspace with scratch allocation.
2. Call `decodeWithWorkspace` with a separate result-lifetime allocator.
3. Release the workspace immediately after decoding.
4. Release the result arena when its owning configuration, session or report expires.

`zig/src/root.zig:39–48` makes direct `decode` a compile error for expandable workspaces. The returned `T` contains no general-purpose block handle that lets callers individually free its internal slices. A result arena is the straightforward ownership solution.

One additional Gemini wire mismatch deserves correction. G202 uses `[20]u8` for an RFC 3339 timestamp. `encode.zig:85–93` serializes arrays as JSON arrays. Use a text slice for a JSON timestamp, or choose a numeric timestamp deliberately.

## 4. Process supervision and Linux correctness

### 4.1 Both drafts correctly identify the stdlib gap

G23–25 and C191, C330 are correct.

`STD/process.zig:383–464` supports `.pgid`, environment replacement, cwd and standard streams. It exposes no Linux parent-death signal setting or general pre-exec callback.

`STD/Io/Threaded.zig:15535–15554` applies `setpgid(0, pid)` and proceeds to execution. Darwin uses `posix_spawnattr_setpgroup` and `SETPGROUP` at lines 17650–17665.

A narrowly scoped Linux spawn implementation is justified by the chapter's explicit `PR_SET_PDEATHSIG(SIGTERM)` requirement.

The drafts' shared 120-line estimate should be discarded. Correct descriptor handling, signals, error reporting and partial initialization determine the size.

### 4.2 The fork child must be a syscall-only boundary

Claude correctly recognizes the multithreaded parent hazard at C409. Its conclusion that avoiding libc makes the operation safe is overstated.

The Linux restriction concerns inherited process state after a multithreaded fork. The child must avoid potentially locked allocators, runtime logging, synchronization, buffered I/O, panic paths and arbitrary callbacks until execution. A pure-Zig allocator can deadlock just as effectively as a libc allocator. See [fork(2)](https://man7.org/linux/man-pages/man2/fork.2.html).

The stdlib itself explains this problem at `STD/Io/Threaded.zig:15433–15445`.

Require the following spawn transaction.

**Before fork**

- Validate all path, argument and environment strings for embedded NUL.
- Prepare executable lookup, cwd, sentinel-terminated argument and environment vectors.
- Establish the process-group and signal-mask policy.
- Create every pipe with `CLOEXEC` atomically.
- Prepare all child descriptor mappings, including the exec-error descriptor.
- Record the parent PID and install parent-side cleanup for every acquired resource.

**In the Linux child**

- Use checked raw system calls only.
- Establish default dispositions and a deliberate signal mask, including `TERM`, `INT`, `HUP` and `PIPE`.
- Establish the process group and parent-death signal while preventing the inherited parent handler from consuming the signal.
- Recheck parent identity after installing the death signal.
- Apply cwd and descriptor mappings.
- Close unintended descriptor copies.
- Execute the prepared program.
- On every setup or execution failure, write a compact failure record and terminate through `linux.exit_group`.

**In the parent**

- Close all child-only ends immediately.
- Resolve the exec handshake before claiming successful launch.
- On reported setup failure, close the remaining descriptors and reap the failed child.
- On handshake interruption or ambiguity, retain ownership and run cleanup. Never lose a live PID through an error return.

Both drafts currently leave meaningful holes in this sequence.

### 4.3 Several raw API sketches need correction

| Draft claim | Zig 0.17.1 verification |
|---|---|
| C191 `linux.pipe2(.{ .CLOEXEC = true })` | Incorrect signature. `STD/os/linux.zig:1905` requires `pipe2(fd: *[2]fd_t, flags: O) usize`. |
| G443 `envp: []const [*:0]const u8` | Insufficient as an `execve` argument by itself. `STD/os/linux.zig:1087` requires a null-terminated vector of nullable sentinel pointers. |
| G499 raw `linux.prctl` | Correct five-argument shape. `STD/os/linux.zig:3273–3275,9902–9904`. Check the raw return value. |
| G37 `posix.prctl` | Real API returning `PrctlError!u31`, with a tuple of optional arguments. `STD/posix.zig:1296–1320`. |
| C183 `wait4(WNOHANG)` | Raw `linux.wait4(pid, &status, flags, usage)` returns `usize`. Decode errno separately and distinguish zero from a reaped PID. `STD/os/linux.zig:2256–2264`. |
| C187 `Child.Term` | `.stopped` carries a `std.posix.SIG` payload. `STD/process/Child.zig:94–99`. |
| G37/C193 `posix.kill(-pid, sig)` | Valid. Missing group is `error.ProcessNotFound`, permission failure is `error.PermissionDenied`. `STD/posix.zig:382–391`. |
| C191 `Io.File` construction | The handle and nonblocking flags match the stdlib's own pipe wrapping at `STD/Io/Threaded.zig:15569–15583`. |

`std.process.Environ.Map.createPosixBlock` already prepares the environment vector in the appropriate shape. See `STD/process/Environ.zig:48–56,381–406`. Avoid reinventing it.

### 4.4 PATH resolution is insufficiently specified

Both drafts say to resolve the executable before fork. Neither defines what that means for relative paths, relative PATH components, missing PATH, executable permissions or candidates that fail execution.

`STD/process.zig:389–392` explicitly says the replacement environment's PATH does not control executable resolution. The Threaded implementation obtains the parent PATH at `STD/Io/Threaded.zig:15459–15460`, changes cwd before execution, then searches candidates in `posixExec` at lines 17364–17405.

The custom launcher should define compatible, deliberate behavior:

- Explicit paths containing `/` bypass PATH search.
- Relative paths have documented workdir semantics.
- PATH selection is separate from the child environment allowlist.
- Search candidates and sentinel strings are prepared before fork.
- Execution errors distinguish missing executable, non-executable candidate, invalid executable and failed cwd setup.
- A preflight existence check never substitutes for the actual `execve` result.

Include the archive command in exactly the same launcher and environment policy.

### 4.5 CLOEXEC alone does not close the descriptor problem

Both drafts recognize `CLOEXEC`, but neither specifies a collision-safe mapping strategy.

If stdin, stdout or stderr was closed before the harness started, `pipe2` can allocate descriptor 0, 1 or 2. A naïve sequence of `dup2` operations can overwrite a later source. A same-descriptor duplication also fails to clear the original close-on-exec flag. See `STD/os/linux.zig:1055–1067` and [dup(2)](https://man7.org/linux/man-pages/man2/dup.2.html).

Require the launcher to reserve or relocate mapping sources above descriptor 2 before remapping. Protect the exec-error descriptor from collisions. Explicitly account for unrelated descriptors inherited from an embedding application.

The stdlib's rationale for atomic pipe creation is particularly relevant for concurrent launches at `STD/Io/Threaded.zig:15387–15413`.

Test:

- Each standard descriptor individually closed before launch.
- Simultaneous launches from separate tasks.
- An unrelated deliberately inheritable descriptor.
- Descriptor cleanup after every failed setup stage.
- Actual child descriptor inventory after exec.

### 4.6 Exec-error reporting needs a complete protocol

G505 and C191 both equate error-pipe EOF with successful execution. That is only evidence that no complete setup error was received. A child killed before reporting can also close the error pipe.

The stdlib uses an eight-byte error record with partial-write handling and `EINTR` retries at `STD/Io/Threaded.zig:15914–15967`. A custom four-byte record is acceptable if both ends define and fully implement it.

The custom design must distinguish:

- A complete pre-exec failure report.
- Clean EOF without a report.
- Truncated reports.
- Parent read failure.
- Cancellation while the handshake is unresolved.

Only a confirmed pre-exec failure establishes that the native provider was never dispatched. The provider's exit status and protocol still decide the outcome after a clean handshake.

### 4.7 Parent-death delivery is not an orphan-prevention guarantee

G786 explicitly claims orphan prevention even on hard parent death. C406 relies on the same assumption.

That guarantee is false.

Linux associates `PR_SET_PDEATHSIG` with the creating **thread**. Descendants do not inherit the setting through fork. It can be cleared by privileged execution or credential changes, and `SIGTERM` can be ignored or handled. A parent identity check closes one race but does not provide descendant containment. See [PR_SET_PDEATHSIG(2const)](https://man7.org/linux/man-pages/man2/PR_SET_PDEATHSIG.2const.html).

Claude's observation at C314 is worth retaining, with one qualification. A logical Zig task does not automatically guarantee permanent OS-thread affinity across every possible `std.Io` backend. State the supported backend assumptions and test on Bob's default `Io.Threaded`.

For hard parent death, promise the configured leader death signal and conservative recovery. Do not promise group-wide termination after the process responsible for escalation has itself died.

## 5. Waiting, pipe draining and cancellation

### 5.1 Gemini's `Child.wait` assumption is the most serious stdlib error

G26–28, G466–472 and G566 treat cancelable waiting as though it preserves a reusable child handle.

The first half is true. The second half is false.

`STD/Io/Threaded.zig:15770–15793` contains an unconditional `defer childCleanupPosix(child)` around the wait operation. `wait4` participates in cancellation.

`childCleanupPosix`, lines 15893–15907, closes every attached standard stream and sets `child.id = null`.

Consequently:

1. The waiter receives cancellation while the child is still running.
2. `wait` returns `error.Canceled`.
3. Deferred cleanup closes the pipes and invalidates the PID in `Child`.
4. A later `child.kill(io)` sees a null ID and returns immediately.
5. The child may still be alive or eventually become a zombie.

The same cleanup also occurs on successful wait. Concurrent readers borrowing pipe descriptors from that `Child` can race with closure, lose buffered data, or encounter a reused descriptor.

**Do not implement Gemini's design by racing a standard `Child.wait` against a deadline and attempting recovery through that handle.**

The raw Linux `Process.wait` proposal can have different semantics, but those semantics must be explicitly implemented and tested. The Darwin fallback also needs ownership transfer before using the standard wait implementation.

Claude correctly observes that `Child.kill` is insufficient. `STD/Io/Threaded.zig:15849–15891` sends `TERM` to the individual PID and blocks waiting. There is no process-group escalation.

### 5.2 Claude's `MultiReader` discovery is useful, but its lifecycle is broken

C271–276 and C335 correctly identify the following real APIs:

- `STD/Io/File/MultiReader.zig:43–57` — `Buffer(n)`, `toStreams`, `init`.
- Lines 99–107 — `deinit` cancels the batch before freeing stream buffers.
- Lines 113–130 — `reader` and `checkAnyError`.
- Lines 195–233 — `fill`.
- `STD/Io.zig:686–706` — concurrent batch errors and cancellation.

`fill` can return `error.Timeout`, `error.Canceled`, `error.ConcurrencyUnavailable` or `error.EndOfStream`. C339's uncertainty about these signatures can be resolved now.

The important semantic corrections are:

- A successful `fill` means at least one stream operation completed.
- One stream's EOF or error is stored in its context.
- Aggregate `EndOfStream` means there are no remaining stream completions.
- `checkAnyError` is necessary to distinguish clean exhaustion from read failure.
- `unused_capacity` is a growth target. It is not a memory limit.
- Reader operations that refill internally can call `fillUntimed` with `.none` (`MultiReader.zig:149–193`).

A deadline-aware loop should inspect already-buffered bytes and consume them explicitly. Calling an apparently convenient line-reading operation that refills internally can silently escape the intended deadline.

More importantly, `MultiReader` does not tell the caller when the process leader exits.

Claude waits for EOF before checking exit. If a descendant retains stdout or stderr, the result can be a 20-minute wait or an infinite wait with `.none`.

C393's assertion that the turn deadline solves this is unacceptable. The intent requires bounded retained-output completion independent of a long normal turn timeout.

### 5.3 Gemini has the stronger retained-pipe model

G561–569 and G787 correctly distinguish three events:

- Leader exit.
- Pipe EOF.
- Cancellation.

Retain that distinction.

The installed Threaded implementation supports cancellation-aware reads and writes:

- `STD/Io/File.zig:464–476` — `readStreaming` takes a vector of mutable buffers. EOF is `error.EndOfStream`, and a zero-length result is permitted.
- `STD/Io/Threaded.zig:10052–10071` — `readv`, `EINTR`, cancellation and EOF handling.
- `STD/Io/Threaded.zig:11159–11185` — `writev`, cancellation and `BrokenPipe`.

This supports blocking streaming operations without an application-level 20 ms polling loop. It does not guarantee instantaneous cancellation in every environment.

Define prompt completion, stderr draining and stdout framing independently. Retain at most 16 KiB of diagnostics while continuing to consume the stream. Reject a partial final JSONL line and a line exceeding 32 MiB before unbounded buffer growth.

### 5.4 Claude's regular-file stdin is defensible but incomplete

C177, C268–270 and C392 remove an entire concurrent stdin writer. That is a legitimate simplicity improvement.

It also introduces a private prompt file, offset handling, cleanup obligations and an additional crash residue containing user data.

Writing through a newly created descriptor and passing the same descriptor to the child can leave stdin positioned at EOF. The child needs a readable descriptor positioned at offset zero.

A stronger version of Claude's proposal uses a private temporary regular file, prepares a separate readable descriptor, and unlinks the temporary name before launching where supported. This removes both retained-input deadlocks and persistent prompt residue.

Alternatively, retain Gemini's concurrent writer. It must be joined on every path, canceled when the leader exits, and tolerate `BrokenPipe`.

Do not implement both mechanisms initially.

### 5.5 Neither draft has a safe group-escalation algorithm

C193 explicitly sends `SIGKILL` to the process group after every reap.

This is dangerous. Once the leader has been reaped and the original process group disappears, the numeric identifier can be reused. An unconditional late negative-PID signal can affect unrelated processes.

It also violates an important product distinction. Successful provider execution can leave legitimate background services. The supplied CLI inventory explicitly includes surviving-background-service regression evidence (`cli.md:22`).

Gemini's competing waiter and teardown paths risk double wait, premature reap or losing escalation when the leader exits before its descendants.

**Recommended Linux model:**

1. One supervisor owns the unreaped PID.
2. Observe leader exit independently from stream exhaustion.
3. Keep ownership until necessary cancellation-related group signaling is complete.
4. On cancellation, send group `TERM`, allow bounded grace, escalate remaining group members with `KILL`, and reap the direct child exactly once.
5. On normal exit, bound pipe draining without indiscriminately killing successful background work.
6. Release all corresponding descriptors after their users finish.

Linux provides `waitid(..., W.EXITED | W.NOWAIT, ...)` for non-consuming exit observation (`STD/os/linux.zig:2266–2275,4665–4671`). A pidfd is another viable Linux exit notification mechanism (`STD/os/linux.zig:3305`). See [wait(2)](https://man7.org/linux/man-pages/man2/waitpid.2.html) and [pidfd_open(2)](https://man7.org/linux/man-pages/man2/pidfd_open.2.html).

Choose one tested implementation. A small isolated supervisor is sufficient. A general-purpose process framework would be needless scope.

Neither draft should claim that the harness can reap arbitrary grandchildren. It can signal members of its owned process group and reap children for which it has actual wait ownership.

### 5.6 `Io.Select`, cancellation protection and `recancel`

Gemini correctly identifies the critical `Select.cancel` buffer requirement. Its CLI description still mixes incompatible ownership models.

`STD/Io.zig:1572–1592` defines `Select.concurrent` as returning `ConcurrentError!void`. It does not return an individually cancelable `Future`.

`STD/Io.zig:1599–1604,1621–1645` establishes that:

- `await()` is cancelable.
- `cancel()` cancels the remaining group and waits.
- Insufficient remaining result capacity can deadlock.
- Owned results must be drained until `null`.

G755's instruction to cancel the `.turn` future inside a `Select` is therefore incomplete. Either put the turn and watchers in one select and drain its results, or explicitly own a separate future with a single completion/cancellation owner.

Claude has a related problem at C290. A separately started future cannot safely have one task awaiting it while another concurrently calls `cancel`. `Future.await` and `Future.cancel` are explicitly non-threadsafe (`STD/Io.zig:1301–1324`).

Both plans need cleanup on partial task creation failure. `io.concurrent` can return `error.ConcurrencyUnavailable` (`STD/Io.zig:2558–2575`). If the third worker fails to start, the first two still have to be canceled and joined.

Claude's unconditional `io.recancel()` policy at C264 also needs correction.

`STD/Io.zig:1434–1441` says `recancel` asserts that this task previously consumed `error.Canceled`. `STD/Io/Threaded.zig:2425–2439` treats invalid use as unreachable.

Only re-arm cancellation when the current task actually consumed it and deliberately converted it to a domain outcome. A timer expiry, observer rejection, or cancellation observed by another worker does not satisfy that precondition.

Both plans correctly use `io.swapCancelProtection(.blocked)` in principle. Its scope must stay narrow and restore the previous state (`STD/Io.zig:1451–1473`).

Protect teardown and persistence. Do not protect an unrestricted wait for a still-running provider.

Convert the caller's timeout to one absolute deadline at turn entry. `STD/Io.zig:1251–1273` provides `Timeout.toDeadline`. Reusing a relative duration on every read can indefinitely extend a busy turn.

## 6. Signals and stdin EOF

### 6.1 Claude's signal-handler claim exceeds the API guarantee

C290, C315 and C354 propose calling `Io.Event.set(io)` directly from the signal handler.

The implementation is more nuanced than the draft admits.

`STD/Io.zig:2061–2066` performs an atomic exchange and may call `io.futexWake`. That call dispatches through the I/O vtable at `Io.zig:1705–1708`. The Threaded implementation eventually performs a Linux futex wake (`Io/Threaded.zig:1136–1168,2576–2581`).

This establishes the current Linux implementation. It does not establish an async-signal-safety contract for arbitrary `std.Io` backends.

A worked example using this pattern is insufficient evidence for a public library guarantee.

Prefer Gemini's self-pipe direction for the CLI, with explicit async-signal-safe behavior. A Linux `signalfd` implementation is also viable if signals are blocked consistently before worker creation.

`STD/posix.zig:948–967,1235–1246` provides `sigaction`, `sigprocmask` and `signalfd`. `STD/os/linux.zig:7037–7042` provides the relevant signal descriptor flags and structure.

### 6.2 Both drafts mishandle the second-signal guarantee

Claude's `SA.RESETHAND` exists at `STD/os/linux.zig:4735–4743`. It restores the disposition of the particular delivered signal.

A first `SIGINT` followed by `SIGTERM` can therefore invoke two separate first-signal handlers. Gemini's manual restoration has the same problem unless it deliberately covers all three signals and addresses concurrent delivery.

See [sigaction(2)](https://man7.org/linux/man-pages/man2/sigaction.2.html).

The synthesized design must define:

- One global first-signal decision across `INT`, `TERM` and `HUP`.
- A reliable second-signal fatal path, including mixed signals.
- Safe installation and removal without writing to a closed or reused descriptor.
- A nonblocking notification write and a defined full-pipe policy.
- Restoration of inherited child signal masks before exec.
- No interference with the I/O backend's cancellation signal.

`STD/Io/Threaded.zig:1699–1709` installs handlers for `SIGIO` and `SIGPIPE`. It uses `SIGIO` to interrupt blocking syscalls at lines 1324–1337. Blocking or replacing that machinery casually can disable cancellation.

G753's explicit `SIGPIPE` ignore is redundant on the default initialized backend and changes process-wide behavior. Keep process signal policy confined to the CLI.

For `signalfd`, remember that signal masks are per-thread and preserved through exec. See [signalfd(2)](https://man7.org/linux/man-pages/man2/signalfd.2.html) and [signal(7)](https://man7.org/linux/man-pages/man7/signal.7.html).

### 6.3 Gemini's EOF watcher has a race in its stated integration

G492–494 and G854 specify that a non-pipe immediately returns `false`. G754–755 says the first `.stdin_eof` result cancels the turn.

Taken literally, a regular-file stdin or `/dev/null` can cause immediate cancellation.

Determine whether stdin is a FIFO before registering the watcher. Register no watcher for unsupported input, or reject the flag explicitly. Distinguish actual EOF, cancellation, ordinary input bytes and I/O failure.

Claude's additional implicit prompt-from-stdin mode introduces unnecessary ambiguity with EOF cancellation. The intent requires a prompt and an opt-in EOF watcher. Keep that interface simple for this sprint.

## 7. Ownership and the three promises

### 7.1 Gemini's event ownership contract is internally contradictory

G197–208 states that callers own event allocations and free them. G629–636 says callers can move or clone an event, otherwise the session frees it. G730 states that the session frees the temporary copy after callback return.

The callback returns `anyerror!void`. There is no mechanism telling the producer that ownership was transferred.

A consumer following the first instruction can double-free. A consumer retaining a by-value struct copy can use freed slices.

**Adopt a single explicit contract:**

- A synchronous observer borrows an immutable event during the callback.
- Producer-owned bytes remain valid through that callback.
- `event.dupe(result_allocator)` creates an independent retained value.
- Observer rejection is an explicit error that aborts execution and participates in settlement.
- Any asynchronous queue owns its cloned bytes and frees rejected or unread entries.

Claude's `Event.dupe` at C231–235 is the better starting point, but its `void` callback cannot communicate observer failure.

### 7.2 Gemini's bounded channel is speculative and incomplete

G639–646 adds a `BoundedEventChannel` with a 4 MiB byte limit. The provider permits 32 MiB lines.

What happens when a single legal event is eight times larger than the channel capacity?

An implementation that simply blocks until sufficient space exists will wait forever. `Io.Queue(Event)` manages its element capacity. It does not automatically account for the bytes referenced by slices.

Both the chapter and the three promises require explicit slow-reader behavior. Initially, document synchronous observers as prompt-return callbacks, support explicit duplication, and avoid a public queue API until a concrete asynchronous consumer requires it.

If a bounded adapter is retained, define oversized-event rejection, byte reservation, cancellation wakeup, stalled-reader behavior and ownership of every late result. Test all five.

### 7.3 Gemini's public API contains unowned cross-lifetime references

The largest unresolved cases are:

| Boundary | Problem | Correction |
|---|---|---|
| `Selection → Session` | G610 and G697 permit opening harness arguments to borrow selection memory. | Duplicate arguments and their bytes into session-owned storage, or consume them before returning. |
| `StoreConfig → Store` | G574–582 shallow-copies state-root and Codex configuration slices. | Document the borrow lifetime or own them. |
| `Store → Session` | G693 stores a pointer to a caller-owned `Store`. | Eliminate the pointer when possible or require and document that the store outlive the session. |
| `TurnReport → SessionHeader` | G377–406 and G671–680 contain independently owned usage and identity fields. | Deep-copy anything retained after report destruction. |
| `Session → observer` | Mutable header access during callbacks can permit reentrancy and concurrent mutation. | State the single-owner, non-reentrant callback contract. |
| `Provider → report` | The provider's arena-backed answer, usage and diagnostic strings may be temporary. | Transfer or duplicate them into the report's actual lifetime. |

`Session.runTurn` also returns a plain `TurnReport` despite allocating and persisting substantial state. G707–716 needs an explicit strategy for allocation failure, including failure while constructing an error report.

Claude's separate harness-error union is cleaner. Keep domain outcomes typed, provide a real error path for resource failures, and ensure post-dispatch resource failures still force conservative durable settlement.

### 7.4 Claude's per-turn arena can grow with the entire transcript

C308 assigns wire events and the growing last answer to turn-lifetime allocation.

If every event is decoded into the same arena, a long stream retains all decoded events until the turn ends. Replacing an answer slice does not release the old data in the general case.

The installed `ArenaAllocator` explicitly documents its most-recent-allocation-only individual free behavior at `STD/heap/ArenaAllocator.zig:1–7`.

Use:

- A per-line scratch allocator reset between frames.
- A separate bounded accumulator for the latest answer and usage.
- Session-lifetime storage for identity and persistent settings.
- Caller/result-lifetime storage for returned values.

The allocator itself is threadsafe when its backing allocator is threadsafe, but reset and deinitialization require exclusive access (`ArenaAllocator.zig:50–61,102–112`). `allocator()` embeds a pointer to the arena object (`ArenaAllocator.zig:34–44`). Moving an owner by value while retaining allocator handles pointing at its former address is unsafe.

Do not retain self-referential allocator handles across moves.

### 7.5 Both need one mutable session owner

Gemini's concurrent stdout task appears to invoke callbacks that mutate the session header while a supervisor also handles cancellation and settlement. An OS `flock` does not synchronize those tasks.

Claude's one-frame approach avoids much of this risk.

Use a single coordinator to own:

- Session state and its allocator.
- Identity checkpointing.
- Event sequencing and append order.
- Protocol settlement.
- Final report construction.

Workers should communicate owned results or strictly scoped immutable data. Their completion must precede release of the relevant descriptors, arenas and session lock.

## 8. Crash safety, locking and archival

### 8.1 Atomic publication is correctly identified, but incompletely implemented

G34–36, G433, C166–168 and C334 mostly identify the correct APIs.

| Operation | Correct Zig implementation |
|---|---|
| Create config | `createFileAtomic(..., .{ .permissions = .fromMode(0o600), .replace = false })`, flush, file sync, `link`, directory sync |
| Replace checkpoint | `createFileAtomic(..., .{ .permissions = .fromMode(0o600), .replace = true })`, flush, file sync, `replace`, directory sync |
| Cleanup | Always call `deinit`, including after successful publication |

Exact references:

- `STD/Io/Dir.zig:1877–1886,1932–1939`
- `STD/Io/File/Atomic.zig:21–38,40–63,65–86`
- `STD/Io/Threaded.zig:4848–4919,4959–4980`

On Linux, non-replacement publication may use `O_TMPFILE`, falling back to a named temporary file. Replacement requires a named temporary file. `Atomic.link` handles no-overwrite publication using the appropriate path.

Gemini omits `deinit` and directory synchronization from several config-publication descriptions. Claude correctly includes explicit buffered writer flushing and atomic cleanup.

Neither operation automatically provides parent-directory durability.

### 8.2 Both drafts miss the Linux `O_PATH` fsync trap

This is a concrete implementation blocker.

`STD/Io/Dir.zig:466–474` defaults directory iteration to `false`.

`STD/Io/Threaded.zig:5480–5489` sets `O_PATH` on supported systems when iteration is disabled.

An `O_PATH` descriptor cannot be used for ordinary fsync. Claude's C339 proposal to reinterpret the descriptor as an `Io.File` does not change how that descriptor was opened.

Worse, `fileSyncPosix` at `STD/Io/Threaded.zig:8923–8944` treats `BADF` and `INVAL` as programmer errors.

Open every directory requiring synchronization with a suitable readable descriptor, such as `.iterate = true` on the verified Linux backend. Use a small checked directory-sync helper with explicit platform behavior.

See [open(2)](https://man7.org/linux/man-pages/man2/open.2.html) and [fsync(2)](https://man7.org/linux/man-pages/man2/fsync.2.html).

Also sync parent directories after publishing newly created session directories. Syncing files inside a session directory cannot by itself guarantee that the directory's own name survives a crash.

### 8.3 Lock acquisition needs stronger confinement

Both drafts correctly identify `File.tryLock(io, .exclusive)`.

`STD/Io/File.zig:627–654` declares the error union and boolean return. `STD/Io/Threaded.zig:9699–9726` implements `LOCK_EX | LOCK_NB`, returns `false` on contention, and distinguishes unsupported locking from other failures.

Claude's C166 example nevertheless follows symlinks. `Dir.CreateFileOptions` at `STD/Io/Dir.zig:589–632` has neither `follow_symlinks` nor an append option. `dirCreateFilePosix` at `STD/Io/Threaded.zig:4451–4459` confirms the actual flags.

Gemini requests `O_NOFOLLOW` and `O_APPEND`, but does not explain how they are obtained.

Require:

- Strict `session_` plus 32 lowercase hexadecimal digits.
- Directory-relative operations through verified directory handles.
- No-follow handling for session directories, lock files, records and logs.
- Regular-file checks, appropriate ownership, and single-link checks for private retained files.
- Exclusive creation of fresh lock and session files where applicable.
- A minimal native open helper where the high-level API lacks the required flags.
- Verification of existing permissions, rather than assuming a creation mode repairs an existing file.
- No mutation of records or event logs before acquiring the session lock.

The architecture document already calls out confined storage, inode checks and single-link files in §5.

Critically, `owner.lock` must remain a stable inode. Never unlink it to recover a stale lock. Replacing a locked file allows a second owner to lock a different inode.

### 8.4 Child lock inheritance is a product decision

Claude's C29 and C166 describe lock inheritance as a Rust quirk and claim that `CLOEXEC` means children never hold the lock.

That is inaccurate. `fork` duplicates the open file description. `CLOEXEC` affects successful exec, and duplicate descriptors can share the same advisory lock. See [flock(2)](https://man7.org/linux/man-pages/man2/flock.2.html).

The underlying product requirement is preventing conflicting native work after owner death. The old implementation's particular lease descriptor number is incidental.

For this sprint, keeping the lock private to the harness is reasonable if:

- A clean owner release follows task completion and child reap.
- A crashed `running` record categorically blocks continuation.
- Close cannot claim confirmed release while native activity or archival remains unresolved.
- Tests cover a surviving native leader after owner death.

Neither draft completely resolves the race where a hard-killed owner releases its lock while the native provider remains active.

### 8.5 Event logging needs a durable contract

Gemini's `{turn,seq,ts,kind,data}` envelope is a better foundation for retained history, although `data_json: []const u8` will encode as an escaped JSON string through the existing codec unless handled deliberately.

Claude's raw provider lines mixed with `agent.*` events are simpler but create namespace collisions and unclear turn boundaries. C271 also appends raw bytes before establishing valid JSON. A malformed native line can corrupt the supposedly valid JSONL history.

Adopt one minimal unambiguous event format. Preserve raw native payloads in a documented representation. Include turn identity, sequence and origin. Encode malformed-input diagnostics safely.

Every append must handle short writes. `STD/Io/File.zig:619–625` provides `writeStreamingAll`. `File.writer` defaults to positional operation (`File.zig:593–605`), so accidentally using it on a reopened log can overwrite prior records.

Define recovery for a partially written final line. A checkpoint requiring an outcome that cannot be verified from retained history must fail closed.

### 8.6 The state machine needs a complete settlement table

Gemini's G720–738 is closer to the intended contract. Claude's C266–280 contains several unsafe classifications.

The central error is using receipt of `turn.started` to establish whether the provider could have received a prompt. An acknowledgement can be lost.

| Situation | Required outcome | Continuation |
|---|---|---|
| Invalid schema before dispatch | `invalid_schema` | Preserve a valid resumed session |
| Invalid prompt, expired deadline or prior cancellation | Definite pre-dispatch failure | Preserve a valid resumed session |
| Confirmed execution setup failure | Definite failure | Preserve an existing valid native session |
| Resume rollout missing before launch | Definite preflight rejection of this attempt | Block dispatch until identity is reconciled |
| Interruption after possible dispatch, before `turn.started` | `uncertain`, acceptance unobserved | Refuse |
| Interruption after `turn.started` | `uncertain`, acceptance observed | Refuse |
| Protocol violation, incomplete stream, observer failure or abnormal exit after dispatch | `uncertain` | Refuse |
| Complete protocol, exit zero, missing or unchanged rollout | `uncertain` | Refuse |
| Verified completion with malformed structured answer | `invalid_output`, preserve answer and usage | Allow after durable settlement |
| Verified completion with valid answer | `completed` | Allow after durable settlement |
| Identity, event or outcome persistence failure after dispatch | Conservative uncertainty | Refuse |
| Reopening a free-lock `running` session | Recover as `uncertain` | Refuse |

C395's pre-acceptance rule must be removed. Gemini's G737 rule is also too broad. Merely having a previously retained native ID does not turn a confirmed pre-exec failure on a resumed session into uncertainty.

The distinction is whether dispatch could have happened during **this assignment**.

### 8.7 Both drafts incompletely enforce outcome-before-continuation

Gemini's `LastOutcome` records metadata and usage but no actual answer or invalid output. Claude writes an `agent.outcome` record without defining its essential contents.

Use an explicit sequence:

1. Acquire the session lock and validate the retained record.
2. Complete preflight and prepare all dispatch inputs.
3. Check cancellation and deadline immediately before dispatch preparation.
4. Persist the new turn's `running` checkpoint.
5. Recheck cancellation at the final launch boundary.
6. Dispatch and durably record native identity before exposing it.
7. Settle provider, stream and rollout evidence.
8. Append the complete typed outcome, including invalid output when applicable.
9. Sync the event log.
10. Atomically publish the final header and sync its directory.
11. Only then return a resumable report or print continuation advice.

If an outcome write succeeds but final header publication fails, reopening must remain conservative. A rename followed by failed directory sync is an ambiguous durability boundary. A retry must never automatically redispatch the assignment.

Gemini's G738 handles only `.completed` final-write failure. The same invariant applies to invalid output and every other outcome that could otherwise enable continuation.

### 8.8 Claude's destructive close is unacceptable

C160, C256 and C403 propose deleting records and the session directory.

This conflicts directly with `sessions.md:26` and `cli.md:14`. Closing preserves history, blocks continuation and reports whether native release was confirmed. Failed archival must be retryable.

Claude's API has a second contradiction. `Session.resume` rejects uncertain sessions, while `Session.close` requires a successfully opened session. The CLI therefore lacks a clean way to close precisely the sessions it directs users to close.

Adopt Gemini's store-level `closeSession` and separate `CloseReport`, with these corrections:

- Persist closure intent before invoking archive.
- Block continuation immediately after durable closure intent.
- Retain the session directory and event history.
- Resolve the stored native home and exact thread ID.
- Skip confirmed previously archived threads.
- Handle deleted workdirs independently.
- Bound archive runtime and both output streams.
- Confirm transition to archived state before marking release confirmed.
- Permit repeated close after timeout, interruption or ambiguous native release.
- Preserve an honest unconfirmed result when the native identity was never captured after possible dispatch.

A closed flag and independent release-confirmation flag can express this without introducing another elaborate state hierarchy.

## 9. Configuration and CLI behavior

### 9.1 Claude explicitly drops required functionality

C41 defers `--router`, `--api-key-env`, `--harness-args` and role tool filters.

The intent requires them now. The existence of a Codex-only execution route does not make the other providers' configuration and explanation contracts optional. Direct Codex also already uses harness arguments.

C121–125 lacks the request and resolved fields necessary to carry routing information, native arguments, tool restrictions and complete provenance.

Restore the full configuration and explanation surface. Reject unimplemented routes before creating session state or launching a provider.

Claude's proposed `error.RouteUnavailable` is also inconsistent with the intent's named `UnsupportedProvider`. Choose one public contract deliberately.

### 9.2 Gemini's configuration is closer, but some details remain speculative

G254–346 includes the necessary major sections. Its representation still needs stronger behavioral definitions.

The specified inventory establishes:

- Missing configuration means empty configuration.
- Config lives under HOME independently of session-state placement.
- Explicit model, role, provider default, caller and global default have distinct precedence.
- Missing requested roles or required provider defaults fail.
- Explicit empty effort clears role effort.
- Access precedence is explicit, role, config, full.
- Configurable caller defaults are limited to Claude and Codex.
- Recognized `AGENT_CALLER` values include `agy`, `pi` and `shell`.
- Tool filters distinguish omitted lists from explicitly empty lists.
- Router profiles need actual URL, credential-variable and token-limit validation.

See `configuration.md:9–21,27–30`.

Claude's closed `Providers` and `Callers` structs are a reasonable simplification in isolation, but the intent specifically identifies these sections as map-backed. Use a consistent map representation plus semantic validation.

Neither draft establishes the exact optional Pi compaction wire shape through the supplied evidence. Claude's `modelOverrides` and Gemini's chosen field subset should be verified against a representative configuration fixture before freezing the schema. Avoid inventing extra accepted keys in an otherwise closed config format.

### 9.3 Catalog behavior needs more than a prefix table

Claude's C133–137 approach silently loses versioned catalog members, historical aliases, same-provider pin validation and ambiguity handling.

Gemini's G225–251 is stronger. Its repeated claim of exactly 15 families deserves verification. The inventory at `configuration.md:29` lists **16** family names, counting `glm`, `glm-flash` and `glm-vision separately`.

Use one reviewed offline catalog representation, ideally generated or checked against shared product data. Avoid maintaining a hand-copied approximation that can silently drift.

Claude's one-hop alias rule is a good simplification when enforced as a direct same-provider native-ID pin. There is no justification for alias graph traversal or recursive dependency resolution.

### 9.4 Native preflight needs explicit restrictions

Gemini lists more useful rejection cases at G839–843. Incorporate them and extend coverage to:

- Unsupported effort combinations and explicit empty effort.
- Ag y model suffix conflicts.
- Pi nonempty effort.
- Unsupported allow/deny combinations.
- Claude tool-rule restrictions.
- Explicit router forcing Pi.
- Custom endpoint URL restrictions, literal model IDs and API-key variable names.
- Native argument quoting without shell expansion.
- Reserved options in long, attached-short, assignment and separate-value forms.
- Routing and configuration overrides passed through Codex `-c`.
- `--`, `resume`, `fork` and `review` conflicts.

The inventory at `configuration.md:19–21,30` provides the behavioral requirements. Reproducing Go URL-parser accidents, HTML escaping or diagnostic formatting is unnecessary.

### 9.5 Timeout parsing

Gemini's G349 imposes an unexplained 24-hour cap. Claude omits the requested `1h` form from its API examples.

Accept positive integer seconds and the explicit `s`, `m`, `h` suffixes. Use checked multiplication and representable duration bounds.

`STD/Io.zig:1087–1107` defines `Duration.nanoseconds` as `i96` and `fromSeconds` as accepting `i64`. A supposed universal `u64` nanosecond limit is not the stdlib's actual representation.

Use the documented default of 20 minutes from `cli.md:8`. Reject fractional, negative, zero, malformed and overflowing values. Avoid extra policy caps without an actual product decision.

### 9.6 Pinned `zig-clap` API verification

Both drafts have the core invocation right. Gemini's cited worked example comes from incompatible `main`, which is weaker evidence than Claude's pinned-source references.

The actual pinned source confirms:

| API | Verified source |
|---|---|
| `parseParamsComptime` | [clap.zig:97](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap.zig#L97) |
| `ParseOptions`, `parse`, `Result.deinit` | [clap.zig:630–691](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap.zig#L630-L691) |
| Diagnostic reporting | [clap.zig:565](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap.zig#L565) |
| `helpToFile` | [clap.zig:1382–1394](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap.zig#L1382-L1394) |
| Default parsers and enum parsing | [clap/parsers.zig:1–16,104–110](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap/parsers.zig#L104-L110) |

The declaration uses `std.process.Args`, so `init.minimal.args` is correct. `parse` owns an arena in its result. Preserve parsed strings until `res.deinit()` or explicitly duplicate them.

The parameter declaration must use parser identifiers actually provided by the parser set. A positional written as `<prompt>` requires a corresponding parser named `prompt`. The default string parser names are `str` and `string`.

Validate the number of positional arguments explicitly. The pinned implementation handles additional positionals through its final positional field ([clap.zig:813–827](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap.zig#L813-L827)). Do not assume that a single optional positional automatically enforces exactly one prompt.

### 9.7 Build sketches need real target wiring

Gemini's `b.addModule`, `addImport`, `addExecutable` and emitted binary path concepts are sound.

Claude's C69 sketch omits the target on its new executable root module. A literal implementation will panic during build graph construction. `STD/Build/Step/Compile.zig:379–380` explicitly requires a known root-module target.

Set the target and optimization mode consistently for every compiled executable, test root and relevant imported module. Use `getEmittedBin()` with `addOptionPath` for executable test dependencies (`STD/Build/Step/Compile.zig:696`, `STD/Build/Step/Options.zig:431`).

Prefer a Zig-hosted fake executable built from the same `zig` package. Gemini's relative dependency on the Rust fixture can make standalone package tests dependent on files outside the package distribution.

Claude's `main(... ) !void` is valid, but it does not by itself implement C292's multiple exit codes. `STD/start.zig:840–864` maps unhandled errors to exit code 1 and supports `!u8`. Use `!u8` with explicit mode and outcome mapping.

## 10. Codex CLI wire protocol

### 10.1 Gemini has the correct access mapping

C220 is wrong about full access.

The supplied Codex inventory at `codex-exec.md:8` specifies all three explicit access levels with `approval_policy=never`.

| Access | Sandbox argument | Approval setting |
|---|---|---|
| `full` | `--sandbox danger-full-access` | `-c approval_policy=never` |
| `workspace` | `--sandbox workspace-write` | `-c approval_policy=never` |
| `read-only` | `--sandbox read-only` | `-c approval_policy=never` |
| Omitted on resume | Omit | Omit |

Use Gemini's G550 command construction, including the opening `-- -` and continuation `resume -- <thread_id> -`.

Retain Claude's C390 observation that options must be placed correctly relative to `resume`. Preserve the inventory-backed `exec` prefix and test actual enforcement on a live resumed session. Do not adopt its speculative `sandbox_mode` fallback without evidence.

### 10.2 Resume semantics

Gemini's `ResumeRequest` at G614–621 correctly provides optional assertions for provider, model, effort and workdir.

Claude's C289 rejects several of these flags outright. That discards product functionality.

`cli.md:14` and `sessions.md:12` establish that:

- Explicit provider, model, effort and workdir must agree with retained settings.
- Role, router, API-key environment and opening harness arguments are fresh-only.
- Explicit access applies to that invocation only.
- Omitted access sends no override.
- Opening tool filters and extra arguments are not replayed.

Both drafts should explicitly clear opening-only settings and one-shot access overrides when a reusable library session advances to another turn. Gemini's `is_fresh` and `harness_args` fields otherwise risk repeatedly applying initial settings.

### 10.3 Environment and native identity

Gemini's explicit `codex_home` storage is essential. Claude's C146–151 record lacks it.

Resolving native home from the current environment on every resume can search a different Codex installation or user profile. Persist the canonical absolute home selected at creation together with route, UUID, model, effort and canonical workspace.

`codex-exec.md:7–10` requires configured home, nonempty `CODEX_HOME`, or the default under HOME, with relative values resolved against the workdir.

Both drafts should specify that:

- The environment is rebuilt from an empty map.
- Configured pass-through names cannot override pinned identity variables.
- The same policy governs archive.
- Credential values never enter explanation JSON, durable metadata or diagnostics.
- Native stderr may contain sensitive data and must receive an explicit redaction policy.

A planted-variable test proves selective inheritance. It does not prove that all credentials can never leak through allowlisted values or native output.

### 10.4 Protocol folding

Adopt Claude's pure `Fold` concept from C210–213 and Gemini's event sequencing from G555–560.

The synthesized state machine must enforce:

1. Every line is valid, complete, bounded UTF-8 JSON with a nonempty string `type`.
2. Exactly one valid UUID-shaped `thread.started` is required.
3. A resumed identity must match its retained identity.
4. Identity is checkpointed before that event reaches observers.
5. Exactly one ordered `turn.started` establishes observed acceptance.
6. Completed `agent_message` items replace the retained answer in arrival order.
7. Exactly one valid `turn.completed` establishes protocol completion.
8. Extra event types remain observable and are preserved.
9. Invalid duplicate milestones, changed IDs, malformed known fields and contradictory terminal events abort execution.
10. Final success additionally requires successful process exit and rollout verification.

Claude's C223 behavior of appending unfamiliar events and otherwise ignoring them loses incremental observability. Gemini's raw event callback is more appropriate.

Both drafts should distinguish a missing message from a present empty string. C400's assumption that every empty response is uncertain is unsupported by the supplied inventory. A malformed completed structured answer has a separate result category.

### 10.5 Usage and diagnostics

Claude's C224 and C230 omit required model-keyed usage, cache writes and optional cost.

Gemini's G172–195 and G559 are the stronger foundation.

Keep:

- Uncached input as saturating subtraction of cached input.
- Visible output as saturating subtraction of reasoning output.
- Separate cache reads, cache writes and reasoning.
- Model-keyed usage through `codec.Map(ModelUsage)`.
- Optional provider-reported cost.
- An explicit absent-usage representation.

Do not invent exact wire member names for unverified cost or cache-write fields. The inventory establishes the accounting behavior, but the final mapping needs transcript evidence.

Both drafts understate `codex.exec.diagnostic`. `codex-exec.md:16,21` requires bounded diagnostic retention while stderr continues draining, and native errors can augment failed exits. Surface these diagnostics incrementally without contaminating stdout.

### 10.6 Rollout presence is insufficient

Claude's `rolloutPresent(...) bool` at C214 is inadequate.

It conflates absent files, inaccessible directories, I/O failures, empty rollouts, stale rollouts and changed rollouts.

C273 and C278 compound that error by returning `.completed` with a missing rollout. The intent explicitly requires `norollout` to produce honest uncertainty.

Use Gemini's snapshot direction:

- Search for regular `rollout-*-<id>.jsonl` files under the appropriate native directories.
- Reject invalid IDs before searching.
- Distinguish active from archived state.
- Require an existing usable rollout before resumed submission.
- Snapshot size and modification time before dispatch.
- Require a new or changed nonempty rollout after completion.
- Treat ambiguous duplicate matches or inaccessible evidence conservatively.

The inventory describes size and modification time in `codex-exec.md:10,16`. Do not introduce transcript hashing, reconstruction or elaborate reconciliation algorithms for this sprint.

### 10.7 Structured output

Claude's C288 and C401 change `--output-schema` into a file argument, then classify invalid completed JSON as uncertainty.

Both changes conflict with the supplied intent and `cli.md:10`.

Adopt the following contract:

- The CLI accepts inline schema JSON.
- Validate a single JSON object with recursively unique decoded member names before dispatch.
- Supply a private temporary schema file to native Codex through `--output-schema`.
- Delete the temporary file on every normal, failure and cancellation path.
- Validate a completed structured answer as one JSON value with recursively unique keys.
- Preserve invalid completed output and usage.
- Return `.invalid_output` with resumability determined by durable session evidence.
- Keep arbitrary Draft 2020-12 validation deferred.
- Continue using `Codec(T)` directly for typed Zig output.

Gemini's G723 validates a schema object but omits recursive duplicate rejection. G734 checks `output_schema != null`, while G723 treats a nonempty schema as the trigger. Normalize optional empty input once and use that decision everywhere.

Both drafts must avoid implying that syntax-only local validation proves schema satisfaction.

## 11. CLI output, steering and Rex

### 11.1 CLI modes

Gemini's G743–759 is the stronger basis.

Claude's live checklist at C430 uses `agent --explain "x"`, even though explanation excludes a prompt (`cli.md:9`). Correct the test.

Require:

- `--create-config` exclusively.
- `--explain` with applicable selection inputs, no prompt or dispatch.
- `--close` with only state directory and timeout overrides.
- Exactly one nonblank fresh or resumed prompt.
- Rejection of unsupported flags before dispatch.
- No session creation for failed CLI preflight.
- A public library validation path shared by CLI and embedding callers.

### 11.2 Continuation commands

Claude's C291 double-quoted placeholder and hard-coded `agent` are insufficient. Gemini's example also fails to settle executable identity.

A continuation must use the actual usable executable and preserve a custom absolute state root. Quote every variable argument safely for POSIX shells, including apostrophes, spaces and shell metacharacters.

Print continuation only after confirmed durable resumability. For unresolved turns, print an equally usable close command with the same state-root handling.

Do not repeat the original prompt or expose harness arguments or credentials in continuation advice.

### 11.3 Steering seam

Gemini's `supportsSteering` and `.unsupported` response meet the intent more directly.

Claude's C37 proposes a provider vtable that does not appear in its public API sketch. This is premature abstraction. The sprint has one executable route.

Keep a small public capability surface with explicit unsupported behavior. Defer sockets, steering queues, live receipts and general provider dispatch indirection.

### 11.4 OSC 7501 remains an unresolved wire question

G762 asserts a particular escape sequence. C293 claims the architecture document specifies it exactly.

The architecture document specifies the status seam, gating and state progression. It does not settle the exact payload encoding. The intent explicitly lists that as an open question.

Keep the boundary small:

- `REX_BLOCK` present according to the agreed gating rule.
- stderr is a TTY.
- Best-effort `working`, throttled updates, then `done` or `error`.
- No Rex dependency.
- No machine-output contamination.

`STD/Io/File.zig:241–243` declares `isTty(io) Io.Cancelable!bool`. Handle its error union deliberately. A cosmetic status check must not accidentally consume turn cancellation.

Treat Gemini's key-value payload as provisional until an authoritative Rex example or live compatibility check confirms it.

## 12. Simplicity and unnecessary machinery

### Gemini should remove or reduce

- The public `BoundedEventChannel` before a real asynchronous consumer exists.
- Public re-exports of internal process and provider modules.
- Duplicate ownership conventions for events.
- Multiple independent arenas for objects whose lifetimes are identical.
- A speculative configurable interrupt policy for future routes.
- An arbitrary 24-hour timeout cap.
- Hand-maintained catalog counts.
- Unsubstantiated LOC targets for map support and Linux spawning.
- A large roster of parallel authors before the core ownership contracts are stable.

Gemini's detailed signatures create the appearance of a complete design while leaving the difficult ownership and failure semantics unresolved.

### Claude should remove or reduce

- Generic `.unknown_keys = .ignore`.
- A provider vtable with one implementation.
- The implicit stdin prompt mode.
- Public production environment hooks intended solely to select a test executable.
- Ten-millisecond `wait4` polling as the default waiting strategy.
- Unconditional process-group killing after normal completion.
- Destructive session-directory cleanup.
- A second mandatory benchmark comparison gate requiring an additional external checkout.

Claude is superficially simpler because it omits required behavior. Removing invalid-output reporting, rollout mutation verification and release confirmation is not an acceptable simplification.

### Both should preserve

The following are genuine product decisions, not implementation quirks:

- Configuration precedence and native preflight.
- Direct Codex execution and native identity.
- Literal opening arguments where supported.
- One-shot resume access overrides.
- Incremental observation.
- Durable non-replay guarantees.
- Honest uncertainty.
- Retained close history and release confirmation.

The following remain deliberately excluded:

- `_turn` self-re-execution.
- `pflag` compatibility machinery.
- Go-specific formatting and duration parsing.
- Multi-tree session/run storage.
- Legacy session migration.
- Steering-file polling.
- Full arbitrary JSON Schema validation.
- Additional provider execution routes.

## 13. Verification gaps and required acceptance tests

Gemini's fixture scenarios and Claude's fault-injection cases should be combined. Neither current suite is sufficient.

| Area | Required additional evidence |
|---|---|
| Codec lifetime | Duplicate escaped map keys, invalid nested values, diagnostic inspection after allocator destruction, nested maps, over-aligned values, workspace reuse |
| Codec robustness | Large common-prefix keys, maximum nesting, unsupported map values, malformed unknown event payloads |
| Allocation | Fault injection during each major initialization and settlement stage, including report construction |
| Spawn | Missing executable, permission denial, bad cwd, closed standard descriptors, malformed error record, concurrent launches |
| Descriptors | Repeated success, cancellation, failed exec and failed archive with stable `/proc/self/fd` counts |
| Waiting | Cancellation during wait, cancellation after observed exit, leader exits before TERM-resistant descendant, exactly one reap |
| Pipes | Simultaneous large stdin, stdout and stderr, retained input/output, premature EOF, buffered bytes after hangup |
| Signals | First `INT`, `TERM`, `HUP`, mixed second signals, signals during spawn and final checkpoint, pipe-only EOF |
| Concurrency | Partial worker-start failure, late owned results, observer rejection, stalled observer contract, scratch reset after delivery |
| Storage | No-follow directories and files, hard links, existing insecure files, nonblocking cross-process contention |
| Publication | Concurrent config creators, dangling config link, failed file sync, failed replacement and failed directory sync |
| Crash recovery | Kill before spawn, after native dispatch, after identity, after outcome append and before final header publication |
| Codex | Duplicate milestones, changed ID, invalid UUID, unknown valid event, malformed unknown event, nonzero exit after answer |
| Rollouts | Missing, empty, unchanged, changed, archived, duplicate matches and inaccessible rollout |
| Close | Deleted workdir, archive timeout, failed archive, repeated close, already archived, unknown native identity |
| CLI | Inline schema, recursive duplicate rejection, invalid completed JSON, resume assertions, state-root quoting, no-dispatch preflight |
| Rex | Actual PTY, redirected stderr, missing gating variable, throttling, exact verified payload |
| Live | Fresh conversation, retained recall, resumed access enforcement, structured answer, confirmed archival |

`std.testing.allocator` detects allocation leaks. It does not prove absence of leaked descriptors, zombies or outstanding workers. These require separate measurements and synchronization-based assertions.

The `stream` fixture must establish both incremental delivery and lifetime safety. Writing a marker before process exit proves timing. It does not prove that retained event bytes survive scratch reuse. Retain an early event, force buffer reuse, destroy the turn scratch, then compare its bytes.

Claude's 1,000-spawn descriptor stability test is especially valuable. Gemini's real marker-file recall test is the better live conversation check.

## 14. Recommended final Sprint 0019 synthesis

### Adopt from Gemini

1. The complete sprint feature surface, including required selection flags and preflight for deferred routes.
2. Ordered `codec.Map(V)` entries within the existing aligned result allocation.
3. A provider-local extensible JSON parser.
4. Explicit native home, thread identity and model-keyed usage.
5. Store-level start, resume and close operations with separate resumability and release confirmation.
6. Distinct invalid schema, invalid output, definite failure and uncertain outcomes.
7. Correct Codex access flags and opening versus resume argument construction.
8. Rollout snapshots and mutation verification.
9. Independent handling of leader exit and retained pipes.
10. Self-pipe signal notification as the starting CLI design.
11. Comprehensive existing-fixture scenarios and retained-recall smoke testing.

### Adopt from Claude

1. A small pure protocol fold, separately testable against JSONL transcripts.
2. A single coordinator owning mutable session state.
3. Explicit callback borrowing with a `dupe` operation.
4. Caller-controlled result lifetimes.
5. Regular-file stdin as a serious simplification candidate, with corrected offset and cleanup handling.
6. `MultiReader` as an evaluated stdlib option, provided independent leader-exit observation is demonstrated.
7. Conservative recovery of abandoned `running` records.
8. Separate harness/resource errors from provider outcomes.
9. Concurrent config publication tests, descriptor stability tests and crash injection.
10. A Zig-hosted fake provider executable.
11. Explicit README feature-grid, ledger, qualification and `dev` delivery requirements.

### Rewrite independently of both

The final plan should settle these contracts before implementation begins:

- Exact fork-child syscall sequence and descriptor ownership.
- Single-owner exit observation, group escalation and reap.
- Cancellation propagation through the selected `std.Io` design.
- Signal handling across worker creation, second signals and teardown.
- Durable record contents, checkpoint ordering and recovery after every possible write failure.
- Retryable native archival with retained history.
- Event ownership and slow-reader behavior.
- Strict JSON uniqueness validation.
- Confirmed Rex payload encoding.

### Suggested implementation sequence

| Phase | Deliverable | Exit gate |
|---|---|---|
| 0 | Codec relocation, pinned clap, library/executable build wiring | Existing codec checks, fuzz and benchmarks remain green |
| 1 | Minimal map extension and typed config resolution | Realistic config fixtures, duplicate diagnostics and allocation tests |
| 2 | Private store and durable state transitions | Actual directory fsync, lock contention, crash and publication fault tests |
| 3 | Linux process supervisor and CLI signal bridge | No lost children, bounded draining, cancellation and descriptor tests |
| 4 | Provider-local parser, pure fold, argv/environment and rollout handling | Transcript, protocol and archive tests |
| 5 | Public session integration and single-process CLI | Full fake-provider lifecycle matrix in Debug and ReleaseSafe |
| 6 | Live verification and delivery | Retained recall, access enforcement, archive confirmation, feature grid and sprint records |

Phases 1–3 can proceed independently once their narrow integration contracts are fixed. The provider and session integration should follow demonstrated process and storage behavior.

Keep `just zig-watch` running during editing. Require `just zig-check`, `just zig-fuzz` and `just zig-bench` on Bob. Record actual compiler revision, pinned dependency revision, fixture results and live evidence separately. Retain the repository's normal `dev` PR and worktree-cleanup requirements without rebuilding or replacing the Rust installation.

**Final judgment:** Gemini is the stronger planning draft, but its process and ownership claims need substantial correction. Claude contributes useful simplifications, yet its proposed settlement, close and configuration behavior cannot be accepted. The synthesized sprint should be smaller than Gemini's public API, more complete than Claude's product surface, and considerably more precise than either draft about cancellation, durability and ownership.
