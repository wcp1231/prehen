defmodule Prehen.Agents.Transports.Stdio.BindingV1 do
  @moduledoc false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.RuntimeContract
  alias Prehen.Agents.SessionConfig
  alias Prehen.Config

  @help_timeout_ms 2_000
  @local_gateway_api_key "prehen-local-gateway"

  def build_launch_spec(%SessionConfig{} = session_config) do
    with :ok <- classify_policy(session_config),
         {:ok, provider} <- fetch_required_string(session_config, :provider, :capability_failed),
         {:ok, model} <- fetch_required_string(session_config, :model, :capability_failed),
         {:ok, runtime_model} <- RuntimeContract.runtime_model(session_config),
         {:ok, prompt_profile} <-
           fetch_required_string(session_config, :prompt_profile, :capability_failed),
         {:ok, session_dir} <-
           fetch_required_string(session_config, :session_dir, :capability_failed),
         {:ok, session_id} <- RuntimeContract.session_id(session_config),
         {:ok, workspace} <- workspace_root(session_config),
         :ok <- ensure_workspace(workspace),
         {:ok, system_prompt} <- system_prompt(session_config),
         {:ok, command, args, env} <- implementation_command_spec(session_config) do
      {launcher_prefix, _option_args} = split_pi_launcher_prefix(args)
      mcp_launch = mcp_launch(command, launcher_prefix, env, session_config)

      runtime_launch_args =
        launcher_prefix ++
          [
            "run",
            "--stdio-json",
            "--model",
            runtime_model,
            "--session-dir",
            session_dir,
            "--session-id",
            session_id,
            "--workspace",
            workspace,
            "--system-prompt",
            system_prompt
          ] ++
          mcp_launch.args

      {:ok,
       %{
         executable: command,
         args: runtime_launch_args,
         runtime_command: command,
         runtime_args: runtime_launch_args,
         cwd: workspace,
         system_prompt: system_prompt,
         env:
           env
           |> Map.merge(%{
             "PREHEN_API_KEY" => local_gateway_api_key(),
             "PREHEN_BASE_URL" => local_llm_gateway_base_url(),
             "PREHEN_PROVIDER" => provider,
             "PREHEN_MODEL" => model,
             "PREHEN_PROMPT_PROFILE" => prompt_profile,
             "PREHEN_WORKSPACE" => workspace
           })
           |> Map.merge(mcp_launch.env)
           |> normalize_env(),
         mcp_contract: mcp_launch.contract,
         mcp_status: mcp_launch.status
       }}
    end
  end

  def build_launch_spec(_session_config), do: {:error, :contract_failed}

  def turn_payload(turn_input) when is_binary(turn_input) do
    Jason.encode_to_iodata!(%{
      type: "message",
      text: turn_input
    })
  end

  def turn_input([_ | _] = turns, turn_text) when is_binary(turn_text) do
    history =
      turns
      |> Enum.map(fn turn ->
        [
          "user:",
          Map.get(turn, :user_text, ""),
          "\nassistant:",
          Map.get(turn, :assistant_text, "")
        ]
      end)
      |> Enum.intersperse("\n\n")

    IO.iodata_to_binary([history, "\n\nuser:", turn_text])
  end

  def turn_input(_conversation_state, turn_text) when is_binary(turn_text), do: turn_text

  def launch_for_turn(launch) do
    %{
      command: launch.runtime_command,
      args: launch.runtime_args,
      cwd: launch.cwd,
      env: launch.env
    }
  end

  defp classify_policy(%SessionConfig{} = session_config) do
    case Map.get(session_config, :workspace_policy) do
      %{mode: mode} when is_binary(mode) and mode in ~w(disabled off unmanaged) ->
        {:error, :policy_rejected}

      _ ->
        :ok
    end
  end

  defp fetch_required_string(map, key, error_reason) do
    case normalize_optional_string(Map.get(map, key) || Map.get(map, Atom.to_string(key))) do
      nil -> {:error, error_reason}
      value -> {:ok, value}
    end
  end

  defp workspace_root(session_config) do
    session_config
    |> fixed_workspace()
    |> case do
      nil ->
        {:error, :capability_failed}

      workspace ->
        if Path.type(workspace) == :absolute do
          {:ok, workspace}
        else
          {:error, :capability_failed}
        end
    end
  end

  defp fixed_workspace(session_config) do
    normalize_optional_string(Map.get(session_config, :profile_dir)) ||
      normalize_optional_string(Map.get(session_config, :workspace))
  end

  defp system_prompt(session_config) do
    case normalize_optional_string(
           Map.get(session_config, :system_prompt) || Map.get(session_config, :prompt_context)
         ) do
      nil -> {:error, :capability_failed}
      prompt -> {:ok, prompt}
    end
  end

  defp ensure_workspace(workspace) do
    if Path.type(workspace) == :absolute do
      :ok
    else
      {:error, :capability_failed}
    end
  end

  defp implementation_command_spec(%{implementation: %Implementation{} = implementation}) do
    opts = implementation.opts || %{}
    command = normalize_optional_string(Map.get(opts, :command) || Map.get(opts, "command"))
    args = normalize_args(Map.get(opts, :args) || Map.get(opts, "args"))
    env = normalize_env(Map.get(opts, :env) || Map.get(opts, "env"))

    case command do
      nil -> {:ok, Config.pi_coding_agent_command(), [], env}
      resolved_command -> {:ok, resolved_command, args, env}
    end
  end

  defp implementation_command_spec(%{implementation: implementation})
       when is_map(implementation) do
    command =
      normalize_optional_string(
        Map.get(implementation, :command) || Map.get(implementation, "command")
      )

    args = normalize_args(Map.get(implementation, :args) || Map.get(implementation, "args"))
    env = normalize_env(Map.get(implementation, :env) || Map.get(implementation, "env"))

    case command do
      nil -> {:ok, Config.pi_coding_agent_command(), [], env}
      resolved_command -> {:ok, resolved_command, args, env}
    end
  end

  defp implementation_command_spec(_session_config) do
    {:ok, Config.pi_coding_agent_command(), [], %{}}
  end

  defp mcp_launch(command, launcher_prefix, env, session_config) do
    case detect(command, launcher_prefix, env) do
      {:ok, contract} ->
        apply_mcp_contract(contract, session_config)

      {:error, :mcp_contract_unavailable} = error ->
        %{args: [], env: %{}, contract: error, status: :contract_unavailable}

      {:error, reason} = error ->
        %{args: [], env: %{}, contract: error, status: {:probe_failed, reason}}
    end
  end

  defp apply_mcp_contract(
         {:http_flags, %{url_flag: url_flag, token_flag: token_flag}} = contract,
         session_config
       ) do
    with {:ok, mcp_url} <-
           fetch_required_string(session_config, :mcp_url, :mcp_metadata_unavailable),
         {:ok, mcp_token} <-
           fetch_required_string(session_config, :mcp_token, :mcp_metadata_unavailable) do
      %{
        args: [url_flag, mcp_url, token_flag, mcp_token],
        env: %{},
        contract: {:ok, contract},
        status: :configured
      }
    else
      {:error, :mcp_metadata_unavailable} = error ->
        %{args: [], env: %{}, contract: {:ok, contract}, status: error}
    end
  end

  defp apply_mcp_contract(
         {:http_env, %{url_env: url_env, token_env: token_env}} = contract,
         session_config
       ) do
    with {:ok, mcp_url} <-
           fetch_required_string(session_config, :mcp_url, :mcp_metadata_unavailable),
         {:ok, mcp_token} <-
           fetch_required_string(session_config, :mcp_token, :mcp_metadata_unavailable) do
      %{
        args: [],
        env: %{url_env => mcp_url, token_env => mcp_token},
        contract: {:ok, contract},
        status: :configured
      }
    else
      {:error, :mcp_metadata_unavailable} = error ->
        %{args: [], env: %{}, contract: {:ok, contract}, status: error}
    end
  end

  def detect(command \\ "pi", launcher_prefix \\ [], env \\ %{}) do
    args = normalize_args(launcher_prefix) ++ ["--help"]

    task =
      Task.async(fn ->
        System.cmd(command, args, stderr_to_stdout: true, env: normalize_env(env))
      end)

    Process.unlink(task.pid)

    case Task.yield(task, @help_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} -> detect_from_help(output)
      {:ok, {_output, _status}} -> {:error, :command_help_failed}
      nil -> {:error, :command_help_failed}
    end
  rescue
    _error -> {:error, :command_help_failed}
  catch
    :exit, _reason -> {:error, :command_help_failed}
  end

  def detect_from_help(help) when is_binary(help) do
    cond do
      help =~ "--mcp-url" and help =~ "--mcp-token" ->
        {:ok, {:http_flags, %{url_flag: "--mcp-url", token_flag: "--mcp-token"}}}

      help =~ "PREHEN_MCP_URL" and help =~ "PREHEN_MCP_TOKEN" ->
        {:ok, {:http_env, %{url_env: "PREHEN_MCP_URL", token_env: "PREHEN_MCP_TOKEN"}}}

      true ->
        {:error, :mcp_contract_unavailable}
    end
  end

  defp local_gateway_api_key, do: @local_gateway_api_key

  defp local_llm_gateway_base_url do
    "http://127.0.0.1:#{endpoint_port()}/llm/openai/v1"
  end

  defp endpoint_port do
    endpoint_config = Application.get_env(:prehen, PrehenWeb.Endpoint, [])
    http = Keyword.get(endpoint_config, :http, [])
    Keyword.get(http, :port, 4000)
  end

  defp split_pi_launcher_prefix(args), do: split_pi_launcher_prefix(args, [])

  defp split_pi_launcher_prefix([arg | rest], acc) do
    if pi_launch_contract_arg?(arg) do
      {Enum.reverse(acc), [arg | rest]}
    else
      split_pi_launcher_prefix(rest, [arg | acc])
    end
  end

  defp split_pi_launcher_prefix([], acc), do: {Enum.reverse(acc), []}

  defp pi_launch_contract_arg?(arg) when is_binary(arg) do
    arg == "run" or
      arg in [
        "--mode",
        "--provider",
        "--model",
        "--append-system-prompt",
        "--stdio-json",
        "--session-dir",
        "--session-id",
        "--workspace",
        "--system-prompt",
        "--mcp-url",
        "--mcp-token"
      ] or
      String.starts_with?(arg, "--mode=") or
      String.starts_with?(arg, "--provider=") or
      String.starts_with?(arg, "--model=") or
      String.starts_with?(arg, "--append-system-prompt=") or
      String.starts_with?(arg, "--stdio-json=") or
      String.starts_with?(arg, "--session-dir=") or
      String.starts_with?(arg, "--session-id=") or
      String.starts_with?(arg, "--workspace=") or
      String.starts_with?(arg, "--system-prompt=") or
      String.starts_with?(arg, "--mcp-url=") or
      String.starts_with?(arg, "--mcp-token=")
  end

  defp pi_launch_contract_arg?(_arg), do: false

  defp normalize_args(args) when is_list(args), do: Enum.map(args, &to_string/1)
  defp normalize_args(_args), do: []

  defp normalize_env(env) when is_map(env) do
    Enum.reduce(env, %{}, fn {key, value}, acc ->
      Map.put(acc, to_string(key), to_string(value))
    end)
  end

  defp normalize_env(_env), do: %{}

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_value), do: nil
end
