# Agent VFS MCP Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

Implementation note:
- the core VFS and `fs.*` surface described here has been implemented in the current codebase
- the checkbox list below has been updated to reflect that this implementation slice landed, but it should still be read as historical execution tracking rather than the full current product status
- deferred items still include `bash.*`, shell execution, and non-local virtual-resource adapters

**Goal:** Add a session-scoped VFS-backed MCP filesystem surface to Prehen so profiles can access `/workspace`, `/tmp`, and configured `/mounts/<id>` through `fs.read`, `fs.write`, `fs.edit`, `fs.grep`, `fs.find`, and `fs.ls`, while reserving layout metadata needed for a future shell-oriented exec runner.

**Architecture:** Extend the existing profile runtime environment with a frozen session mount table plus stable layout metadata, then route all filesystem MCP calls through a new `Prehen.VFS` boundary instead of touching `File` directly in tool code. Keep the external MCP tool protocol close to `pi` while keeping path normalization, authorization, mount resolution, audit, and future adapter extensibility inside Prehen. Reserve a separate future `Prehen.Exec` / `bash.*` layer for shell execution so the current `fs.*` plan stays focused.

**Tech Stack:** Elixir 1.19, OTP GenServer, Phoenix 1.8, Bandit, ExUnit, local HTTP MCP JSON-RPC, YAML config via `yaml_elixir`, existing `TraceCollector`, filesystem-backed local VFS adapter

---

## Scope Check

This plan covers one bounded feature set from [2026-04-04-agent-vfs-mcp-design.md](/Users/wenchunpeng/Hack/elixir/prehen/docs/superpowers/specs/2026-04-04-agent-vfs-mcp-design.md):

- config-driven global and profile-local mounts
- a stable VFS tree with `/workspace`, `/tmp`, and `/mounts/<id>`
- session-time mount-table freezing
- reserved shell compatibility layout metadata for `/home/user -> /workspace`
- MCP filesystem tools:
  - `fs.read`
  - `fs.write`
  - `fs.edit`
  - `fs.grep`
  - `fs.find`
  - `fs.ls`
- local filesystem adapter only
- prompt and capability updates for `fs.*`
- audit coverage for filesystem tool execution

It does not cover:

- `fs.hashline_edit`
- database-backed or document-backed adapters
- delete, move, rename, mkdir, chmod, or shell execution tools
- `bash.*`, `Prehen.Exec`, or a shell-oriented exec runner
- dynamic mount authorization during a live session

Execution note:

- Implement this plan in an isolated worktree before touching runtime code.
- Keep commits small and task-scoped.

## File Structure

### New files

- `lib/prehen/vfs.ex`
  Public entry point for filesystem operations from MCP tools.
- `lib/prehen/vfs/layout.ex`
  Stable session layout metadata for canonical paths and future shell aliases.
- `lib/prehen/vfs/path.ex`
  Virtual path normalization and relative-path resolution.
- `lib/prehen/vfs/mount.ex`
  Mount struct and access/type normalization helpers.
- `lib/prehen/vfs/mount_table.ex`
  Session-scoped frozen mount table and virtual-path ownership lookup.
- `lib/prehen/vfs/adapter.ex`
  Tool-oriented behavior for VFS adapters.
- `lib/prehen/vfs/adapters/local.ex`
  Local filesystem adapter implementing read/list/find/grep/write/edit.
- `lib/prehen/mcp/tools/fs.ex`
  MCP tool entrypoints for `fs.read/write/edit/grep/find/ls`.
- `test/prehen/vfs/path_test.exs`
  Path normalization and path-escape rejection coverage.
- `test/prehen/vfs/layout_test.exs`
  Canonical layout and future shell compatibility alias coverage.
- `test/prehen/vfs/mount_table_test.exs`
  Mount resolution, ownership, and access behavior coverage.
- `test/prehen/vfs/adapters/local_test.exs`
  Local adapter unit tests for read-only and read-write operations.
- `test/prehen/mcp/tools/fs_test.exs`
  Direct tool-layer coverage for argument handling and error mapping.
- `test/prehen/integration/mcp_fs_test.exs`
  Session-scoped HTTP MCP integration coverage for filesystem tools.

### Files to modify

- `lib/prehen/user_config.ex`
  Parse and normalize global mounts and profile-local mounts from `config.yaml`.
- `lib/prehen/config.ex`
  Bridge normalized mount config into profile/session resolution.
- `lib/prehen/agents/profile.ex`
  Carry mount-related metadata needed for session resolution.
- `lib/prehen/agents/session_config.ex`
  Add the frozen mount table plus layout metadata to session config.
- `lib/prehen/client/surface.ex`
  Resolve session config with VFS mount table and expanded MCP capabilities.
- `lib/prehen/gateway/session_worker.ex`
  Attach the mount table to session MCP context and audit filesystem tool availability.
- `lib/prehen/mcp/session_auth.ex`
  Preserve capability lists including `fs.*`.
- `lib/prehen/mcp/tool_dispatch.ex`
  Register and dispatch filesystem tools alongside skills tools.
- `lib/prehen/prompt_builder.ex`
  Add concise `fs.*` guidance to the system prompt runtime context.
- `test/prehen/config_test.exs`
  Cover config bridging of mounts into runtime profile state.
- `test/prehen/client/surface_test.exs`
  Cover session resolution of the frozen mount table and expanded MCP capabilities.
- `test/prehen/gateway/session_worker_test.exs`
  Cover session-scoped MCP context now including mount table data.
- `test/prehen/integration/platform_runtime_test.exs`
  Cover session startup behavior with configured mounts.
- `README.md`
  Document VFS mounts and `fs.*` MCP tools after implementation.
- `docs/architecture/current-system.md`
  Update architecture snapshot after implementation lands.

### Deliberate decomposition choices

