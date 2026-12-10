//! Fresh model and policy selection: provider, transport, model, effort,
//! filesystem access, profile tool filter, and Pi router, with the provenance
//! of each choice.

use std::fmt;
use std::path::{Path, PathBuf};

use crate::catalog;
use crate::config::{UserConfig, valid_provider, validate_name};
use crate::gotext::{push_json_string, quote};
pub use crate::policy::{Access, ToolFilter, TurnPolicy};
use crate::policy::{RouteInput, RouteQualification, qualify_route, validate_effort};
use crate::router::Router;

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
    /// `--access` (`full`, `workspace`, or `read-only`).
    pub access: Option<String>,
    /// `--workdir`; `None` uses the current directory (`.`).
    pub workdir: Option<PathBuf>,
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
    /// The common reasoning effort (`""`, `low`, `medium`, or `high`).
    pub effort: String,
    /// The setting that chose the model.
    pub source: String,
    /// The setting that chose the effort, empty when none did.
    pub effort_source: String,
    /// The requested role, if any.
    pub role: String,
    /// The detected caller.
    pub caller: String,
    /// The resolved working directory (absolute once qualified).
    pub workdir: PathBuf,
    /// The resolved turn policy (`access` and `tools`).
    pub policy: TurnPolicy,
    /// The setting that chose `policy.access`.
    pub access_source: String,
    /// The setting that chose `policy.tools`.
    pub tools_source: String,
    /// Model-visible tool names when the adapter knows them statically.
    pub effective_tools: Option<Vec<String>>,
    /// Known limits for this route and policy.
    pub limits: Vec<String>,
    /// The Pi router, for Pi selections.
    pub router: Option<Router>,
    /// Native arguments for fresh full-access Codex exec, Claude, or AGY sessions.
    pub harness_args: Vec<String>,
    /// Config file path used to attribute config-sourced qualification errors.
    config_path: Option<PathBuf>,
}

/// A selection the harness rejects.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelectionError(String);

impl SelectionError {
    pub(crate) fn new(message: impl Into<String>) -> Self {
        Self(message.into())
    }
}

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
        let (access, access_source) = if let Some(raw) = &req.access {
            let parsed =
                Access::parse(raw).map_err(|e| SelectionError(format!("invalid --access: {e}")))?;
            (parsed, "--access".to_owned())
        } else if let Some(role) = role
            && !role.access.is_empty()
        {
            let field = format!("roles[{}].access", quote(&req.role));
            let parsed = Access::parse(&role.access).map_err(|e| self.attributed(&field, e))?;
            (parsed, field)
        } else if !cfg.access.is_empty() {
            let parsed = Access::parse(&cfg.access).map_err(|e| self.attributed("access", e))?;
            (parsed, "access".to_owned())
        } else {
            (Access::Full, "default".to_owned())
        };
        let (tools, tools_source) = if let Some(filter) = role.and_then(|r| r.tools.as_ref()) {
            let field = format!("roles[{}].tools", quote(&req.role));
            filter
                .validate(&field)
                .map_err(|e| self.attributed(&field, e))?;
            (filter.clone(), field)
        } else {
            (ToolFilter::Inherit, "default".to_owned())
        };
        let transport = match model.provider.as_str() {
            "codex" => "codex-exec".to_owned(),
            "codex-app-server" | "claude" | "pi" | "agy" => model.provider.clone(),
            other => return Err(provider_choice_error(other)),
        };
        let policy = TurnPolicy { access, tools };
        let harness_args = if let Some(raw) = &req.harness_args {
            match transport.as_str() {
                "codex-exec" | "claude" | "agy" => {}
                "codex-app-server" => {
                    return err("--harness-args requires Codex exec; use --provider codex");
                }
                _ => {
                    return err(format!(
                        "--harness-args is not supported for {}",
                        model.provider
                    ));
                }
            }
            if policy.access != Access::Full {
                return Err(self.attributed(
                    &access_source,
                    format!(
                        "--harness-args requires full access (resolved access is {})",
                        policy.access
                    ),
                ));
            }
            split_harness_args(raw).map_err(|e| SelectionError(format!("--harness-args: {e}")))?
        } else {
            Vec::new()
        };
        validate_effort(&model.provider, &model.id, &effort, router.as_ref())
            .map_err(|e| self.attributed(&effort_source, e))?;

        Ok(Selection {
            provider: model.provider,
            transport,
            model: model.id,
            effort,
            source,
            effort_source,
            role: req.role.clone(),
            caller: caller.to_owned(),
            workdir: req.workdir.clone().unwrap_or_else(|| PathBuf::from(".")),
            policy,
            access_source,
            tools_source,
            effective_tools: None,
            limits: Vec::new(),
            router,
            harness_args,
            config_path: Some(self.config_path.to_owned()),
        })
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

