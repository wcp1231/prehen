defmodule Prehen.Agents.Transports.StdioTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Transports.Stdio

  test "does not expose submit_turn/2 (stdio wrapper API is message-based)" do
    refute function_exported?(Stdio, :submit_turn, 2)
  end

  test "open_session returns a synthetic agent_session_id without launching pi" do
    workspace = tmp_workspace_path("open_session_only")
    launch_marker = Path.join(workspace, "launch_marker")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_LAUNCH_MARKER" => launch_marker})
      )

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_open_only",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert is_binary(agent_session_id) and agent_session_id != ""
    refute File.exists?(launch_marker)

    assert :ok = Stdio.stop(wrapper)
  end

  test "send_message writes the current turn over stdio instead of appending it as a launch arg" do
    workspace = tmp_workspace_path("capture_launch_contract")
    capture_path = Path.join(workspace, "launch_capture.json")

    session_config =
      session_config(workspace,
        implementation:
          fake_pi_implementation(%{
            "FAKE_PI_HELP_CONTRACT" => "http_flags",
            "FAKE_PI_CAPTURE_PATH" => capture_path
          }),
        system_prompt: "PREHEN GLOBAL\n\nSOUL\n\nAGENTS",
        mcp_url: "http://127.0.0.1:4040/mcp/v1",
        mcp_token: "token_capture"
      )

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_capture_launch_contract",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: tmp_workspace_path("ignored_runtime_workspace")
             })

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_capture_launch_contract",
               parts: [%{type: "text", text: "ping"}]
             })

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{
                "message_id" => "msg_capture_launch_contract",
                "text" => "echo:ping"
              }
            }} =
             Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_capture_launch_contract"}
            }} =
             Stdio.recv_event(wrapper, 1_000)

    assert {:ok, capture} = capture_launch(capture_path)
    assert realpath!(capture["cwd"]) == realpath!(workspace)
    assert capture["workspace_arg"] == workspace
    assert capture["system_prompt_arg"] == "PREHEN GLOBAL\n\nSOUL\n\nAGENTS"
    assert capture["runtime_model_arg"] == "openai/gpt-5"
    assert capture["prehen_base_url_env"] == llm_gateway_base_url()
    assert capture["prehen_api_key_env"] == "prehen-local-gateway"
    assert capture["prehen_provider_env"] == "openai"
    assert capture["prehen_model_env"] == "gpt-5"
    assert capture["prehen_prompt_profile_env"] == "coder_default"
    assert capture["prehen_workspace_env"] == workspace
    assert capture["mcp_url_arg"] == "http://127.0.0.1:4040/mcp/v1"
    assert capture["mcp_token_arg"] == "token_capture"
    refute Enum.member?(capture["args"], "ping")
    assert capture["stdin"] =~ "\"type\":\"message\""
    assert capture["stdin"] =~ "\"text\":\"ping\""
  end

  test "build_launch_spec assembles the stdio runtime args, env, and MCP flags" do
    workspace = tmp_workspace_path("build_launch_spec")

    session_config =
      %SessionConfig{
        profile_name: "coder",
        provider: "github-copilot",
        model: "gpt-5.4-mini",
        prompt_profile: "coder_default",
        workspace: workspace,
        profile_dir: workspace,
        system_prompt: "You are Prehen coder.",
        session_id: "sess_stdio_build",
        session_dir: "/tmp/prehen_home/agents/coder/sessions"
      }
      |> Map.put(
        :implementation,
        fake_pi_implementation(%{"FAKE_PI_HELP_CONTRACT" => "http_flags"})
      )
      |> Map.put(:mcp_url, "http://127.0.0.1:4010/mcp/v1")
      |> Map.put(:mcp_token, "token_flags")

    assert {:ok, launch} = Stdio.build_launch_spec(session_config)

    assert launch.executable == python_command()
    assert launch.runtime_command == python_command()
    assert launch.cwd == workspace
    assert launch.system_prompt == "You are Prehen coder."
    assert launch.runtime_args == [
             fake_pi_script_path(),
             "run",
             "--stdio-json",
             "--model",
             "github-copilot/gpt-5.4-mini",
             "--session-dir",
             "/tmp/prehen_home/agents/coder/sessions",
             "--session-id",
             "sess_stdio_build",
             "--workspace",
             workspace,
             "--system-prompt",
             "You are Prehen coder.",
             "--mcp-url",
             "http://127.0.0.1:4010/mcp/v1",
             "--mcp-token",
             "token_flags"
           ]

    assert launch.args == launch.runtime_args
    assert launch.env["PREHEN_API_KEY"] == "prehen-local-gateway"
    assert launch.env["PREHEN_BASE_URL"] == llm_gateway_base_url()
    assert launch.env["PREHEN_PROVIDER"] == "github-copilot"
    assert launch.env["PREHEN_MODEL"] == "gpt-5.4-mini"
    assert launch.env["PREHEN_PROMPT_PROFILE"] == "coder_default"
    assert launch.env["PREHEN_WORKSPACE"] == workspace
    assert launch.mcp_contract == {:ok, {:http_flags, %{url_flag: "--mcp-url", token_flag: "--mcp-token"}}}
    assert launch.mcp_status == :configured
  end

  test "build_launch_spec routes route-backed sessions through the local gateway" do
    implementation = %Implementation{
      name: "pi_coding_agent",
      command: "pi",
      args: ["--provider", "stale", "--sandbox", "workspace-write", "--model", "old"],
      env: %{},
      wrapper: Stdio
    }

    session_config =
      %SessionConfig{
        profile_name: "coder",
        implementation: implementation,
        provider: "prehen",
        model: "coder_default",
        prompt_profile: "coder_default",
        workspace: "/tmp/prehen_pi_workspace",
        profile_dir: "/tmp/prehen_pi_workspace",
        system_prompt: "You are Prehen coder.",
        session_id: "sess_route_backed",
        session_dir: "/tmp/prehen_home/agents/coder/sessions"
      }

    assert {:ok, launch} = Stdio.build_launch_spec(session_config)

    assert launch.runtime_args == [
             "run",
             "--stdio-json",
             "--model",
             "prehen/coder_default",
             "--session-dir",
             "/tmp/prehen_home/agents/coder/sessions",
             "--session-id",
             "sess_route_backed",
             "--workspace",
             "/tmp/prehen_pi_workspace",
             "--system-prompt",
             "You are Prehen coder."
           ]

    assert launch.env["PREHEN_PROVIDER"] == "prehen"
    assert launch.env["PREHEN_MODEL"] == "coder_default"
    assert launch.env["PREHEN_BASE_URL"] == llm_gateway_base_url()
    assert launch.env["PREHEN_API_KEY"] == "prehen-local-gateway"
    refute Map.has_key?(launch.env, "OPENAI_BASE_URL")
    refute Map.has_key?(launch.env, "OPENAI_API_KEY")
  end

  test "build_launch_spec injects MCP HTTP env when pi advertises env-based ingestion" do
    workspace = tmp_workspace_path("mcp_http_env")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_HELP_CONTRACT" => "http_env"}),
        mcp_url: "http://127.0.0.1:4020/mcp/v1",
        mcp_token: "token_env"
      )

    assert {:ok, launch} = Stdio.build_launch_spec(session_config)

    assert launch.mcp_status == :configured
    assert launch.env["PREHEN_MCP_URL"] == "http://127.0.0.1:4020/mcp/v1"
    assert launch.env["PREHEN_MCP_TOKEN"] == "token_env"
    refute Enum.member?(launch.runtime_args, "--mcp-url")
    refute Enum.member?(launch.runtime_args, "--mcp-token")
  end

  test "send_message assembles multi-part text input with newline separators" do
    workspace = tmp_workspace_path("multipart_turn")
    capture_path = Path.join(workspace, "launch_capture.json")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_CAPTURE_PATH" => capture_path})
      )

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_multipart_turn",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_multipart_turn",
               parts: [%{type: "text", text: "first"}, %{type: "text", text: "second"}]
             })

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_multipart_turn", "text" => "echo:first\nsecond"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_multipart_turn"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok, capture} = capture_launch(capture_path)
    assert capture["stdin"] =~ "\"text\":\"first\\nsecond\""
  end

  test "includes prior conversation context in the second turn launch" do
    workspace = tmp_workspace_path("conversation_state")
    capture_path = Path.join(workspace, "launch_capture.json")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_CAPTURE_PATH" => capture_path})
      )

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_conversation_state",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_turn_1",
               parts: [%{type: "text", text: "first"}]
             })

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_turn_1", "text" => "echo:first"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_turn_1"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert %{conversation_state: [%{user_text: "first", assistant_text: "echo:first"}]} =
             :sys.get_state(wrapper)

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_turn_2",
               parts: [%{type: "text", text: "second"}]
             })

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_turn_2", "text" => text}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert text =~ "user:first"
    assert text =~ "assistant:echo:first"
    assert text =~ "user:second"

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_turn_2"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok, capture} = capture_launch(capture_path)
    assert capture["stdin"] =~ "user:first"
    assert capture["stdin"] =~ "assistant:echo:first"
    assert capture["stdin"] =~ "user:second"
  end

  test "emits error then completed when cancelling an active run" do
    workspace = tmp_workspace_path("cancel")

    session_config =
      session_config(workspace, implementation: fake_pi_implementation(%{"FAKE_PI_MODE" => "busy"}))

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_cancel",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_cancel",
               parts: [%{type: "text", text: "wait"}]
             })

    assert :ok = Stdio.send_control(wrapper, %{agent_session_id: agent_session_id, command: "stop"})

    assert {:ok,
            %{
              "type" => "session.error",
              "payload" => %{"message_id" => "msg_cancel", "reason" => "cancelled"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_cancel"}
            }} = Stdio.recv_event(wrapper, 1_000)
  end

  test "emits error then completed when the child exits nonzero after the header" do
    workspace = tmp_workspace_path("nonzero_exit")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_MODE" => "nonzero_exit"})
      )

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_nonzero",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_nonzero",
               parts: [%{type: "text", text: "boom"}]
             })

    assert {:ok,
            %{
              "type" => "session.error",
              "payload" => %{"message_id" => "msg_nonzero", "reason" => "exit_status:17"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_nonzero"}
            }} = Stdio.recv_event(wrapper, 1_000)
  end

  test "emits error then completed when the stream becomes malformed after the header" do
    workspace = tmp_workspace_path("malformed")

    session_config =
      session_config(
        workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_MODE" => "malformed_after_header"})
      )

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_malformed",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_malformed",
               parts: [%{type: "text", text: "boom"}]
             })

    assert {:ok,
            %{
              "type" => "session.error",
              "payload" => %{"message_id" => "msg_malformed", "reason" => "contract_failed"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_malformed"}
            }} = Stdio.recv_event(wrapper, 1_000)
  end

  test "fails when output continues after agent_end in the same chunk" do
    workspace = tmp_workspace_path("same_chunk_after_agent_end_invalid")

    session_config =
      session_config(
        workspace,
        implementation:
          fake_pi_implementation(%{"FAKE_PI_MODE" => "same_chunk_after_agent_end_invalid"})
      )

    assert {:ok, wrapper} = Stdio.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             Stdio.open_session(wrapper, %{
               gateway_session_id: "gw_same_chunk",
               provider: "openai",
               model: "gpt-5",
               prompt_profile: "coder_default",
               workspace: workspace
             })

    assert :ok =
             Stdio.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_same_chunk_invalid",
               parts: [%{type: "text", text: "first"}]
             })

    assert {:ok,
            %{
              "type" => "session.output.delta",
              "payload" => %{"message_id" => "msg_same_chunk_invalid", "text" => "echo:first"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.error",
              "payload" => %{"message_id" => "msg_same_chunk_invalid", "reason" => "contract_failed"}
            }} = Stdio.recv_event(wrapper, 1_000)

    assert {:ok,
            %{
              "type" => "session.output.completed",
              "payload" => %{"message_id" => "msg_same_chunk_invalid"}
            }} = Stdio.recv_event(wrapper, 1_000)
  end

  test "support_check accepts pi runs that wait for stdin EOF before emitting output" do
    session_config =
      session_config(tmp_workspace_path("support_check_wait_for_eof"),
        implementation: fake_pi_implementation(%{"FAKE_PI_MODE" => "wait_for_eof_before_header"})
      )

    assert :ok = Stdio.support_check(session_config)
  end

  test "support_check classifies a stream without a valid session header" do
    session_config =
      session_config(
        tmp_workspace_path("invalid_header"),
        implementation: fake_pi_implementation(%{"FAKE_PI_MODE" => "invalid_header"})
      )

    assert {:error, %{reason: :protocol_header_invalid}} = Stdio.support_check(session_config)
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
    |> maybe_put_extra_field(:mcp_url, Keyword.get(opts, :mcp_url))
    |> maybe_put_extra_field(:mcp_token, Keyword.get(opts, :mcp_token))
  end

  defp fake_pi_implementation(extra_env) do
    %Implementation{
      name: "pi_coding_agent",
      command: python_command(),
      args: [fake_pi_script_path(), "--mode", "json"],
      env: Map.merge(%{}, extra_env),
      wrapper: Stdio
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
        "prehen_stdio_#{label}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)

    workspace
  end

  defp maybe_put_extra_field(session_config, _key, nil), do: session_config
  defp maybe_put_extra_field(session_config, key, value), do: Map.put(session_config, key, value)

  defp capture_launch(path) do
    with {:ok, body} <- File.read(path),
         {:ok, payload} <- Jason.decode(body) do
      {:ok, payload}
    end
  end

  defp realpath!(path) do
    path
    |> Path.expand()
    |> String.replace_prefix("/private", "")
  end

  defp llm_gateway_base_url do
    endpoint_config = Application.get_env(:prehen, PrehenWeb.Endpoint, [])
    http = Keyword.get(endpoint_config, :http, [])
    port = Keyword.get(http, :port, 4000)

    "http://127.0.0.1:#{port}/llm/openai/v1"
  end
end
