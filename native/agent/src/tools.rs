//! Minimal tool abstractions for the headless MVP runtime.
//!
//! Pi no longer ships built-in local file/shell/editing tools. Runtime tools
//! are provided by session-scoped MCP servers, so this module only retains the
//! shared trait, execution payloads, and registry used by the agent loop.

use crate::error::{Error, Result};
use crate::model::ContentBlock;
use async_trait::async_trait;
use serde::{Deserialize, Serialize};

/// A tool that can be executed by the agent.
#[async_trait]
pub trait Tool: Send + Sync {
    /// Stable tool name exposed to the model.
    fn name(&self) -> &str;

    /// Display label retained for diagnostics/tests.
    fn label(&self) -> &str;

    /// Human-readable description surfaced in provider tool definitions.
    fn description(&self) -> &str;

    /// JSON Schema describing the input object.
    fn parameters(&self) -> serde_json::Value;

    /// Execute the tool call and return structured content for the tool result.
    async fn execute(
        &self,
        tool_call_id: &str,
        input: serde_json::Value,
        on_update: Option<Box<dyn Fn(ToolUpdate) + Send + Sync>>,
    ) -> Result<ToolOutput>;

    /// Whether the tool is safe to run in parallel with other read-only tools.
    fn is_read_only(&self) -> bool {
        false
    }
}

/// Final tool execution output persisted into the session/tool result message.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolOutput {
    pub content: Vec<ContentBlock>,
    pub details: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub is_error: bool,
}

#[allow(clippy::trivially_copy_pass_by_ref)]
const fn is_false(value: &bool) -> bool {
    !*value
}

/// Incremental update during tool execution.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolUpdate {
    pub content: Vec<ContentBlock>,
    pub details: Option<serde_json::Value>,
}

/// Registry of tools available to the current agent session.
pub struct ToolRegistry {
    tools: Vec<Box<dyn Tool>>,
}

impl ToolRegistry {
    /// Create an empty registry.
    pub fn empty() -> Self {
        Self { tools: Vec::new() }
    }

    /// Construct a registry from a pre-built tool list.
    pub fn from_tools(tools: Vec<Box<dyn Tool>>) -> Self {
        Self { tools }
    }

    /// Convert the registry into the owned tool list.
    pub fn into_tools(self) -> Vec<Box<dyn Tool>> {
        self.tools
    }

    /// Append a tool without duplicate validation.
    pub fn push(&mut self, tool: Box<dyn Tool>) {
        self.tools.push(tool);
    }

    /// Append a tool and reject duplicate tool names.
    pub fn push_unique(&mut self, tool: Box<dyn Tool>) -> Result<()> {
        let name = tool.name().to_string();
        if self.get(&name).is_some() {
            return Err(Error::validation(format!(
                "Duplicate tool name registered: {name}"
            )));
        }
        self.tools.push(tool);
        Ok(())
    }

    /// Extend the registry with additional tools.
    pub fn extend<I>(&mut self, tools: I)
    where
        I: IntoIterator<Item = Box<dyn Tool>>,
    {
        self.tools.extend(tools);
    }

    /// Get all tools.
    pub fn tools(&self) -> &[Box<dyn Tool>] {
        &self.tools
    }

    /// Whether the registry contains no tools.
    pub fn is_empty(&self) -> bool {
        self.tools.is_empty()
    }

    /// Find a tool by name.
    pub fn get(&self, name: &str) -> Option<&dyn Tool> {
        self.tools
            .iter()
            .find(|tool| tool.name() == name)
            .map(std::convert::AsRef::as_ref)
    }
}

#[cfg(test)]
mod tests {
    use super::{Tool, ToolOutput, ToolRegistry, ToolUpdate};
    use crate::error::Result;
    use crate::model::{ContentBlock, TextContent};
    use async_trait::async_trait;
    use serde_json::json;

    struct DummyTool {
        name: &'static str,
        read_only: bool,
    }

    #[async_trait]
    impl Tool for DummyTool {
        fn name(&self) -> &str {
            self.name
        }

        fn label(&self) -> &str {
            self.name
        }

        fn description(&self) -> &str {
            "dummy"
        }

        fn parameters(&self) -> serde_json::Value {
            json!({
                "type": "object",
                "properties": {
                    "message": { "type": "string" }
                }
            })
        }

        async fn execute(
            &self,
            tool_call_id: &str,
            input: serde_json::Value,
            _on_update: Option<Box<dyn Fn(ToolUpdate) + Send + Sync>>,
        ) -> Result<ToolOutput> {
            Ok(ToolOutput {
                content: vec![ContentBlock::Text(TextContent::new(format!(
                    "{}:{}:{}",
                    self.name,
                    tool_call_id,
                    input["message"].as_str().unwrap_or_default()
                )))],
                details: None,
                is_error: false,
            })
        }

        fn is_read_only(&self) -> bool {
            self.read_only
        }
    }

    #[test]
    fn tool_registry_rejects_duplicate_tool_names() {
        let mut registry = ToolRegistry::empty();
        registry
            .push_unique(Box::new(DummyTool {
                name: "dup",
                read_only: false,
            }))
            .expect("first tool should register");

        let err = registry
            .push_unique(Box::new(DummyTool {
                name: "dup",
                read_only: true,
            }))
            .expect_err("duplicate tool names must be rejected");

        assert!(
            err.to_string()
                .contains("Duplicate tool name registered: dup")
        );
    }

    #[test]
    fn tool_registry_lookup_and_into_tools_preserve_order() {
        let registry = ToolRegistry::from_tools(vec![
            Box::new(DummyTool {
                name: "first",
                read_only: false,
            }),
            Box::new(DummyTool {
                name: "second",
                read_only: true,
            }),
        ]);

        assert_eq!(registry.tools().len(), 2);
        assert_eq!(
            registry.get("first").expect("first tool").description(),
            "dummy"
        );
        assert!(registry.get("second").expect("second tool").is_read_only());

        let names = registry
            .into_tools()
            .into_iter()
            .map(|tool| tool.name().to_string())
            .collect::<Vec<_>>();
        assert_eq!(names, vec!["first".to_string(), "second".to_string()]);
    }
}
