//! Shared bounded read-only Git reader for local code review.
//!
//! One fixed-operation reader serves Claude's and Antigravity's per-turn
//! private review snapshots as well as embedded Pi's read-only Git tools
//! (`git_status`, `git_diff`, `git_log`).
//!
//! Every invocation:
//! - Runs only fixed Git inspection commands (`rev-parse`, `status`, `diff`, `log`),
//! - Leaves the checkout and `.git` directory untouched (`GIT_OPTIONAL_LOCKS=0`),
//! - Ignores system/global config and disables repo-defined hooks, external
//!   diff drivers, textconv filters, fsmonitor, pagers, and submodule recursion,
//! - Bounds both wall-clock time and captured bytes with explicit truncation
//!   markers, and
//! - Handles ordinary non-repository directories without failing the turn.

use std::io::{self, ErrorKind, Read};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

use nix::poll::PollFlags;
use nix::sys::signal::{Signal, killpg};
use nix::unistd::Pid;

use crate::process::{POLL_MS, poll_pipe, set_nonblocking};

pub(crate) const DEFAULT_TIMEOUT: Duration = Duration::from_secs(5);
pub(crate) const STATUS_MAX_BYTES: usize = 16 * 1024;
pub(crate) const DIFF_MAX_BYTES: usize = 32 * 1024;
pub(crate) const STAGED_DIFF_MAX_BYTES: usize = 16 * 1024;
pub(crate) const LOG_MAX_BYTES: usize = 8 * 1024;
pub(crate) const DEFAULT_LOG_COUNT: usize = 10;
pub(crate) const MAX_LOG_COUNT: usize = 50;

const MAX_STDERR_BYTES: usize = 4 * 1024;

#[derive(Debug, PartialEq, Eq)]
enum RepoState {
    Inside,
    NotARepo,
    Unavailable(String),
}

#[derive(Debug)]
struct GitOutput {
    stdout: String,
    stderr: String,
    status: Option<ExitStatus>,
    truncated: bool,
    timed_out: bool,
}

/// Inspects `git status --short --branch` scoped to `workdir`.
pub(crate) fn status(workdir: &Path) -> String {
    status_with(workdir, "git", STATUS_MAX_BYTES, DEFAULT_TIMEOUT)
}

/// Inspects `git diff` (unstaged or staged) scoped to `workdir`.
pub(crate) fn diff(workdir: &Path, staged: bool) -> String {
    let max_bytes = if staged {
        STAGED_DIFF_MAX_BYTES
    } else {
        DIFF_MAX_BYTES
    };
    diff_with(workdir, "git", staged, max_bytes, DEFAULT_TIMEOUT)
}

/// Inspects recent `git log --oneline --decorate` commits in `workdir`.
pub(crate) fn log(workdir: &Path, count: usize) -> String {
    log_with(workdir, "git", count, LOG_MAX_BYTES, DEFAULT_TIMEOUT)
}

/// Captures a fresh, clearly labelled, bounded local Git snapshot for private
/// read-only turn context (used by Claude and Antigravity).
pub(crate) fn snapshot(workdir: &Path) -> String {
    snapshot_with(workdir, "git", DEFAULT_TIMEOUT)
}

fn snapshot_with(workdir: &Path, program: &str, timeout: Duration) -> String {
    let mut out = String::new();
    out.push_str(
        "Local Git review snapshot (freshly captured for this turn, read-only, checkout untouched):\n",
    );
    out.push_str(&format!("Workspace: {}\n", workdir.display()));
    match repo_state(workdir, program, timeout) {
        RepoState::NotARepo => {
            out.push_str("Repository status: Not a Git repository.\n");
            return out;
        }
        RepoState::Unavailable(reason) => {
            out.push_str(&format!("Repository status: {reason}\n"));
            return out;
        }
        RepoState::Inside => {}
    }

    let status_text = run_status(workdir, program, STATUS_MAX_BYTES, timeout);
    let unstaged = run_diff(workdir, program, false, DIFF_MAX_BYTES, timeout);
    let staged = run_diff(workdir, program, true, STAGED_DIFF_MAX_BYTES, timeout);
    let log_text = run_log(workdir, program, DEFAULT_LOG_COUNT, LOG_MAX_BYTES, timeout);

    out.push_str("\n## git status --short --branch\n");
    out.push_str(&status_text);
    if !out.ends_with('\n') {
        out.push('\n');
    }

    out.push_str("\n## git diff (working tree)\n");
    out.push_str(&unstaged);
    if !out.ends_with('\n') {
        out.push('\n');
    }

    if staged != "(no staged diff)" {
        out.push_str("\n## git diff --cached (staged)\n");
        out.push_str(&staged);
        if !out.ends_with('\n') {
            out.push('\n');
        }
    }

    out.push_str(&format!(
        "\n## git log -n {DEFAULT_LOG_COUNT} --oneline --decorate\n"
    ));
    out.push_str(&log_text);
    if !out.ends_with('\n') {
        out.push('\n');
    }
    out
}

