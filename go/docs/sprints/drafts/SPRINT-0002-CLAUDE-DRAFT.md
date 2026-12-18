# Sprint 0002 — Make model selection easy (Claude draft)

Baseline: Agent Harness `main` at `45e6c6c` (`agent v0.3.0`), Gimbal at `76d20277`, the
installed `df-sprint-plan` skill, and the Pi semantic index. Source claims below were checked
against those trees on 2026-12-09. Names of new flags and config keys are proposals.

## Pyramid Index

- **L0** — `agent 'PROMPT'` runs with a model choice the user can predict, inspect, and
  change, and a skill can ask for a named role instead of a native CLI and model ID.
- **L1**
  - One resolver turns flags, a role, the caller, config, and built-in defaults into a
    provider, native model ID, and effort. It runs only for fresh sessions.
  - Agent Harness owns model families and their newest pointers. Gimbal keeps prices and
    workflow policy and migrates to the exported package in its own change.
  - Pi accepts a named router with a named credential variable. This sprint qualifies one
    protocol: OpenAI Chat Completions with a bearer key.
  - A session records what was resolved and from where. Resume and close read the record
    and never read config or the catalog.
  - `agent --explain` shows the choice and its reasons without dispatching anything.
- **L2** — [Architecture](#architecture), [Implementation Plan](#implementation-plan),
  [Definition of Done](#definition-of-done), [Open Questions](#open-questions).

## Overview

Today a fresh session needs `--provider` and `--model`, and the model must be a native ID
(`cmd/agent/session.go` rejects a blank model; `mode.go` rejects a blank provider). Everyone
who calls the CLI therefore carries their own model table. Gimbal has one
(`internal/modelalias`), the sprint skill has another (`scripts/resolve_models.py` plus two
YAML layers), and both are already behind: the skill ships `claude-fable-5-1` and
`gpt-6-astra`, and the user override file exists only to bump them to `claude-fable-5-2` and
`gpt-6.2-sol`. Gimbal's two hand-kept Gemini pointers (`gemini-3.8-flash-medium`,
`gemini-3.1-pro-high`) are absent from `agy models` on the planning workstation (agy 1.5.27
lists `gemini-4-neon-*`, `-carbon-*`, `-hydrogen-*`).

This sprint moves that table into Agent Harness and puts one resolver in front of fresh
sessions. Explicit invocations keep working unchanged. A first-time user learns three things:

```sh
agent 'Why is the build failing?'          # a default model, announced on stderr
agent --model sonnet 'Review this diff.'   # a family name picks the provider too
agent --explain --model sonnet             # what would run, and why; nothing is sent
```

Everything else (config, roles, routers) is optional and discoverable from `--explain`.

**Out of scope.** Model failover on error, price data, workflow scheduling, protocols other
than OpenAI Chat Completions for Pi, stored credentials, a downloaded runtime catalog, and
edits to Gimbal or the installed skill. The last two are coordinated consumer changes that
this sprint prepares and demonstrates.

## Use Cases

Each line is an acceptance example. The stderr `Model:` line is new; stdout stays answer-only.

1. **Bare prompt.**
   ```sh
   $ agent 'how the fuck are you doing'
   Model: gpt-6.2-sol via codex (built-in default: first installed route)
   Session: session_3f…
   ```
2. **Provider only.** `agent --provider claude 'Summarize the README.'` uses the Claude
   default (`sonnet`, resolved to `claude-sonnet-5-5`).
3. **Model only.** `agent --model sonnet …`, `agent --model claude-sonnet …`,
   `agent --model sonnet-5 …`, and `agent --model claude-sonnet-5-5 …` all infer
   `--provider claude`. `agent --model glm …` infers Pi on the default router.
4. **Caller default.** Inside Claude Code, `agent 'Second opinion on this plan.'` resolves to
   `sol` on Codex. Inside Codex it resolves to `opus` on Claude. These match Gimbal's
   `run-prompt` defaults and are configurable under `callers`.
5. **Named skill role.**
   ```sh
   agent --role df-sprint-plan/claude --provider claude --role-default fable \
     --timeout 45m 'Read docs/sprints/drafts/SPRINT-0003-INTENT.md and write the draft.'
   ```
   The user or the project can rebind that role without touching the skill.
6. **Custom router and credential name.**
   ```sh
   export MYCO_LLM_KEY=…
   agent --router https://llm.internal.example/v1 --api-key-env MYCO_LLM_KEY \
     --model qwen3-coder 'List the entry points.'
   agent --model openrouter/qwen/qwen3-coder 'Same, through a router named in config.'
   ```
7. **Unchanged explicit call.** `agent --provider codex --model gpt-6-luna --mode plan …`
   dispatches exactly as v0.3.0 does. Config cannot alter it.
8. **Continuity.** A session started with `sonnet` resumes on `claude-sonnet-5-5` after the
   pointer moves, the config changes, or the binary is upgraded.

## Architecture

### Selection tokens

`--model` accepts four forms. All resolve to one provider route and one native ID.

| Form | Example | Meaning |
| --- | --- | --- |
| Family | `sonnet`, `sol`, `glm` | Newest known version of the family |
| Stem | `claude-sonnet`, `gpt-sol` | The native ID with its version removed; same as the family |
| Pinned family | `sonnet-5`, `sol-6.1` | One known version |
| Native ID | `claude-sonnet-5-5`, `gpt-6.2-sol`, `diffusion/glm-5.3`, `gemini-4-neon-high` | Sent as written |

A native ID that the catalog does not list still resolves when its shape is recognizable
(`claude-…`, `gpt-…`, `gemini-…`, `<router>/…`). It is sent verbatim, and stderr says the
catalog does not know it. This keeps a model released yesterday usable today.

**Unknown.** A token that matches nothing fails before a session directory is created. The
error lists the nearest families and the escape hatch:

```text
unknown model "sonet". Did you mean sonnet (claude-sonnet-5-5)?
To send an ID as written, add --provider.
```

**Ambiguous.** The resolver never picks between routes. It fails and prints one runnable
command per candidate. Known cases: an ID present on two configured routers; a user alias
that collides with a family or native ID (rejected when config loads); and Antigravity's
effort-suffixed Claude IDs such as `claude-opus-5-5-high`, which `agy models` lists and
Claude Code does not accept. The last one reports both `--provider agy` and
`--model opus --effort high`.

**With `--provider`.** Aliases are looked up within that route only. A token that belongs to
another route fails with a hint (`sonnet is a Claude model; drop --provider codex`). Any
other token passes through verbatim, which preserves every explicit invocation that works
today.

### Precedence

The model comes from the first layer that names one:

1. `--model` (and `--provider`, `--router`, `--effort`) on the command line.
2. The `--role` binding: project config, then user config, then `--role-default`.
3. The caller default: `callers.<name>` in project, user, then built-in.
4. `defaults` in project, then user config.
5. The provider default, when a provider is known without a model: `providers.<name>` in
   project, user, then built-in.
6. The built-in default: the first installed route in a fixed order.

The provider follows from the model unless a flag names it; a flag that disagrees with the
resolved model is an error, never a silent reroute. Effort comes from `--effort`, else from
the same layer that chose the model, else the native default. Effort written for a different
model is never inherited, and built-in layers add no effort, so today's explicit calls keep
today's effort. A known model rejects an unsupported effort before dispatch (Pi already
does).

