# pi-json-v1

`pi-json-v1` is Prehen's current stable wire slice for the short-lived `pi run --stdio-json` runtime path. It describes the JSONL events Prehen accepts from `pi` on stdout during a single user turn.

## Transport

- The transport is standard process stdio.
- `pi` writes UTF-8 JSON objects as newline-delimited lines on stdout.
- Prehen consumes the stream line by line and treats each turn as a single-shot session.
- The protocol is output-only for this published slice. Runtime input streaming is not covered by this document.

## Accepted Event Types

Prehen currently accepts the following event families:

- `session` header events that establish the run context.
- Lifecycle noise events that do not affect output:
  - `agent_start`
  - `message_start`
  - `turn_start`
  - `turn_end`
  - `queue_update`
  - `compaction_start`
  - `compaction_end`
  - `auto_retry_start`
  - `auto_retry_end`
  - `tool_execution_started`
  - `tool_execution_completed`
- Assistant content events:
  - `message_update` with `assistantMessageEvent.type == "text_delta"` projects to `session.output.delta`.
  - `message_end` is accepted as part of the normal lifecycle.
- Terminal events:
  - `agent_end` closes the turn and projects to `session.output.completed`.

Any unknown event after the session header is a contract failure.

## Terminal Rule

`agent_end` is the only terminal event for `pi-json-v1`.

- Prehen must not consider the turn complete before `agent_end`.
- Prehen must reject any post-terminal noise that appears in the same stdout stream after completion.
- The final assistant text is derived from the assistant message content reported with `agent_end`.

That terminal rule is what keeps the wire slice deterministic and suitable for fixture-backed contract tests.
