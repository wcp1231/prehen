//! OpenAI Responses API provider implementation.

use std::collections::{BTreeSet, HashMap, VecDeque};
use std::pin::Pin;

use crate::error::{Error, Result};
use crate::http::client::Client;
use crate::model::{
    AssistantMessage, ContentBlock, Message, StopReason, StreamEvent, TextContent, ThinkingContent,
    ToolCall, Usage, UserContent,
};
use crate::models::CompatConfig;
use crate::provider::{Context, Provider, StreamOptions, ToolDef};
use crate::sse::SseStream;
use async_trait::async_trait;
use futures::StreamExt;
use futures::stream::{self, Stream};
use serde_json::{Value, json};

const OPENAI_RESPONSES_API_URL: &str = "https://api.openai.com/v1/responses";
const DEFAULT_MAX_OUTPUT_TOKENS: u32 = 4096;

fn authorization_override(
    options: &StreamOptions,
    compat: Option<&CompatConfig>,
) -> Option<String> {
    super::first_non_empty_header_value_case_insensitive(&options.headers, &["authorization"])
        .or_else(|| {
            compat
                .and_then(|compat| compat.custom_headers.as_ref())
                .and_then(|headers| {
                    super::first_non_empty_header_value_case_insensitive(
                        headers,
                        &["authorization"],
                    )
                })
        })
}

/// OpenAI Responses API provider.
pub struct OpenAIResponsesProvider {
    client: Client,
    model: String,
    base_url: String,
    provider: String,
    compat: Option<CompatConfig>,
}

impl OpenAIResponsesProvider {
    fn request_model(&self) -> String {
        if self.base_url.contains("/llm/openai/v1/") {
            format!("{}/{}", self.provider, self.model)
        } else {
            self.model.clone()
        }
    }

    #[must_use]
    pub fn new(model: impl Into<String>) -> Self {
        Self {
            client: Client::new(),
            model: model.into(),
            base_url: OPENAI_RESPONSES_API_URL.to_string(),
            provider: "openai".to_string(),
            compat: None,
        }
    }

    #[must_use]
    pub fn with_provider_name(mut self, provider: impl Into<String>) -> Self {
        self.provider = provider.into();
        self
    }

    #[must_use]
    pub fn with_base_url(mut self, base_url: impl Into<String>) -> Self {
        self.base_url = base_url.into();
        self
    }

    #[must_use]
    pub fn with_client(mut self, client: Client) -> Self {
        self.client = client;
        self
    }

    #[must_use]
    pub fn with_compat(mut self, compat: Option<CompatConfig>) -> Self {
        self.compat = compat;
        self
    }

    fn build_request_json(&self, context: &Context<'_>, options: &StreamOptions) -> Value {
        let request_model = self.request_model();
        let mut request = json!({
            "model": request_model,
            "input": build_input_items(context),
            "stream": true,
            "max_output_tokens": options.max_tokens.unwrap_or(DEFAULT_MAX_OUTPUT_TOKENS),
        });

        if let Some(system_prompt) = &context.system_prompt {
            request["instructions"] = Value::String(system_prompt.to_string());
        }

        if let Some(temperature) = options.temperature {
            request["temperature"] = json!(temperature);
        }

        if !context.tools.is_empty() {
            request["tools"] = Value::Array(
                context
                    .tools
                    .iter()
                    .map(convert_tool_to_responses)
                    .collect(),
            );
        }

        request
    }
}

#[async_trait]
impl Provider for OpenAIResponsesProvider {
    fn name(&self) -> &str {
        &self.provider
    }

