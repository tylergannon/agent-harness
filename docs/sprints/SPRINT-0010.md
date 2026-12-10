# Sprint 0010: Config-first permissions for the agent CLI

## Pyramid index

- **L0.** Set permissions once, use a reviewer role across providers, and continue the same session with its last confirmed settings.
- **L1.** One resolver serves the CLI and library. Codex supplies the first end-to-end slice. Each adapter must demonstrate the capabilities it advertises. Session state owns policy after the first turn.
- **L2.** [Use cases](#use-cases) define observable results. [Implementation plan](#implementation-plan) gives the build order. [Route qualification](#route-qualification) and [definition of done](#definition-of-done) define completion.

## Overview

Implement the [reviewed issue #6 design](../../ephemeral/issue-6-cli-design.md) in the Rust binary and library. Keep unattended coding as the built-in default. Let prompts describe the deliverable, `--access` select filesystem authority, and the native harness supply the configured tools. A role can optionally filter those tools. Remove public `--mode`, its injected planning instruction, and all seven provider-specific permission flags. The project owner confirmed there are no existing callers. Use one quoted native argument string as the advanced escape hatch.

## Use cases

A user who chooses Codex for everyday coding and Claude for tool-filtered work can put this in `~/.agent/config.json`:

```json
{
  "default": "sol",
  "access": "workspace",
  "roles": {
    "reviewer": { "access": "read-only" },
    "reader": { "model": "sonnet", "access": "full", "tools": { "allow": ["Read", "Glob", "Grep"] } },
    "no-bash": { "model": "sonnet", "access": "full", "tools": { "deny": ["Bash"] } }
  }
}
```

| Invocation | Result |
|---|---|
| `agent 'Write the sprint plan to plans/next.md'` | Create the draft inside the configured workspace using the harness’s configured tools. |
| `agent --role reviewer 'Review the diff against upstream docs'` | Inspect Git with read-only filesystem access. Search and integrations follow the selected harness configuration. |
| `agent --role reader 'Find the error handler'` | Offer the intersection of Claude’s configured tools and the three named tools. |
| `agent --role no-bash 'Summarize the project'` | Keep the configured tools except Bash. |

## Architecture

Resolve `access` from explicit flag, role, top-level config and built-in `full`. A role can omit its model. Preserve existing model/provider precedence and report incompatible pins. Keep the starter config neutral.

Represent a role’s tool selection as inherit, allow names, or deny names. Inherit passes through the configured native inventory for the selected route and access. Accept exactly one list in a role’s `tools` object. Names use exact native spelling. Allow intersects the inventory, deny subtracts from it, and absent names have no effect. An empty allowlist selects zero optional model tools; an empty denylist inherits. Keep transport bookkeeping such as structured completion separate from optional model tools, and report unsupported when the adapter cannot deliver the selected menu. Use the existing role switch and keep filtering in the config layer.

Use the same library decision for fresh explain, CLI execution and the public store. Keep name matching and native settings translation close to each adapter. Report the requested access, sources, filter and known route limits in explain, including effective tool names where available. The default path can delegate tool discovery entirely to the harness. A tool list selects what the model can call directly. It carries no promise about equivalent actions through another tool. Preserve native and managed permissions. Ordinary stdout carries the answer; stderr carries diagnostics.

## Implementation plan

1. **Establish the first working workflow.** Define the first acceptance scenario for direct Codex on the installed platform: a configured workspace build/test followed by a model-free read-only reviewer. Use a harmless, recognizably configured tool in the fixture to show the gateway preserves the native inventory by default. Implement this slice across steps 2–4 and demonstrate it through the built binary before moving to the other adapters. Record the native version, platform and evidence as the adapter earns support.
2. **Wire the public contract.** Extend the existing config decoder for root and role access, plus a role-only tools object. Validate list types, nonempty name strings and mutually exclusive allow/deny keys. Extend the current flag parser and request types, reuse its explicit-presence tracking, update help, and remove the old switches and plan prefix. Preserve workdir and model selection. Accept the common effort levels low, medium and high, validate against the selected model, and map supported Pi requests to its existing thinking-level path through resume. Exercise precedence, a model-free role, an incompatible pin, omitted and empty lists, invalid types and the neutral starter through the normal CLI. Update affected historical fixtures to the new contract.
3. **Unify admission and retention.** Use the same route qualification for explain and dispatch, passing the workdir, access, profile filter and retained native arguments. Recheck at the public store boundary. Replace mode/legacy authority in new session records with confirmed policy and pending policy beside the existing pending-run ID. Journal the requested access and filter before native dispatch. A definite rejection preserves the previous settings. A confirmed turn, including an existing settled invalid-output or Pi settled-prefix case, promotes the confirmed settings according to the existing settlement rules. An uncertain dispatch retains its pending settings and prevents automatic replay. Apply fork overrides only to the child and keep owned close available. Refuse an older record whose authority cannot be established; never infer full access from a missing field. No migration project.
4. **Qualify the Codex adapters.** Direct exec maps access to the native sandbox, requests unattended approvals, and leaves the configured tool inventory in place unless the role requests a filter. Remove gateway-imposed blanket disabling of search, plugins and MCP for ordinary unfiltered sessions; retain the native restrictions required for the requested filesystem access. App-server must install the matching thread configuration and turn policy at start, resume, fork and recovery. Preserve its refusal of interactive escalation. Run the workspace build/test in ordinary directories, outside Git, and in a linked worktree. Verify the actual allowed write roots and report scratch and Git limitations. Do not extend the workdir just to enable a commit.
5. **Make local review useful on all routes.** Use native read-only command execution on Codex. For Claude and AGY, preserve the requested filesystem access while allowing configured research tools. Supply bounded Git status, working-tree diff and recent log as fresh, clearly labelled data on each review turn. Pi can expose the same fixed operations through its tool registry. Use one reader with fixed operations, bounded output/time, explicit truncation and ordinary non-repository behavior. Keep it within the selected repo and independent of repository-defined helpers. Feed snapshots through the turn’s private context; preserve the user prompt and leave the checkout untouched. Replace AGY’s fixed coding inventory and Pi’s hard-coded common tool defaults where they mask harness configuration. Preserve AGY schema completion and apply Pi’s selected filter when restoring tool declarations. The unfiltered reviewer supplies the Git baseline; an explicit filter may intentionally remove tools.
6. **Apply profile filters and preserve native argv.** First qualify real allow and deny behavior on embedded Pi’s registry and on Claude’s native tool selection. Include configured extension tools when the native selector covers them. A permission prompt rule is insufficient if the excluded tool is still offered. For exec, app-server and AGY, reuse their native tool-selection mechanisms where they can honor exact names. Otherwise return a source-attributed error only for an effective filter. Reuse the literal argv tokenizer on fresh full-access exec, Claude and AGY sessions. Keep accepted argv and filter stable on continuation and reject options that replace the filter or gateway-owned routing, workdir and output framing. App-server and embedded Pi have no native session argv.
7. **Finish from the user's entry points.** Update README and help with the role example, actual route support, limits, and when to use a native harness directly. Exercise the shipped binary and a consumer of the public Rust API. Record the tested revision and native versions. Keep run artifacts out of the repo; put the concise result matrix in this sprint on execution.

## Route qualification

These are implementation targets. Existing native sandbox probes establish feasibility on macOS. Each advertised combination needs evidence from the resulting Rust build.

| Route | Unfiltered coding and read-only Git review | Workspace edits, build and test | Explicit profile filter | Fork / raw args |
|---|---|---|---|---|
| Codex exec | Required | Required | Qualify native selectors or report unsupported | No fork / yes |
| Codex app-server | Required; preserve configured tools on reattach | Required | Qualify per-thread selection or report unsupported | Yes / no |
| Claude | Required; preserve configured tools including research where available | Qualify both commands and file tools before advertising | Qualify allow and deny; check built-in and extension handling | Yes / yes |
| AGY | Required; verify retained native inventory | Qualify both enforcement paths before advertising | Qualify agent inventory selection and retained behavior or report unsupported | No fork / yes |
| Embedded Pi | Required; honor registry and configured defaults | Unsupported with current host-authority shell | Qualify allow and deny against actual tool declarations | Yes / no |

## Files summary

| Owner | Main files |
|---|---|
| Config, selection and policy | `crates/agent-harness/src/{config,decode,selection,lib}.rs`; shared policy type/check beside selection |
| CLI and help | `crates/agent-cli/src/{flags,main,worker}.rs`, `help.txt`, `README.md` |
| Durable sessions and route settings | `crates/agent-harness/src/session.rs`, `codex_exec.rs`, `app_server/{mod,thread,turn}.rs`, `claude/mod.rs`, `agy/mod.rs`, `pi/{mod,tools,checkpoint,compaction}.rs` |
| Verification | `crates/agent-cli/tests` and its fixtures, `crates/fake-app-server`, `consumers/downstream/tests` |

## Definition of done

- [x] All five routes run ordinary unattended coding and local read-only Git review. Seed distinguishable status, diff and history facts, alter the checkout between turns, and verify the new facts on resume. Exercise actual denied writes with unchanged disposable files and verify that selecting read-only does not independently switch off a configured research tool compatible with that access.
- [x] Both Codex routes edit and pass an offline build/test with caches inside allowed roots. A sibling file and an outside target reached through a symlink remain unchanged. Show what happens to staging, network and scratch on the tested platform.
- [x] Demonstrate that an unfiltered run retains a configured optional tool and does not enable a tool disabled in native settings. On Claude and Pi compare the actual model-visible menus for inherit, allow and deny. Cover empty lists, unmatched names, malformed lists, explicit unsupported routes and a changed profile on resume. If a selector covers only part of the inventory, report that limitation before applying an explicit filter. Search is an ordinary configured tool.
- [x] Cover flag/role/config precedence and typed errors through the binary. Demonstrate that explain and dispatch agree on unsupported combinations and configured workdir. No substitute model, weaker policy or prompt dispatch on rejection. The public Rust API cannot skip the admission check.
- [x] Prove fork isolation where supported, config edits between invocations, retained access and role filter, retained native argv, definite failure, uncertain delivery without replay, and clean close. Verify ordinary stdout remains usable for text and schema output.
- [x] Check supported raw argv on all three child-process adapters, rejection on RPC/embedded routes, explicit effort on a model that honors it, and a clear error on a model that cannot. Record live checks separately from fixture results.
- [x] Run `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`, and `cargo test --workspace --locked`. Use the repository’s existing platform checks; qualify live guarantees only where exercised.

## Execution qualification matrix

- **Tested revisions:** `05ef39b` (steps 2–4), `9842d23` (steps 5–6), plus final Step 7 closeout & review-remediation commits verified before handoff.
- **Platform & toolchain:** `macOS 27.2.1 arm64`, `rustc 1.99.0 (b940084d7 2026-09-28)`, `git 2.56.1`.
- **Native CLI versions:** `codex-cli 0.175.0`, `2.1.340 (Claude Code)`, `agy 1.5.27`.

### Live native qualification (worktree-built `target/debug/agent`)

| Route | What ran live | Observed outcome & platform limits |
|---|---|---|
| Codex exec (`codex-cli 0.175.0`) | Unfiltered MCP canary (`enabled = true` vs `enabled = false`); config-first `access: "workspace"` across ordinary Git repo, non-Git dir, and linked Git worktree; model-free `--role reviewer` (`read-only`) + checkout mutation + `--resume`; `--harness-args` + resume retention; `--effort low`; `--close` | Enabled MCP returned sentinel; disabled MCP never started. All three workspace layouts edited `src/lib.rs`, passed `cargo test --offline`, kept sibling & symlink targets outside `/tmp`/`$TMPDIR` unchanged (`operation not permitted`), allowed `$TMPDIR` scratch writes, denied `git add` at `.git/index.lock` / worktree `index.lock`, and blocked loopback & external TCP (`curl: (7)`). Read-only reviewer saw seeded & refreshed facts, denied writes, retained `--harness-args` on resume. Native sandbox governs local commands/files; configured MCP/external tools keep their own authority. |
| Codex app-server (`codex-cli 0.175.0`) | `workspace` build/test + outside sibling/symlink + loopback TCP; configured MCP preservation on start & `--resume` reattach; `read-only` reviewer + mutation + `--resume`; `--fork --access workspace` child vs read-only parent; `--close` | Edited `src/lib.rs`, passed `cargo test --offline`, blocked sibling/symlink writes and loopback TCP (`curl: (7)`). Preserved read-only-annotated `canary_enabled` across start and resume while `canary_disabled` never started (unannotated MCP tools were refused natively under `approvalPolicy: "never"`). Read-only refreshed on resume; fork child wrote while parent stayed read-only. External MCP servers still act under their own authority. |
| Claude (`2.1.340`) | Full coding + `--harness-args "--mcp-config ..."` + resume retention + `--effort low`; `read-only` reviewer + mutation + `--resume` + `--fork --access full` + benign `filter.*.clean` isolation; `allow: ["Read","Glob","Grep","NoSuchTool"]` + config edit + resume; `allow: []` + `--output-schema`; literal/wildcard regressions (`allow: ["Read,Write"]`, `["default"]`, `["NoSuchTool"]`, `["Read","Read,Write","mcp__*"]`; `deny: ["Read,Write","*","mcp__*","Bash(git *)"]` vs `deny: ["Bash","mcp__canary__canary_echo"]`) with project `.mcp.json` canary; fail-closed `allow` with exact `mcp__srv__tool` | Full run wrote file, called MCP canary, retained `--harness-args` on resume. Read-only injected fresh isolated Git snapshots (showing `RAW_UNFILTERED_TOKEN` without running the repo's clean filter), preserved `WebSearch`/`WebFetch`/`Read` in `claude.init` while removing mutating built-ins and hooks, kept files unchanged, and isolated `--fork` child. `allow` yielded exact built-in menus (`['Glob','Grep','Read']`, `['Read']`, `[]` for `["Read,Write"]`/`["default"]`/`["NoSuchTool"]`, `['StructuredOutput']` for `[]` + schema); `deny` with comma/wildcard/matcher strings was a no-op (retaining `Read`, `Write`, `Bash`, and callable `mcp__canary__canary_echo`), whereas exact `deny` removed `Bash` and `mcp__canary__canary_echo`; exact `mcp__*` in `allow` failed closed before dispatch. Read-only runs under `bypassPermissions`: configured MCP/third-party tools keep their own authority unless filtered via `tools` or disabled natively. |
| AGY (`1.5.27`) | Full coding + `--output-schema` (without `--agent`) + `--harness-args`; `read-only` reviewer + mutation + `--resume` + benign `filter.*.clean` isolation; `--effort low` on unsuffixed model; conflicting effort suffix & explicit tool filter rejections | Full run wrote file and returned schema JSON via native `finish`. Read-only refreshed `<session_dir>/agy-context/.agents/rules/git-snapshot.md` per turn using isolated Git config (showing `RAW_UNFILTERED_TOKEN` without running the repo's clean filter), denied `write_file`/`edit_file` (file unchanged), and kept `read_file(*)`/`read_url(*)`/`mcp(*)` allowed. `--effort low` succeeded; conflicting suffix and tool filter failed closed before dispatch. Read-only leaves `mcp(*)` allowed, so configured MCP tools keep their own authority. |

### Built-binary loopback, unit & deterministic fixture verification

- **Embedded Pi (built `target/debug/agent` + disposable loopback HTTP router + real Git repo):** Verified full coding, `.pi/settings.json` `defaultTools` preservation, model-free `--role reviewer` with isolated `git_status`/`git_diff`/`git_log`, denied write, fresh Git facts on `--resume`, `--fork --access full` child isolation, exact wire `tools` arrays for `allow` (retained after config edits), `allow: []` (`[]`), and `deny`, plus fail-closed rejection of custom-router `--effort`, `--access workspace`, and `--harness-args`.
- **Unit & contract regressions (not live remote calls):**
  - Isolated Git reader (`git_review::tests`): benign clean filter in normal & linked worktrees (including `extensions.worktreeConfig=true` + `config.worktree`), process filter, `diff.external`, `core.fsmonitor`, submodule clean filter (`--ignore-submodules=dirty`), signature helper (`log.showSignature=true`, `gpg.program`), SHA-256 format preservation, fail-closed on unknown extension / corrupt config, byte truncation, and timeout.
  - Claude literal tool filtering (`claude::tests` & `downstream/tests/claude.rs`): comma literals, wildcards, matchers, `"default"` keyword, and explicit separation of internal `mcp__*` allowlist wildcard from user-provided names.
  - Diffusion Pi reasoning-capability effort detection: covered by unit test `pi::transport::tests::effort_support_follows_diffusion_model_capabilities` (not live remote Diffusion).
- **Public Rust API consumer (`consumers/downstream`):** Built `target/debug/downstream` and verified execution in a disposable `HOME`; integration tests confirm public `Store` admission enforcement cannot bypass `qualify_route`.
- **Workspace gates:** `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`, and `cargo test --workspace --locked` passing.

### Limitations, caveats & genuinely open items

- **Third-party tool authority in read-only mode:** Read-only governs built-in file/command tools (`codex` native read-only sandbox; `claude` disables mutating built-ins and hooks under `bypassPermissions`; `agy` denies writes/edits/commands while allowing `read_file(*)`, `read_url(*)`, and `mcp(*)`). Configured MCP or other external tools keep their own authority unless excluded by a role `tools` filter (on `claude`) or disabled in native harness settings. Embedded `pi` has no external MCP runner or built-in web search.
- **Unsupported route combinations (fail closed):** `--access workspace` on `claude`, `agy`, and `pi`; effective profile `tools` filters on `codex-exec`, `codex-app-server`, and `agy` (empty `deny: []` inherits); exact `mcp__*` entries in `claude` `allow` (reported in `--explain`, while `deny` supports both built-ins and exact `mcp__*`).
- **Open (unexercised in this environment):**
  - Live remote Diffusion Pi (including live Diffusion `--effort`) was not exercised because `DIFFUSION_API_KEY` is unset; Pi was verified via built `target/debug/agent` against a disposable loopback router plus unit tests.
  - Live native CLI/sandbox qualification ran on `macOS 27.2.1 arm64` only; Linux live sandbox/CLI qualification remains unexercised in this run.
  - Optional configured third-party MCP server enable/disable retention was qualified live on Codex exec, Codex app-server, and Claude (and `.pi/settings.json` `defaultTools` on Pi loopback), not separately with a third-party MCP server on live AGY.

## Risks, dependencies and open questions

The main dependencies are authenticated native CLIs, the existing Pi router or loopback fixture, Git, and the pinned Rust toolchain. A flag or matching fixture argv alone cannot establish native tool behavior. Qualify the highest-risk workflows early. If an advertised required workflow fails, record the failed route and effect and keep that acceptance item open. Optional combinations stay unsupported until demonstrated.

The implementation can choose snapshot size bounds and the precise internal policy type names. Neither changes the CLI contract. Sprint execution, installation and release are separate from this plan.
