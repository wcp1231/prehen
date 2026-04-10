use crate::embed::{
    PrehenAgentDeliveryMode, PrehenAgentEvent, PrehenAgentRuntime, PrehenAgentSessionConfig,
    PrehenAgentSessionHandle,
};
use crate::error::{Error, Result};
use crate::model::UserContent;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub type HostSessionId = u64;

#[derive(Clone)]
pub struct PrehenAgentHost {
    inner: Arc<PrehenAgentHostInner>,
}

pub type HostNotifier = Arc<dyn Fn(HostSessionId) + Send + Sync + 'static>;

struct PrehenAgentHostInner {
    runtime: PrehenAgentRuntime,
    sessions: Mutex<HashMap<HostSessionId, HostSessionState>>,
    next_session_id: AtomicU64,
}

struct HostSessionState {
    session: PrehenAgentSessionHandle,
    queue: VecDeque<HostQueueEntry>,
    notifier: Option<HostNotifier>,
    lifecycle: HostSessionLifecycle,
    run_lifecycle: HostRunLifecycle,
    pending_run_error: Option<String>,
    abort_requested: bool,
    last_activity_at_ms: i64,
    idle_since_ms: Option<i64>,
    close_retention_deadline_ms: Option<i64>,
}

struct HostQueueEntry {
    payload: Value,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HostSessionLifecycle {
    Open,
    Closing,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HostRunLifecycle {
    Idle,
    Running,
}

const CLOSED_SESSION_RETENTION_MS: i64 = 1_000;

#[derive(Debug, Deserialize)]
struct HostSessionConfig {
    model: String,
    session_dir: PathBuf,
    session_id: String,
    workspace: PathBuf,
    system_prompt: String,
    base_url: String,
    api_key: String,
    mcp_url: Option<String>,
    mcp_token: Option<String>,
}

#[derive(Debug, Deserialize)]
struct HostMessageRequest {
    message: String,
    #[serde(default)]
    images: Vec<UserContent>,
    delivery_mode: String,
}

impl PrehenAgentHost {
    pub fn new() -> Result<Self> {
        let runtime = PrehenAgentRuntime::new()?;
        Ok(Self::from_runtime(runtime))
    }

    fn from_runtime(runtime: PrehenAgentRuntime) -> Self {
        Self {
            inner: Arc::new(PrehenAgentHostInner {
                runtime,
                sessions: Mutex::new(HashMap::new()),
                next_session_id: AtomicU64::new(1),
            }),
        }
    }

    pub fn open_session(&self, config_json: &str) -> Result<HostSessionId> {
        let config: HostSessionConfig = serde_json::from_str(config_json)
            .map_err(|err| Error::validation(format!("invalid host session config: {err}")))?;
        let runtime_config = PrehenAgentSessionConfig {
            model: config.model,
            session_dir: config.session_dir,
            session_id: config.session_id,
            workspace: config.workspace,
            system_prompt: config.system_prompt,
            base_url: config.base_url,
            api_key: config.api_key,
            mcp_url: config.mcp_url,
            mcp_token: config.mcp_token,
        };
        let runtime = self.inner.runtime.clone();
        let session = self.block_on(async move { runtime.open_session(runtime_config).await })?;

        let id = self.inner.next_session_id.fetch_add(1, Ordering::Relaxed);
        let now = now_millis();
        {
            let mut sessions = self
                .inner
                .sessions
                .lock()
                .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?;
            sessions.insert(
                id,
                HostSessionState {
                    session: session.clone(),
                    queue: VecDeque::new(),
                    notifier: None,
                    lifecycle: HostSessionLifecycle::Open,
                    run_lifecycle: HostRunLifecycle::Idle,
                    pending_run_error: None,
                    abort_requested: false,
                    last_activity_at_ms: now,
                    idle_since_ms: Some(now),
                    close_retention_deadline_ms: None,
                },
            );
        }

        let inner = self.inner.clone();
        session.set_event_sink(Arc::new(move |event| {
            let mut sessions = match inner.sessions.lock() {
                Ok(sessions) => sessions,
                Err(_) => return,
            };
            if let Some(state) = sessions.get_mut(&id) {
                let payloads = host_payloads_for_embedded_event(state, event);
                let should_notify = queue_payloads(state, payloads);
                if should_notify {
                    let notifier = state.notifier.clone();
                    drop(sessions);
                    if let Some(notifier) = notifier {
                        notifier(id);
                    }
                }
            }
        }))?;

        Ok(id)
    }

    pub fn drain_events(&self, id: HostSessionId) -> Result<String> {
        let events = {
            let mut sessions = self
                .inner
                .sessions
                .lock()
                .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?;
            let state = sessions
                .get_mut(&id)
                .ok_or_else(|| Error::session(format!("invalid session: {id}")))?;
            let drained = std::mem::take(&mut state.queue)
                .into_iter()
                .map(|entry| entry.payload)
                .collect::<Vec<_>>();
            let should_remove =
                matches!(state.lifecycle, HostSessionLifecycle::Closed) && state.queue.is_empty();
            if should_remove {
                let _ = sessions.remove(&id);
            }
            drained
        };
        serde_json::to_string(&events)
            .map_err(|err| Error::integration(format!("failed to serialize host events: {err}")))
    }

    pub fn send_message(&self, id: HostSessionId, request_json: &str) -> Result<()> {
        let request: HostMessageRequest = serde_json::from_str(request_json)
            .map_err(|err| Error::validation(format!("invalid host message request: {err}")))?;
        let delivery_mode = parse_host_delivery_mode(&request.delivery_mode)?;
        let session = {
            let sessions = self
                .inner
                .sessions
                .lock()
                .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?;
            let state = sessions
                .get(&id)
                .ok_or_else(|| Error::session(format!("invalid session: {id}")))?;
            state.session.clone()
        };
        let message_request = crate::embed::PrehenAgentMessageRequest {
            message: request.message,
            images: request.images,
        };

        session.enqueue_message(message_request, delivery_mode)?;
        if let Ok(mut sessions) = self.inner.sessions.lock() {
            if let Some(state) = sessions.get_mut(&id) {
                state.last_activity_at_ms = now_millis();
            }
        }
        Ok(())
    }

    pub fn abort(&self, id: HostSessionId) -> Result<()> {
        let session = self.session_handle(id)?;
        if let Ok(mut sessions) = self.inner.sessions.lock() {
            if let Some(state) = sessions.get_mut(&id) {
                if matches!(state.run_lifecycle, HostRunLifecycle::Running) {
                    state.abort_requested = true;
                }
            }
        }
        self.block_on(async move { session.abort().await })?;
        if let Ok(mut sessions) = self.inner.sessions.lock() {
            if let Some(state) = sessions.get_mut(&id) {
                state.last_activity_at_ms = now_millis();
            }
        }
        Ok(())
    }

    pub fn get_state(&self, id: HostSessionId) -> Result<String> {
        let session = self.session_handle(id)?;
        let state = self.block_on(async move { session.state().await })?;
        serde_json::to_string(&state)
            .map_err(|err| Error::integration(format!("failed to serialize host state: {err}")))
    }

    pub fn get_messages(&self, id: HostSessionId) -> Result<String> {
        let session = self.session_handle(id)?;
        let messages = self.block_on(async move { session.messages().await })?;
        serde_json::to_string(&messages)
            .map_err(|err| Error::integration(format!("failed to serialize host messages: {err}")))
    }

    pub fn close_session(&self, id: HostSessionId) -> Result<()> {
        let (session, opening_notifier) = {
            let mut sessions = self
                .inner
                .sessions
                .lock()
                .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?;
            let state = sessions
                .get_mut(&id)
                .ok_or_else(|| Error::session(format!("invalid session: {id}")))?;
            if matches!(state.lifecycle, HostSessionLifecycle::Closing) {
                return Err(Error::session(format!("session is closing: {id}")));
            }
            if matches!(state.lifecycle, HostSessionLifecycle::Closed) {
                return Err(Error::session(format!("session is closed: {id}")));
            }

            state.lifecycle = HostSessionLifecycle::Closing;
            state.last_activity_at_ms = now_millis();
            let should_notify = queue_payloads(
                state,
                std::iter::once(session_lifecycle_payload("session_closing")),
            );
            (
                state.session.clone(),
                if should_notify {
                    state.notifier.clone()
                } else {
                    None
                },
            )
        };
        if let Some(notifier) = opening_notifier {
            notifier(id);
        }

        self.block_on(async move { session.close().await })?;

        let (closing_notifier, close_retention_deadline_ms) = {
            let mut sessions = self
                .inner
                .sessions
                .lock()
                .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?;
            let state = sessions
                .get_mut(&id)
                .ok_or_else(|| Error::session(format!("invalid session: {id}")))?;
            state.lifecycle = HostSessionLifecycle::Closed;
            state.last_activity_at_ms = now_millis();
            state.idle_since_ms = Some(state.last_activity_at_ms);
            state.run_lifecycle = HostRunLifecycle::Idle;
            state.pending_run_error = None;
            state.abort_requested = false;
            state.close_retention_deadline_ms =
                Some(state.last_activity_at_ms + CLOSED_SESSION_RETENTION_MS);
            let should_notify = queue_payloads(
                state,
                std::iter::once(session_lifecycle_payload("session_closed")),
            );
            (
                if should_notify {
                    state.notifier.clone()
                } else {
                    None
                },
                state
                    .close_retention_deadline_ms
                    .unwrap_or_else(|| now_millis() + CLOSED_SESSION_RETENTION_MS),
            )
        };
        if let Some(notifier) = closing_notifier {
            notifier(id);
        }
        schedule_closed_session_cleanup(self.inner.clone(), id, close_retention_deadline_ms);
        Ok(())
    }

    pub fn register_notifier(&self, id: HostSessionId, notifier: HostNotifier) -> Result<()> {
        let mut sessions = self
            .inner
            .sessions
            .lock()
            .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?;
        let state = sessions
            .get_mut(&id)
            .ok_or_else(|| Error::session(format!("invalid session: {id}")))?;
        state.notifier = Some(notifier);
        Ok(())
    }

    fn block_on<F, T>(&self, future: F) -> Result<T>
    where
        F: Future<Output = Result<T>> + Send + 'static,
        T: Send + 'static,
    {
        let runtime = self.inner.runtime.runtime();
        let handle = self.inner.runtime.handle();
        let join = handle.spawn(Box::pin(future));
        runtime
            .block_on(join)
            .map_err(|err| Error::integration(format!("host runtime join failed: {err}")))
    }

    fn session_handle(&self, id: HostSessionId) -> Result<PrehenAgentSessionHandle> {
        let sessions = self
            .inner
            .sessions
            .lock()
            .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?;
        let state = sessions
            .get(&id)
            .ok_or_else(|| Error::session(format!("invalid session: {id}")))?;
        Ok(state.session.clone())
    }
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as i64)
        .unwrap_or(0)
}

fn schedule_closed_session_cleanup(
    inner: Arc<PrehenAgentHostInner>,
    id: HostSessionId,
    deadline_ms: i64,
) {
    std::thread::spawn(move || {
        let delay_ms = (deadline_ms - now_millis()).max(0) as u64;
        if delay_ms > 0 {
            std::thread::sleep(Duration::from_millis(delay_ms));
        }

        let mut sessions = match inner.sessions.lock() {
            Ok(sessions) => sessions,
            Err(_) => return,
        };
        let should_remove = sessions.get(&id).is_some_and(|state| {
            matches!(state.lifecycle, HostSessionLifecycle::Closed)
                && state.close_retention_deadline_ms == Some(deadline_ms)
        });
        if should_remove {
            let _ = sessions.remove(&id);
        }
    });
}

fn queue_payloads<I>(state: &mut HostSessionState, payloads: I) -> bool
where
    I: IntoIterator<Item = Value>,
{
    let mut notify = false;
    for payload in payloads {
        if state.queue.is_empty() {
            notify = true;
        }
        state.queue.push_back(HostQueueEntry { payload });
    }
    notify
}

fn run_lifecycle_payload(kind: &str) -> Value {
    json!({
        "type": kind,
    })
}

fn session_lifecycle_payload(kind: &str) -> Value {
    json!({
        "type": kind,
    })
}

fn run_failed_payload(error: String) -> Value {
    json!({
        "type": "run_failed",
        "error": error,
    })
}

fn looks_like_abort_error(message: &str) -> bool {
    message.to_ascii_lowercase().contains("abort")
}

fn host_payloads_for_embedded_event(
    state: &mut HostSessionState,
    event: PrehenAgentEvent,
) -> Vec<Value> {
    let now = now_millis();
    state.last_activity_at_ms = now;

    match event {
        PrehenAgentEvent::Session { id, cwd } => {
            vec![host_event_to_value(PrehenAgentEvent::Session { id, cwd })]
        }
        PrehenAgentEvent::MessageUpdate { delta } => {
            let mut payloads = Vec::new();
            if matches!(state.run_lifecycle, HostRunLifecycle::Idle) {
                state.run_lifecycle = HostRunLifecycle::Running;
                state.idle_since_ms = None;
                state.pending_run_error = None;
                state.abort_requested = false;
                payloads.push(run_lifecycle_payload("run_started"));
            }
            payloads.push(host_event_to_value(PrehenAgentEvent::MessageUpdate {
                delta,
            }));
            payloads
        }
        PrehenAgentEvent::Error { message } => {
            state.pending_run_error = Some(message.clone());
            vec![host_event_to_value(PrehenAgentEvent::Error { message })]
        }
        PrehenAgentEvent::AgentEnd => {
            let mut payloads = Vec::new();
            if matches!(state.run_lifecycle, HostRunLifecycle::Idle) {
                state.run_lifecycle = HostRunLifecycle::Running;
                state.idle_since_ms = None;
                payloads.push(run_lifecycle_payload("run_started"));
            }
            payloads.push(host_event_to_value(PrehenAgentEvent::AgentEnd));
            let pending_error = state.pending_run_error.take();
            let lifecycle_event = if state.abort_requested {
                Some(run_lifecycle_payload("run_aborted"))
            } else {
                match pending_error {
                    Some(error) if looks_like_abort_error(&error) => {
                        Some(run_lifecycle_payload("run_aborted"))
                    }
                    Some(error) => Some(run_failed_payload(error)),
                    None => Some(run_lifecycle_payload("run_completed")),
                }
            };
            if let Some(payload) = lifecycle_event {
                payloads.push(payload);
            }
            state.run_lifecycle = HostRunLifecycle::Idle;
            state.abort_requested = false;
            state.idle_since_ms = Some(now);
            payloads
        }
    }
}

fn host_event_to_value(event: PrehenAgentEvent) -> Value {
    match event {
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
    }
}

fn parse_host_delivery_mode(value: &str) -> Result<PrehenAgentDeliveryMode> {
    match value {
        "immediate" => Ok(PrehenAgentDeliveryMode::Immediate),
        "steer" => Ok(PrehenAgentDeliveryMode::Steer),
        "follow_up" => Ok(PrehenAgentDeliveryMode::FollowUp),
        other => Err(Error::validation(format!("invalid delivery_mode: {other}"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn close_session_waits_for_underlying_close() {
        let host = PrehenAgentHost::new().expect("host init");
        let session_dir = tempfile::tempdir().expect("tempdir");
        let workspace = tempfile::tempdir().expect("tempdir");

        let config = json!({
            "model": "openai/test-model",
            "session_dir": session_dir.path(),
            "session_id": "sess_close_aborts",
            "workspace": workspace.path(),
            "system_prompt": "test system prompt",
            "base_url": "http://127.0.0.1:1/llm/openai/v1",
            "api_key": "test-key",
            "mcp_url": null,
            "mcp_token": null,
        });
        let config_json = serde_json::to_string(&config).expect("config json");

        let id = host.open_session(&config_json).expect("open session");
        let handle = host.session_handle(id).expect("session handle");

        let initial = host
            .block_on({
                let handle = handle.clone();
                async move { handle.state().await }
            })
            .expect("state");
        assert_eq!(initial["lifecycle"], json!("idle"));

        host.close_session(id).expect("close session");

        let after = host
            .block_on(async move { handle.state().await })
            .expect("state after close");
        assert_eq!(after["lifecycle"], json!("closed"));

        assert!(host.close_session(id).is_err(), "second close should fail");
    }
}
