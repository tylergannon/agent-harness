# claude critique

## codex

### Keep

- **Scope discipline.** The exclusions restate the intent's list in full, and the README update says "no provider route or usable harness entry" (acceptance 10).
- **Limits before tree construction.** Byte length and depth are checked in a token preflight before the tree is built, and the extra scan is named as the cost. This answers the gap `findings.md` records (no peak-memory or adversarial-size test) and keeps unresolved decision 8 open, with a Bob measurement as the trigger to switch to token decoding.
- **Comparator self-tests.** Reordered keys, changed array order, changed descriptions and duplicates each get a case. That makes acceptance 2 a real check.
- **Required-list recommendation.** Accept `[]`, reject missing and `null`. This agrees with the experiment: `reject(Batch, "{}")` and `{"events":null}` at `shapes.zig` L248-L249, and the `"tags":[]` round trip.
- **Allocation-failure sweep through both scratch and retained paths.** The experiment's `decode` puts the tree on `t.allocator` and the result on a separate arena (`shapes.zig` L190-L194), so both paths need injected failures.
- **Contract details.** Absent usage is kept distinct from zero, the invalid answer is recoverable byte for byte, an uncertain outcome never implies permission to retry, and `deinit` takes a pointer receiver with a copy hazard noted.
- **Selection coverage.** The field list (route, access, tool filters, provenance, router, native arguments) matches the Rust `Selection` at `crates/agent-harness/src/selection.rs:65-94`.
- **All 12 unresolved decisions carry a recommendation**, and the plan is executable against them without waiting on the owner.
- **Added boundary tests.** Escaped-equivalent duplicate keys, trailing JSON, fractional and exponent integer spellings, and at-limit versus over-limit cases go beyond the eleven recorded rejections and serve acceptance 7.

### Fix

1. **Say how the four turn outcomes are represented in Zig.** Zig errors carry no payload, yet the draft speaks of an "invalid-answer variant" carrying the completed result. `AGENTS.md` requires the error-handling choice to be explained. State that outcomes are a tagged-union value (serializable, owns its bytes) and that the error set is reserved for `OutOfMemory` and decode failures. Otherwise Sprint 2 authors will each invent a different mapping.

2. **Add a retain operation and test it on events.** `Owned(T)` covers decoded values only. The chapter goal is that a retained event owns its bytes after the producer reuses its buffer. That needs a deep copy from a borrowed, caller-built value into the receiver's allocator, with its own overwrite test and allocation-failure sweep. The draft only tests this for decode and for invalid-answer bytes.

3. **Prove the layout with a separate consumer package.** Decision 10 asks that Sprint 2 can add a package per provider without editing the core. A "downstream test" inside the same build does not show that. Add a stub package with its own `build.zig` and a path dependency on the core, built by `zig build check`. This also settles `build.zig.zon`, which the draft leaves as "if required".

4. **Name mechanisms for three checks that are currently assertions.**
   - Negative compile tests: say how `zig build check` asserts an expected compile error and its message, and confirm that mechanism on 0.17.1.
   - "No `std.json` in public signatures": add a check. Require explicit public error sets too, so inferred sets do not leak `std.json` errors.
   - "Networking disabled and fresh caches": give the exact invocation so acceptance 1 is reproducible.

5. **Tie each added shape to a named fixture, and reconsider `f64`.** The draft adds string enums, `bool` and finite `f64` with "a named fixture" each. The pinned Polytype revision has `examples/enums`, `examples/basictypes` and `examples/uniontypes` in the cache. Use those where they match, including for the default `type` discriminator, and label anything local as a non-Polytype claim in `COMPATIBILITY.md`. Float round-trip formatting is untested in the experiment. Either add tests for exact spelling, NaN and infinity rejection and exponent forms, or carry cost as an integer or decimal string and keep floats out of the sprint.

6. **Specify the "byte-safe encoding" for invalid answers.** Non-UTF-8 bytes in a JSON record imply something like base64. That is a wire decision with no fixture and no entry in Open Questions. State the encoding and that it is a contract-level string convention, not a new codec shape.

7. **Design the selection type for Zig and bound it.** The draft lists the Rust fields one for one, and the intent excludes configuration, role resolution and access-selection logic. Say which fields the Zig value holds and why. State that this sprint only carries and round-trips the value with no resolution or validation. Raise the selection shape as an open question, since every provider package compiles against it.

8. **Name the cancellation carrier.** "The operation borrows its cancellation context" does not say whether requests hold a harness token type or rely on the pinned standard library's cancellation, nor where it sits relative to serializable data. Acceptance 8 and 9 need the types shaped to carry it, so name the type and add a compile-only test.

9. **Reconcile the citations with what was opened.** The draft cites `static.zig:19-83`, `dynamic.zig:133-159`, flag2struct `src/main.zig:39-60,73-110` and `async-io-examples example7.zig:6-23`. The intent confirms only `static.zig:L29-L79` and `L796-L812`, and says flag2struct does not apply. `zig/README.md` requires cited lines to have been read. Mark each as opened and say what it contributes, or drop it. I did not open these ranges myself.

10. **Add a cut line and make the file list concrete.** Schema, codec, limits, six contract families, three documents and the README land with no priority order. State that acceptance 1-7 land first and contracts second. List the test files and the fixture directory with its provenance file, so a reviewer can map each acceptance item to a path.
