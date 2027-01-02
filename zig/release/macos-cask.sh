#!/usr/bin/env bash
# Run on a disposable Apple Silicon worker with a fresh Homebrew installation.
set -euo pipefail
version=$1
archive=$2
expected_agent=$3
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2

spctl --status | grep -Fx 'assessments enabled'
requirement='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized'
# Fetch the online ticket on a fresh worker before verifying the installed copy.
codesign --verify --strict --check-notarization -R="$requirement" "$expected_agent"

prefix=$(brew --prefix)
caskroom=$(brew --caskroom)
if [[ -e "$caskroom/agent-harness" || -e "$prefix/bin/agent" || -L "$prefix/bin/agent" ]]; then
  echo 'Homebrew qualification requires a fresh install' >&2
  exit 1
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOMEBREW_CACHE="$tmp/cache" HOMEBREW_NO_AUTO_UPDATE=1
export XDG_CONFIG_HOME="$tmp/config"
digest=$(shasum -a 256 "$archive" | cut -d' ' -f1)
tap="$tmp/tap"
mkdir -p "$tap/Casks"
cat > "$tap/Casks/agent-harness.rb" <<CASK
cask "agent-harness" do
  version "$version"
  sha256 "$digest"

  url "file://$archive"
  name "Agent Harness"
  desc "Run Codex, Claude Code, Pi, or Google Antigravity from the shell"
  homepage "https://github.com/tylergannon/agent-harness"

  depends_on arch: :arm64

  binary "agent"
end
CASK
git -C "$tap" init --quiet --initial-branch=main
git -C "$tap" add Casks/agent-harness.rb
git -C "$tap" -c user.name=Qualification -c user.email=qualification@localhost \
  commit --quiet -m 'Test the retained Agent Harness archive'
brew tap qualification/agent-harness "$tap"
brew install --cask --require-sha qualification/agent-harness/agent-harness
agent="$prefix/bin/agent"
installed="$caskroom/agent-harness/$version/agent"
[[ -L "$agent" && "$agent" -ef "$installed" ]] || exit 1
cmp "$expected_agent" "$installed"
quarantine=$(xattr -p com.apple.quarantine "$installed")
flags=${quarantine%%;*}
# A fresh download must still be subject to first-launch assessment.
if [[ ! $flags =~ ^[0-9a-fA-F]{4}$ ]] || (( 16#$flags & 0x0040 )); then
  echo "Unexpected Homebrew quarantine flags: $quarantine" >&2
  exit 1
fi
echo "Homebrew quarantine: $quarantine"
codesign --verify --strict -R="$requirement" "$installed"
shasum -a 256 "$archive" "$installed"
actual_version=$("$agent" --version)
if [[ $actual_version != "agent $version (zig safe)" ]]; then
  echo "Unexpected version from installed agent: $actual_version" >&2
  exit 1
fi
echo "$actual_version"
"$agent" --help
