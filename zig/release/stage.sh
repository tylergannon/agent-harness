#!/usr/bin/env bash
# Only stage or publish retained, qualified bytes.
set -euo pipefail
mode=${2:-}
[[ -z $mode || $mode == --publish ]] || exit 2
sha=$(git rev-parse --verify --end-of-options "$1^{commit}")
out="$(git rev-parse --path-format=absolute --git-common-dir)/qualification/zig/$sha"
test -s "$out/live.md" || { echo "Missing live review in $out/live.md" >&2; exit 1; }
python3 scripts/qualify.py "$sha" zig --verify-only
tag=$(jq -er --arg sha "$sha" 'select(.sha==$sha and .implementation=="zig") | .tag' "$out/checks.json")
(cd "$out" && shasum -a 256 -c SHA256SUMS)
check_tag() {
    local refs target
    refs=$(git ls-remote origin "refs/tags/$tag" "refs/tags/$tag^{}") || return 1
    target=$(awk 'NF { target=$1 } /\^\{\}$/ { peeled=$1 } END { print (peeled ? peeled : target) }' <<<"$refs")
    if [[ $target != "$sha" && ( -n $target || $1 == required ) ]]; then
        echo "Expected remote tag $tag at $sha, found ${target:-no tag}" >&2
        return 1
    fi
}
check_tag optional
if ! gh release view "$tag" --json isDraft >/dev/null 2>&1; then
    git show "$sha:zig/CHANGELOG.md" > "$out/notes.md"
    gh release create "$tag" --draft --target "$sha" --title "Agent Harness Zig ${tag#zig/v}" --notes-file "$out/notes.md"
fi
release=$(gh release view "$tag" --json isDraft,targetCommitish,assets)
jq -e --arg sha "$sha" '.targetCommitish==$sha' <<<"$release"
if ! jq -e '.isDraft' <<<"$release" >/dev/null; then
    [[ $mode == --publish ]] || { echo "$tag is already published" >&2; exit 1; }
    check_tag required
    exec python3 zig/release/verify.py "$tag" "$sha"
fi
for file in "$out"/*.tar.gz "$out/SHA256SUMS"; do
    digest=$(jq -r --arg name "${file##*/}" '.assets[] | select(.name==$name) | .digest' <<<"$release")
    if [[ -n "$digest" ]]; then
        [[ "$digest" == "sha256:$(shasum -a 256 "$file" | cut -d' ' -f1)" ]]
    else
        gh release upload "$tag" "$file"
    fi
done
python3 zig/release/verify.py "$tag" "$sha"
if [[ $mode == --publish ]]; then
    check_tag optional
    gh release edit "$tag" --draft=false
    check_tag required
    python3 zig/release/verify.py "$tag" "$sha"
fi
