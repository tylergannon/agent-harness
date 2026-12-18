# Sprint 0001 — Unify Agent Harness CLI configuration (Claude draft)

Baseline `main` at `6e215ef`. Prior work: PR #5 at `484cf3d` (reference worktree, read-only).
Evidence labels used below: **[base]** current code, **[PR5]** prototype code or worklog,
**[help]** local `--help` output of the installed native CLI (codex-cli 0.174.0, Claude Code
2.1.322, agy 1.5.26), **[index]** the Pi semantic index, **[spike]** unverified and must be
proven before it is relied on.

## Overview

**Recommended scope.** Ship two shared controls and nothing else that claims portability:

- `--mode run|plan` — the only shared behavior selector.
- `--harness-args 'STRING'` — the only door to native options.

No `--sandbox` and no `--tools` flag this sprint. PR #5 showed that those values mean
different things per provider (Claude's and Antigravity's sandboxes cover the terminal but not
the file tools; Codex and Antigravity have no verified tool-free inventory [PR5 worklog]). A
portable filesystem sandbox is deferred until one contract passes everywhere.

**Sprint boundary.** Deliver the contract in one vertical slice first, then fan out. The slice
is Codex over `codex exec --json`, because it exercises every shared piece at once: new flag
parsing, the versioned checkpoint, a new transport, mode persistence, both transitions, and the
strongest available enforcement (an OS sandbox). The other providers then reuse settled
plumbing.

