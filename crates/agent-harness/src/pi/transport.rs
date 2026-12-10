use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use futures::StreamExt;
use pi_ai::{
    ApiProvider, Model, StreamOptions, ThinkingLevel,
    providers::openai_completions::OpenAICompletions,
};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::router::Router;

const MAX_CATALOG_BYTES: usize = 2 * 1024 * 1024;
const API: &str = "openai-completions";

pub(super) struct Authority {
    pub(super) model: Model,
    pub(super) options: StreamOptions,
    pub(super) credential: Credential,
}

#[derive(Clone)]
pub(super) struct Credential(Arc<str>);

impl Credential {
    fn load(router: &Router) -> Result<Self, String> {
        let key = std::env::var(&router.api_key_env).unwrap_or_default();
        if key.trim().is_empty() {
            return Err(format!(
                "pi: {} is required for the selected router",
                router.api_key_env
            ));
        }
        if key.len() > 4096
            || reqwest::header::HeaderValue::from_str(&format!("Bearer {key}")).is_err()
        {
            return Err(format!(
                "pi: {} is not a valid bearer credential",
                router.api_key_env
            ));
        }
        Ok(Self(key.into()))
    }

    pub(super) fn matches(&self, text: &str) -> bool {
        text.contains(self.0.as_ref())
    }

    pub(super) fn redact(&self, text: &mut String) {
        if text.contains(self.0.as_ref()) {
            *text = text.replace(self.0.as_ref(), "[redacted]");
        }
    }

    pub(super) fn redact_json(&self, value: &mut Value) {
        match value {
            Value::String(text) => self.redact(text),
            Value::Array(items) => items.iter_mut().for_each(|item| self.redact_json(item)),
            Value::Object(fields) if fields.keys().any(|key| key.contains(self.0.as_ref())) => {
                *fields = std::mem::take(fields)
                    .into_iter()
                    .map(|(mut key, mut value)| {
                        self.redact(&mut key);
                        self.redact_json(&mut value);
                        (key, value)
                    })
                    .collect();
            }
            Value::Object(fields) => fields.values_mut().for_each(|item| self.redact_json(item)),
            _ => {}
        }
    }
}

impl Authority {
    pub(super) async fn resolve(
        router: &Router,
        name: &str,
        cancel: &CancellationToken,
    ) -> Result<Self, String> {
        let endpoint = router.base_url.trim_end_matches('/');
        // Resolve with the same parser that sends the request. Check its authority
        // too, so a differing interpretation can never receive the bearer token.
        let parsed =
            reqwest::Url::parse(endpoint).map_err(|_| "pi: invalid router HTTP endpoint")?;
        let loopback = matches!(parsed.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
        if !parsed.username().is_empty()
            || parsed.password().is_some()
            || parsed.query().is_some()
            || parsed.fragment().is_some()
            || !(parsed.scheme() == "https" || (parsed.scheme() == "http" && loopback))
        {
            return Err("pi: invalid router HTTP authority".into());
        }
        let credential = Credential::load(router)?;
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .pool_max_idle_per_host(1)
            .connect_timeout(Duration::from_secs(15))
            .read_timeout(Duration::from_secs(90));
        // Match Go's direct loopback requests while allowing the caller's
        // configured proxy for remote TLS endpoints.
        let client = if loopback { client.no_proxy() } else { client }
            .build()
            .map_err(|_| "pi: build router HTTP client")?;
        let key = credential.0.as_ref();
        let model = if router.is_diffusion() {
            let id = diffusion_id(name);
            tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err("pi: turn cancelled".into()),
                model = diffusion_model(&client, endpoint, id, key) => model?,
            }
        } else {
            custom_model(router, name)
        };
        Ok(Self {
            model,
            options: StreamOptions {
                api_key: Some(key.into()),
                http_client: Some(client),
                bounded_router: true,
                timeout_ms: Some(90_000),
                max_retries: Some(3),
                headers: BTreeMap::from([("user-agent".into(), user_agent())]),
                on_payload: Some(pi_ai::registry::payload_hook({
                    let credential = credential.clone();
                    move |payload, _| {
                        let mut payload = go_request(payload, Some(&credential));
                        credential.redact_json(&mut payload);
                        Some(payload)
                    }
                })),

                ..Default::default()
            },
            credential,
        })
    }
}

pub(super) fn stream(
    model: &Model,
    context: &pi_ai::Context,
    options: StreamOptions,
) -> pi_ai::AssistantMessageEventStream {
    // Invoke the codec directly. The provider registry can resolve implicit auth
    // from the environment and publish telemetry for other Pi callers.
    OpenAICompletions.stream(model, context, options)
}

/// Go's built-in Diffusion router removes exactly one leading `diffusion/`;
/// custom routers receive the caller's model ID unchanged.
fn diffusion_id(name: &str) -> &str {
    name.strip_prefix("diffusion/").unwrap_or(name)
}

fn user_agent() -> String {
    let os = if cfg!(target_os = "macos") {
        "darwin"
    } else {
        std::env::consts::OS
    };
    let arch = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        "x86_64" => "amd64",
        "x86" => "386",
        arch => arch,
    };
    format!("pi ({os} {arch})")
}

