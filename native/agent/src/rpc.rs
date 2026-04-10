//! RPC mode: headless JSON protocol over stdin/stdout.
//!
//! This implements the retained headless stdio JSON protocol surface for the
//! MVP CLI.

#![allow(clippy::significant_drop_tightening)]
#![allow(clippy::too_many_arguments)]
#![allow(clippy::too_many_lines)]
#![allow(clippy::cast_possible_truncation)]
#![allow(clippy::cast_lossless)]
#![allow(clippy::ignored_unit_patterns)]
#![allow(clippy::needless_pass_by_value)]

use crate::agent_cx::AgentCx;
use crate::embed::{
    PrehenAgentDeliveryMode, PrehenAgentEvent, PrehenAgentMessageRequest, PrehenAgentSessionHandle,
};
use crate::error::{Error, Result};
use crate::error_hints;
use crate::model::{ContentBlock, ImageContent, UserContent};
use crate::models::ModelEntry;
use crate::resources::ResourceLoader;
use asupersync::channel::mpsc;
use serde_json::{Value, json};
use std::io::{self, BufRead, Write};
use std::sync::Arc;
use std::time::Duration;

#[derive(Clone)]
pub struct RpcOptions {
    pub resources: ResourceLoader,
    pub runtime_model: Option<ModelEntry>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StreamingBehavior {
    Steer,
    FollowUp,
}

fn parse_streaming_behavior(value: Option<&Value>) -> Result<Option<StreamingBehavior>> {
    let Some(value) = value else {
        return Ok(None);
    };
    let Some(s) = value.as_str() else {
        return Err(Error::validation("streamingBehavior must be a string"));
    };
    match s {
        "steer" => Ok(Some(StreamingBehavior::Steer)),
        "followUp" | "follow_up" => Ok(Some(StreamingBehavior::FollowUp)),
        _ => Err(Error::validation(format!("Invalid streamingBehavior: {s}"))),
    }
}

fn prompt_delivery_mode(value: Option<&Value>) -> Result<PrehenAgentDeliveryMode> {
    match parse_streaming_behavior(value)? {
        None => Ok(PrehenAgentDeliveryMode::Immediate),
        Some(StreamingBehavior::Steer) => Ok(PrehenAgentDeliveryMode::Steer),
        Some(StreamingBehavior::FollowUp) => Ok(PrehenAgentDeliveryMode::FollowUp),
    }
}

fn normalize_command_type(command_type: &str) -> &str {
    match command_type {
        "get-state" | "getState" => "get_state",
        _ => command_type,
    }
}

fn try_send_line_with_backpressure(tx: &mpsc::Sender<String>, mut line: String) -> bool {
    loop {
        match tx.try_send(line) {
            Ok(()) => return true,
            Err(mpsc::SendError::Full(unsent)) => {
                line = unsent;
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(mpsc::SendError::Disconnected(_) | mpsc::SendError::Cancelled(_)) => {
                return false;
            }
        }
    }
}

pub async fn run_stdio(session: PrehenAgentSessionHandle, options: RpcOptions) -> Result<()> {
    let (in_tx, in_rx) = mpsc::channel::<String>(1024);
    let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);

    std::thread::spawn(move || {
        let stdin = io::stdin();
        let mut reader = io::BufReader::new(stdin.lock());
        let mut line = String::new();
        loop {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    let line_to_send = line.clone();
                    // Retry loop to handle backpressure (channel full) without dropping input.
                    // Stop when the receiver side has closed so this thread does not spin forever.
                    if !try_send_line_with_backpressure(&in_tx, line_to_send) {
                        break;
                    }
                }
            }
        }
    });

    std::thread::spawn(move || {
        let stdout = io::stdout();
        let mut writer = io::BufWriter::new(stdout.lock());
        for line in out_rx {
            if writer.write_all(line.as_bytes()).is_err() {
                break;
            }
            if writer.write_all(b"\n").is_err() {
                break;
            }
            if writer.flush().is_err() {
                break;
            }
        }
    });

    run(session, options, in_rx, out_tx).await
}

#[allow(clippy::too_many_lines)]
#[allow(
    clippy::significant_drop_tightening,
    clippy::significant_drop_in_scrutinee
)]
pub async fn run(
    session: PrehenAgentSessionHandle,
    options: RpcOptions,
    in_rx: mpsc::Receiver<String>,
    out_tx: std::sync::mpsc::SyncSender<String>,
) -> Result<()> {
    run_embedded_session(session, options, in_rx, out_tx).await
}

