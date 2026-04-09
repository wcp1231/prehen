use asupersync::runtime::RuntimeBuilder;
use prehen_agent::headless::build_session_tool_registry;
use prehen_agent::model::ContentBlock;
use prehen_agent::session::Session;
use prehen_agent::tools::ToolRegistry;
use serde_json::json;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::mpsc;
use std::time::Duration;

#[test]
fn mcp_tool_bridge_executes_a_remote_tool() {
    let runtime = RuntimeBuilder::current_thread().build().expect("runtime");

    runtime.block_on(async {
        let Some(server) = fake_mcp_server() else {
            return;
        };
        let ctx = prehen_agent::mcp::session_context::McpSessionContext::connect(vec![
            prehen_agent::mcp::session_context::McpServerConfig {
                url: server.url(),
                token: Some("test-token".to_string()),
            },
        ])
        .await
        .expect("connect mcp session");

        let mut registry = ToolRegistry::from_tools(Vec::new());
        prehen_agent::mcp::bridge::McpToolBridge::new(ctx)
            .register_into(&mut registry)
            .await
            .expect("register tools");

        let output = registry
            .get("remote_echo")
            .expect("remote tool registered")
            .execute("call-1", json!({ "message": "ignored" }), None)
            .await
            .expect("execute remote tool");

        assert_eq!(output.content.len(), 1);
        match &output.content[0] {
            ContentBlock::Text(text) => assert_eq!(text.text, "hello from mcp"),
            other => panic!("unexpected tool output: {other:?}"),
        }
        assert_eq!(
            server.authorization_header().as_deref(),
            Some("Bearer test-token")
        );
    });
}

#[test]
fn headless_registry_rejects_mcp_servers_that_expose_zero_tools() {
    let runtime = RuntimeBuilder::current_thread().build().expect("runtime");

    runtime.block_on(async {
        let Some(server) = fake_mcp_server_with_tools(json!([])) else {
            return;
        };
        let mut session = Session::in_memory_linear("/tmp/workspace", "session-zero-tools");
        session.header.mcp_servers = vec![prehen_agent::mcp::session_context::McpServerConfig {
            url: server.url(),
            token: Some("test-token".to_string()),
        }];

        let err = match build_session_tool_registry(&session).await {
            Ok(_) => panic!("mcp server with zero tools should fail startup"),
            Err(err) => err,
        };

        assert!(
            err.to_string().contains("zero MCP tools"),
            "unexpected error: {err}"
        );
    });
}

struct FakeMcpServer {
    url: String,
    captured_auth: mpsc::Receiver<Option<String>>,
}

impl FakeMcpServer {
    fn url(&self) -> String {
        self.url.clone()
    }

    fn authorization_header(&self) -> Option<String> {
        self.captured_auth
            .recv_timeout(Duration::from_secs(2))
            .expect("captured auth header")
    }
}

fn fake_mcp_server() -> Option<FakeMcpServer> {
    fake_mcp_server_with_tools(json!([{
        "name": "remote_echo",
        "description": "Echo a fixed string from MCP",
        "inputSchema": {
            "type": "object",
            "properties": {
                "message": { "type": "string" }
            }
        }
    }]))
}

