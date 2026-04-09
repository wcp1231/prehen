# Agent Implementation Simplification Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Simplify agent implementation selection so profiles choose the built-in `builtin_agent` implementation by name with optional `opts`, while removing legacy stdio-era implementation fields and eliminating the `pi` stdio implementation path from config, registry, and startup.

**Architecture:** Narrow `Prehen.Agents.Implementation` to an internal built-in registry record containing only `name`, `module`, and default `opts`. Parse profile-level `implementation` as a nested reference, resolve it through an internal `Prehen.Agents.Implementations` catalog, merge built-in defaults with profile overrides, and propagate the resolved implementation through `SessionConfig` and runtime startup. Keep the implementation mechanism extensible for future built-ins, but make `builtin_agent` the only registered implementation and remove the `pi` stdio implementation path from config, registry, and startup wiring.

**Tech Stack:** Elixir 1.19, OTP, ExUnit, YAML-backed user config loading, existing NIF runtime transport

---

## Scope Check

This plan covers one bounded subsystem: agent implementation modeling and resolution.

It includes:

- narrowing `Implementation` to an internal built-in record
- adding an internal built-in implementation catalog
- changing profile config to nested `implementation.name` and `implementation.opts`
- removing legacy stdio-era implementation config paths
- updating session config, registry resolution, and consumers to use resolved implementation modules
- updating docs and config examples to show only `builtin_agent`

It does not include:

- redesigning the NIF runtime behavior
- adding new built-in implementations beyond `builtin_agent`
- preserving backward compatibility with legacy profile/runtime config
- deleting every stdio-related source file in this slice

## File Structure

### New files

- `docs/superpowers/plans/2026-04-09-agent-implementation-simplification.md`
  This implementation plan.
- `lib/prehen/agents/implementations.ex`
  Internal built-in implementation catalog and lookup helpers for `builtin_agent`.
- `lib/prehen/agents/profile/implementation_ref.ex`
  Nested profile implementation reference struct and normalization helper.

### Files to modify

- `lib/prehen/agents/implementation.ex`
  Reduce the implementation struct to `name`, `module`, and `opts`.
- `lib/prehen/agents/profile.ex`
  Replace legacy implementation binding fields with nested implementation reference support.
- `lib/prehen/config.ex`
  Parse nested profile implementations, remove `agent_implementations`, and resolve built-in implementations through the internal catalog.
- `lib/prehen/agents/registry.ex`
  Resolve and support-check built-in implementations through `implementation.module`.
- `lib/prehen/agents/session_config.ex`
  Remove `transport_id` and carry the resolved implementation directly.
- `lib/prehen/application.ex`
  Stop wiring `agent_implementations` through application startup state.
- `lib/prehen/gateway/supervisor.ex`
  Stop passing configurable implementations into the registry supervisor.
- `lib/prehen/gateway/router.ex`
  Remove profile binding logic that relies on legacy `command` fields.
- `lib/prehen/client/surface.ex`
  Update profile override and launch preview logic to use nested implementation references instead of command/wrapper/transport fields.
- `README.md`
  Update config examples to nested `implementation.name` and `implementation.opts`.
- `test/prehen/config_test.exs`
  Rewrite config coverage around `builtin_agent` resolution and nested implementation refs.
- `test/prehen/agents/registry_test.exs`
  Rewrite registry coverage around `builtin_agent` and merged opts.
- `test/prehen/boot_wiring_test.exs`
  Update startup expectations to no longer include `agent_implementations`.
- `test/prehen/client/surface_test.exs`
  Update session preview / profile override tests for nested implementation config.
- `test/prehen/runtime_config_test.exs`
  Remove legacy runtime-config bridging expectations that no longer apply.
- `test/prehen/user_config_test.exs`
  Update fixture config expectations to nested implementation refs and no runtime catalog.

### Deliberate decomposition choices

