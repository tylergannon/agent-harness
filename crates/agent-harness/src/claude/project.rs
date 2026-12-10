//! Project Claude's stream events onto the Go session event contract.

use std::collections::BTreeMap;

use serde_json::{Value, json};

use crate::turn::{CacheTokens, Event, Tokens};

const BLOCK_LIMIT: usize = 64;
const TURN_BUFFER_BYTES: usize = 4 << 20;
/// Tool calls whose late nested frames stay attributable within one turn.
const OWNER_LIMIT: usize = 4096;

#[derive(Default)]
pub(super) struct Projector {
    message: String,
    stop: String,
    streamed: bool,
    blocks: BTreeMap<u64, Block>,
    tools: BTreeMap<String, Tool>,
    /// Every tool call of the turn and its message, kept after its result
    /// as Go's `toolMessages` is: a background Task streams nested frames
    /// after it returns.
    owners: BTreeMap<String, String>,
    tokens: Tokens,
    nested_bytes: usize,
    failed: bool,
}

struct Block {
    kind: String,
    id: String,
    text: String,
    truncated: bool,
}

struct Tool {
    message: String,
    transcript: Vec<Value>,
}

fn string<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or_default()
}

fn number(v: &Value) -> Option<f64> {
    v.as_f64()
}

pub(super) fn content_text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Array(parts) => parts
            .iter()
            .map(|part| {
                part["text"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .map_or_else(|| part.to_string(), str::to_owned)
            })
            .collect::<Vec<_>>()
            .join("\n"),
        _ => v.to_string(),
    }
}

pub(super) fn event(kind: &str, data: Value, native_ref: Option<Value>) -> Result<Event, String> {
    Ok(Event {
        kind: kind.to_owned(),
        data: crate::turn::go_map_raw(data).map_err(|e| e.to_string())?,
        native_ref: native_ref
            .map(crate::turn::go_map_raw)
            .transpose()
            .map_err(|e| e.to_string())?,
    })
}

struct Output<'a> {
    session: &'a str,
    parent: &'a str,
    observe: &'a mut dyn FnMut(&Event) -> Result<(), String>,
}

impl Output<'_> {
    fn emit(
        &mut self,
        kind: &str,
        message: &str,
        item: &str,
        mut data: Value,
    ) -> Result<(), String> {
        data["sessionID"] = json!(self.session);
        let mut reference = json!({"provider":"claude","sessionID":self.session});
        for (key, value) in [
            ("messageID", message),
            ("itemID", item),
            ("parentToolUseID", self.parent),
        ] {
            if !value.is_empty() {
                reference[key] = json!(value);
            }
        }
        (self.observe)(&event(kind, data, Some(reference))?)
    }
}

