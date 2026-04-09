# Prehen

Prehen is a local-first Agent Gateway built with Elixir and OTP.

Current direction:

- users select profiles, not raw runtimes
- each profile lives under `~/.prehen/profiles/<profile_id>`
- the profile directory is the fixed runtime workspace
- Prehen owns the runtime launch contract and session routing
- user runtime config is limited to `command` and `env`
- the Gateway launches agents through `run --stdio-json` with `--model`, `--session-dir`, `--session-id`, `--workspace`, `--system-prompt`, and PREHEN envs
- higher-level Prehen capabilities are exposed through local HTTP MCP

## MVP

Included today:

- `GET /app`
- `GET /api/agents`
- `GET /api/sessions`
- `POST /api/sessions`
- `GET /api/sessions/:id`
- `POST /api/sessions/:id/messages`
- `GET /api/sessions/:id/history`
- `GET /api/providers`
- `PUT /api/providers/:provider/credentials`
- `POST /llm/openai/v1/chat/completions`
- `POST /llm/openai/v1/responses`
- `POST /mcp/v1`
- `session:<gateway_session_id>` Phoenix Channel streaming
- profile-based prompt and workspace resolution
- session-scoped MCP auth
- `skills_search` and `skills_load`
- `fs_read`, `fs_write`, `fs_edit`, `fs_grep`, `fs_find`, and `fs_ls`

Not included yet:

- persistent session recovery
- multi-node routing
- database-backed config

## Install

```bash
mix deps.get
```

## Run

Start the local gateway:

```bash
mix prehen.server
```

Then open `http://localhost:4000/app`.

For a one-shot CLI run through the same gateway flow:

```bash
mix prehen.run --agent coder "list lib and inspect prehen.ex"
```

CLI usage:

```text
prehen run --agent NAME "<task>" [--session-id ID] [--timeout-ms N] [--trace-json]
```

`--workspace` is gone. Workspace is fixed by the selected profile.

## User Config

User-facing config now lives in `~/.prehen/config.yaml`.

Example:

```yaml
runtimes:
  pi:
    command: pi
    env: {}

profiles:
  - id: coder
    label: Coder
    runtime: pi
    default_llm:
      provider: prehen
      model: coder_default
    enabled: true

providers:
  github-copilot:
    adapter: openai_compatible
    base_url: https://api.githubcopilot.com
    auth_ref: github-copilot

llm_routes:
  coder_default:
    primary:
      provider: github-copilot
      model: gpt-5.4-mini

channels: {}
mounts: {}
```

The current runtime implementation still goes through the Gateway-owned V1 contract, but users work with profiles. Users still choose provider/model defaults through profile config or overrides. User-editable runtime config in `~/.prehen/config.yaml` only covers the runtime `command` and static `env`. Prehen now treats runtime identity as transport-aware: the built-in agent path resolves to the `nif` transport by default, while user-configured `pi` runtimes still resolve through `stdio`. Prehen owns how those choices are translated into the launch contract, including `run --stdio-json`, `--model`, `--session-dir`, `--session-id`, `--workspace`, `--system-prompt`, and the `PREHEN_*` environment variables.

Provider credentials are stored locally under `~/.prehen/providers/<auth_ref>/credentials.json`.

Current provider control-plane endpoints:

- `GET /api/providers`
- `PUT /api/providers/:provider/credentials`

Current local LLM gateway endpoints:

- `POST /llm/openai/v1/chat/completions`
- `POST /llm/openai/v1/responses`

Current MCP endpoint:

- `POST /mcp/v1`

Current `/api/agents` payload also exposes each profile's default `provider` and `model`.
When a profile uses a virtual route-backed default, that will be `provider: "prehen"` plus `model: "<llm_route_key>"`.

## Profile Layout

Each profile has a fixed directory:

```text
~/.prehen/profiles/<profile_id>/
  AGENTS.md
  SOUL.md
  skills/
  memory/
```

Bootstrap one profile:

```bash
mkdir -p ~/.prehen/profiles/coder/skills
mkdir -p ~/.prehen/profiles/coder/memory
printf "You are Coder.\n" > ~/.prehen/profiles/coder/SOUL.md
printf "Always be precise.\n" > ~/.prehen/profiles/coder/AGENTS.md
```

Prompt composition is fixed in code:

1. global Prehen instructions
2. profile `SOUL.md`
3. profile `AGENTS.md`
4. runtime context

Prehen treats the profile directory itself as the runtime workspace. Sessions do not accept ad hoc workspace overrides.

## Skills And MCP

Skills are no longer injected wholesale into the system prompt.

Prehen exposes profile-scoped MCP tools over local HTTP:

- `skills_search`
- `skills_load`
- `fs_read`
- `fs_write`
- `fs_edit`
- `fs_grep`
- `fs_find`
- `fs_ls`

