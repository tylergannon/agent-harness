//! Headless Go Pi compaction over the validated v3 projection.

use std::collections::{BTreeSet, HashMap};
use std::io::{self, Read};
use std::path::Path;

use pi_ai::{ContentBlock, Context, Message, StopReason, ThinkingLevel, Usage, UserContent};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::checkpoint::open_regular;
use super::history::{Projected, Projection};
use super::state::{Journal, user_message};
use super::transport::{Authority, stream};
use crate::durable;

include!("summary_prompts.rs");

const MAX_SETTINGS: u64 = 256 * 1024;

pub(super) struct Settings(Value);

impl Settings {
    pub(super) fn load(workdir: &Path, root: &Path) -> io::Result<Self> {
        let mut merged = read_settings(&root.join("agent"))?;
        merge(&mut merged, read_settings(&workdir.join(".pi"))?);
        Ok(Self(merged))
    }

    pub(super) fn load_workspace(workdir: &Path) -> io::Result<Self> {
        Ok(Self(read_settings(&workdir.join(".pi"))?))
    }

    pub(super) fn default_tools(&self) -> Option<Vec<&str>> {
        Some(
            self.0["defaultTools"]
                .as_array()?
                .iter()
                .filter_map(Value::as_str)
                .collect(),
        )
    }

    pub(super) fn thinking(&self, model: &pi_ai::Model, retained: &Projection) -> ThinkingLevel {
        retained
            .thinking
            .or_else(|| {
                let key = format!("{}/{}", model.provider, model.id);
                let per_model = retained
                    .entries
                    .is_empty()
                    .then(|| self.0["modelThinkingLevels"][key].as_str())
                    .flatten();
                per_model
                    .or_else(|| self.0["defaultThinkingLevel"].as_str())?
                    .parse()
                    .ok()
            })
            .unwrap_or(ThinkingLevel::Medium)
    }

    pub(super) fn compaction(&self, model: &str) -> Option<Limits> {
        let value = &self.0["compaction"];
        if value["enabled"].as_bool() == Some(false) {
            return None;
        }
        let tokens = |name, default| {
            let ordinary = &value[name];
            let override_value = &value["modelOverrides"][model][name];
            let ordinary = if ordinary.is_null() {
                default
            } else {
                token_number(ordinary)?
            };
            if override_value.is_null() {
                Some(ordinary)
            } else {
                token_number(override_value)
            }
        };
        Some(Limits {
            reserve: tokens("reserveTokens", 16_384)?,
            recent: tokens("keepRecentTokens", 20_000)?,
        })
    }
}

fn token_number(value: &Value) -> Option<u64> {
    const MAX_SAFE_INTEGER: f64 = 9_007_199_254_740_991.0;
    let number = value.as_f64()?;
    (number.fract() == 0.0 && (0.0..=MAX_SAFE_INTEGER).contains(&number)).then_some(number as u64)
}

fn read_settings(directory: &Path) -> io::Result<Value> {
    match std::fs::symlink_metadata(directory) {
        Ok(meta) if meta.is_dir() => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(json!({})),
        Ok(_) => {
            return Err(io::Error::other(
                "Pi settings directory must be a real directory",
            ));
        }
        Err(error) => return Err(error),
    }
    let file = match open_regular(&directory.join("settings.json"), false) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(json!({})),
        Err(error) => return Err(error),
    };
    let mut raw = Vec::new();
    file.take(MAX_SETTINGS + 1).read_to_end(&mut raw)?;
    if raw.len() as u64 > MAX_SETTINGS {
        return Err(io::Error::other("Pi settings exceed 256 KiB"));
    }
    let value = serde_json::from_slice::<Value>(&raw)
        .map_err(|_| io::Error::other("invalid Pi settings JSON"))?;
    if !value.is_object() {
        return Err(io::Error::other("Pi settings must be a JSON object"));
    }
    Ok(value)
}

fn merge(base: &mut Value, project: Value) {
    match (base, project) {
        (Value::Object(base), Value::Object(project)) => {
            for (key, value) in project {
                merge(base.entry(key).or_insert(Value::Null), value);
            }
        }
        (_, Value::Null) => {}
        (base, project) => *base = project,
    }
}

