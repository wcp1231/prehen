# Rust Agent Session Driver And Runtime FSM Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the built-in Rust agent honor `immediate` / `steer` / `follow_up` semantics correctly, provide settled close semantics, and replace the Elixir NIF transport's ad hoc send tracking with an explicit sequential outbound FSM.

**Architecture:** Move delivery semantics into the Rust embedded session layer with a session driver, two checkpoint queues (`after_turn`, `after_run`), and explicit `abort` vs `close` lifecycle. Keep the NIF surface thin and stable, make the host enqueue-driven instead of run-blocking, and simplify the Elixir transport into a single-flight outbound state machine that projects authoritative Rust lifecycle events.

**Tech Stack:** Rust (`native/agent`), Rustler NIF, Elixir/OTP GenServer, Phoenix gateway runtime, ExUnit, Rust tests.

**Status:** Partially completed as of 2026-04-10.

Implemented in shipped code:
- Rust embed session lifecycle now uses `PrehenAgentSessionInner`, explicit `after_turn` / `after_run` queues, settled `abort` / `close`, and idle metadata.
- Host/NIF path is enqueue-driven, `close_session` waits for settled embedded close, and the Elixir NIF transport uses a sequential outbound FSM.
- Built-in implementation support checks are now authoritative via an explicit NIF availability probe instead of `open_session("")`.
- Legacy stdio/pi implementation paths have been removed from config, startup, and runtime code.

Still open and intentionally deferred:
- Rust `rpc.rs` still carries a parallel steer/follow_up queue path and is not yet unified behind the embedded session driver.
- `native/agent/src/agent.rs`, `native/agent/src/embed.rs`, and `native/agent/src/rpc.rs` still share delivery semantics responsibilities instead of having one fully authoritative layer.
- Idle session cleanup policy is only partially wired; timeout hooks exist, but a final gateway-level cleanup policy remains a follow-up design task.

---

## File Map

**Primary Rust files**
- Modify: `native/agent/src/embed.rs`
- Modify: `native/agent/src/host.rs`
- Modify: `native/agent/src/nif_host.rs`
- Modify: `native/agent/src/rpc.rs`
- Test: `native/agent/tests/host.rs`

**Primary Elixir files**
- Modify: `lib/prehen/agents/transports/nif.ex`
- Modify: `lib/prehen/agents/transports/nif/native.ex`
- Modify: `lib/prehen/agents/registry.ex`
- Modify: `lib/prehen/agents/runtime.ex` only if callback docs/spec need lifecycle clarification
- Test: `test/prehen/agents/transports/nif_test.exs`
- Test: `test/prehen/agents/registry_test.exs`
- Test: `test/prehen/gateway/session_worker_test.exs`

**Reference docs**
- Read: `docs/superpowers/specs/2026-04-08-rust-agent-host-nif-integration-design.md`
- Read: `docs/superpowers/specs/2026-04-09-agent-implementation-simplification-design.md`
- Read: `native/agent/docs/rpc.md`

### Task 1: Add Rust Session Driver State

**Files:**
- Modify: `native/agent/src/embed.rs`
- Test: `native/agent/tests/host.rs`

- [ ] **Step 1: Write the failing Rust tests for lifecycle and queue semantics**

Add or extend host/embed-facing tests to assert:

```rust
#[test]
fn abort_returns_session_to_idle_without_closing() {
    // open session
    // start a run
    // abort
    // assert state reports lifecycle == "idle"
    // assert session can accept a later immediate message
}

#[test]
fn follow_up_runs_after_current_run_finishes() {
    // open session
    // submit immediate
    // submit follow_up while running
    // assert projected events show two runs in order
}

#[test]
fn close_session_waits_for_settled_shutdown() {
    // open session
    // start a run
    // close_session
    // assert close returns only after state is closed and session removed
}
```

- [ ] **Step 2: Run Rust host tests to verify new cases fail**

Run: `cargo test --manifest-path native/agent/Cargo.toml --test host`

Expected: FAIL with missing lifecycle/state behavior or incorrect close semantics.

- [ ] **Step 3: Rename `PiSessionInner` to `PrehenAgentSessionInner` and add explicit driver state**

In `native/agent/src/embed.rs`, replace the inner struct name and add fields for:

```rust
struct PrehenAgentSessionInner {
    runtime: PrehenAgentRuntime,
    agent_session: Mutex<AgentSession>,
    event_dispatch: StdMutex<EventDispatch>,
    session_path: PathBuf,
    session_id: String,
    workspace: PathBuf,
    configured_system_prompt: String,
    lifecycle: StdMutex<PrehenAgentLifecycle>,
    after_turn_queue: StdMutex<VecDeque<PrehenAgentMessageRequest>>,
    after_run_queue: StdMutex<VecDeque<PrehenAgentMessageRequest>>,
    driver_notify: Arc<std::sync::Condvar>,
    close_waiters: StdMutex<Vec<std::sync::mpsc::Sender<()>>>,
    last_activity_at_ms: AtomicI64,
    idle_since_ms: AtomicI64,
    current_abort: StdMutex<Option<AbortHandle>>,
    mcp_tools_loaded: AtomicBool,
}
```

Keep the actual synchronization primitive choices aligned with the existing runtime style in `embed.rs`; if `Condvar` is awkward under the async runtime, use an async notify primitive already present in the crate instead.

- [ ] **Step 4: Introduce explicit lifecycle and queue helpers**

Add lifecycle and queue helpers in `embed.rs`:

```rust
enum PrehenAgentLifecycle {
    Idle,
    Running,
    Closing,
    Closed,
}

impl PrehenAgentSessionHandle {
    fn start_run_now(&self, request: PrehenAgentMessageRequest) -> Result<()>;
    fn enqueue_after_turn(&self, request: PrehenAgentMessageRequest) -> Result<()>;
    fn enqueue_after_run(&self, request: PrehenAgentMessageRequest) -> Result<()>;
    fn notify_driver(&self);
}
```

Semantics:
- `Immediate` only succeeds from `Idle`
- `Steer` queues for the current run's next turn if `Running`, otherwise starts a run immediately
- `FollowUp` queues for after-run if `Running`, otherwise starts a run immediately from idle through the shared “next run” path

- [ ] **Step 5: Add the session driver loop**

Implement a background driver that:

```rust
async fn driver_loop(handle: PrehenAgentSessionHandle) {
    loop {
        match handle.lifecycle() {
            PrehenAgentLifecycle::Idle => {
                if let Some(next) = handle.pop_after_run() {
                    handle.run_request(next).await;
                    continue;
                }
                handle.wait_for_driver_signal().await;
            }
            PrehenAgentLifecycle::Running => {
                handle.wait_for_driver_signal().await;
            }
            PrehenAgentLifecycle::Closing => {
                if !handle.is_running() {
                    handle.mark_closed();
                    break;
                }
                handle.wait_for_driver_signal().await;
            }
            PrehenAgentLifecycle::Closed => break,
        }
    }
}
```

The exact helper names may differ, but the behavior must match this control flow.

- [ ] **Step 6: Route `send_message` through the driver entrypoints instead of directly running the agent**

Refactor the current `send_message` body in `embed.rs` so that it becomes routing logic:

```rust
match delivery {
    PrehenAgentDeliveryMode::Immediate => self.start_run_now(request),
    PrehenAgentDeliveryMode::Steer => self.enqueue_or_start_after_turn(request),
    PrehenAgentDeliveryMode::FollowUp => self.enqueue_or_start_after_run(request),
}
```

Do not directly call `run_text_with_abort` or `run_with_content_with_abort` from `send_message`.

- [ ] **Step 7: Implement authoritative `abort` and `close`**

Update `abort` and add `close` with these semantics:

```rust
pub async fn abort(&self) -> Result<()> {
    // abort current run only
    // clear after_turn queue
    // preserve after_run queue
    // transition to Idle when current run settles
}

pub async fn close(&self) -> Result<()> {
    // transition to Closing
    // reject new messages
    // abort current run if any
    // wait until lifecycle == Closed
}
```

- [ ] **Step 8: Expand state reporting**

Update `state()` to include:

```rust
json!({
  "lifecycle": "...",
  "running": true,
  "afterTurnPendingCount": 0,
  "afterRunPendingCount": 0,
  "lastActivityAt": 0,
  "idleSince": 0
})
```

- [ ] **Step 9: Run Rust host tests again**

Run: `cargo test --manifest-path native/agent/Cargo.toml --test host`

Expected: PASS for the new lifecycle/queue tests.

- [ ] **Step 10: Commit**

```bash
git add native/agent/src/embed.rs native/agent/tests/host.rs
git commit -m "feat: add embedded agent session driver"
```

### Task 2: Make Host Semantics Enqueue-Driven And Add Settled Close

