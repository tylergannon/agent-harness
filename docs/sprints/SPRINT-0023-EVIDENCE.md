# Sprint 0023 · One document on stdout

[Requirements](SPRINT-0023.md) · [Validation](#validation-by-sol-62) · [Six proofs](#the-six-proofs-on-the-final-build) · [Stop times](#how-long-a-stop-takes) · [Extra shell](#where-calling-agent-took-more-shell-than-it-should) · [Decisions](#decisions) · [Limits](#not-covered)

Bob, 2026-12-23. Zig 0.17.1, Claude Code 2.1.346, Codex CLI 0.177.3 (its shared daemon is 0.179.0), agy 1.5.30. Every turn below used a real model. `agent` was the built Zig binary, first on `PATH`, with its own state directory. Local path prefixes are shortened to `<s>`.

## Validation by Sol 6.2

Opus 5.6 wrote the code. GPT-6.2 Sol did not see it being written. It got the sprint, the binary, its own directory and an open instruction to use the program on real tasks and decide. It ran through the Zig CLI itself.

**Round 1: FAIL.** What it and a cold Claude Code session found, and what changed:

| Found | Outcome |
| --- | --- |
| A Codex command-line failure printed only `For more information, try '--help'.` | Fixed. A line that starts with `error:` is kept over the advice after it |
| `--resume ID --model OTHER` left out the session's head | Fixed, also for a bad flag after `--resume ID` |
| Three cold Claude Code sessions ran `agent … 2>&1 \| tail -40` | The rule sat below the part of `--help` that callers read. It is now at the top. The four cold callers since then left both off the turn |
| `status` once showed a failed run without its error | It had read the session 3 ms after another turn began. `status` now reads again when a turn starts or ends meanwhile. 159 reads in a row during a live turn all said `running`, and the next said `idle` with the new answer |
| `--interrupt` on `codex-app-server` said "interrupted gracefully" and Codex's shell loop kept counting, 13 to 19 (cold session) | Fixed. Every interrupted turn now stops that thread's commands before it reports success |
| A stopped Claude session can still be resumed | Kept. The [merge notes](drafts/SPRINT-0023-MERGE-NOTES.md) say to leave a session as a cancel leaves it today, and the build from before the sprint resumes it too |

ROUND2

## The six proofs on the final build

**1. A turn works.** Two seconds in, before any answer, stdout had the three head lines. Then, for Astra 6.3:

```
session: session_66ea75cdd11ee6d32359c084a802aaf9
access: full
resume: agent --state-dir <s>/state --resume session_66ea75cdd11ee6d32359c084a802aaf9 --access full 'PROMPT'
answer:
Created and ran `fib.py` successfully, starting with 0 and 1.

- Last Fibonacci number: **377**
- Random animal: **Ocelot** (not saved to any file)
```

Fable 5.2 (`session_53a90295…`) gave 377 and "axolotl". Both exited 0 with 0 bytes on stderr. I ran both scripts: `0 1 1 2 3 5 8 13 21 34 55 89 144 233 377`.

**2. The resume line works.** The printed line, with `PROMPT` replaced by "Which animal did you pick, and what was the last number? Do not use tools.", got "Ocelot and 377." and "The animal was **axolotl**, and the last Fibonacci number was **377**."

**3. The answer is untouched.** Three paragraphs, a code block and a closing line. The bytes after `answer:` matched the saved answer: 1144 on Fable, 460 on Astra. On an earlier build an answer that itself contained an `answer:` line also matched.

**4. Failures are readable.** All on stdout, 0 bytes on stderr.

| Command | Printed | Exit |
| --- | --- | --- |
| `agent --model nosuch hi` | `error: Unknown model 'nosuch'. Run agent models.` `status: not_found` | 1 |
| the same with `--json` | `{"error":"Unknown model 'nosuch'. Run agent models.","status":"not_found"}` | 1 |
| `agent --bogus hi` | `Unknown option '--bogus'. …` `status: usage` | 2 |
| `--provider codex --model gpt-nope-9` | head, then `The 'gpt-nope-9' model is not supported when using Codex with a ChatGPT account.` `status: failed` | 1 |
| `--provider claude --model claude-nope-9` | head, then `There's an issue with the selected model (claude-nope-9). …` `status: failed` | 1 |
| second turn on a busy session, plain and `--json` | head, then `Another process is using this session. …` `status: busy` | 1 |
| `agent inspect ID` | `agent inspect is now agent status. Run agent status ID. …` `status: usage` | 2 |

**5. Status, lists and stop work on a live turn.** `agent status ID` said `running` and `agent sessions` listed `running` on both providers. SIGTERM during a running `sleep`: Claude exited in 427 ms and Codex in 439 ms. Every process in either tree was gone when `agent` returned. Both sessions then listed as `interrupted`.

**6. Claude Code can use it cold.** Fable 5.2, session `748c6545…`, told only: use `agent` to have Codex write and run fib.py. It read the help and ran one command:

```
agent --provider codex 'Write fib.py, run it and report its output.'
```

It reported the right numbers and quoted the resume command from that output. The turn had no stderr redirection and no second command for the ID. Asked to count to 300 in the background and stop it, it ran a turn, saw `running`, used `--interrupt`, and found the loop and `agent` gone and the session `interrupted`.

Of six cold sessions on this help text (Fable, Opus 5.6, Sonnet 5.6), four used the CLI this way. The other two, both Fable, took "agent" for Claude Code's built-in Agent tool and had a subagent run `codex` directly. The help cannot fix that, because they never read it. Telling Claude Code what `agent` is belongs to issue 101.

`sessions`, `models` and `roles` with `--json` were byte-identical to the build from before the sprint.

## How long a stop takes

| Route | Before | After |
| --- | --- | --- |
| Codex exec | 2030 ms | 423–439 ms |
| Claude | 619–798 ms | 422–429 ms |
| agy | 199 ms | 198 ms |
| codex-app-server | 11 ms, but its command kept running | 12 ms, command gone |

Codex kills its command about 40 ms after SIGTERM and then idles for two seconds, so the wait before SIGKILL went from 2 s to 400 ms. SIGKILL alone would have orphaned Claude's command. SIGINT and SIGHUP gave the same times on both.

## Where calling `agent` took more shell than it should

- **Finding the CLI.** Every caller of the CLI began with `which agent` or `type -a agent`, then `agent --help | head -50` or more. Bare `agent` prints the same long help (issue 100).
- **The name.** Two of six callers took "agent" for the built-in tool (issue 101).
- **State directory.** With `AGENT_STATE_DIR` set, the resume line still carries `--state-dir`. That is correct from any shell, but callers then repeated it on every command and one put it in a variable.
- **Checking a stop.** Callers slept, ran `status`, then ran `pgrep` or `ps` to make sure. `--interrupt` on Codex exec says "Cancellation signal sent.", which does not say that the turn is over.
- **Waiting for a background turn to get going.** `status` says `running`, but not whether the model has started its command. Callers polled a file or `pgrep` in a loop.
- **Trusting the answer.** Two of four callers ran `cat fib.py` or ran the script again. That is good practice rather than a fault here.

## Decisions

- `status` has a fourth word, `closed`, for a session that was retired.
- `--close` prints `session:` and `status: closed` on stdout.
- A refused `--steer` or `--interrupt` keeps its own word: `idle`, `unsupported` or `uncertain`.
- `--json` anywhere on the line gives a JSON error, even after a flag that cannot be parsed. A mistake before `--resume ID` prints no head, because the rest of the line was not read.
- The resume line says `agent` when that is this binary on `PATH`, and otherwise its full path.
- An idle timeout is now `timeout`. It used to be recorded as interrupted.
- Table times and versions are quoted (`"2026-12-23T20:39:42Z"`). That is how the TOON encoder writes them.

## Not covered

- Pi was not run live. This machine has no key for its router. It shares the output code, and its stop is unverified.
- Codex and Antigravity as the caller are outside this sprint.
- The `codec` package's TOON encoder hits `unreachable` when every field of a struct is optional and two or more are set. The CLI avoids that shape. The bug is upstream.
