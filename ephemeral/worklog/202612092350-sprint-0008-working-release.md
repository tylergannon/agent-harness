# Sprint 0008 working Rust release

- correction: Qualify the normal Rust workflows. Keep practical reuse from Go without making exact matching, migration, or large synthetic cases release requirements.
- decision: After the first Pi turn records an executed mutation and its complete batch, a definite router failure can leave the session ready for manual resume. Retain the original failed turn, fence incomplete journal or loadout state, and avoid automatic retry. A rejected tool receipt does not establish that a mutation ran. Existing retained sessions keep their last confirmed mode.
- friction: The Claude stale-rejection witness intermittently observed Busy after turn return. A fork-before-exec copy reproduces the transient lock without dispatch. The witness requires refusal on every attempt and eventual Pending, while production keeps the lock semantics.
- friction: A launch-time Pi steering file can be consumed before the first network request. A useful live-steering witness publishes after the first request body arrives and checks the follow-up provider request and CLI receipt.
- doc_bug: The README still described sessions as unimplemented. The quick start now shows the local release command, usable home config and the actual session lifecycle.
