use crate::agent::{AbortHandle, Agent, AgentConfig, AgentEvent, AgentSession};
use crate::agent_cx::AgentCx;
use crate::compaction::ResolvedCompactionSettings;
use crate::error::{Error, Result};
use crate::headless::build_session_tool_registry;
use crate::mcp::session_context::McpServerConfig;
use crate::model::{
    AssistantMessageEvent, ContentBlock, Message, StopReason, TextContent, UserContent,
};
use crate::models::{ModelRegistry, parse_gateway_model_entry_with_api_key};
use crate::provider::StreamOptions;
use crate::providers::create_provider;
use crate::session::Session;
use asupersync::runtime::reactor::create_reactor;
use asupersync::runtime::{Runtime, RuntimeBuilder, RuntimeHandle};
use asupersync::sync::{Mutex, Notify};
use futures::channel::oneshot;
use serde_json::json;
use std::collections::VecDeque;
use std::future::Future;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{SystemTime, UNIX_EPOCH};
use tracing_subscriber::EnvFilter;

#[derive(Debug, Clone)]
pub struct PrehenAgentSessionConfig {
    pub model: String,
    pub session_dir: PathBuf,
    pub session_id: String,
    pub workspace: PathBuf,
    pub system_prompt: String,
    pub base_url: String,
    pub api_key: String,
    pub mcp_url: Option<String>,
    pub mcp_token: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrehenAgentDeliveryMode {
    Immediate,
    Steer,
    FollowUp,
}

#[derive(Debug, Clone)]
pub struct PrehenAgentMessageRequest {
    pub message: String,
    pub images: Vec<UserContent>,
}

#[derive(Clone, Copy)]
enum PrehenAgentRunOrigin {
    Immediate,
    AfterRun,
}

#[derive(Debug, Clone)]
pub enum PrehenAgentEvent {
    Session { id: String, cwd: PathBuf },
    MessageUpdate { delta: String },
    AgentEnd,
    Error { message: String },
}

pub type PrehenAgentEventSink = Arc<dyn Fn(PrehenAgentEvent) + Send + Sync + 'static>;

#[derive(Clone)]
pub struct PrehenAgentRuntime {
    runtime: Arc<Runtime>,
    handle: RuntimeHandle,
}

#[derive(Clone)]
pub struct PrehenAgentSessionHandle {
    inner: Arc<PrehenAgentSessionInner>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PrehenAgentLifecycle {
    Idle,
    Running,
    Closing,
    Closed,
}

struct PrehenAgentSessionInner {
    runtime: PrehenAgentRuntime,
    agent_session: Mutex<AgentSession>,
    event_dispatch: StdMutex<EventDispatch>,
    session_path: PathBuf,
    session_id: String,
    workspace: PathBuf,
    configured_system_prompt: String,
    lifecycle: StdMutex<PrehenAgentLifecycle>,
    after_turn_queue: StdMutex<VecDeque<PrehenAgentMessageRequest>>,
    after_run_queue: StdMutex<VecDeque<PrehenAgentMessageRequest>>,
    driver_notify: Arc<Notify>,
    close_waiters: StdMutex<Vec<oneshot::Sender<()>>>,
    last_activity_at_ms: AtomicI64,
    idle_since_ms: AtomicI64,
    current_abort: StdMutex<Option<AbortHandle>>,
    current_run_info: StdMutex<Option<PrehenCurrentRun>>,
    mcp_tools_loaded: AtomicBool,
    deliveries: StdMutex<Vec<PrehenAgentDeliveryMode>>,
    after_run_auto_resume: AtomicBool,
    last_aborted: AtomicBool,
    abort_in_progress: AtomicBool,
    #[cfg(test)]
    test_state: PrehenAgentSessionTestState,
}

#[derive(Clone)]
struct PrehenCurrentRun {
    request: PrehenAgentMessageRequest,
    origin: PrehenAgentRunOrigin,
}

#[cfg(test)]
struct PrehenAgentSessionTestState {
    force_setup_failure: AtomicBool,
    pause_next_run: AtomicBool,
    run_paused: AtomicBool,
    run_release_requested: AtomicBool,
    run_paused_notify: Arc<Notify>,
    run_release_notify: Arc<Notify>,
}

#[derive(Default)]
struct EventDispatch {
    sink: Option<PrehenAgentEventSink>,
    pending: Vec<PrehenAgentEvent>,
}

fn session_id_is_safe(session_id: &str) -> bool {
    !matches!(session_id, "." | "..")
        && session_id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_'))
}

fn validate_config(config: &PrehenAgentSessionConfig) -> Result<()> {
    if config.model.trim().is_empty() {
        return Err(Error::validation("model must not be empty"));
    }
    if config.base_url.trim().is_empty() {
        return Err(Error::validation("base_url must not be empty"));
    }
    if config.api_key.trim().is_empty() {
        return Err(Error::validation("api_key must not be empty"));
    }
    if config.session_dir.as_os_str().is_empty() {
        return Err(Error::validation("session_dir must not be empty"));
    }
    if !config.session_dir.exists() {
        return Err(Error::validation(format!(
            "Session directory does not exist: {}",
            config.session_dir.display()
        )));
    }
    if !config.session_dir.is_dir() {
        return Err(Error::validation(format!(
            "Session path is not a directory: {}",
            config.session_dir.display()
        )));
    }
    if config.workspace.as_os_str().is_empty() {
        return Err(Error::validation("workspace must not be empty"));
    }
    if !config.workspace.exists() {
        return Err(Error::validation(format!(
            "Workspace directory does not exist: {}",
            config.workspace.display()
        )));
    }
    if !config.workspace.is_dir() {
        return Err(Error::validation(format!(
            "Workspace path is not a directory: {}",
            config.workspace.display()
        )));
    }
    if config.session_id.trim().is_empty() {
        return Err(Error::validation("session_id must not be empty"));
    }
    if !session_id_is_safe(&config.session_id) {
        return Err(Error::validation(
            "session_id may only contain ASCII letters, digits, `.`, `-`, or `_`, and must not be `.` or `..`",
        ));
    }
    if config.system_prompt.trim().is_empty() {
        return Err(Error::validation("system_prompt must not be empty"));
    }
    Ok(())
}

fn canonicalize_if_exists(path: &Path) -> PathBuf {
    path.canonicalize().unwrap_or_else(|_| path.to_path_buf())
}

fn init_tracing() {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::from_default_env())
        .with_target(false)
        .with_writer(io::stderr)
        .try_init();
}

impl PrehenAgentRuntime {
    pub fn new() -> Result<Self> {
        let runtime = RuntimeBuilder::current_thread()
            .build()
            .map_err(|err| Error::integration(format!("failed to build runtime: {err}")))?;
        let handle = runtime.handle();
        Ok(Self {
            runtime: Arc::new(runtime),
            handle,
        })
    }

