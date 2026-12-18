# Sprint 0002: Make model selection easy

## Pyramid Index

- **L0** — A bare prompt and a named planning role resolve to a concrete, inspectable model before a new session starts.
- **L1** — Ship defaults and aliases, carry the selected model and Pi router across processes, and rehearse the sprint planner's existing model overrides through `agent`.
- **L2** — See [Architecture](#architecture), [Implementation Plan](#implementation-plan), and [Definition of Done](#definition-of-done).

## Overview

Continue Sprint 0001's five-route CLI. Fresh sessions resolve a model locally from flags, user settings, and the build's catalog. After installation and native Codex authentication, a shell user can send a prompt with zero configuration. Keep the provider, mode, answer, and retained-session contracts from [Sprint 0001](../SPRINT-0001.md). Agent Harness supplies selection and execution. The sprint planner still owns its roles, prompts, workdirs, and handoffs.

## Use Cases

In a shell without caller markers or a user config, the first command uses direct Codex and the build's `sol` pointer. `--model` accepts a shorthand or a recognizable native ID. The second Codex route shares the same built-in default and still opens its own transport.

```sh
agent 'how the fuck are you doing'
agent --provider claude 'Summarize this project.'
agent --model sonnet 'Summarize this project.'
agent --model claude-sonnet 'Summarize this project.'
agent --model gpt-6.2-sol 'Summarize this project.'
agent --provider codex-app-server --model sol 'Summarize this project.'
AGENT_CALLER=claude agent --mode plan 'Give me a second opinion on the CLI design.'
agent --role df-sprint-plan/claude --mode plan 'Outline the CLI configuration sprint.'
agent --resolve --role df-sprint-plan/claude
```

Example `~/.agent/config.json` for the caller, role, and router commands. Replace the sample gateway URL and deployment ID with the values supplied by the gateway. With the credential loaded in `LAB_ROUTER_TOKEN`, the first Pi command uses the configured router and its default model. The second selects the profile and credential variable explicitly for one session.

```json
{
  "default": {"model": "sol"},
  "providerDefaults": {"claude": "sonnet", "codex-app-server": "luna"},
  "callers": {"claude": {"model": "sol"}, "codex": {"model": "opus"}},
  "roles": {
    "df-sprint-plan/claude": {"provider": "claude", "model": "fable", "effort": "high"},
    "df-sprint-plan/codex": {"provider": "codex", "model": "sol"}
  },
  "defaultRouter": "lab",
  "routers": {
    "lab": {
      "baseURL": "https://gateway.example.com/v1",
      "keyEnv": "LAB_ROUTER_TOKEN",
      "defaultModel": "team/coder",
      "models": {"team/coder": {"contextWindow": 32768, "maxOutputTokens": 4096}}
    }
  }
}
```

```sh
agent --provider pi 'Summarize this project.'
agent --router lab --router-key-env LAB_ROUTER_NEXT_TOKEN --model team/coder 'Summarize this project.'
agent --model diffusion/deepseek-4.1-flash 'Summarize this project.'
# Continue and close using the printed session ID and state root.
agent --resume "$session_id" 'What did you find?'
agent --close "$session_id"
```

First-time documentation can lead with installation and authentication, the one-command prompt, `--model` for choosing a model, and the printed resume command. Introduce config when a choice needs to recur.

## Architecture

### Resolve fresh sessions once

Put the resolver ahead of `configureFresh` and adapter construction. Return the CLI provider route, native model, effort, optional Pi router settings, and the source of each choice. Use the same resolver for `agent --resolve`, which takes selection flags without a prompt and emits one JSON object. It creates no run or session, makes no network requests, reads no credential values, and reports a selection even when native authentication is unavailable. Include the resolution on stderr for a fresh dispatch and preserve the initial `Session:` line and final continuation line. Keep stdout answer-only during turns.

| Input | Resolution |
| --- | --- |
| Explicit `--model` | Select the model ahead of the role, caller, or overall default. Infer the route if a provider, role lane, or explicit router has supplied none. |
| Explicit `--provider`, `--router`, or `--role` | `--provider` selects the named route. `--router` selects Pi and conflicts with a non-Pi route. A role's provider constrains the lane, including explicit CLI overrides. With no explicit model, use the role's model if present, then the selected provider's default. A role may declare only its provider and inherit that default. An unknown role is an error. |
| No explicit model, provider, router, or role | Use the detected caller's configured selection or its built-in caller default, then the configured overall selection, then the build's overall selection. A `null` caller entry skips both caller defaults. |
| Provider default | User `providerDefaults` wins over the build. For a custom Pi router use its `defaultModel`. An explicit Diffusion model such as `diffusion/deepseek-4.1-flash` selects Diffusion even when the Pi default is custom and conflicts with an explicit custom router. |
| Effort | Explicit `--effort` wins, with `--effort ''` clearing the selected entry's effort. Otherwise use the effort on the selected role, caller, or overall entry. Keep native effort defaults when unset. Use the existing Pi effort rejection and Agy embedded-effort conflict check. Agy's separate `--effort` retains the existing adapter's semantics. |

Proposed build defaults are `sol` overall and for both Codex routes, `sonnet` for Claude, `deepseek-flash` for Diffusion-backed Pi, and the Sprint 0001-qualified `gemini-4-neon-low` for Agy. Reuse Gimbal's caller choices of `sol` inside Claude and `opus` inside Codex. Accept an explicit `AGENT_CALLER=claude|codex|shell` before checking `CLAUDE_CODE_SESSION_ID` or `CLAUDECODE` and `CODEX_THREAD_ID`. If both engines have markers, use shell defaults and show that decision in `--resolve`. Explicit model, provider, router, or role selection bypasses caller detection. A provider without its authenticated CLI or an unavailable model fails on that route with an actionable error. An error never triggers another model or credential.

Read `~/.agent/config.json` independently of `--state-dir` and `AGENT_STATE_DIR`. A missing file means built-ins. Report malformed JSON, duplicate or unknown keys, and invalid selections with their field names before opening a new session. Keep project role overrides in the caller's existing configuration. Sprint 0001's deprecated policy flags retain their explicit provider/model path, config-independent defaults, and old transport behavior. Treat literal `--harness-args` as the existing native escape hatch and label the reported model as the Harness selection when those args are present.

### Catalog and native IDs

Create a small importable `modelcatalog` package containing the checked-in families, native IDs, and route mapping. Port Gimbal's generated families and its hand-maintained Gemini `flash` and `pro` pointers. Use numeric version comparison for moving names and keep short versioned names such as `sol-6.2`. Accept `claude-sonnet` as the qualified shorthand for `sonnet`. Preserve an indexed exact ID before considering shorthand. With neither a route nor a matching family, infer only from recognized native prefixes such as `gpt-`, `o1`/`o3`/`o4` with a name boundary, `claude-`, `gemini-`, and `diffusion/`. Return a candidate list for ambiguity and a `--provider` hint for an unrecognized model. An explicit route passes exact or unfamiliar IDs through for native validation, and a reserved alias for another route is an error. Treat the two Codex routes as one model family. Custom Pi profiles use exact, case-sensitive configured IDs, including vendor prefixes.

Take family generation from Gimbal's `internal/modelcatalog` and keep its price generation and workflow defaults in Gimbal. Extend the Harness catalog job to regenerate the alias snapshot alongside the existing Diffusion limits using Models.dev for Anthropic and OpenAI and the Diffusion catalog for Pi. Keep the Agy pointers as reviewed source data checked against `agy models` when changed. Generate deterministically, validate required families and conflicting entries before replacing generated data, and test before the existing allowlisted commit. Resolution uses the installed snapshot offline. Pin an exact ID for repeatable fresh sessions across builds.

After the Harness package is consumable, migrate Gimbal's `internal/modelalias` to a compatibility wrapper over the shared family data. Keep its `modelAliases` overrides, `--model-version`, effort policy, and public caller behavior in that wrapper. Include the conversation, binding, invocation, and `resolve-model` call sites in the compatibility check. Stop Gimbal's alias generation and remove its generated table in the same consumer change that switches imports. Its price workflow can then refresh prices alone. Track that cutover separately from Harness qualification. [Gimbal model resolution](/Users/tyler/src/gimbal/internal/modelalias/modelalias.go) · [Gimbal generator](/Users/tyler/src/gimbal/internal/modelcatalog/main.go)

### Pi router and retained state

Keep Diffusion's authenticated `/models` lookup, existing generated fallback limits, and its built-in `DIFFUSION_API_KEY` variable name. Reserve `diffusion` as the built-in profile, with `routers.diffusion.keyEnv` available to change its credential name. Qualify one custom contract using bearer-authenticated, streaming OpenAI Chat Completions at `<baseURL>/chat/completions` with text and standard function tool calls. The custom profile supplies exact model IDs and context/output limits. Build the selected `model.Model` from that profile and pass it directly to `session.Create` on fresh and resumed sessions. Use a fixed compatibility profile for the qualified request shape and the existing OpenAI stream implementation. The custom path makes no Diffusion catalog request and needs no gateway `/models` implementation. Use the selected profile's credential name unless `--router-key-env` sets a different name on a Pi selection. Validate variable names and base URLs. Use HTTPS for remote gateways and allow HTTP for loopback fixtures. Keep credentials in memory, report missing variables by name, and keep authenticated redirects from forwarding credentials or transcripts to another origin.

The pinned upstream Pi docs show endpoint, ID, environment credentials, and compatibility settings. The Go adapter already injects an endpoint and a credential callback, while model lookup, prefix handling, and load still use Diffusion conventions. The port's `session.Create` already honors an explicit model ahead of registry- or history-based selection. Use that seam for both start and restore. [Agent Harness semantic index](../../SEMANTIC-INDEX.md) · [Pinned Pi model configuration](https://github.com/earendil-works/pi/blob/fb3484a50bfcbb7e9611e6ec6187725526ba9946/packages/coding-agent/docs/models.md#L45-L81) · [Go adapter](../../../pi/adapter.go) · [Go restore](../../../pi/executor.go)

Keep the checkpoint's CLI provider and actual transport, resolved model and effort, canonical workdir, native handle and history, permission settings, confirmed and pending modes, literal native argv, and pending-run and close state. Add an optional Pi selection containing router kind and name, normalized base URL, credential variable name, and any custom model limits needed to reconstruct the request. Store the exact custom model ID in `Model`. Capture Diffusion endpoint and variable name for new Pi sessions while continuing to fetch live Diffusion capabilities on load. Existing Pi records without router data restore via Diffusion. Existing Codex records without a transport still use app-server. `--resume` and `--close` read the checkpoint without loading fresh config. Keep the current exact-match assertions for explicit provider, model, effort, and workspace on resume. Reject role and router selection flags on retained operations. Pi close needs neither a key nor a network request. Credential rotation changes the environment value at the saved name. A missing value on resume is a pre-dispatch error and leaves the session available for retry.

## Implementation Plan

1. **Ship one selection path through direct Codex.** Seed and test the pure catalog and numeric alias resolution. Implement JSON config and shared resolution in `cmd/agent`. Wire bare, provider-only, model-only, and role calls to the existing new-session path, then add `--resolve`. Verify all five route selections with fixtures and run bare Codex on the built binary. Keep explicit provider and model calls and deprecated policy flags covered.
2. **Extend Pi and qualify continuation.** Add a router-aware constructor beside the existing Pi API. Keep `pi.Config`, `New`, and `NewForMode` compatible. Build the router-specific model on start and restore. Persist the Pi router snapshot under the existing CLI session lock. Use a local SSE fixture that captures endpoints, model and request fields, executes a safe read tool, and tests authentication, continuation, close, and missing-key recovery. Test custom setup early with a real gateway so a protocol mismatch informs the supported request shape.
3. **Finish refresh and prove the caller integration.** Test generator inputs and exact output allowlist, update CLI help, README, and the bundled Harness skill. Rehearse `df-sprint-plan` in a disposable worktree. Use the existing `resolve_models.py --project-dir "$PWD"` with a user override for `claude-fable-5-2` and `gpt-6.2-sol`, and a project override supplying Codex effort. Translate each enabled role into `agent --resolve --provider "$route" --model "$model"` with `--effort "$effort"` when present. Use the resulting exact selections for the planning calls in that worktree and capture one real read-only draft turn per lane. For example:

   ```sh
   agent --resolve --provider claude --model claude-fable-5-2
   agent --resolve --provider codex --model gpt-6.2-sol --effort high
   agent --provider claude --model claude-fable-5-2 --mode plan \
     'Read docs/sprints/drafts/SPRINT-0002-INTENT.md and outline the implementation phases.'
   agent --provider codex --model gpt-6.2-sol --effort high --mode plan \
     'Read docs/sprints/drafts/SPRINT-0002-INTENT.md and outline the implementation phases.'
   ```

   For the coordinated installed-skill update, keep skill, user YAML, project YAML, and an explicit launch override in ascending order. Keep the YAML fieldwise overlay and `reasoning_effort: null` behavior. Treat `main: inherit` as the invoking agent. Keep disabled lanes disabled and retain native `agy` for `cli-default` until the skill chooses a concrete Agy model. Change the launcher to consume Harness resolution for concrete models, validate that each route matches its lane, and reuse the pinned results for draft and critique. Keep YAML as the role-policy source for that launcher. New callers can use Harness `--role` directly. [Installed skill model contract](/Users/tyler/.agents/skills/df-sprint-plan/references/models.md)

## Files Summary

| Surface | Likely files |
| --- | --- |
| Selection, config, flags, and retained routing | `cmd/agent/main.go`, new `selection.go` and `config.go`, `mode.go`, `session.go`, `provider.go` |
| Shared family data and refresh | `modelcatalog/`, `pi/internal/modelcatalog/`, `pi/diffusion_models_gen.go`, `.github/workflows/refresh-pi-catalog.yml` |
| Pi start and restore | `pi/adapter.go`, `pi/executor.go`, targeted tests and compatibility profile |
| Verification and user guidance | `cmd/agent/session_test.go`, `cmd/agent/live_test.go`, `README.md`, `.agents/skills/agent-harness/SKILL.md`, `AGENTS.md` catalog notes |

## Definition of Done

- The installed binary runs a bare prompt with no config and an authenticated Codex CLI. Tests cover the precedence table, both Codex transports, provider-only defaults, shorthand and native inference, named roles, unknown and conflicting selections, and the no-side-effect `--resolve` path. Diagnostics identify the chosen route/model and their sources.
- A custom profile and its CLI credential override work against the SSE fixture. Qualify a text answer and a real tool round trip on one authenticated non-Diffusion gateway and repeat the Diffusion continuation check. Record tested gateway, model ID, and result. Fixture coverage includes exact slash-separated IDs, zero catalog calls on the custom path, and a secret canary absent from checkpoint, output, and errors.
- Start a Pi session and an alias-selected Codex session. Change the user config and flip the relevant default or family target. In separate processes, resume each using the printed command, verify the same native ID and a schema-validated conversation-only value, and close. Pi uses the saved endpoint and variable name with a rotated value. Cover missing credentials, malformed fresh config on resume, old Pi records, and old app-server Codex records. A closed session refuses a further turn.
- The sprint-planning rehearsal shows the effective user and project overrides and matching resolved routes in the two enabled lanes. Check the rehearsal worktree for writes and close both sessions. Track consumer rollout through its own cutover.
- Catalog generation produces stable output for the same input and leaves the previous snapshot usable on a failed refresh. Run `go test -race ./...`, `go vet ./...`, `go install ./cmd/agent`, and installed `agent --help`. Update public examples with the commands exercised. Publication follows the repository's release procedure when authorized.

## Risks and Mitigations

| Risk | Handling |
| --- | --- |
| A catalog's latest ID is unavailable to the authenticated native CLI | Qualify the built-in choices on the installed provider versions. Keep native failure explicit and document pinned IDs. |
| A gateway accepts text but rejects streamed tools or the Pi request fields | Qualify a single concrete request shape and tool round trip. Leave vision, router-specific options, credentials beyond bearer tokens, and upstream Pi `models.json` parity outside this sprint. |
| Resume picks up changed routing or sends data to a different host | Rebuild from the saved router and native ID, resolve the key value afresh, and test destination and credential rotation with a second fixture endpoint. |
| Gimbal and Harness continue shipping different moving pointers | Track Gimbal's import switch and generator deletion as one consumer change. Report Harness availability and Gimbal cutover as distinct milestones. |

## Dependencies

- Sprint 0001's retained-session path, existing provider fixtures, and access to one authenticated native account for each planning lane.
- The existing catalog job credential, its upstream inputs, and access to one provisioned custom gateway and a tool-capable deployment for qualification.
- Gimbal's current family catalog and the installed sprint skill's resolver for the migration rehearsal.

## Open Questions

- Do `sol` for a bare shell, `sonnet` for Claude, and cross-provider caller defaults match everyday use? These are proposed build choices and can be reviewed before the first implementation phase.
- Which provisioned gateway and deployed model should serve as the live custom-router qualification target?
- Can the Gimbal compatibility update land with the first Harness release that exposes the catalog package? Until then its installed versions keep their own snapshot.
