use std::collections::{BTreeMap, BTreeSet};

use anyhow::{Result, bail, ensure};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::inputs::DraftInput;

/// Structured output returned by each peer critic turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct Review {
    pub(crate) per_draft: Vec<DraftReview>,
}

/// One peer draft critique entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct DraftReview {
    pub(crate) author: String,
    pub(crate) keep: Vec<String>,
    pub(crate) fix: Vec<String>,
}

impl Review {
    /// Rejects missing, duplicate, or unknown target author IDs.
    /// An empty `fix` list is legitimate.
    pub(crate) fn validate_targets(
        &self,
        critic_id: &str,
        expected_peers: &[String],
    ) -> Result<()> {
        let expected: BTreeSet<&str> = expected_peers.iter().map(String::as_str).collect();
        let mut seen = BTreeSet::new();
        for entry in &self.per_draft {
            let target = entry.author.as_str();
            if !expected.contains(target) {
                bail!(
                    "critic {critic_id:?} returned unknown target author {target:?} (expected peers: {expected_peers:?})"
                );
            }
            if !seen.insert(target) {
                bail!(
                    "critic {critic_id:?} returned duplicate review for target author {target:?}"
                );
            }
        }
        let missing: Vec<&str> = expected.difference(&seen).copied().collect();
        if !missing.is_empty() {
            bail!("critic {critic_id:?} omitted required peer review(s) for {missing:?}");
        }
        Ok(())
    }
}

/// Structured output returned by the editor's interview turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct Interview {
    pub(crate) briefing: String,
    pub(crate) questions: Vec<String>,
}

impl Interview {
    pub(crate) fn validate(&self) -> Result<()> {
        ensure!(
            self.questions.len() <= 4,
            "interview returned {} questions (maximum 4)",
            self.questions.len()
        );
        for (idx, q) in self.questions.iter().enumerate() {
            ensure!(
                !q.trim().is_empty(),
                "interview question q{} must be nonblank",
                idx + 1
            );
        }
        Ok(())
    }

    /// Assigns deterministic stable IDs (`q1`, `q2`, ...) to each question.
    pub(crate) fn numbered_questions(&self) -> Vec<(String, String)> {
        self.questions
            .iter()
            .enumerate()
            .map(|(i, text)| (format!("q{}", i + 1), text.clone()))
            .collect()
    }
}

/// One interview question paired with the stakeholder's answer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct AnsweredQuestion {
    pub(crate) id: String,
    pub(crate) question: String,
    pub(crate) answer: String,
}

/// Structured output returned by the editor's fresh synthesis turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct SprintSynthesis {
    pub(crate) title: String,
    pub(crate) summary_l0: String,
    pub(crate) summary_l1: String,
    pub(crate) overview: String,
    pub(crate) decisions: Vec<DecisionRecord>,
    pub(crate) tasks: Vec<PlannedTask>,
    pub(crate) acceptance_checks: Vec<String>,
    pub(crate) risks: Vec<String>,
    pub(crate) merge_notes: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct DecisionRecord {
    pub(crate) question_id: String,
    pub(crate) decision: String,
    pub(crate) rationale: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct PlannedTask {
    pub(crate) title: String,
    pub(crate) description: String,
    pub(crate) affected_files: Vec<String>,
}

impl SprintSynthesis {
    pub(crate) fn validate(&self) -> Result<()> {
        ensure!(
            !self.title.trim().is_empty(),
            "synthesis title must be nonblank"
        );
        ensure!(
            !self.summary_l0.trim().is_empty(),
            "synthesis summary_l0 must be nonblank"
        );
        ensure!(
            !self.summary_l1.trim().is_empty(),
            "synthesis summary_l1 must be nonblank"
        );
        ensure!(
            !self.overview.trim().is_empty(),
            "synthesis overview must be nonblank"
        );
        ensure!(
            !self.tasks.is_empty(),
            "synthesis must contain at least one ordered task"
        );
        for (idx, task) in self.tasks.iter().enumerate() {
            ensure!(
                !task.title.trim().is_empty(),
                "task {} title must be nonblank",
                idx + 1
            );
            ensure!(
                !task.description.trim().is_empty(),
                "task {} description must be nonblank",
                idx + 1
            );
            ensure!(
                !task.affected_files.is_empty()
                    && task.affected_files.iter().all(|f| !f.trim().is_empty()),
                "task {} must list at least one nonblank affected file",
                idx + 1
            );
        }
        ensure!(
            !self.acceptance_checks.is_empty()
                && self.acceptance_checks.iter().all(|c| !c.trim().is_empty()),
            "synthesis must contain at least one nonblank acceptance check"
        );
        Ok(())
    }
}

/// Captured pre-synthesis evidence saved by `--artifact-dir` and reused by
/// `--synthesize-from` for contrasting-answer live proof without rerunning
/// critique or interview turns.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SynthesisBundle {
    pub(crate) intent: String,
    pub(crate) drafts: Vec<DraftInput>,
    pub(crate) reviews_by_critic: BTreeMap<String, Review>,
    pub(crate) interview: Interview,
}

