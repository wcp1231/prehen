#![allow(clippy::similar_names)]
#![allow(clippy::too_many_lines)]

mod common;

use common::TestHarness;
use common::{MockHttpResponse, MockHttpServer};
use prehen_agent::embed::{PrehenAgentRuntime, PrehenAgentSessionConfig, PrehenAgentSessionHandle};
use prehen_agent::resources::ResourceLoader;
use prehen_agent::rpc::{RpcOptions, run};
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};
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
    let api = PrehenAgentRuntime::new().expect("runtime");
    let config = PrehenAgentSessionConfig {
        model: "openai/gpt-5-mini".to_string(),
        session_dir: root.join("sessions"),
        session_id: "rpc-session".to_string(),
        workspace: root.join("workspace"),
        system_prompt: "You are Prehen Agent.".to_string(),
        base_url: base_url.to_string(),
        api_key: "test-secret".to_string(),
        mcp_url: None,
        mcp_token: None,
    };
    std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
    std::fs::create_dir_all(&config.workspace).expect("workspace dir");
    api.open_session(config).await.expect("open session")
}

fn build_options() -> RpcOptions {
    RpcOptions {
        resources: ResourceLoader::empty(false),
        runtime_model: None,
    }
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

        if start.elapsed() > Duration::from_secs(10) {
            return Err(format!("{label}: timed out waiting for output"));
        }

        asupersync::time::sleep(asupersync::time::wall_now(), Duration::from_millis(5)).await;
    }
}

async fn recv_session_header(rx: &Arc<Mutex<Receiver<String>>>, label: &str) -> Value {
    let line = recv_line(rx, label)
        .await
        .unwrap_or_else(|err| panic!("{label}: {err}"));
    let value: Value =
        serde_json::from_str(line.trim()).unwrap_or_else(|err| panic!("{label}: {err}"));
    assert_eq!(value["type"], "session");
    assert_eq!(value["version"], 3);
    assert!(value["id"].as_str().is_some_and(|id| !id.is_empty()));
    assert!(value["cwd"].as_str().is_some_and(|cwd| !cwd.is_empty()));
    value
}

fn rpc_output_channel() -> (std::sync::mpsc::SyncSender<String>, Receiver<String>) {
    std::sync::mpsc::sync_channel::<String>(1024)
}

fn prehen_agent_json_v1_fixture_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/prehen_agent_json_v1")
}

fn assistant_text_from_agent_end(value: &Value) -> Option<String> {
    value
        .get("messages")?
        .as_array()?
        .iter()
        .find_map(|message| {
            if message.get("role").and_then(Value::as_str) != Some("assistant") {
                return None;
            }
            let text = message
                .get("content")
                .and_then(Value::as_array)?
                .iter()
                .filter_map(|block| {
                    (block.get("type").and_then(Value::as_str) == Some("text"))
                        .then(|| block.get("text").and_then(Value::as_str))
                        .flatten()
                })
                .collect::<String>();
            Some(text)
        })
}

fn validate_prehen_agent_json_v1_fixture(path: &Path) -> Result<(), String> {
    let content = fs::read_to_string(path).map_err(|err| format!("read fixture: {err}"))?;
    let mut saw_session = false;
    let mut saw_terminal = false;

    for (idx, line) in content.lines().enumerate() {
        let value: Value = serde_json::from_str(line)
            .map_err(|err| format!("line {} is not valid JSON: {err}", idx + 1))?;
        let event_type = value
            .get("type")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("line {} missing type", idx + 1))?;

        if idx == 0 {
            if event_type != "session" {
                return Err(format!("line 1 must be session, got {event_type}"));
            }
            saw_session = true;
            continue;
        }

        if saw_terminal {
            return Err(format!(
                "line {} contains post-terminal event {}",
                idx + 1,
                event_type
            ));
        }

        match event_type {
            "agent_start"
            | "message_start"
            | "turn_start"
            | "turn_end"
            | "queue_update"
            | "compaction_start"
            | "compaction_end"
            | "auto_retry_start"
            | "auto_retry_end"
            | "tool_execution_started"
            | "tool_execution_completed"
            | "message_end" => {}
            "message_update" => {
                let assistant_event_type = value
                    .get("assistantMessageEvent")
                    .and_then(|event| event.get("type"))
                    .and_then(Value::as_str)
                    .ok_or_else(|| {
                        format!("line {} missing assistantMessageEvent.type", idx + 1)
                    })?;
                if assistant_event_type != "text_delta" {
                    return Err(format!(
                        "line {} unsupported assistantMessageEvent.type {assistant_event_type}",
                        idx + 1
                    ));
                }
            }
            "agent_end" => {
                let text = assistant_text_from_agent_end(&value).ok_or_else(|| {
                    format!("line {} agent_end missing assistant text payload", idx + 1)
                })?;
                if text.is_empty() {
                    return Err(format!(
                        "line {} agent_end assistant text is empty",
                        idx + 1
                    ));
                }
                saw_terminal = true;
            }
            other => {
                return Err(format!("line {} unknown event type {other}", idx + 1));
            }
        }
    }

    if !saw_session {
        return Err("missing session header".to_string());
    }
    if !saw_terminal {
        return Err("missing terminal agent_end".to_string());
    }

    Ok(())
}