- Keep VFS path logic separate from mount resolution logic. Virtual-path normalization and mount ownership are different responsibilities.
- Keep canonical Prehen paths separate from any future shell compatibility aliases such as `/home/user`.
- Keep the adapter behavior tool-oriented. Do not design a fake POSIX API just to support future backends.
- Reserve shell execution for a future `Prehen.Exec` boundary instead of stretching `fs.*` into a shell surface.
- Land read-only filesystem operations before write operations so path safety and mount boundaries are proven before mutation code lands.
- Add MCP tool registration only after the VFS core is stable enough to support end-to-end tests.

### Plan note

This plan intentionally implements only the canonical Prehen VFS contract.

- `/workspace`, `/mounts/<id>`, and `/tmp` are the phase-1 paths that `fs.*` must support.
- `/home/user`, `/bin`, and `/usr/bin` are future shell-compatibility concerns and should only be represented as layout metadata or deferred tests in this plan.

## Recommended First Execution Batch

To keep the first implementation slice tight and immediately useful for the current `pi -> MCP -> Prehen` path, execute the plan in this order:

1. `Task 1`
   Extend user config, profile metadata, and `SessionConfig` so a gateway session can carry frozen mount-table data.
2. `Task 2`
   Build `Prehen.VFS.Path`, `Layout`, `Mount`, and `MountTable` so canonical path ownership is stable before any tool execution.
3. `Task 3`
   Implement read-only local adapter operations first: `fs.ls`, `fs.read`, `fs.find`, and `fs.grep`.
4. `Task 6`
   Freeze the mount table into session startup and MCP auth context so runtime-facing MCP calls receive session-scoped VFS state through the existing `SessionWorker -> SessionAuth -> MCPController` chain.
5. `Task 5`
   Expose read-only `fs.*` tools through `ToolDispatch` and update prompt guidance so `pi` can actually discover and call them.

Only after those five pieces are green should execution continue to:

- `Task 4`
  Write and edit support with access enforcement.
- `Task 7`
  Audit coverage and end-to-end regression expansion.

This execution order intentionally differs from the full task numbering. The purpose is to get one complete read-only vertical slice working first:

- config
- session startup
- mount freezing
- MCP dispatch
- VFS read-only operations
- `pi`-visible tool discovery

## Task 1: Extend User Config and Session Config for Mounts

**Files:**
- Create: `test/prehen/vfs/layout_test.exs`
- Create: `test/prehen/vfs/mount_table_test.exs`
- Modify: `lib/prehen/user_config.ex`
- Modify: `lib/prehen/config.ex`
- Modify: `lib/prehen/agents/profile.ex`
- Modify: `lib/prehen/agents/session_config.ex`
- Modify: `test/prehen/config_test.exs`

- [x] **Step 1: Write failing config normalization tests for mounts**

```elixir
# test/prehen/config_test.exs
test "load bridges global and profile-local mounts from user config" do
  user_config = %{
    profiles: [
      %{
        id: "coder",
        label: "Coder",
        runtime: "pi",
        default_provider: "github-copilot",
        default_model: "gpt-5.4-mini",
        mounts: [
          %{ref: "repo_main", target: "/mounts/repo_main"},
          %{id: "notes", type: "local", source: "/tmp/notes", target: "/mounts/notes", access: "read_write"}
        ]
      }
    ],
    mounts: %{
      "repo_main" => %{"type" => "local", "source" => "/tmp/repo", "access" => "read_write"}
    },
    providers: %{},
    channels: %{}
  }

  config = Prehen.Config.load(user_config: user_config)
  [profile] = config.agent_profiles

  assert profile.metadata.mounts == [
           %{ref: "repo_main", target: "/mounts/repo_main"},
           %{id: "notes", type: "local", source: "/tmp/notes", target: "/mounts/notes", access: "read_write"}
         ]

  assert config.mounts == %{
           "repo_main" => %{type: "local", source: "/tmp/repo", access: "read_write"}
         }
end
```

```elixir
# test/prehen/vfs/mount_table_test.exs
defmodule Prehen.VFS.MountTableTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS.MountTable

  test "build injects workspace, tmp, and resolves referenced mounts" do
    profile = %{
      id: "coder",
      workspace_dir: "/tmp/prehen/profiles/coder",
      mounts: [
        %{ref: "repo_main", target: "/mounts/repo_main"},
        %{id: "notes", type: "local", source: "/tmp/notes", target: "/mounts/notes", access: "read_write"}
      ]
    }

    global_mounts = %{
      "repo_main" => %{type: "local", source: "/tmp/repo", access: "read_write"}
    }

    assert {:ok, table} = MountTable.build(profile, global_mounts)
    assert table.cwd == "/workspace"
    assert Map.has_key?(table.mounts, "/workspace")
    assert Map.has_key?(table.mounts, "/tmp")
    assert Map.has_key?(table.mounts, "/mounts/repo_main")
    assert Map.has_key?(table.mounts, "/mounts/notes")
    assert table.home == "/home/user"
  end
end
```

```elixir
# test/prehen/vfs/layout_test.exs
defmodule Prehen.VFS.LayoutTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS.Layout

  test "default session layout keeps canonical paths separate from shell aliases" do
    layout = Layout.build("coder")

    assert layout.cwd == "/workspace"
    assert layout.home == "/home/user"
    assert layout.tmp_dir == "/tmp"
    assert layout.aliases["/home/user"] == "/workspace"
  end
end
```

- [x] **Step 2: Run the focused tests to verify they fail**

Run:

```bash
mix test --no-start test/prehen/config_test.exs test/prehen/vfs/mount_table_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Add normalized mount data to user config and runtime config**

```elixir
# lib/prehen/user_config.ex
def empty do
  %{profiles: [], mounts: %{}, providers: %{}, channels: %{}}
end

def normalize(data) when is_map(data) do
  %{
    profiles: normalize_profiles(fetch_attr(data, :profiles)),
    mounts: normalize_named_map(fetch_attr(data, :mounts)),
    providers: normalize_named_map(fetch_attr(data, :providers)),
    channels: normalize_named_map(fetch_attr(data, :channels))
  }
