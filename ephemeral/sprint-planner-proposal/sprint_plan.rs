//! Proposed body of `agent sprint-plan --project DIR --intent-file FILE [--gemini] [--debug]`.
//! The calling agent supplies intent from its conversation. The workflow owns stdin until it exits.
//! This is a sketch of the desired public API. Repo, Roles, parallel and the response types are local
//! to the subcommand. A model denotes a resolved route, including workdir, plan mode and effort.

use agent_harness::workflow::{Scope, ask_all, exchange}; // proposed JSONL caller I/O
use anyhow::{Result, ensure};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::path::{Path, PathBuf};

fn sprint_plan(args: Args) -> Result<Outcome> {
    let repo = Repo::open(&args.project)?;
    let seed = read_nonblank(&args.intent_file)?;
    let roles = repo.planning_roles(args.gemini)?; // Claude + Codex, optionally Gemini, and an editor
    let mut cx = Scope::new(repo.root(), args.debug);

    preflight(&cx, &roles)?;
    let sources = planning_sources(&repo, &seed, args.jev.as_ref())?;
    cx.set("user intent", &seed)?;
    cx.set("project references", &sources)?;
    let brief: Brief = cx.run_structured(&roles.editor, ORIENT)?;
    sources.check_references(&brief)?;
    cx.set("brief", &brief)?;

    let drafts = draft_independently(&cx, &roles.planners)?;
    let critiques = critique_peers(&cx, &roles.planners, &drafts)?;
    cx.set("drafts by author", &drafts)?;
    cx.set("reviews by critic", &critiques)?;
    let interview: Interview = cx.run_structured(&roles.editor, INTERVIEW)?;
    let answers = interview.ask_caller()?;
    cx.set("interview answers", &answers)?;

    let merged: Sprint = cx.run_structured(&roles.editor, MERGE)?;
    let id = repo.next_sprint_id()?; // numeric max of existing sprint documents and ledger IDs + 1
    let packet = render_sprint(id, &seed, &brief, &drafts, &critiques, &answers, merged)?;
    let candidate = write_candidate(&repo, &packet)?;
    let destination = repo.root().join(&packet.plan_path);
    let approval: Approval = exchange(json!({
        "type": "approval", "candidate": &candidate, "destination": &destination
    }))?;
    if approval.approved {
        publish(&repo, &packet, &candidate, &destination)?;
        Ok(Outcome::Published { plan: destination })
    } else {
        Ok(Outcome::Declined { candidate })
    }
}

// Helpers below are part of the sprint command. Jev is an optional local experiment.
fn preflight(cx: &Scope, roles: &Roles) -> Result<()> {
    eprintln!("Checking {}", roles.route_names());
    parallel(roles.distinct_routes(), |model| {
        let reply = cx.run_prompt(model, "Reply with exactly ok.")?;
        ensure!(
            reply.trim() == "ok",
            "{} preflight returned {reply:?}",
            model.name()
        );
        Ok(())
    })?;
    Ok(())
}

fn draft_independently(cx: &Scope, planners: &Lanes) -> Result<ByLane<Draft>> {
    eprintln!("Drafting with {}", planners.names());
    parallel(planners, |author| {
        let draft: Draft = cx.child(author.id()).run_structured(author, DRAFT)?;
        draft.check()?;
        Ok(draft)
    })
}

fn critique_peers(cx: &Scope, planners: &Lanes, drafts: &ByLane<Draft>) -> Result<ByLane<Review>> {
    eprintln!("Cross-reviewing the drafts");
    parallel(planners, |critic| {
        let peers = drafts.except(critic.id());
        let mut lane = cx.child(critic.id());
        lane.set("peer drafts", &peers)?;
        let review: Review = lane.run_structured(critic, CRITIQUE)?;
        review.require_one_per(peers.keys())?;
        Ok(review)
    })
}

fn planning_sources(repo: &Repo, seed: &str, jev: Option<&Jev>) -> Result<Sources> {
    let mut sources = repo.read_context(3)?; // instructions, ledger, recent sprint indexes, reference paths
    if sources.index.is_unspecified() {
        let answers = ask_all(
            "",
            &[(
                "index",
                "Semantic index entrypoint? Enter a path, or leave empty for none.",
            )],
        )?;
        sources.index = repo.resolve_local_index(&answers["index"])?;
    }
    let active = repo.active_chapter_summaries()?;
    sources.chapter_candidates = match repo.chapter_named_in(seed, &active)? {
        Some(named) => vec![named],
        None => shortlist_chapters(jev, seed, active),
    };
    Ok(sources)
}

