//! Compiled sprint planner example using `agent_harness::workflow::Scope`.
//!
//! Runs parallel peer reviews over saved author-labelled Markdown drafts in the
//! caller's project directory, asks one batched JSONL interview on stdout/stdin
//! (skipped when empty), synthesizes the sprint in a fresh editor turn, and
//! publishes the exact reviewed candidate bytes on explicit caller approval.
//! Critics and the editor use their configured role or global access, defaulting
//! to full access. Approval governs publication of the candidate file only.

#[cfg(unix)]
mod exchange;
#[cfg(unix)]
mod plan;

#[cfg(not(unix))]
fn main() -> std::process::ExitCode {
    eprintln!("sprint_plan example requires a Unix platform");
    std::process::ExitCode::FAILURE
}

#[cfg(unix)]
fn main() -> std::process::ExitCode {
    unix::main()
}

#[cfg(unix)]
mod unix {
    use std::collections::BTreeMap;
    use std::env;
    use std::fs;
    use std::panic::{self, AssertUnwindSafe};
    use std::path::{Path, PathBuf};
    use std::process::ExitCode;

    use agent_harness::config;
    use agent_harness::selection::{self, Request, Selection};
    use agent_harness::session::Store;
    use agent_harness::workflow::Scope;
    use anyhow::{Context, Result, bail, ensure};

    use crate::exchange::Exchange;
    use crate::plan::{
        CRITIQUE, INTERVIEW, Interview, MERGE, Review, Sprint, publish_candidate, render_markdown,
        stage_candidate,
    };

    const VALID_AUTHORS: [&str; 3] = ["claude", "codex", "gemini"];

    const USAGE: &str = "\
Usage: sprint_plan --intent <FILE> --draft claude=<FILE> --draft codex=<FILE> [--draft gemini=<FILE>] --destination <FILE> [OPTIONS]

Options:
  --project <DIR>      Caller project directory used as model workdir (default: .)
  --editor <AUTHOR>    Participating author route used as editor (default: claude)
  --state-dir <DIR>    Harness session state directory (default: $AGENT_STATE_DIR or ~/.agent)
  --debug              Print Scope debug tracing to stderr
  -h, --help           Show this help message";

    struct Args {
        project: PathBuf,
        intent: PathBuf,
        drafts: BTreeMap<String, PathBuf>,
        destination: PathBuf,
        editor: String,
        state_dir: Option<PathBuf>,
        debug: bool,
    }

    struct Routes {
        critics: BTreeMap<String, Selection>,
        editor: Selection,
    }

    pub(super) fn main() -> ExitCode {
        match parse_args(env::args().skip(1)) {
            Ok(None) => {
                eprintln!("{USAGE}");
                ExitCode::SUCCESS
            }
            Ok(Some(args)) => match run(args) {
                Ok(true) => ExitCode::SUCCESS,
                Ok(false) => ExitCode::from(2),
                Err(err) => {
                    eprintln!("sprint_plan: {err:#}");
                    ExitCode::FAILURE
                }
            },
            Err(err) => {
                eprintln!("sprint_plan: {err:#}");
                ExitCode::FAILURE
            }
        }
    }

