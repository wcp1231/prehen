defmodule Prehen.Agents.Runtime.TurnEnvelope do
  @moduledoc false

  @enforce_keys [:message_id, :parts, :user_text]
  defstruct [:message_id, :parts, :user_text, metadata: %{}]

  @type t :: %__MODULE__{
          message_id: String.t(),
          parts: [map()],
          user_text: String.t(),
          metadata: map()
        }

  @spec new(map() | keyword()) :: {:ok, t()} | {:error, map()}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    with {:ok, message_id} <- fetch_required(attrs, :message_id),
         {:ok, parts} <- fetch_parts(attrs) do
      {:ok,
       %__MODULE__{
         message_id: message_id,
         parts: parts,
         user_text: extract_user_text(parts),
         metadata: optional_map(attrs, :metadata)
       }}
    end
  end

  def new(_attrs), do: {:error, capability_error(:turn_envelope)}

  def extract_user_text(parts) when is_list(parts) do
    parts
    |> Enum.flat_map(fn
      %{type: type, text: text} when type in ["text", :text] and is_binary(text) -> [text]
      %{"type" => type, "text" => text} when type in ["text", :text] and is_binary(text) ->
        [text]

      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp fetch_parts(attrs) do
    case optional_list(attrs, :parts) do
      nil -> {:error, capability_error(:parts)}
      parts -> {:ok, parts}
    end
  end

  defp fetch_required(attrs, key) do
    case normalize_string_value(Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))) do
      nil -> {:error, capability_error(key)}
      value -> {:ok, value}
    end
  end

  defp optional_map(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp optional_list(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      value when is_list(value) -> value
      _ -> nil
    end
  end

  defp normalize_string_value(nil), do: nil

  defp normalize_string_value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_string_value(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_string_value(_value), do: nil

  defp capability_error(field) do
    %{reason: :capability_failed, detail: %{field: field}}
  end
end
