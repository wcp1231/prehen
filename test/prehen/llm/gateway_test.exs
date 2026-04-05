defmodule Prehen.LLM.GatewayTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.Gateway

  test "falls back to the second attempt when the first provider is rate limited" do
    adapter = fn
      %{provider: "openai"} ->
        {:error, {:upstream_http_error, 429}}

      %{provider: "anthropic"} ->
        {:ok,
         %{
           "id" => "chatcmpl_2",
           "choices" => [%{"message" => %{"role" => "assistant", "content" => "ok"}}]
         }}
    end

    attempts = [
      %{provider: "openai", model: "gpt-4.1-mini"},
      %{provider: "anthropic", model: "claude-sonnet-4"}
    ]

    assert {:ok, response, meta} =
             Gateway.dispatch(attempts, %{messages: [%{role: "user", content: "hi"}]},
               adapter: adapter
             )

    assert get_in(response, ["choices", Access.at(0), "message", "content"]) == "ok"
    assert meta.attempt_index == 1
  end
end
