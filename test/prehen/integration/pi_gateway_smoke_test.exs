defmodule Prehen.Integration.PiGatewaySmokeTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Wrappers.PiCodingAgent

  @enable_env "PREHEN_REAL_PI_GATEWAY_SMOKE"
  @enabled? System.get_env(@enable_env) in ["1", "true", "TRUE", "yes", "YES", "on", "ON"]

  @moduletag timeout: 60_000
  @moduletag skip:
               if(
                 @enabled?,
               do: false,
               else:
                   "set #{@enable_env}=1 to run the current single-shot pi-json-v1 gateway smoke with a fake upstream provider"
               )

  test "real pi can round-trip through the local prehen gateway on the current single-shot pi-json-v1 path" do
    previous_prehen_home = System.get_env("PREHEN_HOME")
    prehen_home = tmp_path("pi_gateway_smoke_home")
    workspace = tmp_path("pi_gateway_smoke_workspace")
    bypass = Bypass.open()

    write_gateway_home!(prehen_home, bypass.port)
    System.put_env("PREHEN_HOME", prehen_home)

    on_exit(fn ->
      case previous_prehen_home do
        nil -> System.delete_env("PREHEN_HOME")
        value -> System.put_env("PREHEN_HOME", value)
      end

      File.rm_rf(prehen_home)
      File.rm_rf(workspace)
    end)

    Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "gpt-4.1-mini"

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "chatcmpl_pi_gateway_smoke",
          "object" => "chat.completion",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "gateway smoke ok"},
              "finish_reason" => "stop"
            }
          ]
        })
      )
    end)

    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "prehen",
      model: "prehen/coder_default",
      llm_route: "coder_default",
      prompt_profile: "coder_default",
      workspace_policy: %{mode: "scoped"},
      implementation: real_pi_implementation(),
      workspace: workspace,
      profile_dir: workspace,
      system_prompt: "You are Prehen smoke."
    }

    assert real_pi_implementation().args == ["--mode", "json"]
    assert {:ok, wrapper} = PiCodingAgent.start_link(session_config: session_config)

    assert {:ok, %{agent_session_id: agent_session_id}} =
             PiCodingAgent.open_session(wrapper, %{
               gateway_session_id: "gw_pi_gateway_smoke",
               provider: "prehen",
               model: "prehen/coder_default",
               prompt_profile: "coder_default"
             })

    assert :ok =
             PiCodingAgent.send_message(wrapper, %{
               agent_session_id: agent_session_id,
               message_id: "msg_pi_gateway_smoke",
               parts: [%{type: "text", text: "say hello"}]
             })

    # This smoke proves the current single-shot round-trip path only; it does not validate broader runtime input streaming or future contract variants.
    assert {:ok, "gateway smoke ok"} = collect_output(wrapper, "msg_pi_gateway_smoke")
    assert :ok = PiCodingAgent.stop(wrapper)
  end

  defp collect_output(wrapper, message_id, acc \\ "")

  defp collect_output(wrapper, message_id, acc) do
    case PiCodingAgent.recv_event(wrapper, 15_000) do
      {:ok,
       %{
         "type" => "session.output.delta",
         "payload" => %{"message_id" => ^message_id, "text" => text}
       }} ->
        collect_output(wrapper, message_id, acc <> text)

      {:ok, %{"type" => "session.output.completed", "payload" => %{"message_id" => ^message_id}}} ->
        {:ok, acc}

      {:ok,
       %{
         "type" => "session.error",
         "payload" => %{"message_id" => ^message_id, "reason" => reason}
       }} ->
        {:error, reason}

      {:ok, _other} ->
        collect_output(wrapper, message_id, acc)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_gateway_home!(prehen_home, upstream_port) do
    File.mkdir_p!(prehen_home)

    File.write!(Path.join(prehen_home, "config.yaml"), """
    providers:
      openai:
        adapter: openai_compatible
        base_url: http://127.0.0.1:#{upstream_port}
        auth_ref: openai
    llm_routes:
      coder_default:
        primary:
          provider: openai
          model: gpt-4.1-mini
    profiles: []
    channels: {}
    mounts: {}
    runtimes: {}
    """)

    File.mkdir_p!(Path.join([prehen_home, "providers", "openai"]))

    File.write!(
      Path.join([prehen_home, "providers", "openai", "credentials.json"]),
      Jason.encode!(%{type: "api_key", api_key: "sk-prehen-smoke"})
    )
  end

  defp real_pi_implementation do
    %Implementation{
      name: "pi_coding_agent",
      command: "pi",
      args: ["--mode", "json"],
      env: %{},
      wrapper: PiCodingAgent
    }
  end

  defp tmp_path(label) do
    path =
      Path.join(
        System.tmp_dir!(),
        "prehen_#{label}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    path
  end
end
