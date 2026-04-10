defmodule PrehenWeb.SessionChannelTest do
  use PrehenWeb.ChannelCase, async: false

  alias Prehen.Gateway.SessionRegistry
  alias Prehen.TestSupport.BuiltinAgentFixture

  defmodule RejectingWorker do
    use GenServer

    def start_link(opts \\ []) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_call({:submit_message, _attrs}, _from, state) do
      {:reply, {:error, :boom}, state}
    end

    def handle_call(_message, _from, state) do
      {:reply, {:error, :unsupported}, state}
    end
  end

  setup do
    original =
      BuiltinAgentFixture.replace_registry!(BuiltinAgentFixture.registry_state("coder"))
    prehen_home = tmp_prehen_home("session_channel")
    previous_prehen_home = System.get_env("PREHEN_HOME")

    System.put_env("PREHEN_HOME", prehen_home)
    write_profile_home!(prehen_home, "coder")

    on_exit(fn ->
      BuiltinAgentFixture.restore_registry!(original)
      restore_prehen_home(previous_prehen_home)
      File.rm_rf(prehen_home)
    end)

    {:ok, prehen_home: prehen_home}
  end

  test "forwards gateway envelopes as event pushes on handle_info" do
    socket =
      socket(PrehenWeb.UserSocket, "user_1", %{})
      |> Phoenix.Socket.assign(:session_id, "gw_1")
      |> Map.put(:topic, "session:gw_1")
      |> Map.put(:joined, true)
      |> Map.put(:join_ref, "1")

    event = %{
      "type" => "session.output.delta",
      "gateway_session_id" => "gw_1",
      "agent_session_id" => "agent_gw_1",
      "agent" => "coder",
      "node" => "nonode@nohost",
      "seq" => 1,
      "timestamp" => 1_000,
      "payload" => %{"text" => "hel"},
      "metadata" => %{}
    }

    assert {:noreply, returned_socket} =
             PrehenWeb.SessionChannel.handle_info({:gateway_event, event}, socket)

    assert returned_socket.assigns.session_id == "gw_1"

    assert_push("event", %{
      "type" => "session.output.delta",
      "gateway_session_id" => "gw_1",
      "agent_session_id" => "agent_gw_1"
    })
  end

  test "pushes normalized gateway envelopes to subscribers" do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_1",
        worker_pid: self(),
        agent_name: "coder",
        agent_session_id: "agent_gw_1",
        status: :attached
      })

    on_exit(fn -> SessionRegistry.delete("gw_1") end)

    {:ok, _, _socket} =
      socket(PrehenWeb.UserSocket)
      |> subscribe_and_join(PrehenWeb.SessionChannel, "session:gw_1")

    Phoenix.PubSub.broadcast(
      Prehen.PubSub,
      "session:gw_1",
      {:gateway_event,
       %{
         type: "session.output.delta",
         gateway_session_id: "gw_1",
         agent_session_id: "agent_gw_1",
         agent: "coder",
         seq: 1,
         payload: %{"text" => "hel"}
       }}
    )

    assert_push("event", %{"type" => "session.output.delta", "gateway_session_id" => "gw_1"})
  end

  test "returns inbox-friendly metadata in the join payload" do
    worker_pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_join",
        worker_pid: worker_pid,
        agent_name: "coder",
        agent_session_id: "agent_gw_join",
        status: :running
      })

    on_exit(fn ->
      SessionRegistry.delete("gw_join")
      Process.exit(worker_pid, :kill)
    end)

    assert {:ok,
            %{
              "session_id" => "gw_join",
              "status" => "running",
              "agent_name" => "coder"
            }, _socket} =
             socket(PrehenWeb.UserSocket)
             |> subscribe_and_join(PrehenWeb.SessionChannel, "session:gw_join")
  end

  test "returns clean attach error when gateway session does not exist" do
    assert {:error, %{"reason" => "session_not_found"}} =
             socket(PrehenWeb.UserSocket)
             |> subscribe_and_join(PrehenWeb.SessionChannel, "session:missing")
  end

  test "returns a read-only join error for retained terminal sessions" do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_read_only",
        worker_pid: nil,
        agent_name: "coder",
        agent_session_id: "agent_gw_read_only",
        status: :crashed
      })

    on_exit(fn -> SessionRegistry.delete("gw_read_only") end)

    assert {:error,
            %{
              "reason" => "session_read_only",
              "session_id" => "gw_read_only",
              "status" => "crashed"
            }} =
             socket(PrehenWeb.UserSocket)
             |> subscribe_and_join(PrehenWeb.SessionChannel, "session:gw_read_only")
  end

  test "fails attach when registry route points to a dead worker" do
    worker_pid = spawn(fn -> :ok end)
    ref = Process.monitor(worker_pid)
    assert_receive {:DOWN, ^ref, :process, ^worker_pid, _reason}, 1_000

    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_dead",
        worker_pid: worker_pid,
        agent_name: "coder",
        agent_session_id: "agent_gw_dead",
        status: :attached
      })

    on_exit(fn -> SessionRegistry.delete("gw_dead") end)

    assert {:error, %{"reason" => "session_not_found"}} =
             socket(PrehenWeb.UserSocket)
             |> subscribe_and_join(PrehenWeb.SessionChannel, "session:gw_dead")
  end

  test "pushes a terminal event when monitored worker goes down" do
    worker_pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_down",
        worker_pid: worker_pid,
        agent_name: "coder",
        agent_session_id: "agent_gw_down",
        status: :attached
      })

    on_exit(fn -> SessionRegistry.delete("gw_down") end)

    {:ok, _, _socket} =
      socket(PrehenWeb.UserSocket)
      |> subscribe_and_join(PrehenWeb.SessionChannel, "session:gw_down")

    Process.exit(worker_pid, :kill)

    assert_push("event", %{
      "type" => "session.crashed",
      "gateway_session_id" => "gw_down"
    })
  end

  test "pushes a terminal event when monitored worker exits cleanly" do
    worker_pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_clean_exit",
        worker_pid: worker_pid,
        agent_name: "coder",
        agent_session_id: "agent_gw_clean_exit",
        status: :attached
      })

    on_exit(fn -> SessionRegistry.delete("gw_clean_exit") end)

    {:ok, _, _socket} =
      socket(PrehenWeb.UserSocket)
      |> subscribe_and_join(PrehenWeb.SessionChannel, "session:gw_clean_exit")

    send(worker_pid, :stop)

    assert_push("event", %{
      "type" => "session.ended",
      "gateway_session_id" => "gw_clean_exit"
    })
  end

  test "returns a submit ack payload the inbox browser can correlate" do
    assert {:ok, %{session_id: session_id}} =
             Prehen.Client.Surface.create_session(agent: "coder")

    on_exit(fn -> Prehen.Client.Surface.stop_session(session_id) end)

    {:ok, _, socket} =
      socket(PrehenWeb.UserSocket)
      |> subscribe_and_join(PrehenWeb.SessionChannel, "session:#{session_id}")

    ref = push(socket, "submit", %{"text" => "hello"})
    assert_reply(ref, :ok, %{"request_id" => request_id}, 1_000)

    assert_push(
      "event",
      %{
        "type" => "session.output.delta",
        "payload" => %{"message_id" => ^request_id}
      },
      1_000
    )
  end

  test "rejects malformed submit text with a structured error" do
    socket =
      socket(PrehenWeb.UserSocket, "user_1", %{})
      |> Phoenix.Socket.assign(:session_id, "gw_malformed")

    assert {:reply, {:error, %{"reason" => "missing_text_field"}}, returned_socket} =
             PrehenWeb.SessionChannel.handle_in("submit", %{"text" => 123}, socket)

    assert returned_socket.assigns.session_id == "gw_malformed"
  end

  test "rejects blank submit text with a structured error" do
    socket =
      socket(PrehenWeb.UserSocket, "user_1", %{})
      |> Phoenix.Socket.assign(:session_id, "gw_blank")

    assert {:reply, {:error, %{"reason" => "missing_text_field"}}, returned_socket} =
             PrehenWeb.SessionChannel.handle_in("submit", %{"text" => "   "}, socket)

    assert returned_socket.assigns.session_id == "gw_blank"
  end

  test "returns submit failures with the unavailable session id" do
    socket =
      socket(PrehenWeb.UserSocket, "user_1", %{})
      |> Phoenix.Socket.assign(:session_id, "missing_session")

    assert {:reply,
            {:error, %{"reason" => "session_unavailable", "session_id" => "missing_session"}},
            returned_socket} =
             PrehenWeb.SessionChannel.handle_in("submit", %{"text" => "hello"}, socket)

    assert returned_socket.assigns.session_id == "missing_session"
  end

  test "returns submit failure details when the session is still attached" do
    {:ok, worker_pid} = start_supervised(RejectingWorker)

    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_submit_failed",
        worker_pid: worker_pid,
        agent_name: "coder",
        agent_session_id: "agent_gw_submit_failed",
        status: :attached
      })

    on_exit(fn ->
      SessionRegistry.delete("gw_submit_failed")
    end)

    socket =
      socket(PrehenWeb.UserSocket, "user_1", %{})
      |> Phoenix.Socket.assign(:session_id, "gw_submit_failed")

    assert {:reply, {:error, error_payload}, returned_socket} =
             PrehenWeb.SessionChannel.handle_in("submit", %{"text" => "hello"}, socket)

    assert error_payload["reason"] == "submit_failed"
    assert error_payload["session_id"] == "gw_submit_failed"
    assert is_binary(error_payload["message"])
    assert returned_socket.assigns.session_id == "gw_submit_failed"
  end

  test "returns session read-only for retained stopped sessions" do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_terminal",
        worker_pid: nil,
        agent_name: "coder",
        agent_session_id: "agent_gw_terminal",
        status: :stopped
      })

    on_exit(fn -> SessionRegistry.delete("gw_terminal") end)

    socket =
      socket(PrehenWeb.UserSocket, "user_1", %{})
      |> Phoenix.Socket.assign(:session_id, "gw_terminal")

    assert {:reply,
            {:error,
             %{
               "reason" => "session_read_only",
               "session_id" => "gw_terminal",
               "status" => "stopped"
             }}, returned_socket} =
             PrehenWeb.SessionChannel.handle_in("submit", %{"text" => "hello"}, socket)

    assert returned_socket.assigns.session_id == "gw_terminal"
  end

  test "returns a read-only join error for retained stopped terminal sessions" do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_stopped_terminal",
        worker_pid: nil,
        agent_name: "coder",
        agent_session_id: "agent_gw_stopped_terminal",
        status: :stopped
      })

    on_exit(fn -> SessionRegistry.delete("gw_stopped_terminal") end)

    assert {:error,
            %{
              "reason" => "session_read_only",
              "session_id" => "gw_stopped_terminal",
              "status" => "stopped"
            }} =
             socket(PrehenWeb.UserSocket)
             |> subscribe_and_join(PrehenWeb.SessionChannel, "session:gw_stopped_terminal")
  end

  test "returns session read-only for retained crashed sessions" do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: "gw_crashed_terminal",
        worker_pid: nil,
        agent_name: "coder",
        agent_session_id: "agent_gw_crashed_terminal",
        status: :crashed
      })

    on_exit(fn -> SessionRegistry.delete("gw_crashed_terminal") end)

    socket =
      socket(PrehenWeb.UserSocket, "user_1", %{})
      |> Phoenix.Socket.assign(:session_id, "gw_crashed_terminal")

    assert {:reply,
            {:error,
             %{
               "reason" => "session_read_only",
               "session_id" => "gw_crashed_terminal",
               "status" => "crashed"
             }}, returned_socket} =
             PrehenWeb.SessionChannel.handle_in("submit", %{"text" => "hello"}, socket)

    assert returned_socket.assigns.session_id == "gw_crashed_terminal"
  end

  defp write_profile_home!(prehen_home, profile_name) do
    profile_dir = Path.join([prehen_home, "profiles", profile_name])
    File.mkdir_p!(profile_dir)
    File.write!(Path.join(profile_dir, "SOUL.md"), "SOUL for #{profile_name}.\n")
    File.write!(Path.join(profile_dir, "AGENTS.md"), "AGENTS for #{profile_name}.\n")
  end

  defp tmp_prehen_home(label) do
    Path.join(
      System.tmp_dir!(),
      "prehen_session_channel_#{label}_#{System.unique_integer([:positive])}"
    )
  end

  defp restore_prehen_home(nil), do: System.delete_env("PREHEN_HOME")
  defp restore_prehen_home(value), do: System.put_env("PREHEN_HOME", value)
end
