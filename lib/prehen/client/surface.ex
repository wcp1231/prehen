defmodule Prehen.Client.Surface do
  @moduledoc """
  统一客户端接入层（Client Surface）。

  中文：
  - 为 CLI/Web/Native 提供统一 contract（创建会话、提交消息、状态、停止、订阅事件）。
  - 统一错误/超时结构，减少不同客户端的行为分歧。
  - `run/2` 作为 CLI 兼容入口，内部复用统一会话 API。

  English:
  - Unified client contract for CLI/Web/Native.
  - Standardizes session APIs (create/submit/status/stop/subscribe).
  - Normalizes timeout and error shapes across clients.
  - `run/2` keeps CLI compatibility while reusing the unified session APIs.
  """

  alias Prehen.Agent.EventBridge
  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Profile
  alias Prehen.Agents.SessionConfig
  alias Prehen.Config
  alias Prehen.Gateway.Router
  alias Prehen.Gateway.SessionRegistry
  alias Prehen.Gateway.SessionWorker
  alias Prehen.Tools.Names
  alias Prehen.ProfileEnvironment
  alias Prehen.PromptBuilder
  alias Prehen.VFS.MountTable

  @doc """
  创建会话并返回客户端需要的最小标识信息。
  Create a session and return minimal client-facing identifiers.
  """
  @spec create_session(keyword()) :: {:ok, map()} | {:error, map()}
  def create_session(opts \\ []) do
    config = Config.load(opts)

    with {:ok, profile} <- resolve_profile_snapshot(config, opts),
         {:ok, session_config} <- resolve_session_config(profile, config, opts),
         {:ok, session} <- SessionWorker.start_session(session_config, opts) do
      {:ok,
       %{
         session_id: session.gateway_session_id,
         agent: session_config.profile_name
       }}
    else
      {:error, reason} ->
        {:error, error_payload(:session_create_failed, reason)}
    end
  end

  @doc """
  提交一条用户消息（prompt/steering/follow_up）并返回统一回执。
  Submit one message (`prompt/steering/follow_up`) with a unified ack payload.
  """
  @spec submit_message(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def submit_message(session_id, text, opts \\ [])
      when is_binary(session_id) and is_binary(text) do
    kind = normalize_kind(Keyword.get(opts, :kind, :prompt))
    request_id = Keyword.get(opts, :request_id, gen_id("request"))
    run_id = Keyword.get(opts, :run_id, request_id)

    with {:ok, worker_pid} <- SessionRegistry.fetch_worker(session_id),
         :ok <-
           SessionWorker.submit_message(worker_pid, %{
             kind: kind,
             role: "user",
             message_id: request_id,
             parts: [%{type: "text", text: text}],
             metadata: %{run_id: run_id}
           }) do
      {:ok,
       %{
         status: :accepted,
         kind: kind,
         queued: true,
         session_id: session_id,
         request_id: request_id,
         run_id: run_id
       }}
    else
      {:error, reason} ->
        {:error, error_payload(:submit_failed, reason)}
    end
  end

  @spec session_status(String.t()) :: {:ok, map()} | {:error, map()}
  def session_status(session_id) when is_binary(session_id) do
    case SessionRegistry.fetch(session_id) do
      {:ok, status} ->
        sanitized =
          status
          |> Enum.reject(fn
            {:worker_pid, _value} -> true
            {_key, value} -> is_pid(value)
          end)
          |> Map.new()
          |> Map.put(:session_id, session_id)

        {:ok, sanitized}

      {:error, reason} ->
        {:error, error_payload(:session_status_failed, reason)}
    end
  end

  @spec stop_session(String.t()) :: :ok | {:error, map()}
  def stop_session(session_id) when is_binary(session_id) do
    with {:ok, worker_pid} <- SessionRegistry.fetch_worker(session_id),
         :ok <-
           DynamicSupervisor.terminate_child(Prehen.Gateway.SessionWorkerSupervisor, worker_pid) do
      :ok
    else
      {:error, :not_found} ->
        case SessionRegistry.fetch(session_id) do
          {:ok, %{status: status}} when status in [:stopped, :crashed] ->
            :ok

          _ ->
            {:error, error_payload(:session_stop_failed, :not_found)}
        end

      {:error, reason} ->
        {:error, error_payload(:session_stop_failed, reason)}
    end
  end

  @doc """
  兼容 CLI 的一站式运行入口（内部创建会话并执行）。
  One-shot execution helper for CLI compatibility (creates session internally).
  """
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def run(task, opts \\ []) when is_binary(task) and is_list(opts) do
    config = Config.load(opts)
    timeout = Keyword.get(opts, :timeout_ms, config[:timeout_ms])
    request_id = gen_id("request")

    try do
      with {:ok, session} <- start_or_attach_gateway_session(opts),
           {:ok, response, matched_event} <-
             submit_and_await_gateway_answer(session.session_id, task, request_id, timeout),
           {:ok, trace} <- Prehen.Trace.for_session(session.session_id) do
        trace = ensure_trace_contains_event(trace, matched_event, request_id, session.session_id)

        {:ok,
         %{
           status: :ok,
           answer: extract_event_text(matched_event),
           trace: trace,
           session_id: session.session_id,
           request_id: response.request_id,
           queued: response.queued
         }}
      else
        {:error, reason} ->
          {:error, error_payload(:runtime_failed, reason)}
      end
    after
      maybe_stop_gateway_session_if_owned(opts)
    end
  end

  defp submit_and_await_gateway_answer(session_id, task, request_id, timeout_ms) do
    topic = "session:#{session_id}"
    :ok = Phoenix.PubSub.subscribe(Prehen.PubSub, topic)

    try do
      with {:ok, response} <- submit_message(session_id, task, request_id: request_id),
           {:ok, event} <- await_gateway_answer(request_id, timeout_ms) do
        {:ok, response, event}
      end
    after
      Phoenix.PubSub.unsubscribe(Prehen.PubSub, topic)
    end
  end

  defp start_or_attach_gateway_session(opts) do
    case opts |> Keyword.get(:session_id) |> normalize_session_id() do
      nil ->
        with {:ok, %{session_id: session_id}} <- create_session(opts) do
          Process.put(:prehen_gateway_session_owned, session_id)
          {:ok, %{session_id: session_id}}
        end

      session_id ->
        case SessionRegistry.fetch_worker(session_id) do
          {:ok, _worker_pid} -> {:ok, %{session_id: session_id}}
          {:error, _reason} -> {:error, {:gateway_session_not_found, session_id}}
        end
    end
  end

  defp await_gateway_answer(request_id, timeout_ms) do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    await_gateway_answer(request_id, deadline_ms, timeout_ms)
  end

  defp await_gateway_answer(request_id, deadline_ms, _timeout_ms) do
    remaining_ms = max(deadline_ms - System.monotonic_time(:millisecond), 0)

    receive do
      {:gateway_event, event} ->
        if matching_output_delta?(event, request_id) do
          {:ok, event}
        else
          await_gateway_answer(request_id, deadline_ms, remaining_ms)
        end
    after
      remaining_ms -> {:error, :timeout}
    end
  end

  defp matching_output_delta?(%{type: "session.output.delta", payload: payload}, request_id)
       when is_map(payload) do
    Map.get(payload, :message_id) == request_id || Map.get(payload, "message_id") == request_id
  end

  defp matching_output_delta?(
         %{"type" => "session.output.delta", "payload" => payload},
         request_id
       )
       when is_map(payload) do
    Map.get(payload, :message_id) == request_id || Map.get(payload, "message_id") == request_id
  end

  defp matching_output_delta?(_event, _request_id), do: false

  defp ensure_trace_contains_event(trace, event, request_id, session_id) do
    present? =
      Enum.any?(trace, fn
        %{type: "session.output.delta", message_id: ^request_id} -> true
        %{"type" => "session.output.delta", "message_id" => ^request_id} -> true
        _ -> false
      end)

    if present? do
      trace
    else
      payload =
        event_payload(event)
        |> Map.put_new(:session_id, session_id)
        |> Map.put_new(:gateway_session_id, session_id)

      trace ++ [EventBridge.project("session.output.delta", payload, source: "prehen.gateway")]
    end
  end

  defp event_payload(%{payload: payload}) when is_map(payload), do: payload
  defp event_payload(%{"payload" => payload}) when is_map(payload), do: payload
  defp event_payload(_), do: %{}

  defp extract_event_text(%{payload: payload}) when is_map(payload) do
    Map.get(payload, :text) || Map.get(payload, "text") || ""
  end

  defp extract_event_text(%{"payload" => payload}) when is_map(payload) do
    Map.get(payload, :text) || Map.get(payload, "text") || ""
  end

  defp extract_event_text(_), do: ""

  defp maybe_stop_gateway_session_if_owned(opts) do
    session_id = Process.delete(:prehen_gateway_session_owned)

    cond do
      not is_binary(session_id) ->
        :ok

      Keyword.has_key?(opts, :session_id) ->
        :ok

      true ->
        stop_session(session_id)
        :ok
    end
  end

  defp normalize_kind(:prompt), do: :prompt
  defp normalize_kind(:steering), do: :steering
  defp normalize_kind(:steer), do: :steering
  defp normalize_kind(:follow_up), do: :follow_up
  defp normalize_kind(_), do: :prompt

  defp normalize_session_id(nil), do: nil

  defp normalize_session_id(session_id) when is_binary(session_id) do
    trimmed = String.trim(session_id)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_session_id(session_id), do: to_string(session_id)

  defp resolve_session_config(%Profile{} = profile, config, opts) do
    llm_catalog = Map.get(config, :llm_catalog)

    with :ok <- reject_workspace_override(opts),
         {:ok, profile_environment} <-
           ProfileEnvironment.load(profile, prehen_home: Keyword.get(opts, :prehen_home)),
         {:ok, implementation} <- implementation_from_profile(profile),
         {:ok, %SessionConfig{} = base_session_config} <-
           Config.resolve_session_config(
             %{
               agent_profiles: [profile],
               agent_implementations: [implementation],
               llm_catalog: llm_catalog,
               llm_catalog_status:
                 normalize_llm_catalog_status(Map.get(config, :llm_catalog_status), llm_catalog)
             },
             opts
           ),
         {:ok, mount_table} <- build_mount_table(profile, profile_environment, config) do
      system_prompt =
        PromptBuilder.build(
          profile_environment,
          %{
            profile_name: profile.name,
            provider: base_session_config.provider,
            model: base_session_config.model
          },
          default_capabilities()
        )

      {:ok,
       %SessionConfig{
         base_session_config
         | workspace_policy: profile.workspace_policy,
           mount_table: mount_table,
           cwd: mount_table.cwd,
           home: mount_table.home,
           tmp_dir: mount_table.tmp_dir,
           workspace: profile_environment.workspace_dir,
           profile_dir: profile_environment.profile_dir,
           system_prompt: system_prompt
       }}
    end
  end

  defp resolve_profile_snapshot(config, opts) when is_map(config) do
    with {:ok, live_profile} <- Router.select_agent(opts) do
      {:ok,
       merge_profile_override(live_profile, config_profile_override(config, live_profile.name))}
    end
  end

  defp config_profile_override(config, profile_name)
       when is_map(config) and is_binary(profile_name) do
    config
    |> Map.get(:agent_profiles, [])
    |> Enum.find(fn
      %Profile{name: ^profile_name} -> true
      _profile -> false
    end)
  end

  defp merge_profile_override(%Profile{} = live_profile, nil), do: live_profile

  defp merge_profile_override(%Profile{} = live_profile, %Profile{} = override) do
    %Profile{
      live_profile
      | label: override.label || live_profile.label,
        description: override.description || live_profile.description,
        implementation: override.implementation || live_profile.implementation,
        default_llm: override.default_llm || live_profile.default_llm,
        default_provider: override.default_provider || live_profile.default_provider,
        default_model: override.default_model || live_profile.default_model,
        prompt_profile: override.prompt_profile || live_profile.prompt_profile,
        workspace_policy: override.workspace_policy || live_profile.workspace_policy,
        command: normalize_override_command(override.command, live_profile.command),
        args: normalize_override_args(override.command, override.args, live_profile.args),
        env: normalize_override_env(override.command, override.env, live_profile.env),
        transport: normalize_override_transport(override, live_profile.transport),
        wrapper: override.wrapper || live_profile.wrapper,
        metadata: Map.merge(live_profile.metadata || %{}, override.metadata || %{})
    }
  end

  defp reject_workspace_override(opts) do
    case normalize_optional_string(Keyword.get(opts, :workspace)) do
      nil -> :ok
      _workspace -> {:error, :workspace_override_not_supported}
    end
  end

  defp implementation_from_profile(%Profile{} = profile) do
    with {:ok, wrapper} <- normalize_wrapper(profile.wrapper),
         {:ok, command, args} <- normalize_implementation_command(profile) do
      {:ok,
       %Implementation{
         name: profile.implementation || profile.name,
         transport: profile.transport || :stdio,
         command: command,
         args: args,
         env: normalize_env(profile.env),
         opts: %{},
         wrapper: wrapper
       }}
    end
  end

  defp normalize_implementation_command(%Profile{transport: :nif}), do: {:ok, nil, []}

  defp normalize_implementation_command(profile), do: normalize_command(profile)

  defp normalize_command(%Profile{command: [command | args]})
       when is_binary(command) and command != "" do
    {:ok, command, Enum.map(args, &to_string/1)}
  end

  defp normalize_command(%Profile{command: command, args: args})
       when is_binary(command) and command != "" do
    {:ok, command, Enum.map(args || [], &to_string/1)}
  end

  defp normalize_command(_profile), do: {:error, :missing_command}

  defp normalize_wrapper(wrapper) when is_atom(wrapper), do: {:ok, wrapper}
  defp normalize_wrapper(_wrapper), do: {:error, :missing_wrapper}

  defp normalize_env(env) when is_map(env), do: env
  defp normalize_env(_env), do: %{}

  defp normalize_override_command(command, _fallback) when is_binary(command), do: command

  defp normalize_override_command([command | _rest] = argv, _fallback) when is_binary(command),
    do: argv

  defp normalize_override_command(_command, fallback), do: fallback

  defp normalize_override_args(command, args, _fallback)
       when (is_binary(command) or is_list(command)) and is_list(args),
       do: args

  defp normalize_override_args(_command, _args, fallback), do: fallback

  defp normalize_override_env(command, env, _fallback)
       when (is_binary(command) or is_list(command)) and is_map(env),
       do: env

  defp normalize_override_env(_command, _env, fallback), do: fallback

  defp normalize_override_transport(%Profile{transport: nil}, fallback), do: fallback

  defp normalize_override_transport(%Profile{transport: :stdio, command: nil}, fallback),
    do: fallback

  defp normalize_override_transport(%Profile{transport: transport}, _fallback), do: transport

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_value), do: nil

  defp build_mount_table(%Profile{} = profile, profile_environment, config) when is_map(config) do
    profile_mounts = Profile.mounts(profile)
    global_mounts = Map.get(config, :mounts, %{})

    MountTable.build(
      %{
        id: Profile.id(profile),
        workspace_dir: profile_environment.workspace_dir,
        mounts: profile_mounts
      },
      global_mounts
    )
  end

  defp default_capabilities do
    %{skills: mcp_capabilities()}
  end

  defp mcp_capabilities do
    Names.all()
  end

  defp normalize_llm_catalog_status(status, _llm_catalog)
       when status in [:valid, :invalid, :absent],
       do: status

  defp normalize_llm_catalog_status(_status, llm_catalog) when not is_nil(llm_catalog), do: :valid
  defp normalize_llm_catalog_status(_status, _llm_catalog), do: :absent

  defp error_payload(type, reason) do
    %{
      status: :error,
      type: type,
      reason: reason,
      message: inspect(reason),
      at_ms: System.system_time(:millisecond)
    }
  end

  defp gen_id(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
end
