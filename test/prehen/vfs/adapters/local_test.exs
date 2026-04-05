defmodule Prehen.VFS.Adapters.LocalTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS
  alias Prehen.VFS.Mount
  alias Prehen.VFS.MountTable

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_vfs_local_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "README.md"), "# Hello\n")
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
          access: :read_only
        }
      }
    }

    {:ok, root: root, table: table}
  end

  test "list returns directory entries", %{table: table} do
    assert {:ok, %{entries: entries}} = VFS.list(table, %{"path" => "/workspace"})
    assert Enum.any?(entries, &(&1["name"] == "README.md" and &1["kind"] == "file"))
    assert Enum.any?(entries, &(&1["name"] == "lib" and &1["kind"] == "dir"))
  end

  test "read returns file content and virtual path", %{table: table} do
    assert {:ok, %{path: path, content: content}} =
             VFS.read_text(table, %{"path" => "/workspace/README.md"})

    assert path == "/workspace/README.md"
    assert content =~ "# Hello"
  end

  test "grep returns matching lines with virtual paths", %{table: table} do
    assert {:ok, %{matches: matches}} =
             VFS.grep(table, %{"path" => "/workspace", "pattern" => "defmodule"})

    assert [%{"path" => "/workspace/lib/app.ex", "line" => 1}] = matches
  end

  test "write creates parent directories under a writable mount", %{root: root} do
    table = writable_table(root)

    assert {:ok, %{path: "/workspace/tmp/out.txt", bytes_written: 11}} =
             VFS.write_text(table, %{
               "path" => "/workspace/tmp/out.txt",
               "content" => "hello world"
             })

    assert File.read!(Path.join(root, "tmp/out.txt")) == "hello world"
  end

  test "edit replaces matching text in a writable file", %{root: root} do
    table = writable_table(root)

    assert {:ok, %{path: "/workspace/README.md", bytes_written: 10, replaced: true}} =
             VFS.edit_text(table, %{
               "path" => "/workspace/README.md",
               "oldText" => "# Hello",
               "newText" => "# Updated"
             })

    assert File.read!(Path.join(root, "README.md")) == "# Updated\n"
  end

  test "edit replaces the whole file when oldText is absent", %{root: root} do
    table = writable_table(root)

    assert {:ok, %{path: "/workspace/README.md", bytes_written: 10, replaced: false}} =
             VFS.edit_text(table, %{
               "path" => "/workspace/README.md",
               "newText" => "fresh text"
             })

    assert File.read!(Path.join(root, "README.md")) == "fresh text"
  end

  test "edit can replace the whole file without read permission when oldText is absent", %{
    root: root
  } do
    table = writable_table(root)
    path = Path.join(root, "README.md")

    File.chmod!(path, 0o200)

    on_exit(fn ->
      File.chmod(path, 0o600)
    end)

    assert {:ok, %{path: "/workspace/README.md", bytes_written: 10, replaced: false}} =
             VFS.edit_text(table, %{
               "path" => "/workspace/README.md",
               "newText" => "fresh text"
             })

    File.chmod!(path, 0o600)
    assert File.read!(path) == "fresh text"
  end

  test "edit rejects non-binary oldText values", %{root: root} do
    table = writable_table(root)

    assert {:error, :invalid_args} =
             VFS.edit_text(table, %{
               "path" => "/workspace/README.md",
               "oldText" => nil,
               "newText" => "fresh text"
             })
  end

  test "write rejects read-only mounts", %{table: table} do
    assert {:error, :read_only_mount} =
             VFS.write_text(table, %{"path" => "/workspace/tmp/out.txt", "content" => "hello"})
  end

  test "find returns virtual paths for matching files", %{table: table} do
    assert {:ok, %{paths: paths}} =
             VFS.find(table, %{"path" => "/workspace", "pattern" => "**/*.ex"})

    assert paths == ["/workspace/lib/app.ex"]
  end

  test "read_text rejects symlinks that escape the mounted root", %{root: root, table: table} do
    escaped_path =
      Path.join(
        Path.dirname(root),
        "prehen_vfs_local_escape_#{System.unique_integer([:positive])}.txt"
      )

    File.write!(escaped_path, "escaped\n")
    on_exit(fn -> File.rm(escaped_path) end)

    link_path = Path.join(root, "escaped.txt")
    File.ln_s!(escaped_path, link_path)

    assert {:error, :invalid_path} = VFS.read_text(table, %{"path" => "/workspace/escaped.txt"})
  end

  test "find rejects traversal-capable glob patterns", %{root: root, table: table} do
    escaped_path =
      Path.join(
        Path.dirname(root),
        "prehen_vfs_local_find_escape_#{System.unique_integer([:positive])}.txt"
      )

    File.write!(escaped_path, "escaped\n")
    on_exit(fn -> File.rm(escaped_path) end)

    assert {:error, :invalid_path} =
             VFS.find(table, %{
               "path" => "/workspace",
               "pattern" => "../#{Path.basename(escaped_path)}"
             })
  end

  test "grep skips unreadable files instead of crashing", %{root: root, table: table} do
    readable_path = Path.join(root, "lib/readable.ex")
    unreadable_path = Path.join(root, "lib/unreadable.ex")

    File.write!(readable_path, "defmodule Readable do\nend\n")
    File.write!(unreadable_path, "defmodule Unreadable do\nend\n")
    File.chmod!(unreadable_path, 0o000)
    on_exit(fn -> File.chmod(unreadable_path, 0o644) end)

    assert {:ok, %{matches: matches}} =
             safely(fn ->
               VFS.grep(table, %{"path" => "/workspace", "pattern" => "defmodule"})
             end)

    assert Enum.sort(matches) == [
             %{"path" => "/workspace/lib/app.ex", "line" => 1},
             %{"path" => "/workspace/lib/readable.ex", "line" => 1}
           ]
  end

  defp safely(fun) do
    fun.()
  rescue
    exception -> {:raised, exception}
  end

  defp writable_table(root) do
    %MountTable{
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
  end
end
