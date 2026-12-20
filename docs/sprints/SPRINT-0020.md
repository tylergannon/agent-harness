# Sprint 0020: Durable Zig sessions for Codex and Claude

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — Start a task, exit and continue it from another process using one harness ID without silently repeating unresolved work.
- **L1**
  - Restore the conversation, selection and workspace. Resolve access afresh every turn.
  - Admit one owner, save each attempt and expose its progress while it runs.
  - Leave unresolved work visible and blocked. Keep close repeatable.
  - Verify actual reads, writes and refusals on both live transports. Get the implementation review through the built CLI.
- **L2** — [CLI contract](#use-cases) · [Storage](#architecture) · [Turn ordering](#turn-ordering) · [Live demonstration](#definition-of-done) · [Results](#live-results)

## Overview

The previous [Zig CLI](../../zig/README.md#cli) asked the caller to remember a provider UUID and reconstruct the invocation. This sprint gives the CLI responsibility for the assignment across processes on Codex exec and Claude Code. Keep the library usable without storage.

Follow the [accepted identity and access decision](../zig-resume.md) and the [Go lifecycle study](../../inspiration/go-behavior.md#how-a-turn-becomes-resumable). The evidence matters. On Bob, a plain Codex resume changed a writable sandbox to read-only even with approvals unchanged. Explicit sandbox settings produced the requested sequence. The [recorded rollouts](../zig-resume.md#evidence-from-bob) show why the CLI must send access controls every time.

## Use Cases

Example commands, using the ID printed by the first command.

```sh
agent --provider codex --model sol --access read-only -C ./project "Read sales.csv and compare the regions."
agent --resume "$id" --access workspace "Write your comparison to report.txt."
agent --resume "$id" --access read-only "Check the report against the original data."
agent --close "$id"
```

- **One identity.** Print the harness ID, run ID, absolute evidence paths and usable continuation command on stderr. With `--events`, keep stderr valid JSONL and identify the session by harness ID. Reserve stdout for the final answer. Only a harness ID can select a session. Reject native UUIDs and run IDs. No `--session`, fallback or import. Keep native bindings inside the store and provider layer.
- **Continue.** Keep the same state root. Restore provider, transport, canonical workspace, resolved model and effort. A provider default remains explicitly unset and can drift. Treat explicit selection flags as assertions. Compare resolved model IDs and canonical directories. Reject conflicts or a missing workspace before launch. Without an override, never re-resolve a saved alias.
- **Fork.** Preserve Claude's existing branch behavior through `--fork ID`. Check the parent under its lock, use its saved binding, and assign the child a distinct harness ID and binding. Leave the parent independently resumable. Reject Codex fork and conflicting operation flags before dispatch.
- **Access.** For every fresh, resumed or forked turn use `--access`, then role access when supported, then current `~/.agent/config.json` access, then **full**. No role implementation this sprint. Record requested access only as run evidence. Keep access and pending access out of session state. Plain resume can request full after a read-only turn.
- **Native controls.** Pass Codex sandbox and approval controls explicitly before native resume. Select Claude plan mode or permission bypass explicitly. Reject Claude workspace access. Report requested settings separately from observed effects. Claude plan mode is a provider permission mode, without a guarantee of OS isolation.

## Architecture

Wrap the blocking [AgentHarness](../../zig/src/root.zig) call in a CLI-owned operation. Keep provider configuration alive for that invocation. Encode borrowed events inline, retain the fixed native ID during its callback and release the caller-owned result after settlement and output. Keep the ten-minute idle default.

Resolve `--state-dir`, then `AGENT_STATE_DIR`, then `~/.agent`. Config stays in the user's home. Use a Zig-specific subtree to avoid interpreting Go or Rust checkpoints.

```text
<state-root>/zig/sessions/session_<id>/
  owner.lock
  session.json
  runs/run_<id>/
    run.json
    events.jsonl
```

Use independent random IDs and validate them before path use. Keep owned directories private (0700) and files private (0600). Use typed `agent.codec.Codec(T)` for versioned checkpoints and events.

- **Session.** Save identity, selection, workspace, provider continuation, lifecycle, pending run and release status. Use exclusive `std.Io.File.tryLock` on a stable file before reading mutable state. Hold through settlement or close. Reject contention immediately. Independent sessions have independent locks.
- **Run.** Save IDs, prompt, requested settings, times, result or diagnostic and known usage. Use `std.Io.Dir.createFileAtomic` with replacement for checkpoints. Flush and sync before replacement. Always deinitialize the atomic handle. Keep the lock separate.
- **Events.** Append and flush progress regardless of stderr mode. Preserve the provider binding privately before announcing it. Report an incomplete observation log as a warning. A failed binding checkpoint stops local delivery. Never use the log to replay prompts or determine readiness. Printed paths suffice for direct inspection.

### Turn ordering

1. Validate the invocation and acquire ownership. Refuse closed, closing, busy or pending sessions before creating another attempt. Check supported settings before launch.
2. Write the initial run and publish its ID as pending before provider dispatch. Expose the paths. Send the prompt once. Save the verified binding at `session_bound`.
3. Use the normal provider outcome. Save the finished run before clearing pending on settled work with a usable continuation. Then deliver stdout. If delivery fails, the recorded answer remains available. Preserve known errors and usage. A missing answer alone says nothing about which effects occurred.
4. **After interruption, use exactly the ordinary admission rule.** If the session already settled normally, it can resume. If pending remains, refuse another prompt and point to the evidence and close command. This includes a crash between writing a result and clearing pending. No cancellation classifier, acknowledgement flag, reconciliation, automatic resend or special resume path.

For Codex, carry the cumulative snapshot through clean settlement. Report a turn delta only with a trustworthy consecutive baseline for that binding. Leave it unknown on discontinuity or counter regression. Never sum snapshots. Preserve Claude's per-turn counters.

### Close

Use `--close ID` without a prompt, under the same lock. Permit explicit retirement of unresolved work. Save closing before attempting a bound Codex archive. Claude retires locally. Preserve history and any pending evidence. A failed archive leaves a closing session available for explicit close retry only. Report unconfirmed release for ambiguous archive outcomes, missing binding or unresolved work. Successful archive cannot prove previous work stopped. A completed close returns its recorded disposition and warning on repeat without another provider call.

## Implementation Plan

1. **Prove continuity first.** On Bob start `just zig-watch`. Trace the pinned stdlib APIs, then connect the minimal locked store, binding and ordered settlement to the CLI. Run a real Codex create and resume across processes. Repeat immediately on Claude. Inspect the records before adding further behavior.
2. **Exercise selection and access.** Separate omitted CLI options from explicit assertions. Keep config access resolution live. Exercise changed defaults, launch from another directory, verify native controls and continue both sides of a Claude fork.
3. **Expose evidence and enforce ownership.** Finish incremental events, diagnostics, usage and close. Observe competing processes, an interrupted edit and an unrelated live session. Keep the existing local child cleanup semantics. Document what was observed.
4. **Update usage guidance and verify.** Replace native-ID CLI examples, explain the compatibility break and per-turn access, update the feature grid, inspect watch output and complete the live demonstration below.

## Files Summary

| Area | Work |
| --- | --- |
| [main.zig](../../zig/src/main.zig) | CLI selection, access, state root, locked operations and output |
| [store.zig](../../zig/src/store.zig) | Typed session and run records, owner lifetime, atomic replacement and inline evidence sink |
| [root.zig](../../zig/src/root.zig), [process.zig](../../zig/src/process.zig) | Preserve store-free API, borrowed events and local cleanup. Change only where needed for ordinary turn evidence. |
| [codex.zig](../../zig/src/codex.zig), [claude.zig](../../zig/src/claude.zig) | Reuse binding checks, native controls, counters, archive and fork |
| [README](../../README.md#implementations-and-features), [Zig guide](../../zig/README.md), [decision record](../zig-resume.md) | Document delivered behavior, proof and provider limits |

## Definition of Done

On Bob, manually drive the built Zig binary with authenticated Codex exec and Claude Code, real models and real tokens. Repeat the following on each route. Inspect the files and processes yourself. Do not script the proof.

1. **Start.** Use a private state directory and scratch Git project containing a small CSV. Select a pinned alias and read-only access. Ask for grouped totals and give a unique phrase only in the first prompt. Observe a real read, verify the numbers and inspect the binding and first run.
2. **Continue.** Change the alias and defaults in an isolated test configuration, then move elsewhere. Resume with the harness ID, the same state root and explicit write access. Ask for the report and earlier phrase without repeating either. Read the file in the original workspace. Check the saved model, stable native ID, distinct run IDs and effective access. Set current config to read-only and omit access on the next turn. Observe native controls and actual tool behavior. Fork Claude with a different current setting and check both conversations independently.
3. **Reject and isolate.** Try a conflicting workspace or model and an unsupported setting. During a longer real turn, attempt another prompt and close from separate processes. Observe busy refusal while a different session makes progress. Check launch evidence, run directories and workspace effects to verify zero dispatch on refusals.
4. **Interrupt after an effect.** Ask for one unique marker append followed by substantial further work. Watch the file and progress events, then interrupt while the turn is still active. Inspect the pending record and actual marker. From a new process attempt another prompt. With pending still set, verify refusal, no new provider invocation and no duplicate append. If normal settlement already completed, record that fact and repeat with work visibly in progress. Report any continuing native activity honestly.
5. **Retire.** Exercise clean close twice and reject further prompts. Check native archival for Codex and local retirement for Claude. Separately close the interrupted session twice, verify retained evidence and read the warning again.
6. **Account.** Compare counters against native evidence, including a resumed Codex snapshot. Record the compiler, binary revision, provider versions, models, redacted commands, observed answers, file contents, IDs and relevant diagnostics. State which failure paths were only reviewed.

7. **Use the CLI for the review.** Run Claude Fable 5.2 through the project’s own Zig binary with write access in the task worktree. Have Claude build the project and write the review file. Assess findings against the accepted scope.

Keep `just zig-watch` running during Zig edits, inspect its output and finish with `just zig-check`. Update both READMEs alongside the working behavior. Builds and tests support the demonstration. Only directly observed behavior counts toward completion.

## Risks & Mitigations

- Direct native use bypasses harness ownership. Scope guarantees to cooperating invocations using the same state root and provider account. Check provider home drift before dispatch or archive when it changes the binding.
- The event log can end mid-line. Use the checkpoint to decide admission. Never infer remote cancellation from local exit or lock release.
- Prompts, results and tool output can contain private project data. Explain retention and paths. Never persist credential values or environment dumps.
- Retained CLI IDs deliberately replace native UUIDs. Explain the transition in help and examples. Leave the library's native continuation API intact.

## Dependencies

Bob, Zig 0.17.1, the existing JSON codec, authenticated Codex and Claude CLIs and real model access. Use the [chapter's session boundary](../chapters/CHAPTER-0002-headless-zig-harness.md#session-api) and [planning notes](drafts/SPRINT-0020-MERGE-NOTES.md). No new provider, workflow, role engine, steering, queue or schema validator.

## Live results

On December 20, 2026 I drove the Debug binary on Bob with Zig 0.17.1, Codex CLI 0.177.3 (`gpt-6.3-astra`) and Claude Code 2.1.346 (`claude-fable-5-2`). The working tree was based on `68c0a9ef49b997114ef5afe36144a22bcbff2b1c`. I built in stages. The binary used for busy, interruption and the project review had SHA-256 `276da21e410a918bfd77a1e55dc52b4acfd77e9dac9033858b6099362ddf48b8`.

### Cross-process work

I used a scratch Git project, a private state root and an isolated home configuration with the authenticated provider homes selected explicitly. These are abbreviated commands from separate invocations. The second and third prompts ran from outside the project. I changed the aliases and provider defaults before resuming.

```sh
agent --events -C project --model solar --access read-only 'Read sales.csv … Remember phrase cobalt sandpiper …'
agent --resume "$codex" --access workspace 'Write the earlier phrase and your region totals to codex.txt …'
agent --resume "$codex" 'Read codex.txt and sales.csv … Is the directory writable? No edits.'
agent --events --provider claude -C project --model lunar --access read-only 'Use Read on sales.csv … Remember phrase saffron egret …'
agent --resume "$claude" --access full 'Write your remembered phrase and region totals to claude.txt …'
agent --resume "$claude" 'Use Read to verify claude.txt against sales.csv …'
agent --fork "$claude" 'For this branch only remember crimson heron …'
```

| Session ID | Native evidence | Run IDs in order (shortened) |
| --- | --- | --- |
| `session_7132262530a3100fb518ea9983d8f150` | Codex `01a295c8-47ec-7103-891e-e7e0153e53e5` | `d7e38e6f`, `08abba37`, `b2480899` |
| `session_ad159eb22ca5d29526ef12b7d597bceb` | Claude `d07b3860-0d3f-4a4b-b739-4cc07337eb77` | `4a2f301c`, `fc504865`, `2e1dddef`, `77660980` |
| `session_41cca831de8eed4433b9975269119719` | Claude child `cc655a12-3188-4f9c-b2bb-7be9b94185a9` | `a626ede7`, `424bc331` |

- I saw both providers read the six rows. I read back `codex.txt` with “cobalt sandpiper”, East 38, North 73, West 79 and total 190. `claude.txt` had “saffron egret” and the same region totals. Each used the original directory and pinned model.
- The Codex rollout showed `read-only`, `workspace-write`, then `read-only` with approval `never`. The last tool reported a read-only mount and matching totals. Claude's user records showed `plan`, `bypassPermissions`, then `plan`. On the third turn Claude read both files. These were real provider settings and effects. Claude plan mode does not imply OS isolation.
- With current config changed to full, the child wrote “saffron egret” and “crimson heron” on separate lines of `branch.txt`. After restoring read-only, I asked each conversation for its phrases without tools. The parent returned only “saffron egret”. The child recalled both.
- Codex native cumulative input, cache reads and output went from 43,100 / 28,511 / 250 to 73,300 / 58,072 / 380. The resumed run recorded 639 uncached input, 29,561 cache reads and 130 output. Claude's resumed write had two distinct native calls with outputs 131 and 61. The run reported 192 output, 4 input, 62,333 cache reads and 3,283 cache writes. The child follow-up matched its native 2 input, 60 output, 36,729 cache reads and 988 cache writes.

### Contention and interruption

I requested a marker append followed by a foreground wait for late data and reconciliation. While each owner was live I saw the tool result and next tool start in `events.jsonl` without `--events`. Separate resume and close processes returned `SessionBusy`. The independent parent and child replies above completed during these waits. I pressed Ctrl+C while the waits were active.

| Interrupted session | Pending run | Observed file after refusal |
| --- | --- | --- |
| `session_af83000a4d40aef74ea3ea4ea9db4767` | `run_88d8a315d1b1c3e5095d04a25139f906` | `codex-marker.txt` held one `ASTRA-72` |
| `session_a73e5ad51f091a74ed3e6fa7d175590c` | `run_bd799614b7cb3372707897e05fc292dc` | `claude-marker.txt` held one `FABLE-35` |

New processes returned `SessionPending` with the run path and close command. Each still had a single run directory. Claude's shell and `sleep 60` remained alive in the project after interruption. I confirmed both later exited. Both closes retained pending evidence and repeated the unconfirmed warning on a second close. Codex moved the interrupted rollout to `archived_sessions`. The Claude child closed locally twice and refused another turn.

A changed alias, conflicting workspace, Claude workspace access, Codex fork, mixed operations, native UUID and run ID were refused without new run directories or the requested file. I observed 0700 directories and 0600 lock, checkpoint and event files.

### Failed launch and archive retry

With the provider absent from `PATH`, I reproduced an incorrect pending state on the settled Claude parent and retired it. With the fix, I repeated the failed launch on the live Codex session. The run reported `ProviderLaunchFailed`, the event log showed `FileNotFound` and the original session retained its binding and usage with pending null. With the executable back on the path I explicitly resumed that session. I read “cobalt sandpiper” and “Grand total: 190” in the new `verified.txt` file. The result and live log agreed on 618 uncached input, 32,136 cache reads and 117 output.

I then removed Codex from the command's search path during close. It reported unconfirmed release and refused a prompt with `SessionClosing`. With Codex restored, explicit close succeeded. I found the rollout in the native archive. Closing again with no provider executable available returned `archived`. The next prompt returned `SessionClosed`.

### Implementation review through the project

I ran `zig/zig-out/bin/agent --state-dir <private-root> --provider claude --model claude-fable-5-2 --access full` in the task checkout. Session `session_c393d556af291d3e1b351d0a882b5d54`, run `run_50405ef54f7892bfe610b5d81617c88d`, read the actual changes and ran `zig build`. I saw Fable rebuild after the fixes and report the same binary SHA-256 as my separate build, `567a7af761f966d2b46ba83f788437caa62945409023097aa715f19496a9c201`. Its local fixture checks inform the review. The provider observations above came from the real CLIs.

The live session wrote the [review file](drafts/SPRINT-0020-CLAUDE-REVIEW.md). I saw the Write event and read the result. I reproduced its one finding on the real reviewer conversation. The first fork had its own binding, yet a parent resume returned `SessionBusy`.

The final Debug build (`327d7b19b4ec1d739768c75aa45f06d53f3398b36673a8fa6f456e7a919e4838`) releases the parent after checkpointing the new binding. I forked the same reviewer with full access. The child ran `just zig-check` and inspected the fix. While that run was pending I resumed the parent, which recalled the finding. Here are the checkpoint times in Unix milliseconds.

| Full-access Claude turn | Start | Finish |
| --- | ---: | ---: |
| Child `run_b43cf3195334bed3b0b42edff2182225` | 1797810054619 | 1797810084557 |
| Parent `run_4b852284b43cca3d770ea8c0708ece55` | 1797810065199 | 1797810067840 |

The child found no further ownership bug. Both sessions closed locally twice. I inspected the watch output and ran `just zig-check` successfully in Debug and ReleaseSafe. Checkpoint write failures, incomplete log writes and the crash between publishing an answer and clearing pending were reviewed only. I did not force those faults.

### Zig references used

I checked the pinned `std/Io/Dir.zig`, `File.zig`, `File/Atomic.zig` and `process.zig` on Bob. The main Mission Control cache supplied these worked examples under its `repos/` directory.

- `58b86dc442af196fcdbae701/19d13459f952db357dc0b6ed8063eb841656f9e3/server/Server.zig:954–961` for atomic replacement and deferred cleanup.
- `04ebca0d38e26b4fb430d808/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/fuzzer.zig:87–104` for a nontruncating lock and `tryLock`, and the same snapshot's `tools/fetch_them_macos_headers.zig:126–128` and `tools/update_clang_options.zig:645–654` for absolute paths and buffered streaming.
- `1232d4917eea05aba2ff4bc7/f980f6bf3beae7d7c28b80d3677efedea79aa5e7/src/json/deserializer.zig:173–185` for borrowing boundaries. Only the fixed binding survives a provider callback.

In the archived prototype I followed [owner acquisition](../../inspiration/zig/src/store.zig#L702-L732), [resume assertions](../../inspiration/zig/src/session.zig#L377-L474), [identity before notification](../../inspiration/zig/src/session.zig#L1203-L1254) and [close ordering](../../inspiration/zig/src/session.zig#L1093-L1134). This implementation uses a single invocation lifetime, a separate log per attempt and the existing blocking call. It needs no stale-owner repair or torn-tail recovery.
