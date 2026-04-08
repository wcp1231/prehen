defmodule Prehen.Agents.Transports.Nif do
  @moduledoc false

  use GenServer

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Transports.Nif.Native

  @behaviour Prehen.Agents.Runtime

  @transport_unavailable {:error, :transport_unavailable}
  @local_gateway_api_key "prehen-local-gateway"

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
    GenServer.call(runtime, {:recv_event, timeout}, timeout + 300)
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

    {:ok, %{opts: opts, native: native, host_session: nil}}
  end

  @impl true
  def terminate(_reason, state) do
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
        case extract_host_session(payload) do
          {:ok, host_session} ->
            {:reply, {:ok, %{status: :connected}}, %{state | host_session: host_session}}

          :error ->
            {:reply, {:error, :contract_failed}, state}
        end

      other ->
        {:reply, other, state}
    end
  end

  def handle_call({:submit_turn, %TurnEnvelope{} = _turn_envelope}, _from, state) do
    # Task 4 owns the transport state machine. For Task 3 we only expose the
    # host-backed native surface, so runtime calls remain unavailable.
    {:reply, @transport_unavailable, state}
  end

  def handle_call({:send_control, %ControlMessage{} = _control_message}, _from, state) do
    {:reply, @transport_unavailable, state}
  end

  def handle_call({:recv_event, _timeout}, _from, state) do
    {:reply, @transport_unavailable, state}
  end

  def handle_call(:abort_turn, _from, state) do
    if is_nil(state.host_session) do
      {:reply, {:error, :session_not_open}, state}
    else
      {:reply, state.native.abort(state.host_session), state}
    end
  end

  @host_session_max 18_446_744_073_709_551_615

  defp extract_host_session(%{host_session: host_session})
       when is_integer(host_session) and host_session >= 1 and host_session <= @host_session_max,
    do: {:ok, host_session}

  defp extract_host_session(host_session)
       when is_integer(host_session) and host_session >= 1 and host_session <= @host_session_max,
    do: {:ok, host_session}

  defp extract_host_session(_), do: :error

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
