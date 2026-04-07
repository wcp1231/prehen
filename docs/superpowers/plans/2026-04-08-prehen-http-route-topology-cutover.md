# Prehen HTTP Route Topology Cutover Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Hard-cut Prehen from its current mixed HTTP layout to the new `/app`, `/api`, `/llm/openai/v1`, `/mcp/v1`, `/auth/providers/:provider/*`, `/healthz`, and `/version` route topology.

**Architecture:** Keep the existing Gateway domain behavior intact while replacing the public route tree in one change set. Reuse current controllers where it keeps scope small, add focused controllers only for new root/auth/ops surfaces, and make the packaged frontend, Vite dev proxy, internal URL generation, tests, and documentation all switch to the new paths together.

**Tech Stack:** Elixir 1.19, Phoenix 1.8, React 19, Vite 7, ExUnit, Phoenix.ConnTest, Bun

---

## Scope Check

This plan covers one bounded subsystem: the public HTTP route tree and every directly dependent caller.

It intentionally includes:

- Phoenix router cutover
- frontend route assumptions and Vite proxy updates
- packaged asset path changes
- internal MCP and LLM URL generation updates
- operational and auth placeholder endpoints
- controller, integration, and wrapper test updates
- README and server announcement text updates

It intentionally does not include:

- implementing real OAuth provider flows
- changing Phoenix channel topics
- changing MCP auth semantics
- redesigning Gateway session behavior

## File Structure

### New files

- `docs/superpowers/plans/2026-04-08-prehen-http-route-topology-cutover.md`
  This implementation plan.
- `lib/prehen_web/controllers/root_controller.ex`
  Redirects `/` to `/app`.
- `lib/prehen_web/controllers/ops_controller.ex`
  Serves `/healthz` and `/version`.
- `lib/prehen_web/controllers/provider_auth_controller.ex`
  Reserves `/auth/providers/:provider/*` with explicit placeholder behavior.
- `test/prehen_web/controllers/root_controller_test.exs`
  Verifies `/` redirects to `/app`.
- `test/prehen_web/controllers/ops_controller_test.exs`
  Verifies `/healthz` and `/version`.
- `test/prehen_web/controllers/provider_auth_controller_test.exs`
  Verifies auth placeholder endpoints exist and return the expected shape.

### Files to modify

- `lib/prehen_web/router.ex`
  Replace old public routes with the new route tree.
- `lib/prehen_web/endpoint.ex`
  Serve packaged static assets from the new `/app/assets/*` path.
- `lib/prehen_web/frontend_assets.ex`
  Emit `/app/assets/*` manifest-backed asset tags.
- `lib/prehen_web/inbox_page.ex`
  Render the app shell for `/app` instead of `/inbox`.
- `lib/prehen_web/controllers/inbox_page_controller.ex`
  Continue serving the app shell, but under `/app`.
- `lib/prehen_web/controllers/session_controller.ex`
  Align the message endpoint with the `/api/sessions/:id/messages` family or move its logic behind the new route tree.
- `lib/prehen_web/controllers/inbox_controller.ex`
  Reuse as the backing controller for `/api/sessions` list/create/show/history/delete behavior.
- `lib/prehen/build/artifacts.ex`
  Point frontend build artifacts at the new `priv/static/app` location.
- `lib/prehen/gateway/session_worker.ex`
  Generate MCP URLs using `/mcp/v1`.
- `lib/mix/tasks/prehen.server.ex`
  Announce the new browser entrypoint at `/app`.
- `frontend/vite.config.ts`
  Proxy `/api`, `/llm`, `/mcp`, `/auth`, and `/socket`; build assets into the new static path.
- `frontend/src/lib/api.ts`
  Keep `API_BASE = "/api"` and align session history/replay calls with `/api/sessions/:id/history`.
- `README.md`
  Update manual validation and route examples to the new path tree.
- `.gitignore`
  Ignore the new frontend output directory if it changes from `priv/static/frontend/` to `priv/static/app/`.
- `test/prehen/build/artifacts_test.exs`
  Assert the new frontend build path.
- `test/prehen_web/frontend_assets_test.exs`
  Assert `/app/assets/*` asset tags.
- `test/prehen_web/controllers/inbox_page_controller_test.exs`
  Assert `/app` and `/app/assets/*`; assert old `/inbox` and `/frontend/*` are gone.
