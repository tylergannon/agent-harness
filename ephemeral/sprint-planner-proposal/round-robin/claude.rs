//! agent sprint-plan [--gemini] [--gemini-model M] [--project DIR] <seed prompt>
//!
//! DESIGN SPECIMEN, not built. Everything under `agent_harness::flow` is PROPOSED API.
//! You get: docs/sprints/SPRINT-NNN.md, plus drafts/SPRINT-NNN-{INTENT,<LANE>-DRAFT,<LANE>-CRITIQUE,MERGE-NOTES}.md.
//! stdout: interview briefing, 2-4 questions, an approval question (each flushed, one stdin line read), then
//!         a last line `approved docs/sprints/SPRINT-NNN.md`. stderr: progress. Exit 0 approved, 1 otherwise.
//! One process, no resume: any `?` ends the run and you start over. A phase publishes only after every lane passed.
//!
//! HARNESS (proposed)                                   | COMMAND (this file)
//! Run::open   models.yaml layering, optional trace     | phase order, sprint numbering, paths, templates
//! Lane::plan / plan_as::<T>  fresh read-only turn,     | what each prompt says and which values it sees
//!             typed reply validated against schemars   | publishing, ledger, questions, approval loop
//! Cx          scoped named values rendered as tagged blocks ahead of the prompt; clone = child scope
//! all         one thread per lane; Err names lane, provider, model, diagnostic if ANY lane fails
//! jev::choice bounded semantic pick among known candidates; None when no judge is configured
//! Trace: AGENT_HARNESS_TRACE=<file> makes Cx::set and every lane result append there. No event API.
use agent_harness::flow::{all, jev, Cx, Lane, Run};
use anyhow::{bail, ensure, Result};
use std::{fs, io::{self, BufRead, Write}};