**Caller.** `AGENT_CALLER` wins, then detection: `CLAUDECODE` or `CLAUDE_CODE_SESSION_ID`
means `claude`; `CODEX_THREAD_ID` means `codex` (the signals Gimbal uses). Both sets are
present at once in a Codex → Claude Code chain, which is how this draft was produced, so
detection that finds two callers applies no caller default and says so. To make nesting
reliable, `agent` exports `AGENT_CALLER=<engine>` to the provider it launches. A delegate of
a delegate then sees the innermost caller, and skills need no caller logic.

**Built-in values (proposed, confirm at interview).**

| Layer | Value |
| --- | --- |
| Route order for a bare prompt | `codex`, `claude`, `agy` if the CLI is on `PATH`; then `pi` if its key variable is set |
| `providers.codex` | `sol` |
| `providers.claude` | `sonnet` |
| `providers.agy` | `neon` at `medium` |
| `providers.pi` | `deepseek-flash` on router `diffusion` |
| `callers.claude` / `callers.codex` | `sol` / `opus` |

### Config

`~/.agent/config.json` is the user file. `AGENT_CONFIG` replaces the path (tests point it at
an empty file). It does not follow `--state-dir`. Every layer uses the same selection object
(`provider`, `model`, `effort`, `router`), so there is one shape to learn.