- Introduce `Profile.ImplementationRef` before rewriting config parsing so the nested shape has one clear normalization boundary.
- Add the built-in implementation catalog before removing legacy `agent_implementations` so registry/config code has a concrete replacement path.
- Rewrite config and registry tests first, then implement the minimum production changes to satisfy them.
- Remove `pi` stdio implementation wiring rather than adapting it, so the new implementation boundary only has to support `builtin_agent`.
- Update client-facing preview and boot wiring after core resolution changes are green, so the boundary changes do not get mixed into the initial refactor.

## Task 1: Add Nested Profile Implementation References And The Built-In Catalog

**Files:**
- Create: `lib/prehen/agents/profile/implementation_ref.ex`
- Create: `lib/prehen/agents/implementations.ex`
- Modify: `lib/prehen/agents/implementation.ex`
- Modify: `lib/prehen/agents/profile.ex`
- Create: `test/prehen/agents/profile/implementation_ref_test.exs`
- Modify: `test/prehen/agents/registry_test.exs`

- [ ] **Step 1: Write the failing tests for nested implementation refs and the built-in catalog**

```elixir
# test/prehen/agents/profile/implementation_ref_test.exs
defmodule Prehen.Agents.Profile.ImplementationRefTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.Profile.ImplementationRef

  test "normalizes nested implementation config" do
    assert {:ok, %ImplementationRef{name: "builtin_agent", opts: %{"poll_interval_ms" => 250}}} =
             ImplementationRef.new(%{
               "name" => "builtin_agent",
               "opts" => %{"poll_interval_ms" => 250}
             })
  end

  test "rejects missing implementation name" do
    assert {:error, :missing_implementation_name} = ImplementationRef.new(%{"opts" => %{}})
  end

  test "rejects non-map opts" do
    assert {:error, :invalid_implementation_opts} =
             ImplementationRef.new(%{"name" => "builtin_agent", "opts" => ["bad"]})
  end
end
```

```elixir
# test/prehen/agents/registry_test.exs
test "fetches the built-in agent implementation by name" do
  assert {:ok, implementation} = Prehen.Agents.Implementations.fetch("builtin_agent")
  assert implementation.name == "builtin_agent"
  assert implementation.module == Prehen.Agents.Transports.Nif
  assert implementation.opts == %{poll_interval_ms: 100}
end
```

- [ ] **Step 2: Run the focused tests and verify they fail**

Run:

```bash
mix test \
  test/prehen/agents/profile/implementation_ref_test.exs \
  test/prehen/agents/registry_test.exs
```

Expected:

- `FAIL`
- `Prehen.Agents.Profile.ImplementationRef` is undefined
- `Prehen.Agents.Implementations` is undefined
- implementation struct expectations still reflect `command`/`wrapper`/`transport`

- [ ] **Step 3: Add the nested implementation ref and built-in catalog**

```elixir
# lib/prehen/agents/profile/implementation_ref.ex
defmodule Prehen.Agents.Profile.ImplementationRef do
  @moduledoc false

  @enforce_keys [:name]
  defstruct [:name, opts: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          opts: map()
        }

  def new(attrs) when is_map(attrs) do
    name = Map.get(attrs, :name) || Map.get(attrs, "name")
    opts = Map.get(attrs, :opts) || Map.get(attrs, "opts") || %{}

    cond do
      not (is_binary(name) and String.trim(name) != "") ->
        {:error, :missing_implementation_name}

      not is_map(opts) ->
        {:error, :invalid_implementation_opts}

      true ->
        {:ok, %__MODULE__{name: String.trim(name), opts: opts}}
    end
  end

  def new(_attrs), do: {:error, :invalid_implementation}
end
```

```elixir
# lib/prehen/agents/implementation.ex
defmodule Prehen.Agents.Implementation do
  @moduledoc false

  @enforce_keys [:name, :module]
  defstruct [:name, :module, opts: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          module: module(),
          opts: map()
        }
end
```