#[derive(clap::Parser)]
struct Args { #[arg(long)] gemini: bool, #[arg(long)] gemini_model: Option<String>,
              #[arg(long, default_value = ".")] project: std::path::PathBuf, seed: String }

#[derive(serde::Deserialize, schemars::JsonSchema)]
struct Orientation { title: String, /** 3-5 bullets */ summary: Vec<String>, semantic_prior_art: String,
    /** only if an active chapter clearly fits */ chapter: Option<Chapter>, code_areas: Vec<String>,
    constraints: Vec<String>, success_criteria: Vec<String>, open_questions: Vec<String>,
    /** one sentence */ l0: String, /** 3-5 bullets */ l1: Vec<String> }
#[derive(serde::Deserialize, schemars::JsonSchema)]
struct Chapter { /** e.g. CHAPTER-0003 */ id: String, title: String, acceptance_criteria: Vec<String> }
#[derive(serde::Deserialize, schemars::JsonSchema)]
struct Interview { /** draft differences, critique consensus, open tensions */ briefing: String, questions: Vec<String> }
#[derive(serde::Deserialize, schemars::JsonSchema)]
struct Merged { merge_notes_md: String, sprint_md: String }

const ORIENT: &str = "Orient a sprint plan for <seed>. Read AGENTS.md/CLAUDE.md, the <recent_sprints> (Pyramid Index \
first), and code related to the seed. If <semantic_index> says Status: Available, read its entrypoint, follow one \
relevant route, open leaf citations, and report them as semantic_prior_art; otherwise say none is configured. Pick a \
chapter from <chapter_ledger> only if it is active and named by or clearly aligned with the seed. Do not plan yet.";
const DRAFT: &str = "Read <intent> and everything it references, the project instructions, and recent sprint plans. \
Write your own sprint plan; do not read other drafts of this sprint. Raw Markdown with: Overview, Use Cases, \
Architecture, Implementation Plan (phases, files, tasks), Files Summary, Definition of Done, Risks & Mitigations, \
Dependencies, Open Questions.";
const CRITIQUE: &str = "Critique each peer draft against <intent>: architecture, completeness, sequencing, risks, \
feasibility, definition of done. Verify claims against the code. Per draft, raw Markdown: Keep (with reasons) and \
Fix (specific, actionable). No praise without evidence.";
const INTERVIEW: &str = "From the drafts and critiques, brief the planner: key differences, consensus strengths and \
weaknesses, unresolved tensions. Then 2-4 questions that would change the merge: direction, scope, priorities, \
technical choices where drafts diverge. Each question answerable in one line.";
const MERGE: &str = "Synthesize the final sprint. merge_notes_md: Planning Lanes, <Lane> Draft Strengths per lane, \
Consensus Themes, Valid Critiques Accepted, Critiques Rejected (with reasoning), Interview Refinements Applied, \
Final Decisions. Each critique covers only peer drafts, so never claim several agents reviewed the same draft. \
sprint_md: '# Sprint <sprint>: Title', 'Chapter:' line only if <chapter> is set, Pyramid Index (L0 sentence, L1 3-5 \
bullets, L2 section pointers), then the nine draft sections. Honor <interview>, and <requested_changes> if present.";
const SECTIONS: [&str; 5] = ["## Pyramid Index", "## Implementation Plan", "## Definition of Done", "## Risks", "## Open Questions"];

fn main() -> Result<()> {
    let args = <Args as clap::Parser>::parse();
    let run = Run::open(&args.project)?;
    let mut lanes: Vec<Lane> = vec![run.lane("claude")?, run.lane("codex")?];
    if args.gemini { lanes.push(run.lane("gemini")?.model(args.gemini_model.as_deref())); } // a model alone never enables it
    let (main, names) = (run.main_lane()?, lanes.iter().map(Lane::name).collect::<Vec<_>>().join(", "));

    eprintln!("[0/6] preflight: {names}");
    all(&lanes, |l| { let r = l.plan(&Cx::new(), "Reply with exactly: ok")?; ensure!(r.trim() == "ok", "said {r:?}"); Ok(()) })?;

    eprintln!("[1/6] orient");
    let (docs, sprints) = (args.project.join("docs"), args.project.join("docs/sprints"));
    let drafts = sprints.join("drafts");
    let existing = existing_sprints(&sprints)?; // sorted (number, path) for SPRINT-*.md; empty on first sprint
    let id = format!("SPRINT-{:03}", existing.last().map_or(1, |(n, _)| n + 1));
    let index = docs.join("SEMANTIC-INDEX.md");
    if !index.exists() { fs::create_dir_all(&docs)?; fs::write(&index, NOT_CONFIGURED)?; } // skill's "Not configured" template
    let recent: Vec<_> = existing.iter().rev().take(3).map(|(_, p)| p).collect();
    let cx = Cx::new().set("seed", &args.seed).set("sprint", &id).set("lanes", &names)
        .file("semantic_index", &index).files("recent_sprints", &recent)
        .file_if_exists("chapter_ledger", docs.join("chapters/ledger.yaml")).set("ledger_stats", &ledger(&args, &["stats"])?);
    let o: Orientation = main.plan_as(&cx, ORIENT)?;

    eprintln!("[2/6] intent: {id} {}", o.title);
    let intent = render_intent(&id, &args.seed, &names, &o); // fills the skill's INTENT.md template, no model call
    fs::create_dir_all(&drafts)?;
    fs::write(drafts.join(format!("{id}-INTENT.md")), &intent)?;
    let cx = cx.set("intent", &intent).set_opt("chapter", o.chapter.as_ref().map(|c| format!("{} - {}", c.id, c.title)));

    eprintln!("[3/6] draft: {names}");
    let draft_md = all(&lanes, |l| nonblank(l.plan(&cx, DRAFT)?))?; // gate: nothing is written unless all lanes pass
    for (l, md) in lanes.iter().zip(&draft_md) { fs::write(drafts.join(format!("{id}-{}-DRAFT.md", l.name().to_uppercase())), md)?; }

    eprintln!("[4/6] critique: {names}");
    let critique_md = all(&lanes, |me| {
        let peers = lanes.iter().zip(&draft_md).filter(|(p, _)| p.name() != me.name())
            .fold(cx.clone(), |c, (p, md)| c.set(&format!("draft_by_{}", p.name()), md)); // own draft stays out of scope
        nonblank(me.plan(&peers, CRITIQUE)?)
    })?;
    for (l, md) in lanes.iter().zip(&critique_md) { fs::write(drafts.join(format!("{id}-{}-CRITIQUE.md", l.name().to_uppercase())), md)?; }

    eprintln!("[5/6] interview");
    let mut cx = lanes.iter().zip(draft_md.iter().zip(&critique_md)).fold(cx, |c, (l, (d, k))|
        c.set(&format!("draft_by_{}", l.name()), d).set(&format!("critique_by_{}", l.name()), k));
    let iv: Interview = main.plan_as(&cx, INTERVIEW)?;
    ensure!((2..=4).contains(&iv.questions.len()), "interview needs 2-4 questions, got {}", iv.questions.len());
    println!("{}", iv.briefing);
    let mut answers = String::new();
    for q in &iv.questions { answers += &format!("Q: {q}\nA: {}\n", ask(q)?); }
    cx = cx.set("interview", &answers);

    let sprint_path = sprints.join(format!("{id}.md"));
    for round in 1..=3 {
        eprintln!("[6/6] merge, round {round}");
        let m: Merged = main.plan_as(&cx, MERGE)?;
        for s in SECTIONS { ensure!(m.sprint_md.contains(s), "merged sprint is missing {s}"); }
        fs::write(drafts.join(format!("{id}-MERGE-NOTES.md")), &m.merge_notes_md)?;
        fs::write(&sprint_path, &m.sprint_md)?;
        let reply = ask(&format!("Wrote {}. Reply `approve`, `reject`, or describe the changes you want.", sprint_path.display()))?;
        let verdict = match reply.trim().to_lowercase().as_str() {
            "approve" => Some(0), "reject" => Some(1), // exact words need no judge
            _ => jev::choice("Is the planner approving, rejecting, or requesting changes?", &reply,
                             &["approves as written", "rejects the plan", "requests changes"]), // None if Jev is unavailable
        };
        match verdict {
            Some(0) => {
                ledger(&args, &["sync"])?;
                if let Some(c) = &o.chapter { ledger(&args, &["set-chapter", &id, &c.id])?; }
                println!("approved {}", sprint_path.display());
                return Ok(());
            }
            Some(1) => { fs::remove_file(&sprint_path)?; bail!("{id} rejected; drafts kept in {}", drafts.display()) }
            _ => cx = cx.set("previous_sprint_md", &m.sprint_md).set("requested_changes", &reply), // never approve on a guess
        }
    }
    fs::remove_file(&sprint_path)?; // an unapproved file must not take the next sprint number
    bail!("{id} not approved after 3 merge rounds; drafts kept in {}", drafts.display())
}

fn ask(question: &str) -> Result<String> {
    println!("{question}");
    io::stdout().flush()?;
    let mut line = String::new();
    ensure!(io::stdin().lock().read_line(&mut line)? > 0, "stdin closed while waiting for an answer");
    Ok(line.trim().to_string())
}

fn nonblank(md: String) -> Result<String> { ensure!(!md.trim().is_empty(), "empty Markdown"); Ok(md) }

// Helpers left out for size; all are plain std code in the command, not harness API:
//   existing_sprints(dir)      -> Result<Vec<(u32, PathBuf)>>  sorted SPRINT-NNN.md entries
//   render_intent(id, seed, lanes, &Orientation) -> String     format! over the skill's intent template
//   ledger(&args, &[..])       -> Result<String>                python3 .agents/skills/df-sprint-plan/scripts/ledger.py, checks exit
//   NOT_CONFIGURED: &str                                        the skill's "Status: Not configured" file body
// Deliberately dropped: staging directories (gated results stay in memory until written) and the
// first-sprint token-cache interview (a separate setup command; this run records "Not configured").