    pub fn block_on<F, Fut, T>(make_future: F) -> anyhow::Result<T>
    where
        F: FnOnce(RuntimeHandle) -> Fut,
        Fut: Future<Output = anyhow::Result<T>> + Send + 'static,
        T: Send + 'static,
    {
        init_tracing();

        let reactor = create_reactor()?;
        let runtime = RuntimeBuilder::multi_thread()
            .blocking_threads(1, 2)
            .with_reactor(reactor)
            .build()
            .map_err(|err| anyhow::anyhow!(err.to_string()))?;
        let handle = runtime.handle();
        let join = handle.spawn(Box::pin(make_future(handle.clone())));
        runtime.block_on(join)
    }

    pub async fn open_session(
        &self,
        config: PrehenAgentSessionConfig,
    ) -> Result<PrehenAgentSessionHandle> {
        validate_config(&config)?;

        let session_path = config
            .session_dir
            .join(format!("{}.jsonl", config.session_id));
        let mut header_changed = false;
        let mut session = if session_path.exists() {
            let mut session = Session::open(session_path.to_string_lossy().as_ref()).await?;
            if session.header.id.trim() != config.session_id.trim() {
                return Err(Error::validation(format!(
                    "Requested session id `{}` does not match existing session `{}` at {}",
                    config.session_id,
                    session.header.id,
                    session_path.display()
                )));
            }
            if canonicalize_if_exists(Path::new(&session.header.cwd))
                != canonicalize_if_exists(&config.workspace)
            {
                return Err(Error::validation(format!(
                    "Requested workspace `{}` does not match existing session workspace `{}` at {}",
                    config.workspace.display(),
                    session.header.cwd,
                    session_path.display()
                )));
            }
            if config.mcp_url.is_some() || config.mcp_token.is_some() {
                let mcp_servers =
                    build_mcp_servers(config.mcp_url.clone(), config.mcp_token.clone())?;
                if session.header.mcp_servers != mcp_servers {
                    session.header.mcp_servers = mcp_servers;
                    header_changed = true;
                }
            }
            session
        } else {
            let mut session = Session::create_linear_at(
                session_path.clone(),
                config.workspace.display().to_string(),
                config.session_id.clone(),
            )?;
            session.header.model_id = Some(config.model.clone());
            session.header.mcp_servers =
                build_mcp_servers(config.mcp_url.clone(), config.mcp_token.clone())?;
            session.save().await?;
            session
        };

        if session.header.model_id.is_none() {
            session.header.model_id = Some(config.model.clone());
            header_changed = true;
        }
        let model_entry = parse_gateway_model_entry_with_api_key(
            &config.model,
            &config.base_url,
            Some(config.api_key.clone()),
        )?;
        let provider_id = model_entry.model.provider.clone();
        let model_id = model_entry.model.id.clone();
        session.set_model_header(Some(provider_id), Some(model_id), None);
        session.session_dir = Some(config.session_dir.clone());
        if header_changed {
            session.save().await?;
        }

        let provider = create_provider(&model_entry)?;
        let stream_options = StreamOptions {
            api_key: model_entry.api_key.clone(),
            headers: model_entry.headers.clone(),
            ..Default::default()
        };
        let agent = Agent::new(
            provider,
            crate::tools::ToolRegistry::empty(),
            AgentConfig {
                system_prompt: Some(config.system_prompt.clone()),
                max_tool_iterations: 50,
                stream_options,
                block_images: false,
            },
        );
        let model_registry = ModelRegistry::load(None);
        let agent_session = AgentSession::new(
            agent,
            Arc::new(Mutex::new(session)),
            true,
            ResolvedCompactionSettings::default(),
        )
        .with_runtime_handle(self.handle.clone())
        .with_model_registry(model_registry);

        let now_ms = now_millis();
        let handle = PrehenAgentSessionHandle {
            inner: Arc::new(PrehenAgentSessionInner {
                runtime: self.clone(),
                agent_session: Mutex::new(agent_session),
                event_dispatch: StdMutex::new(EventDispatch::default()),
                session_path,
                session_id: config.session_id,
                workspace: config.workspace,
                configured_system_prompt: config.system_prompt,
                lifecycle: StdMutex::new(PrehenAgentLifecycle::Idle),
                after_turn_queue: StdMutex::new(VecDeque::new()),
                after_run_queue: StdMutex::new(VecDeque::new()),
                driver_notify: Arc::new(Notify::new()),
                close_waiters: StdMutex::new(Vec::new()),
                last_activity_at_ms: AtomicI64::new(now_ms),
                idle_since_ms: AtomicI64::new(now_ms),
                current_abort: StdMutex::new(None),
                current_run_info: StdMutex::new(None),
                mcp_tools_loaded: AtomicBool::new(false),
                deliveries: StdMutex::new(Vec::new()),
                after_run_auto_resume: AtomicBool::new(true),
                last_aborted: AtomicBool::new(false),
                abort_in_progress: AtomicBool::new(false),
                #[cfg(test)]
                test_state: PrehenAgentSessionTestState {
                    force_setup_failure: AtomicBool::new(false),
                    pause_next_run: AtomicBool::new(false),
                    run_paused: AtomicBool::new(false),
                    run_release_requested: AtomicBool::new(false),
                    run_paused_notify: Arc::new(Notify::new()),
                    run_release_notify: Arc::new(Notify::new()),
                },
            }),
        };

        handle.queue_event(PrehenAgentEvent::Session {
            id: handle.inner.session_id.clone(),
            cwd: handle.inner.workspace.clone(),
        });
        let driver_handle = handle.clone();
        let _ = self.handle.spawn(Box::pin(async move {
            driver_handle.driver_loop().await;
        }));
        Ok(handle)
    }

    pub fn handle(&self) -> RuntimeHandle {
        self.handle.clone()
    }

