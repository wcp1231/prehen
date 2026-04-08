defmodule Prehen.Agents.Runtime.EventProjectorTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.EventProjector

  test "projects message_update text_delta into session.output.delta" do
    raw = %{
      "type" => "message_update",
      "message" => %{"role" => "assistant", "content" => []},
      "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hi"}
    }

    assert {:ok, events} = EventProjector.project(raw, message_id: "msg_1")

    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "hi"}
             }
           ]
  end

  test "projects agent_end into session.output.completed when assistant content is present" do
    raw = %{
      "type" => "agent_end",
      "messages" => [
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "ping"}]},
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "pong"}]}
      ]
    }

    assert {:ok, [%{"type" => "session.output.completed"} = event]} =
             EventProjector.project(raw, message_id: "msg_2")

    assert event["payload"] == %{"message_id" => "msg_2"}
  end

  test "rejects agent_end without assistant content" do
    assert {:error, :contract_failed} =
             EventProjector.project(%{"type" => "agent_end", "messages" => []}, message_id: "msg_3")
  end

  test "ignored event types stay ignored" do
    assert {:ok, []} = EventProjector.project(%{"type" => "agent_start"}, message_id: "msg_4")
    assert {:ok, []} = EventProjector.project(%{"type" => "tool_execution_begin"}, message_id: "msg_4")
  end
end
