defmodule Mix.Tasks.Prehen.BuildFrontendTest do
  use ExUnit.Case, async: false

  defp tmp_dir(name) do
    path =
      Path.join(
        System.tmp_dir!(),
        "prehen-build-frontend-#{name}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  test "runs bun build in the frontend directory and validates the manifest" do
    parent = self()
    temp_dir = tmp_dir("success")
    manifest_path = Path.join(temp_dir, "manifest.json")
    frontend_dir = Path.join(temp_dir, "frontend")

    assert :ok =
             Mix.Tasks.Prehen.BuildFrontend.run([],
               frontend_dir: fn -> frontend_dir end,
               manifest_path: fn -> manifest_path end,
               run_cmd: fn command, args, opts ->
                 send(parent, {:run_cmd, command, args, opts})
                 File.write!(manifest_path, ~s({"index.html":{"file":"assets/app.js"}}))
                 {"", 0}
               end
             )

    assert_receive {:run_cmd, "bun", ["run", "build"], opts}
    assert opts[:cd] == frontend_dir
  end

  test "skips bun build when requested but still requires the manifest" do
    temp_dir = tmp_dir("skip")
    manifest_path = Path.join(temp_dir, "manifest.json")
    File.write!(manifest_path, ~s({"index.html":{"file":"assets/app.js"}}))

    assert :ok =
             Mix.Tasks.Prehen.BuildFrontend.run(["--skip-command"],
               frontend_dir: fn -> Path.join(temp_dir, "frontend") end,
               manifest_path: fn -> manifest_path end,
               run_cmd: fn _command, _args, _opts ->
                 flunk("expected bun build to be skipped")
               end
             )
  end

  test "raises when the frontend manifest is missing after the build command" do
    temp_dir = tmp_dir("missing")
    manifest_path = Path.join(temp_dir, "manifest.json")

    assert_raise Mix.Error, ~r/frontend build finished without a manifest/, fn ->
      Mix.Tasks.Prehen.BuildFrontend.run([],
        frontend_dir: fn -> Path.join(temp_dir, "frontend") end,
        manifest_path: fn -> manifest_path end,
        run_cmd: fn _command, _args, _opts -> {"", 0} end
      )
    end
  end

  test "rejects unexpected arguments" do
    assert_raise Mix.Error, ~r/mix prehen\.build_frontend only accepts --skip-command/, fn ->
      Mix.Tasks.Prehen.BuildFrontend.run(["--wat"],
        frontend_dir: fn -> "." end,
        manifest_path: fn -> "manifest.json" end,
        run_cmd: fn _command, _args, _opts -> {"", 0} end
      )
    end
  end
end
