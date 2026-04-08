defmodule Prehen.Agents.RuntimeContractSharedTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Implementation
  alias Prehen.Config
  alias Prehen.RuntimeConfig

  test "runtime modules expose abort_turn as a transport-neutral interrupt operation" do
    assert {:module, _} = Code.ensure_loaded(Prehen.Agents.Transports.Nif)
    assert function_exported?(Prehen.Agents.Transports.Nif, :abort_turn, 1)
  end

  test "external pi runtimes stay stdio-backed while built-in defaults include nif" do
    assert {:ok, %{transport: :stdio, name: "pi_coding_agent"}} =
             RuntimeConfig.build_implementation("pi", %{
               "command" => "/usr/local/bin/pi",
               "env" => %{"PI_LOG" => "debug"}
             })

    config =
      Config.load(
        prehen_home: "/tmp/prehen_home",
        agent_profiles: [
          %{
            name: "coder",
            label: "Coder",
            implementation: "pi_coding_agent",
            default_provider: "openai",
            default_model: "gpt-5",
            prompt_profile: "coder_default",
            workspace_policy: %{mode: "scoped"}
          }
        ]
      )

    assert Enum.any?(config.agent_implementations, fn
             %Implementation{
               name: "builtin_nif",
               transport: :nif,
               wrapper: Prehen.Agents.Transports.Nif
             } ->
               true

             _ ->
               false
           end)

    assert Enum.any?(config.agent_implementations, fn
             %Implementation{
               name: "pi_coding_agent",
               transport: :stdio,
               wrapper: Prehen.Agents.Wrappers.PiCodingAgent
             } ->
               true

             _ ->
               false
           end)
  end
end
