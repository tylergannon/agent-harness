//! Shared permission policy, profile tool filtering, and route qualification.
//!
//! One resolver and one qualification check serve `--explain`, CLI execution,
//! and the public [`crate::session::Store`] boundary so fresh selection,
//! resume, and fork enforce the exact same contract.

use std::fmt;
use std::path::{Path, PathBuf};
use std::str::FromStr;

use serde::{Deserialize, Serialize};

use crate::gotext::quote;
use crate::router::Router;
use crate::selection::{SelectionError, workspace};

/// Common reasoning effort levels accepted across providers.
pub const COMMON_EFFORTS: [&str; 3] = ["low", "medium", "high"];

/// Filesystem authority requested for a session turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Access {
    /// Ordinary coding may write beyond `--workdir` with the current account's
    /// authority.
    #[default]
    Full,
    /// Source edits, builds, and local tests write inside `--workdir` and
    /// documented native scratch space.
    Workspace,
    /// Inspection only; user files remain read-only.
    ReadOnly,
}

impl Access {
    /// The canonical CLI and JSON spelling.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Full => "full",
            Self::Workspace => "workspace",
            Self::ReadOnly => "read-only",
        }
    }

    /// Parses `full`, `workspace`, or `read-only`.
    pub fn parse(value: &str) -> Result<Self, String> {
        match value {
            "full" => Ok(Self::Full),
            "workspace" => Ok(Self::Workspace),
            "read-only" => Ok(Self::ReadOnly),
            _ => Err(format!(
                "invalid access {} (choose full, workspace or read-only)",
                quote(value)
            )),
        }
    }
}

impl fmt::Display for Access {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for Access {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::parse(s)
    }
}

/// Optional profile-level filter over a harness's configured model-facing tools.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(tag = "mode", content = "names", rename_all = "kebab-case")]
pub enum ToolFilter {
    /// Pass through the selected harness's configured inventory.
    #[default]
    Inherit,
    /// Offer only the named tools already present in that inventory.
    /// An empty list selects zero optional model tools.
    Allow(Vec<String>),
    /// Offer the configured inventory minus the named tools.
    /// An empty list makes no changes and behaves like [`Self::Inherit`].
    Deny(Vec<String>),
}

impl ToolFilter {
    /// Reports whether this filter modifies the harness's default inventory.
    ///
    /// An empty allowlist is effective (it selects zero optional model tools);
    /// an empty denylist is not effective (it inherits).
    pub fn is_effective(&self) -> bool {
        match self {
            Self::Inherit => false,
            Self::Allow(_) => true,
            Self::Deny(names) => !names.is_empty(),
        }
    }

    /// Reports whether a tool with exact native spelling `name` passes this
    /// filter.
    pub fn matches(&self, name: &str) -> bool {
        match self {
            Self::Inherit => true,
            Self::Allow(names) => names.iter().any(|candidate| candidate == name),
            Self::Deny(names) => !names.iter().any(|candidate| candidate == name),
        }
    }

    /// Validates that every tool name in the filter is a nonempty string
    /// without control characters.
    pub fn validate(&self, field: &str) -> Result<(), String> {
        let (list_key, names) = match self {
            Self::Inherit => return Ok(()),
            Self::Allow(names) => ("allow", names),
            Self::Deny(names) => ("deny", names),
        };
        for (index, name) in names.iter().enumerate() {
            if name.trim().is_empty() || name.contains(['\0', '\r', '\n']) {
                return Err(format!(
                    "{field}.{list_key}[{index}] must be a nonempty tool name"
                ));
            }
        }
        Ok(())
    }
}

/// The confirmed or pending permission policy retained for a session turn.
///
/// Both fields are required when deserialized from durable state so missing
/// fields in older session records never default to full access.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct TurnPolicy {
    /// Filesystem authority for the turn.
    pub access: Access,
    /// Profile tool filter for the turn.
    pub tools: ToolFilter,
}

impl TurnPolicy {
    /// Validates the policy's tool filter names.
    pub fn validate(&self, tools_field: &str) -> Result<(), String> {
        self.tools.validate(tools_field)
    }
}