    fn parse_args<I: IntoIterator<Item = String>>(args: I) -> Result<Option<Args>> {
        let mut iter = args.into_iter();
        let mut project = PathBuf::from(".");
        let mut intent = None;
        let mut drafts = BTreeMap::new();
        let mut destination = None;
        let mut editor = "claude".to_owned();
        let mut state_dir = None;
        let mut debug = false;

        while let Some(arg) = iter.next() {
            let mut val = |flag: &str| {
                iter.next()
                    .ok_or_else(|| anyhow::anyhow!("missing value for {flag}"))
            };
            match arg.as_str() {
                "-h" | "--help" => return Ok(None),
                "--project" => project = PathBuf::from(val("--project")?),
                "--intent" => intent = Some(PathBuf::from(val("--intent")?)),
                "--draft" => {
                    let raw = val("--draft")?;
                    let Some((author, path)) = raw.split_once('=') else {
                        bail!("invalid --draft {raw:?}: expected <author>=<file>");
                    };
                    let (author, path) = (author.trim(), path.trim());
                    ensure!(
                        VALID_AUTHORS.contains(&author),
                        "unknown draft author {author:?} (expected one of {VALID_AUTHORS:?})"
                    );
                    ensure!(!path.is_empty(), "empty path in --draft {raw:?}");
                    ensure!(
                        drafts
                            .insert(author.to_owned(), PathBuf::from(path))
                            .is_none(),
                        "duplicate --draft for author {author:?}"
                    );
                }
                "--destination" => destination = Some(PathBuf::from(val("--destination")?)),
                "--editor" => editor = val("--editor")?.trim().to_owned(),
                "--state-dir" => state_dir = Some(PathBuf::from(val("--state-dir")?)),
                "--debug" => debug = true,
                other => bail!("unknown argument {other:?}\n\n{USAGE}"),
            }
        }

        let intent = intent.ok_or_else(|| anyhow::anyhow!("--intent <FILE> is required"))?;
        let destination =
            destination.ok_or_else(|| anyhow::anyhow!("--destination <FILE> is required"))?;
        ensure!(
            destination.file_name().is_some(),
            "--destination {} must name a file",
            destination.display()
        );
        ensure!(
            drafts.contains_key("claude") && drafts.contains_key("codex"),
            "both --draft claude=<FILE> and --draft codex=<FILE> are required"
        );
        ensure!(
            drafts.contains_key(&editor),
            "--editor {editor:?} must name a participating draft author ({:?})",
            drafts.keys().collect::<Vec<_>>()
        );

        Ok(Some(Args {
            project,
            intent,
            drafts,
            destination,
            editor,
            state_dir,
            debug,
        }))
    }

    /// Returns `Ok(true)` when published, `Ok(false)` when declined.
    fn run(args: Args) -> Result<bool> {
        let workdir = selection::workspace(&args.project)
            .with_context(|| format!("resolve project directory {}", args.project.display()))?;
        let intent = read_nonblank("intent", &args.intent)?;
        let mut drafts = BTreeMap::new();
        for (author, path) in &args.drafts {
            drafts.insert(
                author.clone(),
                read_nonblank(&format!("{author} draft"), path)?,
            );
        }

        let home = config::home_dir(env::var_os("HOME")).context("resolve $HOME")?;
        let routes = resolve_routes(&home, &drafts, &args.editor)?;
        let store = Store::new(resolve_state_dir(args.state_dir.as_deref(), &home)?);

        let mut cx = Scope::new(store, &workdir, args.debug);
        cx.set("intent", &intent)?;

        let critic_names: Vec<&str> = routes.critics.keys().map(String::as_str).collect();
        eprintln!(
            "Running peer reviews ({}) in {}",
            critic_names.join(", "),
            workdir.display()
        );
        let reviews = run_peer_reviews(&cx, &routes.critics, &drafts)?;

        cx.set("drafts", &drafts)?;
        cx.set("reviews_by_critic", &reviews)?;

        eprintln!(
            "Running editor interview ({}:{})",
            routes.editor.provider, routes.editor.model
        );
        let interview: Interview = cx
            .child("editor-interview")
            .run_structured(&routes.editor, INTERVIEW)
            .context("editor interview turn failed")?;
        interview.validate()?;

        let mut exchange = Exchange::stdio();
        let answers = if interview.questions.is_empty() {
            eprintln!("No interview questions; skipping caller exchange");
            Vec::new()
        } else {
            eprintln!("Awaiting {} caller answer(s)", interview.questions.len());
            exchange.ask_questions(&interview.briefing, &interview.questions)?
        };

        eprintln!(
            "Synthesizing sprint plan ({}:{})",
            routes.editor.provider, routes.editor.model
        );
        let mut synth = cx.child("editor-synthesis");
        synth.set("interview_briefing", &interview.briefing)?;
        synth.set("interview_answers", &answers)?;
        let sprint: Sprint = synth
            .run_structured(&routes.editor, MERGE)
            .context("editor synthesis turn failed")?;
        sprint.validate()?;

        let markdown = render_markdown(&sprint, &answers);
        let candidate = stage_candidate(&args.destination, &markdown)?;
        eprintln!(
            "Candidate staged at {}; awaiting approval for {}",
            candidate.path.display(),
            args.destination.display()
        );

        if exchange.request_approval(&candidate.path, &args.destination)? {
            publish_candidate(&candidate, &args.destination)?;
            exchange.emit_published(&args.destination)?;
            eprintln!("Published {}", args.destination.display());
            Ok(true)
        } else {
            exchange.emit_declined(&candidate.path)?;
            eprintln!("Declined; candidate left at {}", candidate.path.display());
            Ok(false)
        }
    }

