use std::collections::BTreeMap;

use pi_agent::AgentEvent;
use pi_ai::{AssistantMessageEvent, ContentBlock, Message, StopReason};
use serde_json::{Value, json, value::to_raw_value};

use super::transport::Credential;
use crate::durable;
use crate::turn::{
    CacheTokens, Event, OutputSchema, Tokens, TurnError, TurnResult, Usage, go_escape_raw,
    validate_prepared_result,
};

pub(super) struct Projection {
    session: String,
    model: String,
    assistant_id: String,
    native_ref: Value,
    final_text: String,
    provider_error: Option<String>,
    usage: BTreeMap<String, Usage>,
    credential: Credential,
}

impl Projection {
    pub(super) fn new(session: &str, model: String, credential: Credential) -> Self {
        Self {
            session: session.to_owned(),
            model,
            assistant_id: String::new(),
            native_ref: json!({"provider":"pi","sessionID":session}),
            final_text: String::new(),
            provider_error: None,
            usage: BTreeMap::new(),
            credential,
        }
    }

    pub(super) fn project(&mut self, event: AgentEvent) -> Result<Vec<Event>, String> {
        let one = |event| Ok(vec![event]);
        match event {
            AgentEvent::MessageStart {
                message: Message::Assistant(_),
            } => {
                self.assistant_id = durable::new_id("assistant-").map_err(|e| e.to_string())?;
                one(self.emit(
                    "session.step.started",
                    json!({"agent":"pi","model":{"id":self.model,"providerID":"diffusion"}}),
                )?)
            }
            AgentEvent::MessageUpdate {
                assistant_message_event,
                ..
            } => {
                let (kind, data) = match assistant_message_event {
                    AssistantMessageEvent::TextStart { content_index, .. } => {
                        ("session.text.started", json!({"ordinal":content_index}))
                    }
                    AssistantMessageEvent::TextEnd {
                        content_index,
                        content,
                        ..
                    } => (
                        "session.text.ended",
                        json!({"ordinal":content_index,"text":content}),
                    ),
                    AssistantMessageEvent::TextDelta {
                        content_index,
                        delta,
                        ..
                    } => (
                        "session.text.delta",
                        json!({"ordinal":content_index,"delta":delta}),
                    ),
                    AssistantMessageEvent::ToolcallStart {
                        content_index,
                        partial,
                    } => {
                        let (id, name) = match partial.content.get(content_index) {
                            Some(ContentBlock::ToolCall(call)) => (&*call.id, &*call.name),
                            _ => ("", ""),
                        };
                        ("session.tool.input.started", json!({"id":id,"name":name}))
                    }
                    _ => return Ok(Vec::new()),
                };
                one(self.emit(kind, data)?)
            }
            AgentEvent::ToolExecutionStart {
                tool_call_id,
                tool_name,
                mut args,
                ..
            } => {
                self.credential.redact_json(&mut args);
                args.sort_all_objects();
                let text = go_escape_raw(&args.to_string());
                Ok(vec![
                    self.emit(
                        "session.tool.input.ended",
                        json!({"id":tool_call_id,"text":text}),
                    )?,
                    self.emit(
                        "session.tool.called",
                        json!({"id":tool_call_id,"name":tool_name,"input":args,"executed":true}),
                    )?,
                ])
            }
            AgentEvent::ToolExecutionEnd {
                tool_call_id,
                tool_name,
                result,
                is_error,
                ..
            } => {
                let mut content =
                    serde_json::to_value(&result.content).map_err(|e| e.to_string())?;
                self.credential.redact_json(&mut content);
                let mut native = json!({"Content":content,"Details":result.details,"Usage":result.usage,"Terminate":result.terminate});
                self.credential.redact_json(&mut native);
                let mut data = json!({"id":tool_call_id, "name":tool_name});
                let kind = if is_error {
                    if native["Details"].is_null() {
                        native["Details"] = json!({});
                    }
                    normalize_unknown_tool(&tool_name, &mut native);
                    data["error"] = native;
                    "session.tool.failed"
                } else {
                    let text = go_escape_raw(&native.to_string());
                    data["content"] = json!([{"type":"text","text":text}]);
                    data["result"] = native;
                    "session.tool.success"
                };
                one(self.emit(kind, data)?)
            }
            AgentEvent::MessageEnd {
                message: Message::Assistant(message),
            } => {
                self.final_text = message
                    .content
                    .iter()
                    .filter_map(ContentBlock::as_text)
                    .collect::<Vec<_>>()
                    .join("\n");
                self.credential.redact(&mut self.final_text);
                if matches!(message.stop_reason, StopReason::Error | StopReason::Aborted) {
                    let mut detail = message
                        .error_message
                        .unwrap_or_else(|| "provider stream failed".into());
                    self.credential.redact(&mut detail);
                    self.provider_error = Some(detail);
                }
                let raw = message.usage;
                let reasoning = raw.reasoning.unwrap_or_default();
                let usage = Usage {
                    cost: raw.cost.total,
                    tokens: Tokens {
                        input: raw.input as f64,
                        output: raw.output.saturating_sub(reasoning) as f64,
                        reasoning: reasoning as f64,
                        cache: CacheTokens {
                            read: raw.cache_read as f64,
                            write: raw.cache_write as f64,
                        },
                    },
                };
                let model = if message.model.is_empty() {
                    &self.model
                } else {
                    &message.model
                };
                let total = self.usage.entry(model.to_owned()).or_default();
                total.cost += usage.cost;
                total.tokens.input += usage.tokens.input;
                total.tokens.output += usage.tokens.output;
                total.tokens.reasoning += usage.tokens.reasoning;
                total.tokens.cache.read += usage.tokens.cache.read;
                total.tokens.cache.write += usage.tokens.cache.write;
                let public_usage = serde_json::to_value(usage).map_err(|e| e.to_string())?;
                one(self.emit("session.step.ended", json!({
                    "finish":message.stop_reason, "rawFinish":message.raw_stop_reason.unwrap_or_default(),
                    "cost":public_usage["cost"],"tokens":public_usage["tokens"]
                }))?)
            }
            _ => Ok(Vec::new()),
        }
    }

