use std::borrow::Cow;

use pi_ai::{ContentBlock, Message, ThinkingLevel, Usage, UserContent};
use serde::Deserialize;

use super::{ReadError, validate_time};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Entry {
    pub(super) id: String,
    pub(super) parent_id: Option<String>,
    timestamp: String,
    #[serde(flatten)]
    pub(super) kind: Kind,
}

#[derive(Deserialize)]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase"
)]
pub(super) enum Kind {
    Message {
        #[serde(deserialize_with = "message")]
        message: Box<Message>,
    },
    ThinkingLevelChange {
        thinking_level: ThinkingLevel,
    },
    ModelChange {
        provider: String,
        model_id: String,
    },
    Usage {
        kind: String,
        provider: String,
        model: String,
        usage: Usage,
        note: Option<String>,
    },
    Compaction {
        summary: String,
        first_kept_entry_id: String,
        tokens_before: u64,
        usage: Option<Usage>,
        from_hook: Option<bool>,
        system_message: Option<pi_ai::SystemMessage>,
    },
    BranchSummary {
        from_id: String,
        summary: String,
        usage: Option<Usage>,
        from_hook: Option<bool>,
    },
    Custom {
        custom_type: String,
    },
    CustomMessage {
        custom_type: String,
        content: Option<UserContent>,
        #[serde(rename = "display")]
        _display: bool,
    },
    ContextEdit {
        target_id: String,
        replacement: Option<Replacement>,
    },
    Label {
        target_id: String,
        label: Option<String>,
    },
    SessionInfo {
        name: Option<String>,
    },
}

#[derive(Deserialize)]
pub(super) struct Replacement {
    content: Option<Vec<ContentBlock>>,
}

#[derive(Deserialize)]
struct RecordType<'a> {
    #[serde(rename = "type", borrow)]
    kind: Cow<'a, str>,
}

pub(super) fn decode(raw: &[u8]) -> Result<Option<Entry>, ReadError> {
    let invalid = |_| ReadError::Invalid("malformed or invalid JSONL record");
    let tag: RecordType<'_> = serde_json::from_slice(raw).map_err(invalid)?;
    match tag.kind.as_ref() {
        "session" => return Err(ReadError::Invalid("unexpected second header")),
        "message"
        | "thinking_level_change"
        | "model_change"
        | "usage"
        | "compaction"
        | "branch_summary"
        | "custom"
        | "custom_message"
        | "context_edit"
        | "label"
        | "session_info" => {}
        _ => return Ok(None),
    }
    let entry: Entry = serde_json::from_slice(raw).map_err(invalid)?;
    if !identifier(&entry.id) || entry.parent_id.as_deref().is_some_and(|id| !identifier(id)) {
        return Err(ReadError::Invalid("invalid entry ID"));
    }
    validate_time(&entry.timestamp)?;
    entry.kind.validate()?;
    Ok(Some(entry))
}

fn identifier(id: &str) -> bool {
    !id.is_empty() && id.len() <= 128 && !id.chars().any(char::is_control)
}

impl Kind {
    fn validate(&self) -> Result<(), ReadError> {
        let valid = match self {
            Self::Message { .. } | Self::ThinkingLevelChange { .. } => true,
            Self::ModelChange { provider, model_id } => {
                !provider.is_empty() && !model_id.is_empty()
            }
            Self::Usage {
                kind,
                provider,
                model,
                usage,
                note,
            } => {
                !kind.is_empty()
                    && !provider.is_empty()
                    && !model.is_empty()
                    && usage.cost.total.is_finite()
                    && note
                        .as_ref()
                        .is_none_or(|text| text.len() <= super::MAX_LINE)
            }
            Self::Compaction {
                first_kept_entry_id,
                tokens_before,
                usage,
                from_hook,
                system_message,
                ..
            } => {
                identifier(first_kept_entry_id)
                    && i64::try_from(*tokens_before).is_ok()
                    && valid_metadata(*usage, *from_hook)
                    && system_message.as_ref().is_none_or(valid_system)
            }
            Self::BranchSummary {
                from_id,
                summary: _,
                usage,
                from_hook,
            } => identifier(from_id) && valid_metadata(*usage, *from_hook),
            Self::Custom { custom_type } => !custom_type.is_empty(),
            Self::CustomMessage { custom_type, .. } => !custom_type.is_empty(),
            Self::ContextEdit { target_id, .. } => identifier(target_id),
            Self::Label { target_id, label } => {
                identifier(target_id)
                    && label
                        .as_ref()
                        .is_none_or(|text| text.len() <= super::MAX_LINE)
            }
            Self::SessionInfo { name } => name
                .as_ref()
                .is_none_or(|text| text.len() <= super::MAX_LINE),
        };
        if !valid {
            return Err(ReadError::Invalid("invalid payload in recognized entry"));
        }
        Ok(())
    }
}

fn valid_metadata(usage: Option<Usage>, _from_hook: Option<bool>) -> bool {
    usage.is_none_or(|usage| usage.cost.total.is_finite())
}

fn valid_system(system: &pi_ai::SystemMessage) -> bool {
    system
        .sections
        .iter()
        .flatten()
        .all(|(_, value)| value.is_string() || value.is_null())
        && system
            .tools_added
            .iter()
            .flatten()
            .all(|tool| !tool.name.is_empty() && tool.parameters.is_object())
        && system
            .tools_removed
            .iter()
            .flatten()
            .all(|tool| !tool.name.is_empty())
}

