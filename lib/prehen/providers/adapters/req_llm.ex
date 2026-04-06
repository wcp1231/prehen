defmodule Prehen.Providers.Adapters.ReqLLM do
  @moduledoc false

  @behaviour Prehen.Providers.Adapter

  require Logger

  alias Prehen.LLM.Provider
  alias ReqLLM.{Response, StreamResponse, Tool}

  @default_receive_timeout 5_000

  @impl true
  def chat_completion(%Provider{} = provider, %{type: "api_key", api_key: api_key}, payload)
      when is_binary(api_key) and is_map(payload) do
    model_id = fetch_payload(payload, "model")
    messages = fetch_payload(payload, "messages", [])
    timeout = fetch_payload(payload, "receive_timeout", @default_receive_timeout)
    wire_protocol = requested_wire_protocol(payload)

    with {:ok, model_spec} <- build_model_spec(provider, model_id, wire_protocol),
         {:ok, normalized_messages} <- normalize_messages(messages),
         {:ok, request_opts} <- build_request_opts(api_key, timeout, payload, wire_protocol) do
      Logger.debug(fn ->
        "req_llm chat_completion provider=#{provider.name} model=#{model_id} protocol=#{wire_protocol || "default"} stream=#{stream_request?(payload)} messages=#{length(normalized_messages)} tools=#{request_tool_count(request_opts)} tool_choice=#{inspect(Keyword.get(request_opts, :tool_choice))}"
      end)

      if stream_request?(payload) do
        case ReqLLM.stream_text(model_spec, normalized_messages, request_opts) do
          {:ok, %StreamResponse{} = response} ->
            {:ok, %{mode: :stream, model: model_id, response: response}}

          {:error, reason} ->
            {:error, classify_req_llm_error(reason)}
        end
      else
        case ReqLLM.generate_text(model_spec, normalized_messages, request_opts) do
          {:ok, %Response{} = response} ->
            {:ok, %{mode: :non_stream, model: model_id, response: response}}

          {:error, reason} ->
            {:error, classify_req_llm_error(reason)}
        end
      end
    else
      {:error, reason} ->
        {:error, classify_req_llm_error(reason)}
    end
  end

  def chat_completion(_provider, _credential, _payload), do: {:error, :invalid_credentials}

  defp build_model_spec(provider, model_id, wire_protocol)
       when is_binary(model_id) and model_id != "" do
    {:ok,
     %{
       provider: req_llm_provider(provider),
       id: model_id,
       model: model_id,
       provider_model_id: model_id,
       base_url: provider.base_url,
       capabilities: %{chat: true},
       extra: model_extra(provider, wire_protocol)
     }}
  end

  defp build_model_spec(_provider, _model_id, _wire_protocol), do: {:error, :invalid_request}

  defp req_llm_provider(%Provider{adapter: :openai_compatible}), do: :openai
  defp req_llm_provider(%Provider{adapter: :anthropic_compatible}), do: :anthropic

  defp model_extra(%Provider{adapter: :openai_compatible}, nil),
    do: %{wire: %{protocol: "openai_chat"}}

  defp model_extra(%Provider{adapter: :openai_compatible}, "openai_chat"),
    do: %{wire: %{protocol: "openai_chat"}}

  defp model_extra(%Provider{adapter: :openai_compatible}, "openai_responses"),
    do: %{wire: %{protocol: "openai_responses"}}

  defp model_extra(%Provider{adapter: :anthropic_compatible}, _wire_protocol), do: %{}

  defp normalize_messages(messages) when is_list(messages) do
    messages
    |> Enum.reduce_while({:ok, []}, fn message, {:ok, acc} ->
      case normalize_message(message) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      other -> other
    end
  end

  defp normalize_messages(_messages), do: {:error, :invalid_request}

  defp normalize_message(%{"role" => role} = message), do: normalize_role_message(role, message)

  defp normalize_message(%{role: role} = message), do: normalize_role_message(role, message)

  defp normalize_message(_message), do: {:error, :invalid_request}

  defp normalize_role_message(role, message) do
    case to_string(role) do
      "system" ->
        with {:ok, content} <- normalize_required_content(fetch_field(message, "content")) do
          {:ok, ReqLLM.Context.system(content)}
        end

      "user" ->
        with {:ok, content} <- normalize_required_content(fetch_field(message, "content")) do
          {:ok, ReqLLM.Context.user(content)}
        end

      "assistant" ->
        normalize_assistant_message(message)

      "tool" ->
        normalize_tool_message(message)

      _ ->
        {:error, :invalid_request}
    end
  end

  defp normalize_assistant_message(message) do
    tool_calls = fetch_field(message, "tool_calls", [])

    with {:ok, content} <- normalize_assistant_content(fetch_field(message, "content")),
         {:ok, normalized_tool_calls} <- normalize_tool_calls(tool_calls) do
      {:ok, ReqLLM.Context.assistant(content, tool_calls: normalized_tool_calls)}
    end
  end

  defp normalize_tool_message(message) do
    with tool_call_id when is_binary(tool_call_id) and tool_call_id != "" <-
           fetch_field(message, "tool_call_id"),
         {:ok, content} <- normalize_required_content(fetch_field(message, "content")) do
      case fetch_field(message, "name") do
        name when is_binary(name) and name != "" ->
          {:ok, ReqLLM.Context.tool_result(tool_call_id, name, content)}

        _ ->
          {:ok, ReqLLM.Context.tool_result(tool_call_id, content)}
      end
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp normalize_tool_calls(tool_calls) when is_list(tool_calls) do
    tool_calls
    |> Enum.reduce_while({:ok, []}, fn tool_call, {:ok, acc} ->
      case normalize_tool_call(tool_call) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      other -> other
    end
  end

  defp normalize_tool_calls(_tool_calls), do: {:error, :invalid_request}

  defp normalize_tool_call(%{
         "id" => id,
         "function" => %{"name" => name, "arguments" => arguments}
       })
       when is_binary(id) and is_binary(name) and is_binary(arguments) do
    {:ok, ReqLLM.ToolCall.new(id, name, arguments)}
  end

  defp normalize_tool_call(%{
         id: id,
         function: %{name: name, arguments: arguments}
       })
       when is_binary(id) and is_binary(name) and is_binary(arguments) do
    {:ok, ReqLLM.ToolCall.new(id, name, arguments)}
  end

  defp normalize_tool_call(_tool_call), do: {:error, :invalid_request}

  defp normalize_required_content(content) do
    case normalize_content(content) do
      nil -> {:error, :invalid_request}
      normalized -> {:ok, normalized}
    end
  end

  defp normalize_assistant_content(nil), do: {:ok, ""}
  defp normalize_assistant_content(content), do: normalize_required_content(content)

  defp normalize_content(content) when is_binary(content), do: content

  defp normalize_content(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} -> text
      %{type: "text", text: text} -> text
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      texts -> Enum.join(texts, "")
    end
  end

  defp normalize_content(_content), do: nil

  defp build_request_opts(api_key, timeout, payload, wire_protocol) do
    with {:ok, tools} <- normalize_tools(fetch_payload(payload, "tools", []), wire_protocol),
         {:ok, tool_choice} <-
           normalize_tool_choice(fetch_payload(payload, "tool_choice"), wire_protocol),
         {:ok, parallel_tool_calls} <-
           normalize_optional_boolean(fetch_payload(payload, "parallel_tool_calls")) do
      {:ok,
       [api_key: api_key, receive_timeout: timeout]
       |> maybe_put_opt(:tools, tools)
       |> maybe_put_opt(:tool_choice, tool_choice)
       |> maybe_put_opt(:parallel_tool_calls, parallel_tool_calls)}
    end
  end

  defp normalize_tools(nil, _wire_protocol), do: {:ok, []}
  defp normalize_tools([], _wire_protocol), do: {:ok, []}

  defp normalize_tools(tools, wire_protocol) when is_list(tools) do
    tools
    |> Enum.reduce_while({:ok, []}, fn tool, {:ok, acc} ->
      case normalize_tool(tool, wire_protocol) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      other -> other
    end
  end

  defp normalize_tools(_tools, _wire_protocol), do: {:error, :invalid_request}

  defp normalize_tool(
         %{
           "type" => "function",
           "function" =>
             %{
               "name" => name,
               "description" => description,
               "parameters" => parameters
             } = function
         },
         _wire_protocol
       )
       when is_binary(name) and is_binary(description) and is_map(parameters) do
    {:ok,
     Tool.new!(
       name: name,
       description: description,
       parameter_schema: parameters,
       strict: Map.get(function, "strict", false) == true,
       callback: fn _args -> {:ok, %{}} end
     )}
  end

  defp normalize_tool(
         %{
           type: "function",
           function:
             %{
               name: name,
               description: description,
               parameters: parameters
             } = function
         },
         _wire_protocol
       )
       when is_binary(name) and is_binary(description) and is_map(parameters) do
    {:ok,
     Tool.new!(
       name: name,
       description: description,
       parameter_schema: parameters,
       strict: Map.get(function, :strict, false) == true,
       callback: fn _args -> {:ok, %{}} end
     )}
  end

  defp normalize_tool(
         %{
           "type" => "function",
           "name" => name,
           "description" => description,
           "parameters" => parameters
         },
         "openai_responses"
       )
       when is_binary(name) and is_binary(description) and is_map(parameters) do
    {:ok,
     Tool.new!(
       name: name,
       description: description,
       parameter_schema: parameters,
       strict: true,
       callback: fn _args -> {:ok, %{}} end
     )}
  end

  defp normalize_tool(
         %{
           type: "function",
           name: name,
           description: description,
           parameters: parameters
         },
         "openai_responses"
       )
       when is_binary(name) and is_binary(description) and is_map(parameters) do
    {:ok,
     Tool.new!(
       name: name,
       description: description,
       parameter_schema: parameters,
       strict: true,
       callback: fn _args -> {:ok, %{}} end
     )}
  end

  defp normalize_tool(_tool, _wire_protocol), do: {:error, :invalid_request}

  defp normalize_tool_choice(nil, _wire_protocol), do: {:ok, nil}

  defp normalize_tool_choice(choice, _wire_protocol) when choice in [:auto, :none, :required],
    do: {:ok, choice}

  defp normalize_tool_choice(choice, _wire_protocol) when choice in ["auto", "none", "required"],
    do: {:ok, choice}

  defp normalize_tool_choice(
         %{"type" => "function", "function" => %{"name" => name}} = choice,
         "openai_responses"
       )
       when is_binary(name),
       do: {:ok, %{type: "function", function: %{name: name_from_tool_choice(choice)}}}

  defp normalize_tool_choice(
         %{type: "function", function: %{name: name}} = choice,
         "openai_responses"
       )
       when is_binary(name),
       do: {:ok, %{type: "function", function: %{name: name_from_tool_choice(choice)}}}

  defp normalize_tool_choice(%{"type" => "function", "name" => name}, "openai_responses")
       when is_binary(name),
       do: {:ok, %{type: "function", function: %{name: name}}}

  defp normalize_tool_choice(%{type: "function", name: name}, "openai_responses")
       when is_binary(name),
       do: {:ok, %{type: "function", function: %{name: name}}}

  defp normalize_tool_choice(
         %{"type" => "function", "function" => %{"name" => name}},
         _wire_protocol
       )
       when is_binary(name),
       do: {:ok, %{type: "tool", name: name}}

  defp normalize_tool_choice(%{type: "function", function: %{name: name}}, _wire_protocol)
       when is_binary(name),
       do: {:ok, %{type: "tool", name: name}}

  defp normalize_tool_choice(%{"type" => "tool", "name" => name}, _wire_protocol)
       when is_binary(name),
       do: {:ok, %{type: "tool", name: name}}

  defp normalize_tool_choice(%{type: "tool", name: name}, _wire_protocol) when is_binary(name),
    do: {:ok, %{type: "tool", name: name}}

  defp normalize_tool_choice(_choice, _wire_protocol), do: {:error, :invalid_request}

  defp name_from_tool_choice(choice) when is_map(choice) do
    get_in(choice, ["function", "name"]) ||
      get_in(choice, [:function, :name])
  end

  defp normalize_optional_boolean(nil), do: {:ok, nil}
  defp normalize_optional_boolean(value) when is_boolean(value), do: {:ok, value}
  defp normalize_optional_boolean(_value), do: {:error, :invalid_request}

  defp stream_request?(payload) do
    fetch_payload(payload, "stream", false) == true
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, _key, []), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp request_tool_count(opts), do: opts |> Keyword.get(:tools, []) |> length()

  defp requested_wire_protocol(payload) do
    fetch_payload(payload, "_prehen_wire_protocol")
  end

  defp fetch_field(map, key, default \\ nil) when is_map(map) do
    Map.get(map, key, Map.get(map, String.to_atom(key), default))
  end

  defp classify_req_llm_error(%Req.TransportError{reason: :timeout}), do: :timeout
  defp classify_req_llm_error(%Req.TransportError{}), do: :network_error
  defp classify_req_llm_error(%Req.Response{status: 401}), do: :auth_invalid
  defp classify_req_llm_error(%Req.Response{status: 403}), do: :auth_invalid
  defp classify_req_llm_error(%Req.Response{status: 404}), do: :model_unavailable
  defp classify_req_llm_error(%Req.Response{status: 429}), do: {:upstream_http_error, 429}

  defp classify_req_llm_error(%Req.Response{status: status})
       when is_integer(status) and status >= 500,
       do: {:upstream_http_error, status}

  defp classify_req_llm_error(:timeout), do: :timeout
  defp classify_req_llm_error(:network_error), do: :network_error
  defp classify_req_llm_error(reason), do: reason

  defp fetch_payload(payload, key, default \\ nil) do
    Map.get(payload, key, Map.get(payload, String.to_atom(key), default))
  end
end