    fn run_peer_reviews(
        cx: &Scope,
        critics: &BTreeMap<String, Selection>,
        drafts: &BTreeMap<String, String>,
    ) -> Result<BTreeMap<String, Review>> {
        peer_reviews(cx, critics, drafts, |lane, route| {
            Ok(lane.run_structured(route, CRITIQUE)?)
        })
    }

    /// Runs every critic's `critique` of its peers' drafts in parallel and
    /// reports every failure, including a panic, by critic.
    fn peer_reviews(
        cx: &Scope,
        critics: &BTreeMap<String, Selection>,
        drafts: &BTreeMap<String, String>,
        critique: impl Fn(&Scope, &Selection) -> Result<Review> + Sync,
    ) -> Result<BTreeMap<String, Review>> {
        let reviews = cx
            .fan_out("reviews", critics)
            .run(|mut lane, (critic, route)| {
                let review = panic::catch_unwind(AssertUnwindSafe(|| -> Result<Review> {
                    let peers: BTreeMap<&str, &str> = drafts
                        .iter()
                        .filter(|(author, _)| *author != critic)
                        .map(|(author, body)| (author.as_str(), body.as_str()))
                        .collect();
                    lane.set("peer_drafts", &peers)?;
                    let review = critique(&lane, route)?;
                    let expected: Vec<&str> = peers.keys().copied().collect();
                    review.validate_peers(critic, &expected)?;
                    Ok(review)
                }))
                .unwrap_or_else(|_| Err(anyhow::anyhow!("review panicked")));
                (critic, review)
            });

        let mut results = BTreeMap::new();
        let mut errors = Vec::new();
        for (critic, review) in reviews {
            match review {
                Ok(review) => {
                    results.insert(critic.clone(), review);
                }
                Err(err) => errors.push(format!("{critic}: {err:#}")),
            }
        }
        if !errors.is_empty() {
            errors.sort();
            bail!("peer review failed:\n  {}", errors.join("\n  "));
        }
        Ok(results)
    }

    fn read_nonblank(label: &str, path: &Path) -> Result<String> {
        let text = fs::read_to_string(path)
            .with_context(|| format!("read {label} from {}", path.display()))?;
        ensure!(
            !text.trim().is_empty(),
            "{label} file {} is empty",
            path.display()
        );
        Ok(text)
    }

    fn resolve_state_dir(flag: Option<&Path>, home: &Path) -> Result<PathBuf> {
        let raw = match flag {
            Some(dir) => dir.to_path_buf(),
            None => match env::var_os("AGENT_STATE_DIR") {
                Some(dir) if !dir.is_empty() => PathBuf::from(dir),
                _ => home.join(".agent"),
            },
        };
        std::path::absolute(&raw).with_context(|| format!("resolve state dir {}", raw.display()))
    }