    #[allow(dead_code)]
    pub fn runtime(&self) -> Arc<Runtime> {
        self.runtime.clone()
    }
}

pub fn run_with_runtime<F, Fut, T>(make_future: F) -> anyhow::Result<T>
where
    F: FnOnce(RuntimeHandle) -> Fut,
    Fut: Future<Output = anyhow::Result<T>> + Send + 'static,
    T: Send + 'static,
{
    PrehenAgentRuntime::block_on(make_future)
}

impl PrehenAgentSessionHandle {
    pub fn enqueue_message(
        &self,
        request: PrehenAgentMessageRequest,
        delivery: PrehenAgentDeliveryMode,
    ) -> Result<()> {
        let result = match delivery {
            PrehenAgentDeliveryMode::Immediate => {
                self.start_run_now(request, PrehenAgentRunOrigin::Immediate)
            }
            PrehenAgentDeliveryMode::Steer => self.enqueue_after_turn(request),
            PrehenAgentDeliveryMode::FollowUp => self.enqueue_after_run(request),
        };

        if result.is_ok() {
            self.inner
                .after_run_auto_resume
                .store(true, Ordering::SeqCst);
            self.inner
                .deliveries
                .lock()
                .map_err(|_| Error::integration("delivery history mutex poisoned"))?
                .push(delivery);
            self.inner
                .last_activity_at_ms
                .store(now_millis(), Ordering::SeqCst);
        }

        result
    }

    pub fn set_event_sink(&self, sink: PrehenAgentEventSink) -> Result<()> {
        let pending = {
            let mut dispatch = self
                .inner
                .event_dispatch
                .lock()
                .map_err(|_| Error::integration("event dispatch mutex poisoned"))?;
            dispatch.sink = Some(sink.clone());
            std::mem::take(&mut dispatch.pending)
        };
        for event in pending {
            sink(event);
        }
        Ok(())
    }

    pub async fn send_message(
        &self,
        request: PrehenAgentMessageRequest,
        delivery: PrehenAgentDeliveryMode,
    ) -> Result<()> {
        self.enqueue_message(request, delivery)
    }

    pub async fn abort(&self) -> Result<()> {
        let wait_for_running = self.is_running();
        {
            let mut queue = self
                .inner
                .after_turn_queue
                .lock()
                .map_err(|_| Error::integration("after_turn_queue mutex poisoned"))?;
            queue.clear();
        }

        self.inner
            .after_run_auto_resume
            .store(false, Ordering::SeqCst);
        self.inner
            .last_aborted
            .store(wait_for_running, Ordering::SeqCst);
        self.inner
            .abort_in_progress
            .store(wait_for_running, Ordering::SeqCst);
        #[cfg(test)]
        if wait_for_running {
            self.release_paused_test_run();
        }

        if let Some(abort_handle) = self.current_abort_handle()? {
            abort_handle.abort();
        }
        self.inner
            .last_activity_at_ms
            .store(now_millis(), Ordering::SeqCst);
        self.notify_driver();
        if wait_for_running {
            self.wait_until_not_running().await;
        }
        Ok(())
    }

    pub async fn close(&self) -> Result<()> {
        let mut should_abort = false;
        let mut close_now = false;

        let close_wait = {
            let mut lifecycle = self
                .inner
                .lifecycle
                .lock()
                .map_err(|_| Error::integration("lifecycle mutex poisoned"))?;
            match *lifecycle {
                PrehenAgentLifecycle::Closed => return Ok(()),
                PrehenAgentLifecycle::Idle => {
                    *lifecycle = PrehenAgentLifecycle::Closing;
                    close_now = true;
                    None
                }
                PrehenAgentLifecycle::Running => {
                    *lifecycle = PrehenAgentLifecycle::Closing;
                    should_abort = true;
                    let (tx, rx) = oneshot::channel();
                    self.inner
                        .close_waiters
                        .lock()
                        .map_err(|_| Error::integration("close_waiters mutex poisoned"))?
                        .push(tx);
                    Some(rx)
                }
                PrehenAgentLifecycle::Closing => {
                    let (tx, rx) = oneshot::channel();
                    self.inner
                        .close_waiters
                        .lock()
                        .map_err(|_| Error::integration("close_waiters mutex poisoned"))?
                        .push(tx);
                    Some(rx)
                }
            }
        };

        self.clear_pending_queues()?;

        if should_abort {
            if let Some(abort_handle) = self.current_abort_handle()? {
                abort_handle.abort();
            }
        }

        self.notify_driver();
        if close_now {
            self.mark_closed()?;
            return Ok(());
        }
        if let Some(waiter) = close_wait {
            let _ = waiter.await;
        }
        Ok(())
    }

    pub async fn state(&self) -> Result<serde_json::Value> {
        let lifecycle = self.lifecycle();
        let after_turn_count = self
            .inner
            .after_turn_queue
            .lock()
            .map_err(|_| Error::integration("after_turn_queue mutex poisoned"))?
            .len();
        let after_run_count = self
            .inner
            .after_run_queue
            .lock()
            .map_err(|_| Error::integration("after_run_queue mutex poisoned"))?
            .len();

        let cx = AgentCx::for_request();
        let agent_session = self
            .inner
            .agent_session
            .lock(cx.cx())
            .await
            .map_err(|err| Error::integration(err.to_string()))?;
        let session = agent_session
            .session
            .lock(cx.cx())
            .await
            .map_err(|err| Error::integration(err.to_string()))?;
        let last_delivery_mode = self
            .inner
            .deliveries
            .lock()
            .map_err(|_| Error::integration("delivery history mutex poisoned"))?
            .last()
            .copied()
            .map(delivery_mode_name);

        Ok(json!({
            "sessionId": self.inner.session_id,
            "sessionPath": self.inner.session_path.display().to_string(),
            "workspace": self.inner.workspace.display().to_string(),
            "model": state_model_value(&session),
            "configuredSystemPrompt": self.inner.configured_system_prompt,
            "mcpServers": session.header.mcp_servers,
            "messageCount": session.linear_messages().len(),
            "lastDeliveryMode": last_delivery_mode,
            "lifecycle": lifecycle_name(lifecycle),
            "running": matches!(lifecycle, PrehenAgentLifecycle::Running),
            "afterTurnPendingCount": after_turn_count,
            "afterRunPendingCount": after_run_count,
            "lastActivityAt": self.inner.last_activity_at_ms.load(Ordering::SeqCst),
            "idleSince": self.inner.idle_since_ms.load(Ordering::SeqCst),
            "aborted": self.inner.last_aborted.load(Ordering::SeqCst),
        }))
    }

    pub async fn messages(&self) -> Result<Vec<Message>> {
        let cx = AgentCx::for_request();
        let agent_session = self
            .inner
            .agent_session
            .lock(cx.cx())
            .await
            .map_err(|err| Error::integration(err.to_string()))?;
        let session = agent_session
            .session
            .lock(cx.cx())
            .await
            .map_err(|err| Error::integration(err.to_string()))?;
        Ok(session.linear_messages())
    }

