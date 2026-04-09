use prehen_agent::mcp::session_context::McpServerConfig;
use prehen_agent::session::SessionHeader;

#[test]
fn parse_mcp_flags_pairs_urls_and_tokens_by_position() {
    let configs = McpServerConfig::from_cli_lists(
        vec![
            "https://mcp-one.example/sse".to_string(),
            "https://mcp-two.example/sse".to_string(),
        ],
        vec!["token-one".to_string(), "token-two".to_string()],
    )
    .expect("parse mcp startup config");

    assert_eq!(configs.len(), 2);
    assert_eq!(configs[0].url, "https://mcp-one.example/sse");
    assert_eq!(configs[0].token.as_deref(), Some("token-one"));
    assert_eq!(configs[1].url, "https://mcp-two.example/sse");
    assert_eq!(configs[1].token.as_deref(), Some("token-two"));
}

#[test]
fn parse_mcp_flags_rejects_mismatched_token_count() {
    let err = McpServerConfig::from_cli_lists(
        vec![
            "https://mcp-one.example/sse".to_string(),
            "https://mcp-two.example/sse".to_string(),
        ],
        vec!["token-one".to_string()],
    )
    .expect_err("mismatched mcp-token count should fail");

    assert!(
        err.to_string()
            .contains("mcp-token count must match mcp-url count"),
        "unexpected error: {err}"
    );
}

#[test]
fn session_header_defaults_missing_mcp_servers_field_to_empty_list() {
    let json = serde_json::json!({
        "type": "session",
        "version": prehen_agent::session::SESSION_VERSION,
        "id": "session-header-default",
        "timestamp": "2026-04-03T00:00:00.000Z",
        "cwd": "/workspace/project"
    });

    let header: SessionHeader = serde_json::from_value(json).expect("deserialize header");
    assert!(
        header.mcp_servers.is_empty(),
        "missing field should default to empty"
    );
}

#[test]
fn session_header_roundtrips_mcp_servers() {
    let mut header = SessionHeader::new();
    header.id = "session-header-mcp".to_string();
    header.cwd = "/workspace/project".to_string();
    header.mcp_servers = vec![McpServerConfig {
        url: "https://mcp.example/sse".to_string(),
        token: Some("token-123".to_string()),
    }];

    let encoded = serde_json::to_string(&header).expect("serialize header");
    let decoded: SessionHeader = serde_json::from_str(&encoded).expect("deserialize header");

    assert_eq!(decoded.mcp_servers, header.mcp_servers);
    assert_eq!(decoded.id, "session-header-mcp");
    assert_eq!(decoded.cwd, "/workspace/project");
}
