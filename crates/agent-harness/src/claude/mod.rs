//! Turn-scoped Claude Code via the native Agent SDK stream-json protocol.

mod completion;
mod project;
mod wire;

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config::ToolFilter;
use crate::selection::{Access, check_harness_args};
use crate::turn::{CacheTokens, Tokens, Usage};

pub use wire::Steering;
pub(crate) use wire::Turn;

/// Native launcher configuration. By default Claude uses its native login
/// and project/local settings. The child's inherited environment is
/// discarded, including any ambient Anthropic key, token or endpoint, so an
/// exported variable never changes the login or billing route. Only
/// [`ClaudeAuth`] values set by the caller reach the Claude child.
#[derive(Debug, Clone)]
pub struct ClaudeConfig {
    /// Executable name or path.
    pub program: OsString,
    /// Load the user's configured tools, MCP servers and settings for new
    /// sessions (the default). A retained session keeps the choice it was
    /// created with.
    pub user_configuration: bool,
    /// Time to wait after requesting native interruption.
    pub interrupt_grace: Duration,
    /// Intentional Claude-only credential and endpoint overrides.
    pub auth: ClaudeAuth,
}

impl Default for ClaudeConfig {
    fn default() -> Self {
        Self {
            program: "claude".into(),
            user_configuration: true,
            interrupt_grace: Duration::from_secs(5),
            auth: ClaudeAuth::default(),
        }
    }
}

/// Claude credentials and endpoint chosen by the caller. Each set field is
/// passed to the Claude child only, under its native variable name, and is
/// never read from the harness environment. Leaving every field unset (the
/// default) keeps Claude Code's native subscription login.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct ClaudeAuth {
    /// `CLAUDE_CODE_OAUTH_TOKEN`.
    pub oauth_token: Option<String>,
    /// `ANTHROPIC_API_KEY`. Claude Code bills this key instead of the login.
    pub api_key: Option<String>,
    /// `ANTHROPIC_AUTH_TOKEN`.
    pub auth_token: Option<String>,
    /// `ANTHROPIC_BASE_URL`.
    pub base_url: Option<String>,
}

impl ClaudeAuth {
    /// The native variables this override sets.
    fn vars(&self) -> impl Iterator<Item = (&'static str, &str)> {
        [
            ("CLAUDE_CODE_OAUTH_TOKEN", &self.oauth_token),
            ("ANTHROPIC_API_KEY", &self.api_key),
            ("ANTHROPIC_AUTH_TOKEN", &self.auth_token),
            ("ANTHROPIC_BASE_URL", &self.base_url),
        ]
        .into_iter()
        .filter_map(|(key, value)| value.as_deref().map(|value| (key, value)))
    }
}

impl std::fmt::Debug for ClaudeAuth {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let set: Vec<_> = self.vars().map(|(key, _)| key).collect();
        f.debug_struct("ClaudeAuth").field("set", &set).finish()
    }
}

#[derive(Debug)]
pub(crate) struct Claude {
    pub(super) config: ClaudeConfig,
    common: bool,
    permission: String,
    text_only: bool,
    tools: ToolFilter,
    args: Vec<String>,
}

/// Go's native Claude checkpoint. No native transcript or credential is
/// read by the harness when loading it.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub(crate) struct Checkpoint {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    common_policy: bool,
    text_only: bool,
    user_configuration: bool,
    mode: Option<String>,
    #[serde(rename = "ID")]
    pub(crate) id: String,
    pub(crate) model: String,
    pub(crate) effort: String,
    pub(crate) workdir: PathBuf,
    pub(crate) parent: String,
    pub(crate) fresh: bool,
}

impl Claude {
    /// The native permission mode for `access`, or the legacy mode
    /// without one.
    pub(crate) fn new(
        config: ClaudeConfig,
        access: Option<Access>,
        legacy: &str,
        text_only: bool,
        tools: &ToolFilter,
        args: &[String],
    ) -> Result<Self, String> {
        check_harness_args("claude", args, !tools.is_empty())?;
        if !args.is_empty() && access != Some(Access::Full) {
            return Err("claude: --harness-args requires full access".into());
        }
        let permission = match access {
            Some(Access::Full) => "bypassPermissions",
            Some(Access::Workspace) => {
                return Err("claude cannot honor access \"workspace\": it has no native setting that confines writes to the workdir; choose full or read-only".into());
            }
            Some(Access::ReadOnly) => "plan",
            None if matches!(
                legacy,
                "default" | "acceptEdits" | "plan" | "bypassPermissions" | "dontAsk" | "auto"
            ) =>
            {
                legacy
            }
            None => {
                return Err(format!(
                    "unknown Claude permission mode {}",
                    crate::go_quote(legacy)
                ));
            }
        };
        Ok(Self {
            config,
            common: access.is_some(),
            permission: permission.into(),
            text_only: access.is_none() && text_only,
            tools: tools.clone(),
            args: args.to_vec(),
        })
    }