fn go_request(payload: &Value, credential: Option<&Credential>) -> Value {
    let mut payload = payload.clone();
    if let Some(messages) = payload["messages"].as_array_mut() {
        for message in messages {
            if let Some(calls) = message.get_mut("tool_calls").and_then(Value::as_array_mut) {
                for call in calls {
                    let arguments = &mut call["function"]["arguments"];
                    if let Some(mut parsed) = arguments
                        .as_str()
                        .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
                    {
                        if let Some(credential) = credential {
                            credential.redact_json(&mut parsed);
                        }
                        parsed.sort_all_objects();
                        *arguments = json!(crate::turn::go_escape_raw(&parsed.to_string()));
                    }
                }
            }
        }
    }
    payload.sort_all_objects();
    payload
}

pub(super) fn reasoning(model: &Model) -> Option<ThinkingLevel> {
    // Go's fresh settings select medium, then clamp to the model's supported levels.
    (model.reasoning || model.thinking_level_map.is_some()).then_some(ThinkingLevel::Medium)
}

fn model_base(endpoint: &str, id: &str, provider: &str) -> Model {
    Model {
        id: id.to_owned(),
        name: id.to_owned(),
        provider: provider.to_owned(),
        api: API.to_owned(),
        model_type: Some("chat".to_owned()),
        base_url: endpoint.to_owned(),
        input: vec!["text".to_owned()],
        ..Model::default()
    }
}

fn custom_model(router: &Router, name: &str) -> Model {
    let mut model = model_base(&router.base_url, name, "custom-router");
    model.context_window = if router.context_window == 0 {
        8192_u64.max(router.max_tokens as u64)
    } else {
        router.context_window as u64
    };
    model.max_tokens = if router.max_tokens == 0 {
        1024.min(model.context_window)
    } else {
        router.max_tokens as u64
    };
    model.compat = Some(json!({
        "supportsStore": false,
        "supportsDeveloperRole": false,
        "supportsReasoningEffort": false,
        "supportsUsageInStreaming": false,
        "maxTokensField": "max_tokens",
        "thinkingFormat": "openai",
        "supportsLongCacheRetention": false,
        "sendSessionAffinityHeaders": false,
        "requiresReasoningContentOnAssistantMessages": false
    }));
    model
}

#[derive(Deserialize)]
struct ModelList {
    #[serde(default)]
    data: Vec<CatalogModel>,
}

