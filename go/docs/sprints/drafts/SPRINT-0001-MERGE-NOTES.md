# Sprint 0001 Merge Notes

## Planning Lanes

- GPT-6.2 Sol drafted and critiqued in a ChatGPT subagent.
- Claude Fable 5.2 drafted and critiqued through the `agent` CLI.
- Gemini 4 Neon High drafted and critiqued through the `agent` CLI as explicitly requested. The exploratory draft timed out. The same model finished the draft from a focused source packet, including citations traced through the local Pi index.

## Claude Draft Strengths

- Make legacy records a first-class compatibility case, including golden metadata and native checkpoint fixtures. Prove separate-process resume and close.
- Turn the native-option escape hatch into concrete provider mappings. Its table distinguishes subprocess arguments, the Claude SDK flag map, app-server thread configuration, and the Pi Go API.
- Classify evidence as pass, fail, inconclusive, or blocked. Pi fixture coverage answers a different question from the authenticated capacity-limited run.

## Codex Draft Strengths

- Qualify direct Codex with one complete workflow before repeating the work on other adapters. Stage transitions under existing session ownership and preserve the committed mode while delivery is uncertain.
- Use a read nonce, a conversation-only nonce, and explicit denial evidence. Extend write checks to existing files, outside-workdir sentinels, and configured extension paths.
- Keep routing and options private to the CLI and adapters. Require dispatch counting and a conservative outcome when native evidence cannot resolve a lost response.

## Gemini Draft Strengths

- Keep the CLI limited to mode and provider-specific arguments. Delay broad filesystem controls until their meaning can be supported across providers.
- Reapply policy each turn and verify the policy actually used after a fresh process resumes. Reject a requested transition before dispatch when native controls cannot establish the plan boundary.
- Treat Codex parent-versus-resume argument placement as a test against the installed version. Preserve behavioral proof across cancellation and close.

## Consensus Themes

- Build from `main`. Use PR #5's Pi restoration, Antigravity persistence, and live-test discoveries as evidence to evaluate for reuse. Existing Go consumers keep their current API and behavior.
- Store explicit transport identity for new sessions and resume pre-redesign `codex` checkpoints through RPC. Existing saved restrictions survive fresh-session default changes.
- Prove effective policy from a reached denial or a verified tool inventory and dispatch test. A model choosing to skip writing is inconclusive. Keep credentialed runs separate from repeatable fixtures.
- Scope and order are different decisions. Direct Codex is the first qualification target. The release boundary determines when the public name and defaults change.

## Valid Critiques Accepted

- The installed Codex 0.174.0 resume help lists `--output-schema`. The native guide documents parent-level `--sandbox` and `-C` before `resume`. Test those exact behaviors on the same native thread. A prompt requesting schema-shaped output would weaken the existing contract. [Codex non-interactive guide](https://learn.chatgpt.com/docs/non-interactive-mode#resume-a-non-interactive-session)
- Antigravity is an owned native subprocess. The wrapper has no dispatch interceptor for its internal tools. Qualify restrictions through a native setting or tool inventory that works on the resumed conversation. [Baseline adapter](../../../agy/agy.go) · [Prototype policy](https://github.com/tylergannon/agent-harness-go/blob/484cf3d/agy/policy.go)
- Keep the answer protocol and retained-session identity checks when callers supply native arguments. The final forwarding decision below supersedes the proposals for provider-specific argument registries.
- Prove a fresh run, fresh plan, implicit persisted plan, both transitions, same native identity, and same-history recall. Include `codex-app-server` as its own route when claiming parity.
- Preserve the distinction between a CLI session closing, its worker exiting, and native archival. Qualification should use a supported exact-ID operation for archival.

## Critiques Rejected or Narrowed

- The missing `--sandbox` entry in subcommand help does not justify starting with a `-c sandbox_mode` workaround. Use documented parent placement and keep fallback decisions contingent on observed behavior.
- The Go contract already provides the required adapter seam. New exported configuration types and a reusable provider factory require a separate library need.
- A general network isolation or user-configurable portable filesystem sandbox would require independent enforcement and proof. The common plan contract should state what agent capabilities it exposes and what effects it prevents.

## Interview Refinements Applied

- The user asked why the complete work could not fit in one sprint. The plan keeps all routes in Sprint 0001, qualifies direct Codex first, and treats provider parity as the release gate. Antigravity enforcement and Pi capacity are explicit empirical risks. An actual blocker can reopen the release decision with evidence.
- The user wants a simple CLI for normal provider access. Subprocess routes with direct argv forwarding pass native run arguments as supplied. Codex users who need custom arguments choose `codex` instead of `codex-app-server`. Pi users who need additional native options use the original Pi CLI. A plan request with custom arguments fails before dispatch.
- The user asked for a recommendation on plan access. The plan uses built-in inspection and disables hooks, MCP, delegation, and other side-effect surfaces. Provider-owned runtime state remains separate from agent effects.

## Final Decisions

- Sprint 0001 covers direct Codex, existing Codex app-server, Claude Code, Pi, and Antigravity, in that first-milestone and parity sequence. Preserve old Codex routing and the existing public Go contract.
- `--mode` serves the common workflow. `--harness-args` is limited to direct argv passthrough. This sprint drops native argument translation for Pi and config forwarding for app-server. Previous flags are hidden for a migration release. Live parity is a gate for the common workflow, and publication approval is separate.
- Try exact-ID native archival first. Revisit close behavior only if qualification shows the supported native operation cannot preserve it.
