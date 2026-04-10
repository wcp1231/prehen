mod common;

use asupersync::runtime::RuntimeBuilder;
use common::{MockHttpResponse, MockHttpServer, TestHarness};
use filetime::{FileTime, set_file_mtime};
use prehen_agent::embed::{
    PrehenAgentDeliveryMode, PrehenAgentEvent, PrehenAgentMessageRequest, PrehenAgentRuntime,
    PrehenAgentSessionConfig,
};
use prehen_agent::model::{ContentBlock, ImageContent, Message, UserContent};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tempfile::tempdir;

fn runtime() -> asupersync::runtime::Runtime {
    RuntimeBuilder::current_thread()
        .build()
        .expect("build runtime")
}

fn valid_config(root: &std::path::Path) -> PrehenAgentSessionConfig {
    PrehenAgentSessionConfig {
        model: "openai/gpt-5-mini".to_string(),
        session_dir: root.join("sessions"),
        session_id: "session-abc".to_string(),
        workspace: root.join("workspace"),
        system_prompt: "You are Prehen Agent.".to_string(),
        base_url: "https://gateway.example/v1".to_string(),
        api_key: "secret".to_string(),
        mcp_url: None,
        mcp_token: None,
    }
}

fn responses_sse_body(delta: &str) -> String {
    [
        "event: response.output_text.delta".to_string(),
        format!(
            r#"data: {{"type":"response.output_text.delta","item_id":"msg_1","content_index":0,"delta":"{delta}"}}"#
        ),
        String::new(),
        "event: response.completed".to_string(),
        r#"data: {"type":"response.completed","response":{"incomplete_details":null,"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}"#.to_string(),
        String::new(),
    ]
    .join("\n")
}

fn responses_sse_body_with_invalid_function_call(delta: &str) -> String {
    [
        "event: response.output_text.delta".to_string(),
        format!(
            r#"data: {{"type":"response.output_text.delta","item_id":"msg_1","content_index":0,"delta":"{delta}"}}"#
        ),
        String::new(),
        "event: response.output_item.added".to_string(),
        r#"data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"","call_id":"","name":"","arguments":""}}"#.to_string(),
        String::new(),
        "event: response.output_item.done".to_string(),
        r#"data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"","call_id":"","name":"","arguments":""}}"#.to_string(),
        String::new(),
        "event: response.completed".to_string(),
        r#"data: {"type":"response.completed","response":{"incomplete_details":null,"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}"#.to_string(),
        String::new(),
    ]
    .join("\n")
}

async fn wait_for_assistant_message(
    handle: &prehen_agent::embed::PrehenAgentSessionHandle,
    server: &MockHttpServer,
) -> Vec<Message> {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let messages = handle.messages().await.expect("messages");
        if server.requests().len() >= 1
            && messages
                .iter()
                .any(|message| matches!(message, Message::Assistant(_)))
        {
            return messages;
        }

        assert!(
            Instant::now() < deadline,
            "timed out waiting for assistant message; requests={} messages={messages:?}",
            server.requests().len()
        );

        std::thread::sleep(Duration::from_millis(20));
    }
}

