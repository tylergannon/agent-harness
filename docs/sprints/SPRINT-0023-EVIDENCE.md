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
| A Claude session stopped by SIGTERM could still be resumed | I kept it at first. See round 2 |

**Round 2: FAIL**, by a second Sol session that had the first report. It confirmed the fixes above.

| Found | Outcome |
| --- | --- |
| The stopped Claude session again | Fixed. The sprint says such a session is not continued and the [merge notes](drafts/SPRINT-0023-MERGE-NOTES.md) drop resumable-after-signal sessions. My first reading was wrong. Every route now refuses. `--interrupt` still keeps a Claude or `codex-app-server` session, and I resumed one of each |
| `agent --bad-flag --resume ID` left out the head, although `--resume ID --bad-flag` had it | Fixed |
| Cold callers ran `agent --help 2>&1 \| head -60` before the turn | Not something the program can change. The turn itself read only stdout, and help writes nothing to stderr |

**Round 3, on the final build: FAIL on one point, with no defect in the program.** A third Sol session passed all five things to build and proofs 1 to 5. It added `codex-app-server` to the stop checks: SIGTERM, SIGINT, SIGHUP and `--interrupt` all stopped the running command.

It failed proof 6 on its literal wording, "never read stderr". Its four cold Fable callers ran `agent --help 2>&1 | head -60` before the turn. It put the cause down as the calling model's choice. Help wrote 0 bytes to stderr, each turn read only stdout, and each caller had the session ID from the first call. My own cold sessions did the same.

I have not changed the criterion or repeated the run until a caller happened to skip the redirection. The owner then accepted proof 6: how a caller asks for help is a matter for instructions or a skill, not for this program.

## The six proofs on the final build

**1. A turn works.** Two seconds in, before any answer, stdout had the three head lines. Then, for Astra 6.3:

```
session: session_62d29759ba3fe0804a57783bc42b31bc
access: full
resume: agent --state-dir <s>/state --resume session_62d29759ba3fe0804a57783bc42b31bc --access full 'PROMPT'
answer:
Created and ran `fib.py`. It printed 15 Fibonacci numbers, starting at 0, one per line.

- Last number: **377**
- Random animal: **Ocelot** (not saved to any file)
```

Fable 5.2 (`session_a3940751…`) gave 377 and "axolotl". Both exited 0 with 0 bytes on stderr. I ran both scripts: `0 1 1 2 3 5 8 13 21 34 55 89 144 233 377`.

**2. The resume line works.** The printed line, with `PROMPT` replaced by "Which animal did you pick, and what was the last number? Do not use tools.", got "Ocelot and 377." and "The animal was **axolotl**, and the last Fibonacci number was **377**."

**3. The answer is untouched.** Three paragraphs, a code block and a closing line. The bytes after `answer:` matched the saved answer: 1051 on Fable, 593 on Astra. On an earlier build an answer that itself contained an `answer:` line also matched.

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

**5. Status, lists and stop work on a live turn.** `agent sessions` listed a running turn on each route as `running`, and `agent status ID` said `running`. SIGTERM during a running `sleep`: Claude exited in 426 ms and Codex in 429 ms. Every process in either tree was gone when `agent` returned. Both sessions then showed `interrupted`, with no resume line.

**6. Claude Code can use it cold.** Seven fresh sessions were told only: use `agent` to have Codex write and run fib.py. Four used the CLI (three of six on Fable 5.2, one of one on Opus 5.6), and all four passed. A typical one:

```
command -v agent codex; agent --help 2>&1 | head -40
agent --provider codex 'Write fib.py, run it and report its output.'
```

It reported the right numbers and quoted the resume command from that output. No turn had stderr redirected and none needed a second command for the ID. Asked to count to 300 in the background and stop it, all four ran a turn, used `--interrupt`, and found the count frozen, the loop and `agent` gone, and the session `interrupted`. Two did this on `codex-app-server`, where the first cold session had caught the loop surviving.

**The other three, all Fable, never ran the CLI.** They took "agent" for Claude Code's built-in Agent tool and had a subagent call `codex` directly. Counting the build before this one, that is 5 of 13 sessions and 5 of 10 on Fable. The CLI cannot fix that, because they never look at it. Telling Claude Code what `agent` is belongs to issue 101.

`sessions`, `models` and `roles` with `--json` were byte-identical to the build from before the sprint.

## How long a stop takes

| Route | Before | After |
| --- | --- | --- |
| Codex exec | 2030 ms | 423–439 ms |
| Claude | 619–798 ms | 422–429 ms |
| agy | 199 ms | 196–198 ms |
| codex-app-server | 11 ms, but its command kept running | 9–14 ms, command gone |

Codex kills its command about 40 ms after SIGTERM and then idles for two seconds, so the wait before SIGKILL went from 2 s to 400 ms. SIGKILL alone would have orphaned Claude's command. SIGINT and SIGHUP gave the same times on both.

## Where calling `agent` took more shell than it should

- **Finding the CLI.** Every caller of the CLI began with `command -v agent` or `type -a agent`, then the first 40 to 80 lines of `agent --help`. Most came back for the rest when they had to stop a turn. Bare `agent` prints the same long help (issue 100).
- **The name.** Five of thirteen sessions took "agent" for the built-in tool (issue 101).
- **State directory.** With `AGENT_STATE_DIR` set, the resume line still carries `--state-dir`. That is correct from any shell, but callers then repeated it on every command and some put it in a variable.
- **Checking a stop.** Callers slept, ran `status`, then ran `pgrep` or `ps` to make sure. `--interrupt` on Codex exec says "Cancellation signal sent.", which does not say that the turn is over.
- **Waiting for a background turn to get going.** `status` says `running`, but not whether the model has started its command. Callers had the command write to a file with `tee` and polled it in a loop.
- **Trusting the answer.** Some callers ran `cat fib.py` or ran the script again. That is good practice rather than a fault here.

## Decisions

- A signal ends the session on every route. `--interrupt` is the way to stop a turn and keep its session, where the provider allows it.
- `status` has a fourth word, `closed`, for a session that was retired.
- `--close` prints `session:` and `status: closed` on stdout.
- A refused `--steer` or `--interrupt` keeps its own word: `idle`, `unsupported` or `uncertain`.
- `--json` anywhere on the line gives a JSON error, even after a flag that cannot be parsed.
- The resume line says `agent` when that is this binary on `PATH`, and otherwise its full path.
- An idle timeout is now `timeout`. It used to be recorded as interrupted.
- Table times and versions are quoted (`"2026-12-23T20:39:42Z"`). That is how the TOON encoder writes them.

## Not covered

- Pi was not run live. This machine has no key for its router. It shares the output code, and its stop is unverified.
- Codex and Antigravity as the caller are outside this sprint.
- The `codec` package's TOON encoder hits `unreachable` when every field of a struct is optional and two or more are set. The CLI avoids that shape. The bug is upstream.
