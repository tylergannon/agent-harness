# Security

## Report a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/tylergannon/agent-harness/security/advisories/new) when available, or email the maintainer using the public contact on [Tyler Gannon’s GitHub profile](https://github.com/tylergannon). Keep credentials and vulnerability details out of public issues and pull requests.

## Automated checks

| Check | When it runs | What the result means |
| --- | --- | --- |
| [Security checks](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml) | Pull requests into `main`, pushes to `main`, daily at 09:17 UTC, and manual runs | RustSec `cargo-audit` checks both `Cargo.lock` and `third_party/pi-rust/Cargo.lock` against the current advisory database. Vulnerabilities fail the job. Informational advisories, including the `humantime` maintenance notice, are warnings. Gitleaks scans the checked-out revision’s reachable Git history with findings redacted and five exact upstream test-fixture fingerprints excluded. zizmor checks GitHub Actions workflows offline and fails on findings. |
| [CodeQL analysis](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml) | Pull requests into `main`, pushes to `main`, daily at 09:37 UTC, and manual runs | CodeQL analyzes Rust source without building it and analyzes GitHub Actions. Green means analysis and upload completed. Maintainers triage alerts in [Code scanning](https://github.com/tylergannon/agent-harness/security/code-scanning), and GitHub can surface new alerts on pull requests. |
| [OpenSSF Scorecard](https://scorecard.dev/viewer/?uri=github.com/tylergannon/agent-harness) | Pushes to `main` and daily at 09:57 UTC after the workflow lands on `main` | A public report on repository and supply-chain practices. The report appears after Scorecard accepts its first default-branch result. |

The scanners work from the public repository and its dependency metadata. They require no provider credentials or private project data. These checks cover repository security. Provider data handling, runtime network traffic, and published binaries are outside their scope.
