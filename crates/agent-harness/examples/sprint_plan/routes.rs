use std::collections::BTreeMap;
use std::path::Path;

use anyhow::{Context, Result, bail, ensure};

use agent_harness::agy::AgyConfig;
use agent_harness::app_server::AppServerConfig;
use agent_harness::claude::ClaudeConfig;
use agent_harness::codex_exec::CodexConfig;
use agent_harness::config::{self, UserConfig, valid_provider};
use agent_harness::policy::Access;
use agent_harness::selection::{self, Request, Selection};
use agent_harness::session::Store;

/// Resolved harness routes for every participating critic lane plus the editor.
#[derive(Debug, Clone)]
pub(crate) struct ResolvedRoutes {
    pub(crate) critics: BTreeMap<String, Selection>,
    pub(crate) editor: Selection,
}

/// Optional adapter overrides used by offline process tests and custom setups.
#[derive(Debug, Clone, Default)]
pub(crate) struct AdapterOverrides {
    pub(crate) codex_program: Option<String>,
    pub(crate) codex_home: Option<String>,
    pub(crate) app_server_program: Option<String>,
    pub(crate) claude_program: Option<String>,
    pub(crate) agy_program: Option<String>,
}

/// Builds the harness `Store` rooted at `state_dir` (kept outside the model
/// scratch workdir) with any configured adapter overrides.
pub(crate) fn build_store(state_dir: &Path, overrides: &AdapterOverrides) -> Store {
    let mut store = Store::new(state_dir.to_path_buf());
    if overrides.codex_program.is_some() || overrides.codex_home.is_some() {
        let mut cfg = CodexConfig::default();
        if let Some(program) = &overrides.codex_program {
            cfg.program = program.into();
        }
        if let Some(home) = &overrides.codex_home {
            cfg.home = Some(home.into());
        }
        store = store.with_codex(cfg);
    }
    if let Some(program) = &overrides.app_server_program {
        let cfg = AppServerConfig {
            program: program.into(),
            ..AppServerConfig::default()
        };
        store = store.with_app_server(cfg);
    }
    if let Some(program) = &overrides.claude_program {
        let cfg = ClaudeConfig {
            program: program.into(),
            ..ClaudeConfig::default()
        };
        store = store.with_claude(cfg);
    }
    if let Some(program) = &overrides.agy_program {
        let cfg = AgyConfig {
            program: program.into(),
            ..AgyConfig::default()
        };
        store = store.with_agy(cfg);
    }
    store
}

/// Resolves critic and editor routes through existing harness configuration
/// (`~/.agent/config.json`) in strict `plan` mode.
pub(crate) fn resolve_routes(
    home: &Path,
    authors: &[String],
    critic_overrides: &BTreeMap<String, String>,
    editor_override: Option<&str>,
    caller: &str,
) -> Result<ResolvedRoutes> {
    let config_path = config::config_path(home);
    let cfg = config::load(&config_path)
        .with_context(|| format!("load harness config from {}", config_path.display()))?;

    let mut critics = BTreeMap::new();
    for author in authors {
        let selection = if let Some(spec) = critic_overrides.get(author) {
            resolve_spec(spec, &cfg, caller, &config_path)
                .with_context(|| format!("resolve route override for critic {author:?}"))?
        } else {
            resolve_default_author(author, &cfg, caller, &config_path)
                .with_context(|| format!("resolve default route for critic {author:?}"))?
        };
        critics.insert(author.clone(), selection);
    }

    let editor = match editor_override {
        Some(spec) => {
            if let Some(existing) = critics.get(spec) {
                existing.clone()
            } else {
                resolve_spec(spec, &cfg, caller, &config_path)
                    .with_context(|| format!("resolve editor route {spec:?}"))?
            }
        }
        None => {
            // Default editor: prefer an enabled `claude` or `codex` route, else first critic.
            if let Some(sel) = critics.get("claude").or_else(|| critics.get("codex")) {
                sel.clone()
            } else if let Some((_, sel)) = critics.iter().next() {
                sel.clone()
            } else {
                bail!("cannot resolve editor route with no participating authors");
            }
        }
    };

    Ok(ResolvedRoutes { critics, editor })
}

