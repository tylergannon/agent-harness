# What the Rust harness does

Feature inventory for the Rust implementation on `dev` at `8bbae0d`. Each link opens source and test evidence for that behavior. A route is one way to run an agent. A session retains a conversation. A turn submits a prompt and can include several model requests and tool actions. A workflow is a Rust program coordinating turns and ordinary local computations.

## Write an application

| Capability | What the caller can do |
| --- | --- |
| [Embed the library](sources/configuration.md) | Load or create configuration, resolve a typed request, inspect how each setting was chosen and reject incompatible combinations before starting. |
| [Use the session API](sources/sessions.md) | Choose a state root and project, supply provider launch settings, open an owned session, run a turn, recover the session ID and reopen it from another process. |
| [Observe work in progress](sources/sessions.md) | Receive run-start and native-correlated events. Use a synchronous observer or a bounded channel with disconnect and stalled-reader handling. Inspect text, reasoning and tool activity as the route reports them. |
| [Read the outcome](sources/sessions.md) | Obtain text or validated JSON. Distinguish a bad schema, a completed but invalid answer, a definite failure and an uncertain outcome. Inspect per-model usage, cost and cache tokens when reported. |
| [Control live work](sources/sessions.md) | Retain a steering handle, check whether input was accepted, arrange a deadline, request cancellation and inspect whether work actually stopped. |
| [Keep and recover state](sources/sessions.md) | Inspect session, checkpoint, run and event files. Exclude competing owners. A pending assignment blocks blind replay after a crash. Check resumability, close and retry release independently of turn success. |

## Compose agents with the workflow API

| Capability | What the workflow author can do |
| --- | --- |
| [Scope and bindings](sources/workflow.md) | Bind serializable values with `Scope::set`. Create named children that inherit a snapshot. Child changes stay local. They still share the real project directory. Render deterministic prompts and opt into debug previews. |
| [Typed model calls](sources/workflow.md) | Call `run_structured::<T>` with a resolved selection. Derive JSON Schema from the Rust result type, validate and decode the answer, and attempt to close the fresh session even on error. Preserve the caller’s access. |
| [Parallel branches](sources/workflow.md) | Use `fan_out` to run a callback per item, including borrowed inputs. Collect all results or limit simultaneous work with `concurrency`. Refill available slots as callbacks finish. |
| [Quorum and cancellation](sources/workflow.md) | Use `until` to stop on a caller-defined predicate. Errors are values. Keep exactly the accepted results through the match. Cancel descendants, interrupt nested turns, discard late results and join workers. Other groups continue. |
| [Compiled sprint planner](sources/planner.md) | Run the separate `sprint_plan` example on saved Claude and Codex drafts, optionally Gemini. Give each critic only its peers’ drafts. Collect all reviews or report failures by critic. |
| [Caller interview and publication](sources/planner.md) | Have the editor ask up to four questions in one JSONL exchange, synthesize a typed plan, stage Markdown and await explicit approval. Publish the offered bytes without overwriting an existing destination. Preserve the candidate on decline or interruption. |

The example owns the prompts, peer assignment, interview, file handling and approval. The library supplies the reusable workflow operations. The example runs in the foreground and has no workflow restart protocol. Session persistence is a separate capability.

## Run from a shell or script

| Task | Supported behavior |
| --- | --- |
| [Invoke agent](sources/cli.md) | `--help` / `-h`, `--version` / `-v`, quoted prompts, `--` for a leading dash, flag parsing, duration syntax, validation and exit diagnostics. Answers go to stdout. Session details and a continuation command go to stderr. |
| [Set up defaults](sources/configuration.md) | `--create-config` creates private starter data once in `~/.agent/config.json`. Strict loading checks keys, types, duplicates and cross-references. `--explain` prints selection JSON without dispatch. |
| [Choose a model](sources/configuration.md) | `--provider`, `--model`, `--role`, `--effort`. Resolve explicit choices, roles, provider and detected-caller defaults, aliases, pinned family versions and native IDs. Inspect the offline catalog and export provenance. |
| [Choose authority](sources/configuration.md) | `--access` takes precedence over role, config and built-in full access. Narrow tools with one role allow or deny list where supported. Planning or structured output never changes access automatically. |
| [Select a router or pass native arguments](sources/configuration.md) | `--harness-args` forwards literal native options on supported full-access routes. Reject conflicting options. `--router` and `--api-key-env` select a Pi gateway and credential source. |
| [Run and supervise](sources/cli.md) | `--workdir`, `--state-dir` or `AGENT_STATE_DIR`, `--output-schema`, `--timeout` and `--steer-file`. The turn worker responds to lost callers, deadlines and signals. |
| [Continue or close](sources/cli.md) | `--resume` continues, `--fork` branches where supported, `--close` releases while preserving records. An explicit access override applies to one invocation. Plain continuation leaves permissions to native state. |

