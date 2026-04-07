defmodule Prehen.Build.ArtifactsTest do
  use ExUnit.Case, async: true

  alias Prehen.Build.Artifacts

  test "returns stable frontend and native artifact paths" do
    assert Artifacts.repo_root() == Path.expand("../../..", __DIR__)
    assert Artifacts.frontend_build_dir() =~ "/priv/static/frontend"
    assert Artifacts.frontend_manifest_path() =~ "/priv/static/frontend/manifest.json"
    assert Artifacts.native_dir() =~ "/priv/native"
    assert Artifacts.native_vfs_target_path() =~ "/priv/native/prehen-vfs"
  end
end
