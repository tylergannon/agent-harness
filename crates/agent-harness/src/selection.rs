//! Fresh model selection: provider, transport, model, effort, mode, and Pi
//! router, with the provenance of each choice.

use std::fmt;
use std::path::{Path, PathBuf};

use crate::catalog;
use crate::config::{ToolFilter, UserConfig, valid_provider, validate_name};
use crate::gotext::{push_json_string, quote};
use crate::router::Router;

/// Filesystem access for a session's native tools.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Access {
    /// Ordinary coding with the account's authority.
    Full,
    /// Writes confined to the workdir and native scratch space.
    Workspace,
    /// No edits to user files.
    ReadOnly,
}

impl Access {
    /// Parses `full`, `workspace` or `read-only`.
    pub fn parse(name: &str) -> Option<Self> {
        match name {
            "full" => Some(Self::Full),
            "workspace" => Some(Self::Workspace),
            "read-only" => Some(Self::ReadOnly),
            _ => None,
        }
    }

    /// The setting's name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Full => "full",
            Self::Workspace => "workspace",
            Self::ReadOnly => "read-only",
        }
    }
}

/// The options that shape a fresh selection. Empty strings are unset.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Request {
    /// `--provider`
    pub provider: String,
    /// `--model`
    pub model: String,
    /// `--role`
    pub role: String,
    /// `--router`, a profile name or a one-off base URL.
    pub router: String,
    /// `--api-key-env`
    pub api_key_env: String,
    /// `--effort`, which counts as given even when empty.
    pub effort: Option<String>,
    /// `--access`
    pub access: Option<String>,
    /// `--harness-args`, unsplit.
    pub harness_args: Option<String>,
}

/// A resolved fresh selection and where each choice came from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Selection {
    /// The provider route.
    pub provider: String,
    /// The native transport.
    pub transport: String,
    /// The provider-native model ID.
    pub model: String,
    /// The native reasoning effort, empty for the provider default.
    pub effort: String,
    /// The setting that chose the model.
    pub source: String,
    /// The setting that chose the effort, empty when none did.
    pub effort_source: String,
    /// The requested role, if any.
    pub role: String,
    /// The detected caller.
    pub caller: String,
    /// Filesystem access.
    pub access: Access,
    /// The setting that chose the access.
    pub access_source: String,
    /// The role's tool filter.
    pub tools: ToolFilter,
    /// The Pi router, for Pi selections.
    pub router: Option<Router>,
    /// Native arguments for full-access Codex exec, Claude or Antigravity.
    pub harness_args: Vec<String>,
}

/// A selection the harness rejects. The text matches Go.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelectionError(String);

impl fmt::Display for SelectionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for SelectionError {}

fn err<T>(message: impl Into<String>) -> Result<T, SelectionError> {
    Err(SelectionError(message.into()))
}

/// Identifies the agent that invoked the harness from its environment.
///
/// A recognized `AGENT_CALLER` wins. Otherwise Claude Code and Codex
/// markers are detected; both together yield `conflicting-markers`, and
/// neither yields `shell`. Unset and empty variables are equivalent.
pub fn detect_caller(getenv: impl Fn(&str) -> Option<String>) -> &'static str {
    let set = |name: &str| getenv(name).is_some_and(|v| !v.is_empty());
    if let Some(caller) = getenv("AGENT_CALLER") {
        for known in ["claude", "codex", "agy", "pi", "shell"] {
            if caller == known {
                return known;
            }
        }
    }
    let claude = set("CLAUDECODE") || set("CLAUDE_CODE_SESSION_ID");
    let codex = set("CODEX_THREAD_ID");
    match (claude, codex) {
        (true, true) => "conflicting-markers",
        (true, false) => "claude",
        (false, true) => "codex",
        (false, false) => "shell",
    }
}

fn provider_choice_error(provider: &str) -> SelectionError {
    SelectionError(format!(
        "choose --provider codex, codex-app-server, claude, pi or agy (got {})",
        quote(provider)
    ))
}

/// Resolves a fresh selection.
///
/// `config_path` names the configuration file in errors about its
/// settings; the configuration itself is `cfg`.
pub fn resolve(
    req: &Request,
    cfg: &UserConfig,
    caller: &str,
    config_path: &Path,
) -> Result<Selection, SelectionError> {
    Resolver { cfg, config_path }.resolve(req, caller)
}

struct Resolver<'a> {
    cfg: &'a UserConfig,
    config_path: &'a Path,
}

