defmodule Prehen.RuntimeConfigTest do
  use ExUnit.Case, async: true

  alias Prehen.RuntimeConfig

  test "normalizes nested implementation refs with opts" do
    assert {:ok,
            %{
              name: "pi_coding_agent",
              opts: %{"command" => "/usr/local/bin/pi", "env" => %{"PI_LOG" => "debug"}}
            }} =
             RuntimeConfig.normalize_implementation_ref(%{
               "name" => "pi_coding_agent",
               "opts" => %{"command" => "/usr/local/bin/pi", "env" => %{"PI_LOG" => "debug"}}
             })
  end

  test "rejects implementation refs without names" do
    assert {:error, {:implementation_config_invalid, :missing_name}} =
             RuntimeConfig.normalize_implementation_ref(%{"opts" => %{}})
  end

  test "rejects implementation refs with non-map opts" do
    assert {:error, {:implementation_config_invalid, :invalid_opts}} =
             RuntimeConfig.normalize_implementation_ref(%{
               "name" => "pi_coding_agent",
               "opts" => :bad
             })
  end
end
