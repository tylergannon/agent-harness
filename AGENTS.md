# Repository instructions

## Task worktrees

- **Start the build immediately.** When starting a task that will compile or test Rust, launch `cargo build --workspace --locked` in the background from the task worktree as your first command there. Read the code and plan the change while Cargo compiles dependencies. Keep the build output and exit status available, then run the checks required for your finished changes. Use Cargo’s default worktree-local `target/`.
- **Remove the task worktree before reporting the task complete.** Once its PR merges, or the task ends without a PR, stop any builds, watchers, and other processes you started there. Preserve work that still needs to be kept. From the root checkout, run `git worktree remove <task-worktree-path>`. This removes the checkout and its local `target/`, reclaiming the build space.
- Verify that the directory is gone and that `git worktree list` no longer lists it. If Git refuses removal, inspect the remaining changes and preserve them before retrying. Keep the root checkout on `dev`.

## Pull requests and promotions

1. Start normal work from `dev`. Open and merge feature, fix, planning, and documentation PRs into `dev`. Set the PR base explicitly, for example with `gh pr create --base dev`. Ordinary work is “done” or “landed” when its PR has merged into `dev` and the change is present there.
2. Reserve `main` for qualified promotions. Qualify the exact `dev` commit with [`just qualify <sha>`](README.md#development), open a promotion PR from `dev` to `main`, and **squash-merge** the qualified head. If the PR head changes, qualify the new head before merging.
3. **After every squash promotion, reset local and remote `dev` to the new `main` commit.** From a clean `dev` worktree, run [`just sync-dev`](Justfile). Verify that `HEAD`, `origin/dev`, and `origin/main` resolve to the same SHA before resuming normal merges. If later work reached `dev` during promotion, preserve those commits on a topic branch before resetting and bring them back through a normal PR to `dev`.
