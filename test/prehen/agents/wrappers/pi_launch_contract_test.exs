defmodule Prehen.Agents.Wrappers.PiLaunchContractTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Wrappers.PiLaunchContract

  test "builds the v1 runtime contract command shape" do
    session_config =
      session_config("/tmp/prehen_workspace",
        provider: "github-copilot",
        model: "gpt-5.4-mini",
        session_id: "sess_123",
        session_dir: "/tmp/prehen_home/agents/coder/sessions",
        system_prompt: "You are Prehen coder."
      )

    assert {:ok, launch} = PiLaunchContract.build(session_config)
    assert launch.cwd == "/tmp/prehen_workspace"
    assert launch.runtime_command == "pi"
    assert launch.system_prompt == "You are Prehen coder."

    assert launch.runtime_args == [
             "run",
             "--stdio-json",
             "--model",
             "github-copilot/gpt-5.4-mini",
             "--session-dir",
             "/tmp/prehen_home/agents/coder/sessions",
             "--session-id",
             "sess_123",
             "--workspace",
             "/tmp/prehen_workspace",
             "--system-prompt",
             "You are Prehen coder."
           ]

    assert launch.args == launch.runtime_args
    assert launch.env["PI_LOG"] == "debug"
    assert launch.env["PREHEN_API_KEY"] == "prehen-local-gateway"
    assert launch.env["PREHEN_BASE_URL"] == llm_gateway_base_url()
    assert launch.env["PREHEN_PROVIDER"] == "github-copilot"
    assert launch.env["PREHEN_MODEL"] == "gpt-5.4-mini"
    assert launch.env["PREHEN_PROMPT_PROFILE"] == "coder_default"
    assert launch.env["PREHEN_WORKSPACE"] == "/tmp/prehen_workspace"
    refute Map.has_key?(launch.env, "OPENAI_BASE_URL")
    refute Map.has_key?(launch.env, "OPENAI_API_KEY")
  end

  test "uses the v1 launch contract while still probing MCP through a launcher prefix" do
    profile_dir = tmp_workspace_path("fixed_profile_workspace")

    session_config =
      %SessionConfig{
        profile_name: "coder",
        provider: "github-copilot",
        model: "gpt-5.4-mini",
        prompt_profile: "coder_default",
        workspace: tmp_workspace_path("ignored_workspace_override"),
        profile_dir: profile_dir,
        system_prompt: "PREHEN GLOBAL\n\nSOUL\n\nAGENTS",
        session_id: "sess_launcher_prefix",
        session_dir: "/tmp/prehen_home/agents/coder/sessions"
      }
      |> Map.put(:implementation, fake_pi_implementation())

    assert {:ok, launch} = PiLaunchContract.build(session_config)
    assert launch.cwd == profile_dir
    assert launch.system_prompt == "PREHEN GLOBAL\n\nSOUL\n\nAGENTS"
    assert launch.runtime_command == python_command()
    assert launch.env["PREHEN_PROVIDER"] == "github-copilot"
    assert launch.env["PREHEN_MODEL"] == "gpt-5.4-mini"
    assert launch.env["PREHEN_API_KEY"] == "prehen-local-gateway"
    assert launch.env["PREHEN_BASE_URL"] == llm_gateway_base_url()
    refute Map.has_key?(launch.env, "PREHEN_PROMPT")
    refute Map.has_key?(launch.env, "OPENAI_BASE_URL")
    refute Map.has_key?(launch.env, "OPENAI_API_KEY")
    assert launch.mcp_status == :contract_unavailable

    expected_launch_args = [
      fake_pi_script_path(),
      "run",
      "--stdio-json",
      "--model",
      "github-copilot/gpt-5.4-mini",
      "--session-dir",
      "/tmp/prehen_home/agents/coder/sessions",
      "--session-id",
      "sess_launcher_prefix",
      "--workspace",
      profile_dir,
      "--system-prompt",
      "PREHEN GLOBAL\n\nSOUL\n\nAGENTS"
    ]

    assert launch.args == expected_launch_args
    assert launch.runtime_args == expected_launch_args
  end

  test "preserves interpreter flags and wrapped script in launcher prefix for runtime launch and MCP probing" do
    workspace = tmp_workspace_path("interpreter_flag_launcher_prefix")

    session_config =
      session_config(workspace,
        implementation:
          fake_pi_implementation(
            %{"FAKE_PI_HELP_CONTRACT" => "http_flags"},
            ["-u", fake_pi_script_path(), "--mode", "json"]
          ),
        mcp_url: "http://127.0.0.1:4040/mcp/v1",
        mcp_token: "token_interpreter_flags"
      )

    assert {:ok, launch} = PiLaunchContract.build(session_config)

    assert launch.runtime_command == python_command()
    assert launch.mcp_status == :configured

    assert launch.runtime_args == [
             "-u",
             fake_pi_script_path(),
             "run",
             "--stdio-json",
             "--model",
             "openai/gpt-5",
             "--session-dir",
             "/tmp/prehen_home/agents/coder/sessions",
             "--session-id",
             "sess_default",
             "--workspace",
             workspace,
             "--system-prompt",
             "You are Prehen coder.",
             "--mcp-url",
             "http://127.0.0.1:4040/mcp/v1",
             "--mcp-token",
             "token_interpreter_flags"
           ]
  end

  test "routes route-backed sessions through the local gateway" do
    implementation = %Implementation{
      name: "pi_coding_agent",
      command: "pi",
      args: ["--provider", "stale", "--sandbox", "workspace-write", "--model", "old"],
      env: %{},
      wrapper: Prehen.Agents.Wrappers.PiCodingAgent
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

    assert {:ok, launch} = PiLaunchContract.build(session_config)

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

  test "injects MCP HTTP flags when pi advertises flag-based ingestion" do
    workspace = tmp_workspace_path("mcp_http_flags")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_HELP_CONTRACT" => "http_flags"}),
        mcp_url: "http://127.0.0.1:4010/mcp/v1",
        mcp_token: "token_flags"
      )

    assert {:ok, launch} = PiLaunchContract.build(session_config)

    assert launch.mcp_status == :configured
    assert launch.runtime_args |> Enum.join(" ") =~ "--mcp-url http://127.0.0.1:4010/mcp/v1"
    assert launch.runtime_args |> Enum.join(" ") =~ "--mcp-token token_flags"
    refute Map.has_key?(launch.env, "PREHEN_MCP_URL")
    refute Map.has_key?(launch.env, "PREHEN_MCP_TOKEN")
  end

  test "injects MCP HTTP env when pi advertises env-based ingestion" do
    workspace = tmp_workspace_path("mcp_http_env")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_HELP_CONTRACT" => "http_env"}),
        mcp_url: "http://127.0.0.1:4020/mcp/v1",
        mcp_token: "token_env"
      )

    assert {:ok, launch} = PiLaunchContract.build(session_config)

    assert launch.mcp_status == :configured
    assert launch.env["PREHEN_MCP_URL"] == "http://127.0.0.1:4020/mcp/v1"
    assert launch.env["PREHEN_MCP_TOKEN"] == "token_env"
    refute Enum.member?(launch.runtime_args, "--mcp-url")
    refute Enum.member?(launch.runtime_args, "--mcp-token")
  end

  test "classifies detected MCP flag contract with missing metadata without partial injection" do
    workspace = tmp_workspace_path("mcp_http_flags_missing_metadata")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_HELP_CONTRACT" => "http_flags"}),
        mcp_url: "http://127.0.0.1:4050/mcp/v1"
      )

    assert {:ok, launch} = PiLaunchContract.build(session_config)

    assert launch.mcp_status == {:error, :mcp_metadata_unavailable}
    assert launch.mcp_contract == {:ok, {:http_flags, %{url_flag: "--mcp-url", token_flag: "--mcp-token"}}}
    refute Enum.member?(launch.runtime_args, "--mcp-url")
    refute Enum.member?(launch.runtime_args, "--mcp-token")
    refute Map.has_key?(launch.env, "PREHEN_MCP_URL")
    refute Map.has_key?(launch.env, "PREHEN_MCP_TOKEN")
  end

  test "classifies an unavailable MCP contract without injecting metadata" do
    workspace = tmp_workspace_path("mcp_contract_unavailable")

    session_config =
      session_config(workspace,
        implementation: fake_pi_implementation(%{"FAKE_PI_HELP_CONTRACT" => "none"}),
        mcp_url: "http://127.0.0.1:4030/mcp/v1",
        mcp_token: "token_none"
      )

    assert {:ok, launch} = PiLaunchContract.build(session_config)

    assert launch.mcp_status == :contract_unavailable
    assert launch.mcp_contract == {:error, :mcp_contract_unavailable}
    refute Enum.member?(launch.runtime_args, "--mcp-url")
    refute Enum.member?(launch.runtime_args, "--mcp-token")
    refute Map.has_key?(launch.env, "PREHEN_MCP_URL")
    refute Map.has_key?(launch.env, "PREHEN_MCP_TOKEN")
  end

  test "returns a classified error when pi help exposes no MCP flags or env contract" do
    help = "pi --help\n--provider\n--model\n"

    assert {:error, :mcp_contract_unavailable} = PiLaunchContract.detect_from_help(help)
  end

  test "detects HTTP flag style when present" do
    help = "pi --help\n--mcp-url <url>\n--mcp-token <token>\n"

    assert {:ok, {:http_flags, %{url_flag: "--mcp-url", token_flag: "--mcp-token"}}} =
             PiLaunchContract.detect_from_help(help)
  end

  test "detects HTTP env style when present" do
    help = "pi --help\nPREHEN_MCP_URL\nPREHEN_MCP_TOKEN\n"

    assert {:ok, {:http_env, %{url_env: "PREHEN_MCP_URL", token_env: "PREHEN_MCP_TOKEN"}}} =
             PiLaunchContract.detect_from_help(help)
  end

  test "probes a script-backed wrapper using the launcher prefix" do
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

  defp tmp_workspace_path(label) do
    workspace =
      Path.join(
        System.tmp_dir!(),
        "prehen_pi_launch_contract_#{label}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)

    workspace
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
      session_dir:
        Keyword.get(opts, :session_dir, "/tmp/prehen_home/agents/coder/sessions")
    }
    |> maybe_put_extra_field(:mcp_url, Keyword.get(opts, :mcp_url))
    |> maybe_put_extra_field(:mcp_token, Keyword.get(opts, :mcp_token))
  end

  defp fake_pi_implementation(extra_env \\ %{}, args \\ [fake_pi_script_path(), "--mode", "json"]) do
    %Implementation{
      name: "pi_coding_agent",
      command: python_command(),
      args: args,
      env: Map.merge(%{}, extra_env),
      wrapper: Prehen.Agents.Wrappers.PiCodingAgent
    }
  end

  defp maybe_put_extra_field(session_config, _key, nil), do: session_config
  defp maybe_put_extra_field(session_config, key, value), do: Map.put(session_config, key, value)

  defp llm_gateway_base_url do
    endpoint_config = Application.get_env(:prehen, PrehenWeb.Endpoint, [])
    http = Keyword.get(endpoint_config, :http, [])
    port = Keyword.get(http, :port, 4000)

    "http://127.0.0.1:#{port}/llm/openai/v1"
  end
end
