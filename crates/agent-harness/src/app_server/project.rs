//! Projection of the ordered app-server stream onto the common session
//! events, ported from Go's `codex/events.go`.
//!
//! The projector only records events; the turn reader drains and emits them,
//! so a sink failure is distinguished from an unexpected display shape. A
//! shape error is a diagnostic, never a reason to discard a native answer.
//! Event data is built as JSON objects whose keys sort as Go's maps do.
//! Accumulated tool output and nested child transcripts are bounded.

use std::collections::{HashMap, VecDeque};

use serde_json::{Map, Value, json};

use crate::turn::{Event, go_map_raw};

/// Tool output retained for `replace` progress updates.
const MAX_TOOL_OUTPUT: usize = 256 << 10;
/// Child transcript events retained per collaboration tool.
const MAX_NESTED_EVENTS: usize = 512;

/// A JSON number as Go encodes a float64: integral values without a
/// fraction.
pub(crate) fn num(x: f64) -> Value {
    if x.fract() == 0.0 && x.abs() < 9_007_199_254_740_992.0 {
        return Value::from(x as i64);
    }
    serde_json::Number::from_f64(x).map_or(Value::Null, Value::Number)
}

/// Go's `json.Marshal` text for a decoded value: sorted keys and HTML-safe
/// escaping.
pub(crate) fn go_json(value: &Value) -> String {
    crate::turn::go_map_json(value)
}

/// `fmt.Sprint` for a decoded JSON value.
fn sprint(value: Option<&Value>) -> String {
    match value {
        None | Some(Value::Null) => "<nil>".to_owned(),
        Some(Value::String(s)) => s.clone(),
        Some(Value::Bool(b)) => b.to_string(),
        Some(Value::Number(n)) => n.to_string(),
        Some(other) => other.to_string(),
    }
}

fn string_field<'a>(value: &'a Map<String, Value>, keys: &[&str]) -> &'a str {
    keys.iter()
        .find_map(|k| {
            value
                .get(*k)
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
        })
        .unwrap_or("")
}

fn object_value(value: Value) -> Value {
    match value {
        Value::Object(map) => Value::Object(map),
        other => json!({"value": other}),
    }
}

fn output_text(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        other => go_json(other),
    }
}

fn joined(value: Option<&Value>) -> String {
    value
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .collect::<Vec<_>>()
                .join("\n\n")
        })
        .unwrap_or_default()
}

/// A native thread item: its ID, type and decoded value.
#[derive(Debug, Clone)]
pub(crate) struct Item {
    pub(crate) id: String,
    pub(crate) kind: String,
    pub(crate) value: Map<String, Value>,
}

impl Item {
    fn get(&self, key: &str) -> Value {
        self.value.get(key).cloned().unwrap_or(Value::Null)
    }
}

/// The item in a notification, when it has an identity.
pub(crate) fn decode_item(params: &Value) -> Option<Item> {
    let value = params.get("item")?.as_object()?.clone();
    let id = value
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let kind = value
        .get("type")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    (!id.is_empty() && !kind.is_empty()).then_some(Item { id, kind, value })
}

pub(crate) fn is_tool(kind: &str) -> bool {
    matches!(
        kind,
        "commandExecution"
            | "fileChange"
            | "mcpToolCall"
            | "dynamicToolCall"
            | "collabAgentToolCall"
            | "subAgentActivity"
            | "webSearch"
            | "imageView"
            | "sleep"
            | "imageGeneration"
    )
}

fn tool_name(item: &Item) -> String {
    match item.kind.as_str() {
        "mcpToolCall" => format!(
            "{}/{}",
            sprint(item.value.get("server")),
            sprint(item.value.get("tool"))
        ),
        "dynamicToolCall" => {
            let namespace = item
                .value
                .get("namespace")
                .and_then(Value::as_str)
                .unwrap_or("");
            if namespace.is_empty() {
                sprint(item.value.get("tool"))
            } else {
                format!("{namespace}/{}", sprint(item.value.get("tool")))
            }
        }
        other => other.to_owned(),
    }
}