impl Projector {
    pub(super) fn observe(
        &mut self,
        s: &super::Checkpoint,
        frame: &Value,
        observe: &mut dyn FnMut(&Event) -> Result<(), String>,
    ) -> Result<(), String> {
        let parent = string(frame, "parent_tool_use_id");
        let mut out = Output {
            session: &s.id,
            parent,
            observe,
        };
        if let Some(message) = self.owners.get(parent) {
            let data = json!({"assistantMessageID":message,"id":parent,
                "metadata":{"mode":"append","transcript":[frame]}});
            if let Some(tool) = self.tools.get_mut(parent) {
                let bytes = frame.to_string().len();
                if self.nested_bytes.saturating_add(bytes) <= TURN_BUFFER_BYTES {
                    tool.transcript.push(frame.clone());
                    self.nested_bytes += bytes;
                }
            }
            return out.emit("session.tool.progress", message, parent, data);
        }

        match string(frame, "type") {
            "stream_event" => self.stream(&frame["event"], &s.model, &mut out),
            "assistant" if !string(frame, "error").is_empty() => {
                let code = string(frame, "error");
                let explanation = content_text(&frame["message"]["content"]);
                let explanation = explanation.split_whitespace().collect::<Vec<_>>().join(" ");
                let mut error =
                    json!({"type":code,"message":format!("Claude assistant error: {code}")});
                if !matches!(explanation.as_str(), "" | "null" | "[]") {
                    error["harnessMessage"] = json!(explanation);
                    error["message"] =
                        json!(format!("Claude assistant error: {code}: {explanation}"));
                }
                if let Some(id) = frame["request_id"].as_str() {
                    error["requestID"] = json!(id);
                }
                self.failure(error, &mut out)
            }
            "assistant"
                if !self.message.is_empty() && string(&frame["message"], "id") != self.message =>
            {
                self.gap(
                    "materialized assistant ID does not match the streaming step",
                    frame,
                    &mut out,
                )
            }
            "user" => self.tool_results(frame, &mut out),
            "tool_progress" => {
                let id = string(frame, "tool_use_id");
                let Some(tool) = self.tools.get(id) else {
                    return self.gap("progress for an unknown Claude tool", frame, &mut out);
                };
                let mut meta = json!({"toolName":frame["tool_name"],"elapsedSeconds":frame["elapsed_time_seconds"]});
                if !frame["task_id"].is_null() {
                    meta["taskID"] = frame["task_id"].clone();
                }
                out.emit(
                    "session.tool.progress",
                    &tool.message,
                    id,
                    json!({
                        "assistantMessageID":tool.message,"id":id,"metadata":meta
                    }),
                )
            }
            "system" => self.system(frame, &mut out),
            "result"
                if frame["is_error"] == true
                    || !matches!(string(frame, "subtype"), "" | "success") =>
            {
                let subtype = string(frame, "subtype");
                let mut message = content_text(&frame["errors"]);
                if matches!(message.as_str(), "" | "null" | "[]") {
                    message = format!("Claude turn failed: {subtype}");
                }
                self.failure(json!({"type":subtype,"message":message}), &mut out)
            }
            _ => Ok(()),
        }
    }

