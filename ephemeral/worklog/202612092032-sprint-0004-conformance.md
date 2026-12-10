# Sprint 0004 conformance repair

decision: The shared supervisor owns signal delivery until it reaps the native leader. Antigravity uses bounded stdout and stderr drains after the terminal envelope. A surviving pipe holder leaves the run pending and close reports release unconfirmed. The fixtures delay the result until the leader has been reaped and prove that the descendant survives the return.

decision: Process exit after spawn without an authoritative result is ambiguous even before init. A verified init acknowledges delivery in memory before the checkpoint write, while steering still requires a successful checkpoint. A terminal result must match this invocation's verified init before it can settle or advance queued steering.

friction: The parallel downstream fork fixture observed a transient busy lease after Antigravity rejected an unsupported fork. The rejected fork never maps its acquired lease to a native child. It now unlocks explicitly, as does successful close.

friction: The resultless after-reap fixture initially wrote its witness immediately before exiting. Under parallel load a descendant still held a pipe past the drain bound, obscuring the resultless path. The fixture now closes both pipes before publishing the witness.

friction: The Claude steer fixture used a timing assumption after the requesting process started. Add a status event as a deterministic witness, so the caller observes the actual request boundary before proceeding. One unbounded fixture experiment ran outside the intended process lifetime. Keep subsequent resource checks modest, close test-owned subprocesses and wait for them explicitly, and log owned PIDs before cleanup.