fn tool_args(item: &Item) -> Value {
    match item.kind.as_str() {
        "commandExecution" => json!({"command": item.get("command"), "cwd": item.get("cwd")}),
        "fileChange" => json!({"changes": item.get("changes")}),
        "mcpToolCall" | "dynamicToolCall" => item.get("arguments"),
        "webSearch" => json!({"query": item.get("query"), "action": item.get("action")}),
        _ => Value::Object(item.value.clone()),
    }
}

fn tool_output(item: &Item) -> Value {
    match item.kind.as_str() {
        "commandExecution" => item.get("aggregatedOutput"),
        "fileChange" => json!({"status": item.get("status"), "changes": item.get("changes")}),
        "mcpToolCall" => {
            if item.get("error").is_null() {
                item.get("result")
            } else {
                item.get("error")
            }
        }
        "dynamicToolCall" => {
            json!({"success": item.get("success"), "contentItems": item.get("contentItems")})
        }
        "webSearch" => item.get("results"),
        _ => Value::Object(item.value.clone()),
    }
}

fn tool_failure(item: &Item) -> Option<String> {
    let error = item.get("error");
    if !error.is_null() {
        return Some(output_text(&error));
    }
    if item.value.get("success").and_then(Value::as_bool) == Some(false) {
        return Some(output_text(&tool_output(item)));
    }
    let status = sprint(item.value.get("status")).to_lowercase();
    matches!(status.as_str(), "failed" | "error" | "declined")
        .then(|| output_text(&tool_output(item)))
}