    pub(crate) fn create(
        &self,
        model: &str,
        effort: &str,
        workdir: &Path,
        parent: String,
    ) -> io::Result<Checkpoint> {
        let id = crate::process::new_native_id()?;
        Ok(Checkpoint {
            common_policy: self.common,
            text_only: self.text_only,
            user_configuration: self.config.user_configuration,
            mode: Some(self.permission.clone()),
            id,
            model: model.into(),
            effort: effort.into(),
            workdir: workdir.into(),
            fresh: parent.is_empty(),
            parent,
        })
    }

    pub(crate) fn validate(&self, saved: &Checkpoint, closing: bool) -> Result<(), String> {
        if !crate::process::is_native_id(&saved.id)
            || (!saved.parent.is_empty() && !crate::process::is_native_id(&saved.parent))
            || (saved.fresh && !saved.parent.is_empty())
            || saved.parent == saved.id
        {
            return Err("invalid Claude checkpoint identity".into());
        }
        if !closing
            && (saved.common_policy != self.common
                || (!saved.common_policy
                    && saved.mode.as_deref().is_some_and(|mode| {
                        mode != self.permission || saved.text_only != self.text_only
                    })))
        {
            return Err("claude: session permissions differ from saved checkpoint".into());
        }
        Ok(())
    }

    pub(crate) fn checkpoint_policy(&self, s: &mut Checkpoint) {
        s.mode = Some(self.permission.clone());
    }

    fn command(&self, s: &Checkpoint, schema: Option<&Value>) -> Command {
        use std::os::unix::process::CommandExt;
        let mut cmd = Command::new(&self.config.program);
        cmd.current_dir(&s.workdir)
            .process_group(0)
            .env_clear()
            .args([
                "--output-format",
                "stream-json",
                "--verbose",
                "--input-format",
                "stream-json",
                "--include-partial-messages",
                "--model",
                &s.model,
                "--permission-mode",
                &self.permission,
            ]);
        // CLAUDE_CONFIG_DIR selects which native login is used; it carries
        // no credential and keeps a lane's private state where it was.
        for key in crate::process::DEFAULT_ENV
            .iter()
            .copied()
            .chain(["CLAUDE_CONFIG_DIR"])
        {
            if let Some(val) = std::env::var_os(key) {
                cmd.env(key, val);
            }
        }
        cmd.envs(self.config.auth.vars());
        // Go sets the turn's provider for nested harness invocations.
        cmd.env("AGENT_CALLER", "claude")
            .env("CLAUDE_CODE_ENTRYPOINT", "sdk-go")
            .env("CLAUDE_AGENT_SDK_VERSION", "0.1.0")
            .env("CLAUDE_CODE_AUTO_COMPACT_WINDOW", "256000");
        if self.permission == "bypassPermissions" {
            cmd.arg("--dangerously-skip-permissions");
        }
        if !s.user_configuration || self.text_only {
            let sources = if self.text_only { "" } else { "project,local" };
            cmd.args([
                "--strict-mcp-config",
                &format!("--setting-sources={sources}"),
            ]);
        }
        if self.text_only {
            cmd.arg("--tools=");
        }
        if self.common {
            cmd.args(["--settings", r#"{"sandbox":{"enabled":false}}"#]);
        }
        match self.tools.list() {
            Some(("allow", names)) => {
                let mut names = names.to_vec();
                if schema.is_some() && !names.iter().any(|n| n == "StructuredOutput") {
                    names.push("StructuredOutput".into());
                }
                cmd.args(["--tools", &names.join(",")]);
                if s.user_configuration {
                    cmd.arg("--strict-mcp-config");
                }
            }
            Some((_, names)) if !names.is_empty() => {
                cmd.args(["--disallowedTools", &names.join(",")]);
            }
            _ => {}
        }
        cmd.args(&self.args);
        if let Some(schema) = schema {
            cmd.args(["--json-schema", &schema.to_string()]);
        }
        if !s.effort.is_empty() {
            cmd.args(["--effort", &s.effort]);
        }
        if !s.parent.is_empty() {
            cmd.args([
                "--resume",
                &s.parent,
                "--fork-session",
                "--session-id",
                &s.id,
            ]);
        } else if s.fresh {
            cmd.args(["--session-id", &s.id]);
        } else {
            cmd.args(["--resume", &s.id]);
        }
        cmd
    }
}

fn usage(frame: &Value, model: &str) -> Option<BTreeMap<String, Usage>> {
    let number = |v: &Value| v.as_f64().unwrap_or_default();
    let report = |cost, input, output: f64, thinking: f64, read, write| Usage {
        cost,
        tokens: Tokens {
            input,
            output: (output - thinking).max(0.0),
            reasoning: thinking,
            cache: CacheTokens { read, write },
        },
    };
    let mut models = BTreeMap::new();
    if let Some(native) = frame["modelUsage"].as_object() {
        for (name, v) in native.iter().filter(|(_, v)| v.is_object()) {
            models.insert(
                name.clone(),
                report(
                    number(&v["costUSD"]),
                    number(&v["inputTokens"]),
                    number(&v["outputTokens"]),
                    number(&v["thinkingTokens"]),
                    number(&v["cacheReadInputTokens"]),
                    number(&v["cacheCreationInputTokens"]),
                ),
            );
        }
    }
    let v = &frame["usage"];
    if models.is_empty() && (v.is_object() || frame["total_cost_usd"].is_number()) {
        models.insert(
            model.into(),
            report(
                number(&frame["total_cost_usd"]),
                number(&v["input_tokens"]),
                number(&v["output_tokens"]),
                number(&v["output_tokens_details"]["thinking_tokens"]),
                number(&v["cache_read_input_tokens"]),
                number(&v["cache_creation_input_tokens"]),
            ),
        );
    }
    (!models.is_empty()).then_some(models)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn argv(
        access: Access,
        tools: ToolFilter,
        args: &[&str],
        schema: Option<&Value>,
    ) -> Vec<String> {
        let args: Vec<String> = args.iter().map(|a| (*a).to_owned()).collect();
        let claude = Claude::new(
            ClaudeConfig::default(),
            Some(access),
            "",
            false,
            &tools,
            &args,
        )
        .expect("claude");
        let s = claude
            .create("sonnet", "", Path::new("/w"), String::new())
            .expect("checkpoint");
        claude
            .command(&s, schema)
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect()
    }

    fn after<'a>(args: &'a [String], name: &str) -> Option<&'a str> {
        let i = args.iter().position(|a| a == name)?;
        args.get(i + 1).map(String::as_str)
    }