#[test]
fn rpc_rejects_invalid_json_and_missing_type() {
    let _harness = TestHarness::new("rpc_rejects_invalid_json_and_missing_type");
    let temp = tempdir().expect("tempdir");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let cx = asupersync::Cx::for_testing();
        recv_session_header(&out_rx, "session header").await;

        in_tx
            .send(&cx, "{".to_string())
            .await
            .expect("send invalid json");
        let invalid_line = recv_line(&out_rx, "invalid json response")
            .await
            .expect("recv invalid json response");

        in_tx
            .send(&cx, r#"{"id":"1"}"#.to_string())
            .await
            .expect("send missing type");
        let missing_type_line = recv_line(&out_rx, "missing type response")
            .await
            .expect("recv missing type response");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");

        let resp: Value = serde_json::from_str(invalid_line.trim()).unwrap();
        assert_eq!(resp["type"], "response");
        assert_eq!(resp["command"], "parse");
        assert_eq!(resp["success"], false);
        assert!(resp.get("id").is_none());
        assert!(
            resp["error"]
                .as_str()
                .is_some_and(|s| s.contains("Failed to parse command")),
            "unexpected parse error: {resp}"
        );

        let resp: Value = serde_json::from_str(missing_type_line.trim()).unwrap();
        assert_eq!(resp["type"], "response");
        assert_eq!(resp["command"], "parse");
        assert_eq!(resp["success"], false);
        assert!(resp.get("id").is_none());
        assert_eq!(resp["error"], "Missing command type");
    });
}

#[test]
fn prehen_agent_json_v1_fixtures_validate_contract_rules() {
    let root = prehen_agent_json_v1_fixture_root();
    for fixture in [
        "happy_path.jsonl",
        "message_lifecycle.jsonl",
        "queue_update_and_compaction.jsonl",
    ] {
        let path = root.join(fixture);
        validate_prehen_agent_json_v1_fixture(&path)
            .unwrap_or_else(|err| panic!("fixture {} should be valid: {err}", path.display()));
    }
}

#[test]
fn prehen_agent_json_v1_invalid_fixtures_are_rejected() {
    let root = prehen_agent_json_v1_fixture_root();

    let unknown_event = root.join("invalid_unknown_event.jsonl");
    let err = validate_prehen_agent_json_v1_fixture(&unknown_event)
        .expect_err("unknown event fixture should fail");
    assert!(err.contains("unknown event type"));

    let missing_assistant = root.join("invalid_agent_end_missing_assistant.jsonl");
    let err = validate_prehen_agent_json_v1_fixture(&missing_assistant)
        .expect_err("missing assistant agent_end fixture should fail");
    assert!(
        err.contains("agent_end missing assistant text payload")
            || err.contains("agent_end assistant text is empty")
    );

    let post_terminal_noise = root.join("post_agent_end_noise.jsonl");
    let err = validate_prehen_agent_json_v1_fixture(&post_terminal_noise)
        .expect_err("post terminal noise fixture should fail");
    assert!(err.contains("post-terminal event"));
}

