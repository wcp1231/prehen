# RPC Protocol

Prehen Agent supports a headless stdio JSON mode for integration with IDEs and other tools.
This transport is a process adapter over the library surfaces, not the primary embedding boundary:

- Rust-native embedding should use `prehen_agent::embed`
- FFI / NIF style embedding should use `prehen_agent::host`
- stdio JSON exists for subprocess integration and gateway orchestration

Concretely, the current stdio runtime is built over `prehen_agent::embed`:

- CLI startup validates inputs and opens a `PrehenAgentSessionHandle`
- stdin commands delegate to `PrehenAgentSessionHandle::{send_message, abort, state, messages}`
- stdout events are projections of `PrehenAgentEvent`

Delivery and lifecycle semantics are owned by the embedded session driver, not by the stdio adapter:

- `prompt`, `steer`, and `follow_up` all delegate to `PrehenAgentSessionHandle::send_message`
- `abort` delegates to `PrehenAgentSessionHandle::abort`
- `close` semantics remain owned by `prehen_agent::embed`; stdio does not maintain a second queue or lifecycle model

## Usage

Start Prehen Agent in stdio JSON mode:
```bash
export PREHEN_BASE_URL="https://gateway.example/v1"
export PREHEN_API_KEY="prehen-secret"

prehen-agent run --stdio-json \
   --model openai/gpt-5.4 \
   --session-dir /path/to/sessions \
   --session-id demo-001 \
   --workspace /path/to/project \
   --system-prompt "You are Prehen Agent." \
   --mcp-url http://127.0.0.1:8080/mcp/sse
```

Headless startup accepts `PREHEN_BASE_URL` and `PREHEN_API_KEY` only for gateway configuration.
The embedding library does not read those environment variables directly; callers pass
`base_url` and `api_key` through `PrehenAgentSessionConfig`, and the CLI adapter maps env input into that struct.
Legacy startup flags such as `--base-url`, `--api-key`, `--protocol`, and `--session-path` are not part of the MVP contract.

If you are embedding Prehen Agent as a library rather than launching it as a subprocess:

- use `prehen_agent::embed` when the caller is Rust and can work with `PrehenAgentSessionHandle`
- use `prehen_agent::host` when the caller is a foreign runtime and needs opaque session ids, JSON payloads, and `register_notifier + drain_events`

Communication is via **JSON Lines** over stdin/stdout. Each line must be a valid JSON object.

## Transport Model

The runtime uses two parallel JSONL channels over stdio:

- `stdin`: request commands sent by the caller to Prehen Agent
- `stdout`: responses and runtime events emitted by Prehen Agent

Every line must be exactly one UTF-8 JSON object.

Important behavior:

- Pi emits a `session` event on stdout immediately after startup.
- The caller should consume that first line before sending or interpreting later traffic.
- After that, stdout may contain both command `response` objects and runtime `event` objects.
- For generation turns, `agent_end` is the terminal event.

## Caller State Machine

The intended caller flow is:

1. Start `prehen-agent run --stdio-json ...`
2. Read the first stdout line
3. Assert it is a `session` event
4. Send a command on stdin
5. Read stdout until the matching `response` confirms acceptance or failure
6. If the command starts generation, continue consuming stdout events
7. Treat `message_update.assistantMessageEvent.type == "text_delta"` as assistant token deltas
8. Treat `agent_end` as the only terminal event for the turn

Minimal turn:

```text
start process
  -> stdout: session
stdin: prompt
  -> stdout: response(success=true)
  -> stdout: message_update(text_delta)*
  -> stdout: agent_end
```

## Request Format

### Request
```json
{
  "id": "req-1",
  "type": "command_name",
  "param": "value"
}
```

The `id` is optional but strongly recommended. If provided, Prehen Agent echoes it in the command `response`.

### Response
```json
{
  "id": "req-1",
  "type": "response",
  "command": "command_name",
  "success": true,
  "data": { ... },
  "error": "Error message if success is false"
}
```

### Runtime Events
```json
{
  "type": "event_name",
  "data": "..."
}
```

Prehen Agent writes runtime events directly to stdout. The published `prehen-agent-json-v1` stable slice is defined in:

- [docs/protocols/prehen-agent-json-v1.md](protocols/prehen-agent-json-v1.md)
- [docs/protocols/prehen-agent-json-v1-compatibility.md](protocols/prehen-agent-json-v1-compatibility.md)

## Commands

### Chat
- **prompt**: Send a user message.
  - Params: `message` (string), `images` (optional array), `streamingBehavior` (`"steer"`, `"followUp"`, or `"follow_up"`, optional).
  - Delivery mapping: no `streamingBehavior` -> `Immediate`, `"steer"` -> `Steer`, `"followUp"` / `"follow_up"` -> `FollowUp`.
- **steer**: Send a steer message.
  - Params: `message`.
- **follow_up**: Send a follow-up message.
  - Params: `message`.
- **abort**: Stop generation.

### State
- **get_state**: Get the embedded session state projection, including lifecycle, queue counts, activity timestamps, and runtime model metadata.
- **get_messages**: Get conversation history.

