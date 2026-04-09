# Rust Agent Host NIF Integration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Integrate the Rust-native agent through `prehen_agent::host`, add a transport-level `abort_turn/1`, and make the NIF transport notifier-driven with polling fallback while reusing shared agent event semantics.

**Architecture:** Extend the Elixir runtime contract so execution interruption is separate from `ControlMessage`, then split stdio event handling into a shared projector plus transport-specific parsing. Implement a thin Rustler layer over `prehen_agent::host`, and make `Prehen.Agents.Transports.Nif` own local queueing, waiter coordination, notifier wake-ups, and fallback polling.

**Tech Stack:** Elixir 1.19, OTP GenServer, ExUnit, Jason, Rust 2024, Rustler, existing `prehen_agent::host`, existing `pi-json-v1` event semantics

---

## File Map

- Modify: `lib/prehen/agents/runtime.ex`
  Add `abort_turn/1` to the runtime behavior.
- Modify: `lib/prehen/agents/transports/nif.ex`
  Replace the stub pass-through with the real GenServer state machine.
- Modify: `lib/prehen/agents/transports/nif/native.ex`
  Replace stub NIF functions with the actual Rustler surface.
- Modify: `lib/prehen/agents/transports/stdio.ex`
  Reuse the shared event projector instead of embedding all event mapping inline.
- Modify: `lib/prehen/agents/runtime/control_message.ex`
  Keep `ControlMessage` scoped to `:steer | :follow_up` and add any helper needed by the transport tests.
- Create: `lib/prehen/agents/runtime/event_projector.ex`
  Shared projection from raw agent events to canonical Prehen runtime events.
- Modify: `native/agent/Cargo.toml`
  Add Rustler-facing setup for the host-backed NIF entrypoints if not already present.
- Modify: `native/agent/src/lib.rs`
  Register the Rustler NIF module and expose host-backed functions.
- Create: `native/agent/src/nif_host.rs`
  Thin NIF wrapper over `prehen_agent::host`.
- Modify: `test/prehen/agents/transports/nif_test.exs`
  Add notifier, polling, queue, control routing, and abort coverage.
- Create: `test/prehen/agents/runtime/event_projector_test.exs`
  Shared event projection coverage for reused agent semantics.
- Modify: `test/prehen/agents/runtime_contract_shared_test.exs`
  Add parity coverage for `abort_turn/1` and shared event semantics.
- Modify: `test/prehen/agents/transports/stdio_test.exs`
  Keep stdio green after projector extraction.

### Task 1: Extend The Runtime Contract For Abort

**Files:**
- Modify: `lib/prehen/agents/runtime.ex`
- Modify: `lib/prehen/agents/transports/nif.ex`
- Modify: `test/prehen/agents/transports/nif_test.exs`
- Modify: `test/prehen/agents/runtime_contract_shared_test.exs`

- [x] **Step 1: Write the failing Elixir tests for `abort_turn/1`**

```elixir
# test/prehen/agents/transports/nif_test.exs
test "unloaded runtime abort_turn maps to transport_unavailable" do
  assert {:ok, runtime} = Nif.start_link(session_context: session_context())

  assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)

  assert :ok = Nif.stop(runtime)
end
```

```elixir
# test/prehen/agents/runtime_contract_shared_test.exs
test "runtime modules expose abort_turn as a transport-neutral interrupt operation" do
  assert function_exported?(Prehen.Agents.Transports.Nif, :abort_turn, 1)
end
```

- [x] **Step 2: Run the focused tests and verify they fail**

Run: `mix test test/prehen/agents/transports/nif_test.exs test/prehen/agents/runtime_contract_shared_test.exs`

Expected: FAIL because `abort_turn/1` is not defined on the runtime behavior or NIF transport yet.

- [x] **Step 3: Add the runtime callback and NIF transport stub implementation**

```elixir
# lib/prehen/agents/runtime.ex
@callback abort_turn(pid()) :: :ok | {:error, term()}
```

```elixir
# lib/prehen/agents/transports/nif.ex
@impl Prehen.Agents.Runtime
def abort_turn(runtime) when is_pid(runtime) do
  GenServer.call(runtime, :abort_turn)
end

def handle_call(:abort_turn, _from, state) do
  {:reply, Native.abort(state[:host_session]), state}
end
```

- [x] **Step 4: Make the stub path explicitly return transport_unavailable while unloaded**

```elixir
# lib/prehen/agents/transports/nif/native.ex
def abort(_host_session), do: @transport_unavailable
```

- [x] **Step 5: Re-run the focused tests**

Run: `mix test test/prehen/agents/transports/nif_test.exs test/prehen/agents/runtime_contract_shared_test.exs`

Expected: PASS for the new abort contract coverage.

