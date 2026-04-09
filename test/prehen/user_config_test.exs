defmodule Prehen.UserConfigTest do
  use ExUnit.Case, async: false

  alias Prehen.Home
  alias Prehen.UserConfig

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

  test "loads profiles with nested implementation refs from config.yaml" do
    root =
      Path.join(System.tmp_dir!(), "prehen_user_config_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)

    File.write!(Path.join(root, "config.yaml"), """
    profiles:
      - id: coder
        label: Coder
        description: Writes and reviews code
        implementation:
          name: pi_coding_agent
          opts:
            command: pi
            env:
              PI_LOG: debug
        default_llm:
          provider: prehen
          model: coder_default
        default_provider: github-copilot
        default_model: gpt-5.4-mini
        enabled: true
    providers:
      github-copilot:
        adapter: openai_compatible
        base_url: https://api.openai.com/v1
        auth_ref: github-copilot
    llm_routes:
      coder_default:
        primary:
          provider: github-copilot
          model: gpt-5.4-mini
        fallbacks:
          - provider: github-copilot
            model: gpt-5.4-mini-legacy
    channels:
      web:
        enabled: true
    """)

    assert {:ok, config} = UserConfig.load(root: root)

    assert config == %{
             profiles: [
               %{
                 id: "coder",
                 label: "Coder",
                 description: "Writes and reviews code",
                 implementation: %{
                   name: "pi_coding_agent",
                   opts: %{"command" => "pi", "env" => %{"PI_LOG" => "debug"}}
                 },
                 default_llm: %{"provider" => "prehen", "model" => "coder_default"},
                 default_provider: "github-copilot",
                 default_model: "gpt-5.4-mini",
                 enabled: true,
                 mounts: []
               }
             ],
             providers: %{
               "github-copilot" => %{
                 "adapter" => "openai_compatible",
                 "base_url" => "https://api.openai.com/v1",
                 "auth_ref" => "github-copilot"
               }
             },
             llm_routes: %{
               "coder_default" => %{
                 "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"},
                 "fallbacks" => [
                   %{"provider" => "github-copilot", "model" => "gpt-5.4-mini-legacy"}
                 ]
               }
             },
             channels: %{"web" => %{"enabled" => true}},
             mounts: %{}
           }
  end

  test "loads config.yaml from the default Prehen home root" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_user_config_default_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    System.put_env("PREHEN_HOME", root)

    File.write!(Home.path("config.yaml"), """
    profiles:
      - id: reviewer
        label: Reviewer
        implementation:
          name: builtin_nif
          opts: {}
        default_provider: github-copilot
        default_model: gpt-5.4-mini
        enabled: false
    """)

    assert {:ok, config} = UserConfig.load()

    assert config == %{
             profiles: [
               %{
                 id: "reviewer",
                 label: "Reviewer",
                 description: nil,
                 implementation: %{name: "builtin_nif", opts: %{}},
                 default_llm: %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"},
                 default_provider: "github-copilot",
                 default_model: "gpt-5.4-mini",
                 enabled: false,
                 mounts: []
               }
             ],
             mounts: %{},
             providers: %{},
             llm_routes: %{},
             channels: %{}
           }
  end

  test "returns an error when config.yaml is missing" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_user_config_missing_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    assert {:error, _reason} = UserConfig.load(root: root)
  end

  test "does not accept legacy runtime and runtimes fields as implementation bridges" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_user_config_args_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    File.write!(Path.join(root, "config.yaml"), """
    profiles:
      - id: coder
        label: Coder
        runtime: pi
        default_provider: openai
        default_model: gpt-5
        enabled: true
    runtimes:
      pi:
        command: pi
        args:
          - --mode
          - json
    """)

    assert {:ok, config} = UserConfig.load(root: root)

    assert [%{id: "coder", implementation: nil}] = config.profiles
    refute Map.has_key?(config, :runtimes)
    refute Map.has_key?(config, :runtime_errors)
  end
end
