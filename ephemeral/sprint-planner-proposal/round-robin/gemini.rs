//! `sprint-plan`: single-process multi-agent sprint planner replacing `df-sprint-plan`.
//! CLI: `agent sprint-plan [--gemini] [--chapter CHAPTER-XXXX] "<seed>"`
//! Caller I/O (coding agent): progress/briefings -> stderr (`eprintln!`); questions/approval ->
//!   stdout (`ask`: write 1 line, flush, read 1 stdin line). Single process; dies = start over.
//! Deliverables: `docs/SEMANTIC-INDEX.md`, `docs/sprints/drafts/SPRINT-NNN-{INTENT,MERGE-NOTES}.md`,
//!   `drafts/SPRINT-NNN-{CLAUDE,CODEX[,GEMINI]}-{DRAFT,CRITIQUE}.md`, `docs/sprints/SPRINT-NNN.md`,
//!   and synced `docs/sprints/ledger.yaml` (authoritative) + `docs/chapters/ledger.yaml` `sprint_ids`.
//! Seam — `agent_harness`: layered `models.yaml` resolution; provider routes (`agent --mode plan`,
//!   `codex` read-only `ultra` fallback, `agy` JSON `status=SUCCESS`); parallel `preflight`; Arc-backed
//!   lexical `Scope::set` prompt context + internal dev trace on `set`/primitive ops (no public event
//!   bus); `Mode::Plan` `text` & Serde/Schemars `structured<T>`; optional `jev::choice` [HYPOTHETICAL].
//!   Command: lane opt-in, deterministic repo/index/ledger I/O, outside-checkout staging & substance
//!   gates, peer-only critique isolation, concrete prompts/templates, and caller approval gate.

use agent_harness::{jev, Harness, Lane, Mode, Role, Scope}; // `jev::choice` is HYPOTHETICAL
use anyhow::{ensure, Context, Result};
use schemars::JsonSchema;
use serde::Deserialize;
use std::{fs, io::{self, BufRead, Write}, path::{Path, PathBuf}};

pub struct PlanArgs {
    pub workdir: PathBuf,
    pub seed: String,
    pub gemini: bool,            // Default lanes: Claude + Codex; Gemini requires explicit --gemini
    pub chapter: Option<String>, // Optional explicit CHAPTER-XXXX link
}
pub struct PlanResult {
    pub sprint_id: String,
    pub sprint_doc: PathBuf,
    pub chapter_id: Option<String>,
    pub lanes: Vec<Lane>,
    pub artifacts: Vec<PathBuf>,
}
#[derive(Deserialize, JsonSchema)]
struct Pyramid { l0: String, l1: Vec<String>, l2: Vec<String> }
#[derive(Deserialize, JsonSchema)]
struct IntentSpec {
    title: String, pyramid: Pyramid, orientation_and_prior_art: Vec<String>,
    codebase_areas: Vec<String>, constraints_and_criteria: Vec<String>, open_questions: Vec<String>,
}
#[derive(Deserialize, JsonSchema)]
struct InterviewPrep { briefing: String, questions: Vec<String> } // 2..=4 targeted questions
#[derive(Deserialize, JsonSchema)]
struct Synthesis { title: String, pyramid: Pyramid, merge_notes_md: String, sprint_body_md: String }