pub(super) fn copy_agent_settings(parent: &Path, child: &Path) -> io::Result<()> {
    let parent = read_settings(&parent.join("agent"))?;
    // Only the settings consumed by this runtime belong to the child.
    let mut child_settings = json!({});
    for name in [
        "compaction",
        "defaultTools",
        "defaultThinkingLevel",
        "modelThinkingLevels",
    ] {
        if let Some(value) = parent.get(name) {
            child_settings[name] = value.clone();
        }
    }
    durable::write(&child.join("agent/settings.json"), &child_settings)
}

pub(super) struct Limits {
    reserve: u64,
    recent: u64,
}

impl Limits {
    fn threshold(&self, tokens: u64, window: u64) -> bool {
        // Avoid overflow while retaining Go's signed window-minus-reserve comparison.
        self.reserve > window || tokens > window - self.reserve
    }
}

pub(super) struct Compact<'a> {
    pub(super) authority: &'a Authority,
    pub(super) journal: &'a Journal,
    pub(super) settings: &'a Settings,
    pub(super) effort: Option<ThinkingLevel>,
    pub(super) native_id: &'a str,
    pub(super) cancel: &'a CancellationToken,
}

impl Compact<'_> {
    pub(super) async fn apply(
        &self,
        projection: &Projection,
        overflow: bool,
    ) -> Result<bool, String> {
        let Some(limits) = self.settings.compaction(&self.authority.model.id) else {
            return Ok(false);
        };
        let previous = projection
            .entries
            .first()
            .and_then(|first| first.previous_summary.as_deref());
        let start = usize::from(previous.is_some());
        let entries = &projection.entries[start..];
        if entries.is_empty() || (!overflow && !has_recent_assistant(projection)) {
            return Ok(false);
        }
        let messages: Vec<_> = projection.messages().cloned().collect();
        let snapshot = pi_ai::transcript::current_system_message(&messages);
        let tokens = estimate(projection, snapshot.as_ref());
        if !overflow && !limits.threshold(tokens, self.authority.model.context_window) {
            return Ok(false);
        }
        let Some(cut) = cut_point(entries, limits.recent, overflow) else {
            return Ok(false);
        };
        let turn_start = entries[..cut].iter().rposition(turn_start);
        let split = turn_start.filter(|_| !turn_start_at(entries, cut));
        let history_end = split.unwrap_or(cut);
        let prior = conversation(&entries[..history_end]);
        let turn = split
            .map(|start| conversation(&entries[start..cut]))
            .unwrap_or_default();
        if prior.is_empty() && turn.is_empty() {
            return Ok(false);
        }
        let mut usage = Usage::default();
        let mut summary = if prior.is_empty() {
            previous.unwrap_or("No prior history.").into()
        } else {
            let mut prompt = format!("<conversation>\n{prior}\n</conversation>\n\n");
            if let Some(previous) = previous.filter(|summary| !summary.is_empty()) {
                prompt.push_str(&format!("<previous-summary>\n{previous}\n</previous-summary>\n\n{UPDATE}{UPDATE_INSTRUCTIONS}"));
            } else {
                prompt.push_str(SUMMARY);
            }
            let (text, reported) = self
                .summarize(prompt, limits.reserve * 4 / 5, projection)
                .await?;
            usage = reported;
            text
        };
        if !turn.is_empty() {
            let prompt = format!("# Conversation\n{turn}\n\n# Instructions\n{TURN_PREFIX}");
            let (prefix, reported) = self
                .summarize(prompt, limits.reserve / 2, projection)
                .await?;
            summary.push_str("\n\n---\n\n**Turn Context (split turn):**\n\n");
            summary.push_str(&prefix);
            usage = add_usage(usage, reported);
        }
        let details = file_details(&entries[..cut]);
        for (field, tag) in [
            ("readFiles", "read-files"),
            ("modifiedFiles", "modified-files"),
        ] {
            let paths = &details[field];
            let paths: Vec<_> = paths
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .collect();
            if !paths.is_empty() {
                summary.push_str(&format!("\n\n<{tag}>\n{}\n</{tag}>", paths.join("\n")));
            }
        }
        if self.cancel.is_cancelled() {
            return Err("Pi compaction cancelled".into());
        }
        let mut entry = json!({
            "type":"compaction", "summary":summary, "firstKeptEntryId":entries[cut].id,
            "tokensBefore":tokens, "usage":usage, "details":details,
        });
        if let Some(snapshot) = snapshot {
            entry["systemMessage"] =
                serde_json::to_value(Message::System(snapshot)).map_err(|e| e.to_string())?;
        }
        self.journal.append(entry)?;
        Ok(true)
    }

    async fn summarize(
        &self,
        mut prompt: String,
        cap: u64,
        projection: &Projection,
    ) -> Result<(String, Usage), String> {
        self.authority.credential.redact(&mut prompt);
        if prompt.len() > super::history::MAX_CONTEXT {
            return Err("Pi summary prompt exceeds 4 MiB".into());
        }
        let options = pi_ai::StreamOptions {
            cancel: self.cancel.clone(),
            session_id: Some(self.native_id.into()),
            reasoning: super::transport::reasoning(&self.authority.model).map(|_| {
                self.effort
                    .unwrap_or_else(|| self.settings.thinking(&self.authority.model, projection))
            }),
            max_tokens: (cap > 0).then_some(cap.min(self.authority.model.max_tokens)),
            ..self.authority.options.clone()
        };
        let context = Context {
            system_prompt: Some(SYSTEM.into()),
            messages: vec![user_message(prompt)],
            tools: Vec::new(),
        };
        let answer = stream(&self.authority.model, &context, options)
            .result(&self.authority.model)
            .await;
        if answer.stop_reason != StopReason::Stop || answer.tool_calls().next().is_some() {
            return Err("Pi summary did not finish with a complete text response".into());
        }
        let text = text_blocks(&answer.content, "\n");
        if text.trim().is_empty() {
            return Err("Pi summary contains no text".into());
        }
        Ok((text, answer.usage))
    }
}

