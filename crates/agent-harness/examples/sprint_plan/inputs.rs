use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};

/// One author-labelled Markdown draft preserved verbatim.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct DraftInput {
    pub(crate) author: String,
    pub(crate) markdown: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) source_path: Option<String>,
}

/// Validated planner inputs: nonblank intent plus at least two uniquely
/// authored nonblank Markdown drafts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PlanInputs {
    pub(crate) intent: String,
    pub(crate) drafts: Vec<DraftInput>,
    pub(crate) provenance: Option<FixtureProvenance>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct FixtureProvenance {
    pub(crate) sprint: String,
    pub(crate) commit: String,
    pub(crate) source_tree: String,
    pub(crate) intent: ProvenanceIntent,
    pub(crate) drafts: Vec<ProvenanceDraft>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ProvenanceIntent {
    pub(crate) file: String,
    pub(crate) source_path: String,
    pub(crate) bytes: usize,
    pub(crate) sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ProvenanceDraft {
    pub(crate) author: String,
    pub(crate) file: String,
    pub(crate) source_path: String,
    pub(crate) bytes: usize,
    pub(crate) sha256: String,
    #[serde(default)]
    pub(crate) optional: bool,
}

impl PlanInputs {
    /// Validates nonblank Markdown and unique nonblank author IDs while
    /// preserving original text and headings verbatim.
    pub(crate) fn validate(
        intent: String,
        drafts: Vec<DraftInput>,
        provenance: Option<FixtureProvenance>,
    ) -> Result<Self> {
        ensure!(
            !intent.trim().is_empty(),
            "intent Markdown must be nonblank"
        );
        ensure!(
            drafts.len() >= 2,
            "at least two authored drafts are required for peer critique (got {})",
            drafts.len()
        );
        let mut seen = BTreeSet::new();
        for draft in &drafts {
            let trimmed_author = draft.author.trim();
            ensure!(
                !trimmed_author.is_empty() && trimmed_author == draft.author,
                "draft author ID {:?} must be nonblank without leading or trailing whitespace",
                draft.author
            );
            ensure!(
                !draft.author.chars().any(char::is_whitespace),
                "draft author ID {:?} must not contain whitespace",
                draft.author
            );
            ensure!(
                seen.insert(draft.author.clone()),
                "duplicate draft author ID {:?}",
                draft.author
            );
            ensure!(
                !draft.markdown.trim().is_empty(),
                "draft for author {:?} must be nonblank Markdown",
                draft.author
            );
        }
        Ok(Self {
            intent,
            drafts,
            provenance,
        })
    }

    /// Loads intent and drafts from a fixture directory containing `provenance.json`.
    pub(crate) fn load_fixture(dir: &Path, include_optional: bool) -> Result<Self> {
        let provenance_path = dir.join("provenance.json");
        let raw = fs::read_to_string(&provenance_path)
            .with_context(|| format!("read fixture provenance {}", provenance_path.display()))?;
        let provenance: FixtureProvenance = serde_json::from_str(&raw)
            .with_context(|| format!("parse fixture provenance {}", provenance_path.display()))?;
        let intent_path = dir.join(&provenance.intent.file);
        let intent = fs::read_to_string(&intent_path)
            .with_context(|| format!("read fixture intent {}", intent_path.display()))?;
        let mut drafts = Vec::new();
        for entry in &provenance.drafts {
            if entry.optional && !include_optional {
                continue;
            }
            let draft_path = dir.join(&entry.file);
            let markdown = fs::read_to_string(&draft_path)
                .with_context(|| format!("read fixture draft {}", draft_path.display()))?;
            drafts.push(DraftInput {
                author: entry.author.clone(),
                markdown,
                source_path: Some(entry.source_path.clone()),
            });
        }
        Self::validate(intent, drafts, Some(provenance))
    }

    /// Loads intent and explicit `author=path` draft pairs from disk.
    pub(crate) fn load_files(
        intent_path: &Path,
        draft_specs: &[(String, PathBuf)],
    ) -> Result<Self> {
        let intent = fs::read_to_string(intent_path)
            .with_context(|| format!("read intent file {}", intent_path.display()))?;
        let mut drafts = Vec::with_capacity(draft_specs.len());
        for (author, path) in draft_specs {
            let markdown = fs::read_to_string(path)
                .with_context(|| format!("read draft for {author} at {}", path.display()))?;
            drafts.push(DraftInput {
                author: author.clone(),
                markdown,
                source_path: Some(path.display().to_string()),
            });
        }
        Self::validate(intent, drafts, None)
    }
}

/// Parses an `--draft author=path` argument.
pub(crate) fn parse_draft_spec(raw: &str) -> Result<(String, PathBuf)> {
    let Some((author, path)) = raw.split_once('=') else {
        bail!("invalid --draft {:?}: expected <author>=<path>", raw);
    };
    ensure!(
        !author.trim().is_empty(),
        "invalid --draft {:?}: author ID must be nonblank",
        raw
    );
    ensure!(
        !path.trim().is_empty(),
        "invalid --draft {:?}: path must be nonblank",
        raw
    );
    Ok((author.to_owned(), PathBuf::from(path)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loads_sprint_0010_fixture_preserving_original_markdown() {
        let fixture =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/sprint_plan/fixtures/sprint-0010");
        let two = PlanInputs::load_fixture(&fixture, false).expect("two drafts");
        assert_eq!(
            two.drafts
                .iter()
                .map(|d| d.author.as_str())
                .collect::<Vec<_>>(),
            vec!["claude", "codex"]
        );
        assert!(two.intent.starts_with("# Sprint 0010 intent"));
        assert!(two.drafts[0].markdown.contains("## Implementation Plan"));
        assert!(two.drafts[1].markdown.contains("## Definition of Done"));

        let three = PlanInputs::load_fixture(&fixture, true).expect("three drafts");
        assert_eq!(
            three
                .drafts
                .iter()
                .map(|d| d.author.as_str())
                .collect::<Vec<_>>(),
            vec!["claude", "codex", "gemini"]
        );
    }

    #[test]
    fn rejects_blank_markdown_and_duplicate_authors() {
        let err = PlanInputs::validate(
            "   \n".into(),
            vec![
                DraftInput {
                    author: "claude".into(),
                    markdown: "body".into(),
                    source_path: None,
                },
                DraftInput {
                    author: "codex".into(),
                    markdown: "body".into(),
                    source_path: None,
                },
            ],
            None,
        )
        .expect_err("blank intent");
        assert!(err.to_string().contains("nonblank"));

        let err = PlanInputs::validate(
            "intent".into(),
            vec![
                DraftInput {
                    author: "claude".into(),
                    markdown: "body".into(),
                    source_path: None,
                },
                DraftInput {
                    author: "claude".into(),
                    markdown: "other".into(),
                    source_path: None,
                },
            ],
            None,
        )
        .expect_err("duplicate author");
        assert!(err.to_string().contains("duplicate"));

        let err = PlanInputs::validate(
            "intent".into(),
            vec![
                DraftInput {
                    author: "claude".into(),
                    markdown: "body".into(),
                    source_path: None,
                },
                DraftInput {
                    author: "codex".into(),
                    markdown: " \t\n".into(),
                    source_path: None,
                },
            ],
            None,
        )
        .expect_err("blank draft");
        assert!(err.to_string().contains("nonblank"));
    }
}
