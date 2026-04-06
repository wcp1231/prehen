defmodule Prehen.LLM.GatewayTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.{Catalog, Gateway}

  setup do
    {:ok, catalog} =
      Catalog.build(%{
        providers: %{
          "openai" => %{"adapter" => "openai_compatible", "base_url" => "http://openai.test"},
          "anthropic" => %{
            "adapter" => "openai_compatible",
            "base_url" => "http://anthropic.test"
          }
        },
        llm_routes: %{
          "coder_default" => %{
            "primary" => %{"provider" => "openai", "model" => "gpt-4.1-mini"},
            "fallbacks" => [%{"provider" => "anthropic", "model" => "claude-sonnet-4"}]
          }
        }
      })

    %{config: %{llm_catalog: catalog}}
  end

  test "route-backed requests fall back on retryable errors", %{config: config} do
    adapter = fn
      %{provider: "openai", model: "gpt-4.1-mini"}, _provider, _credential, _payload ->
        {:error, {:upstream_http_error, 429}}

      %{provider: "anthropic", model: "claude-sonnet-4"}, _provider, _credential, _payload ->
        {:ok,
         %{
           "id" => "chatcmpl_2",
           "choices" => [%{"message" => %{"role" => "assistant", "content" => "ok"}}]
         }}
    end

    fetch_credential = fn
      "openai" -> {:ok, %{type: "api_key", api_key: "sk-openai"}}
      "anthropic" -> {:ok, %{type: "api_key", api_key: "sk-anthropic"}}
    end

    assert {:ok, response, meta} =
             Gateway.chat_completion(
               config,
               %{
                 "model" => "prehen/coder_default",
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               },
               adapter: adapter,
               fetch_credential: fetch_credential
             )

    assert get_in(response, ["choices", Access.at(0), "message", "content"]) == "ok"
    assert meta.fallback_count == 1
    assert meta.selected_attempt.provider == "anthropic"
  end

  test "direct provider/model requests do not fall back", %{config: config} do
    adapter = fn _attempt, _provider, _credential, _payload ->
      {:error, :provider_unavailable}
    end

    fetch_credential = fn "openai" -> {:ok, %{type: "api_key", api_key: "sk-openai"}} end

    assert {:error, :provider_unavailable} =
             Gateway.chat_completion(
               config,
               %{
                 "model" => "openai/gpt-4.1-mini",
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               },
               adapter: adapter,
               fetch_credential: fetch_credential
             )
  end

  test "returns unknown route for missing prehen route", %{config: config} do
    assert {:error, :unknown_route} =
             Gateway.chat_completion(
               config,
               %{"model" => "prehen/missing", "messages" => []},
               adapter: fn _, _, _, _ -> raise "should not run" end,
               fetch_credential: fn _ -> raise "should not run" end
             )
  end

  test "returns invalid_model_ref for malformed model strings", %{config: config} do
    assert {:error, :invalid_model_ref} =
             Gateway.chat_completion(
               config,
               %{"model" => "gpt-4.1-mini", "messages" => []},
               adapter: fn _, _, _, _ -> raise "should not run" end,
               fetch_credential: fn _ -> raise "should not run" end
             )

    assert {:error, :invalid_model_ref} =
             Gateway.chat_completion(
               config,
               %{"model" => "prehen/coder/default", "messages" => []},
               adapter: fn _, _, _, _ -> raise "should not run" end,
               fetch_credential: fn _ -> raise "should not run" end
             )
  end
end
