defmodule Prehen.Agents.Transports.NifTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Transports.Nif
  alias __MODULE__.NativeStub

  setup do
    NativeStub.ensure_table()
    NativeStub.reset()
    :ok
  end

  test "native module exports host-backed entrypoints" do
    assert {:module, _} = Code.ensure_loaded(Prehen.Agents.Transports.Nif.Native)
    assert function_exported?(Prehen.Agents.Transports.Nif.Native, :availability, 0)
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

  test "support_check uses explicit native availability probe" do
    session_config = put_in(session_config().implementation[:opts], %{native_module: NativeStub})

    assert :ok = Nif.support_check(session_config)
    assert 1 == NativeStub.availability_calls()
  end

  test "support_check returns implementation_unavailable when native availability probe fails" do
    session_config =
      put_in(session_config().implementation[:opts], %{native_module: NativeUnavailableStub})

    assert {:error, :implementation_unavailable} = Nif.support_check(session_config)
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

  test "open_session creates session_dir before calling native open" do
    session_dir =
      Path.join(System.tmp_dir!(), "prehen_nif_session_dir_#{System.unique_integer([:positive])}")

    File.rm_rf(session_dir)

    {:ok, session_context} =
      SessionContext.new(%{
        agent_id: "coder",
        runtime_id: "prehen-agent",
        session_id: "sess_nif_stub_create_dir",
        session_dir: session_dir,
        workspace: tmp_path("workspace"),
        model: "nif_stub",
        system_prompt: "You are Prehen coder."
      })

    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context, native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 52})

    assert {:ok, %{agent_session_id: _agent_session_id}} =
             Nif.open_session(runtime, session_context)

    assert File.dir?(session_dir)
    assert true == NativeStub.last_session_dir_exists?(runtime)

    assert :ok = Nif.stop(runtime)
  end

  test "wrapper open_session builds session context from session_config and attrs" do
    assert {:ok, runtime} =
             Nif.start_link(session_config: session_config(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Nif.open_session(runtime, %{
               gateway_session_id: "gw_wrapper_nif",
               mcp_url: "http://127.0.0.1:4000/mcp/v1",
               mcp_token: "token_wrapper"
             })

    assert is_binary(agent_session_id)

    config = runtime |> NativeStub.last_open_json() |> Jason.decode!()
    assert config["session_id"] == "gw_wrapper_nif"
    assert config["model"] == "openai/nif_stub"
    assert config["mcp_url"] == "http://127.0.0.1:4000/mcp/v1"
    assert config["mcp_token"] == "token_wrapper"

    assert :ok = Nif.stop(runtime)
  end

  test "wrapper send_message maps attrs into turn submission" do
    assert {:ok, runtime} =
             Nif.start_link(session_config: session_config(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 42})
    assert {:ok, _opened} = Nif.open_session(runtime, %{gateway_session_id: "gw_wrapper_turn"})

    assert :ok =
             Nif.send_message(runtime, %{
               agent_session_id: "ignored_by_nif",
               message_id: "msg_wrapper_turn",
               parts: [%{type: "text", text: "ping from wrapper"}]
             })

    assert {:ok, [request_json]} =
             wait_until(fn ->
               case NativeStub.sent_messages(runtime) do
                 [request_json] -> {:ok, [request_json]}
                 _ -> :retry
               end
             end)

    request = Jason.decode!(request_json)

    assert request["message"] == "ping from wrapper"
    assert request["delivery_mode"] == "immediate"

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

  test "idle timeout closes an idle runtime session through native close_session" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               idle_timeout_ms: 20
             )

    NativeStub.set_open_reply(runtime, {:ok, 91})
    assert {:ok, _} = Nif.open_session(runtime, session_context())

    assert {:ok, %{"type" => "session_closing"}} = Nif.recv_event(runtime, 200)
    assert {:ok, %{"type" => "session_closed"}} = Nif.recv_event(runtime, 200)
    assert {:error, :closed} = Nif.recv_event(runtime, 50)

    assert 1 == NativeStub.close_session_calls(runtime)
    assert 91 == NativeStub.last_close_session(runtime)

    assert :ok = Nif.stop(runtime)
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

    NativeStub.block_send(runtime, self())

    submit_task = Task.async(fn -> Nif.submit_turn(runtime, turn_envelope("msg_idle_cancel")) end)
    assert_receive {:native_stub_send_started, ^runtime}, 500

    Process.sleep(70)
    assert 0 == NativeStub.close_session_calls(runtime)

    NativeStub.unblock_send(runtime)
    assert :ok = Task.await(submit_task, 500)
    assert :ok = Nif.stop(runtime)
  end

  test "stale idle timeout does not close a session after activity resumes" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               idle_timeout_ms: 50
             )

    NativeStub.set_open_reply(runtime, {:ok, 93})
    assert {:ok, _} = Nif.open_session(runtime, session_context())

    NativeStub.set_drain_batches(runtime, [[agent_end_event()]])
    Process.sleep(10)

    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_idle_resume"))
    assert {:ok, %{"type" => "run_started"}} = Nif.recv_event(runtime, 200)
    assert {:ok, %{"type" => "session.output.completed"}} = Nif.recv_event(runtime, 200)

    Process.sleep(35)
    assert 0 == NativeStub.close_session_calls(runtime)

    assert :ok = Nif.stop(runtime)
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

  test "open_session preserves native string errors for diagnosis" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:error, "Workspace directory does not exist"})

    assert {:error, "Workspace directory does not exist"} =
             Nif.open_session(runtime, session_context())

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

    assert 46 == NativeStub.last_close_session(runtime)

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

    assert {:ok, %{"type" => "run_started"}} = Task.await(task, 500)
    assert {:ok, %{"type" => "session.output.completed"}} = Nif.recv_event(runtime, 200)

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

    assert {:ok, [first, second]} =
             wait_until(fn ->
               case NativeStub.sent_messages(runtime) do
                 [first, second] -> {:ok, [first, second]}
                 _ -> :retry
               end
             end)

    assert %{"delivery_mode" => "steer", "message" => "stay focused"} = Jason.decode!(first)
    assert %{"delivery_mode" => "follow_up", "message" => "continue"} = Jason.decode!(second)

    assert :ok = Nif.stop(runtime)
  end

  test "lifecycle events drain without breaking projected output events" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               poll_interval_ms: 10
             )

    NativeStub.set_open_reply(runtime, {:ok, 53})

    NativeStub.set_drain_batches(runtime, [
      [
        %{"type" => "run_started"},
        %{
          "type" => "message_update",
          "message" => %{"role" => "assistant", "content" => []},
          "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hello"}
        },
        %{
          "type" => "agent_end",
          "messages" => [%{"role" => "assistant", "content" => [%{"type" => "text", "text" => "hello"}]}]
        },
        %{"type" => "run_completed"}
      ]
    ])

    assert {:ok, _} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_lifecycle"))

    assert {:ok, %{"type" => "run_started"}} = Nif.recv_event(runtime, 200)

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_lifecycle", "text" => "hello"}
            }} = Nif.recv_event(runtime, 200)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_lifecycle"}
            }} = Nif.recv_event(runtime, 200)

    assert {:ok, %{"type" => "run_completed"}} = Nif.recv_event(runtime, 200)

    assert :ok = Nif.stop(runtime)
  end

  test "queued control sends forward one at a time and each resolves exactly once" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 54})
    NativeStub.block_send(runtime, self())

    assert {:ok, _} = Nif.open_session(runtime, session_context())

    submit_task = Task.async(fn -> Nif.submit_turn(runtime, turn_envelope("msg_serial")) end)
    assert_receive {:native_stub_send_started, ^runtime}, 500

    control_task =
      Task.async(fn ->
        {:ok, control} = ControlMessage.new(%{kind: :follow_up, text: "continue"})
        Nif.send_control(runtime, control)
      end)

    Process.sleep(25)

    second_control_task =
      Task.async(fn ->
        {:ok, control} = ControlMessage.new(%{kind: :steer, text: "be precise"})
        Nif.send_control(runtime, control)
      end)

    Process.sleep(25)
    assert [first_request] = NativeStub.sent_messages(runtime)
    assert %{"delivery_mode" => "immediate"} = Jason.decode!(first_request)

    NativeStub.unblock_send(runtime)
    assert :ok = Task.await(submit_task, 500)
    assert_receive {:native_stub_send_started, ^runtime}, 500

    NativeStub.unblock_send(runtime)
    assert :ok = Task.await(control_task, 1_500)
    assert_receive {:native_stub_send_started, ^runtime}, 500

    NativeStub.unblock_send(runtime)
    assert :ok = Task.await(second_control_task, 1_500)

    assert {:ok, [first_request, second_request, third_request]} =
             wait_until(fn ->
               case NativeStub.sent_messages(runtime) do
                 [first_request, second_request, third_request] ->
                   {:ok, [first_request, second_request, third_request]}

                 _ -> :retry
               end
             end)

    assert %{"delivery_mode" => "immediate"} = Jason.decode!(first_request)
    assert %{"delivery_mode" => "follow_up", "message" => "continue"} = Jason.decode!(second_request)
    assert %{"delivery_mode" => "steer", "message" => "be precise"} = Jason.decode!(third_request)

    assert :ok = Nif.stop(runtime)
  end

  test "submit_turn rejects a second immediate run while the first send is inflight" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 56})
    NativeStub.block_send(runtime, self())

    assert {:ok, _} = Nif.open_session(runtime, session_context())

    submit_task = Task.async(fn -> Nif.submit_turn(runtime, turn_envelope("msg_busy_1")) end)
    assert_receive {:native_stub_send_started, ^runtime}, 500

    assert {:error, :session_busy} = Nif.submit_turn(runtime, turn_envelope("msg_busy_2"))

    NativeStub.unblock_send(runtime)
    assert :ok = Task.await(submit_task, 1_500)

    assert :ok = Nif.stop(runtime)
  end

  test "queued outbound callers fail when the inflight native send fails" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 57})
    NativeStub.block_send(runtime, self())
    NativeStub.set_send_reply(runtime, :weird_send_reply)

    assert {:ok, _} = Nif.open_session(runtime, session_context())

    submit_task = Task.async(fn -> Nif.submit_turn(runtime, turn_envelope("msg_fail_1")) end)
    assert_receive {:native_stub_send_started, ^runtime}, 500

    control_task =
      Task.async(fn ->
        {:ok, control} = ControlMessage.new(%{kind: :follow_up, text: "after failure"})
        Nif.send_control(runtime, control)
      end)

    Process.sleep(25)
    assert [first_request] = NativeStub.sent_messages(runtime)
    assert %{"delivery_mode" => "immediate"} = Jason.decode!(first_request)

    NativeStub.unblock_send(runtime)

    assert {:error, :contract_failed} = Task.await(submit_task, 1_500)
    assert {:error, :contract_failed} = Task.await(control_task, 1_500)
    assert [^first_request] = NativeStub.sent_messages(runtime)

    assert :ok = Nif.stop(runtime)
  end

  test "session_closed event closes the recv stream after queued events are drained" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               poll_interval_ms: 10
             )

    NativeStub.set_open_reply(runtime, {:ok, 55})
    NativeStub.set_drain_batches(runtime, [[%{"type" => "session_closed"}]])

    assert {:ok, _} = Nif.open_session(runtime, session_context())
    assert :ok = Nif.submit_turn(runtime, turn_envelope("msg_closed"))

    assert {:ok, %{"type" => "session_closed"}} = Nif.recv_event(runtime, 200)
    assert {:error, :closed} = Nif.recv_event(runtime, 50)
    assert {:error, :closed} = Nif.submit_turn(runtime, turn_envelope("msg_after_closed"))

    assert {:ok, follow_up} = ControlMessage.new(%{kind: :follow_up, text: "after close"})
    assert {:error, :closed} = Nif.send_control(runtime, follow_up)

    assert :ok = Nif.stop(runtime)
  end

  test "submit_turn async send failure clears running state for the next turn" do
    assert {:ok, runtime} =
             Nif.start_link(session_context: session_context(), native_module: NativeStub)

    NativeStub.set_open_reply(runtime, {:ok, 49})
    assert {:ok, _} = Nif.open_session(runtime, session_context())

    NativeStub.set_send_reply(runtime, :weird_send_reply)
    assert {:error, :contract_failed} = Nif.submit_turn(runtime, turn_envelope("msg_bad_submit"))
    NativeStub.set_send_reply(runtime, :ok)

    assert {:ok, :ready} =
             wait_until(fn ->
               case Nif.submit_turn(runtime, turn_envelope("msg_after_bad_submit")) do
                 :ok -> {:ok, :ready}
                 {:error, :session_busy} -> :retry
                 other -> {:ok, other}
               end
             end)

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

    assert {:ok, %{"type" => "run_started"}} = Nif.recv_event(runtime, 200)
    assert {:ok, %{"type" => "session.output.completed"}} = Nif.recv_event(runtime, 200)

    assert :ok = Nif.stop(runtime)
  end

  test "background native send does not block recv_event timeouts" do
    assert {:ok, runtime} =
             Nif.start_link(
               session_context: session_context(),
               native_module: NativeStub,
               poll_interval_ms: 10
             )

    NativeStub.set_open_reply(runtime, {:ok, 50})
    NativeStub.block_send(runtime, self())

    assert {:ok, _} = Nif.open_session(runtime, session_context())
    submit_task = Task.async(fn -> Nif.submit_turn(runtime, turn_envelope("msg_async_send")) end)
    assert_receive {:native_stub_send_started, ^runtime}, 500

    assert {:error, :timeout} = Nif.recv_event(runtime, 50)

    NativeStub.unblock_send(runtime)
    assert :ok = Task.await(submit_task, 500)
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

    assert {:ok, %{"type" => "run_started"}} = Nif.recv_event(runtime, 200)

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

    assert {:ok, %{"type" => "run_started"}} = Nif.recv_event(runtime, 200)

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

  defp session_config do
    %SessionConfig{
      profile_name: "coder",
      provider: "openai",
      model: "nif_stub",
      runtime_id: "prehen-agent",
      implementation: %{
        name: "builtin_agent",
        module: Nif,
        opts: %{poll_interval_ms: 100}
      },
      prompt_profile: "coder_default",
      workspace: tmp_path("workspace"),
      system_prompt: "You are Prehen coder.",
      session_dir: tmp_path("session_dir")
    }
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

    def reset do
      ensure_table()
      :ets.delete_all_objects(@table)
    end

    def set_open_reply(runtime, reply) do
      ensure_table()
      :ets.insert(@table, {{runtime, :open_reply}, reply})
    end

    def availability do
      ensure_table()
      current = availability_calls()
      :ets.insert(@table, {:availability_calls, current + 1})
      :ok
    end

    def open_session(config_json) when is_binary(config_json) do
      ensure_table()
      runtime = self()
      :ets.insert(@table, {{runtime, :last_open_json}, config_json})

      session_dir_exists =
        case Jason.decode(config_json) do
          {:ok, %{"session_dir" => session_dir}} when is_binary(session_dir) ->
            File.dir?(session_dir)

          _ ->
            false
        end

      :ets.insert(@table, {{runtime, :last_session_dir_exists}, session_dir_exists})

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

    def send_message(host_session, request_json)
        when is_integer(host_session) and is_binary(request_json) do
      ensure_table()
      runtime = runtime_for_send(host_session)
      current = sent_messages(runtime)
      :ets.insert(@table, {{runtime, :sent_messages}, current ++ [request_json]})

      maybe_block_send(runtime)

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
      runtime = runtime_for_send(host_session)
      current_calls = close_session_calls(runtime)
      :ets.insert(@table, {{runtime, :last_close}, host_session})
      :ets.insert(@table, {{runtime, :close_calls}, current_calls + 1})

      if current_calls == 0 do
        close_events = [
          %{"type" => "session_closing"},
          %{"type" => "session_closed"}
        ]

        existing_batches = drain_batches(runtime)
        :ets.insert(@table, {{runtime, :drain_batches}, [close_events | existing_batches]})
      end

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

    def block_send(runtime, notify_pid) when is_pid(notify_pid) do
      ensure_table()
      :ets.insert(@table, {{runtime, :block_send}, notify_pid})
    end

    def unblock_send(runtime) do
      ensure_table()
      :ets.insert(@table, {{runtime, :send_continue}, true})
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

    def last_session_dir_exists?(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :last_session_dir_exists}) do
        [{{^runtime, :last_session_dir_exists}, exists?}] -> exists?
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

    def close_session_calls(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :close_calls}) do
        [{{^runtime, :close_calls}, calls}] -> calls
        _ -> 0
      end
    end

    def availability_calls do
      ensure_table()

      case :ets.lookup(@table, :availability_calls) do
        [{:availability_calls, calls}] -> calls
        _ -> 0
      end
    end

    defp runtime_for_send(host_session) do
      ensure_table()

      case :ets.lookup(@table, {host_session, :runtime}) do
        [{{^host_session, :runtime}, runtime}] -> runtime
        _ -> self()
      end
    end

    defp maybe_block_send(runtime) do
      ensure_table()

      case :ets.lookup(@table, {runtime, :block_send}) do
        [{{^runtime, :block_send}, notify_pid}] when is_pid(notify_pid) ->
          send(notify_pid, {:native_stub_send_started, runtime})
          wait_for_continue(runtime)

        _ ->
          :ok
      end
    end

    defp wait_for_continue(runtime) do
      case :ets.lookup(@table, {runtime, :send_continue}) do
        [{{^runtime, :send_continue}, true}] ->
          :ets.delete(@table, {runtime, :send_continue})
          :ok

        _ ->
          Process.sleep(10)
          wait_for_continue(runtime)
      end
    end
  end

  defmodule NativeUnavailableStub do
    def availability, do: {:error, :implementation_unavailable}
  end

  defp wait_until(fun, attempts \\ 20)

  defp wait_until(fun, attempts) when attempts > 0 do
    case fun.() do
      :retry ->
        Process.sleep(10)
        wait_until(fun, attempts - 1)

      result ->
        result
    end
  end

  defp wait_until(_fun, 0), do: {:error, :timeout}
end
