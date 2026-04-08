defmodule Prehen.Agents.Runtime.Diagnostics do
  @moduledoc false

  alias Prehen.Agents.Runtime.SessionContext

  @enforce_keys [:session_context, :message]
  defstruct [:session_context, :phase, :status, :message, details: %{}]

  @type t :: %__MODULE__{
          session_context: SessionContext.t(),
          phase: atom() | String.t() | nil,
          status: atom() | String.t() | nil,
          message: String.t(),
          details: map()
        }

  @spec new(map() | keyword()) :: t()
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    %__MODULE__{
      session_context: Map.get(attrs, :session_context) || Map.get(attrs, "session_context"),
      phase: normalize_optional(attrs, :phase),
      status: normalize_optional(attrs, :status),
      message: normalize_message(Map.get(attrs, :message) || Map.get(attrs, "message")),
      details: normalize_map(Map.get(attrs, :details) || Map.get(attrs, "details"))
    }
  end

  @spec format(t()) :: String.t()
  def format(%__MODULE__{} = diagnostics) do
    prefix =
      [diagnostics.phase, diagnostics.status]
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join("/", &to_string/1)

    message =
      case prefix do
        "" -> diagnostics.message
        _ -> prefix <> ": " <> diagnostics.message
      end

    case diagnostics.details do
      %{} = details when map_size(details) > 0 ->
        message <> " " <> inspect(details)

      _ ->
        message
    end
  end

  defp normalize_optional(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      nil -> nil
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: nil, else: trimmed

      value ->
        value
    end
  end

  defp normalize_message(nil), do: ""
  defp normalize_message(value) when is_binary(value), do: String.trim(value)
  defp normalize_message(value), do: to_string(value)

  defp normalize_map(nil), do: %{}
  defp normalize_map(value) when is_map(value), do: value
  defp normalize_map(_value), do: %{}
end
