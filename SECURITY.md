# Security

## Report a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/tylergannon/agent-harness/security/advisories/new) when available, or email the maintainer using the public contact on [Tyler Gannon’s GitHub profile](https://github.com/tylergannon). Keep credentials and vulnerability details out of public issues and pull requests.

## Automated checks

| Check | When it runs | What the result means |
| --- | --- | --- |
| [Zig CI](https://github.com/tylergannon/agent-harness/actions/workflows/zig-ci.yml) | Scheduled and owner dispatch | Verify compiler archive SHA-256 against the committed platform pin and Zig package content hashes on clean runners. Check formatting, Debug tests, ReleaseSafe tests and extracted native archives. Review the pinned codec source when changing its revision. CodeQL coverage below applies to Rust and Actions only. |
| [Security checks](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml) | Daily at 09:17 UTC and on owner dispatch | Go uses `govulncheck`. RustSec `cargo-audit` checks both `Cargo.lock` and `third_party/pi-rust/Cargo.lock` against the current advisory database. Vulnerabilities and audit warnings fail the job. Gitleaks scans reachable Git history with redacted output and the single public test vector exception documented below. zizmor audits the GitHub Actions workflows and fails on findings. |
| [CodeQL analysis](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml) | Daily at 09:37 UTC and on owner dispatch | CodeQL analyzes Rust source without a project build and analyzes GitHub Actions. Green means analysis and upload completed. Maintainers triage alerts in [Code scanning](https://github.com/tylergannon/agent-harness/security/code-scanning). |
| [OpenSSF Scorecard](https://scorecard.dev/viewer/?uri=github.com/tylergannon/agent-harness) | Daily at 09:57 UTC | A public report on repository and supply-chain practices. The report appears after Scorecard accepts its first default-branch result. |

### WebSocket test vector

[.gitleaks.toml](.gitleaks.toml) extends the scanner's built-in rules. The only exception applies to the generic API-key detector on the exact declaration of the public [RFC 6455 §1.2](https://www.rfc-editor.org/rfc/rfc6455#section-1.2) client nonce in [zig/src/ws.zig](zig/src/ws.zig). This is the example challenge for the protocol test. The value also appears in the original Git history. A different path or line remains subject to normal scanning. Inline suppressions and fingerprint ignore files remain disabled in CI.

The repository restricts workflow triggers to owner dispatches and schedules. PR checks use the workflow from protected main, validate the exact PR head and run its code on GitHub-hosted workers with read-only contents and no saved checkout credentials. A separate clean job reports commit status.

Candidates must be reachable from the workflow's main SHA. Only these candidates use the repository's managed release runners. Every candidate gets Gitleaks, zizmor and Actions CodeQL. Rust adds both RustSec audits and Rust CodeQL. Go uses the current Go vulnerability database. Zig verifies the pinned compiler, dependency content hashes, formatting, tests and extracted archives. CodeQL does not scan Zig source. Review codec changes directly. Rerun the applicable advisory jobs before releasing a held candidate if vulnerability data changed.

Scheduled checks continue across the repository on main. Review Scorecard findings individually. Run Security checks and CodeQL on demand with `gh api repos/tylergannon/agent-harness/dispatches -f event_type=security`. Provider logins stay on trusted operator hosts. The [release procedure](zig/release/README.md) describes the separate live review and archive verification.
