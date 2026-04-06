defmodule Prehen.LLM.Gateway do
  @moduledoc false

  alias Prehen.Home
  alias Prehen.LLM.{Catalog, FallbackPolicy, ModelRef, RouteResolver}
  alias Prehen.Providers.Adapters.ReqLLM
  alias Prehen.Providers.CredentialStore

  @spec dispatch([map()], map(), keyword()) :: {:ok, map(), map()} | {:error, map() | term()}
  def dispatch(attempts, payload, opts \\ []) when is_list(attempts) and is_map(payload) do
    adapter = Keyword.fetch!(opts, :adapter)

    case attempts do
      [] -> {:error, :no_attempts}
      _ -> do_dispatch(attempts, payload, adapter, 0, [])
    end
  end

  defp do_dispatch([attempt | rest], payload, adapter, attempt_index, errors) do
    case invoke_adapter(adapter, attempt, payload) do
      {:ok, response} ->
        {:ok, response,
         %{attempt_index: attempt_index, attempt: attempt, errors: Enum.reverse(errors)}}

      {:error, reason} ->
        entry = %{attempt: attempt, attempt_index: attempt_index, reason: reason}

        if rest != [] and FallbackPolicy.retryable?(reason) do
          do_dispatch(rest, payload, adapter, attempt_index + 1, [entry | errors])
        else
          {:error,
           %{
             attempt: attempt,
             attempt_index: attempt_index,
             reason: reason,
             errors: Enum.reverse([entry | errors])
           }}
        end
    end
  end

  @spec chat_completion(map(), map(), keyword()) :: {:ok, map(), map()} | {:error, term()}
  def chat_completion(config, payload, opts \\ [])

  def chat_completion(config, %{"model" => model} = payload, opts) when is_map(config) do
    with %Catalog{} = catalog <- Map.get(config, :llm_catalog),
         {:ok, model_ref} <- ModelRef.parse(model),
         {:ok, attempts} <- build_attempts(catalog, model_ref),
         {:ok, response, meta} <- dispatch_chat_completion(catalog, attempts, payload, opts) do
      {:ok, response, Map.merge(meta, %{model_ref: model_ref, attempts: attempts})}
    else
      nil -> {:error, :missing_llm_catalog}
      {:error, reason} -> {:error, reason}
      _other -> {:error, :missing_llm_catalog}
    end
  end

  def chat_completion(_config, _payload, _opts), do: {:error, :invalid_request}

  defp invoke_adapter(adapter, attempt, payload) when is_function(adapter, 2),
    do: adapter.(attempt, payload)

  defp invoke_adapter(adapter, attempt, _payload) when is_function(adapter, 1),
    do: adapter.(attempt)

  defp dispatch_chat_completion(catalog, attempts, payload, opts) do
    adapter = Keyword.get(opts, :adapter, &default_adapter/4)
    fetch_credential = Keyword.get(opts, :fetch_credential, &default_fetch_credential/1)

    do_dispatch_chat_completion(catalog, attempts, payload, adapter, fetch_credential, 0, [])
  end

  defp do_dispatch_chat_completion(
         catalog,
         [attempt | rest],
         payload,
         adapter,
         fetch_credential,
         attempt_index,
         errors
       ) do
    with {:ok, provider} <- fetch_provider(catalog, attempt.provider),
         {:ok, credential} <- fetch_credential.(provider.auth_ref),
         {:ok, response} <-
           adapter.(attempt, provider, credential, Map.put(payload, "model", attempt.model)) do
      {:ok, response,
       %{
         attempt_index: attempt_index,
         fallback_count: attempt_index,
         selected_attempt: attempt,
         errors: Enum.reverse(errors)
       }}
    else
      {:error, reason} ->
        entry = %{attempt: attempt, attempt_index: attempt_index, reason: reason}

        if rest != [] and FallbackPolicy.retryable?(reason) do
          do_dispatch_chat_completion(
            catalog,
            rest,
            payload,
            adapter,
            fetch_credential,
            attempt_index + 1,
            [entry | errors]
          )
        else
          {:error, reason}
        end
    end
  end

  defp do_dispatch_chat_completion(
         _catalog,
         [],
         _payload,
         _adapter,
         _fetch_credential,
         _attempt_index,
         _errors
       ),
       do: {:error, :no_attempts}

  defp default_adapter(_attempt, provider, credential, payload),
    do: ReqLLM.chat_completion(provider, credential, payload)

  defp default_fetch_credential(auth_ref), do: CredentialStore.fetch(Home.root(), auth_ref)

  defp build_attempts(catalog, {:provider_model, provider, model}) do
    with {:ok, _provider} <- fetch_provider(catalog, provider) do
      {:ok, [%{provider: provider, model: model, source: :direct}]}
    end
  end

  defp build_attempts(catalog, {:route, route_name}) do
    RouteResolver.resolve(catalog, {:route, route_name})
  end

  defp fetch_provider(catalog, provider) do
    case Catalog.fetch_provider(catalog, provider) do
      {:ok, provider_struct} -> {:ok, provider_struct}
      :error -> {:error, :unknown_provider}
    end
  end
end
