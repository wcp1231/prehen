# Idle Session Lifecycle And Cleanup Policy Design

Date: 2026-04-10
Status: Proposed
Builds on:
- `docs/superpowers/specs/2026-04-08-rust-agent-host-nif-integration-design.md`
- `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
- `docs/superpowers/specs/2026-04-10-rust-agent-delivery-authority-unification-design.md`
- `docs/superpowers/plans/2026-04-09-rust-agent-session-driver-and-runtime-fsm.md`

## 1. Summary

Prehen should define one explicit policy for idle session ownership, timeout, closure, and cleanup.

The current system already tracks idle metadata in Rust and Elixir, and the Elixir NIF transport has timeout hooks, but the final ownership model is still implicit. That is acceptable for MVP usability, but it is not yet a stable lifecycle design for multiple concurrent sessions.

This document defines where idle policy belongs and how session cleanup should interact with:

- embedded Rust session state
- host/NIF session registration
- the NIF-level host topology
- Elixir transport processes
- gateway session rows and browser-facing status

## 2. Goals

### 2.1 Goals

- define which layer owns idle cleanup policy
- define when an idle session should remain reusable vs be closed
- define how timeout-based closure propagates through Rust, Elixir, and gateway state
- keep user-visible session status understandable and consistent
- support multiple concurrent built-in sessions safely

### 2.2 Non-Goals

- redesigning delivery semantics
- changing the NIF session API shape in this document
- adding frontend UX for configurable idle policy in this slice
- introducing persistent lease-management or distributed cleanup coordination

## 3. Ownership Decision

Idle cleanup policy should live in Elixir gateway/runtime layers, not in the Rust embedded agent core.

Reasoning:

- idle cleanup is a product/session-management concern, not a pure agent-execution concern
- gateway state already owns session attachment, stop semantics, and UI-facing status
- Rust should expose accurate lifecycle and idle metadata, but should not decide product policy such as "close after N seconds"

Therefore:

- Rust owns lifecycle facts
- Elixir owns cleanup policy

## 4. Layer Responsibilities

### 4.1 Rust `embed`

Should own:

- accurate lifecycle state
- accurate `last_activity_at`
- accurate `idle_since`
- settled `close()`

Should not own:

- timeout duration policy
- automatic idle closure decisions
- gateway-visible retention policy

### 4.2 Rust `host`

Should own:

- session registration while a host session exists
- removal only after settled embedded close
- process-local session registry for all built-in NIF sessions

Should not own:

- idle timeout decisions
- product policy for when idle sessions should be closed

### 4.3 Rust `nif_host`

The current NIF entrypoint uses one process-global `PrehenAgentHost`.

That is acceptable for the current architecture, with one important clarification:

- the global NIF host is a process-level registry/runtime container
- it is not a "single session" design
- multiple concurrent built-in sessions are supported through the host's internal session map

Therefore this design does **not** require introducing multiple host instances just to support concurrent sessions.

What matters for idle cleanup is:

- each session inside the global host must have independent lifecycle tracking
- timeout-driven closure must remove only the targeted host session entry
- one session timing out must not affect other live sessions in the same host

This keeps the topology simple while still satisfying multi-session support.

The topology is intentionally left as a non-goal for this slice:

- keep the global NIF host for now
- treat host-topology redesign as a future concern only if we later need per-host isolation, host-level config variance, or stronger test/runtime reset guarantees

### 4.4 Elixir Transport

Should own:

- optional idle timeout timers
- deciding when to request `close_session`
- suppressing duplicate timeout actions
- translating timeout closure into runtime/gateway-visible events

### 4.5 Gateway

Should own:

- final session status projection
- session registry updates
- browser-visible status after timeout-based closure
- any later policy knobs or per-profile defaults

## 5. Policy Model

The recommended initial policy is:

- default idle timeout: disabled
- optional implementation/profile-level idle timeout enables automatic cleanup
- timeout is only scheduled while the runtime is idle
- any new accepted submission cancels the idle timer
- timeout triggers orderly `close_session`, not forced deletion

This keeps the default product behavior conservative while allowing controlled cleanup where needed.

## 6. Session State Semantics

The system should distinguish:

- `running`
  - active turn in progress
- `attached`
  - session exists and is reusable but idle
- `closing`
  - orderly shutdown in progress
- `stopped`
  - runtime closed and no longer reusable

Timeout-based cleanup should transition:

- `attached` -> `closing` -> `stopped`

It should not silently delete the session from all projections before clients can observe terminal state.

## 7. Timeout Closure Flow

Recommended flow:

1. runtime becomes idle
2. transport records `idle_since`
3. if configured timeout > 0, transport schedules idle timer
4. timer fires and re-checks that runtime is still idle
5. transport requests settled `close_session`
6. runtime emits closure/terminal events
7. gateway projects session as `stopped`
8. registry and auth cleanup follow existing orderly shutdown rules

## 8. Reuse And Reconnect Semantics

Before timeout closure:

- an idle session is fully reusable
- browser reconnect should see it as the same reusable session

After timeout closure:

- the session is no longer reusable
- reconnect sees terminal/stopped state
- a new user message must create a new logical session unless explicit resume semantics are added later

This avoids ambiguous half-closed sessions.

## 9. Implementation Boundaries

The implementation plan for this policy should:

- keep timeout values in Elixir implementation opts or session config
- use Rust only as a source of lifecycle facts
- reuse settled `close_session` behavior rather than adding a second forced cleanup path
- ensure timeout cleanup cannot race with fresh turn submission into double-close or stale-close behavior
- preserve the single global NIF host while ensuring per-session cleanup remains isolated inside that shared host registry

## 10. Testing Strategy

Required verification should cover:

- idle timer schedules only in idle state
- timer is cancelled on new accepted work
- timeout closure transitions runtime to stopped cleanly
- host session is removed only after settled close
- gateway/session registry reflect terminal state after timeout cleanup
- multiple idle sessions can time out independently without cross-session interference
- one timed-out session does not disturb other sessions registered in the same global NIF host

## 11. Risks And Trade-Offs

### 11.1 Risks

- timer races can produce stale close attempts unless state is re-checked before closing
- closing idle sessions too aggressively may surprise users if policy is enabled without clear product intent
- if registry cleanup and runtime closure are not sequenced carefully, UI may briefly see inconsistent status
- because the NIF host is process-global, bugs in session removal logic could accidentally leak or over-remove entries if isolation boundaries are not tested carefully

### 11.2 Trade-Offs

Keeping timeout policy in Elixir means Rust cannot fully self-manage session lifetimes, but that is the right trade-off because cleanup is a product-level lifecycle decision.

## 12. Acceptance Criteria

This design is satisfied when:

- idle timeout policy is clearly owned by Elixir
- Rust remains a lifecycle fact source, not a policy engine
- timeout-based closure follows settled close semantics
- gateway status remains consistent before, during, and after idle cleanup
