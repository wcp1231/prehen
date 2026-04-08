defmodule Prehen.Agents.Wrappers.PiCodingAgent do
  @moduledoc false

  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Transports.Stdio
  alias Prehen.Agents.Wrapper

  @behaviour Wrapper

  defdelegate start_link(opts), to: Stdio
  defdelegate open_session(wrapper, attrs), to: Stdio
  defdelegate send_message(wrapper, attrs), to: Stdio
  defdelegate send_control(wrapper, attrs), to: Stdio
  defdelegate recv_event(wrapper, timeout \\ 5_000), to: Stdio
  defdelegate stop(wrapper), to: Stdio
  defdelegate support_check(session_config), to: Stdio

  def build_launch_spec(%SessionConfig{} = session_config), do: Stdio.build_launch_spec(session_config)
  def build_launch_spec(_session_config), do: {:error, :contract_failed}
end
