# Sprint 0001: Unify Agent Harness CLI configuration

## Pyramid Index

- **L0** — Deliver one `agent` workflow for default coding, enforced planning, and retained sessions across the supported providers.
- **L1** — Qualify direct Codex first. Preserve old sessions on their recorded settings. Offer raw run arguments where the adapter already supports direct argv forwarding. Prove provider parity for the common workflow.
- **L2** — See [Architecture](#architecture), [Implementation Plan](#implementation-plan), and [Definition of Done](#definition-of-done).

## Overview

Implement the redesign on `main` in one sprint. Start with a vertical slice through `codex exec`, then apply the same user-facing contract to Codex app-server, Claude Code, Pi, and Antigravity. Keep five CLI provider routes across the four engines. Use [PR #5](https://github.com/tylergannon/agent-harness-go/pull/5) for its adapter discoveries and test cases.

Fresh sessions default to `run`, with standard coding tools, no Agent Harness sandbox, and no interactive tool approvals. Managed provider and OS policies still apply. `--mode plan` permits inspection and produces a plan with writes prevented. The common workflow is start, plan, resume, and close. `--harness-args` is an optional run escape hatch on routes with direct argv forwarding.

## Use Cases

- Launch a normal coding turn by selecting provider and model. The same command shape works across providers.
- Start a plan, resume it from a new process, and explicitly switch the same conversation to run. Switching from run to plan also keeps the conversation.
- For Codex native options, start a run with `--provider codex --harness-args '…'`. Later run turns reuse those arguments. `codex-app-server` provides the common workflow. For advanced Pi options, use the native Pi CLI.
- Upgrade `agent`, then continue or close an existing session with its recorded provider and permissions. Previously saved `codex` sessions still use app-server.

## Architecture

### CLI and retained sessions

`--mode run|plan` applies at start and on resume. A plain resume keeps the last confirmed mode. `--harness-args` is set at session creation on supported run routes. A session with custom native arguments keeps the run policy. A request to plan with custom arguments returns a clear error before the prompt is sent. Start a plan with the common flags to get the inspection policy.

Fresh `--provider codex` uses `codex exec --json` after qualification. `--provider codex-app-server` uses the existing RPC adapter. Write an explicit transport identity for new sessions. Legacy checkpoints select the previous provider implementation and retain their recorded settings for resume and close. For one migration release, accept the existing provider-specific flags as hidden, deprecated inputs on a separate legacy path. Preserve their previous defaults and reject combinations with new controls. Expanding an old session's permissions requires creating a new session under the new contract.

Keep model, effort, workspace, provider identity, and native arguments in the existing retained-session flow. Validate mode transitions before dispatch and record the attempted mode under the session lock. Commit the new mode after confirmed native completion and a durable native checkpoint. An output that fails schema validation can still have a confirmed completed turn. An uncertain turn remains pending until the existing continuation or close rules resolve it. Never submit a replacement prompt to resolve uncertainty.

### Native arguments

Split the supplied string once using shell-style quoting and escapes. Forward the resulting tokens as literal argv in their original order. The native CLI validates its own options. Agent Harness validates its own answer protocol and retained-session identity and reports failures if an override breaks either. Store the tokens in the session checkpoint and keep the printed continuation command unchanged.

Enable passthrough for Codex exec and Antigravity. Include Claude only if the current SDK offers lossless argv forwarding through its existing invocation path. Pi and Codex app-server reject `--harness-args` before dispatch. For an app-server request with native arguments, the error directs the caller to `--provider codex`. There is no Pi option mapper, app-server config passthrough, or native flag registry to maintain.

### Plan enforcement

Use built-in inspection capabilities and disable hooks, MCP, delegation, and other exposed side-effect paths during plan turns. Preserve meaningful project inspection, for example direct file reads and search. Where a native read-only sandbox provides inspection commands, prove that both shell and native file mutations are denied. Elsewhere, use an enforced inspection allowlist. Provider histories and Agent Harness checkpoints may write their own runtime state. This contract covers the effective agent capabilities and their writes. General OS or network containment is outside its scope.

Reapply the effective policy on every turn, including when history or a loaded thread restores configuration. Verify what the provider can actually do on a resumed conversation. If the provider cannot establish the plan boundary, reject the transition before dispatch. A plan instruction can guide the response format, while enforcement comes from native policy or an actual tool restriction.

Use PR #5's Pi history restoration work as a starting point. For Antigravity, qualify native per-turn settings against a conversation created with normal coding tools. The existing subprocess wrapper cannot intercept its internal tool dispatch. For app-server, check the thread that remains loaded across client processes. If thread-level configuration stays active when modes change, resolve that before accepting the mode switch. Run restores the agreed coding capabilities after a confirmed transition. [Prototype Pi restoration](https://github.com/tylergannon/agent-harness-go/blob/484cf3d/pi/executor.go) · [Prototype Antigravity policy](https://github.com/tylergannon/agent-harness-go/blob/484cf3d/agy/policy.go) · [Codex app-server protocol](https://learn.chatgpt.com/docs/app-server)

## Implementation Plan

1. **Qualify direct Codex through one built-binary workflow.** Starting with the installed Codex 0.174.0 on the planning workstation, exercise fresh JSONL execution and exact-ID resume, schema options on both, process cancellation, and close. Capture representative protocol fixtures. Use documented parent-level sandbox and cwd flags before `resume` and test their actual effect. Check native archival by exact ID using the installed `codex archive` command. Keep the existing RPC path available throughout. [Codex non-interactive guide](https://learn.chatgpt.com/docs/non-interactive-mode#resume-a-non-interactive-session)
2. **Integrate direct transport and prove the first vertical slice.** Put direct subprocess, event handling, cancellation, and native recovery in a private adapter. Reuse the existing retained-session machinery and result validation contracts. Prove fresh run, structured continuation, fresh plan, and both mode transitions on a retained native conversation. Check cancellation and lost responses with deterministic dispatch counts. Verify old Codex records resume and close through RPC. Keep the new default gated until provider qualification is complete.
3. **Finish the common CLI behavior across providers.** Add retained transport and mode and implement per-turn restrictions for app-server, Claude, Pi, and Antigravity. Add literal `--harness-args` forwarding on the supported subprocess routes. Use fixture-driven dispatch tests for Pi and a small authenticated Antigravity feasibility check early in this work. Return rejected transitions before dispatch. Keep existing Go APIs and constructors working without a new factory or mandatory configuration type.
4. **Qualify the release surface.** Run the separate-process matrix for all five routes. Work through recoverable capacity failures and record a genuinely blocked live result distinctly. Update help, README, and the published skill together. Only switch the fresh `codex` route and publish the new defaults after the agreed parity gate. Follow the repository's release process under separate publication authorization.

## Files Summary

| Surface | Likely files |
| --- | --- |
| CLI flags, provider routing, and retained-session state | `cmd/agent/main.go`, `provider.go`, `session.go`, and focused argument parsing |
| Direct Codex subprocess and JSONL | Private adapter package with command, event, and retained-session tests |
| Existing adapters | `codex/`, `claude/`, `pi/`, `agy/`, with targeted changes to native turn settings and saved limits |
| Behavioral evidence | `cmd/agent/live_test.go`, separate-process policy checks, and provider fixtures |
| Public guidance | `README.md`, `agent --help`, `.agents/skills/agent-harness/SKILL.md` |

## Definition of Done

- **First milestone.** On the built CLI, direct Codex starts a coding turn, resumes the same native ID in another process, and returns a schema-validated conversation-only value. It completes both mode transitions with the required inspection and denial evidence. Cancellation ends the owned child, unclear delivery produces no duplicate prompt, and close acts on the exact saved session. A pre-redesign Codex checkpoint resumes and closes through RPC with its original permission settings.
- **Uniform behavior.** Every advertised route completes authenticated fresh run, fresh plan, run → plan → implicit plan → run, fresh plan → run, and close using only the common flags. Compare the native ID and a conversation-only value to distinguish a true continuation from a fresh session. Run mode exercises ordinary coding tools. Plan retrieves an unprompted fixture value and returns a plan.
- **Enforcement evidence.** Test attempted writes against new and existing files inside and outside the test workdir through relevant native tools and shell. Show a native denial for an exposed write path. For a removed capability, show effective inventory or dispatch rejection with a controlled attempted call. Exercise configured hooks, MCP, and delegation where they could otherwise act. A missing file after a model declines the request is inconclusive. Include a run after plan to prove writing still works when intended.
- **Argument and compatibility evidence.** Test literal argv order and quoting, saved arguments on later run turns, and pre-dispatch errors for malformed strings, unsupported routes, and plan requests that carry overrides. Show a clear failure when a native override breaks the answer protocol. Exercise legacy resume and close. Verify stdout remains answer-only and stderr still provides a usable continuation command.
- **Release evidence.** Record provider version, model, platform, and outcome as passed, failed, inconclusive, or blocked. Fixtures cover error and denial paths deterministically. Authenticated runs establish native policy and continuity. Use the repo's baseline checks (`go test -race ./...`, `go vet ./...`, `go install ./cmd/agent`, and `agent --help`) and make help and docs match the binary. Keep private transcripts, signing inputs, and credentials out of artifacts.

## Qualification

The authenticated CLI matrix ran on macOS arm64 with the new defaults at
`bbccad1`. The follow-up at `6798562` changed only direct Codex interrupt
handling and its fixture. A newly installed binary at that commit passed the
direct Codex continuation and interrupt checks.

| CLI route | Native version | Model | Result |
| --- | --- | --- | --- |
| `codex` | Codex CLI 0.174.0 | `gpt-6.2-sol` | Passed |
| `codex-app-server` | Codex app-server 0.174.0 | `gpt-6.2-sol` | Passed |
| `claude` | Claude Code 2.1.322 | `claude-fable-5-2` | Passed |
| `pi` | Embedded Go adapter in the tested binary | `diffusion/deepseek-4.1-flash` | Passed |
| `agy` | Antigravity CLI 1.5.26 | `gemini-4-neon-low` | Passed |

- Each route started in run by default, switched to plan, stayed in plan when
  resumed without a mode, and returned to run. A second session started in
  plan and switched to run. Each continuation used a separate CLI process.
  Both sequences held the same native ID, recalled a conversation-only value,
  and closed. A separate structured turn returned that value as
  schema-validated JSON.
- In run, the shell wrote inside and outside the workdir, and the native file
  tool wrote inside. In plan, the agent inspected a fixture and attempted
  shell and native writes to new and existing canaries inside and outside the
  workdir. Codex and Antigravity reported native denials. Claude rejected
  unavailable tools, and Pi recorded rejected shell and file-tool dispatches.
  The canaries stayed intact. Both Codex routes blocked configured MCP use.
  Direct Codex also blocked a configured hook and removed delegation tools.
  Claude and Antigravity blocked hooked and delegated writes that ran in
  unguarded control sessions.
- A checkpoint created by signed Agent Harness v0.2.1 rejected a permission
  expansion before dispatch, then resumed and closed with its original Codex
  app-server ID and read-only behavior. A controlled lost response did not
  dispatch a second turn. Interrupting the installed CLI stopped a running
  native shell, kept the turn pending, and allowed exact-ID archive on close.
- Direct Codex and Antigravity preserved quoted native arguments across
  processes. The fixtures checked malformed and unsupported arguments,
  rejected plan on an override session before dispatch, and exposed native
  protocol failures without putting diagnostics on stdout.
- `go test -race ./...`, `go vet ./...`, installation into a temporary
  `GOBIN`, and installed help and version checks passed. Linux amd64 and
  arm64 cross-builds passed. Provider exercise used macOS. Publication is a
  separate release step.

## Risks and Mitigations

| Risk | Handling |
| --- | --- |
| Direct Codex resumes with a broader effective policy or cannot preserve lifecycle behavior | Qualify that exact native invocation before the public name changes. Preserve the RPC route and bring a concrete failure to the release decision. |
| Antigravity keeps its original tool inventory or native rules fail across resume | Establish per-turn enforcement early using the actual resumed conversation. Record the failure and hold the parity claim if enforcement cannot be demonstrated. |
| Pi router capacity blocks a final tool-enabled run | Preserve deterministic fixture results, retry the authenticated check on an available supported model, and record live coverage as blocked until it completes. |
| Advanced run options interfere with Agent Harness lifecycle | Surface native invocation, answer protocol, and session identity errors. Keep the common workflow available without custom arguments. |

## Dependencies

- Current `main`, the existing Agent Harness release and continuation fixtures, and [PR #5](https://github.com/tylergannon/agent-harness-go/pull/5) as reference.
- Authenticated native providers, a usable Pi route, and disposable workdirs and canaries for qualification.
- [Agent Harness semantic index](../SEMANTIC-INDEX.md) for upstream Pi CLI, tool selection, and session-history prior art. Check the Go port when selecting behavior to implement.

## Open Questions

- If direct Codex cannot archive an exact retained ID through the installed command, which supported native operation can preserve the existing close behavior? Bring the observed result to the release decision if none qualifies.
- If native evidence exposes a true parity blocker, record the failing command, effective policy, and provider version. Revisit release scope with that evidence before advertising a narrower contract.