fn add_usage(mut left: Usage, right: Usage) -> Usage {
    left.input = left.input.saturating_add(right.input);
    left.output = left.output.saturating_add(right.output);
    left.cache_read = left.cache_read.saturating_add(right.cache_read);
    left.cache_write = left.cache_write.saturating_add(right.cache_write);
    left.total_tokens = left.total_tokens.saturating_add(right.total_tokens);
    left.cost.input += right.cost.input;
    left.cost.output += right.cost.output;
    left.cost.cache_read += right.cost.cache_read;
    left.cost.cache_write += right.cost.cache_write;
    left.cost.total += right.cost.total;
    left
}

fn has_recent_assistant(projection: &Projection) -> bool {
    // A kept assistant predates its compaction and cannot immediately trigger again.
    let last_cut = projection.compaction_branch_index();
    projection.entries.iter().any(|entry| {
        last_cut.is_none_or(|cut| entry.branch_index > cut)
            && entry.messages.iter().any(|message| {
                matches!(message, Message::Assistant(assistant)
                if !matches!(assistant.stop_reason, StopReason::Aborted | StopReason::Error))
            })
    })
}

fn estimate(projection: &Projection, system: Option<&pi_ai::SystemMessage>) -> u64 {
    let invalidated = projection.usage_boundary();
    let mut trailing: u64 = 0;
    for entry in projection.entries.iter().rev() {
        for message in entry.messages.iter().rev() {
            if let Message::Assistant(assistant) = message
                && entry.branch_index >= invalidated
                && !matches!(
                    assistant.stop_reason,
                    StopReason::Error | StopReason::Aborted
                )
            {
                let usage = assistant.usage;
                let tokens = if usage.total_tokens > 0 {
                    usage.total_tokens
                } else {
                    usage
                        .input
                        .saturating_add(usage.output)
                        .saturating_add(usage.cache_read)
                        .saturating_add(usage.cache_write)
                };
                if tokens > 0 {
                    return tokens.saturating_add(trailing);
                }
            }
            trailing = trailing.saturating_add(message_tokens(message));
        }
    }
    let system_tokens = system.map_or(0, estimate_system);
    system_tokens
        + projection
            .messages()
            .filter(|message| !matches!(message, Message::System(_)))
            .map(message_tokens)
            .sum::<u64>()
}

