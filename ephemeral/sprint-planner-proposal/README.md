# A sprint planner written in ordinary Rust

Start with [the proposed command body](sprint_plan.rs#L13). A thin skill can tell the calling agent to supply the intent from the conversation, run the planner, present its questions and candidate, and relay the answers. Mission Control can drive the same exchange from a UI.

```sh
agent sprint-plan --project . --intent-file proposed-work.md
```

The first external work is a parallel live probe of the resolved model routes. The command then gathers project references, runs independent drafts and cross-critiques, asks the caller about consequential differences, and presents a readable candidate. An explicit JSON boolean authorizes moving the reviewed file into its canonical location. The output includes the sprint plan, intent, lane drafts, critiques, merge notes and ledger updates. Default planning uses Claude and Codex. Adding `--gemini` adds a third drafter and critic. The editor can use one of the enabled routes.

## Caller exchange

Each block below is a single JSONL line. The planner flushes stdout after each request. The caller replies on stdin. Progress and debug details go to stderr.

**Interview request** (planner → caller)

```json
{"type":"questions","briefing":"The drafts agree on format but differ on migration.","questions":[{"id":"q1","text":"Which projects need to migrate?"},{"id":"q2","text":"When should they migrate?"}]}
```

**Interview reply** (caller → planner)

```json
{"answers":{"q1":"Active projects only","q2":"At the next edit"}}
```

**Approval request** (planner → caller, paths shortened for display)

```json
{"type":"approval","candidate":"./tmp/sprint-plan-a3f8/SPRINT-0001-proposed.md","destination":"./docs/sprints/SPRINT-0001.md"}
```

The caller shows the candidate and sends `{"approved":true}` or `{"approved":false}`. On approval, the planner renames the candidate into the destination, writes the supporting documents, updates the ledgers, then emits a final result such as `{"type":"result","status":"published","plan":"./docs/sprints/SPRINT-0001.md"}`. On decline it emits `{"type":"result","status":"declined","candidate":"./tmp/sprint-plan-a3f8/SPRINT-0001-proposed.md"}` and exits. Either a decline or a disconnected caller awaiting approval leaves the candidate available in that directory and the sprint unpublished.

## What the specimen asks of the library

| Proposed library primitive | Responsibility |
| --- | --- |
| `Scope::child`, `set` | Inherit small named inputs. Child writes stay local. Render the visible values deterministically into a prompt. `set` takes a Serde value, including strings and records. |
| `run_prompt`, `run_structured::<T>` | Run a fresh model turn in the target checkout and return text or a decoded value. Derive the schema from the response type with Schemars, use the existing harness validation, then decode the same type with Serde. |
| `exchange`, `ask_all` | Exchange one JSONL request and one typed reply. `ask_all` sends the briefing and all questions together and matches answers by ID. Empty answer strings are valid. EOF interrupts the exchange. |
| Development tracing | Under `--debug`, the primitives print the scope name, assigned value, and operation result or error to stderr. Ordinary progress is an `eprintln!` wherever the command author finds it useful. |

The command owns model-role defaults and project overrides, research inputs, peer assignment, prompt text, artifact names, rendering, approval and both ledgers. It uses a local parallel map with stable lane keys. Gimbal’s generic command runner may be useful elsewhere. This specimen uses Rust file operations and makes no new command-runner requirement.

## Choices worth reviewing

- **Keep draft bodies in memory until publication.** Rust checks that each draft has an approach, tasks and acceptance checks before starting critique. A critic gets only its peers' current drafts. Rust checks that the critic returned exactly one record per target. It can check who was reviewed; the text still has to make a good argument.
- **Ask only questions whose answers would change the sprint.** The editor can return zero to four. The program skips an empty interview. Otherwise, the caller receives the whole interview in one request, can answer from its existing conversation, and returns one answer object. A missing index path can be requested earlier as a one-question batch. Approval comes after synthesis so the caller can inspect the candidate.
- **Separate reviewing from publishing.** A temporary candidate gives the calling agent a real path to inspect. Declining leaves the canonical sprint number available. The command reports success only after the approved plan and ledger writes finish. If the process dies, start a fresh run.
- **Keep research setup small.** Look for the existing project index and follow its cited leaves. When its status is unknown, ask for a local path or an empty answer. Provisioning a remote cache is a separate job. The sprint's project and semantic evidence still goes into the brief.
- **Try Jev on chapter selection.** An explicit chapter ID is a local lookup. For an ambiguous seed, one optional Choice over active chapter summaries can narrow what the editor reads. The editor checks relevance against the source. Without a useful selection, it sees the original list. This is an experiment without measured quality or latency results.

Both peer reviewers caught that a nonblank response such as “Need more context” passed my draft gate. The recommended program now checks a small typed draft before spending a turn on critique. Fable’s interview briefing accompanies the full batch so the caller can present the questions together. Gemini's closed set of chapter candidates informed the Jev experiment. I declined their suggestions to use Jev to interpret approval and to put sprint-specific model configuration or preflight into the library.

The three independent programs and all six peer critiques are in the [round-robin](round-robin/README.md). The source is a design specimen for discussing the library. Only the design exercise ran model calls; the proposed subcommand has not been implemented.