/// All inputs required to qualify a route before `--explain`, CLI dispatch,
/// or public [`crate::session::Store`] operations.
#[derive(Debug, Clone, Copy)]
pub struct RouteInput<'a> {
    /// Selected provider (`codex`, `codex-app-server`, `claude`, `agy`, `pi`).
    pub provider: &'a str,
    /// Selected transport (`codex-exec`, `codex-app-server`, `claude`, `agy`, `pi`).
    pub transport: &'a str,
    /// Selected native model ID.
    pub model: &'a str,
    /// Selected effort (`""`, `"low"`, `"medium"`, or `"high"`).
    pub effort: &'a str,
    /// Selected Pi router, if applicable.
    pub router: Option<&'a Router>,
    /// Requested working directory.
    pub workdir: &'a Path,
    /// Requested turn policy.
    pub policy: &'a TurnPolicy,
    /// Retained native child arguments.
    pub harness_args: &'a [String],
    /// Selected role name, if any.
    pub role: &'a str,
    /// Source of `policy.access` for attribution (`--access`, `roles[...].access`, `access`, `default`).
    pub access_source: &'a str,
    /// Source of `policy.tools` for attribution (`roles[...].tools`, `default`).
    pub tools_source: &'a str,
    /// Source of `effort` for attribution (`--effort`, `roles[...].effort`, `""`).
    pub effort_source: &'a str,
    /// Path to `config.json` when attributing config-sourced errors.
    pub config_path: Option<&'a Path>,
}

/// Qualified route outputs shared by `--explain` and dispatch.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RouteQualification {
    /// Canonical absolute working directory.
    pub workdir: PathBuf,
    /// Model-visible tool names when the adapter knows them statically.
    pub effective_tools: Option<Vec<String>>,
    /// Known limits for this route and policy.
    pub limits: Vec<String>,
}

fn attribute(
    config_path: Option<&Path>,
    source: &str,
    message: impl fmt::Display,
) -> SelectionError {
    if let Some(path) = config_path
        && !source.is_empty()
        && !source.starts_with("--")
        && source != "default"
    {
        SelectionError::new(format!("{}: {source}: {message}", path.display()))
    } else {
        SelectionError::new(message.to_string())
    }
}

/// Validates the common effort level (`""`, `"low"`, `"medium"`, or `"high"`)
/// against the selected provider, model, and Pi router.
pub fn validate_effort(
    provider: &str,
    model: &str,
    effort: &str,
    router: Option<&Router>,
) -> Result<(), String> {
    if effort.is_empty() {
        return Ok(());
    }
    if !COMMON_EFFORTS.contains(&effort) {
        return Err(format!(
            "unsupported effort {} (choose low, medium or high)",
            quote(effort)
        ));
    }
    match provider {
        "agy" => {
            if let Some((_, suffix)) = model.rsplit_once('-')
                && ["low", "medium", "high", "xhigh", "max"].contains(&suffix)
                && suffix != effort
            {
                return Err(format!("--effort {effort} conflicts with model {model}"));
            }
            Ok(())
        }
        "pi" => {
            if router.is_some_and(|r| !r.is_diffusion()) {
                return Err(format!(
                    "pi: model {} on a custom router does not support --effort",
                    quote(model)
                ));
            }
            Ok(())
        }
        "codex" | "codex-app-server" | "claude" => Ok(()),
        other => Err(format!(
            "choose --provider codex, codex-app-server, claude, pi or agy (got {})",
            quote(other)
        )),
    }
}

