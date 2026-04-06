defmodule Prehen.LLM.RouteResolver do
  @moduledoc false

  alias Prehen.LLM.Catalog

  @type attempt :: %{provider: String.t(), model: String.t(), source: term()}

  @spec resolve(Catalog.t(), {:route, String.t()}) :: {:ok, [attempt()]} | {:error, term()}
  def resolve(%Catalog{} = catalog, {:route, route_name}) when is_binary(route_name),
    do: route_attempts(catalog, route_name)

  def resolve(_catalog, _opts), do: {:error, :invalid_route_request}

  defp route_attempts(catalog, route_name) do
    with {:ok, route} <- Catalog.fetch_route(catalog, route_name) do
      {:ok,
       [
         Map.put(route.primary, :source, {:route, route_name, :primary})
         | Enum.map(route.fallbacks, &Map.put(&1, :source, {:route, route_name, :fallback}))
       ]}
    else
      :error -> {:error, :unknown_route}
    end
  end
end
