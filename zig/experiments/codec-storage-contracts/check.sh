#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

claims() {
    zig test -fno-emit-bin --test-filter "$1" --dep layout \
        -Mroot=claims.zig -Mlayout=../recursive-generation/storage.zig
}

reject() {
    local log
    if log=$(claims "$1" 2>&1); then
        echo "Unexpected compilation success for $1" >&2
        exit 1
    fi
    if ! grep -F "error:" <<<"$log" | grep -F -- "$2"; then
        echo "$log" >&2
        exit 1
    fi
}

zig fmt --check ./*.zig
claims 'exact budget'
reject 'one byte short' 'scratch bytes, budget is'
reject 'schema change' 'Report.groups requires expandable scratch'
reject 'unresolved child' 'Parent.child requires expandable scratch'
reject 'unsupported presence rule' 'expected max_items on a list field comment'

for mode in Debug ReleaseSafe; do
    zig test -O "$mode" --dep fixtures --dep layout -Mroot=tests.zig \
        -Mfixtures=../fixtures/root.zig -Mlayout=../recursive-generation/storage.zig
done
