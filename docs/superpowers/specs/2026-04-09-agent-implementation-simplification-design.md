# Agent Implementation Simplification Design

Date: 2026-04-09
Status: Proposed
Builds on:
- `docs/superpowers/specs/2026-04-02-profile-runtime-environment-design.md`
- `docs/superpowers/specs/2026-04-08-agent-runtime-transport-architecture-design.md`
- `docs/superpowers/specs/2026-04-08-rust-agent-host-nif-integration-design.md`

## 1. Summary

Prehen should simplify agent implementation configuration so users only choose which built-in implementation a profile uses.

The current `Implementation` model still carries transport-specific fields such as `transport`, `wrapper`, `command`, `args`, and `env`. That shape reflects an earlier world where Prehen supported both external stdio agents and the built-in Rust NIF runtime at the same time.

The new design removes those transport-specific concerns from user-facing configuration and narrows `Implementation` to an internal registry record. Profiles select an implementation by name and may provide implementation-specific `opts` overrides. The system owns the built-in implementation catalog and resolves each profile onto a concrete runtime module internally.

For the current MVP, the only built-in implementation is `builtin_agent`.

## 2. Goals

### 2.1 Goals

- make `agent_profiles` the only user-facing place where implementation choice is configured
- let profiles select an implementation by name and optionally pass implementation-specific `opts`
- keep the implementation catalog internal to Prehen
- remove stdio-specific launch fields and stdio implementation wiring from the shared `Implementation` path
- keep room for multiple built-in implementations in the future without redesigning the profile shape again

### 2.2 Non-Goals

- preserving backward compatibility with legacy profile fields such as `command`, `args`, `env`, `wrapper`, or `transport`
- preserving user-configurable `agent_implementations`
- preserving `pi` stdio as a supported implementation path in this slice
- redesigning the NIF runtime contract itself

## 3. Design Principles

- users choose implementations by stable names, not by Elixir modules or transport details
- implementation registration is owned by Prehen, not by user config
- implementation-specific settings belong in `opts`
- shared session metadata must stay outside `opts`
- internal models should not duplicate derived information

## 4. User Configuration Model

Profiles should configure implementations with a nested object:

```yaml
agent_profiles:
  - name: coder
    provider: yunwu
    model: gpt-5.4-mini
    implementation:
      name: builtin_agent
      opts:
        poll_interval_ms: 100
```

Rules:

- `implementation.name` is required
- `implementation.opts` is optional and defaults to an empty map
- users do not configure implementation modules
- users do not configure transport or wrapper identifiers
- users do not configure `agent_implementations`

This shape keeps implementation choice and implementation overrides in one place and gives the system freedom to evolve the underlying runtime module graph without changing the user-facing API.

## 5. Internal Implementation Model

`Prehen.Agents.Implementation` should be reduced to:

```elixir
defmodule Prehen.Agents.Implementation do
  @enforce_keys [:name, :module]
  defstruct [:name, :module, opts: %{}]
end
```

Field semantics:

- `name`
  Stable identifier used by profiles and diagnostics.
- `module`
  The Elixir runtime module that implements the runtime behavior for this implementation.
- `opts`
  Default implementation-specific options owned by that module.

The following fields should be removed from the shared struct:

- `transport`
- `wrapper`
- `command`
- `args`
- `env`
- `runtime_id`

`transport` and `wrapper` are fixed by the chosen implementation and therefore should not be modeled as user-configurable or generally routable metadata. `command`, `args`, and `env` are specific to external process-backed implementations, which are out of scope for the current MVP.

## 6. Built-In Implementation Registry

Prehen should own a built-in implementation catalog in code rather than config.

Recommended module shape:

```elixir
defmodule Prehen.Agents.Implementations do
  alias Prehen.Agents.Implementation

  def all do
    [
      %Implementation{
        name: "builtin_agent",
        module: Prehen.Agents.Transports.Nif,
        opts: %{
          poll_interval_ms: 100
        }
      }
    ]
  end

  def fetch(name) do
    Enum.find_value(all(), {:error, :not_found}, fn
      %Implementation{name: ^name} = implementation -> {:ok, implementation}
      _ -> false
    end)
  end
end
```

