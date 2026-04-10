defmodule Prehen.Agents.Profile.ImplementationRefTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Implementations
  alias Prehen.Agents.Profile
  alias Prehen.Agents.Profile.ImplementationRef

  test "new/1 builds a struct from atom-keyed maps" do
    assert {:ok, %ImplementationRef{name: "builtin_agent", opts: %{poll_interval_ms: 200}}} =
             ImplementationRef.new(%{
               name: "builtin_agent",
               opts: %{poll_interval_ms: 200}
             })
  end

  test "new/1 builds a struct from string-keyed maps with default opts" do
    assert {:ok, %ImplementationRef{name: "builtin_agent", opts: %{}}} =
             ImplementationRef.new(%{"name" => "builtin_agent"})
  end

  test "new/1 rejects missing or blank name" do
    assert {:error, :missing_name} = ImplementationRef.new(%{})
    assert {:error, :missing_name} = ImplementationRef.new(%{name: "   "})
  end

  test "new/1 rejects non-map opts" do
    assert {:error, :invalid_opts} =
             ImplementationRef.new(%{name: "builtin_agent", opts: :bad})
  end

  test "implementation struct exposes only name/module/opts" do
    keys =
      %Implementation{name: "builtin_agent", module: Prehen.Agents.Transports.Nif}
      |> Map.keys()
      |> Enum.reject(&(&1 == :__struct__))
      |> Enum.sort()

    assert keys == [:module, :name, :opts]
  end

  test "profile struct does not include legacy implementation binding fields" do
    keys =
      %Profile{name: "coder"}
      |> Map.keys()
      |> Enum.reject(&(&1 == :__struct__))
      |> Enum.sort()

    refute :command in keys
    refute :wrapper in keys
    refute :args in keys
    refute :env in keys
    refute :transport in keys
  end

  test "bind_implementation/2 only writes nested implementation ref" do
    profile = %Profile{name: "coder", implementation: nil}

    implementation = %Implementation{
      name: "builtin_agent",
      module: Prehen.Agents.Transports.Nif,
      opts: %{poll_interval_ms: 250}
    }

    assert %Profile{
             implementation: %ImplementationRef{
               name: "builtin_agent",
               opts: %{poll_interval_ms: 250}
             }
           } = Profile.bind_implementation(profile, implementation)
  end

  test "bind_implementation/2 accepts atom-keyed implementation map" do
    profile = %Profile{name: "coder", implementation: nil}

    bound =
      Profile.bind_implementation(profile, %{
        name: "builtin_agent",
        opts: %{poll_interval_ms: 321}
      })

    assert %Profile{
             implementation: %ImplementationRef{
               name: "builtin_agent",
               opts: %{poll_interval_ms: 321}
             }
           } = bound
  end

  test "bind_implementation/2 accepts string-keyed implementation map" do
    profile = %Profile{name: "coder", implementation: nil}

    bound =
      Profile.bind_implementation(profile, %{
        "name" => "builtin_agent",
        "opts" => %{"poll_interval_ms" => 456}
      })

    assert %Profile{
             implementation: %ImplementationRef{
               name: "builtin_agent",
               opts: %{"poll_interval_ms" => 456}
             }
           } = bound
  end

  test "bind_implementation/2 keeps profile unchanged for map input missing name" do
    profile = %Profile{name: "coder", implementation: nil}

    assert profile == Profile.bind_implementation(profile, %{opts: %{poll_interval_ms: 200}})
  end

  test "bind_implementation/2 keeps profile unchanged for map input with blank name" do
    profile = %Profile{name: "coder", implementation: nil}

    assert profile == Profile.bind_implementation(profile, %{name: "  ", opts: %{}})
  end

  test "bind_implementation/2 keeps profile unchanged for map input with invalid opts" do
    profile = %Profile{name: "coder", implementation: nil}

    assert profile == Profile.bind_implementation(profile, %{name: "builtin_agent", opts: :bad})
  end

  test "bind_implementation/2 keeps profile unchanged for implementation structs with blank name" do
    profile = %Profile{name: "coder", implementation: nil}
    invalid_implementation = %Implementation{name: " ", module: Prehen.Agents.Transports.Nif}

    assert profile == Profile.bind_implementation(profile, invalid_implementation)
  end

  test "built-in implementation catalog exposes builtin_agent" do
    assert {:ok, implementation} = Implementations.fetch("builtin_agent")
    assert implementation.name == "builtin_agent"
    assert implementation.module == Prehen.Agents.Transports.Nif
    assert implementation.opts == %{poll_interval_ms: 100}

    assert {:error, :not_found} = Implementations.fetch("missing")
  end
end
