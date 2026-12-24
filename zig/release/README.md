# Releasing an implementation

Pick a full commit SHA reachable from protected `main`. New squash merges can continue. The release follows this SHA throughout. A branch reset, promotion PR or second build has no place in the procedure.

## Checks and recovery

1. Run `just qualify SHA` for Zig, `just qualify SHA rust` for Rust or `just qualify SHA go` for Go. The command finds the existing run by implementation and SHA or dispatches one from protected main. Repeat it after an interruption. An active run is left alone. If a job failed, only failed jobs and their dependents rerun. To retry a particular job use `gh run rerun RUN --job JOB`. Never rerun an entire build to refresh a scan.
2. The admission job verifies ancestry against the workflow's fixed main commit. Managed workers check each implementation and create one archive per target. Each smoke job downloads the retained archive on its target and verifies the checksum before extraction. GitHub retains the artifacts for 90 days. Collect them before expiration. If an archive expires without a retained copy, stop and select a new candidate.
3. Repeat the command after success. It checks the required jobs, CodeQL reports and both the artifact and archive digests. It saves the exact archives, `SHA256SUMS` and `checks.json` under the shared Git directory in `qualification/IMPLEMENTATION/SHA`. Keep this directory with the live review. If advisory data changed while a release was held, refresh the relevant audit job and review the results before staging. Never replace an existing artifact.

## Live checks

Use an isolated checkout of the selected commit. On Bob, check the downloaded Linux archive against the retained manifest, then extract its `agent` into `zig/zig-out/bin`. Run that exact binary. Inspect the home view and configuration. Start, resume and close real read-only tasks on Codex exec, Codex app-server, Claude Code, Antigravity and Pi. Confirm recall after removing the source material and compare native IDs and turn counts. Record the operator's observations, executable digest and session references in `live.md` beside `checks.json`. Review the evidence before staging. Keep provider logins and private evidence off CI.

Rust operators on a trusted Mac set `AGENT_RELEASE_BIN` to the absolute extracted binary and run `just rust-smoke live` and `just rust-resources`. Review memory and leak results. Go keeps its module version and its own live checks. Use `rust/vX.Y.Z` and `go/vX.Y.Z` tags on the respective tested commits. Each implementation is released independently.

## Zig distribution

1. With the review complete, run `just zig-stage SHA`. It only prepares an unpublished draft and verifies its downloads against the retained manifest. On interrupted upload, repeat it. Identical assets are reused and mismatches stop staging.
2. After explicit publication approval, confirm the draft target, archive digests and tag from `checks.json`. Publish with `gh release edit "$tag" --draft=false`. Verify the remote tag resolves to the selected SHA and rerun `python3 zig/release/verify.py "$tag" "$sha"` against the public downloads.
3. Only then update the existing Homebrew cask with the verified Darwin arm64 archive digest. Exercise the Go-to-Zig upgrade, clean install, version and provider selection on Apple Silicon. Check PATH for a shadowing development installation.

## Runner routing

The repository policy only accepts owner dispatches and schedules. `just pr-open` requests a read-only, GitHub-hosted check of the PR head. `just pr-check NUMBER` covers forks and later updates. A separate job records status without checking out PR code.

Use the [managed runner fleet](https://github.com/tylergannon/github-actions-runner) with repository URL `https://github.com/tylergannon/agent-harness`. Bob serves `agent-harness-managed-linux` and `agent-harness-managed-linux-arm64` (emulated ARM64) with a maximum of one worker each. On this ARM64 route the pinned x86-64 compiler targets aarch64-linux. The tests and smoke commands run the ARM64 executables under emulation. Build [.github/runner.Dockerfile](../../.github/runner.Dockerfile) on Bob with the repository as context and the matching shared BASE image. Push versioned images to Bob's loopback registry. Amritanandamayi serves `agent-harness-managed-macos` on Apple Silicon using a prepared Tart base. Mirror the existing skgo Mac pool settings and keep the fleet-wide two-VM cap. Provide Git, gh, jq, Python, shasum, Go, Rustup, just and the pinned Zig compiler. Keep credentials out of images. Drain active jobs before restarting a manager and confirm each label with a real job before relying on it.