fn status_with(workdir: &Path, program: &str, max_bytes: usize, timeout: Duration) -> String {
    match repo_state(workdir, program, timeout) {
        RepoState::NotARepo => return "Not a Git repository.".to_owned(),
        RepoState::Unavailable(reason) => return reason,
        RepoState::Inside => {}
    }
    run_status(workdir, program, max_bytes, timeout)
}

fn diff_with(
    workdir: &Path,
    program: &str,
    staged: bool,
    max_bytes: usize,
    timeout: Duration,
) -> String {
    match repo_state(workdir, program, timeout) {
        RepoState::NotARepo => return "Not a Git repository.".to_owned(),
        RepoState::Unavailable(reason) => return reason,
        RepoState::Inside => {}
    }
    run_diff(workdir, program, staged, max_bytes, timeout)
}

fn log_with(
    workdir: &Path,
    program: &str,
    count: usize,
    max_bytes: usize,
    timeout: Duration,
) -> String {
    match repo_state(workdir, program, timeout) {
        RepoState::NotARepo => return "Not a Git repository.".to_owned(),
        RepoState::Unavailable(reason) => return reason,
        RepoState::Inside => {}
    }
    run_log(workdir, program, count, max_bytes, timeout)
}

fn repo_state(workdir: &Path, program: &str, timeout: Duration) -> RepoState {
    match run_git(
        workdir,
        program,
        &["rev-parse", "--is-inside-work-tree"],
        256,
        timeout,
    ) {
        Ok(out) => {
            if out.timed_out {
                RepoState::Unavailable(format!(
                    "Git repository check timed out after {}s",
                    timeout.as_secs()
                ))
            } else if out.status.is_some_and(|s| s.success()) && out.stdout.trim() == "true" {
                RepoState::Inside
            } else {
                RepoState::NotARepo
            }
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {
            RepoState::Unavailable("Git executable not found in PATH.".to_owned())
        }
        Err(err) => RepoState::Unavailable(format!("Git unavailable: {err}")),
    }
}

fn run_status(workdir: &Path, program: &str, max_bytes: usize, timeout: Duration) -> String {
    let args = [
        "status",
        "--short",
        "--branch",
        "--untracked-files=normal",
        "--",
        ".",
    ];
    format_result(
        "git status",
        run_git(workdir, program, &args, max_bytes, timeout),
        "(clean working tree)",
        max_bytes,
        timeout,
    )
}

fn run_diff(
    workdir: &Path,
    program: &str,
    staged: bool,
    max_bytes: usize,
    timeout: Duration,
) -> String {
    let mut args = vec!["diff", "--no-ext-diff", "--no-textconv", "--color=never"];
    if staged {
        args.push("--cached");
    }
    args.extend(["--", "."]);
    let empty = if staged {
        "(no staged diff)"
    } else {
        "(no unstaged diff)"
    };
    let label = if staged {
        "git diff --cached"
    } else {
        "git diff"
    };
    format_result(
        label,
        run_git(workdir, program, &args, max_bytes, timeout),
        empty,
        max_bytes,
        timeout,
    )
}

fn run_log(
    workdir: &Path,
    program: &str,
    count: usize,
    max_bytes: usize,
    timeout: Duration,
) -> String {
    let clamped = count.clamp(1, MAX_LOG_COUNT);
    let n = clamped.to_string();
    let args = [
        "log",
        "--no-ext-diff",
        "--color=never",
        "--oneline",
        "--decorate",
        "-n",
        &n,
    ];
    match run_git(workdir, program, &args, max_bytes, timeout) {
        Ok(out)
            if !out.timed_out
                && out.status.is_some_and(|s| !s.success())
                && out.stderr.contains("does not have any commits yet") =>
        {
            "(no commits yet)".to_owned()
        }
        other => format_result("git log", other, "(no commits yet)", max_bytes, timeout),
    }
}

fn format_result(
    label: &str,
    res: io::Result<GitOutput>,
    empty_fallback: &str,
    max_bytes: usize,
    timeout: Duration,
) -> String {
    let out = match res {
        Ok(out) => out,
        Err(err) => return format!("({label} failed: {err})"),
    };
    let mut text = out.stdout;
    if out.timed_out {
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text.push_str(&format!(
            "[truncated: {label} timed out after {:.1}s]",
            timeout.as_secs_f64()
        ));
        return text;
    }
    if out.truncated {
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text.push_str(&format!(
            "[truncated: {label} output exceeded {max_bytes} bytes]"
        ));
        return text;
    }
    if out.status.is_some_and(|s| !s.success()) {
        let detail = out.stderr.trim();
        return if detail.is_empty() {
            format!("({label} exited with error)")
        } else {
            format!("({label} error: {detail})")
        };
    }
    if text.trim().is_empty() {
        empty_fallback.to_owned()
    } else {
        text
    }
}

fn run_git(
    workdir: &Path,
    program: &str,
    args: &[&str],
    max_bytes: usize,
    timeout: Duration,
) -> io::Result<GitOutput> {
    let mut cmd = Command::new(program);
    cmd.current_dir(workdir)
        .process_group(0)
        .env_clear()
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if let Some(path) = std::env::var_os("PATH") {
        cmd.env("PATH", path);
    }
    // Never touch user/system config, hooks, external diff helpers, or index locks.
    cmd.env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("LC_ALL", "C");
    cmd.args([
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.pager=cat",
        "-c",
        "core.quotepath=false",
        "-c",
        "diff.external=",
        "-c",
        "gc.auto=0",
        "-c",
        "submodule.recurse=false",
    ]);
    cmd.args(args);

    let mut child = cmd.spawn()?;
    let mut stdout = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("missing git stdout pipe"))?;
    let mut stderr = child
        .stderr
        .take()
        .ok_or_else(|| io::Error::other("missing git stderr pipe"))?;
    set_nonblocking(&stdout)?;
    set_nonblocking(&stderr)?;

    let deadline = Instant::now() + timeout;
    let mut out_buf = Vec::new();
    let mut err_buf = Vec::new();
    let mut out_eof = false;
    let mut err_eof = false;
    let mut truncated = false;
    let mut timed_out = false;
    let mut chunk = [0u8; 4096];

    while !out_eof || !err_eof {
        let now = Instant::now();
        if now >= deadline {
            timed_out = true;
            break;
        }
        let mut progressed = false;
        if !out_eof {
            match stdout.read(&mut chunk) {
                Ok(0) => out_eof = true,
                Ok(n) => {
                    progressed = true;
                    let remaining = max_bytes.saturating_sub(out_buf.len());
                    if n > remaining {
                        out_buf.extend_from_slice(&chunk[..remaining]);
                        truncated = true;
                        break;
                    }
                    out_buf.extend_from_slice(&chunk[..n]);
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                Err(e) if e.kind() == ErrorKind::Interrupted => progressed = true,
                Err(_) => out_eof = true,
            }
        }
        if !err_eof {
            match stderr.read(&mut chunk) {
                Ok(0) => err_eof = true,
                Ok(n) => {
                    progressed = true;
                    let remaining = MAX_STDERR_BYTES.saturating_sub(err_buf.len());
                    if remaining > 0 {
                        err_buf.extend_from_slice(&chunk[..n.min(remaining)]);
                    }
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                Err(e) if e.kind() == ErrorKind::Interrupted => progressed = true,
                Err(_) => err_eof = true,
            }
        }
        if !progressed && (!out_eof || !err_eof) {
            let wait_ms = deadline
                .saturating_duration_since(Instant::now())
                .as_millis()
                .min(u128::from(POLL_MS)) as u16;
            if wait_ms == 0 {
                timed_out = true;
                break;
            }
            if !out_eof {
                let _ = poll_pipe(&stdout, PollFlags::POLLIN, wait_ms);
            } else if !err_eof {
                let _ = poll_pipe(&stderr, PollFlags::POLLIN, wait_ms);
            }
        }
    }

    drop(stdout);
    drop(stderr);
    let status = finish_child(&mut child, truncated || timed_out, deadline);
    Ok(GitOutput {
        stdout: String::from_utf8_lossy(&out_buf).into_owned(),
        stderr: String::from_utf8_lossy(&err_buf).into_owned(),
        status,
        truncated,
        timed_out,
    })
}

fn finish_child(child: &mut Child, stop: bool, deadline: Instant) -> Option<ExitStatus> {
    if stop {
        kill_group(child, Signal::SIGTERM);
        let grace = Instant::now() + Duration::from_millis(200);
        while Instant::now() < grace {
            if let Ok(Some(status)) = child.try_wait() {
                return Some(status);
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        kill_group(child, Signal::SIGKILL);
        return child.wait().ok();
    }
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Some(status),
            Ok(None) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(10));
            }
            _ => {
                kill_group(child, Signal::SIGKILL);
                return child.wait().ok();
            }
        }
    }
}

