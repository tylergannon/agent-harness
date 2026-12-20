# Author and critic review

The archived demo runs one review function against scripted responses or a local Codex CLI. The tests supply assertions for each stage.

- Start with `reviewWorkflow`. Set a brief and tone, open an author, draft, then enter a review scope and defer its close. `examples/workflow_demo.zig:L33-L50`
- Shadow the tone and ask the critic for a typed `Review`. Approval ends the round. Otherwise pass just the JSON critique and tone to the warm author. `examples/workflow_demo.zig:L52-L78`
- Compare `--mode tape` and `--mode live` with the same read-only roles. Only the default evidence directory is cleared. Live resolves Codex home from the flag, environment or home directory. `examples/workflow_demo.zig:L136-L177`
- Follow the four scripted responses through one malformed verdict, repair and revision. The journal check expects three completed turns and one rejection. `examples/workflow_demo.zig:L218-L242` `examples/workflow_demo.zig:L279-L292`
- Check result lifetime before reusing `runOnce`. It defers run destruction and returns an `Outcome` with run-owned slices. The tests demonstrate survival across child close and a caller arena override. `examples/workflow_demo.zig:L180-L196` `tests/workflow_test.zig:L234-L256`
- Compare exact prompt sections and journal provenance for each filter, then check that the second author turn keeps its root session while using the child scope. `tests/workflow_test.zig:L187-L213` `tests/workflow_test.zig:L294-L307`
- Rehearse recording and replaying a repair. Both attempts contribute usage. A non-continuable session stops repair and allocation failure also preserves billing. `tests/workflow_test.zig:L636-L688` `tests/workflow_test.zig:L431-L448` `tests/workflow_test.zig:L469-L479`
- Test dispatch barriers with a tight prompt budget or read-only journal. Check exclusive creation and cleanup after failed initialization separately. `tests/workflow_test.zig:L526-L542` `tests/workflow_test.zig:L563-L582` `tests/workflow_test.zig:L737-L773`
- Linux fake Codex tests cover per-session flags, inactivity timeout, reverse teardown with failed releases and cancellation after a step starts. `tests/workflow_test.zig:L310-L368` `tests/workflow_test.zig:L585-L633` `tests/workflow_test.zig:L775-L831`
