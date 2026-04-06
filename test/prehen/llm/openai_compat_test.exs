defmodule Prehen.LLM.OpenAICompatTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.OpenAICompat
  alias ReqLLM.{StreamChunk, StreamResponse}

  test "encodes streaming tool call fragments without collapsing them to empty json arguments" do
    response = %StreamResponse{
      stream: [
        StreamChunk.tool_call("read", %{}, %{id: "call_read_1", index: 0}),
        StreamChunk.meta(%{
          tool_call_args: %{index: 0, fragment: ~s({"path":"/workspace/README.md"})}
        }),
        StreamChunk.meta(%{finish_reason: :tool_calls})
      ],
      metadata_handle: make_ref(),
      cancel: fn -> :ok end,
      model: %{id: "gpt-4.1-mini"},
      context: %{}
    }

    encoded =
      OpenAICompat.encode_chat_result(%{mode: :stream, model: "gpt-4.1-mini", response: response})

    refute encoded.body =~ ~s("arguments":"{}")
    assert encoded.body =~ ~s("name":"read")
    assert encoded.body =~ ~s("arguments":"{\\\"path\\\":\\\"/workspace/README.md\\\"}")
    assert encoded.body =~ ~s("finish_reason":"tool_calls")
  end
end
