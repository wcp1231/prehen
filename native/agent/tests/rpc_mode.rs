#![allow(clippy::similar_names)]
#![allow(clippy::unnecessary_literal_bound)]
#![allow(clippy::too_many_lines)]

mod common;

use common::logging::TestLogger;
use common::{MockHttpResponse, MockHttpServer, TestHarness};
use prehen_agent::embed::{PrehenAgentRuntime, PrehenAgentSessionConfig, PrehenAgentSessionHandle};
use prehen_agent::models::parse_gateway_model_entry;
use prehen_agent::providers::create_provider;
use prehen_agent::resources::ResourceLoader;
use prehen_agent::rpc::{RpcOptions, run};
use std::path::Path;
use std::sync::mpsc::{Receiver, TryRecvError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tempfile::tempdir;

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

fn start_mock_server(test_name: &str) -> MockHttpServer {
    let harness = TestHarness::new(test_name);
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
    server
}

async fn build_session_handle(root: &Path, base_url: &str) -> PrehenAgentSessionHandle {
    let runtime = PrehenAgentRuntime::new().expect("runtime");
    let config = PrehenAgentSessionConfig {
        model: "openai/gpt-5-mini".to_string(),
        session_dir: root.join("sessions"),
        session_id: "rpc-mode-session".to_string(),
        workspace: root.join("workspace"),
        system_prompt: "You are Prehen Agent.".to_string(),
        base_url: base_url.to_string(),
        api_key: "test-secret".to_string(),
        mcp_url: None,
        mcp_token: None,
    };
    std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
    std::fs::create_dir_all(&config.workspace).expect("workspace dir");
    runtime.open_session(config).await.expect("open session")
}

fn build_options(runtime_model: Option<prehen_agent::models::ModelEntry>) -> RpcOptions {
    RpcOptions {
        resources: ResourceLoader::empty(false),
        runtime_model,
    }
}

fn assert_json_eq(
    logger: &TestLogger,
    label: &str,
    actual: &serde_json::Value,
    expected: &serde_json::Value,
) {
    if actual != expected {
        logger.error_ctx("assert", label, |ctx| {
            ctx.push(("expected".into(), expected.to_string()));
            ctx.push(("actual".into(), actual.to_string()));
        });
    }
    assert_eq!(actual, expected, "{label}");
}

async fn recv_line(rx: &Arc<Mutex<Receiver<String>>>, label: &str) -> Result<String, String> {
    let start = Instant::now();
    loop {
        let recv_result = {
            let rx = rx.lock().expect("lock rpc output receiver");
            rx.try_recv()
        };

        match recv_result {
            Ok(line) => return Ok(line),
            Err(TryRecvError::Disconnected) => {
                return Err(format!("{label}: output channel disconnected"));
            }
            Err(TryRecvError::Empty) => {}
        }

        if start.elapsed() > Duration::from_secs(20) {
            return Err(format!("{label}: timed out waiting for output"));
        }

        asupersync::time::sleep(asupersync::time::wall_now(), Duration::from_millis(5)).await;
    }
}

#[test]
fn rpc_runtime_model_is_reported_in_state() {
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let runtime_model =
            parse_gateway_model_entry("openai/gpt-5.4", "https://gateway.example.test/v1")
                .expect("parse runtime gateway model");
        let provider = create_provider(&runtime_model).expect("create runtime provider");
        assert_eq!(provider.api(), runtime_model.model.api);
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options(Some(runtime_model.clone()));

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });
        let _ = recv_line(&out_rx, "session header")
            .await
            .expect("session header");
        let cx = asupersync::Cx::for_testing();

        in_tx
            .send(&cx, r#"{"id":"1","type":"get_state"}"#.to_string())
            .await
            .expect("send get_state");
        let get_state_line = recv_line(&out_rx, "get_state response")
            .await
            .expect("recv get_state response");
        let get_state_response: serde_json::Value =
            serde_json::from_str(get_state_line.trim()).expect("parse get_state response");
        assert_eq!(
            get_state_response["data"]["model"]["provider"],
            runtime_model.model.provider
        );
        assert_eq!(
            get_state_response["data"]["model"]["id"],
            runtime_model.model.id
        );
        assert_eq!(
            get_state_response["data"]["model"]["baseUrl"],
            runtime_model.model.base_url
        );

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");
    });
}

