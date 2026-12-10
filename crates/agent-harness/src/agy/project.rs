//! Antigravity print-mode NDJSON envelopes and their projection onto
//! harness session events, as the pinned Go `events.go` emits them.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::turn::Event;

/// One native stream line.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub(super) struct Envelope {
    pub(super) event: String,
    conversation_id: String,
    init: Option<Init>,
    step_update: Option<StepUpdate>,
    pub(super) result: Option<NativeResult>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct Init {
    conversation_id: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct StepUpdate {
    conversation_id: String,
    step_index: i64,
    state: String,
    step_type: String,
    text_delta: String,
    tool_info: Option<ToolInfo>,
    usage: Option<Map<String, Value>>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct ToolInfo {
    name: String,
    parameters: Value,
    output: Value,
    error: Value,
}

/// The terminal envelope. Its own usage is cumulative over the
/// conversation, so it is deliberately not decoded; the steps are the
/// source, as in Go.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub(super) struct NativeResult {
    pub(super) conversation_id: String,
    pub(super) status: String,
    pub(super) response: String,
    pub(super) error: String,
    pub(super) structured_output: Value,
}

impl Envelope {
    /// Decodes one line with Go's diagnostics.
    pub(super) fn decode(line: &[u8]) -> Result<Self, String> {
        let envelope: Self =
            serde_json::from_slice(line).map_err(|e| format!("agy: decode stream event: {e}"))?;
        if envelope.event.is_empty() {
            return Err("agy: stream event omitted event type".into());
        }
        Ok(envelope)
    }

    /// The conversation named at the top level, then by init, then by result.
    pub(super) fn conversation_id(&self) -> &str {
        if !self.conversation_id.is_empty() {
            return &self.conversation_id;
        }
        if let Some(init) = self.init.as_ref().filter(|i| !i.conversation_id.is_empty()) {
            return &init.conversation_id;
        }
        self.result
            .as_ref()
            .map_or("", |r| r.conversation_id.as_str())
    }

    /// Whether this update shows the invocation's own prompt or later work,
    /// after which an interrupt cannot discard an unread prompt.
    pub(super) fn shows_prompt(&self) -> bool {
        self.step_update.as_ref().is_some_and(|u| {
            (u.step_type == "user_input" && u.state == "DONE")
                || matches!(u.step_type.as_str(), "agent_response" | "tool")
        })
    }
}

#[derive(Debug)]
struct Step {
    kind: String,
    message_id: String,
    item_id: String,
    name: String,
    text: String,
    text_open: bool,
    tool_called: bool,
    ended: bool,
}

/// Projects one logical turn. Step indexes are conversation-global, so one
/// projector serves every invocation of a steered turn.
#[derive(Debug)]
pub(super) struct Projector {
    session_id: String,
    conversation_id: String,
    model: String,
    steps: BTreeMap<i64, Step>,
}

type Observe<'a> = &'a mut dyn FnMut(&Event) -> Result<(), String>;

impl Projector {
    pub(super) fn new(session_id: &str, conversation_id: &str, model: &str) -> Self {
        Self {
            session_id: session_id.into(),
            conversation_id: conversation_id.into(),
            model: model.into(),
            steps: BTreeMap::new(),
        }
    }

    pub(super) fn set_conversation(&mut self, id: &str) {
        if self.conversation_id.is_empty() {
            id.clone_into(&mut self.conversation_id);
        }
    }

    pub(super) fn envelope(
        &mut self,
        envelope: &Envelope,
        observe: Observe<'_>,
    ) -> Result<(), String> {
        if let Some(result) = &envelope.result {
            return self.finish_result(result, observe);
        }
        let Some(update) = &envelope.step_update else {
            return Ok(());
        };
        if !update.conversation_id.is_empty()
            && !self.conversation_id.is_empty()
            && update.conversation_id != self.conversation_id
        {
            return Err(format!(
                "agy: step returned conversation {}, want {}",
                crate::go_quote(&update.conversation_id),
                crate::go_quote(&self.conversation_id)
            ));
        }
        match update.step_type.as_str() {
            "agent_response" | "tool" => self.project(update, observe),
            _ => Ok(()),
        }
    }

    fn native_session(&self) -> &str {
        if self.conversation_id.is_empty() {
            &self.session_id
        } else {
            &self.conversation_id
        }
    }

    fn project(&mut self, update: &StepUpdate, observe: Observe<'_>) -> Result<(), String> {
        let index = update.step_index;
        if let Some(step) = self.steps.get(&index) {
            if step.kind != update.step_type {
                return Err(format!(
                    "agy: step {index} changed type from {} to {}",
                    crate::go_quote(&step.kind),
                    crate::go_quote(&update.step_type)
                ));
            }
        } else {
            let native = self.native_session().to_owned();
            let step = Step {
                kind: update.step_type.clone(),
                message_id: format!("{native}/step.{index}"),
                item_id: format!("{native}/item.{index}"),
                name: String::new(),
                text: String::new(),
                text_open: false,
                tool_called: false,
                ended: false,
            };
            let data = json!({"assistantMessageID": step.message_id, "agent": "agy",
                "model": {"providerID": "google", "id": self.model}});
            self.steps.insert(index, step);
            self.emit(index, "session.step.started", data, observe)?;
        }
        if self.steps[&index].ended {
            return Err(format!("agy: update for ended step {index}"));
        }
        let message_id = self.steps[&index].message_id.clone();
        if update.step_type == "agent_response" {
            if !update.text_delta.is_empty() {
                if !self.steps[&index].text_open {
                    self.step(index).text_open = true;
                    let data = json!({"assistantMessageID": message_id, "ordinal": 0});
                    self.emit(index, "session.text.started", data, observe)?;
                }
                self.step(index).text.push_str(&update.text_delta);
                let data = json!({"assistantMessageID": message_id, "ordinal": 0,
                    "delta": update.text_delta});
                self.emit(index, "session.text.delta", data, observe)?;
            }
        } else {
            self.project_tool(index, update, observe)?;
        }
        if update.state != "DONE" {
            return Ok(());
        }
        let step = &self.steps[&index];
        if step.kind == "agent_response" && step.text_open {
            let data = json!({"assistantMessageID": message_id, "ordinal": 0, "text": step.text});
            self.emit(index, "session.text.ended", data, observe)?;
            self.step(index).text_open = false;
        }
        self.end_step(index, update.usage.as_ref(), observe)
    }

    fn project_tool(
        &mut self,
        index: i64,
        update: &StepUpdate,
        observe: Observe<'_>,
    ) -> Result<(), String> {
        let Some(info) = &update.tool_info else {
            if update.state == "DONE" {
                return Err("agy: completed tool step omitted tool_info".into());
            }
            return Ok(());
        };
        if !info.name.is_empty() {
            info.name.clone_into(&mut self.step(index).name);
        }
        let step = &self.steps[&index];
        if step.name.is_empty() {
            return Err("agy: tool step omitted name".into());
        }
        let (message_id, item_id) = (step.message_id.clone(), step.item_id.clone());
        if !step.tool_called {
            self.step(index).tool_called = true;
            let input = object_value(&info.parameters);
            let text = go_json(&input);
            let name = self.steps[&index].name.clone();
            self.emit(
                index,
                "session.tool.input.started",
                json!({"assistantMessageID": message_id, "id": item_id, "name": name}),
                observe,
            )?;
            self.emit(
                index,
                "session.tool.input.ended",
                json!({"assistantMessageID": message_id, "id": item_id, "text": text}),
                observe,
            )?;
            self.emit(
                index,
                "session.tool.called",
                json!({"assistantMessageID": message_id, "id": item_id, "input": input,
                    "executed": true}),
                observe,
            )?;
        }
        if update.state != "DONE" {
            return Ok(());
        }
        if info.error.is_null() {
            self.emit(
                index,
                "session.tool.success",
                json!({"assistantMessageID": message_id, "id": item_id, "executed": true,
                    "content": [{"type": "text", "text": output_text(&info.output)}]}),
                observe,
            )
        } else {
            self.emit(
                index,
                "session.tool.failed",
                json!({"assistantMessageID": message_id, "id": item_id, "executed": true,
                    "error": {"type": "tool", "message": output_text(&info.error)}}),
                observe,
            )
        }
    }

    /// agy reports its schema-returning `finish` tool as active, then puts
    /// the structured value in the result. Settle that tool from the value
    /// the result carries. Other active steps stay as observed: the result
    /// settles the turn, not every diagnostic step in it.
    fn finish_result(&mut self, result: &NativeResult, observe: Observe<'_>) -> Result<(), String> {
        let open: Vec<i64> = self
            .steps
            .iter()
            .filter(|(_, s)| !s.ended && s.kind == "tool" && s.name == "finish" && s.tool_called)
            .map(|(index, _)| *index)
            .collect();
        for index in open {
            let step = &self.steps[&index];
            let (message_id, item_id) = (step.message_id.clone(), step.item_id.clone());
            if result.status == "SUCCESS" {
                self.emit(
                    index,
                    "session.tool.success",
                    json!({"assistantMessageID": message_id, "id": item_id, "executed": true,
                        "content": [{"type": "text",
                            "text": output_text(&result.structured_output)}]}),
                    observe,
                )?;
            } else {
                self.emit(
                    index,
                    "session.tool.failed",
                    json!({"assistantMessageID": message_id, "id": item_id, "executed": true,
                        "error": {"type": "result", "message": result.error}}),
                    observe,
                )?;
            }
            self.end_step(index, None, observe)?;
        }
        Ok(())
    }

    fn end_step(
        &mut self,
        index: i64,
        usage: Option<&Map<String, Value>>,
        observe: Observe<'_>,
    ) -> Result<(), String> {
        let step = &self.steps[&index];
        let message_id = step.message_id.clone();
        let finish = if step.kind == "tool" || step.text.is_empty() {
            "tool-calls"
        } else {
            "stop"
        };
        self.emit(
            index,
            "session.step.streamed",
            json!({"assistantMessageID": message_id}),
            observe,
        )?;
        // agy reports input_tokens as the uncached remainder already, and
        // thinking_tokens as a subset of output_tokens. Absent fields are 0.
        let read = |key: &str| {
            usage
                .and_then(|u| u.get(key))
                .and_then(Value::as_f64)
                .unwrap_or(0.0)
        };
        let reasoning = read("thinking_tokens");
        let data = json!({"assistantMessageID": message_id, "finish": finish, "cost": 0,
        "tokens": {
            "input": number(read("input_tokens")),
            "output": number((read("output_tokens") - reasoning).max(0.0)),
            "reasoning": number(reasoning),
            "cache": {"read": number(read("cache_read_tokens")),
                      "write": number(read("cache_write_tokens"))},
        }});
        self.emit(index, "session.step.ended", data, observe)?;
        self.step(index).ended = true;
        Ok(())
    }

    fn step(&mut self, index: i64) -> &mut Step {
        self.steps
            .get_mut(&index)
            .unwrap_or_else(|| unreachable!("projected step {index}"))
    }

    fn emit(
        &self,
        index: i64,
        kind: &str,
        mut data: Value,
        observe: Observe<'_>,
    ) -> Result<(), String> {
        let native = self.native_session();
        data["sessionID"] = native.into();
        let step = &self.steps[&index];
        let mut native_ref =
            json!({"provider": "agy", "sessionID": native, "messageID": step.message_id});
        if step.kind == "tool" {
            native_ref["itemID"] = step.item_id.clone().into();
        }
        observe(&event(kind, &data, Some(&native_ref))?)
    }
}

/// An event with Go's map-key order.
pub(super) fn event(kind: &str, data: &Value, native_ref: Option<&Value>) -> Result<Event, String> {
    let raw = |v: &Value| crate::turn::go_map_raw(v.clone()).map_err(|e| e.to_string());
    Ok(Event {
        kind: kind.to_owned(),
        data: raw(data)?,
        native_ref: native_ref.map(raw).transpose()?,
    })
}

/// A float as Go's `encoding/json` writes an integral `float64`.
fn number(x: f64) -> Value {
    if x.fract() == 0.0 && x.abs() < 9_007_199_254_740_992.0 {
        format!("{x:.0}")
            .parse::<i64>()
            .map_or_else(|_| json!(x), Value::from)
    } else {
        json!(x)
    }
}

fn object_value(value: &Value) -> Value {
    match value {
        Value::Object(_) => value.clone(),
        Value::Null => json!({}),
        other => json!({"value": other}),
    }
}

fn output_text(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        other => go_json(other),
    }
}

