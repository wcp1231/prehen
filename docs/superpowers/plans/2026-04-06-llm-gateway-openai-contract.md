# LLM Gateway OpenAI Contract Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

Implementation note:
- the core migration in this plan has been implemented
- the checkbox list below has been updated to reflect that this migration slice landed, but it should still be read as historical execution tracking rather than the full current product status
- the current implementation has moved beyond the original plan by also adding `/compat/openai/v1/responses`

**Goal:** Replace the current MVP LLM Gateway edge with canonical OpenAI-compatible endpoints that accept only namespaced model refs (`<provider>/<model>` or `prehen/<route>`), move resolution logic into `Prehen.LLM.Gateway`, and remove provider-override HTTP paths.

**Architecture:** Add a small `Prehen.LLM.ModelRef` parser, make `Prehen.LLM.Gateway.chat_completion/3` the single orchestration entrypoint, slim the OpenAI controller down to OpenAI-compatible request and response bridging, and update Pi plus all integration tests to use the canonical compatibility paths. Provider execution should uniformly flow through `req_llm`, including `openai_compatible` upstreams, and fallback remains route-only and is enforced in Gateway rather than at the controller edge.

**Tech Stack:** Elixir 1.19, OTP, Phoenix 1.8, ExUnit, Bypass, ReqLLM, Bandit

---

## Scope Check

This plan intentionally covers one bounded migration slice:

- strict namespaced `model` parsing
- Gateway-owned model resolution and fallback
- canonical `/compat/openai/v1/chat/completions` contract
- removal of provider override HTTP paths
- Pi launch changes to target the canonical endpoint
- unit and integration tests for the new contract

Current implementation note:

- `POST /compat/openai/v1/chat/completions` is implemented
- `POST /compat/openai/v1/responses` was added after this plan and is now also part of the active compatibility surface

This plan does not cover:

- Anthropic-compatible HTTP endpoints
- backward compatibility for bare model ids
- OAuth or browser auth flows
- provider management UX changes beyond what already exists

## File Structure

### New files

- `lib/prehen/llm/model_ref.ex`
  Parses `model` strings into direct provider/model refs or route refs.
- `test/prehen/llm/model_ref_test.exs`
  Locks down the strict namespaced model contract.

### Files to modify

- `lib/prehen/llm/gateway.ex`
  Replace `dispatch/3`-only orchestration with a high-level `chat_completion/3` entrypoint that owns parsing, attempt construction, credential lookup, adapter invocation, and fallback.
- `lib/prehen/llm/route_resolver.ex`
  Keep attempt expansion focused on route refs and direct refs coming from `ModelRef`.
- `lib/prehen_web/controllers/llm_openai_controller.ex`
  Remove route resolution and credential lookup; delegate the full request to Gateway.
- `lib/prehen_web/router.ex`
  Remove old `/llm/openai/...` routes and keep the canonical `/compat/openai/...` compatibility paths.
- `lib/prehen/agents/wrappers/pi_coding_agent.ex`
  Point local gateway calls at `/compat/openai/v1/chat/completions` and emit namespaced model refs.
- `test/prehen/llm/gateway_test.exs`
  Rebuild around `Gateway.chat_completion/3` instead of `dispatch/3`.
- `test/prehen/integration/llm_openai_gateway_test.exs`
  Rewrite edge tests to use the canonical endpoint and strict model refs.
- `test/prehen/integration/pi_gateway_smoke_test.exs`
  Update the real Pi smoke path to use `prehen/<route>`.
