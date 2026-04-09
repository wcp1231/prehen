use asupersync::runtime::RuntimeBuilder;
use asupersync::runtime::reactor::create_reactor;
use prehen_agent::cli::{Cli, Commands, RunCommand};
use prehen_agent::config::Config;
use prehen_agent::embed::PrehenAgentRuntime;
use prehen_agent::headless::{
    HeadlessRunOptions, build_session_tool_registry, open_or_create_session,
    resolve_target_session_path, to_embed_session_config,
    validate_headless_startup_cli_inputs_with_env, validate_headless_startup_inputs,
    validate_run_options,
};
use prehen_agent::mcp::session_context::McpServerConfig;
use prehen_agent::session::Session;
use tempfile::tempdir;

fn parse_run_command(args: &[&str]) -> RunCommand {
    let cli = Cli::parse_from(args);
    match &cli.command {
        Some(Commands::Run(run)) => run.clone(),
        other => panic!("expected run command, got {other:?}"),
    }
}

#[test]
fn validate_run_options_rejects_missing_workspace_then_accepts_created_dir() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let missing_workspace = tmp.path().join("missing-workspace");

    let mut options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace: missing_workspace.clone(),
        session_dir,
        session_id: "session-123".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let err = validate_run_options(&options).expect_err("missing workspace should be rejected");
    assert!(
        err.to_string()
            .contains("Workspace directory does not exist"),
        "unexpected error: {err}"
    );

    std::fs::create_dir_all(&missing_workspace).expect("create workspace");
    options.workspace = missing_workspace;
    validate_run_options(&options).expect("created workspace should pass validation");
}

#[test]
fn validate_run_options_rejects_missing_session_dir() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    std::fs::create_dir_all(&workspace).expect("workspace");

    let options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace,
        session_dir: tmp.path().join("missing-sessions"),
        session_id: "session-123".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let err = validate_run_options(&options).expect_err("missing session dir should be rejected");
    assert!(
        err.to_string().contains("Session directory does not exist"),
        "unexpected error: {err}"
    );
}

#[test]
fn resolve_target_session_path_uses_session_dir_and_session_id() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let config = Config::default();
    let options = HeadlessRunOptions {
        stdio_json: true,
        workspace: tmp.path().to_path_buf(),
        model: "openai/gpt-5-mini".to_string(),
        session_dir: session_dir.clone(),
        session_id: "session-abc".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let target = resolve_target_session_path(&options, &config);
    assert_eq!(target, session_dir.join("session-abc.jsonl"));
}

#[test]
fn resolve_target_session_path_respects_configured_backend_extension() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let config = Config::default();
    let options = HeadlessRunOptions {
        stdio_json: true,
        workspace: tmp.path().to_path_buf(),
        model: "openai/gpt-5-mini".to_string(),
        session_dir: session_dir.clone(),
        session_id: "session-backend".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let target = resolve_target_session_path(&options, &config);
    assert_eq!(target, session_dir.join("session-backend.jsonl"));
}

#[test]
fn to_embed_session_config_maps_headless_cli_to_embed_session_config() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");

    let cli = Cli::parse_from([
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "openai/gpt-5-mini",
        "--session-dir",
        session_dir.to_str().expect("session dir"),
        "--session-id",
        "session-abc",
        "--workspace",
        workspace.to_str().expect("workspace path"),
        "--system-prompt",
        "You are Prehen Agent.",
        "--mcp-url",
        "https://mcp.example/sse",
        "--mcp-url",
        "https://mcp.example/ignored",
        "--mcp-token",
        "token-123",
        "--mcp-token",
        "token-ignored",
    ]);

    let run = match cli.command.clone() {
        Some(Commands::Run(run)) => run,
        other => panic!("expected run command, got {other:?}"),
    };

    let startup = validate_headless_startup_cli_inputs_with_env(
        &run,
        Some("https://gateway.example/v1".to_string()),
        Some("prehen-secret".to_string()),
    )
    .expect("validate headless options");
    let embed_config = to_embed_session_config(&startup, &cli).expect("map to embed config");
    assert_eq!(embed_config.model, "openai/gpt-5-mini");
    assert_eq!(embed_config.session_dir, session_dir);
    assert_eq!(embed_config.session_id, "session-abc");
    assert_eq!(embed_config.workspace, workspace);
    assert_eq!(embed_config.system_prompt, "You are Prehen Agent.");
    assert_eq!(embed_config.base_url, "https://gateway.example/v1");
    assert_eq!(embed_config.api_key, "prehen-secret");
    assert_eq!(
        embed_config.mcp_url.as_deref(),
        Some("https://mcp.example/sse")
    );
    assert_eq!(embed_config.mcp_token.as_deref(), Some("token-123"));

    let runtime = RuntimeBuilder::current_thread()
        .build()
        .expect("build runtime");
    runtime.block_on(async move {
        let api = PrehenAgentRuntime::new().expect("runtime");
        let handle = api
            .open_session(embed_config)
            .await
            .expect("open embed session");
        let state = handle.state().await.expect("state");
        assert_eq!(
            state["sessionPath"].as_str(),
            Some(
                session_dir
                    .join("session-abc.jsonl")
                    .to_str()
                    .expect("path")
            )
        );
    });
}

