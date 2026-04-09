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

use crate::agent::{AbortHandle, AgentEvent, AgentSession, QueueMode};
use crate::agent_cx::AgentCx;
use crate::compaction::{
    ResolvedCompactionSettings, compact, compaction_details_to_value, prepare_compaction,
};
use crate::config::Config;
use crate::embed::{
    PrehenAgentDeliveryMode, PrehenAgentEvent, PrehenAgentMessageRequest, PrehenAgentSessionHandle,
};
use crate::error::{Error, Result};
use crate::error_hints;
use crate::model::{
    ContentBlock, ImageContent, Message, StopReason, TextContent, UserContent, UserMessage,
};
use crate::models::ModelEntry;
use crate::resources::ResourceLoader;
use asupersync::channel::mpsc;
use asupersync::runtime::RuntimeHandle;
use asupersync::sync::{Mutex, OwnedMutexGuard};
use asupersync::time::{sleep, wall_now};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::future::Future;
use std::io::{self, BufRead, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

#[derive(Clone)]
pub struct RpcOptions {
    pub config: Config,
    pub resources: ResourceLoader,
    pub runtime_model: Option<ModelEntry>,
    pub runtime_handle: RuntimeHandle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StreamingBehavior {
    Steer,
    FollowUp,
}

#[derive(Debug, Clone)]
struct RpcStateSnapshot {
    steering_count: usize,
    follow_up_count: usize,
}

impl From<&RpcSharedState> for RpcStateSnapshot {
    fn from(state: &RpcSharedState) -> Self {
        Self {
            steering_count: state.steering.len(),
            follow_up_count: state.follow_up.len(),
        }
    }
}

impl RpcStateSnapshot {
    const fn pending_count(&self) -> usize {
        self.steering_count + self.follow_up_count
    }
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

fn future_with_current_cx<F>(
    current_cx: asupersync::Cx,
    future: F,
) -> impl Future<Output = F::Output> + Send + 'static
where
    F: Future + Send + 'static,
{
    let mut future = Box::pin(future);
    std::future::poll_fn(move |poll_cx| {
        // asupersync's `Cx::set_current` is runtime-internal. Spawned work should
        // thread `Cx` explicitly (via `AgentCx`) instead of relying on ambient state.
        let _ = &current_cx;
        future.as_mut().poll(poll_cx)
    })
}

fn normalize_command_type(command_type: &str) -> &str {
    match command_type {
        "get-state" | "getState" => "get_state",
        _ => command_type,
    }
}

fn build_user_message(text: &str, images: &[ImageContent]) -> Message {
    let timestamp = chrono::Utc::now().timestamp_millis();
    if images.is_empty() {
        return Message::User(UserMessage {
            content: UserContent::Text(text.to_string()),
            timestamp,
        });
    }
    let blocks = build_prompt_content_blocks(text, images);
    Message::User(UserMessage {
        content: UserContent::Blocks(blocks),
        timestamp,
    })
}

fn build_prompt_content_blocks(text: &str, images: &[ImageContent]) -> Vec<ContentBlock> {
    let mut blocks = Vec::new();
    if !text.trim().is_empty() {
        blocks.push(ContentBlock::Text(TextContent::new(text.to_string())));
    }
    for image in images {
        blocks.push(ContentBlock::Image(image.clone()));
    }
    blocks
}

fn rpc_agent_event_handler(
    out_tx: std::sync::mpsc::SyncSender<String>,
) -> impl Fn(AgentEvent) + Send + Sync + 'static {
    move |event: AgentEvent| {
        let serialized = if let AgentEvent::AgentEnd {
            messages, error, ..
        } = &event
        {
            json!({
                "type": "agent_end",
                "messages": messages,
                "error": error,
            })
            .to_string()
        } else {
            serde_json::to_string(&event).unwrap_or_else(|err| {
                json!({
                    "type": "event_serialize_error",
                    "error": err.to_string(),
                })
                .to_string()
            })
        };
        let _ = out_tx.send(serialized);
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

pub enum RpcSession {
    Embedded(PrehenAgentSessionHandle),
    LegacyAgent(AgentSession),
}

impl From<PrehenAgentSessionHandle> for RpcSession {
    fn from(value: PrehenAgentSessionHandle) -> Self {
        Self::Embedded(value)
    }
}

impl From<AgentSession> for RpcSession {
    fn from(value: AgentSession) -> Self {
        Self::LegacyAgent(value)
    }
}

#[derive(Debug)]
struct RpcSharedState {
    steering: VecDeque<Message>,
    follow_up: VecDeque<Message>,
    steering_mode: QueueMode,
    follow_up_mode: QueueMode,
    auto_compaction_enabled: bool,
    auto_retry_enabled: bool,
}

const MAX_RPC_PENDING_MESSAGES: usize = 128;

impl RpcSharedState {
    fn new(config: &Config) -> Self {
        Self {
            steering: VecDeque::new(),
            follow_up: VecDeque::new(),
            steering_mode: config.steering_queue_mode(),
            follow_up_mode: config.follow_up_queue_mode(),
            auto_compaction_enabled: config.compaction_enabled(),
            auto_retry_enabled: config.retry_enabled(),
        }
    }

    fn pending_count(&self) -> usize {
        self.steering.len() + self.follow_up.len()
    }

    fn push_steering(&mut self, message: Message) -> Result<()> {
        if self.pending_count() >= MAX_RPC_PENDING_MESSAGES {
            return Err(Error::session(
                "Steering queue is full (Do you have too many pending commands?)",
            ));
        }
        self.steering.push_back(message);
        Ok(())
    }

    fn pop_steering(&mut self) -> Vec<Message> {
        match self.steering_mode {
            QueueMode::All => self.steering.drain(..).collect(),
            QueueMode::OneAtATime => self.steering.pop_front().into_iter().collect(),
        }
    }

    fn push_follow_up(&mut self, message: Message) -> Result<()> {
        if self.pending_count() >= MAX_RPC_PENDING_MESSAGES {
            return Err(Error::session(
                "Steering queue is full (Do you have too many pending commands?)",
            ));
        }
        self.follow_up.push_back(message);
        Ok(())
    }

    fn pop_follow_up(&mut self) -> Vec<Message> {
        match self.follow_up_mode {
            QueueMode::All => self.follow_up.drain(..).collect(),
            QueueMode::OneAtATime => self.follow_up.pop_front().into_iter().collect(),
        }
    }
}

pub async fn run_stdio<S>(session: S, options: RpcOptions) -> Result<()>
where
    S: Into<RpcSession>,
{
    let session = session.into();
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
pub async fn run<S>(
    session: S,
    options: RpcOptions,
    in_rx: mpsc::Receiver<String>,
    out_tx: std::sync::mpsc::SyncSender<String>,
) -> Result<()>
where
    S: Into<RpcSession>,
{
    match session.into() {
        RpcSession::Embedded(session) => {
            run_embedded_session(session, options, in_rx, out_tx).await
        }
        RpcSession::LegacyAgent(session) => {
            run_legacy_agent_session(session, options, in_rx, out_tx).await
        }
    }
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

async fn run_legacy_agent_session(
    session: AgentSession,
    options: RpcOptions,
    mut in_rx: mpsc::Receiver<String>,
    out_tx: std::sync::mpsc::SyncSender<String>,
) -> Result<()> {
    let cx = AgentCx::for_current_or_request();
    let session_handle = Arc::clone(&session.session);
    let session = Arc::new(Mutex::new(session));
    let shared_state = Arc::new(Mutex::new(RpcSharedState::new(&options.config)));
    let is_streaming = Arc::new(AtomicBool::new(false));
    let is_compacting = Arc::new(AtomicBool::new(false));
    let abort_handle: Arc<Mutex<Option<AbortHandle>>> = Arc::new(Mutex::new(None));
    let retry_abort = Arc::new(AtomicBool::new(false));

    {
        use futures::future::BoxFuture;
        let steering_state = Arc::clone(&shared_state);
        let steering_cx = cx.clone();
        let follow_up_state = Arc::clone(&shared_state);
        let follow_up_cx = cx.clone();
        let mut guard = session
            .lock(&cx)
            .await
            .map_err(|err| Error::session(format!("session lock failed: {err}")))?;
        guard.set_queue_modes(
            options.config.steering_queue_mode(),
            options.config.follow_up_queue_mode(),
        );
        let steering_fetcher = move || -> BoxFuture<'static, Vec<Message>> {
            let steering_state = Arc::clone(&steering_state);
            let steering_cx = steering_cx.clone();
            Box::pin(async move {
                steering_state
                    .lock(&steering_cx)
                    .await
                    .map_or_else(|_| Vec::new(), |mut state| state.pop_steering())
            })
        };
        let follow_up_fetcher = move || -> BoxFuture<'static, Vec<Message>> {
            let follow_up_state = Arc::clone(&follow_up_state);
            let follow_up_cx = follow_up_cx.clone();
            Box::pin(async move {
                follow_up_state
                    .lock(&follow_up_cx)
                    .await
                    .map_or_else(|_| Vec::new(), |mut state| state.pop_follow_up())
            })
        };
        guard.agent.register_message_fetchers(
            Some(Arc::new(steering_fetcher)),
            Some(Arc::new(follow_up_fetcher)),
        );
    }

    {
        let guard = session
            .lock(&cx)
            .await
            .map_err(|err| Error::session(format!("session lock failed: {err}")))?;
        let session_guard = guard
            .session
            .lock(&cx)
            .await
            .map_err(|err| Error::session(format!("session lock failed: {err}")))?;
        let header = &session_guard.header;
        let session_event = json!({
            "type": "session",
            "version": header.version.unwrap_or(crate::session::SESSION_VERSION),
            "id": header.id,
            "cwd": header.cwd,
        });
        let _ = out_tx.send(event(&session_event));
    }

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

                let streaming_behavior =
                    match parse_streaming_behavior(parsed.get("streamingBehavior")) {
                        Ok(value) => value,
                        Err(err) => {
                            let resp = response_error_with_hints(id, "prompt", &err);
                            let _ = out_tx.send(resp);
                            continue;
                        }
                    };

                if is_streaming.load(Ordering::SeqCst) {
                    if streaming_behavior.is_none() {
                        let resp = response_error(
                            id,
                            "prompt",
                            "Agent is currently streaming; specify streamingBehavior".to_string(),
                        );
                        let _ = out_tx.send(resp);
                        continue;
                    }

                    let expanded = options.resources.expand_input(&message);
                    let queued_result = {
                        let mut state = shared_state
                            .lock(&cx)
                            .await
                            .map_err(|err| Error::session(format!("state lock failed: {err}")))?;
                        match streaming_behavior {
                            Some(StreamingBehavior::Steer) => {
                                state.push_steering(build_user_message(&expanded, &images))
                            }
                            Some(StreamingBehavior::FollowUp) => {
                                state.push_follow_up(build_user_message(&expanded, &images))
                            }
                            None => Ok(()), // Unreachable due to check above
                        }
                    };

                    match queued_result {
                        Ok(()) => {
                            let _ = out_tx.send(response_ok(id, "prompt", None));
                        }
                        Err(err) => {
                            let resp = response_error_with_hints(id, "prompt", &err);
                            let _ = out_tx.send(resp);
                        }
                    }
                    continue;
                }

                // Ack immediately.
                let _ = out_tx.send(response_ok(id, "prompt", None));

                is_streaming.store(true, Ordering::SeqCst);

                let out_tx = out_tx.clone();
                let session = Arc::clone(&session);
                let shared_state = Arc::clone(&shared_state);
                let is_streaming = Arc::clone(&is_streaming);
                let is_compacting = Arc::clone(&is_compacting);
                let abort_handle_slot = Arc::clone(&abort_handle);
                let runtime_handle = options.runtime_handle.clone();
                let retry_abort = retry_abort.clone();
                let options = options.clone();
                let expanded = options.resources.expand_input(&message);
                let prompt_cx = cx.clone();
                runtime_handle.spawn(future_with_current_cx(prompt_cx.cx().clone(), async move {
                    run_prompt_with_retry(
                        session,
                        shared_state,
                        is_streaming,
                        is_compacting,
                        abort_handle_slot,
                        out_tx,
                        retry_abort,
                        options,
                        expanded,
                        images,
                        prompt_cx,
                    )
                    .await;
                }));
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

                let expanded = options.resources.expand_input(&message);
                if is_streaming.load(Ordering::SeqCst) {
                    let result = shared_state
                        .lock(&cx)
                        .await
                        .map_err(|err| Error::session(format!("state lock failed: {err}")))?
                        .push_steering(build_user_message(&expanded, &[]));

                    match result {
                        Ok(()) => {
                            let _ = out_tx.send(response_ok(id, "steer", None));
                        }
                        Err(err) => {
                            let _ = out_tx.send(response_error_with_hints(id, "steer", &err));
                        }
                    }
                    continue;
                }

                let _ = out_tx.send(response_ok(id, "steer", None));

                is_streaming.store(true, Ordering::SeqCst);

                let out_tx = out_tx.clone();
                let session = Arc::clone(&session);
                let shared_state = Arc::clone(&shared_state);
                let is_streaming = Arc::clone(&is_streaming);
                let is_compacting = Arc::clone(&is_compacting);
                let abort_handle_slot = Arc::clone(&abort_handle);
                let retry_abort = retry_abort.clone();
                let options = options.clone();
                let expanded = expanded.clone();
                let runtime_handle = options.runtime_handle.clone();
                let prompt_cx = cx.clone();
                runtime_handle.spawn(future_with_current_cx(prompt_cx.cx().clone(), async move {
                    run_prompt_with_retry(
                        session,
                        shared_state,
                        is_streaming,
                        is_compacting,
                        abort_handle_slot,
                        out_tx,
                        retry_abort,
                        options,
                        expanded,
                        Vec::new(),
                        prompt_cx,
                    )
                    .await;
                }));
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

                let expanded = options.resources.expand_input(&message);
                if is_streaming.load(Ordering::SeqCst) {
                    let result = shared_state
                        .lock(&cx)
                        .await
                        .map_err(|err| Error::session(format!("state lock failed: {err}")))?
                        .push_follow_up(build_user_message(&expanded, &[]));

                    match result {
                        Ok(()) => {
                            let _ = out_tx.send(response_ok(id, "follow_up", None));
                        }
                        Err(err) => {
                            let _ = out_tx.send(response_error_with_hints(id, "follow_up", &err));
                        }
                    }
                    continue;
                }

                let _ = out_tx.send(response_ok(id, "follow_up", None));

                is_streaming.store(true, Ordering::SeqCst);

                let out_tx = out_tx.clone();
                let session = Arc::clone(&session);
                let shared_state = Arc::clone(&shared_state);
                let is_streaming = Arc::clone(&is_streaming);
                let is_compacting = Arc::clone(&is_compacting);
                let abort_handle_slot = Arc::clone(&abort_handle);
                let retry_abort = retry_abort.clone();
                let options = options.clone();
                let expanded = expanded.clone();
                let runtime_handle = options.runtime_handle.clone();
                let prompt_cx = cx.clone();
                runtime_handle.spawn(future_with_current_cx(prompt_cx.cx().clone(), async move {
                    run_prompt_with_retry(
                        session,
                        shared_state,
                        is_streaming,
                        is_compacting,
                        abort_handle_slot,
                        out_tx,
                        retry_abort,
                        options,
                        expanded,
                        Vec::new(),
                        prompt_cx,
                    )
                    .await;
                }));
            }

            "abort" => {
                retry_abort.store(true, Ordering::SeqCst);
                let handle = abort_handle
                    .lock(&cx)
                    .await
                    .map_err(|err| Error::session(format!("abort lock failed: {err}")))?
                    .clone();
                if let Some(handle) = handle {
                    handle.abort();
                }
                let _ = out_tx.send(response_ok(id, "abort", None));
            }

            "get_state" => {
                let snapshot = {
                    let state = shared_state
                        .lock(&cx)
                        .await
                        .map_err(|err| Error::session(format!("state lock failed: {err}")))?;
                    RpcStateSnapshot::from(&*state)
                };
                let data = {
                    let inner_session = session_handle.lock(&cx).await.map_err(|err| {
                        Error::session(format!("inner session lock failed: {err}"))
                    })?;
                    session_state(
                        &inner_session,
                        &options,
                        &snapshot,
                        is_streaming.load(Ordering::SeqCst),
                        is_compacting.load(Ordering::SeqCst),
                    )
                };
                let _ = out_tx.send(response_ok(id, "get_state", Some(data)));
            }

            "get_messages" => {
                let messages = {
                    let inner_session = session_handle.lock(&cx).await.map_err(|err| {
                        Error::session(format!("inner session lock failed: {err}"))
                    })?;
                    inner_session.linear_messages()
                };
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
// Prompt Execution
// =============================================================================

#[allow(clippy::too_many_lines)]
async fn run_prompt_with_retry(
    session: Arc<Mutex<AgentSession>>,
    shared_state: Arc<Mutex<RpcSharedState>>,
    is_streaming: Arc<AtomicBool>,
    is_compacting: Arc<AtomicBool>,
    abort_handle_slot: Arc<Mutex<Option<AbortHandle>>>,
    out_tx: std::sync::mpsc::SyncSender<String>,
    retry_abort: Arc<AtomicBool>,
    options: RpcOptions,
    message: String,
    images: Vec<ImageContent>,
    cx: AgentCx,
) {
    retry_abort.store(false, Ordering::SeqCst);
    is_streaming.store(true, Ordering::SeqCst);

    let max_retries = options.config.retry_max_retries();
    let mut retry_count: u32 = 0;
    let mut success = false;
    let mut final_error: Option<String> = None;
    let mut final_error_hints: Option<Value> = None;

    loop {
        if retry_count > 0 && cx.checkpoint().is_err() {
            final_error = Some("Retry aborted".to_string());
            final_error_hints = None;
            break;
        }

        let (abort_handle, abort_signal) = AbortHandle::new();
        if let Ok(mut guard) = OwnedMutexGuard::lock(Arc::clone(&abort_handle_slot), &cx).await {
            *guard = Some(abort_handle);
        } else {
            is_streaming.store(false, Ordering::SeqCst);
            return;
        }

        let result = {
            let mut guard = match OwnedMutexGuard::lock(Arc::clone(&session), &cx).await {
                Ok(guard) => guard,
                Err(err) => {
                    final_error = Some(format!("session lock failed: {err}"));
                    final_error_hints = None;
                    break;
                }
            };
            let event_handler = rpc_agent_event_handler(out_tx.clone());

            if images.is_empty() {
                guard
                    .run_text_with_abort(message.clone(), Some(abort_signal), event_handler)
                    .await
            } else {
                let blocks = build_prompt_content_blocks(&message, &images);
                guard
                    .run_with_content_with_abort(blocks, Some(abort_signal), event_handler)
                    .await
            }
        };

        if let Ok(mut guard) = OwnedMutexGuard::lock(Arc::clone(&abort_handle_slot), &cx).await {
            *guard = None;
        }

        match result {
            Ok(message) => {
                if matches!(message.stop_reason, StopReason::Error | StopReason::Aborted) {
                    final_error = message
                        .error_message
                        .clone()
                        .or_else(|| Some("Request error".to_string()));
                    final_error_hints = None;
                    if message.stop_reason == StopReason::Aborted {
                        break;
                    }
                    // Check if this error is retryable. Context overflow and
                    // auth failures should NOT be retried.
                    if let Some(ref err_msg) = final_error {
                        let context_window = if let Ok(guard) =
                            OwnedMutexGuard::lock(Arc::clone(&session), &cx).await
                        {
                            let runtime_provider = guard.agent.provider().name().to_string();
                            let runtime_model_id = guard.agent.provider().model_id().to_string();
                            guard.session.lock(&cx).await.map_or(None, |inner| {
                                current_or_runtime_model_entry(
                                    &inner,
                                    &runtime_provider,
                                    &runtime_model_id,
                                    &options,
                                )
                                .map(|e| e.model.context_window)
                            })
                        } else {
                            None
                        };
                        if !crate::error::is_retryable_error(
                            err_msg,
                            Some(message.usage.input),
                            context_window,
                        ) {
                            break;
                        }
                    }
                } else {
                    success = true;
                    break;
                }
            }
            Err(err) => {
                let err_str = err.to_string();
                // No usage/context_window from an Err (no response received),
                // so pass None for both — text matching alone handles it.
                if !crate::error::is_retryable_error(&err_str, None, None) {
                    final_error = Some(err_str);
                    final_error_hints = Some(error_hints_value(&err));
                    break;
                }
                final_error = Some(err_str);
                final_error_hints = Some(error_hints_value(&err));
            }
        }

        let retry_enabled = OwnedMutexGuard::lock(Arc::clone(&shared_state), &cx)
            .await
            .is_ok_and(|state| state.auto_retry_enabled);
        if !retry_enabled || retry_count >= max_retries {
            break;
        }

        retry_count += 1;
        let delay_ms = retry_delay_ms(&options.config, retry_count);
        let error_message = final_error
            .clone()
            .unwrap_or_else(|| "Request error".to_string());
        let _ = out_tx.send(event(&json!({
            "type": "auto_retry_start",
            "attempt": retry_count,
            "maxAttempts": max_retries,
            "delayMs": delay_ms,
            "errorMessage": error_message,
        })));

        let delay = Duration::from_millis(delay_ms as u64);
        let start = std::time::Instant::now();
        let mut retry_cancelled = false;
        while start.elapsed() < delay {
            if retry_abort.load(Ordering::SeqCst) {
                retry_cancelled = true;
                break;
            }
            if cx.checkpoint().is_err() {
                retry_cancelled = true;
                break;
            }
            let now = cx
                .cx()
                .timer_driver()
                .map_or_else(wall_now, |timer| timer.now());
            sleep(now, Duration::from_millis(50)).await;
        }

        if retry_cancelled || retry_abort.load(Ordering::SeqCst) {
            final_error = Some("Retry aborted".to_string());
            break;
        }

        // Revert the failed user message before retrying to prevent context duplication.
        if let Ok(mut guard) = OwnedMutexGuard::lock(Arc::clone(&session), &cx).await {
            let _ = guard.revert_last_user_message().await;
        }
    }

    if retry_count > 0 {
        let _ = out_tx.send(event(&json!({
            "type": "auto_retry_end",
            "success": success,
            "attempt": retry_count,
            "finalError": if success { Value::Null } else { json!(final_error.clone()) },
        })));
    }

    is_streaming.store(false, Ordering::SeqCst);

    if !success {
        if let Some(err) = final_error {
            let mut payload = json!({
                "type": "agent_end",
                "messages": [],
                "error": err
            });
            if let Some(hints) = final_error_hints {
                payload["errorHints"] = hints;
            }
            let _ = out_tx.send(event(&payload));
        }
        return;
    }

    let auto_compaction_enabled = OwnedMutexGuard::lock(Arc::clone(&shared_state), &cx)
        .await
        .is_ok_and(|state| state.auto_compaction_enabled);
    if auto_compaction_enabled {
        maybe_auto_compact(session, options, is_compacting, out_tx).await;
    }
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
    data["isStreaming"] = Value::Bool(false);
    data["isCompacting"] = Value::Bool(false);
    data["pendingMessageCount"] = Value::from(0);
    data["workspace"] = data["workspace"].clone();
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

fn retry_delay_ms(config: &Config, attempt: u32) -> u32 {
    let base = u64::from(config.retry_base_delay_ms());
    let max = u64::from(config.retry_max_delay_ms());
    let shift = attempt.saturating_sub(1);
    let multiplier = 1u64.checked_shl(shift).unwrap_or(u64::MAX);
    let delay = base.saturating_mul(multiplier).min(max);
    u32::try_from(delay).unwrap_or(u32::MAX)
}

#[cfg(test)]
mod retry_tests {
    use super::*;
    use crate::agent::{Agent, AgentConfig, AgentSession};
    use crate::model::{AssistantMessage, Usage};
    use crate::provider::Provider;
    use crate::resources::ResourceLoader;
    use crate::session::Session;
    use crate::tools::ToolRegistry;
    use async_trait::async_trait;
    use futures::stream;
    use std::pin::Pin;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[derive(Debug)]
    struct FlakyProvider {
        calls: AtomicUsize,
    }

    impl FlakyProvider {
        const fn new() -> Self {
            Self {
                calls: AtomicUsize::new(0),
            }
        }
    }

    #[async_trait]
    #[allow(clippy::unnecessary_literal_bound)]
    impl Provider for FlakyProvider {
        fn name(&self) -> &str {
            "test-provider"
        }

        fn api(&self) -> &str {
            "test-api"
        }

        fn model_id(&self) -> &str {
            "test-model"
        }

        async fn stream(
            &self,
            _context: &crate::provider::Context<'_>,
            _options: &crate::provider::StreamOptions,
        ) -> crate::error::Result<
            Pin<
                Box<
                    dyn futures::Stream<Item = crate::error::Result<crate::model::StreamEvent>>
                        + Send,
                >,
            >,
        > {
            let call = self.calls.fetch_add(1, Ordering::SeqCst);

            let mut partial = AssistantMessage {
                content: Vec::new(),
                api: self.api().to_string(),
                provider: self.name().to_string(),
                model: self.model_id().to_string(),
                usage: Usage::default(),
                stop_reason: StopReason::Stop,
                error_message: None,
                timestamp: 0,
            };

            let events = if call == 0 {
                // First call fails with an explicit error event.
                partial.stop_reason = StopReason::Error;
                partial.error_message = Some("server error".to_string());
                vec![
                    Ok(crate::model::StreamEvent::Start {
                        partial: partial.clone(),
                    }),
                    Ok(crate::model::StreamEvent::Error {
                        reason: StopReason::Error,
                        error: partial,
                    }),
                ]
            } else {
                // Second call succeeds.
                vec![
                    Ok(crate::model::StreamEvent::Start {
                        partial: partial.clone(),
                    }),
                    Ok(crate::model::StreamEvent::Done {
                        reason: StopReason::Stop,
                        message: partial,
                    }),
                ]
            };

            Ok(Box::pin(stream::iter(events)))
        }
    }

    #[derive(Debug)]
    struct AlwaysErrorProvider;

    #[async_trait]
    #[allow(clippy::unnecessary_literal_bound)]
    impl Provider for AlwaysErrorProvider {
        fn name(&self) -> &str {
            "test-provider"
        }

        fn api(&self) -> &str {
            "test-api"
        }

        fn model_id(&self) -> &str {
            "test-model"
        }

        async fn stream(
            &self,
            _context: &crate::provider::Context<'_>,
            _options: &crate::provider::StreamOptions,
        ) -> crate::error::Result<
            Pin<
                Box<
                    dyn futures::Stream<Item = crate::error::Result<crate::model::StreamEvent>>
                        + Send,
                >,
            >,
        > {
            let mut partial = AssistantMessage {
                content: Vec::new(),
                api: self.api().to_string(),
                provider: self.name().to_string(),
                model: self.model_id().to_string(),
                usage: Usage::default(),
                stop_reason: StopReason::Error,
                error_message: Some("server error".to_string()),
                timestamp: 0,
            };

            let events = vec![
                Ok(crate::model::StreamEvent::Start {
                    partial: partial.clone(),
                }),
                Ok(crate::model::StreamEvent::Error {
                    reason: StopReason::Error,
                    error: {
                        partial.stop_reason = StopReason::Error;
                        partial
                    },
                }),
            ];

            Ok(Box::pin(stream::iter(events)))
        }
    }

    #[test]
    fn rpc_auto_retry_retries_then_succeeds() {
        let runtime = asupersync::runtime::RuntimeBuilder::new()
            .blocking_threads(1, 8)
            .build()
            .expect("runtime build");
        let runtime_handle = runtime.handle();

        runtime.block_on(async move {
            let provider = Arc::new(FlakyProvider::new());
            let tools = ToolRegistry::empty();
            let agent = Agent::new(provider, tools, AgentConfig::default());
            let inner_session = Arc::new(Mutex::new(Session::in_memory()));
            let agent_session = AgentSession::new(
                agent,
                inner_session,
                false,
                crate::compaction::ResolvedCompactionSettings::default(),
            );

            let session = Arc::new(Mutex::new(agent_session));

            let mut config = Config::default();
            config.retry = Some(crate::config::RetrySettings {
                enabled: Some(true),
                max_retries: Some(1),
                base_delay_ms: Some(1),
                max_delay_ms: Some(1),
            });

            let mut shared = RpcSharedState::new(&config);
            shared.auto_compaction_enabled = false;
            let shared_state = Arc::new(Mutex::new(shared));

            let is_streaming = Arc::new(AtomicBool::new(false));
            let is_compacting = Arc::new(AtomicBool::new(false));
            let abort_handle_slot: Arc<Mutex<Option<AbortHandle>>> = Arc::new(Mutex::new(None));
            let retry_abort = Arc::new(AtomicBool::new(false));
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);

            let options = RpcOptions {
                config,
                resources: ResourceLoader::empty(false),
                runtime_model: None,
                runtime_handle,
            };

            run_prompt_with_retry(
                session,
                shared_state,
                is_streaming,
                is_compacting,
                abort_handle_slot,
                out_tx,
                retry_abort,
                options,
                "hello".to_string(),
                Vec::new(),
                AgentCx::for_request(),
            )
            .await;

            let mut saw_retry_start = false;
            let mut saw_retry_end_success = false;

            for line in out_rx.try_iter() {
                let Ok(value) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let Some(kind) = value.get("type").and_then(Value::as_str) else {
                    continue;
                };
                match kind {
                    "auto_retry_start" => {
                        saw_retry_start = true;
                    }
                    "auto_retry_end"
                        if value.get("success").and_then(Value::as_bool) == Some(true) =>
                    {
                        saw_retry_end_success = true;
                    }
                    _ => {}
                }
            }

            assert!(saw_retry_start, "missing auto_retry_start event");
            assert!(
                saw_retry_end_success,
                "missing successful auto_retry_end event"
            );
        });
    }

    #[test]
    fn rpc_retry_cancellation_emits_ordered_retry_timeline() {
        let runtime = asupersync::runtime::RuntimeBuilder::new()
            .blocking_threads(1, 8)
            .build()
            .expect("runtime build");
        let runtime_handle = runtime.handle();

        runtime.block_on(async move {
            let provider = Arc::new(AlwaysErrorProvider);
            let tools = ToolRegistry::empty();
            let agent = Agent::new(provider, tools, AgentConfig::default());
            let inner_session = Arc::new(Mutex::new(Session::in_memory()));
            let agent_session = AgentSession::new(
                agent,
                inner_session,
                false,
                crate::compaction::ResolvedCompactionSettings::default(),
            );

            let session = Arc::new(Mutex::new(agent_session));

            let mut config = Config::default();
            config.retry = Some(crate::config::RetrySettings {
                enabled: Some(true),
                max_retries: Some(3),
                base_delay_ms: Some(100),
                max_delay_ms: Some(100),
            });

            let mut shared = RpcSharedState::new(&config);
            shared.auto_compaction_enabled = false;
            let shared_state = Arc::new(Mutex::new(shared));

            let is_streaming = Arc::new(AtomicBool::new(false));
            let is_compacting = Arc::new(AtomicBool::new(false));
            let abort_handle_slot: Arc<Mutex<Option<AbortHandle>>> = Arc::new(Mutex::new(None));
            let retry_abort = Arc::new(AtomicBool::new(false));
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);

            let options = RpcOptions {
                config,
                resources: ResourceLoader::empty(false),
                runtime_model: None,
                runtime_handle,
            };

            let retry_abort_for_thread = Arc::clone(&retry_abort);
            let abort_thread = std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(10));
                retry_abort_for_thread.store(true, Ordering::SeqCst);
            });

            run_prompt_with_retry(
                session,
                shared_state,
                is_streaming,
                is_compacting,
                abort_handle_slot,
                out_tx,
                retry_abort,
                options,
                "hello".to_string(),
                Vec::new(),
                AgentCx::for_request(),
            )
            .await;
            abort_thread.join().expect("abort thread join");

            let mut timeline = Vec::new();
            let mut last_agent_end_error = None::<String>;

            for line in out_rx.try_iter() {
                let Ok(value) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let Some(kind) = value.get("type").and_then(Value::as_str) else {
                    continue;
                };
                timeline.push(kind.to_string());
                if kind == "agent_end" {
                    last_agent_end_error = value
                        .get("error")
                        .and_then(Value::as_str)
                        .map(str::to_string);
                }
            }

            let retry_start_idx = timeline
                .iter()
                .position(|kind| kind == "auto_retry_start")
                .expect("missing auto_retry_start");
            let retry_end_idx = timeline
                .iter()
                .position(|kind| kind == "auto_retry_end")
                .expect("missing auto_retry_end");
            let agent_end_idx = timeline
                .iter()
                .rposition(|kind| kind == "agent_end")
                .expect("missing agent_end");

            assert!(
                retry_start_idx < retry_end_idx && retry_end_idx < agent_end_idx,
                "unexpected retry timeline ordering: {timeline:?}"
            );
            assert_eq!(
                last_agent_end_error.as_deref(),
                Some("Retry aborted"),
                "expected retry-abort terminal error, timeline: {timeline:?}"
            );
        });
    }

    #[test]
    fn rpc_cancelled_agent_cx_aborts_retry_timeline() {
        let runtime = asupersync::runtime::RuntimeBuilder::new()
            .blocking_threads(1, 8)
            .build()
            .expect("runtime build");
        let runtime_handle = runtime.handle();

        runtime.block_on(async move {
            let provider = Arc::new(AlwaysErrorProvider);
            let tools = ToolRegistry::empty();
            let agent = Agent::new(provider, tools, AgentConfig::default());
            let inner_session = Arc::new(Mutex::new(Session::in_memory()));
            let agent_session = AgentSession::new(
                agent,
                inner_session,
                false,
                crate::compaction::ResolvedCompactionSettings::default(),
            );

            let session = Arc::new(Mutex::new(agent_session));

            let mut config = Config::default();
            config.retry = Some(crate::config::RetrySettings {
                enabled: Some(true),
                max_retries: Some(3),
                base_delay_ms: Some(100),
                max_delay_ms: Some(100),
            });

            let mut shared = RpcSharedState::new(&config);
            shared.auto_compaction_enabled = false;
            let shared_state = Arc::new(Mutex::new(shared));

            let is_streaming = Arc::new(AtomicBool::new(false));
            let is_compacting = Arc::new(AtomicBool::new(false));
            let abort_handle_slot: Arc<Mutex<Option<AbortHandle>>> = Arc::new(Mutex::new(None));
            let retry_abort = Arc::new(AtomicBool::new(false));
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);

            let options = RpcOptions {
                config,
                resources: ResourceLoader::empty(false),
                runtime_model: None,
                runtime_handle,
            };

            let retry_cx = asupersync::Cx::for_testing();
            let cancel_cx = retry_cx.clone();
            let cancel_thread = std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(10));
                cancel_cx.set_cancel_requested(true);
            });

            run_prompt_with_retry(
                session,
                shared_state,
                is_streaming,
                is_compacting,
                abort_handle_slot,
                out_tx,
                retry_abort,
                options,
                "hello".to_string(),
                Vec::new(),
                AgentCx::from_cx(retry_cx),
            )
            .await;
            cancel_thread.join().expect("cancel thread join");

            let mut timeline = Vec::new();
            let mut last_agent_end_error = None::<String>;

            for line in out_rx.try_iter() {
                let Ok(value) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let Some(kind) = value.get("type").and_then(Value::as_str) else {
                    continue;
                };
                timeline.push(kind.to_string());
                if kind == "agent_end" {
                    last_agent_end_error = value
                        .get("error")
                        .and_then(Value::as_str)
                        .map(str::to_string);
                }
            }

            let retry_start_idx = timeline
                .iter()
                .position(|kind| kind == "auto_retry_start")
                .expect("missing auto_retry_start");
            let retry_end_idx = timeline
                .iter()
                .position(|kind| kind == "auto_retry_end")
                .expect("missing auto_retry_end");
            let agent_end_idx = timeline
                .iter()
                .rposition(|kind| kind == "agent_end")
                .expect("missing agent_end");

            assert!(
                retry_start_idx < retry_end_idx && retry_end_idx < agent_end_idx,
                "unexpected retry timeline ordering: {timeline:?}"
            );
            assert_eq!(
                last_agent_end_error.as_deref(),
                Some("Retry aborted"),
                "expected retry-abort terminal error, timeline: {timeline:?}"
            );
        });
    }

    #[test]
    fn rpc_prompt_command_inherits_cancelled_context_from_run() {
        let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
            .build()
            .expect("runtime build");
        let runtime_handle = runtime.handle();

        runtime.block_on(async move {
            let provider = Arc::new(AlwaysErrorProvider);
            let tools = ToolRegistry::empty();
            let agent = Agent::new(provider, tools, AgentConfig::default());
            let agent_session = AgentSession::new(
                agent,
                Arc::new(asupersync::sync::Mutex::new(Session::in_memory())),
                false,
                crate::compaction::ResolvedCompactionSettings::default(),
            );

            let mut config = Config::default();
            config.retry = Some(crate::config::RetrySettings {
                enabled: Some(true),
                max_retries: Some(10),
                base_delay_ms: Some(100),
                max_delay_ms: Some(100),
            });

            let options = RpcOptions {
                config,
                resources: ResourceLoader::empty(false),
                runtime_model: None,
                runtime_handle,
            };

            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            let out_rx = Arc::new(std::sync::Mutex::new(out_rx));

            let ambient_cx = asupersync::Cx::for_testing();
            let cancel_cx = ambient_cx.clone();
            let _current = asupersync::Cx::set_current(Some(ambient_cx));

            let client_out_rx = Arc::clone(&out_rx);
            let client = async move {
                let send_cx = asupersync::Cx::for_testing();
                in_tx
                    .send(
                        &send_cx,
                        r#"{"id":"1","type":"prompt","message":"hello"}"#.to_string(),
                    )
                    .await
                    .expect("send prompt command");

                let ack_wait = async {
                    loop {
                        let recv_result = {
                            let rx = client_out_rx.lock().expect("lock rpc output receiver");
                            rx.try_recv()
                        };

                        match recv_result {
                            Ok(line) => {
                                let value: Value =
                                    serde_json::from_str(&line).expect("parse rpc output");
                                if value.get("type").and_then(Value::as_str) == Some("response") {
                                    break value;
                                }
                            }
                            Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                                panic!("prompt(cancel-inherit): output channel disconnected")
                            }
                            Err(std::sync::mpsc::TryRecvError::Empty) => {
                                asupersync::time::sleep(
                                    asupersync::time::wall_now(),
                                    Duration::from_millis(5),
                                )
                                .await;
                            }
                        }
                    }
                };
                futures::pin_mut!(ack_wait);
                let ack = asupersync::time::timeout(
                    asupersync::time::wall_now(),
                    Duration::from_secs(1),
                    ack_wait,
                )
                .await;
                let ack = ack.expect("prompt acknowledgement");
                assert_eq!(ack["command"], "prompt");
                assert_eq!(ack["success"], true, "prompt should be accepted: {ack}");

                let cancel_thread = std::thread::spawn(move || {
                    std::thread::sleep(Duration::from_millis(20));
                    cancel_cx.set_cancel_requested(true);
                });

                let retry_abort_wait = async {
                    let mut timeline = Vec::new();
                    loop {
                        let recv_result = {
                            let rx = client_out_rx.lock().expect("lock rpc output receiver");
                            rx.try_recv()
                        };

                        match recv_result {
                            Ok(line) => {
                                let value: Value =
                                    serde_json::from_str(&line).expect("parse rpc output");
                                let Some(kind) = value.get("type").and_then(Value::as_str) else {
                                    continue;
                                };
                                timeline.push(kind.to_string());
                                if kind == "agent_end" {
                                    let agent_end_error = value
                                        .get("error")
                                        .and_then(Value::as_str)
                                        .map(str::to_string);
                                    if agent_end_error.as_deref() == Some("Retry aborted") {
                                        break (timeline, agent_end_error);
                                    }
                                }
                            }
                            Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                                panic!("prompt(cancel-inherit): output channel disconnected")
                            }
                            Err(std::sync::mpsc::TryRecvError::Empty) => {
                                asupersync::time::sleep(
                                    asupersync::time::wall_now(),
                                    Duration::from_millis(5),
                                )
                                .await;
                            }
                        }
                    }
                };
                futures::pin_mut!(retry_abort_wait);
                let (timeline, last_agent_end_error) = asupersync::time::timeout(
                    asupersync::time::wall_now(),
                    Duration::from_secs(1),
                    retry_abort_wait,
                )
                .await
                .expect("cancelled prompt should finish before timeout");

                cancel_thread.join().expect("cancel thread join");
                let retry_start_idx = timeline
                    .iter()
                    .position(|kind| kind == "auto_retry_start")
                    .expect("missing auto_retry_start");
                let retry_end_idx = timeline
                    .iter()
                    .position(|kind| kind == "auto_retry_end")
                    .expect("missing auto_retry_end");
                let agent_end_idx = timeline
                    .iter()
                    .rposition(|kind| kind == "agent_end")
                    .expect("missing agent_end");
                assert!(
                    retry_start_idx < retry_end_idx && retry_end_idx < agent_end_idx,
                    "unexpected retry timeline ordering: {timeline:?}"
                );
                assert_eq!(
                    last_agent_end_error.as_deref(),
                    Some("Retry aborted"),
                    "expected retry-abort terminal error, timeline: {timeline:?}"
                );

                drop(in_tx);
            };

            let (server_result, ()) =
                futures::future::join(run(agent_session, options, in_rx, out_tx), client).await;
            assert!(server_result.is_ok(), "rpc server error: {server_result:?}");
        });
    }
}

