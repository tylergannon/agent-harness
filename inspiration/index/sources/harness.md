# Run a raw turn without a session store

- Follow the two-turn example from fresh dispatch through warm resume and close. Each request declares access, and each report owns an arena. `tests/agent_harness_test.zig:L101-L157` `src/types.zig:L350-L380`
- Locate the public exports and the closed `AgentHarness` union. Only `codex_exec` dispatches here, despite the broader provider enum. Typed decoding belongs above this layer. `src/root.zig:L40-L56` `src/agent_harness.zig:L1-L8` `src/agent_harness.zig:L35-L41` `src/types.zig:L10-L24`
- For continuation ownership, borrow until the next turn or teardown, or clone home, thread and rollout into a longer-lived allocator. `src/agent_harness.zig:L69-L84` `src/types.zig:L86-L123` `tests/agent_harness_test.zig:L415-L458`
- Inspect all 11 event variants and their optional native references. The codec round trip checks that the type discriminator appears first. Session metadata lives outside the event. `src/events.zig:L31-L118` `tests/harness.zig:L179-L195`
- Implement inline `onEvent` with a void or boolean return. Copy retained strings during the callback. Returning false requests an abort. `src/events.zig:L1-L5` `src/events.zig:L149-L168` `tests/agent_harness_test.zig:461`
- For accounting, compare strict and lossy model limits, saturating token sums and optional costs. The failing allocator exercises clone and merge cleanup. `src/types.zig:L191-L211` `src/types.zig:L250-L273` `tests/harness.zig:L282-L319`
- Trace session and native ID checks, bounded UTF-8 repair and Codex argument ownership in the shared value layer. `src/types.zig:L411-L443` `src/types.zig:L445-L495` `src/types.zig:L506-L598`
- Distinguish an uncertain outcome from a rejected subsequent call. Closed and uncertain harnesses refuse further turns, while a zero idle budget can fail before dispatch. `src/types.zig:L276-L301` `src/agent_harness.zig:L86-L99` `tests/agent_harness_test.zig:319` `tests/agent_harness_test.zig:373`
