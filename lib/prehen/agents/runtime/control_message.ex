defmodule Prehen.Agents.Runtime.ControlMessage do
  @moduledoc false

  @enforce_keys [:kind, :text]
  defstruct [:kind, :text, metadata: %{}]

  @type t :: %__MODULE__{
          kind: atom(),
          text: String.t(),
          metadata: map()
        }

  @spec new(map() | keyword()) :: {:ok, t()} | {:error, map()}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    with {:ok, kind} <- normalize_kind(attrs),
         {:ok, text} <- fetch_text(attrs) do
      {:ok,
       %__MODULE__{
         kind: kind,
         text: text,
         metadata: optional_map(attrs, :metadata)
       }}
    end
  end

  def new(_attrs), do: {:error, capability_error(:control_message)}

  defp normalize_kind(attrs) do
    case Map.get(attrs, :kind) || Map.get(attrs, "kind") do
      kind when kind in [:steer, "steer"] ->
        {:ok, :steer}

      kind when kind in [:follow_up, "followUp", "follow_up"] ->
        {:ok, :follow_up}

      _ ->
        {:error, capability_error(:kind)}
    end
  end

  defp fetch_text(attrs) do
    case Map.get(attrs, :text) || Map.get(attrs, "text") do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: {:error, capability_error(:text)}, else: {:ok, trimmed}

      value when is_atom(value) ->
        {:ok, Atom.to_string(value)}

      _ ->
        {:error, capability_error(:text)}
    end
  end

  defp optional_map(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp capability_error(field) do
    %{reason: :capability_failed, detail: %{field: field}}
  end
end
