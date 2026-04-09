defmodule Prehen.RuntimeConfig do
  @moduledoc false

  @spec normalize_implementation_ref(map()) ::
          {:ok, %{name: String.t(), opts: map()}}
          | {:error, {:implementation_config_invalid, term()}}
  def normalize_implementation_ref(attrs) when is_map(attrs) do
    name = normalize_optional_string(Map.get(attrs, "name") || Map.get(attrs, :name))
    opts = Map.get(attrs, "opts") || Map.get(attrs, :opts) || %{}

    cond do
      is_nil(name) ->
        {:error, {:implementation_config_invalid, :missing_name}}

      not is_map(opts) ->
        {:error, {:implementation_config_invalid, :invalid_opts}}

      true ->
        {:ok, %{name: name, opts: opts}}
    end
  end

  def normalize_implementation_ref(_attrs),
    do: {:error, {:implementation_config_invalid, :invalid_implementation}}

  defp normalize_optional_string(nil), do: nil

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(value) when is_atom(value), do: to_string(value)
  defp normalize_optional_string(_value), do: nil
end
