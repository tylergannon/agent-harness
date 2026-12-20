# Lexical workflows and typed turns

The archived `Workflow(Driver, Sink)` ties sessions and context to a run. Its public example shows the shortest path through a prose turn.

- Instantiate the workflow, initialize a run, defer deinitialization, set root context, prompt a role and finish explicitly. The run borrows the driver and sink and copies role bindings. `src/workflow/root.zig:L3-L12` `src/workflow/core.zig:L71-L103`
- Bind access explicitly. A role defaults to ten minutes of inactivity, with `null` unlimited. Each session can override the run workdir. `src/workflow/types.zig:L23-L57`
- Close each child before `run.finish`. A deferred close in the same block as `finish` fires after the run closes its children and panics with `ScopeEnded`. The demo confines the defer to a helper. `src/workflow/core.zig:L142-L149` `src/workflow/core.zig:L408-L453` `examples/workflow_demo.zig:L180-L189`
- Supply dynamic values through single-write `set` or `setJson` and shadow in children. Names, keys and prompt text have compile-time checks. `src/workflow/core.zig:L256-L295` `src/workflow/core.zig:L301-L342` `src/workflow/core.zig:L1123-L1135`
- Render visible keys as outermost-first sections, keeping the nearest binding. Filters narrow context. Unknown named keys panic and oversized prompts return `PromptTooLarge` before dispatch. `src/workflow/types.zig:L59-L81` `src/workflow/core.zig:L927-L973`
- Trace a warm session through `TurnRef`. The active descendant supplies context while the session keeps its owner path. Busy or out-of-scope use panics. A required journal write precedes generation advancement. `src/workflow/types.zig:L113-L124` `src/workflow/core.zig:L646-L674`
- Use `generate(T)` for schema forwarding and local decoding. Settlement records usage and latches uncertainty first. Resource errors propagate immediately. `src/workflow/core.zig:L515-L547` `src/workflow/core.zig:L752-L763`
- Repair rejected wire output only on accepted, uninterrupted, certain and continuable turns. Three attempts total share a generation. Each retry requires a rejection row. `src/workflow/core.zig:30` `src/workflow/core.zig:L549-L556` `src/workflow/core.zig:L765-L771` `src/workflow/core.zig:L797-L819`
- Turn scratch ends with the call. Results default to run lifetime. For loops, supply `result_alloc` and remember that detail paths still reference run storage. `src/workflow/core.zig:L688-L697` `src/workflow/core.zig:L773-L790` `src/workflow/core.zig:L849-L860`
- Mark scope failure explicitly. Closing blocks cancellation and unwinds children and sessions in reverse under one deadline. Inspect release errors separately. Omitting `finish` records an aborted run. `src/workflow/core.zig:L395-L443` `src/workflow/core.zig:L577-L599` `src/workflow/core.zig:L127-L173`
