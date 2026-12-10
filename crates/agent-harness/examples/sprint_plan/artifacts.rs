use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use agent_harness::policy::Access;
use agent_harness::selection::Selection;
use agent_harness::turn::Event;

use crate::types::SynthesisBundle;

/// Recorded metadata for one executed model turn.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct RecordedTurn {
    pub(crate) stage: String,
    pub(crate) lane: String,
    pub(crate) provider: String,
    pub(crate) transport: String,
    pub(crate) model: String,
    pub(crate) access: Access,
    pub(crate) workdir: String,
    pub(crate) prompt_file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) run_dir: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) observed_reads: Vec<String>,
}

/// Optional artifact recorder kept strictly outside the model turn workdir.
pub(crate) struct ArtifactRecorder {
    root: PathBuf,
}

impl ArtifactRecorder {
    pub(crate) fn create(root: &Path) -> Result<Self> {
        fs::create_dir_all(root.join("prompts"))
            .with_context(|| format!("create artifact prompts dir in {}", root.display()))?;
        Ok(Self {
            root: root.to_path_buf(),
        })
    }

    pub(crate) fn write_prompt(&self, name: &str, prompt: &str) -> Result<String> {
        let safe = name.replace(['/', '\\', ' '], "_");
        let rel = format!("prompts/{safe}.txt");
        let path = self.root.join(&rel);
        fs::write(&path, prompt)
            .with_context(|| format!("write prompt artifact {}", path.display()))?;
        Ok(rel)
    }

    pub(crate) fn write_turns(&self, turns: &[RecordedTurn]) -> Result<()> {
        let path = self.root.join("turns.json");
        let json = serde_json::to_string_pretty(turns).context("serialize turns.json")?;
        fs::write(&path, json).with_context(|| format!("write turn log {}", path.display()))?;
        Ok(())
    }

    pub(crate) fn write_routes(
        &self,
        critics: &BTreeMap<String, Selection>,
        editor: &Selection,
    ) -> Result<()> {
        let mut critic_map = BTreeMap::new();
        for (lane, sel) in critics {
            critic_map.insert(lane.clone(), route_summary(sel));
        }
        let doc = serde_json::json!({
            "critics": critic_map,
            "editor": route_summary(editor),
        });
        let path = self.root.join("routes.json");
        let json = serde_json::to_string_pretty(&doc).context("serialize routes.json")?;
        fs::write(&path, json)
            .with_context(|| format!("write routes artifact {}", path.display()))?;
        Ok(())
    }

    pub(crate) fn write_bundle(&self, bundle: &SynthesisBundle) -> Result<PathBuf> {
        let path = self.root.join("bundle.json");
        let json = serde_json::to_string_pretty(bundle).context("serialize bundle.json")?;
        fs::write(&path, json)
            .with_context(|| format!("write synthesis bundle {}", path.display()))?;
        Ok(path)
    }
}

pub(crate) fn load_bundle(path: &Path) -> Result<SynthesisBundle> {
    let raw = fs::read_to_string(path)
        .with_context(|| format!("read synthesis bundle {}", path.display()))?;
    serde_json::from_str(&raw).with_context(|| format!("parse synthesis bundle {}", path.display()))
}

fn route_summary(sel: &Selection) -> Value {
    serde_json::json!({
        "provider": sel.provider,
        "transport": sel.transport,
        "model": sel.model,
        "effort": sel.effort,
        "source": sel.source,
        "access": sel.policy.access,
    })
}

/// Extracts observed tool or file-read references from streamed turn events
/// and (when available) the persisted `events.jsonl` file, covering both
/// Codex (`command_execution`, `commandExecution`, `file_change`, `mcp_tool_call`)
/// and Claude (`session.tool.input.started`, `session.tool.called`).
pub(crate) fn extract_observed_reads(events: &[Event], run_dir: Option<&Path>) -> Vec<String> {
    let mut tool_names = BTreeMap::new();
    let mut found = Vec::new();

    for event in events {
        if let Ok(val) = serde_json::from_str::<Value>(event.data.get()) {
            collect_event(&event.kind, &val, &mut tool_names, &mut found);
        }
    }
    if let Some(dir) = run_dir
        && let Ok(raw) = fs::read_to_string(dir.join("events.jsonl"))
    {
        for line in raw.lines() {
            if let Ok(val) = serde_json::from_str::<Value>(line) {
                if let (Some(kind), Some(data)) =
                    (val.get("type").and_then(Value::as_str), val.get("data"))
                {
                    collect_event(kind, data, &mut tool_names, &mut found);
                } else {
                    collect_tool_references(&val, &mut found);
                }
            }
        }
    }
    found.sort();
    found.dedup();
    found
}

