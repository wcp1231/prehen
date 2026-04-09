defmodule Prehen.ConfigTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Profile
  alias Prehen.Agents.Profile.ImplementationRef
  alias Prehen.Agents.SessionConfig
  alias Prehen.Config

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

  test "load keeps only agent_profiles and normalizes implementation refs" do
    config =
      Config.load(
        prehen_home: "/tmp/prehen_home",
        agent_profiles: [
          %{
            name: "coder",
            label: "Coder",
            implementation: %{name: "pi_coding_agent", opts: %{command: "pi"}},
            default_provider: "openai",
            default_model: "gpt-5",
            prompt_profile: "coder_default",
            workspace_policy: %{mode: "scoped"}
          }
        ]
      )

    assert [
             %Profile{
               name: "coder",
               implementation: %ImplementationRef{
                 name: "pi_coding_agent",
                 opts: %{command: "pi"}
               }
             }
           ] = config.agent_profiles

    refute Map.has_key?(config, :agent_implementations)
  end

  test "resolve_session_config merges built-in implementation opts with profile overrides" do
    config =
      Config.load(
        prehen_home: "/tmp/prehen_home",
        agent_profiles: [
          %{
            name: "coder",
            label: "Coder",
            implementation: %{
              name: "pi_coding_agent",
              opts: %{command: "/usr/local/bin/pi", env: %{"PI_TRACE" => "1"}}
            },
            default_provider: "openai",
            default_model: "gpt-5",
            prompt_profile: "coder_default",
            workspace_policy: %{mode: "scoped"}
          }
        ]
      )

    assert %SessionConfig{
             profile_name: "coder",
             provider: "openai",
             model: "gpt-5",
             runtime_id: "pi_coding_agent",
             implementation: %{
               name: "pi_coding_agent",
               module: Prehen.Agents.Wrappers.PiCodingAgent,
               opts: %{
                 command: "/usr/local/bin/pi",
                 args: [],
                 env: %{"PI_TRACE" => "1"}
               }
             }
           } = Config.resolve_session_config!(config, agent: "coder")
  end

  test "resolve_session_config rejects unknown implementation names" do
    config =
      Config.load(
        agent_profiles: [
          %{
            name: "coder",
            label: "Coder",
            implementation: %{name: "missing_impl", opts: %{}},
            default_provider: "openai",
            default_model: "gpt-5",
            prompt_profile: "coder_default",
            workspace_policy: %{mode: "scoped"}
          }
        ]
      )

    assert_raise KeyError, fn ->
      Config.resolve_session_config!(config, agent: "coder")
    end
  end

  test "bridges user profile implementation ref into agent profiles" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              implementation: %{
                name: "pi_coding_agent",
                opts: %{command: "/custom/pi", env: %{"PI_TRACE" => "1"}}
              },
              default_provider: "github-copilot",
              default_model: "gpt-5.4-mini",
              enabled: true
            }
          ],
          providers: %{},
          channels: %{},
          mounts: %{}
        }
      )

    assert [
             %Profile{
               name: "coder",
               implementation: %ImplementationRef{
                 name: "pi_coding_agent",
                 opts: %{command: "/custom/pi", env: %{"PI_TRACE" => "1"}}
               }
             }
           ] = config.agent_profiles
  end

  test "does not bridge legacy runtime profiles without implementation refs" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_provider: "github-copilot",
              default_model: "gpt-5.4-mini",
              enabled: true
            }
          ],
          providers: %{},
          channels: %{},
          mounts: %{}
        }
      )

    assert config.agent_profiles == []
  end

  test "drops profiles that do not provide implementation refs" do
    config =
      Config.load(
        agent_profiles: [
          %{
            name: "broken",
            label: "Broken",
            implementation: "pi_coding_agent",
            default_provider: "openai",
            default_model: "gpt-5",
            prompt_profile: "broken_default",
            workspace_policy: %{mode: "scoped"}
          }
        ]
      )

    assert config.agent_profiles == []
  end
end