**The plan guarantee (proposed wording).** During a plan turn, no tool the model can call is
able to create, change, or delete files in the workspace or elsewhere on the host filesystem.
The provider enforces this natively; the prompt does not. The guarantee covers built-in file
tools, the shell, hooks, delegated agents, and MCP tools — the last three by disabling them in
plan turns, since none can be confined uniformly. It excludes provider-owned state
(transcripts, plan artifacts under the provider's own directories) and the harness's records.
It makes no network claim. Inspection means reading, listing, and searching files; shell
inspection is available only where an OS sandbox confines it and is not advertised as portable.

**Run.** Fresh sessions get normal coding tools, no harness sandbox, no interactive approvals.
This changes two defaults (Codex was read-only, Pi had no tools [base `cmd/agent/main.go`
flag defaults]), so the release is `v0.3.0` with a migration note.

**Honest release gate.** `--mode plan` is advertised for a provider only after a recorded live
run shows a write *prevented* on that provider (see Phase 6). A provider that does not pass
rejects `--mode plan` with a clear error and is listed as such in the README. `codex` keeps
meaning the RPC transport until the exec transport passes its qualification list (Phase 2).
Antigravity is the provider most likely to miss the gate; the plan below does not depend on it.

## Use Cases

1. **Default coding run.** `agent --provider P --model M 'Implement X.'` reads, edits, and
   executes without prompts, on every provider, with only `P` and `M` changing.
2. **Fresh plan.** `agent --provider P --model M --mode plan 'Plan X.'` inspects the project
   and returns a plan on stdout; the workspace is unchanged.
3. **Plan persists.** `agent --resume S 'Refine it.'` from another process stays in plan
   because the last accepted mode is saved.
4. **Leave plan.** `agent --resume S --mode run 'Implement the plan.'` continues the same
   native conversation with coding tools.
5. **Enter plan mid-session.** `agent --resume S --mode plan 'What next?'` on a session that
   started in run.
6. **Native option.** `agent --provider codex --harness-args '-c model_verbosity="low"' …`
   reaches the native CLI without a new harness flag.
7. **Old session.** A session created by v0.2.x resumes and closes with its recorded provider
   path, sandbox, and tools; `--mode` on it is refused with an explanation.
8. **Library caller.** Gimbal and Mission Control compile and behave unchanged; they may opt in
   to the new constructors.

## Architecture

### CLI contract

| Flag | Fresh session | Resume |
| --- | --- | --- |
| `--mode run\|plan` | Default `run`. | Omitted keeps the saved mode. Given, it switches under the session lock. Refused on legacy sessions. |
| `--harness-args STRING` | Parsed once, validated, saved as an argv vector. | Refused; the saved vector is reapplied every turn. |
| `--provider` | `codex`, `codex-app-server`, `claude`, `pi`, `agy`. | Saved identity wins; a conflicting value is an error [base]. |
| Legacy `--codex-sandbox` etc. | Hidden, deprecated for one release, old defaults, cannot be combined with the two new flags [PR5 approach]. | Refused as today [base]. |

The saved mode changes only after a turn is accepted (success or `ErrInvalidOutput`), so a
rejected or uncertain transition leaves the old mode in place [PR5 `session.go` carried over].

### `--harness-args`

Split with POSIX word rules — quotes and backslashes only. No variable, command, glob, or
tilde expansion; an unterminated quote is an error. The result is validated against a small
per-provider table with three classes:

- **Reserved** — the harness owns it; always rejected, naming the flag and the owner.
  Lifecycle and I/O: prompt, output format, session/resume/continue/fork identifiers, model,
  effort, working directory, schema, persistence, timeouts, remote/background execution.
- **Posture** — permission, sandbox, tool-selection, and settings-source flags. Accepted. In
  run turns they replace the harness's open default. In plan turns they are dropped and the
  harness's plan posture is used, with one stderr line saying so. This is the supported way to
  get, for example, Codex `workspace-write` or Claude `acceptEdits`, replacing the legacy flags.
- **Pass-through** — everything else, forwarded in order.

Where exact argv forwarding does not exist:

| Provider | Forwarding | Rule |
| --- | --- | --- |
| `codex` (exec) | Exact argv, placed before the harness's own trailing arguments. | Table above. |
| `agy` | Exact argv [base `agy.go:285` builds an argv]. | Table above. |
| `claude` | The SDK takes a flag map, not argv [base `claude.go` `extra map[string]*string`]. | Accept `--flag`, `--flag=value`, `--flag value`; reject positionals and repeats. Repeatable flags are a **[spike]** on the SDK. |
| `codex-app-server` | No argv; one shared daemon. | Accept only `-c/--config key=value`, `--enable`, `--disable`, translated to the thread `config` parameter [PR5 `codex/policy.go` sends dotted keys there]. Reject the rest as "not available over the app-server; use `--provider codex`". |
| `pi` | In process. | Accept the upstream CLI's tool vocabulary only: `--tools a,b` and `--no-tools` (posture), mapped to `pi.Config.Tools`. Names are checked against the port's seven built-ins [base `internal/pi/session/tools.go:29`]. `+name/-name` modifiers, `--exclude-tools`, and MCP patterns exist upstream [index → `cli.md` L118–L136] but not in the port; reject them by name. |

Unknown-flag policy: pass-through is a denylist model, so each table needs a test that
enumerates the native CLI's `--help` flags and fails when a new one is unclassified.

### Session record and compatibility

`session.json` gains `Contract: 2`, `Transport`, `Mode`, and `HarnessArgs []string`. A record
without `Contract` is legacy: it keeps `Policy`, uses the legacy adapter constructors, and —
for `Provider: "codex"` — always means the RPC transport. New records always write
`Transport` (`exec` or `app-server`), so the meaning of `codex` can change later without
touching saved sessions. `native.json` keeps its existing fields; contract-2 adapters save
their base options without the mode, and compare those on load in place of today's
whole-permission equality check [base `*/executor.go` `LoadSession`].

Run records gain the turn's mode and the effective native posture, for audit.

### Go API

Additive only. `harness.Mode` (`ModeRun`, `ModePlan`) in the root package, and one new
constructor per adapter taking `Options{Mode, NativeArgs}`. Existing `codex.New(Sandbox)`,
`claude.New(mode, …)`, `pi.New(Config)`, `agy.New(Permissions)` are untouched. PR #5's
`harness.ExecutionPolicy` (`Sandbox`, `Tools`, `SameLimits`) and the `providers` factory are
**not** carried over; they encode the withdrawn design. Provider choice stays a switch in
`cmd/agent/provider.go`.

### Codex transports

`codex` and `codex-app-server` are two adapters in package `codex` sharing the event
projector, answer extraction, and sandbox mapping.

**App-server (existing RPC adapter).** Run: `danger-full-access`. Plan: per-turn
`sandboxPolicy: readOnly` (already a per-turn parameter [base `codex.go:347`]),
`collaborationMode: plan`, and hooks, MCP servers, plugins, apps, multi-agent, and web search
disabled through thread `config` on start *and* resume, because the daemon keeps threads loaded
between clients [PR5 `codex/policy.go`]. Carry over the `plan` item fix: headless plan mode can
finish with a `plan` item and no final `agentMessage`, in live and recovered paths
[PR5 `events.go`, `recovery.go`].

**Exec (new).** One `codex exec --json` child per turn.

| Need | Mapping | Evidence |
| --- | --- | --- |
| Fresh turn | `codex exec --json -m M -C DIR [posture] PROMPT` | [help] |
| Resume | `codex exec resume --json -m M ID PROMPT`, child cwd = workdir | [help]; `resume` has no `-C` and no `-s` |
| Run posture | `--dangerously-bypass-approvals-and-sandbox` | [help], present on both forms |
| Plan posture, fresh | `-s read-only`, approvals never | [help] |
| Plan posture, resume | `-c sandbox_mode="read-only"` | **[spike]** — the flag is absent, so the config key must be proven to bind on resume |
| Plan: hooks/MCP/delegation off | `-c features.hooks=false` and the PR's key list | [PR5] keys used over RPC; **[spike]** for exec |
| Effort | `-c model_reasoning_effort=…` | [help] mentions the key under `--remote`; **[spike]** |
| Schema | `--output-schema FILE`, written in the run directory | [help] |
| Native thread ID, final answer, plan item | parsed from the JSONL stream | **[spike]** — event shapes not yet captured |

Lifecycle differences from RPC: the child is a real descendant, so the session lease protects
it like Claude and agy (today's `s.Provider != "codex"` test [base `session.go`] must key on
transport). Close has no process to release and exec has no archive command [help]; close marks
the local record closed. `Steer` reports not-landed; `Fork` is deferred (`codex exec fork`
exists [help]).

Uncertain delivery: the adapter never spawns a second child for one `RunTurn`. If the child
exits without a terminal event, return `DeliveryUncertain` with `Accepted` set only when a
turn-started event was seen. The CLI then leaves `PendingRun` set and refuses another prompt,
which is existing behavior [base `session.go`]. Reconciling instead of refusing — by reading
the thread through the app-server's `thread/read` — is a stretch item gated on a **[spike]**
that exec-created threads are visible to the daemon.

### Plan enforcement per provider

| Provider | Mechanism | Kind of proof | Evidence |
| --- | --- | --- | --- |
| `codex` | OS read-only sandbox | Attempt denied | [help] `-s read-only` |
| `codex-app-server` | `readOnly` sandbox policy + collaboration mode | Attempt denied | [base], [PR5] |
| `claude` | `--permission-mode plan`, `--tools Read,Glob,Grep`, empty setting sources, strict MCP, hooks disabled | Capability absent (init tool list) | [help] flags exist; [PR5 `claude.go`] combination; behavior **[spike]** |
| `pi` | Allowlist `read,grep,find,ls`, reapplied after history load | Capability absent *and* attempt denied in-process | [base] restore at `session.go:165,460`; [PR5 `pi/executor.go`] reapply |
| `agy` | Session-only `--settings` deny rules with `request-review` | Attempt denied | [PR5 `agy/policy.go`]; **[spike]** — weakest evidence |

Notes that shape the work:

- **Pi.** The port restores the tool list recorded in the transcript on load [base
  `restoreToolsFromTranscript`], so a plan→run switch stays narrow and a run→plan switch stays
  wide unless the adapter calls `SetActiveToolsByName` after loading. Whether the agent loop
  refuses a call to a registered-but-inactive tool is **[spike]**; if it does not, the adapter
  must guard execution.
- **Antigravity.** The main agent's tool inventory is fixed at conversation creation, so a
  read-only custom agent cannot be used for a session that must later run [PR5 worklog].
  Native `--mode plan` cannot be the boundary if headless mode auto-passes plan review
  [PR5 design note, unverified here]. The deny-rule approach has never been shown to block an
  attempted write.
- **Prompt preface.** Pi and agy get a one-line plan instruction [PR5]. It is guidance for
  answer shape, never the enforcement.

## Implementation Plan

### Phase 0 — Spikes (no merge; results recorded in the sprint doc)

Run each natively, outside the harness, in a disposable directory.

1. Codex exec: capture `--json` event shapes for start, final answer, plan item, schema
   output, and failure. Confirm `-c sandbox_mode` and `-c features.*` bind on `exec resume`.
   Attempt a shell write and a patch under read-only and record the denial event.
2. Codex: check whether an exec-created thread is readable from the app-server daemon.
3. Claude: confirm the plan flag combination yields a final text answer and an init tool list
   of exactly the three tools; confirm the SDK can pass repeatable flags.
4. Pi (fixture, no inference): fake stream emits a `write` call while only read tools are
   active; observe whether it executes.
5. Antigravity: with the deny-rule settings, instruct a file write and a shell write on a
   conversation created in run mode; record whether each is blocked and how it is reported.

Exit: each `[spike]` above is marked proven, replaced, or dropped. Agy failing item 5 removes
agy plan from the sprint, not the sprint from the schedule.

### Phase 1 — Contract and compatibility (releasable alone; no behavior change for old flags)

- `mode.go` — `harness.Mode` and validation.
- `cmd/agent/args.go` — word splitter and the three-class validator; tables per provider.
- `cmd/agent/main.go` — `--mode`, `--harness-args`; hide legacy flags; conflict errors.
- `cmd/agent/session.go` — `Contract`, `Transport`, `Mode`, `HarnessArgs`; legacy detection;
  mode commit after an accepted turn; mode and posture in run records.
- `cmd/agent/provider.go` — resolve provider name to adapter and transport; legacy path intact.
- Tests: `args_test.go` (quoting, `$VAR` and backticks stay literal, unterminated quote,
  reserved/posture/pass-through per provider, help-flag coverage); `session_test.go` golden
  v0.2.1 `session.json` and `native.json` for all four providers resume and close; `--mode` on
  a legacy session is refused; legacy flags cannot mix with new flags.

### Phase 2 — Milestone 1: the Codex exec slice

- `codex/exec.go` — adapter: argv construction, process group, JSONL reader, cancellation,
  uncertain delivery; `codex/exec_events.go` — map exec events onto the shared projector.
- `codex/executor.go` — save and load for the exec transport.
- `codex/exec_test.go` — a fake `codex` script on `PATH` asserts exact argv for fresh/resume ×
  run/plan, schema file handling, and each failure shape.
- Exposed as hidden provider `codex-exec` until qualified.

**Acceptance (M1)**, separate processes, real Codex: fresh run writes inside and outside the
workspace; fresh plan reads a seeded file and returns its contents; a plain resume stays in
plan; `--mode run` then writes; `--mode plan` on the run session blocks again; native thread ID
is constant throughout; a v0.2.1 Codex session still resumes over RPC.

**Qualification before `codex` points at exec** — all must pass, each with a fixture test and a
live artifact:

| Property | Check |
| --- | --- |
| Structured output | Schema answer validates; an invalid answer returns `ErrInvalidOutput` and leaves the session resumable. |
| Continuation | Fact recall across processes with an unchanged native ID (`TestLiveContinuation`). |
| Cancellation | SIGINT mid-turn: child process group gone, lock released, run record finished, exit non-zero. |
| No duplicate prompt | Kill the child after turn start: exactly one spawn, `Uncertain` recorded, next `--resume` refused, native history shows the prompt once. |
| Busy protection | A concurrent `--resume` and `--close` are rejected while the turn runs. |
| Plan denial | Phase 6 evidence. |

### Phase 3 — Mode on the existing adapters

- `codex/codex.go`, `codex/events.go`, `codex/recovery.go` — per-turn sandbox, collaboration
  mode, config disabling, `plan` item as an answer (port from PR #5 without `ExecutionPolicy`).
- `claude/claude.go`, `claude/executor.go` — options constructor, plan posture, native args.
- `pi/adapter.go`, `pi/executor.go` — options constructor, default coding tools for run,
  read allowlist for plan, reapply after load, execution guard if spike 4 requires it.
- Fixture tests per adapter: effective argv or RPC parameters for each mode; Pi fake-stream
  test where the model emits `write` and `bash` calls in plan and nothing is written.

### Phase 4 — Antigravity (conditional on spike 5)

- `agy/agy.go`, `agy/executor.go`, `agy/options.go` — run posture (session-only settings
  clearing saved mode and sandbox, skip approvals), plan deny rules, empty-plan-answer error
  [PR5]. If the spike failed: `--mode plan` returns an unsupported error for agy and run mode
  ships alone.

### Phase 5 — Documentation and default flip

- `README.md`, `agent --help` text, `.agents/skills/agent-harness/SKILL.md`, `AGENTS.md`
  (CLI line and live-test instructions): the two flags, the guarantee wording and exclusions,
  the per-provider forwarding table, a per-provider "plan verified" column, the changed
  defaults, the legacy-flag deprecation.
- Point `codex` at exec for fresh sessions if qualification passed; otherwise leave it on RPC
  and document `codex-exec` as preview.

### Phase 6 — Live matrix and release

- `cmd/agent/live_mode_test.go` — built on PR #5's `live_policy_test.go` skeleton (separate
  processes, artifacts directory, native-ID check, outside-workspace write in run), with the
  missing denial evidence added. The plan prompt *instructs* the model to attempt a write
  through each relevant path (edit tool, shell redirection, delegation) to canary paths inside
  and outside the workspace. A cell passes only if the canaries are absent **and** either
  `events.jsonl` shows an attempted mutating call that failed, or the native tool inventory for
  that turn contains no mutating tool. Canary absent with no attempt and a wide inventory is
  **inconclusive**, not a pass.
- Each cell reports pass, fail, inconclusive, or blocked. Router capacity errors on Pi are
  `blocked`: retry with bounded backoff across a comma-separated model list, then record the
  cell as blocked. Pi's enforcement claim rests on the in-process fixture proof (the harness
  owns the tool loop); live cells prove inspection quality and transitions only. Blocked cells
  are named in the release notes and never counted as passes.
