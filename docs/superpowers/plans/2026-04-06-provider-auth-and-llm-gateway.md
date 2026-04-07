# Provider Auth And LLM Gateway Phase 1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

Implementation note:
- substantial parts of this plan have been implemented, including provider config, credential persistence, route resolution, and the core gateway path
- the checkbox list below has been updated to reflect that this plan slice landed, but it should still be read as historical execution tracking rather than the full current product status
- the HTTP contract details in this plan are partially superseded by the later OpenAI contract migration plan

Superseded in part by:
- `docs/superpowers/specs/2026-04-06-llm-gateway-openai-contract-design.md`
- `docs/superpowers/plans/2026-04-06-llm-gateway-openai-contract.md`

This original Phase 1 plan remains correct for provider config, credential storage, and route concepts, but its OpenAI-compatible endpoint and direct override examples are no longer the canonical contract.

**Goal:** Build the first shippable Prehen LLM Gateway slice: user config can define `providers`, `llm_routes`, and route-backed profile defaults; Prehen stores API-key provider credentials under `~/.prehen/providers`; Prehen exposes provider status APIs plus a local OpenAI-compatible gateway surface with ordered fallback resolution.

**Architecture:** Keep the current gateway/session/runtime shape, but introduce a new `Prehen.LLM` control-plane layer and a `Prehen.Providers` credential store. Profiles stop hard-coding one provider/model pair as the long-term contract and instead default to `provider=prehen` plus a virtual model backed by an `llm_route`; the new local Gateway resolves that route, applies the built-in fallback policy, decodes the external OpenAI-compatible request into a normalized internal request, executes the selected provider through `req_llm`, and re-encodes the normalized result back into OpenAI-compatible JSON or SSE. This same bridge path should be used for `openai_compatible`, `github_copilot`, and future providers, while preserving a Prehen-owned adapter boundary so the backend remains replaceable if `req_llm` eventually proves insufficient.

**Tech Stack:** Elixir 1.19, OTP, Phoenix 1.8, ExUnit, `yaml_elixir`, `req_llm`, `req`, `bypass`, Bandit, local JSON APIs

---

## Scope Check

The approved spec spans multiple delivery phases. This plan intentionally covers one bounded vertical slice:

- `providers` config parsing
- `llm_routes` config parsing
- route-backed profile defaults via `default_llm`
- API-key credential storage under `~/.prehen/providers`
- provider status and credential update JSON APIs
- built-in fallback classification inside Gateway
- local OpenAI-compatible gateway endpoint

This plan does not cover:

- OAuth or device-code provider login flows
- Anthropic-compatible or Gemini-compatible edge APIs
- full `pi` runtime launch translation onto the new Gateway
- user accounts or multi-tenant credential ownership
- rich provider quota dashboards or usage analytics

The runtime-facing `provider=prehen`, `model=<llm_route_key>` contract lands in config and session resolution here. A follow-up plan can wire `PiCodingAgent` to consume the local OpenAI-compatible Gateway once the first slice is merged and stable.

## File Structure

### New files

- `lib/prehen/llm/provider.ex`
  Struct and normalization helpers for one configured provider.
- `lib/prehen/llm/route.ex`
  Struct and validation helpers for one configured route.
- `lib/prehen/llm/catalog.ex`
  Loads provider and route definitions from normalized config and offers lookup helpers.
- `lib/prehen/llm/route_resolver.ex`
  Resolves virtual models into ordered concrete attempts.
- `lib/prehen/llm/fallback_policy.ex`
  Classifies which upstream failures may trigger fallback.
- `lib/prehen/llm/gateway.ex`
  Orchestrates route resolution, provider credential lookup, adapter dispatch, fallback, and response normalization.
- `lib/prehen/providers/credential_store.ex`
  Reads and writes API-key credentials under `~/.prehen/providers/<auth_ref>/credentials.json`.
- `lib/prehen/providers/adapter.ex`
  Behaviour for upstream provider adapters.
- `lib/prehen/providers/adapters/req_llm.ex`
  Minimal provider adapter that invokes upstream models through `ReqLLM`, using built-in and custom-provider support.
- `lib/prehen_web/controllers/provider_controller.ex`
  JSON control-plane surface for provider status and API-key updates.
- `lib/prehen_web/controllers/llm_openai_controller.ex`
  Local OpenAI-compatible edge endpoint.
- `test/prehen/llm/catalog_test.exs`
  Covers provider and route normalization.
- `test/prehen/llm/route_resolver_test.exs`
  Covers virtual-model resolution and override semantics.
- `test/prehen/llm/fallback_policy_test.exs`
  Covers built-in failover classification.
- `test/prehen/providers/credential_store_test.exs`
  Covers credential persistence, status, and corruption handling.
- `test/prehen/llm/gateway_test.exs`
  Covers ordered fallback behavior and terminal errors.
- `test/prehen_web/controllers/provider_controller_test.exs`
  Covers provider status and API-key update endpoints.
- `test/prehen/integration/llm_openai_gateway_test.exs`
  Covers the local OpenAI-compatible edge end to end with `Bypass`.

### Files to modify

- `mix.exs`
  Add `req` and `bypass`.
- `lib/prehen/user_config.ex`
  Parse `default_llm`, `providers`, and `llm_routes`; keep a transitional bridge for legacy `default_provider/default_model`.
- `lib/prehen/config.ex`
  Bridge user config into `Profile`, `SessionConfig`, and the new catalog.
- `lib/prehen/agents/profile.ex`
  Add `default_llm` while keeping old fields as transitional compatibility.
