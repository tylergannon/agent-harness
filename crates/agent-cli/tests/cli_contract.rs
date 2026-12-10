//! Command-line behavior in an isolated home, state directory, and workdir.
//! Each case starts with an empty PATH and a cleared environment.

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

use serde::Deserialize;

const CASES: &str = include_str!("fixtures/cli/cases.json");
const STARTER: &str = include_str!("fixtures/cli/starter-config.json");

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    name: String,
    args: Vec<String>,
    /// A starter fixture, a directory in place of the file, or literal JSON.
    config: Option<String>,
    /// Extra environment. A null value unsets the variable.
    #[serde(default)]
    env: BTreeMap<String, Option<String>>,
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

    fn run(&self, case: &Case) -> Outcome {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_agent"));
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
    fn assert_no_state(&self, case: &Case) {
        assert!(
            !self.state().exists(),
            "agent created state for {}: {:?}",
            case.name,
            fs::read_dir(self.state()).map(|d| d.count())
        );
    }

    fn config_text(&self) -> Option<String> {
        fs::read_to_string(self.home().join(".agent/config.json")).ok()
    }
}

#[test]
fn cli_matches_its_contract() {
    let cases: Vec<Case> = serde_json::from_str(CASES).expect("parse cases");
    let mut names = std::collections::BTreeSet::new();
    let mut failures = Vec::new();
    for case in &cases {
        assert!(names.insert(&case.name), "duplicate row {}", case.name);
        let sandbox = Sandbox::new(case);
        let before = sandbox.config_text();
        let outcome = sandbox.run(case);
        sandbox.assert_no_state(case);
        if !case.args.iter().any(|arg| arg == "--create-config") {
            assert_eq!(
                sandbox.config_text(),
                before,
                "{} changed the config",
                case.name
            );
        }
        let expected = Outcome {
            stdout: case.stdout.replace("$VERSION", env!("CARGO_PKG_VERSION")),
            stderr: case.stderr.clone(),
            exit: case.exit,
        };
        if outcome != expected {
            failures.push(format!(
                "{}: expected {expected:?}, got {outcome:?}",
                case.name
            ));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
