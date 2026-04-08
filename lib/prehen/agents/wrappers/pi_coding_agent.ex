defmodule Prehen.Agents.Wrappers.PiCodingAgent do
  @moduledoc false

  use GenServer

  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Wrapper
  alias Prehen.Agents.Wrappers.ExecutableHost
  alias Prehen.Agents.Wrappers.PiLaunchContract
  alias Prehen.Agents.Wrappers.PiJsonV1

  @behaviour Wrapper

  @recv_call_slack_ms 300
  @support_check_grace_ms 200
  @support_check_timeout_ms 5_000

  @impl Wrapper
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl Wrapper
  def open_session(wrapper, attrs) when is_pid(wrapper) and is_map(attrs) do
    GenServer.call(wrapper, {:open_session, attrs})
  end

  @impl Wrapper
  def send_message(wrapper, attrs) when is_pid(wrapper) and is_map(attrs) do
    GenServer.call(wrapper, {:send_message, attrs})
  end

  @impl Wrapper
  def send_control(wrapper, attrs) when is_pid(wrapper) and is_map(attrs) do
    GenServer.call(wrapper, {:send_control, attrs})
  end

  @impl Wrapper
  def recv_event(wrapper, timeout \\ 5_000) when is_pid(wrapper) do
    GenServer.call(wrapper, {:recv_event, timeout}, timeout + @recv_call_slack_ms)
  end

  @impl Wrapper
  def stop(wrapper) when is_pid(wrapper) do
    GenServer.stop(wrapper)
  end

  @impl Wrapper
  def support_check(%SessionConfig{} = session_config) do
    with {:ok, launch} <- build_launch_spec(session_config),
         {:ok, _resolved_command} <- ExecutableHost.resolve_command(launch.executable),
         :ok <- run_support_probe(launch_for_turn(launch, "health check")) do
      :ok
    else
      {:error, reason} -> classify_preflight_error(reason)
    end
  end

  def support_check(_session_config), do: {:error, :contract_failed}

  def build_launch_spec(%SessionConfig{} = session_config) do
    PiLaunchContract.build(session_config)
  end

  def build_launch_spec(_session_config), do: {:error, :contract_failed}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       base_session_config: Keyword.fetch!(opts, :session_config),
       runtime_session_config: nil,
       gateway_session_id: nil,
       agent_session_id: nil,
       status: :idle,
       pending_events: :queue.new(),
       recv_from: nil,
       recv_request_ref: nil,
       recv_timer_ref: nil,
       managed_hosts: MapSet.new(),
       current_run: nil,
       conversation_state: []
     }}
  end

  @impl true
  def handle_call({:open_session, _attrs}, _from, %{agent_session_id: agent_session_id} = state)
      when is_binary(agent_session_id) do
    {:reply, {:error, :session_already_open}, state}
  end

  def handle_call({:open_session, attrs}, _from, state) do
    with {:ok, gateway_session_id} <-
           fetch_required_string(attrs, :gateway_session_id, :missing_gateway_session_id),
         {:ok, runtime_session_config} <- runtime_session_config(state.base_session_config, attrs),
         {:ok, _launch} <- build_launch_spec(runtime_session_config) do
      agent_session_id = synthetic_agent_session_id()

      {:reply, {:ok, %{agent_session_id: agent_session_id}},
       %{
         state
         | gateway_session_id: gateway_session_id,
           agent_session_id: agent_session_id,
           runtime_session_config: runtime_session_config,
           status: :idle
       }}
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:send_message, _attrs}, _from, %{runtime_session_config: nil} = state) do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call({:send_message, _attrs}, _from, %{status: :running} = state) do
    {:reply, {:error, :session_busy}, state}
  end

  def handle_call({:send_message, attrs}, _from, state) do
    parts = Map.get(attrs, :parts) || Map.get(attrs, "parts") || []
    turn_text = extract_user_text(parts)
    turn_input = build_turn_input(state.conversation_state, turn_text)

    with :ok <- validate_agent_session_id(state, attrs),
         {:ok, message_id} <- fetch_required_string(attrs, :message_id, :contract_failed),
         {:ok, launch} <- build_launch_spec(state.runtime_session_config),
         {:ok, host} <- start_turn_host(launch, turn_input) do
      run = %{
        host: host,
        message_id: message_id,
        turn_text: turn_text,
        parser_state: PiJsonV1.new_run(message_id: message_id)
      }

      {:reply, :ok, %{state | status: :running, current_run: run}}
    else
      {:error, reason} when reason in [:session_not_open, :session_busy, :contract_failed] ->
        {:reply, {:error, reason}, state}

      {:error, _reason} ->
        {:reply, {:error, :launch_failed}, state}
    end
  end

  def handle_call({:send_control, _attrs}, _from, state) do
    {:reply, :ok, cancel_current_run(state)}
  end

  def handle_call({:recv_event, _timeout}, _from, %{recv_from: recv_from} = state)
      when not is_nil(recv_from) do
    {:reply, {:error, :recv_waiter_already_registered}, state}
  end

  def handle_call({:recv_event, timeout}, from, %{pending_events: pending_events} = state) do
    case :queue.out(pending_events) do
      {{:value, event}, rest} ->
        {:reply, {:ok, event}, %{state | pending_events: rest}}

      {:empty, _queue} ->
        request_ref = make_ref()
        timer_ref = Process.send_after(self(), {:recv_timeout, request_ref}, timeout)

        {:noreply,
         %{
           state
           | recv_from: from,
             recv_request_ref: request_ref,
             recv_timer_ref: timer_ref
         }}
    end
  end

  @impl true
  def handle_info({:executable_host, host, event}, state) do
    {:noreply, handle_host_event(state, host, event)}
  end

  def handle_info(
        {:recv_timeout, request_ref},
        %{recv_request_ref: request_ref, recv_from: from} = state
      )
      when not is_nil(from) do
    GenServer.reply(from, {:error, :timeout})
    {:noreply, clear_recv_waiter(state)}
  end

  def handle_info({:EXIT, host, reason}, state) do
    {:noreply, handle_host_exit(state, host, reason)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    state
    |> clear_recv_waiter()
    |> maybe_stop_current_host()
    |> maybe_stop_managed_hosts()

    :ok
  end

  defp runtime_session_config(base_session_config, attrs) do
    session_config =
      base_session_config
      |> put_session_override(:provider, attrs)
      |> put_session_override(:model, attrs)
      |> put_session_override(:prompt_profile, attrs)
      |> put_session_override(:mcp_url, attrs)
      |> put_session_override(:mcp_token, attrs)

    {:ok, session_config}
  end

  defp put_session_override(session_config, key, attrs) do
    case normalize_optional_string(Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))) do
      nil -> session_config
      value -> Map.put(session_config, key, value)
    end
  end

  defp synthetic_agent_session_id do
    "pi_session_" <> Integer.to_string(System.unique_integer([:positive]))
  end

  defp validate_agent_session_id(%{agent_session_id: agent_session_id}, attrs) do
    case Map.get(attrs, :agent_session_id) || Map.get(attrs, "agent_session_id") do
      ^agent_session_id -> :ok
      nil -> {:error, :session_not_open}
      _other -> {:error, :session_not_open}
    end
  end

  defp start_turn_host(launch, turn_text) do
    run_launch = launch_for_turn(launch, turn_text)

    with {:ok, _resolved_command} <- ExecutableHost.resolve_command(launch.executable) do
      ExecutableHost.start_link(
        owner: self(),
        command: run_launch.command,
        args: run_launch.args,
        env: run_launch.env,
        close_stdin_after_bootstrap: true
      )
    end
  end

  defp launch_for_turn(launch, turn_text) do
    prompt_args =
      case normalize_optional_string(turn_text) do
        nil -> []
        text -> [text]
      end

    %{
      command: launch.runtime_command,
      args: launch.runtime_args ++ prompt_args,
      env: launch.env
    }
  end

  defp build_turn_input([_ | _] = turns, turn_text) do
    history =
      turns
      |> Enum.map(fn turn ->
        [
          "user:",
          Map.get(turn, :user_text, ""),
          "\nassistant:",
          Map.get(turn, :assistant_text, "")
        ]
      end)
      |> Enum.intersperse("\n\n")

    IO.iodata_to_binary([history, "\n\nuser:", turn_text])
  end

  defp build_turn_input(_conversation_state, turn_text), do: turn_text

  defp consume_stdout(%{current_run: %{parser_state: parser_state}} = state, data) do
    case PiJsonV1.consume_stdout(parser_state, data) do
      {:ok, next_parser_state} ->
        put_in(state.current_run.parser_state, next_parser_state)

      {:ok, next_parser_state, events} ->
        state
        |> put_in([:current_run, :parser_state], next_parser_state)
        |> enqueue_events(events)

      {:completed, next_parser_state, events} ->
        state
        |> put_in([:current_run, :parser_state], next_parser_state)
        |> enqueue_events(events)
        |> finalize_completed_run(next_parser_state.assistant_text)

      {:error, reason} ->
        replay_mixed_stdout_chunk(state, data, reason)
    end
  end

  defp replay_mixed_stdout_chunk(
         %{current_run: %{parser_state: parser_state}} = state,
         data,
         reason
       ) do
    {lines, rest} = split_lines(data, [])

    replay_state = put_in(state.current_run.parser_state, parser_state)

    case replay_stdout_lines(replay_state, lines, rest) do
      {:ok, next_state} ->
        next_state

      {:error, next_state, replay_reason} ->
        fail_current_run(next_state, replay_reason || reason)
    end
  end

  defp replay_stdout_lines(state, [], ""), do: {:ok, state}

  defp replay_stdout_lines(state, [line | tail], rest) do
    case PiJsonV1.consume_stdout(state.current_run.parser_state, line <> "\n") do
      {:ok, next_parser_state} ->
        state
        |> put_in([:current_run, :parser_state], next_parser_state)
        |> replay_stdout_lines(tail, rest)

      {:ok, next_parser_state, events} ->
        state
        |> put_in([:current_run, :parser_state], next_parser_state)
        |> enqueue_events(events)
        |> replay_stdout_lines(tail, rest)

      {:completed, next_parser_state, events} ->
        next_state = put_in(state.current_run.parser_state, next_parser_state)

        if tail == [] and rest == "" do
          {:ok,
           next_state
           |> enqueue_events(events)
           |> finalize_completed_run(next_parser_state.assistant_text)}
        else
          replay_stdout_lines(next_state, tail, rest)
        end

      {:error, replay_reason} ->
        {:error, state, replay_reason}
    end
  end

  defp replay_stdout_lines(state, [], rest) do
    case PiJsonV1.consume_stdout(state.current_run.parser_state, rest) do
      {:ok, next_parser_state} ->
        {:ok, put_in(state.current_run.parser_state, next_parser_state)}

      {:ok, next_parser_state, events} ->
        {:ok,
         state
         |> put_in([:current_run, :parser_state], next_parser_state)
         |> enqueue_events(events)}

      {:completed, next_parser_state, events} ->
        {:ok,
         state
         |> put_in([:current_run, :parser_state], next_parser_state)
         |> enqueue_events(events)
         |> finalize_completed_run(next_parser_state.assistant_text)}

      {:error, replay_reason} ->
        {:error, state, replay_reason}
    end
  end

  defp update_conversation_state(state, user_text, assistant_text) do
    turn = %{
      user_text: user_text,
      assistant_text: assistant_text
    }

    update_in(state.conversation_state, &(&1 ++ [turn]))
  end

  defp clear_current_run(state) do
    %{state | status: :idle, current_run: nil}
  end

  defp cancel_current_run(%{current_run: nil} = state), do: state

  defp cancel_current_run(state) do
    state
    |> fail_and_complete_current_run("cancelled")
  end

  defp maybe_stop_current_host(%{current_run: %{host: host}} = state) when is_pid(host) do
    maybe_stop_host(host)
    state
  end

  defp maybe_stop_current_host(state), do: state

  defp maybe_stop_managed_hosts(%{managed_hosts: managed_hosts} = state) do
    Enum.each(managed_hosts, &maybe_stop_host/1)
    state
  end

  defp maybe_stop_host(host) when is_pid(host) do
    maybe_signal_host_os_process(host)

    try do
      ExecutableHost.stop(host)
      :ok
    rescue
      _error -> :ok
    catch
      :exit, _reason -> :ok
    end
  end

  defp maybe_stop_host(_host), do: :ok

  defp maybe_signal_host_os_process(host) when is_pid(host) do
    with {:ok, os_pid} <- host_os_pid(host),
         kill when is_binary(kill) <- System.find_executable("kill") do
      _ = System.cmd(kill, ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)
      :ok
    else
      _other -> :ok
    end
  end

  defp maybe_signal_host_os_process(_host), do: :ok

  defp host_os_pid(host) when is_pid(host) do
    case :sys.get_state(host) do
      %{port: port} when is_port(port) ->
        case Port.info(port, :os_pid) do
          {:os_pid, os_pid} when is_integer(os_pid) -> {:ok, os_pid}
          _other -> :error
        end

      _other ->
        :error
    end
  catch
    :exit, _reason -> :error
  end

  defp host_os_pid(_host), do: :error

  defp fail_current_run(%{current_run: nil} = state, _reason), do: state

  defp fail_current_run(state, reason) do
    state
    |> fail_and_complete_current_run(format_error_reason(reason))
  end

  defp format_error_reason(:contract_failed), do: "contract_failed"
  defp format_error_reason(:timeout), do: "timeout"
  defp format_error_reason({:exit_status, status}), do: "exit_status:#{status}"
  defp format_error_reason(reason), do: inspect(reason)

  defp finalize_completed_run(%{current_run: %{host: host}} = state, assistant_text) do
    maybe_stop_host(host)

    state
    |> update_conversation_state(state.current_run.turn_text, assistant_text || "")
    |> clear_current_run()
  end

  defp fail_and_complete_current_run(
         %{current_run: %{host: host, message_id: message_id}} = state,
         reason
       ) do
    maybe_stop_host(host)

    state
    |> enqueue_event(%{
      "type" => "session.error",
      "payload" => %{
        "message_id" => message_id,
        "reason" => reason
      }
    })
    |> enqueue_event(%{
      "type" => "session.output.completed",
      "payload" => %{"message_id" => message_id}
    })
    |> clear_current_run()
  end

  defp handle_host_event(state, host, event) do
    cond do
      current_run_host?(state, host) ->
        handle_current_run_host_event(state, event)

      MapSet.member?(state.managed_hosts, host) ->
        handle_managed_host_event(state, host, event)

      true ->
        state
    end
  end

  defp handle_current_run_host_event(state, {:stdout, data}), do: consume_stdout(state, data)
  defp handle_current_run_host_event(state, {:stderr, _data}), do: state

  defp handle_current_run_host_event(state, {:exit_status, status}),
    do: fail_current_run(state, {:exit_status, status})

  defp handle_current_run_host_event(state, {:exit, reason}), do: fail_current_run(state, reason)

  defp handle_managed_host_event(state, host, {:exit_status, _status}),
    do: untrack_managed_host(state, host)

  defp handle_managed_host_event(state, host, {:exit, _reason}),
    do: untrack_managed_host(state, host)

  defp handle_managed_host_event(state, _host, {:stdout, _data}), do: state
  defp handle_managed_host_event(state, _host, {:stderr, _data}), do: state

  defp handle_host_exit(state, host, reason) do
    cond do
      current_run_host?(state, host) ->
        fail_current_run(state, reason)

      MapSet.member?(state.managed_hosts, host) ->
        untrack_managed_host(state, host)

      true ->
        state
    end
  end

  defp current_run_host?(%{current_run: %{host: host}}, host), do: true
  defp current_run_host?(_state, _host), do: false

  defp untrack_managed_host(%{managed_hosts: managed_hosts} = state, host) when is_pid(host) do
    %{state | managed_hosts: MapSet.delete(managed_hosts, host)}
  end

  defp untrack_managed_host(state, _host), do: state

  defp enqueue_event(%{recv_from: recv_from} = state, event) when not is_nil(recv_from) do
    GenServer.reply(recv_from, {:ok, event})
    clear_recv_waiter(state)
  end

  defp enqueue_event(%{pending_events: pending_events} = state, event) do
    %{state | pending_events: :queue.in(event, pending_events)}
  end

  defp enqueue_events(state, events) when is_list(events) do
    Enum.reduce(events, state, fn event, acc -> enqueue_event(acc, event) end)
  end

  defp clear_recv_waiter(state) do
    if state.recv_timer_ref, do: Process.cancel_timer(state.recv_timer_ref)

    %{
      state
      | recv_from: nil,
        recv_request_ref: nil,
        recv_timer_ref: nil
    }
  end

  defp run_support_probe(run_launch) do
    caller = self()
    result_ref = make_ref()

    probe_pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        send(caller, {:support_probe_result, result_ref, run_support_probe_worker(run_launch)})
      end)

    receive do
      {:support_probe_result, ^result_ref, result} ->
        result
    after
      @support_check_timeout_ms + @support_check_grace_ms + 250 ->
        Process.exit(probe_pid, :kill)
        {:error, :contract_failed}
    end
  end

  defp run_support_probe_worker(run_launch) do
    with {:ok, host} <-
           ExecutableHost.start_link(
             owner: self(),
             command: run_launch.command,
             args: run_launch.args,
             env: run_launch.env,
             close_stdin_after_bootstrap: true
           ) do
      try do
        await_support_probe(host, %{
          buffer: "",
          stderr: "",
          header_seen_at: nil,
          auth_failed?: false
        })
      after
        maybe_stop_host(host)
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_support_probe(host, probe_state) do
    if support_probe_stable?(probe_state) do
      :ok
    else
      receive do
        {:executable_host, ^host, {:stdout, data}} ->
          case consume_support_stdout(probe_state, data) do
            {:ok, next_probe_state} -> await_support_probe(host, next_probe_state)
            {:error, reason} -> {:error, reason}
          end

        {:executable_host, ^host, {:stderr, data}} ->
          await_support_probe(host, consume_support_stderr(probe_state, data))

        {:executable_host, ^host, {:exit_status, 0}} ->
          if support_probe_header_seen?(probe_state), do: :ok, else: {:error, :contract_failed}

        {:executable_host, ^host, {:exit_status, _status}} ->
          if support_probe_accepts_nonzero_exit?(probe_state),
            do: :ok,
            else: {:error, :contract_failed}

        {:executable_host, ^host, {:exit, _reason}} ->
          if support_probe_accepts_nonzero_exit?(probe_state),
            do: :ok,
            else: {:error, :contract_failed}
      after
        support_probe_timeout_ms(probe_state) ->
          if support_probe_stable?(probe_state), do: :ok, else: {:error, :contract_failed}
      end
    end
  end

  defp consume_support_stdout(probe_state, data) do
    buffer = probe_state.buffer <> data
    {lines, rest} = split_lines(buffer, [])

    Enum.reduce_while(lines, {:ok, %{probe_state | buffer: rest}}, fn line, {:ok, acc} ->
      case consume_support_line(acc, line) do
        {:ok, next_acc} -> {:cont, {:ok, next_acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp consume_support_stderr(probe_state, data) when is_binary(data) do
    stderr = probe_state.stderr <> data
    %{probe_state | stderr: stderr, auth_failed?: support_probe_auth_failure?(stderr)}
  end

  defp consume_support_stderr(probe_state, _data), do: probe_state

  defp consume_support_line(probe_state, line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        {:ok, probe_state}

      not support_probe_header_seen?(probe_state) ->
        case Jason.decode(trimmed) do
          {:ok, %{"type" => "session"}} ->
            {:ok, %{probe_state | header_seen_at: now_ms()}}

          _other ->
            {:error, :contract_failed}
        end

      true ->
        case Jason.decode(trimmed) do
          {:ok, %{"type" => type}} when is_binary(type) ->
            if support_probe_event_type?(type) do
              {:ok, probe_state}
            else
              {:error, :contract_failed}
            end

          {:ok, _event} ->
            {:error, :contract_failed}

          {:error, _reason} ->
            {:error, :contract_failed}
        end
    end
  end

  defp support_probe_header_seen?(%{header_seen_at: seen_at}) when is_integer(seen_at), do: true
  defp support_probe_header_seen?(_probe_state), do: false

  defp support_probe_stable?(%{header_seen_at: seen_at}) when is_integer(seen_at) do
    now_ms() - seen_at >= @support_check_grace_ms
  end

  defp support_probe_stable?(_probe_state), do: false

  defp support_probe_event_type?(type)
       when type in [
              "agent_start",
              "turn_start",
              "message_start",
              "message_update",
              "message_end",
              "turn_end",
              "agent_end",
              "queue_update",
              "compaction_start",
              "compaction_end",
              "auto_retry_start",
              "auto_retry_end"
            ],
       do: true

  defp support_probe_event_type?(<<"tool_execution_", _rest::binary>>), do: true
  defp support_probe_event_type?(_type), do: false

  defp support_probe_accepts_nonzero_exit?(probe_state) do
    support_probe_header_seen?(probe_state) and Map.get(probe_state, :auth_failed?, false)
  end

  defp support_probe_auth_failure?(stderr) when is_binary(stderr) do
    String.contains?(stderr, "No API key found") or
      String.contains?(stderr, "Use /login") or
      String.contains?(stderr, "set an API key environment variable")
  end

  defp support_probe_timeout_ms(%{header_seen_at: seen_at}) when is_integer(seen_at) do
    remaining = @support_check_grace_ms - (now_ms() - seen_at)
    max(remaining, 0)
  end

  defp support_probe_timeout_ms(_probe_state), do: @support_check_timeout_ms

  defp now_ms do
    System.monotonic_time(:millisecond)
  end

  defp split_lines(buffer, acc) do
    case :binary.split(buffer, "\n") do
      [line, rest] -> split_lines(rest, [line | acc])
      [_last] -> {Enum.reverse(acc), buffer}
      [line | remainder] -> split_lines(Enum.join(remainder, "\n"), [line | acc])
    end
  end

  defp extract_user_text(parts) when is_list(parts) do
    parts
    |> Enum.flat_map(fn
      %{type: "text", text: text} when is_binary(text) -> [text]
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _other -> []
    end)
    |> Enum.join("")
  end

  defp extract_user_text(_parts), do: ""

  defp fetch_required_string(map, key, error_reason) do
    case normalize_optional_string(Map.get(map, key) || Map.get(map, Atom.to_string(key))) do
      nil -> {:error, error_reason}
      value -> {:ok, value}
    end
  end

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_value), do: nil

  defp classify_preflight_error(reason)
       when reason in [:capability_failed, :contract_failed, :policy_rejected],
       do: {:error, reason}

  defp classify_preflight_error(_reason), do: {:error, :launch_failed}
end
