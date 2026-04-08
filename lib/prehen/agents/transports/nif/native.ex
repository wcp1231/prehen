defmodule Prehen.Agents.Transports.Nif.Native do
  @moduledoc false

  use Rustler,
    otp_app: :prehen,
    crate: "prehen-agent",
    path: "native/agent",
    lib: false,
    skip_compilation?: true

  @transport_unavailable {:error, :transport_unavailable}

  def open_session(_attrs), do: @transport_unavailable
  def submit_turn(_attrs), do: @transport_unavailable
  def send_control(_attrs), do: @transport_unavailable
  def recv_event(_attrs), do: @transport_unavailable
  def abort(_attrs), do: @transport_unavailable
end
