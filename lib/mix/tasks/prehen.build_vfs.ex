defmodule Mix.Tasks.Prehen.BuildVfs do
  use Mix.Task

  alias Prehen.Build.Artifacts

  @shortdoc "Build and stage the packaged native VFS binary"

  @moduledoc """
  Builds the native VFS CLI with Cargo and stages the release binary under
  `priv/native` so packaging and local workflows can reuse a stable path.
  """

  @impl Mix.Task
  def run(args) do
    run(args,
      manifest_path: &manifest_path/0,
      target_path: &Artifacts.native_vfs_target_path/0,
      run_cmd: &system_cmd/3,
      file_exists?: &File.exists?/1,
      mkdir_p: &mkdir_p/1,
      copy_file: &copy_file/2
    )
  end

  def run(args, opts) when is_list(opts) do
    {parsed, remaining, invalid} = OptionParser.parse(args, strict: [skip_build: :boolean])

    if remaining != [] or invalid != [] do
      Mix.raise("mix prehen.build_vfs only accepts --skip-build")
    end

    manifest_path = Keyword.fetch!(opts, :manifest_path).()

    unless parsed[:skip_build] do
      run_cmd = Keyword.fetch!(opts, :run_cmd)

      case run_cmd.("cargo", ["build", "--release", "--manifest-path", manifest_path], cmd_opts()) do
        {_output, 0} -> :ok
        {_output, status} -> Mix.raise("VFS build failed with exit status #{status}")
      end
    end

    source_path = release_binary_path(manifest_path)
    target_path = Keyword.fetch!(opts, :target_path).()
    file_exists? = Keyword.fetch!(opts, :file_exists?)
    mkdir_p = Keyword.fetch!(opts, :mkdir_p)
    copy_file = Keyword.fetch!(opts, :copy_file)

    unless file_exists?.(source_path) do
      Mix.raise("VFS build finished without a release binary at #{source_path}")
    end

    :ok = mkdir_p.(Path.dirname(target_path))
    :ok = copy_file.(source_path, target_path)
  end

  defp manifest_path do
    Path.join([Artifacts.repo_root(), "native", "vfs", "Cargo.toml"])
  end

  defp release_binary_path(manifest_path) do
    Path.join([
      Path.dirname(manifest_path),
      "target",
      "release",
      "prehen-vfs#{executable_suffix()}"
    ])
  end

  defp executable_suffix do
    case :os.type() do
      {:win32, _} -> ".exe"
      _ -> ""
    end
  end

  defp cmd_opts do
    [into: IO.stream(:stdio, :line), stderr_to_stdout: true]
  end

  defp system_cmd(command, args, opts) do
    System.cmd(command, args, opts)
  end

  defp mkdir_p(path) do
    File.mkdir_p!(path)
    :ok
  end

  defp copy_file(source, destination) do
    File.cp!(source, destination)
    :ok
  end
end