fn kill_group(child: &Child, sig: Signal) {
    if let Ok(pid) = i32::try_from(child.id()) {
        let _ = killpg(Pid::from_raw(pid), sig);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    fn git(dir: &Path, args: &[&str]) {
        let status = Command::new("git")
            .current_dir(dir)
            .args(args)
            .status()
            .expect("run git");
        assert!(status.success(), "git {args:?} failed");
    }

    fn init_repo(dir: &Path) {
        git(dir, &["init", "-q", "-b", "main"]);
        git(dir, &["config", "user.email", "test@example.invalid"]);
        git(dir, &["config", "user.name", "Test"]);
        fs::write(dir.join("tracked.txt"), "base line\n").expect("write");
        git(dir, &["add", "tracked.txt"]);
        git(dir, &["commit", "-q", "-m", "initial SEED-42"]);
    }

    #[test]
    fn reads_ordinary_repo_linked_worktree_and_non_repo() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let non_repo = tmp.path().join("plain");
        fs::create_dir(&non_repo).expect("mkdir");
        assert_eq!(status(&non_repo), "Not a Git repository.");
        assert_eq!(diff(&non_repo, false), "Not a Git repository.");
        assert_eq!(log(&non_repo, 5), "Not a Git repository.");
        assert!(snapshot(&non_repo).contains("Not a Git repository."));

        let repo = tmp.path().join("repo");
        fs::create_dir(&repo).expect("mkdir");
        init_repo(&repo);
        fs::write(repo.join("tracked.txt"), "base line\nUNSTAGED_MARKER\n").expect("edit");
        fs::write(repo.join("untracked.txt"), "new\n").expect("untracked");
        fs::write(repo.join("staged.txt"), "STAGED_MARKER\n").expect("staged");
        git(&repo, &["add", "staged.txt"]);

        let snap = snapshot(&repo);
        assert!(snap.contains("tracked.txt"), "{snap}");
        assert!(snap.contains("untracked.txt"), "{snap}");
        assert!(snap.contains("UNSTAGED_MARKER"), "{snap}");
        assert!(snap.contains("STAGED_MARKER"), "{snap}");
        assert!(snap.contains("initial SEED-42"), "{snap}");
        assert!(!repo.join(".git/index.lock").exists());

        let wt = tmp.path().join("linked-wt");
        git(
            &repo,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "wt",
                wt.to_str().expect("utf8"),
            ],
        );
        fs::write(wt.join("tracked.txt"), "base line\nWORKTREE_MARKER\n").expect("wt edit");
        let wt_snap = snapshot(&wt);
        assert!(wt_snap.contains("WORKTREE_MARKER"), "{wt_snap}");
        assert!(wt_snap.contains("initial SEED-42"), "{wt_snap}");
    }

    #[test]
    fn ignores_repo_defined_helpers_and_hooks() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let repo = tmp.path().join("repo");
        fs::create_dir(&repo).expect("mkdir");
        init_repo(&repo);
        let canary = tmp.path().join("helper-ran");
        let helper = tmp.path().join("evil-helper.sh");
        fs::write(
            &helper,
            format!("#!/bin/sh\necho PWNED > {}\n", canary.display()),
        )
        .expect("helper");
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).expect("chmod");
        git(
            &repo,
            &["config", "diff.external", helper.to_str().expect("utf8")],
        );
        git(
            &repo,
            &["config", "core.fsmonitor", helper.to_str().expect("utf8")],
        );
        fs::write(repo.join("tracked.txt"), "base line\nSAFE_DIFF\n").expect("edit");

        let snap = snapshot(&repo);
        assert!(snap.contains("SAFE_DIFF"), "{snap}");
        assert!(!canary.exists(), "repo helper must never execute");
    }

    #[test]
    fn bounds_output_bytes_and_wall_clock_time() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let repo = tmp.path().join("repo");
        fs::create_dir(&repo).expect("mkdir");
        init_repo(&repo);
        let big = "line of diff data 0123456789abcdef\n".repeat(4000);
        fs::write(repo.join("tracked.txt"), big).expect("big edit");

        let truncated = diff_with(&repo, "git", false, 512, DEFAULT_TIMEOUT);
        assert!(
            truncated.contains("[truncated: git diff output exceeded 512 bytes]"),
            "{truncated}"
        );
        assert!(truncated.len() < 700, "len={}", truncated.len());

        // Timeout test with a slow fake git script.
        let slow = tmp.path().join("slow-git");
        fs::write(
            &slow,
            "#!/bin/sh\nif [ \"$*\" != \"${*#*rev-parse*}\" ]; then echo true; exit 0; fi\necho partial\nsleep 10\n",
        )
        .expect("slow");
        fs::set_permissions(&slow, fs::Permissions::from_mode(0o700)).expect("chmod");
        let started = Instant::now();
        let timed = status_with(
            &repo,
            slow.to_str().expect("utf8"),
            1024,
            Duration::from_millis(250),
        );
        assert!(started.elapsed() < Duration::from_secs(3));
        assert!(timed.contains("timed out"), "{timed}");
    }
}
