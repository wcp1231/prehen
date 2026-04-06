defmodule PrehenWeb.LLMOpenAIController do
  use Phoenix.Controller, formats: [:json]

  require Logger

  alias Prehen.LLM.Gateway
  alias Prehen.LLM.OpenAICompat
  alias Prehen.LLM.OpenAIResponsesCompat

  action_fallback(PrehenWeb.FallbackController)

  def create_chat_completion(conn, params) when is_map(params) do
    with {:ok, payload} <- OpenAICompat.normalize_chat_request(params),
         {:ok, response, _meta} <- Gateway.chat_completion(Prehen.Config.load(), payload, []) do
      send_encoded_response(conn, OpenAICompat.encode_chat_result(response))
    else
      {:error, reason} ->
        log_gateway_error("chat.completions", params, reason)
        {:error, reason}
    end
  end

  def create_chat_completion(_conn, _params), do: {:error, :invalid_request}

  def create_response(conn, params) when is_map(params) do
    with {:ok, payload} <- OpenAIResponsesCompat.normalize_request(params),
         {:ok, response, _meta} <- Gateway.chat_completion(Prehen.Config.load(), payload, []) do
      send_encoded_response(conn, OpenAIResponsesCompat.encode_response_result(response))
    else
      {:error, reason} ->
        log_gateway_error("responses", params, reason)
        {:error, reason}
    end
  end

  def create_response(_conn, _params), do: {:error, :invalid_request}

  defp send_encoded_response(conn, %{status: status, headers: headers, body: body}) do
    conn =
      Enum.reduce(headers, conn, fn {name, value}, acc ->
        Plug.Conn.put_resp_header(acc, name, value)
      end)

    Plug.Conn.send_resp(conn, status, body)
  end

  defp log_gateway_error(protocol, params, reason) do
    Logger.warning(fn ->
      model = Map.get(params, "model")
      input_type = params |> Map.get("input") |> classify_input()
      messages_count = params |> Map.get("messages", []) |> count_if_list()
      tools_count = params |> Map.get("tools", []) |> count_if_list()

      "llm gateway #{protocol} request failed model=#{inspect(model)} reason=#{inspect(reason)} input=#{input_type} messages=#{messages_count} tools=#{tools_count} stream=#{inspect(Map.get(params, "stream"))}"
    end)
  end

  defp classify_input(nil), do: "nil"
  defp classify_input(value) when is_binary(value), do: "string"
  defp classify_input(value) when is_list(value), do: "list"
  defp classify_input(value) when is_map(value), do: "map"
  defp classify_input(_value), do: "other"

  defp count_if_list(value) when is_list(value), do: length(value)
  defp count_if_list(_value), do: 0
end
