# Claude SDK provenance

The Claude provider uses `github.com/tylergannon/claude-agent-sdk-go`. The exact dependency version is pinned in [go.mod](../go.mod). The MIT-licensed fork added `WithRawMessageObserver` in v1.1.1. The observer receives a copy of each complete stdout message before the SDK parses it, allowing the provider to project native events.
