#![allow(clippy::similar_names)]
#![allow(clippy::too_many_lines)]

mod common;

use common::TestHarness;
use prehen_agent::agent::{Agent, AgentConfig, AgentSession};
use prehen_agent::config::Config;
use prehen_agent::embed::{PrehenAgentRuntime, PrehenAgentSessionConfig, PrehenAgentSessionHandle};
use prehen_agent::http::client::Client;
use prehen_agent::model::{
    AssistantMessage, ContentBlock, StopReason, TextContent, ToolCall, Usage, UserContent,
};
use prehen_agent::provider::Provider;
use prehen_agent::providers::openai::OpenAIProvider;
use prehen_agent::resources::ResourceLoader;
use prehen_agent::rpc::{RpcOptions, run};
use prehen_agent::session::{Session, SessionMessage};
use prehen_agent::tools::ToolRegistry;
use prehen_agent::vcr::{VcrMode, VcrRecorder};
use serde_json::Value;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, TryRecvError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tempfile::tempdir;

fn cassette_root() -> PathBuf {
    env::var("VCR_CASSETTE_DIR").map_or_else(
        |_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/vcr"),
        PathBuf::from,
    )
}

fn build_agent_session(session: Session, cassette_dir: &Path) -> AgentSession {
    let model = "gpt-5.4".to_string();
    let recorder = VcrRecorder::new_with("rpc_protocol", VcrMode::Playback, cassette_dir);
    let client = Client::new().with_vcr(recorder);
    let provider: Arc<dyn Provider> = Arc::new(OpenAIProvider::new(model).with_client(client));
    let tools = ToolRegistry::empty();
    let config = AgentConfig::default();
    let agent = Agent::new(provider, tools, config);
    let session = Arc::new(asupersync::sync::Mutex::new(session));
    AgentSession::new(
        agent,
        session,
        false,
        prehen_agent::compaction::ResolvedCompactionSettings::default(),
    )
}

async fn build_session_handle(root: &Path) -> PrehenAgentSessionHandle {
    let api = PrehenAgentRuntime::new().expect("runtime");
    let config = PrehenAgentSessionConfig {
        model: "openai/gpt-5-mini".to_string(),
        session_dir: root.join("sessions"),
        session_id: "rpc-session".to_string(),
        workspace: root.join("workspace"),
        system_prompt: "You are Prehen Agent.".to_string(),
        base_url: "https://gateway.example.test/v1".to_string(),
        api_key: "test-secret".to_string(),
        mcp_url: None,
        mcp_token: None,
    };
    std::fs::create_dir_all(&config.session_dir).expect("sessions dir");
    std::fs::create_dir_all(&config.workspace).expect("workspace dir");
    api.open_session(config).await.expect("open session")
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
    let cassette_dir = cassette_root();
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let agent_session = build_agent_session(Session::in_memory(), &cassette_dir);

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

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
    assert!(err.contains("unknown event type") || err.contains("post-terminal"));

    let missing_assistant = root.join("invalid_agent_end_missing_assistant.jsonl");
    let err = validate_prehen_agent_json_v1_fixture(&missing_assistant)
        .expect_err("missing assistant agent_end fixture should fail");
    assert!(err.contains("agent_end missing assistant text payload"));

    let post_terminal_noise = root.join("post_agent_end_noise.jsonl");
    let err = validate_prehen_agent_json_v1_fixture(&post_terminal_noise)
        .expect_err("post terminal noise fixture should fail");
    assert!(err.contains("post-terminal event"));
}

#[test]
fn rpc_errors_on_unknown_command_and_missing_params() {
    let _harness = TestHarness::new("rpc_errors_on_unknown_command_and_missing_params");
    let cassette_dir = cassette_root();
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let agent_session = build_agent_session(Session::in_memory(), &cassette_dir);

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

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
    let cassette_dir = cassette_root();
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let agent_session = build_agent_session(Session::in_memory(), &cassette_dir);

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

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
fn rpc_get_messages_preserves_tool_call_identity_and_args() {
    let harness = TestHarness::new("rpc_get_messages_preserves_tool_call_identity_and_args");
    let cassette_dir = cassette_root();
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let now = 1_700_000_000_000i64;
        let mut session = Session::in_memory();
        session.append_message(SessionMessage::User {
            content: UserContent::Text("hi".to_string()),
            timestamp: Some(now),
        });
        session.append_message(SessionMessage::Assistant {
            message: AssistantMessage {
                content: vec![ContentBlock::ToolCall(ToolCall {
                    id: "tc1".to_string(),
                    name: "read".to_string(),
                    arguments: serde_json::json!({ "path": "test.txt" }),
                    thought_signature: None,
                })],
                api: "test".to_string(),
                provider: "test".to_string(),
                model: "test-model".to_string(),
                usage: Usage {
                    input: 2,
                    output: 3,
                    total_tokens: 5,
                    ..Usage::default()
                },
                stop_reason: StopReason::ToolUse,
                error_message: None,
                timestamp: now,
            },
        });
        session.append_message(SessionMessage::ToolResult {
            tool_call_id: "tc1".to_string(),
            tool_name: "read".to_string(),
            content: vec![ContentBlock::Text(TextContent::new("ok"))],
            details: None,
            is_error: false,
            timestamp: Some(now),
        });

        let agent_session = build_agent_session(session, &cassette_dir);

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = rpc_output_channel();
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

        let cx = asupersync::Cx::for_testing();
        recv_session_header(&out_rx, "session header").await;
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
        assert_eq!(messages.len(), 3, "unexpected message count: {messages:?}");

        let assistant = messages
            .iter()
            .find(|msg| msg.get("role").and_then(Value::as_str) == Some("assistant"))
            .expect("assistant message");
        let tool_call = assistant["content"]
            .as_array()
            .and_then(|blocks| {
                blocks
                    .iter()
                    .find(|block| block.get("type").and_then(Value::as_str) == Some("toolCall"))
            })
            .expect("toolCall content block");
        assert_eq!(tool_call["id"], "tc1");
        assert_eq!(tool_call["name"], "read");
        assert_eq!(tool_call["arguments"]["path"], "test.txt");

        let tool_result = messages
            .iter()
            .find(|msg| msg.get("role").and_then(Value::as_str) == Some("toolResult"))
            .expect("toolResult message");
        let tool_call_id = tool_result
            .get("toolCallId")
            .or_else(|| tool_result.get("tool_call_id"))
            .and_then(Value::as_str)
            .expect("toolCallId/tool_call_id");
        assert_eq!(tool_call_id, "tc1");
        let tool_name = tool_result
            .get("toolName")
            .or_else(|| tool_result.get("tool_name"))
            .and_then(Value::as_str)
            .expect("toolName/tool_name");
        assert_eq!(tool_name, "read");
        assert_eq!(tool_result["content"][0]["type"], "text");
        assert_eq!(tool_result["content"][0]["text"], "ok");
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
        let session = build_session_handle(temp.path()).await;
        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        };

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