```elixir
# lib/prehen/agents/implementations.ex
defmodule Prehen.Agents.Implementations do
  @moduledoc false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.Transports.Nif

  def all do
    [
      %Implementation{
        name: "builtin_agent",
        module: Nif,
        opts: %{poll_interval_ms: 100}
      }
    ]
  end

  def fetch(name) when is_binary(name) do
    Enum.find_value(all(), {:error, :not_found}, fn
      %Implementation{name: ^name} = implementation -> {:ok, implementation}
      _other -> false
    end)
  end

  def fetch(_name), do: {:error, :not_found}
end
```

```elixir
# lib/prehen/agents/profile.ex
alias Prehen.Agents.Profile.ImplementationRef

defstruct [
  :name,
  :label,
  :description,
  :implementation,
  :default_llm,
  :default_provider,
  :default_model,
  :prompt_profile,
  :workspace_policy,
  metadata: %{}
]
```

- [ ] **Step 4: Re-run the focused tests**

Run:

```bash
mix test \
  test/prehen/agents/profile/implementation_ref_test.exs \
  test/prehen/agents/registry_test.exs
```

Expected:

- `PASS` for the new ref/catalog coverage
- existing registry tests still fail until resolution logic is updated in Task 2

- [ ] **Step 5: Commit**

```bash
git add \
  lib/prehen/agents/profile/implementation_ref.ex \
  lib/prehen/agents/implementation.ex \
  lib/prehen/agents/implementations.ex \
  lib/prehen/agents/profile.ex \
  test/prehen/agents/profile/implementation_ref_test.exs \
  test/prehen/agents/registry_test.exs
git commit -m "refactor: add built-in agent implementation catalog"
```

## Task 2: Rewrite Config Parsing And Session Resolution Around Built-In Implementations

**Files:**
- Modify: `lib/prehen/config.ex`
- Modify: `lib/prehen/agents/session_config.ex`
- Modify: `test/prehen/config_test.exs`
- Modify: `test/prehen/user_config_test.exs`
- Modify: `test/prehen/runtime_config_test.exs`

- [ ] **Step 1: Write the failing config and session resolution tests**

```elixir
# test/prehen/config_test.exs
test "loads nested profile implementation config and resolves builtin_agent" do
  config =
    Config.load(
      user_config: %{
        profiles: [
          %{
            id: "coder",
            label: "Coder",
            implementation: %{
              name: "builtin_agent",
              opts: %{"poll_interval_ms" => 250}
            },
            default_llm: %{provider: "yunwu", model: "gpt-5.4-mini"}
          }
        ]
      }
    )

  assert [%Profile{} = profile] = config.agent_profiles
  assert profile.implementation.name == "builtin_agent"
  assert profile.implementation.opts == %{"poll_interval_ms" => 250}
  refute Map.has_key?(config, :agent_implementations)
end

test "resolve_session_config merges built-in implementation opts with profile overrides" do
  config = %{
    prehen_home: "/tmp/prehen",
    llm_catalog: nil,
    llm_catalog_status: :absent,
    agent_profiles: [
      %Profile{
        name: "coder",
        implementation: %Prehen.Agents.Profile.ImplementationRef{
          name: "builtin_agent",
          opts: %{"poll_interval_ms" => 250}
        },
        default_provider: "yunwu",
        default_model: "gpt-5.4-mini",
        prompt_profile: "coder_default",
        workspace_policy: %{mode: "scoped"}
      }
    ]
  }

  assert {:ok, session_config} = Config.resolve_session_config(config)
  assert session_config.runtime_id == "builtin_agent"
  assert session_config.implementation.module == Prehen.Agents.Transports.Nif
  assert session_config.implementation.opts == %{poll_interval_ms: 250}
  refute Map.has_key?(session_config, :transport_id)
end
```

```elixir
# test/prehen/user_config_test.exs
test "drops profiles that do not declare nested implementation config" do
  yaml = """
  profiles:
    - id: coder
      label: Coder
      default_llm:
        provider: yunwu
        model: gpt-5.4-mini
  """

  assert {:ok, user_config} = UserConfig.parse(yaml)
  config = Config.load(user_config: user_config)

  assert config.agent_profiles == []
end
```

