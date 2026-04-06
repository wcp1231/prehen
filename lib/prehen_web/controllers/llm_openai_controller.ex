defmodule PrehenWeb.LLMOpenAIController do
  use Phoenix.Controller, formats: [:json]

  alias Prehen.Config
  alias Prehen.Home
  alias Prehen.LLM.{Catalog, Gateway, RouteResolver}
  alias Prehen.Providers.Adapters.ReqLLM
  alias Prehen.Providers.CredentialStore

  action_fallback(PrehenWeb.FallbackController)

  def create_chat_completion(conn, %{"model" => model, "messages" => messages} = params) do
    config = Config.load()
    request_provider = Map.get(params, "provider", "prehen")

    with %Catalog{} = catalog <- Map.get(config, :llm_catalog),
         {:ok, attempts} <-
           RouteResolver.resolve(catalog, provider: request_provider, model: model),
         {:ok, response, _meta} <-
           Gateway.dispatch(attempts, %{"model" => model, "messages" => messages},
             adapter: fn attempt, _payload ->
               dispatch_attempt(catalog, attempt, params)
             end
           ) do
      json(conn, response)
    else
      nil -> {:error, :not_found}
      :error -> {:error, :not_found}
      {:error, %{reason: reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  def create_chat_completion(_conn, _params), do: {:error, :invalid_request}

  defp dispatch_attempt(catalog, attempt, params) do
    with {:ok, provider} <- Catalog.fetch_provider(catalog, attempt.provider),
         {:ok, credential} <- CredentialStore.fetch(Home.root(), provider.auth_ref) do
      ReqLLM.chat_completion(provider, credential, %{
        "model" => attempt.model,
        "messages" => Map.get(params, "messages", []),
        "receive_timeout" => 5_000
      })
    end
  end
end
