> Astra 6.3 reviewing Fable’s generic proposal through the Zig harness. See the [synthesis](SPRINT-0022-MERGE-NOTES.md) for decisions against the actual project.

# Cross-Review of the `mdl` Sprint Plan

## Overall Assessment

The proposal has a strong architectural foundation, particularly the pure resolver and offline explanation trace. Its main weaknesses are ambiguous selection semantics, excessive configuration scope, and insufficient time allocated to proving interoperability with real providers.

## What to Keep

- **Pure resolution function** with explicit inputs and deterministic results.
- **Ordered resolution trace** shared by execution and explanation.
- **Provider-independent model catalog** with canonical identifiers.
- **Table-driven precedence tests** covering competing selection sources.
- **Offline guarantee** enforced through architectural separation and automated tests.
- Pinned Zig toolchain and atomic persistence.

## What to Change

### Selection semantics

The current precedence allows an inherited environment variable to unexpectedly change an existing conversation. Introduce named roles such as `reviewer`, `planner`, and `writer`, alongside defaults supplied by calling applications.

Recommended precedence for new conversations:

| Priority | Source |
|---|---|
| 1 | Explicit `--model` |
| 2 | Explicit named role |
| 3 | Environment override |
| 4 | Caller-supplied default |
| 5 | Project configuration |
| 6 | User configuration |
| 7 | Built-in default |

Treat continued conversations separately. An immutable saved conversation retains its original provider and exact model version. Reject conflicting selections with an actionable error and offer `--fork` to create a new conversation.

This removes the ambiguity surrounding temporary overrides and permanent repinning.

### Version pins

Distinguish floating aliases, model families, and exact version identifiers. Resolve aliases when creating conversations and persist the resulting provider-qualified version. Never silently substitute an unavailable pinned version.

The explanation should display both the requested selector and resolved identity, including the winning source and rejected candidates.

## What to Cut or Defer

- `--repin` and temporary continuation overrides.
- Custom TOML parser development.
- Edit-distance suggestions.
- Catalog updates and permissive unknown-model handling.
- Full configuration CRUD.
- Project-level model restrictions.

These features consume time better allocated to correctness and integration.

## Revised Implementation Order

| Days | Deliverable |
|---|---|
| 1–2 | Selection contract, roles, version pins, test matrix |
| 3–4 | Pure resolver, configuration loading, offline explanation |
| 5–6 | Two provider adapters and initial live calls |
| 7–8 | Immutable conversations and explicit forking |
| 9–10 | Integration testing, failure cases, documentation |

## Proof With Real Models

Use two independently operated providers, subject to model availability and account access.

- **OpenAI:** `gpt-4.1-mini-2025-04-14`
- **Anthropic:** `claude-sonnet-4-20250514`

Demonstrate default selection, named-role selection, explicit overrides, version persistence, conflicting continuation rejection, and cross-provider forking with explicit consent to transfer history.

Verify provider response metadata against the resolved identity. Model-generated self-identification is unreliable.

Repeat each resolution offline without credentials and compare its trace against recorded live results.

## Final Recommendation

Approve with reduced scope. Make deterministic selection, immutable conversation identity, and verified execution across two providers the sprint's acceptance criteria. Treat live provider integration as an early feasibility milestone and reserve the final day for verification.
