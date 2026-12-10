//! Google Antigravity through the `agy` print-mode CLI, as the pinned Go
//! adapter drives it.
//!
//! Each native invocation is one `agy -p PROMPT --output-format
//! stream-json` process in its own process group. The first visible turn
//! creates the native conversation (`--new-project`); its verified `init`
//! identity is checkpointed on receipt and every later invocation resumes
//! it with `--conversation`. At a terminal result, the supervisor stops
//! the group while it owns the unreaped leader. Output drains are bounded,
//! and a pipe still held open after that bound leaves release unconfirmed.
//!
//! The common run and plan policies use a session-only `--settings`
//! object and, without native arguments, a private agent definition whose
//! tool inventory includes the schema `finish` tool. Plan denies writes,
//! commands, MCP and URL tools through those settings.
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

/// The legacy native permission controls, Go's `agy.Permissions`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub(crate) struct Permissions {
    pub(crate) mode: String,
    pub(crate) sandbox: bool,
    pub(crate) skip_tool_approval: bool,
}

/// Go's retained Antigravity checkpoint, `savedSession`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub(crate) struct Checkpoint {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    permissions: Option<Permissions>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    common: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    extra_args: Vec<String>,
    #[serde(rename = "ID")]
    pub(crate) id: String,
    pub(crate) model: String,
    pub(crate) effort: String,
    pub(crate) workdir: PathBuf,
    #[serde(rename = "ConversationID")]
    pub(crate) conversation_id: String,
}

/// The adapter for one session turn: the launcher, its policy and native
/// arguments.
#[derive(Debug)]
pub(crate) struct Agy {
    config: AgyConfig,
    /// The selected access, or `None` for legacy permissions.
    access: Option<Access>,
    permissions: Permissions,
    extra_args: Vec<String>,
    /// The role's `tools.allow` list, which becomes the main agent's tools.
    allow: Option<Vec<String>>,
}

impl Agy {
    /// The adapter for `access`, or legacy permissions without one. Native
    /// arguments that would replace owned state are rejected here, before
    /// any session state or process exists.
    pub(crate) fn new(
        config: AgyConfig,
        access: Option<Access>,
        permissions: Permissions,
        args: &[String],
        tools: &ToolFilter,
    ) -> Result<Self, String> {
        match access {
            Some(Access::Workspace) => {
                return Err("agy cannot honor access \"workspace\": it has no native setting that confines writes to the workdir; choose full or read-only".into());
            }
            Some(Access::Full) => {}
            Some(Access::ReadOnly) | None if args.is_empty() => {}
            Some(Access::ReadOnly) => {
                return Err("agy: --harness-args requires full access".into());
            }
            None => {
                return Err("agy: legacy permissions cannot use native arguments".into());
            }
        }
        if tools.deny.is_some() {
            return Err("agy cannot honor tools.deny: it has no native tool selector".into());
        }
        if !matches!(
            permissions.mode.as_str(),
            "" | "plan" | "auto" | "accept-edits"
        ) {
            return Err(format!(
                "unknown Antigravity mode {}",
                crate::go_quote(&permissions.mode)
            ));
        }
        check_harness_args("agy", args, !tools.is_empty())?;
        Ok(Self {
            config,
            access,
            permissions: if access.is_none() {
                permissions
            } else {
                Permissions::default()
            },
            extra_args: args.to_vec(),
            allow: tools.allow.clone(),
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
            permissions: self.access.is_none().then(|| self.permissions.clone()),
            common: self.access.is_some(),
            extra_args: self.extra_args.clone(),
            id: crate::process::new_native_id()?,
            model: model.into(),
            effort: effort.into(),
            workdir: workdir.into(),
            conversation_id: String::new(),
        })
    }

    /// Go's `LoadSession` checks. A checkpoint is written only once a
    /// conversation identity was verified, so it must carry one.
    pub(crate) fn validate(&self, saved: &Checkpoint, closing: bool) -> Result<(), String> {
        if !crate::process::is_native_id(&saved.id)
            || !crate::process::is_native_id(&saved.conversation_id)
        {
            return Err("invalid Antigravity checkpoint identity".into());
        }
        if closing {
            return Ok(());
        }
        if saved.common != self.access.is_some() || saved.extra_args != self.extra_args {
            return Err(
                "agy: session policy or native arguments differ from saved checkpoint".into(),
            );
        }
        if saved
            .permissions
            .as_ref()
            .is_some_and(|p| *p != self.permissions)
        {
            return Err("agy: session permissions differ from saved checkpoint".into());
        }
        Ok(())
    }

    /// The common policy's session settings, as Go's `policyArgs` encodes
    /// them (sorted keys).
    fn settings(&self) -> Option<String> {
        let access = self.access?;
        let mut settings = json!({
            "agentMode": "",
            "enableTerminalSandbox": false,
            "allowNonWorkspaceAccess": true,
            "disableSlashCommands": true,
        });
        if access == Access::ReadOnly {
            settings["toolPermission"] = "request-review".into();
            settings["permissions"] = json!({
                "allow": ["read_file(*)"],
                "deny": ["write_file(*)", "command(*)", "unsandboxed(*)", "mcp(*)",
                         "execute_url(*)", "read_url(*)"],
            });
        }
        Some(project::go_json(&settings))
    }