/// Deterministically renders a validated `SprintSynthesis` and recorded
/// stakeholder answers into canonical Markdown.
pub(crate) fn render_markdown(
    synthesis: &SprintSynthesis,
    answers: &[AnsweredQuestion],
) -> Result<String> {
    synthesis.validate()?;

    let mut out = String::new();
    out.push_str("# ");
    out.push_str(synthesis.title.trim());
    out.push_str("\n\n");

    out.push_str("## Pyramid index\n\n");
    out.push_str("- **L0** ");
    out.push_str(synthesis.summary_l0.trim());
    out.push('\n');
    out.push_str("- **L1** ");
    out.push_str(synthesis.summary_l1.trim());
    out.push('\n');
    out.push_str("- **L2** [Overview](#overview) states scope and context. [Implementation plan](#implementation-plan) orders the tasks and files. [Definition of done](#definition-of-done) specifies observable checks.\n\n");

    out.push_str("## Overview\n\n");
    out.push_str(synthesis.overview.trim());
    out.push_str("\n\n");

    if !answers.is_empty() || !synthesis.decisions.is_empty() {
        out.push_str("## Stakeholder decisions\n\n");
        for qa in answers {
            let answer_display = if qa.answer.trim().is_empty() {
                "(blank)".to_owned()
            } else {
                qa.answer.trim().to_owned()
            };
            out.push_str(&format!(
                "- **{}** — {} -> {}\n",
                qa.id.trim(),
                qa.question.trim(),
                answer_display
            ));
        }
        for dec in &synthesis.decisions {
            if !dec.decision.trim().is_empty() {
                out.push_str(&format!(
                    "- **{} decision**: {} ({})\n",
                    dec.question_id.trim(),
                    dec.decision.trim(),
                    dec.rationale.trim()
                ));
            }
        }
        out.push('\n');
    }

    out.push_str("## Implementation plan\n\n");
    let mut all_files = BTreeSet::new();
    for (idx, task) in synthesis.tasks.iter().enumerate() {
        for file in &task.affected_files {
            all_files.insert(file.trim().to_owned());
        }
        let files_joined = task
            .affected_files
            .iter()
            .map(|f| format!("`{}`", f.trim()))
            .collect::<Vec<_>>()
            .join(", ");
        out.push_str(&format!(
            "{}. **{}** — {} (Files: {})\n",
            idx + 1,
            task.title.trim(),
            task.description.trim(),
            files_joined
        ));
    }
    out.push('\n');

    out.push_str("## Files summary\n\n");
    for file in &all_files {
        out.push_str(&format!("- `{file}`\n"));
    }
    out.push('\n');

    out.push_str("## Definition of done\n\n");
    for check in &synthesis.acceptance_checks {
        out.push_str(&format!("- {}\n", check.trim()));
    }
    out.push('\n');

    if !synthesis.risks.is_empty() {
        out.push_str("## Risks\n\n");
        for risk in &synthesis.risks {
            if !risk.trim().is_empty() {
                out.push_str(&format!("- {}\n", risk.trim()));
            }
        }
        out.push('\n');
    }

    if !synthesis.merge_notes.is_empty() {
        out.push_str("## Merge notes\n\n");
        for note in &synthesis.merge_notes {
            if !note.trim().is_empty() {
                out.push_str(&format!("- {}\n", note.trim()));
            }
        }
        out.push('\n');
    }

    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn review_validation_accepts_exact_peers_and_rejects_missing_duplicate_unknown() {
        let peers = vec!["codex".to_owned(), "gemini".to_owned()];

        let ok = Review {
            per_draft: vec![
                DraftReview {
                    author: "codex".into(),
                    keep: vec!["Good staging".into()],
                    fix: vec![],
                },
                DraftReview {
                    author: "gemini".into(),
                    keep: vec!["Clear capability matrix".into()],
                    fix: vec!["Tighten git reader".into()],
                },
            ],
        };
        ok.validate_targets("claude", &peers).expect("valid review");

        // Missing peer
        let missing = Review {
            per_draft: vec![DraftReview {
                author: "codex".into(),
                keep: vec!["ok".into()],
                fix: vec![],
            }],
        };
        let err = missing
            .validate_targets("claude", &peers)
            .expect_err("missing");
        assert!(err.to_string().contains("omitted"), "{err}");

        // Duplicate peer
        let dup = Review {
            per_draft: vec![
                DraftReview {
                    author: "codex".into(),
                    keep: vec!["a".into()],
                    fix: vec![],
                },
                DraftReview {
                    author: "codex".into(),
                    keep: vec!["b".into()],
                    fix: vec![],
                },
            ],
        };
        let err = dup
            .validate_targets("claude", &peers)
            .expect_err("duplicate");
        assert!(err.to_string().contains("duplicate"), "{err}");

        // Unknown / self target
        let unknown = Review {
            per_draft: vec![
                DraftReview {
                    author: "claude".into(),
                    keep: vec!["self".into()],
                    fix: vec![],
                },
                DraftReview {
                    author: "codex".into(),
                    keep: vec!["a".into()],
                    fix: vec![],
                },
            ],
        };
        let err = unknown
            .validate_targets("claude", &peers)
            .expect_err("unknown");
        assert!(err.to_string().contains("unknown target"), "{err}");
    }

    #[test]
    fn render_markdown_is_deterministic_and_includes_decisions_tasks_and_checks() {
        let synthesis = SprintSynthesis {
            title: "Sprint 0010 · Config-first permissions".into(),
            summary_l0: "Configure access and web search once.".into(),
            summary_l1: "Enforce per-route capability table across adapters.".into(),
            overview: "Unifies permissions behind --access and --web-search.".into(),
            decisions: vec![DecisionRecord {
                question_id: "q1".into(),
                decision: "Require local Git review on 3 routes".into(),
                rationale: "Stakeholder chose codex, codex-app-server, and pi.".into(),
            }],
            tasks: vec![PlannedTask {
                title: "Implement policy table".into(),
                description: "Add capability matrix in policy.rs.".into(),
                affected_files: vec![
                    "crates/agent-harness/src/policy.rs".into(),
                    "crates/agent-harness/src/lib.rs".into(),
                ],
            }],
            acceptance_checks: vec![
                "Verify local Git review passes on codex, codex-app-server, and pi.".into(),
            ],
            risks: vec!["Native sandbox differences across OSes.".into()],
            merge_notes: vec!["Adopted claude's policy table and codex's session rules.".into()],
        };
        let answers = vec![AnsweredQuestion {
            id: "q1".into(),
            question: "How many routes must support local Git review?".into(),
            answer: "3 routes: codex, codex-app-server, and pi".into(),
        }];
        let first = render_markdown(&synthesis, &answers).expect("render 1");
        let second = render_markdown(&synthesis, &answers).expect("render 2");
        assert_eq!(first, second);
        assert!(first.contains("# Sprint 0010 · Config-first permissions"));
        assert!(first.contains("## Stakeholder decisions"));
        assert!(first.contains("3 routes: codex, codex-app-server, and pi"));
        assert!(first.contains("1. **Implement policy table**"));
        assert!(first.contains("`crates/agent-harness/src/policy.rs`"));
        assert!(first.contains("## Definition of done"));
    }

    #[test]
    fn all_planner_response_schemas_compile_and_satisfy_strict_provider_rules() {
        fn check_strict_object(val: &serde_json::Value) {
            if let Some(obj) = val.as_object() {
                assert!(!obj.contains_key("$id"), "schema must not emit $id: {val}");
                if obj.get("type").and_then(|v| v.as_str()) == Some("object") {
                    assert_eq!(
                        obj.get("additionalProperties"),
                        Some(&serde_json::Value::Bool(false)),
                        "object schema must set additionalProperties=false: {val}"
                    );
                    if let Some(props) = obj.get("properties").and_then(|v| v.as_object()) {
                        let req: BTreeSet<&str> = obj
                            .get("required")
                            .and_then(|v| v.as_array())
                            .map(|arr| arr.iter().filter_map(|v| v.as_str()).collect())
                            .unwrap_or_default();
                        for key in props.keys() {
                            assert!(
                                req.contains(key.as_str()),
                                "property {key:?} must be listed in required: {val}"
                            );
                        }
                    }
                }
                for child in obj.values() {
                    check_strict_object(child);
                }
            } else if let Some(arr) = val.as_array() {
                for item in arr {
                    check_strict_object(item);
                }
            }
        }

        for raw in [
            agent_harness::workflow::schema_json_for::<Review>().expect("Review schema"),
            agent_harness::workflow::schema_json_for::<Interview>().expect("Interview schema"),
            agent_harness::workflow::schema_json_for::<SprintSynthesis>()
                .expect("SprintSynthesis schema"),
        ] {
            let parsed: serde_json::Value = serde_json::from_str(&raw).expect("valid json");
            check_strict_object(&parsed);
        }
        agent_harness::workflow::output_schema_for::<Review>().expect("Review OutputSchema");
        agent_harness::workflow::output_schema_for::<Interview>().expect("Interview OutputSchema");
        agent_harness::workflow::output_schema_for::<SprintSynthesis>()
            .expect("SprintSynthesis OutputSchema");
    }
}
