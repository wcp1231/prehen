defmodule Prehen.Agents.Transports.NifTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Transports.Nif

  setup do
    Prehen.Agents.Transports.NifTest.NativeStub.ensure_table()
    :ok
  end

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

  test "open_session persists host_session and abort_turn uses it" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.NativeStub
             )

    assert {:ok, %{status: :connected}} =
             Nif.open_session(runtime, session_context())

    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert 42 ==
             Prehen.Agents.Transports.NifTest.NativeStub.last_abort_session(runtime)

    Prehen.Agents.Transports.NifTest.NativeStub.reset(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "open_session rejects when host_session already stored" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.NativeStub
             )

    assert {:ok, %{status: :connected}} =
             Nif.open_session(runtime, session_context())

    assert {:error, :session_already_open} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert 42 ==
             Prehen.Agents.Transports.NifTest.NativeStub.last_abort_session(runtime)

    Prehen.Agents.Transports.NifTest.NativeStub.reset(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "map-shaped native reply returns stable success without leaking host_session" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.MapHostSessionStub
             )

    assert {:ok, %{status: :connected}} =
             Nif.open_session(runtime, session_context())

    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert 42 ==
             Prehen.Agents.Transports.NifTest.MapHostSessionStub.last_abort_session(runtime)

    Prehen.Agents.Transports.NifTest.MapHostSessionStub.reset(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "native reply with zero host_session id fails" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.ZeroHostSessionStub
             )

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert nil ==
             Prehen.Agents.Transports.NifTest.ZeroHostSessionStub.last_abort_session(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "native reply with negative host_session id fails" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.NegativeHostSessionStub
             )

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert nil ==
             Prehen.Agents.Transports.NifTest.NegativeHostSessionStub.last_abort_session(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "native reply with overflow host_session id fails" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.OverflowHostSessionStub
             )

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert nil ==
             Prehen.Agents.Transports.NifTest.OverflowHostSessionStub.last_abort_session(runtime)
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

  test "malformed native open reply with nil payload fails and state stays closed" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.MalformedNativeStub
             )

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert nil ==
             Prehen.Agents.Transports.NifTest.MalformedNativeStub.last_abort_session(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "malformed native open reply with scalar payload fails and state stays closed" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.MalformedNativeScalarStub
             )

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert nil ==
             Prehen.Agents.Transports.NifTest.MalformedNativeScalarStub.last_abort_session(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "malformed native open reply with unexpected map fails and state stays closed" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: Prehen.Agents.Transports.NifTest.MalformedNativeMapStub
             )

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert nil ==
             Prehen.Agents.Transports.NifTest.MalformedNativeMapStub.last_abort_session(runtime)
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

  defmodule NativeStub do
    @table :prehen_nif_test_native_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, 42}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end

  defmodule MapHostSessionStub do
    @table :prehen_nif_test_map_host_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, %{host_session: 42, extra: "value"}}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end

  defmodule ZeroHostSessionStub do
    @table :prehen_nif_test_zero_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, 0}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end

  defmodule NegativeHostSessionStub do
    @table :prehen_nif_test_negative_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, -1}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end

  defmodule OverflowHostSessionStub do
    @table :prehen_nif_test_overflow_stub
    @host_session_max 18_446_744_073_709_551_615

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, @host_session_max + 1}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end

  defmodule MalformedNativeStub do
    @table :prehen_nif_test_malformed_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, nil}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end

  defmodule MalformedNativeScalarStub do
    @table :prehen_nif_test_malformed_scalar_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, :unexpected}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end

  defmodule MalformedNativeMapStub do
    @table :prehen_nif_test_malformed_map_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def open_session(_), do: {:ok, %{unexpected: :value}}
    def submit_turn(_), do: {:error, :transport_unavailable}
    def send_control(_), do: {:error, :transport_unavailable}
    def recv_event(_), do: {:error, :transport_unavailable}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {self(), host_session})

      {:error, :transport_unavailable}
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, runtime) do
        [{^runtime, session}] -> session
        _ -> nil
      end
    end

    def reset(runtime) do
      ensure_table()
      :ets.delete(@table, runtime)
    end
  end
end
