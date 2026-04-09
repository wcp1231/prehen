defmodule Mix.Tasks.Prehen.PackageTest do
  use ExUnit.Case, async: false

  test "runs frontend, agent, and vfs build tasks in order" do
    parent = self()

    assert :ok =
             Mix.Tasks.Prehen.Package.run([],
               reenable_task: fn task ->
                 send(parent, {:reenable_task, task})
                 :ok
               end,
               run_task: fn task, args ->
                 send(parent, {:run_task, task, args})
                 :ok
               end
             )

    assert_receive {:reenable_task, "prehen.build_frontend"}
    assert_receive {:run_task, "prehen.build_frontend", []}
    assert_receive {:reenable_task, "prehen.build_agent"}
    assert_receive {:run_task, "prehen.build_agent", ["--release"]}
    assert_receive {:reenable_task, "prehen.build_vfs"}
    assert_receive {:run_task, "prehen.build_vfs", []}
    refute_received {:run_task, "release", _}
  end

  test "passes through skip flags to the component build tasks" do
    parent = self()

    assert :ok =
             Mix.Tasks.Prehen.Package.run(["--skip-frontend-build", "--skip-vfs-build"],
               reenable_task: fn task ->
                 send(parent, {:reenable_task, task})
                 :ok
               end,
               run_task: fn task, args ->
                 send(parent, {:run_task, task, args})
                 :ok
               end
             )

    assert_receive {:reenable_task, "prehen.build_frontend"}
    assert_receive {:run_task, "prehen.build_frontend", ["--skip-command"]}
    assert_receive {:reenable_task, "prehen.build_agent"}
    assert_receive {:run_task, "prehen.build_agent", ["--skip-build", "--release"]}
    assert_receive {:reenable_task, "prehen.build_vfs"}
    assert_receive {:run_task, "prehen.build_vfs", ["--skip-build"]}
    refute_received {:run_task, "release", _}
  end

  test "rejects unexpected arguments" do
    assert_raise Mix.Error,
                 ~r/mix prehen\.package only accepts --skip-frontend-build and --skip-vfs-build/,
                 fn ->
                   Mix.Tasks.Prehen.Package.run(["--wat"],
                     reenable_task: fn _task -> :ok end,
                     run_task: fn _task, _args -> :ok end
                   )
                 end
  end
end
