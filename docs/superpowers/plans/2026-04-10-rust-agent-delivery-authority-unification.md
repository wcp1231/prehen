# Rust Agent Delivery Authority Unification Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `native/agent` use `embed` as the single delivery authority for `immediate` / `steer` / `follow_up` / `abort` / `close` semantics across both host/NIF and RPC entrypoints.

**Architecture:** Keep `PrehenAgentSessionHandle` in `embed.rs` as the only owner of session delivery policy, lifecycle transitions, and post-run queueing. Reduce `rpc.rs` to a transport adapter over the embedded session handle, preserve the public JSON protocol, and remove the remaining adapter-local queue/lifecycle semantics. Host/NIF remains thin and continues projecting embedded events without adding its own delivery rules.

**Tech Stack:** Rust (`native/agent`), async runtime (`asupersync`), Rust tests, existing NIF/host integration surfaces.

**Progress Update (2026-04-10):** Task 1 through Task 5 are complete. Embedded, RPC, and host conformance coverage now passes against the embed-owned session driver, RPC docs match the embedded-authority model, relevant Elixir runtime/support-check cleanup is complete, and test boot now runs against isolated startup config instead of inheriting user-local agent profiles.

---

## File Map

**Primary implementation files**
- Modify: `native/agent/src/embed.rs`
- Modify: `native/agent/src/rpc.rs`
- Modify: `native/agent/src/main.rs` only if RPC construction still allows the legacy session path
- Modify: `native/agent/src/lib.rs` only if exports need cleanup after removing legacy RPC wiring

**Primary test files**
- Modify: `native/agent/src/embed.rs` test module
- Modify: `native/agent/src/rpc.rs` test module
- Modify: `native/agent/tests/host.rs` if host-level conformance coverage is missing

**Reference docs**
- Read: `docs/superpowers/specs/2026-04-10-rust-agent-delivery-authority-unification-design.md`
- Read: `native/agent/docs/rpc.md`
- Read: `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`

### Task 1: Pin The Unified Semantics With Failing Tests

**Files:**
- Modify: `native/agent/src/embed.rs`
- Modify: `native/agent/src/rpc.rs`
- Modify: `native/agent/tests/host.rs`

- [x] **Step 1: Add embed-level tests for canonical delivery semantics**

Add or extend tests near the existing embedded-session tests in `native/agent/src/embed.rs` to cover:

```rust
#[test]
fn embedded_steer_when_idle_starts_run_immediately() {
    // open embedded session
    // enqueue Steer while idle
    // assert run starts and finishes without leaving queue residue
}

#[test]
fn embedded_follow_up_when_idle_starts_run_immediately() {
    // open embedded session
    // enqueue FollowUp while idle
    // assert run starts immediately through the same embedded path
}

#[test]
fn embedded_abort_clears_after_turn_but_preserves_after_run() {
    // start run
    // queue Steer and FollowUp while running
    // abort
    // assert afterTurnPendingCount == 0
    // assert afterRunPendingCount remains > 0
}

#[test]
fn embedded_close_waits_until_running_session_settles() {
    // start run
    // close
    // assert lifecycle eventually becomes "closed"
    // assert later sends are rejected
}
```

- [x] **Step 2: Add RPC conformance tests against embedded mode**

In `native/agent/src/rpc.rs`, add tests that run the embedded RPC path and assert:

```rust
#[test]
fn rpc_prompt_follow_up_uses_embedded_delivery_semantics() {
    // prompt while idle
    // follow_up while running
    // assert two runs occur in order
}

#[test]
fn rpc_abort_leaves_session_reusable() {
    // prompt
    // abort
    // get_state shows lifecycle idle, not closed
    // a later prompt succeeds
}

#[test]
fn rpc_get_state_reports_embedded_pending_counts() {
    // queue steer/follow_up while running
    // get_state reflects afterTurnPendingCount / afterRunPendingCount
}
```

- [x] **Step 3: Add or extend host tests to prove host inherits embedded semantics**

Extend `native/agent/tests/host.rs` with cases like:

