defmodule Prehen.Agents.RegistryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Prehen.Agents.Registry
  alias Prehen.TestSupport.PiAgentFixture

  setup do
    original_home = System.get_env("PREHEN_HOME")

    on_exit(fn ->
      case original_home do
        nil -> System.delete_env("PREHEN_HOME")
        value -> System.put_env("PREHEN_HOME", value)
      end
    end)

    :ok
  end

  test "logs unsupported profiles during init and filters them out" do
    profile = PiAgentFixture.profile("coder")

    implementation =
      PiAgentFixture.implementation("coder", %{"FAKE_PI_MODE" => "invalid_header"})

    log =
      capture_log(fn ->
        assert {:ok, state} =
                 Registry.init(
                   profiles: [profile],
                   implementations: [implementation]
                 )

        assert state.ordered == [profile]
        assert state.supported_ordered == []
        assert state.supported_by_name == %{}
      end)

    assert log =~ ~s(agent profile "coder" filtered out)
    assert log =~ "contract_failed"
  end

  test "keeps supported pi profiles when support_check gets profile environment and prompt context" do
    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_support_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)
    on_exit(fn -> File.rm_rf(prehen_home) end)

    profile = PiAgentFixture.profile("coder")
    implementation = PiAgentFixture.implementation("coder")

    assert {:ok, state} =
             Registry.init(
               profiles: [profile],
               implementations: [implementation]
             )

    assert state.ordered == [profile]
    assert state.supported_ordered == [profile]
    assert Map.has_key?(state.supported_by_name, "coder")
  end
end
