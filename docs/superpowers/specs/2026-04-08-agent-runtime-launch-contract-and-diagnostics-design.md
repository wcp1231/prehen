# Prehen Agent Runtime Launch Contract And Diagnostics Design

Date: 2026-04-08
Status: Proposed
Builds on:
- `docs/superpowers/specs/2026-03-27-agent-gateway-platform-design.md`
- `docs/superpowers/specs/2026-03-28-agent-wrapper-integration-design.md`
- `docs/superpowers/specs/2026-04-07-pi-json-wire-protocol-compatibility-design.md`

## 1. Summary

This document is a transition bridge for the older launch-contract work. The long-term target contract is now the dedicated V1 runtime spec:

`docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`

Prehen should hard-cut agent runtime configuration to a thin user-owned surface and move the full launch contract into the Gateway.

For the current `pi` integration this means:

- user config may declare only the runtime binary location and static environment variables
- user config must no longer declare runtime `args`
- the Gateway wrapper must generate the full command-line launch contract itself
- support-check failures must return structured diagnostic reasons instead of collapsing most failures into `contract_failed`

This change is intentionally not backward compatible and should be read as the migration path toward the V1 runtime contract, not as the final shape.

If a runtime executable no longer matches the Gateway-owned launch contract, Prehen should reject it explicitly and say why.

## 2. Why This Exists

The current shape mixes two different responsibilities:

- user config can provide runtime `args`
- the Gateway wrapper also injects and strips protocol-critical arguments such as mode, provider, model, prompt, and MCP settings

That creates two problems:

1. launch ownership is unclear
2. support-check failures are hard to diagnose because many distinct incompatibilities are flattened into `contract_failed`

This ambiguity showed up immediately when a Rust `pi` binary with a newer CLI shape was configured under `~/.prehen/config.yaml`.

The Gateway still assumed the older launch contract, injected flags such as `--mode`, and the resulting incompatibility surfaced only as a support-check rejection with little detail.

Prehen should instead make the boundary explicit:

- users pick the binary
- Gateway owns the protocol launch contract
- incompatibilities are reported as structured diagnostics

## 3. Goals

### 3.1 Goals

- make runtime configuration thin and unambiguous
- make the Gateway the single owner of agent launch arguments
- hard-reject runtime `args` in user config
- return support-check errors that identify the failing phase and reason
- preserve the existing `pi-json-v1` protocol parser contract
- make future agent runtime variants easier to support through explicit launch-contract modules

### 3.2 Non-Goals

- providing a migration path for old runtime config
- keeping backward compatibility for `args`
- redesigning `pi-json-v1`
- adding protocol negotiation in this slice
- supporting arbitrary user-authored agent command templates

## 4. Confirmed Design Decisions

### 4.1 Runtime Config Boundary

User-owned runtime configuration must be limited to:

- `command`
- `env`

For the current `pi` runtime, `args` is no longer a supported configuration field.

If `args` is present in user config, Prehen must reject that runtime configuration directly.

### 4.2 Gateway-Owned Launch Contract

The wrapper owns all protocol-relevant launch details, including:

- JSON mode selection
- provider and model injection
- system prompt injection
- workspace and session binding
- MCP wiring
- turn input passing
- support-probe launch shape

This contract must not be partially overridden through user config.

### 4.3 Hard Cut

This change is a hard cut.

Prehen will not attempt to translate old `args`-based runtime definitions, warn-and-continue, or preserve compatibility shims for older config shapes.

### 4.4 Structured Support Diagnostics

Support-check failures must return a structured error model with:

- a stable top-level reason
- the failing phase
- enough local diagnostic detail to explain the failure without exposing full raw process output

`contract_failed` may remain as an internal fallback but must not be the primary user-visible rejection reason for known failure classes.

## 5. Runtime Config Model

### 5.1 Allowed Runtime Shape

The supported user config shape for `pi` becomes:

```yaml
runtimes:
  pi:
    command: "/path/to/pi"
    env:
      SOME_STATIC_ENV: "value"
```

This configuration tells Prehen only:

- which executable to launch
- which static environment variables to pass through

It does not describe the protocol contract.

### 5.2 Rejected Runtime Shape

The following shape must be rejected:

```yaml
runtimes:
  pi:
    command: "/path/to/pi"
    args:
      - "--model"
      - "..."
```

Rejected config should fail early with a config-layer error such as:

- `{:launch_config_invalid, :unsupported_args}`

The failure should happen before registry support-check probing when possible.

## 6. Launch Contract Model

### 6.1 Ownership

The wrapper must build a complete launch specification from:

- session config
- selected runtime binary
- static runtime env
- Gateway-owned launch rules