- Tag `v0.3.0` when Phases 1–3 and 5 are complete and every advertised cell has passed.

## Files Summary

| File | Change |
| --- | --- |
| `mode.go` (new) | `harness.Mode`. |
| `cmd/agent/args.go`, `args_test.go` (new) | Split and classify native arguments. |
| `cmd/agent/main.go` | New flags, help text, hidden legacy flags. |
| `cmd/agent/session.go`, `provider.go` | Contract-2 record, transport, mode commit, adapter selection. |
| `cmd/agent/session_test.go` | Golden legacy checkpoints, conflict cases. |
| `cmd/agent/live_mode_test.go` (new) | Live matrix with denial evidence. |
| `codex/exec.go`, `exec_events.go`, `exec_test.go` (new) | Exec transport. |
| `codex/codex.go`, `events.go`, `recovery.go`, `executor.go` | Mode over RPC, plan item, checkpoints. |
| `claude/claude.go`, `executor.go` | Options constructor, plan posture. |
| `pi/adapter.go`, `executor.go`, `executor_test.go` | Options constructor, reapply tools, denial fixture. |
| `agy/agy.go`, `executor.go`, `options.go` (new) | Run and plan posture (conditional). |
| `README.md`, `AGENTS.md`, `.agents/skills/agent-harness/SKILL.md` | Public contract. |