    #[test]
    fn maps_access_and_role_filters_to_native_options() {
        let full = argv(
            Access::Full,
            ToolFilter::default(),
            &["--add-dir", "/x"],
            None,
        );
        assert_eq!(after(&full, "--permission-mode"), Some("bypassPermissions"));
        assert!(full.contains(&"--dangerously-skip-permissions".into()));
        assert!(!full.contains(&"--tools".into()));
        assert!(full.ends_with(&[
            "--add-dir".into(),
            "/x".into(),
            "--session-id".into(),
            full.last().expect("id").clone()
        ]));

        let deny = ToolFilter {
            allow: None,
            deny: Some(vec!["Bash".into(), "WebFetch".into()]),
        };
        let read_only = argv(Access::ReadOnly, deny, &[], None);
        assert_eq!(after(&read_only, "--permission-mode"), Some("plan"));
        assert_eq!(
            after(&read_only, "--disallowedTools"),
            Some("Bash,WebFetch")
        );
        assert!(!read_only.contains(&"--dangerously-skip-permissions".into()));

        let allow = ToolFilter {
            allow: Some(vec!["Read".into()]),
            deny: None,
        };
        let schema = serde_json::json!({"type": "object"});
        let listed = argv(Access::Full, allow, &[], Some(&schema));
        assert_eq!(after(&listed, "--tools"), Some("Read,StructuredOutput"));
        assert!(listed.contains(&"--strict-mcp-config".into()));
        let none = ToolFilter {
            allow: Some(Vec::new()),
            deny: None,
        };
        assert_eq!(
            after(&argv(Access::Full, none, &[], None), "--tools"),
            Some("")
        );
        assert!(
            Claude::new(
                ClaudeConfig::default(),
                Some(Access::Workspace),
                "",
                false,
                &ToolFilter::default(),
                &[],
            )
            .is_err()
        );

        let err = Claude::new(
            ClaudeConfig::default(),
            Some(Access::ReadOnly),
            "",
            false,
            &ToolFilter::default(),
            &["--x".into()],
        )
        .expect_err("read-only args");
        assert_eq!(err, "claude: --harness-args requires full access");
    }
}
