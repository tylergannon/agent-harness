# Agent Harness in Zig

## Three promises

1. **Allocate by lifetime.** Give temporary data a common owner, such as a turn or a workflow branch. Reclaim it together. Backing storage can outlive many uses, but no reference to the old contents survives a reset.
2. **Communicate by value.** Borrow read-only inputs for the duration of a call. Copy retained data into the receiver's buffer or allocator, or transfer ownership outright. Include the bytes behind slices. Give mutable application state one owner.
3. **Join before returning.** The operation that starts concurrent work waits for it on every exit path, including errors and cancellation. Cancellation asks workers to stop. Only after they finish can we release the state they use. Callbacks stay within the operation that invoked them.

Keep worker creation and synchronization in the concurrency implementation. Call out new concurrency boundaries, shared mutable state or changes in ownership in review. First ask whether a narrower API would remove the need.

## Example — parallel reviews

Suppose a future `fan_out` runs 100 reviews with four workers. Each worker can reuse a private scratch arena. Before resetting it, the worker publishes a self-contained result through a queue. The coordinator alone collects results in caller-owned storage and decides when enough reviews have succeeded.

At quorum, the coordinator stops dispatching and requests cancellation. It keeps draining and discarding late results so workers can finish, then joins them all. A useful test holds one worker open during cancellation and checks that the call waits for it and that accepted results remain readable after all scratch storage is gone.

## Practicing performance engineering

Model latency usually dominates a turn. Use local workloads to build systems programming skill where the effects are visible. For example, replay the same batch of provider events with fresh and reused arenas. Compare allocation counts and retained bytes after one unusually large event. That tradeoff can tell us how much capacity to keep.

Look for simple opportunities to lay out related data contiguously, align frequently accessed records and copy in bulk. Measure a specific effect before adding complexity for speed. Routine changes need no benchmark. Keep the ownership promises even when a faster representation changes how we store the data.
