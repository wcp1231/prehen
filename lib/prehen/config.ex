defmodule Prehen.Config do
  @moduledoc false

  require Logger

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Profile
  alias Prehen.Agents.RuntimeContract
  alias Prehen.Agents.SessionConfig
  alias Prehen.Home
  alias Prehen.LLM.Catalog
  alias Prehen.RuntimeConfig
  alias Prehen.UserConfig

  @default_timeout_ms 15_000
  @default_pi_coding_agent_command "pi"
  @default_workspace_policy %{mode: "scoped"}

  @spec load(keyword()) :: map()
  def load(overrides \\ []) do
    user_config =
      cond do
        Keyword.has_key?(overrides, :user_config) ->
          load_user_config(overrides)

        Keyword.has_key?(overrides, :agent_profiles) ->
          UserConfig.empty()

        true ->
          load_user_config(overrides)
      end

    {llm_catalog, llm_catalog_status} = build_llm_catalog(user_config)

    log_dropped_user_runtimes(user_config)

    agent_implementations = agent_implementations_config(overrides, user_config)
    agent_profiles = agent_profiles_config(overrides, user_config)

    %{
      timeout_ms: int_config(overrides, :timeout_ms, "PREHEN_TIMEOUT_MS", @default_timeout_ms),
      trace_json: bool_config(overrides, :trace_json, "PREHEN_TRACE_JSON", false),
      prehen_home: prehen_home_root(overrides),
      mounts: Map.get(user_config, :mounts, %{}),
      llm_catalog: llm_catalog,
      llm_catalog_status: llm_catalog_status,
      agent_profiles: agent_profiles,
      agent_implementations: agent_implementations
    }
  end

  @spec resolve_session_config(map(), keyword()) :: {:ok, SessionConfig.t()} | {:error, term()}
  def resolve_session_config(config, opts \\ []) do
    llm_catalog = Map.get(config, :llm_catalog)

    llm_catalog_status =
      Map.get(config, :llm_catalog_status, if(llm_catalog, do: :valid, else: :absent))

    with {:ok, profile} <- resolve_profile(Map.get(config, :agent_profiles, []), opts),
         {:ok, implementation} <-
           resolve_implementation(
             Map.get(config, :agent_implementations, []),
             profile.implementation
           ),
         {:ok, llm_defaults} <-
           resolve_llm_defaults(
             profile,
             opts,
             llm_catalog,
             llm_catalog_status
           ),
         {:ok, prompt_profile} <- resolve_prompt_profile(profile, opts) do
      session_id = "sess_" <> Integer.to_string(System.unique_integer([:positive]))

      {:ok, session_dir} =
        RuntimeContract.session_dir(profile.name, prehen_home_root(config, opts))

      {:ok,
       %SessionConfig{
         profile_name: profile.name,
         provider: llm_defaults.provider,
         model: llm_defaults.model,
         llm_route: llm_defaults.llm_route,
         runtime_id: implementation.name,
         transport_id: implementation.transport || profile.transport,
         prompt_profile: prompt_profile,
         workspace_policy: profile.workspace_policy,
         implementation: implementation,
         mount_table: nil,
         cwd: nil,
         home: nil,
         tmp_dir: nil,
         session_id: session_id,
         session_dir: session_dir
       }}
    end
  end

  def resolve_session_config!(config, opts \\ []) do
    case resolve_session_config(config, opts) do
      {:ok, session_config} ->
        session_config

      {:error, {:not_found, key}} ->
        raise KeyError, key: key, term: Map.get(config, :agent_profiles, [])

      {:error, reason} ->
        raise resolve_session_config_error(reason)
    end
  end

  def pi_coding_agent_command do
    normalize_optional_string(System.get_env("PI_CODING_AGENT_BIN")) ||
      @default_pi_coding_agent_command
  end

  defp int_config(overrides, key, env_var, default) do
    case Keyword.get(overrides, key) do
      value when is_integer(value) ->
        value

      _ ->
        case System.get_env(env_var) do
          nil -> default
          value -> parse_int(value, default)
        end
    end
  end

  defp bool_config(overrides, key, env_var, default) do
    case Keyword.get(overrides, key) do
      value when is_boolean(value) ->
        value

      _ ->
        case System.get_env(env_var) do
          nil -> default
          value -> parse_bool(value, default)
        end
    end
  end

  defp parse_int(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> parsed
      _ -> default
    end
  end

  defp parse_int(_value, default), do: default

  defp parse_bool(value, _default) when value in ["1", "true", "TRUE", "yes", "YES"], do: true
  defp parse_bool(value, _default) when value in ["0", "false", "FALSE", "no", "NO"], do: false
  defp parse_bool(_value, default), do: default

  defp load_user_config(overrides) do
    if Keyword.has_key?(overrides, :user_config) do
      overrides
      |> Keyword.fetch!(:user_config)
      |> UserConfig.normalize()
    else
      opts =
        case Keyword.get(overrides, :prehen_home) do
          nil -> []
          root -> [root: root]
        end

      case UserConfig.load(opts) do
        {:ok, user_config} ->
          user_config

        {:error, %YamlElixir.FileNotFoundError{}} ->
          UserConfig.empty()

        {:error, reason} ->
          Logger.warning("Failed to load Prehen user config: #{format_error(reason)}")
          UserConfig.empty()
      end
    end
  end

  defp agent_profiles_config(overrides, user_config) do
    if Keyword.has_key?(overrides, :agent_profiles) do
      overrides
      |> Keyword.fetch!(:agent_profiles)
      |> normalize_agent_profiles()
    else
      user_config
      |> Map.get(:profiles, [])
      |> bridge_user_profiles()
      |> normalize_agent_profiles()
    end
  end

  defp bridge_user_profiles(profiles) when is_list(profiles) do
    Enum.reduce(profiles, [], fn profile, acc ->
      case bridge_user_profile(profile) do
        {:ok, bridged_profile} ->
          [bridged_profile | acc]

        {:drop, reason} ->
          log_dropped_user_profile(profile, reason)
          acc
      end
    end)
    |> Enum.reverse()
  end

  defp bridge_user_profiles(_profiles), do: []

  defp agent_implementations_config(overrides, user_config) do
    cond do
      Keyword.has_key?(overrides, :agent_implementations) ->
        overrides
        |> Keyword.fetch!(:agent_implementations)
        |> normalize_agent_implementations()

      user_runtimes_present?(user_config) ->
        user_config
        |> Map.get(:runtimes, %{})
        |> bridge_user_runtimes()
        |> normalize_agent_implementations()

      true ->
        default_agent_implementations()
        |> normalize_agent_implementations()
    end
  end

  defp normalize_agent_profiles(%{} = profiles) do
    profiles
    |> Enum.map(fn {name, attrs} ->
      attrs
      |> Map.new()
      |> Map.put_new(:name, name)
    end)
    |> normalize_agent_profiles()
  end

  defp normalize_agent_profiles(profiles) when is_list(profiles) do
    profiles
    |> Enum.reduce([], fn
      %Profile{} = profile, acc ->
        case normalize_profile(Map.from_struct(profile)) do
          {:ok, normalized_profile} -> [normalized_profile | acc]
          :error -> acc
        end

      attrs, acc when is_map(attrs) ->
        case normalize_profile(attrs) do
          {:ok, profile} -> [profile | acc]
          :error -> acc
        end

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp normalize_agent_profiles(_profiles), do: []

  defp bridge_user_runtimes(runtimes) when is_map(runtimes) do
    Enum.reduce(runtimes, [], fn {name, attrs}, acc ->
      case RuntimeConfig.build_implementation(name, attrs) do
        {:ok, implementation} ->
          [implementation | acc]

        {:error, reason} ->
          Logger.warning(
            "Dropped user runtime #{inspect(name)}: #{format_runtime_drop_reason(reason)}"
          )

          acc
      end
    end)
    |> Enum.reverse()
  end

  defp bridge_user_runtimes(_runtimes), do: []

  defp bridge_user_profile(profile) when is_map(profile) do
    with :ok <- enabled_profile(profile),
         {:ok, name} <- required_user_string(profile, :id),
         {:ok, label} <- required_user_string(profile, :label),
         {:ok, implementation} <- user_runtime_implementation(profile),
         {:ok, default_llm} <- required_profile_default_llm(profile) do
      default_provider = default_llm_provider(default_llm)
      default_model = default_llm_model(default_llm)

      {:ok,
       %{
         name: name,
         label: label,
         description: normalize_optional_string(fetch_attr(profile, :description)),
         implementation: implementation,
         default_llm: default_llm || build_default_llm(default_provider, default_model),
         default_provider: default_provider,
         default_model: default_model,
         prompt_profile: default_prompt_profile(name),
         workspace_policy: @default_workspace_policy,
         metadata: %{mounts: normalize_mount_metadata(fetch_attr(profile, :mounts))}
       }}
    else
      {:error, reason} -> {:drop, reason}
    end
  end

  defp bridge_user_profile(_profile), do: {:drop, :invalid_profile}

  defp required_profile_default_llm(attrs) when is_map(attrs) do
    case normalize_profile_default_llm(attrs) do
      nil -> {:error, :missing_default_llm}
      default_llm -> {:ok, default_llm}
    end
  end

  defp required_profile_default_llm(_attrs), do: {:error, :missing_default_llm}

  defp normalize_profile_default_llm(attrs) when is_map(attrs) do
    normalize_default_llm(fetch_attr(attrs, :default_llm)) ||
      legacy_default_llm(attrs)
  end

  defp normalize_profile_default_llm(_attrs), do: nil

  defp normalize_default_llm(value) when is_map(value) do
    provider = normalize_optional_string(Map.get(value, :provider) || Map.get(value, "provider"))
    model = normalize_optional_string(Map.get(value, :model) || Map.get(value, "model"))

    if provider && model do
      %{provider: provider, model: model}
    else
      nil
    end
  end

  defp normalize_default_llm(_value), do: nil

  defp legacy_default_llm(attrs) when is_map(attrs) do
    provider = normalize_optional_string(fetch_attr(attrs, :default_provider))
    model = normalize_optional_string(fetch_attr(attrs, :default_model))

    if provider && model do
      %{provider: provider, model: model}
    else
      nil
    end
  end

  defp legacy_default_llm(_attrs), do: nil

  defp build_default_llm(provider, model) when is_binary(provider) and is_binary(model) do
    %{provider: provider, model: model}
  end

  defp build_default_llm(_, _), do: nil

  defp profile_default_llm(%{default_llm: default_llm}) when is_map(default_llm) do
    default_llm
  end

  defp profile_default_llm(%{default_provider: provider, default_model: model})
       when is_binary(provider) and is_binary(model) do
    %{provider: provider, model: model}
  end

  defp profile_default_llm(_profile), do: nil

  defp default_llm_provider(%{provider: provider}) when is_binary(provider), do: provider
  defp default_llm_provider(%{"provider" => provider}) when is_binary(provider), do: provider
  defp default_llm_provider(_default_llm), do: nil

  defp default_llm_model(%{model: model}) when is_binary(model), do: model
  defp default_llm_model(%{"model" => model}) when is_binary(model), do: model
  defp default_llm_model(_default_llm), do: nil

  defp normalize_agent_implementations(%{} = implementations) do
    implementations
    |> Enum.map(fn {name, attrs} ->
      attrs
      |> Map.new()
      |> Map.put_new(:name, name)
    end)
    |> normalize_agent_implementations()
  end

  defp normalize_agent_implementations(implementations) when is_list(implementations) do
    implementations
    |> Enum.reduce([], fn
      %Implementation{} = implementation, acc ->
        case normalize_implementation(Map.from_struct(implementation)) do
          {:ok, normalized_implementation} -> [normalized_implementation | acc]
          :error -> acc
        end

      attrs, acc when is_map(attrs) ->
        case normalize_implementation(attrs) do
          {:ok, implementation} -> [implementation | acc]
          :error -> acc
        end

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp normalize_agent_implementations(_implementations), do: []

  defp normalize_profile(attrs) do
    with {:ok, name} <- required_string(attrs, :name),
         {:ok, label} <- required_string(attrs, :label),
         {:ok, implementation} <- required_string(attrs, :implementation),
         {:ok, default_llm} <- required_profile_default_llm(attrs),
         {:ok, prompt_profile} <- required_string(attrs, :prompt_profile),
         {:ok, workspace_policy} <- required_map(attrs, :workspace_policy) do
      default_provider = default_llm_provider(default_llm)
      default_model = default_llm_model(default_llm)

      {:ok,
       %Profile{
         name: name,
         label: label,
         description: normalize_optional_string(fetch_attr(attrs, :description)),
         implementation: implementation,
         default_llm: default_llm || build_default_llm(default_provider, default_model),
         default_provider: default_provider,
         default_model: default_model,
         prompt_profile: prompt_profile,
         workspace_policy: workspace_policy,
         command: normalize_optional_command(fetch_attr(attrs, :command)),
         args: normalize_args(fetch_attr(attrs, :args)),
         env: normalize_env(fetch_attr(attrs, :env)),
         transport: normalize_transport(fetch_attr(attrs, :transport)),
         wrapper: normalize_wrapper(fetch_attr(attrs, :wrapper)),
         metadata: normalize_metadata(fetch_attr(attrs, :metadata))
       }}
    else
      _ -> :error
    end
  end

  defp normalize_implementation(attrs) do
    with {:ok, name} <- required_string(attrs, :name),
         {:ok, transport} <- required_implementation_transport(attrs),
         {:ok, wrapper} <- required_wrapper(attrs, :wrapper),
         {:ok, command, args, env, opts} <- normalize_implementation_launch(attrs, transport) do
      {:ok,
       %Implementation{
         name: name,
         transport: transport,
         command: command,
         args: args,
         env: env,
         opts: opts,
         wrapper: wrapper
       }}
    else
      _ -> :error
    end
  end

  defp fetch_attr(attrs, key) do
    if Map.has_key?(attrs, key) do
      Map.get(attrs, key)
    else
      Map.get(attrs, Atom.to_string(key))
    end
  end

  defp required_string(attrs, key) do
    case normalize_optional_string(fetch_attr(attrs, key)) do
      nil -> :error
      value -> {:ok, value}
    end
  end

  defp required_map(attrs, key) do
    case fetch_attr(attrs, key) do
      value when is_map(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp required_wrapper(attrs, key) do
    case normalize_wrapper(fetch_attr(attrs, key)) do
      nil -> :error
      wrapper -> {:ok, wrapper}
    end
  end

  defp required_implementation_transport(attrs) do
    case implementation_transport(attrs) do
      nil -> :error
      transport -> {:ok, transport}
    end
  end

  defp normalize_implementation_launch(attrs, :stdio) do
    with {:ok, command} <- required_string(attrs, :command) do
      {:ok, command, normalize_args(fetch_attr(attrs, :args)),
       normalize_env(fetch_attr(attrs, :env)), normalize_opts(fetch_attr(attrs, :opts))}
    end
  end

  defp normalize_implementation_launch(attrs, :nif) do
    {:ok, normalize_optional_string(fetch_attr(attrs, :command)), [],
     normalize_env(fetch_attr(attrs, :env)), normalize_opts(fetch_attr(attrs, :opts))}
  end

  defp normalize_implementation_launch(_attrs, _transport), do: :error

  defp required_user_string(attrs, key) do
    case normalize_optional_string(fetch_attr(attrs, key)) do
      nil -> {:error, {:missing_field, key}}
      value -> {:ok, value}
    end
  end

  defp user_runtime_implementation(profile) do
    case normalize_optional_string(fetch_attr(profile, :runtime)) do
      "pi" -> {:ok, "pi_coding_agent"}
      "builtin" -> {:ok, "builtin_nif"}
      runtime -> {:error, {:unsupported_runtime, runtime}}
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

  defp default_prompt_profile(name), do: "#{name}_default"

  defp default_agent_implementations do
    [
      %{
        name: "builtin_nif",
        transport: :nif,
        env: %{},
        opts: %{},
        wrapper: Prehen.Agents.Transports.Nif
      },
      %{
        name: "pi_coding_agent",
        transport: :stdio,
        command: pi_coding_agent_command(),
        args: [],
        env: %{},
        opts: %{},
        wrapper: Prehen.Agents.Wrappers.PiCodingAgent
      }
    ]
  end

  defp user_runtimes_present?(user_config) do
    runtime_count = user_config |> Map.get(:runtimes, %{}) |> map_size()
    error_count = user_config |> Map.get(:runtime_errors, %{}) |> map_size()
    runtime_count + error_count > 0
  end

  defp log_dropped_user_runtimes(user_config) do
    user_config
    |> Map.get(:runtime_errors, %{})
    |> Enum.each(fn {name, reason} ->
      Logger.warning(
        "Dropped user runtime #{inspect(name)}: #{format_runtime_drop_reason(reason)}"
      )
    end)
  end

  defp enabled_profile(profile) do
    if normalize_enabled(fetch_attr(profile, :enabled)) do
      :ok
    else
      {:error, :disabled}
    end
  end

  defp normalize_enabled(value) when value in [true, false], do: value
  defp normalize_enabled(value) when value in ["true", "TRUE", "yes", "YES", "1"], do: true
  defp normalize_enabled(value) when value in ["false", "FALSE", "no", "NO", "0"], do: false
  defp normalize_enabled(_value), do: true

  defp log_dropped_user_profile(_profile, :disabled), do: :ok

  defp log_dropped_user_profile(profile, reason) do
    Logger.warning(
      "Dropped user profile #{inspect(user_profile_ref(profile))}: #{format_drop_reason(reason)}"
    )
  end

  defp user_profile_ref(profile) do
    normalize_optional_string(fetch_attr(profile, :id)) ||
      normalize_optional_string(fetch_attr(profile, :label)) ||
      "<unknown>"
  end

  defp format_drop_reason(:disabled), do: "disabled"
  defp format_drop_reason(:invalid_profile), do: "invalid profile"
  defp format_drop_reason({:missing_field, key}), do: "missing required field #{key}"

  defp format_drop_reason({:unsupported_runtime, runtime}),
    do: "unsupported runtime #{inspect(runtime)}"

  defp format_drop_reason(other), do: inspect(other)

  defp format_runtime_drop_reason({:launch_config_invalid, detail}),
    do: "launch_config_invalid: #{inspect(detail)}"

  defp format_runtime_drop_reason(other), do: inspect(other)

  defp format_error(%_{} = error) when is_exception(error), do: Exception.message(error)
  defp format_error(error), do: inspect(error)

  defp resolve_session_config_error(:partial_llm_override),
    do: ArgumentError.exception("partial llm override requires both provider and model")

  defp resolve_session_config_error(reason),
    do: RuntimeError.exception("failed to resolve session config: #{inspect(reason)}")

  defp resolve_profile(profiles, opts) do
    case normalize_optional_string(Keyword.get(opts, :agent) || Keyword.get(opts, :agent_name)) do
      nil ->
        case List.first(profiles) do
          nil -> {:error, {:not_found, :agent}}
          profile -> {:ok, profile}
        end

      agent_name ->
        case Enum.find(profiles, &(&1.name == agent_name)) do
          nil -> {:error, {:not_found, agent_name}}
          profile -> {:ok, profile}
        end
    end
  end

  defp resolve_implementation(implementations, implementation_name) do
    case Enum.find(implementations, fn
           %Implementation{name: ^implementation_name} -> true
           _implementation -> false
         end) do
      nil -> {:error, {:not_found, implementation_name}}
      implementation -> {:ok, implementation}
    end
  end

  defp resolve_prompt_profile(profile, opts) do
    {:ok, normalize_optional_string(Keyword.get(opts, :prompt_profile)) || profile.prompt_profile}
  end

  defp prehen_home_root(opts) when is_list(opts) do
    Keyword.get(opts, :prehen_home) || Home.root()
  end

  defp prehen_home_root(config, opts) do
    Keyword.get(opts, :prehen_home) || Map.get(config, :prehen_home) || Home.root()
  end

  defp resolve_llm_defaults(profile, opts, llm_catalog, llm_catalog_status) do
    provider_override = normalize_optional_string(Keyword.get(opts, :provider))
    model_override = normalize_optional_string(Keyword.get(opts, :model))

    cond do
      is_nil(provider_override) != is_nil(model_override) ->
        {:error, :partial_llm_override}

      provider_override == "prehen" ->
        case validate_llm_route(model_override, llm_catalog, llm_catalog_status) do
          :ok ->
            {:ok,
             %{provider: provider_override, model: model_override, llm_route: model_override}}

          {:error, reason} ->
            {:error, reason}
        end

      not is_nil(provider_override) ->
        {:ok, %{provider: provider_override, model: model_override, llm_route: nil}}

      true ->
        case profile_default_llm(profile) do
          nil ->
            {:error, :missing_default_llm}

          default_llm ->
            provider = default_llm_provider(default_llm)
            model = default_llm_model(default_llm)
            llm_route = if provider == "prehen", do: model, else: nil

            case validate_llm_route(llm_route, llm_catalog, llm_catalog_status) do
              :ok -> {:ok, %{provider: provider, model: model, llm_route: llm_route}}
              {:error, reason} -> {:error, reason}
            end
        end
    end
  end

  defp validate_llm_route(nil, _llm_catalog, _llm_catalog_status), do: :ok

  defp validate_llm_route(route_name, %Catalog{} = llm_catalog, :valid) do
    case Catalog.fetch_route(llm_catalog, route_name) do
      {:ok, _route} -> :ok
      :error -> {:error, {:unknown_llm_route, route_name}}
    end
  end

  defp validate_llm_route(_route_name, _llm_catalog, :invalid), do: {:error, :invalid_llm_catalog}
  defp validate_llm_route(_route_name, _llm_catalog, :absent), do: {:error, :missing_llm_catalog}

  defp validate_llm_route(_route_name, _llm_catalog, _llm_catalog_status),
    do: {:error, :invalid_llm_catalog}

  defp build_llm_catalog(user_config) do
    providers = Map.get(user_config, :providers, %{})
    routes = Map.get(user_config, :llm_routes, %{})

    if map_size(providers) == 0 and map_size(routes) == 0 do
      {nil, :absent}
    else
      case Catalog.build(user_config) do
        {:ok, catalog} ->
          {catalog, :valid}

        {:error, reason} ->
          Logger.warning("Failed to build Prehen LLM catalog: #{format_error(reason)}")
          {nil, :invalid}
      end
    end
  end

  defp normalize_optional_command([command | args]) when is_binary(command) do
    [command | Enum.map(args, &to_string/1)]
  end

  defp normalize_optional_command(command) when is_binary(command), do: command
  defp normalize_optional_command(_command), do: nil

  defp normalize_args(args) when is_list(args), do: Enum.map(args, &to_string/1)
  defp normalize_args(_args), do: []

  defp normalize_env(env) when is_map(env),
    do: Map.new(env, fn {key, value} -> {to_string(key), to_string(value)} end)

  defp normalize_env(_env), do: %{}

  defp normalize_opts(opts) when is_map(opts), do: opts
  defp normalize_opts(_opts), do: %{}

  defp normalize_transport(nil), do: :stdio
  defp normalize_transport(:nif), do: :nif
  defp normalize_transport("nif"), do: :nif
  defp normalize_transport(:stdio), do: :stdio
  defp normalize_transport("stdio"), do: :stdio
  defp normalize_transport(module) when is_atom(module), do: module
  defp normalize_transport(_transport), do: :stdio

  defp implementation_transport(attrs) do
    case fetch_attr(attrs, :transport) do
      nil ->
        infer_implementation_transport(fetch_attr(attrs, :wrapper))

      transport ->
        normalize_transport(transport)
    end
  end

  defp infer_implementation_transport(Prehen.Agents.Transports.Nif), do: :nif
  defp infer_implementation_transport(_wrapper), do: :stdio

  defp normalize_wrapper(wrapper) when is_atom(wrapper), do: wrapper
  defp normalize_wrapper(_wrapper), do: nil

  defp normalize_metadata(metadata) when is_map(metadata), do: metadata
  defp normalize_metadata(_metadata), do: %{}

  defp normalize_mount_metadata(mounts) when is_list(mounts) do
    Enum.map(mounts, &normalize_mount_metadata/1)
  end

  defp normalize_mount_metadata(mounts) when is_map(mounts) do
    [
      {:id, normalize_optional_string(fetch_attr(mounts, :id))},
      {:ref, normalize_optional_string(fetch_attr(mounts, :ref))},
      {:type, normalize_optional_string(fetch_attr(mounts, :type))},
      {:source, normalize_optional_string(fetch_attr(mounts, :source))},
      {:target, normalize_optional_string(fetch_attr(mounts, :target))},
      {:access, normalize_optional_string(fetch_attr(mounts, :access))}
    ]
    |> Enum.reduce(%{}, fn
      {_key, nil}, acc -> acc
      {key, value}, acc -> Map.put(acc, key, value)
    end)
  end

  defp normalize_mount_metadata(_mounts), do: []
end