fn should_auto_compact(tokens_before: u64, context_window: u32, reserve_tokens: u32) -> bool {
    let reserve = u64::from(reserve_tokens);
    let window = u64::from(context_window);
    tokens_before > window.saturating_sub(reserve)
}

#[allow(clippy::too_many_lines)]
async fn maybe_auto_compact(
    session: Arc<Mutex<AgentSession>>,
    options: RpcOptions,
    is_compacting: Arc<AtomicBool>,
    out_tx: std::sync::mpsc::SyncSender<String>,
) {
    let cx = AgentCx::for_current_or_request();
    let (path_entries, context_window, reserve_tokens, settings) = {
        let Ok(guard) = session.lock(cx.cx()).await else {
            return;
        };
        let (path_entries, context_window) = {
            let runtime_provider = guard.agent.provider().name().to_string();
            let runtime_model_id = guard.agent.provider().model_id().to_string();
            let Ok(mut inner_session) = guard.session.lock(cx.cx()).await else {
                return;
            };
            inner_session.ensure_entry_ids();
            let Some(entry) = current_or_runtime_model_entry(
                &inner_session,
                &runtime_provider,
                &runtime_model_id,
                &options,
            ) else {
                return;
            };
            let path_entries = inner_session
                .linear_entries()
                .into_iter()
                .cloned()
                .collect::<Vec<_>>();
            (path_entries, entry.model.context_window)
        };

        let reserve_tokens = options.config.compaction_reserve_tokens();
        let settings = ResolvedCompactionSettings {
            enabled: true,
            reserve_tokens,
            keep_recent_tokens: options.config.compaction_keep_recent_tokens(),
            ..Default::default()
        };

        (path_entries, context_window, reserve_tokens, settings)
    };

    let Some(prep) = prepare_compaction(&path_entries, settings) else {
        return;
    };
    if !should_auto_compact(prep.tokens_before, context_window, reserve_tokens) {
        return;
    }

    let _ = out_tx.send(event(&json!({
        "type": "auto_compaction_start",
        "reason": "threshold",
    })));
    is_compacting.store(true, Ordering::SeqCst);

    let (provider, key) = {
        let Ok(guard) = session.lock(cx.cx()).await else {
            is_compacting.store(false, Ordering::SeqCst);
            return;
        };
        let Some(key) = guard.agent.stream_options().api_key.clone() else {
            is_compacting.store(false, Ordering::SeqCst);
            let _ = out_tx.send(event(&json!({
                "type": "auto_compaction_end",
                "result": Value::Null,
                "aborted": false,
                "willRetry": false,
                "errorMessage": "Missing API key for compaction",
            })));
            return;
        };
        (guard.agent.provider(), key)
    };

    let result = compact(prep, provider, &key, None).await;
    is_compacting.store(false, Ordering::SeqCst);

    match result {
        Ok(result) => {
            let details_value = match compaction_details_to_value(&result.details) {
                Ok(value) => value,
                Err(err) => {
                    let _ = out_tx.send(event(&json!({
                        "type": "auto_compaction_end",
                        "result": Value::Null,
                        "aborted": false,
                        "willRetry": false,
                        "errorMessage": err.to_string(),
                    })));
                    return;
                }
            };

            let Ok(mut guard) = session.lock(cx.cx()).await else {
                return;
            };
            let messages = {
                let Ok(mut inner_session) = guard.session.lock(cx.cx()).await else {
                    return;
                };
                inner_session.append_compaction(
                    result.summary.clone(),
                    result.first_kept_entry_id.clone(),
                    result.tokens_before,
                    Some(details_value.clone()),
                    None,
                );
                inner_session.linear_messages()
            };
            let _ = guard.persist_session().await;
            guard.agent.replace_messages(messages);
            drop(guard);

            let _ = out_tx.send(event(&json!({
                "type": "auto_compaction_end",
                "result": {
                    "summary": result.summary,
                    "firstKeptEntryId": result.first_kept_entry_id,
                    "tokensBefore": result.tokens_before,
                    "details": details_value,
                },
                "aborted": false,
                "willRetry": false,
            })));
        }
        Err(err) => {
            let _ = out_tx.send(event(&json!({
                "type": "auto_compaction_end",
                "result": Value::Null,
                "aborted": false,
                "willRetry": false,
                "errorMessage": err.to_string(),
            })));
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

fn session_state(
    session: &crate::session::Session,
    options: &RpcOptions,
    snapshot: &RpcStateSnapshot,
    is_streaming: bool,
    is_compacting: bool,
) -> Value {
    let model = runtime_model_entry(options).map(rpc_model_from_entry);

    let message_count = session.linear_messages().len();

    let session_name = session.linear_entries().iter().rev().find_map(|entry| {
        let crate::session::SessionEntry::SessionInfo(info) = entry else {
            return None;
        };
        info.name.clone()
    });

    let mut state = serde_json::Map::new();
    state.insert("model".to_string(), model.unwrap_or(Value::Null));
    state.insert(
        "thinkingLevel".to_string(),
        Value::String(
            session
                .header
                .thinking_level
                .clone()
                .unwrap_or_else(|| "off".to_string()),
        ),
    );
    state.insert("isStreaming".to_string(), Value::Bool(is_streaming));
    state.insert("isCompacting".to_string(), Value::Bool(is_compacting));
    state.insert(
        "sessionFile".to_string(),
        session
            .path
            .as_ref()
            .map_or(Value::Null, |p| Value::String(p.display().to_string())),
    );
    state.insert(
        "sessionId".to_string(),
        Value::String(session.header.id.clone()),
    );
    state.insert(
        "workspace".to_string(),
        Value::String(session.header.cwd.clone()),
    );
    state.insert(
        "sessionName".to_string(),
        session_name.map_or(Value::Null, Value::String),
    );
    state.insert(
        "messageCount".to_string(),
        Value::Number(message_count.into()),
    );
    state.insert(
        "pendingMessageCount".to_string(),
        Value::Number(snapshot.pending_count().into()),
    );
    state.insert(
        "durabilityMode".to_string(),
        Value::String(session.autosave_durability_mode().as_str().to_string()),
    );
    Value::Object(state)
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

fn current_or_runtime_model_entry<'a>(
    _session: &crate::session::Session,
    _runtime_provider: &str,
    _runtime_model_id: &str,
    options: &'a RpcOptions,
) -> Option<&'a ModelEntry> {
    runtime_model_entry(options)
}

fn extract_user_text(content: &crate::model::UserContent) -> Option<String> {
    match content {
        crate::model::UserContent::Text(text) => Some(text.clone()),
        crate::model::UserContent::Blocks(blocks) => blocks.iter().find_map(|b| {
            if let ContentBlock::Text(t) = b {
                Some(t.text.clone())
            } else {
                None
            }
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{
        AssistantMessage, ContentBlock, ImageContent, StopReason, TextContent, Usage, UserContent,
        UserMessage,
    };
    use crate::provider::{InputType, Model, ModelCost, Provider};
    use crate::resources::ResourceLoader;
    use crate::session::Session;
    use crate::tools::ToolRegistry;
    use async_trait::async_trait;
    use futures::stream;
    use serde_json::json;
    use std::collections::HashMap;
    use std::pin::Pin;
    use std::sync::mpsc::{Receiver, TryRecvError};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    // -----------------------------------------------------------------------
    // Helper builders
    // -----------------------------------------------------------------------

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

    #[derive(Debug)]
    struct NoopProvider;

    #[async_trait]
    #[allow(clippy::unnecessary_literal_bound)]
    impl Provider for NoopProvider {
        fn name(&self) -> &str {
            "test-provider"
        }

        fn api(&self) -> &str {
            "test-api"
        }

        fn model_id(&self) -> &str {
            "test-model"
        }

        async fn stream(
            &self,
            _context: &crate::provider::Context<'_>,
            _options: &crate::provider::StreamOptions,
        ) -> crate::error::Result<
            Pin<
                Box<
                    dyn futures::Stream<Item = crate::error::Result<crate::model::StreamEvent>>
                        + Send,
                >,
            >,
        > {
            let message = AssistantMessage {
                content: Vec::new(),
                api: self.api().to_string(),
                provider: self.name().to_string(),
                model: self.model_id().to_string(),
                usage: Usage::default(),
                stop_reason: StopReason::Stop,
                error_message: None,
                timestamp: 0,
            };
            Ok(Box::pin(stream::iter(vec![
                Ok(crate::model::StreamEvent::Start {
                    partial: message.clone(),
                }),
                Ok(crate::model::StreamEvent::Done {
                    reason: StopReason::Stop,
                    message,
                }),
            ])))
        }
    }

    #[derive(Default)]
    struct RpcDeadlineProbeState {
        calls: std::sync::atomic::AtomicUsize,
        observed_deadlines: Mutex<Vec<Option<asupersync::Time>>>,
    }

    struct RpcDeadlineProbeProvider {
        state: Arc<RpcDeadlineProbeState>,
    }

    impl RpcDeadlineProbeProvider {
        fn assistant_message(&self) -> AssistantMessage {
            AssistantMessage {
                content: Vec::new(),
                api: self.api().to_string(),
                provider: self.name().to_string(),
                model: self.model_id().to_string(),
                usage: Usage::default(),
                stop_reason: StopReason::Stop,
                error_message: None,
                timestamp: 0,
            }
        }
    }

    #[async_trait]
    #[allow(clippy::unnecessary_literal_bound)]
    impl Provider for RpcDeadlineProbeProvider {
        fn name(&self) -> &str {
            "deadline-probe"
        }

        fn api(&self) -> &str {
            "deadline-probe"
        }

        fn model_id(&self) -> &str {
            "deadline-probe-model"
        }

        async fn stream(
            &self,
            _context: &crate::provider::Context<'_>,
            _options: &crate::provider::StreamOptions,
        ) -> crate::error::Result<
            Pin<
                Box<
                    dyn futures::Stream<Item = crate::error::Result<crate::model::StreamEvent>>
                        + Send,
                >,
            >,
        > {
            self.state.calls.fetch_add(1, Ordering::SeqCst);
            let deadline = asupersync::Cx::current().and_then(|cx| cx.budget().deadline);
            self.state
                .observed_deadlines
                .lock()
                .expect("lock rpc deadline probe")
                .push(deadline);

            let message = self.assistant_message();
            Ok(Box::pin(stream::iter(vec![
                Ok(crate::model::StreamEvent::Start {
                    partial: message.clone(),
                }),
                Ok(crate::model::StreamEvent::Done {
                    reason: StopReason::Stop,
                    message,
                }),
            ])))
        }
    }

    fn build_test_agent_session_with_provider(
        session: Session,
        provider: Arc<dyn Provider>,
    ) -> AgentSession {
        let tools = ToolRegistry::empty();
        let agent = crate::agent::Agent::new(provider, tools, crate::agent::AgentConfig::default());
        let session = Arc::new(asupersync::sync::Mutex::new(session));
        AgentSession::new(
            agent,
            session,
            false,
            crate::compaction::ResolvedCompactionSettings::default(),
        )
    }

    fn build_test_agent_session(session: Session) -> AgentSession {
        let provider: Arc<dyn Provider> = Arc::new(NoopProvider);
        build_test_agent_session_with_provider(session, provider)
    }

    fn build_test_rpc_options(handle: &asupersync::runtime::RuntimeHandle) -> RpcOptions {
        RpcOptions {
            config: Config::default(),
            resources: ResourceLoader::empty(false),
            runtime_model: None,
            runtime_handle: handle.clone(),
        }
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

    fn assert_ok(resp: &Value, command: &str) {
        assert_eq!(resp["type"], "response", "response type for {command}");
        assert_eq!(resp["command"], command);
        assert_eq!(resp["success"], true, "success for {command}: {resp}");
    }

    fn assert_err(resp: &Value, command: &str) {
        assert_eq!(resp["type"], "response", "response type for {command}");
        assert_eq!(resp["command"], command);
        assert_eq!(
            resp["success"], false,
            "expected error for {command}: {resp}"
        );
    }

    // -----------------------------------------------------------------------
    // parse_streaming_behavior
    // -----------------------------------------------------------------------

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

    // -----------------------------------------------------------------------
    // normalize_command_type
    // -----------------------------------------------------------------------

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

    // -----------------------------------------------------------------------
    // build_user_message
    // -----------------------------------------------------------------------

    #[test]
    fn build_user_message_text_only() {
        let msg = build_user_message("hello", &[]);
        match msg {
            Message::User(UserMessage {
                content: UserContent::Text(text),
                ..
            }) => assert_eq!(text, "hello"),
            other => unreachable!("expected different match, got: {other:?}"),
        }
    }

    #[test]
    fn build_user_message_with_images() {
        let images = vec![ImageContent {
            data: "base64data".to_string(),
            mime_type: "image/png".to_string(),
        }];
        let msg = build_user_message("look at this", &images);
        match msg {
            Message::User(UserMessage {
                content: UserContent::Blocks(blocks),
                ..
            }) => {
                assert_eq!(blocks.len(), 2);
                assert!(matches!(&blocks[0], ContentBlock::Text(_)));
                assert!(matches!(&blocks[1], ContentBlock::Image(_)));
            }
            other => unreachable!("expected different match, got: {other:?}"),
        }
    }

    #[test]
    fn build_user_message_image_only_omits_empty_text_block() {
        let images = vec![ImageContent {
            data: "base64data".to_string(),
            mime_type: "image/png".to_string(),
        }];
        let msg = build_user_message("", &images);
        match msg {
            Message::User(UserMessage {
                content: UserContent::Blocks(blocks),
                ..
            }) => {
                assert_eq!(blocks.len(), 1);
                assert!(matches!(&blocks[0], ContentBlock::Image(_)));
            }
            other => unreachable!("expected different match, got: {other:?}"),
        }
    }

    #[test]
    fn rpc_follow_up_command_is_accepted() {
        let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
            .build()
            .expect("build test runtime");
        let handle = runtime.handle();

        runtime.block_on(async move {
            let agent_session = build_test_agent_session(Session::in_memory());
            let options = build_test_rpc_options(&handle);
            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            let out_rx = Arc::new(Mutex::new(out_rx));

            let server =
                handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

            let response = send_recv(
                &in_tx,
                &out_rx,
                r#"{"id":"1","type":"follow_up","message":"hello"}"#,
                "follow_up(headless)",
            )
            .await;
            assert_ok(&response, "follow_up");

            drop(in_tx);
            let result = server.await;
            assert!(result.is_ok(), "rpc server error: {result:?}");
        });
    }

    #[test]
    fn rpc_follow_up_is_not_pushed_into_steering_queue() {
        let config = Config::default();
        let mut state = RpcSharedState::new(&config);
        state
            .push_follow_up(build_user_message("follow up", &[]))
            .expect("queue follow_up");

        let steering = state.pop_steering();
        assert!(
            steering.is_empty(),
            "follow_up should not land in steering queue"
        );

        let follow_up = state.pop_follow_up();
        assert_eq!(follow_up.len(), 1);
        match &follow_up[0] {
            Message::User(UserMessage {
                content: UserContent::Text(text),
                ..
            }) => assert_eq!(text, "follow up"),
            other => panic!("expected user text message, got {other:?}"),
        }
    }

    #[test]
    fn rpc_emits_session_header_before_processing_commands() {
        let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
            .build()
            .expect("build test runtime");
        let handle = runtime.handle();

        runtime.block_on(async move {
            let agent_session = build_test_agent_session(Session::in_memory_linear(
                "/tmp/workspace",
                "session-header",
            ));
            let options = build_test_rpc_options(&handle);
            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            let out_rx = Arc::new(Mutex::new(out_rx));

            let server =
                handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

            let first_event = recv_any_event(&out_rx, "session header").await;
            assert_eq!(first_event["type"], "session");
            assert_eq!(first_event["version"], 3);
            assert_eq!(first_event["id"], "session-header");
            assert_eq!(first_event["cwd"], "/tmp/workspace");

            drop(in_tx);
            let result = server.await;
            assert!(result.is_ok(), "rpc server error: {result:?}");
        });
    }

    #[test]
    fn rpc_prompt_with_leading_slash_is_treated_as_normal_prompt() {
        let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
            .build()
            .expect("build test runtime");
        let handle = runtime.handle();

        runtime.block_on(async move {
            let agent_session = build_test_agent_session(Session::in_memory());
            let options = build_test_rpc_options(&handle);
            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            let out_rx = Arc::new(Mutex::new(out_rx));

            let server =
                handle.spawn(async move { run(agent_session, options, in_rx, out_tx).await });

            let response = send_recv(
                &in_tx,
                &out_rx,
                r#"{"id":"1","type":"prompt","message":"/not-a-command"}"#,
                "prompt(leading-slash)",
            )
            .await;
            assert_ok(&response, "prompt");

            drop(in_tx);
            let result = server.await;
            assert!(result.is_ok(), "rpc server error: {result:?}");
        });
    }

    // -----------------------------------------------------------------------
    // try_send_line_with_backpressure
    // -----------------------------------------------------------------------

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
    fn try_send_line_with_backpressure_preserves_large_payload() {
        let (tx, mut rx) = mpsc::channel::<String>(1);
        tx.try_send("busy".to_string())
            .expect("seed initial busy slot");

        let large = "x".repeat(256 * 1024);
        let large_for_thread = large.clone();
        let recv_handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            let deadline = Instant::now() + Duration::from_millis(500);
            let mut received = Vec::new();
            while received.len() < 2 && Instant::now() < deadline {
                if let Ok(msg) = rx.try_recv() {
                    received.push(msg);
                } else {
                    std::thread::sleep(Duration::from_millis(5));
                }
            }
            assert_eq!(received.len(), 2, "should receive busy + payload lines");
            let payload = received.remove(1);
            assert_eq!(payload.len(), large_for_thread.len());
            assert_eq!(payload, large_for_thread);
        });

        assert!(try_send_line_with_backpressure(&tx, large));
        drop(tx);
        recv_handle.join().expect("receiver thread should finish");
    }

    #[test]
    fn try_send_line_with_backpressure_detects_disconnect_while_waiting() {
        let (tx, rx) = mpsc::channel::<String>(1);
        tx.try_send("busy".to_string())
            .expect("seed initial busy slot");

        let drop_handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            drop(rx);
        });

        assert!(
            !try_send_line_with_backpressure(&tx, "line-after-disconnect".to_string()),
            "send should stop after receiver disconnects while channel is full"
        );
        drop_handle.join().expect("drop thread should finish");
    }

    #[test]
    fn try_send_line_with_backpressure_high_volume_preserves_order_and_count() {
        let (tx, mut rx) = mpsc::channel::<String>(4);
        let lines: Vec<String> = (0..256)
            .map(|idx| format!("line-{idx:03}: {}", "x".repeat(64)))
            .collect();
        let expected = lines.clone();

        let recv_handle = std::thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(4);
            let mut received = Vec::new();
            while received.len() < expected.len() && Instant::now() < deadline {
                if let Ok(msg) = rx.try_recv() {
                    received.push(msg);
                }
                std::thread::sleep(Duration::from_millis(1));
            }
            assert_eq!(
                received.len(),
                expected.len(),
                "should receive every line under sustained backpressure"
            );
            assert_eq!(received, expected, "line ordering must remain stable");
        });

        for line in lines {
            assert!(try_send_line_with_backpressure(&tx, line));
        }
        drop(tx);
        recv_handle.join().expect("receiver thread should finish");
    }

    #[test]
    fn try_send_line_with_backpressure_preserves_partial_line_without_newline() {
        let (tx, mut rx) = mpsc::channel::<String>(1);
        tx.try_send("busy".to_string())
            .expect("seed initial busy slot");

        let partial_json = "{\"type\":\"prompt\",\"message\":\"tail-fragment-ascii\"".to_string();
        let expected = partial_json.clone();

        let recv_handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(25));
            let first = rx.try_recv().expect("seeded line should be available");
            assert_eq!(first, "busy");
            let deadline = Instant::now() + Duration::from_millis(500);
            let second = loop {
                if let Ok(line) = rx.try_recv() {
                    break line;
                }
                assert!(
                    Instant::now() < deadline,
                    "partial payload should be available"
                );
                std::thread::sleep(Duration::from_millis(5));
            };
            assert_eq!(second, expected);
        });

        assert!(try_send_line_with_backpressure(&tx, partial_json));
        drop(tx);
        recv_handle.join().expect("receiver thread should finish");
    }

    // -----------------------------------------------------------------------
    // RpcStateSnapshot::pending_count
    // -----------------------------------------------------------------------

    #[test]
    fn snapshot_pending_count() {
        let snapshot = RpcStateSnapshot {
            steering_count: 3,
            follow_up_count: 2,
        };
        assert_eq!(snapshot.pending_count(), 5);
    }

    #[test]
    fn snapshot_pending_count_with_only_steering() {
        let snapshot = RpcStateSnapshot {
            steering_count: 3,
            follow_up_count: 0,
        };
        assert_eq!(snapshot.pending_count(), 3);
    }

    #[test]
    fn snapshot_pending_count_zero() {
        let snapshot = RpcStateSnapshot {
            steering_count: 0,
            follow_up_count: 0,
        };
        assert_eq!(snapshot.pending_count(), 0);
    }

    // -----------------------------------------------------------------------
    // retry_delay_ms
    // -----------------------------------------------------------------------

    #[test]
    fn retry_delay_first_attempt_is_base() {
        let config = Config::default();
        // attempt 0 and 1 should both use the base delay (shift = attempt - 1 saturating)
        assert_eq!(retry_delay_ms(&config, 0), config.retry_base_delay_ms());
        assert_eq!(retry_delay_ms(&config, 1), config.retry_base_delay_ms());
    }

    #[test]
    fn retry_delay_doubles_each_attempt() {
        let config = Config::default();
        let base = config.retry_base_delay_ms();
        // attempt 2: base * 2, attempt 3: base * 4
        assert_eq!(retry_delay_ms(&config, 2), base * 2);
        assert_eq!(retry_delay_ms(&config, 3), base * 4);
    }

    #[test]
    fn retry_delay_capped_at_max() {
        let config = Config::default();
        let max = config.retry_max_delay_ms();
        // Large attempt number should be capped
        let delay = retry_delay_ms(&config, 30);
        assert_eq!(delay, max);
    }

    #[test]
    fn retry_delay_saturates_on_overflow() {
        let config = Config::default();
        // u32::MAX attempt should not panic
        let delay = retry_delay_ms(&config, u32::MAX);
        assert!(delay <= config.retry_max_delay_ms());
    }

    // -----------------------------------------------------------------------
    // should_auto_compact
    // -----------------------------------------------------------------------

    #[test]
    fn auto_compact_below_threshold() {
        // 50k tokens used, 200k window, 40k reserve → threshold = 160k → no compact
        assert!(!should_auto_compact(50_000, 200_000, 40_000));
    }

    #[test]
    fn auto_compact_above_threshold() {
        // 170k tokens used, 200k window, 40k reserve → threshold = 160k → compact
        assert!(should_auto_compact(170_000, 200_000, 40_000));
    }

    #[test]
    fn auto_compact_exact_threshold() {
        // Exactly at threshold → not above → no compact
        assert!(!should_auto_compact(160_000, 200_000, 40_000));
    }

    #[test]
    fn auto_compact_reserve_exceeds_window() {
        // reserve > window → window - reserve saturates to 0 → any tokens > 0 triggers compact
        assert!(should_auto_compact(1, 100, 200));
    }

    #[test]
    fn auto_compact_zero_tokens() {
        assert!(!should_auto_compact(0, 200_000, 40_000));
    }

    // -----------------------------------------------------------------------
    // rpc_flatten_content_blocks
    // -----------------------------------------------------------------------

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
    fn flatten_content_blocks_preserves_non_wrapped() {
        let mut value = json!({
            "content": [
                {"type": "text", "text": "already flat"}
            ]
        });
        rpc_flatten_content_blocks(&mut value);
        let blocks = value["content"].as_array().unwrap();
        assert_eq!(blocks[0]["type"], "text");
        assert_eq!(blocks[0]["text"], "already flat");
    }

    #[test]
    fn flatten_content_blocks_no_content_field() {
        let mut value = json!({"role": "assistant"});
        rpc_flatten_content_blocks(&mut value); // should not panic
        assert_eq!(value, json!({"role": "assistant"}));
    }

    #[test]
    fn flatten_content_blocks_non_object() {
        let mut value = json!("just a string");
        rpc_flatten_content_blocks(&mut value); // should not panic
    }

    #[test]
    fn flatten_content_blocks_existing_keys_not_overwritten() {
        // If a block already has a key that conflicts with inner "0", preserve outer
        let mut value = json!({
            "content": [
                {"type": "existing", "0": {"type": "inner", "extra": "data"}}
            ]
        });
        rpc_flatten_content_blocks(&mut value);
        let blocks = value["content"].as_array().unwrap();
        // "type" should keep the outer "existing" value, not be overwritten by inner "inner"
        assert_eq!(blocks[0]["type"], "existing");
        // "extra" from inner should be merged in
        assert_eq!(blocks[0]["extra"], "data");
    }

    // -----------------------------------------------------------------------
    // parse_prompt_images
    // -----------------------------------------------------------------------

    #[test]
    fn parse_prompt_images_none() {
        let images = parse_prompt_images(None).unwrap();
        assert!(images.is_empty());
    }

    #[test]
    fn parse_prompt_images_empty_array() {
        let val = json!([]);
        let images = parse_prompt_images(Some(&val)).unwrap();
        assert!(images.is_empty());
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
    fn parse_prompt_images_skips_non_image_type() {
        let val = json!([{
            "type": "text",
            "text": "hello"
        }]);
        let images = parse_prompt_images(Some(&val)).unwrap();
        assert!(images.is_empty());
    }

    #[test]
    fn parse_prompt_images_skips_non_base64_source() {
        let val = json!([{
            "type": "image",
            "source": {
                "type": "url",
                "url": "https://example.com/img.png"
            }
        }]);
        let images = parse_prompt_images(Some(&val)).unwrap();
        assert!(images.is_empty());
    }

    #[test]
    fn parse_prompt_images_not_array_errors() {
        let val = json!("not-an-array");
        assert!(parse_prompt_images(Some(&val)).is_err());
    }

    #[test]
    fn parse_prompt_images_multiple_valid() {
        let val = json!([
            {
                "type": "image",
                "source": {"type": "base64", "mediaType": "image/jpeg", "data": "abc"}
            },
            {
                "type": "image",
                "source": {"type": "base64", "mediaType": "image/webp", "data": "def"}
            }
        ]);
        let images = parse_prompt_images(Some(&val)).unwrap();
        assert_eq!(images.len(), 2);
        assert_eq!(images[0].mime_type, "image/jpeg");
        assert_eq!(images[1].mime_type, "image/webp");
    }

    // -----------------------------------------------------------------------
    // extract_user_text
    // -----------------------------------------------------------------------

    #[test]
    fn extract_user_text_from_text_content() {
        let content = UserContent::Text("hello world".to_string());
        assert_eq!(extract_user_text(&content), Some("hello world".to_string()));
    }

    #[test]
    fn extract_user_text_from_blocks() {
        let content = UserContent::Blocks(vec![
            ContentBlock::Image(ImageContent {
                data: String::new(),
                mime_type: "image/png".to_string(),
            }),
            ContentBlock::Text(TextContent::new("found it")),
        ]);
        assert_eq!(extract_user_text(&content), Some("found it".to_string()));
    }

    #[test]
    fn extract_user_text_blocks_no_text() {
        let content = UserContent::Blocks(vec![ContentBlock::Image(ImageContent {
            data: String::new(),
            mime_type: "image/png".to_string(),
        })]);
        assert_eq!(extract_user_text(&content), None);
    }

    // -----------------------------------------------------------------------
    // rpc_model_from_entry
    // -----------------------------------------------------------------------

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
    fn rpc_prompt_command_inherits_deadline_from_run() {
        let runtime = asupersync::runtime::RuntimeBuilder::current_thread()
            .build()
            .expect("runtime build");
        let runtime_handle = runtime.handle();

        runtime.block_on(async move {
            let state = Arc::new(RpcDeadlineProbeState::default());
            let provider: Arc<dyn Provider> = Arc::new(RpcDeadlineProbeProvider {
                state: Arc::clone(&state),
            });
            let agent_session =
                build_test_agent_session_with_provider(Session::in_memory(), provider);

            let options = build_test_rpc_options(&runtime_handle);

            let (in_tx, in_rx) = asupersync::channel::mpsc::channel::<String>(16);
            let (out_tx, out_rx) = std::sync::mpsc::sync_channel::<String>(1024);
            let out_rx = Arc::new(Mutex::new(out_rx));

            let expected_deadline = asupersync::time::wall_now() + Duration::from_secs(30);
            let ambient_cx = AgentCx::for_request_with_budget(asupersync::Budget {
                deadline: Some(expected_deadline),
                ..asupersync::Budget::INFINITE
            });
            let _current = asupersync::Cx::set_current(Some(ambient_cx.cx().clone()));

            let client_out_rx = Arc::clone(&out_rx);
            let client = async move {
                let response = send_recv(
                    &in_tx,
                    &client_out_rx,
                    r#"{"id":"1","type":"prompt","message":"deadline please"}"#,
                    "prompt(deadline)",
                )
                .await;
                assert_eq!(response["command"], "prompt");
                assert_eq!(
                    response["success"], true,
                    "prompt should succeed under inherited deadline: {response}"
                );
                drop(in_tx);
            };

            let (server_result, ()) =
                futures::future::join(run(agent_session, options, in_rx, out_tx), client).await;
            assert!(server_result.is_ok(), "rpc server error: {server_result:?}");
            assert_eq!(state.calls.load(Ordering::SeqCst), 1);
            let deadlines = state
                .observed_deadlines
                .lock()
                .expect("lock rpc deadline probe")
                .clone();
            assert_eq!(deadlines.as_slice(), &[Some(expected_deadline)]);
        });
    }

    // -----------------------------------------------------------------------
    // error_hints_value
    // -----------------------------------------------------------------------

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