impl Resolver<'_> {
    fn setting_error(&self, field: &str, key: &str) -> SelectionError {
        SelectionError(format!(
            "{}: missing {field}[{}]; run agent --create-config if the file is missing, or set the entry",
            self.config_path.display(),
            quote(key)
        ))
    }

    /// Attributes an error to the setting that supplied the value, unless
    /// a flag did.
    fn attributed(&self, field: &str, error: impl fmt::Display) -> SelectionError {
        if field.is_empty() || field.starts_with("--") {
            SelectionError(error.to_string())
        } else {
            SelectionError(format!("{}: {field}: {error}", self.config_path.display()))
        }
    }

    fn resolve(&self, req: &Request, caller: &str) -> Result<Selection, SelectionError> {
        let cfg = self.cfg;
        let mut provider = req.provider.as_str();
        if !provider.is_empty() && !valid_provider(provider) {
            return Err(provider_choice_error(provider));
        }
        if !req.router.is_empty() {
            if !provider.is_empty() && provider != "pi" {
                return err(format!(
                    "--router selects pi, conflicting with --provider {provider}"
                ));
            }
            provider = "pi";
        }
        let role = if req.role.is_empty() {
            None
        } else {
            Some(
                cfg.roles
                    .get(&req.role)
                    .ok_or_else(|| self.setting_error("roles", &req.role))?,
            )
        };
        let role_model = role.map_or("", |r| r.model.as_str());
        let (name, source) = if !req.model.is_empty() {
            (req.model.clone(), "--model".to_owned())
        } else if !role_model.is_empty() {
            (
                role_model.to_owned(),
                format!("roles[{}].model", quote(&req.role)),
            )
        } else if !provider.is_empty() {
            let name = cfg.providers.get(provider).cloned().unwrap_or_default();
            if name.is_empty() {
                return Err(self.setting_error("providers", provider));
            }
            (name, format!("providers[{}]", quote(provider)))
        } else if let Some(name) = cfg.callers.get(caller).filter(|n| !n.is_empty()) {
            (name.clone(), format!("callers[{}]", quote(caller)))
        } else if !cfg.default.is_empty() {
            (cfg.default.clone(), "default".to_owned())
        } else {
            return err(
                "no configured default model; run agent --create-config and set default, or pass --model",
            );
        };

        let mut router = if provider == "pi" {
            Some(self.select_router(req)?)
        } else {
            None
        };
        let mut model = catalog::Model {
            provider: provider.to_owned(),
            id: name.clone(),
            ..catalog::Model::default()
        };
        if router.as_ref().is_some_and(|r| !r.is_diffusion()) {
            validate_name(&source, &name).map_err(|e| self.attributed(&source, e))?;
        } else {
            model = catalog::resolve(&name, provider, &cfg.aliases)
                .map_err(|e| self.attributed(&source, e))?;
        }
        if router.is_none() && model.provider == "pi" {
            let selected = self.select_router(req)?;
            // A configured custom router takes exact IDs, even when a
            // shorthand supplied the route.
            if !selected.is_diffusion() {
                model.id.clone_from(&name);
            }
            router = Some(selected);
        }
        if router.is_none() && !req.api_key_env.is_empty() {
            return err("--api-key-env requires a Pi router");
        }
        let (effort, effort_source) = match (&req.effort, role) {
            (Some(effort), _) => (effort.clone(), "--effort".to_owned()),
            (None, Some(role)) if !role.effort.is_empty() => (
                role.effort.clone(),
                format!("roles[{}].effort", quote(&req.role)),
            ),
            _ => (String::new(), String::new()),
        };
        let role_access = role.map_or("", |r| r.access.as_str());
        let (access, access_source) = if let Some(access) = &req.access {
            (access.as_str(), "--access".to_owned())
        } else if !role_access.is_empty() {
            (role_access, format!("roles[{}].access", quote(&req.role)))
        } else if !cfg.access.is_empty() {
            (cfg.access.as_str(), "access".to_owned())
        } else {
            ("full", "built-in".to_owned())
        };
        let access = Access::parse(access).ok_or_else(|| {
            self.attributed(
                &access_source,
                format!(
                    "invalid --access {} (choose full, workspace or read-only)",
                    quote(access)
                ),
            )
        })?;
        let mut selection = Selection {
            provider: model.provider,
            transport: String::new(),
            model: model.id,
            effort,
            source,
            effort_source,
            role: req.role.clone(),
            caller: caller.to_owned(),
            access,
            access_source,
            tools: role.map(|r| r.tools.clone()).unwrap_or_default(),
            router,
            harness_args: Vec::new(),
        };
        configure_fresh(&mut selection, req)?;
        validate_effort(&selection).map_err(|e| self.attributed(&selection.effort_source, e))?;
        Ok(selection)
    }

    fn select_router(&self, req: &Request) -> Result<Router, SelectionError> {
        let name = [req.router.as_str(), self.cfg.router.as_str()]
            .into_iter()
            .find(|n| !n.is_empty())
            .unwrap_or("diffusion");
        let mut selected = if name.contains("://") {
            if req.api_key_env.is_empty() {
                return err("--router URL requires --api-key-env");
            }
            Router {
                base_url: name.to_owned(),
                ..Router::default()
            }
        } else if let Some(configured) = self.cfg.routers.get(name) {
            configured.clone()
        } else if name == "diffusion" {
            Router::diffusion()
        } else {
            return Err(self.setting_error("routers", name));
        };
        if !req.api_key_env.is_empty() {
            selected.api_key_env.clone_from(&req.api_key_env);
        }
        selected.base_url = selected.base_url.trim_end_matches('/').to_owned();
        selected
            .validate()
            .map_err(|e| SelectionError(format!("router selection: {e}")))?;
        Ok(selected)
    }
}

