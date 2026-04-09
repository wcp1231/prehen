# Prehen Agent Runtime Contract V1 Implementation Plan

Status: Completed on 2026-04-08

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Migrate Prehen from the current `pi`-shaped launch adapter to the new Gateway-owned `run --stdio-json` runtime contract with explicit session metadata and stable environment variables.

**Architecture:** Introduce a contract-specific launch builder that emits the V1 CLI and env surface, update wrapper execution so turns travel over stdio JSON instead of launch-time positional prompt arguments, and keep support diagnostics explicit at the Gateway boundary. Preserve the thin user runtime config boundary of `command` plus `env`, while making session identity and session storage explicit in launch parameters.

**Tech Stack:** Elixir 1.19, OTP, Phoenix 1.8, ExUnit, existing agent wrapper infrastructure, stdio JSON protocol, filesystem-backed session directories

---

## Scope Check

This plan covers one bounded subsystem: the Gateway-owned agent runtime contract for launching stdio JSON agents.

It includes:

- introducing the V1 launch contract module shape
- generating `run --stdio-json` startup arguments
- passing explicit `session-dir` and `session-id`
- moving turn text fully onto stdio JSON instead of CLI positional arguments
- injecting `PREHEN_API_KEY` and `PREHEN_BASE_URL`
- updating wrapper tests and smoke tests
- updating docs and config guidance

It does not include:

- redesigning the stdio JSON event schema itself
- implementing the Rust agent
- preserving backward compatibility with the legacy `pi` CLI contract
- adding a `--session-mode` flag

## File Structure

### New files

- `docs/superpowers/plans/2026-04-08-prehen-agent-runtime-contract-v1.md`
  This implementation plan.
- `lib/prehen/agents/runtime_contract.ex`
  Shared helpers for deriving session ids, session roots, and normalized launch metadata independent of a specific wrapper.
- `test/prehen/agents/runtime_contract_test.exs`
  Focused tests for session-dir derivation, session-id requirements, and model normalization.

### Files to modify

- `lib/prehen/agents/session_config.ex`
  Add explicit runtime-launch fields needed by the V1 contract, such as `session_id`, `session_dir`, `workspace`, and any Gateway-owned transport metadata not already represented.
- `lib/prehen/agents/wrappers/pi_launch_contract.ex`
  Replace legacy `pi`-style flags with the V1 startup command shape and env surface.
- `lib/prehen/agents/wrappers/pi_coding_agent.ex`
  Stop treating the current turn as a launch-time positional argument and write turns over stdio JSON after process startup.
- `lib/prehen/agents/wrappers/executable_host.ex`
  Keep the relay-based child process bootstrap but ensure the wrapper can launch the V1 command shape cleanly without depending on appended prompt args.
- `lib/prehen/config.ex`
  Derive or pass through session-root defaults where needed by runtime setup.
- `lib/prehen/agents/registry.ex`
  Build support-check session configs with explicit `session_id` and `session_dir`.
- `README.md`
  Document the new runtime contract, required env vars, and session-dir behavior.
- `test/prehen/config_test.exs`
  Verify runtime config remains thin while the runtime contract fields are Gateway-owned.
- `test/prehen/agents/registry_test.exs`
  Verify registry-created support-check configs include explicit session metadata.
- `test/prehen/agents/wrappers/pi_launch_contract_test.exs`
  Replace legacy launch-shape assertions with the V1 command surface.
- `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
  Verify turn submission now happens over stdio JSON rather than CLI positional prompt args.
- `test/prehen/integration/pi_support_check_smoke_test.exs`
  Align smoke expectations with the V1 runtime contract.

### Deliberate decomposition choices

- Keep session metadata derivation out of `PiLaunchContract` so other future wrappers can reuse it.
- Keep the launch builder focused on startup contract only; message transport changes stay in `PiCodingAgent`.
- Preserve `ExecutableHost` as the low-level process bootstrap boundary rather than folding contract logic into it.

## Task 1: Introduce explicit runtime contract metadata

**Files:**
- Create: `lib/prehen/agents/runtime_contract.ex`
- Create: `test/prehen/agents/runtime_contract_test.exs`
- Modify: `lib/prehen/agents/session_config.ex`
- Modify: `lib/prehen/config.ex`
- Modify: `test/prehen/config_test.exs`

- [x] **Step 1: Write the failing runtime-contract metadata tests**

```elixir
# test/prehen/agents/runtime_contract_test.exs
defmodule Prehen.Agents.RuntimeContractTest do
  use ExUnit.Case, async: true

  alias Prehen.Agents.RuntimeContract
  alias Prehen.Agents.SessionConfig

  test "normalizes provider/model into provider slash model form" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "github-copilot",
      model: "gpt-5.4-mini",
      prompt_profile: "coder_default"
    }

    assert {:ok, "github-copilot/gpt-5.4-mini"} =
             RuntimeContract.runtime_model(session_config)
  end

  test "derives the default session dir under the prehen agent root" do
    assert {:ok, "/tmp/prehen_home/agents/coder/sessions"} =
             RuntimeContract.session_dir("coder", "/tmp/prehen_home")
  end

  test "rejects missing session id" do
    session_config = %SessionConfig{
      profile_name: "coder",
      provider: "github-copilot",
      model: "gpt-5.4-mini",
      prompt_profile: "coder_default"
    }

    assert {:error, :missing_session_id} = RuntimeContract.session_id(session_config)
  end
