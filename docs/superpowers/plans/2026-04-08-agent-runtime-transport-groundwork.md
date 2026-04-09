# Agent Runtime Transport Groundwork Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Introduce a transport-neutral agent runtime boundary, move the current `pi` integration behind a `stdio` adapter, add a Rust `NIF` adapter scaffold, and make the built-in default runtime NIF-backed without removing external-agent compatibility.

**Architecture:** Keep one top-level Elixir runtime interface that owns session context, turn envelopes, control messages, canonical events, and diagnostics. Recast the current `PiCodingAgent` flow as the first `stdio` transport implementation, then add a Rustler-backed `nif` transport that consumes the same runtime contract and can become the default built-in path while leaving `pi-json-v1` and external `stdio` runtimes intact.

**Tech Stack:** Elixir 1.19, OTP, Phoenix 1.8, ExUnit, Jason, Rust 2024, Rustler, existing `pi-json-v1` fixtures, current `ExecutableHost`-based process transport

---

## Scope Check

This plan covers one bounded subsystem: agent runtime transport architecture.

It includes:

- extracting a transport-neutral runtime contract
- adapting the current process-based `pi` runtime into a named `stdio` transport
- scaffolding a Rustler-backed `nif` transport in `native/agent`
- extending runtime selection so built-in profiles can target `nif` while external profiles still target `stdio`
- adding shared contract tests plus transport-specific tests
- updating docs to clarify the new boundary

It does not include:

- redesigning `pi-json-v1`
- changing VFS or MCP semantics
- implementing the final production Rust reasoning engine
- removing the existing external `pi` agent path

## File Structure

### New files

- `docs/superpowers/plans/2026-04-08-agent-runtime-transport-groundwork.md`
  This implementation plan.
- `lib/prehen/agents/runtime.ex`
  Transport-neutral runtime behaviour and public helper dispatch.
- `lib/prehen/agents/runtime/session_context.ex`
  Shared runtime init payload shape.
- `lib/prehen/agents/runtime/turn_envelope.ex`
  Shared turn-submission shape.
- `lib/prehen/agents/runtime/control_message.ex`
  Shared control-message shape for `steer` and `followUp`.
- `lib/prehen/agents/runtime/diagnostics.ex`
  Shared runtime diagnostic struct and formatter helpers.
- `lib/prehen/agents/transports/stdio.ex`
  Main `stdio` runtime adapter built around the current `PiCodingAgent` orchestration.
- `lib/prehen/agents/transports/stdio/binding_v1.ex`
  `stdio` binding for launch/env/turn-input encoding using the current runtime contract.
- `lib/prehen/agents/transports/nif.ex`
  Elixir adapter for the native runtime transport.
- `lib/prehen/agents/transports/nif/native.ex`
  Rustler module wrapper and safe NIF fallback stubs.
- `test/prehen/agents/runtime/session_context_test.exs`
  Unit tests for shared session-context validation.
- `test/prehen/agents/runtime/turn_envelope_test.exs`
  Unit tests for turn-envelope normalization.
- `test/prehen/agents/runtime/control_message_test.exs`
  Unit tests for shared control-message semantics.
- `test/prehen/agents/transports/stdio_test.exs`
  Transport-level `stdio` tests that keep the current wrapper behavior stable.
- `test/prehen/agents/transports/nif_test.exs`
  Elixir-side tests for NIF adapter lifecycle and error mapping.
- `test/prehen/agents/runtime_contract_shared_test.exs`
  Shared runtime contract tests that can run against both transports.
- `native/agent/src/lib.rs`
  Rustler entrypoint for the `nif` transport.
- `native/agent/src/runtime.rs`
  Native runtime resource lifecycle and turn/control entrypoints.
- `native/agent/src/events.rs`
  Native event payload conversion into Elixir-friendly maps/terms.

### Files to modify

- `mix.exs`
  Add Rustler and compile hooks for the native agent crate.
- `lib/prehen/agents/implementation.ex`
  Extend implementation metadata so runtimes can be process-backed or NIF-backed.
- `lib/prehen/agents/wrapper.ex`
  Bridge the existing wrapper-facing API onto the new runtime behaviour during the migration.
- `lib/prehen/agents/registry.ex`
  Resolve profiles against transport-aware implementations and run support checks through the new runtime boundary.
