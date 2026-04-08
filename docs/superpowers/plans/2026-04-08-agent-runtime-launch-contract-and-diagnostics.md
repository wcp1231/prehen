# Agent Runtime Launch Contract And Diagnostics Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Hard-cut Prehen runtime config to `command` plus `env`, move the `pi` launch contract fully into the Gateway, and replace opaque support-check failures with structured diagnostics.

**Architecture:** Validate runtime config before wrapper probing so unsupported `args` never reach the support-check path. Keep `PiJsonV1` as the pure wire parser, move launch assembly into `PiLaunchContract`, move probe execution and failure classification into a new `PiSupportProbe`, and have `Registry` log structured rejection reasons instead of a flattened `contract_failed`.

**Tech Stack:** Elixir 1.19, OTP, Phoenix 1.8, ExUnit, Jason, existing fake `pi` fixture, real `pi` smoke tests

---

## Scope Check

This plan covers one bounded subsystem: agent runtime launch ownership and support-check diagnostics for the current `pi` wrapper.

It includes:

- hard-cutting user runtime config so `args` is invalid
- moving `pi` launch assembly into a dedicated contract module
- extracting support-check probing into a dedicated module
- classifying support-check failures into stable structured reasons
- updating registry logging to surface the new diagnostics
- updating focused unit, wrapper, registry, config, and smoke tests
- updating README config examples

It does not include:

- redesigning `pi-json-v1`
- changing runtime turn execution semantics beyond launch assembly reuse
- changing browser replay behavior
- adding backward compatibility for old runtime config

## File Structure

### New files

- `docs/superpowers/plans/2026-04-08-agent-runtime-launch-contract-and-diagnostics.md`
  This implementation plan.
- `lib/prehen/runtime_config.ex`
  Thin runtime config normalizer and validator for user-owned runtime fields.
- `lib/prehen/agents/wrappers/pi_support_probe.ex`
  Dedicated support-probe runner and failure classifier.
- `test/prehen/runtime_config_test.exs`
  Focused tests for accepted runtime config and hard rejection of `args`.
- `test/prehen/agents/wrappers/pi_support_probe_test.exs`
  Focused tests for probe classification and output excerpts.
- `test/prehen/agents/wrappers/pi_launch_contract_test.exs`
  Focused tests for full `pi` launch assembly once it moves out of `PiCodingAgent`.

### Files to modify

- `lib/prehen/user_config.ex`
  Stop normalizing runtime `args`; keep user runtime input thin enough for validation.
- `lib/prehen/config.ex`
  Route user runtimes through `Prehen.RuntimeConfig` and reject unsupported `args`.
- `lib/prehen/agents/registry.ex`
  Format structured support-check rejections in logs.
- `lib/prehen/agents/wrappers/pi_coding_agent.ex`
  Delegate launch assembly to `PiLaunchContract`; delegate support probing to `PiSupportProbe`; preserve `PiJsonV1` for runtime stream parsing.
- `lib/prehen/agents/wrappers/pi_launch_contract.ex`
  Expand from MCP-launch detection helper into the full `pi` launch contract owner.
- `README.md`
  Remove `args` from runtime config examples and document `command` plus `env`.
- `test/prehen/user_config_test.exs`
  Update expected runtime normalization shape.
- `test/prehen/config_test.exs`
  Assert runtimes with `args` are rejected before support-check probing.
- `test/prehen/agents/registry_test.exs`
  Assert structured rejection reasons are logged.
