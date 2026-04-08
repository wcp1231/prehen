# Rust Agent Host NIF Integration Design

Date: 2026-04-08
Status: Proposed
Builds on:
- `docs/superpowers/specs/2026-04-08-agent-runtime-transport-architecture-design.md`
- `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
- `native/agent/docs/rpc.md`

## 1. Summary

Prehen should integrate the Rust-native agent through `prehen_agent::host` as the only NIF-facing boundary.

This design keeps the existing transport-neutral runtime model in Elixir while changing only the transport adapter:

- `stdio` remains the compatibility and external-process path
- `nif` becomes the built-in native path
- the Rust `host` facade is the only boundary that Elixir binds to
- `embed` stays internal to Rust and is not exposed to Elixir

The event semantics returned by `host.drain_events` should remain aligned with the `pi-json-v1` event model already used by the current agent runtime.

## 2. Goals

- integrate the Rust agent through `prehen_agent::host`
- keep Elixir Gateway and session layers transport-neutral
- reuse existing agent event semantics across `stdio` and `nif`
- separate in-band control messages from out-of-band execution interruption
- keep the NIF boundary minimal and stable

## 3. Non-Goals

- exposing `prehen_agent::embed` directly to Elixir
- redefining the runtime event model
- preserving old `stdio` wrapper internals as the design source of truth
- forcing the NIF adapter to emulate JSONL stdin/stdout mechanics internally

## 4. Design Decisions

### 4.1 `host` Is The Only NIF Boundary

Elixir should bind only to `prehen_agent::host`.

Reasons:

- the Rust README already defines `host` as the stable FFI / NIF boundary
- `embed` is a Rust-native API and should remain free to evolve without Elixir coupling
- `host` already provides opaque session ids, JSON payloads, notifier registration, event draining, and lifecycle methods that match foreign-runtime integration needs

### 4.2 Event Semantics Stay Reused

`host.drain_events` should return JSON events that are semantically aligned with the `pi-json-v1` model.

This means the native transport reuses the same runtime event meanings, including:

- `session`
- `message_update`
- `agent_end`
- related lifecycle and tool events where present

The transport changes from stdio JSONL to NIF calls plus event draining, but the event meaning does not change.

### 4.3 `abort` Is Not A `ControlMessage`

The runtime contract should distinguish:

- turn submission
- in-band control messages
- out-of-band execution interruption

`ControlMessage` should remain limited to:

- `:steer`
- `:follow_up`

`abort` should be modeled as a separate runtime operation, for example `abort_turn/1`.

This keeps the abstraction aligned with Rust:

- `host.send_message(... delivery_mode: "steer" | "follow_up")` is message-like control
- `host.abort(session)` is execution control

## 5. Runtime Contract Shape

The target Elixir runtime behavior should expose:

- `open_session/2`
- `submit_turn/2`
- `send_control/2`
- `abort_turn/1`
- `recv_event/2`
- `stop/1`

Expected semantics:

- `submit_turn/2`
  Submit a normal user turn and start generation.
- `send_control/2`
  Submit only `:steer` or `:follow_up` control messages.
- `abort_turn/1`
  Interrupt the currently running turn.
- `recv_event/2`
  Return one canonical event at a time from the transport-local queue.
- `stop/1`
  Close the native session and terminate transport state cleanly.

## 6. NIF Boundary

The NIF should be a thin wrapper over `prehen_agent::host`.

Recommended native function surface:

- `open_session(session_context_json) -> {:ok, host_session}`
- `register_notifier(host_session, owner_pid, session_token) -> :ok`
- `send_message(host_session, request_json) -> :ok`
- `abort(host_session) -> :ok`
- `drain_events(host_session) -> {:ok, events_json}`
- `get_state(host_session) -> {:ok, state_json}`
- `get_messages(host_session) -> {:ok, messages_json}`
- `close_session(host_session) -> :ok`

Notes:

- `host_session` should be opaque to Elixir
- notifier delivery should include enough session identity to reject stale notifications
- `drain_events` is the data plane; notifier is only a wake-up mechanism

## 7. Elixir Transport Design

`Prehen.Agents.Transports.Nif` should remain the transport adapter and state owner.

It should own:

- session lifecycle
- notifier registration
- event draining
- local event queueing
- waiter registration for `recv_event/2`
- polling fallback
- runtime-level error mapping

Recommended state fields:

- `host_session`
- `gateway_session_id`
- `agent_session_id`
- `session_token`
- `status`
- `current_run`
- `pending_events`
- `recv_from`
- `recv_request_ref`
- `recv_timer_ref`
- `poll_timer_ref`
- `poll_interval_ms`

## 8. Event Flow

### 8.1 Open Session

`open_session/2` should:

1. convert Elixir `SessionContext` into the JSON config expected by `host.open_session`
2. open the host session
3. register a notifier for the current transport process
4. initialize local queue and runtime state

### 8.2 Submit Turn

`submit_turn/2` should map the turn into:

```json
{
  "message": "...",
  "images": [],
  "delivery_mode": "immediate"
}
```

and call `host.send_message`.

### 8.3 Send Control

`send_control/2` should route by `ControlMessage.kind`:

- `:steer` -> `host.send_message(..., delivery_mode: "steer")`
- `:follow_up` -> `host.send_message(..., delivery_mode: "follow_up")`

Unknown control kinds should return `{:error, :unsupported_control}`.

### 8.4 Abort Turn

`abort_turn/1` should call `host.abort(host_session)`.

This operation should not be encoded as a `ControlMessage`.

### 8.5 Receive Events

`recv_event/2` should not call into Rust for one event at a time.

Instead it should:

1. read from a local Elixir queue if events are already buffered
2. if empty, register one waiter
3. immediately attempt a `drain_events`
4. if still empty, wait for either:
   - a notifier-triggered drain
   - a polling-triggered drain
   - timeout

When `drain_events` returns a batch, the transport should:

1. decode the JSON event list
2. project raw agent events into the canonical Prehen event model
3. enqueue those projected events
4. satisfy the registered waiter if one exists

## 9. Notifier And Polling Model

The transport should treat notifier and polling differently:

- notifier is the fast path
- polling is the reliability fallback

Recommended behavior:

- register a Rust notifier after opening the session
- when a notifier arrives, immediately call `drain_events`
- if a run is active or a waiter is registered, maintain a low-frequency poll timer
- polling exists only to recover from missed notifications and should not be the primary data path

This matches the current `host` design:

- `register_notifier` only signals that new events may exist
- `drain_events` is the actual event retrieval call

## 10. Event Projection

The current `stdio` path mixes two responsibilities:

- parsing JSONL stdout
- projecting raw agent events into canonical Prehen events

The native transport only needs the second responsibility.

Therefore the event handling code should be split conceptually into:

- a stdio line parser
- a shared event projector

The NIF transport should consume already-decoded event batches and reuse the shared projector, rather than pretending that the native path is a stdout line stream.

## 11. Error Model

Recommended transport-neutral errors:

- `{:error, :transport_unavailable}`
  NIF not loaded or host unavailable.
- `{:error, :session_not_open}`
  Control, turn, or abort attempted before open.
- `{:error, :session_busy}`
  Turn submission rejected while a conflicting run is active.
- `{:error, :unsupported_control}`
  Unknown `ControlMessage.kind`.
- `{:error, :recv_waiter_already_registered}`
  A second concurrent `recv_event/2` wait attempt.
- `{:error, :timeout}`
  No event available before timeout.

Host-side validation and integration failures should be mapped into stable runtime-facing reasons rather than leaking arbitrary native detail.

## 12. Testing Strategy

Testing should be layered:

### 12.1 Shared Runtime Contract Tests

Verify that `stdio` and `nif` satisfy the same top-level runtime expectations for:

- session opening
- turn submission
- `steer` / `follow_up`
- abort semantics
- event completion behavior

### 12.2 NIF Transport Tests

Use a fake native binding or controlled host stub to verify:

- notifier registration
- event queue draining
- waiter wake-up
- polling fallback
- stale notifier rejection
- error mapping

### 12.3 Rust Host Tests

Verify:

- `register_notifier + drain_events` behavior
- `send_message` with `immediate`, `steer`, and `follow_up`
- `abort`
- event JSON compatibility with the reused agent semantics

## 13. Recommended Integration Plan

1. extend the runtime behavior to add `abort_turn/1`
2. keep `ControlMessage` limited to `:steer | :follow_up`
3. implement a real `Prehen.Agents.Transports.Nif.Native` wrapper over `prehen_agent::host`
4. implement `Prehen.Agents.Transports.Nif` as a queue-owning GenServer with notifier plus polling fallback
5. extract a shared event projector from the current stdio event handling path
6. validate parity with shared transport tests

## 14. Decision

Prehen should integrate the Rust-native agent through `prehen_agent::host`, keep `pi-json-v1`-aligned event semantics, model `steer` and `follow_up` as `ControlMessage`s, and model `abort` as a separate runtime operation rather than a control message.