- `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
  Update gateway URL and model expectations for the wrapper.
- `docs/superpowers/plans/2026-04-06-provider-auth-and-llm-gateway.md`
  Mark the old endpoint assumptions as superseded by the new contract plan.

### Deliberate decomposition choices

- Keep `ModelRef` tiny and pure so the contract is easy to test and reason about.
- Make `Gateway` the only place that understands direct refs, route refs, credentials, and fallback together.
- Keep the controller transport-only; do not let parsing or credential logic creep back into it.
- Remove old routes instead of keeping compatibility shims, because the MVP explicitly prefers strictness over migration comfort.

## Task 1: Lock down the strict namespaced `model` contract

**Files:**
- Create: `lib/prehen/llm/model_ref.ex`
- Create: `test/prehen/llm/model_ref_test.exs`

- [x] **Step 1: Write the failing parser tests**

```elixir
defmodule Prehen.LLM.ModelRefTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.ModelRef

  test "parses direct provider and model refs" do
    assert {:ok, {:provider_model, "openai", "gpt-4.1-mini"}} =
             ModelRef.parse("openai/gpt-4.1-mini")
  end

  test "parses route refs" do
    assert {:ok, {:route, "coder_default"}} = ModelRef.parse("prehen/coder_default")
  end

  test "rejects bare model ids" do
    assert {:error, :invalid_model_ref} = ModelRef.parse("gpt-4.1-mini")
    assert {:error, :invalid_model_ref} = ModelRef.parse("coder_default")
  end

  test "rejects malformed refs" do
    assert {:error, :invalid_model_ref} = ModelRef.parse("openai/")
    assert {:error, :invalid_model_ref} = ModelRef.parse("/gpt-4.1-mini")
    assert {:error, :invalid_model_ref} = ModelRef.parse("prehen/")
  end
end
```

- [x] **Step 2: Run the focused parser test and verify it fails**

Run: `mix test test/prehen/llm/model_ref_test.exs`

Expected: `FAIL` with `Prehen.LLM.ModelRef` undefined.

- [x] **Step 3: Implement the minimal parser**

```elixir
defmodule Prehen.LLM.ModelRef do
  @moduledoc false

  @spec parse(term()) ::
          {:ok, {:provider_model, String.t(), String.t()} | {:route, String.t()}}
          | {:error, :invalid_model_ref}
  def parse(value) when is_binary(value) do
    trimmed = String.trim(value)

    case String.split(trimmed, "/", parts: 2) do
      [provider, model] when provider != "" and model != "" ->
        if provider == "prehen" do
          {:ok, {:route, model}}
        else
          {:ok, {:provider_model, provider, model}}
        end

      _other ->
        {:error, :invalid_model_ref}
    end
  end

  def parse(_value), do: {:error, :invalid_model_ref}
end
```

- [x] **Step 4: Re-run the parser test and verify it passes**

Run: `mix test test/prehen/llm/model_ref_test.exs`

Expected: `4 tests, 0 failures`

- [x] **Step 5: Commit the parser contract**

```bash
git add lib/prehen/llm/model_ref.ex test/prehen/llm/model_ref_test.exs
git commit -m "test: lock down llm gateway model refs"
```

## Task 2: Make Gateway own model parsing, attempt construction, and fallback

**Files:**
- Modify: `lib/prehen/llm/gateway.ex`
- Modify: `lib/prehen/llm/route_resolver.ex`
- Modify: `test/prehen/llm/gateway_test.exs`
- Test: `test/prehen/llm/model_ref_test.exs`

- [x] **Step 1: Replace the Gateway tests with high-level contract tests**

```elixir
defmodule Prehen.LLM.GatewayTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.{Catalog, Gateway}

  setup do
    {:ok, catalog} =
      Catalog.build(%{
        providers: %{
          "openai" => %{"adapter" => "openai_compatible", "base_url" => "http://openai.test"},
          "anthropic" => %{"adapter" => "openai_compatible", "base_url" => "http://anthropic.test"}
        },
        llm_routes: %{
          "coder_default" => %{
            "primary" => %{"provider" => "openai", "model" => "gpt-4.1-mini"},
            "fallbacks" => [%{"provider" => "anthropic", "model" => "claude-sonnet-4"}]
          }
        }
      })

    config = %{llm_catalog: catalog}
    %{config: config}
  end

  test "route-backed requests fall back on retryable errors", %{config: config} do
    adapter = fn
      %{provider: "openai", model: "gpt-4.1-mini"}, _provider, _credential, _payload ->
        {:error, :provider_unavailable}

      %{provider: "anthropic", model: "claude-sonnet-4"}, _provider, _credential, _payload ->
        {:ok, %{"choices" => [%{"message" => %{"content" => "ok"}}]}}
    end

    fetch_credential = fn
      "openai" -> {:ok, %{type: "api_key", api_key: "sk-openai"}}
      "anthropic" -> {:ok, %{type: "api_key", api_key: "sk-anthropic"}}
    end

    assert {:ok, response, meta} =
             Gateway.chat_completion(
               config,
               %{"model" => "prehen/coder_default", "messages" => [%{"role" => "user", "content" => "hi"}]},
               adapter: adapter,
               fetch_credential: fetch_credential
             )

    assert get_in(response, ["choices", Access.at(0), "message", "content"]) == "ok"
    assert meta.fallback_count == 1
    assert meta.selected_attempt.provider == "anthropic"
  end

  test "direct provider/model requests do not fall back", %{config: config} do
    adapter = fn _attempt, _provider, _credential, _payload -> {:error, :provider_unavailable} end
    fetch_credential = fn "openai" -> {:ok, %{type: "api_key", api_key: "sk-openai"}} end

    assert {:error, :provider_unavailable} =
             Gateway.chat_completion(
               config,
               %{"model" => "openai/gpt-4.1-mini", "messages" => [%{"role" => "user", "content" => "hi"}]},
               adapter: adapter,
               fetch_credential: fetch_credential
             )
  end

  test "returns unknown route for missing prehen route", %{config: config} do
    assert {:error, :unknown_route} =
             Gateway.chat_completion(config, %{"model" => "prehen/missing", "messages" => []},
               adapter: fn _, _, _, _ -> raise "should not run" end,
               fetch_credential: fn _ -> raise "should not run" end
             )
  end

  test "returns invalid_model_ref for malformed model strings", %{config: config} do
    assert {:error, :invalid_model_ref} =
             Gateway.chat_completion(config, %{"model" => "gpt-4.1-mini", "messages" => []},
               adapter: fn _, _, _, _ -> raise "should not run" end,
               fetch_credential: fn _ -> raise "should not run" end
             )
  end