- [x] **Step 6: Commit**

```bash
git add lib/prehen/agents/runtime.ex \
  lib/prehen/agents/transports/nif.ex \
  lib/prehen/agents/transports/nif/native.ex \
  test/prehen/agents/transports/nif_test.exs \
  test/prehen/agents/runtime_contract_shared_test.exs
git commit -m "refactor: add runtime abort contract"
```

### Task 2: Extract A Shared Agent Event Projector

**Files:**
- Create: `lib/prehen/agents/runtime/event_projector.ex`
- Create: `test/prehen/agents/runtime/event_projector_test.exs`
- Modify: `lib/prehen/agents/transports/stdio.ex`
- Modify: `test/prehen/agents/transports/stdio_test.exs`

- [x] **Step 1: Write failing projector tests for reused raw agent semantics**

```elixir
# test/prehen/agents/runtime/event_projector_test.exs
defmodule Prehen.Agents.Runtime.EventProjectorTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.EventProjector

  test "projects message_update text_delta into session.output.delta" do
    raw = %{
      "type" => "message_update",
      "message" => %{"role" => "assistant", "content" => []},
      "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hi"}
    }

    assert {:ok, events} = EventProjector.project(raw, message_id: "msg_1")

    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "hi"}
             }
           ]
  end

  test "projects agent_end into session.output.completed" do
    assert {:ok, [%{"type" => "session.output.completed"} = event]} =
             EventProjector.project(%{"type" => "agent_end", "messages" => []}, message_id: "msg_2")

    assert event["payload"] == %{"message_id" => "msg_2"}
  end
end
```

- [x] **Step 2: Run the projector and stdio transport tests**

Run: `mix test test/prehen/agents/runtime/event_projector_test.exs test/prehen/agents/transports/stdio_test.exs`

Expected: FAIL because `EventProjector` does not exist yet.

- [x] **Step 3: Implement the shared projector with the current stdio semantics**

```elixir
# lib/prehen/agents/runtime/event_projector.ex
defmodule Prehen.Agents.Runtime.EventProjector do
  @moduledoc false

  @ignored_types ~w(
    agent_start
    turn_start
    message_start
    turn_end
    queue_update
    compaction_start
    compaction_end
    auto_retry_start
    auto_retry_end
  )

  def project(%{"type" => "message_update"} = raw, opts) do
    case get_in(raw, ["assistantMessageEvent", "type"]) do
      "text_delta" ->
        {:ok,
         [
           %{
             "type" => "session.output.delta",
             "payload" => %{
               "message_id" => Keyword.fetch!(opts, :message_id),
               "text" => get_in(raw, ["assistantMessageEvent", "delta"]) || ""
             }
           }
         ]}

      _ ->
        {:ok, []}
    end
  end

  def project(%{"type" => "agent_end"}, opts) do
    {:ok,
     [
       %{
         "type" => "session.output.completed",
         "payload" => %{"message_id" => Keyword.fetch!(opts, :message_id)}
       }
     ]}
  end

  def project(%{"type" => type}, _opts) when type in @ignored_types, do: {:ok, []}
  def project(%{"type" => <<"tool_execution_", _::binary>>}, _opts), do: {:ok, []}
  def project(%{"type" => _other}, _opts), do: {:error, :contract_failed}
  def project(_raw, _opts), do: {:error, :contract_failed}
end
```

- [x] **Step 4: Replace inline stdio event mapping with projector calls**

```elixir
# lib/prehen/agents/transports/stdio.ex
alias Prehen.Agents.Runtime.EventProjector

defp project_host_event(raw_event, message_id) do
  EventProjector.project(raw_event, message_id: message_id)
end
```

Use the new helper from the existing host/stdout event handling path instead of duplicating the mapping logic inline.

- [x] **Step 5: Re-run the projector and stdio transport tests**

Run: `mix test test/prehen/agents/runtime/event_projector_test.exs test/prehen/agents/transports/stdio_test.exs`

Expected: PASS with stdio behavior preserved.

- [x] **Step 6: Commit**

```bash
git add lib/prehen/agents/runtime/event_projector.ex \
  lib/prehen/agents/transports/stdio.ex \
  test/prehen/agents/runtime/event_projector_test.exs \
  test/prehen/agents/transports/stdio_test.exs
git commit -m "refactor: share agent event projection"
```

### Task 3: Add The Host-Backed Rustler NIF Surface

**Files:**
- Modify: `lib/prehen/agents/transports/nif/native.ex`
- Modify: `native/agent/Cargo.toml`
- Modify: `native/agent/src/lib.rs`
- Create: `native/agent/src/nif_host.rs`
- Modify: `test/prehen/agents/transports/nif_test.exs`

- [x] **Step 1: Write failing Elixir transport tests for the native function surface**

