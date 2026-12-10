//! Compiled sprint planner using `agent_harness::workflow::Scope`.
//!
//! Stdout is strictly JSONL for the foreground caller exchange (`questions`,
//! `approval`, `result`). Progress, debug traces, and error diagnostics go to
//! stderr. Exit codes: 0 published, 2 declined, 1 error.
#![cfg(unix)]

mod args;
mod artifacts;
mod exchange;
mod inputs;
mod parallel;
mod prompts;
mod publish;
mod routes;
mod types;
mod workdir;

use std::collections::BTreeMap;
use std::io::{self, BufReader};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::{Arc, Mutex, PoisonError};

use anyhow::{Context, Result, bail};

use agent_harness::config;
use agent_harness::selection;
use agent_harness::workflow::{Route, Scope, TurnCapture};

use crate::args::{CliArgs, parse_args};
use crate::artifacts::{ArtifactRecorder, RecordedTurn, extract_observed_reads, load_bundle};
use crate::exchange::{Exchange, Outcome};
use crate::inputs::PlanInputs;
use crate::parallel::parallel_map;
use crate::publish::{publish_once, stage_candidate};
use crate::routes::{build_store, resolve_routes};
use crate::types::{
    AnsweredQuestion, Interview, Review, SprintSynthesis, SynthesisBundle, render_markdown,
};
use crate::workdir::{normalize_path, paths_overlap, prepare_scratch_workdir};

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err(err) => {
            eprintln!("error: {err:#}");
            ExitCode::from(1)
        }
    }
}

