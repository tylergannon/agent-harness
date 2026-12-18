# Sprint 0002 intent — Make model selection easy

## Seed

Make `agent "how the fuck are you doing"` work out of the box. Give the build an overall default, each provider a default, and callers such as Claude their own configurable defaults for delegating. Let the user change choices in `~/.agent/config.json`. Accept `sonnet`, `claude-sonnet`, or a recognizable native model ID by itself. Move maintained model pointers from Gimbal into Agent Harness. Let the user choose a model router and the name of its credential environment variable from config and CLI. Make sprint planning and other skills easy to run without repeatedly researching individual CLIs or deciding which models to use for each role. Recommend any other simplifications with concrete benefits.

## Planning lanes

Claude Fable 5.2 and Codex GPT-6.2 Sol, selected by the installed skill's user-level overrides. The invoking agent handles the interview and synthesis.

## Pyramid Index

- L0 — A human can type a prompt and a skill can name a role. Both get an explainable, repeatable model choice.
- L1 — Cover fresh-session resolution, catalog ownership, role defaults, alternative Pi routers, and continuity across configuration changes.
- L2 — See Context, Relevant codebase areas, Success criteria, and Open questions.

## Context

- The current CLI requires both flags for new sessions. Sprint 0001 shipped five routes across four engines, with separate direct Codex and app-server transports.
- Gimbal generates versioned families and resolves an unversioned family to its newest known model. It also hand-maintains two Gemini pointers. Its run-prompt command defaults a Claude caller to `sol` and a Codex caller to `opus`. A shell caller currently needs a model. Distinguish family ownership from Gimbal workflow policy and price data.
- The installed sprint skill already resolves role models and effort with a user YAML then project YAML overlay, but translates them to native CLI argv. This very run used user overrides for both lanes. Preserve the useful ability to choose once and reuse a role, and design a concrete path from that workflow to the new CLI.
- Pi already injects an endpoint and credential callback in Go, but the CLI and parts of model selection, errors, catalog handling and restore assume Diffusion. The model registry and code paths should be inspected before promising compatibility with another router.

## Semantic index

Available at `/Users/tyler/src/agent-harness-token-cache/semantic-index/README.md`. Token cache root is `/Users/tyler/src/agent-harness-token-cache`. Follow `routes.md` to `leaves/providers.md` and use targeted `rg` on its citations. In particular, upstream models documentation at `resources/48/487933366452607834cf9073/content.md` describes base URLs, model IDs and environment-sourced credentials. Compare with the actual Go port. The scope here is selection and credential variable names.

## Chapter and recent sprint context

There is no chapter directory. Sprint 0001 is the only ledger entry and is done. Its public run/plan, resume/close, stdout/stderr, and transport compatibility contracts apply.

## Relevant codebase areas

`cmd/agent/{main,session,provider,mode}.go`, `pi/{adapter,executor}.go`, generated Pi catalog and workflow, README and Agent Harness skill. Gimbal source is at `/Users/tyler/src/gimbal` (internal/modelalias, internal/modelcatalog, cmd/gimbal/run_prompt.go). The installed planning skill and its models reference and resolver are under `/Users/tyler/.agents/skills/df-sprint-plan`.

## Constraints

Preserve the public Go API, explicit invocations, and existing sessions. Leave orchestration in skills and callers. This run produces planning documents. Distinguish what this project can deliver from a coordinated consumer migration.

## Success criteria

Give executable examples for bare prompt, provider only, model only, caller defaults, a named skill role, and a custom router with a named environment variable. Specify precedence, ambiguous or unknown IDs, how aliases stay current, the exact information recorded for resume, and one realistic demonstration through sprint planning. Show what a first-time user needs to learn.

## Open questions

Which built-in defaults and caller signals make sense? How should a role express its fallback, effort and per-project override? How can the catalog have one owner after migration? What router protocol will this sprint qualify? Which single discovery or inspection feature would save the most time?