/// The collaboration tool and the child threads it spawned.
pub(crate) fn child_threads(params: &Value) -> Option<(String, Vec<String>)> {
    let item = decode_item(params)?;
    if item.kind != "collabAgentToolCall" {
        return None;
    }
    let children = item
        .value
        .get("receiverThreadIds")
        .and_then(Value::as_array)
        .map(|ids| {
            ids.iter()
                .filter_map(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();
    Some((item.id, children))
}

fn raw_response_tool(params: &Value) -> Option<(String, bool)> {
    let item = params.get("item")?.as_object()?;
    let id = |keys: &[&str]| string_field(item, keys).to_owned();
    match string_field(item, &["type"]) {
        "local_shell_call" | "function_call" | "tool_search_call" | "custom_tool_call" => {
            Some((id(&["call_id", "callId", "id"]), false))
        }
        "function_call_output" | "tool_search_output" | "custom_tool_call_output" => {
            Some((id(&["call_id", "callId"]), true))
        }
        _ => None,
    }
    .filter(|(id, _)| !id.is_empty())
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct Tokens {
    input: f64,
    output: f64,
    reasoning: f64,
    cache_read: f64,
    cache_write: f64,
}

/// Go's `normalizeUsage`: cached and cache-write input and reasoning
/// output are subsets of their totals and are subtracted.
fn normalize_usage(value: &Map<String, Value>) -> Tokens {
    let get = |key: &str| value.get(key).and_then(Value::as_f64).unwrap_or(0.0);
    let (cached, cache_write, reasoning) = (
        get("cachedInputTokens"),
        get("cacheWriteInputTokens"),
        get("reasoningOutputTokens"),
    );
    Tokens {
        input: (get("inputTokens") - cached - cache_write).max(0.0),
        output: (get("outputTokens") - reasoning).max(0.0),
        reasoning,
        cache_read: cached,
        cache_write,
    }
}

#[derive(Debug)]
struct Part {
    ordinal: u64,
    text: String,
    done: bool,
    visible: bool,
    native: Value,
}

#[derive(Debug, Default)]
struct Tool {
    output: String,
    done: bool,
}

#[derive(Debug)]
struct Nested {
    message_id: String,
    events: Vec<Value>,
}

/// One turn's projection state.
#[derive(Debug)]
pub(crate) struct Projector {
    pub(crate) session_id: String,
    pub(crate) turn_id: String,
    pub(crate) model: String,
    response: u64,
    message_id: String,
    response_id: String,
    step_open: bool,
    streamed: bool,
    compacting: bool,
    part_ordinal: u64,
    parts: HashMap<String, Part>,
    part_queues: HashMap<&'static str, VecDeque<String>>,
    tools: HashMap<String, Tool>,
    nested: HashMap<String, Nested>,
    response_calls: HashMap<String, bool>,
    pending_tools: i64,
    usage: Tokens,
    out: Vec<Event>,
}

type Projected = Result<(), String>;

impl Projector {
    pub(crate) fn new(session_id: &str, turn_id: &str, model: &str) -> Self {
        Self {
            session_id: session_id.to_owned(),
            turn_id: turn_id.to_owned(),
            model: model.to_owned(),
            response: 0,
            message_id: String::new(),
            response_id: String::new(),
            step_open: false,
            streamed: false,
            compacting: false,
            part_ordinal: 0,
            parts: HashMap::new(),
            part_queues: HashMap::new(),
            tools: HashMap::new(),
            nested: HashMap::new(),
            response_calls: HashMap::new(),
            pending_tools: 0,
            usage: Tokens::default(),
            out: Vec::new(),
        }
    }

    /// The events projected since the last call, in order.
    pub(crate) fn take(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.out)
    }

    /// Records one event with `sessionID` added to its data.
    pub(crate) fn event(
        &mut self,
        kind: &str,
        mut data: Map<String, Value>,
        native: Option<Value>,
    ) {
        data.insert(
            "sessionID".to_owned(),
            Value::String(self.session_id.clone()),
        );
        let Ok(data) = go_map_raw(Value::Object(data)) else {
            return;
        };
        self.out.push(Event {
            kind: kind.to_owned(),
            data,
            native_ref: native.and_then(|value| go_map_raw(value).ok()),
        });
    }

    fn data(pairs: Value) -> Map<String, Value> {
        match pairs {
            Value::Object(map) => map,
            _ => Map::new(),
        }
    }

    pub(crate) fn native_ref(&self, params: &Value) -> Value {
        let mut r = Map::new();
        r.insert("provider".into(), "codex".into());
        r.insert("sessionID".into(), self.session_id.clone().into());
        r.insert("turnID".into(), self.turn_id.clone().into());
        let mut item_id = params
            .get("itemId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        if item_id.is_empty()
            && let Some(item) = params.get("item").and_then(Value::as_object)
        {
            item_id = string_field(item, &["id"]).to_owned();
        }
        if !item_id.is_empty() {
            r.insert("itemID".into(), item_id.into());
        }
        if !self.message_id.is_empty() {
            r.insert("messageID".into(), self.message_id.clone().into());
        }
        if !self.response_id.is_empty() {
            r.insert("responseID".into(), self.response_id.clone().into());
        }
        Value::Object(r)
    }

    fn ensure_step(&mut self, native_message_id: &str, mut native: Value) {
        if self.step_open {
            return;
        }
        self.response += 1;
        self.message_id = if native_message_id.is_empty() {
            format!("{}/response.{}", self.turn_id, self.response)
        } else {
            native_message_id.to_owned()
        };
        self.response_id.clear();
        self.step_open = true;
        self.streamed = false;
        self.part_ordinal = 0;
        self.usage = Tokens::default();
        if let Value::Object(r) = &mut native {
            r.insert("messageID".into(), self.message_id.clone().into());
        }
        let data = Self::data(json!({
            "assistantMessageID": self.message_id,
            "agent": "codex",
            "model": {"providerID": "openai", "id": self.model},
        }));
        self.event("session.step.started", data, Some(native));
    }

    pub(crate) fn item_started(&mut self, params: &Value) -> Projected {
        let item = decode_item(params).ok_or("codex: item/started has no item identity")?;
        if item.kind == "contextCompaction" {
            self.compacting = true;
            return Ok(());
        }
        if (item.kind == "reasoning" && self.parts.contains_key(&format!("reasoning\0{}", item.id)))
            || (item.kind == "agentMessage"
                && self.parts.contains_key(&format!("text\0{}", item.id)))
        {
            return Ok(());
        }
        if self.streamed && (!is_tool(&item.kind) || self.response_calls_settled()) {
            self.end_step(&Value::Null);
        }
        let native = self.native_ref(params);
        self.ensure_step(&item.id, native);
        match item.kind.as_str() {
            "agentMessage" => {
                let native = self.native_ref(params);
                self.content_part("text", &item.id, native);
            }
            "reasoning" => {
                let native = self.native_ref(params);
                self.content_part("reasoning", &item.id, native);
            }
            kind if is_tool(kind) => return self.start_tool(&item, params),
            _ => {}
        }
        Ok(())
    }

    fn content_part(&mut self, kind: &'static str, id: &str, native: Value) -> String {
        if id.is_empty()
            && let Some(first) = self.part_queues.get(kind).and_then(|q| q.front())
        {
            return first.clone();
        }
        let key = format!("{kind}\0{id}");
        if self.parts.contains_key(&key) {
            return key;
        }
        let part = Part {
            ordinal: self.part_ordinal,
            text: String::new(),
            done: false,
            visible: false,
            native,
        };
        self.part_ordinal += 1;
        self.parts.insert(key.clone(), part);
        self.part_queues
            .entry(kind)
            .or_default()
            .push_back(key.clone());
        self.flush_parts(kind);
        key
    }

    fn flush_parts(&mut self, kind: &'static str) {
        while let Some(key) = self.part_queues.get(kind).and_then(|q| q.front()).cloned() {
            let message_id = self.message_id.clone();
            let Some(part) = self.parts.get_mut(&key) else {
                return;
            };
            let (ordinal, native) = (part.ordinal, part.native.clone());
            let mut events = Vec::new();
            if !part.visible {
                events.push((
                    format!("session.{kind}.started"),
                    json!({"assistantMessageID": message_id, "ordinal": ordinal}),
                ));
                part.visible = true;
                if !part.done && !part.text.is_empty() {
                    events.push((
                        format!("session.{kind}.delta"),
                        json!({"assistantMessageID": message_id, "ordinal": ordinal, "delta": part.text}),
                    ));
                }
            }
            let done = part.done;
            if done {
                events.push((
                    format!("session.{kind}.ended"),
                    json!({"assistantMessageID": message_id, "ordinal": ordinal, "text": part.text}),
                ));
            }
            for (name, data) in events {
                self.event(&name, Self::data(data), Some(native.clone()));
            }
            if !done {
                return;
            }
            if let Some(q) = self.part_queues.get_mut(kind) {
                q.pop_front();
            }
        }
    }

    fn start_tool(&mut self, item: &Item, params: &Value) -> Projected {
        if self.tools.contains_key(&item.id) {
            return Err(format!("codex: tool {} opened twice", item.id));
        }
        let name = tool_name(item);
        self.tools.insert(item.id.clone(), Tool::default());
        if item.kind == "collabAgentToolCall" {
            self.nested.insert(
                item.id.clone(),
                Nested {
                    message_id: self.message_id.clone(),
                    events: Vec::new(),
                },
            );
        }
        self.pending_tools += 1;
        let native = self.native_ref(params);
        let m = self.message_id.clone();
        self.event(
            "session.tool.input.started",
            Self::data(json!({"assistantMessageID": m, "id": item.id, "name": name})),
            Some(native.clone()),
        );
        let input = tool_args(item);
        self.event(
            "session.tool.input.ended",
            Self::data(json!({"assistantMessageID": m, "id": item.id, "text": go_json(&input)})),
            Some(native.clone()),
        );
        self.event(
            "session.tool.called",
            Self::data(json!({"assistantMessageID": m, "id": item.id, "input": object_value(input), "executed": true})),
            Some(native),
        );
        Ok(())
    }

    pub(crate) fn text_delta(&mut self, params: &Value) -> Projected {
        self.content_delta("text", params)
    }

    pub(crate) fn reasoning_delta(&mut self, params: &Value) -> Projected {
        self.content_delta("reasoning", params)
    }

    fn content_delta(&mut self, kind: &'static str, params: &Value) -> Projected {
        let id = params
            .get("itemId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        if self
            .parts
            .get(&format!("{kind}\0{id}"))
            .is_some_and(|p| p.done)
        {
            return Ok(());
        }
        let native = self.native_ref(params);
        self.ensure_step(&id, native);
        let native = self.native_ref(params);
        let key = self.content_part(kind, &id, native);
        let delta = params
            .as_object()
            .map(|p| string_field(p, &["delta", "text"]).to_owned())
            .unwrap_or_default();
        let Some(part) = self.parts.get_mut(&key) else {
            return Ok(());
        };
        part.text.push_str(&delta);
        if !part.visible {
            return Ok(());
        }
        let ordinal = part.ordinal;
        let data = Self::data(
            json!({"assistantMessageID": self.message_id, "ordinal": ordinal, "delta": delta}),
        );
        let native = self.native_ref(params);
        self.event(&format!("session.{kind}.delta"), data, Some(native));
        Ok(())
    }

    pub(crate) fn tool_output_delta(&mut self, params: &Value) -> Projected {
        let id = params.get("itemId").and_then(Value::as_str).unwrap_or("");
        if id.is_empty() {
            return Err("codex: tool output delta has no itemId".to_owned());
        }
        let delta = params.get("delta").and_then(Value::as_str).unwrap_or("");
        let Some(state) = self.tools.get_mut(id).filter(|t| !t.done) else {
            return Ok(());
        };
        if state.output.len() + delta.len() <= MAX_TOOL_OUTPUT {
            state.output.push_str(delta);
        }
        let output = state.output.clone();
        let data = Self::data(json!({
            "assistantMessageID": self.message_id, "id": id,
            "metadata": {"output": output, "mode": "replace"},
        }));
        let native = self.native_ref(params);
        self.event("session.tool.progress", data, Some(native));
        Ok(())
    }

    pub(crate) fn item_completed(&mut self, params: &Value) -> Projected {
        let item = decode_item(params).ok_or("codex: item/completed has no item identity")?;
        if item.kind == "contextCompaction" {
            self.compacting = false;
            return Ok(());
        }
        for kind in ["text", "reasoning"] {
            if self
                .parts
                .get(&format!("{kind}\0{}", item.id))
                .is_some_and(|p| p.done)
            {
                return Ok(());
            }
        }
        if !self.step_open {
            let native = self.native_ref(params);
            self.ensure_step(&item.id, native);
        }
        let native = self.native_ref(params);
        match item.kind.as_str() {
            "agentMessage" => {
                let text = item.value.get("text").and_then(Value::as_str).unwrap_or("");
                self.complete_part("text", &item.id, text, native);
            }
            "reasoning" => {
                let mut text = joined(item.value.get("summary"));
                if text.is_empty() {
                    text = joined(item.value.get("content"));
                }
                if text.is_empty() && !self.parts.contains_key(&format!("reasoning\0{}", item.id)) {
                    return Ok(());
                }
                self.complete_part("reasoning", &item.id, &text, native);
            }
            kind if is_tool(kind) => {
                if !self.tools.contains_key(&item.id) {
                    self.start_tool(&item, params)?;
                }
                let state = self
                    .tools
                    .get_mut(&item.id)
                    .ok_or("codex: tool state lost")?;
                if state.done {
                    return Err(format!("codex: tool {} completed twice", item.id));
                }
                state.done = true;
                self.pending_tools -= 1;
                let nested = self
                    .nested
                    .get(&item.id)
                    .map(|n| n.events.clone())
                    .unwrap_or_default();
                let m = self.message_id.clone();
                if let Some(message) = tool_failure(&item) {
                    let mut data = Self::data(json!({
                        "assistantMessageID": m, "id": item.id,
                        "error": {"type": item.kind, "message": message}, "executed": true,
                    }));
                    if !nested.is_empty() {
                        data.insert(
                            "content".into(),
                            json!([{"type": "transcript", "events": nested}]),
                        );
                    }
                    self.event("session.tool.failed", data, Some(native));
                } else {
                    let mut content =
                        vec![json!({"type": "text", "text": output_text(&tool_output(&item))})];
                    if !nested.is_empty() {
                        content.push(json!({"type": "transcript", "events": nested}));
                    }
                    let data = Self::data(json!({
                        "assistantMessageID": m, "id": item.id, "content": content, "executed": true,
                    }));
                    self.event("session.tool.success", data, Some(native));
                }
                if self.streamed && self.pending_tools == 0 && self.response_calls_settled() {
                    self.end_step(params);
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn complete_part(&mut self, kind: &'static str, id: &str, text: &str, native: Value) {
        let key = self.content_part(kind, id, native);
        let Some(part) = self.parts.get_mut(&key) else {
            return;
        };
        if part.done {
            return;
        }
        text.clone_into(&mut part.text);
        part.done = true;
        self.flush_parts(kind);
        if self.streamed && self.pending_tools == 0 && self.response_calls_settled() {
            self.end_step(&Value::Null);
        }
    }

    /// Attaches one event of a native child thread to the collaboration
    /// tool that spawned it.
    pub(crate) fn nested_event(&mut self, parent_tool: &str, event: &Event) -> Projected {
        let Some(state) = self.nested.get_mut(parent_tool) else {
            return Err(format!(
                "codex: nested transcript for unknown parent tool {parent_tool}"
            ));
        };
        let mut entry = Map::new();
        entry.insert("type".into(), event.kind.clone().into());
        entry.insert(
            "data".into(),
            serde_json::from_str(event.data.get()).unwrap_or(Value::Null),
        );
        if let Some(r) = &event.native_ref {
            entry.insert(
                "nativeRef".into(),
                serde_json::from_str(r.get()).unwrap_or(Value::Null),
            );
        }
        let entry = Value::Object(entry);
        if state.events.len() < MAX_NESTED_EVENTS {
            state.events.push(entry.clone());
        }
        let data = Self::data(json!({
            "assistantMessageID": state.message_id,
            "id": parent_tool,
            "metadata": {"mode": "append", "transcript": [entry]},
        }));
        let native = json!({"provider": "codex", "sessionID": self.session_id, "turnID": self.turn_id, "itemID": parent_tool});
        self.event("session.tool.progress", data, Some(native));
        Ok(())
    }

    pub(crate) fn raw_response_item_completed(&mut self, params: &Value) -> Projected {
        if self.compacting {
            return Ok(());
        }
        let Some((id, output)) = raw_response_tool(params) else {
            return Ok(());
        };
        if output {
            if let Some(settled) = self.response_calls.get_mut(&id) {
                *settled = true;
            }
        } else {
            self.response_calls.insert(id, false);
        }
        if self.streamed && self.pending_tools == 0 && self.response_calls_settled() {
            self.end_step(params);
        }
        Ok(())
    }

    pub(crate) fn raw_response_completed(&mut self, params: &Value) -> Projected {
        if self.compacting {
            return Ok(());
        }
        if self.streamed {
            return Err("codex: response completed twice before its step ended".to_owned());
        }
        let value = params
            .as_object()
            .ok_or("codex: decode raw response completion: not an object")?;
        let response_id = string_field(value, &["responseId", "response_id", "id"]).to_owned();
        if response_id.is_empty() {
            return Err("codex: rawResponse/completed has no responseId".to_owned());
        }
        let native = self.native_ref(params);
        self.ensure_step(&response_id, native);
        self.response_id = response_id;
        self.usage = value
            .get("usage")
            .and_then(Value::as_object)
            .map(normalize_usage)
            .unwrap_or_default();
        self.streamed = true;
        let data = Self::data(json!({"assistantMessageID": self.message_id}));
        let native = self.native_ref(params);
        self.event("session.step.streamed", data, Some(native));
        if self.pending_tools == 0 && self.response_calls_settled() {
            self.end_step(params);
        }
        Ok(())
    }

    fn response_calls_settled(&self) -> bool {
        self.response_calls.values().all(|settled| *settled)
    }

    pub(crate) fn token_usage_updated(&mut self, params: &Value) -> Projected {
        if !self.step_open || self.usage != Tokens::default() {
            return Ok(());
        }
        if let Some(last) = params
            .get("tokenUsage")
            .and_then(|u| u.get("last"))
            .and_then(Value::as_object)
        {
            self.usage = normalize_usage(last);
        }
        Ok(())
    }

    pub(crate) fn turn_completed(&mut self, params: &Value) -> Projected {
        if !self.step_open {
            return Ok(());
        }
        for kind in ["text", "reasoning"] {
            let keys: Vec<String> = self
                .part_queues
                .get(kind)
                .map(|q| q.iter().cloned().collect())
                .unwrap_or_default();
            for key in keys {
                if let Some(part) = self.parts.get_mut(&key) {
                    part.done = true;
                }
            }
            self.flush_parts(kind);
        }
        if self.pending_tools != 0 {
            return Err(format!(
                "codex: turn completed with {} unsettled tools",
                self.pending_tools
            ));
        }
        self.end_step(params);
        Ok(())
    }

    /// Projects the native error notification; returns whether the native
    /// side will retry.
    pub(crate) fn harness_error(&mut self, params: &Value) -> Projected {
        let will_retry = params
            .get("willRetry")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let error = match params.get("error") {
            Some(Value::Object(e)) => Value::Object(e.clone()),
            _ => json!({"value": null}),
        };
        let native = self.native_ref(params);
        self.ensure_step("", native.clone());
        let native = self.native_ref(params);
        let m = self.message_id.clone();
        if will_retry {
            self.event(
                "session.retry.scheduled",
                Self::data(json!({"assistantMessageID": m, "error": error})),
                Some(native),
            );
            return Ok(());
        }
        self.event(
            "session.step.failed",
            Self::data(json!({"assistantMessageID": m, "finish": "error", "error": error})),
            Some(native),
        );
        self.reset_step();
        Ok(())
    }

    /// Projects a refused server request; returns the request ID.
    pub(crate) fn approval_requested(&mut self, method: &str, params: &Value) -> String {
        let value = params.as_object().cloned().unwrap_or_default();
        let mut id = string_field(&value, &["approvalId", "itemId"]).to_owned();
        if id.is_empty() {
            id = format!("{}/request.{}", self.turn_id, self.response + 1);
        }
        let native = self.native_ref(params);
        self.event(
            "permission.asked",
            Self::data(json!({"id": id, "permission": method, "metadata": value})),
            Some(native),
        );
        id
    }

    pub(crate) fn approval_replied(&mut self, id: &str, decision: &str, params: &Value) {
        let native = self.native_ref(params);
        self.event(
            "permission.replied",
            Self::data(json!({"requestID": id, "reply": decision})),
            Some(native),
        );
    }

    fn end_step(&mut self, params: &Value) {
        if !self.step_open {
            return;
        }
        let queued = |k: &str| self.part_queues.get(k).is_some_and(|q| !q.is_empty());
        if queued("text") || queued("reasoning") {
            return;
        }
        let native = self.native_ref(params);
        let u = self.usage;
        let data = Self::data(json!({
            "assistantMessageID": self.message_id, "finish": "unknown", "cost": 0,
            "tokens": {
                "input": num(u.input), "output": num(u.output), "reasoning": num(u.reasoning),
                "cache": {"read": num(u.cache_read), "write": num(u.cache_write)},
            },
        }));
        self.event("session.step.ended", data, Some(native));
        self.reset_step();
    }

    fn reset_step(&mut self) {
        self.step_open = false;
        self.streamed = false;
        self.part_queues.clear();
        self.message_id.clear();
        self.response_id.clear();
        self.tools.clear();
        self.response_calls.clear();
        self.pending_tools = 0;
    }
}

/// Dispatches one routed notification to the projector, Go's
/// `projectChildNotification`.
pub(crate) fn project(p: &mut Projector, method: &str, params: &Value) -> Projected {
    match method {
        "item/started" => p.item_started(params),
        "item/agentMessage/delta" => p.text_delta(params),
        "item/reasoning/summaryTextDelta" => p.reasoning_delta(params),
        "item/commandExecution/outputDelta" => p.tool_output_delta(params),
        "item/completed" => p.item_completed(params),
        "rawResponseItem/completed" => p.raw_response_item_completed(params),
        "rawResponse/completed" => p.raw_response_completed(params),
        "thread/tokenUsage/updated" => p.token_usage_updated(params),
        "turn/completed" => p.turn_completed(params),
        "error" => p.harness_error(params),
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kinds(p: &mut Projector) -> Vec<String> {
        p.take().into_iter().map(|e| e.kind).collect()
    }

    #[test]
    fn projects_a_tool_turn_like_go() {
        let mut p = Projector::new("t", "u", "gpt");
        let started = json!({"threadId": "t", "turnId": "u", "item": {"id": "c1", "type": "commandExecution", "command": "ls", "cwd": "/w"}});
        project(&mut p, "item/started", &started).expect("start");
        project(
            &mut p,
            "item/commandExecution/outputDelta",
            &json!({"threadId": "t", "turnId": "u", "itemId": "c1", "delta": "a<b"}),
        )
        .expect("delta");
        let done = json!({"threadId": "t", "turnId": "u", "item": {"id": "c1", "type": "commandExecution", "aggregatedOutput": "a<b", "status": "completed"}});
        project(&mut p, "item/completed", &done).expect("done");
        project(&mut p, "rawResponse/completed", &json!({"threadId": "t", "turnId": "u", "responseId": "r1", "usage": {"inputTokens": 10, "cachedInputTokens": 4, "outputTokens": 3, "reasoningOutputTokens": 1}})).expect("raw");
        let events = p.take();
        let names: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
        assert_eq!(
            names,
            [
                "session.step.started",
                "session.tool.input.started",
                "session.tool.input.ended",
                "session.tool.called",
                "session.tool.progress",
                "session.tool.success",
                "session.step.streamed",
                "session.step.ended",
            ]
        );
        assert_eq!(
            events[2].to_go_json(),
            r#"{"type":"session.tool.input.ended","data":{"assistantMessageID":"c1","id":"c1","sessionID":"t","text":"{\"command\":\"ls\",\"cwd\":\"/w\"}"}}"#
        );
        assert_eq!(
            events[7].data.get(),
            r#"{"assistantMessageID":"c1","cost":0,"finish":"unknown","sessionID":"t","tokens":{"cache":{"read":4,"write":0},"input":6,"output":2,"reasoning":1}}"#
        );
        assert_eq!(
            events[7].native_ref.as_ref().map(|r| r.get()),
            Some(
                r#"{"messageID":"c1","provider":"codex","responseID":"r1","sessionID":"t","turnID":"u"}"#
            )
        );
    }

    #[test]
    fn buffers_overlapping_text_parts() {
        let mut p = Projector::new("t", "u", "m");
        let delta =
            |id: &str, d: &str| json!({"threadId": "t", "turnId": "u", "itemId": id, "delta": d});
        p.text_delta(&delta("a", "one")).expect("a");
        p.text_delta(&delta("b", "two")).expect("b");
        assert_eq!(
            kinds(&mut p),
            [
                "session.step.started",
                "session.text.started",
                "session.text.delta"
            ]
        );
        let done = |id: &str, t: &str| json!({"threadId": "t", "turnId": "u", "item": {"id": id, "type": "agentMessage", "text": t}});
        p.item_completed(&done("a", "one")).expect("a done");
        assert_eq!(
            kinds(&mut p),
            [
                "session.text.ended",
                "session.text.started",
                "session.text.delta"
            ]
        );
        p.turn_completed(&json!({"threadId": "t", "turn": {"id": "u", "status": "completed"}}))
            .expect("turn");
        assert_eq!(kinds(&mut p), ["session.text.ended", "session.step.ended"]);
    }

    #[test]
    fn encodes_numbers_like_go() {
        assert_eq!(num(6.0), json!(6));
        assert_eq!(num(0.5), json!(0.5));
        assert_eq!(
            go_json(&json!({"b": "<", "a": 1})),
            r#"{"a":1,"b":"\u003c"}"#
        );
    }
}
