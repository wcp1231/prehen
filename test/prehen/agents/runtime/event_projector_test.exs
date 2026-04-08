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

  test "projects agent_end into session.output.completed" do
    assert {:ok, [%{"type" => "session.output.completed"} = event]} =
             EventProjector.project(%{"type" => "agent_end", "messages" => []}, message_id: "msg_2")

    assert event["payload"] == %{"message_id" => "msg_2"}
  end
end