    pub(crate) async fn session_snapshot(&self) -> Result<Session> {
        let cx = AgentCx::for_request();
        let agent_session = self
            .inner
            .agent_session
            .lock(cx.cx())
            .await
            .map_err(|err| Error::integration(err.to_string()))?;
        let session = agent_session
            .session
            .lock(cx.cx())
            .await
            .map_err(|err| Error::integration(err.to_string()))?;
        Ok(session.clone())
    }

    fn start_run_now(
        &self,
        request: PrehenAgentMessageRequest,
        origin: PrehenAgentRunOrigin,
    ) -> Result<()> {
        if matches!(origin, PrehenAgentRunOrigin::AfterRun)
            && (!self.inner.after_run_auto_resume.load(Ordering::SeqCst)
                || self.inner.abort_in_progress.load(Ordering::SeqCst))
        {
            self.inner
                .after_run_queue
                .lock()
                .map_err(|_| Error::integration("after_run_queue mutex poisoned"))?
                .push_front(request);
            return Ok(());
        }
        {
            let mut lifecycle = self
                .inner
                .lifecycle
                .lock()
                .map_err(|_| Error::integration("lifecycle mutex poisoned"))?;
            match *lifecycle {
                PrehenAgentLifecycle::Idle => {
                    *lifecycle = PrehenAgentLifecycle::Running;
                    self.inner.idle_since_ms.store(0, Ordering::SeqCst);
                }
                PrehenAgentLifecycle::Running => {
                    return Err(Error::session("session is busy: run already in progress"));
                }
                PrehenAgentLifecycle::Closing => {
                    return Err(Error::session("session is closing"));
                }
                PrehenAgentLifecycle::Closed => {
                    return Err(Error::session("session is closed"));
                }
            }
        }

        self.inner
            .last_activity_at_ms
            .store(now_millis(), Ordering::SeqCst);
        let run_handle = self.clone();
        let run_origin = origin;
        let _ = self.inner.runtime.handle().spawn(Box::pin(async move {
            run_handle.run_request(request, run_origin).await;
        }));
        self.notify_driver();
        Ok(())
    }

    fn enqueue_after_turn(&self, request: PrehenAgentMessageRequest) -> Result<()> {
        match self.lifecycle() {
            PrehenAgentLifecycle::Idle => {
                self.start_run_now(request, PrehenAgentRunOrigin::Immediate)
            }
            PrehenAgentLifecycle::Running => {
                self.inner
                    .after_turn_queue
                    .lock()
                    .map_err(|_| Error::integration("after_turn_queue mutex poisoned"))?
                    .push_back(request);
                self.inner
                    .last_activity_at_ms
                    .store(now_millis(), Ordering::SeqCst);
                self.notify_driver();
                Ok(())
            }
            PrehenAgentLifecycle::Closing => Err(Error::session("session is closing")),
            PrehenAgentLifecycle::Closed => Err(Error::session("session is closed")),
        }
    }

    fn enqueue_after_run(&self, request: PrehenAgentMessageRequest) -> Result<()> {
        match self.lifecycle() {
            PrehenAgentLifecycle::Idle => {
                self.start_run_now(request, PrehenAgentRunOrigin::Immediate)
            }
            PrehenAgentLifecycle::Running => {
                self.inner
                    .after_run_queue
                    .lock()
                    .map_err(|_| Error::integration("after_run_queue mutex poisoned"))?
                    .push_back(request);
                self.inner
                    .last_activity_at_ms
                    .store(now_millis(), Ordering::SeqCst);
                self.notify_driver();
                Ok(())
            }
            PrehenAgentLifecycle::Closing => Err(Error::session("session is closing")),
            PrehenAgentLifecycle::Closed => Err(Error::session("session is closed")),
        }
    }

    fn notify_driver(&self) {
        self.inner.driver_notify.notify_waiters();
    }

    fn queue_event(&self, event: PrehenAgentEvent) {
        let mut dispatch = match self.inner.event_dispatch.lock() {
            Ok(dispatch) => dispatch,
            Err(_) => return,
        };
        if let Some(sink) = dispatch.sink.clone() {
            drop(dispatch);
            sink(event);
            return;
        }
        dispatch.pending.push(event);
    }

    fn handle_agent_event(&self, event: AgentEvent) {
        match event {
            AgentEvent::MessageUpdate {
                assistant_message_event: AssistantMessageEvent::TextDelta { delta, .. },
                ..
            } => self.queue_event(PrehenAgentEvent::MessageUpdate { delta }),
            AgentEvent::MessageUpdate {
                assistant_message_event: AssistantMessageEvent::Error { error, .. },
                ..
            } => self.queue_event(PrehenAgentEvent::Error {
                message: error
                    .error_message
                    .clone()
                    .unwrap_or_else(|| "assistant message error".to_string()),
            }),
            AgentEvent::AgentEnd { error, .. } => {
                if let Some(message) = error {
                    self.queue_event(PrehenAgentEvent::Error { message });
                }
                self.queue_event(PrehenAgentEvent::AgentEnd);
            }
            _ => {}
        }
    }

    fn lifecycle(&self) -> PrehenAgentLifecycle {
        self.inner
            .lifecycle
            .lock()
            .map(|guard| *guard)
            .unwrap_or(PrehenAgentLifecycle::Closed)
    }

    fn is_running(&self) -> bool {
        matches!(self.lifecycle(), PrehenAgentLifecycle::Running)
    }

    #[cfg(test)]
    fn release_paused_test_run(&self) {
        self.inner
            .test_state
            .run_release_requested
            .store(true, Ordering::SeqCst);
        self.inner.test_state.run_release_notify.notify_waiters();
    }

    #[cfg(test)]
    fn test_force_setup_failure(&self) {
        self.inner
            .test_state
            .force_setup_failure
            .store(true, Ordering::SeqCst);
    }

    #[cfg(test)]
    fn test_pause_next_run(&self) {
        self.inner
            .test_state
            .pause_next_run
            .store(true, Ordering::SeqCst);
        self.inner
            .test_state
            .run_paused
            .store(false, Ordering::SeqCst);
        self.inner
            .test_state
            .run_release_requested
            .store(false, Ordering::SeqCst);
    }

