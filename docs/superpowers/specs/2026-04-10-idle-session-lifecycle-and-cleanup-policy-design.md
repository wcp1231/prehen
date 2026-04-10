# Idle Session Lifecycle And Cleanup Policy Design

Date: 2026-04-10
Status: Partially Implemented
Builds on:
- `docs/superpowers/specs/2026-04-08-rust-agent-host-nif-integration-design.md`
- `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
- `docs/superpowers/specs/2026-04-10-rust-agent-delivery-authority-unification-design.md`
- `docs/superpowers/plans/2026-04-09-rust-agent-session-driver-and-runtime-fsm.md`

## 1. Summary

Prehen should define one explicit policy for idle session ownership, timeout, closure, cleanup, and persisted session retention.

The current system already tracks idle metadata in Rust and Elixir, and the Elixir NIF transport has timeout hooks, but the final ownership model is still implicit. That is acceptable for MVP usability, but it is not yet a stable lifecycle design for multiple concurrent sessions.

This document defines a two-layer lifecycle model and specifies where each policy belongs:

- embedded Rust session state
- host/NIF session registration
- the NIF-level host topology
- Elixir transport processes
- gateway session rows and browser-facing status
- persisted local session files and indexes

Implementation status on 2026-04-10:

- runtime idle cleanup slice is implemented in Elixir `Prehen.Agents.Transports.Nif`
- default built-in runtime idle timeout is `300_000ms`
- timeout-driven runtime shutdown projects `closing -> stopped`
- persisted session retention is implemented in Rust storage/index layers with a default `7 day` lazy-expiry policy
- expired persisted sessions are pruned from session index listings, `continue_recent` resume candidates, and explicit existing-session opens
- gateway/API does not yet project an explicit `expired` session state; expired persisted sessions are currently removed at the storage boundary

## 2. Goals

### 2.1 Goals

- define which layer owns idle cleanup policy
- define when an idle runtime session should remain reusable vs be closed
- define how long persisted session files remain resumable after runtime shutdown
- define how timeout-based closure propagates through Rust, Elixir, and gateway state
- keep user-visible session status understandable and consistent
- support multiple concurrent built-in sessions safely

### 2.2 Non-Goals

- redesigning delivery semantics
- changing the NIF session API shape in this document
- adding frontend UX for configurable idle policy in this slice
- introducing persistent lease-management or distributed cleanup coordination

## 3. Lifecycle Model

Prehen should distinguish two independent lifecycles:

- `runtime lifecycle`
  - owns live runtime resources such as the Elixir wrapper process, host session registration, notifier wiring, and in-memory runtime state
  - transitions independently of persisted storage
- `persisted session lifecycle`
  - owns on-disk session files, indexes, and resumability
  - survives runtime shutdown until a retention policy expires

The key consequence is:

- `stopped` does not mean the session is deleted
- `stopped` means runtime resources are gone, but the persisted session may still be resumable

This yields the recommended user-visible model:

- `attached`
  - runtime exists and can accept work immediately
- `closing`
  - orderly runtime shutdown is in progress
- `stopped`
  - runtime is closed, but the persisted session is still retained and may be resumed
- `expired`
  - persisted session retention has elapsed and the local session files are no longer resumable

## 4. Ownership Decision

Idle cleanup policy should live in Elixir gateway/runtime layers, not in the Rust embedded agent core.

Reasoning:

- idle cleanup is a product/session-management concern, not a pure agent-execution concern
- gateway state already owns session attachment, stop semantics, and UI-facing status
- Rust should expose accurate lifecycle and idle metadata, but should not decide product policy such as "close after N seconds"

Therefore:

- Rust owns lifecycle facts
- Elixir owns runtime cleanup policy
- persisted session storage owns file-retention policy execution

## 5. Layer Responsibilities

### 5.1 Rust `embed`

Should own:

- accurate lifecycle state
- accurate `last_activity_at`
- accurate `idle_since`
- settled `close()`

Should not own:

- timeout duration policy
- automatic idle closure decisions
- gateway-visible retention policy
- persisted session retention duration policy

### 5.2 Rust `host`

Should own:

- session registration while a host session exists
- removal only after settled embedded close
- process-local session registry for all built-in NIF sessions

Should not own:

- idle timeout decisions
- product policy for when idle sessions should be closed
- persisted file expiration policy

### 5.3 Rust `nif_host`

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

### 5.4 Elixir Transport

Should own:

- default runtime idle timeout timers
- deciding when to request runtime `close_session`
- suppressing duplicate timeout actions
- translating timeout closure into runtime/gateway-visible events

### 5.5 Persisted Session Store

Should own:

- persisted session files and indexes
- persisted retention cutoff evaluation
- file/index deletion when retention has expired
- resumability checks for stopped sessions

Should not own:

- runtime idle timeout decisions
- runtime close ordering

### 5.6 Gateway

Should own:

- final session status projection across both lifecycle layers
- session registry updates
- browser-visible status after timeout-based closure
- any later policy knobs or per-profile defaults

## 6. Policy Model

The recommended initial policy is:

- default runtime idle timeout: enabled at 5 minutes
- optional implementation/profile-level override can change the runtime idle timeout
- timeout is only scheduled while the runtime is idle
- any new accepted submission cancels the idle timer
- runtime timeout triggers orderly `close_session`, not forced deletion
- default persisted session retention: 7 days
- optional implementation/profile-level override can change persisted retention later
- persisted retention expiration deletes local session files and session index entries

This keeps runtime resource cleanup automatic without sacrificing resumability.

## 7. Session State Semantics

The system should distinguish:

- `running`
  - active turn in progress
- `attached`
  - session exists and is reusable but idle
- `closing`
  - orderly shutdown in progress
- `stopped`
  - runtime closed, but persisted session still retained and resumable
- `expired`
  - persisted session retention elapsed and the session is no longer resumable

Timeout-based cleanup should transition:

- `attached` -> `closing` -> `stopped`

Persisted-retention cleanup should transition:

- `stopped` -> `expired`

The system should not silently delete a session from all projections before clients can observe terminal state.

## 8. Runtime Timeout Closure Flow

Recommended flow:

1. runtime becomes idle
2. transport records `idle_since`
3. if configured timeout > 0, transport schedules idle timer for 5 minutes by default
4. timer fires and re-checks that runtime is still idle and that the timeout generation is still current
5. transport requests settled `close_session`
6. runtime emits closure/terminal events
7. gateway projects runtime state as `stopped`
8. registry and auth cleanup follow existing orderly shutdown rules

## 9. Persisted Retention Flow

Recommended flow:

1. persisted session remains resumable after runtime enters `stopped`
2. persisted retention logic evaluates session age against a 7-day default window
3. when retention expires, local session files and session index rows are deleted
4. gateway/API surfaces the session as `expired` or not-found according to the caller contract

This cleanup path is independent of the runtime idle timeout path.

## 10. Reuse And Reconnect Semantics

Before timeout closure:

- an idle session is fully reusable
- browser reconnect should see it as the same reusable session

After timeout closure:

- the live runtime is no longer reusable
- reconnect sees terminal/stopped state
- the persisted session remains resumable until retention expires
- a new user message should resume the same persisted session by creating a new runtime attachment, not by reviving the old runtime process

After persisted retention expiry:

- reconnect cannot resume the old session
- a new user message must create a new logical session

This avoids ambiguous half-closed sessions while preserving resumability.

## 11. Implementation Boundaries

The implementation plan for this policy should:

- keep runtime timeout values in Elixir implementation opts or session config
- keep persisted retention policy in session-storage configuration
- use Rust only as a source of lifecycle facts
- reuse settled `close_session` behavior rather than adding a second forced cleanup path
- ensure timeout cleanup cannot race with fresh turn submission into double-close or stale-close behavior
- preserve the single global NIF host while ensuring per-session cleanup remains isolated inside that shared host registry
- treat runtime idle cleanup and persisted retention cleanup as separate implementation slices
- avoid deleting persisted session files as part of runtime timeout closure

## 12. Recommended Delivery Slices

Implementation should be delivered in two slices:

### 12.1 Slice 1: Runtime Idle Cleanup

- complete the Elixir NIF transport idle-timeout state machine
- default runtime idle timeout to 5 minutes
- close runtimes cleanly into `stopped`
- preserve persisted session files for later resume

### 12.2 Slice 2: Persisted Session Retention

- add a 7-day default retention policy for persisted sessions
- delete session files and index entries when retention expires
- mark or surface expired sessions as no longer resumable

This ordering is intentional. Runtime cleanup already has partial implementation hooks, while persisted retention is a larger storage-policy change.

## 13. Testing Strategy

Required verification should cover:

- idle timer schedules only in idle state
- timer is cancelled on new accepted work
- timeout closure transitions runtime to stopped cleanly
- host session is removed only after settled close
- gateway/session registry reflect terminal state after timeout cleanup
- multiple idle sessions can time out independently without cross-session interference
- one timed-out session does not disturb other sessions registered in the same global NIF host
- stopped sessions remain resumable while persisted retention is still valid
- expired persisted sessions are no longer resumable
- persisted retention cleanup removes both session files and session index rows

## 14. Risks And Trade-Offs

### 14.1 Risks

- timer races can produce stale close attempts unless state is re-checked before closing
- closing idle sessions too aggressively may surprise users if policy is enabled without clear product intent
- if registry cleanup and runtime closure are not sequenced carefully, UI may briefly see inconsistent status
- because the NIF host is process-global, bugs in session removal logic could accidentally leak or over-remove entries if isolation boundaries are not tested carefully
- if persisted retention and runtime cleanup are not clearly separated, the system may accidentally delete resumable sessions during idle cleanup

### 14.2 Trade-Offs

Keeping timeout policy in Elixir means Rust cannot fully self-manage session lifetimes, but that is the right trade-off because cleanup is a product-level lifecycle decision.

Adding a second persisted-lifecycle axis makes status projection more explicit, but it prevents the more costly confusion where `stopped` is mistaken for deleted.

## 15. Acceptance Criteria

This design is satisfied when:

- runtime idle timeout policy is clearly owned by Elixir
- Rust remains a lifecycle fact source, not a policy engine
- timeout-based runtime closure follows settled close semantics
- persisted session retention is explicitly modeled separately from runtime shutdown
- gateway status remains consistent before, during, and after runtime idle cleanup
- stopped sessions remain resumable until persisted retention expires
