#!/usr/bin/env bash
set -euo pipefail

binary="${1:?Usage: notarize.sh PATH_TO_AGENT}"
: "${MACOS_SIGNING_IDENTITY:?Run ci-signing.sh setup first}"
: "${MACOS_KEYCHAIN_PATH:?Run ci-signing.sh setup first}"
: "${MACOS_NOTARY_PROFILE:?Run ci-signing.sh setup first}"
: "${AGENT_CI_SIGNING_DIR:?Run ci-signing.sh setup first}"
codesign --force --timestamp --options runtime --keychain "$MACOS_KEYCHAIN_PATH" \
  --sign "$MACOS_SIGNING_IDENTITY" "$binary"
codesign --verify --strict --verbose=2 "$binary"

zip="$AGENT_CI_SIGNING_DIR/agent.zip"
ditto -c -k --keepParent "$binary" "$zip"
notary=(--keychain-profile "$MACOS_NOTARY_PROFILE" --keychain "$MACOS_KEYCHAIN_PATH")
response=$(xcrun notarytool submit "$zip" "${notary[@]}" --wait --timeout 20m --output-format json)
if [[ "$(jq -r .status <<< "$response")" != Accepted ]]; then
  jq '{id, status, message}' <<< "$response" >&2
  id=$(jq -r '.id // empty' <<< "$response")
  if [[ -n "$id" ]]; then
    xcrun notarytool log "$id" "${notary[@]}" >&2 || true
  fi
  exit 1
fi
jq -r '"Apple notarization accepted (\(.id))"' <<< "$response"
