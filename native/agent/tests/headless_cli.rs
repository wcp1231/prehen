use prehen_agent::cli::{Cli, Commands, RunCommand};
use std::process::Command;

#[test]
fn parse_run_stdio_with_runtime_flags_on_run() {
    let cli = Cli::parse_from([
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "openai/gpt-5.4",
        "--session-dir",
        "/tmp/sessions",
        "--session-id",
        "sess-123",
        "--workspace",
        "/tmp/workspace",
        "--system-prompt",
        "You are Prehen Agent.",
    ]);

    match cli.command {
        Some(Commands::Run(RunCommand {
            stdio_json,
            ref model,
            ref session_dir,
            ref session_id,
            ref workspace,
            ref system_prompt,
            ..
        })) => {
            assert!(stdio_json);
            assert_eq!(model, "openai/gpt-5.4");
            assert_eq!(session_dir.as_os_str(), "/tmp/sessions");
            assert_eq!(session_id, "sess-123");
            assert_eq!(workspace.as_os_str(), "/tmp/workspace");
            assert_eq!(system_prompt, "You are Prehen Agent.");
        }
        other => panic!("expected Commands::Run, got {other:?}"),
    }
}

#[test]
fn parse_run_stdio_with_mcp_flags_collects_lists() {
    let cli = Cli::parse_from([
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "openai/gpt-5.4",
        "--session-dir",
        "/tmp/sessions",
        "--session-id",
        "sess-123",
        "--workspace",
        "/tmp/workspace",
        "--system-prompt",
        "You are Prehen Agent.",
        "--mcp-url",
        "https://mcp-one.example/sse",
        "--mcp-url",
        "https://mcp-two.example/sse",
        "--mcp-token",
        "token-one",
        "--mcp-token",
        "token-two",
    ]);

    match cli.command {
        Some(Commands::Run(RunCommand {
            ref mcp_url,
            ref mcp_token,
            ..
        })) => {
            assert_eq!(
                mcp_url,
                &vec![
                    "https://mcp-one.example/sse".to_string(),
                    "https://mcp-two.example/sse".to_string(),
                ]
            );
            assert_eq!(
                mcp_token,
                &vec!["token-one".to_string(), "token-two".to_string()]
            );
        }
        other => panic!("expected Commands::Run, got {other:?}"),
    }
}

#[test]
fn export_request_parses_without_run_subcommand() {
    let cli = Cli::parse_from(["prehen-agent", "--export", "/tmp/session.jsonl"]);
    assert_eq!(cli.export.as_deref(), Some("/tmp/session.jsonl"));
    assert!(cli.command.is_none());
}

#[test]
fn removed_root_startup_flags_are_rejected_by_the_parser() {
    for args in [
        &["prehen-agent", "--model", "openai/gpt-5.4"][..],
        &["prehen-agent", "--base-url", "https://gateway.example/v1"][..],
        &["prehen-agent", "--protocol", "openai-completions"][..],
        &["prehen-agent", "--api-key", "secret"][..],
        &["prehen-agent", "--system-prompt", "legacy-root"][..],
        &["prehen-agent", "--append-system-prompt", "legacy-append"][..],
    ] {
        let err = Cli::try_parse_from(args).expect_err("legacy startup flag should be unknown");
        let rendered = err.to_string();
        assert!(
            rendered.contains("unexpected")
                || rendered.contains("unknown")
                || rendered.contains("--model")
                || rendered.contains("--base-url")
                || rendered.contains("--protocol")
                || rendered.contains("--api-key")
                || rendered.contains("--system-prompt")
                || rendered.contains("--append-system-prompt"),
            "expected clap unknown-arg style rejection for {args:?}, got: {rendered}"
        );
    }
}