#[test]
fn validate_run_options_accepts_mcp_session_tool_wiring() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let mcp_servers = vec![McpServerConfig {
        url: "http://localhost:1234".to_string(),
        token: Some("secret".to_string()),
    }];
    let options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace,
        session_dir,
        session_id: "session-123".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: vec!["http://localhost:1234".to_string()],
        mcp_token: vec!["secret".to_string()],
        mcp_servers,
    };

    validate_run_options(&options).expect("mcp startup wiring should be accepted");
}

#[test]
fn validate_headless_startup_inputs_parses_mcp_session_tool_config() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let run = RunCommand {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        session_dir,
        session_id: "session-123".to_string(),
        workspace,
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: vec![
            "http://localhost:1234".to_string(),
            "https://example.invalid/sse".to_string(),
        ],
        mcp_token: vec!["secret-one".to_string(), "secret-two".to_string()],
    };

    let options = validate_headless_startup_inputs(&run).expect("parse headless startup");
    assert_eq!(options.mcp_servers.len(), 2);
    assert_eq!(options.mcp_servers[0].url, "http://localhost:1234");
    assert_eq!(options.mcp_servers[0].token.as_deref(), Some("secret-one"));
    assert_eq!(options.mcp_servers[1].url, "https://example.invalid/sse");
    assert_eq!(options.mcp_servers[1].token.as_deref(), Some("secret-two"));
}

#[test]
fn validate_headless_startup_cli_inputs_requires_prehen_base_url_and_api_key() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let run = parse_run_command(&[
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "openai/gpt-5-mini",
        "--session-dir",
        session_dir.to_str().expect("session dir"),
        "--session-id",
        "session-123",
        "--workspace",
        tmp.path().to_str().expect("workspace path"),
        "--system-prompt",
        "You are Prehen Agent.",
    ]);

    let err = validate_headless_startup_cli_inputs_with_env(&run, None, None)
        .expect_err("missing PREHEN_* env should fail validation");
    assert!(
        err.to_string().contains("PREHEN_BASE_URL"),
        "unexpected error: {err}"
    );
}

#[test]
fn validate_headless_startup_cli_inputs_rejects_blank_prehen_env_values() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let run = parse_run_command(&[
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "openai/gpt-5-mini",
        "--session-dir",
        session_dir.to_str().expect("session dir"),
        "--session-id",
        "session-123",
        "--workspace",
        tmp.path().to_str().expect("workspace path"),
        "--system-prompt",
        "You are Prehen Agent.",
    ]);

    let base_url_err = validate_headless_startup_cli_inputs_with_env(
        &run,
        Some("   ".to_string()),
        Some("prehen-secret".to_string()),
    )
    .expect_err("blank PREHEN_BASE_URL should fail validation");
    assert!(
        base_url_err.to_string().contains("PREHEN_BASE_URL"),
        "unexpected error: {base_url_err}"
    );

    let api_key_err = validate_headless_startup_cli_inputs_with_env(
        &run,
        Some("https://gateway.example/v1".to_string()),
        Some("\n\t ".to_string()),
    )
    .expect_err("blank PREHEN_API_KEY should fail validation");
    assert!(
        api_key_err.to_string().contains("PREHEN_API_KEY"),
        "unexpected error: {api_key_err}"
    );
}

#[test]
fn validate_headless_startup_cli_inputs_reads_prehen_env_values() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let run = parse_run_command(&[
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "acme/my-model",
        "--session-dir",
        session_dir.to_str().expect("session dir"),
        "--session-id",
        "session-123",
        "--workspace",
        tmp.path().to_str().expect("workspace path"),
        "--system-prompt",
        "You are Prehen Agent.",
    ]);

    let startup = validate_headless_startup_cli_inputs_with_env(
        &run,
        Some("https://gateway.example/v1".to_string()),
        Some("prehen-secret".to_string()),
    )
    .expect("PREHEN_* env should be accepted");
    assert_eq!(startup.model_entry.model.api, "openai-responses");
    assert_eq!(
        startup.model_entry.model.base_url,
        "https://gateway.example/v1"
    );
    assert_eq!(startup.base_url, "https://gateway.example/v1");
    assert_eq!(
        startup.model_entry.api_key.as_deref(),
        Some("prehen-secret")
    );
    assert_eq!(startup.api_key, "prehen-secret");
}