## Choose among five routes

All five support starting, continuing and closing sessions. The first four use installed native agents. Pi runs inside the harness. A requested restriction that the route cannot enforce fails before dispatch.

| Route | Access and role filters | Branch and steer | Distinct behavior |
| --- | --- | --- | --- |
| [Codex CLI](sources/codex-exec.md) | Full, workspace, read-only. No filters. | Neither | Direct JSONL execution, supervised pipes, thread admission, rollout verification and archival. |
| [Codex app-server](sources/app-server.md) | Full, workspace, read-only. No filters. | Both | Discover or start a shared daemon. Multiplex owned threads over a Unix WebSocket. Close the owned thread while preserving other clients. |
| [Claude Code](sources/claude.md) | Full or read-only. Built-in tool filters. | Both | Native login or explicit authentication, user settings, streamed input, partial results, nested tool progress and completion validation. |
| [Antigravity](sources/antigravity.md) | Full only. No filters. | Steer only | `agy` print mode. Interrupt and resume the same conversation to deliver new input. Preserve tool ordering across invocations. |
| [Embedded Pi](sources/pi-runtime.md) | Full or read-only. Registry filters. | Both | Router-backed model and tool loop, consumption receipts for steering, retained history and context management. |

[App-server turn recovery](sources/app-server-recovery.md) covers activity and subagent projection, display gaps, interruption, reconnect, lost acknowledgements, history reconciliation and the paused `resume` steer. Select this path for an uncertain in-flight request. Ordinary CLI `--resume` operates on a retained session.

## Run an embedded Pi agent

| Capability | Evidence and limits |
| --- | --- |
| [Discover router capabilities](sources/pi-runtime.md) | Discover Diffusion models, capabilities and limits or use a custom Chat Completions endpoint. Resolve the credential per turn, enforce endpoint restrictions and redact sensitive data on the Pi path. |
| [Stream a model response](sources/pi-codec.md) | Trace HTTP and SSE framing, text, reasoning, incremental tool arguments, usage, error handling and limits in the vendored codec used by the router. |
| [Execute a turn](sources/pi-loop.md) | Follow the embedded model and tool loop, event ordering, tool results, steering and stopping conditions. |
| [Observe and settle](sources/pi-runtime.md) | Consume events and steer receipts, validate the final answer, account for mutations, handle cancellation and distinguish a safe context retry from an unresolved action. |
| [Use workspace tools](sources/pi-tools.md) | Read text or images, list directories, find files, grep, edit exact ranges, write and run Bash. Inspect tool schemas, concurrency, truncation and time limits. The read-only subset intersects the configured registry. With the default four tools only `read` survives. |
| [Supply project context](sources/pi-tools.md) | Load system and append files, ancestor instructions and local skill metadata. Read skill bodies on demand. Resume with the captured prompt. |
| [Retain history](sources/pi-history.md) | Validate checkpoints and Go v3 transcripts, reconstruct the selected branch, apply edits, fork a complete prefix into independent storage and retain router identity. |
| [Manage context](sources/pi-history.md) | Merge settings, budget tokens, summarize older context, preserve recent messages and handle overflow without replaying settled tool effects. |

## Build and qualify

[Development and release evidence](sources/release.md) covers the Rust workspace, toolchain, local installation, version stamping, tests and packaging, native-provider checks, resource measurements, security workflows and promotion. Treat test fixtures and the fake app-server as ways to exercise behavior. They add no user-selectable providers.
