defmodule Prehen.LLM.Provider do
  @moduledoc false

  @allowed_adapters [:openai_compatible, :anthropic_compatible]

  defstruct [:name, :adapter, :base_url, :auth_ref]

  @type t :: %__MODULE__{
          name: String.t(),
          adapter: atom(),
          base_url: String.t(),
          auth_ref: String.t()
        }

  def build(name, attrs) when is_map(attrs) do
    provider_name = to_string(name)

    with {:ok, adapter} <- normalize_adapter(fetch_attr(attrs, :adapter)),
         {:ok, base_url} <- required_string(fetch_attr(attrs, :base_url), :base_url),
         {:ok, auth_ref} <- auth_ref(attrs, provider_name) do
      {:ok,
       %__MODULE__{
         name: provider_name,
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

  defp required_string(value, _field) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, :missing_field}
      trimmed -> {:ok, trimmed}
    end
  end

  defp required_string(value, _field) when is_atom(value), do: {:ok, to_string(value)}
  defp required_string(nil, _field), do: {:error, :missing_field}
  defp required_string(_value, _field), do: {:error, :invalid_string}

  defp auth_ref(attrs, provider_name) do
    case normalize_optional_string(fetch_attr(attrs, :auth_ref)) do
      nil -> {:ok, provider_name}
      auth_ref -> required_string(auth_ref, :auth_ref)
    end
  end

  defp normalize_optional_string(nil), do: nil

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(value) when is_atom(value), do: to_string(value)
  defp normalize_optional_string(_value), do: nil

  defp fetch_attr(attrs, key) do
    Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))
  end
end
