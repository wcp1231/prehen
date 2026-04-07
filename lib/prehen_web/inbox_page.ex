defmodule PrehenWeb.InboxPage do
  @moduledoc false

  alias PrehenWeb.FrontendAssets

  def render do
    asset_tags =
      case frontend_asset_tags() do
        {:ok, tags} -> tags
        _ -> fallback_script()
      end

    """
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Prehen Inbox</title>
        #{asset_tags}
      </head>
      <body>
        <div id="root"></div>
      </body>
    </html>
    """
  end

  defp fallback_script do
    ~S|<script>window.addEventListener("DOMContentLoaded", function () { var root = document.getElementById("root"); if (root) { root.textContent = "Frontend assets missing. Run mix prehen.build_frontend."; } });</script>|
  end

  defp frontend_asset_tags do
    with {:ok, manifest} <- FrontendAssets.load_manifest(),
         {:ok, tags} <- FrontendAssets.render_tags(manifest) do
      {:ok, tags}
    end
  end
end
