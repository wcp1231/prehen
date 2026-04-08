use crate::error::{Error, Result};
use crate::mcp::transport::McpTransport;
use serde::{Deserialize, Serialize};
use std::sync::Arc;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpServerConfig {
    pub url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
}

impl McpServerConfig {
    pub fn from_cli_lists(urls: Vec<String>, tokens: Vec<String>) -> Result<Vec<Self>> {
        if urls.is_empty() {
            if tokens.is_empty() {
                return Ok(Vec::new());
            }
            return Err(Error::validation(
                "mcp-token count must match mcp-url count",
            ));
        }

        if !tokens.is_empty() && tokens.len() != urls.len() {
            return Err(Error::validation(
                "mcp-token count must match mcp-url count",
            ));
        }

        let mut configs = Vec::with_capacity(urls.len());
        for (index, url) in urls.into_iter().enumerate() {
            if url.trim().is_empty() {
                return Err(Error::validation("mcp-url entries must not be empty"));
            }
            configs.push(Self {
                url,
                token: tokens.get(index).cloned(),
            });
        }
        Ok(configs)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpSessionContext {
    #[serde(default)]
    pub servers: Vec<McpServerConfig>,
    #[serde(skip)]
    connections: Vec<Arc<McpTransport>>,
}

impl McpSessionContext {
    pub fn from_cli_lists(urls: Vec<String>, tokens: Vec<String>) -> Result<Self> {
        Ok(Self {
            servers: McpServerConfig::from_cli_lists(urls, tokens)?,
            connections: Vec::new(),
        })
    }

    pub async fn connect(servers: Vec<McpServerConfig>) -> Result<Self> {
        let mut connections = Vec::with_capacity(servers.len());
        for server in &servers {
            let transport = Arc::new(McpTransport::connect(server.clone()).await?);
            connections.push(transport);
        }
        Ok(Self {
            servers,
            connections,
        })
    }

    pub fn connections(&self) -> &[Arc<McpTransport>] {
        &self.connections
    }
}
