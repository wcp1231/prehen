defmodule Prehen.Agents.RuntimeContractTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime
  alias Prehen.Agents.RuntimeContract
  alias Prehen.Agents.SessionConfig

  test "normalizes provider/model into provider slash model form" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "github-copilot",
      model: "gpt-5.4-mini",
      prompt_profile: "coder_default"
    }

    assert {:ok, "github-copilot/gpt-5.4-mini"} = Runtime.runtime_model(session_config)
  end

  test "runtime model does not infer provider from session context auth" do
    assert {:error, :missing_runtime_model} =
             Runtime.runtime_model(%Prehen.Agents.Runtime.SessionContext{
               agent_id: "coder",
               runtime_id: "pi_coding_agent",
               session_id: "sess_123",
               session_dir: "/tmp/prehen_home/agents/coder/sessions",
               workspace: "/tmp/project",
               model: "gpt-5",
               auth: %{provider: "github-copilot"}
             })
  end

  test "derives the default session dir under the prehen agent root" do
    assert {:ok, "/tmp/prehen_home/agents/coder/sessions"} =
             RuntimeContract.session_dir("coder", "/tmp/prehen_home")
  end

  test "rejects missing session id" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "github-copilot",
      model: "gpt-5.4-mini",
      prompt_profile: "coder_default"
    }

    assert {:error, :missing_session_id} = RuntimeContract.session_id(session_config)
  end
end