```elixir
# test/prehen/agents/transports/nif_test.exs
test "native module exports host-backed entrypoints" do
  assert function_exported?(Prehen.Agents.Transports.Nif.Native, :open_session, 1)
  assert function_exported?(Prehen.Agents.Transports.Nif.Native, :register_notifier, 3)
  assert function_exported?(Prehen.Agents.Transports.Nif.Native, :send_message, 2)
  assert function_exported?(Prehen.Agents.Transports.Nif.Native, :abort, 1)
  assert function_exported?(Prehen.Agents.Transports.Nif.Native, :drain_events, 1)
  assert function_exported?(Prehen.Agents.Transports.Nif.Native, :close_session, 1)
end
```

- [x] **Step 2: Run the NIF transport tests and verify the surface is incomplete**

Run: `mix test test/prehen/agents/transports/nif_test.exs`

Expected: FAIL because the native module still exposes the old stub names and arities.

- [x] **Step 3: Update the Elixir Rustler wrapper to the new host-backed API**

```elixir
# lib/prehen/agents/transports/nif/native.ex
def open_session(_session_context_json), do: @transport_unavailable
def register_notifier(_host_session, _owner_pid, _session_token), do: @transport_unavailable
def send_message(_host_session, _request_json), do: @transport_unavailable
def abort(_host_session), do: @transport_unavailable
def drain_events(_host_session), do: @transport_unavailable
def close_session(_host_session), do: @transport_unavailable
```

- [x] **Step 4: Add the Rust host wrapper module and Rustler exports**

```rust
// native/agent/src/nif_host.rs
use rustler::{Env, LocalPid, NifResult, ResourceArc, Term};

#[rustler::resource_impl]
pub struct HostResource {
    pub host: prehen_agent::host::PrehenAgentHost,
}

#[rustler::nif]
fn open_session(config_json: String) -> NifResult<u64> {
    let host = prehen_agent::host::PrehenAgentHost::new()
        .map_err(|err| rustler::Error::Term(Box::new(format!("{err}"))))?;
    host.open_session(&config_json)
        .map_err(|err| rustler::Error::Term(Box::new(format!("{err}"))))
}
```

```rust
// native/agent/src/lib.rs
mod nif_host;

rustler::init!(
    "Elixir.Prehen.Agents.Transports.Nif.Native",
    [
        nif_host::open_session,
        nif_host::register_notifier,
        nif_host::send_message,
        nif_host::abort,
        nif_host::drain_events,
        nif_host::close_session
    ]
);
```

Adjust the final resource shape as needed, but keep the API thin and host-backed.

- [x] **Step 5: Re-run the NIF transport tests**

Run: `mix test test/prehen/agents/transports/nif_test.exs`

Expected: PASS for export coverage, with runtime behavior still stubbed or partially implemented where transport logic has not landed yet.

- [x] **Step 6: Commit**

```bash
git add lib/prehen/agents/transports/nif/native.ex \
  native/agent/Cargo.toml \
  native/agent/src/lib.rs \
  native/agent/src/nif_host.rs \
  test/prehen/agents/transports/nif_test.exs
git commit -m "feat: expose host-backed nif surface"
```

### Task 4: Implement The NIF Transport State Machine

**Files:**
- Modify: `lib/prehen/agents/transports/nif.ex`
- Modify: `test/prehen/agents/transports/nif_test.exs`
- Modify: `test/prehen/agents/runtime_contract_shared_test.exs`

- [x] **Step 1: Write failing tests for notifier draining, control routing, and polling fallback**

```elixir
# test/prehen/agents/transports/nif_test.exs
test "recv_event drains queued events after notifier wake-up" do
  native = start_supervised!({FakeNifNative, events: [%{"type" => "agent_end", "messages" => []}]})
  assert {:ok, runtime} = Nif.start_link(session_context: session_context(), native: native, poll_interval_ms: 10)

  assert {:ok, %{agent_session_id: _id}} = Nif.open_session(runtime, session_context())
  send(runtime, {:native_notifier, "sess_token"})

  assert {:ok, %{"type" => "session.output.completed"}} = Nif.recv_event(runtime, 200)
end

test "send_control routes steer and follow_up through host send_message delivery modes" do
  assert {:ok, runtime} = Nif.start_link(session_context: session_context(), native: FakeNifNative)
  assert {:ok, _} = Nif.open_session(runtime, session_context())

  assert {:ok, steer} = ControlMessage.new(%{kind: :steer, text: "stay focused"})
  assert :ok = Nif.send_control(runtime, steer)

  assert {:ok, follow_up} = ControlMessage.new(%{kind: :follow_up, text: "continue"})
  assert :ok = Nif.send_control(runtime, follow_up)
end

test "polling fallback drains events when notifier is missed" do
  native = start_supervised!({FakeNifNative, events: [%{"type" => "agent_end", "messages" => []}]})
  assert {:ok, runtime} = Nif.start_link(session_context: session_context(), native: native, poll_interval_ms: 10)
  assert {:ok, _} = Nif.open_session(runtime, session_context())

  assert {:ok, %{"type" => "session.output.completed"}} = Nif.recv_event(runtime, 200)
end
```

