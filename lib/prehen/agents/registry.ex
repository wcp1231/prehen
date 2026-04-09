defmodule Prehen.Agents.Registry do
  @moduledoc false

  use GenServer
  require Logger

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Implementations
  alias Prehen.Agents.Profile
  alias Prehen.Agents.Profile.ImplementationRef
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
    custom_implementations = Keyword.get(opts, :implementations, [])
    llm_catalog = Keyword.get(opts, :llm_catalog)

    llm_catalog_status =
      normalize_llm_catalog_status(Keyword.get(opts, :llm_catalog_status), llm_catalog)

    prehen_home = Keyword.get(opts, :prehen_home)

    {:ok,
     build_state(
       profiles,
       custom_implementations,
       llm_catalog,
       llm_catalog_status,
       prehen_home
     )}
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

  defp build_state(
         profiles,
         custom_implementations,
         llm_catalog,
         llm_catalog_status,
         prehen_home
       ) do
    implementations =
      Implementations.all()
      |> Enum.concat(custom_implementations)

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
         :ok <- export_support_check(implementation.module),
         {:ok, session_config} <-
           support_check_session_config(
             profile,
             implementation,
             llm_catalog,
             llm_catalog_status,
             prehen_home
           ),
         :ok <- support_check_wrapper(implementation, session_config) do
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

  defp export_support_check(module) when is_atom(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        if function_exported?(module, :support_check, 1) do
          :ok
        else
          {:error, :missing_support_check}
        end

      {:error, reason} ->
        {:error, {:wrapper_unavailable, reason}}
    end
  end

  defp export_support_check(_module), do: {:error, :invalid_implementation_module}

  defp implementation_for_profile(
         %Profile{implementation: implementation_ref},
         implementations_by_name
       )
       when is_map(implementation_ref) do
    with {:ok, %ImplementationRef{} = normalized_ref} <- ImplementationRef.new(implementation_ref),
         {:ok, %Implementation{} = implementation} <-
           Map.fetch(implementations_by_name, normalized_ref.name) do
      {:ok,
       %Implementation{
         implementation
         | opts: Map.merge(implementation.opts || %{}, normalized_ref.opts || %{})
       }}
    else
      {:error, :missing_name} ->
        {:error, :invalid_profile}

      {:error, :invalid_opts} ->
        {:error, :invalid_profile}

      :error ->
        {:error, {:implementation_not_found, implementation_ref_name(implementation_ref)}}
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
               llm_catalog: llm_catalog,
               llm_catalog_status: llm_catalog_status,
               prehen_home: prehen_home
             },
             implementation: implementation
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
           implementation: implementation,
           system_prompt: system_prompt
       }}
    end
  end

  defp support_check_wrapper(
         %Implementation{module: Prehen.Agents.Transports.Nif} = implementation,
         session_config
       ) do
    case implementation.module.support_check(session_config) do
      {:error, :transport_unavailable} -> :ok
      other -> other
    end
  end

  defp support_check_wrapper(%Implementation{module: module}, session_config),
    do: module.support_check(session_config)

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

  defp implementation_ref_name(%ImplementationRef{name: name}), do: name

  defp implementation_ref_name(ref) when is_map(ref),
    do: Map.get(ref, :name, Map.get(ref, "name"))

  defp implementation_ref_name(_ref), do: nil

  defp supported_ordered(state), do: Map.get(state, :supported_ordered, state.ordered)
  defp supported_by_name(state), do: Map.get(state, :supported_by_name, state.by_name)
end
