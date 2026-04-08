defmodule Mix.Tasks.Prehen.BuildVfsTest do
  use ExUnit.Case, async: false

  defp tmp_dir(name) do
    path =
      Path.join(
        System.tmp_dir!(),
        "prehen-build-vfs-#{name}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp executable_suffix do
    case :os.type() do
      {:win32, _} -> ".exe"
      _ -> ""
    end
  end

  test "runs cargo release build and stages the binary under priv/native" do
    parent = self()
    temp_dir = tmp_dir("success")
    manifest_path = Path.join([temp_dir, "native", "vfs", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-vfs#{executable_suffix()}"])

    source_path =
      Path.join([
        temp_dir,
        "native",
        "vfs",
        "target",
        "release",
        "prehen-vfs#{executable_suffix()}"
      ])

    assert :ok =
             Mix.Tasks.Prehen.BuildVfs.run([],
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

    assert_receive {:run_cmd, "cargo", ["build", "--release", "--manifest-path", ^manifest_path],
                    _opts}

    assert_receive {:mkdir_p, dir}
    assert dir == Path.dirname(target_path)
    assert_receive {:copy_file, ^source_path, ^target_path}
  end

  test "raises when cargo succeeds but the release binary is missing" do
    temp_dir = tmp_dir("missing")
    manifest_path = Path.join([temp_dir, "native", "vfs", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-vfs#{executable_suffix()}"])

    assert_raise Mix.Error, ~r/VFS build finished without a release binary/, fn ->
      Mix.Tasks.Prehen.BuildVfs.run([],
        manifest_path: fn -> manifest_path end,
        target_path: fn -> target_path end,
        run_cmd: fn _command, _args, _opts -> {"", 0} end,
        file_exists?: fn _path -> false end,
        mkdir_p: fn _path -> :ok end,
        copy_file: fn _source, _destination -> :ok end
      )
    end
  end

  test "skips cargo build when requested but still stages an existing binary" do
    parent = self()
    temp_dir = tmp_dir("skip")
    manifest_path = Path.join([temp_dir, "native", "vfs", "Cargo.toml"])
    target_path = Path.join([temp_dir, "priv", "native", "prehen-vfs#{executable_suffix()}"])

    source_path =
      Path.join([
        temp_dir,
        "native",
        "vfs",
        "target",
        "release",
        "prehen-vfs#{executable_suffix()}"
      ])

    assert :ok =
             Mix.Tasks.Prehen.BuildVfs.run(["--skip-build"],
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

  test "rejects unexpected arguments" do
    assert_raise Mix.Error, ~r/mix prehen\.build_vfs only accepts --skip-build/, fn ->
      Mix.Tasks.Prehen.BuildVfs.run(["--wat"],
        manifest_path: fn -> "native/vfs/Cargo.toml" end,
        target_path: fn -> "priv/native/prehen-vfs#{executable_suffix()}" end,
        run_cmd: fn _command, _args, _opts -> {"", 0} end,
        file_exists?: fn _path -> true end,
        mkdir_p: fn _path -> :ok end,
        copy_file: fn _source, _destination -> :ok end
      )
    end
  end
end
