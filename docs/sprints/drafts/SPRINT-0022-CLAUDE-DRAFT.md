> Independent design exercise through Zig agent, Fable 5.2. The model received a generic question without repository access. The proposed names, defaults and scope are hypothetical. See the [synthesis](SPRINT-0022-MERGE-NOTES.md).

# Sprint Plan: `mdl`, a model selector CLI in Zig

## Overview
`mdl` resolves which AI model a command should use, from flags, environment, conversation state and config files. This sprint delivers selection, layered configuration, and an offline `--explain` that shows why a model was chosen without touching the network.

## Use Cases
1. **One-off override:** `mdl run -m fable "…"` uses Fable 5.2 for a single call.
2. **Project default:** a repo pins `astra-6.3`, so everyone on the project gets the same model.
3. **Personal default and aliases:** `fast` and `smart` map to concrete model IDs in user config.
4. **Continued conversation:** `mdl run -c <id>` keeps the model the conversation started with.
5. **Debugging:** `mdl --explain -c <id> -m fast` prints the winner, every candidate layer and why each lost.
6. **Scripting:** `mdl resolve --json` emits the resolved ID for other tools.

## Architecture
**Precedence, highest first:**
1. `--model` flag
2. `MDL_MODEL` environment variable
3. Conversation pin (only with `-c`)
4. Project config (`.mdl.toml`, nearest ancestor)
5. User config (`~/.config/mdl/config.toml`)
6. Built-in default

**Continuation rules:**
- A conversation records its model at creation, so later changes to defaults never silently alter an existing thread.
- An explicit flag or env var on a continued conversation overrides the pin for that turn and prints a one-line notice.
- `--repin` makes that override permanent for the conversation.

**Resolution pipeline:** gather candidates, expand aliases, validate against the catalog, pick the winner, and return a `Resolution` (winner plus ordered trace).

**Offline boundary:**
- The resolver is a pure function over an input snapshot (args, env map, file contents, conversation record).
- `--explain` renders the trace and exits before any network module is reached.
- The catalog (IDs, aliases, families) is embedded at compile time, with optional additions from user config.

## Implementation Plan
**Phase 1: Core resolution (days 1–3)**
- Argument parser, catalog, alias expansion and the pure resolver with trace.
- Table-driven unit tests across the precedence matrix.

**Phase 2: Configuration (days 4–5)**
- Minimal TOML-subset reader, project file discovery and user config.
- `mdl config get|set|list`.
- Errors carry file and line.

**Phase 3: Conversations (days 6–7)**
- JSON conversation store under the state directory.
- Pin on create, override notice and `--repin`.

**Phase 4: Explain and polish (days 8–9)**
- Human and `--json` explain output.
- Unknown-model suggestions by edit distance.
- Test that fails if explain touches the network layer.

**Phase 5: Demo and hardening (day 10)**
- Manual demonstration, docs and bug fixes.

## Files Summary
| Responsibility | Files |
|---|---|
| Entry and argument parsing | `src/main.zig`, `src/cli.zig` |
| Catalog and aliases | `src/catalog.zig` |
| Resolution and trace | `src/resolve.zig` |
| Config loading and discovery | `src/config.zig`, `src/toml.zig` |
| Conversation store | `src/conversation.zig` |
| Explain rendering | `src/explain.zig` |
| Provider call (thin) | `src/provider.zig` |
| Tests and fixtures | `test/` |
| Build | `build.zig` |

## Definition of Done
- Every precedence pair is covered by a passing test.
- `--explain` output names the winning layer and its source file and line.
- `--explain` works with networking disabled and no credentials.
- Continuation behaves as specified, including the notice and `--repin`.
- An unknown model exits non-zero with a suggestion.
- The manual demonstration passes.

## Manual Demonstration
Run with real credentials:
1. Set the user default to `astra-6.3`, then run `mdl run "Which model are you?"` and confirm the provider-reported model ID.
2. Add a project `.mdl.toml` pinning `fable-5.2`, rerun and confirm the switch.
3. Start a conversation, change the project default, then continue it and confirm the pin holds.
4. Continue with `-m astra-6.3` and observe the notice, then continue without the flag and confirm the pin returns.
5. Repeat with `--repin` and confirm the change persists.
6. Disconnect the network and run `mdl --explain` for each scenario above, checking each trace against the observed behaviour.

## Risks and Mitigations
| Risk | Mitigation |
|---|---|
| Precedence surprises users | Explain trace, override notice and documented order |
| Embedded catalog goes stale | User-config catalog additions and pass-through of fully qualified IDs with a warning |
| TOML parser scope creep | Supported subset only, with unsupported syntax rejected clearly |
| Conversation store corruption | Atomic write-then-rename and a version field |
| Zig standard library churn | Pin the toolchain version in the build |

## Dependencies
- Pinned Zig toolchain.
- API credentials for two providers, needed for the demo only.
- No third-party libraries.

## Open Questions
- Should the environment variable outrank the conversation pin, or only the flag?
- Should `--repin` exist, or should switching models force a new conversation?
- Should project config be able to forbid certain models?
- Should a future `mdl catalog update` fetch model lists, and how would that preserve the offline guarantee?
