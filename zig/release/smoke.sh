#!/usr/bin/env bash
# Offline packaging regression check. Never use operator logins or live state.
set -euo pipefail
agent=$1
version=$2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp crates/agent-cli/tests/fixtures/codex "$tmp/codex"
cd "$tmp"
run() {
    env -i HOME="$PWD" CODEX_HOME="$PWD" AGENT_STATE_DIR="$PWD/.agent" \
        PATH="$PWD:/usr/bin:/bin" "$agent" "$@"
}
test "$(run --version)" = "agent $version (zig safe)"
run --create-config
run --explain --provider codex | jq -e '.transport == "codex_exec"'
run --provider codex --access read-only 'Offline packaging check' > first
grep -qx 'answer 1' first
session=$(sed -n 's/^session: //p' first)
run --resume "$session" --access read-only 'Resume' > second
grep -qx 'answer 2' second
run --close "$session" > closed
grep -qx 'release: archived' closed
test -f archived_sessions/rollout-2026-12-09T00-00-00-00000000-0000-4000-8000-000000000001.jsonl
