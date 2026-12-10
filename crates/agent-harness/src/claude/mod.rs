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

use crate::policy::{Access, ToolFilter, TurnPolicy, validate_harness_args};
use crate::turn::{CacheTokens, Tokens, Usage};

/// Built-in Claude Code tools that mutate local files, run commands, manage
/// worktrees/schedules, or spawn subagents; removed from the model-visible
/// tool menu in read-only mode so user files remain read-only while read and
/// configured research tools stay available.
pub(crate) const READ_ONLY_DISALLOWED: &[&str] = &[
    "Edit",
    "Write",
    "NotebookEdit",
    "Bash",
    "Agent",
    "Task",
    "ExitPlanMode",
    "EnterWorktree",
    "ExitWorktree",
    "CronCreate",
    "CronDelete",
    "RemoteTrigger",
    "ScheduleWakeup",
];

/// Claude's native wildcard used internally to drop all MCP tools when
/// implementing a built-in-only `--tools` allowlist. Never accepted from
/// user-configured tool names.
const INTERNAL_MCP_WILDCARD: &str = "mcp__*";

/// Reports whether `name` is a single literal native Claude tool name
/// (built-in or `mcp__<server>__<tool>`). Strings containing commas,
/// whitespace, wildcards (`*`, `?`, `[`, `]`), permission-matcher syntax
/// (`(`, `)`, `:`), or a leading `-` cannot match a real Claude tool name and
/// must never be forwarded to `--tools` or `--disallowedTools`.
fn is_exact_native_tool_name(name: &str) -> bool {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphanumeric() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
}

/// Reports whether `name` can be forwarded literally to Claude's `--tools`
/// built-in allowlist without activating its `"default"` keyword, MCP
/// namespace, or multi-name/matcher syntax.
fn is_exact_builtin_allow_name(name: &str) -> bool {
    is_exact_native_tool_name(name)
        && !name.starts_with("mcp__")
        && !name.eq_ignore_ascii_case("default")
}

/// One entry emitted to Claude's `--disallowedTools` flag, distinguishing
/// exact literal tool names from the internal `mcp__*` wildcard used only to
/// implement a built-in-only allowlist.
#[derive(Debug, Clone, PartialEq, Eq)]
enum DisallowedEntry {
    Exact(String),
    InternalAllMcp,
}

