#!/usr/bin/env bash
set -euo pipefail

version="${1:?Usage: update-cask.sh VERSION CHECKSUMS TAP_CHECKOUT}"
checksums="${2:?Path to checksums.txt required}"
tap="${3:?Path to Homebrew tap required}"
archive="agent_${version}_darwin_arm64.tar.gz"
checksum=$(awk -v archive="$archive" '$2 == archive {print $1}' "$checksums")
[[ "$checksum" =~ ^[a-f0-9]{64}$ ]]

cask="$tap/Casks/agent-harness.rb"
if [[ -f "$cask" ]]; then
  current=$(sed -n 's/^  version "\(.*\)"/\1/p' "$cask")
  [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  if [[ "$(printf '%s\n' "$current" "$version" | sort -V | tail -1)" != "$version" ]]; then
    echo "Homebrew already points to the newer version $current"
    exit 0
  fi
fi

mkdir -p "$tap/Casks"
{
  printf 'cask "agent-harness" do\n  version "%s"\n  sha256 "%s"\n' "$version" "$checksum"
  cat <<'RUBY'

  url "https://github.com/tylergannon/agent-harness-go/releases/download/v#{version}/agent_#{version}_darwin_arm64.tar.gz"
  name "Agent Harness"
  desc "Run Codex, Claude Code, Pi, or Google Antigravity from the shell"
  homepage "https://github.com/tylergannon/agent-harness-go"

  depends_on arch: :arm64

  binary "agent"
end
RUBY
} > "$cask"

git -C "$tap" add Casks/agent-harness.rb
if ! git -C "$tap" diff --cached --quiet; then
  git -C "$tap" -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit -m "Agent Harness $version"
  git -C "$tap" push origin HEAD:main
fi
