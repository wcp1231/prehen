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

  def consume_event(%__MODULE__{} = state, %{"type" => _} = event) do
    with {:ok, projection} <- EventProjector.project_for_parser(event, message_id: state.message_id) do
      next_state =
        state
        |> maybe_append_text(projection.append_text)
        |> maybe_replace_text(projection.replace_text)
        |> maybe_mark_completed(projection.completed?)

      if projection.completed? do
        {:completed, next_state, projection.events}
      else
        {:ok, next_state, projection.events}
      end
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

  defp maybe_append_text(state, nil), do: state

  defp maybe_append_text(%__MODULE__{} = state, text) when is_binary(text),
    do: %{state | assistant_text: state.assistant_text <> text}

  defp maybe_append_text(state, _other), do: state

  defp maybe_replace_text(state, nil), do: state

  defp maybe_replace_text(%__MODULE__{} = state, text) when is_binary(text),
    do: %{state | assistant_text: text}

  defp maybe_replace_text(state, _other), do: state

  defp maybe_mark_completed(state, true), do: %{state | completed?: true}
  defp maybe_mark_completed(state, _other), do: state
end
