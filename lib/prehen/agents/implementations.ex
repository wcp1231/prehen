defmodule Prehen.Agents.Implementations do
  @moduledoc false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Transports.Nif
  alias Prehen.Agents.Wrappers.PiCodingAgent

  @builtin %{
    "builtin_nif" => %Implementation{
      name: "builtin_nif",
      module: Nif,
      opts: %{poll_interval_ms: 100}
    },
    "pi_coding_agent" => %Implementation{
      name: "pi_coding_agent",
      module: PiCodingAgent,
      opts: %{command: "pi", args: [], env: %{}}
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