fn run() -> Result<ExitCode> {
    let args = parse_args(std::env::args())?;

    // Own stdin and stdout for the entire lifetime of the process.
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut exchange = Exchange::new(BufReader::new(stdin.lock()), stdout.lock());

    let home = match &args.home {
        Some(dir) => dir.clone(),
        None => config::home_dir(std::env::var_os("HOME")).context("resolve HOME directory")?,
    };
    let caller = selection::detect_caller(|k| std::env::var(k).ok());

    // Normalize output, artifact, state, and input paths upfront before
    // creating any directories or writing files so overlapping destinations
    // can never be clobbered before explicit approval.
    let output_norm = normalize_path(&args.output)?;
    let artifact_norm = args
        .artifact_dir
        .as_deref()
        .map(normalize_path)
        .transpose()?;
    let state_norm = args.state_dir.as_deref().map(normalize_path).transpose()?;

    if let Some(art) = &artifact_norm
        && paths_overlap(&output_norm, art)
    {
        bail!(
            "--output {} must not overlap --artifact-dir {}",
            args.output.display(),
            art.display()
        );
    }
    if let Some(st) = &state_norm
        && paths_overlap(&output_norm, st)
    {
        bail!(
            "--output {} must not overlap --state-dir {}",
            args.output.display(),
            st.display()
        );
    }

    // Collect every explicit input, output, artifact, and state path so any of
    // them located under `--project` are excluded from the scratch workdir.
    let mut extra_excludes = vec![args.output.clone()];
    if let Some(p) = &args.fixture {
        extra_excludes.push(p.clone());
    }
    if let Some(p) = &args.intent {
        extra_excludes.push(p.clone());
    }
    for (_, p) in &args.drafts {
        extra_excludes.push(p.clone());
    }
    if let Some(p) = &args.synthesize_from {
        extra_excludes.push(p.clone());
    }
    if let Some(p) = &args.artifact_dir {
        extra_excludes.push(p.clone());
    }
    if let Some(p) = &args.state_dir {
        extra_excludes.push(p.clone());
    }

    // Prepare a clean scratch workdir strictly excluding historical plans,
    // drafts, fixture archives, `.git`, harness state, and explicit CLI paths.
    let scratch_temp = tempfile::Builder::new()
        .prefix("sprint-plan-workdir-")
        .tempdir()
        .context("create temporary scratch project directory")?;
    let scratch_workdir =
        prepare_scratch_workdir(&args.project, scratch_temp.path(), &extra_excludes)?;

    // Keep harness session/run state strictly outside the scratch workdir.
    let _state_temp;
    let state_dir: PathBuf = match &state_norm {
        Some(dir) => {
            if paths_overlap(dir, &scratch_workdir) {
                bail!("--state-dir must reside outside the scratch model workdir");
            }
            std::fs::create_dir_all(dir)
                .with_context(|| format!("create state dir {}", dir.display()))?;
            std::fs::canonicalize(dir)
                .with_context(|| format!("canonicalize state dir {}", dir.display()))?
        }
        None => {
            let td = tempfile::Builder::new()
                .prefix("sprint-plan-state-")
                .tempdir()
                .context("create temporary harness state directory")?;
            let path = td.path().to_path_buf();
            _state_temp = Some(td);
            path
        }
    };

    let recorder = match &artifact_norm {
        Some(dir) => {
            if paths_overlap(dir, &scratch_workdir) {
                bail!("--artifact-dir must reside outside the scratch model workdir");
            }
            Some(Arc::new(ArtifactRecorder::create(dir)?))
        }
        None => None,
    };

    let recorded_turns: Arc<Mutex<Vec<RecordedTurn>>> = Arc::new(Mutex::new(Vec::new()));
    let store = build_store(&state_dir, &args.adapters);
    let mut cx = Scope::new(store, &scratch_workdir)
        .with_name("sprint-plan")
        .with_debug(args.debug);

    if let Some(rec) = &recorder {
        let rec_hook = Arc::clone(rec);
        let turns_hook = Arc::clone(&recorded_turns);
        cx = cx.with_turn_hook(Arc::new(move |capture: &TurnCapture| {
            let mut guard = turns_hook.lock().unwrap_or_else(PoisonError::into_inner);
            let idx = guard.len() + 1;
            let prompt_name = format!("{idx:02}-{}", capture.scope);
            let prompt_file = rec_hook
                .write_prompt(&prompt_name, &capture.prompt)
                .unwrap_or_else(|_| String::new());
            let observed_reads =
                extract_observed_reads(&capture.events, capture.run_dir.as_deref());
            guard.push(RecordedTurn {
                stage: capture.scope.clone(),
                lane: capture.route.clone(),
                provider: capture.provider.clone(),
                transport: capture.transport.clone(),
                model: capture.model.clone(),
                mode: capture.mode.clone(),
                workdir: capture.workdir.display().to_string(),
                prompt_file,
                session_id: Some(capture.session_id.clone()),
                run_dir: capture.run_dir.as_ref().map(|p| p.display().to_string()),
                observed_reads,
            });
            let _ = rec_hook.write_turns(&guard);
        }));
    }

    let (editor_route, interview) = if let Some(bundle_path) = &args.synthesize_from {
        eprintln!(
            "Loading captured synthesis bundle from {}",
            bundle_path.display()
        );
        let bundle = load_bundle(bundle_path)?;
        let inputs = PlanInputs::validate(bundle.intent.clone(), bundle.drafts.clone(), None)?;
        bundle.interview.validate()?;
        let authors: Vec<String> = inputs.drafts.iter().map(|d| d.author.clone()).collect();
        for author in &authors {
            let review = bundle.reviews_by_critic.get(author).ok_or_else(|| {
                anyhow::anyhow!("bundle missing peer review for critic {author:?}")
            })?;
            let peers: Vec<String> = authors
                .iter()
                .filter(|other| *other != author)
                .cloned()
                .collect();
            review.validate_targets(author, &peers)?;
        }
        let resolved = resolve_routes(
            &home,
            &authors,
            &args.critic_routes,
            args.editor.as_deref(),
            caller,
        )?;
        if let Some(rec) = &recorder {
            rec.write_routes(&resolved.critics, &resolved.editor)?;
        }
        let drafts_by_author: BTreeMap<String, String> = inputs
            .drafts
            .iter()
            .map(|d| (d.author.clone(), d.markdown.clone()))
            .collect();
        cx.set("intent", &inputs.intent)?;
        cx.set("drafts by author", &drafts_by_author)?;
        cx.set("reviews by critic", &bundle.reviews_by_critic)?;
        let editor_route = Route::plan("editor", resolved.editor)?;
        (editor_route, bundle.interview)
    } else {
        let inputs = load_inputs(&args)?;
        let authors: Vec<String> = inputs.drafts.iter().map(|d| d.author.clone()).collect();
        let resolved = resolve_routes(
            &home,
            &authors,
            &args.critic_routes,
            args.editor.as_deref(),
            caller,
        )?;
        if let Some(rec) = &recorder {
            rec.write_routes(&resolved.critics, &resolved.editor)?;
        }

        // Root scope starts with ONLY the shared brief (intent).
        cx.set("intent", &inputs.intent)?;

        // Phase 1 & 2: Parallel peer critique with strict peer-only child scopes.
        eprintln!(
            "Cross-reviewing drafts across lanes: {}",
            authors.join(", ")
        );
        struct CriticJob {
            peer_drafts: BTreeMap<String, String>,
            peer_ids: Vec<String>,
            route: Route,
        }
        let critic_jobs: Vec<(String, CriticJob)> = inputs
            .drafts
            .iter()
            .map(|critic| {
                let mut peer_drafts = BTreeMap::new();
                let mut peer_ids = Vec::new();
                for other in &inputs.drafts {
                    if other.author != critic.author {
                        peer_drafts.insert(other.author.clone(), other.markdown.clone());
                        peer_ids.push(other.author.clone());
                    }
                }
                let selection = resolved
                    .critics
                    .get(&critic.author)
                    .cloned()
                    .ok_or_else(|| {
                        anyhow::anyhow!("missing resolved route for critic {:?}", critic.author)
                    })?;
                let route = Route::plan(critic.author.clone(), selection)?;
                Ok((
                    critic.author.clone(),
                    CriticJob {
                        peer_drafts,
                        peer_ids,
                        route,
                    },
                ))
            })
            .collect::<Result<Vec<_>>>()?;

        let cx_ref = &cx;
        let reviews_by_critic: BTreeMap<String, Review> =
            parallel_map(&critic_jobs, |critic_id, job| {
                let mut lane = cx_ref.child(format!("critique/{critic_id}"));
                lane.set("peer drafts", &job.peer_drafts)?;
                let review: Review = lane.run_structured(&job.route, prompts::CRITIQUE)?;
                review.validate_targets(critic_id, &job.peer_ids)?;
                Ok(review)
            })?;

        // Only after every critic succeeds does the parent add full drafts + reviews.
        let drafts_by_author: BTreeMap<String, String> = inputs
            .drafts
            .iter()
            .map(|d| (d.author.clone(), d.markdown.clone()))
            .collect();
        cx.set("drafts by author", &drafts_by_author)?;
        cx.set("reviews by critic", &reviews_by_critic)?;

        let editor_route = Route::plan("editor", resolved.editor)?;
        eprintln!(
            "Preparing stakeholder interview with editor ({}/{})",
            editor_route.selection.provider, editor_route.selection.model
        );
        let interview: Interview = cx
            .child("interview")
            .run_structured(&editor_route, prompts::INTERVIEW)?;
        interview.validate()?;

        if let Some(rec) = &recorder {
            let bundle = SynthesisBundle {
                intent: inputs.intent,
                drafts: inputs.drafts,
                reviews_by_critic,
                interview: interview.clone(),
            };
            rec.write_bundle(&bundle)?;
        }

        (editor_route, interview)
    };

    // Phase 3: Foreground JSONL interview exchange (skipped when empty).
    let numbered = interview.numbered_questions();
    let answers_map = exchange.ask_all(&interview.briefing, &numbered)?;
    let answered: Vec<AnsweredQuestion> = numbered
        .into_iter()
        .map(|(id, question)| {
            let answer = answers_map.get(&id).cloned().unwrap_or_default();
            AnsweredQuestion {
                id,
                question,
                answer,
            }
        })
        .collect();

    // Fresh synthesis turn receiving briefing, questions, and answers.
    eprintln!(
        "Synthesizing sprint plan with editor ({}/{})",
        editor_route.selection.provider, editor_route.selection.model
    );
    let mut synth_scope = cx.child("synthesis");
    synth_scope.set("interview briefing", &interview.briefing)?;
    synth_scope.set("interview questions and answers", &answered)?;
    let synthesis: SprintSynthesis = synth_scope.run_structured(&editor_route, prompts::MERGE)?;

    let rendered = render_markdown(&synthesis, &answered)?;
    let offered_bytes = rendered.into_bytes();

    // Persist candidate on the destination filesystem and flush approval request.
    let staged = stage_candidate(&args.output, offered_bytes)?;
    eprintln!(
        "Candidate written to {}; awaiting approval",
        staged.path.display()
    );

    let approved = match exchange.request_approval(&staged.path, &args.output) {
        Ok(decision) => decision,
        Err(err) => {
            eprintln!(
                "error: approval failed ({err:#}); candidate retained at {}",
                staged.path.display()
            );
            return Ok(ExitCode::from(1));
        }
    };

    // Phase 4: Publish once (0), decline (2), or error preserving candidate (1).
    if !approved {
        exchange.emit_result(Outcome::Declined {
            candidate: &staged.path,
        })?;
        return Ok(ExitCode::from(2));
    }

    if let Err(err) = publish_once(&args.output, &staged) {
        eprintln!(
            "error: {err:#}; candidate retained at {}",
            staged.path.display()
        );
        return Ok(ExitCode::from(1));
    }

    exchange.emit_result(Outcome::Published { plan: &args.output })?;
    Ok(ExitCode::SUCCESS)
}

fn load_inputs(args: &CliArgs) -> Result<PlanInputs> {
    if let Some(fixture_dir) = &args.fixture {
        PlanInputs::load_fixture(fixture_dir, args.include_gemini)
    } else if let Some(intent_path) = &args.intent {
        PlanInputs::load_files(intent_path, &args.drafts)
    } else {
        bail!("no input fixture or intent/draft files provided");
    }
}
