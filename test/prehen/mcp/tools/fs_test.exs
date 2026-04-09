defmodule Prehen.MCP.Tools.FSTest do
  use ExUnit.Case, async: true

  alias Prehen.MCP.ToolDispatch
  alias Prehen.Tools.Names
  alias Prehen.VFS.Mount
  alias Prehen.VFS.MountTable

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_mcp_fs_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join([root, "lib"]))
    File.write!(Path.join([root, "README.md"]), "# Hello\n")
    File.write!(Path.join([root, "lib", "app.ex"]), "defmodule App do\nend\n")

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
        }
      }
    }

    {:ok, table: table}
  end

  test "dispatches read-only fs tools through ToolDispatch", %{table: table} do
    context = %{
      mount_table: table,
      capabilities: [Names.fs_ls(), Names.fs_read(), Names.fs_find(), Names.fs_grep()]
    }

    assert {:ok, %{"tools" => tools}} = ToolDispatch.call(context, %{"method" => "tools/list"})
    assert Enum.any?(tools, &(&1["name"] == Names.fs_ls()))
    assert Enum.any?(tools, &(&1["name"] == Names.fs_read()))
    assert Enum.any?(tools, &(&1["name"] == Names.fs_find()))
    assert Enum.any?(tools, &(&1["name"] == Names.fs_grep()))

    assert {:ok, %{"entries" => entries}} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_ls(),
                 "arguments" => %{"path" => "/workspace"}
               }
             })

    assert Enum.any?(entries, &(&1["name"] == "README.md" and &1["kind"] == "file"))
    assert Enum.any?(entries, &(&1["name"] == "lib" and &1["kind"] == "dir"))

    assert {:ok,
            %{
              "content" => [%{"type" => "text", "text" => content}],
              "structuredContent" => %{
                "path" => "/workspace/README.md",
                "content" => raw_content
              }
            }} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_read(),
                 "arguments" => %{"path" => "/workspace/README.md"}
               }
             })

    assert content =~ "# Hello"
    assert raw_content == content

    assert {:ok, %{"paths" => paths}} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_find(),
                 "arguments" => %{"path" => "/workspace", "pattern" => "**/*.ex"}
               }
             })

    assert paths == ["/workspace/lib/app.ex"]

    assert {:ok, %{"matches" => matches}} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_grep(),
                 "arguments" => %{"path" => "/workspace", "pattern" => "defmodule"}
               }
             })

    assert matches == [%{"path" => "/workspace/lib/app.ex", "line" => 1}]
  end

  test "tools/call normalizes nil arguments to an empty object", %{table: table} do
    context = %{mount_table: table, capabilities: [Names.fs_ls()]}

    assert {:ok, %{"entries" => entries}} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_ls(),
                 "arguments" => nil
               }
             })

    assert Enum.any?(entries, &(&1["name"] == "README.md"))
  end

  test "fs write and edit calls reach the vfs layer", %{table: table} do
    context = %{mount_table: table, capabilities: [Names.fs_write(), Names.fs_edit()]}

    assert {:ok, %{"path" => "/workspace/out.txt", "bytes_written" => 11}} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_write(),
                 "arguments" => %{"path" => "/workspace/out.txt", "content" => "hello world"}
               }
             })

    assert {:ok, %{"path" => "/workspace/README.md", "bytes_written" => 10, "replaced" => true}} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_edit(),
                 "arguments" => %{
                   "path" => "/workspace/README.md",
                   "oldText" => "# Hello",
                   "newText" => "# Updated"
                 }
               }
             })
  end

  test "fs write and edit calls shape vfs errors safely", %{table: table} do
    context = %{mount_table: table, capabilities: [Names.fs_write(), Names.fs_edit()]}

    read_only_table = %{
      table
      | mounts:
          Map.put(table.mounts, "/mounts/docs", %{
            table.mounts["/workspace"]
            | target: "/mounts/docs",
              access: :read_only
          })
    }

    context = %{context | mount_table: read_only_table}

    assert {:error, :read_only_mount} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_write(),
                 "arguments" => %{"path" => "/mounts/docs/out.txt", "content" => "nope"}
               }
             })

    assert {:error, :read_only_mount} =
             ToolDispatch.call(context, %{
               "method" => "tools/call",
               "params" => %{
                 "name" => Names.fs_edit(),
                 "arguments" => %{
                   "path" => "/mounts/docs/out.txt",
                   "newText" => "nope"
                 }
               }
             })
  end
end
