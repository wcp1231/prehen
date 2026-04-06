defmodule Prehen.Integration.LLMOpenAIGatewayTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  setup do
    previous_prehen_home = System.get_env("PREHEN_HOME")

    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_llm_openai_gateway_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(prehen_home)
    bypass = Bypass.open()

    File.write!(Path.join(prehen_home, "config.yaml"), """
    providers:
      acme-openai:
        adapter: openai_compatible
        base_url: http://127.0.0.1:#{bypass.port}
      openai:
        adapter: openai_compatible
        base_url: http://127.0.0.1:#{bypass.port}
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
      Jason.encode!(%{type: "api_key", api_key: "sk-test"})
    )

    System.put_env("PREHEN_HOME", prehen_home)

    on_exit(fn ->
      case previous_prehen_home do
        nil -> System.delete_env("PREHEN_HOME")
        value -> System.put_env("PREHEN_HOME", value)
      end

      File.rm_rf(prehen_home)
    end)

    %{conn: build_conn(), bypass: bypass}
  end

  test "POST /compat/openai/v1/chat/completions routes prehen/coder_default through the configured route",
       %{
         conn: conn,
         bypass: bypass
       } do
    Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "gpt-4.1-mini"

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "chatcmpl_test",
          "object" => "chat.completion",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "ok"},
              "finish_reason" => "stop"
            }
          ]
        })
      )
    end)

    conn =
      post(conn, "/compat/openai/v1/chat/completions", %{
        "model" => "prehen/coder_default",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn, 200)
  end

  test "POST /compat/openai/v1/chat/completions accepts direct provider/model refs",
       %{
         conn: conn,
         bypass: bypass
       } do
    Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "gpt-4.1-mini"

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "chatcmpl_direct",
          "object" => "chat.completion",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "direct"},
              "finish_reason" => "stop"
            }
          ]
        })
      )
    end)

    conn =
      post(conn, "/compat/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert %{"choices" => [%{"message" => %{"content" => "direct"}}]} = json_response(conn, 200)
  end

  test "POST /compat/openai/v1/chat/completions rejects bare model ids", %{conn: conn} do
    conn =
      post(conn, "/compat/openai/v1/chat/completions", %{
        "model" => "gpt-4.1-mini",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert %{
             "error" => %{
               "code" => "invalid_model_ref",
               "type" => "invalid_request_error",
               "message" => "Invalid model reference"
             }
           } = json_response(conn, 400)
  end

  test "POST /compat/openai/v1/chat/completions rejects malformed payloads with 400", %{
    conn: conn
  } do
    conn =
      post(conn, "/compat/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "messages" => "not-a-list"
      })

    assert %{
             "error" => %{
               "code" => "invalid_request",
               "type" => "invalid_request_error",
               "message" => "Invalid request"
             }
           } = json_response(conn, 400)
  end
end
