defmodule Prehen.Integration.MCPFSTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias Prehen.Trace
  alias Prehen.MCP.SessionAuth
  alias Prehen.Tools.Names
  alias Prehen.VFS.Mount
  alias Prehen.VFS.MountTable

  @endpoint PrehenWeb.Endpoint

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_mcp_fs_http_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join([root, "lib"]))
    File.write!(Path.join([root, "README.md"]), "# Hello from MCP\n")
    File.write!(Path.join([root, "lib", "app.ex"]), "defmodule App do\nend\n")
    File.mkdir_p!(Path.join([root, "docs"]))

    on_exit(fn -> File.rm_rf(root) end)

    table = %MountTable{
      cwd: "/workspace",
      mounts: %{
        "/workspace" => %Mount{
          id: "workspace",
          type: :local,
          target: "/workspace",
          source: root,
          access: :read_write
        },
        "/mounts/docs" => %Mount{
          id: "docs",
          type: :local,
          target: "/mounts/docs",
          source: Path.join(root, "docs"),
          access: :read_only
        }
      }
    }

    {:ok, table: table}
  end

  test "POST /mcp/v1 lists and calls filesystem tools for an authorized session", %{table: table} do
    assert {:ok, token} = SessionAuth.issue("gw_fs", "coder", mount_table: table)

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

    assert Enum.any?(tools, &(&1["name"] == Names.fs_ls()))
    assert Enum.any?(tools, &(&1["name"] == Names.fs_read()))
    assert Enum.any?(tools, &(&1["name"] == Names.fs_find()))
    assert Enum.any?(tools, &(&1["name"] == Names.fs_grep()))

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "ls-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_ls(),
          "arguments" => %{"path" => "/workspace"}
        }
      })

    assert %{"jsonrpc" => "2.0", "id" => "ls-1", "result" => %{"entries" => entries}} =
             json_response(conn, 200)

    assert Enum.any?(entries, &(&1["name"] == "README.md" and &1["kind"] == "file"))
    assert Enum.any?(entries, &(&1["name"] == "lib" and &1["kind"] == "dir"))

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "read-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_read(),
          "arguments" => %{"path" => "/workspace/README.md"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "read-1",
             "result" => %{"path" => "/workspace/README.md", "content" => content}
           } = json_response(conn, 200)

    assert content =~ "Hello from MCP"

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "find-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_find(),
          "arguments" => %{"path" => "/workspace", "pattern" => "**/*.ex"}
        }
      })

    assert %{"jsonrpc" => "2.0", "id" => "find-1", "result" => %{"paths" => paths}} =
             json_response(conn, 200)

    assert paths == ["/workspace/lib/app.ex"]

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "grep-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_grep(),
          "arguments" => %{"path" => "/workspace", "pattern" => "defmodule"}
        }
      })

    assert %{"jsonrpc" => "2.0", "id" => "grep-1", "result" => %{"matches" => matches}} =
             json_response(conn, 200)

    assert matches == [%{"path" => "/workspace/lib/app.ex", "line" => 1}]
  end

  test "POST /mcp/v1 writes and edits files through the VFS", %{table: table} do
    assert {:ok, token} = SessionAuth.issue("gw_fs_write", "coder", mount_table: table)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "write-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_write(),
          "arguments" => %{"path" => "/workspace/tmp/out.txt", "content" => "hello world"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "write-1",
             "result" => %{"path" => "/workspace/tmp/out.txt", "bytes_written" => 11}
           } =
             json_response(conn, 200)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "edit-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_edit(),
          "arguments" => %{
            "path" => "/workspace/README.md",
            "oldText" => "# Hello from MCP",
            "newText" => "# Updated from MCP"
          }
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "edit-1",
             "result" => %{
               "path" => "/workspace/README.md",
               "bytes_written" => 19,
               "replaced" => true
             }
           } = json_response(conn, 200)

    assert File.read!(Path.join(table.mounts["/workspace"].source, "README.md")) ==
             "# Updated from MCP\n"

    assert File.read!(Path.join(table.mounts["/workspace"].source, "tmp/out.txt")) ==
             "hello world"
  end

  test "POST /mcp/v1 rejects writes to a read-only mount", %{table: table} do
    session_id = "gw_fs_write_ro"
    assert {:ok, token} = SessionAuth.issue(session_id, "coder", mount_table: table)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "write-ro-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_write(),
          "arguments" => %{"path" => "/mounts/docs/out.txt", "content" => "nope"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "write-ro-1",
             "error" => %{"code" => -32004, "message" => "read_only_mount"}
           } =
             json_response(conn, 200)

    assert {:ok, events} = Trace.for_session(session_id)

    assert Enum.any?(events, fn event ->
             event.type == "mcp.fs.tool" and
               event.tool_name == Names.fs_write() and
               event.virtual_path == "/mounts/docs/out.txt" and
               event.mount_id == "docs" and
               event.access_mode == "read_only" and
               event.result == "error" and
               event.error == "read_only_mount"
           end)
  end

  test "POST /mcp/v1 keeps mounts isolated per session" do
    root_a = Path.join(System.tmp_dir!(), "prehen_fs_iso_a_#{System.unique_integer([:positive])}")
    root_b = Path.join(System.tmp_dir!(), "prehen_fs_iso_b_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root_a)
    File.mkdir_p!(root_b)
    File.write!(Path.join(root_a, "profile.txt"), "alpha\n")
    File.write!(Path.join(root_b, "profile.txt"), "beta\n")

    on_exit(fn ->
      File.rm_rf(root_a)
      File.rm_rf(root_b)
    end)

    assert {:ok, token_a} =
             SessionAuth.issue("gw_fs_iso_a", "coder",
               capabilities: [Names.fs_read()],
               mount_table: %MountTable{
                 cwd: "/workspace",
                 mounts: %{
                   "/workspace" => %Mount{
                     id: "workspace:a",
                     type: :local,
                     target: "/workspace",
                     source: root_a,
                     access: :read_write
                   }
                 }
               }
             )

    assert {:ok, token_b} =
             SessionAuth.issue("gw_fs_iso_b", "coder",
               capabilities: [Names.fs_read()],
               mount_table: %MountTable{
                 cwd: "/workspace",
                 mounts: %{
                   "/workspace" => %Mount{
                     id: "workspace:b",
                     type: :local,
                     target: "/workspace",
                     source: root_b,
                     access: :read_write
                   }
                 }
               }
             )

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token_a)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "fs-read-iso-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_read(),
          "arguments" => %{"path" => "/workspace/profile.txt"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "fs-read-iso-1",
             "result" => %{"content" => "alpha\n"}
           } = json_response(conn, 200)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token_b)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "fs-read-iso-2",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_read(),
          "arguments" => %{"path" => "/workspace/profile.txt"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "fs-read-iso-2",
             "result" => %{"content" => "beta\n"}
           } = json_response(conn, 200)
  end

  test "POST /mcp/v1 records fs tool audit events", %{table: table} do
    session_id = "gw_fs_audit"
    assert {:ok, token} = SessionAuth.issue(session_id, "coder", mount_table: table)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "read-audit-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_read(),
          "arguments" => %{"path" => "README.md"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "read-audit-1",
             "result" => %{"content" => _content}
           } = json_response(conn, 200)

    assert {:ok, events} = Trace.for_session(session_id)

    assert Enum.any?(events, fn event ->
             event.type == "mcp.fs.tool" and
               event.tool_name == Names.fs_read() and
               event.virtual_path == "/workspace/README.md" and
               event.mount_id == "workspace" and
               event.access_mode == "read_write" and
               event.result == "ok"
           end)
  end

  test "POST /mcp/v1 returns permission_denied for unreadable files", %{table: table} do
    session_id = "gw_fs_permission_denied"
    path = Path.join(table.mounts["/workspace"].source, "secret.txt")

    File.write!(path, "secret\n")
    File.chmod!(path, 0o000)

    on_exit(fn ->
      File.chmod(path, 0o600)
    end)

    assert {:ok, token} = SessionAuth.issue(session_id, "coder", mount_table: table)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp/v1", %{
        "jsonrpc" => "2.0",
        "id" => "read-denied-1",
        "method" => "tools/call",
        "params" => %{
          "name" => Names.fs_read(),
          "arguments" => %{"path" => "/workspace/secret.txt"}
        }
      })

    assert %{
             "jsonrpc" => "2.0",
             "id" => "read-denied-1",
             "error" => %{"code" => -32004, "message" => "permission_denied"}
           } = json_response(conn, 200)
  end

  test "POST /mcp is no longer routed", %{table: table} do
    assert {:ok, token} = SessionAuth.issue("gw_fs_legacy_route", "coder", mount_table: table)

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
end
