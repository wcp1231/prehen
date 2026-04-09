defmodule Prehen.Agents.Profile.ImplementationRefTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Profile.ImplementationRef

  test "new/1 builds a struct from atom-keyed maps" do
    assert {:ok, %ImplementationRef{name: "builtin_nif", opts: %{poll_interval_ms: 200}}} =
             ImplementationRef.new(%{
               name: "builtin_nif",
               opts: %{poll_interval_ms: 200}
             })
  end

  test "new/1 builds a struct from string-keyed maps with default opts" do
    assert {:ok, %ImplementationRef{name: "builtin_nif", opts: %{}}} =
             ImplementationRef.new(%{"name" => "builtin_nif"})
  end

  test "new/1 rejects missing or blank name" do
    assert {:error, :missing_name} = ImplementationRef.new(%{})
    assert {:error, :missing_name} = ImplementationRef.new(%{name: "   "})
  end

  test "new/1 rejects non-map opts" do
    assert {:error, :invalid_opts} =
             ImplementationRef.new(%{name: "builtin_nif", opts: :bad})
  end
end
