defmodule Prehen.Agents.Wrappers.PiJsonV1Test do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Wrappers.PiJsonV1

  test "accepts a valid session header as the first non-empty line" do
    state = PiJsonV1.new_run(message_id: "msg_1")

    assert {:ok, state} =
             PiJsonV1.consume_stdout(
               state,
               ~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}\n)
             )

    assert state.header_seen?
  end

  test "projects assistant text deltas into canonical output events" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    assert {:ok, state,
            [
              %{
                "type" => "session.output.delta",
                "payload" => %{"message_id" => "msg_1", "text" => "hello"}
              }
            ]} =
             PiJsonV1.consume_stdout(
               state,
               ~s({"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"hello"}}\n)
             )

    assert state.assistant_text == "hello"
  end

  test "buffers partial stdout lines across chunks and completes on the second chunk" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    first_chunk =
      ~s({"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_)

    assert {:ok, buffered_state} = PiJsonV1.consume_stdout(state, first_chunk)
    assert buffered_state.buffer == first_chunk

    second_chunk =
      ~s(delta","delta":"hello"}}\n{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"hello"}]}]}\n)

    assert {:completed, next_state,
            [
              %{
                "type" => "session.output.delta",
                "payload" => %{"message_id" => "msg_1", "text" => "hello"}
              },
              %{
                "type" => "session.output.completed",
                "payload" => %{"message_id" => "msg_1"}
              }
            ]} =
             PiJsonV1.consume_stdout(buffered_state, second_chunk)

    assert next_state.completed?
    assert next_state.assistant_text == "hello"
  end

  test "ignores documented lifecycle and queue events that do not affect output" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"agent_start"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"message_start"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"turn_start"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"turn_end"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"queue_update","steering":[],"followUp":[]}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"compaction_start","reason":"threshold"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"compaction_end"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"auto_retry_start"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"auto_retry_end"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"tool_execution_started"}\n))
    assert {:ok, _state} = PiJsonV1.consume_stdout(state, ~s({"type":"tool_execution_completed"}\n))
  end

  test "rejects post-terminal noise in the same stdout chunk" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    chunk =
      ~s({"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"done"}]}]}\n{"type":"turn_end"}\n)

    assert {:error, :contract_failed} = PiJsonV1.consume_stdout(state, chunk)
  end

  test "rejects unknown event types after the header" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    assert {:error, :contract_failed} =
             PiJsonV1.consume_event(state, %{"type" => "post_agent_end_ping"})
  end

  test "completes only on agent_end and returns the final assistant text" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))
      |> Map.put(:assistant_text, "done")

    assert {:ok, state,
            [
              %{
                "type" => "session.output.delta",
                "payload" => %{"message_id" => "msg_1", "text" => "still-working"}
              }
            ]} =
             PiJsonV1.consume_stdout(
               state,
               ~s({"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"still-working"}}\n)
             )

    assert {:ok, state} =
             PiJsonV1.consume_stdout(
               state,
               ~s({"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"done"}]}}\n)
             )

    assert {:ok, _state} =
             PiJsonV1.consume_stdout(state, ~s({"type":"turn_end"}\n))

    refute state.completed?

    assert {:completed, state,
            [
              %{
                "type" => "session.output.completed",
                "payload" => %{"message_id" => "msg_1"}
              }
            ]} =
             PiJsonV1.consume_stdout(
               state,
               ~s({"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"done"}]}]}\n)
             )

    assert state.completed?
  end

  test "rejects agent_end without assistant messages payload" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))
      |> Map.put(:assistant_text, "stale")

    assert {:error, :contract_failed} =
             PiJsonV1.consume_stdout(
               state,
               ~s({"type":"agent_end","messages":[{"role":"user","content":[{"type":"text","text":"ignored"}]}]}\n)
             )
  end
end
