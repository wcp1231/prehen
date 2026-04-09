defmodule Prehen.RuntimeConfigTest do
  use ExUnit.Case, async: true

  alias Prehen.RuntimeConfig

  test "accepts command and env for pi runtimes" do
    assert {:ok,
            %{
              name: "pi_coding_agent",
              command: "/usr/local/bin/pi",
              env: %{"PI_LOG" => "debug"},
              transport: :stdio,
              wrapper: Prehen.Agents.Wrappers.PiCodingAgent
            }} =
             RuntimeConfig.build_implementation("pi", %{
               "command" => "/usr/local/bin/pi",
               "env" => %{"PI_LOG" => "debug"}
             })
  end

  test "rejects args for pi runtimes" do
    assert {:error, {:launch_config_invalid, :unsupported_args}} =
             RuntimeConfig.build_implementation("pi", %{
               "command" => "/usr/local/bin/pi",
               "args" => ["--mode", "json"]
             })
  end

  test "rejects missing command for pi runtimes" do
    assert {:error, {:launch_config_invalid, :missing_command}} =
             RuntimeConfig.build_implementation("pi", %{
               "env" => %{"PI_LOG" => "debug"}
             })
  end
end
