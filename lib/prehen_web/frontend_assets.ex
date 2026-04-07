defmodule PrehenWeb.FrontendAssets do
  @moduledoc false

  alias Prehen.Build.Artifacts

  @entrypoint "index.html"
  @asset_prefix "/frontend"

  def load_manifest do
    with {:ok, body} <- File.read(manifest_path()),
         {:ok, manifest} <- Jason.decode(body) do
      {:ok, manifest}
    end
  end

  def render_tags(manifest) do
    with {:ok, entry} <- fetch_entry(manifest),
         {:ok, script_path} <- fetch_script_path(entry),
         {:ok, css_paths} <- fetch_css_paths(entry) do
      css_tags =
        Enum.map_join(css_paths, "\n", fn path ->
          ~s(<link rel="stylesheet" href="#{@asset_prefix}/#{path}" />)
        end)

      script_tag = ~s(<script type="module" src="#{@asset_prefix}/#{script_path}"></script>)

      {:ok, [css_tags, script_tag] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")}
    end
  end

  defp manifest_path do
    Application.get_env(:prehen, :frontend_manifest_path, Artifacts.frontend_manifest_path())
  end

  defp fetch_entry(%{} = manifest) do
    case Map.fetch(manifest, @entrypoint) do
      {:ok, %{} = entry} -> {:ok, entry}
      _ -> {:error, :invalid_manifest}
    end
  end

  defp fetch_entry(_), do: {:error, :invalid_manifest}

  defp fetch_script_path(%{"file" => path}) when is_binary(path) and path != "", do: {:ok, path}
  defp fetch_script_path(_), do: {:error, :invalid_manifest}

  defp fetch_css_paths(%{"css" => paths}) when is_list(paths) do
    if Enum.all?(paths, &(is_binary(&1) and &1 != "")) do
      {:ok, paths}
    else
      {:error, :invalid_manifest}
    end
  end

  defp fetch_css_paths(%{}), do: {:ok, []}
end
