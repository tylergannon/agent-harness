# Sprint 0022: Choose Claude or Codex by model, role or caller in Zig

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — Run the right agent from the existing home configuration and see why it was chosen before spending tokens.
- **L1**
  - Make `--model fable` and `--role df-sprint-plan/claude` work without a provider flag.
  - Create the shared config once. Use one decision for the offline preview and actual launch.
  - Preserve saved sessions while resolving access on each turn.
  - Prove model selection through real work by Fable 5.2 and Astra 6.3.
  - [Inspect the live engineering evidence](SPRINT-0022-EVIDENCE.md), including the defects missed by the CSV exercise.
- **L2** — [Examples](#use-cases) · [Selection rules](#architecture) · [Compatibility](#compatibility-with-go-and-rust) · [Work order](#implementation-plan) · [Acceptance criteria](#definition-of-done)

## Overview

On Bob, Zig returned `ModelProviderMismatch` for Fable and `UnknownOption` for the configured Claude planner role. Go resolved both to `claude-fable-5-2`. Rust explained the same role and its access. The [observations](drafts/SPRINT-0022-INTENT.md#observations-on-bob) show where these choices came from.

A caller should be able to preview a choice, then run it by replacing `--explain` with the task. Keep the two working routes, Claude Code and Codex exec.

## Use Cases

With the starter file, the first command below prints one JSON object explaining that the role chose Claude Code, Fable 5.2 and built-in full access. It needs no prompt, login or tokens. The second command sends the work to that model.

```sh
zig/zig-out/bin/agent --explain --role df-sprint-plan/claude
zig/zig-out/bin/agent --role df-sprint-plan/claude 'Read orders.csv and write totals by region to totals.csv.'
```

| What the caller wants | Selection flags | Expected choice with the current catalog |
| --- | --- | --- |
| Pick Claude by family | `--model fable` | Claude, `claude-fable-5-2` |
| Override the Codex planner's Sol default | `--role df-sprint-plan/codex --model astra-6.3 --access workspace` | Codex exec, `gpt-6.3-astra`, workspace |
| Use Claude's provider default | `--provider claude` | Sonnet from `providers.claude` |
| Run from Codex with the starter defaults | No selection flags, caller is Codex | Opus from `callers.codex` |
| Run from a shell | No selection flags or caller markers | Sol from `default` |

## Architecture

### One fresh selection

Read `~/.agent/config.json` independently of session storage. A missing file supplies empty settings. Decode the shared shape with `agent.codec.Codec(T)` and its typed maps. Accept valid settings for the other routes in the same file. Report malformed, duplicate or unknown settings with the path and key. A selected unsupported route or tool restriction must fail before dispatch, including an empty allow list. Never silently widen access.

1. Look up a requested role even when the caller overrides its model. Choose the first supplied model from **explicit model → role model → explicit provider's configured default → caller default → global default**. If the provider-default step applies and has no value, name the missing entry. A role can supply just effort or access.
2. Prefer recognized `AGENT_CALLER` values. Otherwise detect Claude through `CLAUDECODE` or `CLAUDE_CODE_SESSION_ID` and Codex through `CODEX_THREAD_ID`. With both or neither, skip caller defaults. Only Claude and Codex have configurable caller defaults. A nested invocation should see its immediate provider as caller. Set this on the child environment without changing the parent's environment.
3. Resolve built-in families, short Claude names, explicit versions and native IDs from the [shared catalog](../../catalog/models.json) and known provider prefixes. A family pin names a same-provider native ID and applies once to the unversioned family. For example, a Fable 5.1 pin affects `fable` and `claude-fable`, while `fable-5.2` still selects 5.2. Reject an explicit provider that conflicts with a recognized shorthand. For literal native IDs, an explicit provider selects the route as in Go. Require a provider for ambiguous IDs. Never substitute a different model on provider refusal.
4. Choose effort from the explicit flag, then the role, then the provider. An explicit empty effort clears the role's choice. Resolve access from **flag → selected role → home access → full**. Keep Claude's existing effort and access checks and Codex-only workspace access.
5. Return the effective values and their sources together. `--explain` prints provider, transport, native model, effort, access, caller, requested role when present, and the sources of the selections, including any pin. Keep keys in declaration order. Describe local choices only. Skip provider startup, credential checks, session creation, prompt reads and event logging. The live path consumes the same selection and preserves answer-only stdout.

### Compatibility with Go and Rust

- **Missing defaults.** If fresh selection reaches the end without a model, stop before creating a session. Suggest `--model` or `--create-config`. If an explicit provider needs a missing default, name the missing key and stop there. An explicit model works without a config file. Resume and fork retain their saved selections.
- **Family pins.** Validate `aliases` when loading the file. Each key must be an unversioned built-in family and each value a native ID for that provider. Reject custom keys such as `solar` and identify the offending entry. Document how to move `"solar": "gpt-6.3-astra"` from `aliases` to `roles` as `"solar": {"model": "gpt-6.3-astra"}`, then use `--role solar`. Leave the user's file untouched.

### Creation and lifetime

`--create-config` publishes the existing editable starter, including provider and caller defaults, both planner roles and the shared router entries. Create a private directory (0700) when missing and publish a 0600 file using `std.Io.Dir.createFileAtomic` and `File.Atomic.link`. Report an existing destination and leave its contents alone. Keep setup and preview separate from turn and close operations.

The CLI invocation owns decoded strings and resolution data until output or dispatch finishes. Borrow them within that lifetime. The store already persists the resolved identity. Keep provenance and current access out of the session checkpoint. The library continues to take resolved options.

### Continuation

Follow the [accepted contract](../zig-resume.md#contract). Resume and Claude fork keep the saved provider, transport, native model, effort, workspace and account binding. An omitted role stays omitted. A supplied role can set this turn's access. Treat any model or effort it supplies after explicit overrides as an assertion against the saved identity. Refuse a mismatch before a new run. Never rerun fresh defaults to fill missing saved values. Keep close independent of config validity.

## Implementation Plan

1. **Fix the two failing commands.** Connect the typed config and catalog to fresh selection. Run Fable by family and planner role, then Astra by version. Inspect the actual provider and saved identity immediately.
2. **Expose that same decision.** Add caller defaults, pins, effort and access sources, the offline explanation and private setup. Compare the starter with the reference behavior and exercise both live routes.
3. **Continue existing work.** Change scratch defaults and pins. Verify plain resume, an access-only role and a conflicting request. Check that Claude fork still preserves identity.
4. **Document what worked.** Update help, the Zig guide and the README feature grid with the demonstrated behavior, migration guidance and remaining limits. Record live observations separately from build checks.

## Files Summary

| Area | Change |
| --- | --- |
| [main.zig](../../zig/src/main.zig) and CLI-local config and catalog code | Parse operations, load once, select once, explain or launch |
| [process.zig](../../zig/src/process.zig) and provider launch sites | Supply caller identity to nested commands through the child environment |
| [store.zig](../../zig/src/store.zig) and [root.zig](../../zig/src/root.zig) | Reuse the saved identity, per-turn access and existing codec exports |
| [Zig guide](../../zig/README.md) and [feature grid](../../README.md#implementations-and-features) | Explain selection and limits when shipped |

## Definition of Done

On Bob, manually drive the built Zig `agent` in a scratch Git project with isolated config and state. Keep the authenticated provider homes fixed. Inspect the evidence directly. Do not script the demonstration.

1. **Setup and preview.** With an empty home, check that a bare request and `--provider claude` each fail before dispatch while `--explain --model fable` succeeds. Create the starter, inspect permissions, edit a pin and repeat creation. Read the edit back. Try the invalid `solar` alias, then move it to a role and verify `--explain --role solar` selects Astra 6.3. Run previews with provider executables unavailable. Check the selected sources, no session files and no provider launch. Compare caller, explicit provider, role, explicit version and native ID cases. Restore the starter before the live tasks.
2. **Fable 5.2.** Give the project an `orders.csv` with East 19, West 23 and East 13. Preview the Claude planner role and run the task above. Observe the read and write. Open `totals.csv` and verify East 32 and West 23. Also launch by `--model fable` alone for an independent check.
3. **Astra 6.3.** Preview the Codex role override shown above. Run it to reconcile both files and write a report. Verify the total of 55 and inspect the actual command and output. For both providers compare the preview with the saved run, native model evidence, access and token counts. A model saying its own name is insufficient.
4. **Continuity and refusal.** Change the defaults and pin. Resume with a read-only role and check the previous answer, unchanged identity and new access. Inspect a Claude fork. Try a missing role, conflicting provider, unsupported role filter and conflicting continuation. Verify the diagnostic, no new run or provider launch and no requested file effect. Close the live sessions.
5. **Engineering work.** Use the harness for implementation and independent review in this repository. Inspect actual handoffs in both directions, a denied and a successful edit, a cross-directory continuation after a failed launch, a real provider rejection, and a configuration migration used by the running CLI. Compare resulting files and native provider records with the requested behavior.
6. **Record results.** Save redacted commands, versions, model IDs, run identifiers, files and discrepancies. Inspect `just zig-watch` and run `just zig-check` in Debug and ReleaseSafe. Only direct observation of real work establishes completion.

## Risks & Mitigations

An edited default can unexpectedly redirect a fresh task. Show the winning setting in the preview. A role can request restrictions that Zig cannot enforce. Reject the selection before launch. Keep unsupported entries usable by other implementations without advertising those routes in Zig.

## Dependencies

Bob, Zig 0.17.1, the pinned JSON codec, the embedded catalog, authenticated Claude Code and Codex exec. See the [planning record](drafts/SPRINT-0022-MERGE-NOTES.md). Defer tool filter implementation, steering, app-server, native argument forwarding and other transports.

## Open Questions

None. Both [compatibility decisions](#compatibility-with-go-and-rust) are approved.

## Execution record

The CSV runs below establish basic connectivity and routing. They missed a wrong executable in the resume hint, a stranded turn on provider refusal and an unusable resume hint after a failed launch. See [the engineering record](SPRINT-0022-EVIDENCE.md) for reproductions, corrections and observed outcomes.

### Starting point

On Bob, I built the worktree CLI at `2ac2d81` with Zig 0.17.1. With a clean home and no provider executables on PATH, `--model fable` failed with `ModelProviderMismatch`, and both `--role df-sprint-plan/claude` and `--explain --model fable` failed with `UnknownOption`. No session directory appeared.

For the demonstration I used a scratch Git project containing only `orders.csv` (East 19, West 23, East 13), a temporary HOME and a separate AGENT_STATE_DIR. I kept CLAUDE_CONFIG_DIR and CODEX_HOME pointed at the authenticated accounts for live calls. Bob had Claude Code 2.1.346 and Codex CLI 0.177.3. All model calls went through the worktree build of `zig/zig-out/bin/agent`.

### Offline setup and selection

I ran the CLI with an empty environment except HOME, AGENT_STATE_DIR, a nonexistent PATH and the caller markers under examination. A bare request named the missing default and suggested `--model` or `--create-config`. An explicit Claude request named `providers["claude"]`. `--explain --model fable` selected Claude 5.2 with no config. Neither the home nor the state directory gained any files.

`--create-config` produced a 0700 directory and a 0600 starter. I compared the settings with the [shared starter](../../crates/agent-harness/src/config.rs). After I pinned Fable to 5.1, repeat creation reported the existing file and left the pin intact. `claude-fable` showed the pin source. `fable-5.2` still selected 5.2. The CLI rejected `aliases["solar"]` without changing it. Moving it to a role made `--explain --role solar` select `gpt-6.3-astra`.

After restoring the starter I saw the shell select Sol 6.2, an explicit Claude provider select Sonnet 5.5, a Codex caller select Opus 5.5 and a lone Claude marker select Sol 6.2. Both markers together yielded `conflicting-markers` and the global default. The native Astra ID selected Codex. Preview left the state directory absent. Bob's existing home file also resolved the Claude planner role to Fable 5.2.

### Live work and evidence

I ran these selections in the scratch project. The run identifiers below are the unique first eight hex digits after `run_`. Token columns are uncached input, output and cache reads/writes for that turn. All six turns reported zero reasoning tokens.

| Run | Selection | Native model | Access | Input | Output | Cache read / write |
| --- | --- | --- | --- | ---: | ---: | ---: |
| `8d7d2a1d` | `--events --role df-sprint-plan/claude` | claude-fable-5-2 | full | 6 | 337 | 70667 / 18676 |
| `aa19a411` | `--model fable` | claude-fable-5-2 | full | 4 | 76 | 43531 / 15028 |
| `32873585` | `--role df-sprint-plan/codex --model astra-6.3 --access workspace` | gpt-6.3-astra | workspace | 13927 | 363 | 26995 / 0 |
| `b3f01fa1` | `--resume <Astra> --role reader` | gpt-6.3-astra | read-only | 1894 | 28 | 13892 / 0 |
| `5c140b3d` | `--fork <Claude planner>` | claude-fable-5-2 | full | 2 | 32 | 30601 / 502 |
| `e2728742` | `--resume <Astra>` | gpt-6.3-astra | full | 201 | 5 | 15783 / 0 |

I compared previews with saved selections, access and usage. Claude's message starts identified Fable 5.2. I watched Read open the three orders and Write create `totals.csv`, then opened it and read East 32 and West 23. A separate Fable invocation read the orders and returned 55. Astra's first command read both CSVs. Its second ran `awk` on the two files and wrote and printed `report.txt`. I read the file and saw matching values of 32, 23 and 55. The actual `printenv AGENT_CALLER` tool results were `claude` and `codex` respectively. Codex also printed repeated skill icon warnings on stderr.

### Changed defaults and refusals

I changed the global default to Sonnet, pinned Astra to Sol 6.2 and Fable to 5.1, and set home access to full. The reader role supplied only read-only access. The same native Codex thread's three `turn_context` records showed Astra 6.3 with `workspace-write`, `read-only` and `danger-full-access` in order. The reader recalled the report name, both amounts and 55 without tools. Plain resume returned the difference, 9. The Claude fork had a new native ID and the original session as its parent. It recalled the filename, amounts and difference without tools.

Before those continuations I requested a file write with a missing role plus explicit model, a Codex/Fable conflict, a selected empty tool allow list, a Pi model, mismatched continuation model and effort, and a fork with a now-conflicting pin. Each failed with the relevant setting. The three original sessions each still contained exactly one run. No fourth session or requested file appeared.

I closed all four proof sessions with `--close`. Codex confirmed native archival. All three Claude sessions closed locally, including one with an invalid alias in the scratch config.

### Implementation and review

Sol 6.2 implemented the CLI with workspace writes. The invocation owns the decoded config and catalog, and the providers borrow a child environment for the turn. Access and selection sources stay out of the checkpoint. See the [source comparisons and lifetime example](drafts/SPRINT-0022-INTENT.md#semantic-index). Opus 5.5 built and inspected the application with full access.

I reproduced two faults and checked the corrections on the rebuilt executable. Empty provider or caller entries now fail with their key, even with an explicit model. An empty HOME had let setup create a project-local file. It now returns `MissingHome` and leaves the directory empty. Opus also found that Zig accepted uppercase `LOCALHOST` in an HTTP router URL. It now requires the same exact loopback names as the shared config. The guide explains the scope of local preview and how a non-harness launcher can inherit a caller marker.

### Initial CSV repeat

I repeated setup, both previews and both live planner tasks in another empty Git project with the same three orders on build SHA-256 `1fd24a066bace83c359644d86636bd9a9548a458bd7247045cccabddaa3b0e7a`. Fable 5.2 run `7c1586b8` used full access, read the orders and wrote East 32 and West 23. It printed 55. Its turn reported 6 uncached input and 185 output tokens. Astra 6.3 run `575c105c` used workspace access and reported 14996 uncached input and 393 output tokens. I inspected its awk command and the resulting report. Both columns showed 32, 23 and a grand total of 55. The report ended with “Files agree.”

I confirmed `gpt-6.3-astra` and `workspace-write` in the new native Codex turn record and closed both repeat sessions. Opus 5.5 verified the same binary digest, rechecked the corrected cases and both previews, and reviewed the recorded live evidence against the definition of done. It found no outstanding blockers or forbidden constructs. Opus performed the offline checks. I performed the live demonstrations.

### Engineering work and final review

Sol corrected the executable path in the handoff, handling of pre-turn Codex diagnostics and the launch failure checkpoint. Opus reviewed the changes with full access. I inspected the [actual edits and access refusals](SPRINT-0022-EVIDENCE.md#the-same-edit-under-two-access-levels), [nested calls and fork](SPRINT-0022-EVIDENCE.md#provider-handoffs), [migration and rollback](SPRINT-0022-EVIDENCE.md#a-reversible-configuration-migration) and [runs on the final worktree build](SPRINT-0022-EVIDENCE.md#build-and-run-correspondence). Opus checked that build and the additional evidence in `8c680d7b`. See [closure and limitations](SPRINT-0022-EVIDENCE.md#independent-review-and-closure).

### Build checks

After the engineering repairs the incremental `just zig-watch` build succeeded, as did `just zig-check` in Debug and ReleaseSafe. The functional evidence comes from the live work above.
