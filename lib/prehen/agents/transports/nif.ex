defmodule Prehen.Agents.Transports.Nif do
  @moduledoc false

  use GenServer

  alias Prehen.Agents.RuntimeContract
  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.EventProjector
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Transports.Nif.Native

  @behaviour Prehen.Agents.Runtime

  @implementation_unavailable {:error, :implementation_unavailable}
  @local_gateway_api_key "prehen-local-gateway"
  @recv_call_slack_ms 300
  @send_call_timeout_ms 30_000

  @impl Prehen.Agents.Runtime
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl Prehen.Agents.Runtime
  def open_session(runtime, %SessionContext{} = session_context) when is_pid(runtime) do
    GenServer.call(runtime, {:open_session, session_context})
  end

  def open_session(runtime, attrs) when is_pid(runtime) and is_map(attrs) do
    GenServer.call(runtime, {:open_session_wrapper, attrs})
  end

  @impl Prehen.Agents.Runtime
  def submit_turn(runtime, %TurnEnvelope{} = turn_envelope) when is_pid(runtime) do
    GenServer.call(runtime, {:submit_turn, turn_envelope}, @send_call_timeout_ms)
  end

  def send_message(runtime, attrs) when is_pid(runtime) and is_map(attrs) do
    GenServer.call(runtime, {:send_message_wrapper, attrs}, @send_call_timeout_ms)
  end

  @impl Prehen.Agents.Runtime
  def send_control(runtime, %ControlMessage{} = control_message) when is_pid(runtime) do
    GenServer.call(runtime, {:send_control, control_message}, @send_call_timeout_ms)
  end

  def send_control(runtime, attrs) when is_pid(runtime) and is_map(attrs) do
    GenServer.call(runtime, {:send_control_wrapper, attrs}, @send_call_timeout_ms)
  end

  @impl Prehen.Agents.Runtime
  def recv_event(runtime, timeout \\ 5_000) when is_pid(runtime) do
    GenServer.call(runtime, {:recv_event, timeout}, timeout + @recv_call_slack_ms)
  end

  @impl Prehen.Agents.Runtime
  def support_check(%SessionConfig{} = session_config) do
    native = native_module_for_support_check(session_config)

    case probe_native_availability(native) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def support_check(_session_config), do: {:error, :invalid_session_config}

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
    poll_interval_ms = normalize_poll_interval(Keyword.get(opts, :poll_interval_ms, 100))

    {:ok,
     %{
       native: native,
       base_session_config: Keyword.get(opts, :session_config),
       host_session: nil,
       gateway_session_id: nil,
       agent_session_id: nil,
       session_token: nil,
       status: :idle,
       current_run: nil,
       pending_events: :queue.new(),
       pending_run_contexts: :queue.new(),
       recv_from: nil,
       recv_request_ref: nil,
       recv_timer_ref: nil,
       poll_timer_ref: nil,
       poll_interval_ms: poll_interval_ms,
       outbound_queue: :queue.new(),
       inflight_send_ref: nil,
       inflight_send_entry: nil,
       last_activity_at: now_ms(),
       idle_since: now_ms(),
       idle_timer_ref: nil,
       idle_timer_generation: 0,
       idle_deadline_ms: nil,
       idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, 300_000)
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

  def handle_call({:open_session_wrapper, attrs}, from, state) do
    with {:ok, session_context} <- wrapper_session_context(state, attrs) do
      handle_call({:open_session, session_context}, from, state)
    else
      {:error, reason} ->
        {:reply, {:error, normalize_capability_error(reason)}, state}
    end
  end

  def handle_call({:open_session, %SessionContext{} = session_context}, _from, state) do
    with :ok <- ensure_session_dir(session_context),
         config_json = host_session_config_json(session_context),
         {:ok, payload} <- normalize_native_reply(state.native.open_session(config_json)),
         {:ok, host_session} <- extract_host_session(payload) do
      session_token = System.unique_integer([:positive, :monotonic])

      case normalize_native_reply(
             state.native.register_notifier(host_session, self(), session_token)
           ) do
        :ok ->
          agent_session_id = synthetic_agent_session_id()

          open_state = %{
            state
            | host_session: host_session,
              gateway_session_id: session_context.session_id,
              agent_session_id: agent_session_id,
              session_token: session_token,
              status: :idle,
              current_run: nil,
              pending_events: :queue.new(),
              pending_run_contexts: :queue.new(),
              outbound_queue: :queue.new(),
              inflight_send_ref: nil,
              inflight_send_entry: nil
          }

          {:reply, {:ok, %{agent_session_id: agent_session_id, status: :connected}},
           mark_idle(open_state)}

        {:error, reason} ->
          maybe_close_host_session(state.native, {:ok, host_session})
          {:reply, {:error, normalize_runtime_error(reason)}, state}

        _other ->
          maybe_close_host_session(state.native, {:ok, host_session})
          {:reply, {:error, :contract_failed}, state}
      end
    else
      :error ->
        {:reply, {:error, :contract_failed}, state}

      {:error, reason} ->
        {:reply, {:error, normalize_runtime_error(reason)}, state}

      _other ->
        {:reply, {:error, :contract_failed}, state}
    end
  end

  def handle_call(
        {:submit_turn, %TurnEnvelope{} = _turn_envelope},
        _from,
        %{status: :closed} = state
      ) do
    {:reply, {:error, :closed}, state}
  end

  def handle_call(
        {:submit_turn, %TurnEnvelope{} = _turn_envelope},
        _from,
        %{host_session: nil} = state
      ) do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call(
        {:submit_turn, %TurnEnvelope{} = _turn_envelope},
        _from,
        %{status: status} = state
      )
      when status in [:running, :closing] do
    {:reply, {:error, :session_busy}, state}
  end

  def handle_call({:submit_turn, %TurnEnvelope{} = _turn_envelope}, _from, state)
      when not is_nil(state.current_run) or is_reference(state.inflight_send_ref) do
    {:reply, {:error, :session_busy}, state}
  end

  def handle_call({:submit_turn, %TurnEnvelope{} = turn_envelope}, from, state) do
    if :queue.is_empty(state.outbound_queue) and :queue.is_empty(state.pending_run_contexts) do
      request_json =
        Jason.encode!(%{
          message: turn_envelope.user_text,
          images: [],
          delivery_mode: "immediate"
        })

      {:noreply,
       state
       |> Map.put(:pending_events, :queue.new())
       |> enqueue_outbound(%{
         from: from,
         request_json: request_json,
         run_context: %{message_id: turn_envelope.message_id},
         kind: :submit_turn
       })
       |> maybe_start_next_send()}
    else
      {:reply, {:error, :session_busy}, state}
    end
  end

  def handle_call({:send_message_wrapper, attrs}, from, state) do
    with {:ok, turn_envelope} <- TurnEnvelope.new(attrs) do
      handle_call({:submit_turn, turn_envelope}, from, state)
    else
      {:error, reason} ->
        {:reply, {:error, normalize_capability_error(reason)}, state}
    end
  end

  def handle_call(
        {:send_control, %ControlMessage{} = _control_message},
        _from,
        %{status: :closed} = state
      ) do
    {:reply, {:error, :closed}, state}
  end

  def handle_call(
        {:send_control, %ControlMessage{} = _control_message},
        _from,
        %{host_session: nil} = state
      ) do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call({:send_control, %ControlMessage{} = _control_message}, _from, %{status: :closing} = state) do
    {:reply, {:error, :session_busy}, state}
  end

  def handle_call({:send_control_wrapper, attrs}, from, state) do
    with {:ok, control_message} <- ControlMessage.new(attrs) do
      handle_call({:send_control, control_message}, from, state)
    else
      {:error, reason} ->
        {:reply, {:error, normalize_capability_error(reason)}, state}
    end
  end

  def handle_call({:send_control, %ControlMessage{} = control_message}, from, state) do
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

      run_context =
        case control_message.kind do
          :follow_up ->
            %{message_id: nil}

          :steer ->
            if pending_or_active_run?(state) do
              nil
            else
              %{message_id: nil}
            end
        end

      {:noreply,
       state
       |> enqueue_outbound(%{
         from: from,
         request_json: request_json,
         run_context: run_context,
         kind: {:control, control_message.kind}
       })
       |> maybe_start_next_send()}
    end
  end

  def handle_call({:recv_event, _timeout}, _from, %{recv_from: recv_from} = state)
      when not is_nil(recv_from) do
    {:reply, {:error, :recv_waiter_already_registered}, state}
  end

  def handle_call({:recv_event, _timeout}, _from, %{host_session: nil, status: status} = state)
      when status != :closed do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call({:recv_event, timeout}, from, state) do
    case :queue.out(state.pending_events) do
      {{:value, event}, rest} ->
        {:reply, {:ok, event}, %{state | pending_events: rest}}

      {:empty, _queue} ->
        if state.status == :closed do
          {:reply, {:error, :closed}, state}
        else
          request_ref = make_ref()
          timer_ref = Process.send_after(self(), {:recv_timeout, request_ref}, timeout)

          state =
            %{state | recv_from: from, recv_request_ref: request_ref, recv_timer_ref: timer_ref}
            |> ensure_poll_timer()
            |> drain_events()

          {:noreply, state}
        end
    end
  end

  def handle_call(:abort_turn, _from, state) do
    if is_nil(state.host_session) do
      {:reply, {:error, :session_not_open}, state}
    else
      case state.native.abort(state.host_session) do
        :ok -> {:reply, :ok, state}
        {:error, reason} -> {:reply, {:error, normalize_runtime_error(reason)}, state}
        other -> {:reply, {:error, normalize_runtime_error(other)}, state}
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

  def handle_info(
        {:native_send_result, send_task_ref, result},
        %{inflight_send_ref: send_task_ref, inflight_send_entry: entry} = state
      ) do
    state = %{state | inflight_send_ref: nil, inflight_send_entry: nil}

    case normalize_native_reply(result) do
      :ok ->
        GenServer.reply(entry.from, :ok)

        {:noreply,
         state
         |> maybe_enqueue_run_context(entry.run_context)
         |> maybe_start_next_send()
         |> drain_events()}

      {:error, reason} ->
        normalized = normalize_runtime_error(reason)
        GenServer.reply(entry.from, {:error, normalized})
        {:noreply, state |> fail_pending_outbound_queue(normalized) |> fail_drain(normalized)}
    end
  end

  def handle_info({:native_send_result, _send_task_ref, _result}, state), do: {:noreply, state}

  def handle_info(:poll, state) do
    {:noreply, state |> clear_poll_timer() |> drain_events() |> ensure_poll_timer()}
  end

  def handle_info({:idle_timeout, generation}, %{idle_timer_generation: generation} = state) do
    state = %{state | idle_timer_ref: nil, idle_deadline_ms: nil}

    cond do
      state.status != :idle ->
        {:noreply, state}

      not is_nil(state.inflight_send_ref) or not :queue.is_empty(state.outbound_queue) ->
        {:noreply, state}

      is_nil(state.host_session) ->
        {:noreply, state}

      true ->
        case state.native.close_session(state.host_session) do
          :ok ->
            {:noreply,
             state
             |> Map.put(:status, :closing)
             |> clear_poll_timer()
             |> ensure_poll_timer()}

          {:error, reason} ->
            {:stop, {:wrapper_error, normalize_runtime_error(reason)}, state}

          other ->
            {:stop, {:wrapper_error, normalize_runtime_error(other)}, state}
        end
    end
  end

  def handle_info({:idle_timeout, _generation}, state), do: {:noreply, state}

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

  defp start_native_send(%{host_session: host_session, native: native} = state, request_json)
       when is_integer(host_session) and is_binary(request_json) do
    owner = self()
    send_task_ref = make_ref()

    _pid =
      spawn(fn ->
        result =
          try do
            native.send_message(host_session, request_json)
          rescue
            _error -> {:error, :contract_failed}
          catch
            :exit, reason -> {:error, reason}
            kind, reason -> {:error, {kind, reason}}
          end

        send(owner, {:native_send_result, send_task_ref, result})
      end)

    state
    |> mark_active()
    |> Map.put(:inflight_send_ref, send_task_ref)
  end

  defp ensure_poll_timer(%{poll_timer_ref: ref} = state) when is_reference(ref), do: state

  defp ensure_poll_timer(state) do
    if needs_polling?(state) do
      %{state | poll_timer_ref: Process.send_after(self(), :poll, state.poll_interval_ms)}
    else
      state
    end
  end

  defp needs_polling?(%{status: status}) when status in [:running, :closing], do: true
  defp needs_polling?(%{inflight_send_ref: ref}) when is_reference(ref), do: true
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
          |> maybe_clear_poll_timer()
        else
          {:error, reason} ->
            fail_drain(state, normalize_runtime_error(reason))

          false ->
            fail_drain(state, :contract_failed)

          :error ->
            fail_drain(state, :contract_failed)
        end

      {:error, reason} ->
        fail_drain(state, normalize_runtime_error(reason))

      _other ->
        fail_drain(state, :contract_failed)
    end
  end

  defp project_events(raw_events, state) do
    Enum.reduce_while(raw_events, {:ok, [], state}, fn raw_event,
                                                       {:ok, projected_acc, acc_state} ->
      case project_event(raw_event, acc_state) do
        {:ok, projected, next_state} ->
          {:cont, {:ok, Enum.reverse(projected, projected_acc), next_state}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, projected_acc, next_state} -> {:ok, Enum.reverse(projected_acc), next_state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp project_event(raw_event, state) do
    case frame_type(raw_event) do
      "run_started" ->
        {:ok, [raw_event], start_projected_run(state)}

      type when type in ["run_completed", "run_aborted", "run_failed"] ->
        {:ok, [raw_event], finish_projected_run(state)}

      type when type in ["session_closing", "session_closed"] ->
        {:ok, [raw_event], advance_session_lifecycle(state, type)}

      _ ->
        {project_state, projected_run_started?} = maybe_start_projected_run_for_event(state, raw_event)

        case project_runtime_event(raw_event, project_state) do
          {:ok, projected, next_state} ->
            lifecycle = if projected_run_started?, do: [%{"type" => "run_started"}], else: []
            {:ok, lifecycle ++ projected, next_state}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp project_runtime_event(raw_event, state) do
    case state.current_run do
      %{message_id: message_id} when is_binary(message_id) ->
        case EventProjector.project(raw_event, message_id: message_id) do
          {:ok, projected} -> {:ok, projected, maybe_complete_projected_run(state, raw_event, projected)}
          {:error, reason} -> {:error, reason}
        end

      %{message_id: nil} ->
        case raw_event do
          %{"type" => "error"} = error_event ->
            EventProjector.project(error_event)
            |> case do
              {:ok, projected} -> {:ok, projected, state}
              {:error, reason} -> {:error, reason}
            end

          %{"type" => type} when type in ["message_update", "agent_end"] ->
            {:ok, [], maybe_complete_projected_run(state, raw_event, [])}

          _ ->
            {:error, :contract_failed}
        end

      _ ->
        case raw_event do
          %{"type" => "session"} -> {:ok, [], state}
          _ -> {:error, :contract_failed}
        end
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

  defp fail_drain(state, reason) do
    state
    |> fail_recv_waiter(reason)
    |> Map.merge(%{
      status: :idle,
      current_run: nil,
      inflight_send_ref: nil,
      inflight_send_entry: nil,
      pending_run_contexts: :queue.new()
    })
    |> maybe_clear_poll_timer()
  end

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
              :closed,
              :contract_failed
            ],
       do: reason

  defp normalize_runtime_error(reason) when is_binary(reason) and byte_size(reason) > 0,
    do: reason

  defp normalize_runtime_error({:error, reason}), do: normalize_runtime_error(reason)
  defp normalize_runtime_error(_reason), do: :contract_failed

  defp normalize_native_reply(:ok), do: :ok
  defp normalize_native_reply({:ok, payload}), do: {:ok, payload}
  defp normalize_native_reply({:error, reason}), do: {:error, reason}
  defp normalize_native_reply(other), do: {:error, other}

  defp enqueue_outbound(%{outbound_queue: queue} = state, entry) when is_map(entry) do
    %{state | outbound_queue: :queue.in(entry, queue)}
  end

  defp maybe_start_next_send(%{inflight_send_ref: ref} = state) when is_reference(ref), do: state

  defp maybe_start_next_send(%{host_session: nil} = state), do: state

  defp maybe_start_next_send(%{outbound_queue: queue} = state) do
    case :queue.out(queue) do
      {{:value, entry}, rest} ->
        state
        |> Map.put(:outbound_queue, rest)
        |> Map.put(:inflight_send_entry, entry)
        |> start_native_send(entry.request_json)
        |> mark_active()
        |> ensure_poll_timer()

      {:empty, _queue} ->
        state
    end
  end

  defp maybe_enqueue_run_context(state, nil), do: state

  defp maybe_enqueue_run_context(%{pending_run_contexts: queue} = state, run_context) do
    %{state | pending_run_contexts: :queue.in(run_context, queue)}
  end

  defp pending_or_active_run?(%{current_run: current_run, pending_run_contexts: queue}) do
    not is_nil(current_run) or not :queue.is_empty(queue)
  end

  defp start_projected_run(%{pending_run_contexts: queue} = state) do
    case :queue.out(queue) do
      {{:value, run_context}, rest} ->
        state
        |> Map.put(:pending_run_contexts, rest)
        |> Map.put(:current_run, run_context)
        |> mark_running()

      {:empty, _queue} ->
        state
        |> Map.put(:current_run, %{message_id: nil})
        |> mark_running()
    end
  end

  defp finish_projected_run(state) do
    state =
      state
      |> Map.put(:current_run, nil)
      |> refresh_activity()

    if :queue.is_empty(state.pending_run_contexts) do
      mark_idle(state)
    else
      %{state | status: :running, idle_since: nil}
    end
  end

  defp advance_session_lifecycle(state, "session_closing") do
    state
    |> clear_idle_timer()
    |> Map.put(:status, :closing)
    |> refresh_activity()
  end

  defp advance_session_lifecycle(state, "session_closed") do
    state
    |> clear_idle_timer()
    |> fail_outbound_waiters(:closed)
    |> Map.put(:status, :closed)
    |> Map.put(:current_run, nil)
    |> Map.put(:host_session, nil)
    |> Map.put(:session_token, nil)
    |> refresh_activity()
  end

  defp frame_type(%{"type" => type}) when is_binary(type), do: type

  defp frame_type(frame) when is_map(frame) do
    case frame[:type] do
      type when is_binary(type) -> type
      _ -> nil
    end
  end

  defp maybe_start_projected_run_for_event(%{current_run: nil} = state, raw_event) do
    if startable_runtime_event?(raw_event) and not :queue.is_empty(state.pending_run_contexts) do
      {start_projected_run(state), true}
    else
      {state, false}
    end
  end

  defp maybe_start_projected_run_for_event(state, _raw_event), do: {state, false}

  defp startable_runtime_event?(%{"type" => type}) when type in ["message_update", "agent_end", "error"],
    do: true

  defp startable_runtime_event?(_raw_event), do: false

  defp maybe_complete_projected_run(state, %{"type" => "agent_end"}, _projected),
    do: finish_projected_run(state)

  defp maybe_complete_projected_run(state, _raw_event, _projected), do: state

  defp mark_active(state) do
    state
    |> clear_idle_timer()
    |> refresh_activity()
    |> Map.put(:idle_since, nil)
  end

  defp mark_running(state) do
    state
    |> mark_active()
    |> Map.put(:status, :running)
    |> Map.put(:idle_since, nil)
  end

  defp mark_idle(state) do
    idle_since = now_ms()

    state
    |> refresh_activity()
    |> Map.put(:status, :idle)
    |> Map.put(:idle_since, idle_since)
    |> maybe_schedule_idle_timer()
  end

  defp refresh_activity(state), do: %{state | last_activity_at: now_ms()}

  defp maybe_schedule_idle_timer(%{idle_timeout_ms: timeout_ms} = state) when timeout_ms <= 0, do: state

  defp maybe_schedule_idle_timer(%{idle_timer_ref: ref} = state) when is_reference(ref), do: state

  defp maybe_schedule_idle_timer(state) do
    if state.status == :idle and is_integer(state.host_session) and is_nil(state.inflight_send_ref) and
         :queue.is_empty(state.outbound_queue) do
      generation = state.idle_timer_generation + 1
      deadline_ms = now_ms() + state.idle_timeout_ms
      timer_ref = Process.send_after(self(), {:idle_timeout, generation}, state.idle_timeout_ms)

      %{
        state
        | idle_timer_ref: timer_ref,
          idle_timer_generation: generation,
          idle_deadline_ms: deadline_ms
      }
    else
      state
    end
  end

  defp clear_idle_timer(%{idle_timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | idle_timer_ref: nil, idle_deadline_ms: nil, idle_timer_generation: state.idle_timer_generation + 1}
  end

  defp clear_idle_timer(state), do: state

  defp fail_outbound_waiters(%{inflight_send_entry: inflight_entry, outbound_queue: queue} = state, reason) do
    if is_map(inflight_entry) and inflight_entry[:from] do
      GenServer.reply(inflight_entry.from, {:error, reason})
    end

    queue
    |> :queue.to_list()
    |> Enum.each(fn
      %{from: from} when not is_nil(from) -> GenServer.reply(from, {:error, reason})
      _ -> :ok
    end)

    %{state | inflight_send_ref: nil, inflight_send_entry: nil, outbound_queue: :queue.new()}
  end

  defp fail_pending_outbound_queue(%{outbound_queue: queue} = state, reason) do
    queue
    |> :queue.to_list()
    |> Enum.each(fn
      %{from: from} when not is_nil(from) -> GenServer.reply(from, {:error, reason})
      _ -> :ok
    end)

    %{state | outbound_queue: :queue.new()}
  end

  defp maybe_close_host_session(native, {:ok, host_session})
       when is_atom(native) and is_integer(host_session) do
    try do
      native.close_session(host_session)
    rescue
      _error -> :ok
    catch
      _kind, _reason -> :ok
    end
  end

  defp maybe_close_host_session(_native, _host_session), do: :ok

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp ensure_session_dir(%SessionContext{session_dir: session_dir}) when is_binary(session_dir) do
    case File.mkdir_p(session_dir) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_poll_interval(value) when is_integer(value) and value > 0, do: value
  defp normalize_poll_interval(_value), do: 1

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

  defp wrapper_session_context(%{base_session_config: %SessionConfig{} = session_config}, attrs) do
    with {:ok, runtime_model} <- RuntimeContract.runtime_model(session_config) do
      SessionContext.new(%{
        agent_id: session_config.profile_name,
        runtime_id: session_config.runtime_id,
        session_id: Map.get(attrs, :gateway_session_id) || Map.get(attrs, "gateway_session_id"),
        session_dir: session_config.session_dir,
        workspace: session_config.workspace,
        model: runtime_model,
        system_prompt: session_config.system_prompt,
        mcp_url: Map.get(attrs, :mcp_url) || Map.get(attrs, "mcp_url"),
        mcp_token: Map.get(attrs, :mcp_token) || Map.get(attrs, "mcp_token")
      })
    else
      {:error, _reason} -> {:error, %{reason: :capability_failed}}
    end
  end

  defp wrapper_session_context(_state, _attrs), do: {:error, %{reason: :capability_failed}}

  defp native_module_for_support_check(%SessionConfig{implementation: implementation}) do
    opts =
      cond do
        is_map(implementation) -> Map.get(implementation, :opts) || Map.get(implementation, "opts") || %{}
        true -> %{}
      end

    case opts do
      %{native_module: native} when is_atom(native) -> native
      %{"native_module" => native} when is_atom(native) -> native
      _ -> Native
    end
  end

  defp probe_native_availability(native) when is_atom(native) do
    with {:module, ^native} <- Code.ensure_loaded(native) do
      case safe_native_availability_probe(native) do
        :ok -> :ok
        {:error, :implementation_unavailable} -> @implementation_unavailable
        _ -> @implementation_unavailable
      end
    else
      _ -> @implementation_unavailable
    end
  end

  defp probe_native_availability(_native), do: {:error, :implementation_unavailable}

  defp safe_native_availability_probe(native) do
    try do
      native.availability()
    rescue
      _error -> {:error, :implementation_unavailable}
    catch
      :exit, _reason -> {:error, :implementation_unavailable}
      _kind, _reason -> {:error, :implementation_unavailable}
    end
  end

  defp normalize_capability_error(%{reason: :capability_failed, detail: detail}), do: detail
  defp normalize_capability_error(%{reason: :capability_failed}), do: :contract_failed
  defp normalize_capability_error(reason), do: reason

  defp local_llm_gateway_base_url do
    "http://127.0.0.1:#{endpoint_port()}/llm/openai/v1"
  end

  defp endpoint_port do
    endpoint_config = Application.get_env(:prehen, PrehenWeb.Endpoint, [])
    http = Keyword.get(endpoint_config, :http, [])
    Keyword.get(http, :port, 4000)
  end
end
