defmodule Prehen.Agents.Wrappers.PiCodingAgentTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Transports.Stdio
  alias Prehen.Agents.Wrappers.PiCodingAgent

  test "delegates the stdio session flow through the compatibility wrapper" do
    workspace = tmp_workspace_path("compat_flow")
    capture_path = Path.join(workspace, "launch_capture.json")

    session_config =
      session_config(
        workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_CAPTURE_PATH" => capture_path})
      )

    assert {:ok, wrapper} = PiCodingAgent.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             PiCodingAgent.open_session(wrapper, %{
               gateway_session_id: "gw_pi_native",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert :ok =
             PiCodingAgent.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_pi_native",
               parts: [%{type: "text", text: "ping"}]
             })

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_pi_native", "text" => "echo:ping"}
            }} =
             PiCodingAgent.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_pi_native"}
            }} =
             PiCodingAgent.recv_event(wrapper, 1_000)

    assert {:ok, capture} = capture_launch(capture_path)
    assert capture["stdin"] =~ "\"type\":\"message\""
    assert capture["stdin"] =~ "\"text\":\"ping\""

    assert :ok = PiCodingAgent.stop(wrapper)
  end

  test "delegates support_check to the stdio transport" do
    session_config =
      session_config(tmp_workspace_path("compat_support_check"),
        implementation: fake_pi_implementation(%{})
      )

    assert PiCodingAgent.support_check(session_config) == Stdio.support_check(session_config)
  end

  test "build_launch_spec remains compatible with the stdio transport" do
    session_config =
      session_config(tmp_workspace_path("compat_launch_spec"),
        implementation: fake_pi_implementation(%{})
      )

    assert PiCodingAgent.build_launch_spec(session_config) == Stdio.build_launch_spec(session_config)
  end

  defp session_config(workspace, opts) do
    implementation = Keyword.get(opts, :implementation)

    system_prompt =
      Keyword.get(opts, :system_prompt) || Keyword.get(opts, :prompt_context) ||
        "You are Prehen coder."

    %SessionConfig{
      profile_name: "coder",
      implementation: implementation,
      provider: "openai",
      model: "openai/gpt-5",
      prompt_profile: "coder_default",
      workspace: workspace,
      profile_dir: Keyword.get(opts, :profile_dir, workspace),
      system_prompt: system_prompt,
      session_id: Keyword.get(opts, :session_id, "sess_default"),
      session_dir: Keyword.get(opts, :session_dir, "/tmp/prehen_home/agents/coder/sessions")
    }
  end

  defp fake_pi_implementation(extra_env) do
    %Implementation{
      name: "pi_coding_agent",
      command: python_command(),
      args: [fake_pi_script_path(), "--mode", "json"],
      env: Map.merge(%{}, extra_env),
      wrapper: PiCodingAgent
    }
  end

  defp python_command do
    System.find_executable("python3") || "python3"
  end

  defp fake_pi_script_path do
    Path.expand("../../../support/fake_pi_json_agent.py", __DIR__)
  end

  defp tmp_workspace_path(label) do
    workspace =
      Path.join(
        System.tmp_dir!(),
        "prehen_pi_coding_agent_#{label}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)

    workspace
  end

  defp capture_launch(path) do
    with {:ok, body} <- File.read(path),
         {:ok, payload} <- Jason.decode(body) do
      {:ok, payload}
    end
  end
end