end
```

```elixir
# test/prehen/config_test.exs
assert {:ok, session_config} = Config.resolve_session_config(config, agent: "coder")
assert session_config.session_dir == "/tmp/prehen_home/agents/coder/sessions"
assert is_binary(session_config.session_id)
```

- [x] **Step 2: Run the focused metadata tests and verify they fail**

Run:

```bash
mix test test/prehen/agents/runtime_contract_test.exs test/prehen/config_test.exs
```

Expected:

- `FAIL`
- `Prehen.Agents.RuntimeContract` does not exist yet
- `SessionConfig` does not yet carry explicit session metadata

- [x] **Step 3: Implement the shared runtime-contract helpers**

```elixir
# lib/prehen/agents/runtime_contract.ex
defmodule Prehen.Agents.RuntimeContract do
  @moduledoc false

  alias Prehen.Agents.SessionConfig

  def runtime_model(%SessionConfig{provider: provider, model: model})
      when is_binary(provider) and is_binary(model) do
    {:ok, provider <> "/" <> model}
  end

  def runtime_model(_session_config), do: {:error, :missing_runtime_model}

  def session_dir(agent_id, prehen_home)
      when is_binary(agent_id) and agent_id != "" and is_binary(prehen_home) and prehen_home != "" do
    {:ok, Path.join([prehen_home, "agents", agent_id, "sessions"])}
  end

  def session_dir(_agent_id, _prehen_home), do: {:error, :missing_session_dir}

  def session_id(%SessionConfig{session_id: session_id}) when is_binary(session_id) and session_id != "" do
    {:ok, session_id}
  end

  def session_id(_session_config), do: {:error, :missing_session_id}