fn estimate_system(system: &pi_ai::SystemMessage) -> u64 {
    let tokens = |len: usize| len.div_ceil(4) as u64;
    tokens(pi_ai::transcript::system_message_text(system).len())
        + system
            .tools_added
            .as_ref()
            .map_or(0, |tools| tokens(go_json_len(tools)))
        + system
            .tools_removed
            .as_ref()
            .map_or(0, |tools| tokens(go_json_len(tools)))
}

fn go_json_len(value: &impl serde::Serialize) -> usize {
    serde_json::to_string(value).map_or(16, |s| crate::turn::go_escape_raw(&s).len())
}

fn message_tokens(message: &Message) -> u64 {
    let content_len = |blocks: &[ContentBlock], assistant: bool| {
        blocks
            .iter()
            .map(|block| match block {
                ContentBlock::Text { text, .. } => text.len(),
                ContentBlock::Image { .. } if !assistant => 4800,
                ContentBlock::Thinking { thinking, .. } if assistant => thinking.len(),
                ContentBlock::ToolCall(call) if assistant => {
                    call.name.len() + go_json_len(&call.arguments)
                }
                _ => 0,
            })
            .sum::<usize>()
    };
    let chars = match message {
        Message::System(system) => return estimate_system(system),
        Message::User(user) => match &user.content {
            UserContent::Text(text) => text.len(),
            UserContent::Blocks(blocks) => content_len(blocks, false),
        },
        Message::Assistant(assistant) => content_len(&assistant.content, true),
        Message::ToolResult(result) => content_len(&result.content, false),
        Message::Custom(custom) => custom.str_field("summary").map_or(0, str::len),
    };
    chars.div_ceil(4) as u64
}

fn turn_start(entry: &Projected) -> bool {
    entry
        .messages
        .iter()
        .any(|message| matches!(message, Message::User(_) | Message::Custom(_)))
}

fn turn_start_at(entries: &[Projected], cut: usize) -> bool {
    turn_start(&entries[cut])
}

fn cut_point(entries: &[Projected], recent: u64, overflow: bool) -> Option<usize> {
    let cut_points: Vec<_> = entries
        .iter()
        .enumerate()
        .filter_map(|(i, entry)| {
            (turn_start(entry)
                || (!overflow
                    && entry
                        .messages
                        .iter()
                        .any(|message| matches!(message, Message::Assistant(_)))))
            .then_some(i)
        })
        .collect();
    let mut cut = *cut_points.first()?;
    let mut tokens: u64 = 0;
    for (index, entry) in entries.iter().enumerate().rev() {
        let count = entry.messages.iter().map(message_tokens).sum::<u64>();
        if count == 0 {
            continue;
        }
        tokens = tokens.saturating_add(count);
        if tokens >= recent {
            cut = cut_points
                .iter()
                .copied()
                .find(|&candidate| candidate >= index)
                .or_else(|| cut_points.last().copied())?;
            break;
        }
    }
    while cut > 0 && entries[cut - 1].messages.is_empty() {
        cut -= 1;
    }
    Some(cut)
}

fn text_blocks(blocks: &[ContentBlock], separator: &str) -> String {
    blocks
        .iter()
        .filter_map(ContentBlock::as_text)
        .collect::<Vec<_>>()
        .join(separator)
}

