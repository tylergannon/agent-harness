# Security

## Report a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/tylergannon/agent-harness/security/advisories/new) when available, or email the maintainer using the public contact on [Tyler Gannon’s GitHub profile](https://github.com/tylergannon). Keep credentials and vulnerability details out of public issues and pull requests.

## Automated checks

| Check | When it runs | What the result means |
| --- | --- | --- |
| [Zig CI](https://github.com/tylergannon/agent-harness/actions/workflows/zig-ci.yml) | Scheduled, owner dispatch and qualification | Verify compiler archive SHA-256 against the committed platform pin and Zig package content hashes on clean runners. Check formatting, Debug tests, ReleaseSafe tests and extracted native archives. Review the pinned codec source when changing its revision. CodeQL coverage below applies to Rust and Actions only. |
| [Security checks](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml) | Daily at 09:17 UTC and on owner dispatch | RustSec `cargo-audit` checks both `Cargo.lock` and `third_party/pi-rust/Cargo.lock` against the current advisory database. Vulnerabilities and audit warnings fail the job. Gitleaks scans reachable Git history with redacted output and the single public test vector exception documented below. zizmor audits the GitHub Actions workflows and fails on findings. |
| [CodeQL analysis](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml) | Daily at 09:37 UTC and on owner dispatch | CodeQL analyzes Rust source without a project build and analyzes GitHub Actions. Green means analysis and upload completed. Maintainers triage alerts in [Code scanning](https://github.com/tylergannon/agent-harness/security/code-scanning). |
| [OpenSSF Scorecard](https://scorecard.dev/viewer/?uri=github.com/tylergannon/agent-harness) | Daily at 09:57 UTC | A public report on repository and supply-chain practices. The report appears after Scorecard accepts its first default-branch result. |

### WebSocket test vector

[.gitleaks.toml](.gitleaks.toml) extends the scanner's built-in rules. The only exception applies to the generic API-key detector on the exact declaration of the public [RFC 6455 §1.2](https://www.rfc-editor.org/rfc/rfc6455#section-1.2) client nonce in [zig/src/ws.zig](zig/src/ws.zig). This is the example challenge for the protocol test. The value also appears in the original Git history. A different path or line remains subject to normal scanning. Inline suppressions and fingerprint ignore files remain disabled in CI.

The scheduled workflows run from `main`. Owner-dispatched candidate qualification reuses their trusted definitions to scan the verified `dev` SHA, uploads CodeQL results against `refs/heads/dev`, and checks the resulting alerts. A specific Scorecard finding affecting distribution warrants review independently of the numeric score. After a merge, the repository owner can run Security checks and CodeQL against the new `main` revision with `gh api repos/tylergannon/agent-harness/dispatches -f event_type=security`.

The scanners work from the public repository and its dependency metadata. They require no provider credentials or private project data. These checks cover repository security. Provider data handling, runtime network traffic, and published binaries are outside their scope.
