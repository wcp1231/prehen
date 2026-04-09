defmodule Prehen.Integration.MCPSkillsTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias Prehen.MCP.SessionAuth
  alias Prehen.Tools.Names

  @endpoint PrehenWeb.Endpoint

  setup do
    prehen_home = tmp_prehen_home("mcp_skills")
    previous_prehen_home = System.get_env("PREHEN_HOME")

    File.mkdir_p!(Path.join([prehen_home, "skills"]))
    File.mkdir_p!(Path.join([prehen_home, "profiles", "coder", "skills"]))
    File.mkdir_p!(Path.join([prehen_home, "profiles", "reviewer", "skills"]))

    File.write!(
      Path.join([prehen_home, "skills", "global.md"]),
      "# Global\nsummary: global skill\nAlways check the global rule.\n"
    )

    File.write!(
      Path.join([prehen_home, "profiles", "coder", "skills", "coder.md"]),
      "# Coder\nsummary: coder skill\nCoder body.\n"
    )

    File.write!(
      Path.join([prehen_home, "profiles", "reviewer", "skills", "reviewer.md"]),
      "# Reviewer\nsummary: reviewer skill\nReviewer body.\n"
    )

    System.put_env("PREHEN_HOME", prehen_home)

    on_exit(fn ->
      restore_prehen_home(previous_prehen_home)
      File.rm_rf(prehen_home)
    end)

    {:ok, prehen_home: prehen_home}
  end

  test "POST /mcp/v1 lists and calls skill tools for an authorized session" do
    assert {:ok, token} = SessionAuth.issue("gw_1", "coder")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "list-1",
        "method" => "tools/list",
        "params" => %{}
      })

    assert %{"jsonrpc" => "2.0", "id" => "list-1", "result" => %{"tools" => tools}} =
             json_response(conn, 200)

    assert Enum.any?(tools, &(&1["name"] == Names.skills_search()))
    assert Enum.any?(tools, &(&1["name"] == Names.skills_load()))

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "search-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.skills_search(),
          "arguments" => %{"query" => "skill"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "search-1",
             "result" => %{"skills" => skills}
           } = json_response(conn, 200)

    ids = Enum.map(skills, & &1["id"])
    assert "global:global" in ids
    assert "profile:coder:coder" in ids
    refute "profile:reviewer:reviewer" in ids

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "load-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.skills_load(),
          "arguments" => %{"id" => "profile:coder:coder"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "load-1",
             "result" => %{"id" => "profile:coder:coder", "body" => body}
           } = json_response(conn, 200)

    assert body =~ "Coder body."
  end

  test "POST /mcp/v1 supports MCP initialize and initialized notification" do
    assert {:ok, token} = SessionAuth.issue("gw_init", "coder")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "init-1",
        "method" => "initialize",
        "params" => %{}
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "init-1",
             "result" => %{
               "protocolVersion" => "2025-03-26",
               "capabilities" => %{"tools" => %{}},
               "serverInfo" => %{"name" => "prehen", "version" => "dev"}
             }
           } = json_response(conn, 200)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "method" => "notifications/initialized",
        "params" => %{}
      })

    assert %{"jsonrpc" => "2.0", "id" => nil, "result" => %{}} = json_response(conn, 200)
  end

  test "POST /mcp/v1 returns non-empty text content when skills_search finds nothing" do
    assert {:ok, token} = SessionAuth.issue("gw_empty", "coder")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "search-empty-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.skills_search(),
          "arguments" => %{"query" => "definitely-no-match"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "search-empty-1",
             "result" => %{
               "skills" => [],
               "content" => [%{"type" => "text", "text" => "No skills found."}]
             }
           } = json_response(conn, 200)
  end

  test "POST /mcp/v1 returns a JSON-RPC unauthorized error without a valid bearer token" do
    conn =
      post(build_conn(), "/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "unauthorized-1",
        "method" => "tools/list",
        "params" => %{}
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "unauthorized-1",
             "error" => %{"code" => -32001, "message" => "unauthorized"}
           } = json_response(conn, 401)
  end

  test "POST /mcp/v1 keeps tools scoped to the session capability set" do
    assert {:ok, token} =
             SessionAuth.issue("gw_2", "coder", capabilities: [Names.skills_search()])

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "restricted-list-1",
        "method" => "tools/list",
        "params" => %{}
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "restricted-list-1",
             "result" => %{"tools" => [%{"name" => name}]}
           } = json_response(conn, 200)

    assert name == Names.skills_search()

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "restricted-load-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.skills_load(),
          "arguments" => %{"id" => "profile:coder:coder"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "restricted-load-1",
             "error" => %{"code" => -32601, "message" => "method_not_found"}
           } = json_response(conn, 200)
  end

  test "POST /mcp/v1 rejects non-local requests even with a valid bearer token" do
    assert {:ok, token} = SessionAuth.issue("gw_3", "coder")

    conn =
      build_conn()
      |> Map.put(:remote_ip, {203, 0, 113, 10})
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "remote-1",
        "method" => "tools/list",
        "params" => %{}
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "remote-1",
             "error" => %{"code" => -32003, "message" => "local_only"}
           } = json_response(conn, 403)
  end

  test "POST /mcp/v1 returns method_not_found for an unknown JSON-RPC method" do
    assert {:ok, token} = SessionAuth.issue("gw_1", "coder")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "unknown-1",
        "method" => "unknown/method",
        "params" => %{}
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "unknown-1",
             "error" => %{"code" => -32601, "message" => "method_not_found"}
           } = json_response(conn, 200)
  end

  test "POST /mcp is no longer routed" do
    assert {:ok, token} = SessionAuth.issue("gw_legacy_route", "coder")

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp", %{
        "jsonrpc" => "2.0",
        "id" => "legacy-1",
        "method" => "tools/list",
        "params" => %{}
      })

    assert response(conn, 404)
  end

  test "GET /mcp/v1 returns method_not_allowed so clients can skip SSE" do
    assert response(get(build_conn(), "/mcp/v1"), 405) == ""
  end

  defp tmp_prehen_home(label) do
    Path.join(
      System.tmp_dir!(),
      "prehen_#{label}_#{System.unique_integer([:positive])}"
    )
  end

  defp restore_prehen_home(nil), do: System.delete_env("PREHEN_HOME")
  defp restore_prehen_home(value), do: System.put_env("PREHEN_HOME", value)
end