end
```

- [x] **Step 2: Run the Gateway tests and verify they fail for the new API**

Run: `mix test test/prehen/llm/model_ref_test.exs test/prehen/llm/gateway_test.exs`

Expected: `FAIL` because `Gateway.chat_completion/3` does not exist and the current adapter contract is too narrow.

- [x] **Step 3: Implement the new Gateway entrypoint and supporting RouteResolver changes**

Key implementation points:

```elixir
# lib/prehen/llm/gateway.ex
alias Prehen.LLM.{Catalog, ModelRef, RouteResolver}
alias Prehen.Providers.Adapters.ReqLLM
alias Prehen.Providers.CredentialStore

def chat_completion(config, %{"model" => model} = payload, opts \\ []) do
  with %Catalog{} = catalog <- Map.get(config, :llm_catalog),
       {:ok, model_ref} <- ModelRef.parse(model),
       {:ok, attempts} <- build_attempts(catalog, model_ref),
       {:ok, response, meta} <- dispatch_attempts(config, catalog, attempts, payload, opts) do
    {:ok, response, Map.merge(meta, %{model_ref: model_ref, attempts: attempts})}
  else
    nil -> {:error, :unknown_provider}
    {:error, reason} -> {:error, reason}
  end
end

def chat_completion(_config, _payload, _opts), do: {:error, :invalid_request}
```

```elixir
# lib/prehen/llm/route_resolver.ex
def resolve(%Catalog{} = catalog, {:provider_model, provider, model}) do
  {:ok, [%{provider: provider, model: model, source: :direct}]}
end

def resolve(%Catalog{} = catalog, {:route, route_name}) do
  with {:ok, route} <- Catalog.fetch_route(catalog, route_name) do
    {:ok,
     [
       Map.put(route.primary, :source, {:route, route_name, :primary})
       | Enum.map(route.fallbacks, &Map.put(&1, :source, {:route, route_name, :fallback}))
     ]}
  else
    :error -> {:error, :unknown_route}
  end
end
```

Gateway should accept overrides:

- `adapter`: `(attempt, provider, credential, payload) -> result`
- `fetch_credential`: `(auth_ref -> {:ok, credential} | {:error, :missing_credentials})`

The default path should still use `ReqLLM.chat_completion/3` and `CredentialStore.fetch/2`.

- [x] **Step 4: Re-run the Gateway tests and verify they pass**

Run: `mix test test/prehen/llm/model_ref_test.exs test/prehen/llm/gateway_test.exs`

Expected: all tests pass.

- [x] **Step 5: Commit the Gateway orchestration change**

```bash
git add lib/prehen/llm/gateway.ex lib/prehen/llm/route_resolver.ex test/prehen/llm/gateway_test.exs
git commit -m "feat: move llm resolution into gateway"
```

## Task 3: Collapse the HTTP edge to one canonical OpenAI-compatible endpoint

**Files:**
- Modify: `lib/prehen_web/controllers/llm_openai_controller.ex`
- Modify: `lib/prehen_web/router.ex`
- Modify: `test/prehen/integration/llm_openai_gateway_test.exs`

- [x] **Step 1: Rewrite the edge integration tests to the new endpoint and contract**

```elixir
test "POST /compat/openai/v1/chat/completions routes prehen/coder_default through the configured route", %{conn: conn, bypass: bypass} do
  Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    decoded = Jason.decode!(body)
    assert decoded["model"] == "gpt-4.1-mini"
    Plug.Conn.resp(conn, 200, Jason.encode!(%{
      "id" => "chatcmpl_test",
      "object" => "chat.completion",
      "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok"}, "finish_reason" => "stop"}]
    }))
  end)

  conn =
    post(conn, "/compat/openai/v1/chat/completions", %{
      "model" => "prehen/coder_default",
      "messages" => [%{"role" => "user", "content" => "hello"}]
    })

  assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn, 200)