#[test]
fn validate_headless_startup_cli_inputs_rejects_malformed_model() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let run = parse_run_command(&[
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "gpt-5-mini",
        "--session-dir",
        session_dir.to_str().expect("session dir"),
        "--session-id",
        "session-123",
        "--workspace",
        tmp.path().to_str().expect("workspace path"),
        "--system-prompt",
        "You are Prehen Agent.",
    ]);

    let err = validate_headless_startup_cli_inputs_with_env(
        &run,
        Some("https://gateway.example/v1".to_string()),
        Some("prehen-secret".to_string()),
    )
    .expect_err("malformed --model should fail validation");
    assert!(
        err.to_string().contains("<provider>/<model>"),
        "unexpected error: {err}"
    );
}

#[test]
fn validate_headless_startup_cli_inputs_accepts_unknown_gateway_provider_label() {
    let tmp = tempdir().expect("tempdir");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&session_dir).expect("session dir");
    let run = parse_run_command(&[
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "acme/my-model",
        "--session-dir",
        session_dir.to_str().expect("session dir"),
        "--session-id",
        "session-123",
        "--workspace",
        tmp.path().to_str().expect("workspace path"),
        "--system-prompt",
        "You are Prehen Agent.",
    ]);

    let startup = validate_headless_startup_cli_inputs_with_env(
        &run,
        Some("https://gateway.example/v1".to_string()),
        Some("prehen-secret".to_string()),
    )
    .expect("unknown gateway provider label should be accepted");
    assert_eq!(startup.model_entry.model.provider, "acme");
    assert_eq!(startup.model_entry.model.id, "my-model");
    assert_eq!(
        startup.model_entry.model.base_url,
        "https://gateway.example/v1"
    );
}

#[test]
fn validate_run_options_rejects_unsafe_session_id_characters() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");

    for session_id in ["session/123", "../escape", "with space", "."] {
        let options = HeadlessRunOptions {
            stdio_json: true,
            model: "openai/gpt-5-mini".to_string(),
            workspace: workspace.clone(),
            session_dir: session_dir.clone(),
            session_id: session_id.to_string(),
            system_prompt: "You are Prehen Agent.".to_string(),
            mcp_url: Vec::new(),
            mcp_token: Vec::new(),
            mcp_servers: Vec::new(),
        };

        let err = validate_run_options(&options).expect_err("unsafe session id should be rejected");
        assert!(
            err.to_string().contains("--session-id"),
            "unexpected error for {session_id:?}: {err}"
        );
    }
}

#[test]
fn open_or_create_session_attaches_mcp_startup_config_to_new_session() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");

    let options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace: workspace.clone(),
        session_dir: session_dir.clone(),
        session_id: "session-123".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: vec!["https://mcp.example/sse".to_string()],
        mcp_token: vec!["token-123".to_string()],
        mcp_servers: vec![McpServerConfig {
            url: "https://mcp.example/sse".to_string(),
            token: Some("token-123".to_string()),
        }],
    };

    let reactor = create_reactor().expect("create reactor");
    let runtime = RuntimeBuilder::current_thread()
        .with_reactor(reactor)
        .build()
        .expect("build runtime");

    let (session, target_path) = runtime.block_on(async {
        open_or_create_session(&Config::default(), &options)
            .await
            .expect("open or create session")
    });

    assert_eq!(target_path, session_dir.join("session-123.jsonl"));
    assert_eq!(session.header.mcp_servers, options.mcp_servers);
}

#[test]
fn open_or_create_session_preserves_existing_mcp_config_when_flags_are_omitted() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");

    let session_path = session_dir.join("session-abc.jsonl");
    std::fs::write(
        &session_path,
        format!(
            "{{\"type\":\"session\",\"version\":3,\"id\":\"session-abc\",\"timestamp\":\"2024-01-01T00:00:00.000Z\",\"cwd\":\"{}\",\"mcpServers\":[{{\"url\":\"https://persisted.example/sse\",\"token\":\"persisted-token\"}}]}}\n",
            workspace.display()
        ),
    )
    .expect("write session file");

    let options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace: workspace.clone(),
        session_dir,
        session_id: "session-abc".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let reactor = create_reactor().expect("create reactor");
    let runtime = RuntimeBuilder::current_thread()
        .with_reactor(reactor)
        .build()
        .expect("build runtime");

    let (session, _) = runtime.block_on(async {
        open_or_create_session(&Config::default(), &options)
            .await
            .expect("open existing session")
    });

    assert_eq!(session.header.mcp_servers.len(), 1);
    assert_eq!(
        session.header.mcp_servers[0].url,
        "https://persisted.example/sse"
    );
    assert_eq!(
        session.header.mcp_servers[0].token.as_deref(),
        Some("persisted-token")
    );
}

