defmodule Prehen.UserConfigStore do
  @moduledoc false

  alias Prehen.Home
  alias Prehen.Providers.CredentialStore
  alias Prehen.UserConfig

  @top_level_order ~w(profiles providers llm_routes channels mounts runtimes)

  @spec upsert_openai_compatible_provider(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def upsert_openai_compatible_provider(root, attrs) when is_binary(root) and is_map(attrs) do
    with {:ok, name} <- required_name(Map.get(attrs, :name) || Map.get(attrs, "name")),
         {:ok, base_url} <-
           required_base_url(Map.get(attrs, :base_url) || Map.get(attrs, "base_url")),
         {:ok, api_key} <-
           required_api_key(Map.get(attrs, :api_key) || Map.get(attrs, "api_key")),
         :ok <- File.mkdir_p(root),
         {:ok, config} <- load_existing_config(root),
         :ok <- Home.ensure_layout(),
         {updated_config, overwritten, cleared_auth_ref} <-
           upsert_provider_config(config, name, base_url),
         :ok <- write_config(root, updated_config),
         :ok <- CredentialStore.put(root, name, %{type: "api_key", api_key: api_key}),
         :ok <- maybe_clear_old_credential(root, cleared_auth_ref, name) do
      {:ok,
       %{
         provider: %{
           name: name,
           adapter: "openai_compatible",
           base_url: base_url,
           auth_ref: name,
           status: "configured"
         },
         overwritten: overwritten,
         cleared_auth_ref: cleared_auth_ref
       }}
    end
  end

  def upsert_openai_compatible_provider(_root, _attrs), do: {:error, :invalid_provider}

  defp load_existing_config(root) do
    case UserConfig.load(root: root) do
      {:ok, config} ->
        {:ok, config}

      {:error, %YamlElixir.FileNotFoundError{}} ->
        {:ok, UserConfig.empty()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp upsert_provider_config(config, name, base_url) do
    providers = Map.get(config, :providers, %{})
    previous = Map.get(providers, name)
    previous_auth_ref = previous_auth_ref(previous, name)

    updated_provider = %{
      "adapter" => "openai_compatible",
      "base_url" => base_url,
      "auth_ref" => name
    }

    updated_config =
      Map.put(config, :providers, Map.put(providers, name, updated_provider))
      |> ensure_defaults()

    overwritten = not is_nil(previous)
    cleared_auth_ref = if previous_auth_ref != name, do: previous_auth_ref, else: nil

    {updated_config, overwritten, cleared_auth_ref}
  end

  defp previous_auth_ref(nil, _name), do: nil

  defp previous_auth_ref(provider, name) when is_map(provider) do
    case Map.get(provider, "auth_ref") || Map.get(provider, :auth_ref) do
      value when is_binary(value) and value != "" -> value
      _ -> name
    end
  end

  defp maybe_clear_old_credential(_root, nil, _name), do: :ok
  defp maybe_clear_old_credential(_root, auth_ref, name) when auth_ref == name, do: :ok

  defp maybe_clear_old_credential(root, auth_ref, _name) do
    CredentialStore.delete(root, auth_ref)
  end

  defp write_config(root, config) do
    path = Path.join(root, "config.yaml")
    File.write(path, encode_document(config))
  end

  defp encode_document(config) do
    normalized = ensure_defaults(config)

    @top_level_order
    |> Enum.flat_map(fn key ->
      render_entry(key, Map.get(normalized, String.to_atom(key), Map.get(normalized, key)))
    end)
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp ensure_defaults(config) do
    Enum.reduce(@top_level_order, config, fn key, acc ->
      Map.put_new_lazy(acc, String.to_atom(key), fn -> default_value(key) end)
    end)
  end

  defp default_value("profiles"), do: []
  defp default_value(_key), do: %{}

  defp render_entry(key, value) do
    [render_key_value(key, value, 0)]
  end

  defp render_key_value(key, value, indent) when is_map(value) do
    prefix = indent(indent) <> key <> ":"

    if map_size(value) == 0 do
      prefix <> " {}"
    else
      [prefix | render_map_entries(value, indent + 2)]
      |> List.flatten()
      |> Enum.join("\n")
    end
  end

  defp render_key_value(key, value, indent) when is_list(value) do
    prefix = indent(indent) <> key <> ":"

    if value == [] do
      prefix <> " []"
    else
      [prefix | render_list_items(value, indent + 2)]
      |> List.flatten()
      |> Enum.join("\n")
    end
  end

  defp render_key_value(key, value, indent) do
    indent(indent) <> key <> ": " <> render_scalar(value)
  end

  defp render_map_entries(map, indent) do
    map
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map(fn {key, value} -> render_key_value(to_string(key), value, indent) end)
  end

  defp render_list_items(list, indent) do
    Enum.map(list, fn item -> render_list_item(item, indent) end)
  end

  defp render_list_item(item, indent) when is_map(item) do
    entries =
      item
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)

    case entries do
      [] ->
        indent(indent) <> "- {}"

      [{first_key, first_value} | rest] ->
        first_line = render_list_item_first(to_string(first_key), first_value, indent)

        rest_lines =
          Enum.map(rest, fn {key, value} ->
            render_key_value(to_string(key), value, indent + 2)
          end)

        [first_line | rest_lines]
        |> List.flatten()
        |> Enum.join("\n")
    end
  end

  defp render_list_item(item, indent) do
    indent(indent) <> "- " <> render_scalar(item)
  end

  defp render_list_item_first(key, value, indent) when is_map(value) do
    header = indent(indent) <> "- " <> key <> ":"

    if map_size(value) == 0 do
      header <> " {}"
    else
      [header | render_map_entries(value, indent + 4)]
      |> List.flatten()
      |> Enum.join("\n")
    end
  end

  defp render_list_item_first(key, value, indent) when is_list(value) do
    header = indent(indent) <> "- " <> key <> ":"

    if value == [] do
      header <> " []"
    else
      [header | render_list_items(value, indent + 4)]
      |> List.flatten()
      |> Enum.join("\n")
    end
  end

  defp render_list_item_first(key, value, indent) do
    indent(indent) <> "- " <> key <> ": " <> render_scalar(value)
  end

  defp render_scalar(value) when is_binary(value), do: Jason.encode!(value)
  defp render_scalar(value) when is_boolean(value), do: if(value, do: "true", else: "false")
  defp render_scalar(value) when is_integer(value), do: Integer.to_string(value)
  defp render_scalar(value) when is_float(value), do: :erlang.float_to_binary(value)
  defp render_scalar(nil), do: "null"

  defp required_name(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        {:error, :invalid_provider}

      trimmed != Path.basename(trimmed) ->
        {:error, :invalid_provider}

      String.contains?(trimmed, "/") or String.contains?(trimmed, "\\") ->
        {:error, :invalid_provider}

      true ->
        {:ok, trimmed}
    end
  end

  defp required_name(_value), do: {:error, :invalid_provider}

  defp required_base_url(value) when is_binary(value) do
    trimmed = String.trim(value)

    case URI.parse(trimmed) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, trimmed}

      _other ->
        {:error, :invalid_provider}
    end
  end

  defp required_base_url(_value), do: {:error, :invalid_provider}

  defp required_api_key(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, :invalid_credential}
      trimmed -> {:ok, trimmed}
    end
  end

  defp required_api_key(_value), do: {:error, :invalid_credential}

  defp indent(size), do: String.duplicate(" ", size)
end