#[test]
fn removed_provider_catalog_and_tool_flags_are_unknown_to_the_parser() {
    for args in [
        &["prehen-agent", "--provider", "openai"][..],
        &["prehen-agent", "--models", "gpt-*"][..],
        &["prehen-agent", "--list-models"][..],
        &["prehen-agent", "--list-providers"][..],
        &["prehen-agent", "--tools", "read"][..],
        &["prehen-agent", "--no-tools"][..],
    ] {
        let err = Cli::try_parse_from(args).expect_err("removed flag should be unknown");
        let rendered = err.to_string();
        assert!(
            rendered.contains("unexpected")
                || rendered.contains("unknown")
                || rendered.contains("--provider")
                || rendered.contains("--models")
                || rendered.contains("--list-models")
                || rendered.contains("--list-providers")
                || rendered.contains("--tools")
                || rendered.contains("--no-tools"),
            "expected clap unknown-arg style rejection for {args:?}, got: {rendered}"
        );
    }
}

#[test]
fn session_path_is_rejected_on_run() {
    let err = Cli::try_parse_from([
        "prehen-agent",
        "run",
        "--stdio-json",
        "--model",
        "openai/gpt-5.4",
        "--session-dir",
        "/tmp/sessions",
        "--session-id",
        "sess-123",
        "--workspace",
        "/tmp/workspace",
        "--system-prompt",
        "You are Prehen Agent.",
        "--session-path",
        "/tmp/legacy.jsonl",
    ])
    .expect_err("session-path should be rejected on run");
    let rendered = err.to_string();
    assert!(
        rendered.contains("unexpected")
            || rendered.contains("unknown")
            || rendered.contains("--session-path"),
        "expected clap unknown-arg style rejection, got: {rendered}"
    );
}

#[test]
fn legacy_runtime_flags_are_rejected_on_run() {
    for args in [
        &[
            "prehen-agent",
            "run",
            "--stdio-json",
            "--model",
            "openai/gpt-5.4",
            "--session-dir",
            "/tmp/sessions",
            "--session-id",
            "sess-123",
            "--workspace",
            "/tmp/workspace",
            "--system-prompt",
            "You are Prehen Agent.",
            "--base-url",
            "https://gateway.example/v1",
        ][..],
        &[
            "prehen-agent",
            "run",
            "--stdio-json",
            "--model",
            "openai/gpt-5.4",
            "--session-dir",
            "/tmp/sessions",
            "--session-id",
            "sess-123",
            "--workspace",
            "/tmp/workspace",
            "--system-prompt",
            "You are Prehen Agent.",
            "--api-key",
            "secret",
        ][..],
        &[
            "prehen-agent",
            "run",
            "--stdio-json",
            "--model",
            "openai/gpt-5.4",
            "--session-dir",
            "/tmp/sessions",
            "--session-id",
            "sess-123",
            "--workspace",
            "/tmp/workspace",
            "--system-prompt",
            "You are Prehen Agent.",
            "--protocol",
            "openai-responses",
        ][..],
    ] {
        let err = Cli::try_parse_from(args).expect_err("legacy run flag should be rejected");
        let rendered = err.to_string();
        assert!(
            rendered.contains("unexpected")
                || rendered.contains("unknown")
                || rendered.contains("--base-url")
                || rendered.contains("--api-key")
                || rendered.contains("--protocol"),
            "expected clap unknown-arg style rejection for {args:?}, got: {rendered}"
        );
    }
}

#[test]
fn root_positional_input_is_rejected() {
    let err = Cli::try_parse_from(["prehen-agent", "hello"])
        .expect_err("root positional input should fail");
    let rendered = err.to_string();
    assert!(
        rendered.contains("unrecognized")
            || rendered.contains("unexpected")
            || rendered.contains("subcommand"),
        "unexpected clap error: {rendered}"
    );
}

#[test]
fn bare_invocation_exits_with_usage_error() {
    let output = Command::new(env!("CARGO_BIN_EXE_prehen-agent"))
        .output()
        .expect("run prehen-agent binary");

    assert_eq!(output.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("run")
            || stderr.contains("subcommand")
            || stderr.contains("usage")
            || stderr.contains("--export"),
        "expected usage guidance in stderr, got: {stderr}"
    );
}
