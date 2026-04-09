defmodule Mix.Tasks.Prehen.BuildAgent do
  use Mix.Task

  alias Prehen.Build.Artifacts

  @shortdoc "Build and stage the Rust NIF under priv/native"

  @moduledoc """
  Builds the Rust agent NIF with Cargo and stages the shared library under
  `priv/native` so local development and runtime loading can reuse a stable path.
  """

  @impl Mix.Task
  def run(args) do
    run(args,
      manifest_path: &manifest_path/0,
      target_path: &Artifacts.native_agent_target_path/0,
      run_cmd: &system_cmd/3,
      file_exists?: &File.exists?/1,
      mkdir_p: &mkdir_p/1,
      remove_file: &remove_file/1,
      copy_file: &copy_file/2
    )
  end

  def run(args, opts) when is_list(opts) do
    {parsed, remaining, invalid} =
      OptionParser.parse(args, strict: [skip_build: :boolean, release: :boolean])

    if remaining != [] or invalid != [] do
      Mix.raise("mix prehen.build_agent only accepts --skip-build and --release")
    end

    manifest_path = Keyword.fetch!(opts, :manifest_path).()
    profile = build_profile(parsed)

    unless parsed[:skip_build] do
      run_cmd = Keyword.fetch!(opts, :run_cmd)

      case run_cmd.("cargo", cargo_args(manifest_path, profile), cmd_opts()) do
        {_output, 0} -> :ok
        {_output, status} -> Mix.raise("Agent build failed with exit status #{status}")
      end
    end

    source_path = library_path(manifest_path, profile)
    target_path = Keyword.fetch!(opts, :target_path).()
    file_exists? = Keyword.fetch!(opts, :file_exists?)
    mkdir_p = Keyword.fetch!(opts, :mkdir_p)
    remove_file = Keyword.get(opts, :remove_file, &remove_file/1)
    copy_file = Keyword.fetch!(opts, :copy_file)

    unless file_exists?.(source_path) do
      Mix.raise("Agent build finished without a NIF artifact at #{source_path}")
    end

    :ok = mkdir_p.(Path.dirname(target_path))
    :ok = maybe_remove_existing_target(target_path, file_exists?, remove_file)
    :ok = copy_file.(source_path, target_path)
  end

  defp manifest_path do
    Path.join([Artifacts.repo_root(), "native", "agent", "Cargo.toml"])
  end

  defp build_profile(parsed) do
    if parsed[:release], do: "release", else: "debug"
  end

  defp cargo_args(manifest_path, "release"), do: ["build", "--release", "--manifest-path", manifest_path]
  defp cargo_args(manifest_path, _profile), do: ["build", "--manifest-path", manifest_path]

  defp library_path(manifest_path, profile) do
    Path.join([
      Path.dirname(manifest_path),
      "target",
      profile,
      "libprehen_agent#{source_library_suffix()}"
    ])
  end

  defp source_library_suffix do
    case :os.type() do
      {:unix, :darwin} -> ".dylib"
      {:win32, _} -> ".dll"
      _ -> ".so"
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

  defp maybe_remove_existing_target(target_path, file_exists?, remove_file) do
    if file_exists?.(target_path) do
      remove_file.(target_path)
    else
      :ok
    end
  end

  defp remove_file(path) do
    File.rm_rf!(path)
    :ok
  end

  defp copy_file(source, destination) do
    File.cp!(source, destination)
    :ok
  end
end
