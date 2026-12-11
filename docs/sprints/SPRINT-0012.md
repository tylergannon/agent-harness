# Sprint 0012: Native permissions for the agent CLI

A plain `agent 'Fix the failing test'` starts ordinary unattended coding with the selected harness’s configured tools. The prompt describes the job. The caller chooses where the agent may write.

## Pyramid index

- **L0** Pass the caller’s settings to the selected harness.
- **L1** Choose filesystem access once, optionally narrow tools in a role, and report an unsupported request before starting.
- **L2** [Caller settings](#caller-settings) gives the interface. [Implementation](#implementation) names the edits. [Done](#done) gives the checks.

## Caller settings

`--access full|workspace|read-only` replaces `--mode` and the provider-specific permission switches. `full` permits ordinary coding with the account’s authority. `workspace` confines writes to the workdir and native scratch space. `read-only` prevents edits to user files. Choose access from the flag, then the role, then the config default, then built-in `full`.

In `~/.agent/config.json`, a role can inherit the model:

```json
{
  "access": "workspace",
  "roles": {
    "reviewer": { "access": "read-only" },
    "reader": { "model": "sonnet", "access": "full", "tools": { "allow": ["Read", "Grep"] } }
  }
}
```

`agent --role reviewer 'Review my changes'` uses whatever the harness offers under read-only access. If that includes a shell, the agent can run Git itself. If it lacks a shell, the agent works with the remaining tools. Search follows the same rule.

## Implementation

1. Extend the existing flag parser, config decoder and selector. Keep model, effort and workdir selection. Remove the injected planning instruction. Show resolved access, its source and any role filter in the existing `--explain`.
2. Map access in the existing adapters. Both Codex routes have native sandbox settings for all three levels. Embedded Pi can use its existing read-only tools. Use Claude and Antigravity’s own permission controls where they enforce the requested access. Remove blanket tool overrides that interfere with the configured inventory. If the route cannot honor the request, name the route and setting before dispatch. That error completes the handling of that combination.
3. A role may specify one of `tools.allow` or `tools.deny`, using exact native names. Intersect or subtract from the tools already available. Implement both lists against Pi’s active registry. Use native selectors on external routes where supported. The same unsupported-setting rule applies here. Apply access and the filter when the native session starts. On resume and fork, an explicit `--access` applies natively to that invocation only and is never saved. Without it, send no permission or tool overrides, load no default, and let the provider keep its own session state.
4. Keep one quoted `--harness-args` escape hatch for full-access Codex exec, Claude and Antigravity. Reuse the literal argument parser. Reject native arguments that override a selected filter or session-owned setting. App-server and Pi have no child argument list. Update CLI help and the README example.

Developers may try a live provider by hand to clarify a native setting. Keep those experiments local and optional.

## Done

- Use existing offline fixtures to check the arguments or request fields our adapters produce. For example, selecting read-only for Codex exec should produce `--sandbox read-only`. Keep live-provider behavior checks out of the permanent suite and CI.
- In existing tests, exercise flag/role/config precedence, a native tool filter, explicit `--access` on resume and fork followed by a plain continuation that sends no override, no saved access field, and an unsupported request rejected before dispatch.
- Run the repository’s formatting, Clippy and locked tests. The sprint ends with working settings and a clear answer for unsupported combinations.

[Original design conversation](codex://threads/01a260b7-ed4f-7222-ac6d-84b32b067583) · [Scope correction](codex://threads/01a26156-e00c-7a72-8ab9-ef593b0fcd2c)
