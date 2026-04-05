defmodule Prehen.Providers.Adapters.ReqLLM do
  @moduledoc false

  @behaviour Prehen.Providers.Adapter

  alias Prehen.LLM.Provider
  alias ReqLLM.Response

  @default_receive_timeout 5_000

  @impl true
  def chat_completion(%Provider{} = provider, %{type: "api_key", api_key: api_key}, payload)
      when is_binary(api_key) and is_map(payload) do
    model_id = fetch_payload(payload, "model")
    messages = fetch_payload(payload, "messages", [])

    with {:ok, model_spec} <- build_model_spec(provider, model_id),
         {:ok, normalized_messages} <- normalize_messages(messages),
         {:ok, response} <-
           ReqLLM.generate_text(model_spec, normalized_messages,
             api_key: api_key,
             base_url: provider.base_url,
             receive_timeout: fetch_payload(payload, "receive_timeout", @default_receive_timeout)
           ) do
      {:ok, normalize_response(response, model_id)}
    else
      {:error, reason} -> {:error, classify_req_llm_error(reason)}
    end
  end

  def chat_completion(_provider, _credential, _payload), do: {:error, :invalid_credentials}

  defp build_model_spec(provider, model_id) when is_binary(model_id) and model_id != "" do
    {:ok,
     %{
       provider: req_llm_provider(provider),
       id: model_id,
       model: model_id,
       provider_model_id: model_id,
       capabilities: %{chat: true},
       extra: model_extra(provider)
     }}
  end

  defp build_model_spec(_provider, _model_id), do: {:error, :invalid_request}

  defp req_llm_provider(%Provider{adapter: :openai_compatible}), do: :openai
  defp req_llm_provider(%Provider{adapter: :anthropic_compatible}), do: :anthropic

  defp model_extra(%Provider{adapter: :openai_compatible}),
    do: %{wire: %{protocol: "openai_chat"}}

  defp model_extra(%Provider{adapter: :anthropic_compatible}), do: %{}

  defp normalize_messages(messages) when is_list(messages) do
    messages
    |> Enum.reduce_while({:ok, []}, fn message, {:ok, acc} ->
      case normalize_message(message) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      other -> other
    end
  end

  defp normalize_messages(_messages), do: {:error, :invalid_request}

  defp normalize_message(%{"role" => role, "content" => content}),
    do: normalize_role_message(role, content)

  defp normalize_message(%{role: role, content: content}),
    do: normalize_role_message(role, content)

  defp normalize_message(_message), do: {:error, :invalid_request}

  defp normalize_role_message(role, content) do
    case normalize_content(content) do
      nil ->
        {:error, :invalid_request}

      normalized ->
        case to_string(role) do
          "system" -> {:ok, ReqLLM.Context.system(normalized)}
          "user" -> {:ok, ReqLLM.Context.user(normalized)}
          "assistant" -> {:ok, ReqLLM.Context.assistant(normalized)}
          _ -> {:error, :invalid_request}
        end
    end
  end

  defp normalize_content(content) when is_binary(content), do: content

  defp normalize_content(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} -> text
      %{type: "text", text: text} -> text
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      texts -> Enum.join(texts, "")
    end
  end

  defp normalize_content(_content), do: nil

  defp normalize_response(%Response{} = response, model_id) do
    finish_reason =
      response.finish_reason
      |> normalize_finish_reason()

    response_map = %{
      "id" => response.id || "chatcmpl_prehen",
      "object" => "chat.completion",
      "model" => model_id,
      "choices" => [
        %{
          "index" => 0,
          "message" => %{
            "role" => "assistant",
            "content" => Response.text(response) || ""
          },
          "finish_reason" => finish_reason
        }
      ]
    }

    case normalize_usage(response.usage) do
      nil -> response_map
      usage -> Map.put(response_map, "usage", usage)
    end
  end

  defp normalize_finish_reason(nil), do: "stop"
  defp normalize_finish_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp normalize_finish_reason(reason) when is_binary(reason), do: reason
  defp normalize_finish_reason(_reason), do: "stop"

  defp normalize_usage(usage) when is_map(usage) do
    prompt_tokens = Map.get(usage, :input_tokens, Map.get(usage, "input_tokens"))
    completion_tokens = Map.get(usage, :output_tokens, Map.get(usage, "output_tokens"))

    if is_integer(prompt_tokens) and is_integer(completion_tokens) do
      %{
        "prompt_tokens" => prompt_tokens,
        "completion_tokens" => completion_tokens,
        "total_tokens" => prompt_tokens + completion_tokens
      }
    end
  end

  defp normalize_usage(_usage), do: nil

  defp classify_req_llm_error(%Req.TransportError{reason: :timeout}), do: :timeout
  defp classify_req_llm_error(%Req.TransportError{}), do: :network_error
  defp classify_req_llm_error(%Req.Response{status: 401}), do: :auth_invalid
  defp classify_req_llm_error(%Req.Response{status: 403}), do: :auth_invalid
  defp classify_req_llm_error(%Req.Response{status: 404}), do: :model_unavailable
  defp classify_req_llm_error(%Req.Response{status: 429}), do: {:upstream_http_error, 429}

  defp classify_req_llm_error(%Req.Response{status: status})
       when is_integer(status) and status >= 500,
       do: {:upstream_http_error, status}

  defp classify_req_llm_error(:timeout), do: :timeout
  defp classify_req_llm_error(:network_error), do: :network_error
  defp classify_req_llm_error(reason), do: reason

  defp fetch_payload(payload, key, default \\ nil) do
    Map.get(payload, key, Map.get(payload, String.to_atom(key), default))
  end
end
