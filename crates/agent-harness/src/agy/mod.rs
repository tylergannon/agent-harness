//! Google Antigravity through the `agy` print-mode CLI, as the pinned Go
//! adapter drives it.
//!
//! Each native invocation is one `agy -p PROMPT --output-format
//! stream-json` process in its own process group. The first visible turn
//! creates a native conversation in Antigravity's default CLI project. Its
//! verified `init` identity is checkpointed on receipt and every later
//! invocation resumes it with `--conversation`. At a terminal result, the
//! supervisor stops the group while it owns the unreaped leader. Output drains
//! are bounded, and a pipe still held open after that bound leaves release
//! unconfirmed.
//!
//! Full access sends a session-only `--settings` object and
//! `--dangerously-skip-permissions` with the invocation it was given for;
//! native arguments go only on the opening invocation. A resume without access
//! sends neither, so Antigravity keeps the conversation's permissions
//! itself.
//!
//! Steering interrupts the active invocation and resumes the same native
//! conversation with the queued message before the turn returns. It is
//! accepted only after the conversation identity is verified and saved,
//! so a steer can never replace the first prompt of a new conversation.

mod project;
mod run;

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::config::ToolFilter;
use crate::selection::{Access, check_harness_args};

pub use run::Steering;
pub(crate) use run::Turn;

/// Native launcher configuration.
///
/// The child's environment is cleared to the harness's base allowlist, so
/// ambient credentials, tokens and endpoints of other tools never reach
/// Antigravity. Antigravity keeps its own native login.
#[derive(Debug, Clone)]
pub struct AgyConfig {
    /// Executable name or path.
    pub program: OsString,
    /// Time to wait after interrupting the native process group before
    /// killing it, as Go's control timeout.
    pub interrupt_grace: Duration,
}

impl Default for AgyConfig {
    fn default() -> Self {
        Self {
            program: "agy".into(),
            interrupt_grace: Duration::from_secs(5),
        }
    }
}

/// Go's retained Antigravity checkpoint, `savedSession`. Permission
/// fields that older records carried are ignored on load.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub(crate) struct Checkpoint {
    #[serde(rename = "ID")]
    pub(crate) id: String,
    pub(crate) model: String,
    pub(crate) effort: String,
    pub(crate) workdir: PathBuf,
    #[serde(rename = "ConversationID")]
    pub(crate) conversation_id: String,
}

/// The adapter for one session turn: the launcher, the opening access and
/// native arguments.
#[derive(Debug)]
pub(crate) struct Agy {
    config: AgyConfig,
    /// The access for this invocation. A continuation without it leaves
    /// permissions to Antigravity.
    access: Option<Access>,
    extra_args: Vec<String>,
}

impl Agy {
    /// The adapter for `access`. Unsupported access, tool filters and
    /// native arguments that would replace owned state are rejected here,
    /// before any session state or process exists.
    pub(crate) fn new(
        config: AgyConfig,
        access: Option<Access>,
        args: &[String],
        tools: &ToolFilter,
    ) -> Result<Self, String> {
        match access {
            Some(Access::Workspace) => {
                return Err("agy cannot honor access \"workspace\": it has no native setting that confines writes to the workdir; choose full or read-only".into());
            }
            Some(Access::ReadOnly) => {
                return Err("agy cannot honor access \"read-only\": its native modes do not enforce read-only; choose full".into());
            }
            Some(Access::Full) | None => {}
        }
        if let Some((kind, _)) = tools.list() {
            return Err(format!(
                "agy cannot honor tools.{kind}: it has no native tool selector"
            ));
        }
        check_harness_args("agy", args, false)?;
        Ok(Self {
            config,
            access,
            extra_args: args.to_vec(),
        })
    }

    /// Reserves the adapter session. The native conversation is created by
    /// the first visible turn, so no hidden model call escapes the stream.
    pub(crate) fn create(
        &self,
        model: &str,
        effort: &str,
        workdir: &Path,
    ) -> std::io::Result<Checkpoint> {
        Ok(Checkpoint {
            id: crate::process::new_native_id()?,
            model: model.into(),
            effort: effort.into(),
            workdir: workdir.into(),
            conversation_id: String::new(),
        })
    }

    /// Go's `LoadSession` checks. A checkpoint is written only once a
    /// conversation identity was verified, so it must carry one.
    pub(crate) fn validate(saved: &Checkpoint) -> Result<(), String> {
        if !crate::process::is_native_id(&saved.id)
            || !crate::process::is_native_id(&saved.conversation_id)
        {
            return Err("invalid Antigravity checkpoint identity".into());
        }
        Ok(())
    }