end

defp normalize_profile(profile) when is_map(profile) do
  %{
    id: normalize_optional_string(fetch_attr(profile, :id)),
    label: normalize_optional_string(fetch_attr(profile, :label)),
    description: normalize_optional_string(fetch_attr(profile, :description)),
    runtime: normalize_optional_string(fetch_attr(profile, :runtime)),
    default_provider: normalize_optional_string(fetch_attr(profile, :default_provider)),
    default_model: normalize_optional_string(fetch_attr(profile, :default_model)),
    mounts: normalize_mount_entries(fetch_attr(profile, :mounts)),
    enabled: normalize_enabled(fetch_attr(profile, :enabled))
  }
end

defp normalize_mount_entries(entries) when is_list(entries) do
  Enum.map(entries, fn entry ->
    entry
    |> stringify_keys()
    |> Map.take(["id", "ref", "type", "source", "target", "access"])
    |> Map.new(fn {key, value} -> {String.to_atom(key), value} end)
  end)
end

defp normalize_mount_entries(_entries), do: []
```

```elixir
# lib/prehen/config.ex
def load(overrides \\ []) do
  user_config = load_user_config(overrides)

  %{
    timeout_ms: int_config(overrides, :timeout_ms, "PREHEN_TIMEOUT_MS", @default_timeout_ms),
    trace_json: bool_config(overrides, :trace_json, "PREHEN_TRACE_JSON", false),
    mounts: Map.get(user_config, :mounts, %{}),
    agent_profiles: agent_profiles_config(overrides, user_config),
    agent_implementations: agent_implementations_config(overrides)
  }
end

defp bridge_user_profile(profile) when is_map(profile) do
  with :ok <- enabled_profile(profile),
       {:ok, name} <- required_user_string(profile, :id),
       {:ok, label} <- required_user_string(profile, :label),
       {:ok, implementation} <- user_runtime_implementation(profile),
       {:ok, default_provider} <- required_user_string(profile, :default_provider),
       {:ok, default_model} <- required_user_string(profile, :default_model) do
    {:ok,
     %{
       name: name,
       label: label,
       description: normalize_optional_string(fetch_attr(profile, :description)),
       implementation: implementation,
       default_provider: default_provider,
       default_model: default_model,
       prompt_profile: default_prompt_profile(name),
       workspace_policy: @default_workspace_policy,
       metadata: %{mounts: fetch_attr(profile, :mounts) || []}
     }}
  end
end
```

```elixir
# lib/prehen/agents/session_config.ex
defstruct [
  :profile_name,
  :provider,
  :model,
  :prompt_profile,
  :workspace_policy,
  :implementation,
  :workspace,
  :profile_dir,
  :system_prompt,
  :mount_table,
  :cwd,
  :home,
  :tmp_dir
]
```

- [x] **Step 4: Run the focused tests to verify they pass**

Run:

```bash
mix test --no-start test/prehen/config_test.exs test/prehen/vfs/mount_table_test.exs
```

Expected:

```text
PASS
```

- [x] **Step 5: Commit**

```bash
git add lib/prehen/user_config.ex lib/prehen/config.ex lib/prehen/agents/profile.ex lib/prehen/agents/session_config.ex test/prehen/config_test.exs test/prehen/vfs/mount_table_test.exs
git commit -m "feat: add mount config scaffolding"
```

## Task 2: Build VFS Path and Mount-Table Core

**Files:**
- Create: `lib/prehen/vfs/layout.ex`
- Create: `lib/prehen/vfs/path.ex`
- Create: `lib/prehen/vfs/mount.ex`
- Create: `lib/prehen/vfs/mount_table.ex`
- Modify: `test/prehen/vfs/layout_test.exs`
- Modify: `test/prehen/vfs/mount_table_test.exs`
- Create: `test/prehen/vfs/path_test.exs`

- [x] **Step 1: Write failing VFS path and mount-resolution tests**

```elixir
# test/prehen/vfs/path_test.exs
defmodule Prehen.VFS.PathTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS.Path

  test "resolves relative paths against virtual cwd" do
    assert {:ok, "/workspace/lib/prehen.ex"} = Path.resolve("lib/prehen.ex", "/workspace")
  end

  test "keeps valid virtual absolute paths" do
    assert {:ok, "/mounts/repo/README.md"} = Path.resolve("/mounts/repo/README.md", "/workspace")
  end

  test "keeps tmp paths inside the canonical layout" do
    assert {:ok, "/tmp/run.log"} = Path.resolve("/tmp/run.log", "/workspace")
  end

  test "rejects path escape" do
    assert {:error, :invalid_path} = Path.resolve("../secret", "/workspace")
  end
end
```

```elixir
# test/prehen/vfs/mount_table_test.exs
test "resolve_path finds owning mount and mount-relative suffix" do
  {:ok, table} =
    MountTable.build(
      %{id: "coder", workspace_dir: "/tmp/prehen/profiles/coder", mounts: []},
      %{}
    )

  assert {:ok, mount, "lib/prehen.ex"} = MountTable.resolve_path(table, "/workspace/lib/prehen.ex")
  assert mount.target == "/workspace"
  assert {:ok, tmp_mount, "run.log"} = MountTable.resolve_path(table, "/tmp/run.log")
  assert tmp_mount.target == "/tmp"
end
```

- [x] **Step 2: Run the focused tests to verify they fail**

Run:

```bash
mix test --no-start test/prehen/vfs/path_test.exs test/prehen/vfs/mount_table_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Implement path normalization and frozen mount-table resolution**

