defmodule Prehen.Agents.Transports.NifTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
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

  test "open_session JSON-encodes config and registers notifier" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Nif.open_session(runtime, session_context())

    assert is_binary(agent_session_id)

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

    assert {42, ^runtime, session_token} = NativeStub.last_register_notifier(runtime)
    assert is_integer(session_token)

    assert :ok = Nif.stop(runtime)
  end

  test "open_session persists host_session and abort_turn uses it" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})

    assert {:ok, %{agent_session_id: _agent_session_id}} =
             Nif.open_session(runtime, session_context())

    assert {:error, :transport_unavailable} = Nif.abort_turn(runtime)
    assert 42 == NativeStub.last_abort_session(runtime)

    assert :ok = Nif.stop(runtime)
  end

  test "terminate closes stored session" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})

    assert {:ok, %{agent_session_id: _agent_session_id}} =
             Nif.open_session(runtime, session_context())

    assert :ok = Nif.stop(runtime)

    assert 42 == NativeStub.last_close_session(runtime)
  end

  test "open_session rejects when host_session already stored" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})

    assert {:ok, %{agent_session_id: _agent_session_id}} =
             Nif.open_session(runtime, session_context())

    assert {:error, :session_already_open} = Nif.open_session(runtime, session_context())

    assert :ok = Nif.stop(runtime)
  end

  test "map-shaped native reply returns stable success without leaking host_session" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, %{host_session: 42, extra: "value"}})

    assert {:ok, %{agent_session_id: _agent_session_id}} =
             Nif.open_session(runtime, session_context())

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

  test "open_session normalizes unexpected native returns into contract_failed" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, :unexpected_native_term)

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.stop(runtime)
  end

  test "open_session maps unexpected register_notifier reply into contract_failed" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 46})
    NativeStub.set_register_reply(runtime, :boom)

    assert {:error, :contract_failed} = Nif.open_session(runtime, session_context())

    assert {:error, :session_not_open} =
             Nif.submit_turn(runtime, turn_envelope("msg_after_failed_open"))

    assert :ok = Nif.stop(runtime)
  end

  test "recv_event drains queued events after notifier wake-up" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               poll_interval_ms: 1_000
             )

    NativeStub.set_open_reply(runtime, {:ok, 41})
    NativeStub.set_drain_batches(runtime, [[], [agent_end_event()]])

    assert {:ok, _} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_notifier"))

    task = Task.async(fn -> Nif.recv_event(runtime, 200) end)
    {host_session, _owner, session_token} = NativeStub.last_register_notifier(runtime)
    send(runtime, {:prehen_nif, session_token, host_session})

    assert {:ok, %{"type" => "session.output.completed"}} = Task.await(task, 500)

    assert :ok = Nif.stop(runtime)
  end

  test "send_control routes steer and follow_up through host send_message delivery modes" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 44})
    assert {:ok, _} = Nif.open_session(runtime, session_context())

    assert {:ok, steer} = ControlMessage.new(%{kind: :steer, text: "stay focused"})
    assert :ok = Nif.send_control(runtime, steer)

    assert {:ok, follow_up} = ControlMessage.new(%{kind: :follow_up, text: "continue"})
    assert :ok = Nif.send_control(runtime, follow_up)

    [first, second] = NativeStub.sent_messages(runtime)
    assert %{"delivery_mode" => "steer", "message" => "stay focused"} = Jason.decode!(first)
    assert %{"delivery_mode" => "follow_up", "message" => "continue"} = Jason.decode!(second)

    assert :ok = Nif.stop(runtime)
  end

  test "submit_turn and send_control normalize unexpected native send_message returns" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 49})
    assert {:ok, _} = Nif.open_session(runtime, session_context())

    NativeStub.set_send_reply(runtime, :weird_send_reply)
    assert {:error, :contract_failed} = Nif.submit_turn(runtime, turn_envelope("msg_bad_submit"))

    assert {:ok, steer} = ControlMessage.new(%{kind: :steer, text: "stay focused"})
    assert {:error, :contract_failed} = Nif.send_control(runtime, steer)

    assert :ok = Nif.stop(runtime)
  end

  test "polling fallback drains events when notifier is missed" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               poll_interval_ms: 10
             )

    NativeStub.set_open_reply(runtime, {:ok, 45})
    NativeStub.set_drain_batches(runtime, [[], [agent_end_event()]])

    assert {:ok, _} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_poll"))

    assert {:ok, %{"type" => "session.output.completed"}} = Nif.recv_event(runtime, 200)

    assert :ok = Nif.stop(runtime)
  end

  test "drain failure without a waiter clears the running state" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               poll_interval_ms: 10
             )

    NativeStub.set_open_reply(runtime, {:ok, 47})
    assert {:ok, _} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_running_1"))

    NativeStub.set_drain_replies(runtime, [{:error, :transport_unavailable}])
    {host_session, _owner, session_token} = NativeStub.last_register_notifier(runtime)
    send(runtime, {:prehen_nif, session_token, host_session})
    Process.sleep(20)

    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_running_2"))

    assert :ok = Nif.stop(runtime)
  end

  test "submit_turn clears stale queued events from a prior completed run" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               poll_interval_ms: 10
             )

    NativeStub.set_open_reply(runtime, {:ok, 48})
    assert {:ok, _} = Nif.open_session(runtime, session_context())

    NativeStub.set_drain_batches(runtime, [
      [
        %{
          "type" => "message_update",
          "message" => %{"role" => "assistant", "content" => []},
          "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "first"}
        },
        %{"type" => "agent_end", "messages" => []}
      ]
    ])

    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_stale_1"))

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_stale_1", "text" => "first"}
            }} = Nif.recv_event(runtime, 200)

    NativeStub.set_drain_batches(runtime, [
      [
        %{
          "type" => "message_update",
          "message" => %{"role" => "assistant", "content" => []},
          "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "second"}
        },
        %{"type" => "agent_end", "messages" => []}
      ]
    ])

    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_stale_2"))

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_stale_2", "text" => "second"}
            }} = Nif.recv_event(runtime, 200)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_stale_2"}
            }} = Nif.recv_event(runtime, 200)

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

  defp turn_envelope(message_id) do
    {:ok, envelope} =
      TurnEnvelope.new(%{
        message_id: message_id,
        parts: [%{type: "text", text: "ping"}]
      })

    envelope
  end

  defp agent_end_event do
    %{
      "type" => "agent_end",
      "messages" => [
        %{
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "done"}]
        }
      ]
    }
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

      reply =
        case :ets.lookup(@table, {runtime, :open_reply}) do
          [{{^runtime, :open_reply}, reply}] -> reply
          _ -> {:ok, 42}
        end

      case reply do
        {:ok, %{host_session: host_session}} when is_integer(host_session) ->
          :ets.insert(@table, {{host_session, :runtime}, runtime})

        {:ok, host_session} when is_integer(host_session) ->
          :ets.insert(@table, {{host_session, :runtime}, runtime})

        _ ->
          :ok
      end

      reply
    end

    def register_notifier(host_session, owner_pid, session_token) do
      ensure_table()
      :ets.insert(@table, {{self(), :last_register}, {host_session, owner_pid, session_token}})

      case :ets.lookup(@table, {self(), :register_reply}) do
        [{{_runtime, :register_reply}, reply}] -> reply
        _ -> :ok
      end
    end

    def send_message(_host_session, request_json) when is_binary(request_json) do
      ensure_table()
      runtime = self()
      current = sent_messages(runtime)
      :ets.insert(@table, {{runtime, :sent_messages}, current ++ [request_json]})

      case :ets.lookup(@table, {runtime, :send_reply}) do
        [{{^runtime, :send_reply}, reply}] -> reply
        _ -> :ok
      end
    end

    def drain_events(host_session) do
      ensure_table()

      runtime =
        case :ets.lookup(@table, {host_session, :runtime}) do
          [{{^host_session, :runtime}, runtime}] -> runtime
          _ -> self()
        end

      case :ets.lookup(@table, {runtime, :drain_replies}) do
        [{{^runtime, :drain_replies}, [reply | rest]}] ->
          :ets.insert(@table, {{runtime, :drain_replies}, rest})
          reply

        _ ->
          drain_events_batch(runtime)
      end
    end

    defp drain_events_batch(runtime) do
      ensure_table()

      batches = drain_batches(runtime)

      {batch, rest} =
        case batches do
          [first | remaining] -> {first, remaining}
          _ -> {[], []}
        end

      :ets.insert(@table, {{runtime, :drain_batches}, rest})
      {:ok, Jason.encode!(batch)}
    end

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

    def set_drain_batches(runtime, batches) when is_list(batches) do
      ensure_table()
      :ets.insert(@table, {{runtime, :drain_batches}, batches})
    end

    def set_drain_replies(runtime, replies) when is_list(replies) do
      ensure_table()
      :ets.insert(@table, {{runtime, :drain_replies}, replies})
    end

    def set_register_reply(runtime, reply) do
      ensure_table()
      :ets.insert(@table, {{runtime, :register_reply}, reply})
    end

    def set_send_reply(runtime, reply) do
      ensure_table()
      :ets.insert(@table, {{runtime, :send_reply}, reply})
    end

    def drain_batches(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :drain_batches}) do
        [{{^runtime, :drain_batches}, batches}] -> batches
        _ -> []
      end
    end

    def sent_messages(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :sent_messages}) do
        [{{^runtime, :sent_messages}, messages}] -> messages
        _ -> []
      end
    end

    def last_register_notifier(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :last_register}) do
        [{{^runtime, :last_register}, payload}] -> payload
        _ -> nil
      end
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
