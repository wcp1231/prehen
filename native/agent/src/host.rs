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
}

struct HostQueueEntry {
    payload: Value,
}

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
                },
            );
        }

        let inner = self.inner.clone();
        session.set_event_sink(Arc::new(move |event| {
            let payload = host_event_to_value(event);
            let mut sessions = match inner.sessions.lock() {
                Ok(sessions) => sessions,
                Err(_) => return,
            };
            if let Some(state) = sessions.get_mut(&id) {
                let was_empty = state.queue.is_empty();
                state.queue.push_back(HostQueueEntry { payload });
                if was_empty {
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
            std::mem::take(&mut state.queue)
                .into_iter()
                .map(|entry| entry.payload)
                .collect::<Vec<_>>()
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

        self.block_on(async move { session.send_message(message_request, delivery_mode).await })?;
        Ok(())
    }

    pub fn abort(&self, id: HostSessionId) -> Result<()> {
        let session = self.session_handle(id)?;
        self.block_on(async move { session.abort().await })?;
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
        // Ensure any in-flight work is stopped before dropping the session from
        // the host registry. This keeps shutdown behavior "real" (best-effort)
        // instead of just forgetting the handle.
        let session = self.session_handle(id)?;
        let _ = self.block_on(async move { session.abort().await });

        let removed = self
            .inner
            .sessions
            .lock()
            .map_err(|err| Error::session(format!("host registry lock failed: {err}")))?
            .remove(&id);
        if removed.is_none() {
            return Err(Error::session(format!("invalid session: {id}")));
        }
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
    fn close_session_aborts_underlying_session_handle() {
        let host = PrehenAgentHost::new().expect("host init");
        let session_dir = tempfile::tempdir().expect("tempdir");
        let workspace = tempfile::tempdir().expect("tempdir");

        let config = json!({
            "model": "test-model",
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
        assert_eq!(initial["aborted"], json!(false));

        host.close_session(id).expect("close session");

        let after = host
            .block_on(async move { handle.state().await })
            .expect("state after close");
        assert_eq!(after["aborted"], json!(true));

        assert!(host.close_session(id).is_err(), "second close should fail");
    }
}