    /// One invocation's command line in Go's order. `agent` names the
    /// private agent definition directory and name, when one is used.
    fn command(&self, inv: &Invocation<'_>, agent: Option<(&Path, &str)>) -> Command {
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
        let p = &self.permissions;
        if !p.mode.is_empty() {
            cmd.args(["--mode", &p.mode]);
        }
        if p.sandbox {
            cmd.arg("--sandbox");
        }
        if p.skip_tool_approval {
            cmd.arg("--dangerously-skip-permissions");
        }
        if s.conversation_id.is_empty() {
            cmd.arg("--new-project");
        } else {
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
            cmd.args(["--settings", &settings]);
            if self.access == Some(Access::Full) {
                cmd.arg("--dangerously-skip-permissions");
            }
        }
        if let Some((root, name)) = agent {
            cmd.arg("--add-dir").arg(root).args(["--agent", name]);
        }
        cmd.args(&self.extra_args);
        cmd
    }

    /// Antigravity persists the main agent's tool inventory when a
    /// conversation is created. A role's `tools.allow` list becomes that
    /// inventory; without one the configured inventory is left alone.
    /// `finish` is required for `--json-schema` results.
    fn agent_definition(&self) -> std::io::Result<Option<tempfile::TempDir>> {
        let Some(allow) = &self.allow else {
            return Ok(None);
        };
        let mut tools = allow.clone();
        if !tools.iter().any(|t| t == "finish") {
            tools.push("finish".into());
        }
        let root = tempfile::Builder::new()
            .prefix("agent-harness-agy-")
            .tempdir()?;
        let name = agent_name(root.path());
        let dir = root.path().join(".agents").join("agents");
        crate::durable::create_private_dir_all(&dir)?;
        let body = format!(
            "---\nname: {name}\ndescription: Work on the project and report the outcome\nmainAgent: true\nsubagent: false\ntools: [{}]\ninheritMcp: false\ninheritCustomizations: false\n---\nWork on the user's request and report your answer in the final response.\n",
            tools.join(", ")
        );
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        std::io::Write::write_all(
            &mut options.open(dir.join(format!("{name}.md")))?,
            body.as_bytes(),
        )?;
        Ok(Some(root))
    }
}

fn agent_name(root: &Path) -> String {
    root.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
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
        Agy::new(
            AgyConfig::default(),
            Some(access),
            Permissions::default(),
            &args,
            tools,
        )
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
            agy(Access::ReadOnly, &["--x"]).expect_err("read-only"),
            "agy: --harness-args requires full access"
        );
        assert!(agy(Access::Full, &["--log-file", "/tmp/x"]).is_ok());
        assert!(agy(Access::Workspace, &[]).is_err());
        let allow = ToolFilter {
            allow: Some(vec!["read_file".into()]),
            deny: None,
        };
        assert_eq!(
            filtered(Access::Full, &["--agent=x"], &allow).expect_err("filter"),
            "agy: native argument --agent overrides the role's tool filter"
        );
        let deny = ToolFilter {
            allow: None,
            deny: Some(vec!["run_command".into()]),
        };
        assert!(filtered(Access::Full, &[], &deny).is_err());
    }

    #[test]
    fn encodes_go_settings_and_checkpoints() {
        let plan = agy(Access::ReadOnly, &[]).expect("plan");
        assert_eq!(
            plan.settings().as_deref(),
            Some(
                r#"{"agentMode":"","allowNonWorkspaceAccess":true,"disableSlashCommands":true,"enableTerminalSandbox":false,"permissions":{"allow":["read_file(*)"],"deny":["write_file(*)","command(*)","unsandboxed(*)","mcp(*)","execute_url(*)","read_url(*)"]},"toolPermission":"request-review"}"#
            )
        );
        let go = r#"{"Common":true,"ID":"2abfdeee-1c55-4d5e-9b07-1f2a3b4c5d6e","Model":"gemini-4-neon-low","Effort":"","Workdir":"/w","ConversationID":"55e84b96-f5fc-44b7-9f42-3f5157e49d31"}"#;
        let saved: Checkpoint = serde_json::from_str(go).expect("Go checkpoint");
        assert_eq!(serde_json::to_string(&saved).expect("encodes"), go);
        plan.validate(&saved, false).expect("matches plan");
        agy(Access::Full, &[])
            .expect("run")
            .validate(&saved, false)
            .expect("matches run");
        assert!(
            agy(Access::Full, &["--log-file=x"])
                .expect("args")
                .validate(&saved, false)
                .is_err()
        );
        let legacy = Agy::new(
            AgyConfig::default(),
            None,
            Permissions {
                mode: "plan".into(),
                ..Permissions::default()
            },
            &[],
            &ToolFilter::default(),
        )
        .expect("legacy");
        assert!(legacy.validate(&saved, false).is_err());
        legacy.validate(&saved, true).expect("close ignores policy");
        let created = legacy.create("m", "", Path::new("/w")).expect("create");
        assert!(serde_json::to_string(&created).expect("encodes").starts_with(r#"{"Permissions":{"Mode":"plan","Sandbox":false,"SkipToolApproval":false},"ID":"#));
    }

    #[test]
    fn writes_a_private_agent_definition() {
        let allow = ToolFilter {
            allow: Some(vec!["read_file".into(), "grep_search".into()]),
            deny: None,
        };
        let run = filtered(Access::Full, &[], &allow).expect("run");
        let root = run.agent_definition().expect("defines").expect("filtered");
        let name = agent_name(root.path());
        let file = root
            .path()
            .join(".agents/agents")
            .join(format!("{name}.md"));
        let text = std::fs::read_to_string(&file).expect("reads");
        assert!(text.starts_with(&format!("---\nname: {name}\n")));
        assert!(text.contains("tools: [read_file, grep_search, finish]"));
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&file).expect("meta").permissions().mode() & 0o777,
            0o600
        );
        assert!(
            agy(Access::Full, &[])
                .expect("unfiltered")
                .agent_definition()
                .expect("none")
                .is_none()
        );
    }
}
