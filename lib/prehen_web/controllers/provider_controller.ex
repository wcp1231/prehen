defmodule PrehenWeb.ProviderController do
  use Phoenix.Controller, formats: [:json]

  alias Prehen.Config
  alias Prehen.Home
  alias Prehen.LLM.Catalog
  alias Prehen.Providers.CredentialStore
  alias Prehen.UserConfigStore

  action_fallback(PrehenWeb.FallbackController)

  def index(conn, _params) do
    config = Config.load()
    root = Home.root()

    providers =
      case Map.get(config, :llm_catalog) do
        %Catalog{providers: provider_map} ->
          provider_map
          |> Map.values()
          |> Enum.sort_by(& &1.name)
          |> Enum.map(fn provider ->
            %{
              name: provider.name,
              adapter: Atom.to_string(provider.adapter),
              base_url: provider.base_url,
              auth_ref: provider.auth_ref,
              status: provider_status(root, provider.auth_ref)
            }
          end)

        _ ->
          []
      end

    json(conn, %{providers: providers})
  end

  def put_credentials(conn, %{
        "provider" => provider_name,
        "type" => "api_key",
        "api_key" => api_key
      }) do
    config = Config.load()

    with %Catalog{} = catalog <- Map.get(config, :llm_catalog),
         {:ok, provider} <- Catalog.fetch_provider(catalog, provider_name),
         :ok <-
           CredentialStore.put(Home.root(), provider.auth_ref, %{
             type: "api_key",
             api_key: api_key
           }) do
      json(conn, %{
        provider: %{
          name: provider.name,
          auth_ref: provider.auth_ref,
          status: "configured"
        }
      })
    else
      nil -> {:error, :not_found}
      :error -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  def put_credentials(_conn, _params), do: {:error, :invalid_credential}

  def create(conn, %{"name" => _name, "base_url" => _base_url, "api_key" => _api_key} = params) do
    with {:ok, result} <- UserConfigStore.upsert_openai_compatible_provider(Home.root(), params) do
      json(conn, result)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def create(_conn, _params), do: {:error, :invalid_provider}

  defp provider_status(root, auth_ref) do
    root
    |> CredentialStore.status(auth_ref)
    |> Atom.to_string()
  end
end