    #[cfg(test)]
    async fn test_wait_until_run_paused(&self) {
        while !self.inner.test_state.run_paused.load(Ordering::SeqCst) {
            self.inner.test_state.run_paused_notify.notified().await;
        }
    }
}

impl PrehenAgentSessionHandle {
    fn pop_after_run(&self) -> Result<Option<PrehenAgentMessageRequest>> {
        if !self.inner.after_run_auto_resume.load(Ordering::SeqCst) {
            return Ok(None);
        }
        self.inner
            .after_run_queue
            .lock()
            .map_err(|_| Error::integration("after_run_queue mutex poisoned"))
            .map(|mut queue| queue.pop_front())
    }

    fn clear_pending_queues(&self) -> Result<()> {
        self.inner
            .after_turn_queue
            .lock()
            .map_err(|_| Error::integration("after_turn_queue mutex poisoned"))?
            .clear();
        self.inner
            .after_run_queue
            .lock()
            .map_err(|_| Error::integration("after_run_queue mutex poisoned"))?
            .clear();
        Ok(())
    }

    fn current_abort_handle(&self) -> Result<Option<AbortHandle>> {
        self.inner
            .current_abort
            .lock()
            .map_err(|_| Error::integration("current_abort mutex poisoned"))
            .map(|slot| slot.clone())
    }

    fn promote_after_turn_to_after_run(&self) -> Result<()> {
        let drained = {
            let mut after_turn = self
                .inner
                .after_turn_queue
                .lock()
                .map_err(|_| Error::integration("after_turn_queue mutex poisoned"))?;
            after_turn.drain(..).collect::<Vec<_>>()
        };
        if drained.is_empty() {
            return Ok(());
        }
        let mut after_run = self
            .inner
            .after_run_queue
            .lock()
            .map_err(|_| Error::integration("after_run_queue mutex poisoned"))?;
        for request in drained.into_iter().rev() {
            after_run.push_front(request);
        }
        Ok(())
    }

    fn mark_closed(&self) -> Result<()> {
        {
            let mut lifecycle = self
                .inner
                .lifecycle
                .lock()
                .map_err(|_| Error::integration("lifecycle mutex poisoned"))?;
            if matches!(*lifecycle, PrehenAgentLifecycle::Closed) {
                return Ok(());
            }
            *lifecycle = PrehenAgentLifecycle::Closed;
        }

        let now = now_millis();
        self.inner.last_activity_at_ms.store(now, Ordering::SeqCst);
        self.inner.idle_since_ms.store(now, Ordering::SeqCst);

        let waiters = self
            .inner
            .close_waiters
            .lock()
            .map_err(|_| Error::integration("close_waiters mutex poisoned"))
            .map(|mut waiters| std::mem::take(&mut *waiters))?;
        for waiter in waiters {
            let _ = waiter.send(());
        }
        self.notify_driver();
        Ok(())
    }

    async fn wait_until_not_running(&self) {
        while self.is_running() {
            self.inner.driver_notify.notified().await;
        }
    }

    async fn driver_loop(self) {
        loop {
            match self.lifecycle() {
                PrehenAgentLifecycle::Idle => match self.pop_after_run() {
                    Ok(Some(next)) => {
                        if let Err(err) = self.start_run_now(next, PrehenAgentRunOrigin::AfterRun) {
                            self.queue_event(PrehenAgentEvent::Error {
                                message: err.to_string(),
                            });
                            self.notify_driver();
                        }
                    }
                    Ok(None) => {
                        self.inner.driver_notify.notified().await;
                    }
                    Err(err) => {
                        self.queue_event(PrehenAgentEvent::Error {
                            message: err.to_string(),
                        });
                        self.inner.driver_notify.notified().await;
                    }
                },
                PrehenAgentLifecycle::Running => {
                    self.inner.driver_notify.notified().await;
                }
                PrehenAgentLifecycle::Closing => {
                    if !self.is_running() {
                        let _ = self.mark_closed();
                        continue;
                    }
                    self.inner.driver_notify.notified().await;
                }
                PrehenAgentLifecycle::Closed => break,
            }
        }
    }

    async fn run_request(&self, request: PrehenAgentMessageRequest, origin: PrehenAgentRunOrigin) {
        let (abort_handle, abort_signal) = AbortHandle::new();
        if let Ok(mut current_abort) = self.inner.current_abort.lock() {
            *current_abort = Some(abort_handle);
        }

        if let Ok(mut current_run_info) = self.inner.current_run_info.lock() {
            *current_run_info = Some(PrehenCurrentRun {
                request: request.clone(),
                origin,
            });
        }

        #[cfg(test)]
        self.maybe_pause_test_run().await;

        let outcome: Result<Option<(StopReason, Option<String>)>> = async {
            #[cfg(test)]
            if self
                .inner
                .test_state
                .force_setup_failure
                .swap(false, Ordering::SeqCst)
            {
                return Err(Error::session("forced setup failure"));
            }

            let cx = AgentCx::for_request();
            let mut agent_session = self
                .inner
                .agent_session
                .lock(cx.cx())
                .await
                .map_err(|err| Error::integration(err.to_string()))?;

            self.ensure_mcp_tools_loaded(&mut agent_session).await?;

            let handle = self.clone();
            let event_handler = move |event| handle.handle_agent_event(event);

            let message = if request.images.is_empty() {
                agent_session
                    .run_text_with_abort(request.message.clone(), Some(abort_signal), event_handler)
                    .await?
            } else {
                agent_session
                    .run_with_content_with_abort(
                        build_prompt_content_blocks(&request.message, &request.images),
                        Some(abort_signal),
                        event_handler,
                    )
                    .await?
            };

            Ok(Some((message.stop_reason, message.error_message.clone())))
        }
        .await;

        if let Ok(mut current_abort) = self.inner.current_abort.lock() {
            *current_abort = None;
        }

        self.finish_run(outcome);
    }