- [ ] **Step 2: Run the focused config tests and verify they fail**

Run:

```bash
mix test \
  test/prehen/config_test.exs \
  test/prehen/user_config_test.exs \
  test/prehen/runtime_config_test.exs
```

Expected:

- `FAIL`
- config still returns `agent_implementations`
- profile parsing still expects legacy fields
- session config still exposes `transport_id`

- [ ] **Step 3: Update config parsing to nested implementation refs and built-in resolution**

```elixir
# lib/prehen/config.ex
alias Prehen.Agents.Implementations
alias Prehen.Agents.Profile.ImplementationRef

def load(overrides \\ []) do
  user_config = ...
  agent_profiles = agent_profiles_config(overrides, user_config)

  %{
    timeout_ms: int_config(overrides, :timeout_ms, "PREHEN_TIMEOUT_MS", @default_timeout_ms),
    trace_json: bool_config(overrides, :trace_json, "PREHEN_TRACE_JSON", false),
    prehen_home: prehen_home_root(overrides),
    mounts: Map.get(user_config, :mounts, %{}),
    llm_catalog: llm_catalog,
    llm_catalog_status: llm_catalog_status,
    agent_profiles: agent_profiles
  }
end

def resolve_session_config(config, opts \\ []) do
  with {:ok, profile} <- resolve_profile(Map.get(config, :agent_profiles, []), opts),
       {:ok, implementation} <- resolve_profile_implementation(profile),
       {:ok, llm_defaults} <- resolve_llm_defaults(profile, opts, llm_catalog, llm_catalog_status),
       {:ok, prompt_profile} <- resolve_prompt_profile(profile, opts) do
    {:ok,
     %SessionConfig{
       profile_name: profile.name,
       provider: llm_defaults.provider,
       model: llm_defaults.model,
       llm_route: llm_defaults.llm_route,
       runtime_id: implementation.name,
       prompt_profile: prompt_profile,
       workspace_policy: profile.workspace_policy,
       implementation: implementation,
       session_id: session_id,
       session_dir: session_dir
     }}
  end
end

defp resolve_profile_implementation(%Profile{implementation: %ImplementationRef{} = ref}) do
  with {:ok, implementation} <- Implementations.fetch(ref.name) do
    {:ok, %{implementation | opts: Map.merge(implementation.opts, ref.opts)}}
  end
end
```

```elixir
# lib/prehen/agents/session_config.ex
defstruct [
  :profile_name,
  :provider,
  :model,
  :llm_route,
  :runtime_id,
  :prompt_profile,
  :workspace_policy,
  :implementation,
  :mount_table,
  :cwd,
  :home,
  :tmp_dir,
  :workspace,
  :profile_dir,
  :system_prompt,
  :session_id,
  :session_dir
]
```

```elixir
# lib/prehen/config.ex
defp normalize_profile(attrs) do
  with {:ok, implementation} <- normalize_profile_implementation(fetch_attr(attrs, :implementation)) do
    {:ok,
     %Profile{
       name: required_string!(attrs, :name),
       label: normalize_optional_string(fetch_attr(attrs, :label)),
       description: normalize_optional_string(fetch_attr(attrs, :description)),
       implementation: implementation,
       default_llm: normalize_profile_default_llm(attrs),
       default_provider: normalize_optional_string(fetch_attr(attrs, :default_provider)),
       default_model: normalize_optional_string(fetch_attr(attrs, :default_model)),
       prompt_profile: normalize_optional_string(fetch_attr(attrs, :prompt_profile)),
       workspace_policy: normalize_workspace_policy(fetch_attr(attrs, :workspace_policy)),
       metadata: normalize_metadata(fetch_attr(attrs, :metadata))
     }}
  end
end
```

- [ ] **Step 4: Re-run the focused config tests**

Run:

```bash
mix test \
  test/prehen/config_test.exs \
  test/prehen/user_config_test.exs \
  test/prehen/runtime_config_test.exs
```

