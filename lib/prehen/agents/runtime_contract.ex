defmodule Prehen.Agents.RuntimeContract do
  @moduledoc false

  alias Prehen.Agents.SessionConfig

  def runtime_model(%SessionConfig{provider: provider, model: model})
      when is_binary(provider) and is_binary(model) do
    {:ok, provider <> "/" <> model}
  end

  def runtime_model(_session_config), do: {:error, :missing_runtime_model}

  def session_dir(agent_id, prehen_home)
      when is_binary(agent_id) and agent_id != "" and is_binary(prehen_home) and
             prehen_home != "" do
    {:ok, Path.join([prehen_home, "agents", agent_id, "sessions"])}
  end

  def session_dir(_agent_id, _prehen_home), do: {:error, :missing_session_dir}

  def session_id(%SessionConfig{session_id: session_id})
      when is_binary(session_id) and session_id != "" do
    {:ok, session_id}
  end

  def session_id(_session_config), do: {:error, :missing_session_id}
end
