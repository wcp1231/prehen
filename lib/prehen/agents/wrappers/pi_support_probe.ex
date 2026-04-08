defmodule Prehen.Agents.Wrappers.PiSupportProbe do
  @moduledoc false

  alias Prehen.Agents.Wrappers.ExecutableHost

  @excerpt_limit 200
  @support_check_grace_ms 200
  @support_check_timeout_ms 5_000

  def run(run_launch), do: run(run_launch, &probe/1)

  def run(run_launch, host_runner) when is_function(host_runner, 1) do
    case host_runner.(run_launch) do
      :ok ->
        :ok

      {:ok, %{header_seen?: true}} ->
        :ok

      {:error, {:stderr_exit, status, stdout, stderr}} ->
        classify_exit(status, stdout, stderr)

      {:error, {:protocol, failure, stdout, stderr}} ->
        classify_stdout_failure(failure, stderr, stdout)

      {:error, {:timeout, stdout, stderr}} ->
        {:error,
         %{
           reason: :probe_timeout,
           phase: :support_probe,
           stdout_excerpt: excerpt(stdout),
           stderr_excerpt: excerpt(stderr)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def probe(run_launch) do
    caller = self()
    result_ref = make_ref()

    probe_pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        send(caller, {:support_probe_result, result_ref, probe_worker(run_launch)})
      end)

    receive do
      {:support_probe_result, ^result_ref, result} ->
        result
    after
      @support_check_timeout_ms + @support_check_grace_ms + 250 ->
        Process.exit(probe_pid, :kill)
        {:error, {:timeout, "", ""}}
    end
  end

  def classify_exit(status, stdout, stderr) do
    unexpected_argument = unexpected_argument_line(stderr)

    detail =
      unexpected_argument || first_line(stderr) || "process exited with status #{inspect(status)}"

    if unexpected_argument do
      {:error,
       %{
         reason: :cli_contract_mismatch,
         phase: :support_probe,
         detail: detail,
         stdout_excerpt: excerpt(stdout),
         stderr_excerpt: excerpt(stderr)
       }}
    else
      {:error,
       %{
         reason: :launch_failed,
         phase: :support_probe,
         detail: detail,
         stdout_excerpt: excerpt(stdout),
         stderr_excerpt: excerpt(stderr)
       }}
    end
  end

  def classify_stdout_failure(:invalid_header, stderr, stdout) do
    {:error,
     %{
       reason: :protocol_header_invalid,
       phase: :stdout_header,
       stdout_excerpt: excerpt(stdout),
       stderr_excerpt: excerpt(stderr)
     }}
  end

  def classify_stdout_failure(:invalid_event, stderr, stdout) do
    {:error,
     %{
       reason: :protocol_event_invalid,
       phase: :stdout_events,
       stdout_excerpt: excerpt(stdout),
       stderr_excerpt: excerpt(stderr)
     }}
  end

  def classify_stdout_failure(failure, stderr, stdout) do
    {:error,
     %{
       reason: :protocol_failure,
       phase: :stdout_protocol,
       detail: "unexpected protocol failure: #{inspect(failure)}",
       stdout_excerpt: excerpt(stdout),
       stderr_excerpt: excerpt(stderr)
     }}
  end

  defp probe_worker(run_launch) do
    with {:ok, host} <-
           ExecutableHost.start_link(
             owner: self(),
             command: run_launch.command,
             args: run_launch.args,
             cwd: Map.get(run_launch, :cwd),
             env: run_launch.env,
             close_stdin_after_bootstrap: true
           ) do
      try do
        await_probe(host, %{
          buffer: "",
          stdout: "",
          stderr: "",
          header_seen_at: nil,
          auth_failed?: false
        })
      after
        maybe_stop_host(host)
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_probe(host, probe_state) do
    if probe_stable?(probe_state) do
      {:ok, %{header_seen?: true}}
    else
      receive do
        {:executable_host, ^host, {:stdout, data}} ->
          case consume_stdout(probe_state, data) do
            {:ok, next_probe_state} -> await_probe(host, next_probe_state)
            {:error, reason} -> {:error, reason}
          end

        {:executable_host, ^host, {:stderr, data}} ->
          await_probe(host, consume_stderr(probe_state, data))

        {:executable_host, ^host, {:exit_status, 0}} ->
          if probe_header_seen?(probe_state) do
            {:ok, %{header_seen?: true}}
          else
            {:error, {:protocol, :invalid_header, probe_state.stdout, probe_state.stderr}}
          end

        {:executable_host, ^host, {:exit_status, status}} ->
          if probe_accepts_nonzero_exit?(probe_state) do
            {:ok, %{header_seen?: true}}
          else
            {:error, {:stderr_exit, status, probe_state.stdout, probe_state.stderr}}
          end

        {:executable_host, ^host, {:exit, reason}} ->
          if probe_accepts_nonzero_exit?(probe_state) do
            {:ok, %{header_seen?: true}}
          else
            {:error, {:stderr_exit, reason, probe_state.stdout, probe_state.stderr}}
          end
      after
        probe_timeout_ms(probe_state) ->
          if probe_stable?(probe_state) do
            {:ok, %{header_seen?: true}}
          else
            {:error, {:timeout, probe_state.stdout, probe_state.stderr}}
          end
      end
    end
  end

  defp consume_stdout(probe_state, data) do
    stdout = probe_state.stdout <> data
    buffer = probe_state.buffer <> data
    {lines, rest} = split_lines(buffer, [])

    Enum.reduce_while(lines, {:ok, %{probe_state | buffer: rest, stdout: stdout}}, fn line,
                                                                                      {:ok, acc} ->
      case consume_line(acc, line) do
        {:ok, next_acc} -> {:cont, {:ok, next_acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp consume_stderr(probe_state, data) when is_binary(data) do
    stderr = probe_state.stderr <> data
    %{probe_state | stderr: stderr, auth_failed?: probe_auth_failure?(stderr)}
  end

  defp consume_stderr(probe_state, _data), do: probe_state

  defp consume_line(probe_state, line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        {:ok, probe_state}

      not probe_header_seen?(probe_state) ->
        case Jason.decode(trimmed) do
          {:ok, %{"type" => "session"}} ->
            {:ok, %{probe_state | header_seen_at: now_ms()}}

          _other ->
            {:error, {:protocol, :invalid_header, probe_state.stdout, probe_state.stderr}}
        end

      true ->
        case Jason.decode(trimmed) do
          {:ok, %{"type" => type}} when is_binary(type) ->
            if probe_event_type?(type) do
              {:ok, probe_state}
            else
              {:error, {:protocol, :invalid_event, probe_state.stdout, probe_state.stderr}}
            end

          {:ok, _event} ->
            {:error, {:protocol, :invalid_event, probe_state.stdout, probe_state.stderr}}

          {:error, _reason} ->
            {:error, {:protocol, :invalid_event, probe_state.stdout, probe_state.stderr}}
        end
    end
  end

  defp probe_header_seen?(%{header_seen_at: seen_at}) when is_integer(seen_at), do: true
  defp probe_header_seen?(_probe_state), do: false

  defp probe_stable?(%{header_seen_at: seen_at}) when is_integer(seen_at) do
    now_ms() - seen_at >= @support_check_grace_ms
  end

  defp probe_stable?(_probe_state), do: false

  defp probe_event_type?(type)
       when type in [
              "agent_start",
              "turn_start",
              "message_start",
              "message_update",
              "message_end",
              "turn_end",
              "agent_end",
              "queue_update",
              "compaction_start",
              "compaction_end",
              "auto_retry_start",
              "auto_retry_end"
            ],
       do: true

  defp probe_event_type?(<<"tool_execution_", _rest::binary>>), do: true
  defp probe_event_type?(_type), do: false

  defp probe_accepts_nonzero_exit?(probe_state) do
    probe_header_seen?(probe_state) and Map.get(probe_state, :auth_failed?, false)
  end

  defp probe_auth_failure?(stderr) when is_binary(stderr) do
    String.contains?(stderr, "No API key found") or
      String.contains?(stderr, "Use /login") or
      String.contains?(stderr, "set an API key environment variable")
  end

  defp probe_timeout_ms(%{header_seen_at: seen_at}) when is_integer(seen_at) do
    remaining = @support_check_grace_ms - (now_ms() - seen_at)
    max(remaining, 0)
  end

  defp probe_timeout_ms(_probe_state), do: @support_check_timeout_ms

  defp maybe_stop_host(host) when is_pid(host) do
    ExecutableHost.stop(host)
  catch
    :exit, _reason -> :ok
  end

  defp maybe_stop_host(_host), do: :ok

  defp now_ms do
    System.monotonic_time(:millisecond)
  end

  defp split_lines(buffer, acc) do
    case :binary.split(buffer, "\n") do
      [line, rest] -> split_lines(rest, [line | acc])
      [_last] -> {Enum.reverse(acc), buffer}
      [line | remainder] -> split_lines(Enum.join(remainder, "\n"), [line | acc])
    end
  end

  defp first_line(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> List.first()
    |> case do
      nil -> nil
      line -> String.trim(line)
    end
  end

  defp first_line(_text), do: nil

  defp unexpected_argument_line(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.find(&String.contains?(&1, "unexpected argument"))
  end

  defp unexpected_argument_line(_text), do: nil

  defp excerpt(text) when is_binary(text) do
    text
    |> String.trim()
    |> case do
      "" -> nil
      trimmed when byte_size(trimmed) <= @excerpt_limit -> trimmed
      trimmed -> binary_part(trimmed, 0, @excerpt_limit)
    end
  end

  defp excerpt(_text), do: nil
end