#[test]
fn rpc_rejects_removed_model_management_commands() {
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let runtime_model =
            parse_gateway_model_entry("openai/gpt-5.4", "https://gateway.example.test/v1")
                .expect("parse runtime gateway model");
        let provider = create_provider(&runtime_model).expect("create runtime provider");
        assert_eq!(provider.api(), runtime_model.model.api);
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options(Some(runtime_model.clone()));

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });
        let _ = recv_line(&out_rx, "session header")
            .await
            .expect("session header");
        let cx = asupersync::Cx::for_testing();

        in_tx
            .send(
                &cx,
                r#"{"id":"1","type":"set_model","provider":"openai","modelId":"gpt-5.4"}"#
                    .to_string(),
            )
            .await
            .expect("send set_model");
        let set_model_line = recv_line(&out_rx, "set_model response")
            .await
            .expect("recv set_model response");
        let set_model_response: serde_json::Value =
            serde_json::from_str(set_model_line.trim()).expect("parse set_model response");
        assert_eq!(set_model_response["success"], false);
        assert_eq!(set_model_response["command"], "set_model");
        assert_eq!(set_model_response["error"], "Unknown command: set_model");

        in_tx
            .send(&cx, r#"{"id":"2","type":"cycle_model"}"#.to_string())
            .await
            .expect("send cycle_model");
        let cycle_model_line = recv_line(&out_rx, "cycle_model response")
            .await
            .expect("recv cycle_model response");
        let cycle_model_response: serde_json::Value =
            serde_json::from_str(cycle_model_line.trim()).expect("parse cycle_model response");
        assert_eq!(cycle_model_response["success"], false);
        assert_eq!(cycle_model_response["command"], "cycle_model");
        assert_eq!(
            cycle_model_response["error"],
            "Unknown command: cycle_model"
        );

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");
    });
}

#[test]
fn rpc_gateway_provider_factory_accepts_both_gateway_protocols() {
    let runtime_model =
        parse_gateway_model_entry("openai/gpt-5.4", "https://gateway.example.test/v1")
            .expect("parse runtime gateway model");

    for api in ["openai-completions", "openai-responses"] {
        let mut entry = runtime_model.clone();
        entry.model.api = api.to_string();

        let provider = create_provider(&entry).expect("create gateway provider");
        assert_eq!(provider.api(), api);
        assert_eq!(provider.name(), entry.model.provider);
        assert_eq!(provider.model_id(), entry.model.id);
    }
}

