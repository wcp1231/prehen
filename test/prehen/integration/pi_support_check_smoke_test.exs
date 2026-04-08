defmodule Prehen.Integration.PiSupportCheckSmokeTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Wrappers.PiCodingAgent
  alias Prehen.Config
  alias Prehen.ProfileEnvironment
  alias Prehen.PromptBuilder

  @default_capabilities %{
    skills: [
      "fs.edit",
      "fs.find",
      "fs.grep",
      "fs.ls",
      "fs.read",
      "fs.write",
      "skills.load",
      "skills.search"
    ]
  }

  @enable_env "PREHEN_REAL_PI_SUPPORT_CHECK"
  @enabled? System.get_env(@enable_env) in ["1", "true", "TRUE", "yes", "YES", "on", "ON"]

  @moduletag timeout: 30_000
  @moduletag skip:
               if(
                 @enabled?,
                 do: false,
                 else:
                   "set #{@enable_env}=1 to run the real pi support_check smoke; stale ~/.prehen/config.yaml entries can still short-circuit before the probe runs"
               )

  test "runtime-configured pi profile passes support_check" do
    config = Config.load()
    profile = List.first(Map.get(config, :agent_profiles, [])) || flunk("expected one profile")

    %SessionConfig{} = base_session_config =
      case Config.resolve_session_config(config, profile_name: profile.name) do
        {:ok, %SessionConfig{} = session_config} ->
          session_config

        {:error, reason} ->
          flunk(
            "expected session config to resolve before the support probe, got #{inspect(reason)}"
          )
      end

    profile_environment =
      case ProfileEnvironment.load(profile) do
        {:ok, %ProfileEnvironment{} = profile_environment} ->
          profile_environment

        {:error, reason} ->
          flunk("expected profile environment to load before the support probe, got #{inspect(reason)}")
      end

    system_prompt =
      PromptBuilder.build(profile_environment, base_session_config, @default_capabilities)

    session_config = %SessionConfig{
      base_session_config
      | workspace: profile_environment.workspace_dir,
        profile_dir: profile_environment.profile_dir,
        system_prompt: system_prompt
    }

    assert is_binary(session_config.session_id)
    assert session_config.session_id =~ ~r/^sess_\d+$/
    assert session_config.session_dir ==
             Path.join([config.prehen_home, "agents", profile.name, "sessions"])

    # Config and launch prechecks can still fail first with local, non-structured errors.
    # Once the support probe runs, drift failures should expose structured reason/phase diagnostics.
    case PiCodingAgent.support_check(session_config) do
      :ok ->
        :ok

      {:error, %{reason: reason, phase: phase} = detail} ->
        flunk(
          "expected the smoke to pass, but support_check returned structured probe diagnostics " <>
            "#{inspect(detail)} (reason=#{inspect(reason)}, phase=#{inspect(phase)})"
        )

      {:error, reason} when is_atom(reason) ->
        flunk(
          "expected the smoke to pass, but a local pre-probe blocker occurred before structured " <>
            "probe diagnostics could run: #{inspect(reason)}"
        )

      {:error, reason} ->
        flunk("expected the smoke to pass, got unexpected error #{inspect(reason)}")
    end
  end
end
