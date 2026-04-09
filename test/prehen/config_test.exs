defmodule Prehen.ConfigTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Profile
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

  test "normalizes profiles implementations and session defaults" do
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
        ],
        agent_implementations: [
          %{
            name: "pi_coding_agent",
            command: "pi-coding-agent",
            args: ["serve"],
            env: %{},
            wrapper: Prehen.Agents.Wrappers.PiCodingAgent
          }
        ]
      )

    assert [%Profile{name: "coder", implementation: "pi_coding_agent"}] = config.agent_profiles

    assert [
             %Implementation{
               name: "pi_coding_agent",
               wrapper: Prehen.Agents.Wrappers.PiCodingAgent
             }
           ] = config.agent_implementations

    assert %SessionConfig{
             profile_name: "coder",
             provider: "openai",
             model: "gpt-5",
             prompt_profile: "coder_default"
           } = Config.resolve_session_config!(config, agent: "coder")

    assert {:ok, session_config} = Config.resolve_session_config(config, agent: "coder")
    assert session_config.session_dir == "/tmp/prehen_home/agents/coder/sessions"
    assert is_binary(session_config.session_id)
  end

  test "carries runtime and transport metadata into resolved session configs" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_provider: "github-copilot",
              default_model: "gpt-5.4-mini"
            }
          ],
          providers: %{},
          llm_routes: %{},
          channels: %{},
          mounts: %{},
          runtimes: %{
            "pi" => %{
              "command" => "pi",
              "env" => %{"PI_TRACE" => "1"}
            }
          }
        }
      )

    assert %SessionConfig{
             runtime_id: "pi_coding_agent",
             transport_id: :stdio
           } = Config.resolve_session_config!(config, agent: "coder")
  end

  test "resolve_session_config uses default_llm when no explicit provider/model override is passed" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_llm: %{provider: "prehen", model: "coder_default"}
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
              "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
            }
          },
          channels: %{},
          mounts: %{},
          runtimes: %{}
        }
      )

    session = Config.resolve_session_config!(config, agent: "coder")

    assert %SessionConfig{
             profile_name: "coder",
             provider: "prehen",
             model: "coder_default",
             llm_route: "coder_default",
             prompt_profile: "coder_default",
             workspace_policy: %{mode: "scoped"}
           } = session
  end

  test "resolve_session_config rejects partial llm overrides" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_llm: %{provider: "prehen", model: "coder_default"}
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
              "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
            }
          },
          channels: %{},
          mounts: %{},
          runtimes: %{}
        }
      )

    assert_raise ArgumentError, ~r/partial llm override/i, fn ->
      Config.resolve_session_config!(config, agent: "coder", provider: "openai")
    end

    assert_raise ArgumentError, ~r/partial llm override/i, fn ->
      Config.resolve_session_config!(config, agent: "coder", model: "gpt-5")
    end
  end

  test "resolve_session_config treats explicit prehen provider plus route model as a route-backed override" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_provider: "github-copilot",
              default_model: "gpt-5.4-mini"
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
              "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
            }
          },
          channels: %{},
          mounts: %{},
          runtimes: %{}
        }
      )

    assert %SessionConfig{
             provider: "prehen",
             model: "coder_default",
             llm_route: "coder_default"
           } =
             Config.resolve_session_config!(config,
               agent: "coder",
               provider: "prehen",
               model: "coder_default"
             )
  end

  test "drops invalid profile structs that do not satisfy phase 1 requirements" do
    config =
      Config.load(
        agent_profiles: [
          %Profile{
            name: "broken",
            implementation: "pi_coding_agent"
          }
        ],
        agent_implementations: [
          %Implementation{
            name: "pi_coding_agent",
            command: "pi-coding-agent",
            args: ["serve"],
            env: %{},
            wrapper: Prehen.Agents.Wrappers.PiCodingAgent
          }
        ]
      )

    assert config.agent_profiles == []
    assert_raise KeyError, fn -> Config.resolve_session_config!(config, agent: "broken") end
  end

  test "drops profiles without a usable default llm" do
    config =
      Config.load(
        agent_profiles: [
          %{
            name: "missing_default",
            label: "Missing Default",
            implementation: "pi_coding_agent",
            prompt_profile: "missing_default",
            workspace_policy: %{mode: "scoped"}
          }
        ],
        agent_implementations: [
          %{
            name: "pi_coding_agent",
            command: "pi-coding-agent",
            args: ["serve"],
            env: %{},
            wrapper: Prehen.Agents.Wrappers.PiCodingAgent
          }
        ]
      )

    assert config.agent_profiles == []
  end

  test "bridges enabled user config profiles into internal phase 1 agent profiles" do
    log =
      capture_log(fn ->
        config =
          Config.load(
            user_config: %{
              profiles: [
                %{
                  id: "coder",
                  label: "Coder",
                  description: "Writes code",
                  runtime: "pi",
                  default_provider: "github-copilot",
                  default_model: "gpt-5.4-mini",
                  enabled: true
                },
                %{
                  id: "disabled",
                  label: "Disabled",
                  description: "Ignored",
                  runtime: "pi",
                  default_provider: "github-copilot",
                  default_model: "gpt-5.4-mini",
                  enabled: false
                },
                %{
                  id: "unsupported",
                  label: "Unsupported",
                  runtime: "other",
                  default_provider: "github-copilot",
                  default_model: "gpt-5.4-mini",
                  enabled: true
                }
              ],
              providers: %{},
              channels: %{}
            },
            agent_implementations: [
              %{
                name: "pi_coding_agent",
                command: "pi-coding-agent",
                args: ["serve"],
                env: %{},
                wrapper: Prehen.Agents.Wrappers.PiCodingAgent
              }
            ]
          )

        send(self(), {:config, config})
      end)

    assert_received {:config, config}

    assert [
             %Profile{
               name: "coder",
               label: "Coder",
               description: "Writes code",
               implementation: "pi_coding_agent",
               default_provider: "github-copilot",
               default_model: "gpt-5.4-mini",
               prompt_profile: "coder_default",
               workspace_policy: %{mode: "scoped"}
             }
           ] = config.agent_profiles

    assert %SessionConfig{
             profile_name: "coder",
             provider: "github-copilot",
             model: "gpt-5.4-mini",
             prompt_profile: "coder_default",
             workspace_policy: %{mode: "scoped"}
           } = Config.resolve_session_config!(config, agent: "coder")

    assert log =~ "Dropped user profile"
    assert log =~ "unsupported runtime"
    refute log =~ ~s(Dropped user profile "disabled")
  end

  test "load bridges global and profile-local mounts from user config" do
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
              mounts: [
                %{ref: "repo_main", target: "/mounts/repo_main"},
                %{
                  id: "notes",
                  type: "local",
                  source: "/tmp/notes",
                  target: "/mounts/notes",
                  access: "read_write"
                }
              ]
            }
          ],
          mounts: %{
            "repo_main" => %{
              "type" => "local",
              "source" => "/tmp/repo",
              "access" => "read_write"
            }
          },
          providers: %{},
          channels: %{}
        }
      )

    [profile] = config.agent_profiles

    assert profile.metadata.mounts == [
             %{ref: "repo_main", target: "/mounts/repo_main"},
             %{
               id: "notes",
               type: "local",
               source: "/tmp/notes",
               target: "/mounts/notes",
               access: "read_write"
             }
           ]

    assert config.mounts == %{
             "repo_main" => %{
               type: "local",
               source: "/tmp/repo",
               access: "read_write"
             }
           }
  end

  test "resolve_session_config does not prebuild mount table before workspace exists" do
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
              mounts: [
                %{
                  id: "notes",
                  type: "local",
                  source: "/tmp/notes",
                  target: "/mounts/notes",
                  access: "read_write"
                }
              ]
            }
          ],
          mounts: %{},
          providers: %{},
          channels: %{}
        },
        agent_implementations: [
          %{
            name: "pi_coding_agent",
            command: "pi-coding-agent",
            args: ["serve"],
            env: %{},
            wrapper: Prehen.Agents.Wrappers.PiCodingAgent
          }
        ]
      )

    assert %SessionConfig{
             profile_name: "coder",
             mount_table: nil,
             cwd: nil,
             home: nil,
             tmp_dir: nil
           } = Config.resolve_session_config!(config, agent: "coder")
  end

  test "falls back to empty user config when config.yaml cannot be loaded" do
    root =
      Path.join(System.tmp_dir!(), "prehen_config_missing_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    System.put_env("PREHEN_HOME", root)

    config =
      Config.load(
        agent_implementations: [
          %{
            name: "pi_coding_agent",
            command: "pi-coding-agent",
            args: ["serve"],
            env: %{},
            wrapper: Prehen.Agents.Wrappers.PiCodingAgent
          }
        ]
      )

    assert config.agent_profiles == []
    assert [%Implementation{name: "pi_coding_agent"}] = config.agent_implementations
  end

  test "does not read user config from disk when agent_profiles override is provided" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_skip_user_config_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    File.write!(Path.join(root, "config.yaml"), """
    profiles:
      - id: coder
        label: [not valid yaml
    """)

    log =
      capture_log(fn ->
        config =
          Config.load(
            prehen_home: root,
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
            ],
            agent_implementations: [
              %{
                name: "pi_coding_agent",
                command: "pi-coding-agent",
                args: ["serve"],
                env: %{},
                wrapper: Prehen.Agents.Wrappers.PiCodingAgent
              }
            ]
          )

        send(self(), {:explicit_profiles_config, config})
      end)

    assert_received {:explicit_profiles_config, config}
    assert [%Profile{name: "coder"}] = config.agent_profiles
    refute log =~ "Failed to load Prehen user config"
  end

  test "warns and falls back when malformed user config is loaded from prehen_home" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_malformed_user_config_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    File.write!(Path.join(root, "config.yaml"), """
    profiles:
      - id: coder
        label: [not valid yaml
    """)

    log =
      capture_log(fn ->
        config =
          Config.load(
            prehen_home: root,
            agent_implementations: [
              %{
                name: "pi_coding_agent",
                command: "pi-coding-agent",
                args: ["serve"],
                env: %{},
                wrapper: Prehen.Agents.Wrappers.PiCodingAgent
              }
            ]
          )

        send(self(), {:malformed_config, config})
      end)

    assert_received {:malformed_config, config}
    assert config.agent_profiles == []
    assert [%Implementation{name: "pi_coding_agent"}] = config.agent_implementations
    assert log =~ "Failed to load Prehen user config"
    assert length(Regex.scan(~r/Failed to load Prehen user config/, log)) == 1
  end

  test "loads user config from PREHEN_HOME/config.yaml by default" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_default_user_config_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", root)
    File.mkdir_p!(root)

    on_exit(fn -> File.rm_rf(root) end)

    File.write!(Path.join(root, "config.yaml"), """
    profiles:
      - id: coder
        label: Coder
        runtime: pi
        default_provider: github-copilot
        default_model: gpt-5.4-mini
    providers: {}
    channels: {}
    mounts: {}
    """)

    config = Config.load()

    assert [%Profile{name: "coder", implementation: "pi_coding_agent"}] = config.agent_profiles
  end

  test "loads a validated llm catalog from user config and rejects invalid catalog entries" do
    valid =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_provider: "github-copilot",
              default_model: "gpt-5.4-mini"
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
              "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
            }
          },
          channels: %{},
          mounts: %{}
        }
      )

    assert valid.llm_catalog.providers["github-copilot"].adapter == :openai_compatible
    assert valid.llm_catalog.routes["coder_default"].primary.model == "gpt-5.4-mini"
    assert valid.llm_catalog_status == :valid

    log =
      capture_log(fn ->
        config =
          Config.load(
            user_config: %{
              profiles: [
                %{
                  id: "coder",
                  label: "Coder",
                  runtime: "pi",
                  default_provider: "github-copilot",
                  default_model: "gpt-5.4-mini"
                }
              ],
              providers: %{
                "github-copilot" => %{
                  "adapter" => "not_a_real_adapter"
                }
              },
              llm_routes: %{},
              channels: %{},
              mounts: %{}
            }
          )

        send(self(), {:invalid_catalog_config, config})
      end)

    assert_received {:invalid_catalog_config, config}
    assert config.llm_catalog == nil
    assert config.llm_catalog_status == :invalid
    assert log =~ "Failed to build Prehen LLM catalog"
  end

  test "defaults provider auth_ref to the provider name when omitted" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_provider: "acme-openai",
              default_model: "gpt-4.1-mini"
            }
          ],
          providers: %{
            "acme-openai" => %{
              "adapter" => "openai_compatible",
              "base_url" => "https://llm.acme.test/v1"
            }
          },
          llm_routes: %{
            "coder_default" => %{
              "primary" => %{"provider" => "acme-openai", "model" => "gpt-4.1-mini"}
            }
          },
          channels: %{},
          mounts: %{}
        }
      )

    assert config.llm_catalog_status == :valid
    assert config.llm_catalog.providers["acme-openai"].auth_ref == "acme-openai"
    assert config.llm_catalog.providers["acme-openai"].base_url == "https://llm.acme.test/v1"
  end

  test "rejects route-backed defaults when the configured llm route is missing from the catalog" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_llm: %{provider: "prehen", model: "coder_default"}
            }
          ],
          providers: %{
            "github-copilot" => %{
              "adapter" => "openai_compatible",
              "base_url" => "https://api.openai.com/v1",
              "auth_ref" => "github-copilot"
            }
          },
          llm_routes: %{},
          channels: %{},
          mounts: %{},
          runtimes: %{}
        }
      )

    assert_raise RuntimeError, ~r/unknown_llm_route/i, fn ->
      Config.resolve_session_config!(config, agent: "coder")
    end
  end

  test "rejects route-backed defaults when no llm catalog is available" do
    config =
      Config.load(
        agent_profiles: [
          %{
            name: "coder",
            label: "Coder",
            implementation: "pi_coding_agent",
            default_llm: %{provider: "prehen", model: "coder_default"},
            prompt_profile: "coder_default",
            workspace_policy: %{mode: "scoped"}
          }
        ],
        agent_implementations: [
          %{
            name: "pi_coding_agent",
            command: "pi-coding-agent",
            args: ["serve"],
            env: %{},
            wrapper: Prehen.Agents.Wrappers.PiCodingAgent
          }
        ]
      )

    assert config.llm_catalog == nil
    assert config.llm_catalog_status == :absent

    assert_raise RuntimeError, ~r/missing_llm_catalog/i, fn ->
      Config.resolve_session_config!(config, agent: "coder")
    end
  end

  test "builds agent implementations from user-configured runtimes" do
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_provider: "github-copilot",
              default_model: "gpt-5.4-mini"
            }
          ],
          providers: %{},
          channels: %{},
          mounts: %{},
          runtimes: %{
            "pi" => %{
              "command" => "pi",
              "env" => %{"PI_TRACE" => "1"}
            }
          }
        }
      )

    assert [
             %Implementation{
               name: "pi_coding_agent",
               command: "pi",
               env: %{"PI_TRACE" => "1"},
               wrapper: Prehen.Agents.Wrappers.PiCodingAgent
             }
           ] = config.agent_implementations
  end

  test "loads disk-configured runtimes with args as rejected runtime implementations while still bridging the profile" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_config_runtime_args_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    File.write!(Path.join(root, "config.yaml"), """
    profiles:
      - id: coder
        label: Coder
        runtime: pi
        default_provider: github-copilot
        default_model: gpt-5.4-mini
        enabled: true
    runtimes:
      pi:
        command: pi
        args:
          - --mode
          - json
    """)

    log =
      capture_log(fn ->
        config = Config.load(prehen_home: root)

        assert [%Profile{name: "coder"}] = config.agent_profiles
        assert config.agent_implementations == []

        assert_raise KeyError, fn ->
          Config.resolve_session_config!(config, agent: "coder")
        end
      end)

    assert log =~ "Dropped user runtime \"pi\": launch_config_invalid"
    assert log =~ "unsupported_args"
  end
end