end

test "POST /compat/openai/v1/chat/completions accepts direct provider/model refs", %{conn: conn, bypass: bypass} do
  Bypass.expect_once(bypass, "POST", "/chat/completions", fn conn ->
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    decoded = Jason.decode!(body)
    assert decoded["model"] == "gpt-4.1-mini"
    Plug.Conn.resp(conn, 200, Jason.encode!(%{
      "id" => "chatcmpl_direct",
      "object" => "chat.completion",
      "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "direct"}, "finish_reason" => "stop"}]
    }))
  end)

  conn =
    post(conn, "/compat/openai/v1/chat/completions", %{
      "model" => "openai/gpt-4.1-mini",
      "messages" => [%{"role" => "user", "content" => "hello"}]
    })

  assert %{"choices" => [%{"message" => %{"content" => "direct"}}]} = json_response(conn, 200)
end

test "POST /compat/openai/v1/chat/completions rejects bare model ids", %{conn: conn} do
  conn =
    post(conn, "/compat/openai/v1/chat/completions", %{
      "model" => "gpt-4.1-mini",
      "messages" => [%{"role" => "user", "content" => "hello"}]
    })

  assert json_response(conn, 400)["error"]["code"] == "invalid_model_ref"
end
```

- [x] **Step 2: Run the integration test and verify it fails**

Run: `env PORT=4060 mix test test/prehen/integration/llm_openai_gateway_test.exs`

Expected: `FAIL` because the route and controller still use the old paths and old model format.

- [x] **Step 3: Slim the controller and replace the routes**

```elixir
# lib/prehen_web/controllers/llm_openai_controller.ex
def create_chat_completion(conn, %{"model" => _model, "messages" => _messages} = params) do
  with {:ok, response, _meta} <- Gateway.chat_completion(Config.load(), params) do
    json(conn, response)
  else
    {:error, reason} -> {:error, reason}
  end
end
```

```elixir
# lib/prehen_web/router.ex
post("/compat/openai/v1/chat/completions", LLMOpenAIController, :create_chat_completion)
```

Remove:

- `post("/llm/openai/v1/chat/completions", ...)`
- `post("/llm/openai/v1/providers/:provider/chat/completions", ...)`

- [x] **Step 4: Re-run the integration test and verify it passes**

Run: `env PORT=4060 mix test test/prehen/integration/llm_openai_gateway_test.exs`

Expected: all integration tests pass.

- [x] **Step 5: Commit the HTTP contract migration**

```bash
git add lib/prehen_web/controllers/llm_openai_controller.ex lib/prehen_web/router.ex test/prehen/integration/llm_openai_gateway_test.exs
git commit -m "feat: use canonical openai gateway endpoint"
```

## Task 4: Update Pi and wrapper tests to use canonical gateway refs

**Files:**
- Modify: `lib/prehen/agents/wrappers/pi_coding_agent.ex`
- Modify: `test/prehen/agents/wrappers/pi_coding_agent_test.exs`
- Modify: `test/prehen/integration/pi_gateway_smoke_test.exs`

- [x] **Step 1: Write wrapper-facing failing assertions for namespaced model refs**

Add or update assertions so that route-backed sessions produce:

```elixir
assert capture["provider_arg"] == "openai"
assert capture["model_arg"] == "prehen/coder_default"
assert capture["env"]["OPENAI_BASE_URL"] == "http://127.0.0.1:#{port}/compat/openai/v1"
```

Update the smoke test session config:

```elixir
%SessionConfig{
  provider: "prehen",
  model: "prehen/coder_default",
  llm_route: "coder_default",
  ...
}
```

And the open-session override:

```elixir
%{
  provider: "prehen",
  model: "prehen/coder_default",
  prompt_profile: "coder_default"
}
```

- [x] **Step 2: Run the wrapper and smoke-focused tests and verify they fail**

Run:

```bash
env PORT=4060 mix test test/prehen/agents/wrappers/pi_coding_agent_test.exs test/prehen/integration/pi_gateway_smoke_test.exs
```

Expected: wrapper URL and model expectations fail against the old `/llm/openai/v1` and non-namespaced route model.

- [x] **Step 3: Update Pi gateway launch construction**

Key changes:

```elixir
defp gateway_launch("prehen", model) do
  %{
    runtime_provider: @local_gateway_provider,
    runtime_model: normalize_gateway_model(model),
    extra_env: %{
      "OPENAI_BASE_URL" => local_llm_gateway_base_url()
    }
  }