    /// The full-access settings, as Go's `policyArgs` encodes them (sorted
    /// keys).
    fn settings(&self) -> Option<String> {
        (self.access == Some(Access::Full)).then(|| {
            project::go_json(&json!({
                "agentMode": "",
                "enableTerminalSandbox": false,
                "allowNonWorkspaceAccess": true,
            }))
        })
    }

    /// One invocation's command line in Go's order. Native arguments go
    /// only on the opening invocation. Access settings go wherever access was
    /// given, and otherwise the conversation keeps what Antigravity holds.
    fn command(&self, inv: &Invocation<'_>) -> Command {
        use std::os::unix::process::CommandExt;
        let s = inv.checkpoint;
        let mut cmd = Command::new(&self.config.program);
        cmd.current_dir(&s.workdir).process_group(0).env_clear();
        for key in crate::process::DEFAULT_ENV {
            if let Some(val) = std::env::var_os(key) {
                cmd.env(key, val);
            }
        }
        for (key, val) in std::env::vars_os() {
            if key.to_str().is_some_and(|k| k.starts_with("LC_")) {
                cmd.env(key, val);
            }
        }
        // Go sets the turn's provider for nested harness invocations.
        cmd.env("AGENT_CALLER", "agy");
        cmd.arg("-p")
            .arg(inv.prompt)
            .args(["--output-format", "stream-json", "--add-dir"])
            .arg(&s.workdir);
        let opening = s.conversation_id.is_empty();
        if !opening {
            cmd.args(["--conversation", &s.conversation_id]);
        }
        if !s.model.is_empty() {
            cmd.args(["--model", &s.model]);
        }
        if !s.effort.is_empty() && !model_includes_effort(&s.model) {
            cmd.args(["--effort", &s.effort]);
        }
        if let Some(schema) = inv.schema {
            cmd.args(["--json-schema", schema]);
        }
        cmd.args(["--print-timeout", &print_timeout(inv.deadline)]);
        if let Some(settings) = self.settings() {
            cmd.args(["--settings", &settings, "--dangerously-skip-permissions"]);
        }
        if opening {
            cmd.args(&self.extra_args);
        }
        cmd
    }
}

/// One native process's inputs.
struct Invocation<'a> {
    checkpoint: &'a Checkpoint,
    prompt: &'a str,
    schema: Option<&'a str>,
    deadline: Option<Instant>,
}

/// Whether a native model name already fixes its effort, as
/// `gemini-3.8-flash-high` does, so no `--effort` goes with it.
fn model_includes_effort(model: &str) -> bool {
    ["-low", "-medium", "-high", "-xhigh", "-max"]
        .iter()
        .any(|suffix| model.ends_with(suffix))
}

const PRINT_BACKSTOP: Duration = Duration::from_secs(24 * 60 * 60);

/// Go's `--print-timeout`: a day without a deadline, else the remaining
/// time plus 30 seconds and at least one second, written as Go's
/// `time.Duration.String`.
fn print_timeout(deadline: Option<Instant>) -> String {
    let backstop = deadline.map_or(PRINT_BACKSTOP, |at| {
        (at.saturating_duration_since(Instant::now()) + Duration::from_secs(30))
            .max(Duration::from_secs(1))
    });
    go_duration(backstop)
}

