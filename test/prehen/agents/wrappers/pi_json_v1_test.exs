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
             PiJsonV1.consume_event(
               state,
               %{
                 "type" => "message_update",
                 "message" => %{"role" => "assistant", "content" => []},
                 "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hello"}
               }
             )

    assert state.assistant_text == "hello"
  end

  test "ignores documented lifecycle and queue events that do not affect output" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    assert {:ok, _state, []} = PiJsonV1.consume_event(state, %{"type" => "agent_start"})
    assert {:ok, _state, []} = PiJsonV1.consume_event(state, %{"type" => "turn_start"})

    assert {:ok, _state, []} =
             PiJsonV1.consume_event(state, %{"type" => "queue_update", "steering" => [], "followUp" => []})

    assert {:ok, _state, []} =
             PiJsonV1.consume_event(state, %{"type" => "compaction_start", "reason" => "threshold"})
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

    assert {:completed, state,
            [
              %{
                "type" => "session.output.completed",
                "payload" => %{"message_id" => "msg_1"}
              }
            ]} =
             PiJsonV1.consume_event(
               state,
               %{
                 "type" => "agent_end",
                 "messages" => [%{"role" => "assistant", "content" => [%{"type" => "text", "text" => "done"}]}]
               }
             )

    assert state.completed?
  end
end