- `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
  Move launch-assembly expectations to `PiLaunchContract` tests and keep wrapper orchestration coverage.
- `test/prehen/integration/pi_support_check_smoke_test.exs`
  Keep real-`pi` smoke but align failure expectations with structured reasons if needed.

### Deliberate decomposition choices

- Keep `PiJsonV1` unchanged in responsibility: it still owns only protocol parsing and validation.
- Reuse the existing `PiLaunchContract` module name instead of creating a second launch-contract module with overlapping purpose.
- Put support-check error classification in a dedicated probe module so wrapper orchestration does not keep growing failure-formatting logic.
- Reject `args` before registry support-check probing so config mistakes do not masquerade as protocol drift.

## Task 1: Hard-cut runtime config to `command` and `env`

**Files:**
- Create: `test/prehen/runtime_config_test.exs`
- Create: `lib/prehen/runtime_config.ex`
- Modify: `lib/prehen/user_config.ex`
- Modify: `lib/prehen/config.ex`
- Modify: `test/prehen/user_config_test.exs`
- Modify: `test/prehen/config_test.exs`

- [ ] **Step 1: Write the failing runtime-config tests**

```elixir
# test/prehen/runtime_config_test.exs
defmodule Prehen.RuntimeConfigTest do
  use ExUnit.Case, async: true

  alias Prehen.RuntimeConfig

  test "accepts command and env for pi runtimes" do
    assert {:ok,
            %{
              name: "pi_coding_agent",
              command: "/usr/local/bin/pi",
              env: %{"PI_LOG" => "debug"},
              wrapper: Prehen.Agents.Wrappers.PiCodingAgent
            }} =
             RuntimeConfig.build_implementation("pi", %{
               "command" => "/usr/local/bin/pi",
               "env" => %{"PI_LOG" => "debug"}
             })
  end

  test "rejects args for pi runtimes" do
    assert {:error, {:launch_config_invalid, :unsupported_args}} =
             RuntimeConfig.build_implementation("pi", %{
               "command" => "/usr/local/bin/pi",
               "args" => ["--mode", "json"]
             })
  end
end
```

```elixir
# test/prehen/user_config_test.exs
assert config.runtimes == %{
         "pi" => %{
           "command" => "pi",
           "env" => %{}
         }
       }
```

```elixir
# test/prehen/config_test.exs
log =
  capture_log(fn ->
    config =
      Config.load(
        user_config: %{
          profiles: [
            %{
              id: "coder",
              label: "Coder",
              runtime: "pi",
              default_provider: "github-copilot",
              default_model: "gpt-5.4-mini"
            }
          ],
          providers: %{},
          llm_routes: %{},
          channels: %{},
          mounts: %{},
          runtimes: %{
            "pi" => %{
              "command" => "pi",
              "args" => ["--mode", "json"]
            }
          }
        }
      )

    assert config.agent_implementations == []
    assert [%Prehen.Agents.Profile{name: "coder"}] = config.agent_profiles

    assert_raise KeyError, fn ->
      Config.resolve_session_config!(config, agent: "coder")
    end
  end)

assert log =~ "Dropped user runtime \"pi\": launch_config_invalid"
assert log =~ "unsupported_args"
```

- [ ] **Step 2: Run the focused tests and verify they fail**

Run:

```bash
mix test test/prehen/runtime_config_test.exs test/prehen/user_config_test.exs test/prehen/config_test.exs
```

Expected:

- `FAIL`
- `Prehen.RuntimeConfig` does not exist yet
- `UserConfig` still preserves runtime `args`
- `Config` still bridges runtime `args` into implementations

- [ ] **Step 3: Implement thin runtime config validation**

```elixir
# lib/prehen/runtime_config.ex
defmodule Prehen.RuntimeConfig do
  @moduledoc false

  alias Prehen.Agents.Wrappers.PiCodingAgent

  def build_implementation("pi", attrs) when is_map(attrs) do
    cond do
      Map.has_key?(attrs, "args") and List.wrap(attrs["args"]) != [] ->
        {:error, {:launch_config_invalid, :unsupported_args}}

      is_binary(attrs["command"]) and String.trim(attrs["command"]) != "" ->
        {:ok,
         %{
           name: "pi_coding_agent",
           command: String.trim(attrs["command"]),
           env: normalize_env(Map.get(attrs, "env", %{})),
           wrapper: PiCodingAgent
         }}

      true ->
        {:error, {:launch_config_invalid, :missing_command}}
    end
  end

  def build_implementation(runtime, _attrs),
    do: {:error, {:launch_config_invalid, {:unsupported_runtime, runtime}}}

  defp normalize_env(env) when is_map(env),
    do: Map.new(env, fn {key, value} -> {to_string(key), to_string(value)} end)

  defp normalize_env(_env), do: %{}
