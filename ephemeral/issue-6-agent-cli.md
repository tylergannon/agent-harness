# Issue #6 · Designing the common agent CLI

The [reviewed CLI design](issue-6-cli-design.md) supersedes the initial proposal below, including its turn-only web-search override. This report records the original discovery and the behavior of the current adapters.

**Keep unattended coding as the default. Add one filesystem option and one tool request.** Use the prompt to say what the agent should produce, `--access` to say where it may write, and `--web-search` when the task requires live sources. Omit `--mode` from the public CLI. Use `--model`, `--effort` and `--workdir` for the three independent choices their names describe. These are proposed commands. [Issue #6](https://github.com/tylergannon/agent-harness/issues/6)

```sh
agent 'Fix the failing test and run it again.'
agent --provider codex --access workspace 'Write the sprint plan to plans/next.md.'
agent --provider codex --access read-only --web-search 'Review this diff against the current upstream docs. Cite your sources.'
```

The first command assumes a configured default model. The second also works as a plain prompt on any coding route if the caller simply wants the draft saved and does not require write confinement.

## What each harness does today

The table describes the Rust gateway at `f1df4f7`. Model examples are the starter configuration's per-provider defaults. Configured aliases, roles and caller defaults can select another model. The working directory defaults to the caller's current directory on every route. Omitted effort uses the role's setting when present, otherwise the underlying model or harness default. [CLI help](../crates/agent-cli/src/help.txt) · [Starter config](../crates/agent-cli/tests/fixtures/cli/starter-config.json) · [Selection and validation](../crates/agent-harness/src/selection.rs#L315)

| Route | Model, effort and working directory | Filesystem and approvals in the gateway | Tools and web |
|---|---|---|---|
| Codex CLI | `--model` (starter `sol`), `model_reasoning_effort`, `-C`. Accepted effort depends on the model. | Run selects `danger-full-access`, plan selects `read-only`. Both set approvals to `never`. Native exec also offers `workspace-write` and documents read-only as its standalone default. | Run retains native configuration. Plan disables hosted web search, MCP, hooks and delegation. Native search supports disabled, cached and live. [Adapter](../crates/agent-harness/src/codex_exec.rs#L167) · [CLI](https://developers.openai.com/codex/cli/reference/) · [Exec defaults](https://learn.chatgpt.com/docs/non-interactive-mode) |
| Codex app-server | RPC fields `model` (starter `sol`), `effort`, `cwd`. The installed schema describes effort as a model-advertised string. | Same run/plan write levels. The adapter applies the sandbox and approval policy on the turn itself, including resumed threads, and declines outstanding approval requests. RPC also supports workspace writes and approval requests to a client. | The common adapter explicitly enables shell and disables web search, MCP and plugins in **both** modes. [Turn request](../crates/agent-harness/src/app_server/turn.rs#L664) · [Tool config](../crates/agent-harness/src/app_server/thread.rs#L88) · [Protocol](https://developers.openai.com/codex/app-server/) |
| Claude Code | `--model` (starter `sonnet`), `--effort`, process cwd. Installed effort values are low, medium, high, xhigh and max, subject to model support. | Run uses `bypassPermissions` with sandboxing disabled. Plan uses native plan permission plus a tool allowlist. Native print mode can automatically deny calls that require a person's approval. | Plan exposes Read, Glob and Grep and disables hooks and MCP. WebSearch is a distinct built-in. Native `--tools` selects availability, while `--allowedTools` grants permission. Native restricted mode can confine file tools and removes command tools by default. [Adapter](../crates/agent-harness/src/claude/mod.rs#L226) · [CLI](https://code.claude.com/docs/en/cli-reference) · [Permissions](https://code.claude.com/docs/en/permissions) |
| Antigravity | `--model` (starter `gemini-4-neon-low`), `--effort`, process cwd plus `--add-dir`. A qualified model ID can fix effort. | Run skips approvals and permits non-workspace access. Plan allows reads and denies writes, commands, MCP and URL actions. Native terminal sandboxing and direct file permissions are separate. Native settings offer review, sandboxed execution, strict and always-proceed policies. | The gateway creates a coding tool inventory with no web-search tool. AGY retains the inventory across turns and the gateway reapplies permission rules. Native plan primarily instructs the model to plan. [Adapter](../crates/agent-harness/src/agy/mod.rs#L228) · [Native settings](https://antigravity.google/docs/settings/) · [Terminal sandbox](https://antigravity.google/docs/sandbox/?tab=cli) |
| Embedded Pi | Router model ID (starter `deepseek-flash` alias), cwd passed to tools. Gateway rejects `--effort`. Its runtime already reads retained or configured thinking levels, falling back to medium on reasoning-capable models. | The tool registry enforces permissions. Run has host-authority shell and file writes with no approval broker. The working directory anchors relative paths. | Run has read, bash, edit and write. Plan has read, grep, find and ls. No built-in web-search tool. The read tools can open accessible paths outside the checkout. [Tool registry](../crates/agent-harness/src/pi/tools.rs#L19) · [Path resolution](../crates/agent-harness/src/pi/tools/files.rs#L41) · [Thinking levels](../crates/agent-harness/src/pi/compaction.rs#L40) |

The gateway currently accepts low, medium, high, xhigh and max on the four external routes, plus none and minimal on Codex. AGY's native help also lists none, which the wrapper rejects. An accepted value can still be unavailable on the selected model. Native approval choices differ too. Installed Codex CLI exposes on-request and never. Its server schema also accepts untrusted and granular policies. Claude exposes manual, acceptEdits, auto, plan, dontAsk and bypassPermissions, with a separate print-mode prompt handler. AGY's baseline tool setting defaults to request-review and its execution-mode default depends on the environment. [Validator](../crates/agent-harness/src/selection.rs#L438) · [AGY settings](https://antigravity.google/docs/agent-settings/) · [Claude CLI](https://code.claude.com/docs/en/cli-reference)

## Proposed contract

| Caller option | Meaning |
|---|---|
| `--access full` (default) | Normal coding tools may edit files and run commands with the current account's authority. The gateway adds no filesystem confinement. OS and managed provider rules still apply. Help should say plainly that writes can extend beyond `--workdir`. |
| `--access workspace` | Allow project edits and command execution while confining writes to the selected checkout and documented runtime scratch space. A sibling checkout must be protected. Both Codex routes have a native mapping. Treat Claude and AGY as partial until command **and** file paths meet the contract. Embedded Pi needs confinement for both. |
| `--access read-only` | Allow local inspection while preventing agent tools from changing user files. Each route can use a read-only sandbox or expose only read tools. Reads can extend outside the checkout. The gateway may still save its own session records. This is the common review setting and adds no planning instruction. |
| `--web-search` | Require a live search capability that returns source URLs for this turn. With read-only access, use a dedicated research tool and keep local writes blocked. With no configured search default, omitting the flag makes no live-search demand and read-only uses local inspection. An unrestricted coding shell may still use the network. |
| `--effort LEVEL` | Keep this a relative request to the selected model. Offer low, medium and high as the common choices. Leave finer levels to the native harness. Validate explicit requests against model capability where known. Wire Pi through its existing thinking setting for models that honor it. |

### Permission defaults in config

Put the same choices in `~/.agent/config.json`. Use a top-level `access` for everyday work and optional overrides in the existing `roles` objects. A role can also set `webSearch` when its usual task needs live sources. For example, this configuration asks Codex to work inside the checkout by default and makes `agent --role reviewer 'Review this diff'` request a read-only review with live search.

```json
{
  "default": "sol",
  "access": "workspace",
  "roles": {
    "reviewer": { "model": "sol", "access": "read-only", "webSearch": true }
  }
}
```

Resolve each field independently for a fresh session. An explicit CLI flag wins, followed by the selected role, the top-level config value, and the built-in default (`access: full`, `webSearch: false`). Use `--web-search=false` to drop a configured live-search requirement for one turn. It does not impose a network restriction. Have `--explain` show the value and its source. If the chosen route cannot honor a configured requirement, report the relevant config key before dispatch.

**Approval is a property of this headless command.** Allowed actions run unattended. An action that needs additional authority is denied and the agent receives the reason. This applies equally from a terminal and a pipe. Interactive approval, individual tool names, permission rules and browser control belong to the native harness. I would also defer a universal tool-free switch until there is a concrete caller and every participating route can disable model-invoked tools, including extensions.

**Expose capability gaps before starting work.** Build on the existing JSON `--explain`. Report the resolved model, effort, directory, access, approval behavior and web-search availability, with a specific error when a requested combination is unsupported. Codex hosted live search and Claude WebSearch are candidates for a read-only reviewer. AGY needs an inventory change and retained-session qualification. Pi lacks a search tool. Never silently use cached search, enable an unrestricted shell, or switch providers to satisfy the request. Runtime loss of a previously available service should surface as such.

**Resumed and forked sessions inherit the last confirmed access level.** A caller can explicitly change access for the next turn. Save the role or global web-search default with the session. A turn-level web-search override expires after that turn. Resumes and forks use the saved defaults even if the config file has since changed. Reapply capabilities before dispatch, especially on retained AGY and app-server sessions. If the native conversation cannot make the transition, fail before sending the prompt.

**Keep one native escape hatch.** Accept one quoted `--harness-args '…'` string, split it into literal argv once and invoke the child without shell expansion. Today it is fresh-run-only for Codex exec and AGY. Extend it to Claude's child process. Keep it fresh-session-only and persist the argv for consistent continuation. Reserve session identity, prompt transport, working directory and output framing. Keep opaque arguments incompatible with explicit confinement or required web search where their interaction cannot be established. App-server settings belong to RPC and embedded Pi has no child argv. Return an actionable error on those routes. For extensive native policy, custom agents or plugins, use the native CLI, protocol or Pi API directly. [Current routing](../crates/agent-harness/src/selection.rs#L409) · [Current tokenizer](../crates/agent-harness/src/selection.rs#L612)

## Checks behind the recommendation

- Built the checkout's Rust binary and ran `--explain` against the starter config on all five routes. All five defaulted to run. Asking for medium effort failed on the starter AGY model because its ID selects low, and on Pi because the gateway rejects explicit effort. Only direct Codex and AGY accepted the raw-argument probe.
- With Codex CLI 0.175.0 on macOS, used the native sandbox to run the same file creation inside a disposable checkout and in a sibling directory. The read-only profile denied both. The workspace profile allowed only the in-checkout write. This exercised native command confinement.
- Five focused repository tests passed across the five routes. The external-route tests used their fixtures. Pi used its real tool registry and a loopback model response. Pi read a file successfully and rejected a requested write. Native help was also checked for Claude Code 2.1.340 and AGY 1.5.27. Live model-backed web research under the proposed policy remains unverified.
- The earlier Go contract documents unattended coding and retained permissions. Cached revision `ba037125f8fc0b9edf81c5d40245c9078fce58b8`, [README lines 100–118](/Users/tyler/Projects/agent-harness-token-cache/repos/55a2c5c47bea85ea959b2d80/ba037125f8fc0b9edf81c5d40245c9078fce58b8/README.md#L100). The findings above use the current Rust adapters.
