use crate::error::{Error, Result};
use crate::mcp::session_context::McpSessionContext;
use crate::mcp::transport::{McpContentItem, McpToolDefinition, McpTransport};
use crate::model::{ContentBlock, TextContent};
use crate::tools::{Tool, ToolOutput, ToolRegistry};
use async_trait::async_trait;
use std::collections::HashSet;
use std::sync::Arc;

pub struct McpToolBridge {
    ctx: McpSessionContext,
}

impl McpToolBridge {
    pub fn new(ctx: McpSessionContext) -> Self {
        Self { ctx }
    }

    pub async fn register_into(&self, registry: &mut ToolRegistry) -> Result<()> {
        let mut seen = registry
            .tools()
            .iter()
            .map(|tool| tool.name().to_string())
            .collect::<HashSet<_>>();

        for transport in self.ctx.connections() {
            let tools = transport.list_tools().await?;
            for tool in tools {
                if !seen.insert(tool.name.clone()) {
                    return Err(Error::validation(format!(
                        "Duplicate MCP tool name registered: {}",
                        tool.name
                    )));
                }
                registry.push_unique(Box::new(McpRemoteTool::new(Arc::clone(transport), tool)))?;
            }
        }

        Ok(())
    }
}

struct McpRemoteTool {
    transport: Arc<McpTransport>,
    definition: McpToolDefinition,
}

impl McpRemoteTool {
    fn new(transport: Arc<McpTransport>, definition: McpToolDefinition) -> Self {
        Self {
            transport,
            definition,
        }
    }
}

#[async_trait]
impl Tool for McpRemoteTool {
    fn name(&self) -> &str {
        &self.definition.name
    }

    fn label(&self) -> &str {
        &self.definition.name
    }

    fn description(&self) -> &str {
        &self.definition.description
    }

    fn parameters(&self) -> serde_json::Value {
        self.definition.input_schema.clone()
    }

    async fn execute(
        &self,
        _tool_call_id: &str,
        input: serde_json::Value,
        _on_update: Option<Box<dyn Fn(crate::tools::ToolUpdate) + Send + Sync>>,
    ) -> Result<ToolOutput> {
        let result = self
            .transport
            .call_tool(&self.definition.name, input)
            .await?;
        let mut content = Vec::new();
        for item in result.content {
            match item {
                McpContentItem::Text { text } => {
                    content.push(ContentBlock::Text(TextContent::new(text)));
                }
                McpContentItem::Unsupported => {}
            }
        }

        if content.is_empty() {
            content.push(ContentBlock::Text(TextContent::new(format!(
                "MCP tool `{}` returned no text content from {}",
                self.definition.name,
                self.transport.server_url()
            ))));
        }

        Ok(ToolOutput {
            content,
            details: result.structured_content,
            is_error: result.is_error,
        })
    }

    fn is_read_only(&self) -> bool {
        false
    }
}
