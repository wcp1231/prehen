#![allow(clippy::similar_names)]
#![allow(clippy::unnecessary_literal_bound)]
#![allow(clippy::too_many_lines)]

mod common;

use common::logging::TestLogger;
use common::{TestEnv, TestHarness};
use prehen_agent::agent::{Agent, AgentConfig, AgentSession};
use prehen_agent::config::Config;
use prehen_agent::http::client::Client;
use prehen_agent::model::{
    AssistantMessage, ContentBlock, StopReason, TextContent, ToolCall, Usage,
};
use prehen_agent::models::parse_gateway_model_entry;
use prehen_agent::provider::Provider;
use prehen_agent::providers::create_provider;
use prehen_agent::providers::openai::OpenAIProvider;
use prehen_agent::resources::ResourceLoader;
use prehen_agent::rpc::{RpcOptions, run};
use prehen_agent::session::{Session, SessionMessage};
use prehen_agent::tools::ToolRegistry;
use prehen_agent::vcr::{VcrMode, VcrRecorder};
use std::env;
use std::path::Path;
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, TryRecvError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn env_truthy(name: &str) -> bool {
    env::var(name)
        .is_ok_and(|value| matches!(value.to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
}

fn vcr_mode() -> VcrMode {
    match env::var("VCR_MODE")
        .ok()
        .map(|value| value.to_ascii_lowercase())
        .as_deref()
    {
        Some("record") => VcrMode::Record,
        Some("auto") => VcrMode::Auto,
        _ => VcrMode::Playback,
    }
}

fn vcr_strict() -> bool {
    env_truthy("VCR_STRICT")
}

fn cassette_root() -> PathBuf {
    env::var("VCR_CASSETTE_DIR").map_or_else(
        |_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/vcr"),
        PathBuf::from,
    )
}

fn openai_test_model() -> String {
    env::var("OPENAI_TEST_MODEL").unwrap_or_else(|_| "gpt-5.4".to_string())
}

fn openai_auth_header(mode: VcrMode) -> String {
    let key = match mode {
        VcrMode::Record => {
            env::var("OPENAI_API_KEY").expect("OPENAI_API_KEY required for VCR record mode")
        }
        _ => env::var("OPENAI_API_KEY").unwrap_or_else(|_| "test-openai-key".to_string()),
    };
    format!("Bearer {key}")
}

fn log_vcr_context(
    logger: &TestLogger,
    mode: VcrMode,
    cassette_dir: &Path,
    cassette_name: &str,
) -> PathBuf {
    let cassette_path = cassette_dir.join(format!("{cassette_name}.json"));
    logger.info_ctx("vcr", "RPC VCR context", |ctx| {
        ctx.push(("mode".into(), format!("{mode:?}")));
        ctx.push(("cassette".into(), cassette_name.to_string()));
        ctx.push(("cassette_path".into(), cassette_path.display().to_string()));
    });
    logger.record_artifact(format!("vcr_cassette:{cassette_name}"), &cassette_path);

    let mut env = TestEnv::new();
    env.set("VCR_MODE", format!("{mode:?}"));
    env.set("VCR_CASSETTE_DIR", cassette_dir.display().to_string());
    env.set("OPENAI_TEST_MODEL", openai_test_model());
    env.log(logger, "env", "RPC test environment");

    cassette_path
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
        let tools = ToolRegistry::empty();
        let agent = Agent::new(provider, tools, AgentConfig::default());

        let mut session = Session::in_memory();
        session.header.cwd = std::env::current_dir().unwrap().display().to_string();

        let agent_session = AgentSession::new(
            agent,
            Arc::new(asupersync::sync::Mutex::new(session)),
            false,
            prehen_agent::compaction::ResolvedCompactionSettings::default(),
        );

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: Some(runtime_model.clone()),
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });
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
        let tools = ToolRegistry::empty();
        let agent = Agent::new(provider, tools, AgentConfig::default());

        let mut session = Session::in_memory();
        session.header.cwd = std::env::current_dir().unwrap().display().to_string();

        let agent_session = AgentSession::new(
            agent,
            Arc::new(asupersync::sync::Mutex::new(session)),
            false,
            prehen_agent::compaction::ResolvedCompactionSettings::default(),
        );

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: Some(runtime_model.clone()),
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });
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
    let cassette_dir = cassette_root();
    let mode = vcr_mode();
    let cassette_name = "rpc_prompt";
    let cassette_path = log_vcr_context(logger, mode, &cassette_dir, cassette_name);
    if mode == VcrMode::Playback && !cassette_path.exists() {
        let message = format!("Missing cassette {}", cassette_path.display());
        assert!(!vcr_strict(), "{message}");
        logger.warn("vcr", message);
        return;
    }

    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let model = openai_test_model();
        let auth_header = openai_auth_header(mode);
        let recorder = VcrRecorder::new_with(cassette_name, mode, &cassette_dir);
        let client = Client::new().with_vcr(recorder);
        let provider: Arc<dyn Provider> =
            Arc::new(OpenAIProvider::new(model.clone()).with_client(client));
        let tools = ToolRegistry::empty();
        let mut config = AgentConfig::default();
        config
            .stream_options
            .headers
            .insert("Authorization".to_string(), auth_header);
        let agent = Agent::new(provider, tools, config);

        let mut session = Session::in_memory();
        let expected_workspace = std::env::current_dir().unwrap().display().to_string();
        session.header.cwd = expected_workspace.clone();
        session.header.provider = Some("openai".to_string());
        session.header.model_id = Some(model);
        session.header.thinking_level = Some("off".to_string());
        let session = Arc::new(asupersync::sync::Mutex::new(session));

        let agent_session = AgentSession::new(
            agent,
            session,
            false,
            prehen_agent::compaction::ResolvedCompactionSettings::default(),
        );

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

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
        assert!(get_state_data.get("sessionFile").is_some());
        assert!(get_state_response["data"]["sessionFile"].is_null());
        assert!(get_state_data.get("sessionName").is_some());
        assert!(get_state_response["data"]["sessionName"].is_null());
        assert!(get_state_data.get("model").is_some());
        assert!(get_state_response["data"]["model"].is_null());
        assert!(get_state_data.get("workspace").is_some());
        assert_eq!(get_state_response["data"]["workspace"], expected_workspace);
        assert!(get_state_data.get("pendingMessageCount").is_some());
        assert_eq!(get_state_response["data"]["pendingMessageCount"], 0);
        assert!(get_state_data.get("durabilityMode").is_some());
        assert_eq!(get_state_response["data"]["durabilityMode"], "balanced");
        assert!(get_state_data.get("steeringMode").is_none());
        assert!(get_state_data.get("autoCompactionEnabled").is_none());
        assert!(get_state_data.get("autoRetryEnabled").is_none());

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

        // Collect events until agent_end.
        let mut saw_agent_end = false;
        let mut message_end_count = 0usize;
        let mut event_timeline = Vec::new();
        let log_events = env_truthy("RPC_TEST_LOG");
        for _ in 0..100 {
            let line = recv_line(&out_rx, "event stream")
                .await
                .expect("recv event stream");
            let event: serde_json::Value = serde_json::from_str(line.trim()).unwrap();
            if let Some(event_type) = event["type"].as_str() {
                event_timeline.push(event_type.to_string());
            }
            if log_events {
                if event["type"] == "auto_retry_start" {
                    eprintln!(
                        "rpc event: auto_retry_start delayMs={} errorMessage={}",
                        event["delayMs"], event["errorMessage"]
                    );
                } else if event["type"] == "agent_end" {
                    eprintln!("rpc event: agent_end error={}", event["error"]);
                } else {
                    eprintln!("rpc event: {}", event["type"]);
                }
            }
            if event["type"] == "message_end" {
                message_end_count += 1;
            }
            if event["type"] == "agent_end" {
                saw_agent_end = true;
                break;
            }
        }
        assert!(saw_agent_end, "did not receive agent_end event");
        assert!(
            message_end_count >= 2,
            "expected at least user+assistant message_end events"
        );
        logger.info_ctx("rpc", "Event timeline", |ctx| {
            ctx.push(("events".into(), event_timeline.join(", ")));
            ctx.push(("message_end_count".into(), message_end_count.to_string()));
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
    let cassette_dir = cassette_root();
    let mode = vcr_mode();
    let cassette_name = "rpc_session_stats";
    let cassette_path = log_vcr_context(logger, mode, &cassette_dir, cassette_name);
    if mode == VcrMode::Playback && !cassette_path.exists() {
        let message = format!("Missing cassette {}", cassette_path.display());
        assert!(!vcr_strict(), "{message}");
        logger.warn("vcr", message);
        return;
    }
    let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
        .build()
        .expect("build test runtime");
    let handle = runtime.handle();

    runtime.block_on(async move {
        let model = openai_test_model();
        let auth_header = openai_auth_header(mode);
        let recorder = VcrRecorder::new_with(cassette_name, mode, &cassette_dir);
        let client = Client::new().with_vcr(recorder);
        let provider: Arc<dyn Provider> =
            Arc::new(OpenAIProvider::new(model.clone()).with_client(client));
        let tools = ToolRegistry::empty();
        let mut config = AgentConfig::default();
        config
            .stream_options
            .headers
            .insert("Authorization".to_string(), auth_header);
        let agent = Agent::new(provider, tools, config);

        let now = chrono::Utc::now().timestamp_millis();
        let mut session = Session::in_memory();
        session.header.provider = Some("openai".to_string());
        session.header.model_id = Some(model);
        session.header.thinking_level = Some("off".to_string());
        session.append_message(SessionMessage::User {
            content: prehen_agent::model::UserContent::Text("hi".to_string()),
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

        let session = Arc::new(asupersync::sync::Mutex::new(session));
        let agent_session = AgentSession::new(
            agent,
            session,
            false,
            prehen_agent::compaction::ResolvedCompactionSettings::default(),
        );

        let options = RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        };

        let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
        let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
        let out_rx = Arc::new(Mutex::new(out_rx));

        let server = handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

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
