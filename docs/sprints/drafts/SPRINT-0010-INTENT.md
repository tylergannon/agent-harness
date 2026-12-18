# Sprint 0010 intent · Config-first permissions for the agent CLI

## Seed

Plan the implementation of the [reviewed issue #6 design](../../../ephemeral/issue-6-cli-design.md). Use the project's agent CLI for planning calls and include Claude and Gemini. The product owner confirmed there are no existing callers. The design-circle decisions supersede the earlier discovery proposal. This sprint plan covers the Rust binary and its public library path.

## Planning lanes

Three independent drafts and cross-critiques through `agent`: Claude Fable 5.2, Codex GPT-6.2 Sol and, by explicit request, Gemini 4 Neon XHigh through AGY. The skill selected the first two models. The Gemini default is unset in the installed gateway, so use the design-circle Gemini model explicitly. All three passed a real preflight. The originating Codex chat owns synthesis.

## Pyramid index

- L0 · Let a caller configure unattended access and search once, select a model-free role, and continue with the same confirmed settings.
- L1 · Resolve per-field defaults, enforce each supported route, preserve session authority, and prove the advertised behavior.
- L2 · The [design](../../../ephemeral/issue-6-cli-design.md) defines the public outcomes. See the orientation, acceptance criteria and questions below for the implementation seams.

## Orientation

- Nine sprints are complete. Sprint 0007 established retained Pi sessions and fork ownership; 0008 qualified the five Rust routes; 0009 added workspace-aware Pi prompting. Chapter 0001 is complete. Sprint 0010 is standalone.
- Public flags, Go-style parsing and help live in `crates/agent-cli/src`. Model/config resolution and the shared store live in `crates/agent-harness/src/{config,selection,session}.rs`. Inspect the actual callers before choosing new representations.
- Codex exec, app-server, Claude, AGY and embedded Pi have distinct enforcement points. Use the existing CLI and downstream consumer fixtures, native routes, and repository lint/test gates. Reuse rather than mirror the durable session machinery.
- The current [discovery report](../../../ephemeral/issue-6-agent-cli.md) and reviewed design cover the relevant research. For the optional historical comparison the cache is at `/Users/tyler/Projects/agent-harness-token-cache`; entrypoint `semantic-index/README.md`, route `routes/compare/topics.md`, leaf `sources/agent-harness/provider-differences.md`. The pinned Go README at `repos/55a2c5c47bea85ea959b2d80/ba037125f8fc0b9edf81c5d40245c9078fce58b8/README.md` lines 100–104 documents unattended defaults and transport-specific tool limits. Keep further retrieval proportionate.

## Success criteria

Deliver an implementable order, exact code ownership and qualifying evidence for all five routes. Cover config/role/flag precedence, explicit false and empty model, three access levels, required vs available web search, native args, retired CLI switches, stdout/stderr and explain, sticky confirmed access and search, fork independence and uncertain turns. Distinguish a useful supported workflow from an explicit unsupported combination. Make it clear which common workflows the first implementation must actually deliver. Use benign disposable fixtures and effect-based checks.

## Questions for the drafts

Where can the current adapters deliver the minimum Git review surface and real live search? What is a feasible first positive end-to-end slice? How should the implementation expose native limits, preserve ownership during failures, and avoid duplicated policy code? Identify actual scope decisions for the human review. Planning only; publishing, installing and implementing are separate actions.
