# Prehen Agent Runtime Transport Architecture Design

Date: 2026-04-08
Status: Proposed
Builds on:
- `docs/superpowers/specs/2026-03-27-agent-gateway-platform-design.md`
- `docs/superpowers/specs/2026-04-04-agent-vfs-mcp-design.md`
- `docs/superpowers/specs/2026-04-07-pi-json-wire-protocol-compatibility-design.md`
- `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`

## 1. Summary

Prehen should keep one top-level agent runtime abstraction while allowing multiple runtime transports underneath it.

The immediate target is:

- keep `stdio` process integration supported for compatibility and external agents
- add a Rust `NIF` transport as the default built-in agent path
- keep Gateway, session, replay, MCP, and frontend layers transport-neutral

This means Prehen should stop treating "agent runtime" and "external CLI process" as the same thing.

Instead:

- the Gateway owns one session-bound runtime contract
- transport adapters bind that contract to either `stdio` or `NIF`
- the default product experience uses the `NIF` adapter
- compatibility with the current `pi`-style JSON agent remains available through the `stdio` adapter

## 2. Why This Exists

Prehen's recent runtime-contract work intentionally stabilized the Gateway-owned launch contract for external short-lived agents.

That work is still useful, but it encodes one specific transport:

- launch a child process
- pass startup metadata through CLI flags and env
- exchange turn messages over stdio JSON

The planned Rust-native agent changes the transport, not the product boundary.

The desired end state is:

- Prehen still owns session lifecycle, model routing, system prompt assembly, VFS/MCP access, and canonical events
- the agent still runs Rust logic
- only the transport boundary changes from child process IPC to in-process native calls

If Prehen models these as different top-level runtime systems, the architecture will fork unnecessarily.

If Prehen models them as one runtime with pluggable transports, the higher layers can stay stable while transports evolve independently.

## 3. Goals

### 3.1 Goals

- preserve one transport-neutral agent runtime abstraction
- support at least two transports: `stdio` and `nif`
- make `nif` the default built-in agent integration path
- retain `stdio` support for external agents and compatibility validation
- keep session, MCP, VFS, replay, and frontend event flow independent of transport choice
- allow the same logical session contract to work across both transports
- make protocol and transport tests reusable across transport implementations

### 3.2 Non-Goals

- removing `stdio` support
- redefining `pi-json-v1` as a generic multi-transport protocol
- forcing `nif` runtimes to emulate CLI launch flags internally
- deciding the final Rust crate layout in this document
- redesigning VFS or MCP semantics in this document

## 4. Confirmed Design Decisions

### 4.1 One Runtime Abstraction

Prehen should expose one logical agent runtime boundary to the rest of the system.

That boundary should represent:

- session-bound runtime initialization
- turn submission
- control message submission
- event streaming back into canonical Gateway events
- orderly shutdown and failure reporting

The rest of the Gateway should not branch on whether the runtime is backed by a process or a NIF.

### 4.2 Transport Is An Adapter Detail

`stdio` and `nif` are transport adapters of the same runtime contract.

They should not define different top-level concepts such as:

- separate session models
- separate replay models
- separate frontend event contracts
- separate profile semantics

Transport-specific details are real, but they belong inside the adapter boundary.

### 4.3 NIF Is The Default, Not The Only Path

The default built-in agent should move to the `nif` transport.

Prehen must still support external-agent transports when needed, including the existing `pi`-style `stdio` integration.

This preserves:

- compatibility testing against an external oracle
- independent agent development outside the main executable
- a fallback path when native embedding is unavailable or still under development

### 4.4 The Runtime Contract Must Become Transport-Neutral

The current V1 runtime contract document mixes:

- transport-neutral session metadata
- transport-specific `stdio` launch encoding

Those concerns should be split conceptually:

- the runtime contract defines what metadata and events exist
- a transport binding defines how that contract is encoded for one transport

For `stdio`, the existing launch flags remain useful as the binding surface.
For `nif`, the same metadata should be passed as native initialization input.

## 5. Architecture

### 5.1 Layer Model

Prehen should structure the runtime boundary into four layers:

1. `AgentRuntime` interface
2. runtime contract types
3. transport adapters
4. transport-specific bindings

Responsibilities:

- `AgentRuntime`
  The transport-neutral Elixir behavior used by session and Gateway code.
- runtime contract types
  The shared shapes for session metadata, turn envelopes, control messages, runtime capabilities, and normalized diagnostics.
- transport adapters
  The Elixir modules that implement the runtime behavior using one transport such as `stdio` or `nif`.
- transport-specific bindings
  The concrete encoding for that transport, such as CLI args plus JSON lines for `stdio`, or Rustler calls plus native resources for `nif`.

### 5.2 Recommended Module Direction

The target shape should look roughly like:

- `Prehen.Agents.Runtime`
- `Prehen.Agents.Runtime.Contract`
- `Prehen.Agents.Runtime.SessionContext`
- `Prehen.Agents.Runtime.TurnEnvelope`
- `Prehen.Agents.Runtime.ControlMessage`
- `Prehen.Agents.Runtime.Diagnostics`
- `Prehen.Agents.Transports.Stdio`
- `Prehen.Agents.Transports.Stdio.BindingV1`
- `Prehen.Agents.Transports.Nif`
- `Prehen.Agents.Transports.Nif.BindingV1`

Exact module names may vary, but the split should remain.

### 5.3 Session Context

The transport-neutral runtime initialization payload should include at least:

