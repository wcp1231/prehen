defmodule Prehen.UserConfig do
  @moduledoc false

  alias Prehen.Home

  @spec empty() :: map()
  def empty do
    %{
      profiles: [],
      providers: %{},
      llm_routes: %{},
      channels: %{},
      mounts: %{},
      runtimes: %{},
      runtime_errors: %{}
    }
  end

  @spec load(keyword()) :: {:ok, map()} | {:error, term()}
  def load(opts \\ []) do
    opts
    |> config_path()
    |> YamlElixir.read_from_file()
    |> case do
      {:ok, data} -> {:ok, normalize(data)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp config_path(opts) do
    case Keyword.get(opts, :root) do
      nil -> Home.config_path()
      root -> Path.join(root, "config.yaml")
    end
  end

  @spec normalize(term()) :: map()
  def normalize(data) when is_map(data) do
    {runtimes, runtime_errors} = normalize_runtimes(fetch_attr(data, :runtimes))

    %{
      profiles: normalize_profiles(fetch_attr(data, :profiles)),
      providers: normalize_named_map(fetch_attr(data, :providers)),
      llm_routes: normalize_named_map(fetch_attr(data, :llm_routes)),
      channels: normalize_named_map(fetch_attr(data, :channels)),
      mounts: normalize_mounts(fetch_attr(data, :mounts)),
      runtimes: runtimes,
      runtime_errors: runtime_errors
    }
  end

  def normalize(_data), do: empty()

  defp normalize_profiles(profiles) when is_list(profiles) do
    Enum.map(profiles, &normalize_profile/1)
  end

  defp normalize_profiles(_profiles), do: []

  defp normalize_profile(profile) when is_map(profile) do
    default_llm = normalize_llm_reference(fetch_attr(profile, :default_llm))

    %{
      id: normalize_optional_string(fetch_attr(profile, :id)),
      label: normalize_optional_string(fetch_attr(profile, :label)),
      description: normalize_optional_string(fetch_attr(profile, :description)),
      runtime: normalize_optional_string(fetch_attr(profile, :runtime)),
      default_llm: default_llm || legacy_default_llm(profile),
      default_provider: normalize_optional_string(fetch_attr(profile, :default_provider)),
      default_model: normalize_optional_string(fetch_attr(profile, :default_model)),
      enabled: normalize_enabled(fetch_attr(profile, :enabled)),
      mounts: normalize_mount_list(fetch_attr(profile, :mounts))
    }
  end

  defp normalize_profile(_profile) do
    %{
      id: nil,
      label: nil,
      description: nil,
      runtime: nil,
      default_llm: nil,
      default_provider: nil,
      default_model: nil,
      enabled: true,
      mounts: []
    }
  end

  defp normalize_named_map(values) when is_map(values) do
    Map.new(values, fn {key, value} ->
      {to_string(key), stringify_keys(value)}
    end)
  end

  defp normalize_named_map(_values), do: %{}

  defp normalize_mounts(values) when is_map(values) do
    Map.new(values, fn {key, value} ->
      {to_string(key), normalize_mount_entry(value)}
    end)
  end

  defp normalize_mounts(_values), do: %{}

  defp normalize_runtimes(values) when is_map(values) do
    Enum.reduce(values, {%{}, %{}}, fn {key, value}, {runtimes, runtime_errors} ->
      runtime_name = to_string(key)

      case normalize_runtime_entry(value) do
        {:ok, entry} ->
          {Map.put(runtimes, runtime_name, entry), runtime_errors}

        {:error, reason} ->
          {runtimes, Map.put(runtime_errors, runtime_name, reason)}
      end
    end)
  end

  defp normalize_runtimes(_values), do: {%{}, %{}}

  defp normalize_mount_list(values) when is_list(values) do
    Enum.map(values, &normalize_mount_entry/1)
  end

  defp normalize_mount_list(_values), do: []

  defp normalize_mount_entry(value) when is_map(value) do
    [
      {:id, normalize_optional_string(fetch_attr(value, :id))},
      {:ref, normalize_optional_string(fetch_attr(value, :ref))},
      {:type, normalize_optional_string(fetch_attr(value, :type))},
      {:source, normalize_optional_string(fetch_attr(value, :source))},
      {:target, normalize_optional_string(fetch_attr(value, :target))},
      {:access, normalize_optional_string(fetch_attr(value, :access))}
    ]
    |> Enum.reduce(%{}, fn
      {_key, nil}, acc -> acc
      {key, value}, acc -> Map.put(acc, key, value)
    end)
  end

  defp normalize_mount_entry(_value), do: %{}

  defp normalize_runtime_entry(value) when is_map(value) do
    with {:ok, command} <- required_runtime_command(value),
         :ok <- validate_runtime_args(value) do
      {:ok,
       %{}
       |> put_present("command", command)
       |> put_present("env", normalize_named_map(fetch_attr(value, :env)))}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_runtime_entry(_value), do: {:error, {:launch_config_invalid, :invalid_runtime}}

  defp required_runtime_command(attrs) when is_map(attrs) do
    case normalize_optional_string(fetch_attr(attrs, :command)) do
      nil -> {:error, {:launch_config_invalid, :missing_command}}
      command -> {:ok, command}
    end
  end

  defp required_runtime_command(_attrs), do: {:error, {:launch_config_invalid, :missing_command}}

  defp validate_runtime_args(attrs) when is_map(attrs) do
    if has_attr?(attrs, :args) do
      {:error, {:launch_config_invalid, :unsupported_args}}
    else
      :ok
    end
  end

  defp validate_runtime_args(_attrs), do: :ok

  defp stringify_keys(value) when is_map(value) do
    Map.new(value, fn {key, nested_value} ->
      {to_string(key), stringify_keys(nested_value)}
    end)
  end

  defp stringify_keys(value) when is_list(value), do: Enum.map(value, &stringify_keys/1)
  defp stringify_keys(value), do: value

  defp normalize_llm_reference(value) when is_map(value) do
    provider = normalize_optional_string(fetch_attr(value, :provider))
    model = normalize_optional_string(fetch_attr(value, :model))

    if provider && model do
      %{"provider" => provider, "model" => model}
    else
      nil
    end
  end

  defp normalize_llm_reference(_value), do: nil

  defp legacy_default_llm(profile) when is_map(profile) do
    provider = normalize_optional_string(fetch_attr(profile, :default_provider))
    model = normalize_optional_string(fetch_attr(profile, :default_model))

    if provider && model do
      %{"provider" => provider, "model" => model}
    else
      nil
    end
  end

  defp legacy_default_llm(_profile), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp fetch_attr(attrs, key) do
    if Map.has_key?(attrs, key) do
      Map.get(attrs, key)
    else
      Map.get(attrs, Atom.to_string(key))
    end
  end

  defp has_attr?(attrs, key) do
    Map.has_key?(attrs, key) or Map.has_key?(attrs, Atom.to_string(key))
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

  defp normalize_enabled(value) when value in [true, false], do: value
  defp normalize_enabled(value) when value in ["true", "TRUE", "yes", "YES", "1"], do: true
  defp normalize_enabled(value) when value in ["false", "FALSE", "no", "NO", "0"], do: false
  defp normalize_enabled(_value), do: true
end
