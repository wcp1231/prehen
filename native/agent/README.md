<h1 align="center">prehen-agent</h1>

`prehen-agent` 是一个 embedding-first 的 Agent 库和 headless CLI。Rust 原生集成边界是 `prehen_agent::embed`，面向其他语言或 FFI/NIF 的稳定边界是 `prehen_agent::host`，而 stdio JSON / RPC 是构建在这些 facade 之上的进程适配层，保留 gateway-only LLM 接入、线性 session 持久化，以及 session 级 MCP 接入能力。

## 当前范围

- 可嵌入 Rust 库，公开 `prehen_agent::embed`
- 面向 FFI / NIF 的宿主边界，公开 `prehen_agent::host`
- 独立 CLI 程序，面向 headless / RPC / stdio JSON 使用
- 支持多个 session，每个 session 有自己的 workspace
- session 保留本地存储与恢复能力，采用线性模型
- 通过 `--model <provider>/<model>` 保留 provider label，但运行时统一走 gateway
- 支持 session 级 MCP context

## 不包含的范围

- TUI / 交互式终端界面
- theme 系统
- 复杂 session tree / branch / navigation
- 通过脚本或插件机制扩展 Agent
- 大型 benchmark / perf harness

## 快速示例

### Embedding API

```rust
use prehen_agent::embed::{
    PrehenAgentDeliveryMode, PrehenAgentMessageRequest, PrehenAgentRuntime,
    PrehenAgentSessionConfig,
};

let gateway_base_url = "https://gateway.example/v1".to_string();
let gateway_api_key = "prehen-secret".to_string();

let runtime = PrehenAgentRuntime::new()?;
let session = runtime
    .open_session(PrehenAgentSessionConfig {
        model: "openai/gpt-5.4".into(),
        session_dir: "/path/to/sessions".into(),
        session_id: "demo-001".into(),
        workspace: "/path/to/project".into(),
        system_prompt: "You are Prehen Agent.".into(),
        base_url: gateway_base_url,
        api_key: gateway_api_key,
        mcp_url: None,
        mcp_token: None,
    })
    .await?;

session.set_event_sink(std::sync::Arc::new(|event| {
    eprintln!("{event:?}");
}))?;

session
    .send_message(
        PrehenAgentMessageRequest {
            message: "hello".into(),
            images: Vec::new(),
        },
        PrehenAgentDeliveryMode::Immediate,
    )
    .await?;
```

库侧集成直接通过 `PrehenAgentSessionConfig.base_url` 和 `PrehenAgentSessionConfig.api_key` 传入 gateway 凭据；只有 CLI 适配层才读取 `PREHEN_*` 环境变量。

### Host / FFI API

```rust
use prehen_agent::host::PrehenAgentHost;

let host = PrehenAgentHost::new()?;
let session = host.open_session(
    &serde_json::json!({
        "model": "openai/gpt-5.4",
        "session_dir": "/path/to/sessions",
        "session_id": "demo-001",
        "workspace": "/path/to/project",
        "system_prompt": "You are Prehen Agent.",
        "base_url": "https://gateway.example/v1",
        "api_key": "prehen-secret"
    })
    .to_string(),
)?;

host.register_notifier(session, std::sync::Arc::new(|session_id| {
    eprintln!("session {session_id} has pending events");
}))?;

host.send_message(
    session,
    &serde_json::json!({
        "message": "hello",
        "images": [],
        "delivery_mode": "immediate"
    })
    .to_string(),
)?;

let events_json = host.drain_events(session)?;
```

`prehen_agent::host` 的语义是：

- `HostSessionId` 是 opaque handle
- `register_notifier` 只发 wake-up signal，不直接推送完整 event
- `drain_events` 才是真实事件数据面，返回当前 session 的 JSON event batch
- `get_state` / `get_messages` / `abort` / `close_session` 都以 host-friendly JSON 或显式生命周期方法暴露

### CLI / stdio JSON

```bash
export PREHEN_BASE_URL="https://gateway.example/v1"
export PREHEN_API_KEY="prehen-secret"

# 启动一个 headless session
prehen-agent run --stdio-json \
  --model openai/gpt-5.4 \
  --session-dir /path/to/sessions \
  --session-id demo-001 \
  --workspace /path/to/project \
  --system-prompt "You are Prehen Agent."

# 可选传入 MCP 服务器
prehen-agent run --stdio-json \
  --model openai/gpt-5.4 \
  --session-dir /path/to/sessions \
  --session-id demo-001 \
  --workspace /path/to/project \
  --system-prompt "You are Prehen Agent." \
  --mcp-url http://127.0.0.1:3000/sse --mcp-token secret-token
```

运行时启动契约保持严格且简单，CLI 只负责校验和映射参数，再交给 embedding facade：

- embedding library 直接通过 `PrehenAgentSessionConfig.base_url` / `PrehenAgentSessionConfig.api_key` 提供 gateway 配置
- CLI adapter 继续通过 `PREHEN_BASE_URL` / `PREHEN_API_KEY` 读取 gateway 配置，再映射到 `PrehenAgentSessionConfig`
- session 恢复使用 `--session-dir` + `--session-id`
- 不再使用 `--base-url`、`--api-key`、`--protocol` 或 `--session-path`

## 代码结构

- `src/main.rs`: CLI 入口
- `src/agent.rs`: Agent 主循环
- `src/rpc.rs`: stdio JSON / RPC 模式
- `src/session.rs`: session 持久化
- `src/session_index.rs`: `index.json` 摘要索引
- `src/providers/`: OpenAI-compatible gateway provider 实现
- `src/tools.rs`: MCP tool 抽象与 session tool set
- `src/mcp/`: MCP 相关基础模块

## 开发检查

```bash
cargo fmt --all
RUSTC_BOOTSTRAP=1 cargo check --all-targets
./verify --offline
```
