//! The public library resolves the same selections as the `agent` command.

use std::path::Path;

use agent_harness::catalog;
use agent_harness::config::{self, Created, UserConfig};
use agent_harness::policy::{Access, ToolFilter};
use agent_harness::router::Router;
use agent_harness::selection::{self, Request};
use serde_json::Value;

#[test]
fn loads_the_starter_and_resolves_like_the_cli() {
    let home = tempfile::tempdir().expect("tempdir");
    let work = std::fs::canonicalize(home.path()).expect("canonical");
    let path = config::config_path(home.path());
    assert_eq!(
        config::create(&path).expect("create"),
        Created::New(path.clone())
    );
    assert_eq!(config::load(&path).expect("load"), UserConfig::starter());
    let request = Request {
        role: "df-sprint-plan/claude".into(),
        workdir: Some(work.clone()),
        ..Request::default()
    };
    let selected = agent_harness::fresh_selection(home.path(), &request, "shell").expect("select");
    let explained: Value = serde_json::from_str(&selected.explanation_json()).expect("explain");
    assert_eq!(explained["provider"], "claude");
    assert_eq!(explained["transport"], "claude");
    assert_eq!(explained["model"], "claude-fable-5-2");
    assert_eq!(explained["effort"], "");
    assert_eq!(
        explained["source"],
        r#"roles["df-sprint-plan/claude"].model"#
    );
    assert_eq!(explained["role"], "df-sprint-plan/claude");
    assert_eq!(explained["caller"], "shell");
    assert_eq!(explained["workdir"], work.display().to_string());
    assert_eq!(explained["access"], "full");
    assert_eq!(explained["accessSource"], "default");
    assert_eq!(explained["tools"]["mode"], "inherit");
    assert_eq!(explained["toolsSource"], "default");
}

#[test]
fn typed_selection_carries_dispatch_inputs() {
    let cfg = UserConfig::starter();
    let path = Path::new("/home/user/.agent/config.json");
    let codex = selection::resolve(
        &Request {
            provider: "codex".into(),
            harness_args: Some("--profile 'deep work'".into()),
            effort: Some("high".into()),
            ..Request::default()
        },
        &cfg,
        "shell",
        path,
    )
    .expect("codex");
    assert_eq!(
        (
            codex.transport.as_str(),
            codex.effort.as_str(),
            codex.policy.access,
            &codex.policy.tools,
        ),
        ("codex-exec", "high", Access::Full, &ToolFilter::Inherit)
    );
    assert_eq!(codex.harness_args, ["--profile", "deep work"]);
    codex.check_native().expect("native preflight");

    let claude = selection::resolve(
        &Request {
            provider: "claude".into(),
            access: Some(Access::ReadOnly.as_str().into()),
            ..Request::default()
        },
        &cfg,
        "shell",
        path,
    )
    .expect("claude read-only");
    assert_eq!(claude.policy.access, Access::ReadOnly);
    assert_eq!(claude.access_source, "--access");
    claude.check_native().expect("claude read-only preflight");

    let pi = selection::resolve(
        &Request {
            provider: "pi".into(),
            ..Request::default()
        },
        &cfg,
        "shell",
        path,
    )
    .expect("pi");
    assert_eq!(pi.router, Some(Router::diffusion()));
    assert_eq!(
        catalog::provenance().commit,
        "ba037125f8fc0b9edf81c5d40245c9078fce58b8"
    );
}

#[test]
fn errors_keep_their_category_and_source() {
    let home = tempfile::tempdir().expect("tempdir");
    let path = config::config_path(home.path());
    std::fs::create_dir_all(&path).expect("directory in place of the file");
    match agent_harness::fresh_selection(home.path(), &Request::default(), "shell") {
        Err(agent_harness::Error::Config(config::LoadError::Io { op, source, .. })) => {
            assert_eq!(op, "read");
            assert_eq!(source.kind(), std::io::ErrorKind::IsADirectory);
        }
        other => panic!("{other:?}"),
    }
}
