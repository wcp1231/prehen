defmodule Prehen.Agents.RuntimeContractSharedTest do
  use ExUnit.Case, async: true

  test "runtime modules expose abort_turn as a transport-neutral interrupt operation" do
    assert {:module, _} = Code.ensure_loaded(Prehen.Agents.Transports.Nif)
    assert function_exported?(Prehen.Agents.Transports.Nif, :abort_turn, 1)
  end
end