end
```

```elixir
# lib/prehen/user_config.ex
defp normalize_runtime_entry(value) when is_map(value) do
  %{}
  |> put_present("command", normalize_optional_string(fetch_attr(value, :command)))
  |> put_present("env", normalize_named_map(fetch_attr(value, :env)))
end
```

```elixir
# lib/prehen/config.ex
alias Prehen.RuntimeConfig

defp bridge_user_runtimes(runtimes) when is_map(runtimes) do
  Enum.reduce(runtimes, [], fn {name, attrs}, acc ->
    case RuntimeConfig.build_implementation(name, attrs) do
      {:ok, implementation} ->
        [implementation | acc]

      {:error, reason} ->
        Logger.warning("Dropped user runtime #{inspect(name)}: #{format_runtime_drop_reason(reason)}")
        acc
    end
  end)
  |> Enum.reverse()
end

defp format_runtime_drop_reason({:launch_config_invalid, detail}),
  do: "launch_config_invalid (#{inspect(detail)})"
```

- [ ] **Step 4: Re-run the focused tests and verify they pass**

Run:

```bash
mix test test/prehen/runtime_config_test.exs test/prehen/user_config_test.exs test/prehen/config_test.exs
```

Expected:

- `PASS`
- runtime normalization no longer includes `args`
- configs with runtime `args` are dropped before support-check probing

- [ ] **Step 5: Commit the thin runtime config cut**

```bash
git add lib/prehen/runtime_config.ex lib/prehen/user_config.ex lib/prehen/config.ex test/prehen/runtime_config_test.exs test/prehen/user_config_test.exs test/prehen/config_test.exs
git commit -m "refactor: hard cut agent runtime config"
```

## Task 2: Move `pi` launch assembly into `PiLaunchContract`

**Files:**
- Modify: `lib/prehen/agents/wrappers/pi_launch_contract.ex`
- Modify: `lib/prehen/agents/wrappers/pi_coding_agent.ex`
- Create: `test/prehen/agents/wrappers/pi_launch_contract_test.exs`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`

- [ ] **Step 1: Write the failing launch-contract tests**

```elixir
# test/prehen/agents/wrappers/pi_launch_contract_test.exs
defmodule Prehen.Agents.Wrappers.PiLaunchContractTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Implementation
  alias Prehen.Agents.SessionConfig
  alias Prehen.Agents.Wrappers.PiLaunchContract

  test "builds the full runtime launch with gateway-owned provider model and prompt" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "github-copilot",
      model: "gpt-5.4-mini",
      prompt_profile: "coder_default",
      profile_dir: "/tmp/prehen_profile",
      workspace: "/tmp/ignored_workspace",
      system_prompt: "PREHEN GLOBAL\n\nSOUL\n\nAGENTS",
      implementation: %Implementation{
        name: "pi_coding_agent",
        command: "pi",
        env: %{"PI_LOG" => "debug"},
        wrapper: Prehen.Agents.Wrappers.PiCodingAgent
      }
    }

    assert {:ok, launch} = PiLaunchContract.build(session_config)
    assert launch.cwd == "/tmp/prehen_profile"
    assert launch.runtime_command == "pi"
    assert launch.env["PI_LOG"] == "debug"
    assert launch.env["OPENAI_BASE_URL"] =~ "/llm/openai/v1"
    assert launch.args == []
    assert launch.runtime_args |> Enum.join(" ") =~ "--mode json"
    assert launch.runtime_args |> Enum.join(" ") =~ "--provider openai"
    assert launch.runtime_args |> Enum.join(" ") =~ "--model github-copilot/gpt-5.4-mini"
    assert launch.runtime_args |> Enum.join(" ") =~ "--append-system-prompt"
  end
end
```