#[test]
#[allow(clippy::too_many_lines)]
fn rpc_get_state_and_prompt() {
    let harness = TestHarness::new("rpc_get_state_and_prompt");
    let logger = harness.log();
    let server = start_mock_server("rpc_get_state_and_prompt");

    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let expected_workspace = temp.path().join("workspace").display().to_string();
        let session = build_session_handle(temp.path(), &format!("{}/v1", server.base_url())).await;
        let options = build_options(None);

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });
        let _ = recv_line(&out_rx, "session header")
            .await
            .expect("session header");

        // get_state
        let cx = asupersync::Cx::for_testing();
        in_tx
            .send(&cx, r#"{"id":"1","type":"get_state"}"#.to_string())
            .await
            .expect("send get_state");

        let line = recv_line(&out_rx, "get_state response")
            .await
            .expect("recv get_state response");
        let get_state_response: serde_json::Value = serde_json::from_str(line.trim()).unwrap();
        let expected_response = serde_json::Value::String("response".to_string());
        let expected_get_state = serde_json::Value::String("get_state".to_string());
        let expected_prompt = serde_json::Value::String("prompt".to_string());
        let expected_true = serde_json::Value::Bool(true);

        assert_json_eq(
            logger,
            "get_state.type",
            &get_state_response["type"],
            &expected_response,
        );
        assert_json_eq(
            logger,
            "get_state.command",
            &get_state_response["command"],
            &expected_get_state,
        );
        assert_json_eq(
            logger,
            "get_state.success",
            &get_state_response["success"],
            &expected_true,
        );
        let get_state_data = get_state_response["data"].as_object().unwrap();
        assert!(get_state_data.get("sessionId").is_some());
        assert!(get_state_data.get("model").is_some());
        assert_eq!(get_state_response["data"]["model"], "openai/gpt-5-mini");
        assert!(get_state_data.get("workspace").is_some());
        assert_eq!(get_state_response["data"]["workspace"], expected_workspace);
        assert!(get_state_data.get("pendingMessageCount").is_some());
        assert_eq!(get_state_response["data"]["pendingMessageCount"], 0);
        assert_eq!(get_state_response["data"]["running"], false);
        assert_eq!(get_state_response["data"]["lifecycle"], "idle");

        // prompt
        in_tx
            .send(
                &cx,
                r#"{"id":"2","type":"prompt","message":"hi"}"#.to_string(),
            )
            .await
            .expect("send prompt");

        let line = recv_line(&out_rx, "prompt response")
            .await
            .expect("recv prompt response");
        let prompt_resp: serde_json::Value = serde_json::from_str(line.trim()).unwrap();
        assert_json_eq(
            logger,
            "prompt.type",
            &prompt_resp["type"],
            &expected_response,
        );
        assert_json_eq(
            logger,
            "prompt.command",
            &prompt_resp["command"],
            &expected_prompt,
        );
        assert_json_eq(
            logger,
            "prompt.success",
            &prompt_resp["success"],
            &expected_true,
        );

        // Collect stable-slice events until agent_end.
        let mut saw_agent_end = false;
        let mut message_update_count = 0usize;
        let mut event_timeline = Vec::new();
        for _ in 0..100 {
            let line = recv_line(&out_rx, "event stream")
                .await
                .expect("recv event stream");
            let event: serde_json::Value = serde_json::from_str(line.trim()).unwrap();
            if let Some(event_type) = event["type"].as_str() {
                event_timeline.push(event_type.to_string());
            }
            if event["type"] == "message_update" {
                message_update_count += 1;
            }
            if event["type"] == "agent_end" {
                saw_agent_end = true;
                break;
            }
        }
        assert!(saw_agent_end, "did not receive agent_end event");
        assert!(
            message_update_count >= 1,
            "expected at least one assistant message_update"
        );
        logger.info_ctx("rpc", "Event timeline", |ctx| {
            ctx.push(("events".into(), event_timeline.join(", ")));
            ctx.push((
                "message_update_count".into(),
                message_update_count.to_string(),
            ));
        });

        drop(in_tx);

        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");
    });
}

#[test]
fn rpc_removed_get_session_stats_is_unknown_command() {
    let harness = TestHarness::new("rpc_removed_get_session_stats_is_unknown_command");
    let logger = harness.log();
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options(None);

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });
        let _ = recv_line(&out_rx, "session header")
            .await
            .expect("session header");

        let cx = asupersync::Cx::for_testing();
        in_tx
            .send(&cx, r#"{"id":"1","type":"get_session_stats"}"#.to_string())
            .await
            .expect("send removed get_session_stats");

        let line = recv_line(&out_rx, "removed get_session_stats response")
            .await
            .expect("recv removed get_session_stats response");
        let stats_resp: serde_json::Value = serde_json::from_str(line.trim()).unwrap();
        let expected_response = serde_json::Value::String("response".to_string());
        let expected_stats = serde_json::Value::String("get_session_stats".to_string());
        let expected_false = serde_json::Value::Bool(false);

        assert_json_eq(
            logger,
            "get_session_stats.type",
            &stats_resp["type"],
            &expected_response,
        );
        assert_json_eq(
            logger,
            "get_session_stats.command",
            &stats_resp["command"],
            &expected_stats,
        );
        assert_json_eq(
            logger,
            "get_session_stats.success",
            &stats_resp["success"],
            &expected_false,
        );
        assert_eq!(stats_resp["error"], "Unknown command: get_session_stats");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");
    });
}
