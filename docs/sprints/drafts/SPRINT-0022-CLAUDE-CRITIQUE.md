> Fable 5.2 reviewing Astra’s generic proposal through the Zig harness. See the [synthesis](SPRINT-0022-MERGE-NOTES.md) for decisions against the actual project.

# Cross-Review: `astra` Proposal

## Verdict
The proposal is sound and feasible in two weeks, but it is a single-provider design, and its continuation rule is the weakest part. Keep the resolver core and the offline boundary; cut or rework the mutable conversation model and the one-vendor demo.

## Keep
- **Pure resolver shared by live and explain paths.** `--explain` exits before the network client or credentials load, which is the right boundary.
- **Canonical IDs persisted with conversations.** Later alias edits cannot alter a saved session.
- **Failed switches leave metadata unchanged**, with no silent fallback on model retirement.
- **Atomic config writes** and table-driven precedence tests.
- **Pin above environment.** Their order (flag, pin, env, config) is safer than putting env above the pin: a stray exported variable should not hijack a thread. I would adopt this over my own ordering.

## Cut or Change
- **Silent re-pin on override.** A one-off `-m fast` permanently changes the conversation, which contradicts the stated principle that users always know which model answers next. Make overrides per-turn, or require an explicit flag to persist.
- **ZON config.** It suits Zig but is unfriendly to hand-editing and to other tools; this is a matter of taste, so keep it only if the parser saving matters.
- **`astra models` and conversation-retention questions.** Defer both; neither proves selection.
- **Single provider adapter.** See below.

## Gaps
- **No provider dimension.** Model IDs have no provider namespace, so the resolver cannot say which credentials or endpoint a model needs. Add `provider/model` canonical IDs now; retrofitting changes the saved-conversation format.
- **No project-level config**, deferred to an open question. It is the commonest team use case and cheap once the layering exists.
- **Demo proves little.** Two models from one vendor exercise one adapter and one auth path. Use two providers, with one model each, and confirm the provider-reported model ID in each response.
- **Ordering.** Provider integration lands on days 8–10, so auth and error-shape surprises arrive last. Move a thin live call to phase 1 as a spike.

## How the Four Concepts Change the Design
- **Named role.** Replace flat aliases with roles (`fast`, `review`) that config layers bind to models. The conversation stores the role and the resolved ID, so explain can show both.
- **Caller defaults.** When another tool invokes the CLI, it needs a layer below the user's explicit flag but above user config. Add a `--default-model` flag for it, distinct from `--model`.
- **Version pins.** Distinguish a floating ID (`fable`) from a pinned one (`fable-5.2`). Conversations always store the pinned form, and explain flags floating entries in config.
- **Immutable saved conversation.** If records are append-only, switching models forks a new conversation that references its parent instead of mutating the pin. This removes the re-pin question and the failed-switch rollback case, and makes each thread's model a fixed fact.

## Recommended Merge
Take their precedence order and resolver, and add provider-qualified pinned IDs, roles, a caller-default layer and fork-on-switch. Fund it by dropping `models`, and demo across two providers.