Expected:

- `PASS`
- config no longer emits `agent_implementations`
- runtime/session resolution goes through built-in `builtin_agent`

- [ ] **Step 5: Commit**

```bash
git add \
  lib/prehen/config.ex \
  lib/prehen/agents/session_config.ex \
  test/prehen/config_test.exs \
  test/prehen/user_config_test.exs \
  test/prehen/runtime_config_test.exs
git commit -m "refactor: resolve agent implementations from built-in catalog"
```

## Task 3: Simplify Registry And Runtime Consumers To Use `implementation.module`

**Files:**
- Modify: `lib/prehen/agents/registry.ex`
- Modify: `lib/prehen/application.ex`
- Modify: `lib/prehen/gateway/supervisor.ex`
- Modify: `lib/prehen/gateway/router.ex`
- Modify: `test/prehen/agents/registry_test.exs`
- Modify: `test/prehen/boot_wiring_test.exs`
- Modify: `test/prehen/gateway/session_worker_test.exs`

- [ ] **Step 1: Write the failing registry and boot wiring tests**

```elixir
# test/prehen/agents/registry_test.exs
test "support checks through the resolved implementation module" do
  profile = %Profile{
    name: "coder",
    implementation: %Prehen.Agents.Profile.ImplementationRef{name: "builtin_agent", opts: %{}},
    default_provider: "yunwu",
    default_model: "gpt-5.4-mini",
    prompt_profile: "coder_default",
    workspace_policy: %{mode: "scoped"}
  }

  assert {:ok, _pid} =
           start_supervised(
             {Registry,
              profiles: [profile],
              llm_catalog: nil,
              llm_catalog_status: :absent,
              prehen_home: "/tmp/prehen"}
           )

  assert {:ok, %Profile{name: "coder"}} = Registry.fetch("coder")
end
```

```elixir
# test/prehen/boot_wiring_test.exs
test "application startup does not pass configurable agent implementations" do
  config = Config.load(agent_profiles: [])

  refute Map.has_key?(config, :agent_implementations)
end
```

- [ ] **Step 2: Run the focused registry and boot tests and verify they fail**

Run:

```bash
mix test \
  test/prehen/agents/registry_test.exs \
  test/prehen/boot_wiring_test.exs \
  test/prehen/gateway/session_worker_test.exs
```

Expected:

- `FAIL`
- registry still expects externally supplied implementations
- boot wiring still threads `agent_implementations` through application startup

- [ ] **Step 3: Rewrite registry and startup wiring around built-in implementations**

```elixir
# lib/prehen/agents/registry.ex
alias Prehen.Agents.Implementations

def init(opts) do
  profiles = Keyword.get(opts, :profiles, [])
  llm_catalog = Keyword.get(opts, :llm_catalog)
  llm_catalog_status = normalize_llm_catalog_status(Keyword.get(opts, :llm_catalog_status), llm_catalog)
  prehen_home = Keyword.get(opts, :prehen_home)

  {:ok, build_state(profiles, llm_catalog, llm_catalog_status, prehen_home)}
end

defp build_state(profiles, llm_catalog, llm_catalog_status, prehen_home) do
  supported_profiles =
    profiles
    |> Enum.reduce([], fn profile, acc ->
      case supported_profile(profile, llm_catalog, llm_catalog_status, prehen_home) do
        {:ok, supported_profile} -> [supported_profile | acc]
        {:error, reason} ->
          log_unsupported_profile(profile, reason)
          acc
      end
    end)
    |> Enum.reverse()

  %{
    ordered: profiles,
    by_name: Map.new(profiles, &{&1.name, &1}),
    supported_ordered: supported_profiles,
    supported_by_name: Map.new(supported_profiles, &{&1.name, &1})
  }
end

defp resolve_implementation(%Profile{implementation: %Prehen.Agents.Profile.ImplementationRef{} = ref}) do
  with {:ok, implementation} <- Implementations.fetch(ref.name) do
    {:ok, %{implementation | opts: Map.merge(implementation.opts, ref.opts)}}
  end
end

defp export_support_check(%Implementation{module: module}) do
  case Code.ensure_loaded(module) do
    {:module, ^module} when function_exported?(module, :support_check, 1) -> :ok
    {:module, ^module} -> {:error, :missing_support_check}
    {:error, reason} -> {:error, {:wrapper_unavailable, reason}}
  end
end
```

