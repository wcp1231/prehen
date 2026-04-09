defmodule Prehen.Agents.Runtime.EventProjector do
  @moduledoc false

  @known_ignored_types ~w(
    agent_start
    turn_start
    message_start
    message_end
    turn_end
    queue_update
    compaction_start
    compaction_end
    auto_retry_start
    auto_retry_end
  )

  @spec project(map(), keyword()) :: {:ok, list(map())} | {:error, term()}
  def project(raw, opts \\ [])

  # Pass-through for already-canonical runtime events.
  def project(%{"type" => <<"session.", _::binary>>} = event, _opts), do: {:ok, [event]}

  def project(
        %{
          "type" => "message_update",
          "message" => %{"role" => "assistant"},
          "assistantMessageEvent" => %{"type" => "text_delta", "delta" => delta}
        },
        opts
      )
      when is_binary(delta) do
    with {:ok, message_id} <- fetch_message_id(opts) do
      {:ok,
       [
         %{
           "type" => "session.output.delta",
           "payload" => %{"message_id" => message_id, "text" => delta}
         }
       ]}
    end
  end

  def project(%{"type" => "message_update"}, _opts), do: {:ok, []}

  def project(%{"type" => "error", "error" => message}, _opts) when is_binary(message) do
    {:ok,
     [
       %{
         "type" => "ai.request.failed",
         "error" => %{"code" => "upstream_error", "reason" => message}
       }
     ]}
  end

  def project(%{"type" => "agent_end"} = event, opts) do
    with {:ok, message_id} <- fetch_message_id(opts),
         {:ok, _assistant_text} <- agent_end_assistant_text(event) do
      {:ok,
       [
         %{
           "type" => "session.output.completed",
           "payload" => %{"message_id" => message_id}
         }
       ]}
    end
  end

  def project(%{"type" => <<"tool_execution_", _::binary>>}, _opts), do: {:ok, []}

  def project(%{"type" => type}, _opts) when type in @known_ignored_types, do: {:ok, []}

  def project(_raw, _opts), do: {:error, :contract_failed}

  @spec agent_end_assistant_text(map()) :: {:ok, binary() | nil} | {:error, term()}
  def agent_end_assistant_text(%{"type" => "agent_end", "messages" => messages})
      when is_list(messages) do
    case extract_latest_assistant_text(messages) do
      assistant_text when is_binary(assistant_text) -> {:ok, assistant_text}
      nil when messages == [] -> {:ok, nil}
      _other -> {:error, :contract_failed}
    end
  end

  def agent_end_assistant_text(_event), do: {:error, :contract_failed}

  @spec message_end_assistant_text(map()) :: binary() | nil
  def message_end_assistant_text(%{"type" => "message_end", "message" => message}) do
    extract_message_text(message)
  end

  def message_end_assistant_text(_event), do: nil

  @spec project_many(list(map()), keyword()) :: {:ok, list(map())} | {:error, term()}
  def project_many(raw_events, opts) when is_list(raw_events) and is_list(opts) do
    raw_events
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc_lists_rev} ->
      case project(raw, opts) do
        {:ok, projected} -> {:cont, {:ok, [projected | acc_lists_rev]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, acc_lists_rev} ->
        {:ok, acc_lists_rev |> Enum.reverse() |> List.flatten()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @type parser_projection :: %{
          events: list(map()),
          append_text: binary() | nil,
          replace_text: binary() | nil,
          completed?: boolean()
        }

  @spec project_for_parser(map(), keyword()) :: {:ok, parser_projection()} | {:error, term()}
  def project_for_parser(raw, opts \\ [])

  # PiJsonV1 is a raw protocol parser, not a runtime event consumer. Keep this strict so
  # stdout streams cannot "smuggle" canonical session events.
  def project_for_parser(%{"type" => <<"session.", _::binary>>}, _opts),
    do: {:error, :contract_failed}

  def project_for_parser(%{"type" => "message_end"} = event, _opts) do
    {:ok,
     %{
       events: [],
       append_text: nil,
       replace_text: message_end_assistant_text(event),
       completed?: false
     }}
  end

  def project_for_parser(%{"type" => "agent_end"} = event, opts) do
    with {:ok, assistant_text} <- agent_end_assistant_text(event),
         {:ok, projected} <- project(event, opts) do
      {:ok,
       %{
         events: projected,
         append_text: nil,
         replace_text: assistant_text,
         completed?: true
       }}
    end
  end

  def project_for_parser(%{"type" => "message_update"} = event, opts) do
    with {:ok, projected} <- project(event, opts) do
      {:ok,
       %{
         events: projected,
         append_text: extract_assistant_text_delta(event),
         replace_text: nil,
         completed?: false
       }}
    end
  end

  def project_for_parser(%{"type" => _} = event, opts) do
    with {:ok, projected} <- project(event, opts) do
      {:ok, %{events: projected, append_text: nil, replace_text: nil, completed?: false}}
    end
  end

  def project_for_parser(_raw, _opts), do: {:error, :contract_failed}

  defp fetch_message_id(opts) when is_list(opts) do
    case Keyword.get(opts, :message_id) do
      message_id when is_binary(message_id) and message_id != "" -> {:ok, message_id}
      _other -> {:error, :contract_failed}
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
