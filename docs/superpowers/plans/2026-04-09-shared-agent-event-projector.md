# Shared Agent Event Projector Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Separate the raw agent event semantics from the stdio JSONL parser so the stdio transport and any future host (Rust/NIF) transports can reuse a single projector implementation.

**Architecture:** The new `Prehen.Agents.Runtime.EventProjector` owns the `message_update`/`agent_end` → `session.output.*` conversion logic. The stdio transport will project every raw agent event via this module before enqueuing the canonical session trace.

**Tech Stack:** Elixir (mix, ExUnit) plus the existing stdio transport helpers.

---

I'm using the writing-plans skill to create the implementation plan.

### Task 1: Add the shared projector tests

**Files:**
- Create: `test/prehen/agents/runtime/event_projector_test.exs`

- [x] **Step 1: Write the failing tests**

```elixir
defmodule Prehen.Agents.Runtime.EventProjectorTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Runtime.EventProjector

  test "projects message_update text_delta into session.output.delta" do
    raw = %{
      "type" => "message_update",
      "message" => %{"role" => "assistant", "content" => []},
      "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hi"}
    }

    assert {:ok, events} = EventProjector.project(raw, message_id: "msg_1")

    assert events == [
             %{
               "type" => "session.output.delta",
               "payload" => %{"message_id" => "msg_1", "text" => "hi"}
             }
           ]
  end

  test "projects agent_end into session.output.completed" do
    assert {:ok, [%{"type" => "session.output.completed"} = event]} =
             EventProjector.project(%{"type" => "agent_end", "messages" => []}, message_id: "msg_2")

    assert event["payload"] == %{"message_id" => "msg_2"}
  end
end
```

- [x] **Step 2: Run the tests and witness the failure**

Command: `mix test test/prehen/agents/runtime/event_projector_test.exs`

Expected: FAIL because `Prehen.Agents.Runtime.EventProjector` is not defined yet.

### Task 2: Implement `Prehen.Agents.Runtime.EventProjector`

**Files:**
- Create: `lib/prehen/agents/runtime/event_projector.ex`

- [x] **Step 1: Implement the projector**

```elixir
defmodule Prehen.Agents.Runtime.EventProjector do
  @moduledoc false

  @ignored_types ~w(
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

  def project(%{"type" => "message_update"} = raw, opts) do
    case get_in(raw, ["assistantMessageEvent", "type"]) do
      "text_delta" ->
        {:ok,
         [
           %{
             "type" => "session.output.delta",
             "payload" => %{
               "message_id" => Keyword.fetch!(opts, :message_id),
               "text" => get_in(raw, ["assistantMessageEvent", "delta"]) || ""
             }
           }
         ]}

      _ ->
        {:ok, []}
    end
  end

  def project(%{"type" => "agent_end"}, opts) do
    {:ok,
     [
       %{
         "type" => "session.output.completed",
         "payload" => %{"message_id" => Keyword.fetch!(opts, :message_id)}
       }
     ]}
  end

  def project(%{"type" => type}, _opts) when type in @ignored_types, do: {:ok, []}
  def project(%{"type" => <<"tool_execution_", _::binary>>}, _opts), do: {:ok, []}
  def project(%{"type" => _other}, _opts), do: {:error, :contract_failed}
  def project(_raw, _opts), do: {:error, :contract_failed}
end
```

- [x] **Step 2: Verify the projector tests pass**

Command: `mix test test/prehen/agents/runtime/event_projector_test.exs`

Expected: PASS once the module exists.

### Task 3: Wire the stdio transport to the shared projector

**Files:**
- Modify: `lib/prehen/agents/transports/stdio.ex`
- Modify: `test/prehen/agents/transports/stdio_test.exs`

- [x] **Step 1: Replace the inline host event handling with the shared projector helper**

The stdio transport already receives raw agent events from the JSON parser (`PiJsonV1`). Introduce an alias for the new projector and a helper that projects every raw event before enqueuing its session semantics.

```elixir
alias Prehen.Agents.Runtime.EventProjector

defp project_host_event(raw_event, message_id) do
  EventProjector.project(raw_event, message_id: message_id)
end
```

Call `project_host_event/2` from the host/stdout event handling pipeline so that `enqueue_events/2` always receives canonical `session.output.*` payloads. Update `test/prehen/agents/transports/stdio_test.exs` only as needed to keep asserting the same session trace (the behavior should not regress).

- [x] **Step 2: Re-run the projector and stdio tests**

Command: `mix test test/prehen/agents/runtime/event_projector_test.exs test/prehen/agents/transports/stdio_test.exs`

Expected: PASS with stdio behavior unchanged.

### Task 4: Commit

- [x] **Step 1: Stage and commit the changes**

Command:
```bash
git add lib/prehen/agents/runtime/event_projector.ex \
  lib/prehen/agents/transports/stdio.ex \
  test/prehen/agents/runtime/event_projector_test.exs \
  test/prehen/agents/transports/stdio_test.exs
git commit -m "refactor: share agent event projection"
```

Plan complete and saved to `docs/superpowers/plans/2026-04-09-shared-agent-event-projector.md`. Two execution options:
1. **Subagent-Driven (recommended)** – Dispatch a new subagent per task and review each checkpoint while keeping the fresh workspace isolated (requires superpowers:subagent-driven-development).
2. **Inline Execution** – Work through the tasks in this session using superpowers:executing-plans, batching multiple steps between checkpoints.

Which approach?