fn message<'de, D: serde::Deserializer<'de>>(decoder: D) -> Result<Box<Message>, D::Error> {
    use serde::de::Error;
    let mut value = serde_json::Value::deserialize(decoder)?;
    // Go encodes a nil content list as null and accepts it on read.
    if value.get("content").is_some_and(serde_json::Value::is_null) {
        value["content"] = serde_json::json!([]);
    }
    let message: Message = serde_json::from_value(value).map_err(D::Error::custom)?;
    match &message {
        Message::System(system) if !valid_system(system) => {
            return Err(D::Error::custom("invalid system message"));
        }
        Message::Assistant(assistant)
            if assistant
                .tool_calls()
                .any(|call| !identifier(&call.id) || call.name.is_empty()) =>
        {
            return Err(D::Error::custom("invalid tool call"));
        }
        Message::ToolResult(result)
            if !identifier(&result.tool_call_id) || result.tool_name.is_empty() =>
        {
            return Err(D::Error::custom("invalid tool result"));
        }
        Message::Custom(custom) => validate_custom(custom).map_err(D::Error::custom)?,
        _ => {}
    }
    Ok(Box::new(message))
}

fn validate_custom(custom: &pi_ai::CustomMessage) -> Result<(), &'static str> {
    use serde_json::Value;
    let fields = &custom.fields;
    let has_text = |name| fields.get(name).is_some_and(Value::is_string);
    let valid = fields
        .get("timestamp")
        .is_some_and(|v| v.as_i64().is_some())
        && match custom.role.as_str() {
            "custom" => {
                has_text("customType")
                    && fields.get("display").is_some_and(Value::is_boolean)
                    && fields
                        .get("content")
                        .is_none_or(|v| v.is_null() || UserContent::deserialize(v).is_ok())
            }
            "bashExecution" => {
                has_text("command")
                    && has_text("output")
                    && fields.get("cancelled").is_some_and(Value::is_boolean)
                    && fields.get("truncated").is_some_and(Value::is_boolean)
                    && fields
                        .get("exitCode")
                        .is_none_or(|v| v.is_null() || v.as_i64().is_some())
                    && fields.get("fullOutputPath").is_none_or(Value::is_string)
                    && fields
                        .get("excludeFromContext")
                        .is_none_or(Value::is_boolean)
            }
            "branchSummary" => {
                has_text("summary")
                    && fields
                        .get("fromId")
                        .is_none_or(|v| v.is_null() || v.is_string())
            }
            "compactionSummary" => {
                has_text("summary")
                    && fields
                        .get("tokensBefore")
                        .is_some_and(|v| v.as_u64().is_some())
            }
            _ => false,
        };
    valid
        .then_some(())
        .ok_or("invalid Go message role or payload")
}

const COMPACTION_PREFIX: &str = "The conversation history before this point was compacted into the following summary:\n\n<summary>\n";
const BRANCH_PREFIX: &str =
    "The following is a summary of a branch that this conversation came back from:\n\n<summary>\n";

fn summary_role(role: &str, summary: String, timestamp: i64) -> Message {
    Message::Custom(pi_ai::CustomMessage::new(
        role,
        serde_json::Map::from_iter([
            ("summary".into(), summary.into()),
            ("timestamp".into(), timestamp.into()),
        ]),
    ))
}

impl Entry {
    pub(super) fn messages(self, active_compaction: bool) -> Vec<Message> {
        let timestamp = || {
            humantime::parse_rfc3339_weak(&self.timestamp)
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        };
        match self.kind {
            Kind::Message { message } => vec![*message],
            Kind::Compaction {
                summary,
                system_message,
                ..
            } if active_compaction => {
                let mut result = Vec::with_capacity(2);
                result.extend(system_message.map(Message::System));
                result.push(summary_role("compactionSummary", summary, timestamp()));
                result
            }
            Kind::BranchSummary { summary, .. } if !summary.is_empty() => {
                vec![summary_role("branchSummary", summary, timestamp())]
            }
            Kind::CustomMessage { content, .. } => {
                vec![Message::Custom(pi_ai::CustomMessage::new(
                    "custom",
                    serde_json::Map::from_iter([
                        (
                            "content".into(),
                            serde_json::to_value(content).unwrap_or_default(),
                        ),
                        ("timestamp".into(), timestamp().into()),
                    ]),
                ))]
            }
            _ => Vec::new(),
        }
    }
}

pub(super) fn apply_edit(messages: &mut Vec<Message>, replacement: Option<Replacement>) {
    let Some(replacement) = replacement else {
        messages.clear();
        return;
    };
    let content = replacement.content.unwrap_or_default();
    for message in messages {
        match message {
            Message::User(user) => user.content = UserContent::Blocks(content.clone()),
            Message::Assistant(assistant) => assistant.content.clone_from(&content),
            Message::ToolResult(result) => result.content.clone_from(&content),
            Message::Custom(custom) if custom.role == "custom" => {
                custom
                    .fields
                    .insert("content".into(), serde_json::json!(content));
            }
            _ => {}
        }
    }
}

pub(in crate::pi) fn model_messages(messages: &[Message]) -> Vec<Message> {
    messages
        .iter()
        .filter_map(|message| {
            let Message::Custom(custom) = message else {
                return Some(message.clone());
            };
            let summary = custom.str_field("summary").unwrap_or_default();
            let body = match custom.role.as_str() {
                "compactionSummary" => format!("{COMPACTION_PREFIX}{summary}\n</summary>"),
                "branchSummary" => format!("{BRANCH_PREFIX}{summary}</summary>"),
                // Match the pinned Go adapter's default filtering of extension and
                // interactive bash roles. Only summaries carry retained context here.
                _ => return None,
            };
            Some(Message::User(pi_ai::UserMessage {
                content: UserContent::Blocks(vec![ContentBlock::text(body)]),
                timestamp: custom.timestamp(),
            }))
        })
        .collect()
}
