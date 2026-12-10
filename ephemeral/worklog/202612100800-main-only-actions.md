# Main-only GitHub Actions

decision: GitHub's execution policy allows only `schedule` and `repository_dispatch` from the repository owner. Both events resolve the workflow from the default branch. In-workflow branch guards and runner labels cannot enforce that boundary when a pull request supplies the workflow.

decision: Keep CI on GitHub-hosted runners. Run it on demand with `gh api repos/tylergannon/agent-harness/dispatches -f event_type=ci`. Workflow changes in pending branches need to adopt the event policy before they can run. Keep signing hardware outside the public repository's runner pool.

decision: Require full action SHAs and allowlist the checkout revision used by CI. Extending the allowlist is a repository settings change.

evidence: After policy activation, GitHub rejected a rerun of a completed pull-request CI run at startup and created no jobs. The signing Mac's manager configuration targets the separate `agent-harness-go` repository.