- [ ] **Step 2: Run the launch-contract tests and verify they fail**

Run:

```bash
mix test test/prehen/agents/wrappers/pi_launch_contract_test.exs
```

Expected:

- `FAIL`
- `PiLaunchContract.build/1` does not exist yet

- [ ] **Step 3: Extract the launch builder and delegate from `PiCodingAgent`**

```elixir
# lib/prehen/agents/wrappers/pi_launch_contract.ex
def build(%SessionConfig{} = session_config) do
  with :ok <- classify_policy(session_config),
       {:ok, provider} <- fetch_required_string(session_config, :provider, :capability_failed),
       {:ok, model} <- fetch_required_string(session_config, :model, :capability_failed),
       {:ok, prompt_profile} <- fetch_required_string(session_config, :prompt_profile, :capability_failed),
       {:ok, workspace} <- workspace_root(session_config),
       :ok <- ensure_workspace(workspace),
       {:ok, system_prompt} <- system_prompt(session_config),
       {:ok, command, env} <- implementation_command_spec(session_config),
       gateway_launch = gateway_launch(provider, model),
       mcp_launch = mcp_launch(command, [], env, session_config),
       runtime_launch_args =
         ["--mode", "json", "--provider", gateway_launch.runtime_provider, "--model", gateway_launch.runtime_model] ++
           ["--append-system-prompt", system_prompt] ++
           mcp_launch.args,
       {runtime_command, runtime_args} = runtime_command(command, runtime_launch_args, workspace) do
    {:ok,
     %{
       executable: command,
       args: [],
       runtime_command: runtime_command,
       runtime_args: runtime_args,
       cwd: workspace,
       env: env |> Map.merge(gateway_launch.env) |> Map.merge(mcp_launch.env) |> Map.merge(%{
         "PREHEN_PROVIDER" => provider,
         "PREHEN_MODEL" => model,
         "PREHEN_PROMPT_PROFILE" => prompt_profile,
         "PREHEN_WORKSPACE" => workspace
       }),
       mcp_contract: mcp_launch.contract,
       mcp_status: mcp_launch.status
     }}
  end
end
```

```elixir
# lib/prehen/agents/wrappers/pi_coding_agent.ex
alias Prehen.Agents.Wrappers.PiLaunchContract

def build_launch_spec(%SessionConfig{} = session_config) do
  PiLaunchContract.build(session_config)
end
```

- [ ] **Step 4: Rebalance wrapper tests so launch expectations live with the contract**

```elixir
# test/prehen/agents/wrappers/pi_coding_agent_test.exs
test "open_session returns a synthetic agent_session_id without launching pi" do
  ...
end

test "send_message passes the turn text through the built launch contract" do
  ...
end
```

Run:

```bash
mix test test/prehen/agents/wrappers/pi_launch_contract_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
```

Expected:

- `PASS`
- launch-shape assertions now live in `pi_launch_contract_test.exs`
- wrapper tests still cover orchestration and runtime event mapping

- [ ] **Step 5: Commit the launch-contract extraction**

```bash
git add lib/prehen/agents/wrappers/pi_launch_contract.ex lib/prehen/agents/wrappers/pi_coding_agent.ex test/prehen/agents/wrappers/pi_launch_contract_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
git commit -m "refactor: extract pi launch contract"
```

## Task 3: Extract support probing and structured failure reasons

**Files:**
- Create: `lib/prehen/agents/wrappers/pi_support_probe.ex`
- Create: `test/prehen/agents/wrappers/pi_support_probe_test.exs`
- Modify: `lib/prehen/agents/wrappers/pi_coding_agent.ex`
- Modify: `lib/prehen/agents/registry.ex`
- Modify: `test/prehen/agents/registry_test.exs`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`

- [ ] **Step 1: Write the failing support-probe tests**

```elixir
# test/prehen/agents/wrappers/pi_support_probe_test.exs
defmodule Prehen.Agents.Wrappers.PiSupportProbeTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Wrappers.PiSupportProbe

  test "classifies cli argument rejection as cli_contract_mismatch" do
    assert {:error,
            %{
              reason: :cli_contract_mismatch,
              phase: :support_probe,
              stderr_excerpt: excerpt
            }} =
             PiSupportProbe.classify_exit(
               2,
               "",
               "error: unexpected argument '--mode' found\n"
             )

    assert excerpt =~ "unexpected argument '--mode' found"
  end

  test "classifies missing session header as protocol_header_invalid" do
    assert {:error, %{reason: :protocol_header_invalid, phase: :stdout_header}} =
             PiSupportProbe.classify_stdout_failure(:invalid_header, "", "{\"type\":\"agent_start\"}\n")
  end
