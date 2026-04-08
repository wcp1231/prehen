use crate::error::{Error, Result};
use crate::http::client::{Client, Response};
use crate::mcp::session_context::McpServerConfig;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fmt;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

pub struct McpTransport {
    client: Client,
    config: McpServerConfig,
    next_request_id: AtomicU64,
    event_stream: Mutex<Option<Response>>,
}

impl McpTransport {
    pub async fn connect(config: McpServerConfig) -> Result<Self> {
        let transport = Self {
            client: Client::new(),
            config,
            next_request_id: AtomicU64::new(1),
            event_stream: Mutex::new(None),
        };

        let init: InitializeResult = transport.call("initialize", initialize_params()).await?;
        if init.protocol_version.trim().is_empty() {
            return Err(Error::api(
                "MCP initialize returned an empty protocol version",
            ));
        }

        transport
            .notify("notifications/initialized", json!({}))
            .await?;
        let _ = transport.open_sse_ready_stream().await?;

        Ok(transport)
    }

    pub fn server_url(&self) -> &str {
        &self.config.url
    }

    pub async fn list_tools(&self) -> Result<Vec<McpToolDefinition>> {
        let result: ToolsListResult = self.call("tools/list", json!({})).await?;
        Ok(result.tools)
    }

    pub async fn call_tool(&self, name: &str, arguments: Value) -> Result<McpToolCallResult> {
        self.call(
            "tools/call",
            json!({
                "name": name,
                "arguments": arguments,
            }),
        )
        .await
    }

    pub async fn open_sse_ready_stream(&self) -> Result<bool> {
        let response = self
            .request(self.client.get(&self.config.url))
            .header("Accept", "text/event-stream")
            .no_timeout()
            .send()
            .await?;
        let status = response.status();
        let content_type = response
            .headers()
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case("content-type"))
            .map(|(_, value)| value.to_ascii_lowercase())
            .unwrap_or_default();
        if status == 405 {
            return Ok(false);
        }
        if !(200..300).contains(&status) {
            let body = response.text().await.unwrap_or_default();
            return Err(Error::api(format!(
                "MCP SSE stream failed for {} with status {status}: {body}",
                self.config.url
            )));
        }
        if !content_type.contains("text/event-stream") {
            return Err(Error::api(format!(
                "MCP SSE stream for {} returned unexpected Content-Type `{content_type}`",
                self.config.url
            )));
        }
        self.event_stream
            .lock()
            .expect("mcp event stream mutex")
            .replace(response);
        Ok(true)
    }

    async fn call<T>(&self, method: &str, params: Value) -> Result<T>
    where
        T: DeserializeOwned,
    {
        let id = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let request = JsonRpcRequest {
            jsonrpc: "2.0",
            id: Some(Value::from(id)),
            method,
            params,
        };

        let response = self
            .request(self.client.post(&self.config.url))
            .json(&request)?
            .send()
            .await?;
        let status = response.status();
        let body = response.text().await?;
        if !(200..300).contains(&status) {
            return Err(Error::api(format!(
                "MCP request `{method}` failed for {} with status {status}: {body}",
                self.config.url
            )));
        }

        let rpc: JsonRpcResponse<T> = serde_json::from_str(&body)?;
        if let Some(error) = rpc.error {
            return Err(Error::api(format!(
                "MCP request `{method}` failed for {}: {}",
                self.config.url, error.message
            )));
        }
        rpc.result.ok_or_else(|| {
            Error::api(format!(
                "MCP request `{method}` returned no result for {}",
                self.config.url
            ))
        })
    }

    async fn notify(&self, method: &str, params: Value) -> Result<()> {
        let request = JsonRpcRequest {
            jsonrpc: "2.0",
            id: None,
            method,
            params,
        };

        let response = self
            .request(self.client.post(&self.config.url))
            .json(&request)?
            .send()
            .await?;
        let status = response.status();
        if !(200..300).contains(&status) {
            let body = response.text().await.unwrap_or_default();
            return Err(Error::api(format!(
                "MCP notification `{method}` failed for {} with status {status}: {body}",
                self.config.url
            )));
        }

        Ok(())
    }

    fn request<'a>(
        &self,
        builder: crate::http::client::RequestBuilder<'a>,
    ) -> crate::http::client::RequestBuilder<'a> {
        let builder = builder.header("Accept", "application/json, text/event-stream");
        if let Some(token) = self
            .config
            .token
            .as_deref()
            .map(str::trim)
            .filter(|token| !token.is_empty())
        {
            builder.header("Authorization", format!("Bearer {token}"))
        } else {
            builder
        }
    }
}

fn initialize_params() -> Value {
    json!({
        "protocolVersion": "2025-03-26",
        "capabilities": {
            "tools": {}
        },
        "clientInfo": {
            "name": "prehen-agent",
            "version": env!("CARGO_PKG_VERSION")
        }
    })
}

#[derive(Debug, Serialize)]
struct JsonRpcRequest<'a> {
    jsonrpc: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    id: Option<Value>,
    method: &'a str,
    params: Value,
}

#[derive(Debug, Deserialize)]
struct JsonRpcResponse<T> {
    #[allow(dead_code)]
    jsonrpc: String,
    #[allow(dead_code)]
    id: Option<Value>,
    result: Option<T>,
    error: Option<JsonRpcError>,
}

#[derive(Debug, Deserialize)]
struct JsonRpcError {
    #[allow(dead_code)]
    code: i64,
    message: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct InitializeResult {
    protocol_version: String,
}

#[derive(Debug, Deserialize)]
struct ToolsListResult {
    tools: Vec<McpToolDefinition>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpToolDefinition {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default = "default_input_schema")]
    pub input_schema: Value,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpToolCallResult {
    #[serde(default)]
    pub content: Vec<McpContentItem>,
    #[serde(default)]
    pub structured_content: Option<Value>,
    #[serde(default)]
    pub is_error: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum McpContentItem {
    Text {
        text: String,
    },
    #[serde(other)]
    Unsupported,
}

impl fmt::Debug for McpTransport {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("McpTransport")
            .field("config", &self.config)
            .finish_non_exhaustive()
    }
}

fn default_input_schema() -> Value {
    json!({
        "type": "object",
        "properties": {}
    })
}