end
```

```elixir
# lib/prehen/agents/session_config.ex
defstruct [
  :profile_name,
  :provider,
  :model,
  :llm_route,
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

- [x] **Step 4: Derive session metadata during config resolution**

```elixir
# lib/prehen/config.ex
session_id = "sess_" <> Integer.to_string(System.unique_integer([:positive]))
{:ok, session_dir} = RuntimeContract.session_dir(profile.name, prehen_home_root(overrides))

%SessionConfig{
  ...
  session_id: session_id,
  session_dir: session_dir
}
```

Run:

```bash
mix test test/prehen/agents/runtime_contract_test.exs test/prehen/config_test.exs
```

Expected:

- `PASS`
- session metadata is explicit on resolved session configs

- [x] **Step 5: Commit the session metadata groundwork**

```bash
git add lib/prehen/agents/runtime_contract.ex lib/prehen/agents/session_config.ex lib/prehen/config.ex test/prehen/agents/runtime_contract_test.exs test/prehen/config_test.exs
git commit -m "feat: derive explicit agent session metadata"
```

## Task 2: Replace the legacy startup command with runtime contract v1

**Files:**
- Modify: `lib/prehen/agents/wrappers/pi_launch_contract.ex`
- Modify: `test/prehen/agents/wrappers/pi_launch_contract_test.exs`

- [x] **Step 1: Write the failing V1 launch-contract tests**

```elixir
# test/prehen/agents/wrappers/pi_launch_contract_test.exs
test "builds the v1 runtime contract command shape" do
  session_config =
    session_config("/tmp/prehen_workspace",
      provider: "github-copilot",
      model: "gpt-5.4-mini",
      session_id: "sess_123",
      session_dir: "/tmp/prehen_home/agents/coder/sessions",
      system_prompt: "You are Prehen coder."
    )

  assert {:ok, launch} = PiLaunchContract.build(session_config)
  assert launch.runtime_command == "pi"

  assert launch.runtime_args == [
           "run",
           "--stdio-json",
           "--model",
           "github-copilot/gpt-5.4-mini",
           "--session-dir",
           "/tmp/prehen_home/agents/coder/sessions",
           "--session-id",
           "sess_123",
           "--workspace",
           "/tmp/prehen_workspace",
           "--system-prompt",
           "You are Prehen coder."
         ]
end
```

- [x] **Step 2: Run the launch-contract tests and verify they fail**

Run:

```bash
mix test test/prehen/agents/wrappers/pi_launch_contract_test.exs
```

Expected:

- `FAIL`
- launch builder still emits legacy `--mode json` / shell wrapper shape

- [x] **Step 3: Replace legacy flag assembly with the V1 command surface**

```elixir
# lib/prehen/agents/wrappers/pi_launch_contract.ex
runtime_launch_args = [
  "run",
  "--stdio-json",
  "--model",
  runtime_model,
  "--session-dir",
  session_dir,
  "--session-id",
  session_id,
  "--workspace",
  workspace,
  "--system-prompt",
  system_prompt
] ++ mcp_launch.args

{:ok,
 %{
   executable: command,
   args: runtime_launch_args,
   runtime_command: command,
   runtime_args: runtime_launch_args,
   cwd: workspace,
   system_prompt: system_prompt,
   env: ...
 }}
```

- [x] **Step 4: Replace `OPENAI_*` launch env with the Prehen-named env contract**

```elixir
# lib/prehen/agents/wrappers/pi_launch_contract.ex
env =
  env
  |> Map.merge(%{
    "PREHEN_API_KEY" => local_gateway_api_key(),
    "PREHEN_BASE_URL" => local_llm_gateway_base_url(),
    "PREHEN_PROVIDER" => provider,
    "PREHEN_MODEL" => model,
    "PREHEN_PROMPT_PROFILE" => prompt_profile,
    "PREHEN_WORKSPACE" => workspace
  })
```

Run:

```bash
mix test test/prehen/agents/wrappers/pi_launch_contract_test.exs
```

Expected:

- `PASS`
- launch contract now emits `run --stdio-json`
- startup carries explicit session metadata

- [x] **Step 5: Commit the v1 startup contract**

```bash
git add lib/prehen/agents/wrappers/pi_launch_contract.ex test/prehen/agents/wrappers/pi_launch_contract_test.exs
git commit -m "refactor: switch to agent runtime contract v1"
```

## Task 3: Move turn submission fully onto stdio JSON

**Files:**
- Modify: `lib/prehen/agents/wrappers/pi_coding_agent.ex`
- Modify: `lib/prehen/agents/wrappers/executable_host.ex`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`

- [x] **Step 1: Write the failing wrapper transport tests**

```elixir
# test/prehen/agents/wrappers/pi_coding_agent_test.exs
test "send_message writes the current turn over stdio instead of appending it as a launch arg" do
  ...
  refute Enum.member?(launch_capture["args"], "ping")
  assert launch_capture["stdin"] =~ "\"type\":\"message\""
  assert launch_capture["stdin"] =~ "\"text\":\"ping\""
end
```

- [x] **Step 2: Run the wrapper transport tests and verify they fail**

Run:

```bash
mix test test/prehen/agents/wrappers/pi_coding_agent_test.exs
```

Expected:

- `FAIL`
- wrapper still appends the turn text as a positional startup argument

- [x] **Step 3: Start the host with initialization-only args**

```elixir
# lib/prehen/agents/wrappers/pi_coding_agent.ex
defp launch_for_turn(launch, _turn_text) do
  %{
    command: launch.runtime_command,
    args: launch.runtime_args,
    env: launch.env
  }
end
```

- [x] **Step 4: Write the current turn onto stdio after process launch**

```elixir
# lib/prehen/agents/wrappers/pi_coding_agent.ex
with {:ok, host} <- start_turn_host(launch, turn_input),
     :ok <- ExecutableHost.write(host, Jason.encode_to_iodata!(%{
       type: "message",
       text: turn_input
     })) do
  ...
end
```

Run:

```bash
mix test test/prehen/agents/wrappers/pi_coding_agent_test.exs
```

Expected:

- `PASS`
- current turns travel over stdio JSON
- launch args stay purely initialization-oriented

- [x] **Step 5: Commit the stdio turn transport change**

```bash
git add lib/prehen/agents/wrappers/pi_coding_agent.ex lib/prehen/agents/wrappers/executable_host.ex test/prehen/agents/wrappers/pi_coding_agent_test.exs
git commit -m "refactor: submit agent turns over stdio"
```

## Task 4: Align support checks and registry setup with v1 session binding

**Files:**
- Modify: `lib/prehen/agents/registry.ex`
- Modify: `test/prehen/agents/registry_test.exs`
- Modify: `test/prehen/integration/pi_support_check_smoke_test.exs`

- [x] **Step 1: Write the failing support-check session-binding tests**

```elixir
# test/prehen/agents/registry_test.exs
assert_receive {:registry_support_check_session_config,
                %Prehen.Agents.SessionConfig{
                  session_id: session_id,
                  session_dir: session_dir
                }}

assert is_binary(session_id)
assert session_dir =~ "/agents/coder/sessions"
```

```elixir
# test/prehen/integration/pi_support_check_smoke_test.exs
assert :ok = PiCodingAgent.support_check(session_config)
```

- [x] **Step 2: Run the registry and smoke tests and verify the gaps**

Run:

```bash
mix test test/prehen/agents/registry_test.exs test/prehen/integration/pi_support_check_smoke_test.exs
```

Expected:

- `FAIL` or incomplete assertions
- support-check session metadata is not fully aligned with the new contract

- [x] **Step 3: Ensure registry-built support checks always carry session metadata**

```elixir
# lib/prehen/agents/registry.ex
%SessionConfig{
  base_session_config
  | workspace: profile_environment.workspace_dir,
    profile_dir: profile_environment.profile_dir,
    system_prompt: system_prompt,
    session_id: base_session_config.session_id || generated_support_check_session_id(profile.name),
    session_dir: base_session_config.session_dir
}
```

- [x] **Step 4: Re-run the focused registry and smoke slice**

Run:

```bash
mix test test/prehen/agents/registry_test.exs test/prehen/integration/pi_support_check_smoke_test.exs
```

Expected:

- `PASS`
- support-check sessions are production-shaped under the V1 contract

- [x] **Step 5: Commit the session-binding alignment**

```bash
git add lib/prehen/agents/registry.ex test/prehen/agents/registry_test.exs test/prehen/integration/pi_support_check_smoke_test.exs
git commit -m "test: align support checks with session-bound runtime contract"
```

## Task 5: Update docs and run the final regression slice

**Files:**
- Modify: `README.md`
- Modify: `docs/superpowers/specs/2026-04-08-agent-runtime-launch-contract-and-diagnostics-design.md`

- [x] **Step 1: Write the failing doc assertions**

```markdown
# README.md
runtimes:
  rust-agent:
    command: "/path/to/prehen-agent"
    env: {}

The Gateway starts the agent with:
- `run --stdio-json`
- `--model <provider/model>`
- `--session-dir <session-dir>`
- `--session-id <session-id>`
- `--workspace <workspace>`
- `--system-prompt <system-prompt>`
```

- [x] **Step 2: Update the old launch-contract design doc to point at the new v1 spec**

```markdown
This document remains the transition design for the legacy `pi` adapter.
The long-term runtime target contract is defined in:
`docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
```

- [x] **Step 3: Run the full targeted regression slice**

Run:

```bash
mix test test/prehen/agents/runtime_contract_test.exs test/prehen/runtime_config_test.exs test/prehen/user_config_test.exs test/prehen/config_test.exs test/prehen/agents/registry_test.exs test/prehen/agents/wrappers/pi_launch_contract_test.exs test/prehen/agents/wrappers/pi_support_probe_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs test/prehen/integration/pi_support_check_smoke_test.exs
```

Expected:

- `PASS`
- runtime metadata, launch contract, support diagnostics, and stdio turn transport all pass together

- [x] **Step 4: Verify repo state and commit the docs sweep**

Run:

```bash
git status --short
```

Expected:

- only files from this plan are modified

Then commit:

```bash
git add README.md docs/superpowers/specs/2026-04-08-agent-runtime-launch-contract-and-diagnostics-design.md
git commit -m "docs: publish agent runtime contract v1"
```

- [x] **Step 5: Summarize shipped behavior**

Capture in the final handoff:

```text
- Gateway launches agents with `run --stdio-json`
- session identity is explicit through `session-dir` and `session-id`
- turns move over stdio JSON instead of startup positional args
- Gateway injects `PREHEN_API_KEY` and `PREHEN_BASE_URL`
- user runtime config remains `command` plus `env`
```

## Self-Review

Spec coverage check:

- stable startup command: Task 2
- explicit session binding: Task 1 and Task 4
- stdio turn boundary: Task 3
- user config remains thin: Task 1 and Task 5
- docs and migration context: Task 5

Placeholder scan:

- no `TODO`, `TBD`, or “similar to above” placeholders remain
- every task names exact files and commands

Type consistency:

- `session_id` and `session_dir` are introduced once and reused consistently
- `<provider>/<model>` normalization is introduced once in runtime metadata helpers
- `run --stdio-json` is the single startup command surface throughout the plan
