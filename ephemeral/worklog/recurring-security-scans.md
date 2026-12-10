# Recurring security scans

decision: Audit both lockfiles with cargo-audit so maintenance notices stay visible as warnings. The vendored manifest constrained `ruzstd` to 0.8, so fixing RUSTSEC-2026-0344 required updating that one requirement and its entry in both lockfiles. The existing Pi Codex test round-trips the compressed body.

decision: Gitleaks recognized five generic key look-alikes across three test fixtures. The files are byte-identical to the pinned Pi Rust revision. Keep the original commit fingerprints so a future change to those lines is scanned again.

decision: Publish Scorecard from its own trusted default-branch workflow. CodeQL uploads its analysis independently of the read-only RustSec, Gitleaks and zizmor gates.