### 6.2 `pi` Contract Responsibilities

For the current `pi` wrapper, the generated launch contract must define:

- the executable command
- the exact CLI argument format expected by the Gateway-owned runtime contract
- which environment variables are injected by the Gateway
- how the system prompt is appended
- how MCP metadata is wired
- how the workspace is bound
- how a single turn is submitted to the short-lived process

This contract should be represented as an explicit module rather than being spread across generic config parsing and wrapper internals.

### 6.3 Future Runtime Variants

If a future Rust `pi` implementation uses a different CLI shape, Prehen should add a new launch-contract module or wrapper contract instead of reopening user-config `args`.

The correct extension point is a new Gateway-owned contract, not a more permissive runtime config format.

## 7. Support-Check Diagnostics

### 7.1 Top-Level Reasons

Support-check classification should use stable reasons such as:

- `launch_config_invalid`
- `command_unavailable`
- `launch_failed`
- `cli_contract_mismatch`
- `probe_timeout`
- `protocol_header_invalid`
- `protocol_event_invalid`
- `protocol_terminal_invalid`
- `policy_rejected`
- `capability_failed`

These reasons are intentionally more specific than `contract_failed`.

### 7.2 Diagnostic Shape

Structured support-check errors should include fields such as:

- `reason`
- `phase`
- `command`
- `detail`
- `stderr_excerpt`
- `stdout_excerpt`

Example:

```elixir
{:error,
 %{
   reason: :cli_contract_mismatch,
   phase: :support_probe,
   command: "/Users/me/bin/pi",
   detail: "unexpected argument '--mode' found",
   stderr_excerpt: "error: unexpected argument '--mode' found"
 }}
```

### 7.3 Logging

Registry filtering logs should preserve the profile name and formatted structured reason.

The log line should answer:

- which profile was rejected
- which phase failed
- whether the failure was config, launch, CLI, timeout, or protocol related

It should not require reading implementation code to interpret `contract_failed`.

## 8. Module Structure

The implementation should separate four responsibilities.

### 8.1 `Prehen.RuntimeConfig`

Responsibility:

- normalize and validate user runtime config
- enforce the thin runtime config schema
- reject unsupported keys such as `args`

### 8.2 `Prehen.Agents.Wrappers.PiLaunchContract`

Responsibility:

- build the full launch spec for the current `pi` contract
- own all Gateway-injected CLI args and env
- keep launch assembly out of generic config parsing

### 8.3 `Prehen.Agents.Wrappers.PiSupportProbe`

Responsibility:

- execute support-probe launches
- collect stdout and stderr excerpts
- classify failures by phase
- return structured diagnostics

### 8.4 `Prehen.Agents.Wrappers.PiJsonV1`

Responsibility:

- remain the pure parser and validator for the published `pi-json-v1` wire stream
- classify protocol-shape failures without taking on launch-config concerns

## 9. Testing Strategy

This design should be locked in with three test layers.

### 9.1 Runtime Config Tests

Cover:

- `command` and `env` accepted
- `args` rejected
- missing or invalid command rejected

### 9.2 Launch Contract Tests

Cover:

- generated command, args, and env for the `pi` wrapper
- Gateway-owned injection of provider, model, prompt, MCP, workspace, and turn input
- prevention of user config from overriding contract-owned launch details

### 9.3 Support-Probe Tests

Cover:

- CLI parameter mismatch classified as `cli_contract_mismatch`
- startup timeout classified as `probe_timeout`
- invalid first JSON event classified as `protocol_header_invalid`
- unknown post-header event classified as `protocol_event_invalid`
- post-terminal or invalid completion behavior classified as `protocol_terminal_invalid`

Existing `pi-json-v1` unit and fixture tests should remain in place to protect the published wire contract itself.

## 10. Implementation Order

Recommended order:

1. hard-cut runtime config schema and reject `args`
2. introduce structured support-probe diagnostics
3. extract the `pi` launch contract into a dedicated module
4. backfill tests for config validation, launch assembly, and failure classification

This order gives the fastest improvement in boundary clarity and diagnosability before deeper refactoring.

## 11. Consequences

### 11.1 Benefits

- clearer ownership between user config and Gateway launch behavior
- easier debugging when a runtime binary drifts from the expected contract
- less hidden argument stripping and launch rewriting
- better foundation for future agent runtime variants

### 11.2 Trade-Offs

- old runtime config files with `args` will fail immediately
- wrapper code becomes more explicit and slightly more modular
- adding a new runtime contract now requires Gateway implementation work instead of user config experimentation

This trade-off is intentional. For Prehen, protocol ownership is more important than flexible but ambiguous runtime launch templating.