```json
{
  "defaults":  { "model": "sonnet" },
  "providers": { "codex": { "model": "sol", "effort": "high" } },
  "callers":   { "claude": { "model": "sol" }, "codex": { "model": "fable" } },
  "roles": {
    "df-sprint-plan/claude": { "model": "fable" },
    "df-sprint-plan/codex":  { "model": "sol", "effort": "high" },
    "review":                { "model": "opus" }
  },
  "aliases": { "sonnet": "claude-sonnet-5", "cheap": "glm-flash" },
  "routers": {
    "openrouter": {
      "baseUrl": "https://openrouter.ai/api/v1",
      "apiKeyEnv": "OPENROUTER_API_KEY",
      "models": { "qwen/qwen3-coder": { "contextWindow": 262144, "maxTokens": 65536 } }
    }
  }
}
```

- `aliases` pins a family to a version or adds a new name. This is Gimbal's `modelAliases`
  with the same validation, plus new names.
- `<project root>/.agent/config.json` may set `defaults`, `providers`, `callers`, and `roles`.
  It overlays the user file field by field; `"effort": null` clears an inherited effort. It
  may reference a router by name. It may not define `routers` or `aliases`, because a cloned
  repository must not be able to point an existing credential at a new URL.
- Config holds variable **names** only. There are no literal keys and no `!command` values
  (upstream Pi allows both in `models.json`; this CLI does not need them).
- Unknown keys, wrong types, and bad references fail with the file path and key. Config is
  read once for a fresh session. Resume and close do not read it, so a broken file cannot
  strand a session.

**Roles.** A role is a free-form name, by convention `skill/role`. `--role-default MODEL` is
the skill's shipped fallback for an unbound role; skills should ship a family name so the
fallback does not age. A skill that must stay in one lane adds `--provider`; a binding
outside that lane fails before dispatch. An unbound role with no fallback continues down the
precedence list and stderr reports `role review: unbound`, so a misspelled role is visible.

### Inspection

The CLI stays flag-only, because any bare word is now a prompt. Two flags, no session, no
network:

- `agent --explain [selection flags]` prints one JSON document on stdout: the resolved
  provider, transport, native model, effort, alias and version, the source of each field, the
  detected caller and signal, the role and whether it was bound, the config files read, the
  catalog date, and whether the route's CLI is on `PATH` or its key variable is set. This
  replaces the skill resolver's JSON and its `which` preflight.
- `agent --models` prints families, current pointers, effective defaults, and routers.

```sh
$ AGENT_CALLER=claude agent --explain
{
  "provider": "codex", "transport": "codex-exec",
  "model": "gpt-6.2-sol", "alias": "sol", "version": "6.2", "effort": "",
  "sources": { "model": "caller default claude (built-in)",
               "provider": "inferred from model", "effort": "native default" },
  "caller": { "name": "claude", "signal": "AGENT_CALLER" },
  "available": { "cli": "/opt/homebrew/bin/codex" },
  "catalog": "2026-12-09", "config": []
}
```

