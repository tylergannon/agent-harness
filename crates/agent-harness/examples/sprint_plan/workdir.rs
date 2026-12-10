use std::fs;
use std::path::{Component, Path, PathBuf};

use anyhow::{Context, Result};

/// Normalizes a path to an absolute, symlink-resolved form even when the leaf
/// (or trailing parent directories) do not exist yet, so containment and
/// overlap checks work accurately across macOS `/var` -> `/private/var` links
/// and relative paths.
pub(crate) fn normalize_path(path: &Path) -> Result<PathBuf> {
    let abs = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .context("resolve current directory")?
            .join(path)
    };
    let lexical = clean_lexical(&abs);

    // Canonicalize the deepest existing ancestor, then re-attach missing tail components.
    let mut existing = lexical.as_path();
    let mut tail = Vec::new();
    while !existing.exists() {
        let Some(name) = existing.file_name() else {
            break;
        };
        tail.push(name.to_os_string());
        match existing.parent() {
            Some(parent) => existing = parent,
            None => break,
        }
    }
    let mut resolved = if existing.exists() {
        fs::canonicalize(existing)
            .with_context(|| format!("canonicalize {}", existing.display()))?
    } else {
        existing.to_path_buf()
    };
    for comp in tail.into_iter().rev() {
        resolved.push(comp);
    }
    Ok(resolved)
}

fn clean_lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// Returns true if two normalized paths are identical or one is an ancestor of
/// the other.
pub(crate) fn paths_overlap(a: &Path, b: &Path) -> bool {
    a == b || a.starts_with(b) || b.starts_with(a)
}

/// Prepares a clean scratch project working directory for model inspection.
///
/// Copies relevant project source while excluding historical final plans,
/// drafts, fixture archives, worklogs, proposal notes, `.git`, `target`,
/// harness state, and any explicit `extra_excludes` paths (such as `--intent`,
/// `--draft`, `--fixture`, `--synthesize-from`, `--artifact-dir`,
/// `--state-dir`, or `--output`) that happen to reside under `source_root`.
pub(crate) fn prepare_scratch_workdir(
    source_root: &Path,
    scratch_root: &Path,
    extra_excludes: &[PathBuf],
) -> Result<PathBuf> {
    let canon_source = fs::canonicalize(source_root)
        .with_context(|| format!("canonicalize project root {}", source_root.display()))?;
    let mut rel_excludes = Vec::new();
    for path in extra_excludes {
        if let Ok(norm) = normalize_path(path)
            && let Ok(rel) = norm.strip_prefix(&canon_source)
            && !rel.as_os_str().is_empty()
        {
            rel_excludes.push(rel.to_path_buf());
        }
    }
    fs::create_dir_all(scratch_root)
        .with_context(|| format!("create scratch workdir {}", scratch_root.display()))?;
    copy_filtered(&canon_source, &canon_source, scratch_root, &rel_excludes)?;
    fs::canonicalize(scratch_root)
        .with_context(|| format!("canonicalize scratch workdir {}", scratch_root.display()))
}

fn copy_filtered(
    root: &Path,
    current: &Path,
    dest: &Path,
    extra_rel_excludes: &[PathBuf],
) -> Result<()> {
    let entries = fs::read_dir(current)
        .with_context(|| format!("read source directory {}", current.display()))?;
    for entry in entries {
        let entry =
            entry.with_context(|| format!("read directory entry in {}", current.display()))?;
        let src_path = entry.path();
        let rel = src_path
            .strip_prefix(root)
            .with_context(|| format!("strip prefix for {}", src_path.display()))?;
        if should_exclude(rel, extra_rel_excludes) {
            continue;
        }
        let file_type = entry
            .file_type()
            .with_context(|| format!("stat {}", src_path.display()))?;
        let dst_path = dest.join(entry.file_name());
        if file_type.is_dir() {
            fs::create_dir_all(&dst_path)
                .with_context(|| format!("create scratch dir {}", dst_path.display()))?;
            copy_filtered(root, &src_path, &dst_path, extra_rel_excludes)?;
        } else if file_type.is_file() {
            fs::copy(&src_path, &dst_path).with_context(|| {
                format!("copy {} to {}", src_path.display(), dst_path.display())
            })?;
        }
        // Intentionally skip symlinks so nothing outside the curated project
        // tree can leak into the scratch workdir.
    }
    Ok(())
}

