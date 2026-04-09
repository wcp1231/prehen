defmodule Prehen.Client.SurfaceTest do
  use ExUnit.Case, async: false

  defmodule InspectingWrapper do
    use GenServer

    alias Prehen.Agents.Wrapper
    alias Prehen.Agents.Wrappers.PiCodingAgent

    @behaviour Wrapper

    @impl Wrapper
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl Wrapper
    def open_session(wrapper, attrs), do: GenServer.call(wrapper, {:open_session, attrs}, 16_000)

    @impl Wrapper
    def send_message(wrapper, attrs), do: GenServer.call(wrapper, {:send_message, attrs})

    @impl Wrapper
    def send_control(wrapper, attrs), do: GenServer.call(wrapper, {:send_control, attrs})

    @impl Wrapper
    def recv_event(wrapper, timeout),
      do: GenServer.call(wrapper, {:recv_event, timeout}, timeout + 100)

    @impl Wrapper
    def support_check(session_config), do: PiCodingAgent.support_check(session_config)

    @impl Wrapper
    def stop(wrapper), do: GenServer.stop(wrapper)

    @impl true
    def init(opts) do
      session_config = Keyword.fetch!(opts, :session_config)
      test_pid = Keyword.get(opts, :test_pid)

      {:ok, delegate} = PiCodingAgent.start_link(session_config: session_config)

      {:ok, %{delegate: delegate, session_config: session_config, test_pid: test_pid}}
    end

    @impl true
    def handle_call({:open_session, attrs}, _from, state) do
      result = PiCodingAgent.open_session(state.delegate, attrs)

      if match?({:ok, _opened}, result) and is_pid(state.test_pid) do
        send(state.test_pid, {:wrapper_opened, opened_payload(state.session_config, attrs)})
      end

      {:reply, result, state}
    end

    def handle_call({:send_message, attrs}, _from, state) do
      {:reply, PiCodingAgent.send_message(state.delegate, attrs), state}
    end

    def handle_call({:send_control, attrs}, _from, state) do
      {:reply, PiCodingAgent.send_control(state.delegate, attrs), state}
    end

    def handle_call({:recv_event, timeout}, _from, state) do
      {:reply, PiCodingAgent.recv_event(state.delegate, timeout), state}
    end

    @impl true
    def terminate(_reason, state) do
      :ok = PiCodingAgent.stop(state.delegate)
      :ok
    end

    defp opened_payload(session_config, attrs) do
      %{
        profile_name: session_config.profile_name,
        provider: session_config.provider,
        model: session_config.model,
        llm_route: Map.get(session_config, :llm_route),
        workspace:
          Map.get(attrs, :workspace) || Map.get(attrs, "workspace") || session_config.workspace,
        prompt_profile: session_config.prompt_profile,
        profile_dir: Map.get(session_config, :profile_dir),
        mount_table: Map.get(session_config, :mount_table),
        system_prompt: Map.get(session_config, :system_prompt),
        prompt: Map.get(attrs, :prompt) || Map.get(attrs, "prompt")
      }
    end
  end

  defmodule SlowOpenWrapper do
    use GenServer

    alias Prehen.Agents.Wrapper
    alias Prehen.Agents.Wrappers.PiCodingAgent

    @behaviour Wrapper

    @impl Wrapper
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl Wrapper
    def open_session(wrapper, attrs), do: GenServer.call(wrapper, {:open_session, attrs}, 16_000)

    @impl Wrapper
    def send_message(wrapper, attrs), do: GenServer.call(wrapper, {:send_message, attrs})

    @impl Wrapper
    def send_control(wrapper, attrs), do: GenServer.call(wrapper, {:send_control, attrs})

    @impl Wrapper
    def recv_event(wrapper, timeout),
      do: GenServer.call(wrapper, {:recv_event, timeout}, timeout + 100)

    @impl Wrapper
    def support_check(session_config), do: PiCodingAgent.support_check(session_config)

    @impl Wrapper
    def stop(wrapper), do: GenServer.stop(wrapper)

    @impl true
    def init(opts) do
      session_config = Keyword.fetch!(opts, :session_config)
      {:ok, delegate} = PiCodingAgent.start_link(session_config: session_config)
      {:ok, %{delegate: delegate}}
    end

    @impl true
    def handle_call({:open_session, attrs}, _from, state) do
      Process.sleep(5_500)
      {:reply, PiCodingAgent.open_session(state.delegate, attrs), state}
    end

    def handle_call({:send_message, attrs}, _from, state) do
      {:reply, PiCodingAgent.send_message(state.delegate, attrs), state}
    end

    def handle_call({:send_control, attrs}, _from, state) do
      {:reply, PiCodingAgent.send_control(state.delegate, attrs), state}
    end

    def handle_call({:recv_event, timeout}, _from, state) do
      {:reply, PiCodingAgent.recv_event(state.delegate, timeout), state}
    end

    @impl true
    def terminate(_reason, state) do
      :ok = PiCodingAgent.stop(state.delegate)
      :ok
    end
  end

  defmodule CorrelatingWrapper do
    use GenServer

    alias Prehen.Agents.Wrapper

    @behaviour Wrapper

    @impl Wrapper
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl Wrapper
    def open_session(wrapper, attrs), do: GenServer.call(wrapper, {:open_session, attrs})

    @impl Wrapper
    def send_message(wrapper, attrs), do: GenServer.call(wrapper, {:send_message, attrs})

    @impl Wrapper
    def send_control(_wrapper, _attrs), do: :ok

    @impl Wrapper
    def recv_event(wrapper, timeout),
      do: GenServer.call(wrapper, {:recv_event, timeout}, timeout + 100)

    @impl Wrapper
    def support_check(_session_config), do: :ok

    @impl Wrapper
    def stop(wrapper), do: GenServer.stop(wrapper)

    @impl true
    def init(opts) do
      {:ok,
       %{
         gateway_session_id: nil,
         queue: :queue.new(),
         recv_from: nil,
         session_config: Keyword.get(opts, :session_config),
         test_pid: Keyword.get(opts, :test_pid)
       }}
    end

    @impl true
    def handle_call({:open_session, attrs}, _from, state) do
      gateway_session_id = Map.fetch!(attrs, :gateway_session_id)

      if is_pid(state.test_pid) do
        send(state.test_pid, {:wrapper_opened, opened_payload(state.session_config, attrs)})
      end

      {:reply, {:ok, %{agent_session_id: "agent_#{gateway_session_id}"}},
       %{state | gateway_session_id: gateway_session_id}}
    end

    def handle_call({:send_message, attrs}, _from, state) do
      message_id = Map.fetch!(attrs, :message_id)
      agent_session_id = Map.fetch!(attrs, :agent_session_id)

      noise = %{
        "type" => "session.output.delta",
        "payload" => %{
          "agent_session_id" => agent_session_id,
          "message_id" => "noise_#{message_id}",
          "text" => "noise"
        }
      }

      matched = %{
        "type" => "session.output.delta",
        "payload" => %{
          "agent_session_id" => agent_session_id,
          "message_id" => message_id,
          "text" => "match:#{message_id}"
        }
      }

      {:reply, :ok, enqueue(enqueue(state, noise), matched)}
    end

    def handle_call({:recv_event, _timeout}, from, state) do
      case :queue.out(state.queue) do
        {{:value, frame}, rest} ->
          {:reply, {:ok, frame}, %{state | queue: rest}}

        {:empty, _} ->
          {:noreply, %{state | recv_from: from}}
      end
    end

    defp enqueue(%{recv_from: from} = state, frame) when not is_nil(from) do
      GenServer.reply(from, {:ok, frame})
      %{state | recv_from: nil}
    end

    defp enqueue(state, frame), do: %{state | queue: :queue.in(frame, state.queue)}

    defp opened_payload(session_config, attrs) do
      %{
        profile_name: session_config.profile_name,
        provider: session_config.provider,
        model: session_config.model,
        mcp_token: Map.get(attrs, :mcp_token) || Map.get(attrs, "mcp_token"),
        workspace:
          Map.get(attrs, :workspace) || Map.get(attrs, "workspace") || session_config.workspace,
        prompt_profile: session_config.prompt_profile,
        profile_dir: Map.get(session_config, :profile_dir),
        mount_table: Map.get(session_config, :mount_table),
        system_prompt: Map.get(session_config, :system_prompt),
        prompt: Map.get(attrs, :prompt) || Map.get(attrs, "prompt")
      }
    end
  end

  defmodule BlockingOpenCorrelatingWrapper do
    use GenServer

    alias Prehen.Agents.Wrapper

    @behaviour Wrapper

    @impl Wrapper
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl Wrapper
    def open_session(wrapper, attrs), do: GenServer.call(wrapper, {:open_session, attrs}, 16_000)

    @impl Wrapper
    def send_message(wrapper, attrs), do: GenServer.call(wrapper, {:send_message, attrs})

    @impl Wrapper
    def send_control(_wrapper, _attrs), do: :ok

    @impl Wrapper
    def recv_event(wrapper, timeout),
      do: GenServer.call(wrapper, {:recv_event, timeout}, timeout + 100)

    @impl Wrapper
    def support_check(_session_config), do: :ok

    @impl Wrapper
    def stop(wrapper), do: GenServer.stop(wrapper)

    @impl true
    def init(opts) do
      {:ok,
       %{
         gateway_session_id: nil,
         queue: :queue.new(),
         recv_from: nil,
         session_config: Keyword.get(opts, :session_config),
         test_pid: Keyword.get(opts, :test_pid)
       }}
    end

    @impl true
    def handle_call({:open_session, attrs}, _from, state) do
      gateway_session_id = Map.fetch!(attrs, :gateway_session_id)
      payload = opened_payload(state.session_config, attrs)

      if is_pid(state.test_pid) do
        send(state.test_pid, {:blocking_wrapper_open_session_started, payload, self()})
      end

      receive do
        :continue_open_session ->
          {:reply, {:ok, %{agent_session_id: "agent_#{gateway_session_id}"}},
           %{state | gateway_session_id: gateway_session_id}}
      after
        1_000 ->
          {:reply, {:error, :test_open_session_timeout}, state}
      end
    end

    def handle_call({:send_message, attrs}, _from, state) do
      message_id = Map.fetch!(attrs, :message_id)
      agent_session_id = Map.fetch!(attrs, :agent_session_id)

      noise = %{
        "type" => "session.output.delta",
        "payload" => %{
          "agent_session_id" => agent_session_id,
          "message_id" => "noise_#{message_id}",
          "text" => "noise"
        }
      }

      matched = %{
        "type" => "session.output.delta",
        "payload" => %{
          "agent_session_id" => agent_session_id,
          "message_id" => message_id,
          "text" => "match:#{message_id}"
        }
      }

      {:reply, :ok, enqueue(enqueue(state, noise), matched)}
    end

    def handle_call({:recv_event, _timeout}, from, state) do
      case :queue.out(state.queue) do
        {{:value, frame}, rest} ->
          {:reply, {:ok, frame}, %{state | queue: rest}}

        {:empty, _} ->
          {:noreply, %{state | recv_from: from}}
      end
    end

    defp enqueue(%{recv_from: from} = state, frame) when not is_nil(from) do
      GenServer.reply(from, {:ok, frame})
      %{state | recv_from: nil}
    end

    defp enqueue(state, frame), do: %{state | queue: :queue.in(frame, state.queue)}

    defp opened_payload(session_config, attrs) do
      %{
        profile_name: session_config.profile_name,
        provider: session_config.provider,
        model: session_config.model,
        workspace:
          Map.get(attrs, :workspace) || Map.get(attrs, "workspace") || session_config.workspace,
        prompt_profile: session_config.prompt_profile,
        profile_dir: Map.get(session_config, :profile_dir),
        mount_table: Map.get(session_config, :mount_table),
        system_prompt: Map.get(session_config, :system_prompt),
        prompt: Map.get(attrs, :prompt) || Map.get(attrs, "prompt")
      }
    end
  end

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Registry
  alias Prehen.Client.Surface
  alias Prehen.Gateway.Router
  alias Prehen.Gateway.SessionRegistry
  alias Prehen.MCP.SessionAuth
  alias Prehen.TestSupport.PiAgentFixture

  setup_all do
    Application.ensure_all_started(:prehen)
    :ok
  end

  setup do
    original = PiAgentFixture.replace_registry!(registry_state())
    prehen_home = tmp_prehen_home("surface")
    previous_prehen_home = System.get_env("PREHEN_HOME")

    System.put_env("PREHEN_HOME", prehen_home)

    write_config!(prehen_home, """
    mounts:
      repo_main:
        type: local
        source: /tmp/repo_main
        access: read_write
    profiles: []
    providers: {}
    channels: {}
    """)

    write_profile_home!(prehen_home, "coder")
    write_profile_home!(prehen_home, "inspecting")
    write_profile_home!(prehen_home, "correlated_agent")
    write_profile_home!(prehen_home, "snapshot_agent")
    write_profile_home!(prehen_home, "slow_open")
    write_profile_home!(prehen_home, "builtin_agent")

    on_exit(fn ->
      PiAgentFixture.restore_registry!(original)
      restore_prehen_home(previous_prehen_home)
      File.rm_rf(prehen_home)
    end)

    {:ok, prehen_home: prehen_home}
  end

  test "application boots gateway registry runtime children" do
    assert is_pid(Process.whereis(Prehen.Gateway.Supervisor))
    assert Enum.any?(Registry.all(), &(&1.name == "coder"))
    assert {:ok, %Prehen.Agents.Profile{name: "coder"}} = Router.select_agent()
  end

  test "create_session starts a gateway session and returns gateway metadata", %{
    prehen_home: prehen_home
  } do
    assert {:ok, %{session_id: gateway_session_id, agent: "coder"}} =
             Surface.create_session(agent: "coder", prehen_home: prehen_home)

    assert is_binary(gateway_session_id)

    assert {:ok, %{status: :attached, workspace: workspace}} =
             SessionRegistry.fetch(gateway_session_id)

    assert workspace == profile_workspace(prehen_home, "coder")

    assert :ok = Surface.stop_session(gateway_session_id)
  end

  test "create_session allows a commandless nif-backed profile", %{prehen_home: prehen_home} do
    assert {:ok, %{session_id: gateway_session_id, agent: "builtin_agent"}} =
             Surface.create_session(agent: "builtin_agent", prehen_home: prehen_home)

    assert is_binary(gateway_session_id)
    assert :ok = Surface.stop_session(gateway_session_id)
  end

  test "create_session preserves live nif transport when a user config profile overrides builtin runtime",
       %{
         prehen_home: prehen_home
       } do
    user_config = %{
      profiles: [
        %{
          id: "builtin_agent",
          label: "Builtin Agent",
          runtime: "builtin",
          default_provider: "openai",
          default_model: "gpt-5.4"
        }
      ],
      mounts: %{},
      providers: %{},
      channels: %{}
    }

    assert {:ok, %{session_id: gateway_session_id, agent: "builtin_agent"}} =
             Surface.create_session(
               agent: "builtin_agent",
               prehen_home: prehen_home,
               user_config: user_config
             )

    assert is_binary(gateway_session_id)
    assert :ok = Surface.stop_session(gateway_session_id)
  end

  test "SessionAuth.issue/3 defaults to the expanded Task 6 MCP capabilities" do
    assert {:ok, token} = SessionAuth.issue("gw_default_caps", "coder")
    on_exit(fn -> SessionAuth.invalidate(token) end)

    assert {:ok,
            %{
              session_id: "gw_default_caps",
              profile_id: "coder",
              capabilities: capabilities,
              mount_table: nil
            }} = SessionAuth.lookup(token)

    assert capabilities == expected_mcp_capabilities()
  end

  test "create_session resolves provider model prompt and workspace before wrapper startup", %{
    prehen_home: prehen_home
  } do
    expected_workspace = profile_workspace(prehen_home, "inspecting")

    user_config = %{
      profiles: [],
      mounts: %{
        "repo_main" => %{type: "local", source: "/tmp/repo_main", access: "read_write"}
      },
      providers: %{},
      channels: %{}
    }

    assert {:ok, %{session_id: session_id, agent: "inspecting"}} =
             Surface.create_session(
               agent: "inspecting",
               provider: "anthropic",
               model: "claude-sonnet",
               prehen_home: prehen_home,
               user_config: user_config,
               test_pid: self()
             )

    assert_receive {:wrapper_opened,
                    %{
                      profile_name: "inspecting",
                      provider: "anthropic",
                      model: "claude-sonnet",
                      workspace: ^expected_workspace,
                      prompt_profile: "coder_default",
                      profile_dir: ^expected_workspace,
                      mount_table: mount_table,
                      system_prompt: system_prompt,
                      prompt: %{
                        prompt_profile: "coder_default",
                        session: %{
                          profile_name: "inspecting",
                          provider: "anthropic",
                          model: "claude-sonnet"
                        },
                        workspace: %{
                          root_dir: ^expected_workspace,
                          policy: %{mode: "scoped"}
                        },
                        capabilities: %{
                          skills: skills
                        }
                      }
                    }}

    assert mount_table.cwd == "/workspace"
    assert mount_table.home == "/home/user"
    assert mount_table.tmp_dir == "/tmp"
    assert mount_table.mounts["/workspace"].source == expected_workspace
    assert mount_table.mounts["/mounts/repo_main"].source == "/tmp/repo_main"
    assert mount_table.mounts["/mounts/notes"].source == "/tmp/notes"

    assert Enum.sort(skills) == expected_mcp_capabilities()

    assert system_prompt =~ "SOUL for inspecting."
    assert system_prompt =~ "AGENTS for inspecting."
    assert system_prompt =~ "workspace: #{expected_workspace}"
    assert system_prompt =~ "fs_edit"
    assert system_prompt =~ "fs_find"
    assert system_prompt =~ "fs_grep"
    assert system_prompt =~ "fs_ls"
    assert system_prompt =~ "fs_read"
    assert system_prompt =~ "fs_write"
    assert system_prompt =~ "skills_search"
    assert system_prompt =~ "skills_load"

    assert is_binary(session_id)
    assert :ok = Surface.stop_session(session_id)
  end

  test "create_session uses one config-backed profile snapshot for defaults and mounts", %{
    prehen_home: prehen_home
  } do
    user_config = %{
      profiles: [
        %{
          id: "inspecting",
          label: "Inspecting From Config",
          runtime: "pi",
          default_provider: "anthropic",
          default_model: "claude-3-7-sonnet",
          mounts: [
            %{ref: "repo_main", target: "/mounts/from_config"}
          ]
        }
      ],
      mounts: %{
        "repo_main" => %{type: "local", source: "/tmp/repo_from_config", access: "read_write"}
      },
      providers: %{},
      channels: %{}
    }

    assert {:ok, %{session_id: session_id, agent: "inspecting"}} =
             Surface.create_session(
               agent: "inspecting",
               prehen_home: prehen_home,
               user_config: user_config,
               test_pid: self()
             )

    assert_receive {:wrapper_opened,
                    %{
                      profile_name: "inspecting",
                      provider: "anthropic",
                      model: "claude-3-7-sonnet",
                      prompt_profile: "inspecting_default",
                      mount_table: mount_table
                    }}

    assert mount_table.mounts["/mounts/from_config"].source == "/tmp/repo_from_config"
    refute Map.has_key?(mount_table.mounts, "/mounts/notes")

    assert :ok = Surface.stop_session(session_id)
  end

  test "create_session resolves route-backed defaults and llm_route consistently", %{
    prehen_home: prehen_home
  } do
    user_config = %{
      profiles: [
        %{
          id: "inspecting",
          label: "Inspecting From Config",
          runtime: "pi",
          default_llm: %{provider: "prehen", model: "coder_default"},
          prompt_profile: "inspecting_default",
          mounts: []
        }
      ],
      llm_routes: %{
        "coder_default" => %{
          "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
        }
      },
      providers: %{
        "github-copilot" => %{
          "adapter" => "openai_compatible",
          "base_url" => "https://api.openai.com/v1",
          "auth_ref" => "github-copilot"
        }
      },
      mounts: %{},
      channels: %{}
    }

    assert {:ok, %{session_id: session_id, agent: "inspecting"}} =
             Surface.create_session(
               agent: "inspecting",
               prehen_home: prehen_home,
               user_config: user_config,
               test_pid: self()
             )

    assert_receive {:wrapper_opened,
                    %{
                      profile_name: "inspecting",
                      provider: "prehen",
                      model: "coder_default",
                      llm_route: "coder_default",
                      prompt_profile: "inspecting_default"
                    }}

    assert :ok = Surface.stop_session(session_id)
  end

  test "create_session preserves invalid llm catalog status for route-backed defaults", %{
    prehen_home: prehen_home
  } do
    user_config = %{
      profiles: [
        %{
          id: "inspecting",
          label: "Inspecting From Config",
          runtime: "pi",
          default_llm: %{provider: "prehen", model: "coder_default"},
          prompt_profile: "inspecting_default",
          mounts: []
        }
      ],
      llm_routes: %{
        "coder_default" => %{
          "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
        }
      },
      providers: %{
        "github-copilot" => %{
          "adapter" => "not_a_real_adapter"
        }
      },
      mounts: %{},
      channels: %{}
    }

    assert {:error, %{reason: :invalid_llm_catalog}} =
             Surface.create_session(
               agent: "inspecting",
               prehen_home: prehen_home,
               user_config: user_config,
               test_pid: self()
             )
  end

  test "create_session rejects partial llm overrides", %{prehen_home: prehen_home} do
    user_config = %{
      profiles: [
        %{
          id: "inspecting",
          label: "Inspecting From Config",
          runtime: "pi",
          default_llm: %{provider: "prehen", model: "coder_default"},
          prompt_profile: "inspecting_default",
          mounts: []
        }
      ],
      llm_routes: %{
        "coder_default" => %{
          "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
        }
      },
      providers: %{
        "github-copilot" => %{
          "adapter" => "openai_compatible",
          "base_url" => "https://api.openai.com/v1",
          "auth_ref" => "github-copilot"
        }
      },
      mounts: %{},
      channels: %{}
    }

    assert {:error, %{reason: :partial_llm_override}} =
             Surface.create_session(
               agent: "inspecting",
               provider: "openai",
               prehen_home: prehen_home,
               user_config: user_config
             )

    assert {:error, %{reason: :partial_llm_override}} =
             Surface.create_session(
               agent: "inspecting",
               model: "gpt-5.4-mini",
               prehen_home: prehen_home,
               user_config: user_config
             )
  end

  test "create_session accepts explicit prehen route overrides and preserves llm_route", %{
    prehen_home: prehen_home
  } do
    user_config = %{
      profiles: [
        %{
          id: "inspecting",
          label: "Inspecting From Config",
          runtime: "pi",
          default_provider: "github-copilot",
          default_model: "gpt-5.4-mini",
          prompt_profile: "inspecting_default",
          mounts: []
        }
      ],
      llm_routes: %{
        "coder_default" => %{
          "primary" => %{"provider" => "github-copilot", "model" => "gpt-5.4-mini"}
        }
      },
      providers: %{
        "github-copilot" => %{
          "adapter" => "openai_compatible",
          "base_url" => "https://api.openai.com/v1",
          "auth_ref" => "github-copilot"
        }
      },
      mounts: %{},
      channels: %{}
    }

    assert {:ok, %{session_id: session_id, agent: "inspecting"}} =
             Surface.create_session(
               agent: "inspecting",
               provider: "prehen",
               model: "coder_default",
               prehen_home: prehen_home,
               user_config: user_config,
               test_pid: self()
             )

    assert_receive {:wrapper_opened,
                    %{
                      provider: "prehen",
                      model: "coder_default",
                      llm_route: "coder_default"
                    }}

    assert :ok = Surface.stop_session(session_id)
  end

  test "create_session resolves the fixed profile workspace when workspace is omitted", %{
    prehen_home: prehen_home
  } do
    expected_workspace = profile_workspace(prehen_home, "inspecting")

    assert {:ok, %{session_id: session_id, agent: "inspecting"}} =
             Surface.create_session(
               agent: "inspecting",
               prehen_home: prehen_home,
               test_pid: self()
             )

    assert_receive {:wrapper_opened,
                    %{
                      profile_name: "inspecting",
                      workspace: ^expected_workspace,
                      prompt: %{
                        workspace: %{
                          root_dir: ^expected_workspace,
                          policy: %{mode: "scoped"}
                        }
                      }
                    }}

    assert File.dir?(expected_workspace)
    assert Path.type(expected_workspace) == :absolute

    assert {:ok, %{workspace: ^expected_workspace, status: :attached}} =
             Surface.session_status(session_id)

    on_exit(fn -> :ok = Surface.stop_session(session_id) end)
  end

  test "create_session rejects ad hoc workspace overrides once profile workspaces are fixed", %{
    prehen_home: prehen_home
  } do
    assert {:error, %{reason: :workspace_override_not_supported}} =
             Surface.create_session(
               agent: "coder",
               prehen_home: prehen_home,
               workspace: "/tmp/other"
             )
  end

  test "create_session allows slow wrapper startup through the real session worker path", %{
    prehen_home: prehen_home
  } do
    started_at = System.monotonic_time(:millisecond)

    assert {:ok, %{session_id: session_id, agent: "slow_open"}} =
             Surface.create_session(agent: "slow_open", prehen_home: prehen_home)

    assert System.monotonic_time(:millisecond) - started_at >= 5_000
    assert is_binary(session_id)
    assert :ok = Surface.stop_session(session_id)
  end

  test "submit_message and session_status use gateway session ids", %{prehen_home: prehen_home} do
    assert {:ok, %{session_id: session_id}} =
             Surface.create_session(agent: "coder", prehen_home: prehen_home)

    on_exit(fn -> Surface.stop_session(session_id) end)

    assert {:ok, submit} = Surface.submit_message(session_id, "hello gateway")
    assert submit.status == :accepted
    assert submit.session_id == session_id
    assert is_binary(submit.request_id)

    assert {:ok, status} = Surface.session_status(session_id)
    assert status.session_id == session_id
    assert status.status == :running
    assert status.agent_name == "coder"
    assert is_binary(status.agent_session_id)
    refute Map.has_key?(status, :worker_pid)
  end

  test "session_status retains stopped and crashed terminal sessions", %{prehen_home: prehen_home} do
    assert {:ok, %{session_id: stopped_session_id}} =
             Surface.create_session(agent: "coder", prehen_home: prehen_home)

    assert :ok = Surface.stop_session(stopped_session_id)

    assert {:ok, stopped_status} = Surface.session_status(stopped_session_id)
    assert stopped_status.session_id == stopped_session_id
    assert stopped_status.status == :stopped
    assert stopped_status.agent_name == "coder"
    assert is_binary(stopped_status.agent_session_id)
    refute Map.has_key?(stopped_status, :worker_pid)

    assert {:ok, %{session_id: crashed_session_id}} =
             Surface.create_session(agent: "coder", prehen_home: prehen_home)

    assert {:ok, worker_pid} = SessionRegistry.fetch_worker(crashed_session_id)
    wrapper_pid = :sys.get_state(worker_pid).wrapper
    monitor_ref = Process.monitor(worker_pid)

    Process.exit(wrapper_pid, :kill)
    assert_receive {:DOWN, ^monitor_ref, :process, ^worker_pid, _reason}, 2_000

    assert {:ok, crashed_status} = Surface.session_status(crashed_session_id)
    assert crashed_status.session_id == crashed_session_id
    assert crashed_status.status == :crashed
    assert crashed_status.agent_name == "coder"
    assert is_binary(crashed_status.agent_session_id)
    refute Map.has_key?(crashed_status, :worker_pid)
  end

  test "run/2 on reused session correlates to its own request_id and returns complete trace", %{
    prehen_home: prehen_home
  } do
    assert {:ok, %{session_id: session_id}} =
             Surface.create_session(agent: "correlated_agent", prehen_home: prehen_home)

    on_exit(fn -> Surface.stop_session(session_id) end)

    assert {:ok, result} = Surface.run("do task", session_id: session_id, timeout_ms: 1_000)

    assert result.answer == "match:#{result.request_id}"

    matching =
      Enum.find(result.trace, fn event ->
        event.type == "session.output.delta" and
          (Map.get(event, :message_id) == result.request_id or
             get_in(event, [:payload, "message_id"]) == result.request_id)
      end)

    assert matching

    assert (Map.get(matching, :text) || get_in(matching, [:payload, "text"])) ==
             "match:#{result.request_id}"
  end

  @tag timeout: 4_000
  test "run/2 builds the frozen mount table from one config snapshot", %{
    prehen_home: prehen_home
  } do
    config_path = Path.join(prehen_home, "config.yaml")
    test_pid = self()

    write_config!(prehen_home, mount_config_yaml("/tmp/config_snapshot_a"))

    task =
      Task.async(fn ->
        Surface.run("do task",
          agent: "snapshot_agent",
          prehen_home: prehen_home,
          test_pid: test_pid,
          timeout_ms: 1_000
        )
      end)

    on_exit(fn ->
      if Process.alive?(task.pid) do
        Process.exit(task.pid, :kill)
      end
    end)

    assert_receive {:blocking_wrapper_open_session_started, %{mount_table: mount_table}, wrapper},
                   1_000

    session_mount_table =
      case mount_table do
        %{} = table ->
          table

        nil ->
          flunk("expected blocking wrapper to expose mount_table")
      end

    assert session_mount_table.mounts["/mounts/repo_main"].source == "/tmp/config_snapshot_a"

    File.write!(config_path, mount_config_yaml("/tmp/config_snapshot_b"))
    send(wrapper, :continue_open_session)

    assert {:ok, result} = Task.await(task, 2_000)

    assert result.answer == "match:#{result.request_id}"
    assert session_mount_table.mounts["/mounts/repo_main"].source == "/tmp/config_snapshot_a"
  end

  test "run/2 returns a structured error when attaching a missing gateway session" do
    assert {:error, %{type: :runtime_failed, reason: {:gateway_session_not_found, "missing"}}} =
             Surface.run("do task", session_id: "missing", timeout_ms: 100)
  end

  defp registry_state do
    profiles = [
      PiAgentFixture.profile("coder"),
      inspecting_profile(),
      PiAgentFixture.profile("correlated_agent",
        label: "Correlated Agent",
        description: "correlated_agent profile",
        implementation: "correlated_impl",
        prompt_profile: "correlated_default"
      ),
      PiAgentFixture.profile("snapshot_agent",
        label: "Snapshot Agent",
        description: "snapshot_agent profile",
        implementation: "snapshot_impl",
        prompt_profile: "snapshot_default"
      )
      |> Map.put(:metadata, %{
        mounts: [
          %{ref: "repo_main", target: "/mounts/repo_main"}
        ]
      }),
      PiAgentFixture.profile("slow_open",
        label: "Slow Open",
        description: "slow_open profile",
        implementation: "slow_open_impl",
        prompt_profile: "slow_default"
      ),
      PiAgentFixture.profile("builtin_agent",
        label: "Builtin Agent",
        description: "builtin_agent profile",
        implementation: "builtin_nif_impl",
        prompt_profile: "builtin_default"
      )
    ]

    implementations = [
      PiAgentFixture.implementation("coder"),
      PiAgentFixture.implementation("inspecting", %{},
        name: "inspecting_impl",
        wrapper: InspectingWrapper
      ),
      %Implementation{
        name: "correlated_impl",
        command: "noop",
        args: [],
        env: %{},
        wrapper: CorrelatingWrapper
      },
      %Implementation{
        name: "snapshot_impl",
        command: "noop",
        args: [],
        env: %{},
        wrapper: BlockingOpenCorrelatingWrapper
      },
      PiAgentFixture.implementation("slow_open", %{},
        name: "slow_open_impl",
        wrapper: SlowOpenWrapper
      ),
      %Implementation{
        name: "builtin_nif_impl",
        transport: :nif,
        command: nil,
        args: [],
        env: %{},
        opts: %{},
        wrapper: CorrelatingWrapper
      }
    ]

    PiAgentFixture.registry_state(profiles, implementations)
  end

  defp write_profile_home!(prehen_home, profile_name) do
    profile_dir = profile_workspace(prehen_home, profile_name)
    File.mkdir_p!(profile_dir)
    File.write!(Path.join(profile_dir, "SOUL.md"), "SOUL for #{profile_name}.\n")
    File.write!(Path.join(profile_dir, "AGENTS.md"), "AGENTS for #{profile_name}.\n")
  end

  defp write_config!(prehen_home, contents) do
    File.mkdir_p!(prehen_home)
    File.write!(Path.join(prehen_home, "config.yaml"), contents)
  end

  defp profile_workspace(prehen_home, profile_name) do
    Path.join([prehen_home, "profiles", profile_name])
  end

  defp tmp_prehen_home(label) do
    Path.join(
      System.tmp_dir!(),
      "prehen_surface_#{label}_#{System.unique_integer([:positive])}"
    )
  end

  defp restore_prehen_home(nil), do: System.delete_env("PREHEN_HOME")
  defp restore_prehen_home(value), do: System.put_env("PREHEN_HOME", value)

  defp mount_config_yaml(source) do
    """
    mounts:
      repo_main:
        type: local
        source: #{source}
        access: read_write
    profiles: []
    providers: {}
    channels: {}
    """
  end

  defp inspecting_profile do
    PiAgentFixture.profile("inspecting",
      label: "Inspecting",
      description: "Inspecting profile",
      implementation: "inspecting_impl",
      prompt_profile: "coder_default"
    )
    |> Map.put(:metadata, %{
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
    })
  end

  defp expected_mcp_capabilities do
    Prehen.Tools.Names.all()
  end
end
