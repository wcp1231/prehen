defmodule Prehen.Agents.Transports.Nif do
  @moduledoc false

  use GenServer

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.Transports.Nif.Native

  @behaviour Prehen.Agents.Runtime

  @transport_unavailable {:error, :transport_unavailable}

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
  def handle_call({:open_session, %SessionContext{} = _session_context}, _from, state)
      when not is_nil(state.host_session) do
    {:reply, {:error, :session_already_open}, state}
  end

  def handle_call({:open_session, %SessionContext{} = session_context}, _from, state) do
    case state.native.open_session(session_context) do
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

  def handle_call({:submit_turn, %TurnEnvelope{} = turn_envelope}, _from, state) do
    {:reply, state.native.submit_turn(turn_envelope), state}
  end

  def handle_call({:send_control, %ControlMessage{} = control_message}, _from, state) do
    {:reply, state.native.send_control(control_message), state}
  end

  def handle_call({:recv_event, timeout}, _from, state) do
    {:reply, state.native.recv_event(timeout), state}
  end

  def handle_call(:abort_turn, _from, state) do
    {:reply, state.native.abort(state.host_session), state}
  end

  @host_session_max 18_446_744_073_709_551_615

  defp extract_host_session(%{host_session: host_session})
       when is_integer(host_session) and host_session >= 1 and host_session <= @host_session_max,
    do: {:ok, host_session}

  defp extract_host_session(host_session)
       when is_integer(host_session) and host_session >= 1 and host_session <= @host_session_max,
    do: {:ok, host_session}

  defp extract_host_session(_), do: :error
end
