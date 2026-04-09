defmodule Mix.Tasks.Prehen.Package do
  use Mix.Task

  @shortdoc "Build frontend, agent, and VFS artifacts for packaging"

  @moduledoc """
  Orchestrates the local packaging flow by building packaged frontend, agent,
  and VFS artifacts before a separate `mix release` step.
  """

  @impl Mix.Task
  def run(args) do
    run(args, run_task: &Mix.Task.run/2, reenable_task: &Mix.Task.reenable/1)
  end

  def run(args, opts) when is_list(opts) do
    {parsed, remaining, invalid} =
      OptionParser.parse(args, strict: [skip_frontend_build: :boolean, skip_vfs_build: :boolean])

    if remaining != [] or invalid != [] do
      Mix.raise("mix prehen.package only accepts --skip-frontend-build and --skip-vfs-build")
    end

    run_task = Keyword.fetch!(opts, :run_task)
    reenable_task = Keyword.fetch!(opts, :reenable_task)

    :ok = reenable_task.("prehen.build_frontend")

    :ok =
      run_task.("prehen.build_frontend", maybe_skip_frontend_arg(parsed[:skip_frontend_build]))

    :ok = reenable_task.("prehen.build_agent")
    :ok = run_task.("prehen.build_agent", build_agent_args(parsed[:skip_vfs_build]))

    :ok = reenable_task.("prehen.build_vfs")
    :ok = run_task.("prehen.build_vfs", maybe_skip_arg(parsed[:skip_vfs_build]))
    :ok
  end

  defp maybe_skip_frontend_arg(true), do: ["--skip-command"]
  defp maybe_skip_frontend_arg(_), do: []

  defp maybe_skip_arg(true), do: ["--skip-build"]
  defp maybe_skip_arg(_), do: []

  defp build_agent_args(true), do: ["--skip-build", "--release"]
  defp build_agent_args(_), do: ["--release"]
end