- `lib/prehen/agents/session_config.ex`
  Carry transport/runtime identifiers in a transport-neutral way.
- `lib/prehen/agents/runtime_contract.ex`
  Narrow this module to shared session metadata helpers rather than `stdio`-specific launch details.
- `lib/prehen/agents/wrappers/pi_coding_agent.ex`
  Shrink into a compatibility wrapper or alias over `Prehen.Agents.Transports.Stdio`.
- `lib/prehen/agents/wrappers/pi_launch_contract.ex`
  Re-scope to the `stdio` binding implementation for runtime contract V1.
- `lib/prehen/agents/wrappers/pi_support_probe.ex`
  Reuse shared diagnostics and become explicitly `stdio`-oriented.
- `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
  Keep compatibility coverage while moving most transport assertions to `stdio` tests.
- `test/prehen/agents/wrappers/pi_launch_contract_test.exs`
  Keep launch-contract coverage but point it at the new binding location.
- `test/prehen/agents/wrappers/pi_support_probe_test.exs`
  Keep support-probe coverage with transport tagging in diagnostics.
- `test/prehen/agents/runtime_contract_test.exs`
  Update expectations for transport-neutral naming where needed.
- `README.md`
  Document built-in NIF default and optional external `stdio` agent setup.
- `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
  Clarify that V1 is the current `stdio` binding baseline.
- `docs/superpowers/specs/2026-04-08-agent-runtime-launch-contract-and-diagnostics-design.md`
  Clarify that launch diagnostics are `stdio` transport specific.

### Deliberate decomposition choices

- Keep the existing `PiJsonV1` parser as-is and wrap it from the `stdio` adapter instead of spreading its rules into shared runtime code.
- Introduce the shared runtime contract as pure structs and behaviour modules before moving any process logic so the migration stays testable.
- Land the Rustler scaffold before making NIF the default so support-check, diagnostics, and supervision can be exercised independently.
- Keep `PiCodingAgent` as a thin compatibility entrypoint during migration so current call sites do not all change at once.

## Task 1: Introduce the transport-neutral runtime contract

**Files:**
- Create: `lib/prehen/agents/runtime.ex`
- Create: `lib/prehen/agents/runtime/session_context.ex`
- Create: `lib/prehen/agents/runtime/turn_envelope.ex`
- Create: `lib/prehen/agents/runtime/control_message.ex`
- Create: `lib/prehen/agents/runtime/diagnostics.ex`
- Create: `test/prehen/agents/runtime/session_context_test.exs`
- Create: `test/prehen/agents/runtime/turn_envelope_test.exs`
- Create: `test/prehen/agents/runtime/control_message_test.exs`
- Modify: `lib/prehen/agents/session_config.ex`
- Modify: `lib/prehen/agents/runtime_contract.ex`

- [ ] **Step 1: Write the failing shared-runtime tests**

```elixir
# test/prehen/agents/runtime/session_context_test.exs
defmodule Prehen.Agents.Runtime.SessionContextTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.SessionContext

  test "builds a transport-neutral session context from session config" do
    assert {:ok, %SessionContext{} = context} =
             SessionContext.new(%{
               agent_id: "coder",
               runtime_id: "builtin_nif",
               session_id: "sess_123",
               session_dir: "/tmp/prehen/agents/coder/sessions",
               workspace: "/tmp/prehen/workspace",
               model: "openai/gpt-5",
               system_prompt: "SYSTEM",
               mcp_url: "http://127.0.0.1:4000/mcp",
               mcp_token: "token"
             })

    assert context.runtime_id == "builtin_nif"
    assert context.workspace == "/tmp/prehen/workspace"
  end

  test "rejects missing absolute workspace" do
    assert {:error, %{reason: :capability_failed, detail: :missing_workspace}} =
             SessionContext.new(%{
               agent_id: "coder",
               runtime_id: "builtin_nif",
               session_id: "sess_123",
               session_dir: "/tmp/prehen/agents/coder/sessions",
               workspace: nil,
               model: "openai/gpt-5",
               system_prompt: "SYSTEM"
             })
  end
end
```

```elixir
# test/prehen/agents/runtime/turn_envelope_test.exs
defmodule Prehen.Agents.Runtime.TurnEnvelopeTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.TurnEnvelope

  test "extracts user text from text parts" do
    assert {:ok, envelope} =
             TurnEnvelope.new(%{
               message_id: "msg_1",
               parts: [%{type: "text", text: "ping"}]
             })

    assert envelope.message_id == "msg_1"
    assert envelope.user_text == "ping"
  end
end
```