end

defp local_llm_gateway_base_url do
  "http://127.0.0.1:#{endpoint_port()}/compat/openai/v1"
end

defp normalize_gateway_model(<<"prehen/", _::binary>> = model), do: model
defp normalize_gateway_model(model), do: "prehen/" <> model
```

Direct upstream calls should continue to emit `<provider>/<model>` as the OpenAI `model` field sent through the local gateway.

- [x] **Step 4: Re-run the wrapper and smoke-focused tests and verify they pass**

Run:

```bash
env PORT=4060 mix test test/prehen/agents/wrappers/pi_coding_agent_test.exs test/prehen/integration/pi_gateway_smoke_test.exs
```

Expected: tests pass, or the smoke test remains skipped unless explicitly enabled.

- [x] **Step 5: Commit the Pi gateway contract update**

```bash
git add lib/prehen/agents/wrappers/pi_coding_agent.ex test/prehen/agents/wrappers/pi_coding_agent_test.exs test/prehen/integration/pi_gateway_smoke_test.exs
git commit -m "feat: point pi at canonical gateway contract"
```

## Task 5: Final regression pass and plan handoff cleanup

**Files:**
- Modify: `docs/superpowers/plans/2026-04-06-provider-auth-and-llm-gateway.md`

- [x] **Step 1: Mark the older provider-auth plan as superseded for HTTP contract details**

Add a short note near the top:

```md
Superseded in part by:
- `docs/superpowers/specs/2026-04-06-llm-gateway-openai-contract-design.md`
- `docs/superpowers/plans/2026-04-06-llm-gateway-openai-contract.md`

The original Phase 1 plan remains correct for provider config, credential storage, and route concepts, but its OpenAI-compatible endpoint and direct override examples are no longer the canonical contract.
```

- [x] **Step 2: Run the focused regression suite**

Run:

```bash
env PORT=4060 mix test \
  test/prehen/llm/model_ref_test.exs \
  test/prehen/llm/gateway_test.exs \
  test/prehen/integration/llm_openai_gateway_test.exs \
  test/prehen/agents/wrappers/pi_coding_agent_test.exs \
  test/prehen/config_test.exs \
  test/prehen/client/surface_test.exs
```

Expected: all tests pass.

- [x] **Step 3: Run one broader confidence suite**

Run:

```bash
env PORT=4060 mix test
```

Expected: all tests pass, or any unrelated pre-existing failures are identified explicitly before proceeding.

- [x] **Step 4: Commit the plan-alignment and final migration**

```bash
git add docs/superpowers/plans/2026-04-06-provider-auth-and-llm-gateway.md
git commit -m "docs: align llm gateway plan with canonical contract"
```

## Self-Review

- Spec coverage:
  - single canonical OpenAI-compatible endpoint: Task 3
  - strict `<provider>/<model>` and `prehen/<route>` parsing: Task 1
  - Gateway-owned orchestration and route-only fallback: Task 2
  - Pi integration onto the canonical endpoint: Task 4
  - regression and plan alignment: Task 5
- Placeholder scan:
  - no `TODO`, `TBD`, or “handle appropriately” placeholders remain
- Type consistency:
  - the plan consistently uses `Gateway.chat_completion/3`, `ModelRef.parse/1`, `/compat/openai/v1/chat/completions`, `<provider>/<model>`, and `prehen/<route>`
