defmodule Prehen.Agents.RegistryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Prehen.Agents.Registry
  alias Prehen.Agents.Implementations

  defmodule NativeAvailableProbe do
    def availability, do: :ok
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

  test "uses the internal builtin implementation catalog only" do
    profile = profile("coder", "builtin_agent", implementation_opts: %{native_module: NativeAvailableProbe})

    assert {:ok, state} = Registry.init(profiles: [profile])

    assert Map.keys(state.implementations_by_name) == ["builtin_agent"]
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