/// Go's `time.Duration.String` for durations of at least one second.
fn go_duration(d: Duration) -> String {
    let total = d.as_nanos();
    let hours = total / 3_600_000_000_000;
    let minutes = total / 60_000_000_000 % 60;
    let nanos = total % 60_000_000_000;
    let mut seconds = format!("{}", nanos / 1_000_000_000);
    let frac = nanos % 1_000_000_000;
    if frac != 0 {
        let digits = format!("{frac:09}");
        seconds.push('.');
        seconds.push_str(digits.trim_end_matches('0'));
    }
    if hours > 0 {
        format!("{hours}h{minutes}m{seconds}s")
    } else if minutes > 0 {
        format!("{minutes}m{seconds}s")
    } else {
        format!("{seconds}s")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn agy(access: Access, args: &[&str]) -> Result<Agy, String> {
        filtered(access, args, &ToolFilter::default())
    }

    fn filtered(access: Access, args: &[&str], tools: &ToolFilter) -> Result<Agy, String> {
        let args: Vec<String> = args.iter().map(|a| (*a).to_owned()).collect();
        Agy::new(AgyConfig::default(), Some(access), &args, tools)
    }

    #[test]
    fn formats_durations_like_go() {
        assert_eq!(go_duration(PRINT_BACKSTOP), "24h0m0s");
        assert_eq!(go_duration(Duration::from_secs(1)), "1s");
        assert_eq!(go_duration(Duration::from_millis(90_500)), "1m30.5s");
        assert_eq!(
            go_duration(Duration::from_nanos(3_600_000_000_001)),
            "1h0m0.000000001s"
        );
        let near = print_timeout(Some(Instant::now() + Duration::from_secs(10)));
        assert!(near.starts_with("39.") || near == "40s", "{near}");
    }

    #[test]
    fn rejects_owned_selectors_before_spawn() {
        assert_eq!(
            agy(Access::Full, &["-r=x"]).expect_err("identity"),
            "agy: native argument -r overrides the retained conversation identity; use agent --resume"
        );
        assert_eq!(
            agy(Access::Full, &["--continue"]).expect_err("identity"),
            "agy: native argument --continue overrides the retained conversation identity; use agent --resume"
        );
        for arg in [
            "--new-project",
            "--project=existing-project",
            "-p",
            "--prompt=x",
            "--output-format",
            "--remote-agent",
            "--json-schema={}",
        ] {
            assert!(
                agy(Access::Full, &[arg])
                    .expect_err(arg)
                    .contains("overrides a setting the session owns")
            );
        }
        assert_eq!(
            agy(Access::ReadOnly, &[]).expect_err("read-only"),
            "agy cannot honor access \"read-only\": its native modes do not enforce read-only; choose full"
        );
        assert!(agy(Access::Full, &["--log-file", "/tmp/x"]).is_ok());
        assert!(agy(Access::Full, &["--agent=x"]).is_ok());
        assert!(agy(Access::Workspace, &[]).is_err());
        let allow = ToolFilter {
            allow: Some(vec!["read_file".into()]),
            deny: None,
        };
        assert_eq!(
            filtered(Access::Full, &[], &allow).expect_err("filter"),
            "agy cannot honor tools.allow: it has no native tool selector"
        );
    }

    #[test]
    fn access_goes_with_any_invocation_and_native_args_only_with_opening() {
        let full = agy(Access::Full, &["--log-file=x"]).expect("full");
        assert_eq!(
            full.settings().as_deref(),
            Some(
                r#"{"agentMode":"","allowNonWorkspaceAccess":true,"enableTerminalSandbox":false}"#
            )
        );
        let mut saved = full.create("m", "", Path::new("/w")).expect("create");
        let args = |s: &Checkpoint| -> Vec<String> {
            full.command(&Invocation {
                checkpoint: s,
                prompt: "p",
                schema: None,
                deadline: None,
            })
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect()
        };
        let opening = args(&saved);
        assert!(!opening.contains(&"--conversation".into()));
        assert!(opening.contains(&"--dangerously-skip-permissions".into()));
        assert!(opening.contains(&"--log-file=x".into()));
        saved.conversation_id = "55e84b96-f5fc-44b7-9f42-3f5157e49d31".into();
        let resumed = args(&saved);
        assert!(resumed.contains(&"--settings".into()), "{resumed:?}");
        assert!(resumed.contains(&"--dangerously-skip-permissions".into()));
        assert!(!resumed.contains(&"--log-file=x".into()), "{resumed:?}");
        // Without access, a resume leaves permissions to Antigravity.
        let plain = Agy::new(AgyConfig::default(), None, &[], &ToolFilter::default())
            .expect("plain")
            .command(&Invocation {
                checkpoint: &saved,
                prompt: "p",
                schema: None,
                deadline: None,
            });
        let plain: Vec<String> = plain
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        for omitted in ["--settings", "--dangerously-skip-permissions"] {
            assert!(!plain.contains(&omitted.into()), "{omitted}: {plain:?}");
        }
    }

    #[test]
    fn ignores_legacy_checkpoint_permissions() {
        let go = r#"{"Permissions":{"Mode":"plan","Sandbox":true,"SkipToolApproval":false},"Common":true,"ExtraArgs":["--x"],"ID":"2abfdeee-1c55-4d5e-9b07-1f2a3b4c5d6e","Model":"gemini-4-neon-low","Effort":"","Workdir":"/w","ConversationID":"55e84b96-f5fc-44b7-9f42-3f5157e49d31"}"#;
        let saved: Checkpoint = serde_json::from_str(go).expect("Go checkpoint");
        Agy::validate(&saved).expect("valid identity");
        assert_eq!(
            serde_json::to_string(&saved).expect("encodes"),
            r#"{"ID":"2abfdeee-1c55-4d5e-9b07-1f2a3b4c5d6e","Model":"gemini-4-neon-low","Effort":"","Workdir":"/w","ConversationID":"55e84b96-f5fc-44b7-9f42-3f5157e49d31"}"#
        );
    }
}