A single-word prompt equal to `help`, `models`, `explain`, `version`, `resume`, `close`, or
`config` fails with the flag to use instead. Otherwise `agent models` would start an
unattended coding run on the word "models".

### What a session records

`session.json` keeps its current fields. `Provider`, `Transport`, `Model` (native ID),
`Effort`, `Workdir`, `Mode`, and `HarnessArgs` remain the only inputs to resume. One optional
object is added:

```json
"Selection": {
  "Requested": { "Model": "sonnet", "Role": "df-sprint-plan/claude" },
  "Alias": "sonnet", "Version": "5.5",
  "Sources": { "Model": "role (user config)", "Provider": "inferred from model",
               "Effort": "native default" },
  "Caller": "claude",
  "Catalog": "2026-12-09",
  "Router": { "Name": "openrouter", "BaseURL": "https://openrouter.ai/api/v1",
              "API": "openai-completions", "APIKeyEnv": "OPENROUTER_API_KEY",
              "ContextWindow": 262144, "MaxTokens": 65536 }
}
```

`Router` appears for Pi sessions and is an input to resume; the rest is an audit trail. Key
values and config contents are never written. A record without `Selection` is a pre-0002
session and resumes exactly as today, with Pi on the Diffusion endpoint and
`DIFFUSION_API_KEY`.

On resume, `--provider`, `--model`, and `--effort` must still match the record (the native
value or the originally requested token). `--role`, `--role-default`, and `--router` are
rejected like `--harness-args`. `AGENT_CALLER` and config are ignored. `--api-key-env` is
accepted and updates the record, because a renamed variable is not a different model.

### Pi routers

The adapter already takes an endpoint and a key callback (`pi.Config.Endpoint`, `APIKey`).
Five assumptions in the port block a second router and are the work of this sprint:

1. `routerCatalogModel` requires Diffusion's `/models` shape. `ParseRouterCatalog` keeps only
   entries with `chat` and `tools` capabilities, so a plain OpenAI list yields "router catalog
   has no models" and `CreateSession` fails. `LoadSession` has the same dependency.
2. Every model is stamped `Provider: diffusion`. That value drives `detectCompat`
   (`internal/pi/providers/openai/compat.go`) and is written into the transcript, where
   compaction and message transforms compare it.
3. Errors and a fallback in `openai/helpers.go` name `DIFFUSION_API_KEY`. `LoadSession` does
   not check for an empty key.
4. `modelID` strips only a `diffusion/` prefix.
5. Fallback limits exist only for Diffusion IDs. Other IDs get zero limits; the port guards
   zero in `wire/simpleoptions.go` and `compact/`, which needs a test, not an assumption.

The CLI also has no way to set the endpoint today; `pi.Config{SessionDir: dir}` is all it
passes.

**Qualified protocol.** OpenAI Chat Completions (`openai-completions` upstream) with
streaming and tool calls, authenticated by `Authorization: Bearer` from a named environment
variable. That is the only stream function the port wires (`openai.StreamSimple`). Responses,
Anthropic, and Google protocols are not claimed.

**Design.** `pi.Config` gains optional fields for the router name, the key variable name, and
per-model limits; the zero value stays Diffusion, so Gimbal and Mission Control compile and
behave as before. For the built-in `diffusion` router nothing changes. For any other router
the adapter treats `/models` as advisory: it uses a plain ID list to reject an unknown ID
with suggestions, tolerates a missing endpoint, and takes limits from config. The router
name becomes the model's provider ID, so upstream compatibility detection for known
providers and URLs keeps working. `--router NAME|URL` implies `--provider pi`; a URL requires
`--api-key-env`. A missing key fails before dispatch and names the variable and the router.

### Catalog ownership

| Concern | Owner after this sprint |
| --- | --- |
| Families, versions, native IDs, route, effort support, newest pointer | Agent Harness, exported Go package `models` |
| User pointer overrides and caller, role, and provider defaults for the CLI | Agent Harness config |
| Pi fallback limits | Agent Harness (already) |
| Prices and cost reporting | Gimbal (`internal/observation`) |
| Which model a workflow step uses | Gimbal workflows and skills |

