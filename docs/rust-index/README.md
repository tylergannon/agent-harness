# Rust Agent Harness feature index

**[Read the full feature list](topics.md)** for Rust 0.1.0 in development at `8bbae0de60278b6d6d04f7ed143f19548d0dbe63`. This is the local `tylergannon/agent-harness` application on `dev`. It runs coding agents from scripts, embedded sessions and multi-agent Rust workflows.

| Start with a question | Jump to the evidence |
| --- | --- |
| How do I coordinate typed calls, limit parallel work and cancel at quorum? | [Workflow API](sources/workflow.md) |
| How does the compiled example review drafts and publish a sprint? | [Planner and caller exchange](sources/planner.md) |
| How do I pick a model, set access or script a turn? | [Configuration](sources/configuration.md) and [CLI](sources/cli.md) |
| What happens if I interrupt, steer, resume, fork or close? | [Session and turn contracts](sources/sessions.md) and [route differences](topics.md#choose-among-five-routes) |
| Which tools and history does Pi use? | [Embedded Pi](topics.md#run-an-embedded-pi-agent) |
| How is the Rust build qualified? | [Build and release](sources/release.md) |

## Follow the evidence

Read the feature list, open the linked page, then read the cited lines. Resolve every `path:Lx-Ly` against the repository root, with inclusive line numbers. For example, the workflow page points to `crates/agent-harness/src/workflow.rs:L138-L194`. If the checkout has moved, use the recorded revision.

```sh
git show 8bbae0d:crates/agent-harness/src/workflow.rs | nl -ba | sed -n '138,194p'
python3 docs/rust-index/.semantic-index/check.py --find 'run_structured|quorum'
python3 docs/rust-index/.semantic-index/check.py --find '^flag |^case .*router'
```

The lookup searches declaration lines, test names, CLI flags, fixture case names and paths. It is a lexical aid. A `pub` declaration can sit inside a private module. Follow the module exports and actual callers before treating it as public API.

## Scope and maintenance

The source corpus is the checked-out repository. Coverage includes all tracked files in `crates/`, `consumers/` and `tools/catalog-export/`, build and qualification files, and the vendored Pi code relevant to the embedded loop and router. Other upstream providers, unconnected dependency features, old design proposals, and Go and Zig implementations sit outside this inventory. The [separate reference cache](../SEMANTIC-INDEX.md) is useful for comparisons.

This is static evidence. Test citations describe what the tests check. They do not record a fresh test run, authenticated session or release. Check the notes about Claude user settings on resume, Pi shell limits and qualification workflow paths before relying on comments alone.

Run `python3 docs/rust-index/.semantic-index/check.py` from the repository root. It checks changed inputs against the snapshot, source coverage, citation bounds, page reachability, flag coverage and query paths. On a revision change, review affected behavior and tests, refresh the cited ranges, update the snapshot in the entrypoint, feature list and checker, then rerun the checks and retrieval evaluations. See `.semantic-index/` for queries, measurements and build state.

## Coverage and retrieval results

The 16 evidence pages cite 124 distinct files, including all 76 files in the application, consumer and catalog-export directories. The checker found 62 Rust files there. It can locate 224 test functions, 266 CLI cases and all 20 documented long flags. It also checks for the names of the library’s public function, constant, struct, enum and module declarations. These checks establish coverage of files and names. They cannot prove every behavior is described correctly.

Two independent Astra 6.3 readers chose one evidence page per question using only the entrypoint and feature list. The first matched 25 of 26 expected pages. Router selection led to runtime credential handling. After clarifying the link labels and connecting both pages, the second reader matched 26 of 26. See [blind routing results](.semantic-index/benchmarks/blind-routing.json) and [questions](.semantic-index/evals.jsonl).

The bundled evaluation reported 26 hits and estimated 16.92 file reads per question. It counts existing targets as hits and counts pages sharing common query words across a breadth-first traversal. That estimate exceeds the five-read target. The blind exercise tested a shorter path through two routing documents to one evidence page. For a future check, use new questions about overlapping routes such as lost delivery on the app-server versus the general session contract.
