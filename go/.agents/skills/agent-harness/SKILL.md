---
name: agent-harness
description: Use the agent-harness CLI to run a prompt with Codex, Claude Code, Pi, or Google Antigravity, resume or close a retained native session, or request a schema-validated answer.
---

For an explicit request to build and distribute an Agent Harness version, follow
the [release runbook](../../../../zig/release/README.md) and finish its checks before
publishing that version.

# Run a provider session

Check `agent --version` and `agent --help`. If the binary is missing, use
the [installation instructions](../../../README.md#install).
Use the requested model or configured skill role. Inspect its offline
selection with `agent --explain --model sol` or `agent --explain --role ROLE`.
Use an exact native ID for a version pin. Start each role in its designated
worktree and retain the session ID for related turns.
For Antigravity, check `agy models` and pass the full ID, including any
effort suffix. Codex, Claude Code, and Antigravity use their authenticated
native CLIs. Pi uses `DIFFUSION_API_KEY` for its built-in Diffusion router.
For a custom gateway, select a configured router or supply its URL and the
name of its credential environment variable.

```sh
agent --model sonnet 'Review this diff.'
agent --create-config
agent 'Summarize this project.'
agent --role df-sprint-plan/codex --workdir /path/to/project 'Draft a plan.'
agent --router https://gateway.example/v1 --api-key-env TEAM_LLM_KEY --model team/coder 'Review this diff.'
agent --model luna --workdir /path/to/project --mode plan 'Plan a change to the entry point.'
agent --resume SESSION_ID --mode run \
  --output-schema '{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"],"additionalProperties":false}' \
  'Apply the plan and summarize the result.'
agent --close SESSION_ID
```

Setup explicitly creates `~/.agent/config.json`. Repeating it preserves
existing settings. The file controls shell, caller, provider and role defaults
and family pins. Fresh runs report their selection on stderr. Resume uses the
saved selection, including a Pi router's URL and credential variable name.

Put flags before the single quoted prompt. Start in the intended worktree
and use the default run mode for coding. Pass `--mode plan` to inspect and
plan with writes prevented. The last confirmed mode carries over on resume. Pass
`--mode` on a resume to switch modes in the same native session.

Use `codex` for direct execution or `codex-app-server` for the shared
daemon. Common `codex-app-server` and `agy` sessions keep hooks, MCP, and
delegation disabled across mode changes. Use `--harness-args` on a new
`codex` or `agy` run. Saved arguments carry over and that session can only
run. Legacy sessions retain their saved permissions.

Read the answer from stdout and the session ID, run paths, and continuation
command from stderr. Keep the printed continuation command when another turn
is expected. It uses the retained workspace, provider, model, effort, and
permissions. The state root is `--state-dir`, then `AGENT_STATE_DIR`, then
`~/.agent`. Use the same root when resuming or closing.

Close the session after the last turn if it no longer needs to be resumed.
Close leaves run records on disk. When interruption makes a turn's status
uncertain, inspect the reported run and checkpoint before deciding whether
to resume. Treat state files as private because they contain prompts,
answers, and provider events.