    fn resolve_routes(
        home: &Path,
        drafts: &BTreeMap<String, String>,
        editor_author: &str,
    ) -> Result<Routes> {
        let config_path = config::config_path(home);
        let cfg = config::load(&config_path)?;
        let caller = selection::detect_caller(|k| env::var(k).ok());

        let mut critics = BTreeMap::new();
        for author in drafts.keys() {
            let role_key = format!("df-sprint-plan/{author}");
            let mut req = Request::default();
            if cfg.roles.contains_key(&role_key) {
                req.role = role_key;
            } else if author == "gemini" {
                req.provider = "agy".to_owned();
            } else {
                req.provider = author.to_owned();
            }
            let selected = selection::resolve(&req, &cfg, caller, &config_path)
                .with_context(|| format!("resolve route for {author}"))?;
            let provider_ok = match author.as_str() {
                "claude" => selected.provider == "claude",
                "codex" => matches!(selected.provider.as_str(), "codex" | "codex-app-server"),
                "gemini" => selected.provider == "agy",
                _ => false,
            };
            ensure!(
                provider_ok,
                "resolved route for {author:?} uses unexpected provider {:?}",
                selected.provider
            );
            selected.check_native()?;
            critics.insert(author.clone(), selected);
        }

        let editor = critics.get(editor_author).cloned().ok_or_else(|| {
            anyhow::anyhow!("missing resolved route for editor {editor_author:?}")
        })?;
        Ok(Routes { critics, editor })
    }

    #[test]
    fn planner_uses_default_and_configured_access() -> Result<()> {
        use agent_harness::selection::Access;

        let home = tempfile::tempdir()?;
        let config_path = config::config_path(home.path());
        fs::create_dir(home.path().join(".agent"))?;
        fs::write(&config_path, config::STARTER_JSON)?;
        let drafts = BTreeMap::from([
            ("claude".into(), String::new()),
            ("codex".into(), String::new()),
        ]);
        let routes = resolve_routes(home.path(), &drafts, "codex")?;
        assert_eq!(routes.editor.access, Access::Full);
        assert_eq!(routes.critics["claude"].access, Access::Full);

        fs::write(
            config_path,
            r#"{
                "access": "read-only",
                "providers": {"claude": "sonnet"},
                "roles": {"df-sprint-plan/codex": {"model": "sol", "access": "workspace"}}
            }"#,
        )?;
        let routes = resolve_routes(home.path(), &drafts, "codex")?;
        assert_eq!(routes.editor.access, Access::Workspace);
        assert_eq!(routes.critics["claude"].access, Access::ReadOnly);
        Ok(())
    }

    #[test]
    fn planner_reports_every_failed_review_by_critic() -> Result<()> {
        use crate::plan::DraftReview;

        let home = tempfile::tempdir()?;
        fs::create_dir(home.path().join(".agent"))?;
        fs::write(config::config_path(home.path()), config::STARTER_JSON)?;
        let drafts = BTreeMap::from([
            ("claude".into(), "claude draft".into()),
            ("codex".into(), "codex draft".into()),
            ("gemini".into(), "gemini draft".into()),
        ]);
        let routes = resolve_routes(home.path(), &drafts, "claude")?;
        let mut cx = Scope::new(Store::new(home.path().join("state")), home.path(), false);
        cx.set("intent", &"Ship it")?;

        let outcome = peer_reviews(&cx, &routes.critics, &drafts, |lane, route| {
            match route.provider.as_str() {
                "claude" => panic!("critic bug"),
                "agy" => anyhow::bail!("turn failed"),
                _ => {
                    assert!(!lane.is_cancelled(), "siblings must not cancel a review");
                    Ok(Review {
                        per_draft: ["claude", "gemini"]
                            .map(|author| DraftReview {
                                author: author.into(),
                                keep: Vec::new(),
                                fix: Vec::new(),
                            })
                            .into(),
                    })
                }
            }
        });
        let Err(err) = outcome else {
            panic!("two critics failed");
        };
        assert_eq!(
            format!("{err:#}"),
            "peer review failed:\n  claude: review panicked\n  gemini: turn failed"
        );
        Ok(())
    }
}
