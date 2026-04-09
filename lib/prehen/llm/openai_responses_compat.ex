defmodule Prehen.LLM.OpenAIResponsesCompat do
  @moduledoc false

  alias ReqLLM.{Response, StreamChunk, StreamResponse, ToolCall}

  @type encoded_response :: %{
          status: non_neg_integer(),
          headers: [{binary(), binary()}],
          body: binary()
        }

  @wire_protocol "openai_responses"

  @spec normalize_request(map()) :: {:ok, map()} | {:error, :invalid_request}
  def normalize_request(%{"model" => model} = payload) when is_binary(model) do
    with {:ok, messages} <- normalize_input(Map.get(payload, "input")),
         {:ok, instructions} <- normalize_instructions(Map.get(payload, "instructions")) do
      {:ok,
       %{
         "model" => model,
         "messages" => instructions ++ messages,
         "_prehen_wire_protocol" => @wire_protocol
       }
       |> maybe_copy(payload, "stream")
       |> maybe_copy(payload, "tools")
       |> maybe_copy(payload, "tool_choice")
       |> maybe_copy(payload, "parallel_tool_calls")
       |> maybe_copy(payload, "receive_timeout")}
    end
  end

  def normalize_request(_payload), do: {:error, :invalid_request}

  @spec encode_response_result(map()) :: encoded_response()
  def encode_response_result(%{mode: :non_stream, model: model, response: %Response{} = response}) do
    %{
      status: 200,
      headers: [{"content-type", "application/json"}],
      body: Jason.encode!(encode_non_stream_response(response, model))
    }
  end

  def encode_response_result(%{
        mode: :stream,
        model: model,
        response: %StreamResponse{} = response
      }) do
    chunks = Enum.to_list(response.stream)
    response_id = stream_id(chunks)

    %{
      status: 200,
      headers: [
        {"content-type", "text/event-stream"},
        {"cache-control", "no-cache"}
      ],
      body: encode_stream_body(chunks, model, response_id)
    }
  end

  defp normalize_instructions(nil), do: {:ok, []}

  defp normalize_instructions(instructions) when is_binary(instructions) do
    {:ok, [%{"role" => "system", "content" => instructions}]}
  end

  defp normalize_instructions(_instructions), do: {:error, :invalid_request}

  defp normalize_input(nil), do: {:error, :invalid_request}

  defp normalize_input(input) when is_binary(input),
    do: {:ok, [%{"role" => "user", "content" => input}]}

  defp normalize_input(input) when is_list(input) do
    input
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case normalize_input_item(item) do
        {:ok, normalized} -> {:cont, {:ok, acc ++ List.wrap(normalized)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp normalize_input(_input), do: {:error, :invalid_request}

  defp normalize_input_item(%{"type" => "message", "role" => role, "content" => content}) do
    {:ok, %{"role" => role, "content" => normalize_message_content(content)}}
  end

  defp normalize_input_item(%{"role" => role, "content" => content}) do
    {:ok, %{"role" => role, "content" => normalize_message_content(content)}}
  end

  defp normalize_input_item(
         %{"type" => "function_call", "call_id" => call_id, "name" => name} = item
       )
       when is_binary(call_id) and call_id != "" and is_binary(name) and name != "" do
    arguments = Map.get(item, "arguments", "")

    {:ok,
     %{
       "role" => "assistant",
       "content" => nil,
       "tool_calls" => [
         %{
           "id" => call_id,
           "type" => "function",
           "function" => %{
             "name" => name,
             "arguments" => normalize_arguments_json(arguments)
           }
         }
       ]
     }}
  end

  defp normalize_input_item(%{"type" => "function_call_output", "call_id" => call_id} = item)
       when is_binary(call_id) and call_id != "" do
    {:ok,
     %{
       "role" => "tool",
       "tool_call_id" => call_id,
       "content" => normalize_tool_output(Map.get(item, "output"))
     }}
  end

  defp normalize_input_item(%{"type" => "function_call", "call_id" => call_id, "name" => name})
       when call_id in [nil, ""] or name in [nil, ""] do
    {:ok, []}
  end

  defp normalize_input_item(%{"type" => "function_call_output", "call_id" => call_id})
       when call_id in [nil, ""] do
    {:ok, []}
  end

  defp normalize_input_item(_item), do: {:error, :invalid_request}

  defp normalize_message_content(content) when is_binary(content), do: content

  defp normalize_message_content(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => type, "text" => text} when type in ["input_text", "output_text", "text"] ->
        %{"type" => "text", "text" => text}

      %{"type" => type, "content" => text} when type in ["input_text", "output_text", "text"] ->
        %{"type" => "text", "text" => text}

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_message_content(content), do: content

  defp normalize_tool_output(output) when is_binary(output), do: output
  defp normalize_tool_output(nil), do: ""
  defp normalize_tool_output(output), do: Jason.encode!(output)

  defp normalize_arguments_json(arguments) when is_binary(arguments), do: arguments
  defp normalize_arguments_json(nil), do: ""
  defp normalize_arguments_json(arguments), do: Jason.encode!(arguments)

  defp encode_non_stream_response(%Response{} = response, model) do
    text =
      response
      |> Response.text()
      |> normalize_output_text()

    tool_calls = Response.tool_calls(response)

    %{
      "id" => response.id || "resp_prehen",
      "object" => "response",
      "model" => model,
      "status" => "completed",
      "output" => build_output_segments(text, tool_calls),
      "output_text" => if(text == "", do: nil, else: text)
    }
    |> maybe_put_usage(response.usage)
  end

  defp build_output_segments(text, tool_calls) do
    []
    |> maybe_add_text_output(text)
    |> Kernel.++(Enum.map(tool_calls, &encode_tool_call_segment/1))
  end

  defp normalize_output_text(nil), do: ""

  defp normalize_output_text(text) when is_binary(text) do
    case collapse_exact_double(text) do
      nil -> text
      deduped -> deduped
    end
  end

  defp collapse_exact_double(text) when is_binary(text) do
    length = byte_size(text)

    if length > 0 and rem(length, 2) == 0 do
      half = div(length, 2)
      left = binary_part(text, 0, half)
      right = binary_part(text, half, half)

      if left == right, do: left, else: nil
    else
      nil
    end
  end

  defp maybe_add_text_output(segments, ""), do: segments

  defp maybe_add_text_output(segments, text) do
    segments ++
      [
        %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => text}]
        }
      ]
  end

  defp encode_tool_call_segment(%ToolCall{} = tool_call) do
    %{
      "type" => "function_call",
      "id" => tool_call.id,
      "call_id" => tool_call.id,
      "name" => tool_call.function.name,
      "arguments" => tool_call.function.arguments
    }
  end

  defp encode_tool_call_segment(tool_call) when is_map(tool_call) do
    normalized = ToolCall.from_map(tool_call)

    %{
      "type" => "function_call",
      "id" => normalized.id,
      "call_id" => normalized.id,
      "name" => normalized.name,
      "arguments" => Jason.encode!(normalized.arguments)
    }
  end

  defp encode_stream_body(chunks, model, response_id) do
    text = collect_stream_text(chunks)
    text_output? = text != ""

    initial =
      [
        encode_sse_event("response.created", %{
          "type" => "response.created",
          "response" => %{
            "id" => response_id,
            "object" => "response",
            "model" => model,
            "status" => "in_progress",
            "output" => []
          }
        })
      ] ++ message_started_events(response_id, text_output?)

    {events, finish_reason, usage} =
      Enum.reduce(chunks, {initial, nil, nil}, fn chunk, {acc, finish_reason, usage} ->
        case encode_stream_chunk(chunk, response_id, text_output?) do
          {:event, event} ->
            {acc ++ [event], finish_reason, usage}

          {:finish_reason, reason} ->
            {acc, reason, usage}

          {:usage, usage_data} ->
            {acc, finish_reason, usage_data}

          :skip ->
            {acc, finish_reason, usage}
        end
      end)

    events = events ++ message_completed_events(response_id, text)

    completed =
      encode_sse_event("response.completed", %{
        "type" => "response.completed",
        "response" =>
          %{
            "id" => response_id,
            "object" => "response",
            "model" => model,
            "status" => "completed"
          }
          |> maybe_put("usage", normalize_usage(usage))
          |> maybe_put("finish_reason", normalize_finish_reason(finish_reason))
      })

    Enum.join(events ++ [completed, "data: [DONE]\n\n"])
  end

  defp encode_stream_chunk(%StreamChunk{type: :content, text: text}, response_id, _text_output?)
       when is_binary(text) and text != "" do
    {:event,
     encode_sse_event("response.output_text.delta", %{
       "type" => "response.output_text.delta",
       "item_id" => message_item_id(),
       "response_id" => response_id,
       "output_index" => 0,
       "content_index" => 0,
       "delta" => text
     })}
  end

  defp encode_stream_chunk(%StreamChunk{type: :tool_call} = chunk, response_id, text_output?) do
    tool_call_id = chunk.metadata |> Map.get(:id) |> normalize_stream_tool_call_id()
    tool_name = normalize_stream_tool_name(chunk.name)

    if is_binary(tool_call_id) and is_binary(tool_name) do
      {:event,
       encode_sse_event("response.output_item.added", %{
         "type" => "response.output_item.added",
         "response_id" => response_id,
         "output_index" => stream_output_index(Map.get(chunk.metadata, :index, 0), text_output?),
         "item" => %{
           "type" => "function_call",
           "id" => tool_call_id,
           "call_id" => tool_call_id,
           "status" => "in_progress",
           "name" => tool_name,
           "arguments" => encode_stream_tool_call_arguments(chunk.arguments)
         }
       })}
    else
      :skip
    end
  end

  defp encode_stream_chunk(
         %StreamChunk{type: :meta, metadata: %{tool_call_args: args_meta}},
         response_id,
         text_output?
       )
       when is_map(args_meta) do
    fragment = Map.get(args_meta, :fragment, Map.get(args_meta, "fragment"))

    if is_binary(fragment) and fragment != "" do
      {:event,
       encode_sse_event("response.function_call_arguments.delta", %{
         "type" => "response.function_call_arguments.delta",
         "item_id" => tool_item_id(args_meta),
         "response_id" => response_id,
         "output_index" =>
           stream_output_index(
             Map.get(args_meta, :index, Map.get(args_meta, "index", 0)),
             text_output?
           ),
         "delta" => fragment
       })}
    else
      maybe_log_malformed_tool_call_args_delta(args_meta)
      :skip
    end
  end

  defp encode_stream_chunk(
         %StreamChunk{type: :meta, metadata: metadata},
         _response_id,
         _text_output?
       )
       when is_map(metadata) do
    cond do
      usage = Map.get(metadata, :usage) || Map.get(metadata, "usage") ->
        {:usage, usage}

      reason = Map.get(metadata, :finish_reason) || Map.get(metadata, "finish_reason") ->
        {:finish_reason, reason}

      true ->
        :skip
    end
  end

  defp encode_stream_chunk(_chunk, _response_id, _text_output?), do: :skip

  defp message_started_events(_response_id, false), do: []

  defp message_started_events(response_id, true) do
    [
      encode_sse_event("response.output_item.added", %{
        "type" => "response.output_item.added",
        "response_id" => response_id,
        "output_index" => 0,
        "item" => %{
          "id" => message_item_id(),
          "type" => "message",
          "status" => "in_progress",
          "content" => [],
          "role" => "assistant"
        }
      }),
      encode_sse_event("response.content_part.added", %{
        "type" => "response.content_part.added",
        "item_id" => message_item_id(),
        "output_index" => 0,
        "content_index" => 0,
        "part" => %{
          "type" => "output_text",
          "text" => ""
        }
      })
    ]
  end

  defp message_completed_events(_response_id, ""), do: []

  defp message_completed_events(response_id, text) do
    part = %{"type" => "output_text", "text" => text}

    [
      encode_sse_event("response.output_text.done", %{
        "type" => "response.output_text.done",
        "item_id" => message_item_id(),
        "response_id" => response_id,
        "output_index" => 0,
        "content_index" => 0,
        "text" => text
      }),
      encode_sse_event("response.content_part.done", %{
        "type" => "response.content_part.done",
        "item_id" => message_item_id(),
        "output_index" => 0,
        "content_index" => 0,
        "part" => part
      }),
      encode_sse_event("response.output_item.done", %{
        "type" => "response.output_item.done",
        "response_id" => response_id,
        "output_index" => 0,
        "item" => %{
          "id" => message_item_id(),
          "type" => "message",
          "status" => "completed",
          "content" => [part],
          "role" => "assistant"
        }
      })
    ]
  end

  defp collect_stream_text(chunks) do
    chunks
    |> Enum.map(fn
      %StreamChunk{type: :content, text: text} when is_binary(text) -> text
      _chunk -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("")
  end

  defp stream_output_index(index, true) when is_integer(index), do: index + 1
  defp stream_output_index(index, _text_output?) when is_integer(index), do: index
  defp stream_output_index(_index, true), do: 1
  defp stream_output_index(_index, _text_output?), do: 0

  defp tool_item_id(args_meta) do
    Map.get(args_meta, :id) || Map.get(args_meta, "id") || "call_prehen"
  end

  defp message_item_id, do: "msg_prehen"

  defp encode_sse_event(event_name, payload) do
    "event: " <> event_name <> "\n" <> "data: " <> Jason.encode!(payload) <> "\n\n"
  end

  defp encode_stream_tool_call_arguments(nil), do: ""
  defp encode_stream_tool_call_arguments(arguments) when arguments in [%{}, []], do: ""
  defp encode_stream_tool_call_arguments(arguments) when is_binary(arguments), do: arguments
  defp encode_stream_tool_call_arguments(arguments), do: Jason.encode!(arguments)

  defp normalize_stream_tool_call_id(id) when is_binary(id) do
    case String.trim(id) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_stream_tool_call_id(_id), do: nil

  defp normalize_stream_tool_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_stream_tool_name(_name), do: nil

  defp maybe_log_malformed_tool_call_args_delta(args_meta) when is_map(args_meta) do
    :ok
  end

  defp maybe_log_malformed_tool_call_args_delta(_args_meta), do: :ok

  defp maybe_put_usage(response, usage) when is_map(usage) do
    case normalize_usage(usage) do
      nil -> response
      normalized -> Map.put(response, "usage", normalized)
    end
  end

  defp maybe_put_usage(response, _usage), do: response

  defp normalize_usage(nil), do: nil

  defp normalize_usage(usage) when is_map(usage) do
    prompt_tokens = Map.get(usage, :input_tokens, Map.get(usage, "input_tokens"))
    completion_tokens = Map.get(usage, :output_tokens, Map.get(usage, "output_tokens"))

    if is_integer(prompt_tokens) and is_integer(completion_tokens) do
      %{
        "input_tokens" => prompt_tokens,
        "output_tokens" => completion_tokens,
        "total_tokens" => prompt_tokens + completion_tokens
      }
    end
  end

  defp normalize_finish_reason(nil), do: "stop"
  defp normalize_finish_reason(:stop), do: "stop"
  defp normalize_finish_reason(:tool_calls), do: "tool_calls"
  defp normalize_finish_reason(:length), do: "length"
  defp normalize_finish_reason(reason) when is_binary(reason), do: reason
  defp normalize_finish_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp normalize_finish_reason(_reason), do: "stop"

  defp stream_id(chunks) do
    Enum.find_value(chunks, "resp_prehen_stream", fn
      %StreamChunk{metadata: metadata} when is_map(metadata) ->
        Map.get(metadata, :id) || Map.get(metadata, "id")

      _chunk ->
        nil
    end)
  end

  defp maybe_copy(dest, source, key) do
    case Map.fetch(source, key) do
      {:ok, value} -> Map.put(dest, key, value)
      :error -> dest
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
