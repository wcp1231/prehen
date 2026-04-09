defmodule Prehen.Gateway.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    children = [
      {Prehen.Agents.Registry, registry_opts(opts)},
      {Prehen.Gateway.SessionRegistry, []},
      {Prehen.Gateway.InboxProjection, []},
      {Registry, keys: :unique, name: PrehenWeb.SessionChannelRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: Prehen.Gateway.SessionWorkerSupervisor}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc false
  def registry_opts(opts) do
    llm_catalog = Keyword.get(opts, :llm_catalog)

    [
      profiles: Keyword.get(opts, :agent_profiles, []),
      implementations: Keyword.get(opts, :agent_implementations, []),
      llm_catalog: llm_catalog,
      llm_catalog_status:
        normalize_llm_catalog_status(Keyword.get(opts, :llm_catalog_status), llm_catalog),
      prehen_home: Keyword.get(opts, :prehen_home)
    ]
  end

  defp normalize_llm_catalog_status(status, _llm_catalog)
       when status in [:valid, :invalid, :absent],
       do: status

  defp normalize_llm_catalog_status(_status, llm_catalog) when not is_nil(llm_catalog), do: :valid
  defp normalize_llm_catalog_status(_status, _llm_catalog), do: :absent
end
