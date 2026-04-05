defmodule Prehen.LLM.RouteResolver do
  @moduledoc false

  alias Prehen.LLM.Catalog

  @type attempt :: %{provider: String.t(), model: String.t(), source: term()}

  @spec resolve(Catalog.t(), keyword()) :: {:ok, [attempt()]} | {:error, term()}
  def resolve(%Catalog{} = catalog, provider: provider, model: model)
      when is_binary(provider) and is_binary(model) do
    cond do
      provider != "prehen" ->
        {:ok, [%{provider: provider, model: model, source: :explicit}]}

      match?({:ok, _route}, Catalog.fetch_route(catalog, model)) ->
        route_attempts(catalog, model)

      true ->
        {:error, :unknown_route}
    end
  end

  def resolve(_catalog, _opts), do: {:error, :invalid_route_request}

  defp route_attempts(catalog, route_name) do
    with {:ok, route} <- Catalog.fetch_route(catalog, route_name) do
      {:ok,
       [
         Map.put(route.primary, :source, {:route, route_name, :primary})
         | Enum.map(route.fallbacks, &Map.put(&1, :source, {:route, route_name, :fallback}))
       ]}
    end
  end
end