#[test]
fn rpc_errors_on_unknown_command_and_missing_params() {
    let _harness = TestHarness::new("rpc_errors_on_unknown_command_and_missing_params");
    let temp = tempdir().expect("tempdir");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let cx = asupersync::Cx::for_testing();
        recv_session_header(&out_rx, "session header").await;

        in_tx
            .send(&cx, r#"{"id":"1","type":"nope"}"#.to_string())
            .await
            .expect("send unknown command");
        let unknown_line = recv_line(&out_rx, "unknown command response")
            .await
            .expect("recv unknown command response");

        in_tx
            .send(&cx, r#"{"id":"2","type":"prompt"}"#.to_string())
            .await
            .expect("send prompt missing message");
        let prompt_missing_line = recv_line(&out_rx, "prompt missing message response")
            .await
            .expect("recv prompt missing message response");

        in_tx
            .send(
                &cx,
                r#"{"id":"3","type":"set_model","modelId":"x"}"#.to_string(),
            )
            .await
            .expect("send removed set_model command");
        let set_model_missing_line = recv_line(&out_rx, "set_model unknown command response")
            .await
            .expect("recv set_model unknown command response");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");

        let resp: Value = serde_json::from_str(unknown_line.trim()).unwrap();
        assert_eq!(resp["type"], "response");
        assert_eq!(resp["command"], "nope");
        assert_eq!(resp["success"], false);
        assert_eq!(resp["id"], "1");
        assert_eq!(resp["error"], "Unknown command: nope");

        let resp: Value = serde_json::from_str(prompt_missing_line.trim()).unwrap();
        assert_eq!(resp["type"], "response");
        assert_eq!(resp["command"], "prompt");
        assert_eq!(resp["success"], false);
        assert_eq!(resp["id"], "2");
        assert_eq!(resp["error"], "Missing message");

        let resp: Value = serde_json::from_str(set_model_missing_line.trim()).unwrap();
        assert_eq!(resp["type"], "response");
        assert_eq!(resp["command"], "set_model");
        assert_eq!(resp["success"], false);
        assert_eq!(resp["id"], "3");
        assert_eq!(resp["error"], "Unknown command: set_model");
    });
}

#[test]
fn rpc_rejects_headless_only_and_unknown_legacy_commands() {
    let _harness = TestHarness::new("rpc_rejects_headless_only_and_unknown_legacy_commands");
    let temp = tempdir().expect("tempdir");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let cx = asupersync::Cx::for_testing();
        recv_session_header(&out_rx, "session header").await;
        let legacy_cases = [
            (r#"{"id":"1","type":"switch_session"}"#, "switch_session"),
            (r#"{"id":"2","type":"new_session"}"#, "new_session"),
            (r#"{"id":"3","type":"fork"}"#, "fork"),
            (
                r#"{"id":"4","type":"get_fork_messages"}"#,
                "get_fork_messages",
            ),
        ];

        for (payload, command) in legacy_cases {
            in_tx
                .send(&cx, payload.to_string())
                .await
                .expect("send headless-only command");
            let line = recv_line(&out_rx, command)
                .await
                .expect("recv headless-only response");
            let resp: Value = serde_json::from_str(line.trim()).unwrap();
            assert_eq!(resp["type"], "response");
            assert_eq!(resp["command"], command);
            assert_eq!(resp["success"], false);
            assert!(
                resp["error"]
                    .as_str()
                    .is_some_and(|s| s.contains("Unknown command")),
                "unexpected error for {command}: {resp}"
            );
        }

        let removed_cases = [(
            r#"{"id":"6","type":"set_follow_up_mode","mode":"all"}"#,
            "set_follow_up_mode",
        )];

        for (payload, command) in removed_cases {
            in_tx
                .send(&cx, payload.to_string())
                .await
                .expect("send headless-only command");
            let line = recv_line(&out_rx, command)
                .await
                .expect("recv headless-only response");
            let resp: Value = serde_json::from_str(line.trim()).unwrap();
            assert_eq!(resp["type"], "response");
            assert_eq!(resp["command"], command);
            assert_eq!(resp["success"], false);
            assert!(
                resp["error"]
                    .as_str()
                    .is_some_and(|s| s.contains("Unknown command")),
                "unexpected error for {command}: {resp}"
            );
        }

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");
    });
}

#[test]
fn rpc_get_messages_returns_linear_messages_after_prompt() {
    let harness = TestHarness::new("rpc_get_messages_returns_linear_messages_after_prompt");
    let server = start_mock_server("rpc_get_messages_returns_linear_messages_after_prompt");
    let temp = tempdir().expect("tempdir");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let session = build_session_handle(temp.path(), &format!("{}/v1", server.base_url())).await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let cx = asupersync::Cx::for_testing();
        recv_session_header(&out_rx, "session header").await;
        in_tx
            .send(
                &cx,
                r#"{"id":"0","type":"prompt","message":"hi"}"#.to_string(),
            )
            .await
            .expect("send prompt");
        let _ = recv_line(&out_rx, "prompt response")
            .await
            .expect("prompt response");
        let _ = recv_line(&out_rx, "message update")
            .await
            .expect("message update");
        let _ = recv_line(&out_rx, "agent end").await.expect("agent end");

        in_tx
            .send(&cx, r#"{"id":"1","type":"get_messages"}"#.to_string())
            .await
            .expect("send get_messages");
        let get_messages_line = recv_line(&out_rx, "get_messages response")
            .await
            .expect("recv get_messages response");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");

        let resp: Value = serde_json::from_str(get_messages_line.trim()).unwrap();
        harness
            .log()
            .info("rpc", format!("get_messages response: {resp}"));
        assert_eq!(resp["type"], "response");
        assert_eq!(resp["command"], "get_messages");
        assert_eq!(resp["success"], true);

        let messages = resp["data"]["messages"].as_array().expect("messages array");
        assert_eq!(messages.len(), 2, "unexpected message count: {messages:?}");
        assert_eq!(messages[0]["role"], "user");
        assert_eq!(messages[1]["role"], "assistant");
        let text = messages[1]["content"]
            .as_array()
            .and_then(|blocks| blocks.first())
            .and_then(|block| block.get("text"))
            .and_then(Value::as_str)
            .expect("assistant text");
        assert_eq!(text, "pong");
    });
}

