defmodule Prehen.Agents.Wrappers.PiLaunchContract do
  @moduledoc false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.SessionConfig
  alias Prehen.Config

  @help_timeout_ms 2_000
  @shell_command System.find_executable("sh") || "/bin/sh"
  @rejected_workspace_policy_modes ~w(disabled off unmanaged)
  @local_gateway_provider "openai"
  @local_gateway_api_key "prehen-local-gateway"

  def build(%SessionConfig{} = session_config) do
    with :ok <- classify_policy(session_config),
         {:ok, provider} <- fetch_required_string(session_config, :provider, :capability_failed),
         {:ok, model} <- fetch_required_string(session_config, :model, :capability_failed),
         {:ok, prompt_profile} <-
           fetch_required_string(session_config, :prompt_profile, :capability_failed),
         {:ok, workspace} <- workspace_root(session_config),
         :ok <- ensure_workspace(workspace),
         {:ok, system_prompt} <- system_prompt(session_config),
         {:ok, command, args, env} <- implementation_command_spec(session_config) do
      gateway_launch = gateway_launch(provider, model)
      {launcher_prefix, _option_args} = split_pi_launcher_prefix(args)
      mcp_launch = mcp_launch(command, launcher_prefix, env, session_config)
      runtime_launch_args =
        normalize_pi_launch_args(
          args,
          gateway_launch.runtime_provider,
          gateway_launch.runtime_model
        ) ++
          ["--append-system-prompt", system_prompt] ++
          mcp_launch.args

      {runtime_command, runtime_args} = runtime_command(command, runtime_launch_args, workspace)

      {:ok,
       %{
         executable: command,
         args: runtime_launch_args,
         runtime_command: runtime_command,
         runtime_args: runtime_args,
         cwd: workspace,
         system_prompt: system_prompt,
         env:
           env
           |> Map.merge(gateway_launch.env)
           |> Map.merge(mcp_launch.env)
           |> Map.merge(%{
             "PREHEN_PROVIDER" => provider,
             "PREHEN_MODEL" => model,
             "PREHEN_PROMPT_PROFILE" => prompt_profile,
             "PREHEN_WORKSPACE" => workspace
           })
           |> normalize_env(),
         mcp_contract: mcp_launch.contract,
         mcp_status: mcp_launch.status
       }}
    end
  end

  def build(_session_config), do: {:error, :contract_failed}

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
      help =~ "--mcp-url" and help =~ "--mcp-bearer-token" ->
        {:ok, {:http_flags, %{url_flag: "--mcp-url", token_flag: "--mcp-bearer-token"}}}

      help =~ "PREHEN_MCP_URL" and help =~ "PREHEN_MCP_TOKEN" ->
        {:ok, {:http_env, %{url_env: "PREHEN_MCP_URL", token_env: "PREHEN_MCP_TOKEN"}}}

      true ->
        {:error, :mcp_contract_unavailable}
    end
  end

  defp implementation_command_spec(%{implementation: %Implementation{} = implementation}) do
    command = normalize_optional_string(implementation.command)
    args = normalize_args(implementation.args)

    case command do
      nil -> {:error, :launch_failed}
      resolved_command -> {:ok, resolved_command, args, normalize_env(implementation.env)}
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

  defp runtime_command(command, args, workspace) do
    {@shell_command,
     ["-lc", "cd \"$1\" && shift && exec \"$@\"", "prehen-pi", workspace, command | args]}
  end

  defp gateway_launch(provider, model) do
    %{
      runtime_provider: @local_gateway_provider,
      runtime_model: gateway_model(provider, model),
      env: %{
        "OPENAI_BASE_URL" => local_llm_gateway_base_url(),
        "OPENAI_API_KEY" => @local_gateway_api_key,
        "PREHEN_OPENAI_PROTOCOL" => "responses"
      }
    }
  end

  defp gateway_model("prehen", <<"prehen/", _::binary>> = model), do: model

  defp gateway_model("prehen", model) when is_binary(model), do: "prehen/" <> model

  defp gateway_model(provider, model) when is_binary(provider) and is_binary(model) do
    if String.starts_with?(model, provider <> "/") do
      model
    else
      provider <> "/" <> model
    end
  end

  defp local_llm_gateway_base_url, do: "http://127.0.0.1:#{endpoint_port()}/llm/openai/v1"

  defp endpoint_port do
    endpoint_config = Application.get_env(:prehen, PrehenWeb.Endpoint, [])
    http = Keyword.get(endpoint_config, :http, [])
    Keyword.get(http, :port, 4000)
  end

  defp normalize_pi_launch_args(args, provider, model) do
    {prefix, option_args} = split_pi_launcher_prefix(List.wrap(args))

    prefix ++
      ["--mode", "json", "--provider", provider, "--model", model] ++
      strip_pi_launch_overrides(option_args)
  end

  defp split_pi_launcher_prefix(args), do: split_pi_launcher_prefix(args, [])

  defp split_pi_launcher_prefix([arg | rest], acc) do
    if String.starts_with?(arg, "-") do
      {Enum.reverse(acc), [arg | rest]}
    else
      split_pi_launcher_prefix(rest, [arg | acc])
    end
  end

  defp split_pi_launcher_prefix([], acc), do: {Enum.reverse(acc), []}

  defp strip_pi_launch_overrides(args), do: strip_pi_launch_overrides(args, [])

  defp strip_pi_launch_overrides(["--mode", _value | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides(["--provider", _value | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides(["--model", _value | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides(["--append-system-prompt", _value | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides(["--mcp-url", _value | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides(["--mcp-bearer-token", _value | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides([<<"--mode=", _value::binary>> | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides([<<"--provider=", _value::binary>> | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides([<<"--model=", _value::binary>> | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides([<<"--append-system-prompt=", _value::binary>> | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides([<<"--mcp-url=", _value::binary>> | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides([<<"--mcp-bearer-token=", _value::binary>> | rest], acc),
    do: strip_pi_launch_overrides(rest, acc)

  defp strip_pi_launch_overrides([arg | rest], acc),
    do: strip_pi_launch_overrides(rest, [arg | acc])

  defp strip_pi_launch_overrides([], acc), do: Enum.reverse(acc)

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

  defp classify_policy(session_config) do
    mode =
      session_config
      |> Map.get(:workspace_policy, %{})
      |> workspace_policy_mode()

    if mode in @rejected_workspace_policy_modes do
      {:error, :policy_rejected}
    else
      :ok
    end
  end

  defp workspace_policy_mode(policy) when is_map(policy) do
    normalize_optional_string(Map.get(policy, :mode) || Map.get(policy, "mode"))
  end

  defp workspace_policy_mode(_policy), do: nil

  defp fetch_required_string(map, key, error_reason) do
    case normalize_optional_string(Map.get(map, key) || Map.get(map, Atom.to_string(key))) do
      nil -> {:error, error_reason}
      value -> {:ok, value}
    end
  end

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_value), do: nil

  defp normalize_args(args) when is_list(args), do: Enum.map(args, &to_string/1)
  defp normalize_args(_args), do: []

  defp normalize_env(env) when is_map(env) do
    Map.new(env, fn {key, value} -> {to_string(key), to_string(value)} end)
  end

  defp normalize_env(_env), do: %{}

  defp ensure_workspace(workspace) when is_binary(workspace) do
    case File.mkdir_p(workspace) do
      :ok -> :ok
      {:error, _reason} -> {:error, :capability_failed}
    end
  end
end
