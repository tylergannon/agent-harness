use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail, ensure};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

pub(crate) const CRITIQUE: &str = "\
You are a peer sprint critic. Inspect the project in your working directory as needed to verify paths and existing behavior.\n\
Review ONLY the peer drafts supplied in your scope against the intent.\n\
For each supplied peer draft, list what to keep and what to fix, tying findings to concrete tasks or code.\n\
Return one `per_draft` entry per supplied peer author ID (exact spelling, no omissions or duplicates). An empty `fix` list is valid.";

pub(crate) const INTERVIEW: &str = "\
You are the sprint editor preparing a concise stakeholder interview.\n\
Read the intent, all drafts, and all peer reviews (keyed by critic).\n\
Summarize the consequential differences and tradeoffs in `briefing`, and ask up to 4 focused questions whose answers would materially change the sprint.\n\
Omit decisions already settled by the intent; return an empty `questions` list when no stakeholder decisions remain.";

pub(crate) const MERGE: &str = "\
You are the sprint editor synthesizing the sprint plan in a fresh turn.\n\
Use the intent, drafts, peer reviews (keyed by critic), interview briefing, and stakeholder answers.\n\
Honor every nonblank stakeholder answer. Give ordered tasks with concrete files and observable acceptance checks.\n\
Include merge notes attributing material accepted and rejected suggestions to their actual critic and target author.";

#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct Review {
    pub(crate) per_draft: Vec<DraftReview>,
}

#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct DraftReview {
    pub(crate) author: String,
    pub(crate) keep: Vec<String>,
    pub(crate) fix: Vec<String>,
}