    fn stream(&mut self, frame: &Value, model: &str, out: &mut Output<'_>) -> Result<(), String> {
        match string(frame, "type") {
            "message_start" => {
                let msg = &frame["message"];
                let id = string(msg, "id");
                if id.is_empty() || !self.message.is_empty() {
                    return self.gap("unexpected Claude message_start", frame, out);
                }
                self.message = id.into();
                self.streamed = false;
                self.stop.clear();
                self.tokens = Tokens::default();
                merge(&mut self.tokens, &msg["usage"]);
                let model = msg["model"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .unwrap_or(model);
                out.emit("session.step.started", id, "", json!({
                    "assistantMessageID":id,"agent":"claude","model":{"providerID":"anthropic","id":model}
                }))
            }
            "content_block_start" | "content_block_delta" | "content_block_stop" => {
                self.block(frame, out)
            }
            "message_delta" => {
                if let Some(stop) = frame["delta"]["stop_reason"].as_str() {
                    self.stop = stop.into();
                }
                merge(&mut self.tokens, &frame["usage"]);
                Ok(())
            }
            "message_stop" => {
                if self.message.is_empty()
                    || self
                        .blocks
                        .values()
                        .any(|block| matches!(block.kind.as_str(), "text" | "thinking"))
                {
                    return self.gap("unexpected Claude message_stop", frame, out);
                }
                self.streamed = true;
                out.emit(
                    "session.step.streamed",
                    &self.message,
                    "",
                    json!({"assistantMessageID": self.message}),
                )?;
                self.end_if_ready(out)
            }
            _ => Ok(()),
        }
    }

    fn block(&mut self, frame: &Value, out: &mut Output<'_>) -> Result<(), String> {
        let Some(index) = frame["index"].as_u64() else {
            return self.gap("Claude content block has no index", frame, out);
        };
        let message = &self.message;
        match string(frame, "type") {
            "content_block_start" => {
                if message.is_empty()
                    || self.blocks.contains_key(&index)
                    || self.blocks.len() >= BLOCK_LIMIT
                {
                    return self.gap("unexpected Claude content block start", frame, out);
                }
                let block = &frame["content_block"];
                let kind = string(block, "type");
                let id = string(block, "id");
                let name = string(block, "name");
                let (event, data) = match kind {
                    "text" => (
                        "session.text.started",
                        json!({"assistantMessageID":message,"ordinal":index}),
                    ),
                    "thinking" => (
                        "session.reasoning.started",
                        json!({"assistantMessageID":message,"ordinal":index}),
                    ),
                    "tool_use"
                        if !id.is_empty()
                            && !name.is_empty()
                            && self.tools.len() < BLOCK_LIMIT
                            && !self.tools.contains_key(id) =>
                    {
                        (
                            "session.tool.input.started",
                            json!({"assistantMessageID":message,"id":id,"name":name}),
                        )
                    }
                    _ => return self.gap("unsupported Claude content block", frame, out),
                };
                let buffered: usize = self.blocks.values().map(|block| block.text.len()).sum();
                let input = block
                    .get("input")
                    .filter(|v| !v.is_null() && **v != json!({}))
                    .map(Value::to_string)
                    .unwrap_or_default();
                let truncated = buffered.saturating_add(input.len()) > TURN_BUFFER_BYTES;
                let text = if truncated { String::new() } else { input };
                self.blocks.insert(
                    index,
                    Block {
                        kind: kind.into(),
                        id: id.into(),
                        text,
                        truncated,
                    },
                );
                out.emit(event, message, id, data)
            }
            "content_block_delta" => {
                let d = &frame["delta"];
                if d["type"] == "signature_delta" {
                    return Ok(());
                }
                let bytes: usize = self.blocks.values().map(|block| block.text.len()).sum();
                let Some(block) = self.blocks.get_mut(&index) else {
                    return self.gap("Claude delta for an unopened content block", frame, out);
                };
                let (event, key) = match (block.kind.as_str(), string(d, "type")) {
                    ("text", "text_delta") => ("session.text.delta", "text"),
                    ("thinking", "thinking_delta") => ("session.reasoning.delta", "thinking"),
                    ("tool_use", "input_json_delta") => {
                        ("session.tool.input.delta", "partial_json")
                    }
                    _ => return self.gap("unexpected Claude content delta", frame, out),
                };
                let delta = string(d, key);
                if !block.truncated && bytes.saturating_add(delta.len()) <= TURN_BUFFER_BYTES {
                    block.text.push_str(delta);
                } else {
                    block.truncated = true;
                }
                let data = if block.id.is_empty() {
                    json!({"assistantMessageID":message,"ordinal":index,"delta":delta})
                } else {
                    json!({"assistantMessageID":message,"id":block.id,"delta":delta})
                };
                out.emit(event, message, &block.id, data)
            }
            _ => {
                let Some(block) = self.blocks.remove(&index) else {
                    return self.gap("Claude stop for an unopened content block", frame, out);
                };
                if block.truncated {
                    out.emit(
                        "session.synthetic",
                        message,
                        &block.id,
                        json!({
                            "text":"Claude content exceeded the projection buffer limit",
                            "description":"Observation gap","metadata":{"ordinal":index}
                        }),
                    )?;
                }
                if block.kind == "tool_use" {
                    let text = if block.text.is_empty() {
                        "{}".to_owned()
                    } else {
                        block.text
                    };
                    let input = serde_json::from_str::<Value>(&text)
                        .ok()
                        .filter(|v| v.is_object() || v.is_null())
                        .unwrap_or_else(
                            || json!({"__unparsedToolInput":{"raw":text,"len":text.len()}}),
                        );
                    out.emit(
                        "session.tool.input.ended",
                        message,
                        &block.id,
                        json!({"assistantMessageID":message,"id":block.id,"text":text}),
                    )?;
                    self.tools.insert(
                        block.id.clone(),
                        Tool {
                            message: message.clone(),
                            transcript: Vec::new(),
                        },
                    );
                    if self.owners.len() < OWNER_LIMIT {
                        self.owners.insert(block.id.clone(), message.clone());
                    }
                    out.emit("session.tool.called", message, &block.id, json!({"assistantMessageID":message,"id":block.id,"input":input,"executed":true}))
                } else {
                    let event = if block.kind == "thinking" {
                        "session.reasoning.ended"
                    } else {
                        "session.text.ended"
                    };
                    out.emit(
                        event,
                        message,
                        "",
                        json!({"assistantMessageID":message,"ordinal":index,"text":block.text}),
                    )
                }
            }
        }
    }

    fn tool_results(&mut self, frame: &Value, out: &mut Output<'_>) -> Result<(), String> {
        for block in frame["message"]["content"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|b| b["type"] == "tool_result")
        {
            let id = string(block, "tool_use_id");
            let Some(tool) = self.tools.remove(id) else {
                self.gap(
                    &format!("Claude tool result has no observed tool call: {id}"),
                    frame,
                    out,
                )?;
                continue;
            };
            let text = content_text(&block["content"]);
            let mut content = vec![json!({"type":"text","text":text})];
            if !tool.transcript.is_empty() {
                content.push(json!({"type":"transcript","events":tool.transcript}));
            }
            let mut data = json!({"assistantMessageID":tool.message,"id":id,"content":content,"executed":true});
            let kind = if block["is_error"] == true {
                data["error"] = json!({"type":"tool_result","message":text});
                "session.tool.failed"
            } else {
                "session.tool.success"
            };
            out.emit(kind, &tool.message, id, data)?;
        }
        self.end_if_ready(out)
    }

    fn end_if_ready(&mut self, out: &mut Output<'_>) -> Result<(), String> {
        if !self.streamed || self.message.is_empty() || !self.tools.is_empty() {
            return Ok(());
        }
        self.streamed = false;
        let message = std::mem::take(&mut self.message);
        let finish = match self.stop.as_str() {
            "end_turn" | "stop_sequence" => "stop",
            "tool_use" => "tool-calls",
            "max_tokens" => "length",
            "refusal" | "content_filter" => "content-filter",
            "error" => "error",
            _ => "unknown",
        };
        let mut data =
            json!({"assistantMessageID":message,"finish":finish,"cost":0,"tokens":self.tokens});
        if !self.stop.is_empty() {
            data["rawFinish"] = json!(self.stop);
        }
        out.emit("session.step.ended", &message, "", data)
    }

    fn system(&mut self, frame: &Value, out: &mut Output<'_>) -> Result<(), String> {
        match string(frame, "subtype") {
            "permission_denied" => {
                let id = frame["tool_use_id"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| string(frame, "uuid"));
                out.emit(
                    "permission.asked",
                    &self.message,
                    id,
                    json!({"id":id,"permission":frame["tool_name"],"metadata":frame}),
                )?;
                out.emit(
                    "permission.replied",
                    &self.message,
                    id,
                    json!({"requestID":id,"reply":"denied"}),
                )
            }
            "api_retry" => {
                let message = "Claude API request failed and will be retried";
                if self.message.is_empty() {
                    return out.emit(
                        "session.synthetic",
                        "",
                        "",
                        json!({"text":message,"description":"Harness retry","metadata":frame}),
                    );
                }
                let mut error = json!({"type":frame["error"],"message":message});
                if !frame["error_status"].is_null() {
                    error["status"] = frame["error_status"].clone();
                }
                out.emit("session.retry.scheduled", &self.message, "", json!({
                    "assistantMessageID":self.message,"attempt":frame["attempt"],"delayMS":frame["retry_delay_ms"],"error":error
                }))
            }
            _ => Ok(()),
        }
    }

    fn failure(&mut self, error: Value, out: &mut Output<'_>) -> Result<(), String> {
        if std::mem::replace(&mut self.failed, true) {
            return Ok(());
        }
        let message = std::mem::take(&mut self.message);
        if message.is_empty() {
            out.emit(
                "session.synthetic",
                "",
                "",
                json!({"text":error["message"],"description":"Harness error","metadata":error}),
            )
        } else {
            self.blocks.clear();
            self.tools.clear();
            out.emit(
                "session.step.failed",
                &message,
                "",
                json!({"assistantMessageID":message,"finish":"error","error":error}),
            )
        }
    }

    fn gap(&self, reason: &str, frame: &Value, out: &mut Output<'_>) -> Result<(), String> {
        out.emit("session.synthetic", &self.message, "", json!({
            "text":format!("Claude event projection gap: {reason}"),"description":"Observation gap","metadata":{"raw":frame.to_string()}
        }))
    }
}

fn merge(tokens: &mut Tokens, value: &Value) {
    let old_output = tokens.output + tokens.reasoning;
    tokens.reasoning =
        number(&value["output_tokens_details"]["thinking_tokens"]).unwrap_or(tokens.reasoning);
    tokens.output =
        (number(&value["output_tokens"]).unwrap_or(old_output) - tokens.reasoning).max(0.0);
    tokens.input = number(&value["input_tokens"]).unwrap_or(tokens.input);
    tokens.cache = CacheTokens {
        read: number(&value["cache_read_input_tokens"]).unwrap_or(tokens.cache.read),
        write: number(&value["cache_creation_input_tokens"]).unwrap_or(tokens.cache.write),
    };
}

#[cfg(test)]
mod tests {
    use super::*;

