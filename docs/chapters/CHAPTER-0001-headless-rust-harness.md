# CHAPTER-0001 · The headless Rust harness

Chapter `CHAPTER-0001` · Status **done**

A caller should be able to use their existing config with the Rust harness, start and continue normal sessions, and control each session’s authority. A frontend author should be able to observe and steer a Pi session entirely through the public API. The Rust release needs secure execution, stable recovery, and a measured memory footprint. Earlier sprints recorded compatibility work against Go. Existing Go session migration and exact behavior matching are outside the release acceptance criteria.

## Pyramid Index

| L0 | A low-memory Rust successor to the Go harness, with a fully headless Pi runtime. |
| --- | --- |
| L1 · Caller compatibility | L2 · [Configuration and native routes](#configuration-and-native-routes) |
| L1 · Frontend independence | L2 · [The Pi API boundary](#the-pi-api-boundary) and [Library integration](#library-integration) |
| L1 · Library reuse | L2 · [Crate selection](#crate-selection) |
| L1 · Security, stability, and cost | L2 · [Ownership and resource limits](#ownership-and-resource-limits) |
| L1 · Transfer of authority | L2 · [Review and handover](#review-and-handover) |

## Configuration and native routes

A script can depend on stdout carrying only the result, stderr carrying continuation information, invalid model output having a distinct error, and usage reflecting what the provider reported. The Go CLI and public library informed these contracts. [Go adapter contract][adapter] · [CLI and retained state][cli]

An existing `~/.agent/config.json` must be usable. The Rust CLI supports config creation, validation, `--explain`, family aliases, role effort, Pi router profiles, and named credential environment variables. Moving the session state directory leaves config discovery rooted at home. Resume uses the saved selection even if the user has since edited the config. [Config implementation][config] · [Selection and routers][selection] · [CLI and retained state][cli]

| Native route | Behavior to preserve |
| --- | --- |
| Antigravity (`agy`) | Resume the native conversation. Steering interrupts and continues it. Expose the headless fork limitation. |
| Claude Code (`claude`) | Turn-scoped execution retains a native conversation across calls. Preserve fork behavior and the caller's settings and tool policy. |
| Codex CLI (`codex`) | Fresh common-mode sessions use direct JSONL execution. A steer reports that it did not land. Preserve legacy transport selection and retained permissions. |
| Codex app-server (`codex-app-server`) | Start or attach to the shared daemon, steer an active turn, and archive the owned thread on close. Other clients keep their daemon. |
| Pi (`pi`) | Run the port in process. Preserve its tools, router, native history, fork, and restored tool restrictions. |

Each route carries its own capabilities through the same session API. Keep common run and plan modes, provider-specific flags, and literal `--harness-args` usable for the applicable routes. [Provider behavior][providers] · [Mode selection][modes] · [Direct Codex controls][direct] · [App-server ownership][daemon]

## The Pi API boundary

Port the model and tool loop, queues, history, compaction, and session controls. Expose incremental output and tool activity, steering outcomes, and the final turn result through the Rust API. Keep runtime transitions available in the adapter. A completed assistant message can precede more tool work, so callers can use the turn result for settlement. Let callers handle unfamiliar event kinds so future additions preserve existing clients. [Go session event types][events] · [Go event projection][projection] · [Upstream Pi steering and settlement][sdk]

The project ships zero frontend code. Terminal input handling, keybindings, widgets, themes, transcript rendering, and web or desktop views belong to consumers. The scripting CLI uses the same headless operations an embedding client can invoke. Neither runtime behavior nor a test of steering should require a terminal, renderer, or UI dependency.

## Library integration

The Rust library owns the harness operations. The CLI is a consumer of its public API, just like an application in another Rust project. Keep CLI argument parsing and presentation in the CLI crate. Exercise the public API from a downstream Rust crate as the library grows, including session controls and event delivery through that boundary.

## Crate selection

Use the standard library or an established, maintained crate wherever it supplies the required behavior. Prefer an official Rust SDK when one fits. Keep harness-specific policy in the adapter and use the crate’s existing extension points for provider differences. Before writing a replacement, identify the substantial reason in the sprint decision. An observed parity failure, a security defect, or measured memory use outside the project budget can justify an exception. Limit custom code to the part existing libraries cannot supply.

For Pi’s OpenAI-compatible Chat Completions transport, start with `async-openai`, which OpenAI lists as a community Rust client. Its configurable requests and custom types are relevant to compatible routers. Check it against the Go fixtures for interleaved text and tool-call fragments, reasoning replay, usage, and retry policy before adopting it. For CLI argument parsing, start with `clap` and check its configured behavior against the Go CLI, including `--` before a prompt and literal `--harness-args`. [OpenAI library directory][libraries] · [async-openai][client] · [Go Pi provider cases][pi-cases] · [clap][clap]

## Ownership and resource limits

- **Security.** Preserve the authority selected by the caller. Prove that plan mode prevents writes through the tools actually available on each route, including after resume. Scope credentials to the provider that needs them. Use a planted credential to check unrelated child environments, diagnostics, and retained records. Protect session files as private workspace data. [Go mode and state contract][cli] · [HarnessRouter credential test][credentials]
- **Stability.** Keep one owner for a retained session. Persist the pending assignment before dispatch and its outcome before marking the session resumable. On disconnect, reconcile against the native session or surface an uncertain outcome. Replaying an uncertain prompt can repeat a tool action. Distinguish local cleanup, confirmed native interruption, and resources shared with other clients. [Go turn checkpoint order][checkpoint] · [Go adapter contract][adapter]
- **Memory.** Stream events and tool output incrementally. Bound in-flight buffers, define what a slow or disconnected reader observes, and keep control operations responsive under backpressure. Use durable history for resume and load the context needed for the active turn. Release turn-owned buffers, subscriptions, handles, and processes when their owner finishes. A quiet retained session should require little resident memory. [Pi stream backpressure][backpressure]

Use a pinned Rust toolchain with rustfmt and Clippy throughout the chapter. Run the workspace checks in local hooks and CI, including the supported feature combinations. Fix lint findings at the source.

## Sprint horizon

The sprints cover these themes. Sprint plans describe the order and own the status.

- Existing config use and ordinary CLI workflows.
- End-to-end provider lifecycles, including both Codex transports and their distinct recovery paths.
- The embedded Pi runtime, event delivery, and steering through the public API.
- Security and resource behavior under long histories, concurrent sessions, slow consumers, and interrupted turns.

## Review and handover

Use the Rust build and an ordinary existing config to start, resume, and close sessions on all five routes. Record the native identity across turns and the active authority. Use the public Rust API to exercise a headless Pi turn, observe tool activity and steering, and verify cancellation and the final turn result. Exercise a slow or disconnected consumer and an uncertain delivery with small deterministic fixtures. [Conformance examples][conformance]

Measure startup, one ordinary live turn, active and idle retained memory, and a few close cycles. Record harness RSS separately from provider children and a shared daemon. Use a synthetic leak check and record the host, workload, and limits of the observations. Keep formatting and Clippy required on the pinned toolchain.

Record the Rust revision and release digest, the five route results, and any remaining release blocker. Keep the pinned Go revision in the record for the earlier compatibility evidence and representative resource comparisons.

### Release record

The qualified Rust build has SHA-256 `a94ba40e4516cf8fc9ec8eba4acb6b26c125963e0e705f1ec0c71fea63f40112`. It started, resumed, and closed authenticated sessions across all five routes on macOS arm64. The public-library proof covers Pi workspace prompts, skill discovery, plan-mode authority, captured context on resume, steering, and recovery from a router interruption after a settled tool effect. The 197-test workspace suite, required quality checks, and synthetic allocator leak check passed. Linux validation covered cross-target compilation and Clippy for x86_64 and arm64. [Release qualification](../sprints/SPRINT-0009.md)

## Sprint planning notes

Start at the peer token cache's `semantic-index/README.md`. Follow the Go source routes for compatibility, upstream Pi for runtime semantics, and HarnessRouter for comparative design and test techniques. The source links below identify the indexed revisions and lines inspected for this chapter. Recheck the authoritative Go revision when planning a parity claim. A terminal UI, a hosted routing service, and a new configuration format are outside this chapter.

[adapter]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/harness.go#L10-L115
[cli]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/README.md#L64-L118
[config]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/cmd/agent/config.go#L20-L205
[selection]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/cmd/agent/selection.go#L26-L186
[providers]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/README.md#L194-L199
[modes]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/cmd/agent/mode.go#L16-L87
[direct]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/internal/codexexec/adapter.go#L97-L109
[daemon]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/codex/codex.go#L1-L10
[events]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/internal/pi/session/events.go#L8-L77
[projection]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/pi/events.go#L50-L80
[sdk]: https://github.com/earendil-works/pi/blob/1d2575f78c6fb42005f4e025798b5318f56df4e0/packages/coding-agent/docs/sdk.md#L62-L94
[credentials]: https://github.com/HarnessRouter/harnessrouter/blob/de8666ca86ae0820098422ea222972c070395619/runner/tests/test_no_key_reaches_an_agent.py#L1-L12
[checkpoint]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/cmd/agent/session.go#L291-L342
[backpressure]: https://github.com/earendil-works/pi/blob/1d2575f78c6fb42005f4e025798b5318f56df4e0/packages/coding-agent/docs/rpc.md#L50-L71
[conformance]: https://github.com/HarnessRouter/harnessrouter/blob/de8666ca86ae0820098422ea222972c070395619/protocol/conformance/README.md#L70-L92
[libraries]: https://developers.openai.com/api/docs/libraries#community-libraries
[client]: https://docs.rs/async-openai/latest/async_openai/#openai-compatible-providers
[pi-cases]: https://github.com/tylergannon/agent-harness-go/blob/ba037125f8fc0b9edf81c5d40245c9078fce58b8/internal/pi/providers/openai/openai_test.go#L75-L530
[clap]: https://docs.rs/clap/latest/clap/