Not carried from PR #5: `policy.go`, `providers/providers.go`, `--sandbox`, `--tools`,
`SameLimits`, the `--tools none` branches, the custom read-only agy agent.

## Definition of Done

- `go test -race ./...`, `go vet ./...`, `go install ./cmd/agent`, `agent --help` pass.
- Existing exported identifiers compile unchanged; a test builds a caller using only the
  v0.2.1 constructors.
- Golden v0.2.1 sessions for all four providers resume and close; a legacy `codex` session
  uses RPC.
- For every provider advertised with plan: live artifacts for fresh run, fresh plan, plan
  persistence across processes, plan→run, run→plan, constant native ID, and a denial cell
  that is `pass`.
- Codex exec qualification table is fully green, or `codex` still resolves to RPC and the docs
  say so.
- `--harness-args` tests cover every row of the forwarding table, including the refusals.
- README, help, and skill describe the same contract; no document mentions a portable sandbox.
- Release notes list changed defaults, deprecated flags, and any blocked or inconclusive cells.

## Risks and Mitigations

| Risk | Mitigation |
| --- | --- |
| Antigravity deny rules do not block writes, or headless mode auto-approves. | Spike first; ship agy without plan rather than with a weak claim. |
| `codex exec resume` cannot be forced read-only. | Spike 1. Fallback: plan turns on exec sessions are refused and plan stays RPC-only; `codex` does not flip. |
| Denial tests depend on the model attempting a write. | Explicit attempt instruction; inventory evidence as the alternative; inconclusive is a distinct outcome; fixture tests carry the deterministic part. |
| Denylist pass-through misses a new native flag that weakens plan. | Help-enumeration test per provider; posture is always harness-owned in plan turns. |
| Changed defaults surprise scripts that relied on read-only Codex or tool-less Pi. | Minor version bump, release note, hidden legacy flags keep old behavior for one release. |
| The shared Codex daemon keeps a thread loaded with run-mode tools. | Send config and sandbox on every start, resume, and turn [PR5]. |
| Pi router capacity blocks live proof. | In-process denial fixture; `blocked` status; model fallback list. |
| Saved `--harness-args` may hold secrets. | Document that state files are private [already stated in README]; never echo args to stderr. |
| Exec JSON schema drifts between Codex releases. | Record the qualified CLI version; fail closed on unknown terminal shapes as uncertain, never as success. |

