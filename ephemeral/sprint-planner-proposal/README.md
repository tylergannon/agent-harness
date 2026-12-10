# A sprint planner written in ordinary Rust

Start with [the proposed command body](sprint_plan.rs#L12). It replaces the planning skill. A calling agent writes the intent from its conversation to a file and invokes:

```sh
agent sprint-plan --project . --intent-file proposed-work.md
```

The first external work is a parallel live probe of the resolved model routes. The command then gathers project references, runs independent drafts and cross-critiques, asks the caller about consequential differences, and presents a readable candidate. A `yes` publishes the exact document bytes shown for approval. The output includes the sprint plan, intent, lane drafts, critiques, merge notes and ledger updates. Default planning uses Claude and Codex. Adding `--gemini` adds a third drafter and critic. The editor can use one of the enabled routes.

## What the specimen asks of the library

| Proposed library primitive | Responsibility |
| --- | --- |
| `Scope::child`, `set` | Inherit small named inputs. Child writes stay local. Render the visible values deterministically into a prompt. `set` takes a Serde value, including strings and records. |
| `run_prompt`, `run_structured::<T>` | Run a fresh model turn in the target checkout and return text or a decoded value. Derive the schema from the response type with Schemars, use the existing harness validation, then decode the same type with Serde. |
| `ask` | Write the question to stdout, flush, and read one line from stdin. A blank answer and a disconnected caller have different meanings. |
| Development tracing | Under `--debug`, the primitives print the scope name, assigned value, and operation result or error to stderr. Ordinary progress is an `eprintln!` wherever the command author finds it useful. |

The command owns model-role defaults and project overrides, research inputs, peer assignment, prompt text, artifact names, rendering, approval and both ledgers. It uses a local parallel map with stable lane keys. Gimbal’s generic command runner may be useful elsewhere. This specimen uses Rust file operations and makes no new command-runner requirement.

## Choices worth reviewing

- **Keep draft bodies in memory until publication.** Rust checks that each draft has an approach, tasks and acceptance checks before starting critique. A critic gets only its peers' current drafts. Rust checks that the critic returned exactly one record per target. It can check who was reviewed; the text still has to make a good argument.
- **Ask only questions whose answers would change the sprint.** The editor can return zero to four. Each request is one flushed stdout line followed by one stdin reply. The caller receives the briefing with the first question and can answer from its existing conversation. Publication requires an explicit answer even when the interview has no questions.
- **Separate reviewing from publishing.** A temporary candidate gives the calling agent a real path to inspect. Declining leaves the canonical sprint number available. The command reports success only after the approved plan and ledger writes finish. If the process dies, start a fresh run.
- **Keep research setup small.** Look for the existing project index and follow its cited leaves. When its status is unknown, ask for a local path or an empty answer. Provisioning a remote cache is a separate job. The sprint's project and semantic evidence still goes into the brief.
- **Try Jev on chapter selection.** An explicit chapter ID is a local lookup. For an ambiguous seed, one optional Choice over active chapter summaries can narrow what the editor reads. The editor checks relevance against the source. Without a useful selection, it sees the original list. This is an experiment without measured quality or latency results.

Both peer reviewers caught that a nonblank response such as “Need more context” passed my draft gate. The recommended program now checks a small typed draft before spending a turn on critique. Fable's interview briefing is folded into the first question so a line-oriented caller receives one request per reply. Gemini's closed set of chapter candidates informed the Jev experiment. I declined their suggestions to use Jev to interpret approval and to put sprint-specific model configuration or preflight into the library.

The three independent programs and all six peer critiques are in the [round-robin](round-robin/README.md). The source is a design specimen for discussing the library. Only the design exercise ran model calls; the proposed subcommand has not been implemented.
