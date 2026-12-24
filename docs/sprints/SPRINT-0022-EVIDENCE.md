# Sprint 0022 · Working on Agent Harness with the Zig CLI

[Requirements](SPRINT-0022.md#architecture) · [Handoff](#copying-a-command-across-directories) · [Access](#the-same-edit-under-two-access-levels) · [Refusal](#a-real-provider-refusal) · [Routing](#provider-handoffs) · [Configuration](#offline-selection) · [Recovery](#failed-launches-and-recovery) · [Migration](#a-reversible-configuration-migration) · [Final binary](#build-and-run-correspondence) · [Review](#independent-review-and-closure)

Bob, 2026-12-21 UTC. Zig 0.17.1, Codex CLI 0.177.3, Claude Code 2.1.346. I used the actual worktree, an isolated home for each configuration, separate state roots and the same authenticated provider homes. I manually ran each demonstration. Below are excerpts of commands, files, event logs and native provider records. I shortened prompts and replaced local path prefixes with `<repo>` and `<tmp>`. Run prefixes are the first eight hex digits. Native logs, prompts and full session directories stay private.

## Independent live acceptance on the worktree binary

The first review included a hand-written checkpoint and a separate reviewer batched offline checks. I excluded those results. I could not establish that every artificial case had been repeated. For acceptance, Claude Opus 5.5 independently built and used the checkout in two full-access turns (`73c90e83` and `b782ff83`). It recorded the same [build B](#build-and-run-correspondence) digest before and after. The following observations come from that separate exercise.

- Fable planned improvements to the CLI diagnostics in a scratch copy. Its invocation without selection flags chose Sol from `callers["claude"]` to critique the plan. Sol implemented the changes in the copy and its invocation without selection flags chose Opus from `callers["codex"]` for review. The experimental changes stayed in scratch.
- In `9ed2f540` the native Codex tool reported `patch rejected: writing is blocked by read-only sandbox`. The README remained byte-identical. In `eb6d322a`, the same Sol thread resumed from another directory with workspace access and added the requested Make targets. A concurrent resume and close both returned `SessionBusy`. Plain resume `0806e60b` returned to the configured read-only policy.
- Claude plan mode left the project unchanged but wrote a plan under the provider home. The model declined to attempt the project edit. This demonstrates the selected mode, without establishing native denial of a write. A full-access fork and a restricted resume were exercised separately.
- Codex rejected an invalid per-turn schema with HTTP 400 in `c6927fa0`. The checkpoint remained open and bound with no pending run. Resume `5685f891` fixed a rounding bug on the same native thread. Cumulative usage was available but the recovered turn lacked a baseline for its own counts.

Opus recommended acceptance. It noted terse CLI errors and that provider rejection details are in stderr and events while the run record stores only the error name. It reported all 25 field sessions closed. The remaining sections describe the earlier engineering exercise.

## Copying a command across directories

The initial exercise in [the sprint record](SPRINT-0022.md#execution-record) missed a defect. I started Sol with the starter, no caller markers, no selection flags and a request to repair the handoff. Its preview had `caller=shell`, `source=default`, `model=gpt-6.2-sol`, `access_source=built-in`. Run `70c4a9c2` printed this suggestion.

```text
Resume with agent --state-dir '<tmp>/state' --resume session_6a2846d5b7be2de340c36a1ed73b2c87

$ command -v agent
/home/tyler/.local/bin/agent
$ sha256sum ~/.local/bin/agent zig/zig-out/bin/agent
f8b3c483fb82cd6fd151f182186554cc9e8e9f161d6a20047b64d4fec3c02393  /home/tyler/.local/bin/agent
1fd24a066bace83c359644d86636bd9a9548a458bd7247045cccabddaa3b0e7a  zig/zig-out/bin/agent
```

Following that suggestion would have invoked a different binary. Sol checked the pinned standard library, changed the [command formatter](../../zig/src/main.zig#L59) and built the CLI. The new command below came from a second session, in a directory with a space and an apostrophe. The JSON `run_started.resume_command` in `9b99ede4` contained the same shell command.

```sh
'<repo>/zig/zig-out/bin/agent' --state-dir '<tmp>/team'\''s runs' --resume session_2b590eddeb0a57b3efbe5d032a3472e3
```

I changed directory to an independent Git project under `<tmp>/handoff`, used the printed command and appended the turn options and prompt. The native thread reopened the original repository. Nothing was written to the alternate directory.

## The same edit under two access levels

The work was correcting [the resume contract](../zig-resume.md#contract) after roles became available. Sol first updated the contract in `d8ffa2bf`. Its example used a 16-digit suffix. The [store](../../zig/src/store.zig#L61) requires 32. I asked for the actual substitution in the same session twice.

```text
$ zig/zig-out/bin/agent --explain --provider codex --role editor
{"provider":"codex","transport":"codex_exec","model":"gpt-6.2-sol","effort":"medium","access":"workspace","caller":"shell","role":"editor","source":"providers[\"codex\"]","provider_source":"--provider","effort_source":"roles[\"editor\"].effort","access_source":"access"}
```

I then changed the global model to Fable, the Codex provider default to Astra, the `sol` pin to `gpt-6.3-astra` and the editor role to Sol with high effort and full access. A new preview selected Astra 6.3, high, full. The access-only `limited` role contained just `{"access":"read-only"}`.

| Run | Options after the printed session ID | Native turn context | Actual result |
| --- | --- | --- | --- |
| `d8ffa2bf` | Fresh `--provider codex --role editor` | gpt-6.2-sol / medium / workspace-write | Wrote the contract |
| `5774f936` | `--role limited` | gpt-6.2-sol / medium / read-only | Exit 4, file unchanged |
| `9b99ede4` | `--events --role editor --model sol-6.2 --effort medium --access workspace` | gpt-6.2-sol / medium / workspace-write | Exit 0, corrected the example |

The native `turn_context` records all belonged to thread `01a29948…25b4` and had the same checkout as `cwd`. The first attempt produced a native sandbox diagnostic. I opened the native tool result at ordinal 79 to verify the exit code and error independently of the answer.

```text
$ sed -i 's/session_0123456789abcdef/session_0123456789abcdef0123456789abcdef/' docs/zig-resume.md

{"chunk_id":"19f9f1","wall_time_seconds":0,"exit_code":4,"original_token_count":30,"output":"<repo>\nsed: couldn't open temporary file docs/sedOcdq5d: Read-only file system\n"}

$ sha256sum docs/zig-resume.md
aea9c50b82ff0ad7c2033d54598f466a6afb7a35d3b9b6a43af7bd8f61b5244a  docs/zig-resume.md
```

That digest matched the file before the attempt. I read the next tool result from the same conversation and checked the file again.

```text
sed exit code: 0
'/opt/team tools/agent' --state-dir '/srv/team state' --resume session_0123456789abcdef0123456789abcdef --access read-only 'Which findings still need a second look?'
git diff --check exit code: 0

$ sha256sum docs/zig-resume.md
a097852f88499a90beea7ad3bf8d302c4dfd626938c24e84e5d73557bdb8cea4  docs/zig-resume.md
```

### Requests stopped before a run

Before the two edits I tried the following with the same session. Its runs directory still contained only `run_d8ffa2bf838731576902328d14d43ed5`. The file still had the first digest. Errors below omit the config path.

```text
--role editor
roles["editor"].model: gpt-6.3-astra conflicts with the saved model gpt-6.2-sol
--role editor --model sol-6.2
roles["editor"].effort: high conflicts with the saved effort medium
--effort ''
--effort: (provider default) conflicts with the saved effort medium
--role forbidden
roles["forbidden"].tools.deny: Zig cannot enforce role tool filters
--provider claude
--provider: requested claude, but the session uses codex
-C <tmp>/handoff
WorkdirConflict
CODEX_HOME=<tmp>/handoff
ProviderHomeConflict
```

## A real provider refusal

`--provider codex --model opus` failed locally because the family selects Claude. A literal native ID instead uses the explicit route. I exercised that distinction against Codex in the empty Git project.

```text
$ zig/zig-out/bin/agent -C <tmp>/handoff --provider codex --model claude-opus-5-5 --access workspace 'Inspect this project for runnable build commands and record them in build-review.md. No other files.'
```

**Before.** Run `c0ae84a9` returned `UnexpectedTurn`. Its checkpoint still contained `"pending":"run_c0ae84a91a3956a68a5a26296dab55a2"`. Trying to resume returned `SessionPending` with a fully quoted close command. I used a separate local Zig build with a temporary print of the input line to see the event the parser discarded (`9103e263`). Allowing that diagnostic through in the scratch build exposed the actual terminal failure (`fe7ccbb6`).

**Repair.** Sol changed [the Codex adapter](../../zig/src/codex.zig#L167) in `163dcdf0`. The `repair` role requested Astra, low effort and workspace access. The explicit `--model sol-6.2 --effort ''` overrode both model and effort while retaining workspace. Preview and checkpoint had a null effort. The native Codex turn recorded `gpt-6.2-sol`, default high effort and `workspace-write`. A completed diagnostic item can precede the turn. Work items still require a running turn.

**After.** I repeated the exact command on the rebuilt worktree binary. Run `ee8e6185` retained these native events, in order, after thread binding.

```jsonl
{"type":"item.completed","item":{"id":"item_0","type":"error","message":"Model metadata for `claude-opus-5-5` not found. Defaulting to fallback metadata; this can degrade performance and cause issues."}}
{"type":"turn.started"}
{"type":"error","message":"The 'claude-opus-5-5' model is not supported when using Codex with a ChatGPT account."}
{"type":"turn.failed","error":{"message":"The 'claude-opus-5-5' model is not supported when using Codex with a ChatGPT account."}}
```

The CLI exited 1. The run had `"output":null`, `"diagnostic":"CodexFailed"` and `"finished_ms":1797868296831`. The checkpoint had `"pending":null,"state":"open"`. The session had exactly one run and the project still contained only `.git`. No substitute model ran. Codex reported the rejection in both terminal frames, so it appeared twice on stderr.

The two interrupted sessions closed with release `unconfirmed` because their checkpoints still had pending work. I found both native thread IDs in the Codex archive. That confirms archival only. Both sessions that reached the terminal refusal closed with `archived`.

## Provider handoffs

I asked the implementer for a separate review and then asked its reviewer to hand the guide correction back to a developer. They used one direct Zig CLI invocation per handoff. I inspected each child checkpoint, native model evidence, tool events and files myself. Neither child command supplied a model, provider, role, access level or caller override. The starter's caller settings were unchanged.

**Sol → Opus.** I read Sol's preview in `70c4a9c2` and the command it ran in `cc57b1ec`.

```text
$ zig/zig-out/bin/agent --explain
{"provider":"claude","transport":"claude","model":"claude-opus-5-5","effort":null,"access":"full","caller":"codex","source":"callers[\"codex\"]","provider_source":"catalog","effort_source":"provider","access_source":"built-in"}
$ zig/zig-out/bin/agent 'Independently review the actual Zig CLI session handoff in zig/src/main.zig and zig/README.md. …'
```

Child `e72c7f70` emitted `step_started` with `claude-opus-5-5`. Its tool wrote `nested-review.md` (SHA-256 `217887d998da82ff1d7126a2568852fbec4d8d88080a6177ca24f7ddebd28b4d`). It identified two specific problems. The printed handoff omitted the fact that restrictions expire, and a home mismatch gave only an error name.

**Opus → Sol.** I resumed that Opus session in `2174ce9b` and observed the following preview and invocation.

```text
$ zig/zig-out/bin/agent --explain
{"provider":"codex","transport":"codex_exec","model":"gpt-6.2-sol","effort":null,"access":"full","caller":"claude","source":"callers[\"claude\"]","provider_source":"catalog","effort_source":"provider","access_source":"built-in"}
$ zig/zig-out/bin/agent 'Reconcile zig/README.md with the actual CLI. …'
```

Child `5a90fc1a` ran in the worktree. Its native Codex record showed `gpt-6.2-sol`, high effort and `danger-full-access`. I compared the saved pre-edit file with the [updated guide](../../zig/README.md#retained-state). The new instructions included “Repeat `--access read-only` or `--access workspace` (Codex only) on every turn that needs it”. A recognized inherited `AGENT_CALLER` wins over other markers. A launcher outside the Zig harness can pass that marker on unchanged.

### A live pin and a real fork

A separate config contained `"callers":{"codex":"sonnet","claude":"sol"}`, `"aliases":{"sonnet":"claude-opus-5-5"}`, home access `workspace` and a role with just `effort=high` and `access=full`. I left the actual Codex thread marker available.

```text
$ zig/zig-out/bin/agent --role reviewer --explain
{"provider":"claude","transport":"claude","model":"claude-opus-5-5","effort":"high","access":"full","caller":"codex","role":"reviewer","source":"callers[\"codex\"]","provider_source":"catalog","effort_source":"roles[\"reviewer\"].effort","access_source":"roles[\"reviewer\"].access","pin_source":"aliases[\"sonnet\"]"}
```

I ran the same role with a build and review task. Run `2349aaac` saved the selected model, high effort and full access. Claude reported Opus 5.5. It built the program and wrote `review.md`, which identified a dead resume command after a missing executable. I reproduced that failure separately.

I forked the first reviewer from the alternate directory with changed defaults and pins. A request with the new editor role alone failed on its model. With `--model opus-5.5` it failed on role effort. Changing the explicit Claude home with `--access full` returned `ProviderHomeConflict`. Inheriting the new workspace default failed with `access: workspace access is available only on Codex`. No child existed for those requests.

```text
$ <repo>/zig/zig-out/bin/agent --fork session_8b2021bfafbc05fb9c549bfdf8dc4bce --role editor --model opus-5.5 --effort '' 'Branch review. …'
parent   session_8b2021bfafbc05fb9c549bfdf8dc4bce   native 7efddc53…ddf6
child    session_23d1c2ad811cfc00dc8c1c201772444d   native 929f9519…c4a9
run      ae7d6233   forked_from=session_8b2021bfafbc05fb9c549bfdf8dc4bce
```

The child's first answer, before a file read, named both findings and the parent's preference to append an explicit restriction. Its native model stayed Opus 5.5. It built in the original workspace and wrote a separate `fork-review.md`. The parent remained usable for the return handoff above. The fork reviewer also created an artificial checkpoint for extra offline checks, contrary to the no-mocks instruction. I discarded those results. All session evidence here comes from actual launches, including the pending session and the failed writes.

### Turn counts

These are the recorded uncached input, visible output and reasoning tokens. I inspected native turn contexts for Codex and streamed model fields for Claude. A null effort in the harness leaves the choice to the provider.

| Run | Task | Model | Access | Input | Output | Reasoning |
| --- | --- | --- | --- | ---: | ---: | ---: |
| `70c4a9c2` | Fix the executable path | Sol 6.2 | full | 23447 | 2019 | 1121 |
| `cc57b1ec` | Hand off the review | Sol 6.2 | full | 5910 | 903 | 169 |
| `e72c7f70` | Review the actual change | Opus 5.5 | full | 20 | 4029 | 4003 |
| `2174ce9b` | Hand off the guide change | Opus 5.5 | full | 16 | 3273 | 1077 |
| `5a90fc1a` | Update the guide | Sol 6.2 | full | 28037 | 2011 | 464 |
| `d8ffa2bf` | Update the contract | Sol 6.2 | workspace | 33133 | 1980 | 225 |
| `5774f936` | Attempt the example correction | Sol 6.2 | read-only | 656 | 142 | 0 |
| `9b99ede4` | Apply the correction | Sol 6.2 | workspace | 807 | 296 | 0 |
| `2349aaac` | Independent build and review | Opus 5.5 | full | 82 | 20623 | 15102 |
| `ae7d6233` | Fork the review | Opus 5.5 | full | 26 | 7949 | 1352 |
| `163dcdf0` | Fix provider refusal handling | Sol 6.2 | workspace | 24121 | 1182 | 48 |

## Offline selection

I used an empty environment with a disposable HOME, separate AGENT_STATE_DIR and `PATH=/no-executables`. I added caller markers only for the indicated checks. A bare prompt and one with `--provider claude` failed. The following lines are from the CLI.

```text
<home>/.agent/config.json: default: no configured default model; pass --model or run agent --create-config
<home>/.agent/config.json: providers["claude"]: missing provider default; pass --model or set this entry (--create-config creates a starter)
$ zig/zig-out/bin/agent --explain --model fable
{"provider":"claude","transport":"claude","model":"claude-fable-5-2","effort":null,"access":"full","caller":"shell","source":"--model","provider_source":"catalog","effort_source":"provider","access_source":"built-in"}
```

The home was empty and the state root absent. After setup I observed 0700 for `.agent` and 0600 for `config.json`. I edited the file and ran setup again.

```text
$ stat -c '%i %a' <home>/.agent/config.json
1517693 600
$ sha256sum <home>/.agent/config.json
462e4e9f54d30fc6602cc8ea058448299c5309d996a812a7acf12b75d03eb563
$ zig/zig-out/bin/agent --create-config
Config already exists at <home>/.agent/config.json
$ stat -c '%i %a' <home>/.agent/config.json
1517693 600
$ sha256sum <home>/.agent/config.json
462e4e9f54d30fc6602cc8ea058448299c5309d996a812a7acf12b75d03eb563
$ grep aliases <home>/.agent/config.json
  "aliases": {"fable":"claude-fable-5-1"},
```

[Publication](../../zig/src/config.zig#L128) uses a private atomic file and a non-replacing link. The observations above cover creation and preservation. They do not simulate a race.

| Inputs to `--explain` | Observed choice or diagnostic |
| --- | --- |
| `--model fable`, then `--model claude-fable` | Both `claude-fable-5-1`, pin source `aliases["fable"]` |
| `--model fable-5.2`, then `--model claude-fable-5-2` | Both 5.2, no pin. Provider source `catalog`, then `native ID` |
| `--model gpt-6.2-sol`, `o1`, `o3-mini`, `o4` separately | Codex exec, each ID unchanged |
| `--model privately-named-engine` | Ambiguous. Adding `--provider codex` retained the literal ID |
| `--provider claude` on starter | `providers["claude"]` → `claude-sonnet-5-5` |
| `CLAUDECODE=1` or `CLAUDE_CODE_SESSION_ID=active` | `claude` → `callers["claude"]` → Sol |
| Both Claude and Codex markers | `conflicting-markers` → `default` → Sol |
| Both markers plus `AGENT_CALLER=codex` | `codex` → `callers["codex"]` → Opus |
| Unrecognized caller plus `CODEX_THREAD_ID=active` | Detected Codex → Opus |
| `AGENT_CALLER=shell`, `pi` or `agy` plus a Codex marker | Explicit caller retained, global Sol |
| `--role audit` with Fable, high and read-only | All three source fields named the role |
| Same role plus `--model sol-6.2 --effort '' --access workspace` | Sol 6.2, null effort, workspace, all three sources were flags |
| `--explain` with `--resume` or a stdin prompt, setup with `--role` | `UnexpectedArgument` |
| `--explain --events --role df-sprint-plan/claude` | One JSON decision, no run events |

A starter extended with Pi compaction settings, model overrides and roles with tool restrictions still previewed both supported planners. I selected the restricted roles separately. None dispatched. A separate state directory used only for these previews and refusals did not exist after the commands.

```text
roles["no-tools"].tools.deny: Zig cannot enforce role tool filters
roles["deny"].tools.deny: Zig cannot enforce role tool filters
roles["disabled"].tools.allow: Zig cannot enforce role tool filters
roles["missing"]: no such role
--access: workspace access is available only on Codex
--effort: Claude does not support minimal effort
--effort: Claude does not support none effort
--model: route agy is unavailable in Zig; choose codex or claude
--provider: route codex-app-server is unavailable in Zig; choose codex or claude
--model: route pi is unavailable in Zig; choose codex or claude
```

### Shared file validation and migration

For each failing input the CLI included the configuration path. Here are the setting and diagnostic portions I read.

```text
roles["editor"].access: DuplicateKey at byte 50
roles["editor"]["acess"]: UnknownKey at byte 34
roles["editor"].access: Syntax at byte 44
aliases["solar"]: expected an unversioned built-in family; use a role for a custom name
aliases["fable-5.2"]: expected an unversioned built-in family; use a role for a custom name
aliases["fable"]: must pin a native claude model ID
```

That last line appeared for both a GPT ID and the shorthand `claude-opus`. After rejecting `solar`, the file still read `{"aliases":{"solar":"gpt-6.3-astra"}}`. I moved it to `roles` and previewed the result.

```json
{"provider":"codex","transport":"codex_exec","model":"gpt-6.3-astra","effort":null,"access":"full","caller":"shell","role":"solar","source":"roles[\"solar\"].model","provider_source":"native ID","effort_source":"provider","access_source":"built-in"}
```

For actual implementation I then assigned the requested Sol 6.2 to `solar`, with medium effort and workspace access. I left the provider default at Astra and the global default at Opus. `--provider codex --role solar` selected the role model. I inspected the native rollout for `37602fc3` and saw `["gpt-6.2-sol","medium","workspace-write"]`.

## Failed launches and recovery

In `02bcb7cd` I removed executables from PATH for just that invocation. The old CLI printed a resume command that immediately returned `SessionClosed`. Closing warned that prior work might still be running even though exec had failed. Sol's `37602fc3` changed [the handoff](../../zig/src/main.zig#L103) and [the release state](../../zig/src/store.zig#L213).

I repeated the launch with no provider executable on PATH in `0f976f6f`. The CLI printed paths for the session, run and events, then only the following error lines. I closed it separately.

```text
FileNotFound
ProviderLaunchFailed
Closed session_0494f7419983a9439dc822785a0eb06a (local)
```

I then hid the provider for one turn on the **already bound** documentation session. Run `6768223b` reported the launch failure and a usable command. The checkpoint stayed open with no pending turn, the same binding and the same cumulative input, output and reasoning counts (34596, 2418, 225). With PATH restored, I resumed from the other directory without a role, provider, model, effort or access flag. The new home settings still preferred Fable globally and Astra on Codex.

```text
$ '<repo>/zig/zig-out/bin/agent' --state-dir '<tmp>/team'\''s runs' --resume session_2b590eddeb0a57b3efbe5d032a3472e3 '…'
[stdout excerpt]
The earlier `sed -i` correction replaced the 16-digit example ID with `session_0123456789abcdef0123456789abcdef`. The first attempt exited `4` on a read-only filesystem. The second exited `0`.
[stderr]
Resume with '<repo>/zig/zig-out/bin/agent' --state-dir '<tmp>/team'\''s runs' --resume session_2b590eddeb0a57b3efbe5d032a3472e3
Access is chosen again each turn. For workspace access, add --access workspace before the prompt or select it through your role or configuration.
```

I opened [the changed paragraphs](../../zig/README.md#retained-state). They now explain the home-path check and the warning before refusal. Native turn four for thread `01a29948…25b4` was again Sol 6.2, medium, `workspace-write`, original repository. Run `76b2d024` used the current home access. The CLI also refused resume and close under the wrong Codex home and fork under the wrong Claude home, naming `CODEX_HOME` or `CLAUDE_CONFIG_DIR` in the remedy. Account changes inside the same provider home are outside this check.

## A reversible configuration migration

I copied the real guides and a starter with the repair role into a temporary Git project and added a custom `solar` alias beside the legal `sol` pin. Before migration, pointing the CLI at a copy of this file gave the following results. Close still worked against the same state root.

```text
$ zig/zig-out/bin/agent --explain --role solar
<home>/.agent/config.json: aliases["solar"]: expected an unversioned built-in family; use a role for a custom name
$ zig/zig-out/bin/agent --close session_27522100c5217b775be10b7d5438eef9
Closed session_27522100c5217b775be10b7d5438eef9 (archived)
```

I previewed each planner with the original starter roles and then launched it. These are the selection fields from those previews and the work I observed.

| Invocation | Preview | Provider evidence and file effect |
| --- | --- | --- |
| `--role df-sprint-plan/claude` | `roles["df-sprint-plan/claude"].model`, Claude, full | `7bfda93a` streamed `claude-fable-5-2`. Bash read the config and guides. Write created `migration.md` with the command change from `--model solar` to `--role solar`. |
| `--role df-sprint-plan/codex --model astra-6.3 --access workspace` | `--model`, Codex exec, `--access` | `a5b5a4ec` ran as `gpt-6.3-astra` in `workspace-write`. Its completed file change listed both `config.json` and `migration.md`. It separated native UUIDs from harness IDs and applied the config change. |

I compared the config against the original. The following excerpt shows every changed line.

```diff
   "roles": {
+    "solar":{"model":"gpt-6.3-astra"},
     "repair":{"model":"astra","effort":"low","access":"workspace"},
@@
-  "aliases": {"solar":"gpt-6.3-astra","sol":"gpt-6.2-sol"},
+  "aliases": {"sol":"gpt-6.2-sol"},
```

I installed the edited file with mode 0600 in a new temporary home. The two copies had the same digest. The new decisions included the following fields.

```text
$ zig/zig-out/bin/agent --explain --role solar --access workspace
{"provider":"codex","transport":"codex_exec","model":"gpt-6.3-astra","effort":null,"access":"workspace","caller":"shell","role":"solar","source":"roles[\"solar\"].model","provider_source":"native ID","effort_source":"provider","access_source":"--access"}
$ zig/zig-out/bin/agent --explain --model sol
{"provider":"codex","transport":"codex_exec","model":"gpt-6.2-sol","effort":null,"access":"full","caller":"shell","source":"--model","provider_source":"catalog","effort_source":"provider","access_source":"built-in","pin_source":"aliases[\"sol\"]"}
```

I launched `--role solar --access workspace` without a model override. Astra wrote `rollback.patch` and `rollback.md`. I read the patch and applied it to a separate copy myself. The resulting file matched the original byte for byte.

```text
$ patch -p1 < ../migration/rollback.patch
patching file config.json
$ sha256sum config.json ../migration/before.json ../migration/config.json
92c8b5b0e4ac7fb54fc6e5961fe01977aacb03d5ec5f11ed5c652353a203ee7d  config.json
92c8b5b0e4ac7fb54fc6e5961fe01977aacb03d5ec5f11ed5c652353a203ee7d  ../migration/before.json
f3c6d948d051e52ed72d5cdddfd1a88b3d0f010ff69dea2ebd3b21ae35ddde26  ../migration/config.json
```

The arbitrary alias was an incompatible migration input. I made no assumption that a particular older release could run it. The operator should keep a compatible tool for any legacy jobs.

Sol ran once by native ID with no home config and wrote `adoption.md`. I read the route table and the restricted continuation examples. I also launched `--model sol --access workspace` with the migrated pin and observed Sol correct [the event timing instructions](../zig-resume.md#resume-from-another-directory) in the repository. I checked the model IDs, workspace and native `workspace-write` in the Codex turn records.


## Build and run correspondence

I recorded the digest before launch and checked it again after the runs. Debug rebuilds on Bob did not all produce identical files. I kept their evidence separate.

- **A** — `e1956bb336971877f1188cc3f824c9cfec65fb55b12ad40f0ea5c210989343da`. This build includes the launch and refusal fixes. Opus checked its digest before and after the independent review. The no-provider runs `0f976f6f` and `6768223b` and live refusal `e4463e52` used A. Opus's separate-prefix build in its own environment produced `43195cbe…`. I did not use that copy for the live runs.
- **B** — `a341f157cd71d8cf52140da25ce78827fe172526bafeb9ed9e61f4e986158d77`. A subsequent `zig build` in the same checkout with no further Zig source edits and a repeat to a separate prefix with the same cache produced this digest in both locations. This is the worktree executable. I ran both providers again on it. I have not established what caused the different debug digests.

| Build | Run | Task | Native model | Access | Uncached input | Output | Reasoning |
| --- | --- | --- | --- | --- | ---: | ---: | ---: |
| Before A | `37602fc3` | Implement launch repair | gpt-6.2-sol | workspace | 33788 | 3193 | 1448 |
| A | `76b2d024` | Recover the documentation session | gpt-6.2-sol | workspace | 9106 | 1236 | 182 |
| A | `ab1ee915` | Review repairs and actual CLI | claude-opus-5-5 | full | 28 | 6672 | 3018 |
| A | `7bfda93a` | Prepare migration | claude-fable-5-2 | full | 8 | 2331 | 1873 |
| A | `a5b5a4ec` | Migrate team config | gpt-6.3-astra | workspace | 22959 | 1171 | 39 |
| A | `2bc1a9e8` | Generate rollback patch by migrated role | gpt-6.3-astra | workspace | 19531 | 756 | 21 |
| A | `d982c40b` | Write handoff without config | gpt-6.2-sol | workspace | 13916 | 1928 | 1345 |
| A | `d518919d` | Correct event guidance by pinned family | gpt-6.2-sol | workspace | 16906 | 948 | 74 |
| B | `60259d9d` | Write cutover instructions by family | claude-fable-5-2 | full | 6 | 2157 | 1110 |
| B | `494c5652` | Continue the rollback work without config | gpt-6.3-astra | workspace | 2648 | 1005 | 34 |

### Repeat on the worktree executable

I used an empty config home for the next two turns. With `--model fable` I observed four Read events and a Write to `cutover.md`. I opened the table and read its actions for a pending turn, a native UUID, a restricted continuation and a new job. The table explicitly noted a gap in its source material about provider refusals. The direct refusal observations below cover that gap.

I then ran the command below from the repository, outside the migration workspace. The native thread `01a29955…f1ed` retained Astra, high provider effort and `workspace-write` on both turns. I opened `rollback.md` and found the same two full hashes I had obtained by applying the patch independently.

```text
$ zig/zig-out/bin/agent --resume session_d5c5fb4a2d6aedfcc9e78359862824b4 --access workspace '…'
Resume with '<repo>/zig/zig-out/bin/agent' --state-dir '<tmp>/state' --resume session_d5c5fb4a2d6aedfcc9e78359862824b4
Access is chosen again each turn. For workspace access, add --access workspace before the prompt or select it through your role or configuration.
The patch reverses two settings:
- Removes `roles.solar`.
- Restores `aliases.solar` to `gpt-6.3-astra`.
```

I repeated the [literal model rejection](#a-real-provider-refusal) on B. In `8bc22d35` I read `thread.started`, the metadata warning, `turn.started`, `error` and `turn.failed` from the native events. The command exited 1. Here are excerpts from stderr, my stdout size check, the target directory and the checkpoint.

```text
The 'claude-opus-5-5' model is not supported when using Codex with a ChatGPT account.
CodexFailed
$ wc -c last.stdout
0 last.stdout
$ ls -A handoff
.git
$ jq -c '[.id,.pending,.state,.release]' …/session.json
["session_b1713eb7300b80f5ce2feb0e2752a09e",null,"open","none"]
```

With executables unavailable, `4dc98fcf` printed the three paths, `FileNotFound` and `ProviderLaunchFailed`, with no resume hint. With `--events`, `5e3929f8` emitted `run_started` and both diagnostics, with no `session_bound`. Both checkpoints were closed locally. The difference is intentional. Machine consumers get a prospective command at admission. The ordinary terminal hint appears when a bound session is ready.

I ran `just zig-check` after the source repairs. Both Debug and ReleaseSafe completed successfully. These are build checks only. The actions, provider records and file comparisons above are the functional evidence.

## Independent review and closure

Opus 5.5 reviewed the changes with full access. Run `ab1ee915` exercised the rebuilt CLI offline, found no forbidden constructs and identified a missing caveat in the resume guide. It requested evidence tying a real restricted turn and current checks to the build. Sol corrected the guide. I recorded the real runs above. Opus's full-access follow-up `8c680d7b` (12 uncached input, 2931 output, 251 reasoning) checked digest B, repeated the no-provider preview, read the corrected contract and confirmed that both evidence items and the caveat were resolved. Opus relied on the live records for the provider refusal. I ran that refusal directly.

I inspected the 24 session checkpoints under the three engineering demonstration roots after closing the last reviewer. All were closed. Thirteen reported `archived` and eight `local`. Three earlier checkpoints still say `unconfirmed`. Two are the interrupted Codex refusals whose native archives I found, and one is the pre-fix launch without an executable. The fixes leave historical checkpoints alone. All later repetitions of those cases closed with `archived` or `local`.
