defmodule Prehen.Agents.Transports.Nif do
  @moduledoc false

  use GenServer

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.EventProjector
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Transports.Nif.Native

  @behaviour Prehen.Agents.Runtime

  @transport_unavailable {:error, :transport_unavailable}
  @local_gateway_api_key "prehen-local-gateway"
  @recv_call_slack_ms 300

  @impl Prehen.Agents.Runtime
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl Prehen.Agents.Runtime
  def open_session(runtime, %SessionContext{} = session_context) when is_pid(runtime) do
    GenServer.call(runtime, {:open_session, session_context})
  end

  @impl Prehen.Agents.Runtime
  def submit_turn(runtime, %TurnEnvelope{} = turn_envelope) when is_pid(runtime) do
    GenServer.call(runtime, {:submit_turn, turn_envelope})
  end

  @impl Prehen.Agents.Runtime
  def send_control(runtime, %ControlMessage{} = control_message) when is_pid(runtime) do
    GenServer.call(runtime, {:send_control, control_message})
  end

  @impl Prehen.Agents.Runtime
  def recv_event(runtime, timeout \\ 5_000) when is_pid(runtime) do
    GenServer.call(runtime, {:recv_event, timeout}, timeout + @recv_call_slack_ms)
  end

  @impl Prehen.Agents.Runtime
  def support_check(%SessionContext{}), do: @transport_unavailable

  def support_check(_session_context), do: @transport_unavailable

  @impl Prehen.Agents.Runtime
  def stop(runtime) when is_pid(runtime) do
    GenServer.stop(runtime)
  end

  @impl Prehen.Agents.Runtime
  def abort_turn(runtime) when is_pid(runtime) do
    GenServer.call(runtime, :abort_turn)
  end

  @impl true
  def init(opts) do
    native = Keyword.get(opts, :native_module, Native)

    Process.flag(:trap_exit, true)

    {:ok,
     %{
       native: native,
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

  @impl true
  def terminate(_reason, state) do
    state = clear_recv_waiter(state)
    state = clear_poll_timer(state)

    if is_integer(state.host_session) do
      _ = state.native.close_session(state.host_session)
    end

    :ok
  end

  @impl true
  def handle_call({:open_session, %SessionContext{} = _session_context}, _from, state)
      when not is_nil(state.host_session) do
    {:reply, {:error, :session_already_open}, state}
  end

  def handle_call({:open_session, %SessionContext{} = session_context}, _from, state) do
    config_json = host_session_config_json(session_context)

    case state.native.open_session(config_json) do
      {:ok, payload} ->
        with {:ok, host_session} <- extract_host_session(payload),
             session_token <- System.unique_integer([:positive, :monotonic]),
             :ok <- state.native.register_notifier(host_session, self(), session_token) do
          agent_session_id = synthetic_agent_session_id()

          {:reply, {:ok, %{agent_session_id: agent_session_id, status: :connected}},
           %{
             state
             | host_session: host_session,
               gateway_session_id: session_context.session_id,
               agent_session_id: agent_session_id,
               session_token: session_token,
               status: :idle,
               current_run: nil,
               pending_events: :queue.new()
           }}
        else
          :error ->
            {:reply, {:error, :contract_failed}, state}

          {:error, reason} ->
            {:reply, {:error, normalize_runtime_error(reason)}, state}
        end

      other ->
        {:reply, other, state}
    end
  end

  def handle_call({:submit_turn, %TurnEnvelope{} = _turn_envelope}, _from, %{host_session: nil} = state) do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call({:submit_turn, %TurnEnvelope{} = _turn_envelope}, _from, %{status: :running} = state) do
    {:reply, {:error, :session_busy}, state}
  end

  def handle_call({:submit_turn, %TurnEnvelope{} = turn_envelope}, _from, state) do
    request_json =
      Jason.encode!(%{
        message: turn_envelope.user_text,
        images: [],
        delivery_mode: "immediate"
      })

    case state.native.send_message(state.host_session, request_json) do
      :ok ->
        {:reply, :ok,
         state
         |> ensure_poll_timer()
         |> put_current_run(turn_envelope)}

      {:error, reason} ->
        {:reply, {:error, normalize_runtime_error(reason)}, state}

      other ->
        {:reply, other, state}
    end
  end

  def handle_call({:send_control, %ControlMessage{} = _control_message}, _from, %{host_session: nil} = state) do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call({:send_control, %ControlMessage{} = control_message}, _from, state) do
    delivery_mode =
      case control_message.kind do
        :steer -> "steer"
        :follow_up -> "follow_up"
        _ -> nil
      end

    if is_nil(delivery_mode) do
      {:reply, {:error, :unsupported_control}, state}
    else
      request_json =
        Jason.encode!(%{
          message: control_message.text,
          images: [],
          delivery_mode: delivery_mode
        })

      case state.native.send_message(state.host_session, request_json) do
        :ok -> {:reply, :ok, state}
        {:error, reason} -> {:reply, {:error, normalize_runtime_error(reason)}, state}
        other -> {:reply, other, state}
      end
    end
  end

  def handle_call({:recv_event, _timeout}, _from, %{recv_from: recv_from} = state)
      when not is_nil(recv_from) do
    {:reply, {:error, :recv_waiter_already_registered}, state}
  end

  def handle_call({:recv_event, _timeout}, _from, %{host_session: nil} = state) do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call({:recv_event, timeout}, from, state) do
    case :queue.out(state.pending_events) do
      {{:value, event}, rest} ->
        {:reply, {:ok, event}, %{state | pending_events: rest}}

      {:empty, _queue} ->
        request_ref = make_ref()
        timer_ref = Process.send_after(self(), {:recv_timeout, request_ref}, timeout)

        state =
          %{state | recv_from: from, recv_request_ref: request_ref, recv_timer_ref: timer_ref}
          |> ensure_poll_timer()
          |> drain_events()

        {:noreply, state}
    end
  end

  def handle_call(:abort_turn, _from, state) do
    if is_nil(state.host_session) do
      {:reply, {:error, :session_not_open}, state}
    else
      case state.native.abort(state.host_session) do
        :ok -> {:reply, :ok, state}
        {:error, reason} -> {:reply, {:error, normalize_runtime_error(reason)}, state}
        other -> {:reply, other, state}
      end
    end
  end

  @impl true
  def handle_info({:prehen_nif, session_token, host_session}, state) do
    if session_token == state.session_token and host_session == state.host_session do
      {:noreply, drain_events(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info(:poll, state) do
    {:noreply, state |> clear_poll_timer() |> drain_events() |> ensure_poll_timer()}
  end

  def handle_info(
        {:recv_timeout, request_ref},
        %{recv_request_ref: request_ref, recv_from: from} = state
      )
      when not is_nil(from) do
    GenServer.reply(from, {:error, :timeout})
    {:noreply, state |> clear_recv_waiter() |> maybe_clear_poll_timer()}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @host_session_max 18_446_744_073_709_551_615

  defp extract_host_session(%{host_session: host_session})
       when is_integer(host_session) and host_session >= 1 and host_session <= @host_session_max,
    do: {:ok, host_session}

  defp extract_host_session(host_session)
       when is_integer(host_session) and host_session >= 1 and host_session <= @host_session_max,
    do: {:ok, host_session}

  defp extract_host_session(_), do: :error

  defp synthetic_agent_session_id do
    "nif_session_" <> Integer.to_string(System.unique_integer([:positive]))
  end

  defp put_current_run(state, %TurnEnvelope{} = turn_envelope) do
    %{state | status: :running, current_run: %{message_id: turn_envelope.message_id, assistant_text: ""}}
  end

  defp ensure_poll_timer(%{poll_timer_ref: ref} = state) when is_reference(ref), do: state

  defp ensure_poll_timer(state) do
    if needs_polling?(state) do
      %{state | poll_timer_ref: Process.send_after(self(), :poll, state.poll_interval_ms)}
    else
      state
    end
  end

  defp needs_polling?(%{status: :running}), do: true
  defp needs_polling?(%{recv_from: recv_from}) when not is_nil(recv_from), do: true
  defp needs_polling?(_state), do: false

  defp clear_poll_timer(%{poll_timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | poll_timer_ref: nil}
  end

  defp clear_poll_timer(state), do: state

  defp clear_recv_waiter(state) do
    if state.recv_timer_ref, do: Process.cancel_timer(state.recv_timer_ref)

    %{
      state
      | recv_from: nil,
        recv_request_ref: nil,
        recv_timer_ref: nil
    }
  end

  defp drain_events(%{host_session: nil} = state), do: state

  defp drain_events(state) do
    case state.native.drain_events(state.host_session) do
      {:ok, events_json} ->
        with {:ok, raw_events} <- Jason.decode(events_json),
             true <- is_list(raw_events),
             filtered <- Enum.reject(raw_events, &match?(%{"type" => "session"}, &1)),
             {:ok, projected, next_state} <- project_events(filtered, state) do
          next_state
          |> enqueue_events(projected)
          |> maybe_complete_run(projected)
        else
          {:error, reason} ->
            fail_recv_waiter(state, normalize_runtime_error(reason))

          false ->
            fail_recv_waiter(state, :contract_failed)

          :error ->
            fail_recv_waiter(state, :contract_failed)
        end

      {:error, reason} ->
        fail_recv_waiter(state, normalize_runtime_error(reason))

      _other ->
        fail_recv_waiter(state, :contract_failed)
    end
  end

  defp project_events(raw_events, state) do
    Enum.reduce_while(raw_events, {:ok, [], state}, fn raw_event, {:ok, projected_acc, acc_state} ->
      case project_event(raw_event, acc_state) do
        {:ok, projected, next_state} ->
          {:cont, {:ok, projected_acc ++ projected, next_state}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp project_event(raw_event, state) do
    message_id =
      case state.current_run do
        %{message_id: message_id} when is_binary(message_id) -> message_id
        _ -> nil
      end

    raw_event = maybe_enrich_agent_end(raw_event, state)
    next_state = update_run_text(state, raw_event)

    if is_binary(message_id) do
      case EventProjector.project(raw_event, message_id: message_id) do
        {:ok, projected} ->
          {:ok, projected, next_state}

        {:error, :contract_failed} ->
          fallback_project_event(raw_event, message_id, next_state)

        {:error, reason} ->
          {:error, reason}
      end
    else
      case raw_event do
        %{"type" => "session"} -> {:ok, [], next_state}
        _ -> {:error, :contract_failed}
      end
    end
  end

  defp fallback_project_event(%{"type" => "agent_end"}, message_id, state) do
    {:ok, [%{"type" => "session.output.completed", "payload" => %{"message_id" => message_id}}], state}
  end

  defp fallback_project_event(_raw_event, _message_id, _state), do: {:error, :contract_failed}

  defp maybe_enrich_agent_end(
         %{"type" => "agent_end", "messages" => []} = raw_event,
         %{current_run: %{assistant_text: text}}
       )
       when is_binary(text) and text != "" do
    %{
      raw_event
      | "messages" => [
          %{
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => text}]
          }
        ]
    }
  end

  defp maybe_enrich_agent_end(raw_event, _state), do: raw_event

  defp update_run_text(%{current_run: nil} = state, _raw_event), do: state

  defp update_run_text(
         %{current_run: %{assistant_text: assistant_text}} = state,
         %{
           "type" => "message_update",
           "assistantMessageEvent" => %{"type" => "text_delta", "delta" => delta}
         }
       )
       when is_binary(delta) do
    put_in(state.current_run.assistant_text, assistant_text <> delta)
  end

  defp update_run_text(state, _raw_event), do: state

  defp maybe_complete_run(state, events) when is_list(events) do
    if Enum.any?(events, &match?(%{"type" => "session.output.completed"}, &1)) do
      state
      |> Map.merge(%{status: :idle, current_run: nil})
      |> maybe_clear_poll_timer()
    else
      state
    end
  end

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

  defp fail_recv_waiter(%{recv_from: recv_from} = state, reason) when not is_nil(recv_from) do
    GenServer.reply(recv_from, {:error, reason})
    state
    |> clear_recv_waiter()
    |> maybe_clear_poll_timer()
  end

  defp fail_recv_waiter(state, _reason), do: state

  defp maybe_clear_poll_timer(state) do
    if needs_polling?(state) do
      state
    else
      clear_poll_timer(state)
    end
  end

  defp normalize_runtime_error(reason)
       when reason in [
              :transport_unavailable,
              :session_not_open,
              :session_busy,
              :unsupported_control,
              :recv_waiter_already_registered,
              :timeout,
              :contract_failed
            ],
       do: reason

  defp normalize_runtime_error(_reason), do: :contract_failed

  defp host_session_config_json(%SessionContext{} = session_context) do
    config = %{
      model: session_context.model || "openai/gpt-5.4",
      session_dir: session_context.session_dir,
      session_id: session_context.session_id,
      workspace: session_context.workspace,
      system_prompt: session_context.system_prompt || "You are Prehen Agent.",
      base_url: local_llm_gateway_base_url(),
      api_key: @local_gateway_api_key,
      mcp_url: session_context.mcp_url,
      mcp_token: session_context.mcp_token
    }

    Jason.encode!(config)
  end

  defp local_llm_gateway_base_url do
    "http://127.0.0.1:#{endpoint_port()}/llm/openai/v1"
  end

  defp endpoint_port do
    endpoint_config = Application.get_env(:prehen, PrehenWeb.Endpoint, [])
    http = Keyword.get(endpoint_config, :http, [])
    Keyword.get(http, :port, 4000)
  end
end