- `lib/prehen/agents/session_config.ex`
  Add `llm_route` and retain explicit `provider/model`.
- `lib/prehen/client/surface.ex`
  Use `default_llm` when callers do not pass explicit overrides.
- `lib/prehen/application.ex`
  Ensure provider credential layout exists at boot.
- `lib/prehen_web/router.ex`
  Add `/providers` and an OpenAI-compatible gateway route. The canonical compatibility paths are defined by the later contract migration plan.
- `test/prehen/user_config_test.exs`
  Cover new config shapes and legacy bridge behavior.
- `test/prehen/config_test.exs`
  Cover `default_llm` and route-backed session resolution.
- `test/prehen/client/surface_test.exs`
  Cover session defaults when profile uses virtual models.
- `README.md`
  Document provider config, API-key storage, and the new local Gateway endpoint.
- `docs/architecture/current-system.md`
  Update the architecture snapshot with `Prehen.LLM` and `Prehen.Providers`.

### Deliberate decomposition choices

- Keep `Prehen.LLM` separate from `Prehen.Providers`. Routing and credential storage change together, but they do not have the same responsibility.
- Add only one upstream invocation backend in this slice: `ReqLLM`, wrapped behind `Prehen.Providers.Adapter`.
- Keep provider login UI minimal and JSON-first. Full browser workflow polish belongs in a separate UX-focused iteration.
- Land the local Gateway edge before changing `PiCodingAgent`, so runtime integration happens against a real, testable API.

## Task 1: Introduce `providers`, `llm_routes`, and route-backed profile defaults

**Files:**
- Create: `lib/prehen/llm/provider.ex`
- Create: `lib/prehen/llm/route.ex`
- Create: `lib/prehen/llm/catalog.ex`
- Create: `test/prehen/llm/catalog_test.exs`
- Modify: `lib/prehen/user_config.ex`
- Modify: `lib/prehen/config.ex`
- Modify: `lib/prehen/agents/profile.ex`
- Modify: `lib/prehen/agents/session_config.ex`
- Modify: `test/prehen/user_config_test.exs`
- Modify: `test/prehen/config_test.exs`

- [x] **Step 1: Write the failing config and catalog tests**

```elixir
# test/prehen/llm/catalog_test.exs
defmodule Prehen.LLMCatalogTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.Catalog

  test "builds providers and routes from normalized user config" do
    config = %{
      providers: %{
        "openai" => %{
          "adapter" => "openai_compatible",
          "base_url" => "https://api.openai.com/v1",
          "auth_ref" => "openai"
        }
      },
      llm_routes: %{
        "coder_default" => %{
          "primary" => %{"provider" => "openai", "model" => "gpt-4.1-mini"},
          "fallbacks" => [%{"provider" => "openai", "model" => "gpt-4.1-nano"}]
        }
      }
    }

    assert {:ok, catalog} = Catalog.build(config)
    assert {:ok, provider} = Catalog.fetch_provider(catalog, "openai")
    assert provider.adapter == :openai_compatible
    assert {:ok, route} = Catalog.fetch_route(catalog, "coder_default")
    assert route.primary.provider == "openai"
    assert Enum.map(route.fallbacks, & &1.model) == ["gpt-4.1-nano"]
  end
end
```

```elixir
# test/prehen/config_test.exs
test "resolve_session_config uses default_llm when no explicit provider/model override is passed" do
  config = %{
    agent_profiles: [
      %Prehen.Agents.Profile{
        name: "coder",
        implementation: "pi_coding_agent",
        default_llm: %{provider: "prehen", model: "coder_default"},
        prompt_profile: "coder_default",
        workspace_policy: %{mode: "scoped"}
      }
    ],
    agent_implementations: [
      %Prehen.Agents.Implementation{
        name: "pi_coding_agent",
        command: "pi",
        args: ["--mode", "json"],
        env: %{},
        wrapper: Prehen.Agents.Wrappers.PiCodingAgent
      }
    ]
  }

  session = Prehen.Config.resolve_session_config!(config, agent: "coder")
  assert session.provider == "prehen"
  assert session.model == "coder_default"
  assert session.llm_route == "coder_default"
end
```

```elixir
# test/prehen/user_config_test.exs
test "normalizes providers llm_routes and default_llm from config.yaml" do
  root = Path.join(System.tmp_dir!(), "prehen_llm_config_#{System.unique_integer([:positive])}")
  File.mkdir_p!(root)

  File.write!(Path.join(root, "config.yaml"), """
  providers:
    openai:
      adapter: openai_compatible
      base_url: https://api.openai.com/v1
      auth_ref: openai
  llm_routes:
    coder_default:
      primary:
        provider: openai
        model: gpt-4.1-mini
      fallbacks:
        - provider: openai
          model: gpt-4.1-nano
  profiles:
    - id: coder
      label: Coder
      runtime: pi
      default_llm:
        provider: prehen
        model: coder_default
  """)

  assert {:ok, config} = Prehen.UserConfig.load(root: root)
  assert config.providers["openai"]["adapter"] == "openai_compatible"
  assert config.llm_routes["coder_default"]["primary"]["model"] == "gpt-4.1-mini"
  assert hd(config.profiles).default_llm == %{"provider" => "prehen", "model" => "coder_default"}
end
```

- [x] **Step 2: Run the focused tests to confirm the new contract is missing**

Run:

```bash
mix test test/prehen/user_config_test.exs test/prehen/config_test.exs test/prehen/llm/catalog_test.exs
```