fn configure_fresh(s: &mut Selection, req: &Request) -> Result<(), SelectionError> {
    s.transport = match s.provider.as_str() {
        "codex" => "codex-exec".to_owned(),
        "codex-app-server" | "claude" | "pi" | "agy" => s.provider.clone(),
        other => return Err(provider_choice_error(other)),
    };
    if let Some(raw) = &req.harness_args {
        if !matches!(s.transport.as_str(), "codex-exec" | "claude" | "agy") {
            return err(format!(
                "--harness-args is not supported for {}; use codex, claude or agy",
                s.transport
            ));
        }
        if s.access != Access::Full {
            return err(format!(
                "--harness-args requires full access ({} selected {})",
                s.access_source,
                s.access.as_str()
            ));
        }
        s.harness_args =
            split_harness_args(raw).map_err(|e| SelectionError(format!("--harness-args: {e}")))?;
    }
    s.check_support()
}

const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

fn validate_effort(s: &Selection) -> Result<(), String> {
    let effort = s.effort.as_str();
    if effort.is_empty() {
        return Ok(());
    }
    match s.provider.as_str() {
        "pi" => Err("Pi does not support --effort".to_owned()),
        "codex" | "codex-app-server" => {
            if effort == "none" || effort == "minimal" || EFFORTS.contains(&effort) {
                Ok(())
            } else {
                Err(format!("unsupported Codex effort {}", quote(effort)))
            }
        }
        "claude" if !EFFORTS.contains(&effort) => {
            Err(format!("unsupported Claude effort {}", quote(effort)))
        }
        "agy" => {
            if !EFFORTS.contains(&effort) {
                return Err(format!("unsupported Antigravity effort {}", quote(effort)));
            }
            // Fully qualified Antigravity IDs select their own effort.
            if let Some((_, suffix)) = s.model.rsplit_once('-')
                && EFFORTS.contains(&suffix)
                && suffix != effort
            {
                return Err(format!(
                    "--effort {effort} conflicts with model {}",
                    s.model
                ));
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

impl Selection {
    /// Rejects access or a tool filter the selected route cannot honor,
    /// naming the route and the setting.
    pub fn check_support(&self) -> Result<(), SelectionError> {
        let route = self.transport.as_str();
        let source = &self.access_source;
        if self.access == Access::Workspace && matches!(route, "pi" | "agy" | "claude") {
            return err(format!(
                "{route} cannot honor access \"workspace\" from {source}: it has no native setting that confines writes to the workdir; choose full or read-only"
            ));
        }
        if self.access == Access::ReadOnly && route == "agy" {
            return err(format!(
                "agy cannot honor access \"read-only\" from {source}: its native modes do not enforce read-only; choose full"
            ));
        }
        let Some((kind, names)) = self.tools.list() else {
            return Ok(());
        };
        let setting = format!("roles[{}].tools.{kind}", quote(&self.role));
        match route {
            "pi" => Ok(()),
            "claude" => check_claude_tools(&setting, kind, names).map_err(SelectionError),
            _ => err(format!(
                "{route} cannot honor {setting}: it has no native tool selector"
            )),
        }
    }

    /// Checks what the native adapter would reject when constructed, such
    /// as native arguments that override settings the session owns. No
    /// session or process is created.
    pub fn check_native(&self) -> Result<(), SelectionError> {
        validate_effort(self).map_err(SelectionError)?;
        self.check_support()?;
        check_harness_args(&self.transport, &self.harness_args, !self.tools.is_empty())
            .map_err(SelectionError)
    }

    /// The `--explain` document: one JSON object and a newline, encoded as
    /// Go's `encoding/json` encoder writes it, including its HTML escaping
    /// and field order.
    pub fn explanation_json(&self) -> String {
        let mut out = String::from("{");
        member(&mut out, "provider", &self.provider);
        member(&mut out, "transport", &self.transport);
        member(&mut out, "model", &self.model);
        member(&mut out, "effort", &self.effort);
        member(&mut out, "source", &self.source);
        for (name, value) in [
            ("effortSource", &self.effort_source),
            ("role", &self.role),
            ("caller", &self.caller),
        ] {
            if !value.is_empty() {
                member(&mut out, name, value);
            }
        }
        member(&mut out, "access", self.access.as_str());
        member(&mut out, "accessSource", &self.access_source);
        if let Some((kind, names)) = self.tools.list() {
            out.push_str(",\"tools\":{");
            push_json_string(&mut out, kind);
            out.push_str(":[");
            for (i, name) in names.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                push_json_string(&mut out, name);
            }
            out.push_str("]}");
        }
        if let Some(r) = &self.router {
            out.push_str(",\"router\":{");
            member(&mut out, "baseURL", &r.base_url);
            member(&mut out, "apiKeyEnv", &r.api_key_env);
            for (name, value) in [
                ("contextWindow", r.context_window),
                ("maxTokens", r.max_tokens),
            ] {
                if value != 0 {
                    out.push(',');
                    push_json_string(&mut out, name);
                    out.push(':');
                    out.push_str(&value.to_string());
                }
            }
            out.push('}');
        }
        out.push_str("}\n");
        out
    }
}

/// Appends a string member to an open JSON object.
fn member(out: &mut String, name: &str, value: &str) {
    if !out.ends_with('{') {
        out.push(',');
    }
    push_json_string(out, name);
    out.push(':');
    push_json_string(out, value);
}

/// Splits `--harness-args` with shell quoting, without expanding variables,
/// globs, or substitutions and without interpreting shell operators.
pub fn split_harness_args(input: &str) -> Result<Vec<String>, HarnessArgsError> {
    let runes: Vec<char> = input.chars().collect();
    let mut args = Vec::new();
    let mut word = String::new();
    let mut quote: Option<char> = None;
    let mut started = false;
    let mut i = 0;
    while i < runes.len() {
        let mut r = runes[i];
        if r == '\0' {
            return Err(HarnessArgsError::Nul);
        } else if quote == Some(r) {
            quote = None;
        } else if quote != Some('\'') && r == '\\' {
            let Some(&next) = runes.get(i + 1) else {
                return Err(HarnessArgsError::TrailingEscape);
            };
            if next == '\n' {
                i += 2;
                continue;
            }
            started = true;
            if quote.is_none() || "\"\\$`".contains(next) {
                i += 1;
                r = next;
                if r == '\0' {
                    return Err(HarnessArgsError::Nul);
                }
            }
            word.push(r);
        } else if quote.is_some() {
            word.push(r);
        } else if r == '\'' || r == '"' {
            quote = Some(r);
            started = true;
        } else if r == ' ' || r == '\t' || r == '\n' {
            if started {
                args.push(std::mem::take(&mut word));
                started = false;
            }
        } else {
            started = true;
            word.push(r);
        }
        i += 1;
    }
    if quote.is_some() {
        return Err(HarnessArgsError::UnclosedQuote);
    }
    if started {
        args.push(word);
    }
    if args.is_empty() {
        return Err(HarnessArgsError::Empty);
    }
    Ok(args)
}

/// Why `--harness-args` could not be split.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HarnessArgsError {
    /// The text contains NUL.
    Nul,
    /// The text ends with an unpaired backslash.
    TrailingEscape,
    /// A quote is never closed.
    UnclosedQuote,
    /// The text holds no arguments.
    Empty,
}

impl fmt::Display for HarnessArgsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Nul => "NUL is not valid in an argument",
            Self::TrailingEscape => "trailing escape",
            Self::UnclosedQuote => "unclosed quote",
            Self::Empty => "expected at least one argument",
        })
    }
}

