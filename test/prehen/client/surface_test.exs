defmodule Prehen.Client.SurfaceTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Profile
  alias Prehen.Client.Surface

  setup_all do
    Application.ensure_all_started(:prehen)
    :ok
  end

  setup do
    registry_pid = Process.whereis(Prehen.Agents.Registry)
    original_state = :sys.get_state(registry_pid)

    on_exit(fn ->
      :sys.replace_state(registry_pid, fn _ -> original_state end)
    end)

    :ok
  end

  test "run/2 returns structured error for missing gateway session" do
    assert {:error, %{type: :runtime_failed, reason: {:gateway_session_not_found, "missing"}}} =
             Surface.run("do task", session_id: "missing", timeout_ms: 100)
  end

  test "session_status/1 returns structured not-found error" do
    assert {:error, %{type: :session_status_failed, reason: :not_found}} =
             Surface.session_status("missing")
  end

  test "stop_session/1 returns structured not-found error" do
    assert {:error, %{type: :session_stop_failed, reason: :not_found}} =
             Surface.stop_session("missing")
  end

  test "create_session/1 rejects profiles that do not use nested implementation refs" do
    profile = %Profile{
      name: "broken",
      label: "Broken",
      implementation: "pi_coding_agent",
      default_provider: "openai",
      default_model: "gpt-5",
      prompt_profile: "broken_default",
      workspace_policy: %{mode: "scoped"}
    }

    replace_registry_state(%{
      ordered: [profile],
      by_name: %{"broken" => profile},
      supported_ordered: [profile],
      supported_by_name: %{"broken" => profile},
      implementations_by_name: %{}
    })

    assert {:error, %{type: :session_create_failed, reason: :invalid_agent_profile}} =
             Surface.create_session(agent: "broken")
  end

  defp replace_registry_state(state) do
    registry_pid = Process.whereis(Prehen.Agents.Registry)
    :sys.replace_state(registry_pid, fn _ -> state end)
  end
end
