//! Run headless coding agents with model selection, retained sessions,
//! and turn events. The harness supports Codex CLI, Codex app-server,
//! Claude Code, Antigravity, and embedded Pi.
//!
//! ```
//! use agent_harness::{config, selection};
//!
//! let cfg = config::UserConfig::starter();
//! let req = selection::Request { model: "sonnet".into(), ..Default::default() };
//! let path = config::config_path("/home/me".as_ref());
//! let s = selection::resolve(&req, &cfg, "shell", &path).expect("selects");
//! s.check_native().expect("native preflight");
//! assert_eq!(s.provider, "claude");
//! ```

#[cfg(unix)]
pub mod agy;
#[cfg(unix)]
pub mod app_server;
pub mod catalog;
#[cfg(unix)]
pub mod claude;
#[cfg(unix)]
pub mod codex_exec;
pub mod config;
mod decode;
mod durable;
#[cfg(unix)]
mod git_review;
mod gotext;
mod gourl;
#[cfg(unix)]
mod pi;
pub mod policy;
#[cfg(unix)]
mod process;
pub mod router;
pub mod selection;
#[cfg(unix)]
pub mod session;
pub mod turn;
#[cfg(unix)]
pub mod workflow;

/// Quotes a string as Go's `%q` verb does, as harness diagnostics do.
pub use gotext::quote as go_quote;

use std::fmt;
use std::path::Path;

/// Why a fresh selection failed.
#[derive(Debug)]
pub enum Error {
    /// The home configuration could not be loaded.
    Config(config::LoadError),
    /// The options or configuration select nothing valid.
    Selection(selection::SelectionError),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Config(err) => err.fmt(f),
            Self::Selection(err) => err.fmt(f),
        }
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Config(err) => Some(err),
            Self::Selection(err) => Some(err),
        }
    }
}

impl From<config::LoadError> for Error {
    fn from(err: config::LoadError) -> Self {
        Self::Config(err)
    }
}

impl From<selection::SelectionError> for Error {
    fn from(err: selection::SelectionError) -> Self {
        Self::Selection(err)
    }
}

/// Loads `HOME/.agent/config.json`, resolves a fresh selection, and runs
/// the shared route qualification (including working directory validation),
/// as `agent --explain` and dispatch both do.
pub fn fresh_selection(
    home: &Path,
    req: &selection::Request,
    caller: &str,
) -> Result<selection::Selection, Error> {
    let path = config::config_path(home);
    let cfg = config::load(&path)?;
    let mut selected = selection::resolve(req, &cfg, caller, &path)?;
    let workdir = req.workdir.as_deref().unwrap_or(Path::new("."));
    selected.qualify(workdir)?;
    Ok(selected)
}
