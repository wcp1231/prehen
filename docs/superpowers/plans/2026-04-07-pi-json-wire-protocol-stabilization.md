# Pi JSON Wire Protocol Stabilization Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stabilize Prehen's `pi --mode json` wire-protocol handling by extracting explicit `pi-json-v1` parsing and validation rules, locking them down with fixture-based contract tests, and documenting the protocol as the compatibility target for the future Rust agent.

**Architecture:** Keep the current `PiCodingAgent` wrapper and canonical gateway events, but move raw wire parsing and validation into a focused module that consumes stdio JSON lines and emits normalized results. Back that module with fixture contract tests that mirror real `pi` output, then keep a smaller set of wrapper integration tests and real-`pi` smoke tests as drift detectors.

**Tech Stack:** Elixir 1.19, OTP, Phoenix 1.8, ExUnit, Jason, Python fixture executable, `pi --mode json`, JSONL fixtures

**Status:** Completed on 2026-04-07. Implementation landed, targeted verification passed, and the remaining real-`pi` smoke coverage stays env-gated by design.

---

## Scope Check

This plan intentionally covers one bounded slice:

- formalize `pi-json-v1` output parsing and validation
- keep `PiCodingAgent` on the current short-lived `pi --mode json` execution path
- preserve current canonical gateway events
- add deterministic protocol fixtures and contract tests
- document `pi-json-v1` and its compatibility/testing policy

This plan does not cover:

- runtime input streaming for `steer` or `followUp`
- switching Prehen to `pi` RPC mode
- implementing the Rust agent
- protocol negotiation beyond freezing `pi-json-v1`
- redesigning session orchestration outside the existing `PiCodingAgent` wrapper

## File Structure

### New files

- `lib/prehen/agents/wrappers/pi_json_v1.ex`
  Pure protocol module for consuming raw JSON lines, validating `pi-json-v1`, and projecting normalized run outcomes.
- `test/prehen/agents/wrappers/pi_json_v1_test.exs`
  Focused parser/validator tests for valid lines, invalid lines, ignored events, and terminal conditions.
- `test/prehen/agents/wrappers/pi_json_v1_contract_test.exs`
  Fixture-driven contract suite that feeds JSONL event streams into `pi_json_v1`.
- `test/support/pi_json_v1/happy_path.jsonl`
  Golden fixture for the basic successful event flow.
- `test/support/pi_json_v1/message_lifecycle.jsonl`
  Golden fixture for accepted lifecycle noise before assistant output.
- `test/support/pi_json_v1/queue_update_and_compaction.jsonl`
  Golden fixture for documented but ignored `queue_update`, `compaction_*`, and `auto_retry_*` events.
- `test/support/pi_json_v1/invalid_unknown_event.jsonl`
  Golden fixture for unsupported event-type failure.
- `test/support/pi_json_v1/post_agent_end_noise.jsonl`
  Golden fixture for post-terminal failure handling.
- `docs/protocols/pi-json-v1.md`
  Concrete protocol reference.
- `docs/protocols/pi-json-v1-compatibility.md`
  Compatibility guarantees and breaking-change rules.
- `docs/protocols/testing-strategy.md`
  Protocol test layers and CI policy.

### Files to modify

- `lib/prehen/agents/wrappers/pi_coding_agent.ex`
  Replace inline JSON parsing and event classification with calls into `Prehen.Agents.Wrappers.PiJsonV1`.
