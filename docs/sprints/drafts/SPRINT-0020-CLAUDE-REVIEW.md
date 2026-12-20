# Sprint 0020 review (Claude)

Reviewed 2026-12-20 against [SPRINT-0020](../SPRINT-0020.md), the working tree on `codex/zig-session-sprint-0020` and untracked `zig/src/store.zig`.

> **Implementation follow-up.** The [live reviewer fork and concurrent parent resume](../SPRINT-0020.md#implementation-review-through-the-project) reproduced the finding and verified its fix. The original review follows.

## What I built and ran

- `cd zig && zig build` with Zig 0.17.1. Clean build. Binary SHA-256 `567a7af761f966d2b46ba83f788437caa62945409023097aa715f19496a9c201`, from sources last modified 17:37 CST (`main.zig`, `store.zig`, `process.zig`).
- The sources changed while I was reviewing (launch-failure settlement, close-retry disposition). Everything below was rerun on the rebuilt binary.
- I drove the binary by hand in a private scratch root (`/tmp/s20rev.*`) with an isolated `HOME`, private state dirs and stand-in `codex` / `claude` scripts on `PATH` that emit the native JSONL frames and log their argv. **No real model was called. This is defect hunting, not the live proof.** The stand-ins cannot confirm real provider behavior.

## Finding

### P2 — A fork holds the parent's lock for the child's whole turn

The sprint asks for the parent to be checked under its lock and left independently resumable. `main.zig` keeps the parent `Owner` open until `run` returns, so the parent is busy until the child's first turn settles.

```sh
P=<harness ID of a settled Claude session>
agent --state-dir "$ST" --fork "$P" 'long branch task' &     # stand-in sleeps 3s mid-turn
sleep 1
agent --state-dir "$ST" --resume "$P" 'parent during fork'   # 1
agent --state-dir "$ST" --fork "$P" 'second branch'          # 2
```

- **Expected.** Once the child has its own session and binding, the parent accepts a resume or another fork.
- **Observed.** 1 and 2 both return `SessionBusy`, exit 1, for the full duration of the child's turn. After the child settles the parent resumes normally.
- **Where.** [main.zig](../../../zig/src/main.zig) `defer if (source) |owner| owner.deinit();` covers the whole turn. The child already owns a separate lock from `Owner.create`.
- **Note.** No data is harmed and the refusal dispatches nothing. If holding the parent through the child's turn is intended, the README should say so. Otherwise release the parent after the child is bound.

## Checked and found working

Each item was observed on the rebuilt binary, with the stand-in argv log and the state files inspected.

- **Create and resume.** Same native ID, distinct run IDs, original workspace when resuming from another directory. `-C`, `--sandbox` and `approval_policy=never` precede Codex `resume` on every turn.
- **Access per turn.** Config `read-only` with no flag sent `read-only`. `--access workspace` sent `workspace-write`. Plain resume with no config sent `danger-full-access`. `session.json` holds no access.
- **Refusals before dispatch.** Workspace, model, provider and effort conflicts, Codex fork, native UUID, run ID, mixed `--resume` with `--close`, Claude `workspace` (flag and config), Claude `--effort minimal`, missing schema, missing saved workspace and provider home drift. None created a run directory or reached the provider.
- **Binding.** A different native ID on resume fails with `UnexpectedThread` and leaves the saved binding intact.
- **Ownership.** A second resume and a close both got `SessionBusy` during a live turn. A different session completed meanwhile.
- **Interruption.** SIGINT mid-turn left `pending` set. Resume and fork were refused with the run path and close command. No further provider invocation, one marker line.
- **Launch failure.** With no provider binary, a resumed session clears pending and stays resumable. A fresh or forked session closes unbound. `run.json` records `ProviderLaunchFailed`.
- **Close.** Clean Codex close archives once and repeats `archived` without another call. Claude closes `local`. Pending or unbound sessions close `unconfirmed` with the warning on repeat. A failed archive leaves `closing`, refuses prompts with `SessionClosing` and a retry completes as `archived`.
- **Output.** `--events` stderr was valid JSONL including refusals and close. No native UUID appeared on stderr. The answer was saved in `run.json` before stdout delivery.
- **Storage.** Directories 0700, files 0600. A state path containing a quote round-trips through the printed resume command. `AGENT_STATE_DIR` and relative roots resolve to absolute paths.

## Observation, not a defect

[Live results](../SPRINT-0020.md#live-results) records binary SHA `276da21e…` for the busy and interruption proof. The current tree builds `567a7af7…`. The launch-failure path in `process.zig` and `Attempt.fail`, and the close-retry disposition in `Owner.retire`, are newer than that recorded binary.
