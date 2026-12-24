#!/usr/bin/env bash
# Only stage retained, qualified bytes. Publication is a separate owner action.
set -euo pipefail
sha=$(git rev-parse --verify --end-of-options "$1^{commit}")
out="$(git rev-parse --path-format=absolute --git-common-dir)/qualification/zig/$sha"
test -s "$out/live.md" || { echo "Missing live review in $out/live.md" >&2; exit 1; }
python3 scripts/qualify.py "$sha" zig --verify-only
tag=$(jq -er --arg sha "$sha" 'select(.sha==$sha and .implementation=="zig") | .tag' "$out/checks.json")
(cd "$out" && shasum -a 256 -c SHA256SUMS)
if ! gh release view "$tag" --json isDraft >/dev/null 2>&1; then
    git show "$sha:zig/CHANGELOG.md" > "$out/notes.md"
    gh release create "$tag" --draft --target "$sha" --title "Agent Harness Zig ${tag#zig/v}" --notes-file "$out/notes.md"
fi
release=$(gh release view "$tag" --json isDraft,targetCommitish,assets)
jq -e --arg sha "$sha" '.isDraft and .targetCommitish==$sha' <<<"$release"
for file in "$out"/*.tar.gz "$out/SHA256SUMS"; do
    digest=$(jq -r --arg name "${file##*/}" '.assets[] | select(.name==$name) | .digest' <<<"$release")
    if [[ -n "$digest" ]]; then
        [[ "$digest" == "sha256:$(shasum -a 256 "$file" | cut -d' ' -f1)" ]]
    else
        gh release upload "$tag" "$file"
    fi
done
python3 zig/release/verify.py "$tag" "$sha"
