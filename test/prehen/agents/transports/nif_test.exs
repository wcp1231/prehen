defmodule Prehen.Agents.Transports.NifTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Transports.Nif

  test "start_link returns a live runtime process and stop shuts it down cleanly" do
    assert {:ok, runtime} = Nif.start_link(session_context: session_context())
    assert Process.alive?(runtime)

    assert :ok = Nif.stop(runtime)
    refute Process.alive?(runtime)
  end

  test "unloaded runtime abort_turn maps to transport_unavailable" do
    assert {:ok, runtime} = Nif.start_link(session_context: session_context())

    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)

    assert :ok = Nif.stop(runtime)
  end

  test "unloaded runtime calls map to transport_unavailable" do
    assert {:ok, runtime} = Nif.start_link(session_context: session_context())

    assert {:error, :transport_unavailable} = Nif.open_session(runtime, session_context())

    assert {:ok, turn_envelope} = TurnEnvelope.new(turn_envelope_attrs())
    assert {:error, :transport_unavailable} = Nif.submit_turn(runtime, turn_envelope)

    assert {:ok, control_message} = ControlMessage.new(control_message_attrs())
    assert {:error, :transport_unavailable} = Nif.send_control(runtime, control_message)

    assert {:error, :transport_unavailable} = Nif.recv_event(runtime, 10)
    assert {:error, :transport_unavailable} = Nif.support_check(session_context())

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

  defp turn_envelope_attrs do
    %{
      message_id: "msg_nif_stub",
      parts: [%{type: "text", text: "ping"}]
    }
  end

  defp control_message_attrs do
    %{kind: :steer, text: "stop"}
  end

  defp tmp_path(suffix) do
    Path.join(System.tmp_dir!(), "prehen_nif_#{suffix}")
  end
end
