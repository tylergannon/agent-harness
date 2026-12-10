# Agent CLI design · Permissions and tool defaults

A plain `agent 'PROMPT'` starts unattended coding in the current directory using the configured model. Describe the deliverable in the prompt. Choose filesystem authority with `--access`. Request live web search with `--web-search`. A plan can be a file and a review can consult the web. Omit a public `--mode` switch. This is the proposed public interface for [issue #6](https://github.com/tylergannon/agent-harness/issues/6).

## Configure once

Set `access` and `webSearch` in `~/.agent/config.json` for personal defaults or in a role for recurring work. A role may specify permissions alone. Omitting its model lets the normal model or provider selection apply.

```json
{
  "default": "sol",
  "access": "workspace",
  "roles": {
    "reviewer": { "access": "read-only", "webSearch": true }
  }
}
```

```sh
agent 'Fix the failing test and run it.'
agent 'Write the sprint plan to plans/next.md.'
agent --role reviewer 'Review this diff against upstream documentation and cite sources.'
agent --role reviewer --web-search=false 'Review this diff using the checkout.'
```

This is a personal configuration for a route that qualifies for workspace access. The generated starter config should leave both policy fields unset. With this example the first two commands run with workspace access. The last two use read-only access. Each setting resolves independently on a fresh session, by taking the first specified value from the command line, selected role, user config, then built-in defaults. An explicit false counts as a value. The built-ins are `access: full` and `webSearch: false`. A CLI flag can explicitly widen or narrow a configured default. Managed provider and OS restrictions still apply. With a model-free role, `--provider claude --role reviewer` uses the configured Claude model and the same review policy. A role that explicitly names an incompatible model produces a selection error unless the caller also overrides the model. Report invalid settings with their source.

## What the gateway promises

| Setting | Observable behavior |
|---|---|
| `--access full` | Coding tools run with the account's ordinary filesystem authority. Writes can extend beyond `--workdir`. |
| `--access workspace` | Allow normal source edits and local test commands. The write root is the resolved `--workdir` (default current directory), including outside Git. Protect sibling directories and paths reached through symlinks. Identify any writable runtime scratch space separately. The portable workflow is edit, build and test with local dependencies and writable caches inside the allowed roots. The caller owns the commit. Expose whether the route permits staging, commits, network and dependency installation in `--explain`, using unknown when undetermined. Never widen the write root to make a commit or install succeed. |
| `--access read-only` | The agent can inspect accessible files. In a Git checkout it can obtain the working-tree diff, status and recent history. Enforce read-only across file tools, command execution and enabled extensions. The harness can keep private conversation records. A dedicated reader can provide Git inspection without exposing a general shell. |
| `--web-search[=true\|false]` | True requires an available live-search tool that can return source URLs. The prompt determines whether to use it. False removes the requirement. Under read-only access, false means local inspection with remote research tools disabled. Under full or workspace access, native tools may still reach the network. |

`--model`, `--effort low|medium|high` and `--workdir` keep their ordinary meanings. Effort is relative to the chosen model. Allowed actions run without approval prompts. Deny actions that would require escalation. Validate the resolved settings on the selected route before sending the user's prompt. Unsupported means an actionable error naming the setting, its source and the route. Use the existing JSON `--explain` to show the resolved values, source (for example `roles.reviewer.access`), route and known limits without dispatching a turn. On a failed request, identify any field the caller can change without silently switching providers. A route without a supported combination must fail with the same reason in explain and execution. For example, a reviewer requiring search on Pi should learn that the embedded tool inventory lacks live search. Runner capability and current external service availability are separate facts.

## Continue a session

A fresh session saves its resolved access and search settings, including CLI overrides. Resume and fork inherit both last-confirmed values. Flags on resume change the retained settings. Flags on fork affect only the new branch. An edit to the config file affects future fresh sessions. This gives both settings the same lifetime.

With the config above, start a reviewer, then run `agent --resume ID --web-search=false 'Check the local diff'`. A subsequent `agent --resume ID 'Summarize'` stays local and read-only. Pass `--web-search` to turn the requirement back on. Show both effective settings in session diagnostics on stderr and keep stdout for the answer.

Validate and apply changes before dispatch. A rejected combination leaves the saved values intact. A failure after possible dispatch must retain the pending policy with the run until its state is known. A retry must establish the effective policy before sending another prompt.

## Native options

Accept one quoted `--harness-args '…'` string on a fresh native CLI session. Require resolved `access: full` and `webSearch: false`, whether those values came from config, role, flags or a retained session. Tokenize literal argv once without shell expansion. Reserve native options that replace session identity, prompt transport, workdir or output framing. If the adapter cannot preserve those invariants, direct the caller to the native interface. Sessions with retained native arguments cannot later request an incompatible policy. Reuse accepted argv on continuation. Codex exec, Claude and AGY have child argv; app-server and embedded Pi use RPC and in-process settings. Use the underlying harness directly for advanced native policy, plugins and protocol configuration. Remove the seven provider-specific permission flags from the public parser.

The [discovery report](issue-6-agent-cli.md) distinguishes native capabilities, gateway behavior, and tests run so far. Require behavior checks for each advertised access/search combination on fresh and retained sessions. An unavailable live-search backend or a native profile that weakens confinement cannot satisfy the requested combination.

## Design circle · December 10, 2026

Codex drafted the proposal. Claude Fable 5.2 at max effort and AGY Gemini 4 Neon at XHigh independently reviewed it in the project worktree. Each then received both reviews, the Codex position and a proposed resolution in its original session. Both returned a decision. The table records agreement and the remaining differences. [Claude model](https://www.anthropic.com/claude/fable) · [AGY model](https://antigravity.google/docs/models/)

| Question | Decision |
|---|---|
| Can a role travel between providers? | All three supported model-optional roles. AGY also favored overriding a pinned role model when a provider is specified. Keep an incompatible explicit pin visible as a selection error. The portable role simply omits its model. |
| What survives resume? | Both reviewers challenged the draft's one-turn search override. Adopt one inheritance rule for access and search. A fork keeps its own subsequent changes. |
| What should a review be able to do? | All three supported Git diff, status and log as the minimum for read-only review in a checkout. Claude, AGY and Pi need a verified way to supply those results under their restricted toolsets. |
| Is workspace portable today? | Keep the setting and qualify each route. AGY opposed recommending it as a global starter default before broad support. Claude wanted commits, network and installation universally denied. Keep the starter neutral and make the filesystem promise uniform. Disclose these ancillary capabilities per route. A machine-wide network policy would be a separate feature. |
| Can search be a global default? | Keep the owner's config-first design. Both reviewers identified the consequence: setting global search to true excludes routes without live search, including embedded Pi today. AGY preferred limiting the setting to roles and flags. The starter leaves it unset. |
| Does false disable dedicated search everywhere? | AGY favored a uniform off switch. Claude and Codex favored retaining the approved capability-request meaning in coding sessions. Keep false as “live search optional” for coding, and local-only for read-only review. Show required and available separately in `--explain`. |
| Where do raw arguments fit? | All three supported a single literal escape hatch limited to full access with no required search. Settings from roles and config carry the same weight as CLI flags during this check. |

**What we checked.** In disposable ordinary and linked Git worktrees, the installed Codex 0.175.0 read-only sandbox returned diff, status and log. Its workspace sandbox created a draft in both and denied Git staging at the index lock in both. A dependency-free Rust crate compiled and passed a real offline Cargo test under the workspace sandbox with its Cargo cache and target directory inside the checkout. These checks cover the native sandbox on macOS. They do not qualify other adapters, hosted search, or session transitions under the proposed CLI.

**Review records.** Claude's Gimbal run IDs were `01M9GDZWW0CS3Q9S1CKQPWTC43` and `01M9GEF5KJ4Z7J7BA619HW61GS`. AGY's agent run IDs were `run_c5e0f12b965efc675c19e2d01b3d99c9` and `run_1624d845dd9d9ad7d7b639c27f15899e`.
