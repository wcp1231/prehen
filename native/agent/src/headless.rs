//! Headless `prehen-agent run` bootstrap.
//!
//! This module validates CLI input and adapts it onto the embedding facade.

use crate::cli;
use crate::config::Config;
use crate::embed::{PrehenAgentRuntime, PrehenAgentSessionConfig};
use crate::error::{Error, Result};
use crate::mcp::bridge::McpToolBridge;
use crate::mcp::session_context::McpServerConfig;
use crate::models::{ModelEntry, parse_gateway_model_entry_with_api_key};
use crate::package_manager::PackageManager;
use crate::resources::{ResourceCliOptions, ResourceLoader};
use crate::rpc::{RpcOptions, run_stdio};
use crate::session::Session;
use crate::tools::ToolRegistry;
use std::env;
use std::path::{Path, PathBuf};

/// Validated options for `prehen-agent run`.
#[derive(Debug, Clone)]
pub struct HeadlessRunOptions {
    pub stdio_json: bool,
    pub model: String,
    pub workspace: PathBuf,
    pub session_dir: PathBuf,
    pub session_id: String,
    pub system_prompt: String,
    pub mcp_url: Vec<String>,
    pub mcp_token: Vec<String>,
    pub mcp_servers: Vec<McpServerConfig>,
}

#[derive(Debug, Clone)]
pub struct ValidatedHeadlessStartup {
    pub options: HeadlessRunOptions,
    pub base_url: String,
    pub api_key: String,
    pub model_entry: ModelEntry,
}

fn session_id_is_safe(session_id: &str) -> bool {
    !matches!(session_id, "." | "..")
        && session_id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_'))
}

pub fn validate_run_options(options: &HeadlessRunOptions) -> Result<()> {
    if !options.stdio_json {
        return Err(Error::validation(
            "--stdio-json is required for headless run mode",
        ));
    }

    if options.workspace.as_os_str().is_empty() {
        return Err(Error::validation("--workspace must not be empty"));
    }

    if !options.workspace.exists() {
        return Err(Error::validation(format!(
            "Workspace directory does not exist: {}",
            options.workspace.display()
        )));
    }

    if !options.workspace.is_dir() {
        return Err(Error::validation(format!(
            "Workspace path is not a directory: {}",
            options.workspace.display()
        )));
    }

    if options.session_dir.as_os_str().is_empty() {
        return Err(Error::validation("--session-dir must not be empty"));
    }

    if !options.session_dir.exists() {
        return Err(Error::validation(format!(
            "Session directory does not exist: {}",
            options.session_dir.display()
        )));
    }

    if !options.session_dir.is_dir() {
        return Err(Error::validation(format!(
            "Session path is not a directory: {}",
            options.session_dir.display()
        )));
    }

    if options.model.trim().is_empty() {
        return Err(Error::validation("--model must not be empty"));
    }

    if options.session_id.trim().is_empty() {
        return Err(Error::validation("--session-id must not be empty"));
    }

    if !session_id_is_safe(&options.session_id) {
        return Err(Error::validation(
            "--session-id may only contain ASCII letters, digits, `.`, `-`, or `_`, and must not be `.` or `..`",
        ));
    }

    if options.system_prompt.trim().is_empty() {
        return Err(Error::validation("--system-prompt must not be empty"));
    }

    Ok(())
}

pub fn validate_headless_startup_inputs(run: &cli::RunCommand) -> Result<HeadlessRunOptions> {
    let mcp_servers = McpServerConfig::from_cli_lists(run.mcp_url.clone(), run.mcp_token.clone())?;

    let options = HeadlessRunOptions {
        stdio_json: run.stdio_json,
        model: run.model.clone(),
        workspace: run.workspace.clone(),
        session_dir: run.session_dir.clone(),
        session_id: run.session_id.clone(),
        system_prompt: run.system_prompt.clone(),
        mcp_url: run.mcp_url.clone(),
        mcp_token: run.mcp_token.clone(),
        mcp_servers,
    };
    validate_run_options(&options)?;
    Ok(options)
}

pub fn validate_headless_startup_cli_inputs(
    run: &cli::RunCommand,
) -> Result<ValidatedHeadlessStartup> {
    validate_headless_startup_cli_inputs_with_env(
        run,
        env::var("PREHEN_BASE_URL").ok(),
        env::var("PREHEN_API_KEY").ok(),
    )
}

pub fn validate_headless_startup_cli_inputs_with_env(
    run: &cli::RunCommand,
    base_url: Option<String>,
    api_key: Option<String>,
) -> Result<ValidatedHeadlessStartup> {
    let options = validate_headless_startup_inputs(run)?;
    let base_url = base_url
        .map(Into::into)
        .and_then(|value: String| {
            let trimmed = value.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        })
        .ok_or_else(|| Error::validation("PREHEN_BASE_URL is required for headless run mode"))?;
    let api_key = api_key
        .map(Into::into)
        .and_then(|value: String| {
            let trimmed = value.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        })
        .ok_or_else(|| Error::validation("PREHEN_API_KEY is required for headless run mode"))?;
    let model_entry =
        parse_gateway_model_entry_with_api_key(&options.model, &base_url, Some(api_key.clone()))?;

    Ok(ValidatedHeadlessStartup {
        options,
        base_url,
        api_key,
        model_entry,
    })
}

