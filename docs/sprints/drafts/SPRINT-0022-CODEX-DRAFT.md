> Independent design exercise through Zig agent, Astra 6.3. The model received a generic question without repository access. The proposed names, defaults and scope are hypothetical. See the [synthesis](SPRINT-0022-MERGE-NOTES.md).

# Overview

Build a Zig command-line tool called `astra` that makes selecting an AI model predictable, convenient, and transparent. Users should be able to choose a model for a single request, establish persistent defaults, and continue conversations without accidentally switching models.

The sprint covers model resolution, configuration, conversation persistence, offline diagnostics, and a working integration with one model provider.

**Sprint duration:** Two weeks.

**Design principle:** Users should always be able to determine which model will answer their next request and why.

# Use Cases

| User intent | Command |
|---|---|
| Use the default model | `astra "Explain recursion"` |
| Select a specific model | `astra --model astra-6.3 "Review this code"` |
| Use a short alias | `astra -m fast "Summarize this"` |
| Save a default | `astra config set model fable-5.2` |
| List configured models | `astra models` |
| Continue the last conversation | `astra --continue "Give an example"` |
| Switch models during a conversation | `astra --continue -m fast "Simplify it"` |
| Inspect model selection offline | `astra --explain` |

A developer might use a lightweight model for routine questions and explicitly select a more capable model for difficult debugging sessions.

# Architecture

## Model resolution

Implement a deterministic resolver with the following precedence, highest first.

1. Explicit `--model` or `-m` argument.
2. Model saved with a continued conversation.
3. `ASTRA_MODEL` environment variable.
4. User configuration.
5. Built-in default.

New conversations inherit the resolved model. Continued conversations retain their previous model unless explicitly overridden. A successful override becomes the conversation's new model. Failed requests leave conversation metadata unchanged.

## Configuration

Store user preferences in `~/.config/astra/config.zon` using Zig Object Notation.

```zig
.{
    .model = "astra-6.3",
    .aliases = .{
        .fast = "fable-5.2",
        .deep = "astra-6.3",
    },
}
```

Resolve aliases before making requests. Persist canonical model identifiers with conversations so subsequent alias changes cannot silently alter existing sessions.

Keep provider credentials in environment variables.

## Offline explanation

The `--explain` option runs the same resolver used for live requests, then exits before initializing the network client or loading credentials.

```text
$ astra --continue --explain

Selected model    fable-5.2
Selection source  saved conversation
Environment       astra-6.3 (overridden)
User default      astra-6.3 (overridden)
Network activity  none
```

Clearly distinguish local configuration validity from remote model availability.

# Implementation Plan

### Phase 1 — Selection foundations (Days 1–2)

- Establish the Zig project and command parser.
- Define model identifiers, aliases, and resolution results.
- Implement precedence rules with table-driven tests.

### Phase 2 — Configuration (Days 3–4)

- Implement configuration loading, validation, and atomic writes.
- Add configuration commands and model listing.
- Handle malformed configuration and unknown aliases.

### Phase 3 — Conversations and diagnostics (Days 5–7)

- Persist conversation history and canonical model identifiers.
- Implement continuation and explicit switching.
- Add offline explanations with selection provenance.
- Verify that diagnostic execution performs no network operations.

### Phase 4 — Integration and demonstration (Days 8–10)

- Connect one provider through a small adapter.
- Exercise authentication and provider error handling.
- Complete integration tests, documentation, and manual acceptance testing.

# Files Summary by Responsibility

| File | Responsibility |
|---|---|
| `build.zig` | Build and test targets |
| `src/main.zig` | Application lifecycle |
| `src/cli.zig` | Argument parsing |
| `src/model.zig` | Model identifiers and resolution |
| `src/config.zig` | Configuration persistence |
| `src/session.zig` | Conversation storage |
| `src/explain.zig` | Offline diagnostics |
| `src/provider.zig` | Live API requests |
| `tests/selection.zig` | Selection and continuation scenarios |
| `README.md` | Usage and configuration examples |

# Definition of Done

- All precedence combinations have automated coverage.
- Configuration survives application restarts.
- Continued conversations preserve model identity.
- Failed switches preserve the previous selection.
- Offline explanations work without credentials or connectivity.
- Invalid inputs produce actionable errors.
- Two real models complete the manual demonstration.

## Manual demonstration

Use GPT-4.1 and GPT-4.1 mini, subject to provider availability and account access.

```bash
astra config set model gpt-4.1-mini
astra --explain
astra "Explain binary search"
astra --continue -m gpt-4.1 "Prove its correctness"
astra --continue --explain
astra --continue "Show a Zig implementation"
astra --explain
```

Confirm that the continued conversation uses GPT-4.1 and a new conversation returns to GPT-4.1 mini. Disconnect networking and repeat both explanation commands.

# Risks and Mitigations

| Risk | Mitigation |
|---|---|
| Unexpected model changes | Persist canonical identifiers |
| Configuration corruption | Validate before atomic replacement |
| Unexpected API costs | Show selection before execution |
| Provider model retirement | Report errors without silent fallback |
| Diagnostic credential exposure | Exclude secrets from resolver inputs |

# Dependencies and Open Questions

**Dependencies**

- Pinned Zig toolchain and standard library.
- Writable configuration and conversation directories.
- Provider credentials and access to two models for live testing.

**Open questions**

- Which model should ship as the built-in default?
- Should future releases support project-specific defaults?
- Should model switching warn about incompatible context limits?
- How long should local conversation history be retained?
