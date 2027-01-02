# Releasing an implementation

Pick a full commit SHA reachable from protected `main`. New squash merges can continue. The release follows this SHA throughout. A branch reset, promotion PR or second build has no place in the procedure.

A user's explicit request to build and distribute a version authorizes publishing that version when the checks below pass. Generic code-change requests remain scoped to source work.

## Checks and recovery

1. Run `just qualify SHA` for Zig, `just qualify SHA rust` for Rust or `just qualify SHA go` for Go. The command finds the existing run by implementation and SHA or dispatches one from protected main. Repeat it after an interruption. An active run is left alone. If a job failed, only failed jobs and their dependents rerun. To retry a particular job use `gh run rerun RUN --job JOB`. Never rerun an entire build to refresh a scan.
2. The admission job verifies ancestry against the workflow's fixed main commit. Managed workers check each implementation and create one archive per target. Each smoke job downloads the retained archive on its target and verifies the checksum before extraction. GitHub retains the artifacts for 90 days. Collect them before expiration. If an archive expires without a retained copy, stop and select a new candidate.
3. Repeat the command after success. It checks the required jobs, CodeQL reports and both the artifact and archive digests. It saves the exact archives, `SHA256SUMS` and `checks.json` under the shared Git directory in `qualification/IMPLEMENTATION/SHA`. Keep this directory with the live review. If advisory data changed while a release was held, refresh the relevant audit job and review the results before staging. Never replace an existing artifact.

## Live checks

Use an isolated checkout of the selected commit. On Bob, check the downloaded Linux archive against the retained manifest, then extract its `agent` into `zig/zig-out/bin`. Run that exact binary. Inspect the home view and configuration. Start, resume and close real read-only tasks on Codex exec, Codex app-server, Claude Code, Antigravity and Pi. Confirm recall after removing the source material and compare native IDs and turn counts. Record the operator's observations, executable digest and session references in `live.md` beside `checks.json`. Review the evidence before staging. Keep provider logins and private evidence off CI.

Rust operators on a trusted Mac set `AGENT_RELEASE_BIN` to the absolute extracted binary and run `just rust-smoke live` and `just rust-resources`. Review memory and leak results. Go keeps its module version and its own live checks. Use `rust/vX.Y.Z` and `go/vX.Y.Z` tags on the respective tested commits. Each implementation is released independently.

## Zig distribution

1. The Apple Silicon archive job builds natively. A separate signing worker verifies that build's archive checksum and retains the archive containing the signed, notarized executable. The canonical repository's protected `release` environment admits the owner-dispatched `main` qualification workflow and holds the read-only `DOPPLER_TOKEN` scoped to `agent-harness/stg`. The signing job validates that destination and passes only the six Apple inputs named in [qualify.yml](../../.github/workflows/qualify.yml) to temporary keychain setup. Missing inputs fail qualification.
2. A separate clean Apple Silicon worker verifies the final archive checksum and Apple's signature and notarization requirement. It installs the exact archive through Homebrew using the cask's `binary "agent"` layout and a local URL for the retained bytes. It verifies the installed executable's checksum and Homebrew-applied quarantine, then runs the linked command's `--version` and `--help` with Gatekeeper enabled. The standalone executable uses Apple's online notarization ticket.
3. Use a new Zig version for the replacement archive. With the live review complete, run `just zig-stage SHA`. It prepares an unpublished draft and verifies its downloads against the retained manifest. On interrupted upload, repeat it. Identical assets are reused and mismatches stop staging.
4. After the live review and staging checks pass for an authorized release, run `just zig-publish SHA`. It rechecks the signing and Homebrew jobs, retained bytes and draft downloads, and refuses a conflicting remote tag before publishing. It then verifies the public tag and downloads. Repeat the command to verify an already published release after an interrupted readback.
5. Update the existing Homebrew cask's version, set its URL to `https://github.com/tylergannon/agent-harness/releases/download/zig/v#{version}/agent_#{version}_darwin_arm64.tar.gz`, and use the verified `agent_VERSION_darwin_arm64.tar.gz` entry from `SHA256SUMS` for the cask checksum. Read back the tap's expanded URL and checksum. Exercise a clean install from the published tap and the Go-to-Zig upgrade on Apple Silicon with Gatekeeper enabled. Check `--version`, `--help` and provider selection using the exact Homebrew link.

A development build from pinned Zig can run on the Mac that built it. Keep its absolute path distinct from the Homebrew link. Its local linker signature and development smoke results do not qualify a downloadable release.

## Runner routing

The repository policy only accepts owner dispatches and schedules. `just pr-open` requests a read-only, GitHub-hosted check of the PR head. `just pr-check NUMBER` covers forks and later updates. A separate job records status without checking out PR code.

Use the [managed runner fleet](https://github.com/tylergannon/github-actions-runner) with repository URL `https://github.com/tylergannon/agent-harness`. Bob serves `agent-harness-managed-linux` and `agent-harness-managed-linux-arm64` (emulated ARM64) with a maximum of one worker each. On this ARM64 route the pinned x86-64 compiler targets aarch64-linux. The tests and smoke commands run the ARM64 executables under emulation. Build [.github/runner.Dockerfile](../../.github/runner.Dockerfile) on Bob with the repository as context and the matching shared BASE image. Push versioned images to Bob's loopback registry. Amritanandamayi serves `agent-harness-managed-macos` on Apple Silicon using a prepared Tart base. Mirror the existing skgo Mac pool settings and keep the fleet-wide two-VM cap. Provide Git, gh, jq, Python, shasum, Go, Rustup, just and the pinned Zig compiler. Keep credentials out of images. Drain active jobs before restarting a manager and confirm each label with a real job before relying on it.