end
```

```elixir
# test/prehen/agents/registry_test.exs
assert log =~ "cli_contract_mismatch"
assert log =~ "unexpected argument '--mode' found"
```

- [ ] **Step 2: Run the probe and registry tests and verify they fail**

Run:

```bash
mix test test/prehen/agents/wrappers/pi_support_probe_test.exs test/prehen/agents/registry_test.exs
```

Expected:

- `FAIL`
- `PiSupportProbe` does not exist yet
- registry log assertions still only see `contract_failed`

- [ ] **Step 3: Implement `PiSupportProbe` and wire `support_check/1` through it**

```elixir
# lib/prehen/agents/wrappers/pi_support_probe.ex
defmodule Prehen.Agents.Wrappers.PiSupportProbe do
  @moduledoc false

  def run(run_launch, host_runner) do
    case host_runner.(run_launch) do
      {:ok, %{header_seen?: true}} ->
        :ok

      {:error, {:stderr_exit, status, stdout, stderr}} ->
        classify_exit(status, stdout, stderr)

      {:error, {:protocol, :invalid_header, stdout, stderr}} ->
        {:error, %{reason: :protocol_header_invalid, phase: :stdout_header, stdout_excerpt: excerpt(stdout), stderr_excerpt: excerpt(stderr)}}

      {:error, {:protocol, :invalid_event, stdout, stderr}} ->
        {:error, %{reason: :protocol_event_invalid, phase: :stdout_events, stdout_excerpt: excerpt(stdout), stderr_excerpt: excerpt(stderr)}}

      {:error, {:timeout, stdout, stderr}} ->
        {:error, %{reason: :probe_timeout, phase: :support_probe, stdout_excerpt: excerpt(stdout), stderr_excerpt: excerpt(stderr)}}
    end
  end

  def classify_exit(status, stdout, stderr) when status in [1, 2] do
    detail = first_line(stderr) || "process exited with status #{status}"

    if String.contains?(detail, "unexpected argument") do
      {:error, %{reason: :cli_contract_mismatch, phase: :support_probe, detail: detail, stdout_excerpt: excerpt(stdout), stderr_excerpt: excerpt(stderr)}}
    else
      {:error, %{reason: :launch_failed, phase: :support_probe, detail: detail, stdout_excerpt: excerpt(stdout), stderr_excerpt: excerpt(stderr)}}
    end
  end
end
```

```elixir
# lib/prehen/agents/wrappers/pi_coding_agent.ex
alias Prehen.Agents.Wrappers.PiSupportProbe

def support_check(%SessionConfig{} = session_config) do
  with {:ok, launch} <- build_launch_spec(session_config),
       {:ok, _resolved_command} <- ExecutableHost.resolve_command(launch.executable),
       :ok <- PiSupportProbe.run(launch_for_turn(launch, "health check"), &run_support_probe_worker/1) do
    :ok
  else
    {:error, reason} -> classify_preflight_error(reason)
  end
end
```

```elixir
# lib/prehen/agents/registry.ex
defp format_rejection_reason(%{reason: reason, phase: phase} = detail) do
  [
    Atom.to_string(reason),
    "phase=" <> inspect(phase),
    if(is_binary(detail[:detail]), do: "detail=" <> detail.detail, else: nil),
    if(is_binary(detail[:stderr_excerpt]), do: "stderr=" <> inspect(detail.stderr_excerpt), else: nil)
  ]
  |> Enum.reject(&is_nil/1)
  |> Enum.join(" ")
