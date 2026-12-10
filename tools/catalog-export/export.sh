#!/bin/sh
# Regenerate crates/agent-harness/catalog/go-catalog.json from a pinned Go
# harness checkout using the exported modelcatalog accessors.
#
#   tools/catalog-export/export.sh GO_SOURCE_DIR COMMIT > crates/agent-harness/catalog/go-catalog.json
#
# GO_SOURCE_DIR must contain the agent-harness-go module at COMMIT. The
# exporter imports only the dependency-free modelcatalog package, so it builds
# offline.
set -eu
if [ "$#" -ne 2 ]; then
	echo "usage: $0 GO_SOURCE_DIR COMMIT" >&2
	exit 2
fi
src=$(cd "$1" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$here/main.go" "$work/main.go"
cat > "$work/go.mod" <<MOD
module catalogexport

go 1.26

require github.com/tylergannon/agent-harness-go v0.0.0

replace github.com/tylergannon/agent-harness-go => $src
MOD
cd "$work"
GOFLAGS=-mod=mod GOPROXY=off GOWORK=off go run . "$2"
