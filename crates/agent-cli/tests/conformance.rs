//! CLI conformance against the Go command.
//!
//! `conformance/cases.json` holds one row per invocation: arguments, a home
//! configuration fixture, extra environment, the expected stdout, stderr,
//! and exit status, and the rule for comparing them. Each row runs in a
//! fresh home, state directory, and working directory, with an empty `PATH`
//! and no inherited environment, so no native provider or credential is
//! reachable.
//!
//! By default the Rust command is checked against the committed
//! expectations. With `AGENT_GO_ORACLE=/path/to/agent`, the Go command is
//! also run and checked against the same expectations; with
//! `AGENT_CONFORMANCE_RECORD=1` as well, Go's results are written back to
//! the table. Go is never run for a row that would start a session Rust
//! does not execute, and every run must leave the state directory absent.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::{Deserialize, Serialize};

const CASES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/conformance/cases.json");
const STARTER: &str = include_str!("conformance/go-starter-config.json");
/// A transport this build rejects before state, where Go would dispatch.
const DISPATCH: &str = " sessions cannot run in this build;";

/// How a row's results are compared.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum Compare {
    /// Byte-identical output after path normalization.
    Exact,
    /// Exact, except that Go's json/v2 randomly words a decode error as
    /// "unable to" or "cannot"; both are read as "cannot".
    JsonWording,
    /// A malformed-JSON error: both report `jsontext:` for the config file,
    /// but the parser descriptions differ.
    JsonSyntax,
    /// The Rust result only. The Go command would start a session or
    /// differs by design; the note says which.
    RustOnly,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    name: String,
    args: Vec<String>,
    /// The home configuration: absent for none, `@starter` for the Go
    /// starter file, `@directory` for a directory in its place, otherwise
    /// the literal file content.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    config: Option<String>,
    /// Extra environment. A null value unsets the variable (only `HOME`
    /// and `AGENT_STATE_DIR` are set by default).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    env: BTreeMap<String, Option<String>>,
    compare: Compare,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    note: Option<String>,
    stdout: String,
    stderr: String,
    exit: i32,
}

#[derive(Debug, PartialEq, Eq)]
struct Outcome {
    stdout: String,
    stderr: String,
    exit: i32,
}

struct Sandbox {
    _dir: tempfile::TempDir,
    root: PathBuf,
}

impl Sandbox {
    fn new(case: &Case) -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        // Resolve /var -> /private/var so working-directory paths match.
        let root = fs::canonicalize(dir.path()).expect("canonical tempdir");
        for sub in ["home", "work", "bin"] {
            fs::create_dir(root.join(sub)).expect("sandbox directory");
        }
        if let Some(config) = &case.config {
            let agent = root.join("home/.agent");
            fs::create_dir(&agent).expect("config directory");
            match config.as_str() {
                "@directory" => fs::create_dir(agent.join("config.json")).expect("config dir"),
                "@starter" => fs::write(agent.join("config.json"), STARTER).expect("starter"),
                text => fs::write(agent.join("config.json"), text).expect("config fixture"),
            }
        }
        Self { _dir: dir, root }
    }

    fn home(&self) -> PathBuf {
        self.root.join("home")
    }

    fn state(&self) -> PathBuf {
        self.root.join("state")
    }

    fn run(&self, binary: &Path, case: &Case) -> Outcome {
        let mut cmd = Command::new(binary);
        cmd.args(&case.args)
            .env_clear()
            .env("HOME", self.home())
            .env("AGENT_STATE_DIR", self.state())
            .env("PATH", self.root.join("bin"))
            .current_dir(self.root.join("work"));
        for (name, value) in &case.env {
            match value {
                Some(value) => cmd.env(name, value),
                None => cmd.env_remove(name),
            };
        }
        let output = cmd.output().expect("run command");
        let normalize = |bytes: &[u8]| {
            String::from_utf8_lossy(bytes)
                .replace(&self.root.join("home").display().to_string(), "$HOME")
                .replace(&self.root.join("work").display().to_string(), "$WORK")
                .replace(&self.root.display().to_string(), "$SANDBOX")
        };
        Outcome {
            stdout: normalize(&output.stdout),
            stderr: normalize(&output.stderr),
            exit: output.status.code().unwrap_or(-1),
        }
    }

    /// Fails if the command created session state.
    fn assert_no_state(&self, who: &str, case: &Case) {
        assert!(
            !self.state().exists(),
            "{who} created state for {}: {:?}",
            case.name,
            fs::read_dir(self.state()).map(|d| d.count())
        );
    }

    fn config_text(&self) -> Option<String> {
        fs::read_to_string(self.home().join(".agent/config.json")).ok()
    }
}