fn conversation(entries: &[Projected]) -> String {
    let mut parts = Vec::new();
    for message in entries.iter().flat_map(|entry| &entry.messages) {
        match message {
            Message::User(user) => {
                let text = match &user.content {
                    UserContent::Text(text) => text.clone(),
                    UserContent::Blocks(blocks) => text_blocks(blocks, ""),
                };
                if !text.is_empty() {
                    parts.push(format!("[User]: {text}"));
                }
            }
            Message::Assistant(assistant) => {
                let thinking = assistant
                    .content
                    .iter()
                    .filter_map(|block| match block {
                        ContentBlock::Thinking {
                            thinking,
                            redacted: false,
                            ..
                        } => Some(thinking.as_str()),
                        _ => None,
                    })
                    .collect::<Vec<_>>()
                    .join("\n");
                if !thinking.is_empty() {
                    parts.push(format!("[Assistant thinking]: {thinking}"));
                }
                let text = text_blocks(&assistant.content, "\n");
                if !text.is_empty() {
                    parts.push(format!("[Assistant]: {text}"));
                }
                let calls: Vec<_> = assistant
                    .tool_calls()
                    .map(|call| {
                        let sorted: std::collections::BTreeMap<_, _> =
                            call.arguments.iter().collect();
                        let args = sorted
                            .into_iter()
                            .map(|(key, value)| {
                                format!("{key}={}", crate::turn::go_escape_raw(&value.to_string()))
                            })
                            .collect::<Vec<_>>()
                            .join(", ");
                        format!("{}({args})", call.name)
                    })
                    .collect();
                if !calls.is_empty() {
                    parts.push(format!("[Assistant tool calls]: {}", calls.join("; ")));
                }
            }
            Message::ToolResult(result) => {
                let mut text = text_blocks(&result.content, "");
                if text.len() > 2000 {
                    text.truncate(text.floor_char_boundary(2000));
                    text.push_str("... [truncated]");
                }
                if !text.is_empty() {
                    parts.push(format!("[Tool result]: {text}"));
                }
            }
            _ => {}
        }
    }
    parts.join("\n\n")
}

fn file_details(entries: &[Projected]) -> Value {
    let mut calls = HashMap::new();
    let mut read = BTreeSet::new();
    let mut modified = BTreeSet::new();
    for message in entries.iter().flat_map(|entry| &entry.messages) {
        match message {
            Message::Assistant(assistant) => {
                calls.clear();
                for call in assistant.tool_calls() {
                    let Some(path) =
                        call.arguments
                            .get("path")
                            .and_then(Value::as_str)
                            .filter(|path| {
                                !path.is_empty()
                                    && path.len() <= 4096
                                    && !path
                                        .chars()
                                        .any(|c| c.is_control() || matches!(c, '<' | '>'))
                            })
                    else {
                        continue;
                    };
                    calls.insert(call.id.as_str(), (call.name.as_str(), path));
                }
            }
            Message::ToolResult(result) if !result.is_error => {
                if let Some((name, path)) = calls.remove(result.tool_call_id.as_str())
                    && name == result.tool_name
                {
                    match name {
                        "read" => {
                            read.insert(path);
                        }
                        "write" | "edit" => {
                            modified.insert(path);
                        }
                        _ => {}
                    }
                }
            }
            Message::User(_) => calls.clear(),
            _ => {}
        }
    }
    json!({"readFiles": read.difference(&modified).collect::<Vec<_>>(), "modifiedFiles": modified})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_tool_arrays_filter_nonstrings_without_falling_back() {
        assert_eq!(
            Settings(json!({"defaultTools":["read", null, 3]})).default_tools(),
            Some(vec!["read"])
        );
        assert_eq!(
            Settings(json!({"defaultTools":[]})).default_tools(),
            Some(Vec::new())
        );
        assert_eq!(
            Settings(json!({"defaultTools":[null, false]})).default_tools(),
            Some(Vec::new())
        );
        assert_eq!(Settings(json!({"defaultTools":null})).default_tools(), None);
    }

    #[test]
    fn project_compaction_deep_merges_agent_settings_and_model_overrides() {
        let mut saved = json!({"compaction":{
            "enabled":false, "reserveTokens":500, "keepRecentTokens":200,
            "modelOverrides":{"m":{"reserveTokens":600}}}});
        merge(
            &mut saved,
            json!({"compaction":{"enabled":true, "keepRecentTokens":null,
            "modelOverrides":{"m":{"keepRecentTokens":40}}}}),
        );
        let settings = Settings(saved);
        let ordinary = settings
            .compaction("other")
            .expect("resolved project settings");
        assert_eq!((ordinary.reserve, ordinary.recent), (500, 200));
        let model = settings
            .compaction("m")
            .expect("resolved per-model override");
        assert_eq!((model.reserve, model.recent), (600, 40));
    }
}
