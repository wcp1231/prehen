defmodule Mix.Tasks.Prehen.BuildAgentTest do
  use ExUnit.Case, async: false

  defp tmp_dir(name) do
    path =
      Path.join(
        System.tmp_dir!(),
        "prehen-build-agent-#{name}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp source_suffix do
    case :os.type() do
      {:unix, :darwin} -> ".dylib"
      {:win32, _} -> ".dll"
      _ -> ".so"
    end
  end

  defp target_suffix do
    case :os.type() do
      {:win32, _} -> ".dll"
      _ -> ".so"
    end
  end

  test "runs cargo debug build and stages the NIF under priv/native" do
    parent = self()
    temp_dir = tmp_dir("success")
    manifest_path = Path.join([temp_dir, "native", "agent", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-agent#{target_suffix()}"])

    source_path =
      Path.join([
        temp_dir,
        "native",
        "agent",
        "target",
        "debug",
        "libprehen_agent#{source_suffix()}"
      ])

    assert :ok =
             Mix.Tasks.Prehen.BuildAgent.run([],
               manifest_path: fn -> manifest_path end,
               target_path: fn -> target_path end,
               run_cmd: fn command, args, opts ->
                 send(parent, {:run_cmd, command, args, opts})
                 {"", 0}
               end,
               file_exists?: fn path -> path == source_path end,
               mkdir_p: fn path ->
                 send(parent, {:mkdir_p, path})
                 :ok
               end,
               copy_file: fn source, destination ->
                 send(parent, {:copy_file, source, destination})
                 :ok
               end
             )

    assert_receive {:run_cmd, "cargo", ["build", "--manifest-path", ^manifest_path], _opts}
    assert_receive {:mkdir_p, dir}
    assert dir == Path.dirname(target_path)
    assert_receive {:copy_file, ^source_path, ^target_path}
  end

  test "runs cargo release build when requested and stages the release NIF under priv/native" do
    parent = self()
    temp_dir = tmp_dir("release")
    manifest_path = Path.join([temp_dir, "native", "agent", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-agent#{target_suffix()}"])

    source_path =
      Path.join([
        temp_dir,
        "native",
        "agent",
        "target",
        "release",
        "libprehen_agent#{source_suffix()}"
      ])

    assert :ok =
             Mix.Tasks.Prehen.BuildAgent.run(["--release"],
               manifest_path: fn -> manifest_path end,
               target_path: fn -> target_path end,
               run_cmd: fn command, args, opts ->
                 send(parent, {:run_cmd, command, args, opts})
                 {"", 0}
               end,
               file_exists?: fn path -> path == source_path end,
               mkdir_p: fn path ->
                 send(parent, {:mkdir_p, path})
                 :ok
               end,
               copy_file: fn source, destination ->
                 send(parent, {:copy_file, source, destination})
                 :ok
               end
             )

    assert_receive {:run_cmd, "cargo", ["build", "--release", "--manifest-path", ^manifest_path], _opts}
    assert_receive {:mkdir_p, dir}
    assert dir == Path.dirname(target_path)
    assert_receive {:copy_file, ^source_path, ^target_path}
  end

  test "raises when cargo succeeds but the NIF artifact is missing" do
    temp_dir = tmp_dir("missing")
    manifest_path = Path.join([temp_dir, "native", "agent", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-agent#{target_suffix()}"])

    assert_raise Mix.Error, ~r/Agent build finished without a NIF artifact/, fn ->
      Mix.Tasks.Prehen.BuildAgent.run([],
        manifest_path: fn -> manifest_path end,
        target_path: fn -> target_path end,
        run_cmd: fn _command, _args, _opts -> {"", 0} end,
        file_exists?: fn _path -> false end,
        mkdir_p: fn _path -> :ok end,
        copy_file: fn _source, _destination -> :ok end
      )
    end
  end

  test "skips cargo build when requested but still stages an existing NIF artifact" do
    parent = self()
    temp_dir = tmp_dir("skip")
    manifest_path = Path.join([temp_dir, "native", "agent", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-agent#{target_suffix()}"])

    source_path =
      Path.join([
        temp_dir,
        "native",
        "agent",
        "target",
        "debug",
        "libprehen_agent#{source_suffix()}"
      ])

    assert :ok =
             Mix.Tasks.Prehen.BuildAgent.run(["--skip-build"],
               manifest_path: fn -> manifest_path end,
               target_path: fn -> target_path end,
               run_cmd: fn _command, _args, _opts ->
                 flunk("expected cargo build to be skipped")
               end,
               file_exists?: fn path -> path == source_path end,
               mkdir_p: fn path ->
                 send(parent, {:mkdir_p, path})
                 :ok
               end,
               copy_file: fn source, destination ->
                 send(parent, {:copy_file, source, destination})
                 :ok
               end
             )

    assert_receive {:mkdir_p, dir}
    assert dir == Path.dirname(target_path)
    assert_receive {:copy_file, ^source_path, ^target_path}
  end

  test "removes an existing staged symlink before copying the built artifact" do
    parent = self()
    temp_dir = tmp_dir("replace-symlink")
    manifest_path = Path.join([temp_dir, "native", "agent", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-agent#{target_suffix()}"])

    source_path =
      Path.join([
        temp_dir,
        "native",
        "agent",
        "target",
        "release",
        "libprehen_agent#{source_suffix()}"
      ])

    assert :ok =
             Mix.Tasks.Prehen.BuildAgent.run(["--skip-build", "--release"],
               manifest_path: fn -> manifest_path end,
               target_path: fn -> target_path end,
               run_cmd: fn _command, _args, _opts ->
                 flunk("expected cargo build to be skipped")
               end,
               file_exists?: fn path -> path in [source_path, target_path] end,
               mkdir_p: fn path ->
                 send(parent, {:mkdir_p, path})
                 :ok
               end,
               remove_file: fn path ->
                 send(parent, {:remove_file, path})
                 :ok
               end,
               copy_file: fn source, destination ->
                 send(parent, {:copy_file, source, destination})
                 :ok
               end
             )

    assert_receive {:mkdir_p, dir}
    assert dir == Path.dirname(target_path)
    assert_receive {:remove_file, ^target_path}
    assert_receive {:copy_file, ^source_path, ^target_path}
  end

  test "rejects unexpected arguments" do
    assert_raise Mix.Error, ~r/mix prehen\.build_agent only accepts --skip-build and --release/, fn ->
      Mix.Tasks.Prehen.BuildAgent.run(["--wat"],
        manifest_path: fn -> "native/agent/Cargo.toml" end,
        target_path: fn -> "priv/native/prehen-agent#{target_suffix()}" end,
        run_cmd: fn _command, _args, _opts -> {"", 0} end,
        file_exists?: fn _path -> true end,
        mkdir_p: fn _path -> :ok end,
        copy_file: fn _source, _destination -> :ok end
      )
    end
  end
end
