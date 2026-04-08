defmodule PrehenWeb.RootControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  test "GET / redirects to /app" do
    conn = get(build_conn(), "/")

    assert redirected_to(conn, 302) == "/app"
  end
end
