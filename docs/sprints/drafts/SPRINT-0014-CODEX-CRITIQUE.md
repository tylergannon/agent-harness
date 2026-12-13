# codex critique

## claude

### Keep

Keep one Zig module with a public typed facade and internal reflection and `std.json`. The shared shape validator, offline `zig build check` in Debug and ReleaseSafe, and structural fixture comparer directly serve the sprint. Preserve all seven round trips and eleven rejections, the testing-allocator demo that destroys scratch and overwrites the input before reading the result, and compile-fail tests that name the type and field. Keep provider names extensible, document the three ownership and concurrency promises, and describe Zig in the feature grid as foundations in development with no usable route.

### Fix

Correct the discriminator proposal. Both Batch and Config use `!kind`. Config’s `pet` branches require it at Polytype `fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2`, `examples/optionality/jsonschema/Config.json:43–79`. If `type` becomes the default, configure both fixtures explicitly and add a fixture that exercises the default. Accept `{"events":[]}` and reject missing and null `events`. Document explicit null rejection for omittable fields as matching Polytype’s `optionality.go:15–46`. Document integer spelling and range as decoder restrictions beyond the fixture schemas. Give every added shape a repository-local fixture and reserve Polytype claims for shapes compared against upstream fixtures.

Make ownership and failure behavior precise before committing to the facade. A generic result allocator leaves partial allocations with an unclear release path when a later field fails. Specify who reclaims them, how `Owned(T)` transfers ownership and is released once, and whether a failed decode can leave storage in a caller arena. Sweep every exposed decode path across scratch and result allocations. The pinned `lib/std/json/static.zig:19–55` has no nesting limit, so specify the bounded token pre-scan and test at the cap and one step beyond it. Define when diagnostics can report a field path, when parser errors get a byte offset, and how path truncation is signaled. Replace the memory multiplier estimate with a measured result if one is collected.

Specify the contract declarations before finalizing the codec’s shape set. Round-trip a complete resolved `Selection`, including access and tool filters, through both plain and typed requests. Testing the access enum alone misses fields a projection could drop. Use Rust `selection.rs:65–94` as behavioral evidence and explain the Zig representation. Make invalid schema publicly representable and test it alongside invalid output with the retained completed result, definite failure, and uncertain delivery. Choose usage and cost representations before deciding whether extra numeric shapes are needed.

Make decision gates task-specific. The comparer and probe regression tests can proceed while CI and Rust record naming are open. Resolve the conflicting Bob-only and Justfile instructions, keep cancellation to the written convention, and defer deadline semantics and provider wire parsing. The pinned `lib/std/Build/Step/Compile.zig:218` already exposes `expect_errors`, so use it for the compile-fail checks.
