#!/usr/bin/env bash
# Build for the current OS/architecture, without host-specific CPU extensions.
set -euo pipefail
version=$(sed -n 's/^    \.version = "\([^"]*\)",$/\1/p' zig/build.zig.zon)
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) platform=linux_x86_64 ;;
    Linux/aarch64) platform=linux_arm64 ;;
    Darwin/arm64) platform=darwin_arm64 ;;
    *) echo "Unsupported release host $(uname -sm)" >&2; exit 1 ;;
esac
out=$PWD/zig/zig-out/release
(cd zig && zig build -Dtarget="${2:-native}" -Doptimize=safe -Dcpu=baseline --prefix "$out")
archive="$out/agent_${version}_$platform.tar.gz"
codec=$(sed -n 's/.*\.hash = "\(codec-[^"]*\)".*/\1/p' zig/build.zig.zon)
cp "zig/zig-pkg/$codec/LICENSE" "$out/bin/LICENSE-codec"
tar czf "$archive" -C "$out/bin" agent LICENSE-codec
if [[ ${1:-} == --archive-only ]]; then exit 0; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar xzf "$archive" -C "$tmp"
zig/release/smoke.sh "$tmp/agent" "$version"
python3 - "$archive" "$tmp/agent" <<'PY'
import hashlib, sys
for path in sys.argv[1:]:
    with open(path, 'rb') as f:
        print("agent SHA-256" if path.endswith("/agent") else "archive SHA-256", hashlib.sha256(f.read()).hexdigest())
PY