The `models` package mirrors Gimbal's `modelalias` surface (`Resolve`, `Newest`, `Efforts`)
and takes overrides as an argument instead of reading a file, so Gimbal can swap its import.
One generator replaces the two that exist: it reads models.dev and the Diffusion Router and
writes the family table and the Pi limits. The existing daily job runs it and commits only
those two generated files.

**How aliases stay current.** A pointer is as new as the binary. The daily job keeps `main`
current; a release carries the pointers to installed users, and its notes include the
`agent --models` diff so a moved default is reviewed by a person. Between releases a user
pins or advances a family under `aliases`, or passes the native ID. Antigravity IDs cannot be
generated from models.dev, so that one table stays hand-kept, and a release check compares
it with live `agy models`.

**What this project delivers versus the consumer migration.** This sprint ships the package,
a parity test against a snapshot of Gimbal's aliases at `76d20277`, and a migration note.
Replacing `internal/modelalias`, moving `modelAliases` out of `~/.gimbal/config.json`, and
pointing `run-prompt` at the shared caller defaults are a Gimbal change. Until it lands,
Gimbal's copy is a frozen duplicate and the note says so.

### Path for the sprint skill

The installed skill resolves roles from YAML and then writes native argv: `claude --model … -p`,
`codex exec --model … -c model_reasoning_effort="…"`, `agy --model …`. With roles in the CLI,
each lane becomes one command shape:

```sh
agent --explain --role df-sprint-plan/claude --provider claude --role-default fable   # preflight
agent --role df-sprint-plan/claude --provider claude --role-default fable --timeout 45m 'DRAFT PROMPT' &
agent --role df-sprint-plan/codex  --provider codex  --role-default sol   --timeout 45m 'DRAFT PROMPT' &
wait
```

Effort is one flag on every route. Lane discipline is `--provider`. The user's four YAML
lines become two `roles` entries, or disappear, since `fable` and `sol` already mean the
newest versions. The skill edit itself is a consumer change. This sprint proves the path by
running one real planning round this way without modifying the installed skill. Run mode has
no Agent Harness sandbox; a lane that wants Codex's workspace sandbox adds
`--harness-args '--sandbox workspace-write'`.

## Implementation Plan

1. **Catalog and resolver as a library.** Port Gimbal's family patterns and generator into
   one generator that also emits the Pi limits. Add the `models` package with resolution,
   newest pointers, effort support, stems, pinned versions, shape recognition, and
   suggestions. Add the hand-kept Antigravity table from current `agy models`. Prove parity:
   every name Gimbal resolves at `76d20277` resolves to the same provider, native ID, and
   effort support, except the two stale Gemini pointers, which are listed as intended
   differences. No CLI behavior changes yet.
2. **First vertical slice in the CLI.** Make provider and model optional for fresh sessions.
   Wire flags, provider defaults, and the built-in default through the resolver. Print the
   `Model:` line, write `Selection`, add `--explain`, and add the reserved-word guard. Prove
   bare prompt, provider only, model only, unknown, and ambiguous cases with fixture adapters
   and dispatch counts. Prove a v0.3.0 checkpoint resumes and closes untouched and that an
   explicit `--provider … --model NATIVE` call produces the same adapter arguments as before.
3. **Config, callers, and roles.** Load and strictly validate user and project config. Add
   `callers`, `defaults`, `providers`, `roles`, `aliases`, `--role`, `--role-default`,
   `--models`, caller detection, and the `AGENT_CALLER` export. Enforce the project-file
   restrictions. Test precedence as a table: one row per layer, each showing the layer above
   winning and the recorded source.
