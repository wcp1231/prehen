defmodule Prehen.VFS.MountTableTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS.MountTable

  test "build injects workspace, tmp, and resolves referenced mounts" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{ref: "repo_main", target: "/mounts/repo_main"},
        %{
          id: "notes",
          type: "local",
          source: "/tmp/notes",
          target: "/mounts/notes",
          access: "read_write"
        }
      ]
    }

    global_mounts = %{
      "repo_main" => %{type: "local", source: "/tmp/repo", access: "read_write"}
    }

    assert {:ok, table} = MountTable.build(profile, global_mounts)
    assert table.cwd == "/workspace"
    assert Map.has_key?(table.mounts, "/workspace")
    assert Map.has_key?(table.mounts, "/tmp")
    assert Map.has_key?(table.mounts, "/mounts/repo_main")
    assert Map.has_key?(table.mounts, "/mounts/notes")
    assert table.home == "/home/user"
  end
end