**Files:**
- Modify: `native/agent/src/host.rs`
- Modify: `native/agent/src/nif_host.rs`
- Test: `native/agent/tests/host.rs`

- [ ] **Step 1: Write failing host tests for enqueue-driven send and settled close**

Add tests covering:

```rust
#[test]
fn send_message_returns_after_enqueue_not_after_full_run() {}

#[test]
fn close_session_removes_session_only_after_embedded_close_finishes() {}

#[test]
fn abort_keeps_host_session_registered() {}
```

- [ ] **Step 2: Run Rust host tests to verify failure**

Run: `cargo test --manifest-path native/agent/Cargo.toml --test host`

Expected: FAIL because `host.send_message` is still run-blocking and `close_session` still aborts then removes immediately.

- [ ] **Step 3: Update `HostSessionState` with lifecycle metadata**

In `native/agent/src/host.rs`, extend host session state:

```rust
struct HostSessionState {
    session: PrehenAgentSessionHandle,
    queue: VecDeque<HostQueueEntry>,
    notifier: Option<HostNotifier>,
    lifecycle: HostSessionLifecycle,
    last_activity_at_ms: i64,
    idle_since_ms: Option<i64>,
}
```

- [ ] **Step 4: Make `host.send_message` enqueue-driven**

Keep the JSON contract but change the behavior:

```rust
pub fn send_message(&self, id: HostSessionId, request_json: &str) -> Result<()> {
    let request: HostMessageRequest = serde_json::from_str(request_json)?;
    match parse_host_delivery_mode(&request.delivery_mode)? {
        PrehenAgentDeliveryMode::Immediate => session.send_message(request, Immediate),
        PrehenAgentDeliveryMode::Steer => session.send_message(request, Steer),
        PrehenAgentDeliveryMode::FollowUp => session.send_message(request, FollowUp),
    }?;
    Ok(())
}
```

The important behavioral requirement: this call returns once the embedded session has accepted the message, not once a full run is complete.

- [ ] **Step 5: Add settled close by delegating to embedded `close()`**

Replace the current `close_session` logic with:

```rust
pub fn close_session(&self, id: HostSessionId) -> Result<()> {
    let session = self.session_handle(id)?;
    self.block_on(async move { session.close().await })?;
    remove_session_from_registry(id)?;
    Ok(())
}
```

Do not remove the session from the registry before `session.close().await` returns.

- [ ] **Step 6: Emit explicit run/session lifecycle events**

Extend `host_event_to_value` and the embedded event flow so the host can emit stable JSON for at least:

```json
{"type":"run_started"}
{"type":"run_completed"}
{"type":"run_aborted"}
{"type":"run_failed","error":"..."}
{"type":"session_closing"}
{"type":"session_closed"}
```

Use these as authoritative lifecycle markers for Elixir instead of inferring everything from `message_update` plus terminal completion.

- [ ] **Step 7: Keep NIF surface stable**

In `native/agent/src/nif_host.rs`, keep the same exported function names and arities. Update comments to match the new semantics:

```rust
// send_message: enqueue/accept request, not full-run completion
// close_session: blocks until the session is fully closed
```

- [ ] **Step 8: Run Rust tests**

Run: `cargo test --manifest-path native/agent/Cargo.toml --test host`

Expected: PASS for new host semantics.

- [ ] **Step 9: Commit**

```bash
git add native/agent/src/host.rs native/agent/src/nif_host.rs native/agent/tests/host.rs
git commit -m "feat: make native host lifecycle settled"
```

### Task 3: Align Legacy RPC Semantics With The Embedded Driver

**Files:**
- Modify: `native/agent/src/rpc.rs`
- Test: existing `rpc.rs` unit tests

- [ ] **Step 1: Write or update failing RPC tests for steer vs follow-up**

Update the tests around `follow_up` and streaming behavior so they assert:

```rust
#[test]
fn prompt_follow_up_is_not_pushed_into_steering_queue() {}
```

- [ ] **Step 2: Run targeted Rust RPC tests to verify failure**

Run: `cargo test --manifest-path native/agent/Cargo.toml rpc_follow_up --lib`

Expected: FAIL because follow-up currently lands in the steering queue path.

- [ ] **Step 3: Replace any remaining steer/follow-up conflation**

In `native/agent/src/rpc.rs`, ensure follow-up does not use `push_steering`:

```rust
match streaming_behavior {
    Some(StreamingBehavior::Steer) => state.push_steering(...),
    Some(StreamingBehavior::FollowUp) => state.push_follow_up(...),
    None => Ok(()),
}
```