4. **Routers.** Generalize the Pi adapter per the five findings. Add `--router`,
   `--api-key-env`, `routers` config, and the `Router` record. Build a fixture server with a
   plain OpenAI `/models` list and a streaming chat endpoint that issues a tool call; assert
   the bearer value comes from the named variable and from no other. Cover create, resume
   from the record in a new process with config deleted, a missing key, an unknown ID, and
   zero limits. Then run the live check against the chosen second router.
5. **Freshness, documentation, and demonstration.** Extend the daily job to the single
   generator and two generated files. Add the Antigravity drift check to release
   qualification. Rewrite the README's first section around the three things to learn, update
   help and the published skill, and write the Gimbal and skill migration notes. Run the
   sprint-planning demonstration and the baseline checks.

Phases 3 and 4 depend only on phase 2 and can proceed in parallel.

## Files Summary

| Surface | Likely files |
| --- | --- |
| Family catalog and resolution (exported) | new `models/` package with generated families and tests; Gimbal alias snapshot as testdata |
| Generator and daily job | one generator replacing `pi/internal/modelcatalog`; `pi/diffusion_models_gen.go`; `.github/workflows/refresh-pi-catalog.yml` |
| CLI selection, config, inspection | `cmd/agent/main.go`, `session.go`, `mode.go`, `provider.go`, new focused files for selection and config, `session_test.go` |
| Pi router support | `pi/adapter.go`, `pi/executor.go`, `internal/pi/config/routercatalog.go`, `internal/pi/providers/openai/helpers.go`, fixture server tests |
| Behavioral evidence | `cmd/agent/live_test.go`, a legacy checkpoint fixture from v0.3.0 |
| Public guidance | `README.md`, `agent --help`, `.agents/skills/agent-harness/SKILL.md`, `AGENTS.md` (catalog section) |

## Definition of Done

- **Out of the box.** On a machine with no config file, each Use Case 1–3 command runs on the
  built binary, prints the `Model:` line on stderr, and leaves stdout answer-only.
  `--explain` for the same flags reports the same provider, model, and effort that the
  session records.
- **Precedence.** A table test covers every layer and both config files. It includes effort
  not inherited across models, a provider flag that conflicts with a role, a detected double
  caller, and `AGENT_CALLER` overriding detection. A live nested run (Claude Code started by
  `agent`, calling `agent` with no flags) records caller `claude`.
- **Tokens.** Family, stem, pinned, and native forms resolve identically where they should.
  Unknown and ambiguous tokens fail before any session directory or native process exists,
  with a suggestion or one command per candidate. An uncatalogued but recognizable native ID
  dispatches verbatim with a notice.
- **Roles.** A bound role, an unbound role with `--role-default`, an unbound role without
  one, a project rebinding, and `"effort": null` each produce the documented result and
  source. A project file that defines `routers` or `aliases` is rejected by path and key.
- **Routers.** Against the fixture server, a Pi session on a non-Diffusion router completes a
  tool-using turn, resumes in a second process with the config file removed, and closes. The
  request carries the key from the named variable. A missing variable fails before dispatch
  and names it. One authenticated run against a real second router is recorded as passed,
  failed, or blocked. Diffusion sessions and the Go zero-value `pi.Config` behave as before.
- **Continuity.** A session started through an alias resumes on its recorded native ID after
  the alias is repointed in config, the role is rebound, and `AGENT_CONFIG` points at invalid
  JSON. A v0.3.0 checkpoint for each route resumes and closes without rewriting fields it
  did not have.
- **Catalog.** The parity test passes against the Gimbal snapshot with the listed intended
  differences. The daily job changes only the two generated files and leaves `main`
  untouched on bad input. `agent --models` matches the generated table. The Antigravity table
  matches live `agy models` at qualification.
- **Demonstration.** In this repository, one planning round (preflight by `--explain`, two
  parallel drafts, two critiques) runs through `agent --role …` with roles bound in a project
  config. The four session records show the expected models and sources. Rebinding one role
  changes the next fresh call and leaves a resumed draft session on its original model.