    fn api(&self) -> &'static str {
        "openai-responses"
    }

    fn model_id(&self) -> &str {
        &self.model
    }

    async fn stream(
        &self,
        context: &Context<'_>,
        options: &StreamOptions,
    ) -> Result<Pin<Box<dyn Stream<Item = Result<StreamEvent>> + Send>>> {
        let authorization_override = authorization_override(options, self.compat.as_ref());
        let auth_value = if authorization_override.is_some() {
            None
        } else {
            Some(
                options
                    .api_key
                    .clone()
                    .or_else(|| std::env::var("OPENAI_API_KEY").ok())
                    .ok_or_else(|| {
                        Error::provider(
                            self.name(),
                            "Missing API key for provider. Set --api-key or the provider's API key environment variable.",
                        )
                    })?,
            )
        };

        let request_body = self.build_request_json(context, options);

        let mut request = self
            .client
            .post(&self.base_url)
            .header("Accept", "text/event-stream");

        if let Some(auth_value) = auth_value {
            request = request.header("Authorization", format!("Bearer {auth_value}"));
        }

        if let Some(compat) = &self.compat {
            if let Some(custom_headers) = &compat.custom_headers {
                request = super::apply_headers_ignoring_blank_auth_overrides(
                    request,
                    custom_headers,
                    &["authorization"],
                );
            }
        }

        request = super::apply_headers_ignoring_blank_auth_overrides(
            request,
            &options.headers,
            &["authorization"],
        );

        let request = request.json(&request_body)?;
        let response = Box::pin(request.send()).await?;
        let status = response.status();
        if !(200..300).contains(&status) {
            let body = response
                .text()
                .await
                .unwrap_or_else(|e| format!("<failed to read body: {e}>"));
            return Err(Error::provider(
                &self.provider,
                format!("OpenAI Responses API error (HTTP {status}): {body}"),
            ));
        }

        let content_type = response
            .headers()
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case("content-type"))
            .map(|(_, value)| value.to_ascii_lowercase());
        if !content_type
            .as_deref()
            .is_some_and(|value| value.contains("text/event-stream"))
        {
            let message = content_type.map_or_else(
                || {
                    format!(
                        "OpenAI Responses API protocol error (HTTP {status}): missing Content-Type (expected text/event-stream)"
                    )
                },
                |value| {
                    format!(
                        "OpenAI Responses API protocol error (HTTP {status}): unexpected Content-Type {value} (expected text/event-stream)"
                    )
                },
            );
            return Err(Error::api(message));
        }

        let event_source = SseStream::new(response.bytes_stream());
        let model = self.model.clone();
        let api = self.api().to_string();
        let provider = self.name().to_string();

        let stream = stream::unfold(
            StreamState::new(event_source, model, api, provider),
            |mut state| async move {
                loop {
                    if let Some(event) = state.pending_events.pop_front() {
                        return Some((Ok(event), state));
                    }
                    if state.done {
                        return None;
                    }

                    match state.event_source.next().await {
                        Some(Ok(msg)) => {
                            if msg.data == "[DONE]" {
                                state.finish_stream(state.partial.stop_reason);
                                continue;
                            }
                            if let Err(error) = state.process_event(msg.event.as_ref(), &msg.data) {
                                state.done = true;
                                return Some((Err(error), state));
                            }
                        }
                        Some(Err(error)) => {
                            state.done = true;
                            return Some((Err(Error::api(format!("SSE error: {error}"))), state));
                        }
                        None => {
                            if !state.done {
                                state.finish_stream(state.partial.stop_reason);
                            }
                        }
                    }
                }
            },
        );

        Ok(Box::pin(stream))
    }
}

fn build_input_items(context: &Context<'_>) -> Vec<Value> {
    let mut items = Vec::new();
    for message in context.messages.iter() {
        items.extend(convert_message_to_responses(message));
    }
    items
}

fn convert_message_to_responses(message: &Message) -> Vec<Value> {
    match message {
        Message::User(user) => vec![json!({
            "role": "user",
            "content": convert_user_content(&user.content),
        })],
        Message::Custom(custom) => vec![json!({
            "role": "user",
            "content": [
                {
                    "type": "input_text",
                    "text": custom.content,
                }
            ],
        })],
        Message::Assistant(assistant) => {
            let mut items = Vec::new();
            let text_parts: Vec<Value> = assistant
                .content
                .iter()
                .filter_map(|block| match block {
                    ContentBlock::Text(text) => Some(json!({
                        "type": "output_text",
                        "text": text.text,
                    })),
                    _ => None,
                })
                .collect();

            if !text_parts.is_empty() {
                items.push(json!({
                    "role": "assistant",
                    "content": text_parts,
                }));
            }

            for tool_call in assistant.content.iter().filter_map(|block| match block {
                ContentBlock::ToolCall(tool_call) => Some(tool_call),
                _ => None,
            }) {
                if !valid_tool_call_fields(&tool_call.id, &tool_call.name) {
                    continue;
                }

                items.push(json!({
                    "type": "function_call",
                    "call_id": tool_call.id,
                    "name": tool_call.name,
                    "arguments": tool_call.arguments.to_string(),
                }));
            }

            items
        }
        Message::ToolResult(result) => vec![json!({
            "type": "function_call_output",
            "call_id": result.tool_call_id,
            "output": tool_result_output(result),
        })],
    }
}

fn convert_user_content(content: &UserContent) -> Vec<Value> {
    match content {
        UserContent::Text(text) => vec![json!({
            "type": "input_text",
            "text": text,
        })],
        UserContent::Blocks(blocks) => blocks
            .iter()
            .filter_map(|block| match block {
                ContentBlock::Text(text) => Some(json!({
                    "type": "input_text",
                    "text": text.text,
                })),
                ContentBlock::Image(image) => Some(json!({
                    "type": "input_image",
                    "image_url": format!("data:{};base64,{}", image.mime_type, image.data),
                })),
                _ => None,
            })
            .collect(),
    }
}

fn tool_result_output(result: &crate::model::ToolResultMessage) -> String {
    let mut text_parts = Vec::new();
    let mut saw_image = false;

    for block in &result.content {
        match block {
            ContentBlock::Text(text) => text_parts.push(text.text.as_str()),
            ContentBlock::Image(_) => saw_image = true,
            _ => {}
        }
    }

    if !text_parts.is_empty() {
        text_parts.join("\n")
    } else if saw_image {
        "(tool returned image content)".to_string()
    } else if result.is_error {
        "(tool returned an error with no textual output)".to_string()
    } else {
        String::new()
    }
}