```rust
#[test]
fn host_follow_up_while_running_is_delivered_after_current_run() {
    // host open_session
    // send immediate
    // send follow_up
    // verify drained events/state show two ordered runs
}

#[test]
fn host_close_session_blocks_until_embedded_session_is_closed() {
    // host open_session
    // start a run
    // close_session
    // assert final get_state/drain behavior reflects closed session
}
```

- [x] **Step 4: Run the focused Rust tests to verify at least one new case fails**

Run: `cargo test --manifest-path native/agent/Cargo.toml embed --lib`

Expected: FAIL in at least one of the newly added delivery-authority cases before implementation cleanup.

- [x] **Step 5: Run the RPC and host test targets to capture baseline failures**

Run: `cargo test --manifest-path native/agent/Cargo.toml rpc --lib`

Expected: FAIL in RPC tests that still observe legacy-local semantics or stale state fields.

Run: `cargo test --manifest-path native/agent/Cargo.toml --test host`

Expected: FAIL if host still reflects divergence from embedded behavior.

- [ ] **Step 6: Commit the red tests**

```bash
git add native/agent/src/embed.rs native/agent/src/rpc.rs native/agent/tests/host.rs
git commit -m "test: pin unified rust agent delivery semantics"
```

### Task 2: Make `embed.rs` The Only Delivery Authority

**Files:**
- Modify: `native/agent/src/embed.rs`
- Test: `native/agent/src/embed.rs`

- [x] **Step 1: Extract and name the embedded authority surface explicitly**

In `native/agent/src/embed.rs`, ensure the main public/session-driver entrypoints are the only ones needed by adapters:

```rust
impl PrehenAgentSessionHandle {
    pub async fn send_message(
        &self,
        request: PrehenAgentMessageRequest,
        delivery: PrehenAgentDeliveryMode,
    ) -> Result<()>;

    pub async fn abort(&self) -> Result<()>;
    pub async fn close(&self) -> Result<()>;
    pub async fn state(&self) -> Result<serde_json::Value>;
    pub async fn messages(&self) -> Result<Vec<Message>>;
}
```

If helper methods still expose transport-specific behavior, collapse them into private helpers under these authority methods.

- [x] **Step 2: Make delivery-mode routing fully explicit inside `enqueue_message` / `send_message`**

Refine the routing to keep all semantics in one place:

```rust
let result = match delivery {
    PrehenAgentDeliveryMode::Immediate => {
        self.start_run_now(request, PrehenAgentRunOrigin::Immediate)
    }
    PrehenAgentDeliveryMode::Steer => self.enqueue_after_turn(request),
    PrehenAgentDeliveryMode::FollowUp => self.enqueue_after_run(request),
};
```

Then confirm the helpers enforce:
- `Immediate` only starts from idle
- `Steer` starts immediately from idle, otherwise lands in `after_turn_queue`
- `FollowUp` starts immediately from idle, otherwise lands in `after_run_queue`

- [x] **Step 3: Tighten abort semantics around queue preservation**

In `abort(&self)`, preserve the target contract:

```rust
{
    let mut queue = self.inner.after_turn_queue.lock()?;
    queue.clear();
}
self.inner.after_run_auto_resume.store(false, Ordering::SeqCst);
self.inner.last_aborted.store(wait_for_running, Ordering::SeqCst);
self.inner.abort_in_progress.store(wait_for_running, Ordering::SeqCst);
```

Then confirm `finish_run` requeues the interrupted `AfterRun` request only when needed, and does not accidentally restart work after an abort unless a later caller submits a new message.

- [x] **Step 4: Tighten close semantics so closure is always settled**

Keep `close(&self)` as the only closure path and make sure it does all of:

```rust
self.clear_pending_queues()?;
if should_abort {
    if let Some(abort_handle) = self.current_abort_handle()? {
        abort_handle.abort();
    }
}
self.notify_driver();
if close_now {
    self.mark_closed()?;
    return Ok(());
}
if let Some(waiter) = close_wait {
    let _ = waiter.await;
}
```

Confirm there is no alternative helper that marks the session closed before the running turn has actually settled.

- [x] **Step 5: Keep the driver loop as the only post-run scheduler**

