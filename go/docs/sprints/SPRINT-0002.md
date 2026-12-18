# Sprint 0002: Make model selection easy

## Pyramid Index

- **L0** — Choose defaults once in `~/.agent/config.json`. After that a human can send a bare prompt, and a planning skill can name a role.
- **L1** — Ship explicit setup, offline model inference, caller and role defaults, and configurable Pi routers. Prove the contract using the published sprint planner. Give Gimbal the same source of model pointers.
- **L2** — [Use cases](#use-cases) give the shell contract. [Architecture](#architecture) defines resolution and continuity. [Implementation plan](#implementation-plan) sequences the consumer changes. [Definition of done](#definition-of-done) gives observable results.

## Overview

Today a fresh session requires both provider and model. The release should know which native ID a family names and which adapter can run it. Users choose their defaults by creating a config. An explicit model works immediately on a machine with the appropriate provider installed and authenticated.

Keep the skills-facing contract small enough to implement in Go or Rust. The current Go CLI can deliver it. A future implementation can qualify against the same command examples, JSON output, and retained sessions. Keep the current Go library usable by Gimbal and Mission Control throughout.

## Use cases

| Invocation | Expected behavior |
| --- | --- |
| `agent --model sonnet 'Review this diff.'` | Works before setup. Resolve the current Sonnet pointer and use Claude. Accept `claude-sonnet` and an exact Claude ID too. |
| `agent 'Review this diff.'` before setup | Exit before dispatch. Name `agent --create-config` and the `--model` alternative. |
| `agent --create-config` | Create an immediately usable user file, show its path and summarize its choices. A second invocation preserves every byte and prints the existing path. |
| `agent 'Review this diff.'` after setup | Use the configured shell default. Inside a known caller, use its configured delegation default. |
| `agent --provider claude 'Review this diff.'` | Use the configured Claude default regardless of the calling agent. |
| `agent --explain --role df-sprint-plan/claude` | Print the resolved route, exact model, effort, and source as JSON. Use it to inspect the same choice that a fresh role call will make. |
| `agent --role df-sprint-plan/claude 'Draft the sprint.'` | Open the configured role in the current worktree. Standard run, resume, and close behavior applies. |
| `agent --router https://gateway.example/v1 --api-key-env TEAM_LLM_KEY --model team/coder 'Summarize this tree.'` | Use the Pi adapter, the exact gateway ID, and the named environment variable for this session. |

## Architecture

### Setup and resolution

Proposed starter file. These are editable suggestions written only by explicit setup. The endpoint below is the existing Diffusion default.

```json
{
  "default": "sol",
  "providers": {
    "codex": "sol",
    "codex-app-server": "sol",
    "claude": "sonnet",
    "agy": "gemini-4-neon-low",
    "pi": "deepseek-flash"
  },
  "callers": { "claude": "sol", "codex": "opus" },
  "roles": {
    "df-sprint-plan/claude": { "model": "fable" },
    "df-sprint-plan/codex": { "model": "sol" }
  },
  "aliases": {},
  "router": "diffusion",
  "routers": {
    "diffusion": {
      "baseURL": "https://router.diffusion.io/v1",
      "apiKeyEnv": "DIFFUSION_API_KEY"
    }
  }
}
```

Read the user file independently of the session state directory. Create it with exclusive publication so concurrent initialization or an existing file cannot overwrite a user's settings. A missing file allows explicit selections. Invalid config reports the path and offending field. A user can pin a family in `aliases`; versioned native IDs remain exact.

For a fresh session, explicit model wins. A selected role supplies its model and optional effort. An explicit provider constrains the route and supplies its configured default when neither model nor role provides one. A router selects Pi. Caller and then global defaults apply to otherwise unqualified prompts. A missing role or required default names the missing setting. An explicit conflicting route or ambiguous model names the candidates and shows how to choose. Preserve explicit native IDs on their chosen route, including router IDs containing slashes. Pick direct Codex for ordinary GPT inference; an explicit app-server route remains available. Preserve legacy transport selection.

Identify Claude and Codex using their existing caller signals. Propagate the actual caller identity to nested invocations started by Harness so both parent markers cannot reverse the choice. For external calls with conflicting markers, use the configured global default and expose that fact in `--explain`. Explicit effort takes precedence over role effort. Check unsupported combinations before dispatch. Normal turns keep answer-only stdout.

### Catalog, router, and continuation

Move family-to-version data, generation and offline resolution into Agent Harness. Compare against Gimbal's generated families, numeric version ordering and explicit version selection. Validate hand-kept Antigravity entries against the available native IDs. The old Flash and Pro targets were absent from the planning workstation's listing; avoid silently assigning a different family to those names. Extend the existing catalog refresh job's allowlist and test its failure path. Installed binaries carry the snapshot from their release.

A router entry pairs a base URL with a credential variable name. Support a named configured router and a one-off URL. A new URL requires an explicit variable name. Qualify bearer-authenticated streaming Chat Completions, including a tool call and its result. Build the custom model from its exact ID; generic gateways may omit Diffusion's model capability metadata. Supply optional model limits where the port needs them and verify the default path with a fixture. Preserve existing Diffusion catalog behavior for its own endpoint. Fix credential fallback on create and restore so a missing custom key cannot send the Diffusion key to another host.

Store the concrete provider, transport, model, effort, workspace and policy as today. For Pi also store the selected endpoint, credential variable name and needed model metadata. Resume from these values even if config is edited or removed. Read the current secret at the saved name. Close works offline. Existing checkpoints retain their original semantics.

### Skill integration and lightweight operation

The pilot is the user's published `df-sprint-plan` in `tylergannon/diffusion-skills`. Update its Codex and Claude bundles together. Start with role choices in the user JSON. Document how to carry existing model and effort overrides into it and handle an existing project override explicitly during migration. Defer adding another project-config format until the pilot demonstrates a need.

Use the same executable for every enabled planning lane, including a Codex lane called from Codex and a Claude lane called from Claude. Start each lane by role in the designated worktree. The authenticated preflight opens that lane's session and pins its model and effort for the round. Use the printed session ID for its draft and peer critique, then close it. The planner owns sequencing, prompts, files, lane enablement and the interview. Agent Harness owns caller detection, model selection, native invocation and continuation. Preserve each lane's required workspace permissions through the common launcher. Check the effective policy before switching a lane that writes files.

```sh
agent --role df-sprint-plan/claude --workdir "$project" 'Reply OK.'
agent --role df-sprint-plan/codex  --workdir "$project" 'Reply OK.'
# For each lane, use its own session ID for the next two turns.
agent --resume "$lane_session" "$draft_prompt"
agent --resume "$lane_session" "$peer_critique_prompt"
agent --close "$lane_session"
```

Keep the two lanes independent and run them concurrently at each phase. A role edit takes effect at the next fresh start. An invocation that requires an exact model or effort reports an unavailable selection before the planner accepts that lane.

Keep setup and explanation local. Neither operation starts a provider, opens a session, fetches a catalog, or requires Python. Record binary size, elapsed time and peak memory for a fresh-process `--explain` on a named build and machine. This gives a future Rust prototype a comparable skills-facing workload. Retained Pi history and native provider child memory are separate measurements for the rewrite assessment.

## Implementation plan

1. **Ship first use.** Implement explicit config creation, shared resolution and offline explanation. Exercise bare, provider-only, model-only, role and caller selection on the built CLI. Preserve the explicit and retained paths. Update help, README and the Agent Harness skill with the working examples.
2. **Move the pointers.** Publish reusable family data and a Go-facing resolver with fixtures for overrides and pinned versions. Extend scheduled refresh. Once a consumable Harness version exists, switch Gimbal's model lookup to it and remove Gimbal's duplicate pointer generation. Keep workflow choices, compatibility flags and price refresh in Gimbal.
3. **Qualify another router.** Wire config and flags through Pi creation and restore. Use a local streaming gateway to prove the destination, authentication, tool result and separate-process continuation. Record a live run on an available compatible gateway before claiming compatibility with that service.
4. **Run the published planner.** Edit the two skill bundles in their source repo. Exercise a staged copy in an isolated skill installation with the candidate binary. Record both drafts and cross-critiques, the resolved roles and CLI session IDs that produced each artifact. Change one user role and repeat selection for the next round. The source change and isolated install are sufficient for qualification; switching the user's active installation is a separate rollout step.

## Files summary

| Owner | Surfaces |
| --- | --- |
| Agent Harness | `cmd/agent/{main,session,mode,provider}.go`, configuration and catalog resolution, `pi/{adapter,executor,events}.go`, `internal/pi/{config,providers/openai}/`, refresh workflow, live/fixture tests, README, help and bundled skill |
| Gimbal | Alias resolution wrapper, catalog generator and refresh workflow; compatibility tests for existing selectors and overrides |
| Personal skills repo | Both `df-sprint-plan` bundles, their model-selection references and any launcher helper they invoke |

## Definition of done

- On a clean home, a bare prompt explains setup and sends nothing. An explicit Sonnet alias runs. Creating config enables a bare prompt, rerunning setup preserves edits, and `--explain` matches the provider and model observed at dispatch.
- A nested caller, a provider-only call, both Sonnet spellings, an ambiguous ID, and both Codex transports produce the documented results. A session started before an alias, config or binary change resumes on its original selection.
- A custom-router session performs a tool turn and resumes across processes after config changes. A missing custom credential results in zero authenticated requests. Check a rotated credential value, key-free close, and absence of secret values in records.
- The published planner completes a draft and critique from each enabled lane through the same `agent` executable using the pinned role assignments. Exercise a host that matches one of the lane providers and confirm both still use the CLI. The second run picks up a user edit. No planner step requires a person to look up provider-specific model flags.
- Gimbal consumes the Harness pointer data and its refresh no longer writes duplicate family entries. Record the Harness release and Gimbal revision for this cutover separately from the skill pilot.
- Run the repository verification commands, exercise the installed binary in an isolated home, and retain a concise footprint baseline. Keep private skill content and provider transcripts in their owning environments.

## Risks and mitigations

- A catalog release can move a family beyond a user's provider entitlement. Report the failed route and model. Exact pins and user aliases give the user a remedy.
- A router may support text while rejecting streamed tool calls. The gateway fixture and live target both exercise an actual tool result.
- Go and a future Rust CLI could interpret the same role differently. Keep language-independent input/output cases for the public commands and run them against either executable.

## Dependencies

Sprint 0001's session contracts, the existing catalog-refresh credentials, a compatible live gateway for service-specific qualification, and coordinated changes in Gimbal and the personal skills repo.

## Open questions

Choose the live alternate gateway during implementation. Revisit project-scoped role overrides after the planner pilot. Use the separate rewrite assessment and measured workloads to decide whether to prototype a lean Rust runtime.

## Execution results

[Agent Harness v0.4.1](https://github.com/tylergannon/agent-harness-go/releases/tag/v0.4.1) includes the shared model catalog and router-aware CLI. [Gimbal revision 3501ec0d](https://github.com/tylergannon/gimbal/commit/3501ec0d61e1bd476a98d818ee5365c5b2eb7a90) imports that version and generates its own price table. The Linux archives and signed, notarized macOS archive were published. The macOS checksum matches the Homebrew cask.

The clean-home CLI ran an explicit Sonnet call before setup and a bare Sol call after setup. A nested Codex call selected its configured Opus default. A session opened by v0.3.0 recalled its original value under v0.4.1 after an alias edit. The gateway fixture exercised credential rotation and missing-key handling. A live Groq session using `qwen/qwen3.8-27b` completed a streamed read and separate-process recall. See the [qualification worklog](../../ephemeral/worklog/202612091254-model-selection-qualification.md) for measurements.

In the private planner source, revision `264192f6` updates both mirrors. An isolated installation ran Claude Fable 5.2 and GPT-6.2 Sol in parallel for drafts and peer critiques. Both retained their original sessions after a role edit. A fresh round selected GPT-6 Luna at medium effort. The private pilot retained all four artifacts and their session mappings. The active planner installation was outside the rollout.
