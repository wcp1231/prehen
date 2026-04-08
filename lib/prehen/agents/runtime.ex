defmodule Prehen.Agents.Runtime do
  @moduledoc false

  alias Prehen.Agents.Runtime.ControlMessage
  alias Prehen.Agents.RuntimeContract
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.Runtime.TurnEnvelope
  alias Prehen.Agents.SessionConfig

  @callback start_link(keyword()) :: GenServer.on_start()
  @callback open_session(pid(), SessionContext.t()) :: {:ok, map()} | {:error, term()}
  @callback submit_turn(pid(), TurnEnvelope.t()) :: :ok | {:error, term()}
  @callback send_control(pid(), ControlMessage.t()) :: :ok | {:error, term()}
  @callback recv_event(pid(), timeout()) :: {:ok, term()} | {:error, term()}
  @callback abort_turn(pid()) :: :ok | {:error, term()}
  @callback support_check(SessionContext.t()) :: :ok | {:error, term()}
  @callback stop(pid()) :: :ok

  def runtime_model(%SessionConfig{} = session_config),
    do: RuntimeContract.runtime_model(session_config)

  def runtime_model(_session_config), do: {:error, :missing_runtime_model}

  def session_context(%SessionConfig{} = session_config) do
    SessionContext.from_session_config(session_config)
  end
end
