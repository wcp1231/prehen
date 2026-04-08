defmodule Mix.Tasks.Prehen.BuildFrontend do
  use Mix.Task

  alias Prehen.Build.Artifacts

  @shortdoc "Build the packaged frontend"

  @moduledoc """
  Builds the React frontend with Bun and verifies that the Vite manifest
  exists at the packaged artifact path.
  """

  @impl Mix.Task
  def run(args) do
    run(args,
      frontend_dir: &frontend_dir/0,
      manifest_path: &Artifacts.frontend_manifest_path/0,
      run_cmd: &system_cmd/3
    )
  end

  def run(args, opts) when is_list(opts) do
    {parsed, remaining, invalid} = OptionParser.parse(args, strict: [skip_command: :boolean])

    if remaining != [] or invalid != [] do
      Mix.raise("mix prehen.build_frontend only accepts --skip-command")
    end

    unless parsed[:skip_command] do
      frontend_dir = Keyword.fetch!(opts, :frontend_dir).()
      run_cmd = Keyword.fetch!(opts, :run_cmd)

      case run_cmd.("bun", ["run", "build"], cmd_opts(frontend_dir)) do
        {_output, 0} -> :ok
        {_output, status} -> Mix.raise("frontend build failed with exit status #{status}")
      end
    end

    manifest_path = Keyword.fetch!(opts, :manifest_path).()

    if File.exists?(manifest_path) do
      :ok
    else
      Mix.raise("frontend build finished without a manifest at #{manifest_path}")
    end
  end

  defp frontend_dir do
    Path.join(Artifacts.repo_root(), "frontend")
  end

  defp cmd_opts(frontend_dir) do
    [cd: frontend_dir, into: IO.stream(:stdio, :line), stderr_to_stdout: true]
  end

  defp system_cmd(command, args, opts) do
    System.cmd(command, args, opts)
  end
end
