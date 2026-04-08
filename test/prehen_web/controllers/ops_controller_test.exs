defmodule PrehenWeb.OpsControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  test "GET /healthz returns ok" do
    conn = get(build_conn(), "/healthz")

    assert %{"status" => "ok"} = json_response(conn, 200)
  end

  test "GET /version returns app version metadata" do
    conn = get(build_conn(), "/version")

    assert %{"app" => "prehen", "version" => version} = json_response(conn, 200)
    assert is_binary(version)
    assert version != ""
  end
end