```elixir
# test/prehen/agents/runtime/control_message_test.exs
defmodule Prehen.Agents.Runtime.ControlMessageTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.ControlMessage

  test "accepts steer and followUp message kinds" do
    assert {:ok, %{kind: :steer}} = ControlMessage.new(%{"kind" => "steer", "text" => "nudge"})
    assert {:ok, %{kind: :follow_up}} = ControlMessage.new(%{"kind" => "followUp", "text" => "later"})
  end
end
```

- [ ] **Step 2: Run the new unit tests and verify they fail**

Run:

```bash
mix test \
  test/prehen/agents/runtime/session_context_test.exs \
  test/prehen/agents/runtime/turn_envelope_test.exs \
  test/prehen/agents/runtime/control_message_test.exs
```

Expected:

- `FAIL`
- `Prehen.Agents.Runtime.SessionContext` is undefined
- `Prehen.Agents.Runtime.TurnEnvelope` is undefined
- `Prehen.Agents.Runtime.ControlMessage` is undefined

- [ ] **Step 3: Add the shared runtime behaviour and structs**

```elixir
# lib/prehen/agents/runtime.ex
defmodule Prehen.Agents.Runtime do
  @moduledoc false

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope

  @type runtime :: pid()
  @type event :: map()

  @callback start_link(keyword()) :: GenServer.on_start()
  @callback open_session(runtime(), SessionContext.t()) :: {:ok, map()} | {:error, term()}
  @callback submit_turn(runtime(), TurnEnvelope.t()) :: :ok | {:error, term()}
  @callback send_control(runtime(), ControlMessage.t()) :: :ok | {:error, term()}
  @callback recv_event(runtime(), timeout()) :: {:ok, event()} | {:error, term()}
  @callback support_check(SessionContext.t()) :: :ok | {:error, term()}
  @callback stop(runtime()) :: :ok
end
```

```elixir
# lib/prehen/agents/runtime/session_context.ex
defmodule Prehen.Agents.Runtime.SessionContext do
  @moduledoc false

  defstruct [
    :agent_id,
    :runtime_id,
    :session_id,
    :session_dir,
    :workspace,
    :model,
    :system_prompt,
    :mcp_url,
    :mcp_token,
    auth: %{}
  ]

  @type t :: %__MODULE__{}

  def new(attrs) when is_map(attrs) do
    with {:ok, workspace} <- fetch_absolute(attrs, :workspace, :missing_workspace),
         {:ok, session_dir} <- fetch_absolute(attrs, :session_dir, :missing_session_dir),
         {:ok, session_id} <- fetch_string(attrs, :session_id, :missing_session_id),
         {:ok, runtime_id} <- fetch_string(attrs, :runtime_id, :missing_runtime_id),
         {:ok, agent_id} <- fetch_string(attrs, :agent_id, :missing_agent_id),
         {:ok, model} <- fetch_string(attrs, :model, :missing_runtime_model),
         {:ok, system_prompt} <- fetch_string(attrs, :system_prompt, :missing_system_prompt) do
      {:ok,
       %__MODULE__{
         agent_id: agent_id,
         runtime_id: runtime_id,
         session_id: session_id,
         session_dir: session_dir,
         workspace: workspace,
         model: model,
         system_prompt: system_prompt,
         mcp_url: Map.get(attrs, :mcp_url) || Map.get(attrs, "mcp_url"),
         mcp_token: Map.get(attrs, :mcp_token) || Map.get(attrs, "mcp_token"),
         auth: Map.get(attrs, :auth) || %{}
       }}
    else
      {:error, detail} -> {:error, %{reason: :capability_failed, detail: detail}}
    end
  end

  defp fetch_string(attrs, key, reason) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, reason}
    end
  end

  defp fetch_absolute(attrs, key, reason) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      value when is_binary(value) and Path.type(value) == :absolute -> {:ok, value}
      _ -> {:error, reason}
    end
  end
end
```