- **Release surface.** `go test -race ./...`, `go vet ./...`, `go install ./cmd/agent`, and
  `agent --help` pass. Help, README, and the skill match the binary. The Gimbal and skill
  migration notes exist and state what remains in those projects. No credentials, transcripts,
  or local config appear in commits or artifacts.

## Risks and Mitigations

| Risk | Handling |
| --- | --- |
| A pointer advances and a default changes without anyone choosing it | Announce the native ID on every fresh run, record it, review the pointer diff at release, and let users pin under `aliases`. |
| Two catalogs drift while Gimbal still generates its own | Parity test against a pinned snapshot, a frozen-duplicate note, and the Gimbal change listed as a dependency of calling ownership complete. |
| Caller detection guesses wrong in nested tools | Export `AGENT_CALLER` to launched providers, refuse to guess when two signals are present, and show the signal in `--explain`. |
| A second router speaks a different dialect than the fixture | Claim one protocol only. Keep `/models` advisory, take limits from config, test zero limits, and record the live result honestly. |
| A project file redirects a credential | Project config cannot define routers, URLs, or variable names. Only the user file and flags can. |
| A bare word starts an unattended coding run | Reserved-word guard, the `Model:` line before dispatch, and the existing run-mode contract from Sprint 0001 stated in the README's first section. |
| A broken config blocks work | Errors name file and key. Resume and close never read config. `AGENT_CONFIG` can point at an empty file. |
| The first installed route changes when a new CLI is installed | The choice is announced and recorded. `defaults.model` pins it in one line. |
| Additive `pi.Config` fields change library behavior | Zero value stays Diffusion. Existing constructors and tests are unchanged and run in the baseline. |

## Dependencies

- Sprint 0001 contracts: run and plan modes, resume and close, stdout and stderr separation,
  transport identity, and legacy checkpoint handling.
- Gimbal at `76d20277` for `internal/modelalias`, `internal/modelcatalog`, and
  `cmd/gimbal/run_prompt.go`. A follow-up Gimbal change consumes the new package.
- models.dev without credentials and the Diffusion Router with the existing `catalog-refresh`
  credential.
- A credential for one second OpenAI-compatible router, and the authenticated native CLIs
  for the nested-caller and demonstration runs.
- The installed `df-sprint-plan` skill, read-only, as the reference for role names and
  command shapes.
- The Pi semantic index. Upstream `models.md` supplied the `baseUrl` and `api` naming and the
  environment-sourced key convention; the Go port was checked directly for what it supports.

## Open Questions

1. **Built-in defaults.** Is "first installed route, in the order codex, claude, agy, pi"
   acceptable for a bare prompt, or should it be one fixed model that errors with a fix when
   its CLI is missing? Recommended: first installed, because it works on a machine with any
   one CLI and is announced and recorded. Confirm the per-provider models in the table above.
2. **Native aliases under an explicit provider.** `--provider claude --model sonnet` reaches
   Claude Code's own alias today. Under this plan the harness pins it to a native ID first.
   Recommended: pin, since the session then records an exact model.
3. **Second router.** Which real router gets the live run? Recommended: OpenRouter, since the
   port already detects it. A local server would prove the protocol but not a real key path.
4. **Project file name.** `.agent/config.json` mirrors the user path but sits one letter away
   from `.agents/`. Is `.agents/agent.json` or `.agent.json` preferable?
5. **Shipped effort for a role.** `--role-default` carries a model only, to avoid a
   `model:effort` syntax that collides with router IDs such as `qwen2.5-coder:7b`. Is a
   shipped default effort needed, and if so as a second flag?
6. **Release cadence for pointers.** Should a pointer change on `main` prompt a patch
   release, or is a runtime catalog refresh (as upstream Pi does) worth a later sprint?
7. **Gimbal overrides.** After migration, should Gimbal read pointer overrides from
   `~/.agent/config.json`, so one file governs both tools?
8. **Antigravity pointers.** Can the catalog job run an authenticated `agy models`, or does
   that table remain hand-kept with a release check?
