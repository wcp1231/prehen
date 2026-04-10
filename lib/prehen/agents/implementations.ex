defmodule Prehen.Agents.Implementations do
  @moduledoc false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Transports.Nif

  @builtin %{
    "builtin_agent" => %Implementation{
      name: "builtin_agent",
      module: Nif,
      opts: %{poll_interval_ms: 100, idle_timeout_ms: 300_000}
    }
  }

  @spec all() :: [Implementation.t()]
  def all, do: Map.values(@builtin)

  @spec fetch(String.t() | atom()) :: {:ok, Implementation.t()} | {:error, :not_found}
  def fetch(name) when is_binary(name) do
    case Map.fetch(@builtin, name) do
      {:ok, implementation} -> {:ok, implementation}
      :error -> {:error, :not_found}
    end
  end

  def fetch(name) when is_atom(name), do: fetch(Atom.to_string(name))
  def fetch(_name), do: {:error, :not_found}
end
