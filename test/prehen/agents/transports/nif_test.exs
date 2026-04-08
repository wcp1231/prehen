defmodule Prehen.Agents.Transports.NifTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Transports.Nif
  alias __MODULE__.NativeStub

  setup do
    NativeStub.ensure_table()
    :ok
  end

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

  test "open_session JSON-encodes config and sends into native open" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})
    assert {:ok, %{status: :connected}} = Nif.open_session(runtime, session_context())

    config_json = NativeStub.last_open_json(runtime)
    assert is_binary(config_json)

    config = Jason.decode!(config_json)
    assert config["session_id"] == "sess_nif_stub"
    assert config["session_dir"] =~ "prehen_nif_session_dir"
    assert config["workspace"] =~ "prehen_nif_workspace"
    assert config["model"] == "nif_stub"
    assert config["system_prompt"] == "You are Prehen coder."
    assert config["api_key"] == "prehen-local-gateway"

    assert is_binary(config["base_url"])
    assert String.starts_with?(config["base_url"], "http://127.0.0.1:")
    assert String.ends_with?(config["base_url"], "/llm/openai/v1")

    assert config["mcp_url"] == nil
    assert config["mcp_token"] == nil

    assert :ok = Nif.stop(runtime)
  end

  test "open_session persists host_session and abort_turn uses it" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})
    assert {:ok, %{status: :connected}} = Nif.open_session(runtime, session_context())

    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert 42 == NativeStub.last_abort_session(runtime)

    assert :ok = Nif.stop(runtime)
  end

  test "terminate closes stored session" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})
    assert {:ok, %{status: :connected}} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.stop(runtime)

    assert 42 == NativeStub.last_close_session(runtime)
  end

  test "open_session rejects when host_session already stored" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})
    assert {:ok, %{status: :connected}} = Nif.open_session(runtime, session_context())
    assert {:error, :session_already_open} = Nif.open_session(runtime, session_context())

    assert :ok = Nif.stop(runtime)
  end

  test "map-shaped native reply returns stable success without leaking host_session" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, %{host_session: 42, extra: "value"}})
    assert {:ok, %{status: :connected}} = Nif.open_session(runtime, session_context())
    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert 42 == NativeStub.last_abort_session(runtime)
    assert :ok = Nif.stop(runtime)
  end

  test "native reply with invalid host_session id fails and state stays closed" do
    for invalid <- [0, -1, 18_446_744_073_709_551_616] do
      assert {:ok, runtime} =
               Nif.start_link(session_context: session_context(), native_module: NativeStub)

      NativeStub.set_open_reply(runtime, {:ok, invalid})
      assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
      assert {:error, :session_not_open} = Nif.abort_turn(runtime)
      assert nil == NativeStub.last_close_session(runtime)

      assert :ok = Nif.stop(runtime)
    end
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

  defmodule NativeStub do
    @table :prehen_nif_task3_native_stub

    def ensure_table do
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :public, :set])
        _ -> :ok
      end
    end

    def set_open_reply(runtime, reply) do
      ensure_table()
      :ets.insert(@table, {{runtime, :open_reply}, reply})
    end

    def open_session(config_json) when is_binary(config_json) do
      ensure_table()
      runtime = self()
      :ets.insert(@table, {{runtime, :last_open_json}, config_json})

      case :ets.lookup(@table, {runtime, :open_reply}) do
        [{{^runtime, :open_reply}, reply}] -> reply
        _ -> {:ok, 42}
      end
    end

    def register_notifier(_host_session, _owner_pid, _session_token), do: :ok
    def send_message(_host_session, _request_json), do: :ok
    def drain_events(_host_session), do: {:ok, "[]"}

    def abort(host_session) do
      ensure_table()
      :ets.insert(@table, {{self(), :last_abort}, host_session})
      {:error, :transport_unavailable}
    end

    def close_session(host_session) do
      ensure_table()
      :ets.insert(@table, {{self(), :last_close}, host_session})
      :ok
    end

    def last_open_json(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :last_open_json}) do
        [{{^runtime, :last_open_json}, json}] -> json
        _ -> nil
      end
    end

    def last_abort_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :last_abort}) do
        [{{^runtime, :last_abort}, session}] -> session
        _ -> nil
      end
    end

    def last_close_session(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :last_close}) do
        [{{^runtime, :last_close}, session}] -> session
        _ -> nil
      end
    end
  end
end