    fn finish_run(&self, outcome: Result<Option<(StopReason, Option<String>)>>) {
        let current_run = self
            .inner
            .current_run_info
            .lock()
            .map(|mut slot| slot.take())
            .unwrap_or(None);
        let abort_in_progress = self.inner.abort_in_progress.load(Ordering::SeqCst);

        let now = now_millis();
        self.inner.last_activity_at_ms.store(now, Ordering::SeqCst);

        if let Err(err) = self.promote_after_turn_to_after_run() {
            self.queue_event(PrehenAgentEvent::Error {
                message: err.to_string(),
            });
        }

        let aborted = match &outcome {
            Ok(Some((stop_reason, _))) => matches!(stop_reason, StopReason::Aborted),
            _ => false,
        };
        self.inner.last_aborted.store(aborted, Ordering::SeqCst);

        if let Ok(mut lifecycle) = self.inner.lifecycle.lock() {
            if matches!(*lifecycle, PrehenAgentLifecycle::Running) {
                *lifecycle = PrehenAgentLifecycle::Idle;
                self.inner.idle_since_ms.store(now, Ordering::SeqCst);
            }
        }

        let auto_resume = self.inner.after_run_auto_resume.load(Ordering::SeqCst);

        if !auto_resume || abort_in_progress {
            if let Some(run) = current_run {
                if matches!(run.origin, PrehenAgentRunOrigin::AfterRun) {
                    let _ = self
                        .inner
                        .after_run_queue
                        .lock()
                        .map(|mut queue| queue.push_front(run.request.clone()));
                }
            }
        }

        match outcome {
            Ok(Some((stop_reason, error_message))) => {
                if matches!(stop_reason, StopReason::Error | StopReason::Aborted) {
                    self.queue_event(PrehenAgentEvent::Error {
                        message: error_message.unwrap_or_else(|| "agent run failed".to_string()),
                    });
                }
            }
            Ok(None) => {}
            Err(err) => {
                self.queue_event(PrehenAgentEvent::Error {
                    message: err.to_string(),
                });
            }
        }

        if abort_in_progress {
            self.inner.abort_in_progress.store(false, Ordering::SeqCst);
        }

        self.notify_driver();
    }

    #[cfg(test)]
    async fn maybe_pause_test_run(&self) {
        if !self
            .inner
            .test_state
            .pause_next_run
            .swap(false, Ordering::SeqCst)
        {
            return;
        }

        self.inner
            .test_state
            .run_paused
            .store(true, Ordering::SeqCst);
        self.inner.test_state.run_paused_notify.notify_waiters();

        while !self
            .inner
            .test_state
            .run_release_requested
            .load(Ordering::SeqCst)
        {
            self.inner.test_state.run_release_notify.notified().await;
        }

        self.inner
            .test_state
            .run_paused
            .store(false, Ordering::SeqCst);
        self.inner
            .test_state
            .run_release_requested
            .store(false, Ordering::SeqCst);
    }