### Removed From The MVP Surface
- `get_session_stats`
- `set_steering_mode`
- `set_auto_compaction`
- `set_auto_retry`
- `abort_retry`
- `set_session_name`
- `export_html`
- `compact`
- `get_available_models`
- `set_model`
- `cycle_model`
- `set_thinking_level`
- `cycle_thinking_level`
- `get_last_assistant_text`
- `get_commands`
- legacy local-tool RPC commands

`get_state` is backed by `PrehenAgentSessionHandle::state()`. Compatibility fields such as `isStreaming`, `isCompacting`, and `pendingMessageCount` are derived from the embedded state rather than maintained as RPC-local truth.

### Tool Execution
Prehen Agent does not expose local built-in tools over RPC.
All runtime tool calls come from the session's configured MCP servers and are executed through the session MCP tool set.

## Events

### Session Header

Prehen Agent emits this immediately after startup:

```json
{
  "type": "session",
  "version": 3,
  "id": "demo-001",
  "cwd": "/path/to/workspace"
}
```

Fields:

- `type`: always `session`
- `version`: current session wire version
- `id`: current session id
- `cwd`: current workspace / default working directory

### Command Responses

Successful command acknowledgement:

```json
{
  "id": "req-1",
  "type": "response",
  "command": "prompt",
  "success": true
}
```

Failed command acknowledgement:

```json
{
  "id": "req-1",
  "type": "response",
  "command": "prompt",
  "success": false,
  "error": "Missing message"
}
```

### Generation Events

The most important generation events are:

- `agent_start`
- `message_start`
- `message_update`
- `message_end`
- `turn_start`
- `turn_end`
- `tool_execution_started`
- `tool_execution_completed`
- `auto_retry_start`
- `auto_retry_end`
- `auto_compaction_start`
- `auto_compaction_end`
- `agent_end`

For integration purposes, the stable output projection is:

- `session`: startup/session context
- `message_update` with `assistantMessageEvent.type == "text_delta"`: assistant text delta
- `agent_end`: final assistant output and turn completion

Adapter event mapping:

- `PrehenAgentEvent::Session` -> `session`
- `PrehenAgentEvent::MessageUpdate` -> `message_update`
- `PrehenAgentEvent::AgentEnd` -> `agent_end`
- `PrehenAgentEvent::Error` -> `error`

Example text delta:

```json
{
  "type": "message_update",
  "message": {
    "role": "assistant",
    "content": []
  },
  "assistantMessageEvent": {
    "type": "text_delta",
    "delta": "hello"
  }
}
```

Example terminal event:

```json
{
  "type": "agent_end",
  "messages": [
    {
      "role": "assistant",
      "content": [
        {
          "type": "text",
          "text": "hello"
        }
      ]
    }
  ]
}
```

`agent_end` is the only terminal event in the current stable slice. Callers should not treat the turn as complete before receiving it.

## Common Commands

### `prompt`

Minimal request:

```json
{
  "id": "req-1",
  "type": "prompt",
  "message": "hello"
}
```

With base64 image input:

```json
{
  "id": "req-2",
  "type": "prompt",
  "message": "describe this image",
  "images": [
    {
      "type": "image",
      "source": {
        "type": "base64",
        "mediaType": "image/png",
        "data": "<base64-data>"
      }
    }
  ]
}
```

While a generation is in progress, the caller may enqueue a steering prompt:

```json
{
  "id": "req-3",
  "type": "prompt",
  "message": "refocus on the error handling path",
  "streamingBehavior": "steer"
}
```

While a generation is in progress, the caller may also enqueue post-run work:

```json
{
  "id": "req-4",
  "type": "prompt",
  "message": "after this finishes, summarize the root cause",
  "streamingBehavior": "followUp"
}
```

`streamingBehavior` currently supports `"steer"`, `"followUp"`, and `"follow_up"`.

### `get_state`

```json
{
  "id": "req-10",
  "type": "get_state"
}
```

Example response shape:

```json
{
  "id": "req-10",
  "type": "response",
  "command": "get_state",
  "success": true,
  "data": {
    "sessionId": "demo-001",
    "workspace": "/path/to/workspace",
    "isStreaming": false
  }
}
```

### `get_messages`

```json
{
  "id": "req-11",
  "type": "get_messages"
}
```

This returns normalized linear session history in `data.messages`.

### `abort`

```json
{
  "id": "req-12",
  "type": "abort"
}
```

This requests cancellation of the current embedded run only. It does not introduce a separate RPC-side abort lifecycle.

## Minimal End-to-End Example

Caller sends:

```json
{"id":"1","type":"prompt","message":"hello"}
```

Pi may emit:

```json
{"type":"session","version":3,"id":"demo-001","cwd":"/workspace"}
{"id":"1","type":"response","command":"prompt","success":true}
{"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"hel"}}
{"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"lo"}}
{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"hello"}]}]}
```

The caller should concatenate the `delta` values during streaming and treat `agent_end` as the final source of truth for the completed assistant message.