```elixir
# lib/prehen/agents/runtime/turn_envelope.ex
defmodule Prehen.Agents.Runtime.TurnEnvelope do
  @moduledoc false

  defstruct [:message_id, :parts, :user_text]

  @type t :: %__MODULE__{}

  def new(attrs) when is_map(attrs) do
    message_id = Map.get(attrs, :message_id) || Map.get(attrs, "message_id")
    parts = Map.get(attrs, :parts) || Map.get(attrs, "parts") || []

    case Enum.find_value(parts, fn
           %{type: "text", text: text} when is_binary(text) -> text
           %{"type" => "text", "text" => text} when is_binary(text) -> text
           _ -> nil
         end) do
      text when is_binary(message_id) and is_binary(text) ->
        {:ok, %__MODULE__{message_id: message_id, parts: parts, user_text: text}}

      _ ->
        {:error, %{reason: :contract_failed, detail: :missing_turn_text}}
    end
  end
end
```

- [ ] **Step 4: Re-run the shared-runtime unit tests**

Run:

```bash
mix test \
  test/prehen/agents/runtime/session_context_test.exs \
  test/prehen/agents/runtime/turn_envelope_test.exs \
  test/prehen/agents/runtime/control_message_test.exs
```

Expected:

- `PASS`

- [ ] **Step 5: Commit**

```bash
git add \
  lib/prehen/agents/runtime.ex \
  lib/prehen/agents/runtime/session_context.ex \
  lib/prehen/agents/runtime/turn_envelope.ex \
  lib/prehen/agents/runtime/control_message.ex \
  lib/prehen/agents/runtime/diagnostics.ex \
  lib/prehen/agents/session_config.ex \
  lib/prehen/agents/runtime_contract.ex \
  test/prehen/agents/runtime/session_context_test.exs \
  test/prehen/agents/runtime/turn_envelope_test.exs \
  test/prehen/agents/runtime/control_message_test.exs
git commit -m "refactor: introduce transport-neutral agent runtime contract"
```

## Task 2: Move the current `pi` flow behind the `stdio` transport adapter

**Files:**
- Create: `lib/prehen/agents/transports/stdio.ex`
- Create: `lib/prehen/agents/transports/stdio/binding_v1.ex`
- Create: `test/prehen/agents/transports/stdio_test.exs`
- Modify: `lib/prehen/agents/wrappers/pi_coding_agent.ex`
- Modify: `lib/prehen/agents/wrappers/pi_launch_contract.ex`
- Modify: `lib/prehen/agents/wrappers/pi_support_probe.ex`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
- Modify: `test/prehen/agents/wrappers/pi_launch_contract_test.exs`
- Modify: `test/prehen/agents/wrappers/pi_support_probe_test.exs`

- [ ] **Step 1: Write failing `stdio` transport tests**

```elixir
# test/prehen/agents/transports/stdio_test.exs
defmodule Prehen.Agents.Transports.StdioTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Transports.Stdio

  test "submits a turn through the stdio binding and emits canonical events" do
    context =
      struct(SessionContext,
        agent_id: "coder",
        runtime_id: "external_pi",
        session_id: "sess_stdio",
        session_dir: "/tmp/prehen/agents/coder/sessions",
        workspace: "/tmp/prehen/workspace",
        model: "openai/gpt-5",
        system_prompt: "SYSTEM"
      )

    turn = struct(TurnEnvelope, message_id: "msg_stdio", parts: [%{type: "text", text: "ping"}], user_text: "ping")

    assert {:ok, runtime} = Stdio.start_link(session_config: fake_session_config())
    assert {:ok, %{agent_session_id: _}} = Stdio.open_session(runtime, context)
    assert :ok = Stdio.submit_turn(runtime, turn)
    assert {:ok, %{"type" => "session.output.delta"}} = Stdio.recv_event(runtime, 1_000)
    assert {:ok, %{"type" => "session.output.completed"}} = Stdio.recv_event(runtime, 1_000)
  end
end
```

- [ ] **Step 2: Run the `stdio` transport tests and verify they fail**

Run:

```bash
mix test \
  test/prehen/agents/transports/stdio_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen/agents/wrappers/pi_launch_contract_test.exs \
  test/prehen/agents/wrappers/pi_support_probe_test.exs
```

Expected:

- `FAIL`
- `Prehen.Agents.Transports.Stdio` is undefined
- launch-contract tests still point at wrapper-owned orchestration

- [ ] **Step 3: Extract the `stdio` adapter and binding**