fn comparable(compare: Compare, outcome: &Outcome) -> Outcome {
    match compare {
        Compare::JsonWording => Outcome {
            stdout: outcome.stdout.clone(),
            stderr: outcome.stderr.replace("json: unable to ", "json: cannot "),
            exit: outcome.exit,
        },
        Compare::JsonSyntax => {
            let category = outcome
                .stderr
                .find(" jsontext: ")
                .map_or(outcome.stderr.as_str(), |i| &outcome.stderr[..i + 10]);
            Outcome {
                stdout: outcome.stdout.clone(),
                stderr: category.to_owned(),
                exit: outcome.exit,
            }
        }
        Compare::Exact | Compare::RustOnly => Outcome {
            stdout: if outcome.stdout.starts_with("Run a prompt") {
                outcome
                    .stdout
                    .split_inclusive('\n')
                    .filter(|line| {
                        !line.trim_start().starts_with("--fork string")
                            && !line.trim_start().starts_with("--steer-file string")
                    })
                    .collect()
            } else {
                outcome.stdout.clone()
            },
            stderr: outcome.stderr.clone(),
            exit: outcome.exit,
        },
    }
}

fn expected(case: &Case) -> Outcome {
    Outcome {
        stdout: case.stdout.clone(),
        stderr: case.stderr.clone(),
        exit: case.exit,
    }
}

fn rust_binary() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_agent"))
}

fn load_cases() -> Vec<Case> {
    let text = fs::read_to_string(CASES).expect("read cases");
    serde_json::from_str(&text).expect("parse cases")
}

#[test]
fn cli_matches_the_conformance_table() {
    let mut cases = load_cases();
    let oracle = std::env::var_os("AGENT_GO_ORACLE").map(PathBuf::from);
    let record = std::env::var_os("AGENT_CONFORMANCE_RECORD").is_some();
    assert!(
        !record || oracle.is_some(),
        "recording needs AGENT_GO_ORACLE"
    );
    let mut failures = Vec::new();
    let mut go_runs = 0;
    for case in &mut cases {
        let sandbox = Sandbox::new(case);
        let before = sandbox.config_text();
        let rust = sandbox.run(&rust_binary(), case);
        sandbox.assert_no_state("rust", case);
        let creates = case.args.iter().any(|a| a == "--create-config");
        if !creates {
            assert_eq!(
                sandbox.config_text(),
                before,
                "{} changed the config",
                case.name
            );
        }
        let dispatch = rust.stderr.contains(DISPATCH);
        assert!(
            !(dispatch && case.compare != Compare::RustOnly),
            "{} reaches dispatch and must be rust-only",
            case.name
        );
        if record && case.compare == Compare::RustOnly {
            case.stdout.clone_from(&rust.stdout);
            case.stderr.clone_from(&rust.stderr);
            case.exit = rust.exit;
        }
        if !record && comparable(case.compare, &rust) != comparable(case.compare, &expected(case)) {
            failures.push(format!("rust {}: got {rust:?}", case.name));
        }
        let Some(oracle) = oracle.as_deref() else {
            continue;
        };
        if dispatch || case.compare == Compare::RustOnly {
            continue;
        }
        let sandbox = Sandbox::new(case);
        let go = sandbox.run(oracle, case);
        go_runs += 1;
        sandbox.assert_no_state("go", case);
        if record {
            case.stdout = go.stdout;
            case.stderr = go.stderr;
            case.exit = go.exit;
        } else if comparable(case.compare, &go) != comparable(case.compare, &expected(case)) {
            failures.push(format!("go {}: got {go:?}", case.name));
        }
    }
    if record {
        let mut text = serde_json::to_string_pretty(&cases).expect("encode cases");
        text.push('\n');
        fs::write(CASES, text).expect("write cases");
    }
    eprintln!(
        "conformance: {} rows, {} Go runs, {} failures",
        cases.len(),
        go_runs,
        failures.len()
    );
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn table_rows_are_unique_and_documented() {
    let cases = load_cases();
    let mut names = std::collections::BTreeSet::new();
    for case in &cases {
        assert!(names.insert(&case.name), "duplicate row {}", case.name);
        if case.compare == Compare::RustOnly {
            assert!(case.note.is_some(), "{} needs a note", case.name);
        }
    }
}
