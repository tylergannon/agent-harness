//! The private Claude structured-output envelope used by the Go adapter.

use serde::{Deserialize, Deserializer};
use serde_json::{Map, Value, json, value::RawValue};

pub(super) fn schema(source: &str) -> Result<Value, serde_json::Error> {
    let mut caller: Value = serde_json::from_str(source)?;
    let mut defs = caller["$defs"].as_object().cloned().unwrap_or_default();
    let mut name = "__gimbal_completion_value".to_owned();
    while defs.contains_key(&name) {
        name.push('_');
    }
    let mut legacy = None;
    let mut dialect = None;
    if let Some(root) = caller.as_object_mut() {
        if !root.contains_key("$id") {
            rewrite(root, &name, false);
            defs = root
                .remove("$defs")
                .and_then(|v| v.as_object().cloned())
                .unwrap_or_default();
            // Go hoists only an object; any other value stays in place.
            if root.get("definitions").is_some_and(Value::is_object) {
                legacy = root.remove("definitions");
            }
        }
        dialect = root.remove("$schema");
    }
    defs.insert(name.clone(), caller);
    let mut wrapped = json!({
        "type": "object",
        "description": "Report the state of this response to the current prompt, not the larger workflow goal. Return completed with the requested value once this prompt's work is done, even when the value selects work for another agent or reports unmet requirements. Return waiting only when work needed to answer this same prompt is still running, such as a background tool task whose result you need; continue after its notification before returning completed.",
        "properties": {
            "state": {
                "type": "string", "enum": ["waiting", "completed"],
                "description": "Completion of this prompt's requested response: completed when its value is ready; waiting only for pending work needed to produce that value."
            },
            "message": {"type":"string", "description":"Required for waiting: a short witness of what remains pending. Omit when completed."},
            "value": {"$ref": format!("#/$defs/{name}")}
        },
        "required": ["state"],
        "additionalProperties": false,
        "$defs": defs
    });
    if let Some(dialect) = dialect {
        wrapped["$schema"] = dialect;
    }
    if let Some(legacy) = legacy {
        wrapped["definitions"] = legacy;
    }
    wrapped.sort_all_objects();
    Ok(wrapped)
}

fn rewrite(map: &mut Map<String, Value>, root: &str, nested: bool) {
    let nested = nested || map.contains_key("$id");
    for (key, value) in map {
        match key.as_str() {
            "properties" | "patternProperties" | "dependentSchemas" | "$defs" | "definitions" => {
                if let Some(children) = value.as_object_mut() {
                    for child in children.values_mut() {
                        rewrite_value(child, root, nested);
                    }
                }
            }
            "const" | "default" | "enum" | "examples" => {}
            "$ref" | "$dynamicRef" | "$recursiveRef" if !nested => {
                if let Some(reference) = value.as_str()
                    && (reference == "#" || reference.starts_with("#/"))
                    && reference != "#/$defs"
                    && !reference.starts_with("#/$defs/")
                    && reference != "#/definitions"
                    && !reference.starts_with("#/definitions/")
                {
                    *value = Value::String(format!("#/$defs/{root}{}", &reference[1..]));
                }
            }
            _ => rewrite_value(value, root, nested),
        }
    }
}

fn rewrite_value(value: &mut Value, root: &str, nested: bool) {
    match value {
        Value::Object(map) => rewrite(map, root, nested),
        Value::Array(items) => {
            for item in items {
                rewrite_value(item, root, nested);
            }
        }
        _ => {}
    }
}

/// None means the same prompt is still waiting. Invalid completion uses the
/// invalid-output path even when the schema would accept a real JSON null.
pub(super) fn output(frame: &Value, raw: &[u8], structured: bool) -> Option<String> {
    if !structured {
        if matches!(
            frame["terminal_reason"].as_str(),
            Some("background_requested" | "tool_deferred")
        ) {
            return None;
        }
        return Some(match frame["result"].as_str() {
            Some(text) if !text.trim().is_empty() => Value::String(text.to_owned()).to_string(),
            _ => "{".to_owned(),
        });
    }
    let completion = serde_json::from_slice::<ResultEnvelope<'_>>(raw)
        .ok()
        .and_then(|result| result.structured_output);
    if let Some(completion) = completion {
        match completion.state.as_str() {
            "waiting" if completion.message.is_some() => return None,
            "completed" if let Some(value) = completion.value => {
                return Some(value.get().to_owned());
            }
            _ => {}
        }
    }
    Some("{".to_owned())
}

