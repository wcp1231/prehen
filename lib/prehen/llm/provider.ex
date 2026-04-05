defmodule Prehen.LLM.Provider do
  @moduledoc false

  @allowed_adapters [:openai_compatible, :anthropic_compatible]

  defstruct [:name, :adapter, :base_url, :auth_ref]

  @type t :: %__MODULE__{
          name: String.t(),
          adapter: atom(),
          base_url: String.t() | nil,
          auth_ref: String.t() | nil
        }

  def build(name, attrs) when is_map(attrs) do
    with {:ok, adapter} <- normalize_adapter(fetch_attr(attrs, :adapter)),
         {:ok, base_url} <- optional_string(fetch_attr(attrs, :base_url)),
         {:ok, auth_ref} <- optional_string(fetch_attr(attrs, :auth_ref)) do
      {:ok,
       %__MODULE__{
         name: to_string(name),
         adapter: adapter,
         base_url: base_url,
         auth_ref: auth_ref
       }}
    end
  end

  def build(_name, _attrs), do: {:error, :invalid_provider}

  defp normalize_adapter(value) when is_atom(value) and value in @allowed_adapters,
    do: {:ok, value}

  defp normalize_adapter(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        {:error, :missing_adapter}

      trimmed ->
        case Enum.find(@allowed_adapters, fn candidate -> Atom.to_string(candidate) == trimmed end) do
          nil -> {:error, :unsupported_adapter}
          atom -> {:ok, atom}
        end
    end
  end

  defp normalize_adapter(_value), do: {:error, :missing_adapter}

  defp optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp optional_string(value) when is_atom(value), do: {:ok, to_string(value)}
  defp optional_string(nil), do: {:ok, nil}
  defp optional_string(_value), do: {:error, :invalid_string}

  defp fetch_attr(attrs, key) do
    Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
  end
end