- `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
  Keep wrapper integration coverage, but remove protocol-detail duplication already covered by the new parser and fixture tests.
- `test/support/fake_pi_json_agent.py`
  Add fixture modes that emit the newly documented ignored events and post-terminal invalid sequences.
- `test/prehen/integration/pi_gateway_smoke_test.exs`
  Keep the current real-`pi` smoke on the single-shot JSON path and tighten assertions around the accepted event flow.
- `test/prehen/integration/pi_mcp_contract_smoke_test.exs`
  Leave as-is unless helper naming or docs references need alignment.
- `README.md`
  Point protocol readers at the new `docs/protocols/*` docs and clarify that the current stable wire target is `pi --mode json`.

### Deliberate decomposition choices

- The new protocol module stays pure and line-oriented so it can be tested without launching ports or wrappers.
- `PiCodingAgent` remains the runtime orchestration owner; it should not keep growing protocol-specific branching logic.
- JSONL fixtures mirror actual stdout shape so the contract suite stays close to reality.
- `steer` and `followUp` are explicitly deferred here because the current stable wire surface is output-only `pi --mode json`.

## Task 1: Extract a focused `pi-json-v1` parser and validator

**Files:**
- Create: `lib/prehen/agents/wrappers/pi_json_v1.ex`
- Create: `test/prehen/agents/wrappers/pi_json_v1_test.exs`

- [x] **Step 1: Write the failing parser and validator tests**

```elixir
defmodule Prehen.Agents.Wrappers.PiJsonV1Test do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Wrappers.PiJsonV1

  test "accepts a valid session header as the first non-empty line" do
    state = PiJsonV1.new_run(message_id: "msg_1")

    assert {:ok, state} =
             PiJsonV1.consume_stdout(state, ~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}\n))

    assert state.header_seen?
  end

  test "projects assistant text deltas into canonical output events" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    assert {:ok, state, [%{"type" => "session.output.delta", "payload" => %{"message_id" => "msg_1", "text" => "hello"}}]} =
             PiJsonV1.consume_event(
               state,
               %{
                 "type" => "message_update",
                 "message" => %{"role" => "assistant", "content" => []},
                 "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hello"}
               }
             )

    assert state.assistant_text == "hello"
  end

  test "ignores documented lifecycle and queue events that do not affect output" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    assert {:ok, _state, []} = PiJsonV1.consume_event(state, %{"type" => "agent_start"})
    assert {:ok, _state, []} = PiJsonV1.consume_event(state, %{"type" => "turn_start"})
    assert {:ok, _state, []} = PiJsonV1.consume_event(state, %{"type" => "queue_update", "steering" => [], "followUp" => []})
    assert {:ok, _state, []} = PiJsonV1.consume_event(state, %{"type" => "compaction_start", "reason" => "threshold"})
  end

  test "rejects unknown event types after the header" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))

    assert {:error, :contract_failed} = PiJsonV1.consume_event(state, %{"type" => "post_agent_end_ping"})
  end

  test "completes only on agent_end and returns the final assistant text" do
    state =
      PiJsonV1.new_run(message_id: "msg_1")
      |> PiJsonV1.accept_header!(~s({"type":"session","version":3,"id":"pi_1","cwd":"/tmp"}))
      |> Map.put(:assistant_text, "done")

    assert {:completed, state, [%{"type" => "session.output.completed", "payload" => %{"message_id" => "msg_1"}}]} =
             PiJsonV1.consume_event(
               state,
               %{
                 "type" => "agent_end",
                 "messages" => [%{"role" => "assistant", "content" => [%{"type" => "text", "text" => "done"}]}]
               }
             )

    assert state.completed?
  end
end
```

- [x] **Step 2: Run the focused parser test and verify it fails**

Run: `mix test test/prehen/agents/wrappers/pi_json_v1_test.exs`

Expected: `FAIL` because `Prehen.Agents.Wrappers.PiJsonV1` does not exist yet.

- [x] **Step 3: Implement the minimal pure protocol module**

```elixir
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

  def new_run(attrs) do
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

    Enum.reduce_while(lines, {:ok, %{state | buffer: rest}, []}, fn line, {:ok, acc, events} ->
      case consume_line(acc, line) do
        {:ok, next_state, new_events} -> {:cont, {:ok, next_state, events ++ new_events}}
        {:completed, next_state, new_events} -> {:halt, {:completed, next_state, events ++ new_events}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> normalize_stdout_result(rest)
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
    assistant_text = extract_latest_assistant_text(Map.get(event, "messages")) || state.assistant_text
    next_state = %{state | assistant_text: assistant_text, completed?: true}

    {:completed, next_state,
     [
       %{
         "type" => "session.output.completed",
         "payload" => %{"message_id" => state.message_id}
       }
     ]}
  end

  def consume_event(%__MODULE__{} = state, %{"type" => <<"tool_execution_", _::binary>>}), do: {:ok, state, []}
  def consume_event(%__MODULE__{} = state, %{"type" => type}) when type in @known_ignored_types, do: {:ok, state, []}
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

  defp normalize_stdout_result({:ok, state, []}, _rest), do: {:ok, state}
  defp normalize_stdout_result({:ok, state, events}, _rest), do: {:ok, state, events}
  defp normalize_stdout_result({:completed, state, events}, _rest), do: {:completed, %{state | buffer: ""}, events}
  defp normalize_stdout_result(other, _rest), do: other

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
       }) when is_binary(delta), do: delta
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

  defp extract_message_text(%{"role" => "assistant", "content" => content}), do: extract_content_text(content)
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
```

- [x] **Step 4: Re-run the parser tests and verify they pass**

Run: `mix test test/prehen/agents/wrappers/pi_json_v1_test.exs`

Expected: `5 tests, 0 failures`

- [x] **Step 5: Commit the parser extraction**

```bash
git add lib/prehen/agents/wrappers/pi_json_v1.ex test/prehen/agents/wrappers/pi_json_v1_test.exs
git commit -m "test: lock down pi json v1 parser rules"
```

## Task 2: Add fixture-driven `pi-json-v1` contract tests

**Files:**
- Create: `test/prehen/agents/wrappers/pi_json_v1_contract_test.exs`
- Create: `test/support/pi_json_v1/happy_path.jsonl`
- Create: `test/support/pi_json_v1/message_lifecycle.jsonl`
- Create: `test/support/pi_json_v1/queue_update_and_compaction.jsonl`
- Create: `test/support/pi_json_v1/invalid_unknown_event.jsonl`
- Create: `test/support/pi_json_v1/post_agent_end_noise.jsonl`

- [x] **Step 1: Write the failing fixture contract test harness**

```elixir
defmodule Prehen.Agents.Wrappers.PiJsonV1ContractTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Wrappers.PiJsonV1

  test "happy path fixture projects delta then completed" do
    assert {:ok, [%{"type" => "session.output.delta"}, %{"type" => "session.output.completed"}]} =
             run_fixture("happy_path.jsonl")
  end

  test "message lifecycle fixture accepts queue and lifecycle noise" do
    assert {:ok, [%{"type" => "session.output.delta"}, %{"type" => "session.output.completed"}]} =
             run_fixture("message_lifecycle.jsonl")
  end

  test "queue and compaction fixture ignores documented non-output events" do
    assert {:ok, [%{"type" => "session.output.delta"}, %{"type" => "session.output.completed"}]} =
             run_fixture("queue_update_and_compaction.jsonl")
  end

  test "unknown event fixture fails with contract_failed" do
    assert {:error, :contract_failed} = run_fixture("invalid_unknown_event.jsonl")
  end

  test "post-terminal noise fixture fails because agent_end must terminate the run" do
    assert {:error, :contract_failed} = run_fixture("post_agent_end_noise.jsonl")
  end

  defp run_fixture(filename) do
    path = Path.expand("../support/pi_json_v1/" <> filename, __DIR__)
    [header | rest] = File.read!(path) |> String.split("\n", trim: true)

    state =
      PiJsonV1.new_run(message_id: "fixture_msg")
      |> PiJsonV1.accept_header!(header)

    Enum.reduce_while(rest, {:ok, state, []}, fn line, {:ok, acc, events} ->
      case Jason.decode(line) do
        {:ok, event} ->
          case PiJsonV1.consume_event(acc, event) do
            {:ok, next_state, new_events} -> {:cont, {:ok, next_state, events ++ new_events}}
            {:completed, next_state, new_events} -> {:cont, {:ok, next_state, events ++ new_events}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:error, _reason} ->
          {:halt, {:error, :contract_failed}}
      end
    end)
    |> case do
      {:ok, _state, events} -> {:ok, events}
      other -> other
    end
  end
end
```

- [x] **Step 2: Add the initial JSONL fixtures**

```json
{"type":"session","version":3,"id":"happy","cwd":"/tmp"}
{"type":"agent_start"}
{"type":"turn_start"}
{"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"echo:ping"}}
{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"echo:ping"}]}}
{"type":"turn_end","message":{"role":"assistant","content":[{"type":"text","text":"echo:ping"}]},"toolResults":[]}
{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"echo:ping"}]}]}
```

```json
{"type":"session","version":3,"id":"lifecycle","cwd":"/tmp"}
{"type":"agent_start"}
{"type":"turn_start"}
{"type":"message_start","message":{"role":"user","content":[{"type":"text","text":"ping"}]}}
{"type":"message_end","message":{"role":"user","content":[{"type":"text","text":"ping"}]}}
{"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"echo:ping"}}
{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"echo:ping"}]}}
{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"echo:ping"}]}]}
```

```json
{"type":"session","version":3,"id":"queue","cwd":"/tmp"}
{"type":"queue_update","steering":[],"followUp":[]}
{"type":"compaction_start","reason":"threshold"}
{"type":"compaction_end","reason":"threshold","result":null,"aborted":false,"willRetry":false}
{"type":"auto_retry_start","attempt":1,"maxAttempts":2,"delayMs":250,"errorMessage":"provider_unavailable"}
{"type":"auto_retry_end","success":true,"attempt":1}
{"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"echo:retry"}}
{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"echo:retry"}]}]}
```

```json
{"type":"session","version":3,"id":"bad","cwd":"/tmp"}
{"type":"post_agent_end_ping"}
```

```json
{"type":"session","version":3,"id":"post","cwd":"/tmp"}
{"type":"message_update","message":{"role":"assistant","content":[]},"assistantMessageEvent":{"type":"text_delta","delta":"done"}}
{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"done"}]}]}
{"type":"queue_update","steering":[],"followUp":[]}
```

- [x] **Step 3: Run the contract suite and verify it fails where parser coverage is missing**

Run: `mix test test/prehen/agents/wrappers/pi_json_v1_test.exs test/prehen/agents/wrappers/pi_json_v1_contract_test.exs`

Expected: `FAIL` if the parser still rejects documented ignored events or mishandles post-terminal noise.

- [x] **Step 4: Extend the parser to accept the documented ignored-event whitelist and enforce post-terminal failure**

```elixir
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

def consume_event(%__MODULE__{completed?: true}, _event), do: {:error, :contract_failed}
```

- [x] **Step 5: Re-run the contract suite and verify it passes**

Run: `mix test test/prehen/agents/wrappers/pi_json_v1_test.exs test/prehen/agents/wrappers/pi_json_v1_contract_test.exs`

Expected: `10 tests, 0 failures`

- [x] **Step 6: Commit the contract fixtures**

```bash
git add test/prehen/agents/wrappers/pi_json_v1_contract_test.exs test/support/pi_json_v1
git commit -m "test: add pi json v1 contract fixtures"
```

## Task 3: Rewire `PiCodingAgent` to use the new protocol module

**Files:**
- Modify: `lib/prehen/agents/wrappers/pi_coding_agent.ex`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
- Modify: `test/support/fake_pi_json_agent.py`

- [x] **Step 1: Write the failing wrapper integration tests around the extracted protocol behavior**

Add or update these focused cases in `test/prehen/agents/wrappers/pi_coding_agent_test.exs`:

```elixir
test "accepts queue update and compaction events emitted by pi without failing the run" do
  workspace = tmp_workspace_path("queue_update_runtime")

  session_config =
    session_config(workspace,
      implementation: fake_pi_implementation(%{"FAKE_PI_MODE" => "queue_update_and_compaction"})
    )

  assert {:ok, wrapper} = PiCodingAgent.start_link(session_config: session_config)
  assert {:ok, %{agent_session_id: agent_session_id}} =
           PiCodingAgent.open_session(wrapper, %{
             gateway_session_id: "gw_queue_update_runtime",
             provider: "openai",
             model: "gpt-5",
             prompt_profile: "coder_default",
             workspace: workspace
           })

  assert :ok =
           PiCodingAgent.send_message(wrapper, %{
             agent_session_id: agent_session_id,
             message_id: "msg_queue_update_runtime",
             parts: [%{type: "text", text: "ping"}]
           })

  assert {:ok, %{"type" => "session.output.delta"}} = PiCodingAgent.recv_event(wrapper, 1_000)
  assert {:ok, %{"type" => "session.output.completed"}} = PiCodingAgent.recv_event(wrapper, 1_000)
end

test "fails the run when output continues after agent_end" do
  workspace = tmp_workspace_path("post_agent_end_runtime")

  session_config =
    session_config(workspace,
      implementation: fake_pi_implementation(%{"FAKE_PI_MODE" => "same_chunk_after_agent_end_invalid"})
    )

  assert {:ok, wrapper} = PiCodingAgent.start_link(session_config: session_config)
  assert {:ok, %{agent_session_id: agent_session_id}} =
           PiCodingAgent.open_session(wrapper, %{
             gateway_session_id: "gw_post_agent_end_runtime",
             provider: "openai",
             model: "gpt-5",
             prompt_profile: "coder_default",
             workspace: workspace
           })

  assert :ok =
           PiCodingAgent.send_message(wrapper, %{
             agent_session_id: agent_session_id,
             message_id: "msg_post_agent_end_runtime",
             parts: [%{type: "text", text: "boom"}]
           })

  assert {:ok, %{"type" => "session.error", "payload" => %{"reason" => "contract_failed"}}} =
           PiCodingAgent.recv_event(wrapper, 1_000)
end
```

- [x] **Step 2: Run the focused wrapper tests and verify they fail**

Run: `mix test test/prehen/agents/wrappers/pi_coding_agent_test.exs`

Expected: `FAIL` because the fake fixture mode does not exist yet and `PiCodingAgent` still uses inline protocol logic.

- [x] **Step 3: Add fixture executable modes for the new documented event shapes**

Update `test/support/fake_pi_json_agent.py` with modes like:

```python
    if mode == "queue_update_and_compaction":
        emit({"type": "agent_start"})
        emit({"type": "queue_update", "steering": [], "followUp": []})
        emit({"type": "compaction_start", "reason": "threshold"})
        emit({"type": "compaction_end", "reason": "threshold", "result": None, "aborted": False, "willRetry": False})
        emit({"type": "auto_retry_start", "attempt": 1, "maxAttempts": 2, "delayMs": 250, "errorMessage": "provider_unavailable"})
        emit({"type": "auto_retry_end", "success": True, "attempt": 1})

    if mode == "same_chunk_after_agent_end_invalid":
        emit_raw(
            "\n".join(
                [
                    encode({"type": "agent_start"}),
                    encode({"type": "message_update", "message": {"role": "assistant", "content": []}, "assistantMessageEvent": {"type": "text_delta", "delta": assistant_text}}),
                    encode({"type": "agent_end", "messages": [{"role": "assistant", "content": [{"type": "text", "text": assistant_text}]}]}),
                    encode({"type": "queue_update", "steering": [], "followUp": []}),
                    "",
                ]
            )
        )
        return
```

- [x] **Step 4: Replace inline stdout parsing in `PiCodingAgent` with the new module**

Refactor the current run state and consumption path along these lines:

```elixir
alias Prehen.Agents.Wrappers.PiJsonV1

run = %{
  host: host,
  message_id: message_id,
  protocol: PiJsonV1.new_run(message_id: message_id),
  turn_text: turn_text
}

defp handle_current_run_host_event(state, {:stdout, data}) do
  case PiJsonV1.consume_stdout(state.current_run.protocol, data) do
    {:ok, protocol} ->
      put_in(state.current_run.protocol, protocol)

    {:ok, protocol, events} ->
      state
      |> put_in([:current_run, :protocol], protocol)
      |> enqueue_protocol_events(events)

    {:completed, protocol, events} ->
      assistant_text = protocol.assistant_text

      state
      |> put_in([:current_run, :protocol], protocol)
      |> update_conversation_state(state.current_run.turn_text, assistant_text)
      |> enqueue_protocol_events(events)
      |> clear_current_run()

    {:error, reason} ->
      fail_current_run(state, reason)
  end
end
```

- [x] **Step 5: Run the parser, contract, and wrapper tests**

Run: `mix test test/prehen/agents/wrappers/pi_json_v1_test.exs test/prehen/agents/wrappers/pi_json_v1_contract_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs`

Expected: PASS

- [x] **Step 6: Commit the wrapper rewire**

```bash
git add lib/prehen/agents/wrappers/pi_coding_agent.ex test/prehen/agents/wrappers/pi_coding_agent_test.exs test/support/fake_pi_json_agent.py
git commit -m "refactor: route pi wrapper through pi json v1 parser"
```

## Task 4: Publish protocol docs and tighten smoke coverage

**Files:**
- Create: `docs/protocols/pi-json-v1.md`
- Create: `docs/protocols/pi-json-v1-compatibility.md`
- Create: `docs/protocols/testing-strategy.md`
- Modify: `test/prehen/integration/pi_gateway_smoke_test.exs`
- Modify: `README.md`

- [x] **Step 1: Write the failing documentation-backed smoke assertion**

In `test/prehen/integration/pi_gateway_smoke_test.exs`, add a helper assertion that the run still completes via the accepted single-shot flow and update the test name:

```elixir
test "real pi still satisfies the pi-json-v1 single-shot contract through the local gateway" do
  ...
  assert {:ok, "gateway smoke ok"} = collect_output(wrapper, "msg_pi_gateway_smoke")
  assert :ok = PiCodingAgent.stop(wrapper)
end
```

Also add a note near the env gate that this smoke verifies the output-only `pi --mode json` path, not runtime input streaming.

- [x] **Step 2: Run the smoke-related tests that are available locally**

Run: `mix test --no-start test/prehen/integration/pi_gateway_smoke_test.exs test/prehen/integration/pi_mcp_contract_smoke_test.exs`

Expected: local skip output unless `PREHEN_REAL_PI_GATEWAY_SMOKE=1` or `PREHEN_REAL_PI_MCP_CONTRACT=1` are set.

- [x] **Step 3: Write the concrete protocol docs**

Use these starting sections:

```md
# pi-json-v1

## Transport

- stdout JSON lines
- first non-empty line must be the `session` header
- the current stable producer is `pi --mode json`

## Accepted event types

- consumed: `message_update`, `message_end`, `agent_end`
- known ignored: `agent_start`, `turn_start`, `message_start`, `turn_end`, `tool_execution_*`, `queue_update`, `compaction_*`, `auto_retry_*`
- invalid: any other event type in v1

## Terminal rule

- `agent_end` is the only success terminator in v1
- any business event after `agent_end` is a contract failure
```

```md
# pi-json-v1 Compatibility

- Prehen validates against the real `pi` executable
- Rust agent phase 1 must be line-level compatible with this protocol
- `steer` and `followUp` are out of scope for this single-shot wire slice
- breaking changes require a new protocol version
```

```md
# Protocol Testing Strategy

- unit tests for pure parser behavior
- JSONL fixture contract tests for regression coverage
- real `pi` smoke tests as drift detectors
- required CI: parser tests + fixture tests
- gated CI: real `pi` smoke
```

- [x] **Step 4: Update the README protocol references**

Add a short section like:

```md
## Pi JSON Wire Protocol

The current stable gateway-to-agent wire target is `pi --mode json`, documented as `pi-json-v1`.

- protocol reference: `docs/protocols/pi-json-v1.md`
- compatibility policy: `docs/protocols/pi-json-v1-compatibility.md`
- testing strategy: `docs/protocols/testing-strategy.md`

`steer` and `followUp` are intentionally not part of this single-shot wire slice.
```

- [x] **Step 5: Run the full targeted verification set**

Run:

```bash
mix test test/prehen/agents/wrappers/pi_json_v1_test.exs \
  test/prehen/agents/wrappers/pi_json_v1_contract_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen/integration/pi_gateway_smoke_test.exs \
  test/prehen/integration/pi_mcp_contract_smoke_test.exs
```

Expected:

- parser, contract, and wrapper tests pass
- real-`pi` smoke tests skip cleanly unless env-gated on

- [x] **Step 6: Commit the docs and smoke tightening**

```bash
git add docs/protocols/pi-json-v1.md docs/protocols/pi-json-v1-compatibility.md docs/protocols/testing-strategy.md test/prehen/integration/pi_gateway_smoke_test.exs README.md
git commit -m "docs: publish pi json v1 protocol contract"
```

## Self-Review

Spec coverage check:

- `pi-json-v1` as the frozen first protocol: covered by Tasks 1, 2, and 4
- explicit validation rules and accepted/ignored event classification: covered by Tasks 1 and 2
- fixture-based protocol contract tests: covered by Task 2
- real `pi` smoke as oracle: covered by Task 4
- preserving canonical gateway events while extracting wire parsing: covered by Task 3
- deferring `steer` and `followUp` runtime input streaming from this slice: captured in Scope Check, File Structure, and Task 4 docs

Placeholder scan:

- no `TODO` or `TBD`
- each task includes exact file paths, concrete code snippets, and concrete test commands

Type consistency check:

- protocol module name is consistently `Prehen.Agents.Wrappers.PiJsonV1`
- fixture test filenames consistently use `pi_json_v1`
- protocol docs consistently use `pi-json-v1`