/// JSON text as Go's `json.Marshal` writes it, including HTML escaping.
pub(super) fn go_json(value: &Value) -> String {
    crate::turn::go_map_json(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn collect(lines: &[&str]) -> Result<Vec<Event>, String> {
        let mut events = Vec::new();
        let mut projector = Projector::new("local", "", "gemini-test-low");
        for line in lines {
            let envelope = Envelope::decode(line.as_bytes())?;
            if envelope.event == "init" {
                projector.set_conversation(envelope.conversation_id());
            }
            projector.envelope(&envelope, &mut |e| {
                events.push(e.clone());
                Ok(())
            })?;
        }
        Ok(events)
    }

    #[test]
    fn projects_text_steps_like_go() {
        let events = collect(&[
            r#"{"event":"init","conversation_id":"c"}"#,
            r#"{"event":"step_update","step_update":{"conversation_id":"c","step_index":0,"state":"DONE","step_type":"user_input"}}"#,
            r#"{"event":"step_update","step_update":{"conversation_id":"c","step_index":1,"state":"ACTIVE","step_type":"agent_response","text_delta":"READY"}}"#,
            r#"{"event":"step_update","step_update":{"conversation_id":"c","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"\n","usage":{"input_tokens":7651,"output_tokens":138,"thinking_tokens":136}}}"#,
        ])
        .expect("projects");
        let lines: Vec<String> = events.iter().map(Event::to_go_json).collect();
        assert_eq!(
            lines,
            [
                r#"{"type":"session.step.started","data":{"agent":"agy","assistantMessageID":"c/step.1","model":{"id":"gemini-test-low","providerID":"google"},"sessionID":"c"}}"#,
                r#"{"type":"session.text.started","data":{"assistantMessageID":"c/step.1","ordinal":0,"sessionID":"c"}}"#,
                r#"{"type":"session.text.delta","data":{"assistantMessageID":"c/step.1","delta":"READY","ordinal":0,"sessionID":"c"}}"#,
                r#"{"type":"session.text.delta","data":{"assistantMessageID":"c/step.1","delta":"\n","ordinal":0,"sessionID":"c"}}"#,
                r#"{"type":"session.text.ended","data":{"assistantMessageID":"c/step.1","ordinal":0,"sessionID":"c","text":"READY\n"}}"#,
                r#"{"type":"session.step.streamed","data":{"assistantMessageID":"c/step.1","sessionID":"c"}}"#,
                r#"{"type":"session.step.ended","data":{"assistantMessageID":"c/step.1","cost":0,"finish":"stop","sessionID":"c","tokens":{"cache":{"read":0,"write":0},"input":7651,"output":2,"reasoning":136}}}"#,
            ]
        );
        assert_eq!(
            events[0].native_ref.as_ref().map(|r| r.get()),
            Some(r#"{"messageID":"c/step.1","provider":"agy","sessionID":"c"}"#)
        );
    }

    #[test]
    fn settles_tools_and_the_schema_finish() {
        let events = collect(&[
            r#"{"event":"init","conversation_id":"c"}"#,
            r#"{"event":"step_update","step_update":{"step_index":2,"state":"DONE","step_type":"tool","tool_info":{"name":"read_file","parameters":"a<b","output":{"n":1}}}}"#,
            r#"{"event":"step_update","step_update":{"step_index":3,"state":"DONE","step_type":"tool","tool_info":{"name":"write_file","parameters":{},"error":"denied"}}}"#,
            r#"{"event":"step_update","step_update":{"step_index":4,"state":"ACTIVE","step_type":"tool","tool_info":{"name":"finish","parameters":{"fact":"x"}}}}"#,
            r#"{"event":"step_update","step_update":{"step_index":5,"state":"ACTIVE","step_type":"tool","tool_info":{"name":"run_command","parameters":{}}}}"#,
            r#"{"event":"result","result":{"conversation_id":"c","status":"SUCCESS","structured_output":{"fact":"x"}}}"#,
        ])
        .expect("projects");
        let lines: Vec<String> = events.iter().map(Event::to_go_json).collect();
        assert!(lines.contains(&r#"{"type":"session.tool.input.ended","data":{"assistantMessageID":"c/step.2","id":"c/item.2","sessionID":"c","text":"{\"value\":\"a\\u003cb\"}"}}"#.to_owned()));
        assert!(lines.contains(&r#"{"type":"session.tool.success","data":{"assistantMessageID":"c/step.2","content":[{"text":"{\"n\":1}","type":"text"}],"executed":true,"id":"c/item.2","sessionID":"c"}}"#.to_owned()));
        assert!(lines.contains(&r#"{"type":"session.tool.failed","data":{"assistantMessageID":"c/step.3","error":{"message":"denied","type":"tool"},"executed":true,"id":"c/item.3","sessionID":"c"}}"#.to_owned()));
        assert!(lines.contains(&r#"{"type":"session.tool.success","data":{"assistantMessageID":"c/step.4","content":[{"text":"{\"fact\":\"x\"}","type":"text"}],"executed":true,"id":"c/item.4","sessionID":"c"}}"#.to_owned()));
        let ended: Vec<&String> = lines.iter().filter(|l| l.contains("step.ended")).collect();
        assert_eq!(ended.len(), 3, "the background command stays unsettled");
        assert!(ended.iter().all(|l| l.contains(r#""finish":"tool-calls""#)));
        assert_eq!(
            events[1].native_ref.as_ref().map(|r| r.get()),
            Some(
                r#"{"itemID":"c/item.2","messageID":"c/step.2","provider":"agy","sessionID":"c"}"#
            )
        );
    }

    #[test]
    fn rejects_foreign_changed_and_ended_steps() {
        let step = |conv: &str, index: u8, kind: &str, state: &str| {
            format!(
                r#"{{"event":"step_update","step_update":{{"conversation_id":"{conv}","step_index":{index},"state":"{state}","step_type":"{kind}","tool_info":{{"name":"x"}}}}}}"#
            )
        };
        let init = r#"{"event":"init","conversation_id":"c"}"#;
        let foreign = step("other", 1, "agent_response", "ACTIVE");
        assert_eq!(
            collect(&[init, &foreign]).expect_err("foreign"),
            r#"agy: step returned conversation "other", want "c""#
        );
        let (a, b) = (
            step("c", 1, "agent_response", "ACTIVE"),
            step("c", 1, "tool", "ACTIVE"),
        );
        assert!(
            collect(&[init, &a, &b])
                .expect_err("changed")
                .contains("changed type")
        );
        let (a, b) = (step("c", 1, "tool", "DONE"), step("c", 1, "tool", "DONE"));
        assert_eq!(
            collect(&[init, &a, &b]).expect_err("ended"),
            "agy: update for ended step 1"
        );
        let bare = r#"{"event":"step_update","step_update":{"step_index":1,"state":"DONE","step_type":"tool"}}"#;
        assert_eq!(
            collect(&[init, bare]).expect_err("bare"),
            "agy: completed tool step omitted tool_info"
        );
        assert_eq!(
            collect(&["{}"]).expect_err("typeless"),
            "agy: stream event omitted event type"
        );
        assert!(
            collect(&["{"])
                .expect_err("bad")
                .starts_with("agy: decode stream event: ")
        );
    }
}
