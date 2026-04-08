defmodule Prehen.Agents.Runtime.TurnEnvelopeTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.TurnEnvelope

  test "extracts user_text from text parts" do
    assert {:ok, envelope} =
             TurnEnvelope.new(%{
               message_id: "msg_123",
               parts: [
                 %{type: "text", text: "hello"},
                 %{type: "image", text: "ignored"},
                 %{type: "text", text: "world"}
               ]
             })

    assert envelope.message_id == "msg_123"
    assert envelope.user_text == "hello\nworld"
    assert envelope.parts == [
             %{type: "text", text: "hello"},
             %{type: "image", text: "ignored"},
             %{type: "text", text: "world"}
           ]
  end

  test "returns an error when message_id is missing" do
    assert {:error, %{reason: :capability_failed, detail: %{field: :message_id}}} =
             TurnEnvelope.new(%{
               parts: [%{type: "text", text: "hello"}]
             })
  end

  test "rejects wrong-type message_id values" do
    assert {:error, %{reason: :capability_failed, detail: %{field: :message_id}}} =
             TurnEnvelope.new(%{
               message_id: %{},
               parts: [%{type: "text", text: "hello"}]
             })
  end
end
