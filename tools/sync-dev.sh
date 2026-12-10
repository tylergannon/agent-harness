#!/bin/sh
set -eu

if [ "$(git branch --show-current)" != dev ] || [ -n "$(git status --porcelain)" ]; then
    echo "Run this from a clean dev worktree." >&2
    exit 1
fi

git fetch origin refs/heads/main:refs/remotes/origin/main refs/heads/dev:refs/remotes/origin/dev
main=$(git rev-parse refs/remotes/origin/main)
remote_dev=$(git rev-parse refs/remotes/origin/dev)
local_dev=$(git rev-parse HEAD)
main_tree=$(git rev-parse "$main^{tree}")

for dev in "$local_dev" "$remote_dev"; do
    if ! git merge-base --is-ancestor "$dev" "$main" &&
        [ "$(git rev-parse "$dev^{tree}")" != "$main_tree" ]; then
        echo "dev has changes outside main. Integrate main while preserving pending work." >&2
        exit 1
    fi
done

git push --force-with-lease="refs/heads/dev:$remote_dev" origin "$main:refs/heads/dev"
git reset --keep "$main"
