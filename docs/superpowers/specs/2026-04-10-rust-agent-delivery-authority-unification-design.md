# Rust Agent Delivery Authority Unification Design

Date: 2026-04-10
Status: Implemented (2026-04-10)
Builds on:
- `docs/superpowers/specs/2026-04-08-rust-agent-host-nif-integration-design.md`
- `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
- `docs/superpowers/specs/2026-04-09-agent-implementation-simplification-design.md`
- `docs/superpowers/plans/2026-04-09-rust-agent-session-driver-and-runtime-fsm.md`
- `native/agent/docs/rpc.md`

## 1. Summary

Prehen should converge the Rust agent onto one authoritative delivery engine for `immediate`, `steer`, `follow_up`, `abort`, and `close` semantics.

The current system is usable, but those semantics are still split across three layers:

- `native/agent/src/agent.rs`
- `native/agent/src/embed.rs`
- `native/agent/src/rpc.rs`

This creates a structural risk: one entrypoint can drift from another even when they are intended to represent the same user-visible runtime model.

The target design is:

- `embed` becomes the single session-driver authority for delivery and lifecycle semantics
- `host` remains a thin foreign-runtime facade over `embed`
- `rpc` becomes a transport adapter that delegates to `embed` rather than maintaining a second queueing/lifecycle model
- `agent.rs` remains the low-level turn execution engine, not the owner of cross-run delivery policy

## 2. Goals

### 2.1 Goals

- establish one authoritative Rust layer for delivery and session lifecycle semantics
- make `immediate`, `steer`, and `follow_up` mean the same thing across host/NIF and RPC/stdin entrypoints
- keep `abort` separate from in-band control messages
- preserve the current usable NIF and host surface while reducing semantic duplication behind it
- make future runtime debugging and testing cheaper by centralizing delivery behavior

### 2.2 Non-Goals

- redesigning the Elixir runtime contract
- changing the canonical Prehen event model
- removing the RPC/headless mode entirely
- redesigning idle cleanup policy in this document
- introducing new user-facing control message kinds

## 3. Problem Statement

Today, the system has partially overlapping responsibilities:

- `agent.rs` owns steering/follow-up queue mechanics around turn execution
- `embed.rs` owns session-level `after_turn` / `after_run` queues and lifecycle transitions
- `rpc.rs` still maintains its own queueing and streaming-state behavior for headless JSON mode

This means the same product-level concepts can be implemented in multiple places:

- whether `follow_up` starts a new run or joins the current run boundary
- when queued messages are drained
- what `abort` clears vs preserves
- what state transitions are visible after stop or failure

That duplication is the remaining architecture risk after the session-driver work already landed.

## 4. Design Principles

- one semantic authority per concept
- transport adapters may translate, but they do not redefine lifecycle policy
- low-level turn execution and session-level delivery policy must remain separate
- queue ownership belongs at the session-driver layer, not in multiple adapters
- testable semantics matter more than preserving implementation symmetry between old and new paths

## 5. Authority Model

### 5.1 `embed` Is The Authoritative Session Driver

`native/agent/src/embed.rs` should own:

- accepted delivery modes
- session lifecycle states
- `after_turn` and `after_run` queue ownership
- `abort` behavior
- `close` behavior
- session state reporting

This layer already has the right shape for that responsibility and is the common substrate behind host/NIF integration.

### 5.2 `host` Is A Thin Integration Facade

`native/agent/src/host.rs` should continue to do only:

- JSON request parsing
- opaque host session management
- notifier registration
- batch event draining
- mapping foreign-runtime operations onto `embed`

It should not grow its own delivery rules beyond argument validation and stable API translation.

### 5.3 `rpc` Is A Transport Adapter, Not A Second Runtime

`native/agent/src/rpc.rs` should stop being a parallel semantic owner.

Its responsibility should narrow to:

- stdio/headless command decoding
- response acknowledgement
- projection of session state and events for RPC consumers
- delegation into `embed` for actual delivery operations

The RPC layer may still expose commands such as `prompt`, `steer`, `follow_up`, `abort`, `get_state`, and `get_messages`, but those commands should map to the same embedded session-driver behavior used by host/NIF callers.

### 5.4 `agent.rs` Is A Turn Engine

`native/agent/src/agent.rs` should remain the low-level turn engine that:

- executes assistant/tool loops
- yields events
- honors already-queued interrupt/follow-up fetchers inside a run

But it should not be treated as the owner of cross-run delivery policy.

Cross-run semantics such as "what happens after the current run ends" belong to `embed`, not to the raw turn engine.

## 6. Target Behavioral Contract

The unified contract should be:

- `immediate`
  - accepted only when the session is idle
  - starts a new run immediately
- `steer`
  - if a run is active, queue for the next in-run turn boundary
  - if idle, start a new run immediately through the embedded session driver
- `follow_up`
  - if a run is active, queue for the next post-run boundary
  - if idle, start a new run immediately through the same embedded path
- `abort`
  - interrupts only the current run
  - clears the in-run `after_turn` queue
  - preserves queued `after_run` work unless the caller explicitly closes
- `close`
  - rejects new submissions
  - aborts any active run
  - waits for settled closure before returning success

This contract should be true regardless of whether the caller entered through:

- host/NIF
- RPC/headless stdio

## 7. Recommended Refactor Shape

### 7.1 Introduce A Narrow Embedded Driver Interface

`embed` should expose one small internal surface that every transport path uses:

- `send_message(request, delivery_mode)`
- `abort()`
- `close()`
- `state()`
- `messages()`

That surface already mostly exists; the main design requirement is that transport layers must not bypass it with their own queue models.

### 7.2 Remove Parallel Queue Ownership From `rpc`

The current `rpc.rs` steering/follow-up state should be treated as migration debt.

The target is:

- no separate RPC-owned steering queue
- no separate RPC-owned follow-up queue
- no separate RPC-owned streaming/lifecycle truth beyond transient request acknowledgement needs

RPC can still maintain bookkeeping needed for protocol responses, but it should not decide delivery semantics.

### 7.3 Preserve Stable External Semantics During Migration

The refactor should preserve command names and user-visible meanings:

- `prompt`
- `steer`
- `follow_up`
- `abort`

This is not a protocol redesign. It is an internal authority cleanup.

## 8. Testing Strategy

The test strategy should shift from layer-local behavior to authority conformance.

### 8.1 Required Rust Coverage

- embed session tests that assert canonical lifecycle and queue semantics
- host tests that prove host inherits embedded behavior
- rpc tests that prove RPC inherits embedded behavior instead of implementing a divergent copy

### 8.2 Required Cross-Entry Assertions

The same scenarios should pass for both host and RPC:

- `follow_up` while running becomes the next run after the current run completes
- `steer` while running affects the next turn boundary, not a new run
- `abort` returns the session to reusable idle state
- `close` blocks until the session is fully settled

## 9. Migration Plan Expectations

The implementation plan should explicitly:

1. pin the target semantics with failing tests
2. move RPC queue ownership behind embedded session operations
3. remove duplicated queue/lifecycle code from `rpc.rs`
4. re-run host, rpc, and NIF transport tests

The implementation should not bundle idle cleanup policy or unrelated transport changes.

## 10. Risks And Trade-Offs

### 10.1 Risks

- moving RPC off its local queue model may expose latent assumptions in headless tests
- some low-level helper APIs may become awkward during the transition if they currently assume local queue ownership
- keeping `agent.rs` unchanged while shifting ownership upward requires care not to duplicate queue fetches

### 10.2 Trade-Offs

This design intentionally prefers one authoritative semantic layer over adapter-local convenience.

That may make some adapter code slightly thinner and less "self-contained", but it materially reduces long-term drift risk.

## 11. Acceptance Criteria

This design is satisfied when:

- host/NIF and RPC paths share one authoritative embedded delivery model
- `rpc.rs` no longer owns a parallel steer/follow-up queue policy
- tests prove consistent behavior across host and RPC entrypoints
- no user-visible runtime contract is widened in this slice

## 12. Implementation Notes

Implemented on 2026-04-10 with the following resulting shape:

- `native/agent/src/embed.rs` is the only delivery-authority surface for `Immediate`, `Steer`, `FollowUp`, `abort`, `close`, state projection, and post-run scheduling.
- `native/agent/src/rpc.rs` now acts as an embedded-only transport adapter and no longer owns a parallel queue or lifecycle model.
- `native/agent/src/host.rs` remains a thin facade over embedded sessions and inherits the same semantics through `PrehenAgentSessionHandle`.
- Rust verification now includes embedded, RPC, host, and full-suite coverage aligned with the embedded-authority model, with local `prehen_agent_json_v1` fixtures checked into the Rust test tree.
- Elixir-side `builtin_agent` support checks now validate implementation availability directly and report `:implementation_unavailable` when the NIF surface is missing, rather than treating built-in availability as a transport lookup failure.
- Test boot now uses explicit application boot overrides plus a temporary `PREHEN_HOME`, so automated test runs do not inherit user-local agent profiles from `~/.prehen/config.yaml`.