```elixir
# lib/prehen/vfs/path.ex
defmodule Prehen.VFS.Path do
  @spec resolve(String.t(), String.t()) :: {:ok, String.t()} | {:error, :invalid_path}
  def resolve(path, cwd) when is_binary(path) and is_binary(cwd) do
    candidate =
      if String.starts_with?(path, "/") do
        path
      else
        Path.join(cwd, path)
      end

    normalized =
      candidate
      |> String.split("/", trim: true)
      |> Enum.reduce_while([], fn
        ".", acc -> {:cont, acc}
        "..", _acc -> {:halt, :invalid}
        part, acc -> {:cont, [part | acc]}
      end)

    case normalized do
      :invalid -> {:error, :invalid_path}
      parts -> {:ok, "/" <> Enum.reverse(parts) |> Enum.join("/")}
    end
  end
end
```

```elixir
# lib/prehen/vfs/layout.ex
defmodule Prehen.VFS.Layout do
  defstruct [:cwd, :home, :tmp_dir, aliases: %{}]

  def build(_profile_id) do
    %__MODULE__{
      cwd: "/workspace",
      home: "/home/user",
      tmp_dir: "/tmp",
      aliases: %{"/home/user" => "/workspace"}
    }
  end
end
```

```elixir
# lib/prehen/vfs/mount_table.ex
defmodule Prehen.VFS.MountTable do
  alias Prehen.VFS.Layout
  alias Prehen.VFS.Mount
  alias Prehen.VFS.Path
  alias Prehen.VFS.Adapters.Local

  defstruct [:cwd, :home, :tmp_dir, mounts: %{}]

  def build(profile_env, global_mounts) do
    layout = Layout.build(profile_env.id)

    mounts =
      [
        Mount.workspace(profile_env.id, profile_env.workspace_dir),
        Mount.tmp(profile_env.id)
        | Mount.resolve_profile_mounts(profile_env.mounts, global_mounts)
      ]
      |> Enum.map(&{&1.target, &1})
      |> Map.new()

    {:ok, %__MODULE__{cwd: layout.cwd, home: layout.home, tmp_dir: layout.tmp_dir, mounts: mounts}}
  end

  def resolve_path(%__MODULE__{} = table, input_path) do
    with {:ok, path} <- Path.resolve(input_path, table.cwd),
         {:ok, mount} <- find_mount(table, path) do
      suffix = String.trim_leading(path, mount.target) |> String.trim_leading("/")
      {:ok, mount, suffix}
    end
  end

  def adapter_for(%Mount{type: :local}), do: Local
  def adapter_for(_mount), do: :adapter_not_implemented

  def ensure_supported(:adapter_not_implemented), do: {:error, :adapter_not_implemented}
  def ensure_supported(_adapter), do: :ok

  def ensure_writable(%Mount{access: :read_write}), do: :ok
  def ensure_writable(%Mount{target: "/workspace"}), do: :ok
  def ensure_writable(_mount), do: {:error, :read_only_mount}

  defp find_mount(%__MODULE__{mounts: mounts}, path) do
    mounts
    |> Enum.sort_by(fn {target, _mount} -> String.length(target) end, :desc)
    |> Enum.find_value({:error, :not_found}, fn {target, mount} ->
      if path == target or String.starts_with?(path, target <> "/"), do: {:ok, mount}, else: nil
    end)
  end
end
```

```elixir
# lib/prehen/vfs/mount.ex
defmodule Prehen.VFS.Mount do
  defstruct [:id, :type, :target, :source, :access]

  def workspace(profile_id, workspace_dir) do
    %__MODULE__{
      id: "workspace:#{profile_id}",
      type: :local,
      target: "/workspace",
      source: workspace_dir,
      access: :read_write
    }
  end

  def tmp(profile_id) do
    tmp_dir = Path.join(System.tmp_dir!(), "prehen_sessions/#{profile_id}")

    %__MODULE__{
      id: "tmp:#{profile_id}",
      type: :local,
      target: "/tmp",
      source: tmp_dir,
      access: :read_write
    }
  end

  def resolve_profile_mounts(entries, global_mounts) do
    Enum.map(entries, fn
      %{ref: ref, target: target} ->
        attrs = Map.fetch!(global_mounts, ref)
        %__MODULE__{id: ref, type: String.to_atom(attrs.type), source: attrs.source, target: target, access: String.to_atom(attrs.access)}

      %{id: id, type: type, source: source, target: target, access: access} ->
        %__MODULE__{id: id, type: String.to_atom(type), source: source, target: target, access: String.to_atom(access)}
    end)
  end
end
```

- [x] **Step 4: Run the focused tests to verify they pass**

Run:

```bash
mix test --no-start test/prehen/vfs/path_test.exs test/prehen/vfs/mount_table_test.exs
```

Expected:

```text
PASS
```

- [x] **Step 5: Commit**

```bash
git add lib/prehen/vfs/path.ex lib/prehen/vfs/mount.ex lib/prehen/vfs/mount_table.ex test/prehen/vfs/path_test.exs test/prehen/vfs/mount_table_test.exs
git commit -m "feat: add vfs path and mount table core"
```

## Task 3: Implement Read-Only Local Adapter Operations

**Files:**
- Create: `lib/prehen/vfs/adapter.ex`
- Create: `lib/prehen/vfs/adapters/local.ex`
- Create: `lib/prehen/vfs.ex`
- Create: `test/prehen/vfs/adapters/local_test.exs`

- [x] **Step 1: Write failing local-adapter tests for `fs.ls`, `fs.find`, `fs.grep`, and `fs.read`**

