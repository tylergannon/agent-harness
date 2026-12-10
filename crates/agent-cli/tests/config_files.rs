//! Home configuration files written and read by the `agent` command.
//!
//! With `AGENT_GO_ORACLE=/path/to/agent`, the concurrent and cross-reading
//! tests also run the Go command, which only creates or explains a
//! configuration here.

use std::fs;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::thread;

const STARTER: &str = include_str!("conformance/go-starter-config.json");

fn rust_binary() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_agent"))
}

fn oracle() -> Option<PathBuf> {
    std::env::var_os("AGENT_GO_ORACLE").map(PathBuf::from)
}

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

    fn command(&self, binary: &Path, args: &[&str]) -> Command {
        let mut cmd = Command::new(binary);
        cmd.args(args)
            .env_clear()
            .env("HOME", self.path())
            .env("AGENT_STATE_DIR", self.path().join("state"))
            .env("PATH", self.path().join("bin"))
            .current_dir(self.path());
        cmd
    }

    fn run(&self, binary: &Path, args: &[&str]) -> Output {
        let output = self.command(binary, args).output().expect("run");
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
fn starter_matches_go_bytes_and_metadata() {
    let home = Home::new();
    let created = stdout(&home.run(&rust_binary(), &["--create-config"]));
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
    if let Some(go) = oracle() {
        let go_home = Home::new();
        stdout(&go_home.run(&go, &["--create-config"]));
        assert_eq!(fs::read_to_string(go_home.config()).expect("read"), STARTER);
        assert_eq!(mode(&go_home.config()), 0o600);
        assert_eq!(mode(&go_home.path().join(".agent")), 0o700);
        assert_eq!(go_home.agent_entries(), ["config.json"]);
    }
}

#[test]
fn concurrent_initializers_create_once() {
    for _ in 0..5 {
        let home = Home::new();
        let go = oracle();
        let binaries: Vec<PathBuf> = (0..8)
            .map(|i| match &go {
                Some(go) if i % 2 == 1 => go.clone(),
                _ => rust_binary(),
            })
            .collect();
        let outputs: Vec<String> = thread::scope(|scope| {
            let handles: Vec<_> = binaries
                .iter()
                .map(|b| scope.spawn(|| stdout(&home.run(b, &["--create-config"]))))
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
    let out = stdout(&home.run(&rust_binary(), &["--create-config"]));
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
    let out = stdout(&dangling.run(&rust_binary(), &["--create-config"]));
    assert!(out.starts_with("Config already exists at "), "{out}");
    assert!(!dangling.path().join(".agent/missing-target").exists());
}

#[test]
fn programs_read_each_others_starter() {
    let rust_home = Home::new();
    stdout(&rust_home.run(&rust_binary(), &["--create-config"]));
    let explain = ["--explain", "--role", "df-sprint-plan/claude"];
    let rust_reads_rust = stdout(&rust_home.run(&rust_binary(), &explain));
    assert_eq!(
        rust_reads_rust,
        "{\"provider\":\"claude\",\"transport\":\"claude\",\"model\":\"claude-fable-5-2\",\"effort\":\"\",\"source\":\"roles[\\\"df-sprint-plan/claude\\\"].model\",\"role\":\"df-sprint-plan/claude\",\"caller\":\"shell\",\"mode\":\"run\"}\n"
    );
    let Some(go) = oracle() else {
        return;
    };
    let go_home = Home::new();
    stdout(&go_home.run(&go, &["--create-config"]));
    assert_eq!(
        stdout(&go_home.run(&rust_binary(), &explain)),
        rust_reads_rust
    );
    assert_eq!(stdout(&rust_home.run(&go, &explain)), rust_reads_rust);
}
