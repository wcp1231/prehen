defmodule Prehen.Build.Artifacts do
  @moduledoc false

  def repo_root, do: Path.expand("../../..", __DIR__)

  def frontend_build_dir, do: Path.join(repo_root(), "priv/static/frontend")

  def frontend_manifest_path, do: Path.join(frontend_build_dir(), "manifest.json")

  def native_dir, do: Path.join(repo_root(), "priv/native")

  def native_vfs_target_path, do: Path.join(native_dir(), "prehen-vfs")
end