/// Runs the shared admission and route-qualification checks for fresh
/// explain, CLI dispatch, and the public [`crate::session::Store`] boundary.
pub fn qualify_route(input: &RouteInput<'_>) -> Result<RouteQualification, SelectionError> {
    let resolved_workdir =
        workspace(input.workdir).map_err(|e| SelectionError::new(e.to_string()))?;

    let tools_field = if input.tools_source.is_empty() || input.tools_source == "default" {
        "tools"
    } else {
        input.tools_source
    };
    input
        .policy
        .validate(tools_field)
        .map_err(|e| attribute(input.config_path, input.tools_source, e))?;

    match (input.provider, input.transport) {
        ("codex", "codex-exec")
        | ("codex-app-server", "codex-app-server")
        | ("claude", "claude")
        | ("agy", "agy")
        | ("pi", "pi") => {}
        (_, other) => {
            return Err(SelectionError::new(format!(
                "unknown or mismatched provider transport {} for provider {}",
                quote(other),
                quote(input.provider)
            )));
        }
    }

    validate_effort(input.provider, input.model, input.effort, input.router)
        .map_err(|e| attribute(input.config_path, input.effort_source, e))?;

    qualify_access(input)?;
    qualify_tools(input)?;
    validate_harness_args(input.transport, input.policy, input.harness_args)
        .map_err(|e| attribute(input.config_path, input.access_source, e))?;

    let effective_tools = effective_tools_for_route(input, &resolved_workdir)?;
    let limits = route_limits(input);

    Ok(RouteQualification {
        workdir: resolved_workdir,
        effective_tools,
        limits,
    })
}

fn qualify_access(input: &RouteInput<'_>) -> Result<(), SelectionError> {
    let unsupported = |detail: &str| {
        Err(attribute(
            input.config_path,
            input.access_source,
            format!(
                "route {} does not support --access {}: {detail}",
                input.transport,
                input.policy.access.as_str()
            ),
        ))
    };
    match (input.transport, input.policy.access) {
        (
            "codex-exec" | "codex-app-server",
            Access::Full | Access::Workspace | Access::ReadOnly,
        ) => Ok(()),
        ("claude", Access::Full | Access::ReadOnly) => Ok(()),
        ("claude", Access::Workspace) => unsupported(
            "Claude Code workspace confinement is not qualified across both commands and file tools",
        ),
        ("agy", Access::Full | Access::ReadOnly) => Ok(()),
        ("agy", Access::Workspace) => unsupported(
            "Antigravity workspace confinement is not qualified across both commands and file tools",
        ),
        ("pi", Access::Full | Access::ReadOnly) => Ok(()),
        ("pi", Access::Workspace) => unsupported(
            "embedded Pi shell runs with host authority and cannot confine writes to --workdir",
        ),
        _ => unsupported("unsupported route"),
    }
}

fn qualify_tools(input: &RouteInput<'_>) -> Result<(), SelectionError> {
    if !input.policy.tools.is_effective() {
        return Ok(());
    }
    let role_prefix = if input.role.is_empty() {
        String::new()
    } else {
        format!("role {} on ", quote(input.role))
    };
    let unsupported = |detail: &str| {
        Err(attribute(
            input.config_path,
            input.tools_source,
            format!("{role_prefix}route {}: {detail}", input.transport),
        ))
    };
    match input.transport {
        "pi" => Ok(()),
        "codex-exec" => unsupported(
            "Codex exec does not support exact-name profile tool filtering; omit tools or use an empty denylist",
        ),
        "codex-app-server" => unsupported(
            "Codex app-server does not support exact-name profile tool filtering; omit tools or use an empty denylist",
        ),
        "claude" => {
            #[cfg(unix)]
            {
                if let Err(detail) = crate::claude::check_tool_filter(&input.policy.tools) {
                    return unsupported(&detail);
                }
            }
            Ok(())
        }
        "agy" => unsupported("Antigravity does not support exact-name profile tool filtering"),
        _ => unsupported("profile tool filtering is unsupported"),
    }
}

/// Validates `--harness-args` for a transport and turn policy. Shared between
/// selection qualification and adapter constructors.
pub fn validate_harness_args(
    transport: &str,
    policy: &TurnPolicy,
    args: &[String],
) -> Result<(), String> {
    if args.is_empty() {
        return Ok(());
    }
    match transport {
        "codex-exec" | "claude" | "agy" => {}
        "codex-app-server" => {
            return Err("--harness-args requires Codex exec; use --provider codex".to_owned());
        }
        other => {
            return Err(format!("--harness-args is not supported for {other}"));
        }
    }
    if policy.access != Access::Full {
        return Err(format!(
            "--harness-args requires full access (resolved access is {})",
            policy.access
        ));
    }
    match transport {
        "codex-exec" => validate_codex_exec_args(args),
        "claude" => validate_claude_args(args, policy.tools.is_effective()),
        "agy" => validate_agy_args(args, policy.tools.is_effective()),
        _ => Ok(()),
    }
}

