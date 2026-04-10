defmodule Prehen.BootWiringTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Profile

  test "application passes profiles and implementations from the same loaded config" do
    config = %{
      agent_profiles: [
        %Profile{
          name: "coder",
          label: "Coder",
          implementation: %{name: "builtin_agent", opts: %{}},
          default_provider: "openai",
          default_model: "gpt-5",
          prompt_profile: "coder_default",
          workspace_policy: %{mode: "scoped"}
        }
      ],
      llm_catalog: %Prehen.LLM.Catalog{providers: %{}, routes: %{}},
      llm_catalog_status: :valid
    }

    assert [
             agent_profiles: [%Profile{name: "coder"}],
             llm_catalog: %Prehen.LLM.Catalog{},
             llm_catalog_status: :valid,
             prehen_home: _
           ] = Prehen.Application.gateway_opts(config)
  end

  test "application boot config prefers configured startup overrides" do
    original_boot_config = Application.get_env(:prehen, :boot_config)

    Application.put_env(:prehen, :boot_config, agent_profiles: [])

    on_exit(fn ->
      if is_nil(original_boot_config) do
        Application.delete_env(:prehen, :boot_config)
      else
        Application.put_env(:prehen, :boot_config, original_boot_config)
      end
    end)

    config = Prehen.Application.load_boot_config()

    assert config.agent_profiles == []
  end

  test "gateway supervisor forwards profiles into registry startup" do
    profile = %Profile{
      name: "coder",
      label: "Coder",
      implementation: %{name: "builtin_agent", opts: %{}},
      default_provider: "openai",
      default_model: "gpt-5",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"}
    }

    llm_catalog = %Prehen.LLM.Catalog{providers: %{}, routes: %{}}

    assert [
             profiles: [^profile],
             llm_catalog: ^llm_catalog,
             llm_catalog_status: :valid,
             prehen_home: _
           ] =
             Prehen.Gateway.Supervisor.registry_opts(
               agent_profiles: [profile],
               llm_catalog: llm_catalog,
               llm_catalog_status: :valid,
               prehen_home: "/tmp/prehen"
             )
  end
end
