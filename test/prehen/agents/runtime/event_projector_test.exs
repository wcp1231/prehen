defmodule Prehen.Agents.Runtime.EventProjectorTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.EventProjector

  test "passes through canonical session.* events" do
    raw = %{
      "type" => "session.output.delta",
      "payload" => %{"message_id" => "msg_0", "text" => "hi"}
    }

    assert {:ok, [^raw]} = EventProjector.project(raw, message_id: "msg_ignored")
  end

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

  test "project_for_parser returns structured info for message_update deltas" do
    raw = %{
      "type" => "message_update",
      "message" => %{"role" => "assistant", "content" => []},
      "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hi"}
    }

    assert {:ok,
            %{
              events: [
                %{
                  "type" => "session.output.delta",
                  "payload" => %{"message_id" => "msg_1", "text" => "hi"}
                }
              ],
              append_text: "hi",
              replace_text: nil,
              completed?: false
            }} = EventProjector.project_for_parser(raw, message_id: "msg_1")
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

  test "project_for_parser returns completion marker and assistant text replacement for agent_end" do
    raw = %{
      "type" => "agent_end",
      "messages" => [
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "pong"}]}
      ]
    }

    assert {:ok,
            %{
              events: [
                %{"type" => "session.output.completed", "payload" => %{"message_id" => "msg_2"}}
              ],
              append_text: nil,
              replace_text: "pong",
              completed?: true
            }} = EventProjector.project_for_parser(raw, message_id: "msg_2")
  end

  test "projects compact host agent_end without assistant content into completed" do
    assert {:ok, [%{"type" => "session.output.completed"} = event]} =
             EventProjector.project(%{"type" => "agent_end", "messages" => []},
               message_id: "msg_3"
             )

    assert event["payload"] == %{"message_id" => "msg_3"}
  end

  test "project_for_parser accepts compact host agent_end without replacement text" do
    assert {:ok,
            %{
              events: [
                %{"type" => "session.output.completed", "payload" => %{"message_id" => "msg_4"}}
              ],
              append_text: nil,
              replace_text: nil,
              completed?: true
            }} =
             EventProjector.project_for_parser(%{"type" => "agent_end", "messages" => []},
               message_id: "msg_4"
             )
  end

  test "projects host error events into ai.request.failed" do
    raw = %{
      "type" => "error",
      "error" => "Provider error: yunwu: OpenAI Responses API error (HTTP 400): invalid request"
    }

    assert {:ok,
            [
              %{
                "type" => "ai.request.failed",
                "error" => %{
                  "code" => "upstream_error",
                  "reason" => "Provider error: yunwu: OpenAI Responses API error (HTTP 400): invalid request"
                }
              }
            ]} = EventProjector.project(raw, message_id: "msg_err")
  end

  test "ignored event types stay ignored" do
    assert {:ok, []} = EventProjector.project(%{"type" => "agent_start"}, message_id: "msg_4")

    assert {:ok, []} =
             EventProjector.project(%{"type" => "tool_execution_begin"}, message_id: "msg_4")
  end

  test "project_many/2 projects in order and ignores ignored types" do
    raw_events = [
      %{
        "type" => "message_update",
        "message" => %{"role" => "assistant", "content" => []},
        "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "a"}
      },
      %{"type" => "agent_start"},
      %{
        "type" => "message_update",
        "message" => %{"role" => "assistant", "content" => []},
        "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "b"}
      },
      %{
        "type" => "agent_end",
        "messages" => [
          %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "ab"}]}
        ]
      }
    ]

    assert {:ok, events} = EventProjector.project_many(raw_events, message_id: "msg_many")

    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_many", "text" => "a"}
             },
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_many", "text" => "b"}
             },
             %{"type" => "session.output.completed", "payload" => %{"message_id" => "msg_many"}}
           ]
  end
end