async fn run_embedded_session(
    session: PrehenAgentSessionHandle,
    options: RpcOptions,
    mut in_rx: mpsc::Receiver<String>,
    out_tx: std::sync::mpsc::SyncSender<String>,
) -> Result<()> {
    install_event_sink(&session, out_tx.clone())?;

    let cx = AgentCx::for_current_or_request();

    while let Ok(line) = in_rx.recv(&cx).await {
        if line.trim().is_empty() {
            continue;
        }

        let parsed: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(err) => {
                let resp = response_error(None, "parse", format!("Failed to parse command: {err}"));
                let _ = out_tx.send(resp);
                continue;
            }
        };

        let Some(command_type_raw) = parsed.get("type").and_then(Value::as_str) else {
            let resp = response_error(None, "parse", "Missing command type".to_string());
            let _ = out_tx.send(resp);
            continue;
        };
        let command_type = normalize_command_type(command_type_raw);
        let id = parsed.get("id").and_then(Value::as_str).map(str::to_string);

        match command_type {
            "prompt" => {
                let Some(message) = parsed
                    .get("message")
                    .and_then(Value::as_str)
                    .map(String::from)
                else {
                    let resp = response_error(id, "prompt", "Missing message".to_string());
                    let _ = out_tx.send(resp);
                    continue;
                };

                let images = match parse_prompt_images(parsed.get("images")) {
                    Ok(images) => images,
                    Err(err) => {
                        let resp = response_error_with_hints(id, "prompt", &err);
                        let _ = out_tx.send(resp);
                        continue;
                    }
                };

                let delivery = match prompt_delivery_mode(parsed.get("streamingBehavior")) {
                    Ok(delivery) => delivery,
                    Err(err) => {
                        let resp = response_error_with_hints(id, "prompt", &err);
                        let _ = out_tx.send(resp);
                        continue;
                    }
                };

                let request = PrehenAgentMessageRequest {
                    message: options.resources.expand_input(&message),
                    images: prompt_images_to_user_content(images),
                };

                match session.send_message(request, delivery).await {
                    Ok(()) => {
                        let _ = out_tx.send(response_ok(id, "prompt", None));
                    }
                    Err(err) => {
                        let resp = response_error_with_hints(id, "prompt", &err);
                        let _ = out_tx.send(resp);
                    }
                }
            }
            "steer" => {
                let Some(message) = parsed
                    .get("message")
                    .and_then(Value::as_str)
                    .map(String::from)
                else {
                    let resp = response_error(id, "steer", "Missing message".to_string());
                    let _ = out_tx.send(resp);
                    continue;
                };

                let request = PrehenAgentMessageRequest {
                    message: options.resources.expand_input(&message),
                    images: Vec::new(),
                };
                match session
                    .send_message(request, PrehenAgentDeliveryMode::Steer)
                    .await
                {
                    Ok(()) => {
                        let _ = out_tx.send(response_ok(id, "steer", None));
                    }
                    Err(err) => {
                        let resp = response_error_with_hints(id, "steer", &err);
                        let _ = out_tx.send(resp);
                    }
                }
            }
            "follow_up" | "followUp" => {
                let Some(message) = parsed
                    .get("message")
                    .and_then(Value::as_str)
                    .map(String::from)
                else {
                    let resp = response_error(id, "follow_up", "Missing message".to_string());
                    let _ = out_tx.send(resp);
                    continue;
                };

                let request = PrehenAgentMessageRequest {
                    message: options.resources.expand_input(&message),
                    images: Vec::new(),
                };
                match session
                    .send_message(request, PrehenAgentDeliveryMode::FollowUp)
                    .await
                {
                    Ok(()) => {
                        let _ = out_tx.send(response_ok(id, "follow_up", None));
                    }
                    Err(err) => {
                        let resp = response_error_with_hints(id, "follow_up", &err);
                        let _ = out_tx.send(resp);
                    }
                }
            }
            "abort" => match session.abort().await {
                Ok(()) => {
                    let _ = out_tx.send(response_ok(id, "abort", None));
                }
                Err(err) => {
                    let resp = response_error_with_hints(id, "abort", &err);
                    let _ = out_tx.send(resp);
                }
            },
            "get_state" => match embedded_session_state(&session, &options).await {
                Ok(data) => {
                    let _ = out_tx.send(response_ok(id, "get_state", Some(data)));
                }
                Err(err) => {
                    let resp = response_error_with_hints(id, "get_state", &err);
                    let _ = out_tx.send(resp);
                }
            },
            "get_messages" => match session.messages().await {
                Ok(messages) => {
                    let messages = messages
                        .into_iter()
                        .map(rpc_message_value)
                        .collect::<Vec<_>>();
                    let _ = out_tx.send(response_ok(
                        id,
                        "get_messages",
                        Some(json!({ "messages": messages })),
                    ));
                }
                Err(err) => {
                    let resp = response_error_with_hints(id, "get_messages", &err);
                    let _ = out_tx.send(resp);
                }
            },
            _ => {
                let _ = out_tx.send(response_error(
                    id,
                    command_type_raw,
                    format!("Unknown command: {command_type_raw}"),
                ));
            }
        }
    }

    Ok(())
}

