defmodule Prehen.Agents.Wrappers.PiJsonV1 do
  @moduledoc false

  defstruct [
    :message_id,
    :buffer,
    :header_seen?,
    :assistant_text,
    :completed?
  ]

  @known_ignored_types ~w(
    agent_start
    turn_start
    message_start
    turn_end
    queue_update
    compaction_start
    compaction_end
    auto_retry_start
    auto_retry_end
  )

  def new_run(attrs) when is_list(attrs), do: new_run(Map.new(attrs))

  def new_run(attrs) when is_map(attrs) do
    %__MODULE__{
      message_id: Map.fetch!(attrs, :message_id),
      buffer: "",
      header_seen?: false,
      assistant_text: "",
      completed?: false
    }
  end

  def accept_header!(state, line) do
    case consume_stdout(state, line <> "\n") do
      {:ok, next_state} -> next_state
      other -> raise "unexpected header result: #{inspect(other)}"
    end
  end

  def consume_stdout(%__MODULE__{} = state, data) when is_binary(data) do
    buffer = state.buffer <> data
    {lines, rest} = split_lines(buffer, [])

    case consume_lines(lines, %{state | buffer: rest}, []) do
      {:ok, next_state, []} -> {:ok, next_state}
      {:ok, next_state, events_rev} -> {:ok, next_state, Enum.reverse(events_rev)}
      {:completed, next_state, events_rev} -> {:completed, %{next_state | buffer: ""}, Enum.reverse(events_rev)}
      {:error, reason} -> {:error, reason}
    end
  end

  def consume_event(%__MODULE__{completed?: true}, _event), do: {:error, :contract_failed}

  def consume_event(%__MODULE__{} = state, %{"type" => "message_update"} = event) do
    case extract_assistant_text_delta(event) do
      nil ->
        {:ok, state, []}

      delta ->
        next_state = %{state | assistant_text: state.assistant_text <> delta}

        {:ok, next_state,
         [
           %{
             "type" => "session.output.delta",
             "payload" => %{"message_id" => state.message_id, "text" => delta}
           }
         ]}
    end
  end

  def consume_event(%__MODULE__{} = state, %{"type" => "message_end", "message" => message}) do
    {:ok, %{state | assistant_text: extract_message_text(message) || state.assistant_text}, []}
  end

  def consume_event(%__MODULE__{} = state, %{"type" => "message_end"}), do: {:ok, state, []}

  def consume_event(%__MODULE__{} = state, %{"type" => "agent_end"} = event) do
    case extract_latest_assistant_text(Map.get(event, "messages")) do
      assistant_text when is_binary(assistant_text) ->
        next_state = %{state | assistant_text: assistant_text, completed?: true}

        {:completed, next_state,
         [
           %{
             "type" => "session.output.completed",
             "payload" => %{"message_id" => state.message_id}
           }
         ]}

      _other ->
        {:error, :contract_failed}
    end
  end

  def consume_event(%__MODULE__{} = state, %{"type" => <<"tool_execution_", _::binary>>}),
    do: {:ok, state, []}

  def consume_event(%__MODULE__{} = state, %{"type" => type}) when type in @known_ignored_types,
    do: {:ok, state, []}

  def consume_event(%__MODULE__{}, %{"type" => _}), do: {:error, :contract_failed}
  def consume_event(%__MODULE__{}, _event), do: {:error, :contract_failed}

  defp consume_line(state, line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        {:ok, state, []}

      not state.header_seen? ->
        case Jason.decode(trimmed) do
          {:ok, %{"type" => "session"}} -> {:ok, %{state | header_seen?: true}, []}
          _other -> {:error, :contract_failed}
        end

      true ->
        case Jason.decode(trimmed) do
          {:ok, event} -> consume_event(state, event)
          {:error, _reason} -> {:error, :contract_failed}
        end
    end
  end

  defp consume_lines([], state, events_rev), do: {:ok, state, events_rev}

  defp consume_lines([line | tail], state, events_rev) do
    case consume_line(state, line) do
      {:ok, next_state, new_events} ->
        consume_lines(tail, next_state, Enum.reverse(new_events, events_rev))

      {:completed, next_state, new_events} ->
        if tail == [] and next_state.buffer == "" do
          {:completed, next_state, Enum.reverse(new_events, events_rev)}
        else
          {:error, :contract_failed}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp split_lines(<<>>, acc), do: {Enum.reverse(acc), ""}

  defp split_lines(buffer, acc) do
    case :binary.match(buffer, "\n") do
      {index, 1} ->
        <<line::binary-size(index), _newline, rest::binary>> = buffer
        split_lines(rest, [line | acc])

      :nomatch ->
        {Enum.reverse(acc), buffer}
    end
  end

  defp extract_assistant_text_delta(%{
         "message" => %{"role" => "assistant"},
         "assistantMessageEvent" => %{"type" => "text_delta", "delta" => delta}
       })
       when is_binary(delta),
       do: delta

  defp extract_assistant_text_delta(_event), do: nil

  defp extract_latest_assistant_text(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"role" => "assistant", "content" => content} -> extract_content_text(content)
      _other -> nil
    end)
  end

  defp extract_latest_assistant_text(_messages), do: nil

  defp extract_message_text(%{"role" => "assistant", "content" => content}),
    do: extract_content_text(content)

  defp extract_message_text(_message), do: nil

  defp extract_content_text(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _other -> ""
    end)
    |> Enum.join()
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_content_text(_content), do: nil
end
