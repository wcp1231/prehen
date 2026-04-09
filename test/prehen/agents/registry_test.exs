defmodule Prehen.Agents.RegistryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Prehen.Agents.Registry
  alias Prehen.Agents.Implementations

  defmodule CapturingWrapper do
    use GenServer

    alias Prehen.Agents.Wrapper

    @behaviour Wrapper

    @impl Wrapper
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl Wrapper
    def open_session(wrapper, attrs), do: GenServer.call(wrapper, {:open_session, attrs})

    @impl Wrapper
    def send_message(wrapper, attrs), do: GenServer.call(wrapper, {:send_message, attrs})

    @impl Wrapper
    def send_control(wrapper, attrs), do: GenServer.call(wrapper, {:send_control, attrs})

    @impl Wrapper
    def recv_event(wrapper, timeout), do: GenServer.call(wrapper, {:recv_event, timeout})

    @impl Wrapper
    def support_check(session_config) do
      if pid = Process.get(:registry_test_pid) do
        send(pid, {:registry_support_check_session_config, session_config})
      end

      :ok
    end

    @impl Wrapper
    def stop(wrapper), do: GenServer.stop(wrapper)

    @impl true
    def init(opts), do: {:ok, Keyword.get(opts, :session_config)}

    @impl true
    def handle_call(_message, _from, state), do: {:reply, :ok, state}
  end

  defmodule TransportUnavailableWrapper do
    use GenServer

    alias Prehen.Agents.Wrapper

    @behaviour Wrapper

    @impl Wrapper
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl Wrapper
    def open_session(wrapper, attrs), do: GenServer.call(wrapper, {:open_session, attrs})

    @impl Wrapper
    def send_message(wrapper, attrs), do: GenServer.call(wrapper, {:send_message, attrs})

    @impl Wrapper
    def send_control(wrapper, attrs), do: GenServer.call(wrapper, {:send_control, attrs})

    @impl Wrapper
    def recv_event(wrapper, timeout), do: GenServer.call(wrapper, {:recv_event, timeout})

    @impl Wrapper
    def support_check(_session_config), do: {:error, :transport_unavailable}

    @impl Wrapper
    def stop(wrapper), do: GenServer.stop(wrapper)

    @impl true
    def init(opts), do: {:ok, Keyword.get(opts, :session_config)}

    @impl true
    def handle_call(_message, _from, state), do: {:reply, :ok, state}
  end

  defmodule NativeAvailableProbe do
    def open_session(_invalid_json), do: {:error, "invalid host session config: expected value"}
  end

  setup do
    original_home = System.get_env("PREHEN_HOME")

    on_exit(fn ->
      case original_home do
        nil -> System.delete_env("PREHEN_HOME")
        value -> System.put_env("PREHEN_HOME", value)
      end
    end)

    :ok
  end

  test "logs unsupported profiles during init and filters them out" do
    profile = profile("coder", "missing_impl")

    log =
      capture_log(fn ->
        assert {:ok, state} =
                 Registry.init(profiles: [profile])

        assert state.ordered == [profile]
        assert state.supported_ordered == []
        assert state.supported_by_name == %{}
      end)

    assert log =~ ~s(agent profile "coder" filtered out)
    assert log =~ "implementation_not_found"
    assert log =~ "missing_impl"
  end

  test "logs invalid profiles when implementation ref opts are malformed" do
    profile = profile("coder", "builtin_agent", implementation_opts: :bad)

    log =
      capture_log(fn ->
        assert {:ok, state} =
                 Registry.init(profiles: [profile])

        assert state.supported_ordered == []
      end)

    assert log =~ "invalid_profile"
  end

  test "keeps supported custom implementation profiles when support_check runs" do
    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_support_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)
    on_exit(fn -> File.rm_rf(prehen_home) end)

    profile = profile("coder", "builtin_agent")

    assert {:ok, state} =
             Registry.init(
               profiles: [profile],
               implementations: [
                 %Prehen.Agents.Implementation{
                   name: "builtin_agent",
                   module: CapturingWrapper,
                   opts: %{}
                 }
               ]
             )

    assert state.ordered == [profile]
    assert state.supported_ordered == [profile]
    assert Map.has_key?(state.supported_by_name, "coder")
  end

  test "logs a structured implementation lookup failure when the profile implementation is missing" do
    profile = %Prehen.Agents.Profile{
      name: "coder",
      label: "Coder",
      implementation: %{name: "missing_impl", opts: %{}},
      default_llm: %{provider: "github-copilot", model: "gpt-5.4-mini"},
      default_provider: "github-copilot",
      default_model: "gpt-5.4-mini",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"}
    }

    log =
      capture_log(fn ->
        assert {:ok, state} =
                 Registry.init(profiles: [profile])

        assert state.supported_ordered == []
      end)

    assert log =~ "implementation_not_found"
    assert log =~ "missing_impl"
    refute log =~ "invalid_profile"
  end

  test "support check session config resolves route-backed defaults consistently" do
    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_route_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)
    Process.put(:registry_test_pid, self())

    on_exit(fn ->
      Process.delete(:registry_test_pid)
      File.rm_rf(prehen_home)
    end)

    profile = %Prehen.Agents.Profile{
      name: "coder",
      label: "Coder",
      implementation: %{name: "builtin_agent", opts: %{}},
      default_llm: %{provider: "prehen", model: "coder_default"},
      default_provider: "prehen",
      default_model: "coder_default",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"}
    }

    llm_catalog = %Prehen.LLM.Catalog{
      providers: %{
        "github-copilot" => %Prehen.LLM.Provider{
          name: "github-copilot",
          adapter: :openai_compatible,
          base_url: "https://api.openai.com/v1",
          auth_ref: "github-copilot"
        }
      },
      routes: %{
        "coder_default" => %Prehen.LLM.Route{
          name: "coder_default",
          primary: %{provider: "github-copilot", model: "gpt-5.4-mini"},
          fallbacks: []
        }
      }
    }

    assert {:ok, state} =
             Registry.init(
               profiles: [profile],
               implementations: [
                 %Prehen.Agents.Implementation{
                   name: "builtin_agent",
                   module: CapturingWrapper,
                   opts: %{}
                 }
               ],
               llm_catalog: llm_catalog
             )

    assert state.supported_ordered == [profile]

    assert_receive {:registry_support_check_session_config,
                    %Prehen.Agents.SessionConfig{
                      provider: "prehen",
                      model: "coder_default",
                      llm_route: "coder_default",
                      session_id: session_id,
                      session_dir: session_dir
                    }}

    assert session_id =~ ~r/^sess_[0-9a-f]+$/
    assert session_dir == Path.join([prehen_home, "agents", "coder", "sessions"])
  end

  test "support check carries runtime identity for built-in implementations when nif runtime is available" do
    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_identity_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)

    on_exit(fn ->
      File.rm_rf(prehen_home)
    end)

    profile = %Prehen.Agents.Profile{
      name: "coder",
      label: "Coder",
      implementation: %{name: "builtin_agent", opts: %{native_module: NativeAvailableProbe}},
      default_llm: %{provider: "openai", model: "gpt-5"},
      default_provider: "openai",
      default_model: "gpt-5",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"}
    }

    assert {:ok, state} =
             Registry.init(profiles: [profile])

    assert state.supported_ordered == [profile]
  end

  test "builtin_agent is rejected when nif runtime is unavailable" do
    profile = %Prehen.Agents.Profile{
      name: "coder",
      label: "Coder",
      implementation: %{name: "builtin_agent", opts: %{}},
      default_llm: %{provider: "openai", model: "gpt-5"},
      default_provider: "openai",
      default_model: "gpt-5",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"}
    }

    assert {:ok, state} =
             Registry.init(profiles: [profile])

    assert state.supported_ordered == []
    refute Map.has_key?(state.supported_by_name, "coder")
  end

  test "builtin_agent passes when nif runtime support check succeeds" do
    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_builtin_nif_ok_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)

    on_exit(fn ->
      File.rm_rf(prehen_home)
    end)

    profile =
      profile("coder", "builtin_agent",
        implementation_opts: %{native_module: NativeAvailableProbe}
      )

    assert {:ok, state} =
             Registry.init(profiles: [profile])

    assert state.supported_ordered == [profile]
    assert Map.has_key?(state.supported_by_name, "coder")
  end

  test "support check session config uses the explicit registry prehen_home for session_dir" do
    explicit_root =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_explicit_root_#{System.unique_integer([:positive])}"
      )

    ambient_root =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_ambient_root_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", ambient_root)
    Process.put(:registry_test_pid, self())

    on_exit(fn ->
      Process.delete(:registry_test_pid)
      File.rm_rf(explicit_root)
      File.rm_rf(ambient_root)
    end)

    profile =
      profile("coder", "builtin_agent")

    assert {:ok, state} =
             Registry.init(
               profiles: [profile],
               implementations: [
                 %Prehen.Agents.Implementation{
                   name: "builtin_agent",
                   module: CapturingWrapper,
                   opts: %{}
                 }
               ],
               prehen_home: explicit_root
             )

    assert state.supported_ordered == [profile]

    assert_receive {:registry_support_check_session_config,
                    %Prehen.Agents.SessionConfig{
                      session_id: session_id,
                      session_dir: session_dir,
                      profile_name: "coder",
                      profile_dir: profile_dir
                    }}

    assert session_id =~ ~r/^sess_[0-9a-f]+$/
    assert profile_dir == Path.join([explicit_root, "profiles", "coder"])
    assert session_dir == Path.join([explicit_root, "agents", "coder", "sessions"])
  end

  test "support check rejects a route-backed profile when the llm route is missing from the catalog" do
    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_missing_route_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)
    on_exit(fn -> File.rm_rf(prehen_home) end)

    profile = %Prehen.Agents.Profile{
      name: "coder",
      label: "Coder",
      implementation: %{name: "builtin_agent", opts: %{}},
      default_llm: %{provider: "prehen", model: "coder_default"},
      default_provider: "prehen",
      default_model: "coder_default",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"}
    }

    llm_catalog = %Prehen.LLM.Catalog{
      providers: %{},
      routes: %{}
    }

    log =
      capture_log(fn ->
        assert {:ok, state} =
                 Registry.init(
                   profiles: [profile],
                   llm_catalog: llm_catalog
                 )

        assert state.supported_ordered == []
      end)

    assert log =~ "unknown_llm_route"
  end

  test "support check preserves invalid llm catalog status for route-backed profiles" do
    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_registry_invalid_catalog_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)
    on_exit(fn -> File.rm_rf(prehen_home) end)

    profile = %Prehen.Agents.Profile{
      name: "coder",
      label: "Coder",
      implementation: %{name: "builtin_agent", opts: %{}},
      default_llm: %{provider: "prehen", model: "coder_default"},
      default_provider: "prehen",
      default_model: "coder_default",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"}
    }

    log =
      capture_log(fn ->
        assert {:ok, state} =
                 Registry.init(
                   profiles: [profile],
                   llm_catalog: nil,
                   llm_catalog_status: :invalid
                 )

        assert state.supported_ordered == []
      end)

    assert log =~ "invalid_llm_catalog"
  end

  test "built-in implementation catalog exposes builtin_agent" do
    assert {:ok, implementation} = Implementations.fetch("builtin_agent")

    assert implementation.name == "builtin_agent"
    assert implementation.module == Prehen.Agents.Transports.Nif
    assert implementation.opts == %{poll_interval_ms: 100}

    assert {:error, :not_found} = Implementations.fetch("missing")
  end

  defp profile(name, implementation_name, opts \\ []) do
    %Prehen.Agents.Profile{
      name: name,
      label: Keyword.get(opts, :label, String.capitalize(name)),
      description: Keyword.get(opts, :description, "#{name} profile"),
      implementation: %{
        name: implementation_name,
        opts: Keyword.get(opts, :implementation_opts, %{})
      },
      default_llm: Keyword.get(opts, :default_llm),
      default_provider: Keyword.get(opts, :default_provider, "openai"),
      default_model: Keyword.get(opts, :default_model, "gpt-5"),
      prompt_profile: Keyword.get(opts, :prompt_profile, "#{name}_default"),
      workspace_policy: Keyword.get(opts, :workspace_policy, %{mode: "scoped"})
    }
  end
end