Filesystem visibility is controlled through the session VFS:

- `/workspace` is the selected profile directory
- `/tmp` is the session scratch directory
- `/mounts/<id>` are extra configured mounts

Filesystem calls are session-scoped the same way skills calls are:

- each gateway session gets its own bearer token
- requests are filtered by the session capability set
- mount access stays bound to that session's frozen mount table
- write attempts to read-only mounts are rejected
- `mcp.fs.tool` audit events are recorded into the gateway trace

Skill visibility rules:

- global skills come from `~/.prehen/skills/`
- profile-private skills come from `~/.prehen/profiles/<profile_id>/skills/`
- a session can see global skills plus only its selected profile's private skills

MCP access is session-scoped:

- tokens are bound to one gateway session and profile
- tokens are invalidated when the session stops
- requests must be local-only

## Runtime Notes

The Gateway-owned V1 runtime contract keeps the startup surface explicit:

```bash
run --stdio-json \
  --model <provider/model> \
  --session-dir <session-dir> \
  --session-id <session-id> \
  --workspace <workspace> \
  --system-prompt <system-prompt>
```

The runtime also receives the Prehen environment it needs to talk back to the Gateway, including `PREHEN_API_KEY` and, when available, `PREHEN_BASE_URL`.

Prehen also probes whether the installed `pi` exposes a recognized MCP ingestion contract. Deterministic wrapper tests use a fake `pi` fixture; a real `pi` contract smoke remains opt-in:

```bash
PREHEN_REAL_PI_MCP_CONTRACT=1 mix test --no-start test/prehen/integration/pi_mcp_contract_smoke_test.exs
```

## Runtime Protocol

The stable long-term target for this launch surface is the V1 runtime contract spec. Start with:

- `docs/superpowers/specs/2026-04-08-prehen-agent-runtime-contract-v1-design.md`
- `docs/protocols/pi-json-v1.md`
- `docs/protocols/pi-json-v1-compatibility.md`
- `docs/protocols/testing-strategy.md`

This published slice is output-only, so `steer` and `followUp` are not covered by the current docs and tests for the wire contract.

## Manual Validation

1. Create `~/.prehen/config.yaml` and the profile directory shown above.
2. Configure provider credentials through Prehen, for example with `PUT /api/providers/:provider/credentials`.
3. Start the gateway with `mix prehen.server`.
4. Check `GET /api/agents` or load `/app`.
5. Create a `coder` session and send a short prompt.
6. Confirm streamed output appears and the session remains readable after stop.
7. Verify the product build entrypoints locally:
   `make check`
   `make build-frontend`
   `make build-vfs`
   `make package`

If `/api/agents` is empty, the configured profile failed wrapper support validation in the current environment.

## Tests

Focused commands used for the current runtime environment work:

```bash
mix test --no-start test/prehen/mcp/session_auth_test.exs test/prehen/mcp/tools/skills_test.exs
mix test --no-start test/prehen/vfs/path_test.exs test/prehen/vfs/mount_table_test.exs test/prehen/vfs/adapters/local_test.exs test/prehen/mcp/tools/fs_test.exs
mix test --no-start test/prehen/agents/wrappers/pi_launch_contract_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
PORT=4044 mix test test/prehen/integration/mcp_fs_test.exs test/prehen/client/surface_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/integration/platform_runtime_test.exs
PORT=4033 mix test test/prehen/integration/platform_runtime_test.exs test/prehen/integration/web_inbox_test.exs
```

## Product Build

Prehen treats this repository as the local-first product repository for the Gateway, packaged frontend, and native VFS.

Install frontend dependencies with the checked-in Bun lockfile:

```bash
cd frontend && bun install --frozen-lockfile
```

Install a local Rust toolchain with `cargo` on your `PATH` before using the VFS and packaging commands.

The frontend can still be exercised directly with Bun when needed:

```bash
cd frontend && bun run test
cd frontend && bun run build
```

Product-level workflows use the stable `make` entrypoints below:

Test commands:

```bash
make test-gateway
make test-frontend
make test-vfs
make test-integration
make check
```

Build and packaging commands:

```bash
make build-frontend
make build-vfs
make package
```

`make package` builds a prod release. You can override the default packaging environment with `SECRET_KEY_BASE=... PORT=... make package`.

CI mirrors these same local commands. If a workflow cannot be run locally through `make`, `mix`, `bun`, or `cargo`, it should not be introduced as a CI-only path.

The Rust agent stays separate from this repository and is not packaged here.

## Architecture

- current system snapshot: `docs/architecture/current-system.md`
- profile runtime environment design: `docs/superpowers/specs/2026-04-02-profile-runtime-environment-design.md`