- logical agent id
- runtime id
- session id
- session storage root
- workspace root
- model reference
- fully assembled system prompt
- MCP connection metadata when available
- Gateway-issued auth material needed for downstream LLM access

These are semantic inputs to the runtime contract.

They are not inherently CLI flags.

### 5.4 Turn And Control Submission

The runtime boundary should distinguish between:

- runtime initialization
- turn submission
- control messages during execution

The transport-neutral model should support:

- one submitted user turn
- optional `steer` messages while a turn is running
- optional `followUp` messages for delivery after completion according to agent semantics

The shared contract defines the message kinds and timing boundary.
The transport decides how to carry them.

### 5.5 Canonical Event Projection

Canonical Gateway events must remain transport-neutral.

Raw transport outputs may differ:

- `stdio` emits JSON lines and process lifecycle signals
- `nif` emits native callbacks, messages, or buffered event batches

But both must project into the same canonical session event model used by:

- browser replay
- live UI updates
- session persistence
- telemetry

## 6. Transport Bindings

### 6.1 Stdio Binding

The existing runtime contract V1 should be treated as the first `stdio` binding, not as the complete long-term runtime definition.

The `stdio` binding includes:

- child process launch
- CLI flag encoding
- environment injection
- stdio JSON framing
- support probing based on stdout headers and event validation

`pi-json-v1` remains a wire protocol compatibility target inside this binding.

### 6.2 NIF Binding

The `nif` binding should pass the same logical runtime inputs through native calls instead of CLI and stdio.

Expected binding responsibilities:

- initialize a native runtime resource from the session context
- submit one turn envelope into the native runtime
- forward `steer` and `followUp` control messages while work is active
- receive native event output and project it into the same canonical event flow
- clean up native resources when the turn completes or fails

The `nif` binding should not invent a second product contract.

### 6.3 Semantics Reuse

Where practical, the `nif` binding should reuse the same event semantics already formalized for `pi-json-v1`, even if the on-the-wire representation differs.

Examples:

- `session`
- `turn_start`
- assistant text updates
- tool execution lifecycle
- `agent_end`

This reduces drift between transports and makes compatibility tests portable.

The goal is semantic equivalence, not byte-for-byte protocol identity.

## 7. Failure And Diagnostics Model

The transport-neutral runtime boundary should define a shared diagnostic model.

Shared fields should include:

- `reason`
- `phase`
- `transport`
- `detail`
- transport-local excerpts or metadata when useful

Examples:

- `stdio` may attach `stderr_excerpt`, `stdout_excerpt`, `exit_status`
- `nif` may attach `native_error`, `panic_boundary`, `resource_state`

This allows the Gateway, logs, and UI to report useful failures without learning each transport's internals.

## 8. Configuration Model

Profile-level runtime selection should stay thin.

Users should choose:

- which logical agent profile to use
- which runtime implementation that profile points at
- minimal runtime-specific static config such as binary path for external runtimes

Users should not configure transport contract details such as:

- `stdio` launch flags
- session metadata encoding
- MCP argument wiring
- transport control message framing

The Gateway remains the owner of those details.

## 9. Testing Strategy

Testing should be layered around the shared runtime contract.

### 9.1 Shared Contract Tests

A common contract suite should validate transport-neutral behavior such as:

- session context propagation
- turn submission semantics
- control-message delivery
- canonical event ordering
- terminal success and failure handling

The same suite should run against both `stdio` and `nif` adapters where feasible.

### 9.2 Stdio Adapter Tests

Transport-specific `stdio` tests should continue covering:

- launch contract encoding
- stdout session header validation
- JSON event parsing and invalid-sequence rejection
- stderr and exit-code diagnostics
- real external-agent compatibility smoke checks

### 9.3 NIF Adapter Tests

Transport-specific `nif` tests should cover:

- native initialization input mapping
- resource lifecycle and cleanup
- scheduler-safe execution model
- concurrent control-message delivery
- crash and panic containment
- native-to-Elixir event forwarding correctness

### 9.4 End-To-End Gateway Tests

Gateway end-to-end tests should verify that transport choice does not change user-visible behavior for:

- session creation and continuation
- browser replay and live event flow
- MCP usage and tool output visibility
- final assistant output and error surfacing

## 10. Relationship To Existing Specs

### 10.1 `prehen-agent-runtime-contract-v1`

This document should remain valid as the current `stdio` runtime binding baseline.

Follow-up work should refactor its long-term role so that:

- transport-neutral session metadata and turn semantics become the shared runtime contract
- CLI flags and env become the `stdio` binding for that contract

### 10.2 `agent-runtime-launch-contract-and-diagnostics`

That document should be understood as `stdio`-oriented launch and diagnostics guidance, not the complete future runtime architecture.

### 10.3 `pi-json-wire-protocol-compatibility`

That document remains valid for external `pi` compatibility and should continue to guard the `stdio` integration path.

It should not be treated as the required byte-level contract for `nif`.

### 10.4 `agent-vfs-mcp-design`

The VFS and MCP boundary remains Gateway-owned and transport-neutral.

Changing the agent transport does not change:

- VFS mount semantics
- MCP authorization
- agent-visible filesystem paths

## 11. Migration Direction

The recommended migration order is:

1. introduce the transport-neutral runtime abstraction in Elixir
2. adapt the current `stdio` implementation to that abstraction without changing user-visible behavior
3. add a `nif` transport implementing the same abstraction
4. switch the default built-in agent profile to `nif`
5. keep `stdio` support as an explicit compatibility and external-runtime path

This lets Prehen evolve toward a native embedded default without throwing away the working external-agent contract.
