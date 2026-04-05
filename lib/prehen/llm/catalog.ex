defmodule Prehen.LLM.Catalog do
  @moduledoc false

  alias Prehen.LLM.Provider
  alias Prehen.LLM.Route

  defstruct providers: %{}, routes: %{}

  @type t :: %__MODULE__{
          providers: %{optional(String.t()) => Provider.t()},
          routes: %{optional(String.t()) => Route.t()}
        }

  def build(config) when is_map(config) do
    with {:ok, providers} <-
           build_providers(Map.get(config, :providers, Map.get(config, "providers", %{}))),
         {:ok, routes} <-
           build_routes(
             Map.get(config, :llm_routes, Map.get(config, "llm_routes", %{})),
             providers
           ) do
      {:ok, %__MODULE__{providers: providers, routes: routes}}
    end
  end

  def build(_config), do: {:error, :invalid_catalog}

  def fetch_provider(%__MODULE__{providers: providers}, name),
    do: Map.fetch(providers, to_string(name))

  def fetch_route(%__MODULE__{routes: routes}, name), do: Map.fetch(routes, to_string(name))

  defp build_providers(providers) when is_map(providers) do
    providers
    |> Enum.reduce_while({:ok, %{}}, fn {name, attrs}, {:ok, acc} ->
      case Provider.build(name, attrs) do
        {:ok, provider} -> {:cont, {:ok, Map.put(acc, provider.name, provider)}}
        {:error, reason} -> {:halt, {:error, {:invalid_provider, to_string(name), reason}}}
      end
    end)
  end

  defp build_providers(_providers), do: {:ok, %{}}

  defp build_routes(routes, providers) when is_map(routes) do
    routes
    |> Enum.reduce_while({:ok, %{}}, fn {name, attrs}, {:ok, acc} ->
      case Route.build(name, attrs, providers) do
        {:ok, route} -> {:cont, {:ok, Map.put(acc, route.name, route)}}
        {:error, reason} -> {:halt, {:error, {:invalid_route, to_string(name), reason}}}
      end
    end)
  end

  defp build_routes(_routes, _providers), do: {:ok, %{}}
end