// =============================================================================
// Helpers
// =============================================================================

fn response_ok(id: Option<String>, command: &str, data: Option<Value>) -> String {
    let mut resp = json!({
        "type": "response",
        "command": command,
        "success": true,
    });
    if let Some(id) = id {
        resp["id"] = Value::String(id);
    }
    if let Some(data) = data {
        resp["data"] = data;
    }
    resp.to_string()
}

fn response_error(id: Option<String>, command: &str, error: impl Into<String>) -> String {
    let mut resp = json!({
        "type": "response",
        "command": command,
        "success": false,
        "error": error.into(),
    });
    if let Some(id) = id {
        resp["id"] = Value::String(id);
    }
    resp.to_string()
}

fn response_error_with_hints(id: Option<String>, command: &str, error: &Error) -> String {
    let mut resp = json!({
        "type": "response",
        "command": command,
        "success": false,
        "error": error.to_string(),
        "errorHints": error_hints_value(error),
    });
    if let Some(id) = id {
        resp["id"] = Value::String(id);
    }
    resp.to_string()
}

fn event(value: &Value) -> String {
    value.to_string()
}

fn error_hints_value(error: &Error) -> Value {
    let hint = error_hints::hints_for_error(error);
    json!({
        "summary": hint.summary,
        "hints": hint.hints,
        "contextFields": hint.context_fields,
    })
}

fn prompt_images_to_user_content(images: Vec<ImageContent>) -> Vec<UserContent> {
    images
        .into_iter()
        .map(|image| UserContent::Blocks(vec![ContentBlock::Image(image)]))
        .collect()
}

fn install_event_sink(
    session: &PrehenAgentSessionHandle,
    out_tx: std::sync::mpsc::SyncSender<String>,
) -> Result<()> {
    session.set_event_sink(Arc::new(move |event| {
        if let Some(line) = event_line(event) {
            let _ = out_tx.send(line);
        }
    }))
}

fn event_line(event: PrehenAgentEvent) -> Option<String> {
    let value = match event {
        PrehenAgentEvent::Session { id, cwd } => json!({
            "type": "session",
            "version": crate::session::SESSION_VERSION,
            "id": id,
            "cwd": cwd,
        }),
        PrehenAgentEvent::MessageUpdate { delta } => json!({
            "type": "message_update",
            "message": {
                "role": "assistant",
                "content": [],
            },
            "assistantMessageEvent": {
                "type": "text_delta",
                "delta": delta,
            }
        }),
        PrehenAgentEvent::AgentEnd => json!({
            "type": "agent_end",
            "messages": [],
            "error": Value::Null,
        }),
        PrehenAgentEvent::Error { message } => json!({
            "type": "error",
            "error": message,
        }),
    };
    Some(self::event(&value))
}

async fn embedded_session_state(
    session: &PrehenAgentSessionHandle,
    options: &RpcOptions,
) -> Result<Value> {
    let mut data = session.state().await?;
    if let Some(entry) = runtime_model_entry(options) {
        data["model"] = rpc_model_from_entry(entry);
    }
    let pending_message_count = data["afterTurnPendingCount"].as_u64().unwrap_or(0)
        + data["afterRunPendingCount"].as_u64().unwrap_or(0);
    let is_streaming = data["running"].as_bool().unwrap_or(false);

    data["isStreaming"] = Value::Bool(is_streaming);
    data["isCompacting"] = Value::Bool(false);
    data["pendingMessageCount"] = Value::from(pending_message_count);
    Ok(data)
}