async fn wait_for_message_count(
    handle: &prehen_agent::embed::PrehenAgentSessionHandle,
    expected_count: usize,
) -> Vec<Message> {
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        let messages = handle.messages().await.expect("messages");
        if messages.len() >= expected_count {
            return messages;
        }

        assert!(
            Instant::now() < deadline,
            "timed out waiting for messages; expected_at_least={expected_count} actual={} messages={messages:?}",
            messages.len()
        );

        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn embedding_session_config_requires_model_session_workspace_and_prompt() {
    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");

        let mut config = valid_config(temp.path());
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");

        config.model.clear();
        let err = match api.open_session(config.clone()).await {
            Ok(_) => panic!("blank model should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("model"), "{err}");

        config = valid_config(temp.path());
        config.session_dir = std::path::PathBuf::new();
        let err = match api.open_session(config.clone()).await {
            Ok(_) => panic!("blank session dir should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("session_dir"), "{err}");

        config = valid_config(temp.path());
        config.workspace = std::path::PathBuf::new();
        let err = match api.open_session(config.clone()).await {
            Ok(_) => panic!("blank workspace should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("workspace"), "{err}");

        config = valid_config(temp.path());
        config.session_id.clear();
        let err = match api.open_session(config.clone()).await {
            Ok(_) => panic!("blank session id should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("session_id"), "{err}");

        config = valid_config(temp.path());
        config.system_prompt.clear();
        let err = match api.open_session(config).await {
            Ok(_) => panic!("blank prompt should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("system_prompt"), "{err}");

        config = valid_config(temp.path());
        config.base_url.clear();
        let err = match api.open_session(config.clone()).await {
            Ok(_) => panic!("blank base url should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("base_url"), "{err}");

        config = valid_config(temp.path());
        config.api_key.clear();
        let err = match api.open_session(config).await {
            Ok(_) => panic!("blank api key should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("api_key"), "{err}");
    });
}

#[test]
fn embedding_open_session_creates_or_resumes_linear_session() {
    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let config = valid_config(temp.path());
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");

        let session_path = config.session_dir.join("session-abc.jsonl");
        let handle = api
            .open_session(config.clone())
            .await
            .expect("create session");
        assert!(session_path.exists(), "session file should be created");

        let state = handle.state().await.expect("state");
        assert_eq!(state["sessionId"], "session-abc");
        assert_eq!(
            state["sessionPath"].as_str(),
            Some(session_path.to_str().expect("session path"))
        );

        let resumed = api
            .open_session(config)
            .await
            .expect("resume existing session");
        let resumed_state = resumed.state().await.expect("resumed state");
        assert_eq!(resumed_state["sessionId"], "session-abc");
        assert_eq!(
            resumed_state["sessionPath"].as_str(),
            Some(session_path.to_str().expect("session path"))
        );
        assert_eq!(resumed_state["model"], "openai/gpt-5-mini");
    });
}

#[test]
fn embedding_open_session_rejects_and_prunes_expired_existing_session() {
    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let config = valid_config(temp.path());
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");

        let session_path = config.session_dir.join("session-abc.jsonl");
        let _handle = api
            .open_session(config.clone())
            .await
            .expect("create session");
        assert!(session_path.exists(), "session file should be created");

        let old_mtime =
            FileTime::from_unix_time(chrono::Utc::now().timestamp() - (8 * 24 * 60 * 60), 0);
        set_file_mtime(&session_path, old_mtime).expect("set old mtime");

        let err = match api.open_session(config).await {
            Ok(_) => panic!("expired session should not resume"),
            Err(err) => err,
        };
        assert!(
            err.to_string().to_ascii_lowercase().contains("expired"),
            "unexpected error: {err}"
        );
        assert!(
            !session_path.exists(),
            "expired session file should be removed"
        );
    });
}

#[test]
fn embedding_delivery_modes_include_immediate_steer_and_follow_up() {
    let harness =
        TestHarness::new("embedding_delivery_modes_include_immediate_steer_and_follow_up");
    let server = MockHttpServer::start(harness.logger_arc());
    server.add_route(
        "POST",
        "/v1/responses",
        MockHttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
            body: responses_sse_body("pong").into_bytes(),
        },
    );

    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let mut config = valid_config(temp.path());
        config.base_url = format!("{}/v1", server.base_url());
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");

        let handle = api.open_session(config).await.expect("open session");
        let events = Arc::new(Mutex::new(Vec::new()));
        let event_log = events.clone();
        handle
            .set_event_sink(Arc::new(move |event| {
                event_log.lock().expect("event log").push(event);
            }))
            .expect("set sink");

        for mode in [
            PrehenAgentDeliveryMode::Immediate,
            PrehenAgentDeliveryMode::Steer,
            PrehenAgentDeliveryMode::FollowUp,
        ] {
            handle
                .send_message(
                    PrehenAgentMessageRequest {
                        message: "hello".to_string(),
                        images: vec![UserContent::Blocks(vec![ContentBlock::Image(
                            ImageContent {
                                data: "aGVsbG8=".to_string(),
                                mime_type: "image/png".to_string(),
                            },
                        )])],
                    },
                    mode,
                )
                .await
                .expect("send message");
        }

        let state = handle.state().await.expect("state");
        assert_eq!(
            state["mcpServers"].as_array().expect("mcp servers").len(),
            0
        );

        let messages = wait_for_message_count(&handle, 6).await;
        let user_messages = messages
            .iter()
            .filter_map(|message| match message {
                Message::User(user) => Some(user),
                _ => None,
            })
            .collect::<Vec<_>>();
        assert_eq!(user_messages.len(), 3);
        for user in user_messages {
            match &user.content {
                UserContent::Blocks(blocks) => {
                    assert!(
                        blocks
                            .iter()
                            .any(|block| matches!(block, ContentBlock::Image(_)))
                    );
                }
                other => panic!("expected blocks content, got {other:?}"),
            }
        }
        assert!(
            messages
                .iter()
                .any(|message| matches!(message, Message::Assistant(_))),
            "real provider runs should persist assistant output"
        );

        let events = events.lock().expect("events");
        assert!(matches!(
            events.first(),
            Some(PrehenAgentEvent::Session { .. })
        ));
        assert!(
            events
                .iter()
                .any(|event| matches!(event, PrehenAgentEvent::MessageUpdate { .. }))
        );
    });
}

#[test]
fn embedding_send_message_runs_real_provider_and_persists_assistant_output() {
    let harness = TestHarness::new("embedding_send_message_runs_real_provider");
    let server = MockHttpServer::start(harness.logger_arc());
    server.add_route(
        "POST",
        "/v1/responses",
        MockHttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
            body: responses_sse_body("pong").into_bytes(),
        },
    );

    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let mut config = valid_config(temp.path());
        config.base_url = format!("{}/v1", server.base_url());
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");

        let handle = api.open_session(config).await.expect("open session");
        let events = Arc::new(Mutex::new(Vec::new()));
        let event_log = Arc::clone(&events);
        handle
            .set_event_sink(Arc::new(move |event| {
                event_log.lock().expect("event log").push(event);
            }))
            .expect("set sink");

        handle
            .send_message(
                PrehenAgentMessageRequest {
                    message: "hello".to_string(),
                    images: Vec::new(),
                },
                PrehenAgentDeliveryMode::Immediate,
            )
            .await
            .expect("send message");

        let messages = wait_for_assistant_message(&handle, &server).await;
        assert!(
            messages.iter().any(|message| match message {
                Message::Assistant(assistant) => assistant
                    .content
                    .iter()
                    .any(|block| matches!(block, ContentBlock::Text(text) if text.text == "pong")),
                _ => false,
            }),
            "assistant output should be persisted in session"
        );

        let events = events.lock().expect("events");
        assert!(
            events.iter().any(|event| matches!(
                event,
                PrehenAgentEvent::MessageUpdate { delta } if delta == "pong"
            )),
            "assistant delta should come from provider output"
        );
    });
}

#[test]
fn embedding_send_message_does_not_persist_invalid_tool_call_placeholders() {
    let harness =
        TestHarness::new("embedding_send_message_does_not_persist_invalid_tool_call_placeholders");
    let server = MockHttpServer::start(harness.logger_arc());
    server.add_route(
        "POST",
        "/v1/responses",
        MockHttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
            body: responses_sse_body_with_invalid_function_call("pong").into_bytes(),
        },
    );

    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let mut config = valid_config(temp.path());
        config.base_url = format!("{}/v1", server.base_url());
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");

        let session_path = config
            .session_dir
            .join(format!("{}.jsonl", config.session_id));
        let handle = api.open_session(config).await.expect("open session");
        handle
            .send_message(
                PrehenAgentMessageRequest {
                    message: "hello".to_string(),
                    images: Vec::new(),
                },
                PrehenAgentDeliveryMode::Immediate,
            )
            .await
            .expect("send message");

        let messages = wait_for_assistant_message(&handle, &server).await;
        let assistant = messages
            .iter()
            .find_map(|message| match message {
                Message::Assistant(assistant) => Some(assistant),
                _ => None,
            })
            .expect("assistant message");

        assert!(
            assistant
                .content
                .iter()
                .any(|block| matches!(block, ContentBlock::Text(text) if text.text == "pong")),
            "assistant output should retain text content"
        );
        assert!(
            !assistant.content.iter().any(|block| {
                matches!(block, ContentBlock::ToolCall(tool_call)
                    if tool_call.id.is_empty() || tool_call.name.is_empty())
            }),
            "assistant message should not retain invalid tool call placeholders: {assistant:?}"
        );

        let persisted = std::fs::read_to_string(&session_path).expect("session file");
        assert!(
            !persisted.contains(r#""type":"toolCall","id":"","name":"""#),
            "persisted session should not contain invalid tool call placeholders: {persisted}"
        );
    });
}

#[test]
fn embedding_local_gateway_requests_preserve_provider_qualified_model_ref() {
    let harness =
        TestHarness::new("embedding_local_gateway_requests_preserve_provider_qualified_model_ref");
    let server = MockHttpServer::start(harness.logger_arc());
    server.add_route(
        "POST",
        "/llm/openai/v1/responses",
        MockHttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
            body: responses_sse_body("pong").into_bytes(),
        },
    );

    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let config = PrehenAgentSessionConfig {
            model: "yunwu/gpt-5.4-mini".to_string(),
            session_dir: temp.path().join("sessions"),
            session_id: "session-local-gateway".to_string(),
            workspace: temp.path().join("workspace"),
            system_prompt: "You are Prehen Agent.".to_string(),
            base_url: format!("{}/llm/openai/v1", server.base_url()),
            api_key: "secret".to_string(),
            mcp_url: None,
            mcp_token: None,
        };
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");

        let handle = api.open_session(config).await.expect("open session");
        handle
            .send_message(
                PrehenAgentMessageRequest {
                    message: "hello".to_string(),
                    images: vec![],
                },
                PrehenAgentDeliveryMode::Immediate,
            )
            .await
            .expect("send message");

        let _messages = wait_for_assistant_message(&handle, &server).await;
        let requests = server.requests();
        let request = requests.last().expect("request");
        let payload: serde_json::Value =
            serde_json::from_slice(&request.body).expect("request json");

        assert_eq!(payload["model"], "yunwu/gpt-5.4-mini");
    });
}

