defmodule Prehen.LLM.RouteResolverTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.{Catalog, RouteResolver}

  setup do
    {:ok, catalog} =
      Catalog.build(%{
        providers: %{
          "openai" => %{
            "adapter" => "openai_compatible",
            "base_url" => "https://api.openai.com/v1",
            "auth_ref" => "openai"
          },
          "anthropic" => %{
            "adapter" => "anthropic_compatible",
            "base_url" => "https://example.invalid/anthropic",
            "auth_ref" => "anthropic"
          }
        },
        llm_routes: %{
          "coder_default" => %{
            "primary" => %{"provider" => "openai", "model" => "gpt-4.1-mini"},
            "fallbacks" => [%{"provider" => "anthropic", "model" => "claude-sonnet-4"}]
          }
        }
      })

    %{catalog: catalog}
  end

  test "resolves virtual model through llm_route", %{catalog: catalog} do
    assert {:ok, attempts} = RouteResolver.resolve(catalog, {:route, "coder_default"})

    assert Enum.map(attempts, &{&1.provider, &1.model}) == [
             {"openai", "gpt-4.1-mini"},
             {"anthropic", "claude-sonnet-4"}
           ]
  end

  test "returns unknown_route when the route is missing", %{catalog: catalog} do
    assert {:error, :unknown_route} = RouteResolver.resolve(catalog, {:route, "missing"})
  end
end
