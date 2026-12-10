# Sprint 0001: Configuration and model routing parity

Chapter: `CHAPTER-0001` · The headless Rust harness

## Pyramid Index

- L0 · An existing Go configuration works with the Rust harness and selects the same native route.
- L1 · Atomic starter setup. Strict Go-compatible config loading. Offline resolution through the public library. Workspace formatting, lint, and test checks.
- L2 · See Architecture, Implementation Plan, and Definition of Done.

## Overview

Deliver the first offline vertical slice through the public Rust harness API and the `agent` CLI. The reference is Go `ba037125f8fc0b9edf81c5d40245c9078fce58b8`. Its cached source builds the comparison binary. Native dispatch, retained-session I/O, and output schema execution follow in later sprints. The development binary is invoked by its build path so the installed `agent` remains available for orchestration.

## Use Cases

- Initialize home config concurrently and preserve a file a user already created.
- Use a Go config as written, then explain the route for a nested caller with role effort and a pinned alias.
- Inspect a Pi router selection and both Codex transports with no provider session or network request.
- Call the same config and selection operations directly from a downstream Rust crate.

## Architecture

Use a Cargo workspace with separate library and CLI packages. The CLI parses flags with `clap`, invokes only public library operations, and formats CLI output. The library owns config, validation, catalog, and selection. Its typed result carries provider, transport, model, effort, policy, router, and literal native arguments for later dispatch. Keep Go decoding and observable serialization rules at the compatibility boundary. Choose collection types for the required ordering, lookups, and lifetimes. Apply the chapter's existing-crate rule and record concrete compatibility gaps behind any custom parsing.

## Implementation Plan

1. Pin Rust 1.99.0 with rustfmt and Clippy. Configure `prek` for local formatting and lint checks and install its hooks for this worktree. Add CI with required workspace formatting, lint, and test steps. Keep lint settings in force across all targets and features, with no lint suppressions or skipped files. Check configured hooks by running them before closing the sprint.
2. Build the workspace and a compact CLI conformance table. Routine Rust tests use committed expectations and isolated homes. Provide a portable opt-in mode that compares the same cases with the supplied pinned Go binary. Start with observable CLI setup, explain, and rejection cases. Use separate home and state directories, synthesized inputs, and an environment without credentials or native providers. Restrict Go invocations to offline operations and known early rejections.
3. Implement home config creation and structural decoding, including duplicate keys in maps, case sensitivity, nested null behavior, and correct field attribution. Use no-clobber publication, private modes where applicable, and durable sync matching Go. Preserve existing targets and clean up temporary files. Load and validate only the home config even if the state directory is redirected.
4. Export the catalog through the Go package's existing accessors, embed the result with its pinned provenance, and implement selection and semantic config checks. Cover every option surface in the Go selection contract, including unknown/miscased fields, invalid unused profiles, custom router URLs and limits, explicit empty effort, and cross-provider family pins. Keep transport routing and legacy policy checks equivalent to Go. Compare literal native argument vectors and reserved flag rejection. Use the pinned clap source and direct probes to configure flag values, repeats, and parsing at the first prompt. A small compatibility shim is acceptable where a crate cannot reproduce Go behavior.
5. Wire the CLI exclusively through the library. Match explain outputs and CLI streams. Keep diagnostics authored by the harness equivalent, comparing exact stable harness-authored messages after path normalization. Parser and OS errors preserve actionable category and source. Use fixed single-defect fixtures and document the comparison rule per error row. Preserve Go’s strict loopback HTTP rules on the original host spelling so URL normalization cannot broaden allowed credential destinations. Commands requiring native dispatch should fail clearly before constructing sessions in this sprint.
6. Run the full conformance suite against the pinned Go binary, the Rust workspace checks and hooks, and a clean downstream consumer using the public library API. Document test results and any demonstrated limits. Preserve upstream license notices for reused material.

## Files Summary

Cargo workspace, library and CLI packages, catalog fixture and its exporter, focused unit and consumer tests, CLI parity table, toolchain and hook config, CI workflow, and brief setup instructions.

## Definition of Done

- Both CLIs give the same starter config and relevant file metadata in isolated homes. One concurrent initializer creates the file and the others observe it without clobbering. Both programs can read the other's starter file.
- Fresh selection/conformance covers all provider routes, precedence, explicit flag presence, named and one-off routers, catalog pins, caller conflicts, legacy transport, and meaningful invalid inputs. Compare JSON payloads and exit/stderr behavior. Confirm explain leaves home and state untouched and uses no native providers.
- A downstream Rust package uses only the public library to load config and resolve the same selection as the CLI.
- Run `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`, and `cargo test --workspace --locked` successfully. If features are mutually exclusive, check supported combinations. CI runs the same checks and a clean checkout can run ordinary Rust tests without a local Go cache. The live Go comparison also passes before closing this sprint.
- No secrets are used in this sprint. `.env` stays ignored and unstaged.

## Risks and Mitigations

Clap, serde, and URL libraries differ from their Go counterparts at the edges. Check observable behavior before adopting a parser option or adding a shim. Catalog and artifact provenance are pinned to Go. Routine tests use a compact fixture and the live comparison catches stale expectations. Native providers stay outside the offline harness.

## Dependencies

The [semantic index](../SEMANTIC-INDEX.md) routes to `sources/agent-harness/cli-config-model-routing.md` and `provider-differences.md`. The Go anchors are `cmd/agent/config.go`, `selection.go`, `mode.go`, and `provider.go`. Provide the Go oracle by explicit binary path. Pinned clap source `repos/5152bc7388f23d92a8b9820d/275db34ea9ac56b0f07bba784ab77a535bb492cc/clap_builder/src/builder/arg.rs:553-570` describes trailing argument semantics.

## Verification

Sprint 0001 passed formatting, strict Clippy, and 48 workspace tests. The original conformance table ran 247 rows, including 241 comparisons against the pinned Go oracle. A clean checkout passed the Rust suite without Go, and a standalone consumer resolved the same model as the Rust CLI.

## Open Questions

None that block implementation. Native session state and execution policy continue in the next sprint.
