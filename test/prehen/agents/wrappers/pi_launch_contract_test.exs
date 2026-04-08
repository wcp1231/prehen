defmodule Prehen.Agents.Wrappers.PiLaunchContractTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Transports.Stdio.BindingV1
  alias Prehen.Agents.Wrappers.PiLaunchContract

  test "delegates build to the stdio binding" do
    session_config =
      session_config("/tmp/prehen_workspace",
        provider: "github-copilot",
        model: "gpt-5.4-mini",
        session_id: "sess_123",
        session_dir: "/tmp/prehen_home/agents/coder/sessions",
        system_prompt: "You are Prehen coder."
      )

    assert PiLaunchContract.build(session_config) == BindingV1.build_launch_spec(session_config)
  end

  test "detect_from_help classifies MCP help output" do
    assert {:error, :mcp_contract_unavailable} =
             PiLaunchContract.detect_from_help("pi --help\n--provider\n--model\n")

    assert {:ok, {:http_flags, %{url_flag: "--mcp-url", token_flag: "--mcp-token"}}} =
             PiLaunchContract.detect_from_help("pi --help\n--mcp-url <url>\n--mcp-token <token>\n")

    assert {:ok, {:http_env, %{url_env: "PREHEN_MCP_URL", token_env: "PREHEN_MCP_TOKEN"}}} =
             PiLaunchContract.detect_from_help("pi --help\nPREHEN_MCP_URL\nPREHEN_MCP_TOKEN\n")
  end

  test "detect probes a script-backed wrapper using the launcher prefix" do
    assert {:ok, {:http_flags, %{url_flag: "--mcp-url", token_flag: "--mcp-token"}}} =
             PiLaunchContract.detect(
               python_command(),
               [fake_pi_script_path()],
               %{"FAKE_PI_HELP_CONTRACT" => "http_flags"}
             )
  end

  defp python_command do
    System.find_executable("python3") || "python3"
  end

  defp fake_pi_script_path do
    Path.expand("../../../support/fake_pi_json_agent.py", __DIR__)
  end

  defp session_config(workspace, opts) do
    implementation =
      Keyword.get_lazy(opts, :implementation, fn ->
        %Implementation{
          name: "pi_coding_agent",
          command: "pi",
          args: [],
          env: %{"PI_LOG" => "debug"},
          wrapper: Prehen.Agents.Wrappers.PiCodingAgent
        }
      end)

    system_prompt =
      Keyword.get(opts, :system_prompt) || Keyword.get(opts, :prompt_context) ||
        "You are Prehen coder."

    %SessionConfig{
      profile_name: "coder",
      implementation: implementation,
      provider: Keyword.get(opts, :provider, "openai"),
      model: Keyword.get(opts, :model, "gpt-5"),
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

  defp maybe_put_extra_field(session_config, _key, nil), do: session_config
  defp maybe_put_extra_field(session_config, key, value), do: Map.put(session_config, key, value)
end
