defmodule Prehen.LLM.OpenAIResponsesCompatTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.OpenAIResponsesCompat
  alias ReqLLM.{Message, Response}
  alias ReqLLM.Message.ContentPart

  test "encodes non-stream responses without duplicating output_text when req_llm has already aggregated both response fields" do
    response = %Response{
      id: "resp_123",
      model: "gpt-5",
      context: %ReqLLM.Context{messages: []},
      message: %Message{
        role: :assistant,
        content: [%ContentPart{type: :text, text: "okok"}],
        metadata: %{}
      },
      object: nil,
      stream?: false,
      stream: nil,
      usage: %{input_tokens: 3, output_tokens: 2},
      finish_reason: :stop,
      provider_meta: %{}
    }

    encoded =
      OpenAIResponsesCompat.encode_response_result(%{
        mode: :non_stream,
        model: "gpt-5",
        response: response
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
           } = Jason.decode!(encoded.body)
  end

  test "normalize_request drops malformed empty function call items" do
    assert {:ok, normalized} =
             OpenAIResponsesCompat.normalize_request(%{
               "model" => "yunwu/gpt-5.4-mini",
               "input" => [
                 %{
                   "type" => "function_call",
                   "call_id" => "",
                   "name" => "",
                   "arguments" => "null"
                 },
                 %{
                   "type" => "function_call_output",
                   "call_id" => "",
                   "output" => "ignored"
                 },
                 %{
                   "role" => "user",
                   "content" => [%{"type" => "input_text", "text" => "hello"}]
                 }
               ]
             })

    assert normalized["messages"] == [%{"role" => "user", "content" => [%{"type" => "text", "text" => "hello"}]}]
  end
end
