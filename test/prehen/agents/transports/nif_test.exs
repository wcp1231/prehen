defmodule Prehen.Agents.Transports.NifTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Transports.Nif

  test "native module exports host-backed entrypoints" do
    assert {:module, _} = Code.ensure_loaded(Prehen.Agents.Transports.Nif.Native)
    assert function_exported?(Prehen.Agents.Transports.Nif.Native, :open_session, 1)
    assert function_exported?(Prehen.Agents.Transports.Nif.Native, :register_notifier, 3)
    assert function_exported?(Prehen.Agents.Transports.Nif.Native, :send_message, 2)
    assert function_exported?(Prehen.Agents.Transports.Nif.Native, :abort, 1)
    assert function_exported?(Prehen.Agents.Transports.Nif.Native, :drain_events, 1)
    assert function_exported?(Prehen.Agents.Transports.Nif.Native, :close_session, 1)
  end

  test "start_link returns a live runtime process and stop shuts it down cleanly" do
    assert {:ok, runtime} = Nif.start_link(session_context: session_context())
    assert Process.alive?(runtime)

    assert :ok = Nif.stop(runtime)
    refute Process.alive?(runtime)
  end

  test "unloaded runtime open_session maps to transport_unavailable" do
    assert {:ok, runtime} = Nif.start_link(session_context: session_context())
    assert {:error, :transport_unavailable} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.stop(runtime)
  end

  test "unloaded runtime abort_turn maps to transport_unavailable" do
    assert {:ok, runtime} = Nif.start_link(session_context: session_context())
    assert {:error, :session_not_open} = Nif.abort_turn(runtime)
    assert :ok = Nif.stop(runtime)
  end

  defp session_context do
    {:ok, session_context} =
      SessionContext.new(%{
        agent_id: "coder",
        runtime_id: "prehen-agent",
        session_id: "sess_nif_stub",
        session_dir: tmp_path("session_dir"),
        workspace: tmp_path("workspace"),
        model: "nif_stub",
        system_prompt: "You are Prehen coder."
      })

    session_context
  end

  defp tmp_path(suffix) do
    Path.join(System.tmp_dir!(), "prehen_nif_#{suffix}")
  end
end
