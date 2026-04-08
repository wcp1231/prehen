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

  test "POST /llm/openai/v1/chat/completions routes prehen/coder_default through the configured route",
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
      post(conn, "/llm/openai/v1/chat/completions", %{
        "model" => "prehen/coder_default",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn, 200)
  end

  test "POST /llm/openai/v1/chat/completions accepts direct provider/model refs",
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
      post(conn, "/llm/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert %{"choices" => [%{"message" => %{"content" => "direct"}}]} = json_response(conn, 200)
  end

  test "POST /llm/openai/v1/chat/completions rejects bare model ids", %{conn: conn} do
    conn =
      post(conn, "/llm/openai/v1/chat/completions", %{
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

  test "POST /llm/openai/v1/chat/completions rejects malformed payloads with 400", %{
    conn: conn
  } do
    conn =
      post(conn, "/llm/openai/v1/chat/completions", %{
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

  test "POST /llm/openai/v1/chat/completions bridges req_llm responses into openai-compatible json",
       %{
         conn: conn,
         bypass: bypass
       } do
    Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "chatcmpl_passthrough",
          "object" => "chat.completion",
          "created" => 1_744_000_000,
          "model" => "gpt-4.1-mini",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "ok"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{
            "prompt_tokens" => 3,
            "completion_tokens" => 2,
            "total_tokens" => 5
          },
          "system_fingerprint" => "fp_test"
        })
      )
    end)

    conn =
      post(conn, "/llm/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert %{
             "id" => "chatcmpl_passthrough",
             "object" => "chat.completion",
             "model" => "gpt-4.1-mini",
             "choices" => [%{"message" => %{"content" => "ok"}, "finish_reason" => "stop"}],
             "usage" => %{
               "prompt_tokens" => 3,
               "completion_tokens" => 2,
               "total_tokens" => 5
             }
           } = json_response(conn, 200)

    assert Plug.Conn.get_resp_header(conn, "content-type")
           |> Enum.any?(&String.starts_with?(&1, "application/json"))
  end

  test "POST /llm/openai/v1/chat/completions bridges req_llm streams into openai-compatible sse",
       %{
         conn: conn,
         bypass: bypass
       } do
    upstream_body = """
    data: {"id":"chatcmpl_stream","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":null}]}

    data: [DONE]

    """

    Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["stream"] == true

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
      |> Plug.Conn.resp(200, upstream_body)
    end)

    conn =
      post(conn, "/llm/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    body = response(conn, 200)

    assert body =~ ~s("object":"chat.completion.chunk")
    assert body =~ ~s("model":"gpt-4.1-mini")
    assert body =~ ~s("content":"ok")
    assert body =~ "data: [DONE]"

    assert Plug.Conn.get_resp_header(conn, "content-type")
           |> Enum.any?(&String.starts_with?(&1, "text/event-stream"))
  end

  test "POST /llm/openai/v1/chat/completions preserves streaming tool call argument fragments",
       %{
         conn: conn,
         bypass: bypass
       } do
    upstream_body = """
    data: {"id":"chatcmpl_stream","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_read_1","type":"function","function":{"name":"read","arguments":""}}]},"finish_reason":null}]}

    data: {"id":"chatcmpl_stream","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"path\\":\\"/workspace/README.md\\"}"}}]},"finish_reason":"tool_calls"}]}

    data: [DONE]

    """

    Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["stream"] == true

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
      |> Plug.Conn.resp(200, upstream_body)
    end)

    conn =
      post(conn, "/llm/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "read the file"}]
      })

    body = response(conn, 200)

    refute body =~ ~s("arguments":"{}")
    assert body =~ ~s("name":"read")
    assert body =~ ~s("arguments":"")
    assert body =~ ~s("arguments":"{\\\"path\\\":\\\"/workspace/README.md\\\"}")
    assert body =~ ~s("finish_reason":"tool_calls")
    assert body =~ "data: [DONE]"
  end

  test "POST /llm/openai/v1/chat/completions preserves tool-calling semantics", %{
    conn: conn,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["tool_choice"] == "required"

      assert decoded["tools"] == [
               %{
                 "type" => "function",
                 "function" => %{
                   "name" => "read_file",
                   "description" => "Read a file",
                   "parameters" => %{
                     "type" => "object",
                     "properties" => %{"path" => %{"type" => "string"}},
                     "required" => ["path"]
                   }
                 }
               }
             ]

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "chatcmpl_tool_call",
          "object" => "chat.completion",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{
                "role" => "assistant",
                "content" => nil,
                "tool_calls" => [
                  %{
                    "id" => "call_123",
                    "type" => "function",
                    "function" => %{
                      "name" => "read_file",
                      "arguments" => "{\"path\":\"/tmp/demo.txt\"}"
                    }
                  }
                ]
              },
              "finish_reason" => "tool_calls"
            }
          ]
        })
      )
    end)

    conn =
      post(conn, "/llm/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "messages" => [%{"role" => "user", "content" => "read the file"}],
        "tool_choice" => "required",
        "tools" => [
          %{
            "type" => "function",
            "function" => %{
              "name" => "read_file",
              "description" => "Read a file",
              "parameters" => %{
                "type" => "object",
                "properties" => %{"path" => %{"type" => "string"}},
                "required" => ["path"]
              }
            }
          }
        ]
      })

    assert %{
             "choices" => [
               %{
                 "finish_reason" => "tool_calls",
                 "message" => %{
                   "content" => nil,
                   "role" => "assistant",
                   "tool_calls" => [
                     %{
                       "id" => "call_123",
                       "type" => "function",
                       "function" => %{
                         "name" => "read_file",
                         "arguments" => "{\"path\":\"/tmp/demo.txt\"}"
                       }
                     }
                   ]
                 }
               }
             ]
           } = json_response(conn, 200)
  end

  test "POST /compat/openai/v1/chat/completions is no longer routed", %{conn: conn} do
    conn =
      post(conn, "/compat/openai/v1/chat/completions", %{
        "model" => "openai/gpt-4.1-mini",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert response(conn, 404)
  end
end