end
```

- [ ] **Step 4: Update wrapper and registry assertions to the new structured reasons**

```elixir
# test/prehen/agents/wrappers/pi_coding_agent_test.exs
assert {:error, %{reason: :protocol_header_invalid}} = PiCodingAgent.support_check(session_config)
assert {:error, %{reason: :cli_contract_mismatch}} = PiCodingAgent.support_check(session_config)
assert {:error, %{reason: :probe_timeout}} = PiCodingAgent.support_check(session_config)
```

Run:

```bash
mix test test/prehen/agents/wrappers/pi_support_probe_test.exs test/prehen/agents/registry_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
```

Expected:

- `PASS`
- support-check failures now return maps with `reason` and `phase`
- registry logs show structured reasons instead of bare `contract_failed`

- [ ] **Step 5: Commit the support-probe diagnostics extraction**

```bash
git add lib/prehen/agents/wrappers/pi_support_probe.ex lib/prehen/agents/wrappers/pi_coding_agent.ex lib/prehen/agents/registry.ex test/prehen/agents/wrappers/pi_support_probe_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs test/prehen/agents/registry_test.exs
git commit -m "refactor: structure pi support diagnostics"
```

## Task 4: Update docs and run the final regression slice

**Files:**
- Modify: `README.md`
- Modify: `test/prehen/integration/pi_support_check_smoke_test.exs`

- [ ] **Step 1: Write the failing README and smoke-test assertions**

```markdown
# README.md
runtimes:
  pi:
    command: pi
    env: {}
```

```elixir
# test/prehen/integration/pi_support_check_smoke_test.exs
assert :ok = PiCodingAgent.support_check(session_config)
```

Add a note above the assertion that real failures should now expose structured reasons when the configured binary drifts from the Gateway-owned CLI contract.

- [ ] **Step 2: Run the targeted regression commands**

Run:

```bash
mix test test/prehen/runtime_config_test.exs test/prehen/user_config_test.exs test/prehen/config_test.exs test/prehen/agents/registry_test.exs test/prehen/agents/wrappers/pi_launch_contract_test.exs test/prehen/agents/wrappers/pi_support_probe_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
```

Expected:

- `PASS`
- config validation, launch assembly, and support diagnostics all pass together

- [ ] **Step 3: Run the opt-in real-`pi` support smoke when a compatible binary is configured**

Run:

```bash
PREHEN_REAL_PI_SUPPORT_CHECK=1 mix test test/prehen/integration/pi_support_check_smoke_test.exs
```

Expected:

- `PASS` with a `pi` binary that matches the Gateway-owned launch contract
- `FAIL` with a structured support-check reason when the configured binary has drifted

- [ ] **Step 4: Verify the repo state and create the final commit**

Run:

```bash
git status --short
```

Expected:

- only files from this plan are modified

Then commit:

```bash
git add README.md test/prehen/integration/pi_support_check_smoke_test.exs
git commit -m "docs: align runtime config and support check"
```

- [ ] **Step 5: Summarize the shipped behavior**

Capture in the final handoff:

```text
- runtime config only accepts command and env
- runtime args are rejected before wrapper probing
- pi launch assembly is Gateway-owned
- support-check failures expose structured reason and phase
- registry logs now surface actionable diagnostics
```

## Self-Review

Spec coverage check:

- thin runtime config boundary: Task 1
- Gateway-owned launch contract: Task 2
- structured support diagnostics: Task 3
- docs and smoke alignment: Task 4

Placeholder scan:

- no `TODO`, `TBD`, or "implement later" placeholders remain
- every task names exact files and commands

Type consistency:

- runtime config rejection uses `{:launch_config_invalid, :unsupported_args}` consistently
- structured support errors use `%{reason: atom(), phase: atom()}` consistently
- `PiLaunchContract.build/1` is the single entrypoint for launch assembly throughout the plan