fn build_embed_session_config(startup: &ValidatedHeadlessStartup) -> PrehenAgentSessionConfig {
    PrehenAgentSessionConfig {
        model: startup.options.model.clone(),
        session_dir: startup.options.session_dir.clone(),
        session_id: startup.options.session_id.clone(),
        workspace: startup.options.workspace.clone(),
        system_prompt: startup.options.system_prompt.clone(),
        base_url: startup.base_url.clone(),
        api_key: startup.api_key.clone(),
        mcp_url: startup.options.mcp_url.first().cloned(),
        mcp_token: startup.options.mcp_token.first().cloned(),
    }
}

pub fn to_embed_session_config(
    startup: &ValidatedHeadlessStartup,
    cli: &cli::Cli,
) -> Result<PrehenAgentSessionConfig> {
    let _ = cli;
    validate_run_options(&startup.options)?;
    Ok(build_embed_session_config(startup))
}

pub fn resolve_target_session_path(run: &HeadlessRunOptions, config: &Config) -> PathBuf {
    let _ = config;
    run.session_dir.join(format!("{}.jsonl", run.session_id))
}

fn workspace_binding_matches(session: &Session, run_workspace: &Path) -> bool {
    let workspace = if run_workspace.exists() {
        run_workspace
            .canonicalize()
            .unwrap_or_else(|_| run_workspace.to_path_buf())
    } else {
        run_workspace.to_path_buf()
    };

    let session_cwd = Path::new(&session.header.cwd);
    let session_workspace = if session_cwd.exists() {
        session_cwd
            .canonicalize()
            .unwrap_or_else(|_| session_cwd.to_path_buf())
    } else {
        session_cwd.to_path_buf()
    };

    workspace == session_workspace
}

fn configure_new_session(session: &mut Session, run: &HeadlessRunOptions, target_path: &Path) {
    session.header.id = run.session_id.clone();
    session.header.cwd = run.workspace.display().to_string();
    session.header.mcp_servers = run.mcp_servers.clone();
    session.session_dir = Some(run.session_dir.clone());
    session.path = Some(target_path.to_path_buf());
}

pub async fn open_or_create_session(
    config: &Config,
    run: &HeadlessRunOptions,
) -> Result<(Session, PathBuf)> {
    let target_path = resolve_target_session_path(run, config);
    if target_path.exists() {
        let mut session = Session::open(target_path.to_string_lossy().as_ref()).await?;
        if session.header.id.trim() != run.session_id.trim() {
            return Err(Error::validation(format!(
                "Requested session id `{}` does not match existing session `{}` at {}",
                run.session_id,
                session.header.id,
                target_path.display()
            )));
        }
        if !workspace_binding_matches(&session, &run.workspace) {
            return Err(Error::validation(format!(
                "Requested workspace `{}` does not match existing session workspace `{}` at {}",
                run.workspace.display(),
                session.header.cwd,
                target_path.display()
            )));
        }
        if !run.mcp_servers.is_empty() {
            session.header.mcp_servers = run.mcp_servers.clone();
        }
        return Ok((session, target_path));
    }

    let mut session = Session::create_with_dir(Some(run.session_dir.clone()));
    configure_new_session(&mut session, run, &target_path);
    Ok((session, target_path))
}

pub async fn build_session_tool_registry(session: &Session) -> Result<ToolRegistry> {
    if session.header.mcp_servers.is_empty() {
        return Ok(ToolRegistry::empty());
    }

    let mcp_ctx =
        crate::mcp::session_context::McpSessionContext::connect(session.header.mcp_servers.clone())
            .await?;
    let mut tools = ToolRegistry::empty();
    McpToolBridge::new(mcp_ctx)
        .register_into(&mut tools)
        .await?;

    Ok(tools)
}

fn build_resource_options(cli: &cli::Cli) -> ResourceCliOptions {
    ResourceCliOptions {
        no_skills: cli.no_skills,
        no_prompt_templates: cli.no_prompt_templates,
        skill_paths: cli.skill.clone(),
        prompt_paths: cli.prompt_template.clone(),
    }
}

async fn load_runtime_context(
    config: &Config,
    workspace: &Path,
    cli: &cli::Cli,
) -> Result<ResourceLoader> {
    let package_manager = PackageManager::new(workspace.to_path_buf());
    let resource_options = build_resource_options(cli);
    let resources_result =
        ResourceLoader::load(&package_manager, workspace, config, &resource_options).await;

    let resources = match resources_result {
        Ok(resources) => resources,
        Err(err) => {
            if resource_options.has_explicit_paths() {
                return Err(err);
            }
            eprintln!("Warning: Failed to load skills/prompts: {err}");
            ResourceLoader::empty(config.enable_skill_commands())
        }
    };

    Ok(resources)
}

pub async fn run_from_cli(
    run: &cli::RunCommand,
    cli: &cli::Cli,
    runtime_handle: asupersync::runtime::RuntimeHandle,
) -> Result<()> {
    let _ = runtime_handle;
    let startup = validate_headless_startup_cli_inputs(run)?;
    let options = startup.options.clone();
    let config = Config::load()?;
    let embed_config = to_embed_session_config(&startup, cli)?;
    let embed_runtime = PrehenAgentRuntime::new()?;
    let embed_session = embed_runtime.open_session(embed_config).await?;
    let resources = load_runtime_context(&config, &options.workspace, cli).await?;
    run_stdio(
        embed_session,
        RpcOptions {
            config,
            resources,
            runtime_model: Some(startup.model_entry),
            runtime_handle: embed_runtime.handle(),
        },
    )
    .await?;

    Ok(())
}