```elixir
# lib/prehen/agents/transports/stdio.ex
defmodule Prehen.Agents.Transports.Stdio do
  @moduledoc false

  use GenServer

  @behaviour Prehen.Agents.Runtime

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Wrappers.PiJsonV1
  alias Prehen.Agents.Transports.Stdio.BindingV1

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def open_session(runtime, %SessionContext{} = context),
    do: GenServer.call(runtime, {:open_session, context})

  def submit_turn(runtime, %TurnEnvelope{} = envelope),
    do: GenServer.call(runtime, {:submit_turn, envelope})

  def send_control(runtime, %ControlMessage{} = message),
    do: GenServer.call(runtime, {:send_control, message})

  def recv_event(runtime, timeout),
    do: GenServer.call(runtime, {:recv_event, timeout}, timeout + 300)

  def support_check(%SessionContext{} = context),
    do: BindingV1.support_check(context)
end
```

```elixir
# lib/prehen/agents/transports/stdio/binding_v1.ex
defmodule Prehen.Agents.Transports.Stdio.BindingV1 do
  @moduledoc false

  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Wrappers.PiLaunchContract
  alias Prehen.Agents.Wrappers.PiSupportProbe

  def build_launch(%SessionContext{} = context) do
    PiLaunchContract.build_from_runtime_context(context)
  end

  def support_check(%SessionContext{} = context) do
    with {:ok, launch} <- build_launch(context) do
      PiSupportProbe.run(launch)
    end
  end
end
```

```elixir
# lib/prehen/agents/wrappers/pi_coding_agent.ex
defmodule Prehen.Agents.Wrappers.PiCodingAgent do
  @moduledoc false

  alias Prehen.Agents.Transports.Stdio

  defdelegate start_link(opts), to: Stdio
  defdelegate open_session(runtime, context), to: Stdio
  defdelegate send_message(runtime, envelope), to: Stdio, as: :submit_turn
  defdelegate send_control(runtime, message), to: Stdio
  defdelegate recv_event(runtime, timeout \\ 5_000), to: Stdio
  defdelegate support_check(context), to: Stdio
  defdelegate stop(runtime), to: Stdio
end
```

- [ ] **Step 4: Re-run the `stdio` transport and wrapper tests**

Run:

```bash
mix test \
  test/prehen/agents/transports/stdio_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen/agents/wrappers/pi_launch_contract_test.exs \
  test/prehen/agents/wrappers/pi_support_probe_test.exs \
  test/prehen/agents/wrappers/pi_json_v1_test.exs \
  test/prehen/agents/wrappers/pi_json_v1_contract_test.exs
```

Expected:

- `PASS`
- no behavior change in `pi-json-v1` parsing
- transport-specific assertions now pass through `Stdio`

- [ ] **Step 5: Commit**

```bash
git add \
  lib/prehen/agents/transports/stdio.ex \
  lib/prehen/agents/transports/stdio/binding_v1.ex \
  lib/prehen/agents/wrappers/pi_coding_agent.ex \
  lib/prehen/agents/wrappers/pi_launch_contract.ex \
  lib/prehen/agents/wrappers/pi_support_probe.ex \
  test/prehen/agents/transports/stdio_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen/agents/wrappers/pi_launch_contract_test.exs \
  test/prehen/agents/wrappers/pi_support_probe_test.exs
git commit -m "refactor: move pi runtime behind stdio transport"
```

## Task 3: Add the Rustler-backed NIF transport scaffold

**Files:**
- Create: `lib/prehen/agents/transports/nif.ex`
- Create: `lib/prehen/agents/transports/nif/native.ex`
- Create: `test/prehen/agents/transports/nif_test.exs`
- Create: `native/agent/src/lib.rs`
- Create: `native/agent/src/runtime.rs`
- Create: `native/agent/src/events.rs`
- Modify: `mix.exs`
- Modify: `native/agent/Cargo.toml`

- [ ] **Step 1: Write failing NIF adapter tests**

