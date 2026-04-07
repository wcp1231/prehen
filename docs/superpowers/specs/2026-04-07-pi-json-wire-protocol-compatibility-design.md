# Prehen Pi JSON Wire Protocol Compatibility Design

Date: 2026-04-07
Status: Proposed

## 1. Summary

Prehen will treat the current `pi` stdio JSON event stream as the first formal wire protocol between the Elixir gateway and external agents.

The immediate goal is not to invent a new protocol. The immediate goal is to freeze a stable first-version compatibility target so that:

- the current gateway can be validated against the real `pi` agent
- protocol parsing and validation logic can be tested deterministically
- a future Rust agent can replace `pi` without forcing a gateway protocol rewrite

This design names that first contract `pi-json-v1`.

`pi-json-v1` is defined by:

- the current `pi` JSON event format and behavior
- explicit Prehen-side validation rules
- a fixture-based protocol test suite
- real `pi` smoke tests used as an oracle against drift

The first Rust agent target is line-level compatibility with `pi-json-v1`.

## 2. Why This Exists

Prehen currently launches short-lived agent processes per user turn and consumes JSON events from stdio. That model is already close to the desired long-term shape, but the protocol contract is still implicit in code and tests.

Without a formalized contract, the gateway and agent can drift in several ways:

- event names or required fields can change silently
- the gateway can start accepting invalid sequences or rejecting valid ones
- fake fixtures can diverge from real `pi` behavior
- a future Rust agent can appear "close enough" while still breaking real gateway assumptions

The purpose of this design is to make the protocol explicit, testable, and replaceable.

## 3. Goals

### 3.1 Goals

- formalize the first wire protocol as `pi-json-v1`
- use the real `pi` agent as the compatibility oracle for v1
- keep the gateway protocol surface stable while the agent implementation changes
- validate gateway parsing, sequencing, and failure handling deterministically
- let a future Rust agent target one stable protocol instead of agent-specific gateway code
- preserve current `pi` semantics for `steer` and `followUp`

### 3.2 Non-Goals

- designing a generic multi-agent industry protocol
- changing `pi` semantics in v1
- moving `steer` or `followUp` scheduling logic into the gateway
- requiring multi-version negotiation in the first release
- replacing existing gateway canonical events with raw `pi` events

## 4. Confirmed Design Decisions

### 4.1 Protocol Baseline

The first formal wire protocol is `pi-json-v1`.

`pi-json-v1` is based on the current `pi` JSON protocol documentation and observed runtime behavior. Prehen must validate compatibility against the real `pi` executable, not only against local fakes.

### 4.2 Process Model

The system has two different lifetimes:

- `gateway session`: long-lived, owned by Prehen
- `agent process`: short-lived, spawned per turn and expected to exit after finishing

Protocol validation must therefore focus on the lifecycle of a single turn process, not on a long-lived agent session.

### 4.3 Responsibility Boundary

Prehen owns:

- session lifecycle
- session history
- turn launching and shutdown
- workspace, provider, model, and prompt injection
- wire-event parsing and validation
- canonical event projection
- trace and observability

The agent owns:

- the stdio JSON event stream shape
- tool execution behavior
- turn execution behavior
- `steer` semantics
- `followUp` semantics

### 4.4 `steer` And `followUp`

For `pi-json-v1`, Prehen must not reinterpret these semantics.

Prehen may forward message kind and payload to the agent, but the agent remains the semantic owner of delivery timing.

Inherited v1 semantics:

- `steer`: queue the message while the agent is running; deliver it after the current assistant turn finishes executing its tool calls and before the next LLM call
- `followUp`: wait until the agent finishes; deliver the message only when the agent stops

If the future Rust agent claims `pi-json-v1` compatibility, it must preserve these semantics.

## 5. Protocol Model

### 5.1 Two Event Layers

Prehen must distinguish between:

- `wire events`: raw JSON lines emitted by the agent over stdio
- `canonical events`: normalized Prehen events used internally and on outward-facing surfaces

This separation is required so that:

- Prehen can keep a stable public event model
- the gateway can evolve its internal event projection without redefining the wire protocol
- the agent implementation can be swapped as long as wire compatibility remains intact

### 5.2 Supported v1 Wire Events

The initial supported wire-event set is the current `pi` event family observed in the gateway and fixtures, including:

- `session`
- `agent_start`
- `turn_start`
- `message_start`
- `message_update`
- `message_end`
- `turn_end`
- `agent_end`
- `tool_execution_*`

The gateway must explicitly classify each wire event into one of these buckets:

- `consumed`: affects gateway output or state
- `known_ignored`: recognized but does not currently affect output
- `invalid`: unsupported for `pi-json-v1`

The gateway must not silently accept arbitrary unknown event types. Only explicitly allowed ignored events may pass without error.

### 5.3 Canonical Event Projection

The gateway will continue projecting normalized events such as:

- `session.output.delta`
- `session.output.completed`
- `session.error`

These are gateway-side canonical events, not wire-protocol events.

The gateway remains free to normalize raw `pi` event sequences into this canonical form as long as the wire-protocol contract remains intact.