    fn emit(&self, kind: &str, mut data: Value) -> Result<Event, String> {
        data["sessionID"] = json!(self.session);
        data["assistantMessageID"] = json!(self.assistant_id);
        if let Some(fields) = data.as_object_mut() {
            // Go's outer payload is a map. Nested tool results and usage are
            // Go structs and keep their declared field order.
            fields.sort_keys();
        }
        self.credential.redact_json(&mut data);
        Ok(Event {
            kind: kind.to_owned(),
            data: to_raw_value(&data).map_err(|e| e.to_string())?,
            native_ref: Some(to_raw_value(&self.native_ref).map_err(|e| e.to_string())?),
        })
    }

    pub(super) fn result(self, schema: Option<&OutputSchema>) -> Result<TurnResult, TurnError> {
        if let Some(error) = self.provider_error {
            return Err(TurnError::Failed(format!("pi: provider error: {error}")));
        }
        if self.usage.is_empty() {
            return Err(TurnError::Failed(
                "pi: agent_settled without a final assistant message".into(),
            ));
        }
        let text = self.final_text.trim();
        if text.is_empty() {
            return Err(TurnError::Failed(
                "pi: final assistant message has no text output".into(),
            ));
        }
        let output = if schema.is_none() {
            go_escape_raw(&json!(text).to_string())
        } else {
            extract_json(text).to_owned()
        };
        let result = TurnResult {
            output,
            usage: Some(self.usage),
        };
        validate_prepared_result(schema, &result)?;
        Ok(result)
    }
}

fn normalize_unknown_tool(name: &str, result: &mut Value) {
    let Some(text) = result.pointer_mut("/Content/0/text") else {
        return;
    };
    if text == &format!("Tool \"{name}\" not found") {
        *text = json!(format!("Tool {name} not found"));
    }
}

pub(super) fn schema_prompt(
    prompt: &str,
    schema: Option<&OutputSchema>,
) -> Result<String, TurnError> {
    let Some(schema) = schema else {
        return Ok(prompt.to_owned());
    };
    let mut schema: Value = serde_json::from_str(schema.source())
        .map_err(|e| TurnError::InvalidSchema(e.to_string()))?;
    schema.sort_all_objects();
    let pretty = serde_json::to_string_pretty(&schema)
        .map_err(|e| TurnError::InvalidSchema(e.to_string()))?;
    Ok(format!(
        "{prompt}\n\nReturn one JSON value matching this JSON Schema. Do not wrap it in Markdown fences.\n{}",
        go_escape_raw(&pretty)
    ))
}

fn extract_json(mut text: &str) -> &str {
    if text.starts_with("```") {
        text = text
            .strip_prefix("```json")
            .or_else(|| text.strip_prefix("```"))
            .unwrap_or(text)
            .trim();
        text = text.strip_suffix("```").unwrap_or(text);
    }
    match (text.find(['{', '[']), text.rfind(['}', ']'])) {
        (Some(first), Some(last)) if last >= first => &text[first..=last],
        _ => text,
    }
}
