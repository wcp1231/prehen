# Idle Session Lifecycle And Cleanup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Implement the first delivery slice of idle session lifecycle cleanup so built-in runtime sessions close automatically after 5 minutes of idle time while persisted session files remain resumable.

**Architecture:** Keep lifecycle facts in Rust `embed`/`host`, but execute runtime idle-timeout policy in Elixir `Prehen.Agents.Transports.Nif`. Treat persisted session retention as a second, separate slice so runtime shutdown and file expiration never share the same cleanup path or state transition.

**Tech Stack:** Elixir/OTP, Rust NIF host integration, ExUnit, existing gateway/session worker runtime wiring.

---

## File Map

**Primary implementation files**
- Modify: `lib/prehen/agents/transports/nif.ex`
- Modify: `lib/prehen/config.ex`
- Modify: `lib/prehen/agents/implementations.ex`
- Modify: `lib/prehen/gateway/session_worker.ex`
- Modify: `lib/prehen/gateway/inbox.ex` only if stopped-session resume semantics need explicit retention handling

**Primary test files**
- Modify: `test/prehen/agents/transports/nif_test.exs`
- Modify: `test/prehen/gateway/session_worker_test.exs`
- Modify: `test/prehen/integration/platform_runtime_test.exs`
- Modify: `test/prehen/config_test.exs` if implementation/profile idle-timeout option merging needs explicit coverage

**Reference docs**
- Read: `docs/superpowers/specs/2026-04-10-idle-session-lifecycle-and-cleanup-policy-design.md`
- Read: `docs/superpowers/specs/2026-04-10-rust-agent-delivery-authority-unification-design.md`
- Read: `native/agent/src/host.rs`

## Task 1: Runtime Idle Cleanup (Delivery Slice 1)

Status: Completed on 2026-04-10

**Files:**
- Modify: `lib/prehen/agents/transports/nif.ex`
- Modify: `lib/prehen/config.ex`
- Modify: `lib/prehen/agents/implementations.ex`
- Modify: `lib/prehen/gateway/session_worker.ex`
- Test: `test/prehen/agents/transports/nif_test.exs`
- Test: `test/prehen/gateway/session_worker_test.exs`
- Test: `test/prehen/integration/platform_runtime_test.exs`

- [x] **Step 1: Add failing transport tests for idle timeout close semantics**

Add cases to `test/prehen/agents/transports/nif_test.exs` covering:

```elixir
test "idle timeout closes an idle runtime session through native close_session" do
  assert {:ok, runtime} =
           Nif.start_link(
             session_context: session_context(),
             native_module: NativeStub,
             idle_timeout_ms: 20
           )

  NativeStub.set_open_reply(runtime, {:ok, 91})

  assert {:ok, _} = Nif.open_session(runtime, session_context())

  assert {:ok, %{agent_session_id: _}} = Nif.open_session(runtime, session_context())
end

test "idle timeout is cancelled when new work is accepted" do
  assert {:ok, runtime} =
           Nif.start_link(
             session_context: session_context(),
             native_module: NativeStub,
             idle_timeout_ms: 40
           )

  NativeStub.set_open_reply(runtime, {:ok, 92})
  assert {:ok, _} = Nif.open_session(runtime, session_context())

  Process.sleep(10)
  assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_idle_cancel"))
end

test "stale idle timeout does not close a session after activity resumes" do
  assert {:ok, runtime} =
           Nif.start_link(
             session_context: session_context(),
             native_module: NativeStub,
             idle_timeout_ms: 20
           )

  NativeStub.set_open_reply(runtime, {:ok, 93})
  assert {:ok, _} = Nif.open_session(runtime, session_context())
end
```

For `NativeStub`, extend helpers so tests can assert:

- `close_session/1` was called after idle timeout
- close happened exactly once
- `submit_turn/2` prevented stale timeout closure after fresh work

- [x] **Step 2: Run the focused transport test to verify failure**

Run: `mix test test/prehen/agents/transports/nif_test.exs`

Expected: FAIL because `handle_info(:idle_timeout, state)` currently only clears `idle_timer_ref` and never requests `close_session`.

- [x] **Step 3: Introduce an idle-timeout generation guard in `nif.ex`**

Update the transport state in `lib/prehen/agents/transports/nif.ex` to track timeout generations explicitly:

```elixir
%{
  ...
  idle_timer_ref: nil,
  idle_timer_generation: 0,
  idle_deadline_ms: nil,
  idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, 300_000)
}
```

Then change timer scheduling and clearing helpers along these lines:

```elixir
defp maybe_schedule_idle_timer(%{idle_timeout_ms: timeout_ms} = state) when timeout_ms <= 0, do: state

defp maybe_schedule_idle_timer(state) do
  if state.status == :idle and is_nil(state.inflight_send_ref) and :queue.is_empty(state.outbound_queue) do
    generation = state.idle_timer_generation + 1
    deadline_ms = now_ms() + state.idle_timeout_ms
    timer_ref = Process.send_after(self(), {:idle_timeout, generation}, state.idle_timeout_ms)

    %{
      state
      | idle_timer_ref: timer_ref,
        idle_timer_generation: generation,
        idle_deadline_ms: deadline_ms
    }
  else
    state
  end
end

defp clear_idle_timer(%{idle_timer_ref: ref} = state) when is_reference(ref) do
  Process.cancel_timer(ref)

  %{
    state
    | idle_timer_ref: nil,
      idle_deadline_ms: nil
  }
end
```

Keep the generation monotonic so stale timer messages can be ignored.

- [x] **Step 4: Implement orderly idle timeout closure in the transport**

Replace the current no-op `handle_info(:idle_timeout, state)` with guarded close logic:

```elixir
def handle_info({:idle_timeout, generation}, state) do
  state = %{state | idle_timer_ref: nil}

  cond do
    generation != state.idle_timer_generation ->
      {:noreply, state}

    state.status != :idle ->
      {:noreply, %{state | idle_deadline_ms: nil}}

    not is_nil(state.inflight_send_ref) or not :queue.is_empty(state.outbound_queue) ->
      {:noreply, %{state | idle_deadline_ms: nil}}

    is_nil(state.host_session) ->
      {:noreply, %{state | idle_deadline_ms: nil}}

    true ->
      case state.native.close_session(state.host_session) do
        :ok ->
          {:noreply,
           state
           |> Map.put(:status, :closing)
           |> Map.put(:idle_deadline_ms, nil)
           |> clear_poll_timer()
           |> ensure_poll_timer()}

        {:error, reason} ->
          {:stop, {:wrapper_error, normalize_runtime_error(reason)}, state}

        other ->
          {:stop, {:wrapper_error, normalize_runtime_error(other)}, state}
      end
  end
end
```

Also make sure any accepted activity path clears the timer before moving to active/running state:

- `start_native_send/2`
- `mark_active/1`
- `advance_session_lifecycle/2` for closing/closed transitions

- [x] **Step 5: Make the default runtime idle timeout come from implementation/config**

Set the built-in implementation default in `lib/prehen/agents/implementations.ex`:

```elixir
@builtin %{
  "builtin_agent" => %Implementation{
    name: "builtin_agent",
    module: Nif,
    opts: %{
      poll_interval_ms: 100,
      idle_timeout_ms: 300_000
    }
  }
}
```

Then ensure profile overrides still merge correctly through `Prehen.Config.resolve_session_config/2` and wrapper startup options.

If config coverage is missing, add a test in `test/prehen/config_test.exs` like:

```elixir
test "resolve_session_config keeps builtin idle timeout default unless overridden" do
  ...
  assert session_config.implementation.opts.idle_timeout_ms == 300_000
end
```

- [x] **Step 6: Add failing gateway/session worker tests for stopped projection**

In `test/prehen/gateway/session_worker_test.exs` and `test/prehen/integration/platform_runtime_test.exs`, add coverage that:

- idle-timeout closure leaves the session in a `stopped`-style terminal projection rather than crashing
- a timed-out session no longer accepts fresh work on the old runtime
- gateway rows remain visible long enough to observe terminal state

Representative assertions:

```elixir
assert {:ok, session} = SessionRegistry.fetch(gateway_session_id)
assert session.status == :stopped
```

and:

```elixir
assert {:error, :closed} = SessionWorker.submit_message(worker, attrs)
```

Use a tiny `idle_timeout_ms` override in the implementation opts for these tests.

- [x] **Step 7: Update gateway/session projection for timeout-based stop**