fn resolve_default_author(
    author: &str,
    cfg: &UserConfig,
    caller: &str,
    config_path: &Path,
) -> Result<Selection> {
    let role_key = format!("df-sprint-plan/{author}");
    let mut req = Request {
        access: Some(Access::ReadOnly.to_string()),
        ..Request::default()
    };
    if cfg.roles.contains_key(&role_key) {
        req.role = role_key;
    } else if author == "gemini" {
        req.provider = "agy".to_owned();
    } else if valid_provider(author) {
        req.provider = author.to_owned();
    } else {
        bail!(
            "no default harness route for author {author:?}; configure roles[{role_key:?}] or pass --critic-route {author}=<provider[:model]>"
        );
    }
    let selected = selection::resolve(&req, cfg, caller, config_path)?;
    selected.check_native()?;
    Ok(selected)
}

/// Parses a route spec:
/// - `role:<name>`
/// - `<provider>:<model>`
/// - `<provider>` (provider default from config)
pub(crate) fn resolve_spec(
    spec: &str,
    cfg: &UserConfig,
    caller: &str,
    config_path: &Path,
) -> Result<Selection> {
    let spec = spec.trim();
    ensure!(!spec.is_empty(), "route spec must be nonblank");
    let mut req = Request {
        access: Some(Access::ReadOnly.to_string()),
        ..Request::default()
    };
    if let Some(role) = spec.strip_prefix("role:") {
        ensure!(!role.is_empty(), "role route spec must name a role");
        req.role = role.to_owned();
    } else if let Some((provider, model)) = spec.split_once(':') {
        ensure!(
            valid_provider(provider),
            "unknown provider {provider:?} in route spec {spec:?}"
        );
        ensure!(
            !model.is_empty(),
            "model must be nonblank in route spec {spec:?}"
        );
        req.provider = provider.to_owned();
        req.model = model.to_owned();
    } else if valid_provider(spec) {
        req.provider = spec.to_owned();
    } else {
        req.model = spec.to_owned();
    }
    let selected = selection::resolve(&req, cfg, caller, config_path)?;
    selected.check_native()?;
    Ok(selected)
}

/// Parses `--critic-route <author>=<spec>`.
pub(crate) fn parse_critic_route(raw: &str) -> Result<(String, String)> {
    let Some((author, spec)) = raw.split_once('=') else {
        bail!("invalid --critic-route {:?}: expected <author>=<spec>", raw);
    };
    ensure!(
        !author.trim().is_empty(),
        "invalid --critic-route {:?}: author ID must be nonblank",
        raw
    );
    ensure!(
        !spec.trim().is_empty(),
        "invalid --critic-route {:?}: route spec must be nonblank",
        raw
    );
    Ok((author.trim().to_owned(), spec.trim().to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn resolves_default_claude_and_codex_routes_in_plan_mode() {
        let dir = tempfile::tempdir().expect("tempdir");
        let agent_dir = dir.path().join(".agent");
        fs::create_dir_all(&agent_dir).expect("mkdir");
        fs::write(agent_dir.join("config.json"), config::STARTER_JSON).expect("write config");

        let authors = vec!["claude".to_owned(), "codex".to_owned()];
        let routes =
            resolve_routes(dir.path(), &authors, &BTreeMap::new(), None, "shell").expect("resolve");
        assert_eq!(routes.critics["claude"].provider, "claude");
        assert_eq!(routes.critics["claude"].policy.access, Access::ReadOnly);
        assert_eq!(routes.critics["codex"].provider, "codex");
        assert_eq!(routes.critics["codex"].policy.access, Access::ReadOnly);
        assert_eq!(routes.editor.provider, "claude");
        assert_eq!(routes.editor.policy.access, Access::ReadOnly);
    }

    #[test]
    fn supports_optional_gemini_and_explicit_editor_override() {
        let dir = tempfile::tempdir().expect("tempdir");
        let agent_dir = dir.path().join(".agent");
        fs::create_dir_all(&agent_dir).expect("mkdir");
        fs::write(agent_dir.join("config.json"), config::STARTER_JSON).expect("write config");

        let authors = vec!["claude".to_owned(), "codex".to_owned(), "gemini".to_owned()];
        let routes = resolve_routes(
            dir.path(),
            &authors,
            &BTreeMap::new(),
            Some("codex"),
            "shell",
        )
        .expect("resolve");
        assert_eq!(routes.critics["gemini"].provider, "agy");
        assert_eq!(routes.critics["gemini"].policy.access, Access::ReadOnly);
        assert_eq!(routes.editor.provider, "codex");
        assert_eq!(routes.editor.policy.access, Access::ReadOnly);
    }
}