```elixir
# lib/prehen/application.ex
children = [
  {Prehen.Gateway.Supervisor,
   profiles: Map.get(config, :agent_profiles, []),
   llm_catalog: Map.get(config, :llm_catalog),
   llm_catalog_status: Map.get(config, :llm_catalog_status),
   prehen_home: Map.get(config, :prehen_home)}
]
```

```elixir
# lib/prehen/gateway/supervisor.ex
{Prehen.Agents.Registry,
 profiles: Keyword.get(opts, :profiles, []),
 llm_catalog: Keyword.get(opts, :llm_catalog),
 llm_catalog_status: Keyword.get(opts, :llm_catalog_status),
 prehen_home: Keyword.get(opts, :prehen_home)}
```

- [ ] **Step 4: Re-run the focused registry and boot tests**

Run:

```bash
mix test \
  test/prehen/agents/registry_test.exs \
  test/prehen/boot_wiring_test.exs \
  test/prehen/gateway/session_worker_test.exs
```

Expected:

- `PASS`
- registry support checks now flow through `implementation.module`
- application and gateway startup no longer pass `agent_implementations`

- [ ] **Step 5: Commit**

```bash
git add \
  lib/prehen/agents/registry.ex \
  lib/prehen/application.ex \
  lib/prehen/gateway/supervisor.ex \
  lib/prehen/gateway/router.ex \
  test/prehen/agents/registry_test.exs \
  test/prehen/boot_wiring_test.exs \
  test/prehen/gateway/session_worker_test.exs
git commit -m "refactor: route agent startup through built-in implementations"
```

## Task 4: Remove Legacy Client Surface Overrides, Stdio Implementation Wiring, And Update Documentation

**Files:**
- Modify: `lib/prehen/client/surface.ex`
- Modify: `README.md`
- Modify: `test/prehen/client/surface_test.exs`

- [ ] **Step 1: Write the failing client surface and docs-facing tests**

```elixir
# test/prehen/client/surface_test.exs
test "live profile overrides preserve nested implementation refs" do
  profile = %Profile{
    name: "coder",
    implementation: %Prehen.Agents.Profile.ImplementationRef{
      name: "builtin_agent",
      opts: %{"poll_interval_ms" => 100}
    },
    default_provider: "yunwu",
    default_model: "gpt-5.4-mini",
    prompt_profile: "coder_default"
  }

  override = %Profile{
    implementation: %Prehen.Agents.Profile.ImplementationRef{
      name: "builtin_agent",
      opts: %{"poll_interval_ms" => 250}
    }
  }

  merged = apply_live_profile_override(profile, override)

  assert merged.implementation.name == "builtin_agent"
  assert merged.implementation.opts == %{"poll_interval_ms" => 250}
end
```

Add a README assertion by updating the documented config block to:

```yaml
agent_profiles:
  - name: coder
    implementation:
      name: builtin_agent
      opts: {}
```

- [ ] **Step 2: Run the focused client surface tests and verify they fail**

Run:

```bash
mix test test/prehen/client/surface_test.exs
```

Expected:

- `FAIL`
- client surface merge helpers still expect `command`, `wrapper`, and `transport`

- [ ] **Step 3: Rewrite client surface overrides around nested implementation refs**