#[derive(Deserialize)]
struct ResultEnvelope<'a> {
    #[serde(borrow)]
    structured_output: Option<Completion<'a>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Completion<'a> {
    state: String,
    message: Option<String>,
    #[serde(borrow, default, deserialize_with = "present_value")]
    value: Option<&'a RawValue>,
}

fn present_value<'de, D: Deserializer<'de>>(de: D) -> Result<Option<&'de RawValue>, D::Error> {
    // Option's normal deserializer conflates an absent value with JSON null.
    <&RawValue>::deserialize(de).map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rewrites_root_refs_and_keeps_definition_names_and_literal_instances() {
        let wrapped = schema(
            r##"{
            "$schema":"https://json-schema.org/draft/2020-12/schema",
            "type":"object","properties":{"a":{"$ref":"#$ignored"},
            "b":{"$ref":"#/properties/a"},"c":{"$ref":"#/$defs/leaf"}},
            "$defs":{"__gimbal_completion_value":{"type":"integer"},"leaf":{"const":{"$ref":"#"}}},
            "definitions":{"legacy":{"$ref":"#"}},
            "examples":[{"$ref":"#"}]
        }"##,
        )
        .expect("wrapped");
        let root = &wrapped["$defs"]["__gimbal_completion_value_"];
        assert_eq!(
            wrapped["$schema"],
            "https://json-schema.org/draft/2020-12/schema"
        );
        assert_eq!(
            wrapped["properties"]["value"]["$ref"],
            "#/$defs/__gimbal_completion_value_"
        );
        assert_eq!(root["properties"]["a"]["$ref"], "#$ignored");
        assert_eq!(
            root["properties"]["b"]["$ref"],
            "#/$defs/__gimbal_completion_value_/properties/a"
        );
        assert_eq!(root["properties"]["c"]["$ref"], "#/$defs/leaf");
        assert_eq!(wrapped["$defs"]["leaf"]["const"]["$ref"], "#");
        assert_eq!(
            wrapped["definitions"]["legacy"]["$ref"],
            "#/$defs/__gimbal_completion_value_"
        );
        assert_eq!(root["examples"][0]["$ref"], "#");
    }

    #[test]
    fn keeps_actual_null_and_duplicate_caller_keys_for_strict_validation() {
        let parse = |raw: &str| output(&Value::Null, raw.as_bytes(), true);
        assert_eq!(
            parse(r#"{"structured_output":{"state":"completed","value":null}}"#).as_deref(),
            Some("null")
        );
        assert_eq!(
            parse(r#"{"structured_output":{"state":"completed","value":{"a":1,"a":2}}}"#)
                .as_deref(),
            Some(r#"{"a":1,"a":2}"#)
        );
        assert_eq!(
            parse(r#"{"structured_output":{"state":"completed","state":"waiting","value":null}}"#)
                .as_deref(),
            Some("{")
        );
        assert_eq!(
            parse(r#"{"structured_output":{"state":"waiting","message":"pending","value":null}}"#),
            None
        );
    }

    /// Lines of `completionSchema` output captured from the pinned Go
    /// adapter (`ba037125`). The `--json-schema` text reaches the model, so
    /// the composed bytes must match, including key order.
    #[test]
    fn composes_the_same_bytes_as_go() {
        for line in include_str!("go_completion_schemas.jsonl").lines() {
            let case: Value = serde_json::from_str(line).expect("case");
            let input = case["input"].as_str().expect("input");
            let composed = schema(input).expect("compose").to_string();
            assert_eq!(composed, case["go"].as_str().expect("go"), "{input}");
        }
    }
}