    async fn ensure_mcp_tools_loaded(&self, agent_session: &mut AgentSession) -> Result<()> {
        if self.inner.mcp_tools_loaded.load(Ordering::SeqCst) {
            return Ok(());
        }

        let cx = AgentCx::for_request();
        let session = agent_session
            .session
            .lock(cx.cx())
            .await
            .map_err(|err| Error::integration(err.to_string()))?
            .clone();

        if session.header.mcp_servers.is_empty() {
            self.inner.mcp_tools_loaded.store(true, Ordering::SeqCst);
            return Ok(());
        }

        let tools = build_session_tool_registry(&session).await?;
        agent_session.extend_tools(tools);
        self.inner.mcp_tools_loaded.store(true, Ordering::SeqCst);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::VecDeque;
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use std::thread::{self, JoinHandle};
    use std::time::{Duration, Instant};
    use tempfile::tempdir;

    #[derive(Clone)]
    struct TestHttpResponse {
        status: u16,
        headers: Vec<(String, String)>,
        body: Vec<u8>,
    }

    struct TestHttpServer {
        base_url: String,
        requests: Arc<Mutex<Vec<String>>>,
        stop: Arc<AtomicBool>,
        join: Option<JoinHandle<()>>,
    }

    impl TestHttpServer {
        fn start(responses: Vec<TestHttpResponse>) -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").expect("bind test server");
            listener
                .set_nonblocking(true)
                .expect("set nonblocking listener");
            let addr = listener.local_addr().expect("local addr");
            let responses = Arc::new(Mutex::new(VecDeque::from(responses)));
            let requests = Arc::new(Mutex::new(Vec::new()));
            let stop = Arc::new(AtomicBool::new(false));

            let thread_responses = responses.clone();
            let thread_requests = requests.clone();
            let thread_stop = stop.clone();

            let join = thread::spawn(move || {
                while !thread_stop.load(Ordering::SeqCst) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            handle_connection(&mut stream, &thread_responses, &thread_requests);
                        }
                        Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(10));
                        }
                        Err(_) => break,
                    }
                }
            });

            Self {
                base_url: format!("http://{}", addr),
                requests,
                stop,
                join: Some(join),
            }
        }

        fn base_url(&self) -> &str {
            &self.base_url
        }

        fn requests(&self) -> Vec<String> {
            self.requests.lock().expect("requests").clone()
        }
    }

    impl Drop for TestHttpServer {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::SeqCst);
            let _ = TcpStream::connect(self.base_url.trim_start_matches("http://"));
            if let Some(join) = self.join.take() {
                let _ = join.join();
            }
        }
    }

    fn handle_connection(
        stream: &mut TcpStream,
        responses: &Arc<Mutex<VecDeque<TestHttpResponse>>>,
        requests: &Arc<Mutex<Vec<String>>>,
    ) {
        stream.set_nonblocking(false).expect("set blocking stream");
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .expect("set read timeout");

        let mut buffer = Vec::new();
        let mut temp = [0_u8; 4096];
        let header_end;
        loop {
            let read = stream.read(&mut temp).expect("read request");
            if read == 0 {
                return;
            }
            buffer.extend_from_slice(&temp[..read]);
            if let Some(idx) = find_header_end(&buffer) {
                header_end = idx;
                break;
            }
        }

        let header_text = String::from_utf8_lossy(&buffer[..header_end]).to_string();
        let content_length = header_text
            .lines()
            .find_map(|line| {
                let (name, value) = line.split_once(':')?;
                if name.eq_ignore_ascii_case("content-length") {
                    value.trim().parse::<usize>().ok()
                } else {
                    None
                }
            })
            .unwrap_or(0);

        let body_start = header_end + 4;
        while buffer.len().saturating_sub(body_start) < content_length {
            let read = stream.read(&mut temp).expect("read request body");
            if read == 0 {
                break;
            }
            buffer.extend_from_slice(&temp[..read]);
        }

        requests.lock().expect("requests").push(header_text);

        let response = responses
            .lock()
            .expect("responses")
            .pop_front()
            .unwrap_or_else(|| TestHttpResponse {
                status: 500,
                headers: vec![("Content-Type".to_string(), "text/plain".to_string())],
                body: b"missing queued response".to_vec(),
            });

        let mut raw = format!(
            "HTTP/1.1 {} {}\r\nContent-Length: {}\r\nConnection: close\r\n",
            response.status,
            status_reason(response.status),
            response.body.len()
        )
        .into_bytes();
        for (name, value) in response.headers {
            raw.extend_from_slice(format!("{name}: {value}\r\n").as_bytes());
        }
        raw.extend_from_slice(b"\r\n");
        raw.extend_from_slice(&response.body);
        stream.write_all(&raw).expect("write response");
    }

    fn find_header_end(buffer: &[u8]) -> Option<usize> {
        buffer.windows(4).position(|window| window == b"\r\n\r\n")
    }

    fn status_reason(status: u16) -> &'static str {
        match status {
            200 => "OK",
            500 => "Internal Server Error",
            _ => "OK",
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

    fn responses_sse_body_repeated(delta: &str, repeats: usize) -> String {
        let mut parts = Vec::with_capacity((repeats * 3) + 3);
        for idx in 0..repeats {
            parts.push("event: response.output_text.delta".to_string());
            parts.push(format!(
                r#"data: {{"type":"response.output_text.delta","item_id":"msg_1","content_index":0,"delta":"{delta}-{idx}"}}"#
            ));
            parts.push(String::new());
        }
        parts.push("event: response.completed".to_string());
        parts.push(
            r#"data: {"type":"response.completed","response":{"incomplete_details":null,"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}"#
                .to_string(),
        );
        parts.push(String::new());
        parts.join("\n")
    }

    fn response_queue_server(bodies: Vec<String>) -> TestHttpServer {
        TestHttpServer::start(
            bodies
                .into_iter()
                .map(|body| TestHttpResponse {
                    status: 200,
                    headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
                    body: body.into_bytes(),
                })
                .collect(),
        )
    }

    fn runtime_block_on<F, T>(runtime: &PrehenAgentRuntime, future: F) -> Result<T>
    where
        F: Future<Output = Result<T>> + Send + 'static,
        T: Send + 'static,
    {
        let rt = runtime.runtime();
        let join = runtime.handle().spawn(Box::pin(future));
        rt.block_on(join)
            .map_err(|err| Error::integration(format!("runtime join failed: {err}")))
    }

    fn wait_for_embed_state<F>(
        runtime: &PrehenAgentRuntime,
        handle: &PrehenAgentSessionHandle,
        timeout: Duration,
        mut predicate: F,
    ) -> serde_json::Value
    where
        F: FnMut(&serde_json::Value) -> bool,
    {
        let started = Instant::now();
        loop {
            let session = handle.clone();
            let state =
                runtime_block_on(runtime, async move { session.state().await }).expect("state");
            if predicate(&state) {
                return state;
            }
            assert!(
                started.elapsed() < timeout,
                "timed out waiting for embed state; last_state={state:?}"
            );
            thread::sleep(Duration::from_millis(15));
        }
    }

    fn wait_for_request_count(
        server: &TestHttpServer,
        target: usize,
        timeout: Duration,
    ) -> Vec<String> {
        let started = Instant::now();
        loop {
            let requests = server.requests();
            if requests.len() >= target {
                return requests;
            }
            assert!(
                started.elapsed() < timeout,
                "timed out waiting for request count >= {target}; current={}",
                requests.len()
            );
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn open_embed_session(
        runtime: &PrehenAgentRuntime,
        base_url: &str,
        session_id: &str,
    ) -> (tempfile::TempDir, PrehenAgentSessionHandle) {
        let temp = tempdir().expect("tempdir");
        let session_dir = temp.path().join("sessions");
        let workspace = temp.path().join("workspace");
        std::fs::create_dir_all(&session_dir).expect("sessions dir");
        std::fs::create_dir_all(&workspace).expect("workspace dir");

        let runtime_for_open = runtime.clone();
        let config = PrehenAgentSessionConfig {
            model: "openai/gpt-5-mini".to_string(),
            session_dir,
            session_id: session_id.to_string(),
            workspace,
            system_prompt: "You are Prehen Agent.".to_string(),
            base_url: format!("{base_url}/v1"),
            api_key: "secret".to_string(),
            mcp_url: None,
            mcp_token: None,
        };
        let handle = runtime_block_on(runtime, async move {
            runtime_for_open.open_session(config).await
        })
        .expect("open embed session");

        (temp, handle)
    }

    #[test]
    fn embedded_abort_with_follow_up_does_not_autostart_after_run_queue() {
        let server = response_queue_server(vec![
            responses_sse_body("after-abort-immediate"),
            responses_sse_body("after-abort-followup"),
        ]);
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, handle) =
            open_embed_session(&runtime, server.base_url(), "embed-abort-follow-up");

        handle.test_pause_next_run();

        let send_handle = handle.clone();
        runtime_block_on(&runtime, async move {
            send_handle
                .send_message(
                    PrehenAgentMessageRequest {
                        message: "start".to_string(),
                        images: vec![],
                    },
                    PrehenAgentDeliveryMode::Immediate,
                )
                .await
        })
        .expect("send immediate");

        let paused_handle = handle.clone();
        runtime_block_on(&runtime, async move {
            paused_handle.test_wait_until_run_paused().await;
            Ok(())
        })
        .expect("wait for paused run");

        let follow_up_handle = handle.clone();
        runtime_block_on(&runtime, async move {
            follow_up_handle
                .send_message(
                    PrehenAgentMessageRequest {
                        message: "queued follow up".to_string(),
                        images: vec![],
                    },
                    PrehenAgentDeliveryMode::FollowUp,
                )
                .await
        })
        .expect("enqueue follow_up");

        let _ = wait_for_embed_state(&runtime, &handle, Duration::from_secs(4), |state| {
            state["lifecycle"] == "running"
                && state["afterRunPendingCount"].as_u64().unwrap_or_default() == 1
        });

        let abort_handle = handle.clone();
        runtime_block_on(&runtime, async move { abort_handle.abort().await }).expect("abort");

        let after_abort =
            wait_for_embed_state(&runtime, &handle, Duration::from_secs(8), |state| {
                state["lifecycle"] == "idle"
                    && state["afterRunPendingCount"].as_u64().unwrap_or_default() == 1
            });
        assert_eq!(after_abort["running"], false);

        thread::sleep(Duration::from_millis(300));
        let idle_check = runtime_block_on(&runtime, {
            let handle = handle.clone();
            async move { handle.state().await }
        })
        .expect("idle state");
        assert_eq!(idle_check["lifecycle"], "idle");
        assert_eq!(
            idle_check["afterRunPendingCount"]
                .as_u64()
                .unwrap_or_default(),
            1
        );
        assert_eq!(server.requests().len(), 0);

        let resume_handle = handle.clone();
        runtime_block_on(&runtime, async move {
            resume_handle
                .send_message(
                    PrehenAgentMessageRequest {
                        message: "after abort".to_string(),
                        images: vec![],
                    },
                    PrehenAgentDeliveryMode::Immediate,
                )
                .await
        })
        .expect("send after abort");

        let requests = wait_for_request_count(&server, 2, Duration::from_secs(8));
        assert_eq!(requests.len(), 2);

        let final_state =
            wait_for_embed_state(&runtime, &handle, Duration::from_secs(8), |state| {
                state["lifecycle"] == "idle" && state["afterRunPendingCount"] == 0
            });
        assert_eq!(final_state["afterRunPendingCount"], 0);
    }

    #[test]
    fn embedded_close_session_waits_for_settled_shutdown() {
        let server = response_queue_server(vec![responses_sse_body_repeated("slow", 20_000)]);
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, handle) = open_embed_session(&runtime, server.base_url(), "embed-close");

        let send_handle = handle.clone();
        runtime_block_on(&runtime, async move {
            send_handle
                .send_message(
                    PrehenAgentMessageRequest {
                        message: "hello close".to_string(),
                        images: vec![],
                    },
                    PrehenAgentDeliveryMode::Immediate,
                )
                .await
        })
        .expect("start immediate");

        let _ = wait_for_embed_state(&runtime, &handle, Duration::from_secs(8), |state| {
            state["lifecycle"] == "running"
        });

        let close_handle = handle.clone();
        runtime_block_on(&runtime, async move { close_handle.close().await }).expect("close");

        let closed_state =
            wait_for_embed_state(&runtime, &handle, Duration::from_secs(8), |state| {
                state["lifecycle"] == "closed"
            });
        assert_eq!(closed_state["running"], false);

        let send_after_close = handle.clone();
        let err = runtime_block_on(&runtime, async move {
            send_after_close
                .send_message(
                    PrehenAgentMessageRequest {
                        message: "after close".to_string(),
                        images: vec![],
                    },
                    PrehenAgentDeliveryMode::Immediate,
                )
                .await
        })
        .expect_err("closed session rejects new sends");
        assert!(
            err.to_string().contains("closed") || err.to_string().contains("closing"),
            "unexpected error: {err}"
        );
    }

    #[test]
    fn embedded_run_setup_failure_returns_to_idle() {
        let server = response_queue_server(vec![responses_sse_body("pong")]);
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, handle) =
            open_embed_session(&runtime, server.base_url(), "embed-setup-failure");

        handle.test_force_setup_failure();

        let send_handle = handle.clone();
        runtime_block_on(&runtime, async move {
            send_handle
                .send_message(
                    PrehenAgentMessageRequest {
                        message: "should fail".to_string(),
                        images: vec![],
                    },
                    PrehenAgentDeliveryMode::Immediate,
                )
                .await
        })
        .expect("start immediate despite forced failure");

        let idle_state = wait_for_embed_state(&runtime, &handle, Duration::from_secs(4), |state| {
            state["lifecycle"] == "idle"
        });
        assert_eq!(idle_state["running"], false);
    }

    #[test]
    fn embedded_idle_abort_keeps_aborted_flag_false() {
        let server = response_queue_server(vec![responses_sse_body("pong")]);
        let runtime = PrehenAgentRuntime::new().expect("runtime");
        let (_temp, handle) = open_embed_session(&runtime, server.base_url(), "embed-idle-abort");

        let initial_state = runtime_block_on(&runtime, {
            let handle = handle.clone();
            async move { handle.state().await }
        })
        .expect("initial state");
        assert_eq!(initial_state["lifecycle"], "idle");
        assert_eq!(initial_state["aborted"], false);

        let abort_handle = handle.clone();
        runtime_block_on(&runtime, async move { abort_handle.abort().await }).expect("abort idle");

        let after_abort = runtime_block_on(&runtime, async move { handle.state().await })
            .expect("state after idle abort");
        assert_eq!(after_abort["lifecycle"], "idle");
        assert_eq!(after_abort["running"], false);
        assert_eq!(after_abort["aborted"], false);
    }
}