Expected:

```text
FAIL
```

with errors that `Prehen.LLM.Catalog` does not exist and `default_llm` / `llm_routes` are not normalized.

- [x] **Step 3: Implement the new config and catalog surface**

```elixir
# lib/prehen/agents/profile.ex
defstruct [
  :name,
  :label,
  :description,
  :implementation,
  :default_provider,
  :default_model,
  :default_llm,
  :prompt_profile,
  :workspace_policy,
  :command,
  :wrapper,
  args: [],
  env: %{},
  transport: :stdio,
  metadata: %{}
]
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
  :system_prompt
]
```

```elixir
# lib/prehen/llm/provider.ex
defmodule Prehen.LLM.Provider do
  @moduledoc false

  @enforce_keys [:name, :adapter, :base_url, :auth_ref]
  defstruct [:name, :adapter, :base_url, :auth_ref]

  def new(name, attrs) when is_binary(name) and is_map(attrs) do
    with {:ok, adapter} <- fetch_string(attrs, "adapter"),
         {:ok, base_url} <- fetch_string(attrs, "base_url"),
         {:ok, auth_ref} <- fetch_string(attrs, "auth_ref") do
      {:ok,
       %__MODULE__{
         name: name,
         adapter: normalize_adapter(adapter),
         base_url: base_url,
         auth_ref: auth_ref
       }}
    else
      _ -> {:error, {:invalid_provider, name}}
    end
  end

  defp fetch_string(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing_key, key}}
    end
  end

  defp normalize_adapter("openai_compatible"), do: :openai_compatible
  defp normalize_adapter(value), do: raise ArgumentError, "unsupported provider adapter: #{inspect(value)}"
end
```

```elixir
# lib/prehen/llm/route.ex
defmodule Prehen.LLM.Route do
  @moduledoc false

  @enforce_keys [:name, :primary]
  defstruct [:name, :primary, fallbacks: []]

  def new(name, attrs) when is_binary(name) and is_map(attrs) do
    with {:ok, primary} <- normalize_target(Map.get(attrs, "primary")),
         {:ok, fallbacks} <- normalize_fallbacks(Map.get(attrs, "fallbacks", [])) do
      {:ok, %__MODULE__{name: name, primary: primary, fallbacks: fallbacks}}
    end
  end

  defp normalize_fallbacks(values) when is_list(values) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case normalize_target(value) do
        {:ok, target} -> {:cont, {:ok, acc ++ [target]}}
        error -> {:halt, error}
      end
    end)
  end

  defp normalize_fallbacks(_), do: {:error, :invalid_fallbacks}

  defp normalize_target(%{"provider" => provider, "model" => model})
       when is_binary(provider) and provider != "" and is_binary(model) and model != "" do
    {:ok, %{provider: provider, model: model}}
  end

  defp normalize_target(_), do: {:error, :invalid_target}
end
```

```elixir
# lib/prehen/llm/catalog.ex
defmodule Prehen.LLM.Catalog do
  @moduledoc false

  alias Prehen.LLM.Provider
  alias Prehen.LLM.Route

  defstruct providers: %{}, routes: %{}

  def build(config) when is_map(config) do
    with {:ok, providers} <- build_providers(Map.get(config, :providers, %{})),
         {:ok, routes} <- build_routes(Map.get(config, :llm_routes, %{})) do
      {:ok, %__MODULE__{providers: providers, routes: routes}}
    end
  end

  def fetch_provider(%__MODULE__{providers: providers}, name), do: Map.fetch(providers, name)
  def fetch_route(%__MODULE__{routes: routes}, name), do: Map.fetch(routes, name)

  defp build_providers(values) do
    Enum.reduce_while(values, {:ok, %{}}, fn {name, attrs}, {:ok, acc} ->
      case Provider.new(to_string(name), attrs) do
        {:ok, provider} -> {:cont, {:ok, Map.put(acc, provider.name, provider)}}
        error -> {:halt, error}
      end
    end)
  end

  defp build_routes(values) do
    Enum.reduce_while(values, {:ok, %{}}, fn {name, attrs}, {:ok, acc} ->
      case Route.new(to_string(name), attrs) do
        {:ok, route} -> {:cont, {:ok, Map.put(acc, route.name, route)}}
        error -> {:halt, error}
      end
    end)
  end
end
```

```elixir
# lib/prehen/user_config.ex
def empty do
  %{profiles: [], providers: %{}, llm_routes: %{}, channels: %{}, mounts: %{}, runtimes: %{}}
end

def normalize(data) when is_map(data) do
  %{
    profiles: normalize_profiles(fetch_attr(data, :profiles)),
    providers: normalize_named_map(fetch_attr(data, :providers)),
    llm_routes: normalize_named_map(fetch_attr(data, :llm_routes)),
    channels: normalize_named_map(fetch_attr(data, :channels)),
    mounts: normalize_mounts(fetch_attr(data, :mounts)),
    runtimes: normalize_runtimes(fetch_attr(data, :runtimes))
  }
end

defp normalize_profile(profile) when is_map(profile) do
  default_llm =
    stringify_keys(fetch_attr(profile, :default_llm)) ||
      %{
        "provider" => normalize_optional_string(fetch_attr(profile, :default_provider)),
        "model" => normalize_optional_string(fetch_attr(profile, :default_model))
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

  %{
    id: normalize_optional_string(fetch_attr(profile, :id)),
    label: normalize_optional_string(fetch_attr(profile, :label)),
    description: normalize_optional_string(fetch_attr(profile, :description)),
    runtime: normalize_optional_string(fetch_attr(profile, :runtime)),
    default_provider: normalize_optional_string(fetch_attr(profile, :default_provider)),
    default_model: normalize_optional_string(fetch_attr(profile, :default_model)),
    default_llm: default_llm,
    enabled: normalize_enabled(fetch_attr(profile, :enabled)),
    mounts: normalize_mount_list(fetch_attr(profile, :mounts))
  }
end
```

