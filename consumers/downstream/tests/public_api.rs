//! The public library resolves the same selections as the `agent` command.

use std::path::Path;

use agent_harness::catalog;
use agent_harness::config::{self, Created, UserConfig};
use agent_harness::router::Router;
use agent_harness::selection::{self, PolicyFlag, Request};

/// `agent --explain --role df-sprint-plan/claude` with the starter file,
/// as recorded from the Go command in the CLI conformance table.
const ROLE_EXPLANATION: &str = "{\"provider\":\"claude\",\"transport\":\"claude\",\"model\":\"claude-fable-5-2\",\"effort\":\"\",\"source\":\"roles[\\\"df-sprint-plan/claude\\\"].model\",\"role\":\"df-sprint-plan/claude\",\"caller\":\"shell\",\"mode\":\"run\"}\n";

#[test]
fn loads_the_starter_and_resolves_like_the_cli() {
    let home = tempfile::tempdir().expect("tempdir");
    let path = config::config_path(home.path());
    assert_eq!(
        config::create(&path).expect("create"),
        Created::New(path.clone())
    );
    assert_eq!(config::load(&path).expect("load"), UserConfig::starter());
    let request = Request {
        role: "df-sprint-plan/claude".into(),
        ..Request::default()
    };
    let selected = agent_harness::fresh_selection(home.path(), &request, "shell").expect("select");
    assert_eq!(selected.explanation_json(), ROLE_EXPLANATION);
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
            codex.mode.as_str()
        ),
        ("codex-exec", "high", "run")
    );
    assert_eq!(codex.harness_args, ["--profile", "deep work"]);

    let legacy = selection::resolve(
        &Request {
            provider: "claude".into(),
            policy_flags: [PolicyFlag::ClaudeTextOnly].into(),
            policy: selection::Policy {
                claude_text_only: true,
                ..selection::Policy::default()
            },
            ..Request::default()
        },
        &cfg,
        "shell",
        path,
    )
    .expect("legacy");
    assert!(legacy.policy.claude_text_only && legacy.mode.is_empty());
    legacy.check_native().expect("native preflight");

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