impl DisallowedEntry {
    fn as_native_token(&self) -> &str {
        match self {
            Self::Exact(name) => name.as_str(),
            Self::InternalAllMcp => INTERNAL_MCP_WILDCARD,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ClaudeToolFlags {
    /// `None` omits `--tools` (inherit); `Some(vec![])` emits `--tools=` (none);
    /// `Some(names)` emits `--tools` with validated exact literal names.
    tools: Option<Vec<String>>,
    disallowed: Vec<DisallowedEntry>,
}

fn build_tool_flags(read_only: bool, filter: &ToolFilter) -> ClaudeToolFlags {
    let mut disallowed: Vec<DisallowedEntry> = Vec::new();
    let mut add_disallowed = |entry: DisallowedEntry| {
        if !disallowed.contains(&entry) {
            disallowed.push(entry);
        }
    };
    if read_only {
        for tool in READ_ONLY_DISALLOWED {
            add_disallowed(DisallowedEntry::Exact((*tool).to_owned()));
        }
    }
    let tools = match filter {
        ToolFilter::Inherit => None,
        ToolFilter::Deny(names) => {
            for name in names {
                if is_exact_native_tool_name(name) {
                    add_disallowed(DisallowedEntry::Exact(name.clone()));
                }
            }
            None
        }
        ToolFilter::Allow(names) => {
            let mut allowed = Vec::new();
            for name in names {
                if is_exact_builtin_allow_name(name) && !allowed.iter().any(|e| e == name) {
                    allowed.push(name.clone());
                }
            }
            // `--tools` restricts only built-in tools; add the internal MCP
            // wildcard so unlisted MCP integrations never leak past an
            // explicit allowlist.
            add_disallowed(DisallowedEntry::InternalAllMcp);
            Some(allowed)
        }
    };
    ClaudeToolFlags { tools, disallowed }
}

/// Validates a [`ToolFilter`] for Claude Code.
///
/// Claude's `--disallowedTools` supports both built-in and exact `mcp__*`
/// names; `--tools` restricts only built-in tools (paired with the internal
/// `--disallowedTools mcp__*` wildcard so unlisted MCP tools never leak).
/// Allowlists naming individual exact `mcp__*` tools cannot be selectively
/// honored without enumerating unknown MCP inventories, so they fail closed
/// before dispatch. Non-exact literals (such as wildcards or comma-containing
/// strings) are treated as absent unknown names rather than native syntax.
pub(crate) fn check_tool_filter(filter: &ToolFilter) -> Result<(), String> {
    if let ToolFilter::Allow(names) = filter
        && names
            .iter()
            .any(|name| is_exact_native_tool_name(name) && name.starts_with("mcp__"))
    {
        return Err(
            "Claude Code's native --tools allowlist selector covers only built-in tools and cannot selectively allow individual mcp__* tools (use deny to exclude specific mcp__* tools, or allow only built-in names)"
                .to_owned(),
        );
    }
    Ok(())
}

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
    /// Load the user's configured tools and settings for run/legacy turns.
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
    policy: TurnPolicy,
    permission: String,
    extra_args: Vec<String>,
}

/// Native Claude checkpoint. No native transcript or credential is
/// read by the harness when loading it.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub(crate) struct Checkpoint {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    common_policy: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    text_only: bool,
    #[serde(default)]
    user_configuration: bool,
    mode: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    extra_args: Vec<String>,
    #[serde(rename = "ID")]
    pub(crate) id: String,
    pub(crate) model: String,
    pub(crate) effort: String,
    pub(crate) workdir: PathBuf,
    pub(crate) parent: String,
    pub(crate) fresh: bool,
}

impl Claude {
    pub(crate) fn new(
        config: ClaudeConfig,
        policy: &TurnPolicy,
        extra_args: Vec<String>,
    ) -> Result<Self, String> {
        if policy.access == Access::Workspace {
            return Err(
                "route claude does not support --access workspace: Claude Code workspace confinement is not qualified across both commands and file tools"
                    .into(),
            );
        }
        check_tool_filter(&policy.tools)?;
        validate_harness_args("claude", policy, &extra_args)?;
        Ok(Self {
            config,
            policy: policy.clone(),
            permission: "bypassPermissions".into(),
            extra_args,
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
            common_policy: true,
            text_only: false,
            user_configuration: self.config.user_configuration,
            mode: Some(self.permission.clone()),
            extra_args: self.extra_args.clone(),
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
            && (!saved.common_policy
                || saved.text_only
                || saved.user_configuration != self.config.user_configuration
                || saved.extra_args != self.extra_args)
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
        let read_only = self.policy.access == Access::ReadOnly;
        if !self.config.user_configuration {
            cmd.args(["--strict-mcp-config", "--setting-sources=project,local"]);
        }
        let tool_flags = build_tool_flags(read_only, &self.policy.tools);
        if let Some(allowed) = &tool_flags.tools {
            if allowed.is_empty() {
                cmd.arg("--tools=");
            } else {
                cmd.args(["--tools", &allowed.join(",")]);
            }
        }
        if !tool_flags.disallowed.is_empty() {
            let joined = tool_flags
                .disallowed
                .iter()
                .map(DisallowedEntry::as_native_token)
                .collect::<Vec<_>>()
                .join(",");
            cmd.args(["--disallowedTools", &joined]);
        }
        let settings = if read_only {
            r#"{"sandbox":{"enabled":false},"disableAllHooks":true}"#
        } else {
            r#"{"sandbox":{"enabled":false}}"#
        };
        cmd.args(["--settings", settings]);
        let empty_allow =
            matches!(&self.policy.tools, ToolFilter::Allow(names) if names.is_empty());
        if read_only && !empty_allow {
            let snapshot = crate::git_review::snapshot(&s.workdir);
            cmd.args([
                "--system-prompt-snapshot",
                "off",
                "--append-system-prompt",
                &snapshot,
            ]);
        }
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
        cmd.args(&self.extra_args);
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

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|v| (*v).to_owned()).collect()
    }

    #[test]
    fn allow_never_splits_comma_literals_or_activates_wildcards_or_default_keyword() {
        // One literal "Read,Write" must never split into two selected names.
        let comma_only = build_tool_flags(false, &ToolFilter::Allow(s(&["Read,Write"])));
        assert_eq!(comma_only.tools, Some(Vec::new()));
        assert_eq!(comma_only.disallowed, vec![DisallowedEntry::InternalAllMcp]);

        // Mixed exact name + non-exact literals (comma, space, wildcard, matcher, keyword).
        let mixed = build_tool_flags(
            false,
            &ToolFilter::Allow(s(&[
                "Read",
                "Read,Write",
                "Read Write",
                "*",
                "Bash*",
                "mcp__*",
                "Bash(git *)",
                "default",
                "DEFAULT",
                "NoSuchTool",
            ])),
        );
        assert_eq!(mixed.tools, Some(s(&["Read", "NoSuchTool"])));
        assert_eq!(mixed.disallowed, vec![DisallowedEntry::InternalAllMcp]);

        // Exact MCP names in allow fail closed, whereas wildcard literals do not.
        assert!(check_tool_filter(&ToolFilter::Allow(s(&["mcp__srv__tool"]))).is_err());
        assert!(check_tool_filter(&ToolFilter::Allow(s(&["mcp__*"]))).is_ok());
        assert!(check_tool_filter(&ToolFilter::Allow(s(&["Read,Write"]))).is_ok());
    }

    #[test]
    fn deny_never_splits_literals_or_turns_user_wildcards_into_native_wildcards() {
        // Wildcards, comma lists, space lists, and matcher syntax are unmatched literals -> no-op.
        let noop = build_tool_flags(
            false,
            &ToolFilter::Deny(s(&[
                "Read,Write",
                "Read Write",
                "*",
                "mcp__*",
                "Bash*",
                "Bash(git *)",
                "-Bash",
            ])),
        );
        assert_eq!(noop.tools, None);
        assert!(noop.disallowed.is_empty(), "{noop:?}");

        // Exact native names (built-in, unknown exact, exact MCP) pass through as Exact entries,
        // never as InternalAllMcp.
        let exact = build_tool_flags(
            false,
            &ToolFilter::Deny(s(&[
                "Bash",
                "NoSuchTool",
                "mcp__canary__canary_echo",
                "Read,Write",
                "mcp__*",
            ])),
        );
        assert_eq!(exact.tools, None);
        assert_eq!(
            exact.disallowed,
            vec![
                DisallowedEntry::Exact("Bash".into()),
                DisallowedEntry::Exact("NoSuchTool".into()),
                DisallowedEntry::Exact("mcp__canary__canary_echo".into()),
            ]
        );
    }

    #[test]
    fn internal_mcp_wildcard_is_only_emitted_for_allowlists() {
        let ro_inherit = build_tool_flags(true, &ToolFilter::Inherit);
        assert!(
            !ro_inherit
                .disallowed
                .contains(&DisallowedEntry::InternalAllMcp)
        );

        let ro_deny_star = build_tool_flags(true, &ToolFilter::Deny(s(&["mcp__*"])));
        assert!(
            !ro_deny_star
                .disallowed
                .contains(&DisallowedEntry::InternalAllMcp)
        );
        assert!(
            !ro_deny_star
                .disallowed
                .iter()
                .any(|e| e.as_native_token() == INTERNAL_MCP_WILDCARD)
        );

        let ro_allow = build_tool_flags(true, &ToolFilter::Allow(s(&["Read"])));
        assert_eq!(ro_allow.tools, Some(s(&["Read"])));
        assert!(
            ro_allow
                .disallowed
                .contains(&DisallowedEntry::InternalAllMcp)
        );
        assert!(
            ro_allow
                .disallowed
                .contains(&DisallowedEntry::Exact("Write".into()))
        );
    }
}