#[test]
fn embedding_open_session_persists_single_mcp_server_config() {
    let temp = tempdir().expect("tempdir");
    let runtime = runtime();

    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let mut config = valid_config(temp.path());
        std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
        std::fs::create_dir_all(&config.workspace).expect("workspace dir");
        config.mcp_url = Some("http://localhost:8123/sse".to_string());
        config.mcp_token = Some("secret".to_string());

        let handle = api.open_session(config).await.expect("open session");
        let state = handle.state().await.expect("state");
        let mcp_servers = state["mcpServers"].as_array().expect("mcp servers");
        assert_eq!(mcp_servers.len(), 1);
        assert_eq!(mcp_servers[0]["url"], "http://localhost:8123/sse");
        assert_eq!(mcp_servers[0]["token"], "secret");

        let reopened = api
            .open_session(valid_config_with_mcp(temp.path()))
            .await
            .expect("reopen session");
        let reopened_state = reopened.state().await.expect("reopened state");
        let reopened_mcp_servers = reopened_state["mcpServers"]
            .as_array()
            .expect("mcp servers");
        assert_eq!(reopened_mcp_servers.len(), 1);
        assert_eq!(reopened_mcp_servers[0]["url"], "http://localhost:8123/sse");
        assert_eq!(reopened_mcp_servers[0]["token"], "secret");
    });
}

fn valid_config_with_mcp(root: &std::path::Path) -> PrehenAgentSessionConfig {
    let mut config = valid_config(root);
    config.mcp_url = Some("http://localhost:8123/sse".to_string());
    config.mcp_token = Some("secret".to_string());
    config
}