fn rpc_message_value(message: crate::model::Message) -> Value {
    let mut value = serde_json::to_value(message).expect("Message should always serialize to JSON");
    rpc_flatten_content_blocks(&mut value);
    value
}

fn rpc_flatten_content_blocks(value: &mut Value) {
    let Value::Object(message_obj) = value else {
        return;
    };
    let Some(content) = message_obj.get_mut("content") else {
        return;
    };
    let Value::Array(blocks) = content else {
        return;
    };

    for block in blocks {
        let Value::Object(block_obj) = block else {
            continue;
        };
        let Some(inner) = block_obj.remove("0") else {
            continue;
        };
        let Value::Object(inner_obj) = inner else {
            block_obj.insert("0".to_string(), inner);
            continue;
        };
        for (key, value) in inner_obj {
            block_obj.entry(key).or_insert(value);
        }
    }
}

fn rpc_model_from_entry(entry: &ModelEntry) -> Value {
    let input = entry
        .model
        .input
        .iter()
        .map(|t| match t {
            crate::provider::InputType::Text => "text",
            crate::provider::InputType::Image => "image",
        })
        .collect::<Vec<_>>();

    json!({
        "id": entry.model.id,
        "name": entry.model.name,
        "api": entry.model.api,
        "provider": entry.model.provider,
        "baseUrl": entry.model.base_url,
        "reasoning": entry.model.reasoning,
        "input": input,
        "contextWindow": entry.model.context_window,
        "maxTokens": entry.model.max_tokens,
        "cost": entry.model.cost,
    })
}

fn runtime_model_entry(options: &RpcOptions) -> Option<&ModelEntry> {
    options.runtime_model.as_ref()
}

