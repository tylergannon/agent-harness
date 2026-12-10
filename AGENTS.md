# Repository instructions

## Pull requests and promotions

1. Start normal work from `dev`. Open and merge feature, fix, planning, and documentation PRs into `dev`. Set the PR base explicitly, for example with `gh pr create --base dev`.
2. Reserve `main` for qualified promotions. Qualify the exact `dev` commit using the [repository checks](README.md#development), open a promotion PR from `dev` to `main`, and **squash-merge** the qualified head. If the PR head changes, qualify the new head before merging.
3. **After every squash promotion, reset local and remote `dev` to the new `main` commit.** From a clean `dev` worktree, run [`tools/sync-dev.sh`](tools/sync-dev.sh). Verify that `HEAD`, `origin/dev`, and `origin/main` resolve to the same SHA before resuming normal merges. If later work reached `dev` during promotion, preserve those commits on a topic branch before resetting and bring them back through a normal PR to `dev`.
