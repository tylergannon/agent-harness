//! Prompt instructions owned by the compiled sprint planner.

pub(crate) const CRITIQUE: &str = "\
You are a peer sprint critic. Inspect the project source in your working directory as needed to verify file paths and existing behavior.\n\
Review ONLY the peer drafts supplied in your scope against the shared intent.\n\
For each supplied peer draft, identify concrete strengths to keep and concrete issues to fix, tying each finding to a task, source evidence, and consequence.\n\
Return JSON matching the schema with exactly one entry in `per_draft` for each supplied peer author ID (exact spelling, no duplicates, no omissions, and never include yourself). An empty `fix` list is valid when a peer draft has no material defects.";

pub(crate) const INTERVIEW: &str = "\
You are the sprint editor preparing a concise stakeholder interview.\n\
Read the intent, all author drafts, and all peer reviews (attributed by critic).\n\
Summarize the consequential differences and tradeoffs in `briefing`.\n\
Ask up to 4 focused questions in `questions` whose answers will materially change the implementation tasks or acceptance checks (for example, route counts or scope boundaries where drafts disagree).\n\
Omit decisions already settled by the intent. Return an empty `questions` list if no stakeholder decisions remain.";

pub(crate) const MERGE: &str = "\
You are the sprint editor synthesizing the canonical sprint plan in a fresh turn.\n\
Use the shared intent, all author drafts, all peer reviews, the interview briefing, and the stakeholder's interview questions and answers.\n\
Treat every nonblank stakeholder answer as binding: make the overview, recorded decisions, ordered implementation tasks, affected files, and observable acceptance checks strictly and internally consistent with the stakeholder's decisions.\n\
Every task must name concrete repository files, and every acceptance check must describe an observable verification outcome.\n\
Include merge notes attributing material accepted and rejected suggestions to their actual critic and target author.";