```elixir
# lib/prehen/config.ex
%SessionConfig{
  profile_name: profile.name,
  provider: normalize_optional_string(Keyword.get(opts, :provider)) || default_llm_provider(profile),
  model: normalize_optional_string(Keyword.get(opts, :model)) || default_llm_model(profile),
  llm_route: default_llm_route(profile, Keyword.get(opts, :provider), Keyword.get(opts, :model)),
  prompt_profile: normalize_optional_string(Keyword.get(opts, :prompt_profile)) || profile.prompt_profile,
  workspace_policy: profile.workspace_policy,
  implementation: implementation,
  mount_table: nil,
  cwd: nil,
  home: nil,
  tmp_dir: nil
}

defp default_llm_provider(profile) do
  get_in(profile.default_llm || %{}, [:provider]) || profile.default_provider
end

defp default_llm_model(profile) do
  get_in(profile.default_llm || %{}, [:model]) || profile.default_model
end

defp default_llm_route(profile, override_provider, override_model) do
  if is_nil(override_provider) and is_nil(override_model) and default_llm_provider(profile) == "prehen" do
    default_llm_model(profile)
  end
end
```

- [x] **Step 4: Run the focused tests and keep the bridge green**

Run:

```bash
mix test test/prehen/user_config_test.exs test/prehen/config_test.exs test/prehen/llm/catalog_test.exs
```

Expected:

```text
... 0 failures
```

- [x] **Step 5: Commit the config and catalog slice**

```bash
git add mix.exs lib/prehen/llm/provider.ex lib/prehen/llm/route.ex lib/prehen/llm/catalog.ex lib/prehen/user_config.ex lib/prehen/config.ex lib/prehen/agents/profile.ex lib/prehen/agents/session_config.ex test/prehen/llm/catalog_test.exs test/prehen/user_config_test.exs test/prehen/config_test.exs
git commit -m "feat: add llm provider and route config catalog"
```

## Task 2: Add local API-key credential storage and provider status APIs

**Files:**
- Create: `lib/prehen/providers/credential_store.ex`
- Create: `lib/prehen_web/controllers/provider_controller.ex`
- Create: `test/prehen/providers/credential_store_test.exs`
- Create: `test/prehen_web/controllers/provider_controller_test.exs`
- Modify: `lib/prehen/application.ex`
- Modify: `lib/prehen_web/router.ex`
- Modify: `README.md`

- [x] **Step 1: Write failing credential-store and provider-controller tests**

```elixir
# test/prehen/providers/credential_store_test.exs
defmodule Prehen.Providers.CredentialStoreTest do
  use ExUnit.Case, async: true

  alias Prehen.Providers.CredentialStore

  test "writes and reads api_key credentials by auth_ref" do
    root = Path.join(System.tmp_dir!(), "prehen_provider_store_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    assert :ok = CredentialStore.put(root, "openai", %{type: "api_key", api_key: "sk-test"})
    assert {:ok, credential} = CredentialStore.fetch(root, "openai")
    assert credential.type == "api_key"
    assert credential.api_key == "sk-test"
  end

  test "returns unavailable when credentials are missing" do
    root = Path.join(System.tmp_dir!(), "prehen_provider_store_empty_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    assert {:error, :not_found} = CredentialStore.fetch(root, "openai")
  end
end
```

```elixir
# test/prehen_web/controllers/provider_controller_test.exs
defmodule PrehenWeb.ProviderControllerTest do
  use PrehenWeb.ConnCase, async: true

  test "lists configured providers with credential status", %{conn: conn} do
    conn = get(conn, "/providers")

    assert %{"providers" => providers} = json_response(conn, 200)
    assert is_list(providers)
  end

  test "stores api key credentials", %{conn: conn} do
    conn =
      put(conn, "/providers/openai/credentials", %{
        "type" => "api_key",
        "api_key" => "sk-test"
      })

    assert %{"provider" => %{"name" => "openai", "status" => "configured"}} = json_response(conn, 200)
  end
end
```

- [x] **Step 2: Run the focused tests to confirm the provider control plane is missing**

Run:

```bash
mix test test/prehen/providers/credential_store_test.exs test/prehen_web/controllers/provider_controller_test.exs
```

Expected:

```text
FAIL
```

with undefined module errors for `CredentialStore` and missing `/providers` routes.

- [x] **Step 3: Implement the credential store and JSON provider APIs**

