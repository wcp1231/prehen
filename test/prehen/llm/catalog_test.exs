defmodule Prehen.LLMCatalogTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.Catalog

  test "builds providers and routes from normalized user config" do
    config = %{
      providers: %{
        "openai" => %{
          "adapter" => "openai_compatible",
          "base_url" => "https://api.openai.com/v1",
          "auth_ref" => "openai"
        }
      },
      llm_routes: %{
        "coder_default" => %{
          "primary" => %{"provider" => "openai", "model" => "gpt-4.1-mini"},
          "fallbacks" => [
            %{"provider" => "openai", "model" => "gpt-4.1-nano"}
          ]
        }
      }
    }

    assert {:ok, catalog} = Catalog.build(config)
    assert {:ok, provider} = Catalog.fetch_provider(catalog, "openai")
    assert provider.adapter == :openai_compatible
    assert provider.base_url == "https://api.openai.com/v1"
    assert provider.auth_ref == "openai"

    assert {:ok, route} = Catalog.fetch_route(catalog, "coder_default")
    assert route.primary.provider == "openai"
    assert route.primary.model == "gpt-4.1-mini"
    assert Enum.map(route.fallbacks, & &1.model) == ["gpt-4.1-nano"]
  end
end
