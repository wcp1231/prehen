defmodule Prehen.Agents.Registry do
  @moduledoc false

  use GenServer
  require Logger

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Profile
  alias Prehen.Agents.SessionConfig
  alias Prehen.Config
  alias Prehen.ProfileEnvironment
  alias Prehen.PromptBuilder
  alias Prehen.Tools.Names

  @default_capabilities %{
    skills: Names.all()
  }

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def all, do: GenServer.call(__MODULE__, :all)
  def fetch(name), do: GenServer.call(__MODULE__, {:fetch, name})
  def fetch_implementation(name), do: GenServer.call(__MODULE__, {:fetch_implementation, name})

  def fetch!(name) do
    case fetch(name) do
      {:ok, profile} -> profile
      {:error, :not_found} -> raise KeyError, key: to_string(name), term: %{}
    end
  end

  def fetch_implementation!(name) do
    case fetch_implementation(name) do
      {:ok, implementation} -> implementation
      {:error, :not_found} -> raise KeyError, key: to_string(name), term: %{}
    end
  end

  @impl true
  def init(opts) do
    profiles = Keyword.get(opts, :profiles, [])
    implementations = Keyword.get(opts, :implementations, [])
    llm_catalog = Keyword.get(opts, :llm_catalog)

    llm_catalog_status =
      normalize_llm_catalog_status(Keyword.get(opts, :llm_catalog_status), llm_catalog)

    prehen_home = Keyword.get(opts, :prehen_home)

    {:ok, build_state(profiles, implementations, llm_catalog, llm_catalog_status, prehen_home)}
  end

  @impl true
  def handle_call(:all, _from, state) do
    {:reply, supported_ordered(state), state}
  end

  def handle_call({:fetch, name}, _from, state) do
    {:reply, Map.fetch(supported_by_name(state), to_string(name)), state}
  end

  def handle_call({:fetch_implementation, name}, _from, state) do
    {:reply, Map.fetch(state.implementations_by_name, to_string(name)), state}
  end

  defp build_state(profiles, implementations, llm_catalog, llm_catalog_status, prehen_home) do
    implementations_by_name =
      Map.new(implementations, fn
        %Implementation{name: name} = implementation -> {name, implementation}
        implementation -> {implementation.name, implementation}
      end)

    supported_profiles =
      profiles
      |> Enum.reduce([], fn profile, acc ->
        case supported_profile(
               profile,
               implementations_by_name,
               llm_catalog,
               llm_catalog_status,
               prehen_home
             ) do
          {:ok, supported_profile} ->
            [supported_profile | acc]

          {:error, reason} ->
            log_unsupported_profile(profile, reason)
            acc
        end
      end)
      |> Enum.reverse()

    %{
      ordered: profiles,
      by_name: Map.new(profiles, fn %Profile{name: name} = profile -> {name, profile} end),
      supported_ordered: supported_profiles,
      supported_by_name:
        Map.new(supported_profiles, fn %Profile{name: name} = profile -> {name, profile} end),
      implementations_ordered: implementations,
      implementations_by_name: implementations_by_name
    }
  end

  defp supported_profile(
         %Profile{} = profile,
         implementations_by_name,
         llm_catalog,
         llm_catalog_status,
         prehen_home
       ) do
    with {:ok, implementation} <- implementation_for_profile(profile, implementations_by_name),
         {:ok, wrapper} <- wrapper_module(implementation),
         :ok <- export_support_check(wrapper),
         {:ok, session_config} <-
           support_check_session_config(
             profile,
             implementation,
             llm_catalog,
             llm_catalog_status,
             prehen_home
           ),
         :ok <- support_check_wrapper(wrapper, implementation, session_config) do
      {:ok, profile}
    end
  end

  defp supported_profile(
         _profile,
         _implementations_by_name,
         _llm_catalog,
         _llm_catalog_status,
         _prehen_home
       ),
       do: {:error, :invalid_profile}

  defp export_support_check(wrapper) do
    case Code.ensure_loaded(wrapper) do
      {:module, ^wrapper} ->
        if function_exported?(wrapper, :support_check, 1) do
          :ok
        else
          {:error, :missing_support_check}
        end

      {:error, reason} ->
        {:error, {:wrapper_unavailable, reason}}
    end
  end

  defp implementation_for_profile(
         %Profile{implementation: implementation_name},
         implementations_by_name
       )
       when is_binary(implementation_name) and implementation_name != "" do
    case Map.fetch(implementations_by_name, implementation_name) do
      {:ok, implementation} -> {:ok, implementation}
      :error -> {:error, {:implementation_not_found, implementation_name}}
    end
  end

  defp implementation_for_profile(
         %Profile{command: command, args: args, env: env, wrapper: wrapper} = profile,
         _implementations_by_name
       )
       when (is_binary(command) and command != "") or is_list(command) do
    with {:ok, normalized_command, normalized_args} <- normalize_command(command, args),
         {:ok, normalized_wrapper} <- wrapper_module(%{wrapper: wrapper}) do
      {:ok,
       %Implementation{
         name: profile.implementation || profile.name,
         transport: profile.transport || :stdio,
         command: normalized_command,
         args: normalized_args,
         env: normalize_env(env),
         opts: %{},
         wrapper: normalized_wrapper
       }}
    end
  end

  defp implementation_for_profile(_profile, _implementations_by_name), do: {:error, :not_found}

  defp support_check_session_config(
         %Profile{} = profile,
         %Implementation{} = implementation,
         llm_catalog,
         llm_catalog_status,
         prehen_home
       ) do
    with {:ok, profile_environment} <-
           ProfileEnvironment.load(profile, prehen_home: prehen_home),
         {:ok, %SessionConfig{} = base_session_config} <-
           Config.resolve_session_config(
             %{
               agent_profiles: [profile],
               agent_implementations: [implementation],
               llm_catalog: llm_catalog,
               llm_catalog_status: llm_catalog_status,
               prehen_home: prehen_home
             },
             []
           ),
         system_prompt <-
           PromptBuilder.build(
             profile_environment,
             %{
               profile_name: profile.name,
               provider: base_session_config.provider,
               model: base_session_config.model
             },
             @default_capabilities
           ) do
      {:ok,
       %SessionConfig{
         base_session_config
         | workspace: profile_environment.workspace_dir,
           profile_dir: profile_environment.profile_dir,
           runtime_id: implementation.name,
           transport_id: implementation.transport || profile.transport,
           system_prompt: system_prompt
       }}
    end
  end

  defp support_check_wrapper(wrapper, %Implementation{transport: :nif}, session_config) do
    case wrapper.support_check(session_config) do
      :ok -> :ok
      {:error, :transport_unavailable} -> :ok
      other -> other
    end
  end

  defp support_check_wrapper(wrapper, _implementation, session_config),
    do: wrapper.support_check(session_config)

  defp wrapper_module(%Implementation{wrapper: wrapper}), do: wrapper_module(%{wrapper: wrapper})

  defp wrapper_module(%{wrapper: wrapper}) when is_atom(wrapper), do: {:ok, wrapper}
  defp wrapper_module(_implementation), do: {:error, :missing_wrapper}

  defp normalize_command([command | extra_args], args)
       when is_binary(command) and command != "" do
    {:ok, command, Enum.map(extra_args ++ List.wrap(args), &to_string/1)}
  end

  defp normalize_command(command, args) when is_binary(command) and command != "" do
    {:ok, command, Enum.map(List.wrap(args), &to_string/1)}
  end

  defp normalize_command(_command, _args), do: {:error, :missing_command}

  defp normalize_env(env) when is_map(env),
    do: Map.new(env, fn {key, value} -> {to_string(key), to_string(value)} end)

  defp normalize_env(_env), do: %{}

  defp log_unsupported_profile(%Profile{name: name}, reason) do
    Logger.warning(fn ->
      "agent profile #{inspect(name)} filtered out during support check: " <>
        format_rejection_reason(reason)
    end)
  end

  defp log_unsupported_profile(profile, reason) do
    Logger.warning(fn ->
      "agent profile #{inspect(profile)} filtered out during support check: " <>
        format_rejection_reason(reason)
    end)
  end

  defp format_rejection_reason(%{reason: reason, phase: phase} = detail) do
    [
      Atom.to_string(reason),
      "phase=" <> inspect(phase),
      if(is_binary(detail[:detail]), do: "detail=" <> detail.detail, else: nil),
      if(is_binary(detail[:stdout_excerpt]),
        do: "stdout=" <> inspect(detail.stdout_excerpt),
        else: nil
      ),
      if(is_binary(detail[:stderr_excerpt]),
        do: "stderr=" <> inspect(detail.stderr_excerpt),
        else: nil
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp format_rejection_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_rejection_reason(reason), do: inspect(reason)

  defp normalize_llm_catalog_status(status, _llm_catalog)
       when status in [:valid, :invalid, :absent],
       do: status

  defp normalize_llm_catalog_status(_status, llm_catalog) when not is_nil(llm_catalog), do: :valid
  defp normalize_llm_catalog_status(_status, _llm_catalog), do: :absent

  defp supported_ordered(state), do: Map.get(state, :supported_ordered, state.ordered)
  defp supported_by_name(state), do: Map.get(state, :supported_by_name, state.by_name)
end
