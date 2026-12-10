# Sprint 0010: Config-first permissions for the agent CLI

## Pyramid index

- **L0.** Set permissions once, use a reviewer role across providers, and continue the same session with its last confirmed settings.
- **L1.** One resolver serves the CLI and library. Codex supplies the first end-to-end slice. Each adapter must demonstrate the capabilities it advertises. Session state owns policy after the first turn.
- **L2.** [Use cases](#use-cases) define observable results. [Implementation plan](#implementation-plan) gives the build order. [Route qualification](#route-qualification) and [definition of done](#definition-of-done) define completion.

## Overview

Implement the [reviewed issue #6 design](../../ephemeral/issue-6-cli-design.md) in the Rust binary and library. Keep unattended coding as the built-in default. Let prompts describe the deliverable, `--access` select filesystem authority, and `--web-search` require live research. Remove public `--mode`, its injected planning instruction, and all seven provider-specific permission flags. The project owner confirmed there are no existing callers. Use one quoted native argument string as the advanced escape hatch.

## Use cases

A user who chooses Codex for everyday coding can put this in `~/.agent/config.json`:

```json
{
  "default": "sol",
  "access": "workspace",
  "roles": {
    "reviewer": { "access": "read-only", "webSearch": true }
  }
}
```

| Invocation | Result |
|---|---|
| `agent 'Write the sprint plan to plans/next.md'` | The agent can create the draft inside the configured workspace. A new install with both fields unset gets unattended full access and optional search. |
| `agent --role reviewer 'Review the diff against upstream docs and cite sources'` | On a qualified route, the reviewer can inspect Git and search live sources while user files remain read-only. |
| `agent --provider agy --role reviewer --web-search=false 'Review the local diff'` | The role inherits the selected provider’s model. The explicit false overrides the role. The review can obtain local Git facts and cannot use remote research tools. |
| `agent --resume ID --web-search=false 'Recheck locally'` | Subsequent turns inherit false, even after the config changes. A policy change on a fork affects only the child. |
| `agent --provider pi --role reviewer 'Check current docs'` | With a configured Pi model and no live-search tool, explain and execution identify the route and the unsatisfied role setting before dispatch. |

## Architecture

Resolve `access` and `webSearch` independently. Preserve omission through parsing, then take the first specified value from explicit flag, role, top-level config and built-in (`full`, `false`). Keep the source alongside each value for diagnostics. A role may omit its model. Explicit model selection, compatible pins and existing provider/caller/model routing retain their documented precedence. Keep the starter config neutral.

Use one typed policy pair and a shared library check that returns the effective adapter settings or a source-attributed error. Reuse that check in fresh `--explain`, normal CLI execution and public-library start/resume/fork. Put route-specific enforcement with the adapter. For a fresh turn, canonicalize the workdir and resolve config once, then pass that result to the worker/store. For retained turns, derive it under the existing owner lease from confirmed session state plus explicit overrides.

Keep search **required** distinct from tool **availability**. False allows ordinary coding tools on full/workspace routes and limits read-only work to local inspection. True requires a live-search capability with source URLs. Track platform/route limits on staging, commit, command network, dependency installation and writable scratch. Report unknown where undetermined. Explain uses JSON without dispatch. Ordinary stdout carries the answer; stderr carries effective settings and session diagnostics. An unsupported combination produces the same reason in both paths.

## Implementation plan

1. **Establish the first working workflow.** Define the first acceptance scenario for direct Codex on the installed platform: a configured workspace build/test followed by a model-free read-only reviewer. Probe hosted live search early using a task that needs current sources. Implement this slice across steps 2–4 and demonstrate it through the built binary before moving to the other adapters. Record the native version, platform and evidence as the adapter earns support.
2. **Wire the public contract.** Extend the existing config decoder at both root and role scope, including a typed optional boolean. Extend the current flag parser and request types, reuse its explicit-presence tracking, update help, and remove the old switches and plan prefix. Preserve workdir and model selection. Accept the common effort levels low, medium and high, validate against the selected model, and map supported Pi requests to its existing thinking-level path through resume. Exercise precedence, a model-free role, an incompatible pin, explicit false, invalid types and the neutral starter through the normal CLI. Update affected historical fixtures to the new contract.
3. **Unify admission and retention.** Use the same route qualification for explain and dispatch, passing the workdir, capability requirements and retained native arguments. Recheck at the public store boundary. Replace mode/legacy authority in new session records with confirmed policy and pending policy beside the existing pending-run ID. Journal the requested pair before native dispatch. A definite rejection preserves the previous pair. A confirmed turn, including an existing settled invalid-output or Pi settled-prefix case, promotes the pair according to the existing settlement rules. An uncertain dispatch retains its pending pair and prevents automatic replay. Apply fork overrides only to the child and keep owned close available. Refuse an older record whose authority cannot be established; never infer full access from a missing field. No migration project.
4. **Qualify the Codex adapters.** Direct exec maps access to the native sandbox, requests unattended approvals, configures local versus live research, and keeps extensions consistent with the access guarantee. App-server must install the matching thread configuration and turn policy at start, resume, fork and recovery. Preserve its refusal of interactive escalation. Run the workspace build/test in ordinary directories, outside Git, and in a linked worktree. Verify the actual allowed write roots and report scratch and Git limitations. Do not extend the workdir just to enable a commit.
5. **Make local review useful on all routes.** Use native read-only command execution on Codex. For Claude and AGY, retain their file-reading restrictions and supply bounded Git status, working-tree diff and recent log as fresh, clearly labelled data on each review turn. Pi can expose the same fixed operations through its tool registry. Use one reader with fixed operations, bounded output/time, explicit truncation and ordinary non-repository behavior. Keep it within the selected repo and independent of repository-defined helpers. Feed snapshots through the turn’s private context; preserve the user prompt and leave the checkout untouched. Verify AGY’s actual edit/write permissions and retained tool inventory, maintain its schema completion tool, and rebuild Pi’s tool declarations from the confirmed policy after restoring history.
6. **Qualify research and the single native escape hatch.** Qualify **read-only plus live search** on direct Codex first. Try restricted Claude WebSearch and app-server if another route is needed. Require attributable tool activity; a model-generated URL alone is insufficient. For raw args reuse the literal tokenizer on fresh exec, Claude and AGY sessions with resolved full access and optional search. Retain accepted arguments, including on the Claude checkpoint path, and revalidate on continuation. Protect owned identity, workdir, prompt transport and output framing, including aliases and equivalent option forms. Reject unsupported arg combinations before native work. App-server and embedded Pi have no native session argv.
7. **Finish from the user's entry points.** Update README and help with the role example, actual route support, limits, and when to use a native harness directly. Exercise the shipped binary and a consumer of the public Rust API. Record the tested revision and native versions. Keep run artifacts out of the repo; put the concise result matrix in this sprint on execution.

## Route qualification

These are implementation targets. Existing native sandbox probes establish feasibility on macOS. Each advertised combination needs evidence from the resulting Rust build.

| Route | Full coding and local read-only Git review | Workspace edits, build and test | Required live search under read-only access | Fork / raw args |
|---|---|---|---|---|
| Codex exec | Required | Required | First qualification target | No fork / yes |
| Codex app-server | Required | Required | Candidate, including reattach and recovery | Yes / no |
| Claude | Required, using restricted readers and current Git data | Reject until both commands and file tools qualify | Candidate with restricted WebSearch | Yes / yes |
| AGY | Required, using private agent settings and current Git data | Reject until both enforcement paths qualify | Unsupported unless a dedicated tool qualifies | No fork / yes |
| Embedded Pi | Required, using explicit tools and fixed Git inspection | Unsupported with current host-authority shell | Unsupported with current registry | Yes / no |

## Files summary

| Owner | Main files |
|---|---|
| Config, selection and policy | `crates/agent-harness/src/{config,decode,selection,lib}.rs`; shared policy type/check beside selection |
| CLI and help | `crates/agent-cli/src/{flags,main,worker}.rs`, `help.txt`, `README.md` |
| Durable sessions and route settings | `crates/agent-harness/src/session.rs`, `codex_exec.rs`, `app_server/{mod,thread,turn}.rs`, `claude/mod.rs`, `agy/mod.rs`, `pi/{mod,tools,checkpoint,compaction}.rs` |
| Verification | `crates/agent-cli/tests` and its fixtures, `crates/fake-app-server`, `consumers/downstream/tests` |

## Definition of done

- [ ] All five routes run ordinary unattended coding and local read-only Git review. Seed distinguishable status, diff and history facts, alter the checkout between turns, and verify the new facts on resume. Exercise actual denied writes with unchanged disposable files and verify remote research is unavailable for local read-only review.
- [ ] Both Codex routes edit and pass an offline build/test with caches inside allowed roots. A sibling file and an outside target reached through a symlink remain unchanged. Show what happens to staging, network and scratch on the tested platform.
- [ ] At least one route actually searches live sources under read-only access and returns a corresponding source URL. Resume with explicit false, then resume again without flags to prove local-only persistence. Distinguish a temporary backend failure from unsupported capability.
- [ ] Cover flag/role/config precedence and typed errors through the binary. Demonstrate that explain and dispatch agree on unsupported combinations and configured workdir. No substitute model, weaker policy or prompt dispatch on rejection. The public Rust API cannot skip the admission check.
- [ ] Prove fork isolation where supported, config edits between invocations, sticky access and search, retained native argv, definite failure, uncertain delivery without replay, and clean close. Verify ordinary stdout remains usable for text and schema output.
- [ ] Check supported raw argv on all three child-process adapters, rejection on RPC/embedded routes, explicit effort on a model that honors it, and a clear error on a model that cannot. Record live checks separately from fixture results.
- [ ] Run `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`, and `cargo test --workspace --locked`. Use the repository’s existing platform checks; qualify live guarantees only where exercised.

## Risks, dependencies and open questions

The main dependencies are authenticated native CLIs, an available live-search backend, the existing Pi router or loopback fixture, Git, and the pinned Rust toolchain. A flag or matching fixture argv alone cannot establish native tool behavior. Qualify the highest-risk workflows early. If an advertised required workflow fails, record the failed route and effect and keep that acceptance item open. Optional combinations stay unsupported until demonstrated.

The implementation can choose snapshot size bounds and the precise internal policy type names. Neither changes the CLI contract. Sprint execution, installation and release are separate from this plan.
