defmodule Prehen.TestSupport.BuiltinAgentFixture do
  use GenServer

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Profile
  alias Prehen.Agents.Registry
  alias Prehen.Agents.Wrapper

  @behaviour Wrapper

  def profile(name \\ "coder", opts \\ []) do
    label = Keyword.get(opts, :label, humanize(name))
    prompt_profile = Keyword.get(opts, :prompt_profile, "#{name}_default")

    %Profile{
      name: name,
      label: label,
      description: Keyword.get(opts, :description, default_description(name)),
      implementation: %{
        name: Keyword.get(opts, :implementation, "builtin_agent"),
        opts: Keyword.get(opts, :implementation_opts, %{})
      },
      default_provider: Keyword.get(opts, :default_provider, "openai"),
      default_model: Keyword.get(opts, :default_model, "gpt-5"),
      prompt_profile: prompt_profile,
      workspace_policy: Keyword.get(opts, :workspace_policy, %{mode: "scoped"})
    }
  end

  def implementation(_name \\ "coder", env \\ %{}, opts \\ []) do
    %Implementation{
      name: Keyword.get(opts, :name, "builtin_agent"),
      module: Keyword.get(opts, :module, Keyword.get(opts, :wrapper, __MODULE__)),
      opts: Keyword.get(opts, :opts, %{env: normalize_env(env)})
    }
  end

  def registry_state(
        profile_or_profiles \\ "coder",
        env_or_implementations \\ %{},
        supported_names \\ nil
      )

  def registry_state(profile_name, env, nil) when is_binary(profile_name) and is_map(env) do
    profile = profile(profile_name)
    implementation = implementation(profile_name, env)
    registry_state([profile], [implementation])
  end

  def registry_state(profiles, implementations, supported_names)
      when is_list(profiles) and is_list(implementations) do
    supported_names = supported_names || Enum.map(profiles, & &1.name)
    supported_profiles = Enum.filter(profiles, &(&1.name in supported_names))
    implementations = ensure_builtin_agent_implementation(implementations)

    %{
      ordered: profiles,
      by_name: Map.new(profiles, fn %Profile{name: name} = profile -> {name, profile} end),
      supported_ordered: supported_profiles,
      supported_by_name:
        Map.new(supported_profiles, fn %Profile{name: name} = profile -> {name, profile} end),
      implementations_ordered: implementations,
      implementations_by_name:
        Map.new(implementations, fn %Implementation{name: name} = implementation ->
          {name, implementation}
        end)
    }
  end

  def replace_registry!(state) when is_map(state) do
    registry_pid = Process.whereis(Registry)
    original = :sys.get_state(registry_pid)
    :sys.replace_state(registry_pid, fn _ -> state end)
    original
  end

  def restore_registry!(original_state) do
    registry_pid = Process.whereis(Registry)
    :sys.replace_state(registry_pid, fn _ -> original_state end)
  end

  defp ensure_builtin_agent_implementation(implementations) do
    if Enum.any?(implementations, &(&1.name == "builtin_agent")) do
      implementations
    else
      [implementation("coder", %{}, name: "builtin_agent") | implementations]
    end
  end

  def workspace!(label \\ "workspace") do
    path =
      Path.join(
        System.tmp_dir!(),
        "prehen_agent_fixture_#{sanitize(label)}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    path
  end

  defp normalize_env(env) when is_map(env),
    do: Map.new(env, fn {key, value} -> {to_string(key), to_string(value)} end)

  defp humanize(name) do
    name
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp default_description("coder"), do: "General coding profile"
  defp default_description(name), do: "#{name} profile"

  defp sanitize(label) do
    label
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "_")
  end

  @impl Wrapper
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl Wrapper
  def open_session(wrapper, attrs), do: GenServer.call(wrapper, {:open_session, attrs})

  @impl Wrapper
  def send_message(wrapper, attrs), do: GenServer.call(wrapper, {:send_message, attrs})

  @impl Wrapper
  def send_control(_wrapper, _attrs), do: :ok

  @impl Wrapper
  def recv_event(wrapper, timeout), do: GenServer.call(wrapper, {:recv_event, timeout}, timeout + 50)

  @impl Wrapper
  def support_check(_session_config), do: :ok

  @impl Wrapper
  def stop(wrapper), do: GenServer.stop(wrapper)

  @impl true
  def init(_opts) do
    {:ok,
     %{
       open?: false,
       agent_session_id: nil,
       pending_events: :queue.new()
     }}
  end

  @impl true
  def handle_call({:open_session, _attrs}, _from, %{open?: true} = state) do
    {:reply, {:error, :session_already_open}, state}
  end

  def handle_call({:open_session, _attrs}, _from, state) do
    agent_session_id = "agent_#{System.unique_integer([:positive])}"

    {:reply, {:ok, %{agent_session_id: agent_session_id}},
     %{state | open?: true, agent_session_id: agent_session_id}}
  end

  def handle_call({:send_message, _attrs}, _from, %{open?: false} = state) do
    {:reply, {:error, :session_not_open}, state}
  end

  def handle_call({:send_message, attrs}, _from, state) do
    message_id = Map.get(attrs, :message_id) || Map.get(attrs, "message_id") || "msg"
    text = extract_text(Map.get(attrs, :parts) || Map.get(attrs, "parts") || [])

    queue =
      :queue.in(
        %{
          "type" => "session.output.completed",
          "payload" => %{"message_id" => message_id}
        },
        :queue.in(
          %{
            "type" => "session.output.delta",
            "payload" => %{"message_id" => message_id, "text" => "echo:#{text}"}
          },
          state.pending_events
        )
      )

    {:reply, :ok, %{state | pending_events: queue}}
  end

  def handle_call({:recv_event, timeout}, _from, state) do
    case :queue.out(state.pending_events) do
      {{:value, event}, rest} ->
        {:reply, {:ok, event}, %{state | pending_events: rest}}

      {:empty, _queue} ->
        Process.sleep(min(timeout, 10))
        {:reply, {:error, :timeout}, state}
    end
  end

  defp extract_text(parts) when is_list(parts) do
    parts
    |> Enum.find_value("", fn part ->
      part_map = if is_map(part), do: part, else: %{}
      text = Map.get(part_map, :text) || Map.get(part_map, "text")
      if is_binary(text), do: text, else: nil
    end)
  end

  defp extract_text(_parts), do: ""
end