```elixir
# test/prehen/agents/transports/nif_test.exs
defmodule Prehen.Agents.Transports.NifTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Transports.Nif

  test "returns a structured unavailable diagnostic when the native module is not loaded" do
    context =
      struct(SessionContext,
        agent_id: "coder",
        runtime_id: "builtin_nif",
        session_id: "sess_nif",
        session_dir: "/tmp/prehen/agents/coder/sessions",
        workspace: "/tmp/prehen/workspace",
        model: "openai/gpt-5",
        system_prompt: "SYSTEM"
      )

    assert {:error, %{reason: :transport_unavailable, transport: :nif}} =
             Nif.support_check(context)
  end

  test "maps native events into canonical session events" do
    assert {:ok, runtime} = Nif.start_link(test_mode: :stub)

    assert {:ok, %{agent_session_id: _agent_session_id}} =
             Nif.open_session(runtime, struct(SessionContext,
               agent_id: "coder",
               runtime_id: "builtin_nif",
               session_id: "sess_nif",
               session_dir: "/tmp/prehen/agents/coder/sessions",
               workspace: "/tmp/prehen/workspace",
               model: "openai/gpt-5",
               system_prompt: "SYSTEM"
             ))

    assert :ok =
             Nif.submit_turn(runtime, struct(TurnEnvelope,
               message_id: "msg_nif",
               parts: [%{type: "text", text: "ping"}],
               user_text: "ping"
             ))

    assert {:ok, %{"type" => "session.output.delta"}} = Nif.recv_event(runtime, 1_000)
    assert {:ok, %{"type" => "session.output.completed"}} = Nif.recv_event(runtime, 1_000)
  end
end
```

- [ ] **Step 2: Run the NIF tests and verify they fail**

Run:

```bash
mix test test/prehen/agents/transports/nif_test.exs
```

Expected:

- `FAIL`
- `Prehen.Agents.Transports.Nif` is undefined
- no Rustler dependency is present yet

- [ ] **Step 3: Add Rustler and the native adapter scaffold**

```elixir
# mix.exs
defp deps do
  [
    {:rustler, "~> 0.37"},
    {:jason, "~> 1.4"},
    {:yaml_elixir, "~> 2.11"},
    {:req_llm, github: "agentjido/req_llm"},
    {:req, "~> 0.5"},
    {:phoenix, "~> 1.8"},
    {:phoenix_pubsub, "~> 2.2"},
    {:bandit, "~> 1.0"},
    {:cors_plug, "~> 3.0"},
    {:bypass, "~> 2.1", only: :test}
  ]
end
```

```elixir
# lib/prehen/agents/transports/nif/native.ex
defmodule Prehen.Agents.Transports.Nif.Native do
  @moduledoc false

  use Rustler, otp_app: :prehen, crate: "prehen_agent"

  def open_runtime(_context), do: :erlang.nif_error(:nif_not_loaded)
  def submit_turn(_handle, _turn), do: :erlang.nif_error(:nif_not_loaded)
  def send_control(_handle, _message), do: :erlang.nif_error(:nif_not_loaded)
  def recv_event(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def close_runtime(_handle), do: :erlang.nif_error(:nif_not_loaded)
end
```

```rust
// native/agent/src/lib.rs
use rustler::{Atom, Env, ResourceArc, Term};

mod events;
mod runtime;

rustler::init!(
    "Elixir.Prehen.Agents.Transports.Nif.Native",
    [
        runtime::open_runtime,
        runtime::submit_turn,
        runtime::send_control,
        runtime::recv_event,
        runtime::close_runtime
    ]
);
```

```toml
# native/agent/Cargo.toml
[package]
name = "prehen-agent"
version = "0.1.0"
edition = "2024"

[lib]
name = "prehen_agent"
path = "src/lib.rs"
crate-type = ["cdylib"]

[dependencies]
rustler = "0.37"
serde = { version = "1", features = ["derive"] }
serde_json = "1"
```

- [ ] **Step 4: Re-run the NIF tests**

Run:

```bash
mix test test/prehen/agents/transports/nif_test.exs
```

Expected:

- `PASS`
- tests either use the stub adapter path or receive structured `:transport_unavailable` diagnostics when the native library is not yet built

- [ ] **Step 5: Commit**

```bash
git add \
  mix.exs \
  lib/prehen/agents/transports/nif.ex \
  lib/prehen/agents/transports/nif/native.ex \
  test/prehen/agents/transports/nif_test.exs \
  native/agent/Cargo.toml \
  native/agent/src/lib.rs \
  native/agent/src/runtime.rs \
  native/agent/src/events.rs
git commit -m "feat: scaffold nif-backed agent transport"
```

