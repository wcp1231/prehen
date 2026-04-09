defmodule Prehen.Agents.Profile.ImplementationRef do
  @moduledoc false

  @enforce_keys [:name]
  defstruct [:name, opts: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          opts: map()
        }

  @spec new(map()) :: {:ok, t()} | {:error, :missing_name | :invalid_opts}
  def new(value) when is_map(value) do
    name = Map.get(value, :name, Map.get(value, "name"))
    opts = Map.get(value, :opts, Map.get(value, "opts", %{}))

    with {:ok, normalized_name} <- normalize_name(name),
         {:ok, normalized_opts} <- normalize_opts(opts) do
      {:ok, %__MODULE__{name: normalized_name, opts: normalized_opts}}
    end
  end

  def new(_value), do: {:error, :missing_name}

  defp normalize_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> {:error, :missing_name}
      trimmed -> {:ok, trimmed}
    end
  end

  defp normalize_name(_name), do: {:error, :missing_name}

  defp normalize_opts(opts) when is_map(opts), do: {:ok, opts}
  defp normalize_opts(_opts), do: {:error, :invalid_opts}
end