/// Validates native arguments for direct Codex exec.
pub fn validate_codex_exec_args(args: &[String]) -> Result<(), String> {
    for arg in args {
        if matches!(arg.as_str(), "--" | "resume" | "fork" | "review") {
            return Err(format!(
                "Codex exec argument {} conflicts with Agent Harness session routing; use --flag=value when passing it as an option value",
                quote(arg)
            ));
        }
        let name = arg.split_once('=').map_or(arg.as_str(), |(n, _)| n);
        if matches!(
            name,
            "-C" | "--cd"
                | "--worktree"
                | "--json"
                | "--output-schema"
                | "-o"
                | "--output-last-message"
                | "--ephemeral"
                | "--cloud"
                | "--remote"
                | "-m"
                | "--model"
        ) {
            return Err(format!(
                "Codex exec argument {} conflicts with Agent Harness routing, workdir, model, or output framing",
                quote(name)
            ));
        }
    }
    Ok(())
}

/// Validates native arguments for Claude Code.
pub fn validate_claude_args(args: &[String], has_tool_filter: bool) -> Result<(), String> {
    for arg in args {
        if arg == "--" {
            return Err(
                "claude: native argument -- conflicts with Agent Harness session routing or output framing"
                    .to_owned(),
            );
        }
        let name = arg.split_once('=').map_or(arg.as_str(), |(n, _)| n);
        let Some(rest) = name.strip_prefix('-') else {
            continue;
        };
        let rest = rest.strip_prefix('-').unwrap_or(rest);
        if matches!(
            rest,
            "session-id"
                | "resume"
                | "r"
                | "continue"
                | "c"
                | "fork-session"
                | "no-session-persistence"
        ) {
            return Err(format!(
                "claude: native argument {name} overrides the retained session identity; use agent --resume or --fork"
            ));
        }
        if matches!(
            rest,
            "p" | "print"
                | "output-format"
                | "input-format"
                | "include-partial-messages"
                | "json-schema"
                | "replay-user-messages"
                | "verbose"
                | "model"
                | "w"
                | "worktree"
                | "bg"
                | "background"
                | "teleport"
                | "remote-control"
        ) {
            return Err(format!(
                "claude: native argument {name} conflicts with Agent Harness session routing or output framing"
            ));
        }
        if has_tool_filter
            && matches!(
                rest,
                "tools"
                    | "allowedTools"
                    | "allowed-tools"
                    | "disallowedTools"
                    | "disallowed-tools"
                    | "strict-mcp-config"
                    | "mcp-config"
                    | "restricted"
                    | "bare"
            )
        {
            return Err(format!(
                "claude: native argument {name} conflicts with the selected role's profile tool filter"
            ));
        }
    }
    Ok(())
}

/// Selectors whose native meaning would replace the conversation the AGY
/// session owns.
const AGY_IDENTITY_SELECTORS: [&str; 5] = ["conversation", "resume", "r", "continue", "c"];

/// Selectors that would replace the print-mode route the AGY adapter owns.
const AGY_ROUTE_SELECTORS: [&str; 13] = [
    "p",
    "print",
    "prompt",
    "prompt-interactive",
    "i",
    "output-format",
    "input-format",
    "new-project",
    "project",
    "remote-agent",
    "remote-control",
    "json-schema",
    "model",
];