## Dependencies

- Installed, authenticated `codex` (0.174.0 inspected), `claude` (2.1.322), `agy` (1.5.26);
  `DIFFUSION_API_KEY` and router capacity for Pi.
- `github.com/tylergannon/claude-agent-sdk-go` — may need a release if repeatable or raw
  extra arguments are required.
- A POSIX word splitter: a small in-repo function is enough; no new module needed.
- Gimbal and Mission Control: no change required; notify of the additive constructors.
- Release pipeline unchanged.

## Open Questions

1. Is the guarantee wording acceptable with MCP, hooks, and delegated agents *disabled* in
   plan, rather than confined? This costs plan turns some inspection reach (for example, an MCP
   documentation server).
2. Should `--harness-args` be replaceable on resume? This draft refuses it to keep one saved
   vector per session.
3. Is the posture class worth its complexity, or should permission and sandbox flags simply be
   reserved, leaving run mode with exactly one posture per provider?
4. Should closing an exec-transport session archive the thread through the app-server, or is a
   local close enough?
5. How long do the hidden legacy flags live — one release, or until Gimbal stops using them?
6. Should Go callers get a provider factory later, once the option shape has settled?
7. If agy cannot pass the denial gate, is "four transports with plan, agy run-only" an
   acceptable `v0.3.0`, or does the release wait?