impl std::error::Error for HarnessArgsError {}

/// Rejects Claude tool names its native lists would not treat as exact
/// names: rule or list syntax, `default` in an allow list, which `--tools`
/// reads as every built-in tool, and MCP tools in an allow list, which
/// `--strict-mcp-config` would drop rather than keep.
pub fn check_claude_tools(setting: &str, kind: &str, names: &[String]) -> Result<(), String> {
    for name in names {
        let literal = name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'));
        if !literal {
            return Err(format!(
                "claude cannot honor {setting}: {} is not an exact tool name",
                quote(name)
            ));
        }
        if kind == "allow" && name == "default" {
            return Err(format!(
                "claude cannot honor {setting}: --tools reads \"default\" as every built-in tool, not one tool"
            ));
        }
        if kind == "allow" && name.starts_with("mcp__") {
            return Err(format!(
                "claude cannot honor {setting}: it cannot keep MCP tool {} while selecting built-in tools",
                quote(name)
            ));
        }
    }
    Ok(())
}

/// Native options each route owns for the session, by transport. An
/// argument naming one, as `--name`, `--name=value` or `-c key=...` for
/// Codex configuration keys, is rejected.
const OWNED_OPTIONS: [(&str, &[&str]); 3] = [
    (
        "codex-exec",
        &[
            "-s",
            "--sandbox",
            "-C",
            "--cd",
            "-m",
            "--model",
            "--json",
            "--output-schema",
            "--full-auto",
            "--dangerously-bypass-approvals-and-sandbox",
            "-a",
            "--ask-for-approval",
        ],
    ),
    (
        "claude",
        &[
            "-p",
            "--print",
            "--output-format",
            "--input-format",
            "--model",
            "--effort",
            "--permission-mode",
            "--dangerously-skip-permissions",
            "--allow-dangerously-skip-permissions",
            "--settings",
            "--setting-sources",
            "--json-schema",
            "-r",
            "--resume",
            "-c",
            "--continue",
            "--session-id",
            "--fork-session",
            "--restricted",
        ],
    ),
    (
        "agy",
        &[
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
            "effort",
            "mode",
            "sandbox",
            "settings",
            "print-timeout",
        ],
    ),
];

