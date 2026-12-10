mod files;
mod shell;
mod workspace;

use std::collections::BTreeMap;
use std::fs::File;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError, Weak};

use async_trait::async_trait;
use pi_agent::{AgentTool, AgentToolResult, SharedTool, ToolUpdateCallback};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::{Journal, transport::Credential};
use crate::policy::{Access, ToolFilter};
use crate::turn::CancelToken;

pub(super) const RUN: &[&str] = &["read", "bash", "edit", "write"];
const GIT_TOOLS: &[&str] = &["git_status", "git_diff", "git_log"];
pub(super) const READ_ONLY: &[&str] = &[
    "read",
    "grep",
    "find",
    "ls",
    "git_status",
    "git_diff",
    "git_log",
];
const ALL: &[&str] = &[
    "read",
    "bash",
    "edit",
    "write",
    "grep",
    "find",
    "ls",
    "git_status",
    "git_diff",
    "git_log",
];
const BYTES: usize = 50 * 1024;
const LINES: usize = 2000;

/// Resolves the effective embedded Pi tool names for `access`, optional
/// configured `defaultTools` from Pi settings, and the role's `filter`.
pub(super) fn resolve(
    access: Access,
    filter: &ToolFilter,
    configured: Option<Vec<&str>>,
) -> Result<Vec<&'static str>, String> {
    let base: Vec<&'static str> = match access {
        Access::Full => match configured {
            Some(list) => known_names(list),
            None => RUN.to_vec(),
        },
        Access::ReadOnly => match configured {
            Some(list) => {
                let configured_known = known_names(list);
                let had_bash = configured_known.contains(&"bash");
                let mut out: Vec<&'static str> = configured_known
                    .into_iter()
                    .filter(|name| READ_ONLY.contains(name))
                    .collect();
                if had_bash {
                    for tool in GIT_TOOLS {
                        if !out.contains(tool) {
                            out.push(tool);
                        }
                    }
                }
                out
            }
            None => READ_ONLY.to_vec(),
        },
        Access::Workspace => {
            return Err(
                "route pi does not support --access workspace: embedded Pi shell runs with host authority and cannot confine writes to --workdir"
                    .into(),
            );
        }
    };
    Ok(base
        .into_iter()
        .filter(|name| filter.matches(name))
        .collect())
}

pub(super) fn known_names<'a>(names: impl IntoIterator<Item = &'a str>) -> Vec<&'static str> {
    let mut selected = Vec::new();
    for name in names {
        if let Some(&known) = ALL.iter().find(|&&candidate| candidate == name)
            && !selected.contains(&known)
        {
            selected.push(known);
        }
    }
    selected
}