pub fn run(args: PlanArgs) -> Result<PlanResult> {
    let mut lanes = vec![Lane::Claude, Lane::Codex];
    if args.gemini { lanes.push(Lane::Gemini); } // Model overrides in models.yaml never enable Gemini
    let harness = Harness::from_project(&args.workdir)?;
    eprintln!("[sprint-plan] 0/6 preflight: {lanes:?}");
    harness.preflight(&lanes).context("lane preflight failed; fix CLI auth/model/effort")?;

    eprintln!("[sprint-plan] 1/6 orient");
    let (num, recent_pyramids) = scan_sprints(&args.workdir)?; // Next NNN + last 3 Pyramid Indexes
    let sprint_id = format!("SPRINT-{num:03}");
    let sem_index = ensure_semantic_index(&args.workdir, num == 1, ask)?;
    let root = harness.scope("sprint-plan").set("sprint_id", &sprint_id).set("seed", &args.seed)
        .set("lanes", format!("{lanes:?}")).set("repo_rules", read_repo_instructions(&args.workdir))
        .set("recent_sprints", &recent_pyramids).set("semantic_index", &sem_index.prompt_view);
    let chapter = select_chapter(&args, &root)?;
    let scope = root.set("chapter", chapter.as_ref().map_or("none", |c| c.summary.as_str()));

    eprintln!("[sprint-plan] 2/6 intent ({sprint_id})");
    let spec: IntentSpec = scope.child("intent").structured(Role::Main, Mode::Plan,
        "Inspect relevant codebase modules. When `semantic_index` is Available, read its entrypoint, \
         follow routes to leaf citations, and `rg` targeted token-cache paths. Synthesize orientation, \
         prior art, reversible L0/L1/L2 Pyramid Index, codebase areas, criteria, and open questions.")?;
    let drafts_dir = args.workdir.join("docs/sprints/drafts");
    fs::create_dir_all(&drafts_dir)?;
    let (intent_path, intent_md) = write_intent(&drafts_dir, &sprint_id, &args.seed, &lanes, &sem_index, chapter.as_ref(), &spec)?;
    let scope = scope.set("intent_md", &intent_md);

    eprintln!("[sprint-plan] 3/6 draft ({lanes:?})");
    let drafts = scope.parallel(&lanes, |lane, s| s.child("draft").text(Role::Lane(lane), Mode::Plan,
        "Read `intent_md`, follow chapter and semantic-index citations into the token cache, and inspect \
         project files. Form an independent plan without reading peer or prior drafts. Output Markdown: \
         ## Overview, ## Use Cases, ## Architecture, ## Implementation Plan (phases, files, tasks), \
         ## Files Summary, ## Definition of Done, ## Risks & Mitigations, ## Dependencies, ## Open Questions."))?;
    let draft_paths = publish_gated(&drafts_dir, &sprint_id, "DRAFT", &lanes, &drafts, |_, md| {
        ["## Overview", "## Architecture", "## Implementation Plan", "## Files Summary", "## Definition of Done"].into_iter().all(|h| md.contains(h))
    })?;

    eprintln!("[sprint-plan] 4/6 critique");
    let critiques = scope.parallel(&lanes, |critic, s| s.child("critique")
        .set("peer_drafts", format_peers(critic, &lanes, &drafts))
        .text(Role::Lane(critic), Mode::Plan,
            "Critique each peer draft in `peer_drafts` against `intent_md` on architecture, completeness, \
             sequencing, risks, feasibility, and Definition of Done. Output Markdown naming each peer lane \
             with substantive `### Keep` and `### Fix` assessments."))?;
    let critique_paths = publish_gated(&drafts_dir, &sprint_id, "CRITIQUE", &lanes, &critiques, |c, md| {
        lanes.iter().filter(|&&l| l != c).all(|p| md.contains(p.name())) && md.contains("### Keep") && md.contains("### Fix")
    })?;

    eprintln!("[sprint-plan] 5/6 interview");
    let review = scope.child("review").set("drafts", join_by_lane(&lanes, &drafts)).set("critiques", join_by_lane(&lanes, &critiques));
    let prep: InterviewPrep = review.structured(Role::Main, Mode::Plan,
        "Summarize draft divergences, genuine critique agreements, and open tensions; propose 2 to 4 \
         direct questions covering approach preference, scope boundaries, and technical trade-offs.")?;
    ensure!(prep.questions.len() >= 2, "interview prep produced fewer than 2 questions");
    eprintln!("{}", prep.briefing);
    let qa: Vec<_> = prep.questions.iter().take(4).map(|q| Ok((q, ask(q)?))).collect::<Result<_>>()?;

    eprintln!("[sprint-plan] 6/6 merge & approval");
    let merged: Synthesis = review.set("interview_qa", format!("{qa:?}")).structured(Role::Main, Mode::Plan,
        "Synthesize Merge Notes and the final Sprint body (Overview..Open Questions). Omit Gemini strengths \
         if disabled; in 2-lane runs distinguish independent draft convergence from single-peer critiques. \
         Apply accepted critiques and `interview_qa`, and justify rejected critiques.")?;
    let (notes_path, sprint_doc) = write_merged(&args.workdir, &sprint_id, &merged, chapter.as_ref())?;
    let ans = ask(&format!("Approve {sprint_id} ({} — {})? [y/N]:", sprint_doc.display(), merged.pyramid.l0))?;
    ensure!(matches!(ans.to_ascii_lowercase().as_str(), "y" | "yes"), "sprint plan rejected; ledgers untouched");
    sync_ledgers(&args.workdir, &sprint_id, &merged.title, chapter.as_ref().map(|c| c.id.as_str()))?;
    let artifacts = [vec![intent_path, notes_path, sprint_doc.clone()], draft_paths, critique_paths].concat();
    Ok(PlanResult { sprint_id, sprint_doc, chapter_id: chapter.map(|c| c.id), lanes, artifacts })
}