For the current slice, the catalog contains exactly one entry:

- `builtin_agent` -> `Prehen.Agents.Transports.Nif`

This keeps implementation registration internal and ensures users cannot point profiles at arbitrary modules.

## 7. Resolution Flow

Configuration resolution should follow this pipeline:

1. Parse `agent_profiles[].implementation` into a profile-level implementation reference.
2. Resolve `implementation.name` against the built-in implementation catalog.
3. Merge built-in implementation defaults with profile-level `implementation.opts`.
4. Store the resolved `%Implementation{}` on `SessionConfig`.
5. Use `implementation.module` for `support_check/1`, `start_link/1`, and other runtime operations.

The merge rule is:

```elixir
final_opts = Map.merge(default_opts, profile_override_opts)
```

The profile-provided value wins on key conflict.

## 8. SessionConfig Boundary

`SessionConfig` should carry the resolved implementation object directly:

- `implementation`
  The resolved `%Prehen.Agents.Implementation{}` with merged `opts`.
- `runtime_id`
  The stable implementation name, for example `"builtin_agent"`.

`transport_id` should be removed unless another subsystem still has a concrete, non-derived use for it.

The runtime module should read implementation-specific settings from:

```elixir
session_config.implementation.opts
```

Shared session values such as `provider`, `model`, `workspace`, `system_prompt`, `session_id`, and `session_dir` remain explicit `SessionConfig` fields and must not be moved into `opts`.

## 9. What Belongs In `opts`

`opts` is reserved for implementation-private runtime tuning.

Examples that belong in `opts`:

- `poll_interval_ms`
- `recv_timeout_ms`
- `notifier_debounce_ms`
- implementation-specific feature flags

Examples that do not belong in `opts`:

- `provider`
- `model`
- `workspace`
- `session_id`
- `system_prompt`

Those values are shared runtime context and must stay in explicit session-level fields.

## 10. Required Removals

This design intentionally does not preserve the legacy mixed model.

The following user-facing config paths should be removed:

- top-level `agent_implementations`
- profile-level `command`
- profile-level `args`
- profile-level `env`
- profile-level `wrapper`
- profile-level `transport`

The following internal fallback path should also be removed:

- dynamically constructing an `%Implementation{}` from profile-level `command` and `wrapper` fields

After this change, implementation resolution has exactly one supported path:

- profile selects built-in implementation name
- system resolves it from the internal catalog

There is no supported `pi` stdio implementation path in config, registry, or startup wiring after this migration.

## 11. Validation Rules

Configuration loading should fail fast when:

- `implementation` is missing from a profile
- `implementation.name` is missing or empty
- `implementation.opts` is present but not a map
- the named implementation does not exist in the built-in registry

Validation errors should identify the profile name and the rejected implementation name when applicable.

## 12. Migration Strategy

This slice is a non-compatible cleanup.

Migration rules:

- require profiles to move to the nested `implementation.name` and `implementation.opts` shape
- remove all `pi` stdio-oriented compatibility branches from config, registry, startup, and session resolution
- remove user-configurable implementation catalogs
- update examples and docs to show only `builtin_agent`

No dual-path compatibility layer is required for the MVP.

## 13. Testing Impact

The updated test surface should focus on:

- parsing the nested profile implementation reference
- resolving `builtin_agent` from the built-in registry
- merging built-in default `opts` with profile overrides
- rejecting unknown implementation names
- rejecting malformed implementation config

Legacy tests for stdio launch assembly, profile-driven `command` construction, and `pi` stdio implementation wiring should be deleted rather than adapted to the new implementation model.

## 14. Open Questions

There are no unresolved design questions in this slice.

The chosen direction is:

- internal built-in implementation registry
- profile-level implementation selection by name
- profile-level implementation option overrides
- current MVP scope limited to `builtin_agent`