## 6. Turn-Process State Model

Because agents are short-lived, the primary protocol state machine is per turn process.

Suggested states:

1. `booting`
2. `session_announced`
3. `running`
4. `completed`
5. `failed`
6. `exited`

Expected flow:

1. process starts in `booting`
2. first valid non-empty JSON line must be `session`
3. after `session`, the process may emit running events
4. `agent_end` is the success terminator for the turn
5. malformed JSON, invalid event order, or invalid event types cause protocol failure
6. process exit after success leads to `exited`
7. process exit before successful termination is a failure unless explicitly reclassified by a future protocol version

### 6.1 Hard Validation Rules

For `pi-json-v1`, the gateway must enforce at least these rules:

- the first non-empty parsed event must be `session`
- malformed JSON after process start is a protocol failure
- unknown non-whitelisted event types are a protocol failure
- `agent_end` is the only success completion event in v1
- business events after `agent_end` are invalid
- a turn has exactly one terminal outcome: success or failure

## 7. Compatibility Strategy

### 7.1 First-Version Strategy

The first release does not need full protocol negotiation.

Instead, compatibility is defined by passing the `pi-json-v1` contract suite:

- the gateway must correctly consume valid `pi-json-v1` event streams
- the gateway must reject invalid streams consistently
- the real `pi` runtime must still satisfy the assumed contract
- the future Rust agent must emit streams compatible with the same contract

### 7.2 Breaking vs Non-Breaking Changes

Breaking for `pi-json-v1`:

- renaming an existing supported wire event type
- changing required field names or meanings
- changing the success terminator away from `agent_end`
- changing `steer` semantics
- changing `followUp` semantics
- changing event ordering rules in a way that rejects previously valid `pi` streams

Non-breaking for `pi-json-v1`:

- adding optional fields
- adding trace-only or debug-only fields
- adding newly documented ignored events
- improving diagnostics without changing success/failure classification

Any future semantic break should define a new protocol version rather than silently mutating `pi-json-v1`.

## 8. Testing Strategy

The protocol must be guarded by layered tests.

### 8.1 Parser And Validator Unit Tests

Unit tests cover gateway-side consumption and validation logic for:

- valid session header handling
- valid assistant text delta extraction
- final message extraction
- `agent_end` completion
- ignored known events
- malformed JSON
- invalid first event
- invalid unknown event type
- exit without successful completion

These tests verify the gateway's protocol logic in isolation.

### 8.2 Golden Fixture Contract Tests

Prehen should maintain fixture-driven protocol tests using event-stream fixtures that closely mirror stdio lines.

Recommended fixture format: `jsonl`

Recommended fixture categories:

- happy path
- lifecycle noise that should still be accepted
- tool execution path
- steer-related path
- follow-up-related path
- malformed JSON
- invalid event type
- nonzero exit before success
- post-terminal event noise

The fixture contract suite is the main regression barrier for protocol changes.

### 8.3 Real `pi` Oracle Smoke Tests

Real `pi` smoke tests remain necessary because local fakes can drift from runtime reality.

These tests should verify that:

- the installed `pi` still emits a compatible event stream
- current launch assumptions remain true
- gateway parsing still matches real `pi` output

These tests do not need to cover every edge case, but they must exist as a drift detector.

### 8.4 Future Rust Compatibility Suite

When the Rust agent work starts, it must run the same `pi-json-v1` compatibility suite.

Passing criteria:

- it emits accepted `pi-json-v1` wire events
- it preserves required event ordering
- it preserves `steer` semantics
- it preserves `followUp` semantics

The Rust agent should be treated as a new implementation of the existing protocol, not as a new protocol in phase 1.

## 9. Documentation Layout

This design recommends adding protocol-facing docs outside the superpowers spec tree after implementation starts:

- `docs/protocols/pi-json-v1.md`
- `docs/protocols/pi-json-v1-compatibility.md`
- `docs/protocols/testing-strategy.md`

Suggested responsibilities:

- `pi-json-v1.md`: transport, event types, required fields, validation rules
- `pi-json-v1-compatibility.md`: compatibility guarantees, breaking-change rules, Rust-agent expectations
- `testing-strategy.md`: fixture tests, smoke tests, CI policy

## 10. CI Policy

Recommended CI split:

- required: gateway parser and validator tests
- required: fixture contract tests
- opt-in, nightly, or release-gated: real `pi` smoke tests

When Rust-agent implementation begins, its repository should also run the `pi-json-v1` compatibility suite as a required check.

## 11. Implementation Shape

The implementation that follows this spec should aim for this sequence:

1. codify `pi-json-v1` validation rules in gateway code
2. separate raw wire-event handling from canonical event projection where needed
3. add fixture-based contract tests
4. tighten real `pi` smoke coverage
5. document the protocol outside the spec tree
6. later, build the Rust agent against the same compatibility suite

## 12. Final Recommendation

Prehen should freeze the first gateway-to-agent wire contract as `pi-json-v1`, validate it against the real `pi` runtime, and treat that contract as the compatibility target for the future Rust agent.

This is the lowest-risk path because it stabilizes the protocol surface before replacing the implementation behind it.