Inspect `driver_loop`, `pop_after_run`, `promote_after_turn_to_after_run`, and `finish_run` and remove any duplicate scheduling decisions outside this path. The target control flow is:

```rust
PrehenAgentLifecycle::Idle => {
    if let Some(next) = self.pop_after_run()? {
        self.start_run_now(next, PrehenAgentRunOrigin::AfterRun)?;
    } else {
        self.inner.driver_notify.notified().await;
    }
}
```

Do not let adapters decide when post-run work becomes runnable.

- [x] **Step 6: Run the embed-focused tests**

Run: `cargo test --manifest-path native/agent/Cargo.toml embed --lib`

Expected: PASS for the newly added embed-level authority tests.

Validation note:
- Verified `PrehenAgentSessionHandle::{send_message, abort, close, state, messages}` is the authority surface.
- Verified `enqueue_message` owns `Immediate` / `Steer` / `FollowUp` routing.
- Verified `abort()` clears only `after_turn_queue`, disables auto-resume, and waits for a running turn to settle.
- Verified `close()` is the only settled closure path and waits via `close_waiters` when needed.
- Verified `driver_loop()` remains the only post-run scheduler and `mark_closed()` is only reached from the close path.
- Verified with `cargo test --manifest-path native/agent/Cargo.toml embed --lib` on 2026-04-10: `6 passed; 0 failed`.

- [ ] **Step 7: Commit the embedded authority cleanup**

```bash
git add native/agent/src/embed.rs
git commit -m "refactor: make embed the rust agent delivery authority"
```

### Task 3: Collapse `rpc.rs` Into An Embedded Transport Adapter

**Files:**
- Modify: `native/agent/src/rpc.rs`
- Modify: `native/agent/src/main.rs` only if legacy session construction still exists
- Modify: `native/agent/src/lib.rs` only if dead exports remain
- Test: `native/agent/src/rpc.rs`

- [x] **Step 1: Remove the legacy RPC session split**

Delete the `RpcSession` enum and the `run_legacy_agent_session` path from `native/agent/src/rpc.rs`, so `run` accepts only `PrehenAgentSessionHandle`:

```rust
pub async fn run(
    session: PrehenAgentSessionHandle,
    options: RpcOptions,
    in_rx: mpsc::Receiver<String>,
    out_tx: std::sync::mpsc::SyncSender<String>,
) -> Result<()> {
    run_embedded_session(session, options, in_rx, out_tx).await
}
```

Update any callers that still pass `AgentSession` directly.

- [x] **Step 2: Delete RPC-local queue/state machinery**

Remove now-dead legacy-only types and helpers from `native/agent/src/rpc.rs`, including:

```rust
enum StreamingBehavior { ... } // keep only if still needed for command parsing
struct RpcSharedState { ... }
struct RpcStateSnapshot { ... }
fn build_user_message(...) -> Message
fn future_with_current_cx(...) -> ...
fn run_prompt_with_retry(...) // only if it is legacy-only
```

Keep only the parser/response helpers still needed by the embedded adapter path.

- [x] **Step 3: Route RPC commands directly into embedded session operations**

Preserve the current wire commands but keep them thin:

```rust
match command_type {
    "prompt" => session.send_message(request, delivery).await,
    "steer" => session.send_message(request, PrehenAgentDeliveryMode::Steer).await,
    "follow_up" | "followUp" => {
        session.send_message(request, PrehenAgentDeliveryMode::FollowUp).await
    }
    "abort" => session.abort().await,
    "get_state" => embedded_session_state(&session, &options).await,
    "get_messages" => session.messages().await,
    _ => ...
}
```

Do not reintroduce adapter-local `is_streaming`, steering queues, follow-up queues, or retry-abort state.

- [x] **Step 4: Make `get_state` project embedded state rather than RPC-local state**

Update `embedded_session_state` and any related response assembly so the RPC view comes from `session.state().await`, including the authoritative embedded fields:

```rust
{
  "lifecycle": "...",
  "running": true,
  "afterTurnPendingCount": 0,
  "afterRunPendingCount": 0,
  "aborted": false
}
```

