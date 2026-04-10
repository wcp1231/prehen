#![allow(clippy::similar_names)]
#![allow(clippy::too_many_lines)]

//! E2E RPC protocol tests — comprehensive command coverage.
//!
//! These tests drive the RPC server in-process via channels, exercising the full
//! JSON-line protocol for commands that are not yet covered by `rpc_mode.rs` or
//! `rpc_protocol.rs`.

mod common;

use common::{MockHttpResponse, MockHttpServer, TestHarness};
use prehen_agent::embed::{PrehenAgentRuntime, PrehenAgentSessionConfig, PrehenAgentSessionHandle};
use prehen_agent::resources::ResourceLoader;
use prehen_agent::rpc::{RpcOptions, run};
use serde_json::Value;
use std::path::Path;
use std::sync::mpsc::{Receiver, TryRecvError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tempfile::tempdir;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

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
    runtime.open_session(config).await.expect("open session")
}

fn build_options() -> RpcOptions {
    RpcOptions {
        resources: ResourceLoader::empty(false),
        runtime_model: None,
    }
}

fn rpc_output_channel() -> (std::sync::mpsc::SyncSender<String>, Receiver<String>) {
    std::sync::mpsc::sync_channel::<String>(1024)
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

fn parse_response(line: &str) -> Value {
    serde_json::from_str(line.trim()).expect("parse JSON response")
}

async fn recv_response(out_rx: &Arc<Mutex<Receiver<String>>>, label: &str) -> Value {
    let start = Instant::now();

    loop {
        let line = recv_line(out_rx, label)
            .await
            .unwrap_or_else(|err| panic!("{err}"));
        let value = parse_response(&line);

        match value.get("type").and_then(Value::as_str) {
            Some("response") => return value,
            Some("agent_end") => {
                let has_error = value
                    .get("error")
                    .is_some_and(|error| !error.is_null() && error != "");
                assert!(
                    !has_error,
                    "{label}: unexpected agent_end error while waiting for response: {value}"
                );
            }
            _ => {}
        }

        assert!(
            start.elapsed() <= Duration::from_secs(10),
            "{label}: timed out waiting for RPC response"
        );
    }
}

/// Send a command and get the response.
async fn send_recv(
    in_tx: &asupersync::channel::mpsc::Sender<String>,
    out_rx: &Arc<Mutex<Receiver<String>>>,
    cmd: &str,
    label: &str,
) -> Value {
    let cx = asupersync::Cx::for_testing();
    in_tx
        .send(&cx, cmd.to_string())
        .await
        .unwrap_or_else(|_| panic!("send {label}"));
    recv_response(out_rx, label).await
}

/// Assert that a response indicates success with the expected command.
fn assert_ok(resp: &Value, command: &str) {
    assert_eq!(resp["type"], "response", "response type for {command}");
    assert_eq!(resp["command"], command);
    assert_eq!(resp["success"], true, "success for {command}: {resp}");
}

/// Assert that a response indicates an error with the expected command.
fn assert_err(resp: &Value, command: &str) {
    assert_eq!(resp["type"], "response", "response type for {command}");
    assert_eq!(resp["command"], command);
    assert_eq!(
        resp["success"], false,
        "expected error for {command}: {resp}"
    );
}

// ---------------------------------------------------------------------------
// Tests: Removed commands
// ---------------------------------------------------------------------------

#[test]
fn rpc_removed_control_commands_are_unknown() {
    let _harness = TestHarness::new("rpc_removed_control_commands_are_unknown");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let removed_commands = [
            (
                "set_steering_mode",
                r#"{"id":"1","type":"set_steering_mode","mode":"all"}"#,
            ),
            (
                "set_auto_compaction",
                r#"{"id":"2","type":"set_auto_compaction","enabled":true}"#,
            ),
            (
                "set_auto_retry",
                r#"{"id":"3","type":"set_auto_retry","enabled":false}"#,
            ),
            ("abort_retry", r#"{"id":"4","type":"abort_retry"}"#),
            (
                "get_session_stats",
                r#"{"id":"5","type":"get_session_stats"}"#,
            ),
            (
                "set_follow_up_mode",
                r#"{"id":"6","type":"set_follow_up_mode","mode":"all"}"#,
            ),
        ];

        for (command, raw) in removed_commands {
            let resp = send_recv(&in_tx, &out_rx, raw, command).await;
            assert_err(&resp, command);
            assert_eq!(resp["error"], format!("Unknown command: {command}"));
        }

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// ---------------------------------------------------------------------------
// Tests: Model / Thinking Level commands
// ---------------------------------------------------------------------------

#[test]
fn rpc_rejects_removed_model_catalog_command() {
    let _harness = TestHarness::new("rpc_rejects_removed_model_catalog_command");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"1","type":"get_available_models"}"#,
            "get_available_models",
        )
        .await;
        assert_eq!(resp["success"], false);
        assert_eq!(resp["command"], "get_available_models");
        assert_eq!(resp["error"], "Unknown command: get_available_models");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

#[test]
fn rpc_rejects_removed_model_catalog_command_even_with_models() {
    let _harness = TestHarness::new("rpc_rejects_removed_model_catalog_command_even_with_models");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"1","type":"get_available_models"}"#,
            "get_available_models",
        )
        .await;
        assert_eq!(resp["success"], false);
        assert_eq!(resp["command"], "get_available_models");
        assert_eq!(resp["error"], "Unknown command: get_available_models");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

#[test]
fn rpc_rejects_removed_thinking_commands() {
    let _harness = TestHarness::new("rpc_rejects_removed_thinking_commands");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        for (cmd, name) in [
            (
                r#"{"id":"1","type":"set_thinking_level","level":"high"}"#,
                "set_thinking_level",
            ),
            (
                r#"{"id":"2","type":"cycle_thinking_level"}"#,
                "cycle_thinking_level",
            ),
        ] {
            let resp = send_recv(&in_tx, &out_rx, cmd, name).await;
            assert_err(&resp, name);
            assert_eq!(resp["error"], format!("Unknown command: {name}"));
        }

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// ---------------------------------------------------------------------------
// Tests: Session data commands
// ---------------------------------------------------------------------------

#[test]
fn rpc_get_messages_empty_session() {
    let _harness = TestHarness::new("rpc_get_messages_empty_session");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"1","type":"get_messages"}"#,
            "get_messages(empty)",
        )
        .await;
        assert_ok(&resp, "get_messages");
        let messages = resp["data"]["messages"].as_array().unwrap();
        assert!(messages.is_empty(), "expected empty messages");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

#[test]
fn rpc_get_messages_with_user_messages() {
    let _harness = TestHarness::new("rpc_get_messages_with_user_messages");
    let server = start_mock_server("rpc_get_messages_with_user_messages");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), &format!("{}/v1", server.base_url())).await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let prompt = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"0","type":"prompt","message":"hello"}"#,
            "prompt",
        )
        .await;
        assert_ok(&prompt, "prompt");
        let _ = recv_line(&out_rx, "message_update")
            .await
            .expect("message update");
        let _ = recv_line(&out_rx, "agent_end").await.expect("agent_end");

        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"1","type":"get_messages"}"#,
            "get_messages(with_users)",
        )
        .await;
        assert_ok(&resp, "get_messages");
        let messages = resp["data"]["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 2);
        assert_eq!(messages[0]["role"], "user");
        assert_eq!(messages[1]["role"], "assistant");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

#[test]
fn rpc_rejects_removed_command_catalog() {
    let _harness = TestHarness::new("rpc_rejects_removed_command_catalog");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"1","type":"get_commands"}"#,
            "get_commands",
        )
        .await;
        assert_eq!(resp["success"], false);
        assert_eq!(resp["command"], "get_commands");
        assert_eq!(resp["error"], "Unknown command: get_commands");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// ---------------------------------------------------------------------------