fn convert_tool_to_responses(tool: &ToolDef) -> Value {
    json!({
        "type": "function",
        "name": tool.name,
        "description": tool.description,
        "parameters": tool.parameters,
    })
}

fn valid_tool_call_fields(call_id: &str, name: &str) -> bool {
    !call_id.trim().is_empty() && !name.trim().is_empty()
}

fn is_valid_tool_call_block(block: &ContentBlock) -> bool {
    match block {
        ContentBlock::ToolCall(tool_call) => valid_tool_call_fields(&tool_call.id, &tool_call.name),
        _ => true,
    }
}

struct StreamState<S>
where
    S: Stream<Item = std::result::Result<Vec<u8>, std::io::Error>> + Unpin,
{
    event_source: SseStream<S>,
    partial: AssistantMessage,
    pending_events: VecDeque<StreamEvent>,
    started: bool,
    done: bool,
    text_blocks: HashMap<String, usize>,
    open_text_blocks: BTreeSet<usize>,
    thinking_blocks: HashMap<String, usize>,
    open_thinking_blocks: BTreeSet<usize>,
    tool_calls: Vec<ToolCallState>,
    tool_call_by_item_id: HashMap<String, usize>,
}

struct ToolCallState {
    content_index: usize,
    call_id: String,
    name: String,
    arguments: String,
    ended: bool,
}