fn collect_event(
    kind: &str,
    data: &Value,
    tool_names: &mut BTreeMap<String, String>,
    out: &mut Vec<String>,
) {
    match kind {
        "session.tool.input.started" => {
            if let Some(map) = data.as_object() {
                if let (Some(id), Some(name)) = (
                    map.get("id").and_then(Value::as_str),
                    map.get("name").and_then(Value::as_str),
                ) && !id.is_empty()
                    && !name.is_empty()
                {
                    tool_names.insert(id.to_owned(), name.to_owned());
                }
                if let Some(name) = map.get("name").and_then(Value::as_str)
                    && !name.trim().is_empty()
                {
                    out.push(format!("session.tool.input.started:name={name}"));
                }
            }
        }
        "session.tool.called" => {
            if let Some(map) = data.as_object() {
                let tool_label = map
                    .get("id")
                    .and_then(Value::as_str)
                    .and_then(|id| tool_names.get(id))
                    .map(|name| format!("session.tool.called({name})"))
                    .unwrap_or_else(|| "session.tool.called".to_owned());
                if let Some(input) = map.get("input").and_then(Value::as_object) {
                    for key in ["file_path", "path", "command", "pattern", "glob"] {
                        if let Some(s) = input.get(key).and_then(Value::as_str)
                            && !s.trim().is_empty()
                        {
                            out.push(format!("{tool_label}:input.{key}={s}"));
                        }
                    }
                }
            }
        }
        _ => collect_tool_references(data, out),
    }
}

fn collect_tool_references(val: &Value, out: &mut Vec<String>) {
    match val {
        Value::Object(map) => {
            if let Some(kind) = map.get("type").and_then(Value::as_str)
                && matches!(
                    kind,
                    "command_execution"
                        | "commandExecution"
                        | "file_change"
                        | "tool_use"
                        | "mcp_tool_call"
                )
            {
                for key in ["command", "file_path", "path", "pattern", "name"] {
                    if let Some(s) = map.get(key).and_then(Value::as_str)
                        && !s.trim().is_empty()
                    {
                        out.push(format!("{kind}:{key}={s}"));
                    }
                }
                if let Some(input) = map.get("input").and_then(Value::as_object) {
                    for key in ["file_path", "path", "command", "pattern", "glob"] {
                        if let Some(s) = input.get(key).and_then(Value::as_str)
                            && !s.trim().is_empty()
                        {
                            out.push(format!("{kind}:input.{key}={s}"));
                        }
                    }
                }
            }
            for child in map.values() {
                collect_tool_references(child, out);
            }
        }
        Value::Array(items) => {
            for item in items {
                collect_tool_references(item, out);
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::value::RawValue;

    fn make_event(kind: &str, data: Value) -> Event {
        Event {
            kind: kind.to_owned(),
            data: RawValue::from_string(data.to_string()).expect("raw json"),
            native_ref: None,
        }
    }

    #[test]
    fn extracts_codex_and_claude_observed_tool_reads_from_events_and_jsonl() {
        let events = vec![
            make_event(
                "item.completed",
                serde_json::json!({
                    "item": {
                        "id": "cmd_1",
                        "type": "command_execution",
                        "command": "cat crates/agent-harness/src/session.rs"
                    }
                }),
            ),
            make_event(
                "session.tool.input.started",
                serde_json::json!({
                    "assistantMessageID": "msg_1",
                    "id": "toolu_1",
                    "name": "Read"
                }),
            ),
            make_event(
                "session.tool.called",
                serde_json::json!({
                    "assistantMessageID": "msg_1",
                    "id": "toolu_1",
                    "input": {
                        "file_path": "crates/agent-harness/src/selection.rs"
                    },
                    "executed": true
                }),
            ),
        ];

        let dir = tempfile::tempdir().expect("tempdir");
        let jsonl = concat!(
            "{\"type\":\"session.tool.input.started\",\"data\":{\"assistantMessageID\":\"m2\",\"id\":\"toolu_2\",\"name\":\"Grep\"}}\n",
            "{\"type\":\"session.tool.called\",\"data\":{\"assistantMessageID\":\"m2\",\"id\":\"toolu_2\",\"input\":{\"pattern\":\"MODE_PLAN\",\"path\":\"crates/agent-harness/src\"},\"executed\":true}}\n"
        );
        fs::write(dir.path().join("events.jsonl"), jsonl).expect("write events.jsonl");

        let reads = extract_observed_reads(&events, Some(dir.path()));
        assert!(
            reads.contains(
                &"command_execution:command=cat crates/agent-harness/src/session.rs".to_owned()
            ),
            "missing Codex command_execution: {reads:?}"
        );
        assert!(
            reads.contains(
                &"session.tool.called(Read):input.file_path=crates/agent-harness/src/selection.rs"
                    .to_owned()
            ),
            "missing Claude Read tool call: {reads:?}"
        );
        assert!(
            reads.contains(
                &"session.tool.called(Grep):input.path=crates/agent-harness/src".to_owned()
            ),
            "missing Claude Grep path from events.jsonl: {reads:?}"
        );
        assert!(
            reads.contains(&"session.tool.called(Grep):input.pattern=MODE_PLAN".to_owned()),
            "missing Claude Grep pattern from events.jsonl: {reads:?}"
        );
    }
}
