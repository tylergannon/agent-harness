#!/usr/bin/env bash
# GitHub-hosted runners. Verify the compiler before extracting or executing it.
set -euo pipefail
cd zig
version=$(cat .zigversion)
case "$version/$(uname -s)/$(uname -m)" in
    0.17.1/Linux/x86_64) target=x86_64-linux; digest=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
    0.17.1/Linux/aarch64) target=aarch64-linux; digest=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
    0.17.1/Darwin/arm64) target=aarch64-macos; digest=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d ;;
    *) echo "No pinned compiler for $version on $(uname -sm)" >&2; exit 1 ;;
esac
cd "$RUNNER_TEMP"
name=zig-$target-$version
curl -fsSL --retry 3 "https://ziglang.org/download/$version/$name.tar.xz" -o "$name.tar.xz"
python3 - "$name.tar.xz" "$digest" <<'PYTHON'
import hashlib, sys
with open(sys.argv[1], 'rb') as archive:
    if hashlib.sha256(archive.read()).hexdigest() != sys.argv[2]:
        sys.exit('Zig compiler checksum mismatch')
PYTHON
tar xf "$name.tar.xz"
echo "$PWD/$name" >> "$GITHUB_PATH"
echo "$PWD/$name"