pub(super) struct Tools {
    pub(super) names: Vec<&'static str>,
    pub(super) cwd: PathBuf,
    pub(super) runtime_dir: PathBuf,
    pub(super) credential_env: String,
    pub(super) credential: Credential,
    pub(super) cancel: CancelToken,
    pub(super) journal: Arc<Journal>,
    pub(super) lease: File,
    pub(super) slots: Arc<tokio::sync::Semaphore>,
    pub(super) session_env: [(&'static str, String); 4],
}

impl Tools {
    pub(super) fn load(self: &Arc<Self>) -> Vec<SharedTool> {
        self.names
            .iter()
            .map(|name| {
                Arc::new(Tool {
                    name,
                    state: self.clone(),
                }) as SharedTool
            })
            .collect()
    }

    fn check(&self) -> Result<(), String> {
        if self.cancel.is_cancelled() {
            Err("Operation aborted".into())
        } else {
            Ok(())
        }
    }
}

struct Tool {
    name: &'static str,
    state: Arc<Tools>,
}

type FileLock = tokio::sync::Mutex<()>;
static FILE_MUTATIONS: Mutex<BTreeMap<PathBuf, Weak<FileLock>>> = Mutex::new(BTreeMap::new());

async fn mutation_lock(cwd: &Path, name: &str) -> std::io::Result<Arc<FileLock>> {
    let absolute = files::resolve(cwd, name);
    let key = match tokio::fs::canonicalize(&absolute).await {
        Ok(path) => path,
        Err(error) if matches!(error.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => {
            absolute
        }
        Err(error) => return Err(error),
    };
    let mut locks = FILE_MUTATIONS
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    locks.retain(|_, lock| lock.strong_count() != 0);
    if let Some(lock) = locks.get(&key).and_then(Weak::upgrade) {
        return Ok(lock);
    }
    let lock = Arc::new(FileLock::new(()));
    locks.insert(key, Arc::downgrade(&lock));
    Ok(lock)
}

#[async_trait]
impl AgentTool for Tool {
    fn name(&self) -> &str {
        self.name
    }

    fn description(&self) -> &str {
        match self.name {
            "read" => {
                "Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete."
            }
            "bash" => {
                "Execute a bash command in the current working directory. Returns stdout and stderr. Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds."
            }
            "edit" => {
                "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes."
            }
            "write" => {
                "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories."
            }
            "grep" => {
                "Search file contents for a pattern. Returns matching lines with file paths and line numbers. Respects .gitignore. Output is truncated to 100 matches or 50KB (whichever is hit first). Long lines are truncated to 500 chars."
            }
            "find" => {
                "Search for files by glob pattern. Returns matching file paths relative to the search directory. Respects .gitignore. Output is truncated to 1000 results or 50KB (whichever is hit first)."
            }
            "ls" => {
                "List directory contents. Returns entries sorted alphabetically, with '/' suffix for directories. Includes dotfiles. Output is truncated to 500 entries or 50KB (whichever is hit first)."
            }
            "git_status" => {
                "Read-only Git working tree status (`git status --short --branch`) scoped to the current workspace. Leaves the repository untouched."
            }
            "git_diff" => {
                "Read-only Git diff (`git diff`, or staged diff when `staged: true`) scoped to the current workspace. Output is bounded and leaves the repository untouched."
            }
            "git_log" => {
                "Read-only recent Git commit history (`git log --oneline --decorate`). Optionally set `count` (1 to 50, default 10)."
            }
            _ => "",
        }
    }

    fn parameters(&self) -> Value {
        let string = |d: &str| json!({"type":"string","description":d});
        let number = |d: &str| json!({"type":"number","description":d});
        let boolean = |d: &str| json!({"type":"boolean","description":d});
        let (properties, required) = match self.name {
            "read" => (
                json!({
                    "path": string("Path to the file to read (relative or absolute)"),
                    "offset": number("Line number to start reading from (1-indexed)"),
                    "limit": number("Maximum number of lines to read")
                }),
                vec!["path"],
            ),
            "bash" => (
                json!({
                    "command": string("Shell command to execute"),
                    "timeout": number("Timeout in seconds (optional, no default timeout)")
                }),
                vec!["command"],
            ),
            "edit" => (
                json!({
                    "path": string("Path to the file to edit (relative or absolute)"),
                    "edits": {
                        "type":"array",
                        "description":"One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead.",
                        "items": {"type":"object", "properties":{
                            "oldText": string("Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call."),
                            "newText": string("Replacement text for this targeted edit.")
                        }, "required":["oldText","newText"]}
                    }
                }),
                vec!["path", "edits"],
            ),
            "write" => (
                json!({
                    "path": string("Path to the file to write (relative or absolute)"),
                    "content": string("Content to write to the file")
                }),
                vec!["path", "content"],
            ),
            "grep" => (
                json!({
                    "pattern": string("Search pattern (regex or literal string)"),
                    "path": string("Directory or file to search (default: current directory)"),
                    "glob": string("Filter files by glob pattern, e.g. '*.ts' or '**/*.spec.ts'"),
                    "ignoreCase": boolean("Case-insensitive search (default: false)"),
                    "literal": boolean("Treat pattern as literal string instead of regex (default: false)"),
                    "context": number("Number of lines to show before and after each match (default: 0)"),
                    "limit": number("Maximum number of matches to return (default: 100)")
                }),
                vec!["pattern"],
            ),
            "find" => (
                json!({
                    "pattern": string("Glob pattern to match files, e.g. '*.ts', '**/*.json', or 'src/**/*.spec.ts'"),
                    "path": string("Directory to search in (default: current directory)"),
                    "limit": number("Maximum number of results (default: 1000)")
                }),
                vec!["pattern"],
            ),
            "git_status" => (json!({}), Vec::new()),
            "git_diff" => (
                json!({
                    "staged": boolean("Inspect staged changes (`git diff --cached`) instead of unstaged working-tree changes (default: false)")
                }),
                Vec::new(),
            ),
            "git_log" => (
                json!({
                    "count": number("Number of recent commits to display (1 to 50, default 10)")
                }),
                Vec::new(),
            ),
            _ => (
                json!({
                    "path": string("Directory to list (default: current directory)"),
                    "limit": number("Maximum number of entries to return (default: 500)")
                }),
                Vec::new(),
            ),
        };
        let mut schema = json!({"type":"object","properties":properties});
        if !required.is_empty() {
            schema["required"] = json!(required);
        }
        schema
    }

    fn constrained_sampling(&self) -> Option<Value> {
        RUN.contains(&self.name)
            .then(|| json!({"type":"jsonSchema","strict":"prefer"}))
    }

    fn prepare_arguments(&self, mut args: Value) -> anyhow::Result<Value> {
        if self.name == "edit"
            && args.get("edits").is_none()
            && let Some(map) = args.as_object_mut()
            && let (Some(old), Some(new)) =
                (map.get("oldText").cloned(), map.get("newText").cloned())
        {
            map.remove("oldText");
            map.remove("newText");
            map.insert("edits".into(), json!([{"oldText":old,"newText":new}]));
        }
        Ok(args)
    }

    async fn execute(
        &self,
        id: &str,
        args: Value,
        cancel: CancellationToken,
        _on_update: ToolUpdateCallback,
    ) -> anyhow::Result<AgentToolResult> {
        let name = self.name;
        let state = self.state.clone();
        let id = id.to_owned();
        let file_guard = if matches!(name, "edit" | "write") {
            tokio::select! {
                biased;
                () = cancel.cancelled() => return Ok(AgentToolResult::error("Operation aborted")),
                guard = async {
                    let lock = mutation_lock(&state.cwd, string(&args, "path")).await?;
                    Ok::<_, std::io::Error>(lock.lock_owned().await)
                } => match guard {
                    Ok(guard) => Some(guard),
                    Err(error) => return Ok(AgentToolResult::error(error.to_string())),
                },
            }
        } else {
            None
        };
        let permit = tokio::select! {
            biased;
            () = cancel.cancelled() => return Ok(AgentToolResult::error("Operation aborted")),
            permit = state.slots.clone().acquire_owned() => permit?,
        };
        let outcome = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let _file_guard = file_guard;
            if cancel.is_cancelled() || !state.names.contains(&name) {
                return Err("Operation aborted or tool unavailable".into());
            }
            state.check()?;
            let mut mutation = matches!(name, "edit" | "write" | "bash")
                .then(|| state.journal.begin_mutation(&id, name, &args))
                .transpose()?;
            let result = match name {
                "bash" => shell::run(&state, &args, mutation.as_mut()),
                "git_status" => Ok(AgentToolResult::text(crate::git_review::status(&state.cwd))),
                "git_diff" => {
                    let staged = args.get("staged").and_then(Value::as_bool).unwrap_or(false);
                    Ok(AgentToolResult::text(crate::git_review::diff(
                        &state.cwd, staged,
                    )))
                }
                "git_log" => {
                    let count = number(&args, "count")
                        .and_then(|n| usize::try_from(n).ok())
                        .unwrap_or(crate::git_review::DEFAULT_LOG_COUNT);
                    Ok(AgentToolResult::text(crate::git_review::log(
                        &state.cwd, count,
                    )))
                }
                _ => files::run(&state, name, &args, mutation.as_mut()),
            };
            let result = result.unwrap_or_else(AgentToolResult::error);
            let result = sanitize(&state.credential, result);
            if let Some(mutation) = mutation {
                mutation.finish(&result)?;
            }
            Ok::<_, String>(result)
        })
        .await?;
        outcome.map_err(anyhow::Error::msg)
    }
}

fn sanitize(secret: &Credential, mut result: AgentToolResult) -> AgentToolResult {
    for text in &mut result.content {
        if let pi_ai::ContentBlock::Text { text, .. } = text {
            secret.redact(text);
        }
    }
    if let Some(details) = &mut result.details {
        secret.redact_json(details);
    }
    result
}

pub(super) fn system_prompt(names: &[&str], cwd: &Path) -> String {
    const DEFAULT_PREAMBLE: &str = "You are an expert coding assistant operating inside pi, a coding agent harness. You help users by reading files, executing commands, editing code, and writing new files.";

    let mut visible = Vec::new();
    let mut rules = Vec::new();
    if names.contains(&"bash")
        && names
            .iter()
            .all(|name| !matches!(*name, "grep" | "find" | "ls"))
    {
        rules.push("- Use bash for file operations like ls, rg, find");
    }
    for name in names {
        let snippet = match *name {
            "read" => {
                rules.push("- Use read to examine files instead of cat or sed.");
                "Read file contents"
            }
            "bash" => {
                rules.push("- You can inspect PI_* environment variables for current model and session details.");
                "Execute bash commands (ls, grep, find, etc.)"
            }
            "edit" => {
                rules.extend([
                    "- Use edit for precise changes (edits[].oldText must match exactly)",
                    "- When changing multiple separate locations in one file, use one edit call with multiple entries in edits[] instead of multiple edit calls",
                    "- Each edits[].oldText is matched against the original file, not after earlier edits are applied. Do not emit overlapping or nested edits. Merge nearby changes into one edit.",
                    "- Keep edits[].oldText as small as possible while still being unique in the file. Do not pad with large unchanged regions.",
                ]);
                "Make precise file edits with exact text replacement, including multiple disjoint edits in one call"
            }
            "write" => {
                rules.push("- Use write only for new files or complete rewrites.");
                "Create or overwrite files"
            }
            "grep" => "Search file contents for patterns (respects .gitignore)",
            "find" => "Find files by glob pattern (respects .gitignore)",
            "git_status" => "Read-only Git status for the workspace",
            "git_diff" => "Read-only Git diff for the workspace",
            "git_log" => "Read-only recent Git commit history",
            _ => "List directory contents",
        };
        visible.push(format!("- {name}: {snippet}"));
    }
    if visible.is_empty() {
        visible.push("(none)".into());
    }
    rules.extend([
        "- Be concise in your responses",
        "- Show file paths clearly when working with files",
    ]);
    let pi = workspace::open(cwd);
    let preamble = pi
        .as_ref()
        .and_then(|pi| workspace::prompt(pi, "SYSTEM.md"));
    let preamble = preamble.as_deref().unwrap_or(DEFAULT_PREAMBLE);
    let addendum = pi
        .as_ref()
        .and_then(|pi| workspace::prompt(pi, "APPEND_SYSTEM.md"))
        .map(|text| format!("\n\n<addendum>\n{text}\n</addendum>"))
        .unwrap_or_default();
    let context = files::project_context(cwd);
    let skills = pi
        .as_ref()
        .filter(|_| names.contains(&"read"))
        .and_then(|pi| workspace::skill_catalog(pi, cwd))
        .unwrap_or_default();
    format!(
        "{preamble}\n\n<tools>\n{}\n\nIn addition to the tools above, you may have access to other custom tools depending on the project.\n</tools>\n\n<rules>\n{}\n</rules>{addendum}{context}{skills}\n\n<cwd>\n{}\n</cwd>",
        visible.join("\n"),
        rules.join("\n"),
        cwd.display()
    )
}

fn string<'a>(args: &'a Value, name: &str) -> &'a str {
    args.get(name).and_then(Value::as_str).unwrap_or_default()
}
fn number(args: &Value, name: &str) -> Option<i64> {
    args.get(name)?.as_f64().map(|n| n as i64)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_mutation_lock_covers_symlink_aliases_only_for_the_same_file() {
        let work = tempfile::tempdir().expect("temporary workspace");
        let cwd = work.path();
        std::fs::write(cwd.join("target"), "contents").expect("create target");
        std::os::unix::fs::symlink("target", cwd.join("alias")).expect("create alias");
        let target = mutation_lock(cwd, "target").await.expect("target lock");
        let alias = mutation_lock(cwd, "alias").await.expect("alias lock");
        let unrelated = mutation_lock(cwd, "other").await.expect("unrelated lock");

        let held = target.lock().await;
        assert!(alias.try_lock().is_err());
        assert!(unrelated.try_lock().is_ok());
        drop(held);
        assert!(alias.try_lock().is_ok());
    }

    #[test]
    fn resolve_honors_settings_read_only_git_baseline_and_filters() {
        assert_eq!(
            resolve(Access::Full, &ToolFilter::Inherit, None).expect("default full"),
            ["read", "bash", "edit", "write"]
        );
        assert_eq!(
            resolve(Access::ReadOnly, &ToolFilter::Inherit, None).expect("default read-only"),
            [
                "read",
                "grep",
                "find",
                "ls",
                "git_status",
                "git_diff",
                "git_log"
            ]
        );
        // Configured defaultTools is honored and never enables omitted tools.
        assert_eq!(
            resolve(
                Access::Full,
                &ToolFilter::Inherit,
                Some(vec!["read", "grep"])
            )
            .expect("configured full"),
            ["read", "grep"]
        );
        assert_eq!(
            resolve(
                Access::ReadOnly,
                &ToolFilter::Inherit,
                Some(vec!["read", "grep"]),
            )
            .expect("configured read-only keeps disabled tools off"),
            ["read", "grep"]
        );
        assert_eq!(
            resolve(
                Access::ReadOnly,
                &ToolFilter::Inherit,
                Some(vec!["read", "bash", "edit", "write"]),
            )
            .expect("configured coding tools in read-only supply git baseline"),
            ["read", "git_status", "git_diff", "git_log"]
        );
        // Explicit filters intersect / subtract without enabling disabled tools.
        assert_eq!(
            resolve(Access::ReadOnly, &ToolFilter::Allow(vec![]), None).expect("empty allow"),
            Vec::<&str>::new()
        );
        assert_eq!(
            resolve(
                Access::ReadOnly,
                &ToolFilter::Allow(vec!["read".into(), "write".into(), "missing".into()]),
                None,
            )
            .expect("allow intersects"),
            ["read"]
        );
        assert_eq!(
            resolve(
                Access::ReadOnly,
                &ToolFilter::Deny(vec!["git_diff".into(), "missing".into()]),
                None,
            )
            .expect("deny subtracts"),
            ["read", "grep", "find", "ls", "git_status", "git_log"]
        );
        assert_eq!(
            resolve(Access::Full, &ToolFilter::Deny(vec![]), None).expect("empty deny"),
            ["read", "bash", "edit", "write"]
        );
    }
}