Keep the legacy RPC path behavior aligned with the same semantic checkpoints as the embedded driver.

- [ ] **Step 4: Run targeted RPC tests**

Run: `cargo test --manifest-path native/agent/Cargo.toml --lib rpc_follow_up`

Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add native/agent/src/rpc.rs
git commit -m "fix: align rpc follow-up delivery semantics"
```

### Task 4: Replace Elixir NIF Send Tracking With An Outbound FSM

**Files:**
- Modify: `lib/prehen/agents/transports/nif.ex`
- Modify: `lib/prehen/gateway/session_worker.ex` only if event handling assumptions need updates
- Test: `test/prehen/agents/transports/nif_test.exs`
- Test: `test/prehen/gateway/session_worker_test.exs`

- [ ] **Step 1: Write failing Elixir tests for sequential outbound sending**

Add tests that assert:

```elixir
test "queues concurrent control sends and forwards them one at a time" do
  # open runtime
  # send steer, follow_up, steer quickly
  # assert native mock is called sequentially
end

test "does not drop native send results when multiple messages are queued" do
  # assert each queued send resolves exactly once
end

test "close transitions runtime to closing and rejects new sends" do
  # assert runtime refuses submit_turn/send_control after close begins
end
```

- [ ] **Step 2: Run Elixir transport tests to verify failure**

Run: `mix test test/prehen/agents/transports/nif_test.exs`

Expected: FAIL because the current runtime only stores one `send_task_ref` and allows concurrent native sends.

- [ ] **Step 3: Replace `send_task_ref` with an explicit outbound queue**

In `lib/prehen/agents/transports/nif.ex`, change state from:

```elixir
send_task_ref: nil
```

to:

```elixir
outbound_queue: :queue.new(),
inflight_send_ref: nil,
inflight_send_kind: nil,
last_activity_at: nil,
idle_since: nil
```

- [ ] **Step 4: Change `submit_turn` and `send_control` into enqueue operations**

Implement helpers along these lines:

```elixir
defp enqueue_outbound(state, item) do
  %{state | outbound_queue: :queue.in(item, state.outbound_queue)}
end

defp maybe_flush_outbound(%{inflight_send_ref: nil} = state), do: flush_next_outbound(state)
defp maybe_flush_outbound(state), do: state
```

`submit_turn` should enqueue a `:start_run` item and require `status == :idle`.
`send_control` should enqueue `:after_turn` or `:after_run` items and permit `:running`.

- [ ] **Step 5: Treat native send completion as “accepted by Rust”, not “run finished”**

Adjust:

```elixir
def handle_info({:native_send_result, ref, result}, state) do
  # clear inflight send
  # normalize result
  # flush next outbound item
  # do not infer run completion here
end
```

Run/session lifecycle should now be driven by authoritative events coming back from Rust.

- [ ] **Step 6: Update event projection to use explicit lifecycle events**

Update the event path in `nif.ex` so that:
- `run_started` marks status `:running`
- `run_completed`, `run_aborted`, and `run_failed` only mark `:idle` when no automatic follow-up run is already underway
- `session_closing` / `session_closed` drive shutdown handling cleanly

Do not rely solely on `session.output.completed` as a proxy for all lifecycle transitions.

- [ ] **Step 7: Add idle metadata and idle timer hooks**

Add state and helper hooks for idle cleanup without forcing the full policy yet:

```elixir
idle_timeout_ms = implementation_opt(state, :idle_timeout_ms, 0)

defp mark_idle(state) do
  %{state | status: :idle, idle_since: System.monotonic_time(:millisecond)}
end
```

If the idle timeout is non-zero, schedule a timer only when:
- no inflight send
- no outbound queue entries
- runtime status is `:idle`

The actual close-on-idle behavior may be minimal in this slice, but the state/hooks must exist.

- [ ] **Step 8: Run Elixir transport and gateway tests**

Run:

```bash
mix test test/prehen/agents/transports/nif_test.exs
mix test test/prehen/gateway/session_worker_test.exs
```

Expected: PASS.

- [ ] **Step 9: Commit**

```bash
git add lib/prehen/agents/transports/nif.ex lib/prehen/gateway/session_worker.ex test/prehen/agents/transports/nif_test.exs test/prehen/gateway/session_worker_test.exs
git commit -m "feat: add nif transport outbound state machine"
```

### Task 5: Fix Implementation Availability Checks

**Files:**
- Modify: `lib/prehen/agents/registry.ex`
- Modify: `lib/prehen/agents/transports/nif.ex` or a dedicated implementation-facing module if created during execution
- Test: `test/prehen/agents/registry_test.exs`

- [ ] **Step 1: Write failing registry tests for real builtin-agent support checks**

Add tests asserting:

```elixir
test "builtin_agent is rejected when nif runtime is unavailable" do
  # no special-casing of :transport_unavailable
