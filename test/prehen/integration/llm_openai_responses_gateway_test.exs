defmodule Prehen.Integration.LLMOpenAIResponsesGatewayTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  setup do
    previous_prehen_home = System.get_env("PREHEN_HOME")

    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_llm_openai_responses_gateway_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(prehen_home)
    bypass = Bypass.open()

    File.write!(Path.join(prehen_home, "config.yaml"), """
    providers:
      openai:
        adapter: openai_compatible
        base_url: http://127.0.0.1:#{bypass.port}
        auth_ref: openai
    llm_routes:
      coder_default:
        primary:
          provider: openai
          model: gpt-5
    profiles: []
    channels: {}
    mounts: {}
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

  test "POST /llm/openai/v1/responses routes through the responses upstream contract", %{
    conn: conn,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/responses", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "gpt-5"

      assert decoded["input"] == [
               %{
                 "role" => "user",
                 "content" => [%{"type" => "input_text", "text" => "hello"}]
               }
             ]

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "resp_123",
          "object" => "response",
          "model" => "gpt-5",
          "status" => "completed",
          "output_text" => "ok",
          "output" => [
            %{
              "type" => "message",
              "role" => "assistant",
              "content" => [%{"type" => "output_text", "text" => "ok"}]
            }
          ],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2}
        })
      )
    end)

    conn =
      post(conn, "/llm/openai/v1/responses", %{
        "model" => "openai/gpt-5",
        "input" => "hello"
      })

    assert %{
             "id" => "resp_123",
             "object" => "response",
             "model" => "gpt-5",
             "status" => "completed",
             "output_text" => "ok",
             "output" => [
               %{
                 "type" => "message",
                 "role" => "assistant",
                 "content" => [%{"type" => "output_text", "text" => "ok"}]
               }
             ]
           } = json_response(conn, 200)
  end

  test "POST /llm/openai/v1/responses streams responses-compatible events", %{
    conn: conn,
    bypass: bypass
  } do
    upstream_body = """
    event: response.output_text.delta
    data: {"event":"response.output_text.delta","delta":"hello"}

    event: response.completed
    data: {"event":"response.completed"}

    data: [DONE]

    """

    Bypass.expect_once(bypass, "POST", "/responses", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["stream"] == true

      assert decoded["input"] == [
               %{
                 "role" => "user",
                 "content" => [%{"type" => "input_text", "text" => "hello"}]
               }
             ]

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
      |> Plug.Conn.resp(200, upstream_body)
    end)

    conn =
      post(conn, "/llm/openai/v1/responses", %{
        "model" => "openai/gpt-5",
        "stream" => true,
        "input" => "hello"
      })

    body = response(conn, 200)

    assert body =~ "event: response.output_item.added"
    assert body =~ ~s("id":"msg_prehen")
    assert body =~ ~s("type":"message")
    assert body =~ "event: response.content_part.added"
    assert body =~ "event: response.output_text.delta"
    assert body =~ ~s("delta":"hello")
    assert body =~ "event: response.output_text.done"
    assert body =~ ~s("text":"hello")
    assert body =~ "event: response.content_part.done"
    assert body =~ "event: response.output_item.done"
    assert body =~ "event: response.completed"
    assert body =~ "data: [DONE]"
  end

  test "POST /llm/openai/v1/responses skips malformed empty tool call chunks", %{
    conn: conn,
    bypass: bypass
  } do
    upstream_body = """
    event: response.output_item.added
    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"","call_id":"","name":"","arguments":""}}

    event: response.completed
    data: {"type":"response.completed","response":{"status":"completed"}}

    data: [DONE]

    """

    Bypass.expect_once(bypass, "POST", "/responses", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
      |> Plug.Conn.resp(200, upstream_body)
    end)

    conn =
      post(conn, "/llm/openai/v1/responses", %{
        "model" => "openai/gpt-5",
        "stream" => true,
        "input" => "hello"
      })

    body = response(conn, 200)

    refute body =~ ~s("name":"")
    refute body =~ ~s("call_id":"")
    assert body =~ "event: response.completed"
  end

  test "POST /llm/openai/v1/responses accepts responses-native tools and tool_choice", %{
    conn: conn,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/responses", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["tools"] == [
               %{
                 "type" => "function",
                 "name" => "read",
                 "description" => "Read a file",
                 "parameters" => %{
                   "type" => "object",
                   "properties" => %{
                     "path" => %{"type" => "string"}
                   },
                   "required" => ["path"],
                   "additionalProperties" => false
                 },
                 "strict" => true
               }
             ]

      assert decoded["tool_choice"] == %{
               "type" => "function",
               "name" => "read"
             }

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "resp_tool_123",
          "object" => "response",
          "model" => "gpt-5",
          "status" => "completed",
          "output" => [
            %{
              "type" => "function_call",
              "call_id" => "call_123",
              "name" => "read",
              "arguments" => "{\"path\":\"/tmp/demo.txt\"}"
            }
          ]
        })
      )
    end)

    conn =
      post(conn, "/llm/openai/v1/responses", %{
        "model" => "openai/gpt-5",
        "input" => "read file",
        "tools" => [
          %{
            "type" => "function",
            "name" => "read",
            "description" => "Read a file",
            "parameters" => %{
              "type" => "object",
              "properties" => %{
                "path" => %{"type" => "string"}
              },
              "required" => ["path"]
            }
          }
        ],
        "tool_choice" => %{
          "type" => "function",
          "name" => "read"
        }
      })

    assert %{
             "id" => "resp_tool_123",
             "object" => "response",
             "output" => [
               %{
                 "type" => "function_call",
                 "call_id" => "call_123",
                 "name" => "read",
                 "arguments" => "{\"path\":\"/tmp/demo.txt\"}"
               }
             ]
           } = json_response(conn, 200)
  end

  test "POST /compat/openai/v1/responses is no longer routed", %{conn: conn} do
    conn =
      post(conn, "/compat/openai/v1/responses", %{
        "model" => "openai/gpt-5",
        "input" => "hello"
      })

    assert response(conn, 404)
  end
end
