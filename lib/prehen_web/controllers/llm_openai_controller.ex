defmodule PrehenWeb.LLMOpenAIController do
  use Phoenix.Controller, formats: [:json]

  alias Prehen.LLM.Gateway
  alias Prehen.LLM.OpenAICompat

  action_fallback(PrehenWeb.FallbackController)

  def create_chat_completion(conn, params) when is_map(params) do
    with {:ok, payload} <- OpenAICompat.normalize_chat_request(params),
         {:ok, response, _meta} <- Gateway.chat_completion(Prehen.Config.load(), payload, []) do
      send_encoded_response(conn, OpenAICompat.encode_chat_result(response))
    else
      {:error, reason} ->
        {:error, reason}
    end
  end

  def create_chat_completion(_conn, _params), do: {:error, :invalid_request}

  defp send_encoded_response(conn, %{status: status, headers: headers, body: body}) do
    conn =
      Enum.reduce(headers, conn, fn {name, value}, acc ->
        Plug.Conn.put_resp_header(acc, name, value)
      end)

    Plug.Conn.send_resp(conn, status, body)
  end
end
