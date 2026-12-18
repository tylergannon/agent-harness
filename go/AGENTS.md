# Working on Agent Harness

Agent Harness is a Go library and CLI for native provider sessions. Read the
[README](README.md) for the public contract and
[Agent Harness skill](.agents/skills/agent-harness/SKILL.md) for CLI usage.

## Code map

- `harness.go` and `result.go` define the adapter, events, and result validation.
- `codex/`, `claude/`, `pi/`, and `agy/` implement the native providers.
- `cmd/agent/` owns argument parsing, the foreground process, retained
  checkpoints, and run records. `internal/sessionlock/` protects a session
  across processes.
- `third_party/pi/` records the original port's provenance.

Preserve the Go API for library consumers, including Gimbal and Mission Control.
Keep provider-specific process management, cancellation, and native recovery
inside its adapter. Keep workflow orchestration and scheduling in callers.

The CLI uses `agent --provider … --model … PROMPT`, `agent --resume … PROMPT`,
and `agent --close …`. Keep answer bytes on stdout and diagnostics on stderr.
Resume with the checkpointed workspace, model, effort, and permissions.
Treat detach, close, and cancellation as distinct operations. Check native
state after an uncertain turn before issuing another one. Keep credentials,
provider transcripts, and local state out of commits and CI artifacts.

## Verify changes

```sh
go test -race ./...
go vet ./...
go install ./cmd/agent
agent --help
```

The default tests use fixtures and need no provider credentials. Use
`TestLiveContinuation` in `cmd/agent/live_test.go` with
`AGENT_TEST_BINARY`, `AGENT_TEST_PROVIDER`, and `AGENT_TEST_MODEL` to exercise
a built binary against an authenticated provider. It starts a session, runs
the printed continuation command in another process, validates a JSON answer,
closes the session, and verifies that it stays closed.

[Go CI](../.github/workflows/go-ci.yml) runs these checks on `main` on a
schedule or through an owner-initiated `go-ci` repository dispatch.

## Publish the Go module

Run the checks above from `go/`. After the PR lands, tag the checked revision
with `go/vMAJOR.MINOR.PATCH`. The `go/` tag prefix matches the module's
location in the repository. Run
`go mod download github.com/tylergannon/agent-harness/go@vMAJOR.MINOR.PATCH`
outside the checkout to verify publication.

The [standalone repository](https://github.com/tylergannon/agent-harness-go)
hosts the earlier signed binary releases and their publishing workflow.

## Refresh the model catalog

From the repository root, run `just catalog-refresh` with
`DIFFUSION_API_KEY` set. Review [the shared snapshot and projections](../catalog/README.md)
before submitting the refresh to `dev`. Run `just catalog-check` and the affected
implementations' checks.
