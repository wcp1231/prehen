defmodule Prehen.Agents.Wrappers.PiJsonV1 do
  @moduledoc false

  alias Prehen.Agents.Runtime.EventProjector

  defstruct [
    :message_id,
    :buffer,
    :header_seen?,
    :assistant_text,
    :completed?
  ]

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

  def consume_event(%__MODULE__{} = state, %{"type" => "message_end"} = event) do
    case EventProjector.message_end_assistant_text(event) do
      assistant_text when is_binary(assistant_text) ->
        {:ok, %{state | assistant_text: assistant_text}, []}

      _other ->
        {:ok, state, []}
    end
  end

  def consume_event(%__MODULE__{} = state, %{"type" => "agent_end"} = event) do
    with {:ok, assistant_text} <- EventProjector.agent_end_assistant_text(event),
         {:ok, projected} <- EventProjector.project(event, message_id: state.message_id) do
      next_state = %{state | assistant_text: assistant_text, completed?: true}
      {:completed, next_state, projected}
    end
  end

  def consume_event(%__MODULE__{} = state, %{"type" => _} = event) do
    with {:ok, projected} <- EventProjector.project(event, message_id: state.message_id) do
      {:ok, append_assistant_text_deltas(state, projected), projected}
    end
  end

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

  defp append_assistant_text_deltas(state, []), do: state

  defp append_assistant_text_deltas(%__MODULE__{} = state, events) when is_list(events) do
    delta =
      events
      |> Enum.reduce("", fn
        %{"type" => "session.output.delta", "payload" => %{"text" => text}}, acc
        when is_binary(text) ->
          acc <> text

        _other, acc ->
          acc
      end)

    if delta == "" do
      state
    else
      %{state | assistant_text: state.assistant_text <> delta}
    end
  end
end
