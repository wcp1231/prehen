defmodule Prehen.Providers.Adapters.ReqLLMTest do
  use ExUnit.Case, async: false

  alias Prehen.LLM.Provider
  alias Prehen.Providers.Adapters.ReqLLM, as: ReqLLMAdapter
  alias ReqLLM.{Response, StreamResponse}

  test "preserves base_url path prefixes for openai-compatible providers" do
    bypass = Bypass.open()

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "gpt-4.1-mini"

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "chatcmpl_adapter",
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

    provider = %Provider{
      name: "custom-openai",
      adapter: :openai_compatible,
      base_url: "http://127.0.0.1:#{bypass.port}/v1",
      auth_ref: "custom-openai"
    }

    credential = %{type: "api_key", api_key: "sk-test"}

    payload = %{
      "model" => "gpt-4.1-mini",
      "messages" => [%{"role" => "user", "content" => "hello"}]
    }

    assert {:ok, %{mode: :non_stream, model: "gpt-4.1-mini", response: response}} =
             ReqLLMAdapter.chat_completion(provider, credential, payload)

    assert Response.text(response) == "ok"
  end

  test "returns a req_llm stream response when stream is true" do
    bypass = Bypass.open()

    upstream_body = """
    data: {"id":"chatcmpl_stream","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"hello"},"finish_reason":null}]}

    data: {"id":"chatcmpl_stream","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":" world"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}

    data: [DONE]

    """

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "gpt-4.1-mini"
      assert decoded["stream"] == true

      conn
      |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
      |> Plug.Conn.resp(200, upstream_body)
    end)

    provider = %Provider{
      name: "custom-openai",
      adapter: :openai_compatible,
      base_url: "http://127.0.0.1:#{bypass.port}/v1",
      auth_ref: "custom-openai"
    }

    credential = %{type: "api_key", api_key: "sk-test"}

    payload = %{
      "model" => "gpt-4.1-mini",
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "hello"}]
    }

    assert {:ok, %{mode: :stream, model: "gpt-4.1-mini", response: stream_response}} =
             ReqLLMAdapter.chat_completion(provider, credential, payload)

    assert StreamResponse.text(stream_response) == "hello world"
  end

  test "passes tools and tool_choice through to upstream openai-compatible providers" do
    bypass = Bypass.open()

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "gpt-4.1-mini"
      assert decoded["tool_choice"] == "required"

      assert decoded["tools"] == [
               %{
                 "type" => "function",
                 "function" => %{
                   "name" => "read_file",
                   "description" => "Read a file",
                   "parameters" => %{
                     "type" => "object",
                     "properties" => %{
                       "path" => %{"type" => "string", "description" => "Absolute path"}
                     },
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

    provider = %Provider{
      name: "custom-openai",
      adapter: :openai_compatible,
      base_url: "http://127.0.0.1:#{bypass.port}/v1",
      auth_ref: "custom-openai"
    }

    credential = %{type: "api_key", api_key: "sk-test"}

    payload = %{
      "model" => "gpt-4.1-mini",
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
              "properties" => %{
                "path" => %{"type" => "string", "description" => "Absolute path"}
              },
              "required" => ["path"]
            }
          }
        }
      ]
    }

    assert {:ok, %{mode: :non_stream, response: response}} =
             ReqLLMAdapter.chat_completion(provider, credential, payload)

    assert Response.text(response) == ""

    assert Response.tool_calls(response) == [
             %ReqLLM.ToolCall{
               id: "call_123",
               type: "function",
               function: %{
                 name: "read_file",
                 arguments: "{\"path\":\"/tmp/demo.txt\"}"
               }
             }
           ]
  end

  test "passes assistant tool_calls and tool messages through to upstream continuation turns" do
    bypass = Bypass.open()

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["messages"] == [
               %{"role" => "user", "content" => "read the file"},
               %{
                 "role" => "assistant",
                 "content" => "",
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
               %{
                 "role" => "tool",
                 "tool_call_id" => "call_123",
                 "content" => "file contents"
               }
             ]

      Plug.Conn.resp(
        conn,
        200,
        Jason.encode!(%{
          "id" => "chatcmpl_tool_followup",
          "object" => "chat.completion",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "done"},
              "finish_reason" => "stop"
            }
          ]
        })
      )
    end)

    provider = %Provider{
      name: "custom-openai",
      adapter: :openai_compatible,
      base_url: "http://127.0.0.1:#{bypass.port}/v1",
      auth_ref: "custom-openai"
    }

    credential = %{type: "api_key", api_key: "sk-test"}

    payload = %{
      "model" => "gpt-4.1-mini",
      "messages" => [
        %{"role" => "user", "content" => "read the file"},
        %{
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
        %{
          "role" => "tool",
          "tool_call_id" => "call_123",
          "content" => "file contents"
        }
      ]
    }

    assert {:ok, %{mode: :non_stream, response: response}} =
             ReqLLMAdapter.chat_completion(provider, credential, payload)

    assert Response.text(response) == "done"
  end
end