## Task 4: Make runtime selection transport-aware and switch the built-in default to NIF

**Files:**
- Modify: `lib/prehen/agents/implementation.ex`
- Modify: `lib/prehen/agents/registry.ex`
- Modify: `lib/prehen/agents/wrapper.ex`
- Modify: `lib/prehen/agents/session_config.ex`
- Modify: `README.md`
- Create: `test/prehen/agents/runtime_contract_shared_test.exs`
- Modify: `test/prehen/agents/registry_test.exs`

- [ ] **Step 1: Write failing transport-selection tests**

```elixir
# test/prehen/agents/registry_test.exs
test "prefers built-in nif implementations for default profiles" do
  implementation =
    %Prehen.Agents.Implementation{
      name: "builtin_agent",
      transport: :nif,
      wrapper: Prehen.Agents.Transports.Nif
    }

  profile = %Prehen.Agents.Profile{
    name: "coder",
    implementation: "builtin_agent",
    default_provider: "openai",
    default_model: "gpt-5"
  }

  assert [%{name: "coder"}] =
           start_registry!(profiles: [profile], implementations: [implementation]) |> Prehen.Agents.Registry.all()
end
```

```elixir
# test/prehen/agents/runtime_contract_shared_test.exs
defmodule Prehen.Agents.RuntimeContractSharedTest do
  use ExUnit.Case, async: false

  @transports [
    {Prehen.Agents.Transports.Stdio, :stdio},
    {Prehen.Agents.Transports.Nif, :nif}
  ]

  test "both transports satisfy the shared runtime contract" do
    for {module, _transport} <- @transports do
      assert function_exported?(module, :open_session, 2)
      assert function_exported?(module, :submit_turn, 2)
      assert function_exported?(module, :send_control, 2)
      assert function_exported?(module, :recv_event, 2)
    end
  end
end
```

- [ ] **Step 2: Run the registry and shared-contract tests and verify they fail**

Run:

```bash
mix test test/prehen/agents/registry_test.exs test/prehen/agents/runtime_contract_shared_test.exs
```

Expected:

- `FAIL`
- `Implementation` does not carry `transport`
- registry still assumes process-style launch metadata

- [ ] **Step 3: Extend implementation metadata and adapter resolution**

```elixir
# lib/prehen/agents/implementation.ex
defmodule Prehen.Agents.Implementation do
  @moduledoc false

  @enforce_keys [:name, :transport, :wrapper]
  defstruct [:name, :transport, :wrapper, :command, args: [], env: %{}, opts: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          transport: :stdio | :nif,
          wrapper: atom(),
          command: String.t() | nil,
          args: [String.t()],
          env: map(),
          opts: map()
        }
end
```

```elixir
# lib/prehen/agents/registry.ex
defp support_check_session_config(%Profile{} = profile, %Implementation{} = implementation, llm_catalog, llm_catalog_status, prehen_home) do
  with {:ok, profile_environment} <- ProfileEnvironment.load(profile, prehen_home: prehen_home),
       {:ok, %SessionConfig{} = base_session_config} <- Config.resolve_session_config(%{
         agent_profiles: [profile],
         agent_implementations: [implementation],
         llm_catalog: llm_catalog,
         llm_catalog_status: llm_catalog_status,
         prehen_home: prehen_home
       }, []) do
    {:ok,
     %SessionConfig{
       base_session_config
       | workspace: profile_environment.workspace_dir,
         profile_dir: profile_environment.profile_dir,
         runtime_id: implementation.name,
         transport: implementation.transport
     }}
  end
end
```

```markdown
# README.md
## Agent runtimes

- Built-in default runtime: `nif`
- Optional external runtime: `stdio` compatible agent binary

Example external runtime:

```yaml
runtimes:
  pi:
    command: "/path/to/pi"
    env:
      RUST_LOG: "debug"
```
```

- [ ] **Step 4: Re-run runtime selection and registry tests**

Run:

```bash
mix test \
  test/prehen/agents/registry_test.exs \
  test/prehen/agents/runtime_contract_shared_test.exs \
  test/prehen/agents/runtime_contract_test.exs
```

Expected:

- `PASS`
- built-in profiles can target `:nif`
- external `pi` still resolves through `:stdio`

- [ ] **Step 5: Commit**

