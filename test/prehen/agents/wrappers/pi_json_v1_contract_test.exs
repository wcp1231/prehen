defmodule Prehen.Agents.Wrappers.PiJsonV1ContractTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Wrappers.PiJsonV1

  @fixture_dir Path.expand("../../../support/pi_json_v1", __DIR__)

  test "happy path fixture completes with canonical output" do
    assert {:completed, state, events} = run_fixture("happy_path.jsonl")

    assert state.completed?
    assert state.assistant_text == "hello"
    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "hello"}
             },
             %{
               "type" => "session.output.completed",
               "payload" => %{"message_id" => "msg_1"}
             }
           ]
  end

  test "message lifecycle noise is accepted" do
    assert {:completed, state, events} = run_fixture("message_lifecycle.jsonl")

    assert state.completed?
    assert state.assistant_text == "hello"
    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "hello"}
             },
             %{
               "type" => "session.output.completed",
               "payload" => %{"message_id" => "msg_1"}
             }
           ]
  end

  test "queue update, compaction, and auto retry noise is ignored" do
    assert {:completed, state, events} = run_fixture("queue_update_and_compaction.jsonl")

    assert state.completed?
    assert state.assistant_text == "queued"
    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "queued"}
             },
             %{
               "type" => "session.output.completed",
               "payload" => %{"message_id" => "msg_1"}
             }
           ]
  end

  test "unknown events fail the contract" do
    assert {:error, :contract_failed, _state, _events} = run_fixture("invalid_unknown_event.jsonl")
  end

  test "agent_end without assistant content fails the contract" do
    assert {:error, :contract_failed, state, events} =
             run_fixture("invalid_agent_end_missing_assistant.jsonl")

    refute state.completed?

    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "hello"}
             }
           ]
  end

  test "post terminal noise fails the contract" do
    assert {:error, :contract_failed, state, events} = run_fixture("post_agent_end_noise.jsonl")

    assert state.completed?
    assert state.assistant_text == "done"
    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "done"}
             },
             %{
               "type" => "session.output.completed",
               "payload" => %{"message_id" => "msg_1"}
             }
           ]
  end

  defp run_fixture(fixture_name) do
    fixture_path = Path.join(@fixture_dir, fixture_name)
    lines = read_jsonl_lines(fixture_path)

    state = PiJsonV1.new_run(message_id: "msg_1")
    drive_fixture(state, lines, [], :open)
  end

  defp drive_fixture(state, [], events, :completed), do: {:completed, state, events}
  defp drive_fixture(state, [], events, :open), do: {:error, :fixture_incomplete, state, events}

  defp drive_fixture(state, [line | rest], events, status) do
    case PiJsonV1.consume_stdout(state, line <> "\n") do
      {:ok, next_state} ->
        drive_fixture(next_state, rest, events, status)

      {:ok, next_state, new_events} ->
        drive_fixture(next_state, rest, events ++ new_events, status)

      {:completed, next_state, new_events} ->
        drive_fixture(next_state, rest, events ++ new_events, :completed)

      {:error, reason} ->
        {:error, reason, state, events}
    end
  end

  defp read_jsonl_lines(path) do
    path
    |> File.stream!([], :line)
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(&1 == ""))
  end
end
