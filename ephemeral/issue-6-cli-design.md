# Agent CLI design · Filesystem access and profile tools

A plain `agent 'PROMPT'` starts unattended coding in the current directory with the selected harness’s configured tools. If the harness has search, a browser or project integrations configured, the agent can use them. Ask for research in the prompt. Filesystem access and tool selection are independent choices. [Issue #6](https://github.com/tylergannon/agent-harness/issues/6)

## Configure once

Use the existing `roles` in `~/.agent/config.json` as profiles. A role can omit its model and inherit normal selection. The starter config can omit both access and tool settings.

```json
{
  "default": "sol",
  "access": "workspace",
  "roles": {
    "reviewer": { "access": "read-only" },
    "reader": { "model": "sonnet", "access": "full", "tools": { "allow": ["Read", "Glob", "Grep"] } },
    "no-bash": { "model": "sonnet", "access": "full", "tools": { "deny": ["Bash"] } }
  }
}
```

`agent --role reviewer 'Review this diff against the current upstream docs'` asks the selected harness to use its available tools while respecting read-only filesystem access. It can consult a configured research tool. A harness without one can still start the review. The two Sonnet profiles illustrate filtering by Claude’s native tool names.

### Profile tool selection

| Role setting | Tools offered to the model |
|---|---|
| Omit `tools` | The selected harness’s configured inventory for this session and filesystem access. |
| `"tools": {"allow": ["Read", "Grep"]}` | Only the named tools already available in that inventory. An empty allowlist selects no optional model tools. |
| `"tools": {"deny": ["Bash"]}` | The configured inventory minus the named tools. An empty denylist makes no changes. |

Supply exactly one list when using `tools`. Entries are literal native tool names, including qualified names for integrations where supported. Match the harness’s spelling. Unmatched names do nothing; the filter cannot enable an uninstalled or disabled tool. If an adapter cannot apply an explicit filter, report the role, route and limitation before dispatch. Plain unfiltered runs require no inventory enumeration. Show the requested filter in `--explain` and effective names when the adapter knows them.

The lists select model-facing tools. Removing Bash, for example, removes that tool from the menu; another integration may have its own way to run a command. This is a workflow preference. Provider approvals, filesystem restrictions and service-side permissions retain their own meaning.

### Filesystem access

Resolve `access` from explicit flag, role, top-level config, then built-in `full`. A conflicting pinned model produces a selection error unless the caller overrides it. Managed provider and OS restrictions apply throughout.

| Setting | Observable behavior |
|---|---|
| `--access full` | Ordinary coding may write beyond `--workdir` with the current account’s authority. |
| `--access workspace` | Source edits, builds and local tests can write inside the resolved working directory and documented scratch space. Report known staging, commit, network and installation limits. |
| `--access read-only` | The agent can inspect files, including Git status, diff and recent history in a checkout, while user files stay read-only. Search and other remote tools follow the harness configuration. An explicit tool filter can narrow what a task can do. |

Use the harness’s native filesystem mode where qualified. Keep configured tools that work under that mode; report a route that cannot honor an explicitly requested access level. The gateway need not provide a separate sandbox or classify every tool’s external effects. Preserve unattended operation, ordinary `--model`, `--effort low|medium|high` and `--workdir` selection. Show effective settings and sources in JSON `--explain`. Ordinary stdout carries the answer and stderr carries session diagnostics.

## Continue a session

Save the resolved access and the selected role’s **filter**, including the choice to inherit. Resume or fork applies that same selection to the native inventory available on the retained route. A later role edit affects fresh sessions. An explicit access override can change the last confirmed access; fork overrides affect only the child. Reuse the existing confirmation and pending-turn behavior on rejection or uncertainty.

## Native options

Keep one quoted `--harness-args '…'` argument on fresh Codex exec, Claude and AGY sessions. Split literal argv once without shell expansion, preserve the full-access requirement and reserve options that replace the session identity, prompt transport, workdir or output framing. Reapply accepted arguments on continuation. Report a conflict if native arguments would replace a profile filter. Direct extensive provider-specific configuration to the native harness. Retire `--mode` and the seven provider permission switches.

See the [implementation sprint](../docs/sprints/SPRINT-0010.md) for route targets and checks.

## Historical design circle · December 10, 2026

This records the earlier review. The owner subsequently chose native tool defaults and optional role filters. The current contract above supersedes the circle’s search-specific decisions.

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
