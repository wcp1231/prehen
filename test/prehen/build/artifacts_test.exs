defmodule Prehen.Build.ArtifactsTest do
  use ExUnit.Case, async: true

  alias Prehen.Build.Artifacts

  test "returns stable frontend and native artifact paths" do
    assert Artifacts.repo_root() == Path.expand("../../..", __DIR__)
    assert Artifacts.frontend_build_dir() =~ "/priv/static/app"
    assert Artifacts.frontend_manifest_path() =~ "/priv/static/app/manifest.json"
    assert File.read!(Path.join(Artifacts.repo_root(), "frontend/vite.config.ts")) =~
             ~s(outDir: "../priv/static/app")
    assert Artifacts.native_dir() =~ "/priv/native"
    assert Artifacts.native_agent_target_path() =~ "/priv/native/prehen-agent#{nif_suffix()}"
    assert Artifacts.native_vfs_target_path() =~ "/priv/native/prehen-vfs#{executable_suffix()}"
  end

  defp executable_suffix do
    case :os.type() do
      {:win32, _} -> ".exe"
      _ -> ""
    end
  end

  defp nif_suffix do
    case :os.type() do
      {:win32, _} -> ".dll"
      _ -> ".so"
    end
  end
end