```elixir
# lib/prehen/providers/credential_store.ex
defmodule Prehen.Providers.CredentialStore do
  @moduledoc false

  def put(root, auth_ref, %{type: "api_key", api_key: api_key})
      when is_binary(root) and is_binary(auth_ref) and is_binary(api_key) and api_key != "" do
    path = credential_path(root, auth_ref)
    File.mkdir_p!(Path.dirname(path))
    File.write(path, Jason.encode!(%{type: "api_key", api_key: api_key}))
  end

  def fetch(root, auth_ref) when is_binary(root) and is_binary(auth_ref) do
    path = credential_path(root, auth_ref)

    with {:ok, body} <- File.read(path),
         {:ok, decoded} <- Jason.decode(body) do
      {:ok, Map.new(decoded, fn {key, value} -> {String.to_atom(key), value} end)}
    else
      {:error, :enoent} -> {:error, :not_found}
      {:error, %Jason.DecodeError{}} -> {:error, :invalid_credentials}
      {:error, reason} -> {:error, reason}
    end
  end

  def status(root, auth_ref) do
    case fetch(root, auth_ref) do
      {:ok, %{type: "api_key"}} -> :configured
      {:error, :not_found} -> :missing
      {:error, _} -> :invalid
    end
  end

  def ensure_root(root) do
    File.mkdir_p(Path.join(root, "providers"))
  end

  defp credential_path(root, auth_ref) do
    Path.join([root, "providers", auth_ref, "credentials.json"])
  end
end
```

```elixir
# lib/prehen_web/controllers/provider_controller.ex
defmodule PrehenWeb.ProviderController do
  use Phoenix.Controller, formats: [:json]

  alias Prehen.Config
  alias Prehen.LLM.Catalog
  alias Prehen.Providers.CredentialStore

  def index(conn, _params) do
    config = Config.load()
    {:ok, catalog} = Catalog.build(config)
    root = Prehen.Home.root()

    providers =
      catalog.providers
      |> Map.values()
      |> Enum.sort_by(& &1.name)
      |> Enum.map(fn provider ->
        %{
          name: provider.name,
          adapter: provider.adapter,
          base_url: provider.base_url,
          auth_ref: provider.auth_ref,
          status: CredentialStore.status(root, provider.auth_ref)
        }
      end)

    json(conn, %{providers: providers})
  end

  def put_credentials(conn, %{"provider" => provider_name, "type" => "api_key", "api_key" => api_key}) do
    config = Config.load()
    {:ok, catalog} = Catalog.build(config)
    {:ok, provider} = Catalog.fetch_provider(catalog, provider_name)
    :ok = CredentialStore.put(Prehen.Home.root(), provider.auth_ref, %{type: "api_key", api_key: api_key})

    json(conn, %{provider: %{name: provider.name, status: "configured"}})
  end
end
```

```elixir
# lib/prehen/application.ex
def start(_type, _args) do
  with :ok <- Prehen.Home.ensure_layout(),
       :ok <- Prehen.Providers.CredentialStore.ensure_root(Prehen.Home.root()) do
    ...
  end
end
```

```elixir
# lib/prehen_web/router.ex
scope "/", PrehenWeb do
  pipe_through(:api)

  get("/providers", ProviderController, :index)
  put("/providers/:provider/credentials", ProviderController, :put_credentials)
end
```

- [x] **Step 4: Run the focused tests and one existing controller smoke**

Run:

```bash
mix test test/prehen/providers/credential_store_test.exs test/prehen_web/controllers/provider_controller_test.exs test/prehen/config_test.exs
```

Expected:

```text
... 0 failures
```

- [x] **Step 5: Commit the provider control plane**

```bash
git add lib/prehen/providers/credential_store.ex lib/prehen_web/controllers/provider_controller.ex lib/prehen/application.ex lib/prehen_web/router.ex test/prehen/providers/credential_store_test.exs test/prehen_web/controllers/provider_controller_test.exs README.md
git commit -m "feat: add provider credential storage and status api"
```

## Task 3: Add route resolution and built-in fallback classification

**Files:**
- Create: `lib/prehen/llm/route_resolver.ex`
- Create: `lib/prehen/llm/fallback_policy.ex`
- Create: `test/prehen/llm/route_resolver_test.exs`
- Create: `test/prehen/llm/fallback_policy_test.exs`
- Modify: `lib/prehen/client/surface.ex`
- Modify: `test/prehen/client/surface_test.exs`

- [x] **Step 1: Write the failing resolver and fallback tests**

```elixir
# test/prehen/llm/route_resolver_test.exs
defmodule Prehen.LLM.RouteResolverTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.{Catalog, RouteResolver}

  setup do
    {:ok, catalog} =
      Catalog.build(%{
        providers: %{
          "openai" => %{"adapter" => "openai_compatible", "base_url" => "https://api.openai.com/v1", "auth_ref" => "openai"},
          "anthropic" => %{"adapter" => "openai_compatible", "base_url" => "https://example.invalid/anthropic", "auth_ref" => "anthropic"}
        },
        llm_routes: %{
          "coder_default" => %{
            "primary" => %{"provider" => "openai", "model" => "gpt-4.1-mini"},
            "fallbacks" => [%{"provider" => "anthropic", "model" => "claude-sonnet-4"}]
          }
        }
      })

    %{catalog: catalog}
  end

  test "resolves virtual model through llm_route", %{catalog: catalog} do
    assert {:ok, attempts} = RouteResolver.resolve(catalog, provider: "prehen", model: "coder_default")
    assert Enum.map(attempts, &{&1.provider, &1.model}) == [
             {"openai", "gpt-4.1-mini"},
             {"anthropic", "claude-sonnet-4"}
           ]
  end

  test "keeps explicit provider/model as a single attempt", %{catalog: catalog} do
    assert {:ok, attempts} = RouteResolver.resolve(catalog, provider: "openai", model: "gpt-4.1")
    assert Enum.map(attempts, &{&1.provider, &1.model}) == [{"openai", "gpt-4.1"}]
  end
end
```

