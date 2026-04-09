# Prehen Agent Runtime Contract V1 Design

Date: 2026-04-08
Status: Implemented
Builds on:
- `docs/superpowers/specs/2026-03-27-agent-gateway-platform-design.md`
- `docs/superpowers/specs/2026-03-28-agent-wrapper-integration-design.md`
- `docs/superpowers/specs/2026-04-07-pi-json-wire-protocol-compatibility-design.md`
- `docs/superpowers/specs/2026-04-08-agent-runtime-launch-contract-and-diagnostics-design.md`

## 1. Summary

Prehen should define a stable Gateway-to-agent runtime contract that is independent of the current `pi` CLI shape.

The Gateway will stop expressing launch semantics through ad hoc flags such as `--mode json`, `--provider`, and `--append-system-prompt`, and instead launch agents through a dedicated `run --stdio-json` entrypoint with explicit session metadata.

This contract is intended to be the implementation target for the future Rust agent runtime.

## 2. Goals

### 2.1 Goals

- define one stable agent startup contract owned by Prehen
- pass session identity explicitly instead of hiding session continuity in transcript text
- let the Gateway remain the single owner of launch semantics
- make agent implementations independent of the legacy `pi` flag layout
- keep MCP wiring explicit and inspectable

### 2.2 Non-Goals

- preserving backward compatibility with the current `pi` CLI launch shape
- allowing users to configure arbitrary runtime `args`
- redesigning the stdio JSON event protocol in this slice
- deciding agent-side on-disk session file formats

## 3. Design Principles

- the Gateway owns launch contract details
- the agent owns session persistence under a Gateway-provided session root
- session identity must be explicit at process startup
- model selection remains user-driven at the profile layer, but launch flag encoding is Gateway-owned
- turn submission happens over stdio JSON, not as a launch-time positional prompt argument

## 4. Stable Launch Command

The Gateway must launch the agent with this command shape:

```bash
<agent-binary> run --stdio-json \
  --model <provider/model> \
  --session-dir <session-dir> \
  --session-id <session-id> \
  --workspace <workspace> \
  --system-prompt <system-prompt> \
  [--mcp-url <mcp-url> --mcp-token <mcp-token>]
```

The command is a contract, not a suggestion.

The agent must accept this exact subcommand and flag surface.

## 5. Required CLI Arguments

### 5.1 `run`

Fixed subcommand that puts the agent into runtime execution mode.

### 5.2 `--stdio-json`

Fixed flag that selects stdio JSON protocol mode.

This replaces legacy mode-selection flags such as `--mode json`.

### 5.3 `--model <provider/model>`

The Gateway must pass a normalized model reference in the exact format:

```text
<provider>/<model>
```

Examples:

- `github-copilot/gpt-5.4-mini`
- `openai/gpt-5.4`
- `prehen/coder_default`

Users still choose provider/model defaults through profile config and request overrides.
The Gateway owns only the normalization and flag encoding of that choice.

### 5.4 `--session-dir <session-dir>`

The Gateway must pass the root directory that the agent should use for session storage.

Default directory:

```text
~/.prehen/agents/<agent-id>/sessions
```

`<agent-id>` should resolve to the Gateway-level logical agent identifier, normally the configured profile id/name.

The agent must not invent a different session root when this flag is present.

### 5.5 `--session-id <session-id>`

The Gateway must pass the logical session identifier.

Session semantics:

- a new logical session uses a new `session-id`
- a continued logical session reuses the same `session-id`
- the agent determines whether to create or resume local state by combining `session-dir` and `session-id`

V1 does not require a separate `--session-mode new|resume` flag.
If later needed, that can be added in V2.

### 5.6 `--workspace <workspace>`

The Gateway must pass the default working directory for the agent.

This is also the virtual `$HOME` root from the agent's perspective.

The agent should treat this path as the default process cwd for tool execution and file-relative behavior unless a more specific operation overrides it.

### 5.7 `--system-prompt <system-prompt>`

The Gateway must pass the fully assembled system prompt.

The agent must not require prompt fragments from additional flags or environment variables.

This replaces legacy launch-time prompt injection such as `--append-system-prompt`.

## 6. Optional MCP Arguments

If the selected agent binary supports MCP flag-based wiring, the Gateway must append:

```bash
--mcp-url <mcp-url>
--mcp-token <mcp-token>
```

Rules:

- both flags are passed together
- neither flag is passed when MCP is unavailable for the session
- the Gateway decides whether MCP metadata exists
- the agent decides how to use the provided MCP endpoint and token