```elixir
# test/prehen/vfs/adapters/local_test.exs
defmodule Prehen.VFS.Adapters.LocalTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS
  alias Prehen.VFS.Mount
  alias Prehen.VFS.MountTable

  setup do
    root = Path.join(System.tmp_dir!(), "prehen_vfs_local_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "README.md"), "# Hello\n")
    File.write!(Path.join(root, "lib", "app.ex"), "defmodule App do\nend\n")

    table = %MountTable{
      cwd: "/workspace",
      mounts: %{
        "/workspace" => %Mount{id: "workspace", type: :local, target: "/workspace", source: root, access: :read_write}
      }
    }

    {:ok, root: root, table: table}
  end

  test "list returns directory entries", %{table: table} do
    assert {:ok, %{entries: entries}} = VFS.list(table, %{"path" => "/workspace"})
    assert Enum.any?(entries, &(&1["name"] == "README.md"))
    assert Enum.any?(entries, &(&1["name"] == "lib" and &1["kind"] == "dir"))
  end

  test "read returns file content", %{table: table} do
    assert {:ok, %{content: content}} = VFS.read_text(table, %{"path" => "/workspace/README.md"})
    assert content =~ "# Hello"
  end

  test "grep returns matching lines", %{table: table} do
    assert {:ok, %{matches: matches}} = VFS.grep(table, %{"path" => "/workspace", "pattern" => "defmodule"})
    assert [%{"path" => "/workspace/lib/app.ex", "line" => 1}] = matches
  end
end
```

- [x] **Step 2: Run the focused tests to verify they fail**

Run:

```bash
mix test --no-start test/prehen/vfs/adapters/local_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Implement adapter behavior and read-only VFS entrypoints**

```elixir
# lib/prehen/vfs/adapter.ex
defmodule Prehen.VFS.Adapter do
  @callback list(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback find(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback grep(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback read_text(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback write_text(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback edit_text(map(), map()) :: {:ok, map()} | {:error, atom()}
end
```

```elixir
# lib/prehen/vfs.ex
defmodule Prehen.VFS do
  alias Prehen.VFS.MountTable

  def list(table, args), do: dispatch(table, args, & &1.list/2)
  def find(table, args), do: dispatch(table, args, & &1.find/2)
  def grep(table, args), do: dispatch(table, args, & &1.grep/2)
  def read_text(table, args), do: dispatch(table, args, & &1.read_text/2)

  defp dispatch(table, args, op) when is_map(args) do
    path = Map.get(args, "path", "/workspace")

    with {:ok, mount, suffix} <- MountTable.resolve_path(table, path),
         adapter <- MountTable.adapter_for(mount),
         :ok <- MountTable.ensure_supported(adapter) do
      op.(adapter, %{mount: mount, relative_path: suffix, args: args})
    end
  end
end
```

```elixir
# lib/prehen/vfs/adapters/local.ex
defmodule Prehen.VFS.Adapters.Local do
  @behaviour Prehen.VFS.Adapter

  def list(%{mount: mount, relative_path: relative_path}, _opts) do
    root = resolve_local_path!(mount.source, relative_path)
    entries =
      root
      |> File.ls!()
      |> Enum.sort()
      |> Enum.map(fn name ->
        path = Path.join(root, name)
        %{"name" => name, "kind" => if(File.dir?(path), do: "dir", else: "file")}
      end)

    {:ok, %{entries: entries}}
  end

  def find(%{mount: mount, relative_path: relative_path, args: %{"pattern" => pattern}}, _opts) do
    root = resolve_local_path!(mount.source, relative_path)
    matches = Path.wildcard(Path.join(root, pattern))
    {:ok, %{paths: Enum.map(matches, &to_virtual_path(mount.target, root, &1))}}
  end

  def grep(%{mount: mount, relative_path: relative_path, args: %{"pattern" => pattern}}, _opts) do
    root = resolve_local_path!(mount.source, relative_path)

    matches =
      root
      |> Path.join("**/*")
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.flat_map(fn file ->
        file
        |> File.read!()
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.filter(fn {line, _idx} -> String.contains?(line, pattern) end)
        |> Enum.map(fn {_line, idx} -> %{"path" => to_virtual_path(mount.target, root, file), "line" => idx} end)
      end)

    {:ok, %{matches: matches}}
  end

  def read_text(%{mount: mount, relative_path: relative_path}, _opts) do
    target = resolve_local_path!(mount.source, relative_path)
    {:ok, %{path: mount.target <> "/" <> relative_path, content: File.read!(target)}}
  end

  defp resolve_local_path!(source_root, relative_path) do
    Path.expand(relative_path, source_root)
  end

  defp to_virtual_path(target, root, full_path) do
    suffix =
      full_path
      |> Path.relative_to(root)
      |> String.trim_leading("./")

    Path.join(target, suffix)
  end
end
```

- [x] **Step 4: Run the focused tests to verify they pass**

Run:

```bash
mix test --no-start test/prehen/vfs/adapters/local_test.exs
```

Expected:

```text
PASS
```

- [x] **Step 5: Commit**

```bash
git add lib/prehen/vfs/adapter.ex lib/prehen/vfs/adapters/local.ex lib/prehen/vfs.ex test/prehen/vfs/adapters/local_test.exs
git commit -m "feat: add read-only local vfs adapter"
```

## Task 4: Implement Write and Edit With Access Enforcement

**Files:**
- Modify: `lib/prehen/vfs.ex`
- Modify: `lib/prehen/vfs/adapters/local.ex`
- Modify: `test/prehen/vfs/adapters/local_test.exs`

- [x] **Step 1: Write failing tests for `fs.write`, `fs.edit`, and read-only mount rejection**

```elixir
# test/prehen/vfs/adapters/local_test.exs
test "write creates a file under a writable mount", %{table: table, root: root} do
  assert {:ok, %{path: "/workspace/tmp/out.txt"}} =
           VFS.write_text(table, %{"path" => "/workspace/tmp/out.txt", "content" => "hello"})

  assert File.read!(Path.join(root, "tmp/out.txt")) == "hello"
end

test "edit replaces unique text in a writable file", %{table: table, root: root} do
  assert {:ok, %{diff: diff}} =
           VFS.edit_text(table, %{
             "path" => "/workspace/README.md",
             "oldText" => "# Hello",
             "newText" => "# Updated"
           })

  assert diff =~ "# Updated"
  assert File.read!(Path.join(root, "README.md")) =~ "# Updated"
end

test "write rejects read-only mounts" do
  table = %MountTable{
    cwd: "/workspace",
    mounts: %{
      "/mounts/docs" => %Mount{id: "docs", type: :local, target: "/mounts/docs", source: "/tmp/docs", access: :read_only}
    }
  }

  assert {:error, :read_only_mount} =
           VFS.write_text(table, %{"path" => "/mounts/docs/out.txt", "content" => "nope"})
end
```

- [x] **Step 2: Run the focused tests to verify they fail**

Run:

```bash
mix test --no-start test/prehen/vfs/adapters/local_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Implement write/edit plus access checks**

```elixir
# lib/prehen/vfs.ex
def write_text(table, args), do: dispatch_write(table, args, & &1.write_text/2)
def edit_text(table, args), do: dispatch_write(table, args, & &1.edit_text/2)

defp dispatch_write(table, %{"path" => path} = args, op) do
  with {:ok, mount, suffix} <- MountTable.resolve_path(table, path),
       :ok <- MountTable.ensure_writable(mount),
       adapter <- MountTable.adapter_for(mount) do
    op.(adapter, %{mount: mount, relative_path: suffix, args: args})
  end
end
```

```elixir
# lib/prehen/vfs/adapters/local.ex
def write_text(%{mount: mount, relative_path: relative_path, args: %{"content" => content}}, _opts) do
  target = resolve_local_path!(mount.source, relative_path)
  File.mkdir_p!(Path.dirname(target))
  File.write!(target, content)
  {:ok, %{path: mount.target <> "/" <> relative_path, bytes_written: byte_size(content)}}
end

def edit_text(%{mount: mount, relative_path: relative_path, args: %{"oldText" => old_text, "newText" => new_text}}, _opts) do
  target = resolve_local_path!(mount.source, relative_path)
  original = File.read!(target)

  case String.split(original, old_text, parts: 2) do
    [before, after_part] ->
      updated = before <> new_text <> after_part
      File.write!(target, updated)
      {:ok, %{path: mount.target <> "/" <> relative_path, diff: updated}}

    _ ->
      {:error, :not_found}
  end
end
```

- [x] **Step 4: Run the focused tests to verify they pass**

Run:

```bash
mix test --no-start test/prehen/vfs/adapters/local_test.exs
```

Expected:

```text
PASS
```

- [x] **Step 5: Commit**

```bash
git add lib/prehen/vfs.ex lib/prehen/vfs/adapters/local.ex test/prehen/vfs/adapters/local_test.exs
git commit -m "feat: add writable local vfs operations"
```

## Task 5: Expose `fs.*` MCP Tools and Prompt Guidance

**Files:**
- Create: `lib/prehen/mcp/tools/fs.ex`
- Create: `test/prehen/mcp/tools/fs_test.exs`
- Modify: `lib/prehen/mcp/tool_dispatch.ex`
- Modify: `lib/prehen/prompt_builder.ex`

- [x] **Step 1: Write failing MCP tool tests for listing and calling `fs.*`**

```elixir
# test/prehen/mcp/tools/fs_test.exs
defmodule Prehen.MCP.Tools.FSTest do
  use ExUnit.Case, async: true

  alias Prehen.MCP.Tools.FS
  alias Prehen.VFS.Mount
  alias Prehen.VFS.MountTable

  test "ls delegates to vfs with the session mount table" do
    root = Path.join(System.tmp_dir!(), "prehen_fs_tool_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "README.md"), "hello")

    context = %{
      mount_table: %MountTable{
        cwd: "/workspace",
        mounts: %{
          "/workspace" => %Mount{id: "workspace", type: :local, target: "/workspace", source: root, access: :read_write}
        }
      }
    }

    assert {:ok, %{"entries" => entries}} = FS.ls(context, %{"path" => "/workspace"})
    assert Enum.any?(entries, &(&1["name"] == "README.md"))
  end
end
```

```elixir
# test/prehen/integration/mcp_fs_test.exs
test "POST /mcp lists fs tools when the session capability set allows them" do
  {:ok, token} = SessionAuth.issue("gw_fs_1", "coder", capabilities: ["fs.read", "fs.ls"])

  conn =
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> post("/mcp", %{"jsonrpc" => "2.0", "id" => "fs-list-1", "method" => "tools/list", "params" => %{}})

  assert %{"result" => %{"tools" => tools}} = json_response(conn, 200)
  assert Enum.any?(tools, &(&1["name"] == "fs.read"))
  assert Enum.any?(tools, &(&1["name"] == "fs.ls"))
end
```

- [x] **Step 2: Run the focused tests to verify they fail**

Run:

```bash
mix test --no-start test/prehen/mcp/tools/fs_test.exs test/prehen/integration/mcp_fs_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Add MCP filesystem tools and prompt instructions**

```elixir
# lib/prehen/mcp/tool_dispatch.ex
alias Prehen.MCP.Tools.FS
alias Prehen.MCP.Tools.Skills

@tools [
  %{"name" => "skills.search", "description" => "Search visible skills"},
  %{"name" => "skills.load", "description" => "Load one visible skill"},
  %{"name" => "fs.read", "description" => "Read a file from the Prehen VFS"},
  %{"name" => "fs.write", "description" => "Write a file in a writable Prehen VFS mount"},
  %{"name" => "fs.edit", "description" => "Edit a file in a writable Prehen VFS mount"},
  %{"name" => "fs.grep", "description" => "Search file content in the Prehen VFS"},
  %{"name" => "fs.find", "description" => "Find files in the Prehen VFS"},
  %{"name" => "fs.ls", "description" => "List a directory in the Prehen VFS"}
]

defp dispatch_tool(context, "fs.read", args), do: FS.read(context, args)
defp dispatch_tool(context, "fs.write", args), do: FS.write(context, args)
defp dispatch_tool(context, "fs.edit", args), do: FS.edit(context, args)
defp dispatch_tool(context, "fs.grep", args), do: FS.grep(context, args)
defp dispatch_tool(context, "fs.find", args), do: FS.find(context, args)
defp dispatch_tool(context, "fs.ls", args), do: FS.ls(context, args)
```

```elixir
# lib/prehen/mcp/tools/fs.ex
defmodule Prehen.MCP.Tools.FS do
  alias Prehen.VFS

  def read(%{mount_table: table}, args), do: VFS.read_text(table, args) |> wrap_result()
  def write(%{mount_table: table}, args), do: VFS.write_text(table, args) |> wrap_result()
  def edit(%{mount_table: table}, args), do: VFS.edit_text(table, args) |> wrap_result()
  def grep(%{mount_table: table}, args), do: VFS.grep(table, args) |> wrap_result()
  def find(%{mount_table: table}, args), do: VFS.find(table, args) |> wrap_result()
  def ls(%{mount_table: table}, args), do: VFS.list(table, args) |> wrap_result()

  defp wrap_result({:ok, result}), do: {:ok, stringify(result)}
  defp wrap_result({:error, reason}), do: {:error, reason}

  defp stringify(value) when is_map(value), do: Map.new(value, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(value) when is_list(value), do: Enum.map(value, &stringify/1)
  defp stringify(value), do: value
end
```

```elixir
# lib/prehen/prompt_builder.ex
  Use MCP tools for file access instead of assuming direct shell filesystem access.
  Use `fs.ls` to explore `/workspace`, `/mounts`, and `/tmp`, `fs.find` and `fs.grep` for discovery,
  `fs.edit` for precise edits, and `fs.write` for full-file creation or replacement.
```

- [x] **Step 4: Run the focused tests to verify they pass**

Run:

```bash
PORT=4041 mix test test/prehen/mcp/tools/fs_test.exs test/prehen/integration/mcp_fs_test.exs
```

Expected:

```text
PASS
```

- [x] **Step 5: Commit**

```bash
git add lib/prehen/mcp/tools/fs.ex lib/prehen/mcp/tool_dispatch.ex lib/prehen/prompt_builder.ex test/prehen/mcp/tools/fs_test.exs test/prehen/integration/mcp_fs_test.exs
git commit -m "feat: expose vfs filesystem tools over mcp"
```

## Task 6: Freeze Mount Tables Into Session Startup and MCP Auth Context

**Files:**
- Modify: `lib/prehen/client/surface.ex`
- Modify: `lib/prehen/gateway/session_worker.ex`
- Modify: `lib/prehen/mcp/session_auth.ex`
- Modify: `test/prehen/client/surface_test.exs`
- Modify: `test/prehen/gateway/session_worker_test.exs`
- Modify: `test/prehen/integration/platform_runtime_test.exs`

- [x] **Step 1: Write failing tests for session mount freezing and capability expansion**

```elixir
# test/prehen/client/surface_test.exs
test "create_session freezes a mount table into session config", %{prehen_home: prehen_home} do
  assert {:ok, %{session_id: session_id}} =
           Surface.create_session(agent: "coder", prehen_home: prehen_home, test_pid: self())

  assert_receive {:wrapper_opened, %{system_prompt: system_prompt}}
  assert system_prompt =~ "fs.read"
  assert system_prompt =~ "fs.write"
  assert system_prompt =~ "fs.edit"
  assert system_prompt =~ "fs.grep"
  assert system_prompt =~ "fs.find"
  assert system_prompt =~ "fs.ls"

  assert {:ok, %{status: :attached}} = SessionRegistry.fetch(session_id)
end
```

```elixir
# test/prehen/gateway/session_worker_test.exs
test "mcp_context exposes the frozen mount table" do
  {:ok, worker_pid, _session_id} = start_worker_with_mounts()
  assert {:ok, %{context: %{mount_table: mount_table}}} = SessionWorker.mcp_context(worker_pid)
  assert Map.has_key?(mount_table.mounts, "/workspace")
  assert Map.has_key?(mount_table.mounts, "/tmp")
end
```

- [x] **Step 2: Run the focused tests to verify they fail**

Run:

```bash
mix test --no-start test/prehen/client/surface_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Build the mount table during session resolution and store it in MCP context**

```elixir
# lib/prehen/client/surface.ex
config = Config.load(opts)

with {:ok, profile_environment} <- ProfileEnvironment.load(profile, prehen_home: Keyword.get(opts, :prehen_home)),
     {:ok, mount_table} <- Prehen.VFS.MountTable.build(%{
       id: profile.name,
       workspace_dir: profile_environment.workspace_dir,
       mounts: Map.get(profile.metadata, :mounts, [])
     }, Map.get(config, :mounts, %{})),
     {:ok, implementation} <- implementation_from_profile(profile) do
  ...
  %SessionConfig{
    ...,
    mount_table: mount_table
  }
end
```

```elixir
# lib/prehen/gateway/session_worker.ex
%{
  session_id: gateway_session_id,
  profile_id: session_config.profile_name,
  capabilities: mcp_capabilities(),
  mount_table: session_config.mount_table
}
```

```elixir
# lib/prehen/gateway/session_worker.ex
defp mcp_capabilities do
  [
    "fs.edit",
    "fs.find",
    "fs.grep",
    "fs.ls",
    "fs.read",
    "fs.write",
    "skills.load",
    "skills.search"
  ]
  |> Enum.sort()
end
```

- [x] **Step 4: Run the focused tests to verify they pass**

Run:

```bash
PORT=4042 mix test test/prehen/client/surface_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs
```

Expected:

```text
PASS
```

- [x] **Step 5: Commit**

```bash
git add lib/prehen/client/surface.ex lib/prehen/gateway/session_worker.ex lib/prehen/mcp/session_auth.ex test/prehen/client/surface_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs
git commit -m "feat: freeze session mount tables for mcp"
```

## Task 7: Add Audit Coverage and End-to-End Regression Coverage

**Files:**
- Modify: `lib/prehen/mcp/tools/fs.ex`
- Modify: `test/prehen/integration/mcp_fs_test.exs`
- Modify: `README.md`
- Modify: `docs/architecture/current-system.md`

- [x] **Step 1: Write failing tests for read-only errors and mount isolation over HTTP MCP**

```elixir
# test/prehen/integration/mcp_fs_test.exs
test "POST /mcp rejects writes to a read-only mount" do
  root = Path.join(System.tmp_dir!(), "prehen_fs_ro_#{System.unique_integer([:positive])}")
  File.mkdir_p!(root)

  mount_table = %Prehen.VFS.MountTable{
    cwd: "/workspace",
    mounts: %{
      "/mounts/docs" => %Prehen.VFS.Mount{id: "docs", type: :local, target: "/mounts/docs", source: root, access: :read_only}
    }
  }

  {:ok, token} =
    SessionAuth.issue("gw_fs_ro_1", "coder",
      capabilities: ["fs.write"],
      mount_table: mount_table
    )

  conn =
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> post("/mcp", %{
      "jsonrpc" => "2.0",
      "id" => "fs-write-ro-1",
      "method" => "tools/call",
      "params" => %{
        "name" => "fs.write",
        "arguments" => %{"path" => "/mounts/docs/out.txt", "content" => "nope"}
      }
    })

  assert %{"error" => %{"message" => "read_only_mount"}} = json_response(conn, 200)
end

test "POST /mcp keeps mounts isolated per session" do
  root_a = Path.join(System.tmp_dir!(), "prehen_fs_iso_a_#{System.unique_integer([:positive])}")
  root_b = Path.join(System.tmp_dir!(), "prehen_fs_iso_b_#{System.unique_integer([:positive])}")
  File.mkdir_p!(root_a)
  File.mkdir_p!(root_b)
  File.write!(Path.join(root_a, "profile.txt"), "alpha\n")
  File.write!(Path.join(root_b, "profile.txt"), "beta\n")

  {:ok, token_a} =
    SessionAuth.issue("gw_fs_iso_a", "coder",
      capabilities: ["fs.read"],
      mount_table: %Prehen.VFS.MountTable{
        cwd: "/workspace",
        mounts: %{
          "/workspace" => %Prehen.VFS.Mount{id: "workspace:a", type: :local, target: "/workspace", source: root_a, access: :read_write}
        }
      }
    )

  {:ok, _token_b} =
    SessionAuth.issue("gw_fs_iso_b", "coder",
      capabilities: ["fs.read"],
      mount_table: %Prehen.VFS.MountTable{
        cwd: "/workspace",
        mounts: %{
          "/workspace" => %Prehen.VFS.Mount{id: "workspace:b", type: :local, target: "/workspace", source: root_b, access: :read_write}
        }
      }
    )

  conn =
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token_a)
    |> post("/mcp", %{
      "jsonrpc" => "2.0",
      "id" => "fs-read-iso-1",
      "method" => "tools/call",
      "params" => %{"name" => "fs.read", "arguments" => %{"path" => "/workspace/profile.txt"}}
    })

  assert %{"result" => %{"content" => "alpha\n"}} = json_response(conn, 200)
end
```

- [x] **Step 2: Run the focused tests to verify they fail**

Run:

```bash
PORT=4043 mix test test/prehen/integration/mcp_fs_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Add audit events and complete end-to-end coverage**

```elixir
# lib/prehen/mcp/tools/fs.ex
defp audited(tool_name, context, path, fun) do
  result = fun.()

  TraceCollector.record_sync(%{
    type: "mcp.fs.tool",
    session_id: context.session_id,
    profile_id: context.profile_id,
    tool_name: tool_name,
    virtual_path: path,
    result: audit_result(result)
  })

  result
end
```

```markdown
# README.md
## Filesystem MCP Tools

Prehen exposes a controlled VFS to supported agents:

- `/workspace` is the selected profile directory
- `/tmp` is a session-scoped temporary directory
- `/mounts/<id>` are extra configured mounts

The current MCP filesystem tools are:

- `fs.read`
- `fs.write`
- `fs.edit`
- `fs.grep`
- `fs.find`
- `fs.ls`
```

- [x] **Step 4: Run the full regression suite for this feature**

Run:

```bash
mix test --no-start test/prehen/vfs/path_test.exs test/prehen/vfs/mount_table_test.exs test/prehen/vfs/adapters/local_test.exs test/prehen/mcp/tools/fs_test.exs
PORT=4044 mix test test/prehen/integration/mcp_fs_test.exs test/prehen/client/surface_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs
```

Expected:

```text
PASS
```

- [x] **Step 5: Commit**

```bash
git add lib/prehen/mcp/tools/fs.ex test/prehen/integration/mcp_fs_test.exs README.md docs/architecture/current-system.md
git commit -m "feat: finish vfs mcp filesystem integration"
```

## Self-Review Checklist

- Spec coverage:
  - config-driven mounts: Task 1
  - stable `/workspace`, `/tmp`, and `/mounts/<id>` model: Tasks 1 and 2
  - session mount freezing: Task 6
  - `fs.read/write/edit/grep/find/ls`: Tasks 3, 4, and 5
  - prompt updates: Task 5
  - audit and integration coverage: Task 7
  - deferred adapter boundary: Tasks 2 and 3
- Placeholder scan:
  - No `TODO`, `TBD`, or "similar to" shortcuts remain in the task steps.
- Type consistency:
  - `Layout.build/1`, `MountTable.build/2`, `MountTable.resolve_path/2`, `VFS.read_text/2`, `VFS.write_text/2`, `VFS.edit_text/2`, `FS.read/2`, `FS.write/2`, and `SessionConfig.mount_table` are used consistently across tasks.