fn parse_prompt_images(value: Option<&Value>) -> Result<Vec<ImageContent>> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let Some(arr) = value.as_array() else {
        return Err(Error::validation("images must be an array"));
    };

    let mut images = Vec::new();
    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let item_type = obj.get("type").and_then(Value::as_str).unwrap_or("");
        if item_type != "image" {
            continue;
        }
        let Some(source) = obj.get("source").and_then(Value::as_object) else {
            continue;
        };
        let source_type = source.get("type").and_then(Value::as_str).unwrap_or("");
        if source_type != "base64" {
            continue;
        }
        let Some(media_type) = source.get("mediaType").and_then(Value::as_str) else {
            continue;
        };
        let Some(data) = source.get("data").and_then(Value::as_str) else {
            continue;
        };
        images.push(ImageContent {
            data: data.to_string(),
            mime_type: media_type.to_string(),
        });
    }
    Ok(images)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::embed::{PrehenAgentRuntime, PrehenAgentSessionConfig};
    use crate::provider::{InputType, Model, ModelCost};
    use crate::resources::ResourceLoader;
    use serde_json::json;
    use std::collections::HashMap;
    use std::future::Future;
    use std::sync::mpsc::{Receiver, TryRecvError};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};
    use tempfile::TempDir;

    fn dummy_model(id: &str, reasoning: bool) -> Model {
        Model {
            id: id.to_string(),
            name: id.to_string(),
            api: "openai-responses".to_string(),
            provider: "openai".to_string(),
            base_url: "https://gateway.example.com/v1".to_string(),
            reasoning,
            input: vec![InputType::Text],
            cost: ModelCost {
                input: 3.0,
                output: 15.0,
                cache_read: 0.3,
                cache_write: 3.75,
            },
            context_window: 200_000,
            max_tokens: 8192,
            headers: HashMap::new(),
        }
    }

    fn dummy_entry(id: &str, reasoning: bool) -> ModelEntry {
        ModelEntry {
            model: dummy_model(id, reasoning),
            api_key: None,
            headers: HashMap::new(),
            auth_header: false,
            compat: None,
        }
    }

    fn build_test_rpc_options() -> RpcOptions {
        RpcOptions {
            resources: ResourceLoader::empty(false),
            runtime_model: None,
        }
    }

    fn runtime_block_on<F, T>(runtime: &PrehenAgentRuntime, future: F) -> T
    where
        F: Future<Output = Result<T>> + Send + 'static,
        T: Send + 'static,
    {
        let rt = runtime.runtime();
        let handle = runtime.handle();
        let join = handle.spawn(Box::pin(future));
        rt.block_on(join).expect("rpc test runtime join")
    }

    fn open_test_session(
        runtime: &PrehenAgentRuntime,
        session_id: &str,
    ) -> (TempDir, PrehenAgentSessionHandle) {
        let temp = tempfile::tempdir().expect("tempdir");
        let session_dir = temp.path().join("sessions");
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(&session_dir).expect("sessions dir");
        std::fs::create_dir_all(&workspace).expect("workspace dir");

        let config = PrehenAgentSessionConfig {
            model: "openai/gpt-test".to_string(),
            session_dir,
            session_id: session_id.to_string(),
            workspace,
            system_prompt: "test prompt".to_string(),
            base_url: "http://127.0.0.1:1/v1".to_string(),
            api_key: "test-key".to_string(),
            mcp_url: None,
            mcp_token: None,
        };

        let runtime_clone = runtime.clone();
        let handle = runtime_block_on(
            runtime,
            async move { runtime_clone.open_session(config).await },
        );
        (temp, handle)
    }

    async fn recv_line(
        rx: &Arc<Mutex<Receiver<String>>>,
        label: &str,
    ) -> std::result::Result<String, String> {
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

    async fn recv_any_event(out_rx: &Arc<Mutex<Receiver<String>>>, label: &str) -> Value {
        let line = recv_line(out_rx, label)
            .await
            .unwrap_or_else(|err| panic!("{err}"));
        parse_response(&line)
    }

    async fn recv_session_header(out_rx: &Arc<Mutex<Receiver<String>>>, label: &str) -> Value {
        let value = recv_any_event(out_rx, label).await;
        assert_eq!(value["type"], "session", "{label}: expected session header");
        value
    }

    fn drain_output_lines(rx: &Receiver<String>) -> Vec<String> {
        let mut lines = Vec::new();
        loop {
            match rx.try_recv() {
                Ok(line) => lines.push(line),
                Err(TryRecvError::Empty | TryRecvError::Disconnected) => break,
            }
        }
        lines
    }

    fn find_response<'a>(lines: &'a [String], command: &str) -> Value {
        lines
            .iter()
            .map(|line| parse_response(line))
            .find(|value| {
                value.get("type").and_then(Value::as_str) == Some("response")
                    && value.get("command").and_then(Value::as_str) == Some(command)
            })
            .unwrap_or_else(|| panic!("missing response for {command}; lines={lines:?}"))
    }

    fn assert_ok(resp: &Value, command: &str) {
        assert_eq!(resp["type"], "response", "response type for {command}");
        assert_eq!(resp["command"], command);
        assert_eq!(resp["success"], true, "success for {command}: {resp}");
    }

    #[test]
    fn parse_streaming_behavior_steer() {
        let val = json!("steer");
        let result = parse_streaming_behavior(Some(&val)).unwrap();
        assert_eq!(result, Some(StreamingBehavior::Steer));
    }

    #[test]
    fn parse_streaming_behavior_invalid_follow_up_hyphenated() {
        let val = json!("follow-up");
        assert!(parse_streaming_behavior(Some(&val)).is_err());
    }

    #[test]
    fn parse_streaming_behavior_follow_up_camel() {
        let val = json!("followUp");
        let result = parse_streaming_behavior(Some(&val)).unwrap();
        assert_eq!(result, Some(StreamingBehavior::FollowUp));
    }

    #[test]
    fn parse_streaming_behavior_none() {
        let result = parse_streaming_behavior(None).unwrap();
        assert_eq!(result, None);
    }

    #[test]
    fn parse_streaming_behavior_invalid_string() {
        let val = json!("invalid");
        assert!(parse_streaming_behavior(Some(&val)).is_err());
    }

    #[test]
    fn parse_streaming_behavior_non_string_errors() {
        let val = json!(42);
        assert!(parse_streaming_behavior(Some(&val)).is_err());
    }

    #[test]
    fn normalize_command_type_passthrough() {
        assert_eq!(normalize_command_type("prompt"), "prompt");
        assert_eq!(normalize_command_type("compact"), "compact");
    }

    #[test]
    fn normalize_command_type_kebab_and_camel_aliases() {
        assert_eq!(normalize_command_type("get-state"), "get_state");
        assert_eq!(normalize_command_type("getState"), "get_state");
    }

    #[test]
    fn rpc_follow_up_command_is_accepted() {
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, agent_session) = open_test_session(&runtime, "rpc-follow-up");

        runtime_block_on(&runtime, async move {
            let options = build_test_rpc_options();
            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            in_tx
                .try_send(r#"{"id":"1","type":"follow_up","message":"hello"}"#.to_string())
                .expect("queue follow_up command");
            drop(in_tx);

            let server_result = run(agent_session, options, in_rx, out_tx).await;
            assert!(server_result.is_ok(), "rpc server error: {server_result:?}");

            let lines = drain_output_lines(&out_rx);
            let header = lines
                .iter()
                .map(|line| parse_response(line))
                .find(|value| value.get("type").and_then(Value::as_str) == Some("session"))
                .expect("session header should be emitted");
            assert_eq!(header["id"], "rpc-follow-up");

            let response = find_response(&lines, "follow_up");
            assert_ok(&response, "follow_up");
            Ok(())
        });
    }

    #[test]
    fn rpc_emits_session_header_before_processing_commands() {
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, agent_session) = open_test_session(&runtime, "session-header");

        runtime_block_on(&runtime, async move {
            let options = build_test_rpc_options();
            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            let out_rx = Arc::new(Mutex::new(out_rx));

            let client_out_rx = Arc::clone(&out_rx);
            let client = async move {
                let first_event = recv_any_event(&client_out_rx, "session header").await;
                assert_eq!(first_event["type"], "session");
                assert_eq!(first_event["version"], 3);
                assert_eq!(first_event["id"], "session-header");
                assert!(
                    first_event["cwd"]
                        .as_str()
                        .is_some_and(|cwd| cwd.ends_with("/workspace")),
                    "unexpected cwd: {first_event}"
                );
                drop(in_tx);
            };

            let (server_result, ()) =
                futures::future::join(run(agent_session, options, in_rx, out_tx), client).await;
            assert!(server_result.is_ok(), "rpc server error: {server_result:?}");
            Ok(())
        });
    }

    #[test]
    fn rpc_prompt_with_leading_slash_is_treated_as_normal_prompt() {
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, agent_session) = open_test_session(&runtime, "rpc-leading-slash");

        runtime_block_on(&runtime, async move {
            let options = build_test_rpc_options();
            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            in_tx
                .try_send(r#"{"id":"1","type":"prompt","message":"/not-a-command"}"#.to_string())
                .expect("queue prompt command");
            drop(in_tx);

            let server_result = run(agent_session, options, in_rx, out_tx).await;
            assert!(server_result.is_ok(), "rpc server error: {server_result:?}");

            let lines = drain_output_lines(&out_rx);
            let header = lines
                .iter()
                .map(|line| parse_response(line))
                .find(|value| value.get("type").and_then(Value::as_str) == Some("session"))
                .expect("session header should be emitted");
            assert_eq!(header["id"], "rpc-leading-slash");

            let response = find_response(&lines, "prompt");
            assert_ok(&response, "prompt");
            Ok(())
        });
    }

    #[test]
    fn rpc_get_state_reports_embedded_contract_fields() {
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, agent_session) = open_test_session(&runtime, "rpc-state");

        runtime_block_on(&runtime, async move {
            let options = build_test_rpc_options();
            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            in_tx
                .try_send(r#"{"id":"1","type":"get_state"}"#.to_string())
                .expect("queue get_state command");
            drop(in_tx);

            let server_result = run(agent_session, options, in_rx, out_tx).await;
            assert!(server_result.is_ok(), "rpc server error: {server_result:?}");

            let lines = drain_output_lines(&out_rx);
            let header = lines
                .iter()
                .map(|line| parse_response(line))
                .find(|value| value.get("type").and_then(Value::as_str) == Some("session"))
                .expect("session header should be emitted");
            assert_eq!(header["id"], "rpc-state");

            let response = find_response(&lines, "get_state");
            assert_ok(&response, "get_state");

            let data = &response["data"];
            assert_eq!(data["lifecycle"], "idle");
            assert_eq!(data["running"], false);
            assert_eq!(data["afterTurnPendingCount"], 0);
            assert_eq!(data["afterRunPendingCount"], 0);
            assert_eq!(data["pendingMessageCount"], 0);
            assert_eq!(data["isStreaming"], false);
            assert_eq!(data["isCompacting"], false);
            Ok(())
        });
    }

    #[test]
    fn try_send_line_with_backpressure_enqueues_when_capacity_available() {
        let (tx, _rx) = mpsc::channel::<String>(1);
        assert!(try_send_line_with_backpressure(&tx, "line".to_string()));
        assert!(matches!(
            tx.try_send("next".to_string()),
            Err(mpsc::SendError::Full(_))
        ));
    }

    #[test]
    fn try_send_line_with_backpressure_stops_when_receiver_closed() {
        let (tx, rx) = mpsc::channel::<String>(1);
        drop(rx);
        assert!(!try_send_line_with_backpressure(&tx, "line".to_string()));
    }

    #[test]
    fn try_send_line_with_backpressure_waits_until_capacity_is_available() {
        let (tx, mut rx) = mpsc::channel::<String>(1);
        tx.try_send("occupied".to_string())
            .expect("seed initial occupied slot");

        let expected = "delayed-line".to_string();
        let expected_for_thread = expected.clone();
        let recv_handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            let deadline = Instant::now() + Duration::from_millis(300);
            let mut received = Vec::new();
            while received.len() < 2 && Instant::now() < deadline {
                if let Ok(msg) = rx.try_recv() {
                    received.push(msg);
                } else {
                    std::thread::sleep(Duration::from_millis(5));
                }
            }
            assert_eq!(received.len(), 2, "should receive both queued lines");
            let first = received.remove(0);
            let second = received.remove(0);
            assert_eq!(first, "occupied");
            assert_eq!(second, expected_for_thread);
        });

        assert!(try_send_line_with_backpressure(&tx, expected));
        drop(tx);
        recv_handle.join().expect("receiver thread should finish");
    }

    #[test]
    fn flatten_content_blocks_unwraps_inner_0() {
        let mut value = json!({
            "content": [
                {"0": {"type": "text", "text": "hello"}}
            ]
        });
        rpc_flatten_content_blocks(&mut value);
        let blocks = value["content"].as_array().unwrap();
        assert_eq!(blocks[0]["type"], "text");
        assert_eq!(blocks[0]["text"], "hello");
        assert!(blocks[0].get("0").is_none());
    }

    #[test]
    fn parse_prompt_images_valid() {
        let val = json!([{
            "type": "image",
            "source": {
                "type": "base64",
                "mediaType": "image/png",
                "data": "iVBORw0KGgo="
            }
        }]);
        let images = parse_prompt_images(Some(&val)).unwrap();
        assert_eq!(images.len(), 1);
        assert_eq!(images[0].mime_type, "image/png");
        assert_eq!(images[0].data, "iVBORw0KGgo=");
    }

    #[test]
    fn rpc_model_from_entry_basic() {
        let entry = dummy_entry("gpt-5.4", true);
        let value = rpc_model_from_entry(&entry);
        assert_eq!(value["id"], "gpt-5.4");
        assert_eq!(value["name"], "gpt-5.4");
        assert_eq!(value["provider"], "openai");
        assert_eq!(value["reasoning"], true);
        assert_eq!(value["contextWindow"], 200_000);
        assert_eq!(value["maxTokens"], 8192);
    }

    #[test]
    fn rpc_model_from_entry_input_types() {
        let mut entry = dummy_entry("gpt-4o", false);
        entry.model.input = vec![InputType::Text, InputType::Image];
        let value = rpc_model_from_entry(&entry);
        let input = value["input"].as_array().unwrap();
        assert_eq!(input.len(), 2);
        assert_eq!(input[0], "text");
        assert_eq!(input[1], "image");
    }

    #[test]
    fn rpc_model_from_entry_cost_present() {
        let entry = dummy_entry("test-model", false);
        let value = rpc_model_from_entry(&entry);
        assert!(value.get("cost").is_some());
        let cost = &value["cost"];
        assert_eq!(cost["input"], 3.0);
        assert_eq!(cost["output"], 15.0);
    }

    #[test]
    fn error_hints_value_produces_expected_shape() {
        let error = Error::validation("test error");
        let value = error_hints_value(&error);
        assert!(value.get("summary").is_some());
        assert!(value.get("hints").is_some());
        assert!(value.get("contextFields").is_some());
        assert!(value["hints"].is_array());
    }
}