fn ask(question: &str) -> Result<String> {
    let (mut out, mut line) = (io::stdout().lock(), String::new());
    write!(out, "{question} ")?; out.flush()?;
    io::stdin().lock().read_line(&mut line)?;
    Ok(line.trim().to_owned())
}

fn select_chapter(args: &PlanArgs, scope: &Scope) -> Result<Option<ChapterCtx>> {
    let active = load_active_chapters(&args.workdir)?; // docs/chapters/ledger.yaml; empty if absent
    if let Some(id) = &args.chapter { return active.into_iter().find(|c| &c.id == id).map(Some).context("unknown --chapter"); }
    if let Some(c) = active.iter().find(|c| args.seed.contains(&c.id)) { return Ok(Some(c.clone())); }
    if active.is_empty() { return Ok(None); }
    // HYPOTHETICAL jev::choice over closed candidates; returns Ok(None) when Jev is unavailable.
    let opts: Vec<_> = std::iter::once("NONE".into()).chain(active.iter().map(ChapterCtx::label)).collect();
    let pick = jev::choice(scope, "Select active chapter clearly aligned with `seed`, or NONE.", &opts)?;
    Ok(pick.and_then(|i| i.checked_sub(1)).and_then(|i| active.into_iter().nth(i)))
}

fn publish_gated(
    dir: &Path, id: &str, kind: &str, lanes: &[Lane], outs: &[String], ok: impl Fn(Lane, &str) -> bool,
) -> Result<Vec<PathBuf>> {
    let stage = tempfile::tempdir()?; // Outside checkout; pre-existing files cannot satisfy gate
    let staged = lanes.iter().zip(outs).map(|(&lane, md)| -> Result<_> {
        ensure!(!md.trim().is_empty() && ok(lane, md), "{kind} substance gate failed for {lane:?}");
        let name = format!("{id}-{}-{kind}.md", lane.name());
        let tmp = stage.path().join(&name);
        fs::write(&tmp, md)?;
        Ok((tmp, dir.join(name)))
    }).collect::<Result<Vec<_>>>()?;
    staged.into_iter().map(|(tmp, dst)| { fs::copy(tmp, &dst)?; Ok(dst) }).collect()
}

// Deterministic command helpers: scan_sprints (next NNN + last 3 Pyramid Indexes); ensure_semantic_index
// (reads docs/SEMANTIC-INDEX.md; on sprint 001 asks cache remote/path/scope + index entrypoint via `ask`
// and renders git/rclone/s3 sync command; otherwise writes `Status: Not configured` stub when absent);
// write_intent & write_merged (render canonical Markdown headers, Pyramid Index, and optional Chapter line);
// format_peers (joins only `lane != critic` drafts); sync_ledgers (updates sprints & chapters ledger.yaml).