    fn checkpoint() -> super::super::Checkpoint {
        serde_json::from_value(json!({
            "TextOnly": false, "UserConfiguration": false, "Mode": "default",
            "ID": "00000000-0000-4000-8000-000000000000", "Model": "model",
            "Effort": "", "Workdir": "/w", "Parent": "", "Fresh": false
        }))
        .expect("checkpoint")
    }

    /// Go's `TestRawProjectorAcceptsNestedTranscriptAfterAsyncToolCompletes`.
    #[test]
    fn keeps_nested_frames_after_an_async_tool_result() {
        let s = checkpoint();
        let mut p = Projector::default();
        let mut events = Vec::new();
        for frame in [
            r#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"parent-message","model":"model","usage":{}}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"task-call","name":"Agent","input":{}}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#,
            r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"task-call","content":"launched","is_error":false}]}}"#,
            r#"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"tool_use"}}}"#,
            r#"{"type":"stream_event","event":{"type":"message_stop"}}"#,
            r#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"next-message","model":"model","usage":{}}}}"#,
            r#"{"type":"assistant","parent_tool_use_id":"task-call","message":{"id":"child-message","content":[{"type":"text","text":"late child"}]}}"#,
            r#"{"type":"stream_event","parent_tool_use_id":"task-call","event":{"type":"message_start","message":{"id":"child-2","model":"model","usage":{}}}}"#,
        ] {
            let frame: Value = serde_json::from_str(frame).expect("fixture");
            p.observe(&s, &frame, &mut |e: &Event| {
                events.push((
                    e.kind.clone(),
                    serde_json::from_str::<Value>(e.data.get()).expect("data"),
                    e.native_ref
                        .as_ref()
                        .map(|r| serde_json::from_str::<Value>(r.get()).expect("ref")),
                ));
                Ok(())
            })
            .expect("observe");
        }
        let progress: Vec<_> = events
            .iter()
            .filter(|(kind, ..)| kind == "session.tool.progress")
            .collect();
        assert_eq!(progress.len(), 2, "{events:?}");
        for (_, data, reference) in progress {
            assert_eq!(data["assistantMessageID"], "parent-message");
            assert_eq!(data["id"], "task-call");
            let reference = reference.as_ref().expect("native ref");
            assert_eq!(reference["messageID"], "parent-message");
            assert_eq!(reference["parentToolUseID"], "task-call");
        }
        let started: Vec<_> = events
            .iter()
            .filter(|(kind, ..)| kind == "session.step.started")
            .map(|(_, data, _)| data["assistantMessageID"].clone())
            .collect();
        assert_eq!(started, [json!("parent-message"), json!("next-message")]);
        assert!(!events.iter().any(|(kind, ..)| kind == "session.synthetic"));
    }
}
