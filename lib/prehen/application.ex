defmodule Prehen.Application do
  @moduledoc """
  Prehen 应用根监督树。

  中文：
  - 统一启动当前 Gateway MVP 所需的核心子系统。
  - 提供健康检查快照，便于定位子系统状态。

  English:
  - Root supervision tree for platform subsystems.
  - Boots the core subsystems required by the current gateway MVP.
  - Exposes health snapshots for operational diagnostics.
  """

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    with :ok <- Prehen.Home.ensure_layout(),
         :ok <- Prehen.Providers.CredentialStore.ensure_root(Prehen.Home.root()) do
      config = load_boot_config()

      children = [
        {Phoenix.PubSub, name: Prehen.PubSub},
        Prehen.MCP.SessionAuth,
        {Prehen.Gateway.Supervisor, gateway_opts(config)},
        {Prehen.Observability.TraceCollector, []},
        PrehenWeb.Endpoint
      ]

      opts = [strategy: :one_for_one, name: Prehen.Supervisor]
      Logger.info("prehen supervision tree booting (#{length(children)} children)")
      Supervisor.start_link(children, opts)
    else
      {:error, reason} ->
        {:error, {:prehen_home_init_failed, reason}}
    end
  end

  @doc false
  def load_boot_config do
    case Application.get_env(:prehen, :boot_config, []) do
      overrides when is_list(overrides) -> Prehen.Config.load(overrides)
      overrides when is_map(overrides) -> Prehen.Config.load(Map.to_list(overrides))
      _ -> Prehen.Config.load()
    end
  end

  @doc false
  def gateway_opts(config) when is_map(config) do
    llm_catalog = Map.get(config, :llm_catalog)

    [
      agent_profiles: Map.get(config, :agent_profiles, []),
      llm_catalog: llm_catalog,
      llm_catalog_status:
        normalize_llm_catalog_status(Map.get(config, :llm_catalog_status), llm_catalog),
      prehen_home: Prehen.Home.root()
    ]
  end

  @spec health() :: map()
  def health do
    %{
      gateway_supervisor: supervisor_health(Prehen.Gateway.Supervisor),
      agent_registry: module_health(Prehen.Agents.Registry),
      trace_collector: module_health(Prehen.Observability.TraceCollector)
    }
  end

  defp module_health(module) do
    case Process.whereis(module) do
      nil -> %{status: :down}
      pid -> %{status: :up, pid: pid}
    end
  end

  defp supervisor_health(module) do
    case Process.whereis(module) do
      nil ->
        %{status: :down}

      _pid ->
        %{status: :up, children: Supervisor.count_children(module)}
    end
  rescue
    _ -> %{status: :up}
  end

  defp normalize_llm_catalog_status(status, _llm_catalog)
       when status in [:valid, :invalid, :absent],
       do: status

  defp normalize_llm_catalog_status(_status, llm_catalog) when not is_nil(llm_catalog), do: :valid
  defp normalize_llm_catalog_status(_status, _llm_catalog), do: :absent
end