```elixir
# test/prehen/llm/fallback_policy_test.exs
defmodule Prehen.LLM.FallbackPolicyTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.FallbackPolicy

  test "allows fallback for provider availability failures" do
    assert FallbackPolicy.retryable?({:upstream_http_error, 429})
    assert FallbackPolicy.retryable?(:timeout)
    assert FallbackPolicy.retryable?(:quota_exhausted)
    assert FallbackPolicy.retryable?(:auth_invalid)
  end

  test "does not allow fallback for request construction bugs" do
    refute FallbackPolicy.retryable?(:invalid_request)
    refute FallbackPolicy.retryable?(:tool_arguments_invalid)
    refute FallbackPolicy.retryable?(:content_policy_refusal)
  end
end
```

- [x] **Step 2: Run the focused tests to confirm the resolver layer is missing**

Run:

```bash
mix test test/prehen/llm/route_resolver_test.exs test/prehen/llm/fallback_policy_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Implement route resolution and fallback policy**

```elixir
# lib/prehen/llm/fallback_policy.ex
defmodule Prehen.LLM.FallbackPolicy do
  @moduledoc false

  def retryable?(:timeout), do: true
  def retryable?(:network_error), do: true
  def retryable?(:provider_unavailable), do: true
  def retryable?(:model_unavailable), do: true
  def retryable?(:quota_exhausted), do: true
  def retryable?(:auth_invalid), do: true
  def retryable?({:upstream_http_error, status}) when status in [408, 409, 425, 429, 500, 502, 503, 504], do: true
  def retryable?(_reason), do: false
end
```

```elixir
# lib/prehen/llm/route_resolver.ex
defmodule Prehen.LLM.RouteResolver do
  @moduledoc false

  alias Prehen.LLM.Catalog

  def resolve(%Catalog{} = catalog, provider: provider, model: model)
      when is_binary(provider) and is_binary(model) do
    cond do
      provider != "prehen" ->
        {:ok, [%{provider: provider, model: model, source: :explicit}]}

      match?({:ok, _route}, Catalog.fetch_route(catalog, model)) ->
        route_attempts(catalog, model)

      true ->
        {:error, :unknown_route}
    end
  end

  defp route_attempts(catalog, route_name) do
    {:ok, route} = Catalog.fetch_route(catalog, route_name)
    {:ok, [Map.put(route.primary, :source, {:route, route_name, :primary}) | Enum.map(route.fallbacks, &Map.put(&1, :source, {:route, route_name, :fallback}))]}
  end
end
```

```elixir
# lib/prehen/client/surface.ex
defp resolve_session_config(profile, config, opts) do
  session_config = Config.resolve_session_config!(config, opts)

  route =
    cond do
      session_config.provider == "prehen" -> session_config.model
      true -> nil
    end

  {:ok, %SessionConfig{session_config | llm_route: route}}
end
```

- [x] **Step 4: Run the focused tests plus one existing session-default test**

Run:

```bash
mix test test/prehen/llm/route_resolver_test.exs test/prehen/llm/fallback_policy_test.exs test/prehen/client/surface_test.exs
```

Expected:

```text
... 0 failures
```

- [x] **Step 5: Commit route resolution**

```bash
git add lib/prehen/llm/route_resolver.ex lib/prehen/llm/fallback_policy.ex lib/prehen/client/surface.ex test/prehen/llm/route_resolver_test.exs test/prehen/llm/fallback_policy_test.exs test/prehen/client/surface_test.exs
git commit -m "feat: add llm route resolution and fallback policy"
```

## Task 4: Add the local OpenAI-compatible Gateway and upstream adapter

**Files:**
- Create: `lib/prehen/providers/adapter.ex`
- Create: `lib/prehen/providers/adapters/req_llm.ex`
- Create: `lib/prehen/llm/gateway.ex`
- Create: `lib/prehen_web/controllers/llm_openai_controller.ex`
- Create: `test/prehen/llm/gateway_test.exs`
- Create: `test/prehen/integration/llm_openai_gateway_test.exs`
- Modify: `mix.exs`
- Modify: `lib/prehen_web/router.ex`

- [x] **Step 1: Write the failing Gateway and integration tests**

```elixir
# test/prehen/llm/gateway_test.exs
defmodule Prehen.LLM.GatewayTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.Gateway

  test "falls back to the second attempt when the first provider is rate limited" do
    adapter = fn
      %{provider: "openai"} -> {:error, {:upstream_http_error, 429}}
      %{provider: "anthropic"} -> {:ok, %{"id" => "chatcmpl_2", "choices" => [%{"message" => %{"role" => "assistant", "content" => "ok"}}]}}
    end

    attempts = [
      %{provider: "openai", model: "gpt-4.1-mini"},
      %{provider: "anthropic", model: "claude-sonnet-4"}
    ]

    assert {:ok, response, meta} = Gateway.dispatch(attempts, %{messages: [%{role: "user", content: "hi"}]}, adapter: adapter)
    assert get_in(response, ["choices", Access.at(0), "message", "content"]) == "ok"
    assert meta.attempt_index == 1
  end
end
```

```elixir
# test/prehen/integration/llm_openai_gateway_test.exs
defmodule Prehen.Integration.LLMOpenAIGatewayTest do
  use PrehenWeb.ConnCase, async: false

  setup do
    bypass = Bypass.open()
    %{bypass: bypass}
  end

  test "POST /compat/openai/v1/chat/completions proxies a route-backed request", %{conn: conn, bypass: bypass} do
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
end
```

- [x] **Step 2: Add the missing dependencies and run the new tests**

Update deps:

```elixir
# mix.exs
defp deps do
  [
    {:jason, "~> 1.4"},
    {:yaml_elixir, "~> 2.11"},
    {:req_llm, github: "agentjido/req_llm"},
    {:req, "~> 0.5"},
    {:phoenix, "~> 1.8"},
    {:phoenix_pubsub, "~> 2.2"},
    {:bandit, "~> 1.0"},
    {:cors_plug, "~> 3.0"},
    {:bypass, "~> 2.1", only: :test}
  ]
