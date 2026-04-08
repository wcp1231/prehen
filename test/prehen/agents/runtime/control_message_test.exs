defmodule Prehen.Agents.Runtime.ControlMessageTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.ControlMessage

  test "builds a steer control message" do
    assert {:ok, message} =
             ControlMessage.new(%{
               kind: "steer",
               text: "stay focused"
             })

    assert message.kind == :steer
    assert message.text == "stay focused"
  end

  test "builds a follow up control message" do
    assert {:ok, message} =
             ControlMessage.new(%{
               kind: "followUp",
               text: "continue"
             })

    assert message.kind == :follow_up
    assert message.text == "continue"
  end

  test "returns an error for an unknown control kind" do
    assert {:error, %{reason: :capability_failed, detail: %{field: :kind}}} =
             ControlMessage.new(%{
               kind: "pause",
               text: "stop"
             })
  end

  test "rejects wrong-type text values" do
    assert {:error, %{reason: :capability_failed, detail: %{field: :text}}} =
             ControlMessage.new(%{
               kind: "steer",
               text: %{}
             })
  end
end