V1 standardizes the flag names as `--mcp-url` and `--mcp-token`.

## 7. Required Environment Variables

The Gateway must inject:

```bash
PREHEN_API_KEY=<api-key>
```

This is the credential the agent uses when calling the Prehen LLM Gateway.

## 8. Recommended Environment Variables

To make the runtime contract self-contained across ports and deployment layouts, Prehen should also inject:

```bash
PREHEN_BASE_URL=<prehen-llm-gateway-base-url>
```

For example:

```bash
PREHEN_BASE_URL=http://127.0.0.1:4000/llm/openai/v1
```

Without this value, the agent must rely on out-of-band knowledge of the local Gateway address.

V1 should treat `PREHEN_BASE_URL` as strongly recommended and likely required in implementation, even if the current request only hard-requires `PREHEN_API_KEY`.

## 9. Session Lifecycle Semantics

The runtime contract should support short-lived agent processes.

Recommended lifecycle:

1. Gateway resolves or creates a logical `session-id`
2. Gateway launches a fresh agent process for the current turn
3. Agent loads or creates local session state under `session-dir/session-id`
4. Gateway submits the turn over stdio JSON
5. Agent exits after the turn completes

This design means:

- session continuity is explicit and persistent
- process continuity is optional
- the Gateway no longer has to encode session state indirectly in startup-only prompt arguments

## 10. Stdio Turn Contract Boundary

Under V1, launch parameters are only for runtime initialization and session binding.

The Gateway should not encode the current user turn as an extra positional CLI argument.

Instead:

- startup establishes runtime mode and session binding
- message turns travel over the stdio JSON protocol
- steering, follow-up, and future control messages remain protocol events, not launch flags

## 11. User Config Boundary

User runtime config remains intentionally thin:

```yaml
runtimes:
  rust-agent:
    command: "/path/to/prehen-agent"
    env:
      RUST_LOG: "debug"
```

Users may configure:

- binary location
- static environment variables

Users may not configure:

- runtime args
- session flags
- system prompt flags
- model flag shape
- MCP flag shape

## 12. Compatibility And Migration

This contract is not backward compatible with the current `pi`-specific launch surface.

The following legacy launch details should be treated as implementation details to retire from the long-term contract:

- `--mode json`
- `--provider ...`
- `--append-system-prompt ...`
- `OPENAI_API_KEY`
- `OPENAI_BASE_URL`
- launch-time positional prompt text

Bridging to the current `pi` runtime may still exist temporarily inside Prehen wrappers, but that bridge is not the target contract for new agents.

## 13. Validation Rules

Gateway-side validation should fail early when:

- the binary command is missing
- `session-dir` cannot be created or accessed
- `session-id` is missing
- `workspace` is missing or not absolute
- `system-prompt` is missing
- MCP metadata is partially present

Agent-side validation should fail early when:

- required flags are missing
- `--model` is not in `<provider>/<model>` format
- `--stdio-json` is missing in `run` mode
- `session-dir` or `workspace` are unusable

## 14. Example

Example launch:

```bash
/usr/local/bin/prehen-agent run --stdio-json \
  --model github-copilot/gpt-5.4-mini \
  --session-dir /Users/me/.prehen/agents/coder/sessions \
  --session-id sess_01JR9J3R9J5J8Y4T9A2D4A6J3H \
  --workspace /Users/me/.prehen/workspaces/coder/current \
  --system-prompt "You are Prehen coder..." \
  --mcp-url http://127.0.0.1:4000/mcp/v1 \
  --mcp-token secret-token
```

Example env:

```bash
PREHEN_API_KEY=prehen-local-gateway
PREHEN_BASE_URL=http://127.0.0.1:4000/llm/openai/v1
RUST_LOG=debug
```

## 15. Consequences

### 15.1 Positive

- Rust agent implementation gets a stable contract to target
- session handling becomes explicit
- Gateway and agent responsibilities are clearer
- the launch contract no longer depends on `pi`-specific legacy flags

### 15.2 Trade-Offs

- Gateway and wrapper code will need a breaking contract transition
- the current `pi` compatibility layer will eventually need either an adapter or retirement
- one additional explicit environment variable, `PREHEN_BASE_URL`, is likely necessary for a self-contained runtime contract

## 16. Recommended Next Steps

1. approve this V1 runtime contract as the target contract for new agents
2. write an implementation plan for Gateway-side migration from the current `pi` launch adapter
3. write a matching Rust agent CLI spec and tests against this contract
4. decide whether `PREHEN_BASE_URL` is promoted from recommended to required before implementation starts