end
```

Run:

```bash
mix test test/prehen/llm/gateway_test.exs test/prehen/integration/llm_openai_gateway_test.exs
```

Expected:

```text
FAIL
```

- [x] **Step 3: Implement the adapter, gateway, and local edge**

```elixir
# lib/prehen/providers/adapter.ex
defmodule Prehen.Providers.Adapter do
  @callback chat_completion(provider :: map(), credential :: map(), payload :: map()) ::
              {:ok, map()} | {:error, term()}
end
```

```elixir
# lib/prehen/providers/adapters/req_llm.ex
defmodule Prehen.Providers.Adapters.ReqLLM do
  @moduledoc false

  @behaviour Prehen.Providers.Adapter

  @impl true
  def chat_completion(provider, credential, payload) do
    model = "#{provider.name}:#{payload["model"]}"

    opts = [
      api_key: credential.api_key,
      base_url: provider.base_url
    ]

    case ReqLLM.chat(model, payload["messages"], opts) do
      {:ok, response} ->
        {:ok, normalize_response(response)}

      {:error, reason} ->
        {:error, classify_req_llm_error(reason)}
    end
  end

  defp normalize_response(response), do: response

  defp classify_req_llm_error({:http_error, 401}), do: :auth_invalid
  defp classify_req_llm_error({:http_error, 403}), do: :auth_invalid
  defp classify_req_llm_error({:http_error, 404}), do: :model_unavailable
  defp classify_req_llm_error({:http_error, 429}), do: {:upstream_http_error, 429}
  defp classify_req_llm_error({:http_error, status}) when status >= 500, do: {:upstream_http_error, status}
  defp classify_req_llm_error(:timeout), do: :timeout
  defp classify_req_llm_error(:network_error), do: :network_error
  defp classify_req_llm_error(_reason), do: :invalid_request
end
```

```elixir
# lib/prehen/llm/gateway.ex
defmodule Prehen.LLM.Gateway do
  @moduledoc false

  alias Prehen.LLM.FallbackPolicy

  def dispatch(attempts, payload, opts \\ []) when is_list(attempts) do
    adapter = Keyword.fetch!(opts, :adapter)
    do_dispatch(attempts, payload, adapter, 0, [])
  end

  defp do_dispatch([attempt | rest], payload, adapter, index, errors) do
    case adapter.(attempt) do
      {:ok, response} ->
        {:ok, response, %{attempt_index: index, attempt: attempt, errors: Enum.reverse(errors)}}

      {:error, reason} ->
        if rest != [] and FallbackPolicy.retryable?(reason) do
          do_dispatch(rest, payload, adapter, index + 1, [{attempt, reason} | errors])
        else
          {:error, %{attempt: attempt, reason: reason, errors: Enum.reverse([{attempt, reason} | errors])}}
        end
    end
  end
end
```

```elixir
# lib/prehen_web/controllers/llm_openai_controller.ex
defmodule PrehenWeb.LLMOpenAIController do
  use Phoenix.Controller, formats: [:json]

  alias Prehen.Config
  alias Prehen.LLM.{Catalog, Gateway, RouteResolver}
  alias Prehen.Providers.CredentialStore
  alias Prehen.Providers.Adapters.ReqLLM

  action_fallback(PrehenWeb.FallbackController)

  def create_chat_completion(conn, %{"model" => model, "messages" => messages} = params) do
    config = Config.load()
    {:ok, catalog} = Catalog.build(config)
    {:ok, attempts} = RouteResolver.resolve(catalog, provider: "prehen", model: model)

    adapter = fn attempt ->
      {:ok, provider} = Catalog.fetch_provider(catalog, attempt.provider)
      {:ok, credential} = CredentialStore.fetch(Prehen.Home.root(), provider.auth_ref)

      ReqLLM.chat_completion(provider, credential, %{
        "model" => attempt.model,
        "messages" => messages,
        "stream" => Map.get(params, "stream", false)
      })
    end

    with {:ok, response, _meta} <- Gateway.dispatch(attempts, params, adapter: adapter) do
      json(conn, response)
    end
  end
end
```

```elixir
# lib/prehen_web/router.ex
scope "/llm/openai/v1", PrehenWeb do
  pipe_through(:api)

  post("/chat/completions", LLMOpenAIController, :create_chat_completion)
