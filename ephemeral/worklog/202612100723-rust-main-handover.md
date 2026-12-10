# Rust main handover

- decision: Put the clean chapter on main as a single commit. The primary documentation carries the release checks and pinned source links. Planning drafts and local build and run evidence are disposable.
- friction: Running Cargo release builds against the default target replaced a binary that another worker was using. Use a separate target directory for a candidate when the existing build is an active launcher.