impl Selection {
    /// Qualifies this selection for `workdir` using the shared route
    /// qualification logic, populating `workdir`, `effective_tools`, and
    /// `limits`. No session or process is created.
    pub fn qualify(&mut self, workdir: &Path) -> Result<(), SelectionError> {
        let qualified = self.qualify_for(workdir)?;
        self.workdir = qualified.workdir;
        self.effective_tools = qualified.effective_tools;
        self.limits = qualified.limits;
        Ok(())
    }

    /// Runs the shared route qualification against `workdir` without mutating
    /// `self`.
    pub fn qualify_for(&self, workdir: &Path) -> Result<RouteQualification, SelectionError> {
        qualify_route(&RouteInput {
            provider: &self.provider,
            transport: &self.transport,
            model: &self.model,
            effort: &self.effort,
            router: self.router.as_ref(),
            workdir,
            policy: &self.policy,
            harness_args: &self.harness_args,
            role: &self.role,
            access_source: &self.access_source,
            tools_source: &self.tools_source,
            effort_source: &self.effort_source,
            config_path: self.config_path.as_deref(),
        })
    }

    /// Runs the shared route qualification against this selection's `workdir`
    /// (defaulting to `.` when empty). No session or process is created.
    pub fn check_native(&self) -> Result<(), SelectionError> {
        let workdir = if self.workdir.as_os_str().is_empty() {
            Path::new(".")
        } else {
            &self.workdir
        };
        self.qualify_for(workdir).map(|_| ())
    }