If compatibility fields such as `isStreaming` or `pendingMessageCount` still need to exist, derive them from the embedded state instead of keeping a second truth source.

- [x] **Step 5: Rework RPC tests to target protocol compatibility, not legacy internals**

Replace any tests that inspect `RpcSharedState`, queue modes, or retry-abort internals with tests that assert:
- command parsing accepts `steer`, `follow_up`, and `followUp`
- command acknowledgements remain stable
- runtime events still emit `session`, `message_update`, `agent_end`
- `get_state` / `get_messages` reflect the embedded session state

- [x] **Step 6: Run the RPC-focused tests**

Run: `cargo test --manifest-path native/agent/Cargo.toml rpc --lib`

Expected: PASS with no remaining references to legacy RPC queue ownership.

Validation note:
- Confirmed `run()` remains an embedded-only adapter over `run_embedded_session()`.
- Removed unused adapter-only production fields from `RpcOptions` and deleted dead helper code not needed by the embedded path.
- Kept wire commands thin: `prompt`, `steer`, `follow_up` / `followUp`, `abort`, `get_state`, and `get_messages` all delegate directly to the embedded session handle.
- Updated `embedded_session_state()` so compatibility fields such as `isStreaming` and `pendingMessageCount` are derived from embedded state instead of hard-coded RPC-local truth.
- Kept RPC tests focused on protocol parsing, acknowledgements, session/event projection, and embedded-state-backed `get_state`.
- Verified with `cargo test --manifest-path native/agent/Cargo.toml rpc --lib` on 2026-04-10: `21 passed; 0 failed`.

- [ ] **Step 7: Commit the RPC transport cleanup**

```bash
git add native/agent/src/rpc.rs native/agent/src/main.rs native/agent/src/lib.rs
git commit -m "refactor: collapse rpc onto embedded session delivery"
```

### Task 4: Verify Host/NIF Still Inherits The Embedded Contract

**Files:**
- Modify: `native/agent/src/host.rs` only if minor cleanup is needed
- Modify: `native/agent/tests/host.rs`

- [x] **Step 1: Review host for adapter-only responsibilities**

In `native/agent/src/host.rs`, confirm it only does:
- session open/lookup/close
- notifier registration
- event draining
- foreign-runtime JSON translation

If any delivery-mode policy remains there beyond validation and projection, remove it.

- [x] **Step 2: Keep host message routing thin**

Confirm `send_message` remains a straightforward adapter:

```rust
let message_request = crate::embed::PrehenAgentMessageRequest {
    message: request.message,
    images: request.images,
};
session.enqueue_message(message_request, delivery_mode)?;
```

Do not add host-local queueing or streaming state to emulate RPC behavior.

- [x] **Step 3: Verify close still waits for settled embedded shutdown**

Exercise `close_session` and ensure the sequence remains:

```rust
state.lifecycle = HostSessionLifecycle::Closing;
...
self.block_on(async move { session.close().await })?;
...
state.lifecycle = HostSessionLifecycle::Closed;
```

If host cleanup races with embedded closure, fix that before moving on.

- [x] **Step 4: Run the host tests**

Run: `cargo test --manifest-path native/agent/Cargo.toml --test host`

Expected: PASS for follow-up, abort, and close-settled behavior.

Validation note:
- Reviewed `native/agent/src/host.rs` and confirmed host responsibilities remain limited to session open/lookup/close, notifier registration, event draining, JSON translation, and closed-session retention cleanup.
- Confirmed `send_message()` still only parses `delivery_mode`, builds `PrehenAgentMessageRequest`, and delegates directly to `session.enqueue_message(...)`.
- Confirmed `abort()` and `close_session()` delegate to `session.abort().await` and `session.close().await`; host does not own a separate steer/follow-up/close scheduler.
- Confirmed `close_session()` waits for embedded close to settle before marking the host session closed and scheduling retention cleanup.
- Verified with `cargo test --manifest-path native/agent/Cargo.toml --test host` on 2026-04-10: `14 passed; 0 failed`.

- [ ] **Step 5: Commit any host conformance cleanup**