/// Validates native arguments for Antigravity (`agy`).
pub fn validate_agy_args(args: &[String], has_tool_filter: bool) -> Result<(), String> {
    for arg in args {
        if arg == "--" {
            return Err(
                "agy: native argument -- conflicts with Agent Harness print-mode routing"
                    .to_owned(),
            );
        }
        let name = arg.split_once('=').map_or(arg.as_str(), |(n, _)| n);
        let Some(rest) = name.strip_prefix('-') else {
            continue;
        };
        let rest = rest.strip_prefix('-').unwrap_or(rest);
        if AGY_IDENTITY_SELECTORS.contains(&rest) {
            return Err(format!(
                "agy: native argument {name} overrides the retained conversation identity; use agent --resume"
            ));
        }
        if AGY_ROUTE_SELECTORS.contains(&rest) {
            return Err(format!(
                "agy: native argument {name} conflicts with Agent Harness session routing"
            ));
        }
        if has_tool_filter && matches!(rest, "agent" | "settings") {
            return Err(format!(
                "agy: native argument {name} conflicts with the selected role's profile tool filter"
            ));
        }
    }
    Ok(())
}

fn effective_tools_for_route(
    input: &RouteInput<'_>,
    workdir: &Path,
) -> Result<Option<Vec<String>>, SelectionError> {
    if input.transport == "pi" {
        #[cfg(unix)]
        {
            let names =
                crate::pi::preview_tools(workdir, input.policy).map_err(SelectionError::new)?;
            return Ok(Some(names));
        }
        #[cfg(not(unix))]
        {
            let _ = workdir;
            return Ok(None);
        }
    }
    Ok(None)
}

fn route_limits(input: &RouteInput<'_>) -> Vec<String> {
    let mut limits = Vec::new();
    match (input.transport, input.policy.access) {
        ("codex-exec", Access::Full) => {
            limits.push("writes may extend beyond --workdir with current account authority".into());
        }
        ("codex-exec", Access::Workspace) => {
            limits.push(
                "writes confined to --workdir and native scratch space; Git staging/commit and network may be restricted by the native sandbox"
                    .into(),
            );
        }
        ("codex-exec", Access::ReadOnly) => {
            limits.push(
                "local command/file tools run in Codex's read-only sandbox; configured MCP or external tools keep their own authority"
                    .into(),
            );
        }
        ("codex-app-server", Access::Full) => {
            limits.push(
                "writes may extend beyond --workdir with current account authority; interactive escalations are declined"
                    .into(),
            );
        }
        ("codex-app-server", Access::Workspace) => {
            limits.push(
                "writes confined to --workdir and native scratch space; network is disabled and Git staging/commit may be restricted by the native sandbox"
                    .into(),
            );
        }
        ("codex-app-server", Access::ReadOnly) => {
            limits.push(
                "local command/file tools run in Codex's read-only sandbox and interactive escalations are declined; configured MCP or external tools keep their own authority"
                    .into(),
            );
        }
        ("claude", Access::Full) => {
            limits.push("writes may extend beyond --workdir with current account authority".into());
        }
        ("claude", Access::ReadOnly) => {
            limits.push(
                "mutating built-in tools and hooks are disabled; configured MCP or third-party tools keep their own authority under bypassPermissions unless filtered with tools"
                    .into(),
            );
        }
        ("agy", Access::Full) => {
            limits.push(
                "writes may extend beyond --workdir with current account authority; headless fork is unavailable"
                    .into(),
            );
        }
        ("agy", Access::ReadOnly) => {
            limits.push(
                "built-in writes, edits, and commands are denied while read_file, read_url, and mcp(*) remain allowed; configured MCP tools keep their own authority; headless fork is unavailable"
                    .into(),
            );
        }
        ("pi", Access::Full) => {
            limits.push(
                "writes and bash commands run with current account authority beyond --workdir"
                    .into(),
            );
        }
        ("pi", Access::ReadOnly) => {
            limits.push(
                "user files remain read-only through embedded inspection tools; no built-in web search tool"
                    .into(),
            );
        }
        _ => {}
    }
    if input.transport == "claude" && matches!(input.policy.tools, ToolFilter::Allow(_)) {
        limits.push("allowlist selects built-in tools only and excludes MCP tools".into());
    }
    if input.transport == "pi" && !input.effort.is_empty() {
        limits.push(
            "effort is validated against Diffusion model capabilities before dispatch".into(),
        );
    }
    limits
}