fn should_exclude(rel: &Path, extra_rel_excludes: &[PathBuf]) -> bool {
    if extra_rel_excludes
        .iter()
        .any(|ex| rel == ex || rel.starts_with(ex))
    {
        return true;
    }

    let parts: Vec<&str> = rel
        .components()
        .filter_map(|c| c.as_os_str().to_str())
        .collect();
    if parts.is_empty() {
        return false;
    }
    // Never expose git metadata, build output, harness state, or agent config.
    if matches!(
        parts[0],
        ".git" | ".agent" | ".agents" | "target" | "tmp" | "third_party"
    ) {
        return true;
    }
    // Exclude historical sprint plans, drafts, critiques, merge notes, and ledgers.
    if parts[0] == "docs" && parts.get(1) == Some(&"sprints") {
        return true;
    }
    // Exclude planner worklogs and proposal notes, while allowing design docs
    // such as `ephemeral/issue-6-cli-design.md` and `ephemeral/issue-6-agent-cli.md`.
    if parts[0] == "ephemeral"
        && matches!(
            parts.get(1).copied(),
            Some("worklog" | "worklogs" | "sprint-planner-proposal")
        )
    {
        return true;
    }
    // Exclude the planner example itself (which contains the Sprint 0010 fixture archive)
    // and Sprint 0011 integration tests that embed mock Sprint 0010 answers.
    if parts.len() >= 4
        && parts[0] == "crates"
        && parts[1] == "agent-harness"
        && ((parts[2] == "examples" && parts[3] == "sprint_plan")
            || (parts[2] == "tests"
                && (parts[3].starts_with("sprint_plan") || parts[3].starts_with("workflow"))))
    {
        return true;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scratch_workdir_exposes_repo_source_and_excludes_answer_material() {
        let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../..")
            .canonicalize()
            .expect("repo root");
        let tmp = tempfile::tempdir().expect("tempdir");
        let scratch = prepare_scratch_workdir(&repo_root, &tmp.path().join("project"), &[])
            .expect("prepare scratch");

        // Relevant project sources ARE present for model inspection.
        assert!(scratch.join("Cargo.toml").is_file());
        assert!(
            scratch
                .join("crates/agent-harness/src/session.rs")
                .is_file()
        );
        assert!(scratch.join("crates/agent-cli/src/main.rs").is_file());
        assert!(scratch.join("ephemeral/issue-6-cli-design.md").is_file());

        // Historical plans, drafts, fixture archives, worklogs, and git metadata are EXCLUDED.
        assert!(!scratch.join(".git").exists());
        assert!(!scratch.join("target").exists());
        assert!(!scratch.join("docs/sprints").exists());
        assert!(!scratch.join("docs/sprints/SPRINT-0010.md").exists());
        assert!(!scratch.join("docs/sprints/drafts").exists());
        assert!(
            !scratch
                .join("crates/agent-harness/examples/sprint_plan")
                .exists()
        );
        assert!(
            !scratch
                .join("crates/agent-harness/tests/sprint_plan.rs")
                .exists()
        );
        assert!(
            !scratch
                .join("crates/agent-harness/tests/workflow.rs")
                .exists()
        );
        assert!(!scratch.join("ephemeral/worklog").exists());
        assert!(!scratch.join("ephemeral/worklogs").exists());
        assert!(!scratch.join("ephemeral/sprint-planner-proposal").exists());
    }

    #[test]
    fn scratch_workdir_excludes_explicit_drafts_and_artifact_dir_inside_project() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let project = tmp.path().join("project");
        fs::create_dir_all(project.join("src")).expect("src");
        fs::create_dir_all(project.join("custom-drafts")).expect("drafts");
        fs::create_dir_all(project.join("proof-artifacts")).expect("artifacts");

        fs::write(project.join("src/lib.rs"), "pub fn ok() {}\n").expect("lib.rs");
        let intent = project.join("custom-drafts/intent.md");
        let draft = project.join("custom-drafts/claude.md");
        fs::write(&intent, "# Secret Intent\n").expect("intent");
        fs::write(&draft, "# Secret Draft\n").expect("draft");
        fs::write(
            project.join("proof-artifacts/routes.json"),
            "{\"secret\":true}\n",
        )
        .expect("artifact");

        let scratch = prepare_scratch_workdir(
            &project,
            &tmp.path().join("scratch"),
            &[
                intent.clone(),
                draft.clone(),
                project.join("proof-artifacts"),
            ],
        )
        .expect("prepare scratch");

        assert!(scratch.join("src/lib.rs").is_file());
        assert!(
            !scratch.join("custom-drafts/intent.md").exists(),
            "explicit --intent under --project must be excluded"
        );
        assert!(
            !scratch.join("custom-drafts/claude.md").exists(),
            "explicit --draft under --project must be excluded"
        );
        assert!(
            !scratch.join("proof-artifacts").exists(),
            "explicit --artifact-dir under --project must be excluded"
        );
    }
}
