defmodule PrehenWeb.LLMOpenAIController do
  use Phoenix.Controller, formats: [:json]

  alias Prehen.LLM.Gateway

  action_fallback(PrehenWeb.FallbackController)

  def create_chat_completion(conn, params) when is_map(params) do
    with {:ok, response, _meta} <- Gateway.chat_completion(Prehen.Config.load(), params, []) do
      json(conn, response)
    end
  end

  def create_chat_completion(_conn, _params), do: {:error, :invalid_request}
end
