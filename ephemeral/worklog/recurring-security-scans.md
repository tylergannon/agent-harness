# Recurring security scans

decision: Use strict RustSec audits for both lockfiles. The vendored manifest constrained `ruzstd` to 0.8, so fixing RUSTSEC-2026-0344 required updating that requirement and its entry in both lockfiles. The existing Pi Codex test round-trips the compressed body. Jiff supplies Rust session timestamps and replaces the dependency covered by RUSTSEC-2026-0542.

decision: Keep a clean reachable history with no repository-specific Gitleaks exceptions. Address five generic key look-alikes in three Pi test fixtures while retaining the original beta identifiers, signature check, and encoded parser inputs.

decision: Use schedules and owner dispatches in accordance with the repository's main-only Actions policy. The three read-only scanners use verified release binaries. CodeQL and Scorecard use separately pinned publishing actions.