    /// The `--explain` document: one JSON object and a newline, with Go's
    /// HTML escaping (`<`, `>`, `&`) and deterministic field order.
    pub fn explanation_json(&self) -> String {
        let mut out = String::from("{");
        member(&mut out, "provider", &self.provider);
        member(&mut out, "transport", &self.transport);
        member(&mut out, "model", &self.model);
        member(&mut out, "effort", &self.effort);
        member(&mut out, "source", &self.source);
        for (name, value) in [
            ("effortSource", self.effort_source.as_str()),
            ("role", self.role.as_str()),
            ("caller", self.caller.as_str()),
        ] {
            if !value.is_empty() {
                member(&mut out, name, value);
            }
        }
        if !self.workdir.as_os_str().is_empty() {
            member(&mut out, "workdir", &self.workdir.display().to_string());
        }
        member(&mut out, "access", self.policy.access.as_str());
        if !self.access_source.is_empty() {
            member(&mut out, "accessSource", &self.access_source);
        }
        out.push_str(",\"tools\":");
        push_tool_filter(&mut out, &self.policy.tools);
        if !self.tools_source.is_empty() {
            member(&mut out, "toolsSource", &self.tools_source);
        }
        if let Some(effective) = &self.effective_tools {
            out.push_str(",\"effectiveTools\":");
            push_string_array(&mut out, effective);
        }
        if !self.harness_args.is_empty() {
            out.push_str(",\"harnessArgs\":");
            push_string_array(&mut out, &self.harness_args);
        }
        if !self.limits.is_empty() {
            out.push_str(",\"limits\":");
            push_string_array(&mut out, &self.limits);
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

fn push_string_array(out: &mut String, items: &[String]) {
    out.push('[');
    for (index, item) in items.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        push_json_string(out, item);
    }
    out.push(']');
}

fn push_tool_filter(out: &mut String, filter: &ToolFilter) {
    out.push('{');
    match filter {
        ToolFilter::Inherit => {
            member(out, "mode", "inherit");
        }
        ToolFilter::Allow(names) => {
            member(out, "mode", "allow");
            out.push_str(",\"names\":");
            push_string_array(out, names);
        }
        ToolFilter::Deny(names) => {
            member(out, "mode", "deny");
            out.push_str(",\"names\":");
            push_string_array(out, names);
        }
    }
    out.push('}');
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

    fn select_with(cfg: &UserConfig, req: &Request) -> Result<Selection, String> {
        let mut s = resolve(req, cfg, "shell", path()).map_err(|e| e.to_string())?;
        let dir = req.workdir.as_deref().unwrap_or(Path::new("."));
        s.qualify(dir).map_err(|e| e.to_string())?;
        Ok(s)
    }

    fn select(req: &Request) -> Result<Selection, String> {
        select_with(&UserConfig::starter(), req)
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
    fn default_selection_explains_access_and_tools() {
        let s = select(&Request::default()).expect("default");
        assert_eq!(s.provider, "codex");
        assert_eq!(s.transport, "codex-exec");
        assert_eq!(s.source, "default");
        assert_eq!(s.policy.access, Access::Full);
        assert_eq!(s.access_source, "default");
        assert_eq!(s.policy.tools, ToolFilter::Inherit);
        assert_eq!(s.tools_source, "default");
        let explained: serde_json::Value =
            serde_json::from_str(&s.explanation_json()).expect("valid JSON");
        assert_eq!(explained["provider"], "codex");
        assert_eq!(explained["access"], "full");
        assert_eq!(explained["accessSource"], "default");
        assert_eq!(explained["tools"]["mode"], "inherit");
        assert_eq!(explained["toolsSource"], "default");
        assert!(explained.get("mode").is_none());
    }

    #[test]
    fn access_and_role_precedence() {
        let cfg = UserConfig::parse(
            br#"{
                "default": "sol",
                "access": "workspace",
                "providers": { "claude": "sonnet", "codex": "sol" },
                "roles": {
                    "reviewer": { "access": "read-only" },
                    "reader": { "model": "sonnet", "access": "full", "tools": { "allow": ["Read", "Glob", "Grep"] } },
                    "empty-deny": { "tools": { "deny": [] } }
                }
            }"#,
        )
        .expect("parse");

        // Top-level config access applies when neither flag nor role sets it.
        let top = select_with(&cfg, &Request::default()).expect("top");
        assert_eq!(top.policy.access, Access::Workspace);
        assert_eq!(top.access_source, "access");

        // Model-free role overrides config access and inherits model selection.
        let rev = select_with(
            &cfg,
            &Request {
                role: "reviewer".into(),
                ..Request::default()
            },
        )
        .expect("reviewer");
        assert_eq!(rev.provider, "codex");
        assert_eq!(rev.source, "default");
        assert_eq!(rev.policy.access, Access::ReadOnly);
        assert_eq!(rev.access_source, r#"roles["reviewer"].access"#);

        // Model-free role with explicit --provider picks that provider's default.
        let rev_claude = select_with(
            &cfg,
            &Request {
                provider: "claude".into(),
                role: "reviewer".into(),
                ..Request::default()
            },
        )
        .expect("reviewer claude");
        assert_eq!(rev_claude.provider, "claude");
        assert_eq!(rev_claude.source, r#"providers["claude"]"#);
        assert_eq!(rev_claude.policy.access, Access::ReadOnly);

        // Explicit --access wins over role and config.
        let override_flag = select_with(
            &cfg,
            &Request {
                role: "reviewer".into(),
                access: Some("full".into()),
                ..Request::default()
            },
        )
        .expect("flag wins");
        assert_eq!(override_flag.policy.access, Access::Full);
        assert_eq!(override_flag.access_source, "--access");

        // Incompatible role model pin fails clearly.
        let conflict = select_with(
            &cfg,
            &Request {
                provider: "codex".into(),
                role: "reader".into(),
                ..Request::default()
            },
        )
        .expect_err("pin conflict");
        assert!(
            conflict.contains(r#"roles["reader"].model"#)
                && conflict.contains("conflicting with --provider codex"),
            "{conflict}"
        );

        // Empty denylist is non-effective and succeeds on Codex.
        let empty_deny = select_with(
            &cfg,
            &Request {
                role: "empty-deny".into(),
                ..Request::default()
            },
        )
        .expect("empty deny inherits");
        assert_eq!(empty_deny.policy.tools, ToolFilter::Deny(Vec::new()));
        assert!(!empty_deny.policy.tools.is_effective());
    }

    #[test]
    fn pi_router_and_effort_selection() {
        let s = select(&Request {
            provider: "pi".into(),
            effort: Some("high".into()),
            ..Request::default()
        })
        .expect("pi diffusion high");
        assert_eq!(s.router, Some(Router::diffusion()));
        assert_eq!(s.effort, "high");
        assert_eq!(s.effort_source, "--effort");

        assert!(
            select(&Request {
                router: "http://127.0.0.1:8080/v1/".into(),
                api_key_env: "K".into(),
                model: "any-model-id".into(),
                effort: Some("high".into()),
                ..Request::default()
            })
            .expect_err("custom router rejects effort")
            .contains("does not support --effort")
        );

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
    }

    #[test]
    fn selection_errors_and_reserved_args() {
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
            r#"unsupported effort "none" (choose low, medium or high)"#
        );
        assert_eq!(
            e(Request {
                model: "sol".into(),
                harness_args: Some("exec resume".into()),
                ..Request::default()
            }),
            r#"Codex exec argument "resume" conflicts with Agent Harness session routing; use --flag=value when passing it as an option value"#
        );
        assert!(
            e(Request {
                model: "sol".into(),
                access: Some("workspace".into()),
                harness_args: Some("--profile=review".into()),
                ..Request::default()
            })
            .contains("--harness-args requires full access")
        );
        assert!(
            e(Request {
                provider: "pi".into(),
                access: Some("workspace".into()),
                ..Request::default()
            })
            .contains("does not support --access workspace")
        );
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
        let claude = select(&Request {
            provider: "claude".into(),
            harness_args: Some("--max-budget-usd 1.50".into()),
            ..Request::default()
        })
        .expect("claude harness args");
        assert_eq!(claude.harness_args, ["--max-budget-usd", "1.50"]);
    }

    #[test]
    fn session_ids() {
        assert!(valid_session_id(&format!("session_{}", "a1".repeat(16))));
        assert!(!valid_session_id(&format!("session_{}", "A1".repeat(16))));
        assert!(!valid_session_id("session_"));
    }
}