end

test "builtin_agent passes when nif runtime support check succeeds" do
  # resolved implementation remains supported
end
```

- [ ] **Step 2: Run registry tests to verify failure**

Run: `mix test test/prehen/agents/registry_test.exs`

Expected: FAIL because the registry currently swallows `:transport_unavailable` for the NIF runtime.

- [ ] **Step 3: Remove NIF special-casing from the registry**

Delete the special branch in `lib/prehen/agents/registry.ex` that treats:

```elixir
{:error, :transport_unavailable} -> :ok
```

as success for the NIF path.

- [ ] **Step 4: Implement a real support check for `builtin_agent`**

In the runtime module used by `builtin_agent`, make `support_check/1` return a genuine availability result, for example:

```elixir
def support_check(%SessionContext{} = _ctx) do
  if Code.ensure_loaded?(Prehen.Agents.Transports.Nif.Native) and nif_loaded?() do
    :ok
  else
    {:error, :transport_unavailable}
  end
end
```

Use the actual NIF/runtime availability mechanism already present in the codebase; do not invent a fake probe if a real probe exists.

- [ ] **Step 5: Run registry tests**

Run: `mix test test/prehen/agents/registry_test.exs`

Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lib/prehen/agents/registry.ex lib/prehen/agents/transports/nif.ex test/prehen/agents/registry_test.exs
git commit -m "fix: make builtin agent support checks authoritative"
```

### Task 6: End-To-End Verification And Cleanup

**Files:**
- Modify as needed based on verification findings

- [ ] **Step 1: Run focused Rust verification**

Run:

```bash
cargo test --manifest-path native/agent/Cargo.toml --test host
cargo test --manifest-path native/agent/Cargo.toml --lib rpc_follow_up
```

Expected: PASS.

- [ ] **Step 2: Run focused Elixir verification**

Run:

```bash
mix test test/prehen/agents/transports/nif_test.exs
mix test test/prehen/gateway/session_worker_test.exs
mix test test/prehen/agents/registry_test.exs
```

Expected: PASS.

- [ ] **Step 3: Run compile checks**

Run:

```bash
cargo check --manifest-path native/agent/Cargo.toml
mix compile
```

Expected: PASS with no new warnings that indicate lifecycle or state machine mistakes.

- [ ] **Step 4: Manually exercise the runtime**

Verify the following in a dev environment:
- open a builtin-agent session
- submit a normal message
- send `steer` during streaming and verify it influences the next assistant turn, not a new run
- send `follow_up` during streaming and verify it becomes the next run after the current run ends
- abort a run and confirm the session remains reusable
- leave the session idle and confirm idle metadata updates
- close the session and confirm shutdown is settled

- [ ] **Step 5: Final commit**

```bash
git add -A
git commit -m "feat: align builtin agent runtime lifecycle semantics"
```

## Self-Review

**Spec coverage**
- Rust-side host/NIF boundary remains stable while semantics move into `embed`.
- `Immediate`, `Steer`, and `FollowUp` are redefined via `start_run`, `after_turn`, and `after_run` checkpoints.
- `abort` stays separate from control messages.
- Elixir runtime becomes transport-agnostic at the event level and sequential at the send level.
- `builtin_agent` support checks become authoritative.
- Idle cleanup is accounted for with state and hooks, without forcing a risky full policy change into the same task.

**Placeholder scan**
- No `TODO`, `TBD`, or “handle appropriately” placeholders remain.
- Commands, files, and expected outcomes are explicit.

**Type consistency**
- Session inner struct name is consistently `PrehenAgentSessionInner`.
- Queue naming is consistently `after_turn_queue` and `after_run_queue`.
- Elixir outbound state uses `outbound_queue` and `inflight_send_ref`.

## Notes

- Keep the NIF exported API unchanged in this slice.
- Do not reintroduce stdio-backed implementation/config wiring.
- Do not auto-close on `abort`; session should return to idle and remain reusable.
- If idle cleanup is implemented in this slice, put policy in Elixir transport/gateway, not in the Rust embedded agent core.