Adjust `lib/prehen/gateway/session_worker.ex` so wrapper frames for `session_closing` / `session_closed` map into the runtime-facing stopped lifecycle rather than only treating explicit user stop as terminal.

The target logic should preserve:

- `session_closing` -> gateway status `:stopping` or equivalent in-flight terminal state
- `session_closed` -> gateway status `:stopped`

If `InboxProjection` retention needs explicit handling, keep it minimal: timeout close should preserve the row, not delete it.

- [x] **Step 8: Run the focused Elixir tests for runtime idle cleanup**

Run: `mix test test/prehen/agents/transports/nif_test.exs test/prehen/gateway/session_worker_test.exs`

Expected: PASS with timeout-driven close and stopped projection covered.

Run: `env PORT=4060 mix test test/prehen/integration/platform_runtime_test.exs`

Expected: PASS with no startup leakage from user-local config and with timeout-close behavior preserved through the platform API.

- [ ] **Step 9: Commit the runtime idle cleanup slice**

Validation notes:

- `mix test test/prehen/config_test.exs`
  - passed: `7 tests, 0 failures`
- `env PORT=4060 mix test test/prehen/integration/platform_runtime_test.exs`
  - passed: `12 tests, 0 failures`
- `env PORT=4061 mix test test/prehen/agents/transports/nif_test.exs test/prehen/gateway/session_worker_test.exs`
  - passed: `44 tests, 0 failures`

```bash
git add lib/prehen/agents/transports/nif.ex lib/prehen/agents/implementations.ex lib/prehen/config.ex lib/prehen/gateway/session_worker.ex test/prehen/agents/transports/nif_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs test/prehen/config_test.exs
git commit -m "feat: add runtime idle cleanup for builtin agent sessions"
```

### Task 2: Persisted Session Retention (Delivery Slice 2)

Status: Completed on 2026-04-10

**Files:**
- Modify: `native/agent/src/session.rs`
- Modify: `native/agent/src/session_index.rs`
- Modify: `native/agent/src/headless.rs` only if session-open/resume validation needs to reject expired sessions explicitly
- Modify: Elixir session listing/projection modules only if expired persisted sessions need explicit user-facing classification
- Test: `native/agent` session persistence/index tests

- [x] **Step 1: Write the design-pinning tests for persisted retention**

Add Rust tests proving:

- stopped sessions remain resumable before retention expiry
- expired sessions are removed from both on-disk session storage and `session_index`
- resume/open on an expired session fails with an explicit error rather than resurrecting deleted state

- [x] **Step 2: Implement persisted retention evaluation and cleanup**

Implement retention logic in Rust session persistence/index layers with a default of 7 days and a clearly named configuration hook.

- [x] **Step 3: Re-run Rust persistence/index coverage**

Run the focused Rust tests that cover session persistence and indexing.

- [x] **Step 4: Commit the persisted retention slice**

Validation notes:

- `cargo test expired`
  - passed: `4 tests, 0 failures`
- `cargo test continue_recent`
  - passed: `7 tests, 0 failures`
- `cargo test embedding_open_session`
  - passed: `3 tests, 0 failures`
- commit: `68f3438 feat: add persisted session retention cleanup`

```bash
git add native/agent/src/session.rs native/agent/src/session_index.rs native/agent/src/headless.rs
git commit -m "feat: add persisted session retention policy"
```

## Self-Review

Spec coverage check:
- two-lifecycle model is reflected by splitting runtime idle cleanup and persisted retention into separate tasks
- runtime idle cleanup ownership stays in Elixir `Nif`, not Rust `embed`
- persisted retention is explicitly deferred to a second storage-oriented slice
- stopped vs expired semantics are represented in the gateway/status tasks and persisted-retention tasks
- multi-session isolation is covered by transport tests that assert timeout closure only affects one runtime instance

Placeholder scan:
- no `TODO`, `TBD`, or “handle appropriately” placeholders remain
- task steps include concrete files, code shapes, commands, and expected outcomes

Type consistency:
- the plan consistently uses `idle_timeout_ms`, `idle_timer_generation`, `idle_deadline_ms`, `session_closing`, `session_closed`, `stopped`, and `expired`
- runtime slice does not accidentally delete persisted session files
- persisted slice does not assume the old runtime process can be revived in place
