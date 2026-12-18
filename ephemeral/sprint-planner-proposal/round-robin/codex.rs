// Proposed command body for `agent sprint-plan --project DIR --intent-file FILE [--gemini]`.
// The caller puts the work proposed in its chat into FILE. Stdin stays available for questions.
// Scope, run_prompt, run_structured and ask are proposed harness interfaces.
// Everything about sprints, including on_each_lane, is ordinary command-local Rust.

use agent_harness::workflow::{ask, Scope};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

fn sprint_plan(mut ctx: Scope, args: Args) -> Result<()> {
    let project = Project::open(&args.project)?;
    let seed = read_nonblank(&args.intent_file)?;
    let lanes = project.planning_lanes(args.gemini)?; // Claude + Codex; explicit Gemini opt-in
    let editor = project.editor()?;                   // resolved synthesis role

    eprintln!("Checking planning models");
    on_each_lane(&lanes, |lane| {
        let answer = ctx.run_prompt(lane, "Reply with exactly ok.")?;
        ensure!(answer.trim() == "ok", "{} preflight: {answer}", lane.name);
        Ok(())
    })?;

    let mut files = project.sprint_inputs()?; // instructions, ledger, last 3 sprints, chapter/index paths
    if files.index_is_unspecified() {
        let path = ask("Semantic index entrypoint? Enter its path, or leave empty for none.")?;
        files.use_local_index(&path)?; // resolves a supplied path against the project and checks it
    }
    ctx.set("user intent", &seed)?;
    ctx.set("project references", &files)?;
    let intent: Intent = ctx.run_structured(&editor, ORIENT)?;
    files.check_citations(&intent)?;
    ctx.set("planning brief", &intent)?;

    eprintln!("Drafting independently with {}", lanes.names());
    let drafts = on_each_lane(&lanes, |lane| {
        let text = ctx.run_prompt(lane, DRAFT)?; // fresh, read-only turn
        nonblank(text)
    })?;

    eprintln!("Reviewing peer drafts");
    let reviews = on_each_lane(&lanes, |critic| {
        let mut review = ctx.child(critic.name());
        review.set("drafts to review", drafts.except(critic))?;
        let notes: VecByAuthor = review.run_structured(critic, CRITIQUE)?;
        notes.require_exact_authors(drafts.authors_except(critic))?;
        Ok(notes)
    })?;

    ctx.set("drafts by author", &drafts)?;
    ctx.set("reviews by critic and author", &reviews)?;
    let interview: Interview = ctx.run_structured(&editor, INTERVIEW)?;
    let mut answers = Vec::new();
    for question in interview.questions {
        answers.push((question.clone(), ask(&question)?));
    }
    ctx.set("interview answers", &answers)?;
    let merge: Merge = ctx.run_structured(&editor, MERGE)?;

    // Rust supplies the sprint number and template, renders the index and checks required sections.
    // The preview is an ordinary candidate document readable by the caller until ask returns.
    let preview = project.preview(&seed, &intent, &drafts, &reviews, &answers, &merge)?;
    let reply = ask(&format!("Read {}. Publish this sprint? [yes/no]", preview.plan().display()))?;
    match reply.trim() {
        "yes" => {
            let path = project.publish(preview)?; // new plan, intent, drafts, critiques, notes, ledger/chapter link
            eprintln!("Published {}", path.display());
        }
        "no" => eprintln!("Sprint declined"),
        other => bail!("Expected yes or no, received {other:?}"),
    }
    Ok(())
}

const ORIENT: &str = "Read the project instructions and recent sprint summaries. Follow relevant index routes to source leaves when an index exists. Resolve relevant chapter and code paths. Return a compact brief grounded in the supplied seed, with source citations, success criteria and open decisions.";
const DRAFT: &str = "Use the original intent and cited sources. Independently propose a sprint with ordered file-level tasks, observable acceptance, dependencies, risks and unresolved choices. Return Markdown. Ignore previous drafts of this sprint.";
const CRITIQUE: &str = "For every supplied author, identify what to keep and concrete changes to make. Name the affected task, evidence and consequence. Return one review per supplied author.";
const INTERVIEW: &str = "Compare the drafts and reviews. Ask only questions whose answers change scope, design or acceptance. Put the competing choices and consequences in each question. Omit choices already settled by the seed.";
const MERGE: &str = "Synthesize the proposal in light of the user's answers. Supply the sprint sections, pyramid index entries and merge notes. Attribute findings to their actual critic and draft. Record material rejected suggestions with reasons.";

// Ordinary Serde data owned by the command. Schemars supplies the matching response schema.
// Other records follow this pattern: Intent { citations, chapter, goal, acceptance, decisions },
// VecByAuthor { reviews: Vec<PeerReview> }, Merge { sections, index, decisions, merge_notes }.
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Interview {
    questions: Vec<String>,
}

// Sketch of the one concurrency helper. A scoped thread per lane starts immediately.
// Join every worker before returning; collect in configured order under the lane's identity.
fn on_each_lane<T: Send>(
    lanes: &[Lane],
    work: impl Fn(&Lane) -> Result<T> + Sync,
) -> Result<ByLane<T>> {
    std::thread::scope(|threads| {
        let jobs: Vec<_> = lanes.iter().map(|lane| {
            (lane.id(), threads.spawn(|| work(lane)))
        }).collect();
        let all: Vec<_> = jobs.into_iter().map(|(id, job)| {
            join_result(job).with_context(|| format!("lane {id}")).map(|value| (id, value))
        }).collect();
        all.into_iter().collect()
    })
}

// Optional experiment inside sprint_inputs/orientation: given the seed and a short list of
// chapter summaries, ask Jev which are plausible references. Include their source paths for
// the planner to inspect. With no Jev, pass the same short list to ORIENT. File existence,
// chapter IDs, citations, approval and ledger updates remain local, deterministic checks.
