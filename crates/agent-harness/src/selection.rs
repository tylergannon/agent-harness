//! Fresh model selection: provider, transport, model, effort, mode, and Pi
//! router, with the provenance of each choice.

use std::collections::BTreeSet;
use std::fmt;
use std::path::{Path, PathBuf};

use crate::catalog;
use crate::config::{UserConfig, valid_provider, validate_name};
use crate::gotext::{push_json_string, quote};
use crate::router::Router;

/// A legacy permission flag. Each applies only to its own provider and
/// selects the legacy transport for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum PolicyFlag {
    /// `--agy-mode`
    AgyMode,
    /// `--agy-sandbox`
    AgySandbox,
    /// `--agy-skip-tool-approval`
    AgySkipToolApproval,
    /// `--claude-permission`
    ClaudePermission,
    /// `--claude-text-only`
    ClaudeTextOnly,
    /// `--codex-sandbox`
    CodexSandbox,
    /// `--pi-tools`
    PiTools,
}

impl PolicyFlag {
    /// Every legacy flag.
    pub const ALL: [Self; 7] = [
        Self::AgyMode,
        Self::AgySandbox,
        Self::AgySkipToolApproval,
        Self::ClaudePermission,
        Self::ClaudeTextOnly,
        Self::CodexSandbox,
        Self::PiTools,
    ];

    /// The flag name without dashes.
    pub fn name(self) -> &'static str {
        match self {
            Self::AgyMode => "agy-mode",
            Self::AgySandbox => "agy-sandbox",
            Self::AgySkipToolApproval => "agy-skip-tool-approval",
            Self::ClaudePermission => "claude-permission",
            Self::ClaudeTextOnly => "claude-text-only",
            Self::CodexSandbox => "codex-sandbox",
            Self::PiTools => "pi-tools",
        }
    }

    /// The provider the flag requires.
    pub fn provider(self) -> &'static str {
        match self {
            Self::AgyMode | Self::AgySandbox | Self::AgySkipToolApproval => "agy",
            Self::ClaudePermission | Self::ClaudeTextOnly => "claude",
            Self::CodexSandbox => "codex",
            Self::PiTools => "pi",
        }
    }
}

/// Legacy native permissions. The defaults match the Go flag defaults.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Policy {
    /// Codex sandbox: read-only, workspace-write, or danger-full-access.
    pub codex_sandbox: String,
    /// Claude permission mode.
    pub claude_permission: String,
    /// Disable Claude tools.
    pub claude_text_only: bool,
    /// Pi tools: none, default, or a comma-separated allowlist.
    pub pi_tools: String,
    /// Antigravity mode: empty, plan, auto, or accept-edits.
    pub agy_mode: String,
    /// Enable the Antigravity sandbox.
    pub agy_sandbox: bool,
    /// Skip Antigravity tool approval.
    pub agy_skip_tool_approval: bool,
}

