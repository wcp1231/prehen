defmodule Prehen.Build.Artifacts do
  @moduledoc false

  def repo_root, do: Path.expand("../../..", __DIR__)

  def frontend_build_dir, do: Path.join(repo_root(), "priv/static/app")

  def frontend_manifest_path, do: Path.join(frontend_build_dir(), "manifest.json")

  def native_dir, do: Path.join(repo_root(), "priv/native")

  def native_agent_target_path, do: Path.join(native_dir(), "prehen-agent#{nif_target_suffix()}")

  def native_vfs_target_path, do: Path.join(native_dir(), "prehen-vfs#{executable_suffix()}")

  defp nif_target_suffix do
    case :os.type() do
      {:win32, _} -> ".dll"
      _ -> ".so"
    end
  end

  defp executable_suffix do
    case :os.type() do
      {:win32, _} -> ".exe"
      _ -> ""
    end
  end
end