```bash
git add native/agent/src/host.rs native/agent/tests/host.rs
git commit -m "test: verify host inherits embedded delivery semantics"
```

### Task 5: Full Rust Verification And Documentation Sync

**Files:**
- Modify: `native/agent/docs/rpc.md`
- Modify: `docs/superpowers/specs/2026-04-10-rust-agent-delivery-authority-unification-design.md` only if implementation materially narrows or clarifies semantics

- [x] **Step 1: Update RPC docs to match the new authority model**

In `native/agent/docs/rpc.md`, make sure the transport description is fully accurate:

```md
- stdio JSON is an adapter over `prehen_agent::embed`
- `prompt` / `steer` / `follow_up` all delegate to `PrehenAgentSessionHandle`
- `abort` interrupts the current run only
- `close` semantics remain owned by the embedded session driver
```

Remove any wording that implies RPC maintains its own queue semantics.

- [x] **Step 2: Run the full native agent test suite**

Run: `cargo test --manifest-path native/agent/Cargo.toml`

Expected: PASS across `embed`, `rpc`, `host`, and any impacted integration tests.

- [x] **Step 3: Run the relevant Elixir safety tests for the built-in agent path**

Run: `mix test test/prehen/agents/transports/nif_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs`

Expected: PASS, confirming the Rust-side refactor did not regress host/NIF behavior.

- [x] **Step 4: Check the working tree**

Run: `git status --short`

Expected: only the intended Rust/doc/test changes are present.

- [ ] **Step 5: Commit the final verification and docs sync**

```bash
git add native/agent/docs/rpc.md docs/superpowers/specs/2026-04-10-rust-agent-delivery-authority-unification-design.md
git commit -m "docs: align rpc contract with embedded delivery authority"
```

Validation note:
- Updated `native/agent/docs/rpc.md` so stdio is described as an adapter over `prehen_agent::embed`, with `prompt` / `steer` / `follow_up` / `abort` delegating to `PrehenAgentSessionHandle`.
- Added Rust-side `prehen_agent_json_v1` fixtures under `native/agent/tests/fixtures/prehen_agent_json_v1/` so RPC protocol coverage no longer depends on missing legacy paths.
- Reworked `rpc_mode`, `rpc_protocol`, `embed`, and `e2e_rpc` tests to assert embedded delivery semantics instead of legacy RPC-local behavior.
- Tightened Elixir-side support check semantics so built-in availability failures are reported as `:implementation_unavailable` rather than `:transport_unavailable`, and aligned the runtime behaviour contract to `support_check(SessionConfig.t())`.
- Isolated `test` boot from user-local `PREHEN_HOME` / `~/.prehen/config.yaml` by adding application boot overrides and a temporary test home in `test/test_helper.exs`, eliminating startup-time profile leakage during automated test runs.
- Verified full Rust suite with `cargo test --manifest-path native/agent/Cargo.toml` on 2026-04-10; suite completed successfully after the delivery-authority unification changes.
- Verified built-in agent safety coverage with `mix test test/prehen/agents/transports/nif_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs` on 2026-04-10; all targeted Elixir tests passed.
- Checked `git status --short` on 2026-04-10; working tree contains only intended Rust/doc/test changes for this slice plus the new idle-cleanup spec tracked separately.

## Self-Review

Spec coverage check:
- `embed` as sole authority is covered by Task 2.
- `rpc` becoming a transport adapter is covered by Task 3.
- host/NIF inheriting embedded semantics is covered by Task 4.
- cross-entry conformance tests are covered by Tasks 1, 3, and 4.
- idle cleanup is intentionally excluded from this plan and remains in the separate cleanup-policy spec.

Placeholder scan:
- No `TODO`, `TBD`, or “handle appropriately” placeholders remain.
- Each task lists concrete files, commands, and expected outcomes.

Type consistency:
- The plan consistently uses `PrehenAgentSessionHandle`, `PrehenAgentDeliveryMode`, `run_embedded_session`, `send_message`, `abort`, `close`, `state`, and `messages`.
- No task depends on the deleted stdio/pi path or user-facing implementation config work.