impl Default for Policy {
    fn default() -> Self {
        Self {
            codex_sandbox: "read-only".to_owned(),
            claude_permission: "default".to_owned(),
            claude_text_only: false,
            pi_tools: "none".to_owned(),
            agy_mode: String::new(),
            agy_sandbox: false,
            agy_skip_tool_approval: false,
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
    /// `--mode`
    pub mode: Option<String>,
    /// `--harness-args`, unsplit.
    pub harness_args: Option<String>,
    /// Legacy permission values.
    pub policy: Policy,
    /// The legacy permission flags that were given.
    pub policy_flags: BTreeSet<PolicyFlag>,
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
    /// `run` or `plan`; empty for a legacy-permission session.
    pub mode: String,
    /// The Pi router, for Pi selections.
    pub router: Option<Router>,
    /// Native arguments for Codex exec or Antigravity run sessions.
    pub harness_args: Vec<String>,
    /// Legacy permission values.
    pub policy: Policy,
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
        let mut selection = Selection {
            provider: model.provider,
            transport: String::new(),
            model: model.id,
            effort,
            source,
            effort_source,
            role: req.role.clone(),
            caller: caller.to_owned(),
            mode: String::new(),
            router,
            harness_args: Vec::new(),
            policy: req.policy.clone(),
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

fn valid_mode(mode: &str) -> bool {
    mode == "run" || mode == "plan"
}

fn configure_fresh(s: &mut Selection, req: &Request) -> Result<(), SelectionError> {
    if let Some(mode) = &req.mode
        && !valid_mode(mode)
    {
        return err(format!(
            "invalid --mode {} (choose run or plan)",
            quote(mode)
        ));
    }
    let mut legacy = false;
    for flag in &req.policy_flags {
        if flag.provider() != s.provider {
            return err(format!(
                "--{} requires --provider {}",
                flag.name(),
                flag.provider()
            ));
        }
        if req.mode.is_some() || req.harness_args.is_some() {
            return err(format!(
                "--{} cannot be combined with --mode or --harness-args",
                flag.name()
            ));
        }
        legacy = true;
    }
    s.transport = match s.provider.as_str() {
        "codex" if legacy => "codex-app-server".to_owned(),
        "codex" => "codex-exec".to_owned(),
        "codex-app-server" | "claude" | "pi" | "agy" => s.provider.clone(),
        other => return Err(provider_choice_error(other)),
    };
    if let Some(raw) = &req.harness_args {
        match s.transport.as_str() {
            "codex-exec" | "agy" => {}
            "codex-app-server" => {
                return err("--harness-args requires Codex exec; use --provider codex");
            }
            _ => {
                return err(format!(
                    "--harness-args is not supported for {}",
                    s.provider
                ));
            }
        }
        if req.mode.as_deref() == Some("plan") {
            return err("--harness-args is available only in run mode");
        }
        s.harness_args =
            split_harness_args(raw).map_err(|e| SelectionError(format!("--harness-args: {e}")))?;
    }
    if !legacy {
        s.mode = req
            .mode
            .clone()
            .filter(|m| !m.is_empty())
            .unwrap_or_else(|| "run".to_owned());
    }
    Ok(())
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

const PI_TOOLS: [&str; 7] = ["read", "bash", "edit", "write", "grep", "find", "ls"];

impl Selection {
    /// Checks what the native adapter would reject when constructed:
    /// reserved native arguments and legacy permission values. No session
    /// or process is created.
    pub fn check_native(&self) -> Result<(), SelectionError> {
        validate_effort(self).map_err(SelectionError)?;
        let p = &self.policy;
        let common = !self.mode.is_empty();
        match self.transport.as_str() {
            "codex-exec" => {
                for arg in &self.harness_args {
                    if matches!(arg.as_str(), "--" | "resume" | "fork" | "review") {
                        return err(format!(
                            "Codex exec argument {} conflicts with Agent Harness session routing; use --flag=value when passing it as an option value",
                            quote(arg)
                        ));
                    }
                }
            }
            "codex" | "codex-app-server" if !common => {
                if !matches!(
                    p.codex_sandbox.as_str(),
                    "read-only" | "workspace-write" | "danger-full-access"
                ) {
                    return err(format!("unknown Codex sandbox {}", quote(&p.codex_sandbox)));
                }
            }
            "claude" if !common => {
                if !matches!(
                    p.claude_permission.as_str(),
                    "default" | "acceptEdits" | "plan" | "bypassPermissions" | "dontAsk" | "auto"
                ) {
                    return err(format!(
                        "unknown Claude permission mode {}",
                        quote(&p.claude_permission)
                    ));
                }
            }
            "pi" if !common => {
                if p.pi_tools != "default" && p.pi_tools != "none" {
                    for name in p.pi_tools.split(',') {
                        if !PI_TOOLS.contains(&name) {
                            return err(format!("unknown Pi tool {}", quote(name)));
                        }
                    }
                }
            }
            "agy" if common => {
                if self.mode == "plan" && !self.harness_args.is_empty() {
                    return err("agy: plan mode cannot use native arguments");
                }
                for arg in &self.harness_args {
                    let name = arg.split_once('=').map_or(arg.as_str(), |(n, _)| n);
                    if let Some(rest) = name.strip_prefix('-') {
                        let rest = rest.strip_prefix('-').unwrap_or(rest);
                        if matches!(rest, "conversation" | "resume" | "r" | "continue" | "c") {
                            return err(format!(
                                "agy: native argument {name} overrides the retained conversation identity; use agent --resume"
                            ));
                        }
                    }
                }
            }
            "agy" => {
                if !matches!(p.agy_mode.as_str(), "" | "plan" | "auto" | "accept-edits") {
                    return err(format!("unknown Antigravity mode {}", quote(&p.agy_mode)));
                }
            }
            "codex" | "codex-app-server" | "claude" | "pi" => {}
            other => {
                return err(format!(
                    "unknown retained provider transport {}",
                    quote(other)
                ));
            }
        }
        Ok(())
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
            ("mode", &self.mode),
        ] {
            if !value.is_empty() {
                member(&mut out, name, value);
            }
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
        assert_eq!(s.mode, "run");
        assert!(
            s.explanation_json()
                .starts_with(r#"{"provider":"codex","transport":"codex-exec","model":""#)
        );
        assert!(
            s.explanation_json()
                .ends_with("\"caller\":\"shell\",\"mode\":\"run\"}\n")
        );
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
                policy_flags: [PolicyFlag::ClaudeTextOnly].into(),
                ..Request::default()
            }),
            "--claude-text-only requires --provider claude"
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
                provider: "codex".into(),
                policy: Policy {
                    codex_sandbox: "x".into(),
                    ..Policy::default()
                },
                policy_flags: [PolicyFlag::CodexSandbox].into(),
                ..Request::default()
            }),
            r#"unknown Codex sandbox "x""#
        );
    }

    #[test]
    fn legacy_selects_app_server_without_mode() {
        let s = select(&Request {
            provider: "codex".into(),
            policy_flags: [PolicyFlag::CodexSandbox].into(),
            ..Request::default()
        })
        .expect("legacy");
        assert_eq!(
            (s.transport.as_str(), s.mode.as_str()),
            ("codex-app-server", "")
        );
        assert!(!s.explanation_json().contains("\"mode\""));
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