fn build_user_content(message: &str, images: &[UserContent]) -> UserContent {
    if images.is_empty() {
        return UserContent::Text(message.to_string());
    }

    let mut blocks = Vec::new();
    if !message.trim().is_empty() {
        blocks.push(ContentBlock::Text(TextContent::new(message.to_string())));
    }

    for image in images {
        match image {
            UserContent::Text(text) => {
                blocks.push(ContentBlock::Text(TextContent::new(text.clone())));
            }
            UserContent::Blocks(image_blocks) => blocks.extend(image_blocks.clone()),
        }
    }

    UserContent::Blocks(blocks)
}

fn build_prompt_content_blocks(message: &str, images: &[UserContent]) -> Vec<ContentBlock> {
    match build_user_content(message, images) {
        UserContent::Text(text) => vec![ContentBlock::Text(TextContent::new(text))],
        UserContent::Blocks(blocks) => blocks,
    }
}

fn build_mcp_servers(
    mcp_url: Option<String>,
    mcp_token: Option<String>,
) -> Result<Vec<McpServerConfig>> {
    match mcp_url {
        Some(url) => McpServerConfig::from_cli_lists(vec![url], mcp_token.into_iter().collect()),
        None => Ok(Vec::new()),
    }
}

fn delivery_mode_name(mode: PrehenAgentDeliveryMode) -> &'static str {
    match mode {
        PrehenAgentDeliveryMode::Immediate => "immediate",
        PrehenAgentDeliveryMode::Steer => "steer",
        PrehenAgentDeliveryMode::FollowUp => "follow_up",
    }
}

fn state_model_value(session: &Session) -> serde_json::Value {
    match (
        session.header.provider.as_deref(),
        session.header.model_id.as_deref(),
    ) {
        (Some(provider), Some(model_id)) => json!(format!("{provider}/{model_id}")),
        (_, Some(model_id)) => json!(model_id),
        _ => serde_json::Value::Null,
    }
}

fn lifecycle_name(lifecycle: PrehenAgentLifecycle) -> &'static str {
    match lifecycle {
        PrehenAgentLifecycle::Idle => "idle",
        PrehenAgentLifecycle::Running => "running",
        PrehenAgentLifecycle::Closing => "closing",
        PrehenAgentLifecycle::Closed => "closed",
    }
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}
