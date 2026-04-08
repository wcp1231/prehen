defmodule PrehenWeb.InboxPageControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias Prehen.Build.Artifacts
  alias PrehenWeb.FrontendAssets

  @endpoint PrehenWeb.Endpoint

  setup do
    previous_manifest_path = Application.get_env(:prehen, :frontend_manifest_path)

    on_exit(fn ->
      if previous_manifest_path do
        Application.put_env(:prehen, :frontend_manifest_path, previous_manifest_path)
      else
        Application.delete_env(:prehen, :frontend_manifest_path)
      end
    end)

    :ok
  end

  test "serves the packaged app HTML shell" do
    suffix = System.unique_integer([:positive])

    manifest = %{
      "index.html" => %{
        "file" => "assets/test-#{suffix}.js",
        "css" => ["assets/test-#{suffix}.css"]
      }
    }

    manifest_path = write_manifest_fixture!(manifest)
    Application.put_env(:prehen, :frontend_manifest_path, manifest_path)

    conn = get(build_conn(), "/app")
    body = html_response(conn, 200)

    {:ok, loaded_manifest} = FrontendAssets.load_manifest()
    assert {:ok, asset_tags} = FrontendAssets.render_tags(loaded_manifest)
    entry = Map.fetch!(manifest, "index.html")

    assert body =~ "Prehen Inbox"
    assert body =~ ~s(<div id="root"></div>)
    assert body =~ asset_tags
    assert body =~ ~s(src="/app/#{entry["file"]}")
  end

  test "serves the built frontend static assets" do
    suffix = System.unique_integer([:positive])
    js_path = "assets/test-#{suffix}.js"
    css_path = "assets/test-#{suffix}.css"

    manifest = %{
      "index.html" => %{
        "file" => js_path,
        "css" => [css_path]
      }
    }

    manifest_path = write_manifest_fixture!(manifest)
    Application.put_env(:prehen, :frontend_manifest_path, manifest_path)

    write_frontend_asset!(js_path, "console.log('createRoot test');")
    write_frontend_asset!(css_path, "#root { min-height: 100vh; }")

    {:ok, manifest} = FrontendAssets.load_manifest()
    entry = Map.fetch!(manifest, "index.html")
    [loaded_css_path | _] = Map.fetch!(entry, "css")

    js_conn = get(build_conn(), "/app/#{entry["file"]}")
    css_conn = get(build_conn(), "/app/#{loaded_css_path}")

    assert response(js_conn, 200) =~ "createRoot"
    assert response(css_conn, 200) =~ "#root"
  end

  test "legacy /inbox path is gone" do
    legacy_conn = get(build_conn(), "/inbox")

    assert response(legacy_conn, 404)
  end

  test "legacy /frontend static path is gone" do
    legacy_conn = get(build_conn(), "/frontend/assets/legacy.js")

    assert response(legacy_conn, 404)
  end

  test "renders a fallback message when the frontend manifest is missing" do
    Application.put_env(:prehen, :frontend_manifest_path, missing_manifest_path())

    conn = get(build_conn(), "/app")
    body = html_response(conn, 200)

    assert body =~ "mix prehen.build_frontend"
    assert body =~ "<script>"
  end

  test "renders a fallback message when the frontend manifest is malformed" do
    manifest_path = write_manifest_fixture!(%{"index.html" => %{}})
    Application.put_env(:prehen, :frontend_manifest_path, manifest_path)

    conn = get(build_conn(), "/app")
    body = html_response(conn, 200)

    assert body =~ "mix prehen.build_frontend"
    assert body =~ "<script>"
  end

  defp write_manifest_fixture!(manifest) do
    path = Path.join(tmp_dir!(), "manifest-#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(manifest))
    path
  end

  defp missing_manifest_path do
    Path.join(tmp_dir!(), "missing-#{System.unique_integer([:positive])}.json")
  end

  defp write_frontend_asset!(relative_path, contents) do
    path = Path.join(Artifacts.frontend_build_dir(), relative_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)

    on_exit(fn ->
      File.rm(path)
    end)
  end

  defp tmp_dir! do
    path = Path.join(System.tmp_dir!(), "prehen-inbox-page-controller-test")
    File.mkdir_p!(path)
    path
  end
end