// Tests: Session management commands
// ---------------------------------------------------------------------------

#[test]
fn rpc_rejects_removed_session_metadata_commands() {
    let _harness = TestHarness::new("rpc_rejects_removed_session_metadata_commands");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        for (cmd, name) in [
            (
                r#"{"id":"1","type":"set_session_name","name":"Test Session"}"#,
                "set_session_name",
            ),
            (
                r#"{"id":"2","type":"get_last_assistant_text"}"#,
                "get_last_assistant_text",
            ),
        ] {
            let resp = send_recv(&in_tx, &out_rx, cmd, name).await;
            assert_err(&resp, name);
            assert_eq!(resp["error"], format!("Unknown command: {name}"));
        }

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

#[test]
fn rpc_rejects_removed_builtin_tool_commands() {
    let _harness = TestHarness::new("rpc_rejects_removed_builtin_tool_commands");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        for (raw, command) in [
            (r#"{"id":"1","type":"bash","command":"echo hello"}"#, "bash"),
            (r#"{"id":"2","type":"abort_bash"}"#, "abort_bash"),
        ] {
            let resp = send_recv(&in_tx, &out_rx, raw, command).await;
            assert_eq!(resp["success"], false);
            assert_eq!(resp["command"], command);
            assert_eq!(resp["error"], format!("Unknown command: {command}"));
        }

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// ---------------------------------------------------------------------------
// Tests: Request ID handling
// ---------------------------------------------------------------------------

#[test]
fn rpc_request_id_preserved() {
    let _harness = TestHarness::new("rpc_request_id_preserved");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        // With string ID
        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"custom-id-123","type":"get_state"}"#,
            "get_state(with id)",
        )
        .await;
        assert_ok(&resp, "get_state");
        assert_eq!(resp["id"], "custom-id-123");

        // With numeric ID (RPC server uses as_str(), so numeric IDs are treated as absent)
        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":42,"type":"get_state"}"#,
            "get_state(numeric id)",
        )
        .await;
        assert_ok(&resp, "get_state");
        assert!(
            resp.get("id").is_none() || resp["id"].is_null(),
            "numeric IDs should be treated as absent (parsed via as_str)"
        );

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

#[test]
fn rpc_request_without_id() {
    let _harness = TestHarness::new("rpc_request_without_id");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        // Request without id field
        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"type":"get_state"}"#,
            "get_state(no id)",
        )
        .await;
        assert_ok(&resp, "get_state");
        // id should be null or absent
        assert!(
            resp.get("id").is_none() || resp["id"].is_null(),
            "expected no id or null id"
        );

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// ---------------------------------------------------------------------------
// Tests: Multiple rapid commands
// ---------------------------------------------------------------------------

#[test]
fn rpc_rapid_sequence_of_sync_commands() {
    let _harness = TestHarness::new("rpc_rapid_sequence_of_sync_commands");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(32);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let cx = asupersync::Cx::for_testing();
        let _ = recv_line(&out_rx, "session header")
            .await
            .expect("session header");

        // Fire 8 commands rapidly.
        let commands = [
            (r#"{"id":"1","type":"get_state"}"#, "get_state"),
            (r#"{"id":"2","type":"get_messages"}"#, "get_messages"),
            (r#"{"id":"3","type":"get_messages"}"#, "get_messages"),
            (r#"{"id":"4","type":"get_state"}"#, "get_state"),
            (r#"{"id":"5","type":"get_state"}"#, "get_state"),
            (
                r#"{"id":"6","type":"set_session_name","name":"rapid"}"#,
                "set_session_name",
            ),
            (
                r#"{"id":"7","type":"set_auto_compaction","enabled":true}"#,
                "set_auto_compaction",
            ),
            (
                r#"{"id":"8","type":"get_session_stats"}"#,
                "get_session_stats",
            ),
        ];

        for (cmd, _label) in &commands {
            in_tx
                .send(&cx, cmd.to_string())
                .await
                .expect("send rapid command");
        }

        // Collect all 8 responses.
        let mut responses = Vec::new();
        for (_, label) in &commands {
            let line = recv_line(&out_rx, label)
                .await
                .unwrap_or_else(|err| panic!("{err}"));
            responses.push(parse_response(&line));
        }

        // Verify each response matches its command.
        for (i, (_, expected_cmd)) in commands.iter().enumerate() {
            if *expected_cmd == "set_session_name"
                || *expected_cmd == "set_auto_compaction"
                || *expected_cmd == "get_session_stats"
            {
                assert_err(&responses[i], expected_cmd);
                assert_eq!(
                    responses[i]["error"],
                    format!("Unknown command: {expected_cmd}")
                );
            } else {
                assert_ok(&responses[i], expected_cmd);
            }
            assert_eq!(
                responses[i]["id"],
                serde_json::Value::String((i + 1).to_string())
            );
        }

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// ---------------------------------------------------------------------------
// Tests: State reflection after mutations
// ---------------------------------------------------------------------------

#[test]
fn rpc_get_state_reflects_linear_session_summary() {
    let _harness = TestHarness::new("rpc_get_state_reflects_linear_session_summary");
    let server = start_mock_server("rpc_get_state_reflects_linear_session_summary");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), &format!("{}/v1", server.base_url())).await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let prompt = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"0","type":"prompt","message":"hello"}"#,
            "prompt",
        )
        .await;
        assert_ok(&prompt, "prompt");
        let _ = recv_line(&out_rx, "message_update")
            .await
            .expect("message update");
        let _ = recv_line(&out_rx, "agent_end").await.expect("agent_end");

        let resp = loop {
            let resp = send_recv(
                &in_tx,
                &out_rx,
                r#"{"id":"1","type":"get_state"}"#,
                "get_state",
            )
            .await;
            assert_ok(&resp, "get_state");
            if resp["data"]["running"] == false && resp["data"]["lifecycle"] == "idle" {
                break resp;
            }
            asupersync::time::sleep(asupersync::time::wall_now(), Duration::from_millis(10)).await;
        };
        assert_eq!(resp["data"]["messageCount"], 2);
        assert_eq!(resp["data"]["pendingMessageCount"], 0);

        // get_messages should return the 2 messages
        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"2","type":"get_messages"}"#,
            "get_messages",
        )
        .await;
        assert_ok(&resp, "get_messages");
        let msgs = resp["data"]["messages"].as_array().unwrap();
        assert_eq!(msgs.len(), 2);
        assert_eq!(msgs[0]["role"], "user");
        assert_eq!(msgs[1]["role"], "assistant");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// ---------------------------------------------------------------------------
// Tests: Error path coverage
// ---------------------------------------------------------------------------

#[test]
fn rpc_prompt_missing_message() {
    let _harness = TestHarness::new("rpc_prompt_missing_message");
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let temp = tempdir().expect("tempdir");
        let session = build_session_handle(temp.path(), "http://127.0.0.1:1/v1").await;
        let options = build_options();
        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(session, options, in_rx, out_tx).await });

        let resp = send_recv(
            &in_tx,
            &out_rx,
            r#"{"id":"1","type":"prompt"}"#,
            "prompt(missing message)",
        )
        .await;
        assert_err(&resp, "prompt");
        assert_eq!(resp["error"], "Missing message");

        drop(in_tx);
        let result = server.await;
        assert!(result.is_ok(), "rpc server error: {result:?}");
    });
}

// Legacy session-switch RPC coverage was kept here behind `#[cfg(any())]`.
// The headless MVP no longer exposes that surface, so the dead block was removed
// instead of continuing to carry disabled test code and imports.
