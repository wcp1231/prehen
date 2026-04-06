defmodule Prehen.LLM.OpenAICompat do
  @moduledoc false

  require Logger

  alias ReqLLM.{Response, StreamChunk, StreamResponse, ToolCall}

  @wire_protocol "openai_chat"

  @type encoded_response :: %{
          status: non_neg_integer(),
          headers: [{binary(), binary()}],
          body: binary()
        }

  @spec normalize_chat_request(map()) :: {:ok, map()} | {:error, :invalid_request}
  def normalize_chat_request(%{"model" => model, "messages" => messages} = payload)
      when is_binary(model) and is_list(messages),
      do: {:ok, Map.put(payload, "_prehen_wire_protocol", @wire_protocol)}

  def normalize_chat_request(_payload), do: {:error, :invalid_request}

  @spec encode_chat_result(map()) :: encoded_response()
  def encode_chat_result(%{mode: :non_stream, model: model, response: %Response{} = response}) do
    %{
      status: 200,
      headers: [{"content-type", "application/json"}],
      body: Jason.encode!(encode_non_stream_response(response, model))
    }
  end

  def encode_chat_result(%{mode: :stream, model: model, response: %StreamResponse{} = response}) do
    chunks = Enum.to_list(response.stream)
    body = encode_stream_body(chunks, model, stream_id(chunks))

    Logger.debug(fn ->
      "openai-compatible stream response encoded model=#{model} chunks=#{length(chunks)}"
    end)

    %{
      status: 200,
      headers: [
        {"content-type", "text/event-stream"},
        {"cache-control", "no-cache"}
      ],
      body: body
    }
  end

  defp encode_non_stream_response(%Response{} = response, model) do
    text = Response.text(response)
    tool_calls = Response.tool_calls(response)

    message =
      %{"role" => "assistant"}
      |> maybe_put_message_content(text, tool_calls)
      |> maybe_put_tool_calls(tool_calls)

    %{
      "id" => response.id || "chatcmpl_prehen",
      "object" => "chat.completion",
      "model" => model,
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => normalize_finish_reason(response.finish_reason, tool_calls)
        }
      ]
    }
    |> maybe_put_usage(response.usage)
  end

  defp encode_stream_body(chunks, model, id) do
    {events, final_finish_reason} =
      Enum.reduce(chunks, {[], nil}, fn chunk, {acc, finish_reason} ->
        case encode_stream_chunk(chunk, model, id) do
          {:event, event} ->
            {[event | acc], finish_reason}

          {:finish_reason, reason} ->
            {acc, reason}

          :skip ->
            {acc, finish_reason}
        end
      end)

    final_events =
      case final_finish_reason do
        nil ->
          Enum.reverse(events)

        reason ->
          Enum.reverse([
            encode_sse_event(%{
              "id" => id,
              "object" => "chat.completion.chunk",
              "model" => model,
              "choices" => [
                %{
                  "index" => 0,
                  "delta" => %{},
                  "finish_reason" => normalize_finish_reason(reason, [])
                }
              ]
            })
            | events
          ])
      end

    Enum.join(final_events ++ ["data: [DONE]\n\n"])
  end

  defp encode_stream_chunk(%StreamChunk{type: :content, text: text}, model, id)
       when is_binary(text) and text != "" do
    {:event,
     encode_sse_event(%{
       "id" => id,
       "object" => "chat.completion.chunk",
       "model" => model,
       "choices" => [
         %{
           "index" => 0,
           "delta" => %{"content" => text},
           "finish_reason" => nil
         }
       ]
     })}
  end

  defp encode_stream_chunk(%StreamChunk{type: :tool_call} = chunk, model, id) do
    arguments = encode_stream_tool_call_arguments(chunk.arguments)

    Logger.debug(fn ->
      "openai-compatible tool_call delta encoded id=#{Map.get(chunk.metadata, :id) || "call_prehen"} name=#{chunk.name} args_bytes=#{byte_size(arguments)}"
    end)

    tool_call =
      %{
        "index" => Map.get(chunk.metadata, :index, 0),
        "id" => Map.get(chunk.metadata, :id) || "call_prehen",
        "type" => "function",
        "function" => %{
          "name" => chunk.name,
          "arguments" => arguments
        }
      }

    {:event,
     encode_sse_event(%{
       "id" => id,
       "object" => "chat.completion.chunk",
       "model" => model,
       "choices" => [
         %{
           "index" => 0,
           "delta" => %{"tool_calls" => [tool_call]},
           "finish_reason" => nil
         }
       ]
     })}
  end

  defp encode_stream_chunk(
         %StreamChunk{type: :meta, metadata: %{tool_call_args: args_meta}},
         model,
         id
       )
       when is_map(args_meta) do
    index = Map.get(args_meta, :index, Map.get(args_meta, "index", 0))
    fragment = Map.get(args_meta, :fragment, Map.get(args_meta, "fragment"))

    if is_binary(fragment) and fragment != "" do
      Logger.debug(fn ->
        "openai-compatible tool_call args fragment encoded index=#{index} bytes=#{byte_size(fragment)}"
      end)

      {:event,
       encode_sse_event(%{
         "id" => id,
         "object" => "chat.completion.chunk",
         "model" => model,
         "choices" => [
           %{
             "index" => 0,
             "delta" => %{
               "tool_calls" => [
                 %{
                   "index" => index,
                   "function" => %{"arguments" => fragment}
                 }
               ]
             },
             "finish_reason" => nil
           }
         ]
       })}
    else
      :skip
    end
  end

  defp encode_stream_chunk(%StreamChunk{type: :meta, metadata: metadata}, _model, _id)
       when is_map(metadata) do
    case Map.get(metadata, :finish_reason) || Map.get(metadata, "finish_reason") do
      nil -> :skip
      reason -> {:finish_reason, reason}
    end
  end

  defp encode_stream_chunk(_chunk, _model, _id), do: :skip

  defp encode_sse_event(payload), do: "data: " <> Jason.encode!(payload) <> "\n\n"

  defp encode_stream_tool_call_arguments(nil), do: ""
  defp encode_stream_tool_call_arguments(arguments) when arguments in [%{}, []], do: ""
  defp encode_stream_tool_call_arguments(arguments) when is_binary(arguments), do: arguments
  defp encode_stream_tool_call_arguments(arguments), do: Jason.encode!(arguments)

  defp maybe_put_message_content(message, text, tool_calls) do
    cond do
      is_binary(text) and text != "" ->
        Map.put(message, "content", text)

      tool_calls != [] ->
        Map.put(message, "content", nil)

      true ->
        Map.put(message, "content", "")
    end
  end

  defp maybe_put_tool_calls(message, []), do: message

  defp maybe_put_tool_calls(message, tool_calls) when is_list(tool_calls) do
    Map.put(message, "tool_calls", Enum.map(tool_calls, &encode_tool_call/1))
  end

  defp encode_tool_call(%ToolCall{} = tool_call) do
    %{
      "id" => tool_call.id,
      "type" => tool_call.type,
      "function" => %{
        "name" => tool_call.function.name,
        "arguments" => tool_call.function.arguments
      }
    }
  end

  defp encode_tool_call(tool_call) when is_map(tool_call) do
    normalized = ToolCall.from_map(tool_call)

    %{
      "id" => normalized.id,
      "type" => "function",
      "function" => %{
        "name" => normalized.name,
        "arguments" => Jason.encode!(normalized.arguments)
      }
    }
  end

  defp maybe_put_usage(response, usage) when is_map(usage) do
    case normalize_usage(usage) do
      nil -> response
      normalized -> Map.put(response, "usage", normalized)
    end
  end

  defp maybe_put_usage(response, _usage), do: response

  defp normalize_usage(usage) do
    prompt_tokens = Map.get(usage, :input_tokens, Map.get(usage, "input_tokens"))
    completion_tokens = Map.get(usage, :output_tokens, Map.get(usage, "output_tokens"))

    if is_integer(prompt_tokens) and is_integer(completion_tokens) do
      %{
        "prompt_tokens" => prompt_tokens,
        "completion_tokens" => completion_tokens,
        "total_tokens" => prompt_tokens + completion_tokens
      }
    end
  end

  defp normalize_finish_reason(_reason, tool_calls) when tool_calls != [], do: "tool_calls"
  defp normalize_finish_reason(nil, _tool_calls), do: "stop"
  defp normalize_finish_reason(:stop, _tool_calls), do: "stop"
  defp normalize_finish_reason(:length, _tool_calls), do: "length"
  defp normalize_finish_reason(:tool_calls, _tool_calls), do: "tool_calls"
  defp normalize_finish_reason(:content_filter, _tool_calls), do: "content_filter"
  defp normalize_finish_reason(:error, _tool_calls), do: "error"
  defp normalize_finish_reason(:cancelled, _tool_calls), do: "cancelled"
  defp normalize_finish_reason(:incomplete, _tool_calls), do: "incomplete"
  defp normalize_finish_reason(reason, _tool_calls) when is_binary(reason), do: reason

  defp normalize_finish_reason(reason, _tool_calls) when is_atom(reason),
    do: Atom.to_string(reason)

  defp normalize_finish_reason(_reason, _tool_calls), do: "stop"

  defp stream_id(chunks) do
    Enum.find_value(chunks, "chatcmpl_prehen_stream", fn
      %StreamChunk{metadata: metadata} when is_map(metadata) ->
        Map.get(metadata, :id) || Map.get(metadata, "id")

      _chunk ->
        nil
    end)
  end
end
