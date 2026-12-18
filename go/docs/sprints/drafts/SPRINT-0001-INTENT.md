# Sprint 0001 Intent — Unify Agent Harness CLI configuration

## Seed

Plan a fresh implementation of the Agent Harness CLI configuration on current `main`, using [PR #5](https://github.com/tylergannon/agent-harness-go/pull/5) as prior work. Give callers a predictable default coding experience and one way to enter and leave an enforced inspection-only plan mode across supported providers. Keep one `--harness-args` string for native options. Plan for `codex` using `codex exec --json` and `codex-app-server` using the existing RPC adapter. The two may share private implementation. Preserve the Go API and existing sessions. Propose an executable sprint boundary and a concrete first acceptance milestone.

## Planning Lanes

- ChatGPT subagent, GPT-6.2 Sol.
- Claude Fable 5.2 through `agent --provider claude`.
- Gemini 4 Neon High through `agent --provider agy`, explicitly enabled by the planning request. `agent` requires a native model ID, so this run pins the catalog ID `gemini-4-neon-high`.

## Pyramid Index

- **L0** — Define portable `agent` run and plan behavior and prove the Codex CLI transport while preserving session compatibility.
- **L1** — Settle the CLI contract, session and transport compatibility, safe native arguments, the first milestone, and behavioral proof.
- **L2** — See Context, Constraints, Success Criteria, and Open Questions.

## Context

- This is the repository's first sprint. Current `main` is `6e215ef`. The CLI starts sessions and resumes or closes them via another process. Gimbal and Mission Control consume the Go library. No chapter applies.
- PR #5 at `484cf3d` implements the earlier `--mode`, `--sandbox`, `--tools` design. It demonstrates useful adapter fixes and separate-process checks, but several shared values are provider-specific. The later CLI design centers on common `run` and `plan` behavior and `--harness-args`. Preserve the prototype branch and selectively reuse its findings or code.
- The prototype found that Pi can restore a previous tool inventory from history and Antigravity can retain the original agent across mode changes. Its test demonstrates inspection and an unwritten file, but does not prove an attempted mutation was denied. Pi's final authenticated tool-enabled runs hit router capacity errors, with complete fixture coverage and partial live coverage.
- Inspect `harness.go`, `cmd/agent/main.go`, `cmd/agent/provider.go`, `cmd/agent/session.go`, `cmd/agent/live_test.go`, and the provider adapters. Reference worktree `/Users/tyler/.codex/worktrees/53b4/agent-harness` is read-only for this planning run. Start from the current worktree for baseline code.

## Semantic Index

- Available at `/Users/tyler/src/agent-harness-token-cache/semantic-index/README.md` with cache root `/Users/tyler/src/agent-harness-token-cache`. See [configuration](../../SEMANTIC-INDEX.md).
- Read the entrypoint and a relevant feature route. Follow a leaf and use `rg` in its cited resource. Entry points, agent loop, and session history are relevant. The cached native Pi CLI exposes tool selection and defaults to `read`, `bash`, `edit`, and `write` unless configured. Check the Go port for its actual allowlist and restored history behavior. The index does not establish current behavior for other providers.

## Constraints

- Honor `AGENTS.md`. Keep native process management, cancellation, recovery, and continuations inside adapters. Keep existing Go callers and native constructors working.
- `run` uses normal coding tools with no harness sandbox or interactive tool approvals for fresh sessions. Managed provider policy and OS permissions still apply. Plan must permit meaningful inspection and block implementation writes. Decide exactly what the portable boundary covers and how it is enforced.
- Keep existing sessions on their saved provider identity and limits. In particular, old `codex` checkpoints refer to the RPC path. Preserve stdout results, stderr diagnostics, cancellation, busy-session protection, structured output, and conservative handling of uncertain turns.
- Parse native options once without shell evaluation. Specify what arguments the harness reserves and what happens where exact argv forwarding is unavailable, including in-process Pi and app-server RPC. Surface unsupported or conflicting options clearly. Provider-native options must not override shared plan guarantees or the harness lifecycle.
- Advertise a portable filesystem sandbox only after the same contract passes on every advertised provider. Propose whether it belongs in this sprint. Include the README, CLI help, and published skill in the implementation plan.

## Success Criteria

- Deliver an ordered, implementable sprint plan with a small first milestone and an honest release boundary. Identify prototype details to carry forward.
- The common workflow uses the same flags when only provider and model change. Demonstrate fresh `run`, a fresh `plan`, plan persistence across process boundaries, and both mode transitions on the same native conversation. Include evidence that writes through relevant paths are prevented rather than relying on prompt compliance.
- State how the direct Codex transport is qualified for structured output, continuation, cancellation, and no duplicate prompt on uncertain delivery before it becomes the `codex` default.
- Give concrete native-argument and checkpoint compatibility tests. Include practical handling of Pi capacity limitations without treating fixtures as inference-provider proof.

## Open Questions

- What precise plan guarantee can ship uniformly, including project hooks, delegated tools, MCP, and provider-owned state? How does that affect normal run capabilities?
- Should the sprint deliver the whole uniform surface or first prove the Codex transport, compatibility, and one complete workflow slice? What order keeps partial changes releasable?
- What is the smallest coherent `--harness-args` behavior for each provider and on resume? Which lifecycle options must the harness own?
- Which code and tests in PR #5 can be carried over cleanly, and which would bake in the original design?