```bash
git add \
  lib/prehen/agents/implementation.ex \
  lib/prehen/agents/registry.ex \
  lib/prehen/agents/wrapper.ex \
  lib/prehen/agents/session_config.ex \
  README.md \
  test/prehen/agents/registry_test.exs \
  test/prehen/agents/runtime_contract_shared_test.exs
git commit -m "refactor: select agent runtimes by transport"
```

## Task 5: Verify end-to-end behavior and align design docs

**Files:**
- Modify: `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
- Modify: `docs/superpowers/specs/2026-04-08-agent-runtime-launch-contract-and-diagnostics-design.md`
- Modify: `test/prehen/integration/pi_support_check_smoke_test.exs`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
- Modify: `test/prehen_web/channels/session_channel_test.exs`

- [ ] **Step 1: Write the failing end-to-end transport parity assertions**

```elixir
# test/prehen_web/channels/session_channel_test.exs
test "live session events remain transport-neutral for stdio and nif runtimes" do
  assert Enum.sort(["session.output.completed", "session.output.delta"]) ==
           Enum.sort(collect_runtime_event_types(:stdio))

  assert Enum.sort(["session.output.completed", "session.output.delta"]) ==
           Enum.sort(collect_runtime_event_types(:nif))
end
```

- [ ] **Step 2: Run the focused integration and channel tests and verify they fail**

Run:

```bash
mix test \
  test/prehen/integration/pi_support_check_smoke_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen_web/channels/session_channel_test.exs
```

Expected:

- `FAIL`
- shared transport-neutral helpers are not wired through all runtime paths yet

- [ ] **Step 3: Align docs and transport-neutral event verification**

```markdown
# docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md
## Implementation note

This document remains the current `stdio` runtime binding baseline.
Transport-neutral runtime semantics now live in:

- `docs/superpowers/specs/2026-04-08-agent-runtime-transport-architecture-design.md`
```

```markdown
# docs/superpowers/specs/2026-04-08-agent-runtime-launch-contract-and-diagnostics-design.md
## Implementation note

This document is scoped to process-backed `stdio` runtimes.
It does not define the `nif` transport boundary.
```

- [ ] **Step 4: Run the final targeted regression suite**

Run:

```bash
mix test \
  test/prehen/agents/runtime/session_context_test.exs \
  test/prehen/agents/runtime/turn_envelope_test.exs \
  test/prehen/agents/runtime/control_message_test.exs \
  test/prehen/agents/runtime_contract_test.exs \
  test/prehen/agents/runtime_contract_shared_test.exs \
  test/prehen/agents/transports/stdio_test.exs \
  test/prehen/agents/transports/nif_test.exs \
  test/prehen/agents/wrappers/pi_json_v1_test.exs \
  test/prehen/agents/wrappers/pi_json_v1_contract_test.exs \
  test/prehen/agents/wrappers/pi_launch_contract_test.exs \
  test/prehen/agents/wrappers/pi_support_probe_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen/agents/registry_test.exs \
  test/prehen/integration/pi_support_check_smoke_test.exs \
  test/prehen_web/channels/session_channel_test.exs
```

Expected:

- `PASS`
- no regression in `pi-json-v1` compatibility
- identical canonical event surface across `stdio` and `nif`

- [ ] **Step 5: Commit**

```bash
git add \
  docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md \
  docs/superpowers/specs/2026-04-08-agent-runtime-launch-contract-and-diagnostics-design.md \
  test/prehen/integration/pi_support_check_smoke_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen_web/channels/session_channel_test.exs
git commit -m "test: verify transport-neutral agent runtime behavior"
```

## Self-Review

### Spec coverage

- shared runtime abstraction: Task 1
- `stdio` as adapter detail: Task 2
- `nif` as default-capable built-in path: Tasks 3 and 4
- transport-neutral diagnostics and canonical events: Tasks 1, 3, and 5
- `pi-json-v1` retained as `stdio` compatibility target: Tasks 2 and 5

No major spec gaps remain for the groundwork slice.

### Placeholder scan

- no `TODO` or `TBD` placeholders remain
- each task names exact files and exact commands
- each code-writing step includes concrete code

### Type consistency

- shared runtime structs use `SessionContext`, `TurnEnvelope`, and `ControlMessage` consistently across tasks
- transport names remain `:stdio` and `:nif`
- the built-in runtime id example remains `builtin_nif`