fn fake_mcp_server_with_tools(tools: serde_json::Value) -> Option<FakeMcpServer> {
    let listener = match TcpListener::bind("127.0.0.1:0") {
        Ok(listener) => listener,
        Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => {
            eprintln!("skipping mcp tool bridge test: local listener bind denied by sandbox");
            return None;
        }
        Err(err) => panic!("bind fake mcp server: {err}"),
    };
    let addr = listener.local_addr().expect("local addr");
    let (auth_tx, auth_rx) = mpsc::channel();

    std::thread::spawn(move || {
        let mut seen_auth = false;
        for _ in 0..5 {
            let (mut socket, _) = listener.accept().expect("accept");
            socket
                .set_read_timeout(Some(Duration::from_secs(2)))
                .expect("set read timeout");

            let mut bytes = Vec::new();
            let mut chunk = [0_u8; 4096];
            loop {
                match socket.read(&mut chunk) {
                    Ok(0) => break,
                    Ok(n) => {
                        bytes.extend_from_slice(&chunk[..n]);
                        if bytes.windows(4).any(|window| window == b"\r\n\r\n") {
                            break;
                        }
                    }
                    Err(err)
                        if err.kind() == std::io::ErrorKind::WouldBlock
                            || err.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        break;
                    }
                    Err(err) => panic!("read error: {err}"),
                }
            }

            let header_end = bytes
                .windows(4)
                .position(|window| window == b"\r\n\r\n")
                .expect("request header boundary");
            let header_text = String::from_utf8_lossy(&bytes[..header_end]).to_string();
            let headers = parse_headers(&header_text);
            if !seen_auth {
                auth_tx
                    .send(headers.get("authorization").cloned())
                    .expect("send auth header");
                seen_auth = true;
            }

            let request_line = header_text.lines().next().expect("request line");
            let content_length = headers
                .get("content-length")
                .and_then(|value| value.parse::<usize>().ok())
                .unwrap_or(0);
            let mut request_body = bytes[header_end + 4..].to_vec();
            while request_body.len() < content_length {
                match socket.read(&mut chunk) {
                    Ok(0) => break,
                    Ok(n) => request_body.extend_from_slice(&chunk[..n]),
                    Err(err)
                        if err.kind() == std::io::ErrorKind::WouldBlock
                            || err.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        break;
                    }
                    Err(err) => panic!("read body error: {err}"),
                }
            }

            if request_line.starts_with("GET ") {
                write_response(
                    &mut socket,
                    "200 OK",
                    "text/event-stream",
                    "event: ready\ndata: connected\n\n",
                );
                continue;
            }

            let request: serde_json::Value =
                serde_json::from_slice(&request_body).expect("decode json-rpc request");
            let method = request["method"].as_str().expect("json-rpc method");
            let id = request
                .get("id")
                .cloned()
                .unwrap_or(serde_json::Value::Null);

            match method {
                "initialize" => write_json_response(
                    &mut socket,
                    json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "protocolVersion": "2025-03-26",
                            "capabilities": { "tools": {} },
                            "serverInfo": { "name": "fake-mcp", "version": "1.0.0" }
                        }
                    }),
                ),
                "notifications/initialized" => {
                    write_response(&mut socket, "202 Accepted", "application/json", "")
                }
                "tools/list" => write_json_response(
                    &mut socket,
                    json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "tools": tools
                        }
                    }),
                ),
                "tools/call" => write_json_response(
                    &mut socket,
                    json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{
                                "type": "text",
                                "text": "hello from mcp"
                            }]
                        }
                    }),
                ),
                other => panic!("unexpected MCP method: {other}"),
            }
        }
    });

    Some(FakeMcpServer {
        url: format!("http://{addr}/mcp"),
        captured_auth: auth_rx,
    })
}

fn parse_headers(header_text: &str) -> HashMap<String, String> {
    header_text
        .lines()
        .skip(1)
        .filter_map(|line| line.split_once(':'))
        .map(|(name, value)| (name.trim().to_ascii_lowercase(), value.trim().to_string()))
        .collect()
}

fn write_json_response(socket: &mut std::net::TcpStream, value: serde_json::Value) {
    let body = serde_json::to_vec(&value).expect("encode response");
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    socket
        .write_all(header.as_bytes())
        .expect("write response header");
    socket.write_all(&body).expect("write response body");
    socket.flush().expect("flush response");
}

fn write_response(socket: &mut std::net::TcpStream, status: &str, content_type: &str, body: &str) {
    let response = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    socket
        .write_all(response.as_bytes())
        .expect("write raw response");
    socket.flush().expect("flush raw response");
}
