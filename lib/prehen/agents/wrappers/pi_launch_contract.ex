defmodule Prehen.Agents.Wrappers.PiLaunchContract do
  @moduledoc false

  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Transports.Stdio.BindingV1

  def build(%SessionConfig{} = session_config), do: BindingV1.build_launch_spec(session_config)
  def build(_session_config), do: {:error, :contract_failed}

  def detect(command \\ "pi", launcher_prefix \\ [], env \\ %{}) do
    BindingV1.detect(command, launcher_prefix, env)
  end

  def detect_from_help(help) when is_binary(help) do
    BindingV1.detect_from_help(help)
  end
end
