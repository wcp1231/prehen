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

    assert {:ok, _workspace_mount, ""} = MountTable.resolve_path(table, "/workspace")

    assert {:ok, workspace_mount, "lib/prehen.ex"} =
             MountTable.resolve_path(table, "/workspace/lib/prehen.ex")

    assert workspace_mount.target == "/workspace"

    assert {:ok, tmp_mount, "run.log"} = MountTable.resolve_path(table, "/tmp/run.log")
    assert tmp_mount.target == "/tmp"

    assert {:ok, notes_mount, ""} = MountTable.resolve_path(table, "/mounts/notes")
    assert notes_mount.target == "/mounts/notes"
  end

  test "build rejects missing or invalid workspace_dir" do
    profile = %{
      id: "coder",
      mounts: []
    }

    assert {:error, :invalid_workspace_dir} = MountTable.build(profile, %{})

    profile = %{
      id: "coder",
      workspace_dir: "   ",
      mounts: []
    }

    assert {:error, :invalid_workspace_dir} = MountTable.build(profile, %{})

    profile = %{
      id: "coder",
      workspace_dir: "tmp/prehen/profiles/coder",
      mounts: []
    }

    assert {:error, :invalid_workspace_dir} = MountTable.build(profile, %{})
  end

  test "resolve_path rejects invalid traversal" do
    profile = %{id: "coder", workspace_dir: "/tmp/prehen/profiles/coder", mounts: []}
    assert {:ok, table} = MountTable.build(profile, %{})

    assert {:error, :invalid_path} = MountTable.resolve_path(table, "../secret")
  end

  test "build rejects profile mounts that target reserved canonical roots" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "workspace_override",
          type: "local",
          source: "/tmp/workspace_override",
          target: "/workspace",
          access: "read_write"
        }
      ]
    }

    assert {:error, :invalid_mount_target} = MountTable.build(profile, %{})

    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "tmp_override",
          type: "local",
          source: "/tmp/tmp_override",
          target: "/tmp",
          access: "read_write"
        }
      ]
    }

    assert {:error, :invalid_mount_target} = MountTable.build(profile, %{})
  end

  test "build rejects profile mounts missing required fields" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{id: "missing_source", type: "local", target: "/mounts/repo", access: "read_write"}
      ]
    }

    assert {:error, :invalid_mount} = MountTable.build(profile, %{})

    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{id: "missing_access", type: "local", source: "/tmp/repo", target: "/mounts/repo"}
      ]
    }

    assert {:error, :invalid_mount} = MountTable.build(profile, %{})
  end

  test "build rejects malformed non-map mount entries" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [123]
    }

    assert {:error, :invalid_mount} = MountTable.build(profile, %{})
  end

  test "build rejects malformed mount field values without crashing" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: %{bad: 1},
          type: "local",
          source: "/tmp/repo",
          target: "/mounts/repo",
          access: "read_write"
        }
      ]
    }

    assert {:error, :invalid_mount} = MountTable.build(profile, %{})
  end

  test "build rejects inline mounts without an explicit id" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          type: "local",
          source: "/tmp/repo",
          target: "/mounts/repo",
          access: "read_write"
        }
      ]
    }

    assert {:error, :invalid_mount} = MountTable.build(profile, %{})
  end

  test "build rejects inline local mounts with relative source paths" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "repo",
          type: "local",
          source: "tmp/repo",
          target: "/mounts/repo",
          access: "read_write"
        }
      ]
    }

    assert {:error, :invalid_mount} = MountTable.build(profile, %{})
  end

  test "build rejects inline mounts with unsupported type or access values" do
    invalid_type_profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "repo",
          type: "bogus",
          source: "/tmp/repo",
          target: "/mounts/repo",
          access: "read_write"
        }
      ]
    }

    assert {:error, :invalid_mount} = MountTable.build(invalid_type_profile, %{})

    invalid_access_profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "repo",
          type: "local",
          source: "/tmp/repo",
          target: "/mounts/repo",
          access: "bogus"
        }
      ]
    }

    assert {:error, :invalid_mount} = MountTable.build(invalid_access_profile, %{})
  end

  test "build keeps referenced global mounts immutable except for target" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          ref: "repo_main",
          target: "/mounts/repo_main",
          source: "/tmp/override",
          type: "s3",
          access: "read_only"
        }
      ]
    }

    global_mounts = %{
      "repo_main" => %{type: "local", source: "/tmp/repo", access: "read_write"}
    }

    assert {:ok, table} = MountTable.build(profile, global_mounts)
    mount = table.mounts["/mounts/repo_main"]

    assert mount.target == "/mounts/repo_main"
    assert mount.source == "/tmp/repo"
    assert mount.type == :local
    assert mount.access == :read_write
  end

  test "build rejects overlapping configured mounts" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "repo",
          type: "local",
          source: "/tmp/repo",
          target: "/mounts/repo",
          access: "read_write"
        },
        %{
          id: "repo_copy",
          type: "local",
          source: "/tmp/repo-copy",
          target: "/mounts/repo",
          access: "read_only"
        }
      ]
    }

    assert {:error, :overlapping_mount_targets} = MountTable.build(profile, %{})
  end

  test "build rejects configured mount targets deeper than /mounts/<id>" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "repo_docs",
          type: "local",
          source: "/tmp/repo/docs",
          target: "/mounts/repo/docs",
          access: "read_only"
        }
      ]
    }

    assert {:error, :invalid_mount_target} = MountTable.build(profile, %{})
  end

  test "build canonicalizes non-canonical mount targets for storage and resolution" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "repo",
          type: "local",
          source: "/tmp/repo",
          target: "/mounts//repo/",
          access: "read_write"
        }
      ]
    }

    assert {:ok, table} = MountTable.build(profile, %{})
    assert Map.has_key?(table.mounts, "/mounts/repo")
    refute Map.has_key?(table.mounts, "/mounts//repo/")

    mount = table.mounts["/mounts/repo"]
    assert mount.target == "/mounts/repo"

    assert {:ok, ^mount, "README.md"} = MountTable.resolve_path(table, "/mounts/repo/README.md")
  end

  test "build assigns referenced mounts a stable id from the ref when the global attrs omit one" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{ref: "repo_main", target: "/mounts/repo_main"}
      ]
    }

    global_mounts = %{
      "repo_main" => %{type: "local", source: "/tmp/repo", access: "read_write"}
    }

    assert {:ok, table} = MountTable.build(profile, global_mounts)
    assert table.mounts["/mounts/repo_main"].id == "repo_main"
  end

  test "build rejects overlapping configured mounts after canonicalizing targets" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{
          id: "repo",
          type: "local",
          source: "/tmp/repo",
          target: "/mounts/repo/",
          access: "read_write"
        },
        %{
          id: "repo_copy",
          type: "local",
          source: "/tmp/repo-copy",
          target: "/mounts//repo",
          access: "read_only"
        }
      ]
    }

    assert {:error, :overlapping_mount_targets} = MountTable.build(profile, %{})
  end

  test "build resolves mounts from mixed-shape metadata" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      metadata: %{
        "mounts" => [
          %{
            id: "repo",
            type: "local",
            source: "/tmp/repo",
            target: "/mounts/repo",
            access: "read_write"
          }
        ]
      }
    }

    assert {:ok, table} = MountTable.build(profile, %{})
    assert Map.has_key?(table.mounts, "/mounts/repo")
  end
end
