#!/usr/bin/env bash
set -euo pipefail

version="${1:?Usage: publish-release.sh VERSION}"
tag="v$version"
cd dist
archives=("agent_${version}_linux_amd64.tar.gz" "agent_${version}_linux_arm64.tar.gz" "agent_${version}_darwin_arm64.tar.gz")
for archive in "${archives[@]}"; do
  test -s "$archive"
done

# Signing and notarization can produce different bytes on a rebuild.
# Retain assets already uploaded for this tag, including a partial draft.
if listing=$(gh release view "$tag" --json isDraft,assets); then
  draft=$(jq -r .isDraft <<< "$listing")
  uploaded=$(jq -r '.assets[].name' <<< "$listing")
  for archive in "${archives[@]}"; do
    if grep -Fxq "$archive" <<< "$uploaded"; then
      gh release download "$tag" --pattern "$archive" --clobber
    else
      [[ "$draft" == true ]]
      gh release upload "$tag" "$archive"
    fi
  done
else
  draft=true
  uploaded=''
  gh release create "$tag" --verify-tag --draft --title "Agent Harness $tag" --generate-notes "${archives[@]}"
fi

sha256sum "${archives[@]}" > checksums.txt
if grep -Fxq checksums.txt <<< "$uploaded"; then
  gh release download "$tag" --pattern checksums.txt --output checksums.published
  cmp checksums.txt checksums.published
else
  [[ "$draft" == true ]]
  gh release upload "$tag" checksums.txt
fi
if [[ "$draft" == true ]]; then
  gh release edit "$tag" --draft=false
fi
