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

## Publish releases

Tag a qualified commit on `main` with `vMAJOR.MINOR.PATCH`. The
[release workflow](.github/workflows/release.yml) tests and packages Linux
amd64 and arm64 on GitHub-hosted runners. The `agent-harness-managed-macos`
scale set on Amritanandamayi signs and notarizes the macOS arm64 binary using
a temporary keychain. The publisher uploads all three archives and
`checksums.txt`, then updates the cask in
[homebrew-agent-harness](https://github.com/tylergannon/homebrew-agent-harness)
using the released macOS checksum.

The `release` environment is restricted to version tags. It holds the Apple
signing settings used by the workflow and a write deploy key scoped to the
tap. The Apple settings were provisioned from Doppler `gimbal/stg`. Refresh
the environment's Apple secrets when the shared signing material rotates.
Pull-request CI runs on GitHub-hosted runners.

If publication fails, rerun failed jobs while the workflow artifacts are
available. To rebuild an existing tag, use
`gh workflow run release.yml --ref vMAJOR.MINOR.PATCH`. Publication preserves
already uploaded archive bytes and keeps the cask at the newest published
version. Set `-f publish=false` for qualification without publication.

## Refresh the model catalog

The daily [catalog workflow](.github/workflows/refresh-pi-catalog.yml) runs
`go generate ./pi` with the catalog environment's Diffusion credential.
It leaves Git unchanged if the data is current. Otherwise it tests and
commits only `modelcatalog/families_gen.go` and `pi/diffusion_models_gen.go`. It does not create model-review
PRs or tag binary releases. Invalid input and failing tests leave main
unchanged.