- [x] **Step 2: Run the NIF transport tests and confirm the current stub cannot satisfy them**

Run: `mix test test/prehen/agents/transports/nif_test.exs`

Expected: FAIL because the current GenServer does not keep host session state, queue events, or implement notifier/poll logic.

- [x] **Step 3: Implement the queue-owning GenServer state machine**

```elixir
# lib/prehen/agents/transports/nif.ex
def init(opts) do
  {:ok,
   %{
     native: Keyword.get(opts, :native, Native),
     host_session: nil,
     gateway_session_id: nil,
     agent_session_id: nil,
     session_token: nil,
     status: :idle,
     current_run: nil,
     pending_events: :queue.new(),
     recv_from: nil,
     recv_request_ref: nil,
     recv_timer_ref: nil,
     poll_timer_ref: nil,
     poll_interval_ms: Keyword.get(opts, :poll_interval_ms, 100)
   }}
end
```

```elixir
def handle_call({:submit_turn, %TurnEnvelope{} = turn}, _from, state) do
  request_json =
    Jason.encode!(%{
      message: turn.user_text,
      images: [],
      delivery_mode: "immediate"
    })

  case state.native.send_message(state.host_session, request_json) do
    :ok ->
      {:reply, :ok, %{state | status: :running, current_run: %{message_id: turn.message_id}}}

    other ->
      {:reply, other, state}
  end
end
```

```elixir
def handle_call({:send_control, %ControlMessage{} = control}, _from, state) do
  delivery_mode =
    case control.kind do
      :steer -> "steer"
      :follow_up -> "follow_up"
    end

  request_json = Jason.encode!(%{message: control.text, images: [], delivery_mode: delivery_mode})
  {:reply, state.native.send_message(state.host_session, request_json), state}
end
```

```elixir
def handle_info({:native_notifier, session_token}, %{session_token: session_token} = state) do
  {:noreply, drain_into_queue(state)}
end
```

Fill in the rest of the state machine for waiter registration, timeout handling, poll scheduling, `abort_turn/1`, and `close_session`.

- [x] **Step 4: Add a fake native module for deterministic tests**

```elixir
# test/prehen/agents/transports/nif_test.exs
defmodule FakeNifNative do
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def init(opts), do: {:ok, %{events: Keyword.get(opts, :events, []), sent: []}}

  def open_session(_json), do: {:ok, %{host_session: make_ref(), agent_session_id: "host_1", session_token: "sess_token"}}
  def register_notifier(_host_session, _owner, _token), do: :ok
  def send_message(_host_session, _json), do: :ok
  def abort(_host_session), do: :ok
  def drain_events(_host_session), do: {:ok, Jason.encode!([])}
  def close_session(_host_session), do: :ok
end
```

Keep the fake module simple and deterministic. The transport tests need to validate Elixir state transitions, not Rust internals.

- [x] **Step 5: Run the NIF, shared runtime, and stdio regression tests**

Run: `mix test test/prehen/agents/transports/nif_test.exs test/prehen/agents/runtime_contract_shared_test.exs test/prehen/agents/transports/stdio_test.exs test/prehen/agents/runtime/event_projector_test.exs`

Expected: PASS with shared event semantics still green and the new NIF behavior covered.

- [x] **Step 6: Commit**

```bash
git add lib/prehen/agents/transports/nif.ex \
  test/prehen/agents/transports/nif_test.exs \
  test/prehen/agents/runtime_contract_shared_test.exs \
  test/prehen/agents/transports/stdio_test.exs \
  test/prehen/agents/runtime/event_projector_test.exs
git commit -m "feat: implement host-backed nif transport"
```

## Self-Review

- Spec coverage:
  Task 1 covers the contract split between `send_control/2` and `abort_turn/1`.
  Task 2 covers shared event projection so `stdio` and `nif` reuse event semantics.
  Task 3 covers the thin Rustler layer over `prehen_agent::host`.
  Task 4 covers notifier-driven draining, polling fallback, control routing, and queue ownership in the NIF transport.
- Placeholder scan:
  No `TBD`, `TODO`, or "implement later" markers remain.
- Type consistency:
  The plan consistently uses `abort_turn/1`, `send_message(... delivery_mode: ...)`, `ControlMessage.kind`, and `EventProjector.project/2`.
