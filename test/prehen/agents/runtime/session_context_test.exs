defmodule Prehen.Agents.Runtime.SessionContextTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Runtime
  alias Prehen.Agents.Runtime.SessionContext
  alias Prehen.Agents.SessionConfig

  test "builds a session context when required fields are present" do
    assert {:ok, context} =
             SessionContext.new(%{
               agent_id: "coder",
               runtime_id: "pi",
               session_id: "sess_123",
               session_dir: "/tmp/prehen_home/agents/coder/sessions",
               workspace: "/tmp/project",
               model: "gpt-5",
               system_prompt: "You are Prehen coder.",
               mcp_url: "http://127.0.0.1:4010/mcp/v1",
               mcp_token: "token",
               auth: %{provider: "github-copilot", token: "secret"}
             })

    assert context.agent_id == "coder"
    assert context.runtime_id == "pi"
    assert context.session_id == "sess_123"
    assert context.session_dir == "/tmp/prehen_home/agents/coder/sessions"
    assert context.workspace == "/tmp/project"
    assert context.model == "gpt-5"
    assert context.system_prompt == "You are Prehen coder."
    assert context.mcp_url == "http://127.0.0.1:4010/mcp/v1"
    assert context.mcp_token == "token"
    assert context.auth == %{provider: "github-copilot", token: "secret"}
  end

  test "reports missing workspace with the plan detail" do
    assert {:error, %{reason: :capability_failed, detail: :missing_workspace}} =
             SessionContext.new(%{
               agent_id: "coder",
               runtime_id: "pi",
               session_id: "sess_123",
               session_dir: "/tmp/prehen_home/agents/coder/sessions"
             })
  end

  test "reports missing session dir with the plan detail" do
    assert {:error, %{reason: :capability_failed, detail: :missing_session_dir}} =
             SessionContext.new(%{
               agent_id: "coder",
               runtime_id: "pi",
               session_id: "sess_123",
               workspace: "/tmp/project"
             })
  end

  test "rejects relative workspace and session dir as missing capability details" do
    assert {:error, %{reason: :capability_failed, detail: :missing_workspace}} =
             SessionContext.new(%{
               agent_id: "coder",
               runtime_id: "pi",
               session_id: "sess_123",
               session_dir: "/tmp/prehen_home/agents/coder/sessions",
               workspace: "relative/workspace"
             })

    assert {:error, %{reason: :capability_failed, detail: :missing_session_dir}} =
             SessionContext.new(%{
               agent_id: "coder",
               runtime_id: "pi",
               session_id: "sess_123",
               session_dir: "relative/session_dir",
               workspace: "/tmp/project"
             })
  end

  test "rejects wrong-type required string fields" do
    assert {:error, %{reason: :capability_failed, detail: %{field: :agent_id}}} =
             SessionContext.new(%{
               agent_id: %{},
               runtime_id: "pi",
               session_id: "sess_123",
               session_dir: "/tmp/prehen_home/agents/coder/sessions",
               workspace: "/tmp/project"
             })
  end

  test "bridges a session config using profile_name and implementation name" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "openai",
      model: "gpt-5",
      prompt_profile: "coder_default",
      implementation: %Implementation{
        name: "pi_coding_agent",
        command: "pi",
        args: [],
        wrapper: Prehen.Agents.Wrappers.PiCodingAgent
      },
      workspace: "/tmp/project",
      system_prompt: "You are Prehen coder.",
      session_id: "sess_123",
      session_dir: "/tmp/prehen_home/agents/coder/sessions"
    }

    assert {:ok, context} = Runtime.session_context(session_config)
    assert context.agent_id == "coder"
    assert context.runtime_id == "pi_coding_agent"
    assert context.workspace == "/tmp/project"
  end

  test "bridge reports missing workspace clearly" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "openai",
      model: "gpt-5",
      prompt_profile: "coder_default",
      implementation: %Implementation{
        name: "pi_coding_agent",
        command: "pi",
        args: [],
        wrapper: Prehen.Agents.Wrappers.PiCodingAgent
      },
      session_id: "sess_123",
      session_dir: "/tmp/prehen_home/agents/coder/sessions"
    }

    assert {:error, %{reason: :capability_failed, detail: :missing_workspace}} =
             Runtime.session_context(session_config)
  end
end