- `test/prehen_web/controllers/provider_controller_test.exs`
  Move provider endpoints under `/api/providers`.
- `test/mix/tasks/prehen_server_test.exs`
  Expect the announced URL to end in `/app`.
- `test/prehen/integration/web_inbox_test.exs`
  Move inbox-facing JSON and page expectations to `/app` and `/api/*`.
- `test/prehen/integration/platform_runtime_test.exs`
  Move session and agent API expectations to `/api/*`.
- `test/prehen/integration/llm_openai_gateway_test.exs`
  Move chat completion requests to `/llm/openai/v1/chat/completions`.
- `test/prehen/integration/llm_openai_responses_gateway_test.exs`
  Move responses requests to `/llm/openai/v1/responses`.
- `test/prehen/integration/mcp_fs_test.exs`
  Move MCP requests to `/mcp/v1`.
- `test/prehen/integration/mcp_skills_test.exs`
  Move MCP requests to `/mcp/v1`.
- `test/prehen/gateway/session_worker_test.exs`
  Expect generated MCP URLs to end in `/mcp/v1`.
- `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
  Expect injected MCP and LLM base URLs to use `/mcp/v1` and `/llm/openai/v1`.

### Deliberate decomposition choices

- Reuse `InboxController` as the `/api/sessions` projection-backed resource surface instead of inventing a second public session API family.
- Keep `/socket` unchanged to avoid unnecessary Phoenix transport churn.
- Add placeholder auth endpoints now with explicit `501` responses so the route tree is complete without pretending OAuth behavior exists.
- Add dedicated ops endpoints now because they are cheap, valuable, and part of the approved topology.

## Task 1: Lock the new route contract with failing shell, asset, and ops tests

**Files:**
- Create: `test/prehen_web/controllers/root_controller_test.exs`
- Create: `test/prehen_web/controllers/ops_controller_test.exs`
- Create: `test/prehen_web/controllers/provider_auth_controller_test.exs`
- Modify: `test/prehen_web/controllers/inbox_page_controller_test.exs`
- Modify: `test/prehen_web/frontend_assets_test.exs`
- Modify: `test/prehen/build/artifacts_test.exs`
- Modify: `test/mix/tasks/prehen_server_test.exs`

- [ ] **Step 1: Write the failing route-shell tests**

```elixir
# test/prehen_web/controllers/root_controller_test.exs
defmodule PrehenWeb.RootControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  test "GET / redirects to /app" do
    conn = get(build_conn(), "/")

    assert redirected_to(conn, 302) == "/app"
  end
end
```

```elixir
# test/prehen_web/controllers/ops_controller_test.exs
defmodule PrehenWeb.OpsControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  test "GET /healthz returns ok" do
    conn = get(build_conn(), "/healthz")
    assert %{"status" => "ok"} = json_response(conn, 200)
  end

  test "GET /version returns app version metadata" do
    conn = get(build_conn(), "/version")
    assert %{"app" => "prehen", "version" => version} = json_response(conn, 200)
    assert is_binary(version) and version != ""
  end
end
```

```elixir
# test/prehen_web/controllers/provider_auth_controller_test.exs
defmodule PrehenWeb.ProviderAuthControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  test "auth placeholder endpoints return not implemented" do
    start_conn = get(build_conn(), "/auth/providers/github-copilot/start")
    callback_conn = get(build_conn(), "/auth/providers/github-copilot/callback")
    status_conn = get(build_conn(), "/auth/providers/github-copilot/status")
    disconnect_conn = post(build_conn(), "/auth/providers/github-copilot/disconnect")

    for conn <- [start_conn, callback_conn, status_conn, disconnect_conn] do
      assert %{"error" => %{"type" => "not_implemented"}} = json_response(conn, 501)
    end
  end
end
```

- [ ] **Step 2: Update existing tests to assert the new UI and asset paths**

```elixir
# test/prehen_web/frontend_assets_test.exs
assert html =~ ~s(href="/app/assets/index-abc123.css")
assert html =~ ~s(src="/app/assets/index-abc123.js")
```

```elixir
# test/prehen_web/controllers/inbox_page_controller_test.exs
conn = get(build_conn(), "/app")
assert body =~ ~s(src="/app/#{entry["file"]}")