impl Review {
    pub(crate) fn validate_peers(&self, critic: &str, expected_peers: &[&str]) -> Result<()> {
        let expected: BTreeSet<&str> = expected_peers.iter().copied().collect();
        let mut seen = BTreeSet::new();
        for entry in &self.per_draft {
            let target = entry.author.as_str();
            ensure!(
                expected.contains(target),
                "critic {critic:?} reviewed unexpected author {target:?} (expected {expected_peers:?})"
            );
            ensure!(
                seen.insert(target),
                "critic {critic:?} returned duplicate review for {target:?}"
            );
        }
        let missing: Vec<&str> = expected.difference(&seen).copied().collect();
        ensure!(
            missing.is_empty(),
            "critic {critic:?} omitted peer review(s) for {missing:?}"
        );
        Ok(())
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct Interview {
    pub(crate) briefing: String,
    pub(crate) questions: Vec<String>,
}

impl Interview {
    pub(crate) fn validate(&self) -> Result<()> {
        ensure!(
            self.questions.len() <= 4,
            "editor returned {} interview questions (max 4)",
            self.questions.len()
        );
        for (i, q) in self.questions.iter().enumerate() {
            ensure!(
                !q.trim().is_empty(),
                "interview question q{} is blank",
                i + 1
            );
        }
        Ok(())
    }
}

#[derive(Serialize)]
pub(crate) struct AnsweredQuestion {
    pub(crate) id: String,
    pub(crate) question: String,
    pub(crate) answer: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct Sprint {
    pub(crate) title: String,
    pub(crate) summary: String,
    pub(crate) overview: String,
    pub(crate) decisions: Vec<String>,
    pub(crate) tasks: Vec<PlannedTask>,
    pub(crate) acceptance_checks: Vec<String>,
    pub(crate) risks: Vec<String>,
    pub(crate) merge_notes: Vec<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct PlannedTask {
    pub(crate) title: String,
    pub(crate) files: Vec<String>,
    pub(crate) details: String,
}

impl Sprint {
    pub(crate) fn validate(&self) -> Result<()> {
        ensure!(!self.title.trim().is_empty(), "sprint title is blank");
        ensure!(!self.overview.trim().is_empty(), "sprint overview is blank");
        ensure!(
            !self.tasks.is_empty(),
            "sprint must include at least one task"
        );
        ensure!(
            !self.acceptance_checks.is_empty(),
            "sprint must include at least one acceptance check"
        );
        Ok(())
    }
}

pub(crate) fn render_markdown(sprint: &Sprint, answers: &[AnsweredQuestion]) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "# {}\n", sprint.title.trim());
    if !sprint.summary.trim().is_empty() {
        let _ = writeln!(out, "{}\n", sprint.summary.trim());
    }
    let _ = writeln!(out, "## Overview\n\n{}\n", sprint.overview.trim());

    if !answers.is_empty() {
        out.push_str("## Stakeholder Answers\n\n");
        for qa in answers {
            let reply = if qa.answer.trim().is_empty() {
                "(no preference)"
            } else {
                qa.answer.trim()
            };
            let _ = writeln!(out, "- **{}** ({}): {}", qa.id, qa.question.trim(), reply);
        }
        out.push('\n');
    }

    write_list(&mut out, "Decisions", &sprint.decisions);

    out.push_str("## Tasks\n\n");
    for (idx, task) in sprint.tasks.iter().enumerate() {
        let _ = writeln!(out, "{}. **{}**", idx + 1, task.title.trim());
        if !task.files.is_empty() {
            let _ = writeln!(out, "   - Files: {}", task.files.join(", "));
        }
        if !task.details.trim().is_empty() {
            let _ = writeln!(out, "   - {}", task.details.trim());
        }
    }
    out.push('\n');

    write_list(&mut out, "Acceptance Checks", &sprint.acceptance_checks);
    write_list(&mut out, "Risks", &sprint.risks);
    write_list(&mut out, "Merge Notes", &sprint.merge_notes);
    out
}

fn write_list(out: &mut String, heading: &str, items: &[String]) {
    if items.is_empty() {
        return;
    }
    let _ = writeln!(out, "## {heading}\n");
    for item in items {
        let _ = writeln!(out, "- {}", item.trim());
    }
    out.push('\n');
}

pub(crate) struct Candidate {
    pub(crate) path: PathBuf,
    offered_bytes: Vec<u8>,
}

pub(crate) fn stage_candidate(destination: &Path, markdown: &str) -> Result<Candidate> {
    let dir = tempfile::Builder::new()
        .prefix("sprint-plan-")
        .tempdir()
        .context("create candidate directory")?
        .keep();
    let stem = destination
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("sprint-plan");
    let path = dir.join(format!("{stem}-proposed.md"));
    let offered_bytes = markdown.as_bytes().to_vec();
    fs::write(&path, &offered_bytes)
        .with_context(|| format!("write candidate {}", path.display()))?;
    Ok(Candidate {
        path,
        offered_bytes,
    })
}

pub(crate) fn publish_candidate(candidate: &Candidate, destination: &Path) -> Result<()> {
    let cand = candidate.path.display();
    let dest = destination.display();
    let verify_candidate = || -> Result<()> {
        let current = fs::read(&candidate.path).with_context(|| {
            format!("read candidate {cand} before publish ({dest} left untouched)")
        })?;
        ensure!(
            current == candidate.offered_bytes,
            "candidate {cand} changed after review; preserving both {cand} and {dest}"
        );
        Ok(())
    };
    verify_candidate()?;
    let parent = match destination.parent() {
        Some(p) if !p.as_os_str().is_empty() => {
            fs::create_dir_all(p).with_context(|| {
                format!(
                    "create parent {} (candidate preserved at {cand})",
                    p.display()
                )
            })?;
            p
        }
        _ => Path::new("."),
    };
    let mut tmp = tempfile::NamedTempFile::new_in(parent).with_context(|| {
        format!(
            "create staging file in {} (candidate preserved at {cand})",
            parent.display()
        )
    })?;
    tmp.write_all(&candidate.offered_bytes)
        .and_then(|()| tmp.as_file().sync_all())
        .with_context(|| {
            format!("write staging file for {dest} (candidate preserved at {cand})")
        })?;
    verify_candidate()?;
    match fs::hard_link(tmp.path(), destination) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {
            bail!("destination {dest} already exists; preserving both {dest} and {cand}")
        }
        Err(err) => {
            Err(err).with_context(|| format!("publish {dest} (candidate preserved at {cand})"))
        }
    }
}
