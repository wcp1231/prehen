# pi-json-v1 Testing Strategy

This strategy keeps the wire protocol covered at three layers so we can move fast without losing the real contract.

## Unit Tests

`test/prehen/agents/wrappers/pi_json_v1_test.exs` should cover the pure parser and validator behavior:

- session header acceptance
- canonical event projection
- ignored lifecycle noise
- unknown event rejection
- terminal handling and post-terminal failure

These tests are fast and should run on every relevant change.

## JSONL Fixture Tests

`test/prehen/agents/wrappers/pi_json_v1_contract_test.exs` should drive the parser with JSONL fixtures that mirror real stdout.

- happy-path output
- lifecycle noise
- queue and compaction noise
- unknown-event failure
- post-terminal failure

These tests are the best place to lock the contract shape because they stay close to the real stream.

## Real-`pi` Smoke Tests

`test/prehen/integration/pi_gateway_smoke_test.exs` and `test/prehen/integration/pi_mcp_contract_smoke_test.exs` are opt-in smoke checks.

- they run against the installed `pi`
- they are env-gated so they do not block normal test runs
- they are meant to catch environment or upstream drift, not replace fixture coverage

`pi_gateway_smoke_test.exs` specifically exercises the current single-shot `pi-json-v1` round-trip path and does not cover runtime input streaming.

`pi_mcp_contract_smoke_test.exs` is a nearby MCP launch-contract probe: it checks whether the installed `pi` can advertise or accept MCP wiring, but it is separate from the JSON wire-protocol checks above.

## CI Split

CI should treat these layers differently:

- always run unit and fixture tests
- always run wrapper integration tests that do not depend on a local `pi` binary
- run real-`pi` smokes only in an explicit, env-gated job or manual validation step

That split keeps the main pipeline deterministic while preserving a way to notice real runtime drift.