js_conn = get(build_conn(), "/app/#{entry["file"]}")
css_conn = get(build_conn(), "/app/#{loaded_css_path}")

legacy_conn = get(build_conn(), "/inbox")
assert response(legacy_conn, 404)
```

```elixir
# test/prehen/build/artifacts_test.exs
assert Artifacts.frontend_build_dir() =~ "/priv/static/app"
assert Artifacts.frontend_manifest_path() =~ "/priv/static/app/manifest.json"
```

```elixir
# test/mix/tasks/prehen_server_test.exs
assert announce == "Prehen server listening on http://localhost:#{port}/app"
```

- [ ] **Step 3: Run the focused tests and verify they fail**

Run:

```bash
mix test test/prehen_web/controllers/root_controller_test.exs test/prehen_web/controllers/ops_controller_test.exs test/prehen_web/controllers/provider_auth_controller_test.exs test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/frontend_assets_test.exs test/prehen/build/artifacts_test.exs test/mix/tasks/prehen_server_test.exs
```

Expected:

- `FAIL`
- missing controllers and route matches for `/`, `/healthz`, `/version`, and `/auth/providers/:provider/*`
- asset path assertions fail because URLs still point at `/frontend/*`

- [ ] **Step 4: Implement the minimal shell, asset, and ops cutover**

```elixir
# lib/prehen_web/controllers/root_controller.ex
defmodule PrehenWeb.RootController do
  use Phoenix.Controller, formats: [:html]

  def show(conn, _params) do
    redirect(conn, to: "/app")
  end
end
```

```elixir
# lib/prehen_web/controllers/ops_controller.ex
defmodule PrehenWeb.OpsController do
  use Phoenix.Controller, formats: [:json]

  def healthz(conn, _params), do: json(conn, %{"status" => "ok"})

  def version(conn, _params) do
    json(conn, %{"app" => "prehen", "version" => to_string(Application.spec(:prehen, :vsn))})
  end
end
```

```elixir
# lib/prehen_web/controllers/provider_auth_controller.ex
defmodule PrehenWeb.ProviderAuthController do
  use Phoenix.Controller, formats: [:json]

  def start(conn, %{"provider" => provider}), do: not_implemented(conn, provider)
  def callback(conn, %{"provider" => provider}), do: not_implemented(conn, provider)
  def status(conn, %{"provider" => provider}), do: not_implemented(conn, provider)
  def disconnect(conn, %{"provider" => provider}), do: not_implemented(conn, provider)

  defp not_implemented(conn, provider) do
    conn
    |> put_status(:not_implemented)
    |> json(%{"error" => %{"type" => "not_implemented", "provider" => provider}})
  end
end
```

```elixir
# lib/prehen/build/artifacts.ex
def frontend_build_dir, do: Path.join(repo_root(), "priv/static/app")
def frontend_manifest_path, do: Path.join(frontend_build_dir(), "manifest.json")
```

```elixir
# lib/prehen_web/frontend_assets.ex
@asset_prefix "/app"
```

```elixir
# lib/mix/tasks/prehen.server.ex
"http://#{host}:#{port}/app"
```

- [ ] **Step 5: Wire the new shell routes**

```elixir
# lib/prehen_web/router.ex
scope "/", PrehenWeb do
  pipe_through(:browser)

  get("/", RootController, :show)
  get("/app", InboxPageController, :show)
end

scope "/", PrehenWeb do
  pipe_through(:api)

  get("/healthz", OpsController, :healthz)
  get("/version", OpsController, :version)

  get("/auth/providers/:provider/start", ProviderAuthController, :start)
  get("/auth/providers/:provider/callback", ProviderAuthController, :callback)
  get("/auth/providers/:provider/status", ProviderAuthController, :status)
  post("/auth/providers/:provider/disconnect", ProviderAuthController, :disconnect)
end
```

```elixir
# lib/prehen_web/endpoint.ex
plug(Plug.Static,
  at: "/",
  from: :prehen,
  only: ~w(app)
)
```

- [ ] **Step 6: Run the focused tests and verify they pass**

Run:

```bash
mix test test/prehen_web/controllers/root_controller_test.exs test/prehen_web/controllers/ops_controller_test.exs test/prehen_web/controllers/provider_auth_controller_test.exs test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/frontend_assets_test.exs test/prehen/build/artifacts_test.exs test/mix/tasks/prehen_server_test.exs
```

Expected: `PASS`

- [ ] **Step 7: Commit the route shell groundwork**

```bash
git add lib/prehen_web/controllers/root_controller.ex lib/prehen_web/controllers/ops_controller.ex lib/prehen_web/controllers/provider_auth_controller.ex lib/prehen_web/router.ex lib/prehen_web/endpoint.ex lib/prehen_web/frontend_assets.ex lib/prehen/build/artifacts.ex lib/mix/tasks/prehen.server.ex test/prehen_web/controllers/root_controller_test.exs test/prehen_web/controllers/ops_controller_test.exs test/prehen_web/controllers/provider_auth_controller_test.exs test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/frontend_assets_test.exs test/prehen/build/artifacts_test.exs test/mix/tasks/prehen_server_test.exs
git commit -m "feat: cut over app shell route topology"
```

## Task 2: Hard-cut the product API to `/api/*`

**Files:**
- Modify: `lib/prehen_web/router.ex`
- Modify: `lib/prehen_web/controllers/inbox_controller.ex`
- Modify: `lib/prehen_web/controllers/session_controller.ex`
- Modify: `frontend/src/lib/api.ts`
- Modify: `test/prehen_web/controllers/provider_controller_test.exs`
- Modify: `test/prehen/integration/web_inbox_test.exs`
- Modify: `test/prehen/integration/platform_runtime_test.exs`

- [ ] **Step 1: Rewrite the failing product API tests to the new `/api/*` paths**

```elixir
# test/prehen_web/controllers/provider_controller_test.exs
conn = get(conn, "/api/providers")
conn = put(conn, "/api/providers/openai/credentials", %{...})
conn = post(conn, "/api/providers", %{...})
```

```elixir
# test/prehen/integration/web_inbox_test.exs
conn = get(build_conn(), "/api/sessions")
conn = get(build_conn(), "/api/agents")
conn = post(build_conn(), "/api/sessions", %{"agent" => "coder"})
conn = post(build_conn(), "/api/sessions/#{session_id}/messages", %{"text" => "hello inbox"})
conn = get(build_conn(), "/api/sessions/#{session_id}/history")
conn = delete(build_conn(), "/api/sessions/#{session_id}")
```

```elixir
# test/prehen/integration/platform_runtime_test.exs
conn = post(build_conn(), "/api/sessions", %{"agent" => "coder"})
conn = get(build_conn(), "/api/sessions/#{session_id}")
conn = post(build_conn(), "/api/sessions/#{session_id}/messages", %{"text" => "hello from http"})
conn = get(build_conn(), "/api/agents")
conn = delete(build_conn(), "/api/sessions/missing_session")
```

```ts
// frontend/src/lib/api.ts
const res = await fetch(`${API_BASE}/sessions/${sessionId}/history`);
```

- [ ] **Step 2: Run the API-focused tests and verify they fail**

Run:

```bash
PORT=4033 mix test test/prehen_web/controllers/provider_controller_test.exs test/prehen/integration/web_inbox_test.exs test/prehen/integration/platform_runtime_test.exs
cd frontend && bun run test
```

Expected:

- `FAIL`
- route mismatches for `/api/providers`, `/api/agents`, and `/api/sessions/*`
- frontend tests still expect the old backing paths

- [ ] **Step 3: Move the router to one `/api/*` family**

```elixir
# lib/prehen_web/router.ex
scope "/api", PrehenWeb do
  pipe_through(:api)

  get("/agents", AgentController, :index)

  post("/providers", ProviderController, :create)
  get("/providers", ProviderController, :index)
  put("/providers/:provider/credentials", ProviderController, :put_credentials)

  get("/sessions", InboxController, :index)
  post("/sessions", InboxController, :create)
  get("/sessions/:id", InboxController, :show)
  get("/sessions/:id/history", InboxController, :history)
  delete("/sessions/:id", InboxController, :delete)
  post("/sessions/:id/messages", SessionController, :create_message)
end
```

This keeps one public session family without forcing a larger controller refactor in the same change.

- [ ] **Step 4: Remove the old product API paths**

Delete the following route families from `lib/prehen_web/router.ex`:

```elixir
get("/inbox/sessions", ...)
post("/inbox/sessions", ...)
get("/inbox/sessions/:id", ...)
get("/inbox/sessions/:id/history", ...)
delete("/inbox/sessions/:id", ...)

resources("/sessions", ...)
post("/sessions/:id/messages", ...)
get("/agents", ...)
post("/providers", ...)
get("/providers", ...)
put("/providers/:provider/credentials", ...)
```

- [ ] **Step 5: Align the frontend client with the new session contract**

```ts
// frontend/src/lib/api.ts
export const API_BASE = "/api";

export async function replaySession(
  sessionId: string
): Promise<{ history: Array<Record<string, unknown>> }> {
  const res = await fetch(`${API_BASE}/sessions/${sessionId}/history`);
  if (!res.ok) throw new Error(`Failed to fetch session history: ${res.status}`);
  return res.json();
}
```

- [ ] **Step 6: Run the API-focused tests and verify they pass**

Run:

```bash
PORT=4033 mix test test/prehen_web/controllers/provider_controller_test.exs test/prehen/integration/web_inbox_test.exs test/prehen/integration/platform_runtime_test.exs
cd frontend && bun run test
```

Expected: `PASS`

- [ ] **Step 7: Commit the `/api` cutover**

```bash
git add lib/prehen_web/router.ex lib/prehen_web/controllers/inbox_controller.ex lib/prehen_web/controllers/session_controller.ex frontend/src/lib/api.ts test/prehen_web/controllers/provider_controller_test.exs test/prehen/integration/web_inbox_test.exs test/prehen/integration/platform_runtime_test.exs
git commit -m "feat: move product api under api routes"
```

## Task 3: Hard-cut protocol endpoints and internal URL generation

**Files:**
- Modify: `lib/prehen_web/router.ex`
- Modify: `lib/prehen/gateway/session_worker.ex`
- Modify: `frontend/vite.config.ts`
- Modify: `test/prehen/integration/llm_openai_gateway_test.exs`
- Modify: `test/prehen/integration/llm_openai_responses_gateway_test.exs`
- Modify: `test/prehen/integration/mcp_fs_test.exs`
- Modify: `test/prehen/integration/mcp_skills_test.exs`
- Modify: `test/prehen/gateway/session_worker_test.exs`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`

- [ ] **Step 1: Rewrite the failing protocol tests to the new paths**

```elixir
# test/prehen/integration/llm_openai_gateway_test.exs
post(conn, "/llm/openai/v1/chat/completions", %{...})
```

```elixir
# test/prehen/integration/llm_openai_responses_gateway_test.exs
post(conn, "/llm/openai/v1/responses", %{...})
```

```elixir
# test/prehen/integration/mcp_fs_test.exs
post(conn, "/mcp/v1", %{...})
```

```elixir
# test/prehen/integration/mcp_skills_test.exs
post(conn, "/mcp/v1", %{...})
```

```elixir
# test/prehen/gateway/session_worker_test.exs
assert is_binary(attrs.mcp_url) and String.ends_with?(attrs.mcp_url, "/mcp/v1")
```

```elixir
# test/prehen/agents/wrappers/pi_coding_agent_test.exs
mcp_url: "http://127.0.0.1:4010/mcp/v1"

"http://127.0.0.1:#{port}/llm/openai/v1"
```

- [ ] **Step 2: Run the protocol-focused tests and verify they fail**

Run:

```bash
PORT=4044 mix test test/prehen/integration/llm_openai_gateway_test.exs test/prehen/integration/llm_openai_responses_gateway_test.exs test/prehen/integration/mcp_fs_test.exs test/prehen/integration/mcp_skills_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
```

Expected:

- `FAIL`
- old `/compat/openai/*` and `/mcp` routes no longer match test expectations
- internal MCP and LLM URL helpers still generate legacy paths

- [ ] **Step 3: Move the protocol router entries**

```elixir
# lib/prehen_web/router.ex
scope "/llm/openai/v1", PrehenWeb do
  pipe_through(:api)

  post("/chat/completions", LLMOpenAIController, :create_chat_completion)
  post("/responses", LLMOpenAIController, :create_response)
end

scope "/", PrehenWeb do
  pipe_through(:api)

  post("/mcp/v1", MCPController, :handle)
end
```

- [ ] **Step 4: Update internal URL generation and dev proxy assumptions**

```elixir
# lib/prehen/gateway/session_worker.ex
{:ok, URI.to_string(%URI{scheme: "http", host: "127.0.0.1", port: port, path: "/mcp/v1"})}
```

```ts
// frontend/vite.config.ts
proxy: {
  "/api": { target: "http://localhost:4000", changeOrigin: true },
  "/llm": { target: "http://localhost:4000", changeOrigin: true },
  "/mcp": { target: "http://localhost:4000", changeOrigin: true },
  "/auth": { target: "http://localhost:4000", changeOrigin: true },
  "/socket": { target: "ws://localhost:4000", ws: true }
}
```

- [ ] **Step 5: Run the protocol-focused tests and verify they pass**

Run:

```bash
PORT=4044 mix test test/prehen/integration/llm_openai_gateway_test.exs test/prehen/integration/llm_openai_responses_gateway_test.exs test/prehen/integration/mcp_fs_test.exs test/prehen/integration/mcp_skills_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
```

Expected: `PASS`

- [ ] **Step 6: Commit the protocol cutover**

```bash
git add lib/prehen_web/router.ex lib/prehen/gateway/session_worker.ex frontend/vite.config.ts test/prehen/integration/llm_openai_gateway_test.exs test/prehen/integration/llm_openai_responses_gateway_test.exs test/prehen/integration/mcp_fs_test.exs test/prehen/integration/mcp_skills_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
git commit -m "feat: move protocol endpoints to dedicated namespaces"
```

## Task 4: Move packaged frontend output to `/app/assets/*` and delete legacy UI paths

**Files:**
- Modify: `frontend/vite.config.ts`
- Modify: `frontend/index.html`
- Modify: `.gitignore`
- Modify: `lib/prehen_web/endpoint.ex`
- Modify: `lib/prehen_web/frontend_assets.ex`
- Modify: `test/prehen_web/controllers/inbox_page_controller_test.exs`
- Modify: `test/prehen_web/frontend_assets_test.exs`

- [ ] **Step 1: Write the failing asset-build expectations**

```ts
// frontend/vite.config.ts
build: {
  outDir: "../priv/static/app",
  emptyOutDir: true,
  manifest: "manifest.json"
}
```

```elixir
# test/prehen_web/controllers/inbox_page_controller_test.exs
assert body =~ ~s(src="/app/assets/)
assert response(get(build_conn(), "/frontend/assets/legacy.js"), 404)
```

```elixir
# test/prehen_web/frontend_assets_test.exs
assert html =~ ~s(href="/app/assets/index-abc123.css")
```

- [ ] **Step 2: Run the focused asset tests and frontend build to verify they fail**

Run:

```bash
mix test test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/frontend_assets_test.exs
cd frontend && bun run build
```

Expected:

- `FAIL`
- old static directory and path assumptions still point at `/frontend/*`

- [ ] **Step 3: Implement the new asset output layout**

```ts
// frontend/vite.config.ts
build: {
  outDir: "../priv/static/app",
  emptyOutDir: true,
  manifest: "manifest.json",
  assetsDir: "assets"
}
```

```elixir
# lib/prehen_web/endpoint.ex
plug(Plug.Static,
  at: "/",
  from: :prehen,
  only: ~w(app)
)
```

```elixir
# lib/prehen_web/frontend_assets.ex
@asset_prefix "/app"
```

```gitignore
# .gitignore
priv/static/app/
```

- [ ] **Step 4: Delete the legacy UI paths**

Ensure `lib/prehen_web/router.ex` no longer defines:

```elixir
get("/inbox", InboxPageController, :show)
```

Ensure the legacy static path is not served by `Plug.Static` and all affected tests assert `404`.

- [ ] **Step 5: Run the focused asset tests and frontend build to verify they pass**

Run:

```bash
mix test test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/frontend_assets_test.exs
cd frontend && bun run build
```

Expected: `PASS`

- [ ] **Step 6: Commit the asset cutover**

```bash
git add frontend/vite.config.ts frontend/index.html .gitignore lib/prehen_web/endpoint.ex lib/prehen_web/frontend_assets.ex test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/frontend_assets_test.exs
git commit -m "feat: serve frontend assets under app namespace"
```

## Task 5: Update docs, verification commands, and final hard-cut assertions

**Files:**
- Modify: `README.md`
- Modify: `test/prehen/integration/web_inbox_test.exs`
- Modify: `test/prehen_web/controllers/inbox_page_controller_test.exs`
- Modify: `test/mix/tasks/prehen_server_test.exs`

- [ ] **Step 1: Update the failing docs and hard-cut assertions**

```markdown
# README.md
Then open `http://localhost:4000/app`.

Current local LLM gateway endpoint:
- `POST /llm/openai/v1/chat/completions`

Product UI:
- `GET /app`
```

```elixir
# test/prehen/integration/web_inbox_test.exs
conn = get(build_conn(), "/inbox")
assert response(conn, 404)

conn = get(build_conn(), "/agents")
assert response(conn, 404)

conn = post(build_conn(), "/mcp", %{"jsonrpc" => "2.0"})
assert response(conn, 404)
```

- [ ] **Step 2: Run the final targeted verification set and confirm failures are real before implementation is done**

Run:

```bash
PORT=4033 mix test test/prehen_web/controllers/root_controller_test.exs test/prehen_web/controllers/ops_controller_test.exs test/prehen_web/controllers/provider_auth_controller_test.exs test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/controllers/provider_controller_test.exs test/prehen/integration/web_inbox_test.exs test/prehen/integration/platform_runtime_test.exs
PORT=4044 mix test test/prehen/integration/llm_openai_gateway_test.exs test/prehen/integration/llm_openai_responses_gateway_test.exs test/prehen/integration/mcp_fs_test.exs test/prehen/integration/mcp_skills_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
cd frontend && bun run test && bun run build
```

Expected:

- these commands are already green by the time this task is reached
- any remaining failures point to an incomplete hard cut and must be fixed before claiming completion

- [ ] **Step 3: Update README and manual validation to the new route tree**

```markdown
# README.md
Then open `http://localhost:4000/app`.

Current provider control-plane endpoints:
- `GET /api/providers`
- `PUT /api/providers/:provider/credentials`

Current local LLM gateway endpoints:
- `POST /llm/openai/v1/chat/completions`
- `POST /llm/openai/v1/responses`

Current MCP endpoint:
- `POST /mcp/v1`

Manual validation:
4. Check `GET /api/agents` or load `/app`.
```

- [ ] **Step 4: Run the full final verification set**

Run:

```bash
PORT=4033 mix test test/prehen_web/controllers/root_controller_test.exs test/prehen_web/controllers/ops_controller_test.exs test/prehen_web/controllers/provider_auth_controller_test.exs test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen_web/controllers/provider_controller_test.exs test/prehen/integration/web_inbox_test.exs test/prehen/integration/platform_runtime_test.exs
PORT=4044 mix test test/prehen/integration/llm_openai_gateway_test.exs test/prehen/integration/llm_openai_responses_gateway_test.exs test/prehen/integration/mcp_fs_test.exs test/prehen/integration/mcp_skills_test.exs test/prehen/gateway/session_worker_test.exs test/prehen/agents/wrappers/pi_coding_agent_test.exs
mix test test/prehen/build/artifacts_test.exs test/prehen_web/frontend_assets_test.exs test/mix/tasks/prehen_server_test.exs
cd frontend && bun run test && bun run build
make check
```

Expected:

- all route-focused controller and integration tests pass
- frontend tests and build pass with `/api` and `/app/assets/*`
- `make check` passes using the new route tree only
- legacy paths are gone and no longer exercised by tests

- [ ] **Step 5: Commit docs and final verification updates**

```bash
git add README.md test/prehen/integration/web_inbox_test.exs test/prehen_web/controllers/inbox_page_controller_test.exs test/mix/tasks/prehen_server_test.exs
git commit -m "docs: update gateway route topology references"
```

## Self-Review

Spec coverage check:

- `/` redirects to `/app`: covered by Task 1
- `/app` and `/app/assets/*`: covered by Tasks 1 and 4
- `/api/*` consolidation: covered by Task 2
- `/llm/openai/v1/*` and `/mcp/v1`: covered by Task 3
- `/auth/providers/:provider/*`: covered by Task 1
- `/healthz` and `/version`: covered by Task 1
- hard cut with legacy routes removed: covered by Tasks 2 through 5
- frontend proxy and runtime assumptions: covered by Tasks 2 through 4
