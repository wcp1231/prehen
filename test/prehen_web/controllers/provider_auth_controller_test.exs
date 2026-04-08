defmodule PrehenWeb.ProviderAuthControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  test "auth placeholder endpoints return not implemented" do
    start_conn = get(build_conn(), "/auth/providers/github-copilot/start")
    callback_conn = get(build_conn(), "/auth/providers/github-copilot/callback")
    status_conn = get(build_conn(), "/auth/providers/github-copilot/status")
    disconnect_conn = post(build_conn(), "/auth/providers/github-copilot/disconnect")

    for conn <- [start_conn, callback_conn, status_conn, disconnect_conn] do
      assert %{
               "error" => %{
                 "type" => "not_implemented",
                 "provider" => "github-copilot"
               }
             } = json_response(conn, 501)
    end
  end
end