#[test]
fn rpc_maps_prompt_steer_and_follow_up_commands_to_embed_delivery_modes() {
    let _harness =
        TestHarness::new("rpc_maps_prompt_steer_and_follow_up_commands_to_embed_delivery_modes");
    let temp = tempdir().expect("tempdir");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let server = start_mock_server("rpc_maps_prompt_steer_and_follow_up_commands_to_embed_delivery_modes");
        let session = build_session_handle(temp.path(), &format!("{}/v1", server.base_url())).await;
        let options = build_options();

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });
        let cx = asupersync::Cx::for_testing();

        recv_session_header(&out_rx, "session header").await;

        for payload in [
            r#"{"id":"1","type":"prompt","message":"hello"}"#,
            r#"{"id":"2","type":"prompt","message":"steer me","streamingBehavior":"steer"}"#,
            r#"{"id":"3","type":"prompt","message":"follow me","streamingBehavior":"followUp"}"#,
            r#"{"id":"4","type":"steer","message":"steer command"}"#,
            r#"{"id":"5","type":"follow_up","message":"follow command"}"#,
        ] {
            in_tx.send(&cx, payload.to_string()).await.expect("send command");
            let mut kinds = Vec::new();
            for label in ["line1", "line2", "line3"] {
                let line = recv_line(&out_rx, label).await.expect("recv line");
                let value: Value = serde_json::from_str(line.trim()).expect("parse line");
                kinds.push(
                    value["type"]
                        .as_str()
                        .unwrap_or_else(|| panic!("missing type in {value}"))
                        .to_string(),
                );
            }
            assert!(kinds.iter().any(|kind| kind == "response"), "{kinds:?}");
            assert!(kinds.iter().any(|kind| kind == "message_update"), "{kinds:?}");
            assert!(kinds.iter().any(|kind| kind == "agent_end"), "{kinds:?}");
        }

        let state_cases = [
            (None, "follow_up"),
            (Some(r#"{"id":"11","type":"prompt","message":"hello again"}"#), "immediate"),
            (
                Some(r#"{"id":"12","type":"prompt","message":"follow again","streamingBehavior":"followUp"}"#),
                "follow_up",
            ),
        ];

        for (command, expected_mode) in state_cases {
            if let Some(command) = command {
                in_tx.send(&cx, command.to_string()).await.expect("send prompt");
                for label in ["line1", "line2", "line3"] {
                    let _ = recv_line(&out_rx, label).await.expect("recv line");
                }
            }

            in_tx
                .send(&cx, r#"{"id":"20","type":"get_state"}"#.to_string())
                .await
                .expect("send get_state");
            let state_line = recv_line(&out_rx, "get_state response")
                .await
                .expect("recv get_state response");
            let state: Value = serde_json::from_str(state_line.trim()).expect("parse state");
            assert_eq!(state["success"], true);
            assert_eq!(state["data"]["lastDeliveryMode"], expected_mode);
        }

        in_tx
            .send(&cx, r#"{"id":"30","type":"prompt","message":"bad","streamingBehavior":"bogus"}"#.to_string())
            .await
            .expect("send invalid prompt");
        let invalid_line = recv_line(&out_rx, "invalid prompt response")
            .await
            .expect("recv invalid prompt response");
        let invalid: Value = serde_json::from_str(invalid_line.trim()).expect("parse invalid");
        assert_eq!(invalid["success"], false);
        assert_eq!(invalid["command"], "prompt");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server returned error: {result:?}");
    });
}