```elixir
# lib/prehen/client/surface.ex
defp merge_profile_implementation(nil, live_implementation), do: live_implementation
defp merge_profile_implementation(%ImplementationRef{} = override, nil), do: override

defp merge_profile_implementation(%ImplementationRef{} = override, %ImplementationRef{} = live) do
  %ImplementationRef{
    name: override.name || live.name,
    opts: Map.merge(live.opts || %{}, override.opts || %{})
  }
end

defp merge_live_profile(%Profile{} = live_profile, %Profile{} = override) do
  %Profile{
    live_profile
    | implementation:
        merge_profile_implementation(override.implementation, live_profile.implementation),
      default_provider: override.default_provider || live_profile.default_provider,
      default_model: override.default_model || live_profile.default_model
  }
end
```

Update README examples to remove `agent_implementations`, `runtimes`, and any `pi` command-based implementation examples. Remove `pi` stdio implementation wiring from config/startup paths instead of adapting it to the new implementation model.

- [ ] **Step 4: Re-run the focused client surface tests**

Run:

```bash
mix test test/prehen/client/surface_test.exs
```

Expected:

- `PASS`
- live profile override logic no longer depends on legacy implementation fields

- [ ] **Step 5: Commit**

```bash
git add \
  lib/prehen/client/surface.ex \
  README.md \
  test/prehen/client/surface_test.exs
git commit -m "refactor: remove legacy implementation overrides"
```

## Task 5: Run Final Regression And Remove Stale Legacy Expectations

**Files:**
- Modify: `test/prehen/config_test.exs`
- Modify: `test/prehen/agents/registry_test.exs`
- Modify: `test/prehen/client/surface_test.exs`
- Modify: `test/prehen/boot_wiring_test.exs`
- Modify: `test/prehen/user_config_test.exs`
- Modify: `test/prehen/runtime_config_test.exs`

- [ ] **Step 1: Delete or rewrite stale tests that assert removed legacy config paths**

Delete or rewrite any remaining assertions that depend on:

- `config.agent_implementations`
- profile-level `command`, `args`, `env`, `wrapper`, or `transport`
- runtime-config bridging into `pi` stdio implementations

Concrete examples to replace:

```elixir
refute Map.has_key?(config, :agent_implementations)
assert profile.command == "pi"
assert profile.wrapper == Prehen.Agents.Wrappers.PiCodingAgent
```

with:

```elixir
assert profile.implementation.name == "builtin_agent"
assert profile.implementation.opts == %{}
```

- [ ] **Step 2: Run the full targeted regression suite**

Run:

```bash
mix test \
  test/prehen/config_test.exs \
  test/prehen/user_config_test.exs \
  test/prehen/runtime_config_test.exs \
  test/prehen/agents/registry_test.exs \
  test/prehen/boot_wiring_test.exs \
  test/prehen/client/surface_test.exs \
  test/prehen/gateway/session_worker_test.exs
```

Expected:

- `PASS`
- no remaining expectations reference legacy implementation config fields

- [ ] **Step 3: Run the full project regression suite**

Run:

```bash
mix test
```

Expected:

- `PASS`
- no regressions in runtime startup, config loading, or gateway session handling

- [ ] **Step 4: Commit**

```bash
git add \
  test/prehen/config_test.exs \
  test/prehen/user_config_test.exs \
  test/prehen/runtime_config_test.exs \
  test/prehen/agents/registry_test.exs \
  test/prehen/boot_wiring_test.exs \
  test/prehen/client/surface_test.exs \
  test/prehen/gateway/session_worker_test.exs
git commit -m "test: align implementation simplification coverage"
```

## Self-Review

- Spec coverage:
  Task 1 covers the internal implementation model and nested profile implementation ref.
  Task 2 covers config loading, built-in resolution, merged opts, and `SessionConfig` cleanup.
  Task 3 covers registry and startup wiring through `implementation.module`.
  Task 4 covers client surface merge logic and README/config examples.
  Task 5 covers removal of stale legacy assertions and final regression coverage.
- Placeholder scan:
  No `TBD`, `TODO`, or “implement later” markers remain.
- Type consistency:
  The plan consistently uses `Implementation.module`, `Implementation.opts`, `ImplementationRef.name`, and `ImplementationRef.opts`.