/// Native options that select tools, rejected when a role filter is set.
const TOOL_OPTIONS: [(&str, &[&str]); 1] = [(
    "claude",
    &[
        "--tools",
        "--allowedTools",
        "--allowed-tools",
        "--disallowedTools",
        "--disallowed-tools",
        "--strict-mcp-config",
        "--mcp-config",
    ],
)];

/// Codex configuration keys the session owns.
const CODEX_OWNED_KEYS: [&str; 4] = [
    "sandbox_mode",
    "approval_policy",
    "model",
    "model_reasoning_effort",
];

/// Rejects native arguments that would redirect session routing or
/// override a setting the session owns, including a selected tool filter.
pub fn check_harness_args(transport: &str, args: &[String], filtered: bool) -> Result<(), String> {
    let listed = |table: &[(&str, &[&str])], name: &str| {
        table
            .iter()
            .any(|(route, names)| *route == transport && names.contains(&name))
    };
    let mut config_value = false;
    for arg in args {
        if transport == "codex-exec" {
            let value = if config_value {
                Some(arg.as_str())
            } else if let Some(value) = arg.strip_prefix("--config=") {
                Some(value)
            } else {
                // An attached short value: -ckey=value or -c=key=value.
                arg.strip_prefix("-c")
                    .filter(|v| !v.is_empty() && !arg.starts_with("--"))
                    .map(|v| v.strip_prefix('=').unwrap_or(v))
            };
            if let Some(value) = value {
                config_value = false;
                let key = value.split_once('=').map_or(value, |(k, _)| k).trim();
                if CODEX_OWNED_KEYS.contains(&key) {
                    return Err(format!(
                        "Codex exec argument -c {key} overrides a setting the session owns"
                    ));
                }
                continue;
            }
            if matches!(arg.as_str(), "--" | "resume" | "fork" | "review") {
                return Err(format!(
                    "Codex exec argument {} conflicts with Agent Harness session routing; use --flag=value when passing it as an option value",
                    quote(arg)
                ));
            }
            config_value = matches!(arg.as_str(), "-c" | "--config");
        }
        if arg == "--" {
            return Err(format!(
                "{transport}: native argument -- would turn the options the session owns into operands"
            ));
        }
        let name = arg.split_once('=').map_or(arg.as_str(), |(n, _)| n);
        let key = match (transport, name.strip_prefix('-')) {
            // Antigravity parses Go flags: one or two dashes name the same flag.
            ("agy", Some(rest)) => rest.strip_prefix('-').unwrap_or(rest),
            ("agy", None) => continue,
            // A short option may carry its value attached, as -mVALUE.
            (_, Some(rest)) if !rest.starts_with('-') && rest.len() > 1 => {
                name.get(..2).unwrap_or(name)
            }
            _ => name,
        };
        if transport == "agy" && matches!(key, "conversation" | "resume" | "r" | "continue" | "c") {
            return Err(format!(
                "agy: native argument {name} overrides the retained conversation identity; use agent --resume"
            ));
        }
        if listed(&OWNED_OPTIONS, key) {
            return Err(format!(
                "{transport}: native argument {name} overrides a setting the session owns"
            ));
        }
        if filtered && listed(&TOOL_OPTIONS, key) {
            return Err(format!(
                "{transport}: native argument {name} overrides the role's tool filter"
            ));
        }
    }
    Ok(())
}

/// The pattern for session IDs: `session_` and 32 lower-case hex digits.
pub fn valid_session_id(id: &str) -> bool {
    id.strip_prefix("session_").is_some_and(|hex| {
        hex.len() == 32 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
    })
}

/// Why a workspace directory was rejected.
#[derive(Debug)]
pub enum WorkspaceError {
    /// The current directory, the path, or a link in it could not be read.
    Io {
        /// The failing operation (`getwd`, `stat`, or `lstat`).
        op: &'static str,
        /// The absolute path.
        path: PathBuf,
        /// The underlying error.
        source: std::io::Error,
    },
    /// The path exists but is not a directory.
    NotDirectory(PathBuf),
}

impl fmt::Display for WorkspaceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io { op, path, source } => {
                f.write_str(&crate::gotext::path_error(op, path, source))
            }
            Self::NotDirectory(path) => {
                write!(f, "workspace {} is not a directory", path.display())
            }
        }
    }
}

impl std::error::Error for WorkspaceError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io { source, .. } => Some(source),
            Self::NotDirectory(_) => None,
        }
    }
}

