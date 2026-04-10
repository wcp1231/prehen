defmodule Prehen.Agents.Transports.Nif.Native do
  @moduledoc false

  use Rustler,
    otp_app: :prehen,
    crate: "prehen-agent",
    path: "native/agent",
    lib: Mix.env() != :test,
    skip_compilation?: true

  @transport_unavailable {:error, :transport_unavailable}

  # Task 3: host-backed NIF entrypoints (thin surface).
  def availability, do: @transport_unavailable
  def open_session(_session_context_json), do: @transport_unavailable
  def register_notifier(_host_session, _owner_pid, _session_token), do: @transport_unavailable
  def send_message(_host_session, _request_json), do: @transport_unavailable
  def abort(_host_session), do: @transport_unavailable
  def drain_events(_host_session), do: @transport_unavailable
  def close_session(_host_session), do: @transport_unavailable
end
