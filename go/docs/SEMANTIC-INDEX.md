# Semantic Index Configuration

## Token Cache

**Remote source** — The Agent Harness project cache managed by [Mission Control Sources](http://127.0.0.1:58273/downloads).

**Local path** — `/Users/tyler/src/agent-harness-token-cache` on the current workstation. The primary Agent Harness checkout records this path in its workstation-local `.agents/token-cache.local.json`. On another workstation, use the local path shown by that project's Mission Control instance.

Use **Restore** in Mission Control Sources to materialize missing objects. The current cache contains prepared documentation and source from a pinned upstream Pi snapshot.

## Semantic Index

**Status** — Available.

**Local path** — `semantic-index/` under the token-cache root.

**Entrypoint** — `semantic-index/README.md` under the token-cache root.

Follow feature routes to the cached `resources/` citations. Verify behavior of the Go port in this checkout using the port provenance and its implementation.
