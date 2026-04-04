defmodule Prehen.VFS.PathTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS.Path

  test "resolves relative paths against virtual cwd" do
    assert {:ok, "/workspace/lib/prehen.ex"} = Path.resolve("lib/prehen.ex", "/workspace")
  end

  test "keeps valid virtual absolute paths" do
    assert {:ok, "/mounts/repo/README.md"} = Path.resolve("/mounts/repo/README.md", "/workspace")
  end

  test "keeps tmp paths inside the canonical layout" do
    assert {:ok, "/tmp/run.log"} = Path.resolve("/tmp/run.log", "/workspace")
  end

  test "rejects path escape" do
    assert {:error, :invalid_path} = Path.resolve("../secret", "/workspace")
  end

  test "rejects paths outside the canonical virtual roots" do
    assert {:error, :invalid_path} = Path.resolve("/etc/passwd", "/workspace")
  end
end
