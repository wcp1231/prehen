defmodule Prehen.Agents.RuntimeContractTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.RuntimeContract
  alias Prehen.Agents.SessionConfig

  test "normalizes provider/model into provider slash model form" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "github-copilot",
      model: "gpt-5.4-mini",
      prompt_profile: "coder_default"
    }

    assert {:ok, "github-copilot/gpt-5.4-mini"} =
             RuntimeContract.runtime_model(session_config)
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
