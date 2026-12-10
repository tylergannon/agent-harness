use std::time::Duration;

use serde_json::json;

use super::OpenAICompletions;
use super::test_support::{API, chunk, done, finish, ok_frames, options, tool_result, user_context, with_role};
use crate::providers::common::ROUTER_FRAME_BYTES;
use crate::providers::mock_server::{MockResponse, MockServer, collect, frame, test_model};
use crate::registry::{ApiProvider, StreamOptions};
use crate::types::{ContentBlock, Message, StopReason};

fn router_options() -> StreamOptions {
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .expect("build the fixture client");
    StreamOptions {
        http_client: Some(client),
        max_queued_events: std::num::NonZeroUsize::new(1),
        timeout_ms: Some(2500),
        ..options()
    }
}

#[tokio::test]
async fn preserves_the_no_redirect_contract() {
    let server = MockServer::sequence(vec![
        MockResponse::with_headers(307, &[("location", "/unexpected")], ""),
        MockResponse::Sse(ok_frames()),
    ])
    .await;
    let model = test_model(API, "local", &format!("{}/v1", server.base_url));
    let answer = OpenAICompletions.stream(&model, &user_context("synthetic input"), router_options());
    let (_, message) = tokio::time::timeout(Duration::from_secs(5), collect(answer)).await.expect("stream settled");
    assert_eq!(message.stop_reason, StopReason::Error);
    assert!(message.error_message.as_deref().is_some_and(|error| error.contains("307")));
    let requests = server.requests();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].path, "/v1/chat/completions");
}

#[tokio::test]
async fn retains_router_codec_with_the_caller_client() {
    let first = MockResponse::Sse(vec![
        chunk(json!({"reasoning_content": "checking fixture"})),
        chunk(json!({"content": "Working"})),
        chunk(json!({"tool_calls": [
            {"index": 0, "id": "call_a", "type": "function",
             "function": {"name": "read", "arguments": "{\"path\":"}},
            {"index": 1, "id": "call_b", "type": "function",
             "function": {"name": "list", "arguments": "{\"dir\":"}}
        ]})),
        chunk(json!({"tool_calls": [
            {"index": 1, "function": {"arguments": "\"fixture\"}"}},
            {"index": 0, "function": {"arguments": "\"note.txt\"}"}}
        ]})),
        finish("tool_calls"),
        frame(
            None,
            &json!({"choices": [], "usage": {
                "prompt_tokens": 100, "completion_tokens": 20,
                "prompt_tokens_details": {"cached_tokens": 40}, "completion_tokens_details": {"reasoning_tokens": 5}
            }}),
        ),
        done(),
    ]);
    let mut server = MockServer::sequence(vec![first, MockResponse::Sse(ok_frames())]).await;
    let mut model = test_model(API, "local", &format!("{}/v1", server.base_url));
    model.compat = Some(json!({
        "supportsUsageInStreaming": true,
        "maxTokensField": "max_tokens",
        "requiresReasoningContentOnAssistantMessages": true
    }));

    let mut context = user_context("synthetic input");
    let answer = OpenAICompletions.stream(&model, &context, router_options());
    let (_, message) =
        tokio::time::timeout(Duration::from_secs(5), collect(answer)).await.expect("first stream settled");
    assert_eq!(message.stop_reason, StopReason::ToolUse);
    assert_eq!(message.text(), "Working");
    let calls: Vec<_> = message.tool_calls().collect();
    assert_eq!(calls.len(), 2);
    assert_eq!((calls[0].id.as_str(), &calls[0].arguments["path"]), ("call_a", &json!("note.txt")));
    assert_eq!((calls[1].id.as_str(), &calls[1].arguments["dir"]), ("call_b", &json!("fixture")));
    assert_eq!((message.usage.input, message.usage.cache_read, message.usage.output), (60, 40, 20));
    assert_eq!(message.usage.reasoning, Some(5));
    let request = server.request().await;
    assert_eq!(request.headers["authorization"], "Bearer test-key");
    assert_eq!(request.body["max_tokens"], 4096);
    assert_eq!(request.body["stream_options"]["include_usage"], true);

    context.messages.push(Message::Assistant(message));
    context.messages.push(tool_result("call_a", "read", vec![ContentBlock::text("fixture contents")]));
    context.messages.push(tool_result("call_b", "list", vec![ContentBlock::text("note.txt")]));
    let answer = OpenAICompletions.stream(&model, &context, router_options());
    let (_, message) =
        tokio::time::timeout(Duration::from_secs(5), collect(answer)).await.expect("second stream settled");
    assert_eq!(message.stop_reason, StopReason::Stop);
    let request = server.request().await;
    assert_eq!(with_role(&request.body, "assistant")[0]["reasoning_content"], "checking fixture");
    assert_eq!(with_role(&request.body, "tool").len(), 2);
}

#[tokio::test]
async fn production_bounds_reject_oversized_frame_and_tool_burst() {
    let oversized = chunk(json!({"content": "x".repeat(ROUTER_FRAME_BYTES)}));
    let tools = (0..17)
        .map(|index| {
            json!({
                "index":index,"id":format!("call_{index}"),"type":"function",
                "function":{"name":"read","arguments":"{}"}
            })
        })
        .collect::<Vec<_>>();
    let burst = chunk(json!({"tool_calls":tools}));
    let limit = ROUTER_FRAME_BYTES.to_string();
    for (event, error) in [(oversized, limit.as_str()), (burst, "16 tool fragments")] {
        let server = MockServer::sequence(vec![MockResponse::Sse(vec![event, done()])]).await;
        let model = test_model(API, "local", &format!("{}/v1", server.base_url));
        let response = OpenAICompletions.stream(
            &model,
            &user_context("synthetic limits"),
            StreamOptions { bounded_router: true, ..router_options() },
        );
        let (events, final_message) =
            tokio::time::timeout(Duration::from_secs(3), collect(response)).await.expect("bounded codec finished");
        assert_eq!(final_message.stop_reason, StopReason::Error);
        assert!(final_message.error_message.as_deref().is_some_and(|detail| detail.contains(error)));
        assert!(
            !events.iter().any(|event| matches!(event, crate::stream::AssistantMessageEvent::ToolcallStart { .. }))
        );
    }
}

#[tokio::test]
async fn production_stream_never_emits_a_complete_bearer_echo() {
    let server = MockServer::sequence(vec![MockResponse::Sse(vec![
        chunk(json!({"content":"response test-"})),
        chunk(json!({"content":"key end"})),
        finish("stop"),
        done(),
    ])])
    .await;
    let model = test_model(API, "local", &format!("{}/v1", server.base_url));
    let response = OpenAICompletions.stream(
        &model,
        &user_context("synthetic echo"),
        StreamOptions { bounded_router: true, ..router_options() },
    );
    let (events, final_message) =
        tokio::time::timeout(Duration::from_secs(3), collect(response)).await.expect("echo rejected");
    assert_eq!(final_message.stop_reason, StopReason::Error);
    assert!(!serde_json::to_string(&events).unwrap().contains("test-key"));
    assert!(final_message.error_message.unwrap().contains("bearer credential"));
}