/// Resolves a session working directory to its absolute, symlink-free form.
pub fn workspace(path: &Path) -> Result<PathBuf, WorkspaceError> {
    let absolute = if path.is_absolute() {
        crate::gotext::clean_path(path)
    } else {
        let cwd = std::env::current_dir().map_err(|source| WorkspaceError::Io {
            op: "getwd",
            path: PathBuf::from("."),
            source,
        })?;
        crate::gotext::clean_path(&cwd.join(path))
    };
    let info = std::fs::metadata(&absolute).map_err(|source| WorkspaceError::Io {
        op: "stat",
        path: absolute.clone(),
        source,
    })?;
    if !info.is_dir() {
        return Err(WorkspaceError::NotDirectory(absolute));
    }
    std::fs::canonicalize(&absolute).map_err(|source| WorkspaceError::Io {
        op: "lstat",
        path: absolute,
        source,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn path() -> &'static Path {
        Path::new("/h/.agent/config.json")
    }

    fn select(req: &Request) -> Result<Selection, String> {
        let cfg = UserConfig::starter();
        resolve(req, &cfg, "shell", path())
            .and_then(|s| s.check_native().map(|()| s))
            .map_err(|e| e.to_string())
    }

    #[test]
    fn detects_callers() {
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |k: &str| {
                pairs
                    .iter()
                    .find(|(n, _)| *n == k)
                    .map(|(_, v)| (*v).to_owned())
            }
        };
        assert_eq!(
            detect_caller(env(&[("AGENT_CALLER", "pi"), ("CLAUDECODE", "1")])),
            "pi"
        );
        assert_eq!(
            detect_caller(env(&[("AGENT_CALLER", "x"), ("CLAUDECODE", "1")])),
            "claude"
        );
        assert_eq!(
            detect_caller(env(&[
                ("CLAUDE_CODE_SESSION_ID", "a"),
                ("CODEX_THREAD_ID", "b")
            ])),
            "conflicting-markers"
        );
        assert_eq!(detect_caller(env(&[("CODEX_THREAD_ID", "")])), "shell");
    }

    #[test]
    fn default_selection_explains_like_go() {
        let s = select(&Request::default()).expect("default");
        assert_eq!(s.provider, "codex");
        assert_eq!(s.transport, "codex-exec");
        assert_eq!(s.source, "default");
        assert_eq!(
            (s.access, s.access_source.as_str()),
            (Access::Full, "built-in")
        );
        assert!(
            s.explanation_json()
                .starts_with(r#"{"provider":"codex","transport":"codex-exec","model":""#)
        );
        assert!(s.explanation_json().ends_with(
            "\"caller\":\"shell\",\"access\":\"full\",\"accessSource\":\"built-in\"}\n"
        ));
    }

    #[test]
    fn pi_router_selection() {
        let s = select(&Request {
            provider: "pi".into(),
            ..Request::default()
        })
        .expect("pi");
        assert_eq!(s.router, Some(Router::diffusion()));
        assert!(s.explanation_json().ends_with(
            r#""router":{"baseURL":"https://router.diffusion.io/v1","apiKeyEnv":"DIFFUSION_API_KEY"}}
"#
        ));
        assert_eq!(
            select(&Request {
                router: "http://LOCALHOST:8080/".into(),
                api_key_env: "K".into(),
                model: "m".into(),
                ..Request::default()
            })
            .expect_err("host spelling"),
            "router selection: baseURL requires HTTPS or loopback HTTP"
        );
        let local = select(&Request {
            router: "http://127.0.0.1:8080/v1/".into(),
            api_key_env: "K".into(),
            model: "any model-id".replace(' ', "-"),
            ..Request::default()
        })
        .expect("loopback");
        assert_eq!(
            local.router.expect("router").base_url,
            "http://127.0.0.1:8080/v1"
        );
        assert_eq!(local.model, "any-model-id");
    }

    #[test]
    fn selection_errors_match_go() {
        let e = |req: Request| select(&req).expect_err("rejected");
        assert_eq!(
            e(Request {
                role: "x".into(),
                ..Request::default()
            }),
            r#"/h/.agent/config.json: missing roles["x"]; run agent --create-config if the file is missing, or set the entry"#
        );
        assert_eq!(
            e(Request {
                provider: "codex".into(),
                router: "diffusion".into(),
                ..Request::default()
            }),
            "--router selects pi, conflicting with --provider codex"
        );
        assert_eq!(
            e(Request {
                model: "sonnet".into(),
                api_key_env: "K".into(),
                ..Request::default()
            }),
            "--api-key-env requires a Pi router"
        );
        assert_eq!(
            e(Request {
                model: "sonnet".into(),
                effort: Some("none".into()),
                ..Request::default()
            }),
            r#"unsupported Claude effort "none""#
        );
        assert_eq!(
            e(Request {
                model: "sol".into(),
                harness_args: Some("exec resume".into()),
                ..Request::default()
            }),
            r#"Codex exec argument "resume" conflicts with Agent Harness session routing; use --flag=value when passing it as an option value"#
        );
        assert_eq!(
            e(Request {
                model: "sol".into(),
                access: Some("plan".into()),
                ..Request::default()
            }),
            r#"invalid --access "plan" (choose full, workspace or read-only)"#
        );
        assert_eq!(
            e(Request {
                provider: "pi".into(),
                access: Some("workspace".into()),
                ..Request::default()
            }),
            r#"pi cannot honor access "workspace" from --access: it has no native setting that confines writes to the workdir; choose full or read-only"#
        );
        assert_eq!(
            e(Request {
                model: "sol".into(),
                access: Some("read-only".into()),
                harness_args: Some("--search".into()),
                ..Request::default()
            }),
            "--harness-args requires full access (--access selected read-only)"
        );
        assert_eq!(
            e(Request {
                provider: "codex-app-server".into(),
                harness_args: Some("--search".into()),
                ..Request::default()
            }),
            "--harness-args is not supported for codex-app-server; use codex, claude or agy"
        );
        assert_eq!(
            e(Request {
                model: "sol".into(),
                harness_args: Some("--sandbox read-only".into()),
                ..Request::default()
            }),
            "codex-exec: native argument --sandbox overrides a setting the session owns"
        );
        assert_eq!(
            e(Request {
                model: "sol".into(),
                harness_args: Some("-c sandbox_mode=read-only".into()),
                ..Request::default()
            }),
            "Codex exec argument -c sandbox_mode overrides a setting the session owns"
        );
        assert_eq!(
            e(Request {
                model: "sonnet".into(),
                harness_args: Some("--permission-mode=plan".into()),
                ..Request::default()
            }),
            "claude: native argument --permission-mode overrides a setting the session owns"
        );
        assert_eq!(
            e(Request {
                provider: "agy".into(),
                harness_args: Some("-conversation=x".into()),
                ..Request::default()
            }),
            "agy: native argument -conversation overrides the retained conversation identity; use agent --resume"
        );
    }

    fn roles() -> UserConfig {
        UserConfig::parse(
            br#"{"default":"sol","access":"workspace","providers":{"pi":"deepseek-flash","codex":"gpt-5.5","agy":"gemini-3-pro"},"roles":{
                "reviewer":{"access":"read-only"},
                "reader":{"model":"sonnet","access":"full","tools":{"allow":["Read","Grep"]}},
                "quiet":{"tools":{"deny":["bash"]}},
                "lister":{"access":"read-only","tools":{"allow":["Read"]}}}}"#,
        )
        .expect("config")
    }

    fn pick(cfg: &UserConfig, req: Request) -> Result<Selection, String> {
        resolve(&req, cfg, "shell", path()).map_err(|e| e.to_string())
    }

    #[test]
    fn access_precedence_is_flag_role_config_builtin() {
        let cfg = roles();
        let access = |access: Option<&str>, role: &str| {
            let s = pick(
                &cfg,
                Request {
                    access: access.map(Into::into),
                    role: role.into(),
                    ..Request::default()
                },
            )
            .expect("selects");
            (s.access.as_str(), s.access_source)
        };
        assert_eq!(
            access(Some("full"), "reviewer"),
            ("full", "--access".into())
        );
        assert_eq!(
            access(None, "reviewer"),
            ("read-only", r#"roles["reviewer"].access"#.into())
        );
        assert_eq!(access(None, ""), ("workspace", "access".into()));
        let s = pick(
            &UserConfig::default(),
            Request {
                model: "sol".into(),
                ..Request::default()
            },
        )
        .expect("built-in");
        assert_eq!(
            (s.access, s.access_source.as_str()),
            (Access::Full, "built-in")
        );
        // A role without a model inherits the next model setting.
        let s = pick(
            &cfg,
            Request {
                role: "reviewer".into(),
                ..Request::default()
            },
        )
        .expect("inherits");
        assert_eq!(s.source, "default");
    }

    #[test]
    fn role_tool_filters_follow_native_selectors() {
        let cfg = roles();
        let s = pick(
            &cfg,
            Request {
                role: "reader".into(),
                ..Request::default()
            },
        )
        .expect("claude allow");
        assert_eq!(s.provider, "claude");
        assert!(s.explanation_json().ends_with(
            r#""access":"full","accessSource":"roles[\"reader\"].access","tools":{"allow":["Read","Grep"]}}
"#
        ));
        let quiet = |provider: &str| {
            pick(
                &cfg,
                Request {
                    role: "quiet".into(),
                    provider: provider.into(),
                    access: Some("full".into()),
                    ..Request::default()
                },
            )
            .map(|s| s.tools.apply(&["read", "bash", "edit", "write"]))
        };
        assert_eq!(quiet("pi").expect("pi deny"), ["read", "edit", "write"]);
        assert_eq!(
            quiet("codex").expect_err("codex"),
            r#"codex-exec cannot honor roles["quiet"].tools.deny: it has no native tool selector"#
        );
        assert_eq!(
            quiet("agy").expect_err("agy"),
            r#"agy cannot honor roles["quiet"].tools.deny: it has no native tool selector"#
        );
        assert_eq!(
            pick(
                &cfg,
                Request {
                    role: "lister".into(),
                    provider: "pi".into(),
                    ..Request::default()
                },
            )
            .map(|s| s.tools.apply(&["read", "grep"])),
            Ok(vec![])
        );
        let claude = |kind: &str, name: &str| {
            check_claude_tools(kind, kind, &[name.to_string()]).map_err(|e| e.replace(kind, "S"))
        };
        assert_eq!(claude("allow", "Read"), Ok(()));
        assert_eq!(
            claude("allow", "default"),
            Err(r#"claude cannot honor S: --tools reads "default" as every built-in tool, not one tool"#.into())
        );
        assert_eq!(claude("deny", "mcp__docs__search"), Ok(()));
        assert_eq!(
            claude("deny", "Bash(git:*)"),
            Err(r#"claude cannot honor S: "Bash(git:*)" is not an exact tool name"#.into())
        );
        assert_eq!(
            claude("allow", "mcp__docs__search"),
            Err(r#"claude cannot honor S: it cannot keep MCP tool "mcp__docs__search" while selecting built-in tools"#.into())
        );
    }

    #[test]
    fn rejects_owned_native_options_in_every_spelling() {
        let check = |route: &str, args: &[&str], filtered: bool| {
            let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
            check_harness_args(route, &args, filtered)
        };
        assert_eq!(
            check("codex-exec", &["--profile=x", "-c", "a=1"], false),
            Ok(())
        );
        for args in [
            &["-mgpt"][..],
            &["-csandbox_mode=x"],
            &["-c=model=x"],
            &["--"],
        ] {
            assert!(check("codex-exec", args, false).is_err(), "{args:?}");
        }
        for args in [&["-rabc"][..], &["-p"], &["--"], &["--settings={}"]] {
            assert!(check("claude", args, false).is_err(), "{args:?}");
        }
        assert_eq!(check("claude", &["--mcp-config=m.json"], false), Ok(()));
        assert_eq!(
            check("claude", &["--mcp-config=m.json"], true),
            Err("claude: native argument --mcp-config overrides the role's tool filter".into())
        );
        assert_eq!(
            check("agy", &["--"], false),
            Err(
                "agy: native argument -- would turn the options the session owns into operands"
                    .into()
            )
        );
        assert!(check("agy", &["-mode=plan"], false).is_err());
    }

    #[test]
    fn splits_harness_args_like_go() {
        let ok = |s: &str| split_harness_args(s).expect(s);
        assert_eq!(
            ok(r#"--a 'b c' "d\"e" f\ g"#),
            ["--a", "b c", "d\"e", "f g"]
        );
        assert_eq!(ok("'' x"), ["", "x"]);
        assert_eq!(ok("a\\\nb"), ["ab"]);
        assert_eq!(ok(r#""a\b""#), [r"a\b"]);
        assert_eq!(ok("# not-a-comment"), ["#", "not-a-comment"]);
        assert_eq!(
            split_harness_args("a\\"),
            Err(HarnessArgsError::TrailingEscape)
        );
        assert_eq!(
            split_harness_args("'a"),
            Err(HarnessArgsError::UnclosedQuote)
        );
        assert_eq!(split_harness_args(" \t"), Err(HarnessArgsError::Empty));
        assert_eq!(split_harness_args("a\0"), Err(HarnessArgsError::Nul));
    }

    /// The vectors from Go's `TestSplitHarnessArgs`.
    #[test]
    fn splits_go_test_vectors() {
        assert_eq!(
            split_harness_args(
                r#"--name 'two words' --pattern="literal *" --value="\q" escaped\ space "" a'b' '$USER'"#
            )
            .expect("splits"),
            [
                "--name",
                "two words",
                "--pattern=literal *",
                "--value=\\q",
                "escaped space",
                "",
                "ab",
                "$USER"
            ]
        );
        for malformed in ["", " ", "'open", "\"open", "trailing\\", "\0"] {
            assert!(split_harness_args(malformed).is_err(), "{malformed:?}");
        }
    }

    #[test]
    fn selection_carries_literal_native_arguments() {
        let s = select(&Request {
            provider: "codex".into(),
            harness_args: Some(r#"-c 'model_reasoning_summary="none"' --profile=review"#.into()),
            ..Request::default()
        })
        .expect("codex exec");
        assert_eq!(
            s.harness_args,
            [
                "-c",
                r#"model_reasoning_summary="none""#,
                "--profile=review"
            ]
        );
    }

    #[test]
    fn session_ids() {
        assert!(valid_session_id(&format!("session_{}", "a1".repeat(16))));
        assert!(!valid_session_id(&format!("session_{}", "A1".repeat(16))));
        assert!(!valid_session_id("session_"));
    }
}
