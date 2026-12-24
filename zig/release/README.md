# Zig release procedure

Zig uses its own version in `zig/build.zig.zon`, changelog, native builds and `zig/vX.Y.Z` tags. The 0.6.0 cask upgrades the existing Go 0.5.0 cask. Preserve old binaries and session stores during migration.

## Candidate

1. From a clean checkout of the current remote dev tip, run `just qualify "$(git rev-parse HEAD)"`. This uses the owner-dispatched workflow on main. It checks dev admission, Linux x86-64, Linux arm64, macOS arm64, repository security scans and CodeQL results. During the first promotion the previous workflow calls the Zig Just targets from jobs labeled Rust. Later runs call Zig CI directly. Keep provider credentials on the local host.
2. Run `(cd zig && zig build -Doptimize=safe -Dcpu=baseline)`. Compare `zig/zig-out/bin/agent` with `zig/zig-out/release/bin/agent` using `cmp`. Use this exact executable to start, resume and close real read-only tasks with codex, codex-app-server, claude, agy and pi. Verify recall and retained identity in each session, inspect the output and record observations with the promotion PR. A missing route keeps qualification pending. The offline fixture only checks packaging.
3. Attach the tree-keyed qualification record from the shared Git directory and the live evidence. Verify both branch tips again. Squash the reviewed dev-to-main promotion at that head, compare trees, and run `just sync-dev` in the root checkout.

## Distribution

1. Dispatch `zig-ci` and `security` on the promoted main commit using `gh api repos/tylergannon/agent-harness/dispatches -f event_type=EVENT` with each event name. Verify successful native jobs and security results on that SHA. Review CodeQL alerts before publication. Keep the tag unused until publishing.
2. Run `just zig-stage` on the promoted revision. The owner-only workflow builds native archives with baseline CPU settings, checks the extracted executables and uploads to the existing draft. If an upload failed, retry the failed jobs in that run. Never replace a published asset.
3. Set `tag=zig/v0.6.0` for this release and `sha=$(git rev-parse HEAD)`. Run `python3 zig/release/verify.py "$tag" "$sha"`. Compare binary and archive digests to the native staging logs. Exercise the downloaded host binary. Upload the verified manifest with `gh release upload "$tag" "zig/zig-out/downloads/$sha/SHA256SUMS"` and rerun verification.
4. Confirm main still matches. Publish with `gh release edit "$tag" --draft=false`. Check the remote tag commit, rerun verification against public downloads, then update `Casks/agent-harness.rb` in `tylergannon/homebrew-agent-harness` with the version and the macOS archive digest. Confirm `brew upgrade --cask tylergannon/agent-harness/agent-harness` and `"$(brew --prefix)/bin/agent" --version` on Apple Silicon. Check PATH for a shadowing development installation.
