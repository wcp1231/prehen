defmodule PrehenWeb.FrontendAssetsTest do
  use ExUnit.Case, async: true

  alias PrehenWeb.FrontendAssets

  test "renders stylesheet and module script tags from the manifest" do
    manifest = %{
      "index.html" => %{
        "file" => "assets/index-abc123.js",
        "css" => ["assets/index-abc123.css"]
      }
    }

    assert {:ok, html} = FrontendAssets.render_tags(manifest)

    assert html =~ ~s(href="/frontend/assets/index-abc123.css")
    assert html =~ ~s(src="/frontend/assets/index-abc123.js")
  end

  test "returns an error when the manifest entry is malformed" do
    manifest = %{
      "index.html" => %{
        "css" => ["assets/index-abc123.css"]
      }
    }

    assert {:error, :invalid_manifest} = FrontendAssets.render_tags(manifest)
  end
end
