defmodule Prehen.Gateway.SessionWorker do
  @moduledoc false

  use GenServer
  require Logger

  alias Prehen.Agents.Envelope
  alias Prehen.Agents.PromptContext
  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.SessionConfig
  alias Prehen.Gateway.InboxProjection
  alias Prehen.Gateway.SessionRegistry
  alias Prehen.MCP.SessionAuth
  alias Prehen.Observability.TraceCollector
  alias Prehen.Tools.Names

  @recv_poll_timeout_ms 100
  @startup_timeout_ms 20_000
  @submit_timeout_ms 30_000

  def start_session(%SessionConfig{} = session_config, opts \\ []) do
    gateway_session_id = Keyword.get(opts, :gateway_session_id, gen_gateway_session_id())

    :ok =
      SessionRegistry.put(
        route_state(session_config, gateway_session_id, %{
          worker_pid: nil,
          status: :starting
        })
      )

    child_opts = [
      gateway_session_id: gateway_session_id,
      session_config: session_config,
      test_pid: Keyword.get(opts, :test_pid)
    ]

    implementation_opts =
      session_config
      |> Map.get(:implementation, %{})
      |> Map.get(:opts, %{})
      |> Enum.to_list()

    child_opts = Keyword.merge(child_opts, implementation_opts)

    case DynamicSupervisor.start_child(
           Prehen.Gateway.SessionWorkerSupervisor,
           {__MODULE__, child_opts}
         ) do
      {:ok, worker_pid} ->
        {:ok,
         %{
           worker_pid: worker_pid,
           gateway_session_id: gateway_session_id
         }}

      {:error, reason} ->
        :ok =
          SessionRegistry.put(
            route_state(session_config, gateway_session_id, %{
              worker_pid: nil,
              status: :crashed
            })
          )

        {:error, normalize_start_error(reason)}
    end
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, timeout: @startup_timeout_ms)
  end

  def submit_message(worker, attrs) when is_pid(worker) and is_map(attrs) do
    GenServer.call(worker, {:submit_message, attrs}, @submit_timeout_ms)
  end

  def mcp_context(worker) when is_pid(worker) do
    GenServer.call(worker, :mcp_context)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    gateway_session_id = Keyword.fetch!(opts, :gateway_session_id)
    session_config = Keyword.fetch!(opts, :session_config)
    test_pid = Keyword.get(opts, :test_pid)
    now_ms = System.system_time(:millisecond)

    with {:ok, wrapper_module} <- wrapper_module(session_config),
         {:ok, wrapper} <-
           wrapper_module.start_link(session_config: session_config, test_pid: test_pid),
         {:ok, mcp_url} <- mcp_url(),
         {:ok, mcp_token} <-
           SessionAuth.issue(
             gateway_session_id,
             session_config.profile_name,
             capabilities: mcp_capabilities(),
             mount_table: session_config.mount_table
           ) do
      case wrapper_module.open_session(
             wrapper,
             open_session_attrs(session_config, gateway_session_id, mcp_url, mcp_token)
           ) do
        {:ok, opened} ->
          with {:ok, agent_session_id} <- fetch_agent_session_id(opened),
               :ok <-
                 SessionRegistry.put(
                   route_state(session_config, gateway_session_id, %{
                     worker_pid: self(),
                     agent_session_id: agent_session_id,
                     status: :attached
                   })
                 ) do
            :ok =
              InboxProjection.session_started(%{
                session_id: gateway_session_id,
                agent_name: session_config.profile_name,
                created_at: now_ms
              })

            TraceCollector.record_sync(%{
              type: "agent.started",
              session_id: gateway_session_id,
              gateway_session_id: gateway_session_id,
              agent: session_config.profile_name,
              agent_session_id: agent_session_id
            })

            owner = self()
            receiver = spawn_link(fn -> recv_loop(owner, wrapper_module, wrapper) end)

            {:ok,
             %{
               gateway_session_id: gateway_session_id,
               agent_name: session_config.profile_name,
               agent_session_id: agent_session_id,
               wrapper_module: wrapper_module,
               wrapper: wrapper,
               receiver: receiver,
               test_pid: test_pid,
               seq: 0,
               session_config: session_config,
               mcp_token: mcp_token,
               mcp_context: %{
                 session_id: gateway_session_id,
                 profile_id: session_config.profile_name,
                 capabilities: mcp_capabilities(),
                 mount_table: session_config.mount_table
               }
             }}
          else
            {:error, reason} ->
              SessionAuth.invalidate(mcp_token)
              safe_stop_wrapper(wrapper_module, wrapper)
              {:stop, reason}
          end

        {:error, reason} ->
          SessionAuth.invalidate(mcp_token)
          safe_stop_wrapper(wrapper_module, wrapper)
          {:stop, reason}

        other ->
          SessionAuth.invalidate(mcp_token)
          safe_stop_wrapper(wrapper_module, wrapper)
          {:stop, other}
      end
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:submit_message, attrs}, _from, state) do
    message = Map.put(attrs, :agent_session_id, state.agent_session_id)
    maybe_project_user_message(state.gateway_session_id, message)

    case dispatch_request(message) do
      {:ok, dispatch} ->
        send(self(), dispatch)
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:mcp_context, _from, state) do
    reply =
      case {Map.get(state, :mcp_token), Map.get(state, :mcp_context)} do
        {token, context} when is_binary(token) and token != "" and is_map(context) ->
          {:ok, %{token: token, context: context}}

        _ ->
          {:error, :not_found}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_info({:wrapper_event, frame}, state) when is_map(frame) do
    type = frame_value(frame, "type")
    payload = frame_value(frame, "payload") || %{}
    state = project_wrapper_frame(state, frame)

    if dispatch_wrapper_frame?(type) do
      event =
        Envelope.build(type, %{
          gateway_session_id: state.gateway_session_id,
          agent_session_id: frame_value(payload, "agent_session_id") || state.agent_session_id,
          agent: state.agent_name,
          seq: state.seq + 1,
          payload: payload,
          metadata: %{}
        })

      dispatch_event(state, event)
      {:noreply, %{state | seq: state.seq + 1}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:dispatch_submit_message, message}, state) when is_map(message) do
    case state.wrapper_module.send_message(state.wrapper, message) do
      :ok ->
        {:noreply, state}

      {:error, :closed} ->
        {:stop, :normal, state}

      {:error, reason} ->
        {:stop, {:wrapper_error, reason}, state}
    end
  end

  def handle_info({:dispatch_send_control, control}, state) do
    case state.wrapper_module.send_control(state.wrapper, control) do
      :ok ->
        {:noreply, state}

      {:error, :closed} ->
        {:stop, :normal, state}

      {:error, reason} ->
        {:stop, {:wrapper_error, reason}, state}
    end
  end

  def handle_info({:wrapper_error, reason}, state) do
    case reason do
      :closed -> {:stop, :normal, state}
      _ -> {:stop, {:wrapper_error, reason}, state}
    end
  end

  def handle_info({:EXIT, wrapper, reason}, %{wrapper: wrapper} = state) do
    case reason do
      :normal -> {:stop, :normal, state}
      :shutdown -> {:stop, :shutdown, state}
      {:shutdown, _} = shutdown -> {:stop, shutdown, state}
      _ -> {:stop, {:wrapper_exit, reason}, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    terminal_status = terminal_status(reason)

    :ok = maybe_invalidate_mcp_token(state)

    TraceCollector.record_sync(%{
      type: "agent.stopped",
      session_id: state.gateway_session_id,
      gateway_session_id: state.gateway_session_id,
      agent: state.agent_name,
      agent_session_id: state.agent_session_id
    })

    :ok =
      InboxProjection.session_stopped(%{
        session_id: state.gateway_session_id,
        agent_name: state.agent_name,
        status: terminal_status
      })

    :ok =
      SessionRegistry.put(%{
        gateway_session_id: state.gateway_session_id,
        status: terminal_status,
        worker_pid: nil
      })

    safe_stop_wrapper(state.wrapper_module, state.wrapper)

    :ok
  end

  defp dispatch_event(state, event) do
    TraceCollector.record_sync(event)

    if is_pid(state.test_pid) do
      send(state.test_pid, {:gateway_event, event})
    end

    Phoenix.PubSub.broadcast(
      Prehen.PubSub,
      "session:#{state.gateway_session_id}",
      {:gateway_event, event}
    )
  end

  defp recv_loop(owner, wrapper_module, wrapper) do
    case wrapper_module.recv_event(wrapper, @recv_poll_timeout_ms) do
      {:ok, event} ->
        send(owner, {:wrapper_event, event})
        recv_loop(owner, wrapper_module, wrapper)

      {:error, :timeout} ->
        recv_loop(owner, wrapper_module, wrapper)

      {:error, reason} ->
        send(owner, {:wrapper_error, reason})
    end
  catch
    :exit, reason ->
      send(owner, {:wrapper_error, reason})
  end

  defp wrapper_module(%SessionConfig{implementation: implementation})
       when is_map(implementation) do
    case Map.get(implementation, :module) || Map.get(implementation, "module") do
      module when is_atom(module) -> {:ok, module}
      _ -> {:error, :unsupported_implementation_module}
    end
  end

  defp wrapper_module(_session_config), do: {:error, :unsupported_implementation_module}

  defp safe_stop_wrapper(wrapper_module, wrapper)
       when is_atom(wrapper_module) and is_pid(wrapper) do
    try do
      wrapper_module.stop(wrapper)
      :ok
    rescue
      _error -> :ok
    catch
      :exit, _reason -> :ok
    end
  end

  defp safe_stop_wrapper(_wrapper_module, _wrapper), do: :ok

  defp maybe_invalidate_mcp_token(%{mcp_token: token}) when is_binary(token) and token != "" do
    SessionAuth.invalidate(token)
  end

  defp maybe_invalidate_mcp_token(_state), do: :ok

  defp project_wrapper_frame(state, %{"type" => "run_started"}) do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: state.gateway_session_id,
        status: :running
      })

    state
  end

  defp project_wrapper_frame(state, %{"type" => type}) when type in ["run_completed", "run_aborted", "run_failed"] do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: state.gateway_session_id,
        status: :idle
      })

    state
  end

  defp project_wrapper_frame(state, %{"type" => "session_closing"}) do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: state.gateway_session_id,
        status: :stopping
      })

    state
  end

  defp project_wrapper_frame(state, %{"type" => "session_closed"}) do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: state.gateway_session_id,
        status: :stopped
      })

    state
  end

  defp project_wrapper_frame(state, %{"type" => "session.output.delta", "payload" => payload})
       when is_map(payload) do
    :ok =
      SessionRegistry.put(%{
        gateway_session_id: state.gateway_session_id,
        status: :running
      })

    with {:ok, message_id} <- fetch_optional_binary(payload, "message_id"),
         {:ok, text} <- fetch_optional_binary(payload, "text") do
      InboxProjection.agent_delta(%{
        session_id: state.gateway_session_id,
        message_id: message_id,
        text: text
      })
    else
      _ -> :ok
    end

    state
  end

  defp project_wrapper_frame(state, %{"type" => "session.output.completed", "payload" => payload})
       when is_map(payload) do
    with {:ok, message_id} <- fetch_optional_binary(payload, "message_id") do
      :ok =
        SessionRegistry.put(%{
          gateway_session_id: state.gateway_session_id,
          status: :idle
        })

      InboxProjection.agent_completed(%{
        session_id: state.gateway_session_id,
        message_id: message_id
      })
    else
      _ -> :ok
    end

    state
  end

  defp project_wrapper_frame(state, _frame), do: state

  defp dispatch_wrapper_frame?(type) when is_binary(type) do
    String.starts_with?(type, "session.") or String.starts_with?(type, "ai.")
  end

  defp dispatch_wrapper_frame?(_type), do: false

  defp frame_value(map, key) when is_binary(key) do
    Map.get(map, key) || Map.get(map, existing_atom(key))
  end

  defp extract_user_text(parts) when is_list(parts) do
    parts
    |> Enum.flat_map(fn
      %{type: "text", text: text} when is_binary(text) -> [text]
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("")
  end

  defp extract_user_text(_parts), do: ""

  defp maybe_project_user_message(session_id, message) when is_map(message) do
    case Map.get(message, :message_id) do
      message_id when is_binary(message_id) and message_id != "" ->
        InboxProjection.user_message(%{
          session_id: session_id,
          message_id: message_id,
          text: extract_user_text(Map.get(message, :parts, []))
        })

      _ ->
        :ok
    end
  end

  defp maybe_project_user_message(_session_id, _message), do: :ok

  defp dispatch_request(%{kind: kind} = message) when kind in [:steering, :steer, :follow_up] do
    control_kind =
      case kind do
        :follow_up -> :follow_up
        _ -> :steer
      end

    with {:ok, control} <-
           ControlMessage.new(%{kind: control_kind, text: extract_user_text(Map.get(message, :parts, []))}) do
      {:ok, {:dispatch_send_control, control}}
    end
  end

  defp dispatch_request(message) when is_map(message), do: {:ok, {:dispatch_submit_message, message}}

  defp fetch_optional_binary(map, key) when is_map(map) do
    case Map.get(map, key) || Map.get(map, existing_atom(key)) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp existing_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp fetch_agent_session_id(%{agent_session_id: agent_session_id})
       when is_binary(agent_session_id) and agent_session_id != "" do
    {:ok, agent_session_id}
  end

  defp fetch_agent_session_id(%{"agent_session_id" => agent_session_id})
       when is_binary(agent_session_id) and agent_session_id != "" do
    {:ok, agent_session_id}
  end

  defp fetch_agent_session_id(%{payload: payload}) when is_map(payload),
    do: fetch_agent_session_id(payload)

  defp fetch_agent_session_id(%{"payload" => payload}) when is_map(payload),
    do: fetch_agent_session_id(payload)

  defp fetch_agent_session_id(_opened), do: {:error, :missing_agent_session_id}

  defp open_session_attrs(
         %SessionConfig{} = session_config,
         gateway_session_id,
         mcp_url,
         mcp_token
       ) do
    %{
      gateway_session_id: gateway_session_id,
      agent: session_config.profile_name,
      profile_name: session_config.profile_name,
      provider: session_config.provider,
      model: session_config.model,
      prompt_profile: session_config.prompt_profile,
      workspace: session_config.workspace,
      mcp_url: mcp_url,
      mcp_token: mcp_token,
      prompt: prompt_context(session_config)
    }
  end

  defp prompt_context(%SessionConfig{} = session_config) do
    workspace =
      case session_config.workspace do
        workspace when is_binary(workspace) and workspace != "" -> %{root_dir: workspace}
        _ -> %{}
      end

    PromptContext.build(
      session_config,
      workspace: workspace,
      capabilities: %{skills: mcp_capabilities()}
    )
  end

  defp route_state(%SessionConfig{} = session_config, gateway_session_id, attrs) do
    Map.merge(
      %{
        gateway_session_id: gateway_session_id,
        agent_name: session_config.profile_name,
        provider: session_config.provider,
        model: session_config.model,
        prompt_profile: session_config.prompt_profile,
        workspace: session_config.workspace
      },
      attrs
    )
  end

  defp terminal_status(reason) do
    case reason do
      :normal -> :stopped
      :shutdown -> :stopped
      {:shutdown, _} -> :stopped
      _ -> :crashed
    end
  end

  defp normalize_start_error({:shutdown, reason}), do: normalize_start_error(reason)

  defp normalize_start_error({{_kind, reason}, _child}) when is_tuple(reason),
    do: normalize_start_error(reason)

  defp normalize_start_error({{_kind, reason}, _child}), do: normalize_start_error(reason)
  defp normalize_start_error({reason, _child}) when is_binary(reason), do: reason
  defp normalize_start_error({reason, _child}) when is_atom(reason), do: reason
  defp normalize_start_error(reason), do: reason

  defp gen_gateway_session_id do
    "gw_" <> Integer.to_string(System.unique_integer([:positive]))
  end

  defp mcp_capabilities do
    Names.all()
  end

  defp mcp_url do
    endpoint_config = Application.get_env(:prehen, PrehenWeb.Endpoint, [])
    http = Keyword.get(endpoint_config, :http, [])
    port = Keyword.get(http, :port, 4000)

    {:ok, URI.to_string(%URI{scheme: "http", host: "127.0.0.1", port: port, path: "/mcp/v1"})}
  end
end
