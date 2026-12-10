# Vendored Pi Rust source subset

Source [yannelli/pi-rust at d6976c336945d3a60498be5d1d319ea51ea6b31c](https://github.com/yannelli/pi-rust/tree/d6976c336945d3a60498be5d1d319ea51ea6b31c), version 0.12.43. The upstream MIT license is in [LICENSE](LICENSE).

This is the independent four-crate workspace used by Agent Harness. It contains `pi-agent`, `pi-ai`, `pi-schema`, `pi-telemetry` and the parity metadata consumed by `pi-ai/build.rs`. The root Agent Harness lockfile controls the shipped dependency graph. The separate lockfile supports the vendored codec tests. The development OAuth CLI target and its source were omitted.

The original SSE driver accepts an explicit HTTP client and observes a reader's capacity and closure. The Agent Harness router uses an opt-in mode. It drains the previous burst before decoding the next record, including before finalization. The SSE parser counts the logical multiline record and whole response. The Chat Completions handler limits fragments per frame, distinct calls per response, and cumulative argument bytes. It emits compact progress snapshots while keeping complete answers, reasoning and tool inputs in the native codec. The router uses Go's mixed-frame text ordering, sensitive authorization headers and status-only HTTP failure messages. A scoped guard rejects a streamed bearer echo, including one split between text frames. Other Pi callers keep the upstream codec's progress data.

The changes are localized to `pi-ai/src/{registry,request,sse,stream}.rs`, `pi-ai/src/providers/common.rs` and the OpenAI Completions module. `pi-ai/src/providers/openai_codex/tunnel.rs` has a targeted allowance for the pinned ring provider's deprecation in recent rustls versions. The upstream agent loop is intact.

The workspace and Agent Harness lockfiles use `ruzstd` 0.9.1 for [RUSTSEC-2026-0344](https://rustsec.org/advisories/RUSTSEC-2026-0344.html).

Three test fixtures use local wording to avoid generic secret-pattern false positives. The Anthropic test checks the same two beta identifiers in order, the Bedrock STS fixture and its signature assertion use the same shorter dummy access key, and three JSON parser vector labels use “member” wording with their encoded inputs intact.

Kimi Code OAuth and Google Vertex `impersonated_service_account` credential exchanges require HTTPS, including endpoint overrides and redirects. The telemetry test reports a failed canary assertion without printing the canary value.