#[test]
fn build_session_tool_registry_rejects_sessions_without_mcp_servers() {
    let session = Session::in_memory_linear("/tmp/workspace", "session-no-mcp");
    let reactor = create_reactor().expect("create reactor");
    let runtime = RuntimeBuilder::current_thread()
        .with_reactor(reactor)
        .build()
        .expect("build runtime");

    let tools = runtime
        .block_on(async { build_session_tool_registry(&session).await })
        .expect("session without mcp servers should yield an empty registry");

    assert!(tools.is_empty());
}

#[test]
fn open_or_create_session_rejects_mismatched_existing_session_id() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");

    let session_path = session_dir.join("session-abc.jsonl");
    std::fs::write(
        &session_path,
        "{\"type\":\"session\",\"version\":3,\"id\":\"other-id\",\"timestamp\":\"2024-01-01T00:00:00.000Z\",\"cwd\":\"/tmp\"}\n",
    )
    .expect("write session file");

    let options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace: workspace.clone(),
        session_dir,
        session_id: "session-abc".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let reactor = create_reactor().expect("create reactor");
    let runtime = RuntimeBuilder::current_thread()
        .with_reactor(reactor)
        .build()
        .expect("build runtime");

    let err = runtime.block_on(async {
        open_or_create_session(&Config::default(), &options)
            .await
            .expect_err("mismatched session id should fail")
    });

    assert!(
        err.to_string().contains("does not match existing session"),
        "unexpected error: {err}"
    );
}

#[test]
fn open_or_create_session_rejects_mismatched_existing_workspace() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace-a");
    let other_workspace = tmp.path().join("workspace-b");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&other_workspace).expect("other workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");

    let session_path = session_dir.join("session-abc.jsonl");
    std::fs::write(
        &session_path,
        format!(
            "{{\"type\":\"session\",\"version\":3,\"id\":\"session-abc\",\"timestamp\":\"2024-01-01T00:00:00.000Z\",\"cwd\":\"{}\"}}\n",
            other_workspace.display()
        ),
    )
    .expect("write session file");

    let options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace: workspace.clone(),
        session_dir,
        session_id: "session-abc".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let reactor = create_reactor().expect("create reactor");
    let runtime = RuntimeBuilder::current_thread()
        .with_reactor(reactor)
        .build()
        .expect("build runtime");

    let err = runtime.block_on(async {
        open_or_create_session(&Config::default(), &options)
            .await
            .expect_err("mismatched workspace should fail")
    });

    assert!(
        err.to_string()
            .contains("does not match existing session workspace"),
        "unexpected error: {err}"
    );
}

#[test]
fn open_or_create_session_rejects_mismatched_existing_workspace_for_session_dir_path() {
    let tmp = tempdir().expect("tempdir");
    let workspace = tmp.path().join("workspace-a");
    let other_workspace = tmp.path().join("workspace-b");
    let session_dir = tmp.path().join("sessions");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::create_dir_all(&other_workspace).expect("other workspace");
    std::fs::create_dir_all(&session_dir).expect("session dir");

    let options = HeadlessRunOptions {
        stdio_json: true,
        model: "openai/gpt-5-mini".to_string(),
        workspace: workspace.clone(),
        session_dir: session_dir.clone(),
        session_id: "session-abc".to_string(),
        system_prompt: "You are Prehen Agent.".to_string(),
        mcp_url: Vec::new(),
        mcp_token: Vec::new(),
        mcp_servers: Vec::new(),
    };

    let target_path = resolve_target_session_path(&options, &Config::default());
    if let Some(parent) = target_path.parent() {
        std::fs::create_dir_all(parent).expect("session parent");
    }
    std::fs::write(
        &target_path,
        format!(
            "{{\"type\":\"session\",\"version\":3,\"id\":\"session-abc\",\"timestamp\":\"2024-01-01T00:00:00.000Z\",\"cwd\":\"{}\"}}\n",
            other_workspace.display()
        ),
    )
    .expect("write session file");

    let reactor = create_reactor().expect("create reactor");
    let runtime = RuntimeBuilder::current_thread()
        .with_reactor(reactor)
        .build()
        .expect("build runtime");

    let err = runtime.block_on(async {
        open_or_create_session(&Config::default(), &options)
            .await
            .expect_err("mismatched workspace should fail")
    });

    assert!(
        err.to_string()
            .contains("does not match existing session workspace"),
        "unexpected error: {err}"
    );
}