#[derive(Deserialize)]
struct CatalogModel {
    #[serde(default)]
    id: String,
    #[serde(default)]
    context_window: u64,
    #[serde(default)]
    max_output_tokens: u64,
    #[serde(default)]
    capabilities: Option<Capabilities>,
    #[serde(default)]
    client_compat: Option<ClientCompat>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Capabilities {
    Flags(BTreeMap<String, bool>),
    Names(Vec<String>),
}

impl Capabilities {
    fn has(&self, name: &str) -> bool {
        match self {
            Self::Flags(flags) => flags.get(name) == Some(&true),
            Self::Names(names) => names.iter().any(|candidate| candidate == name),
        }
    }
}

#[derive(Deserialize)]
struct ClientCompat {
    pi: Option<Value>,
}

async fn diffusion_model(
    client: &reqwest::Client,
    endpoint: &str,
    id: &str,
    key: &str,
) -> Result<Model, String> {
    let mut header = reqwest::header::HeaderValue::from_str(&format!("Bearer {key}"))
        .map_err(|_| "pi: invalid router credential")?;
    header.set_sensitive(true);
    let response = client
        .get(format!("{endpoint}/models"))
        .header(reqwest::header::AUTHORIZATION, header)
        .send()
        .await
        .map_err(|_| "pi: fetch model catalog: request failed")?;
    if response.status() != reqwest::StatusCode::OK {
        return Err(format!("pi: fetch model catalog: {}", response.status()));
    }
    let mut bytes = Vec::new();
    let mut body = response.bytes_stream();
    while let Some(chunk) = body.next().await {
        let chunk = chunk.map_err(|_| "pi: read model catalog: request failed")?;
        if chunk.len() > MAX_CATALOG_BYTES - bytes.len() {
            return Err("pi: model catalog exceeds 2 MiB".into());
        }
        bytes.extend_from_slice(&chunk);
    }
    catalog_model(&bytes, endpoint, id)
}

fn catalog_model(bytes: &[u8], endpoint: &str, id: &str) -> Result<Model, String> {
    let list: ModelList =
        serde_json::from_slice(bytes).map_err(|_| "pi: parse model catalog: invalid data")?;
    let mut usable = false;
    let mut present = false;
    let mut model = model_base(endpoint, id, "diffusion");
    for entry in list.data {
        let Some(caps) = entry.capabilities else {
            continue;
        };
        if entry.id.is_empty()
            || !(caps.has("openai_chat") || caps.has("chat"))
            || !caps.has("tools")
        {
            continue;
        }
        usable = true;
        if entry.id != id {
            continue;
        }
        present = true;
        model.context_window = entry.context_window;
        model.max_tokens = entry.max_output_tokens;
        model.reasoning = caps.has("reasoning");
        model.input.truncate(1);
        if caps.has("vision") {
            model.input.push("image".into());
        }
        model.compat = entry.client_compat.and_then(|compat| compat.pi);
        model.thinking_level_map = model.compat.as_ref().and_then(|compat| {
            serde_json::from_value(compat.get("thinkingLevelMap")?.clone()).ok()
        });
    }
    if !usable {
        return Err("pi: parse model catalog: router catalog has no models".into());
    }
    // Pin fallback data from pi/diffusion_models_gen.go. A present catalog entry
    // takes precedence even when it reports zero limits.
    if !present && let Some((window, output)) = fallback_limits(id) {
        model.context_window = window;
        model.max_tokens = output;
        model.input.push("image".into());
    }
    Ok(model)
}

fn fallback_limits(id: &str) -> Option<(u64, u64)> {
    match id {
        "deepseek-4.1-flash" => Some((1_048_576, 262_144)),
        "glm-5.3" | "glm-5.3-vision" | "muse-spark-open" => Some((524_288, 131_072)),
        "glm-5.3-flash" => Some((524_288, 163_840)),
        "inkling-2-small" => Some((1_000_000, 65_536)),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diffusion_strips_only_its_own_prefix_and_custom_ids_stay_raw() {
        assert_eq!(diffusion_id("diffusion/glm-5.3"), "glm-5.3");
        assert_eq!(diffusion_id("diffusion/diffusion/x"), "diffusion/x");
        assert_eq!(diffusion_id("pi/glm-5.3"), "pi/glm-5.3");
        assert_eq!(diffusion_id("glm-5.3"), "glm-5.3");
        assert_eq!(diffusion_id("Diffusion/glm-5.3"), "Diffusion/glm-5.3");
        let custom = Router {
            base_url: "http://127.0.0.1:9/v1".into(),
            ..Router::diffusion()
        };
        for name in ["diffusion/glm-5.3", "pi/glm-5.3", "vendor/model"] {
            assert_eq!(custom_model(&custom, name).id, name);
        }
    }

    #[test]
    fn diffusion_metadata_and_go_fallback_are_preserved() {
        let catalog = br#"{"data":[
            {"id":"glm-5.3","context_window":33333,"max_output_tokens":777,
             "capabilities":["openai_chat","tools","vision","reasoning"],
             "client_compat":{"pi":{"thinkingFormat":"zai","maxTokensField":"max_tokens",
                                    "thinkingLevelMap":{"medium":"high","off":null}}}},
            {"id":"embed-only","capabilities":{"embedding":true}}
        ]}"#;
        let selected = catalog_model(catalog, "https://router.example/v1", "glm-5.3")
            .expect("catalog selection");
        assert_eq!((selected.context_window, selected.max_tokens), (33333, 777));
        assert!(selected.supports_images());
        assert_eq!(reasoning(&selected), Some(ThinkingLevel::Medium));
        let map = selected.thinking_level_map.expect("thinking map");
        assert_eq!(map["medium"].as_deref(), Some("high"));
        assert_eq!(map["off"], None);
        let known = catalog_model(catalog, "https://router.example/v1", "deepseek-4.1-flash")
            .expect("known fallback");
        assert_eq!(
            (known.context_window, known.max_tokens),
            (1_048_576, 262_144)
        );
        let unknown = catalog_model(catalog, "https://router.example/v1", "unlisted")
            .expect("generic fallback");
        assert_eq!((unknown.context_window, unknown.max_tokens), (0, 0));
        assert!(catalog_model(br#"{"data":[]}"#, "https://router.example/v1", "unlisted").is_err());
    }

    #[test]
    fn effort_support_follows_diffusion_model_capabilities() {
        let catalog = br#"{"data":[
            {"id":"reasoner","context_window":64000,"max_output_tokens":4096,
             "capabilities":["openai_chat","tools","reasoning"]},
            {"id":"plain","context_window":64000,"max_output_tokens":4096,
             "capabilities":["openai_chat","tools"]}
        ]}"#;
        let reasoner =
            catalog_model(catalog, "https://router.example/v1", "reasoner").expect("reasoner");
        assert!(reasoning(&reasoner).is_some());
        let supported = pi_ai::simple_options::supported_thinking_levels(&reasoner);
        for level in [
            ThinkingLevel::Low,
            ThinkingLevel::Medium,
            ThinkingLevel::High,
        ] {
            assert!(supported.contains(&level), "missing {level:?}");
        }
        let plain = catalog_model(catalog, "https://router.example/v1", "plain").expect("plain");
        assert!(reasoning(&plain).is_none());
        let custom = custom_model(
            &Router {
                base_url: "http://127.0.0.1:9/v1".into(),
                ..Router::diffusion()
            },
            "vendor/model",
        );
        assert!(reasoning(&custom).is_none());
    }
}
