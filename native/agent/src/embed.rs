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
use asupersync::sync::Mutex;
use serde_json::json;
use std::future::Future;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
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
    inner: Arc<PiSessionInner>,
}

struct PiSessionInner {
    runtime: PrehenAgentRuntime,
    agent_session: Mutex<AgentSession>,
    event_dispatch: StdMutex<EventDispatch>,
    session_path: PathBuf,
    session_id: String,
    workspace: PathBuf,
    configured_system_prompt: String,
    aborted: AtomicBool,
    mcp_tools_loaded: AtomicBool,
    current_abort: StdMutex<Option<AbortHandle>>,
    deliveries: StdMutex<Vec<PrehenAgentDeliveryMode>>,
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

        let handle = PrehenAgentSessionHandle {
            inner: Arc::new(PiSessionInner {
                runtime: self.clone(),
                agent_session: Mutex::new(agent_session),
                event_dispatch: StdMutex::new(EventDispatch::default()),
                session_path,
                session_id: config.session_id,
                workspace: config.workspace,
                configured_system_prompt: config.system_prompt,
                aborted: AtomicBool::new(false),
                mcp_tools_loaded: AtomicBool::new(false),
                current_abort: StdMutex::new(None),
                deliveries: StdMutex::new(Vec::new()),
            }),
        };

        handle.queue_event(PrehenAgentEvent::Session {
            id: handle.inner.session_id.clone(),
            cwd: handle.inner.workspace.clone(),
        });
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
        if self.inner.aborted.load(Ordering::SeqCst) {
            return Err(Error::Aborted);
        }

        if let Ok(mut deliveries) = self.inner.deliveries.lock() {
            deliveries.push(delivery);
        }
        self.inner.aborted.store(false, Ordering::SeqCst);

        let content_blocks = build_prompt_content_blocks(&request.message, &request.images);
        let (abort_handle, abort_signal) = AbortHandle::new();

        if let Ok(mut current_abort) = self.inner.current_abort.lock() {
            *current_abort = Some(abort_handle);
        }

        let result = {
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

            match delivery {
                PrehenAgentDeliveryMode::Immediate
                | PrehenAgentDeliveryMode::Steer
                | PrehenAgentDeliveryMode::FollowUp => {
                    if request.images.is_empty() {
                        agent_session
                            .run_text_with_abort(
                                request.message.clone(),
                                Some(abort_signal),
                                event_handler,
                            )
                            .await
                    } else {
                        agent_session
                            .run_with_content_with_abort(
                                content_blocks,
                                Some(abort_signal),
                                event_handler,
                            )
                            .await
                    }
                }
            }
        };

        if let Ok(mut current_abort) = self.inner.current_abort.lock() {
            *current_abort = None;
        }

        match result {
            Ok(message) => {
                if matches!(message.stop_reason, StopReason::Error | StopReason::Aborted) {
                    Err(Error::integration(
                        message
                            .error_message
                            .unwrap_or_else(|| "agent run failed".to_string()),
                    ))
                } else {
                    Ok(())
                }
            }
            Err(err) => {
                self.queue_event(PrehenAgentEvent::Error {
                    message: err.to_string(),
                });
                Err(err)
            }
        }
    }

    pub async fn abort(&self) -> Result<()> {
        self.inner.aborted.store(true, Ordering::SeqCst);

        if let Ok(current_abort) = self.inner.current_abort.lock() {
            if let Some(abort_handle) = current_abort.as_ref() {
                abort_handle.abort();
            }
        }

        Ok(())
    }

    pub async fn state(&self) -> Result<serde_json::Value> {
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
            .ok()
            .and_then(|deliveries| deliveries.last().copied())
            .map(delivery_mode_name);
        Ok(json!({
            "sessionId": self.inner.session_id,
            "sessionPath": self.inner.session_path.display().to_string(),
            "workspace": self.inner.workspace.display().to_string(),
            "model": state_model_value(&session),
            "configuredSystemPrompt": self.inner.configured_system_prompt,
            "mcpServers": session.header.mcp_servers,
            "messageCount": session.linear_messages().len(),
            "aborted": self.inner.aborted.load(Ordering::SeqCst),
            "lastDeliveryMode": last_delivery_mode,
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
                assistant_message_event:
                    AssistantMessageEvent::Error { error, .. },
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
