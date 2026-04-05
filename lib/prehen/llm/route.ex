defmodule Prehen.LLM.Route do
  @moduledoc false

  defstruct [:name, :primary, fallbacks: []]

  @type attempt :: %{provider: String.t(), model: String.t()}
  @type t :: %__MODULE__{
          name: String.t(),
          primary: attempt(),
          fallbacks: [attempt()]
        }

  def build(name, attrs, providers) when is_map(attrs) and is_map(providers) do
    with {:ok, primary} <- normalize_attempt(fetch_attr(attrs, :primary), providers),
         {:ok, fallbacks} <- normalize_fallbacks(fetch_attr(attrs, :fallbacks), providers) do
      {:ok,
       %__MODULE__{
         name: to_string(name),
         primary: primary,
         fallbacks: fallbacks
       }}
    end
  end

  def build(_name, _attrs, _providers), do: {:error, :invalid_route}

  defp normalize_fallbacks(values, providers) when is_list(values) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case normalize_attempt(value, providers) do
        {:ok, attempt} -> {:cont, {:ok, [attempt | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, attempts} -> {:ok, Enum.reverse(attempts)}
      other -> other
    end
  end

  defp normalize_fallbacks(nil, _providers), do: {:ok, []}
  defp normalize_fallbacks(_values, _providers), do: {:error, :invalid_fallbacks}

  defp normalize_attempt(value, providers) when is_map(value) do
    provider = normalize_string(fetch_attr(value, :provider))
    model = normalize_string(fetch_attr(value, :model))

    cond do
      is_nil(provider) or is_nil(model) ->
        {:error, :invalid_route_attempt}

      not Map.has_key?(providers, provider) ->
        {:error, {:unknown_provider, provider}}

      true ->
        {:ok, %{provider: provider, model: model}}
    end
  end

  defp normalize_attempt(_value, _providers), do: {:error, :invalid_route_attempt}

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(value) when is_atom(value), do: to_string(value)
  defp normalize_string(_value), do: nil

  defp fetch_attr(attrs, key) do
    Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
  end
end
