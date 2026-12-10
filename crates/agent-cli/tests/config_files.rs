//! Home configuration files written and read by the `agent` command.

use std::fs;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::thread;

const STARTER: &str = include_str!("fixtures/cli/starter-config.json");

struct Home {
    dir: tempfile::TempDir,
}

impl Home {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        fs::create_dir(dir.path().join("bin")).expect("empty PATH directory");
        Self { dir }
    }

    fn path(&self) -> &Path {
        self.dir.path()
    }

    fn config(&self) -> PathBuf {
        self.path().join(".agent/config.json")
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_agent"));
        cmd.args(args)
            .env_clear()
            .env("HOME", self.path())
            .env("AGENT_STATE_DIR", self.path().join("state"))
            .env("PATH", self.path().join("bin"))
            .current_dir(self.path());
        cmd
    }

    fn run(&self, args: &[&str]) -> Output {
        let output = self.command(args).output().expect("run");
        assert!(!self.path().join("state").exists(), "state was created");
        output
    }

    fn agent_entries(&self) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(self.path().join(".agent"))
            .expect("list")
            .map(|e| e.expect("entry").file_name().to_string_lossy().into_owned())
            .collect();
        names.sort();
        names
    }
}

fn stdout(output: &Output) -> String {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).into_owned()
}

fn mode(path: &Path) -> u32 {
    fs::metadata(path).expect("stat").permissions().mode() & 0o777
}

#[test]
fn starter_has_expected_contents_and_permissions() {
    let home = Home::new();
    let created = stdout(&home.run(&["--create-config"]));
    assert_eq!(
        created,
        format!(
            "Created {}\nShell default: sol. Configured defaults for Codex, Claude, Antigravity, and Pi. Planner roles: fable and sol. Pi router: diffusion.\n",
            home.config().display()
        )
    );
    assert_eq!(fs::read_to_string(home.config()).expect("read"), STARTER);
    assert_eq!(mode(&home.config()), 0o600);
    assert_eq!(mode(&home.path().join(".agent")), 0o700);
    assert_eq!(home.agent_entries(), ["config.json"]);
}

#[test]
fn concurrent_initializers_create_once() {
    for _ in 0..5 {
        let home = Home::new();
        let outputs: Vec<String> = thread::scope(|scope| {
            let handles: Vec<_> = (0..8)
                .map(|_| scope.spawn(|| stdout(&home.run(&["--create-config"]))))
                .collect();
            handles
                .into_iter()
                .map(|h| h.join().expect("initializer"))
                .collect()
        });
        let created = outputs.iter().filter(|o| o.starts_with("Created ")).count();
        let existing = format!("Config already exists at {}\n", home.config().display());
        assert_eq!(created, 1, "{outputs:?}");
        assert!(
            outputs
                .iter()
                .all(|o| o.starts_with("Created ") || *o == existing),
            "{outputs:?}"
        );
        assert_eq!(fs::read_to_string(home.config()).expect("read"), STARTER);
        assert_eq!(home.agent_entries(), ["config.json"]);
    }
}

#[test]
fn existing_files_and_links_are_preserved() {
    let home = Home::new();
    fs::create_dir(home.path().join(".agent")).expect("mkdir");
    fs::write(home.config(), "user content").expect("user file");
    let out = stdout(&home.run(&["--create-config"]));
    assert_eq!(
        out,
        format!("Config already exists at {}\n", home.config().display())
    );
    assert_eq!(
        fs::read_to_string(home.config()).expect("read"),
        "user content"
    );

    let dangling = Home::new();
    fs::create_dir(dangling.path().join(".agent")).expect("mkdir");
    symlink("missing-target", dangling.config()).expect("symlink");
    let out = stdout(&dangling.run(&["--create-config"]));
    assert!(out.starts_with("Config already exists at "), "{out}");
    assert!(!dangling.path().join(".agent/missing-target").exists());
}

#[test]
fn starter_resolves_configured_role() {
    let home = Home::new();
    let canonical = fs::canonicalize(home.path()).expect("canonical");
    stdout(&home.run(&["--create-config"]));
    let explain = ["--explain", "--role", "df-sprint-plan/claude"];
    let selection = stdout(&home.run(&explain));
    let decoded: serde_json::Value = serde_json::from_str(&selection).expect("explain json");
    assert_eq!(decoded["provider"], "claude");
    assert_eq!(decoded["transport"], "claude");
    assert_eq!(decoded["model"], "claude-fable-5-2");
    assert_eq!(decoded["effort"], "");
    assert_eq!(decoded["source"], r#"roles["df-sprint-plan/claude"].model"#);
    assert_eq!(decoded["role"], "df-sprint-plan/claude");
    assert_eq!(decoded["caller"], "shell");
    assert_eq!(decoded["workdir"], canonical.display().to_string());
    assert_eq!(decoded["access"], "full");
    assert_eq!(decoded["accessSource"], "default");
    assert_eq!(decoded["tools"], serde_json::json!({"mode": "inherit"}));
    assert_eq!(decoded["toolsSource"], "default");
}