end
```

- [x] **Step 4: Run the focused tests and the controller path end to end**

Run:

```bash
mix test test/prehen/llm/gateway_test.exs test/prehen/integration/llm_openai_gateway_test.exs test/prehen_web/controllers/provider_controller_test.exs
```

Expected:

```text
... 0 failures
```

- [x] **Step 5: Commit the local Gateway vertical slice**

```bash
git add mix.exs lib/prehen/providers/adapter.ex lib/prehen/providers/adapters/req_llm.ex lib/prehen/llm/gateway.ex lib/prehen_web/controllers/llm_openai_controller.ex lib/prehen_web/router.ex test/prehen/llm/gateway_test.exs test/prehen/integration/llm_openai_gateway_test.exs
git commit -m "feat: add local openai-compatible llm gateway"
```

## Task 5: Finish the user-facing contract and docs

**Files:**
- Modify: `lib/prehen/client/surface.ex`
- Modify: `lib/prehen_web/controllers/session_controller.ex`
- Modify: `lib/prehen_web/controllers/agent_controller.ex`
- Modify: `test/prehen/client/surface_test.exs`
- Modify: `test/prehen/integration/platform_runtime_test.exs`
- Modify: `README.md`
- Modify: `docs/architecture/current-system.md`

- [x] **Step 1: Write the failing surface and integration tests for route-backed defaults**

```elixir
# test/prehen/client/surface_test.exs
test "create_session returns the selected profile even when the default model is virtual" do
  config = %{
    agent_profiles: [
      %Prehen.Agents.Profile{
        name: "coder",
        label: "Coder",
        implementation: "pi_coding_agent",
        default_llm: %{provider: "prehen", model: "coder_default"},
        prompt_profile: "coder_default",
        workspace_policy: %{mode: "scoped"}
      }
    ],
    agent_implementations: []
  }

  assert {:ok, %{agent: "coder", session_id: session_id}} =
           Prehen.Client.Surface.create_session(user_config: %{}, agent_profiles: config.agent_profiles, agent_implementations: config.agent_implementations)

  assert is_binary(session_id)
end
```

```elixir
# test/prehen/integration/platform_runtime_test.exs
test "session create payload accepts explicit provider/model override over a route-backed profile default", %{conn: conn} do
  conn =
    post(conn, "/sessions", %{
      "agent" => "coder",
      "provider" => "openai",
      "model" => "gpt-4.1-mini"
    })

  assert %{"agent" => "coder", "session_id" => session_id} = json_response(conn, 201)
  assert is_binary(session_id)
end
```

- [x] **Step 2: Run the focused tests and confirm the user-facing contract is incomplete**

Run:

```bash
mix test test/prehen/client/surface_test.exs test/prehen/integration/platform_runtime_test.exs
```

Expected:

```text
FAIL
```

until route-backed defaults and explicit override handling are reflected consistently.

- [x] **Step 3: Normalize the surface contract and update the docs**

```elixir
# lib/prehen/client/surface.ex
defp resolve_profile_snapshot(config, opts) do
  with {:ok, live_profile} <- Router.select_agent(opts) do
    {:ok,
     %Profile{
       live_profile
       | default_provider: live_profile.default_provider || get_in(live_profile.default_llm || %{}, [:provider]),
         default_model: live_profile.default_model || get_in(live_profile.default_llm || %{}, [:model])
     }}
  end
end
```

```elixir
# lib/prehen_web/controllers/session_controller.ex
defp build_session_opts(params) do
  []
  |> put_optional(params, "agent", :agent)
  |> put_optional(params, "provider", :provider)
  |> put_optional(params, "model", :model)
end
```

```markdown
# README.md
## Providers and LLM Routes

Prehen reads provider and route config from `~/.prehen/config.yaml`.

Example:

```yaml
providers:
  openai:
    adapter: openai_compatible
    base_url: http://localhost:4000/llm/openai/v1
    auth_ref: openai

llm_routes:
  coder_default:
    primary:
      provider: openai
      model: gpt-4.1-mini

profiles:
  - id: coder
    label: Coder
    runtime: pi
    default_llm:
      provider: prehen
      model: coder_default
```

Use `GET /providers` to inspect provider status and `PUT /providers/:provider/credentials` to set API keys.
```

- [x] **Step 4: Run the relevant tests plus a format pass**

Run:

```bash
mix test test/prehen/client/surface_test.exs test/prehen/integration/platform_runtime_test.exs test/prehen/config_test.exs
mix format
mix test
```

Expected:

```text
All targeted tests PASS
All project tests PASS
```

- [x] **Step 5: Commit the user-facing contract cleanup**

```bash
git add lib/prehen/client/surface.ex lib/prehen_web/controllers/session_controller.ex lib/prehen_web/controllers/agent_controller.ex test/prehen/client/surface_test.exs test/prehen/integration/platform_runtime_test.exs README.md docs/architecture/current-system.md
git commit -m "docs: expose provider and llm gateway operator contract"
```

## Self-Review

### Spec coverage

- `providers` config: Task 1
- `llm_routes` config: Task 1
- `default_llm` and virtual model defaults: Task 1 and Task 5
- local credential ownership under `~/.prehen/providers`: Task 2
- provider status and login surface in Prehen Web: Task 2
- built-in fallback policy: Task 3
- local OpenAI-compatible Gateway edge: Task 4
- explicit provider/model override behavior: Task 3 and Task 5

No approved phase-1 requirement from the spec is left without a task in this plan.

### Placeholder scan

- No `TBD`, `TODO`, or similar placeholder markers remain.
- Each code-changing step includes concrete code snippets.
- Each validation step includes concrete commands and expected outcomes.

### Type consistency

- `default_llm` is consistently a map with `provider` and `model`.
- `llm_route` is stored on `SessionConfig`.
- Virtual-model resolution always goes through `RouteResolver.resolve/2`.
- Provider adapters are always selected from `Catalog.fetch_provider/2`.

## Follow-Up Boundary

This plan intentionally stops before `PiCodingAgent` consumes the local Gateway directly.

Once this slice is merged and stable, write a separate implementation plan for:

- translating `provider=prehen`, `model=<route_key>` into `pi` runtime launch settings
- wiring streaming behavior from the local OpenAI-compatible edge into `PiCodingAgent`
- adding runtime smoke tests that prove `pi` can use the local Gateway end to end