impl<S> StreamState<S>
where
    S: Stream<Item = std::result::Result<Vec<u8>, std::io::Error>> + Unpin,
{
    fn new(event_source: SseStream<S>, model: String, api: String, provider: String) -> Self {
        Self {
            event_source,
            partial: AssistantMessage {
                content: Vec::new(),
                api,
                provider,
                model,
                usage: Usage::default(),
                stop_reason: StopReason::Stop,
                error_message: None,
                timestamp: chrono::Utc::now().timestamp_millis(),
            },
            pending_events: VecDeque::new(),
            started: false,
            done: false,
            text_blocks: HashMap::new(),
            open_text_blocks: BTreeSet::new(),
            thinking_blocks: HashMap::new(),
            open_thinking_blocks: BTreeSet::new(),
            tool_calls: Vec::new(),
            tool_call_by_item_id: HashMap::new(),
        }
    }

    fn ensure_started(&mut self) {
        if !self.started {
            self.started = true;
            self.pending_events.push_back(StreamEvent::Start {
                partial: self.partial.clone(),
            });
        }
    }

    fn process_event(&mut self, sse_event: &str, data: &str) -> Result<()> {
        let payload: Value = serde_json::from_str(data)
            .map_err(|error| Error::api(format!("JSON parse error: {error}\nData: {data}")))?;
        let event_kind = payload
            .get("type")
            .and_then(Value::as_str)
            .filter(|kind| !kind.is_empty())
            .or_else(|| (sse_event != "message").then_some(sse_event))
            .unwrap_or("message");

        match event_kind {
            "error" => self.process_error_event(&payload),
            "response.created" => {}
            "response.output_text.delta" => self.process_text_delta(&payload),
            "response.output_text.done" | "response.content_part.done" => {
                self.process_text_done(&payload)
            }
            "response.reasoning_summary_text.delta" | "response.reasoning_text.delta" => {
                self.process_thinking_delta(&payload)
            }
            "response.reasoning_summary_text.done"
            | "response.reasoning_text.done"
            | "response.reasoning_summary_part.done" => self.process_thinking_done(&payload),
            "response.output_item.added" => self.process_output_item_added(&payload),
            "response.function_call_arguments.delta" => {
                self.process_tool_call_arguments_delta(&payload)
            }
            "response.output_item.done" => self.process_output_item_done(&payload),
            "response.completed" | "response.done" => self.process_terminal(&payload, None),
            "response.incomplete" => {
                let reason = payload
                    .get("response")
                    .and_then(|response| response.get("incomplete_details"))
                    .and_then(|details| details.get("reason"))
                    .and_then(Value::as_str);
                self.process_terminal(&payload, reason);
            }
            "response.failed" => {
                self.partial.stop_reason = StopReason::Error;
                if let Some(message) = payload
                    .get("response")
                    .and_then(|response| response.get("error"))
                    .and_then(|error| error.get("message"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|message| !message.is_empty())
                {
                    self.partial.error_message = Some(message.to_string());
                }
                self.process_terminal(&payload, Some("error"));
            }
            _ => {}
        }

        Ok(())
    }

    fn process_text_delta(&mut self, payload: &Value) {
        self.ensure_started();
        let item_id = payload
            .get("item_id")
            .and_then(Value::as_str)
            .unwrap_or("text");
        let content_index = payload
            .get("content_index")
            .and_then(Value::as_u64)
            .and_then(|value| usize::try_from(value).ok())
            .unwrap_or(0);
        let delta = payload
            .get("delta")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let key = format!("{item_id}:{content_index}");
        let block_index = if let Some(index) = self.text_blocks.get(&key).copied() {
            index
        } else {
            let index = self.partial.content.len();
            self.partial
                .content
                .push(ContentBlock::Text(TextContent::new("")));
            self.text_blocks.insert(key, index);
            self.open_text_blocks.insert(index);
            self.pending_events.push_back(StreamEvent::TextStart {
                content_index: index,
            });
            index
        };

        if let Some(ContentBlock::Text(text)) = self.partial.content.get_mut(block_index) {
            text.text.push_str(&delta);
        }

        self.pending_events.push_back(StreamEvent::TextDelta {
            content_index: block_index,
            delta,
        });
    }

    fn process_text_done(&mut self, payload: &Value) {
        let item_id = payload
            .get("item_id")
            .and_then(Value::as_str)
            .unwrap_or("text");
        let content_index = payload
            .get("content_index")
            .and_then(Value::as_u64)
            .and_then(|value| usize::try_from(value).ok())
            .unwrap_or(0);
        let key = format!("{item_id}:{content_index}");
        if let Some(index) = self.text_blocks.get(&key).copied() {
            self.close_text_block(index);
        }
    }

    fn process_thinking_delta(&mut self, payload: &Value) {
        self.ensure_started();
        let item_id = payload
            .get("item_id")
            .and_then(Value::as_str)
            .unwrap_or("thinking");
        let content_index = payload
            .get("summary_index")
            .or_else(|| payload.get("content_index"))
            .and_then(Value::as_u64)
            .and_then(|value| usize::try_from(value).ok())
            .unwrap_or(0);
        let delta = payload
            .get("delta")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let key = format!("{item_id}:{content_index}");
        let block_index = if let Some(index) = self.thinking_blocks.get(&key).copied() {
            index
        } else {
            let index = self.partial.content.len();
            self.partial
                .content
                .push(ContentBlock::Thinking(ThinkingContent {
                    thinking: String::new(),
                    thinking_signature: None,
                }));
            self.thinking_blocks.insert(key, index);
            self.open_thinking_blocks.insert(index);
            self.pending_events.push_back(StreamEvent::ThinkingStart {
                content_index: index,
            });
            index
        };

        if let Some(ContentBlock::Thinking(thinking)) = self.partial.content.get_mut(block_index) {
            thinking.thinking.push_str(&delta);
        }

        self.pending_events.push_back(StreamEvent::ThinkingDelta {
            content_index: block_index,
            delta,
        });
    }

    fn process_thinking_done(&mut self, payload: &Value) {
        let item_id = payload
            .get("item_id")
            .and_then(Value::as_str)
            .unwrap_or("thinking");
        let content_index = payload
            .get("summary_index")
            .or_else(|| payload.get("content_index"))
            .and_then(Value::as_u64)
            .and_then(|value| usize::try_from(value).ok())
            .unwrap_or(0);
        let key = format!("{item_id}:{content_index}");
        if let Some(index) = self.thinking_blocks.get(&key).copied() {
            self.close_thinking_block(index);
        }
    }

    fn process_output_item_added(&mut self, payload: &Value) {
        let Some(item) = payload.get("item") else {
            return;
        };
        if item.get("type").and_then(Value::as_str) != Some("function_call") {
            return;
        }

        self.ensure_started();
        let item_id = item
            .get("id")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .unwrap_or_else(|| {
                let output_index = payload
                    .get("output_index")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                format!("function_call_{output_index}")
            });
        let tool_state_index = self.ensure_tool_call_state(&item_id);
        self.apply_tool_item_fields(tool_state_index, item);

        let arguments = item
            .get("arguments")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        if !arguments.is_empty() {
            self.tool_calls[tool_state_index]
                .arguments
                .push_str(&arguments);
            let content_index = self.tool_calls[tool_state_index].content_index;
            self.pending_events.push_back(StreamEvent::ToolCallDelta {
                content_index,
                delta: arguments,
            });
        }
    }

    fn process_tool_call_arguments_delta(&mut self, payload: &Value) {
        self.ensure_started();
        let item_id = payload
            .get("item_id")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .unwrap_or_else(|| {
                let output_index = payload
                    .get("output_index")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                format!("function_call_{output_index}")
            });
        let tool_state_index = self.ensure_tool_call_state(&item_id);
        let delta = payload
            .get("delta")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        self.tool_calls[tool_state_index].arguments.push_str(&delta);
        let content_index = self.tool_calls[tool_state_index].content_index;
        self.pending_events.push_back(StreamEvent::ToolCallDelta {
            content_index,
            delta,
        });
    }

    fn process_output_item_done(&mut self, payload: &Value) {
        let Some(item) = payload.get("item") else {
            return;
        };
        if item.get("type").and_then(Value::as_str) != Some("function_call") {
            return;
        }

        let item_id = item
            .get("id")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .unwrap_or_else(|| {
                let output_index = payload
                    .get("output_index")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                format!("function_call_{output_index}")
            });
        let tool_state_index = self.ensure_tool_call_state(&item_id);
        self.apply_tool_item_fields(tool_state_index, item);
        self.finalize_tool_call(tool_state_index);
    }

    fn process_terminal(&mut self, payload: &Value, incomplete_reason: Option<&str>) {
        self.ensure_started();
        if let Some(response) = payload.get("response") {
            self.apply_usage(response);
            if let Some(message) = response
                .get("error")
                .and_then(|error| error.get("message"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|message| !message.is_empty())
            {
                self.partial.error_message = Some(message.to_string());
            }
        }

        let has_tool_call = self.partial.content.iter().any(|block| match block {
            ContentBlock::ToolCall(tool_call) => {
                valid_tool_call_fields(&tool_call.id, &tool_call.name)
            }
            _ => false,
        });
        let reason = match incomplete_reason {
            Some("max_output_tokens") => StopReason::Length,
            Some("error") | Some("content_filter") => StopReason::Error,
            Some(_) => StopReason::Stop,
            None if has_tool_call => StopReason::ToolUse,
            None => StopReason::Stop,
        };
        self.finish_stream(reason);
    }

    fn process_error_event(&mut self, payload: &Value) {
        self.ensure_started();
        self.partial.stop_reason = StopReason::Error;
        if let Some(message) = payload
            .get("message")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|message| !message.is_empty())
        {
            self.partial.error_message = Some(message.to_string());
        }
        let error = std::mem::take(&mut self.partial);
        self.pending_events.push_back(StreamEvent::Error {
            reason: StopReason::Error,
            error,
        });
        self.done = true;
    }

    fn apply_usage(&mut self, response: &Value) {
        let Some(usage) = response.get("usage") else {
            return;
        };
        self.partial.usage.input = usage
            .get("input_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        self.partial.usage.output = usage
            .get("output_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        self.partial.usage.total_tokens = usage
            .get("total_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
    }

    fn ensure_tool_call_state(&mut self, item_id: &str) -> usize {
        if let Some(index) = self.tool_call_by_item_id.get(item_id).copied() {
            return index;
        }

        let content_index = self.partial.content.len();
        self.partial.content.push(ContentBlock::ToolCall(ToolCall {
            id: String::new(),
            name: String::new(),
            arguments: Value::Null,
            thought_signature: None,
        }));
        self.pending_events
            .push_back(StreamEvent::ToolCallStart { content_index });

        let index = self.tool_calls.len();
        self.tool_calls.push(ToolCallState {
            content_index,
            call_id: String::new(),
            name: String::new(),
            arguments: String::new(),
            ended: false,
        });
        self.tool_call_by_item_id.insert(item_id.to_string(), index);
        index
    }

    fn apply_tool_item_fields(&mut self, tool_state_index: usize, item: &Value) {
        let tool_state = &mut self.tool_calls[tool_state_index];
        if let Some(call_id) = item
            .get("call_id")
            .and_then(Value::as_str)
            .or_else(|| item.get("id").and_then(Value::as_str))
        {
            tool_state.call_id = call_id.to_string();
        }
        if let Some(name) = item.get("name").and_then(Value::as_str) {
            tool_state.name = name.to_string();
        }
        if let Some(arguments) = item.get("arguments").and_then(Value::as_str) {
            tool_state.arguments = arguments.to_string();
        }

        if let Some(ContentBlock::ToolCall(tool_call)) =
            self.partial.content.get_mut(tool_state.content_index)
        {
            tool_call.id.clone_from(&tool_state.call_id);
            tool_call.name.clone_from(&tool_state.name);
        }
    }

    fn finalize_tool_call(&mut self, tool_state_index: usize) {
        if self.tool_calls[tool_state_index].ended {
            return;
        }
        self.tool_calls[tool_state_index].ended = true;
        let content_index = self.tool_calls[tool_state_index].content_index;
        let arguments = self.tool_calls[tool_state_index].arguments.clone();
        let parsed_arguments = match serde_json::from_str(&arguments) {
            Ok(arguments) => arguments,
            Err(error) => {
                tracing::warn!(
                    error = %error,
                    raw = %arguments,
                    "Failed to parse responses tool arguments as JSON"
                );
                Value::Null
            }
        };

        if let Some(ContentBlock::ToolCall(tool_call)) = self.partial.content.get_mut(content_index)
        {
            if !valid_tool_call_fields(&tool_call.id, &tool_call.name) {
                return;
            }

            tool_call.arguments = parsed_arguments;
            self.pending_events.push_back(StreamEvent::ToolCallEnd {
                content_index,
                tool_call: tool_call.clone(),
            });
        }
    }

    fn close_text_block(&mut self, block_index: usize) {
        if !self.open_text_blocks.remove(&block_index) {
            return;
        }
        if let Some(ContentBlock::Text(text)) = self.partial.content.get(block_index) {
            self.pending_events.push_back(StreamEvent::TextEnd {
                content_index: block_index,
                content: text.text.clone(),
            });
        }
    }

    fn close_thinking_block(&mut self, block_index: usize) {
        if !self.open_thinking_blocks.remove(&block_index) {
            return;
        }
        if let Some(ContentBlock::Thinking(thinking)) = self.partial.content.get(block_index) {
            self.pending_events.push_back(StreamEvent::ThinkingEnd {
                content_index: block_index,
                content: thinking.thinking.clone(),
            });
        }
    }

    fn finish_stream(&mut self, reason: StopReason) {
        if self.done {
            return;
        }

        let mut open_blocks: Vec<usize> = self
            .open_text_blocks
            .iter()
            .copied()
            .chain(self.open_thinking_blocks.iter().copied())
            .collect();
        open_blocks.sort_unstable();
        open_blocks.dedup();
        for block_index in open_blocks {
            match self.partial.content.get(block_index) {
                Some(ContentBlock::Text(_)) => self.close_text_block(block_index),
                Some(ContentBlock::Thinking(_)) => self.close_thinking_block(block_index),
                _ => {}
            }
        }

        let mut tool_indexes: Vec<usize> = (0..self.tool_calls.len()).collect();
        tool_indexes.sort_by_key(|index| self.tool_calls[*index].content_index);
        for tool_index in tool_indexes {
            self.finalize_tool_call(tool_index);
        }

        self.partial.content.retain(is_valid_tool_call_block);

        self.partial.stop_reason = reason;
        let message = std::mem::take(&mut self.partial);
        self.pending_events
            .push_back(StreamEvent::Done { reason, message });
        self.done = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use asupersync::runtime::RuntimeBuilder;
    use futures::{StreamExt, stream};
    use serde::Deserialize;
    use std::collections::HashMap;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::path::PathBuf;
    use std::sync::mpsc;
    use std::time::Duration;

    #[derive(Debug, Deserialize)]
    struct ProviderFixture {
        cases: Vec<ProviderCase>,
    }

    #[derive(Debug, Deserialize)]
    struct ProviderCase {
        name: String,
        events: Vec<Value>,
        expected: Vec<EventSummary>,
    }

    #[derive(Debug, Deserialize, PartialEq)]
    struct EventSummary {
        kind: String,
        #[serde(default)]
        content_index: Option<usize>,
        #[serde(default)]
        delta: Option<String>,
        #[serde(default)]
        content: Option<String>,
        #[serde(default)]
        reason: Option<String>,
    }

    #[test]
    fn test_provider_info() {
        let provider = OpenAIResponsesProvider::new("gpt-5");
        assert_eq!(provider.name(), "openai");
        assert_eq!(provider.api(), "openai-responses");
    }

    #[test]
    fn test_build_request_includes_system_tools_and_history() {
        let provider = OpenAIResponsesProvider::new("gateway/gpt-5");
        let context = Context {
            system_prompt: Some("You are concise.".to_string().into()),
            messages: vec![
                Message::User(crate::model::UserMessage {
                    content: UserContent::Text("Ping".to_string()),
                    timestamp: 0,
                }),
                Message::assistant(AssistantMessage {
                    content: vec![
                        ContentBlock::Text(TextContent::new("I will read that file.")),
                        ContentBlock::ToolCall(ToolCall {
                            id: "call_123".to_string(),
                            name: "read_file".to_string(),
                            arguments: json!({ "path": "/tmp/test.txt" }),
                            thought_signature: None,
                        }),
                    ],
                    api: "openai-responses".to_string(),
                    provider: "gateway".to_string(),
                    model: "gateway/gpt-5".to_string(),
                    usage: Usage::default(),
                    stop_reason: StopReason::ToolUse,
                    error_message: None,
                    timestamp: 0,
                }),
                Message::tool_result(crate::model::ToolResultMessage {
                    tool_call_id: "call_123".to_string(),
                    tool_name: "read_file".to_string(),
                    content: vec![ContentBlock::Text(TextContent::new("hello"))],
                    details: None,
                    is_error: false,
                    timestamp: 0,
                }),
            ]
            .into(),
            tools: vec![ToolDef {
                name: "read_file".to_string(),
                description: "Read a file.".to_string(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "path": { "type": "string" }
                    },
                    "required": ["path"]
                }),
            }]
            .into(),
        };
        let options = StreamOptions {
            temperature: Some(0.1),
            max_tokens: Some(321),
            ..Default::default()
        };

        let body = provider.build_request_json(&context, &options);
        assert_eq!(body["model"], "gateway/gpt-5");
        assert_eq!(body["instructions"], "You are concise.");
        assert_eq!(body["stream"], true);
        assert_eq!(body["max_output_tokens"], 321);
        let temperature = body["temperature"]
            .as_f64()
            .expect("temperature should serialize as number");
        assert!((temperature - 0.1).abs() < 1e-6);
        assert_eq!(body["input"][0]["role"], "user");
        assert_eq!(body["input"][0]["content"][0]["type"], "input_text");
        assert_eq!(body["input"][1]["role"], "assistant");
        assert_eq!(body["input"][1]["content"][0]["type"], "output_text");
        assert_eq!(body["input"][2]["type"], "function_call");
        assert_eq!(body["input"][2]["call_id"], "call_123");
        assert_eq!(body["input"][3]["type"], "function_call_output");
        assert_eq!(body["input"][3]["output"], "hello");
        assert_eq!(body["tools"][0]["type"], "function");
        assert_eq!(body["tools"][0]["name"], "read_file");
    }

    #[test]
    fn test_build_request_skips_invalid_tool_calls_from_history() {
        let provider = OpenAIResponsesProvider::new("gateway/gpt-5");
        let context = Context {
            system_prompt: None,
            messages: vec![Message::assistant(AssistantMessage {
                content: vec![
                    ContentBlock::ToolCall(ToolCall {
                        id: "".to_string(),
                        name: "".to_string(),
                        arguments: Value::Null,
                        thought_signature: None,
                    }),
                    ContentBlock::ToolCall(ToolCall {
                        id: "call_ok".to_string(),
                        name: "skills_search".to_string(),
                        arguments: json!({}),
                        thought_signature: None,
                    }),
                ],
                api: "openai-responses".to_string(),
                provider: "gateway".to_string(),
                model: "gateway/gpt-5".to_string(),
                usage: Usage::default(),
                stop_reason: StopReason::ToolUse,
                error_message: None,
                timestamp: 0,
            })]
            .into(),
            tools: Vec::<ToolDef>::new().into(),
        };

        let body = provider.build_request_json(&context, &StreamOptions::default());
        let input = body["input"].as_array().expect("input array");

        assert_eq!(input.len(), 1);
        assert_eq!(input[0]["type"], "function_call");
        assert_eq!(input[0]["call_id"], "call_ok");
        assert_eq!(input[0]["name"], "skills_search");
    }

    #[test]
    fn test_stream_fixtures() {
        let fixture = load_fixture("openai_responses_stream.json");
        for case in fixture.cases {
            let events = collect_events(&case.events);
            let summaries: Vec<EventSummary> = events.iter().map(summarize_event).collect();
            assert_eq!(summaries, case.expected, "case {}", case.name);
        }
    }

    #[test]
    fn test_stream_drops_invalid_tool_call_placeholders_from_final_message() {
        let events = collect_events(&[
            json!({
                "type": "response.output_item.added",
                "output_index": 0,
                "item": {
                    "type": "function_call",
                    "id": "",
                    "call_id": "",
                    "name": "",
                    "arguments": ""
                }
            }),
            json!({
                "type": "response.output_item.done",
                "output_index": 0,
                "item": {
                    "type": "function_call",
                    "id": "",
                    "call_id": "",
                    "name": "",
                    "arguments": ""
                }
            }),
            json!({
                "type": "response.completed",
                "response": {
                    "incomplete_details": null,
                    "usage": {
                        "input_tokens": 1,
                        "output_tokens": 1,
                        "total_tokens": 2
                    }
                }
            }),
        ]);

        let done = events
            .iter()
            .find_map(|event| match event {
                StreamEvent::Done { message, .. } => Some(message),
                _ => None,
            })
            .expect("done event");

        assert!(
            !done
                .content
                .iter()
                .any(|block| matches!(block, ContentBlock::ToolCall(_))),
            "invalid function_call placeholder should not survive into final assistant message: {done:?}"
        );
    }

    #[test]
    fn test_stream_sets_bearer_auth_header() {
        let options = StreamOptions {
            api_key: Some("test-openai-key".to_string()),
            ..Default::default()
        };
        let captured = run_stream_and_capture_headers(&options).expect("captured request");
        assert_eq!(
            captured.headers.get("authorization").map(String::as_str),
            Some("Bearer test-openai-key")
        );
        assert_eq!(
            captured.headers.get("accept").map(String::as_str),
            Some("text/event-stream")
        );

        let body: Value = serde_json::from_str(&captured.body).expect("request body json");
        assert_eq!(body["stream"], true);
        assert_eq!(body["max_output_tokens"], DEFAULT_MAX_OUTPUT_TOKENS);
    }

    fn load_fixture(file_name: &str) -> ProviderFixture {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/provider_responses")
            .join(file_name);
        let raw = std::fs::read_to_string(path).expect("fixture read");
        serde_json::from_str(&raw).expect("fixture parse")
    }

    #[derive(Debug)]
    struct CapturedRequest {
        headers: HashMap<String, String>,
        body: String,
    }

    fn run_stream_and_capture_headers(options: &StreamOptions) -> Option<CapturedRequest> {
        let (base_url, rx) = spawn_test_server(200, "text/event-stream", &success_sse_body());
        let provider = OpenAIResponsesProvider::new("gpt-5").with_base_url(base_url);
        let context = Context {
            system_prompt: None,
            messages: vec![Message::User(crate::model::UserMessage {
                content: UserContent::Text("ping".to_string()),
                timestamp: 0,
            })]
            .into(),
            tools: Vec::new().into(),
        };

        let runtime = RuntimeBuilder::current_thread()
            .build()
            .expect("runtime build");
        runtime.block_on(async {
            let mut stream = provider.stream(&context, options).await.expect("stream");
            while let Some(event) = stream.next().await {
                if matches!(event.expect("stream event"), StreamEvent::Done { .. }) {
                    break;
                }
            }
        });

        rx.recv_timeout(Duration::from_secs(2)).ok()
    }

    fn success_sse_body() -> String {
        [
            "event: response.output_text.delta",
            r#"data: {"type":"response.output_text.delta","item_id":"msg_1","content_index":0,"delta":"pong"}"#,
            "",
            "event: response.completed",
            r#"data: {"type":"response.completed","response":{"incomplete_details":null,"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}"#,
            "",
        ]
        .join("\n")
    }

    fn spawn_test_server(
        status_code: u16,
        content_type: &str,
        body: &str,
    ) -> (String, mpsc::Receiver<CapturedRequest>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind test server");
        let addr = listener.local_addr().expect("local addr");
        let (tx, rx) = mpsc::channel();
        let body = body.to_string();
        let content_type = content_type.to_string();

        std::thread::spawn(move || {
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
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            || error.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        break;
                    }
                    Err(error) => panic!("read error: {error}"),
                }
            }

            let header_end = bytes
                .windows(4)
                .position(|window| window == b"\r\n\r\n")
                .expect("request header boundary");
            let header_text = String::from_utf8_lossy(&bytes[..header_end]).to_string();
            let headers = parse_headers(&header_text);
            let mut request_body = bytes[header_end + 4..].to_vec();

            let content_length = headers
                .get("content-length")
                .and_then(|value| value.parse::<usize>().ok())
                .unwrap_or(0);
            while request_body.len() < content_length {
                match socket.read(&mut chunk) {
                    Ok(0) => break,
                    Ok(n) => request_body.extend_from_slice(&chunk[..n]),
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            || error.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        break;
                    }
                    Err(error) => panic!("read error: {error}"),
                }
            }

            tx.send(CapturedRequest {
                headers,
                body: String::from_utf8_lossy(&request_body).to_string(),
            })
            .expect("send captured request");

            let reason = match status_code {
                401 => "Unauthorized",
                500 => "Internal Server Error",
                _ => "OK",
            };
            let response = format!(
                "HTTP/1.1 {status_code} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            socket
                .write_all(response.as_bytes())
                .expect("write response");
            socket.flush().expect("flush response");
        });

        (format!("http://{addr}/responses"), rx)
    }

    fn parse_headers(header_text: &str) -> HashMap<String, String> {
        let mut headers = HashMap::new();
        for line in header_text.lines().skip(1) {
            if let Some((name, value)) = line.split_once(':') {
                headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_string());
            }
        }
        headers
    }

    fn collect_events(events: &[Value]) -> Vec<StreamEvent> {
        let runtime = RuntimeBuilder::current_thread()
            .build()
            .expect("runtime build");
        runtime.block_on(async move {
            let byte_stream = stream::iter(events.iter().map(|event| {
                let event_type = event
                    .get("type")
                    .and_then(Value::as_str)
                    .unwrap_or("message");
                let data = serde_json::to_string(event).expect("serialize event");
                Ok(format!("event: {event_type}\ndata: {data}\n\n").into_bytes())
            }));
            let event_source = crate::sse::SseStream::new(Box::pin(byte_stream));
            let mut state = StreamState::new(
                event_source,
                "gpt-test".to_string(),
                "openai-responses".to_string(),
                "gateway".to_string(),
            );
            let mut out = Vec::new();

            while let Some(item) = state.event_source.next().await {
                let msg = item.expect("SSE event");
                state
                    .process_event(msg.event.as_ref(), &msg.data)
                    .expect("process_event");
                out.extend(state.pending_events.drain(..));
                if state.done {
                    break;
                }
            }

            out
        })
    }

    fn summarize_event(event: &StreamEvent) -> EventSummary {
        match event {
            StreamEvent::Start { .. } => EventSummary {
                kind: "start".to_string(),
                content_index: None,
                delta: None,
                content: None,
                reason: None,
            },
            StreamEvent::TextStart { content_index } => EventSummary {
                kind: "text_start".to_string(),
                content_index: Some(*content_index),
                delta: None,
                content: None,
                reason: None,
            },
            StreamEvent::TextDelta {
                content_index,
                delta,
            } => EventSummary {
                kind: "text_delta".to_string(),
                content_index: Some(*content_index),
                delta: Some(delta.clone()),
                content: None,
                reason: None,
            },
            StreamEvent::TextEnd {
                content_index,
                content,
            } => EventSummary {
                kind: "text_end".to_string(),
                content_index: Some(*content_index),
                delta: None,
                content: Some(content.clone()),
                reason: None,
            },
            StreamEvent::Done { reason, .. } => EventSummary {
                kind: "done".to_string(),
                content_index: None,
                delta: None,
                content: None,
                reason: Some(reason_to_string(*reason)),
            },
            StreamEvent::Error { reason, .. } => EventSummary {
                kind: "error".to_string(),
                content_index: None,
                delta: None,
                content: None,
                reason: Some(reason_to_string(*reason)),
            },
            _ => EventSummary {
                kind: "other".to_string(),
                content_index: None,
                delta: None,
                content: None,
                reason: None,
            },
        }
    }

    fn reason_to_string(reason: StopReason) -> String {
        match reason {
            StopReason::Stop => "stop",
            StopReason::Length => "length",
            StopReason::ToolUse => "tool_use",
            StopReason::Error => "error",
            StopReason::Aborted => "aborted",
        }
        .to_string()
    }
}