fn shortlist_chapters(jev: Option<&Jev>, seed: &str, chapters: Vec<Chapter>) -> Vec<Chapter> {
    // Hypothetical Jev Choice over supplied IDs and "none". A confident match lets the editor
    // inspect a single candidate. The editor still grounds any chapter link in its source.
    // With no judge, an ambiguous result, or an unknown ID, send the ordinary candidate list.
    if chapters.len() > 1 {
        if let Some(id) = jev.and_then(|j| j.suggest_chapter(seed, &chapters)) {
            if let Some(chapter) = chapters.iter().find(|c| c.id == id) {
                return vec![chapter.clone()];
            }
        }
    }
    chapters
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Approval {
    approved: bool,
}

fn write_candidate(repo: &Repo, packet: &SprintPacket) -> Result<PathBuf> {
    let tmp = repo.root().join("tmp");
    std::fs::create_dir_all(&tmp)?;
    let dir = tempfile::Builder::new()
        .prefix("sprint-plan-")
        .tempdir_in(tmp)?
        .keep();
    let candidate = dir.join(format!("{}-proposed.md", packet.id)); // e.g. SPRINT-0001-proposed.md
    std::fs::write(&candidate, &packet.plan_bytes)?;
    Ok(candidate)
}

fn publish(repo: &Repo, packet: &SprintPacket, candidate: &Path, destination: &Path) -> Result<()> {
    repo.ensure_id_available(&packet.id)?;
    // rename_new creates the parent directory and moves the reviewed file without replacing a sprint.
    repo.rename_new(candidate, destination)?;
    for doc in &packet.supporting_documents {
        repo.write_new(&doc.relative_path, &doc.bytes)?;
    }
    repo.sprints()
        .add_planned(&packet.id, &packet.title, packet.chapter.as_ref())?;
    if let Some(chapter) = &packet.chapter {
        repo.chapters().link_sprint(chapter, &packet.id)?;
    }
    Ok(())
}

#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Draft {
    approach: String,
    tasks: Vec<String>,
    acceptance_checks: Vec<String>,
    risks_and_dependencies: Vec<String>,
    open_questions: Vec<String>,
}

impl Draft {
    fn check(&self) -> Result<()> {
        ensure!(!self.approach.trim().is_empty(), "Missing approach");
        for items in [&self.tasks, &self.acceptance_checks] {
            ensure!(
                !items.is_empty() && items.iter().all(|s| !s.trim().is_empty()),
                "Draft needs concrete tasks and acceptance checks"
            );
        }
        Ok(())
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Interview {
    briefing: String,
    questions: Vec<String>,
}

impl Interview {
    fn ask_caller(&self) -> Result<Vec<(String, String)>> {
        ensure!(self.questions.len() <= 4, "Too many interview questions");
        if self.questions.is_empty() {
            return Ok(Vec::new());
        }
        let questions: Vec<_> = self
            .questions
            .iter()
            .enumerate()
            .map(|(i, text)| (format!("q{}", i + 1), text.as_str()))
            .collect();
        let answers = ask_all(&self.briefing, &questions)?;
        Ok(questions
            .into_iter()
            .map(|(id, text)| (text.to_owned(), answers[&id].clone()))
            .collect())
    }
}

#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Review {
    per_draft: Vec<DraftReview>, // { author, keep: Vec<String>, fix: Vec<String> }
}
// require_one_per checks actual IDs, count and uniqueness. An empty fix list is legitimate.
// Reviewers receive only this invocation's peer drafts. All turns are fresh and read-only.
// parallel is a command-local scoped-thread map: bind the lane at launch, join all threads,
// collect results under their lane IDs and return a labeled error if any lane failed.

const ORIENT: &str = "Use the seed as the authority. Inspect project instructions, recent sprint indexes and relevant code. Follow an available semantic index to source leaves. Return a short brief with success criteria, source paths, open decisions and an applicable active chapter if supported.";
const DRAFT: &str = "Read the brief and cited evidence. Independently propose ordered implementation tasks with files, acceptance checks, risks and dependencies. Leave open stakeholder decisions explicit. Give each task its affected files and each acceptance check an observable outcome. Ignore earlier drafts of this sprint.";
const CRITIQUE: &str = "For each supplied peer draft, identify what to keep and what to fix. Tie findings to a task, evidence and consequence. Return one record per author.";
const INTERVIEW: &str = "Brief the caller on consequential differences and their tradeoffs. Ask up to four focused questions that could change the sprint. Omit decisions the user has already made; an empty list is valid.";
const MERGE: &str = "Write the sprint sections using the original seed, evidence, drafts, critiques and answers. Give concrete files, ordered tasks and observable acceptance. Include a short pyramid summary and merge notes explaining material accepted and rejected suggestions. Attribute each critique to its actual reviewer and target.";

// Remaining command types are sketched by their contracts.
// Brief = title, success criteria, cited project/cache paths, optional chapter ID, open decisions.
// Sources::check_references resolves cited paths and checks chapter membership against the ledger.
// Sprint = overview, use cases, architecture, ordered tasks, files, definition of done, risks,
// dependencies, open questions, index entries and merge notes. render_sprint checks required content
// and supplies numbering, headings, chapter, index anchors and filenames. Model text supplies prose.
// SprintPacket holds the rendered plan bytes, canonical relative path and supporting documents.
// Repo::sprints preserves the existing YAML or TSV format.
// exchange writes one compact JSON object plus newline to stdout, flushes and reads one JSON
// object line from stdin. EOF or malformed input ends the command. There is one outstanding request.
// ask_all sends {type:"questions", briefing, questions:[{id,text}, ...]} in one exchange and
// accepts {answers:{id:string, ...}} with exactly the requested keys. An empty string is an answer.
// The CLI prints one final JSONL result with status "published" and plan, or "declined" and candidate.
// Exit codes: 0 published, 2 declined, 1 error. Progress, debug details and errors go to stderr.
