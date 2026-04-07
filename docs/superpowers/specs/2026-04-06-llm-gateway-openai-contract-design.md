# Prehen OpenAI-Compatible LLM Gateway Contract Design

Date: 2026-04-06
Status: Implemented for the current MVP compatibility contract and later extended with OpenAI Responses support
Builds on:
- `docs/superpowers/specs/2026-04-06-provider-auth-and-llm-gateway-design.md`

Implementation note:
- the namespaced model-ref contract and Gateway-owned resolution described here have landed
- the current compatibility surface now includes both `POST /compat/openai/v1/chat/completions` and `POST /compat/openai/v1/responses`
- agents should prefer the Responses-compatible path when they need the newer OpenAI interaction model; chat completions remains available as a compatibility surface

## 1. Summary

Prehen should expose OpenAI-compatible LLM Gateway entrypoints for the MVP:

- `POST /compat/openai/v1/chat/completions`
- `POST /compat/openai/v1/responses`

This entrypoint remains OpenAI-compatible at the HTTP layer, but the `model` field follows a Prehen-owned contract:

- direct model: `<provider>/<model>`
- route model: `prehen/<route_name>`

Examples:

- `openai/gpt-4.1-mini`
- `moonshot/kimi-k2`
- `prehen/coder_default`

The gateway must reject bare model ids such as `gpt-4.1-mini` and bare route names such as `coder_default`.

This keeps one consistent rule across agent runtimes and Prehen:

- a caller always specifies one `model` string
- the `model` string fully expresses whether the call is direct or route-backed
- Prehen owns provider resolution, credential lookup, and fallback

## 2. Goals

### 2.1 Goals

- keep the external LLM Gateway surface OpenAI-compatible
- remove the need for separate provider override paths
- unify agent-to-Prehen and client-to-Prehen model addressing
- make direct model calls and route-backed calls use one syntax
- keep fallback available only for route-backed requests
- make the contract strict in MVP rather than carrying compatibility shims

### 2.2 Non-Goals

- exposing a Prehen-native LLM API in this phase
- accepting legacy bare model ids in this phase
- keeping `/llm/openai/v1/providers/:provider/chat/completions`
- adding Anthropic-compatible endpoints in this phase
- supporting explicit provider override outside the `model` namespace

## 3. External API Contract

### 3.1 Endpoint

The canonical MVP OpenAI-compatible endpoints are:

- `POST /compat/openai/v1/chat/completions`
- `POST /compat/openai/v1/responses`

The old path:

- `POST /llm/openai/v1/providers/:provider/chat/completions`

should be removed rather than deprecated for MVP, because the new contract does not need it.

The older non-namespaced path:

- `POST /llm/openai/v1/chat/completions`

should also be removed once callers are updated, so the compatibility surface has one canonical home.

The compatibility-family rule is:

- `/compat/openai/v1/chat/completions` for Chat Completions-compatible callers
- `/compat/openai/v1/responses` for Responses-compatible callers

### 3.2 Request Shape

The request stays OpenAI-compatible, but `model` must use one of these forms:

1. direct upstream target

```json
{
  "model": "openai/gpt-4.1-mini",
  "messages": [
    {"role": "user", "content": "hello"}
  ]
}
```

2. route-backed target

```json
{
  "model": "prehen/coder_default",
  "messages": [
    {"role": "user", "content": "hello"}
  ]
}
```

Invalid examples:

- `gpt-4.1-mini`
- `coder_default`
- `openai/`
- `/gpt-4.1-mini`
- `prehen/`

### 3.3 Response Shape

Success responses remain OpenAI-compatible payloads for the selected endpoint:

- chat completions responses for `POST /compat/openai/v1/chat/completions`
- responses API payloads and SSE events for `POST /compat/openai/v1/responses`

Important clarification:

- OpenAI-compatible does not mean raw upstream passthrough
- Prehen is allowed to decode upstream provider responses and re-encode them into OpenAI-compatible responses
- this is required so the same compatibility endpoints can serve `openai_compatible`, `github_copilot`, and future non-OpenAI providers through one stable contract

Failure responses remain JSON errors, but Prehen should map its internal failure reasons into stable HTTP semantics:

- `400` for malformed request payloads or malformed model refs
- `404` for unknown routes or unknown providers
- `424` for missing local provider credentials
- `502` for upstream provider failures

## 4. Model Reference Semantics

### 4.1 Direct Model Refs

`<provider>/<model>` means:

- do not perform route lookup
- do not perform fallback
- require that the named provider exists in Prehen config
- require that credentials exist for that provider's `auth_ref`

This is an explicit call. If it fails, it fails directly.

### 4.2 Route Model Refs

`prehen/<route_name>` means:

- resolve `<route_name>` from `llm_routes`
- expand the route into ordered attempts
- perform fallback only within that ordered attempt list

This is the only path that may use fallback in the MVP.

### 4.3 Strict Parsing

The parser should convert the incoming `model` string into exactly one of:

- `{:provider_model, provider, model}`
- `{:route, route_name}`

Everything else is invalid.

This should live in a small dedicated module such as `Prehen.LLM.ModelRef`, not inside the controller.

## 5. Internal Responsibility Split

### 5.1 Compatibility Controller

`PrehenWeb.LLMOpenAIController` should only:

- validate that request body shape is minimally acceptable
- decode OpenAI-compatible request payload into the internal chat request shape
- call the Gateway with that normalized request
- encode the returned normalized success or error response back into OpenAI-compatible JSON or SSE

It should not:

- parse model refs itself
- resolve routes itself
- fetch provider credentials itself
- implement fallback itself

### 5.2 Gateway

`Prehen.LLM.Gateway` should become the true runtime entrypoint for chat completion dispatch.

Its responsibilities:

1. parse the model ref
2. resolve ordered attempts
3. fetch provider config and credentials
4. invoke the provider adapter through the shared execution backend
5. apply fallback policy when the request is route-backed
6. return normalized result metadata plus enough response data for the OpenAI encoder

Recommended entrypoint:

```elixir
Gateway.chat_completion(config, payload, adapter: adapter_override)
```

Return shape:

```elixir
{:ok, normalized_response, meta}
{:error, reason}
```

Recommended `meta` fields:

- `model_ref`
- `attempts`
- `selected_attempt`
- `fallback_count`
- `errors`

### 5.3 Provider Adapter

The adapter remains responsible only for upstream invocation through `req_llm`.

It should receive a concrete provider config, credential material, and concrete model id.

It should not know about:

- route names
- `prehen/...` model refs
- fallback policy

It should normalize provider-specific configuration into the shape needed by `req_llm`, for example:

- `openai_compatible` with `base_url`
- `github_copilot` with its auth and provider-specific options
- future adapters for Anthropic-compatible or other providers

The important rule is:

- all provider adapters use one execution path
- that execution path is `req_llm`
- OpenAI-compatible HTTP is only the external client surface, not the upstream transport contract

## 6. Failure Semantics

Recommended internal reasons:

- `:invalid_request`
- `:invalid_model_ref`
- `:unknown_route`
- `:unknown_provider`
- `:missing_credentials`
- `:provider_unavailable`
- `:upstream_error`

Fallback policy for MVP:

- allowed only for route-backed requests
- allowed only when the failure is retryable, such as `:provider_unavailable`
- not allowed for direct `<provider>/<model>` requests
- not allowed for request-shape or configuration errors

This preserves a simple rule:

- route requests may fall back
- direct requests never silently change provider or model

## 7. Testing Strategy

The LLM Gateway should be validated through a small, strict test pyramid.

### 7.1 Model Ref Unit Tests

Add focused tests for parsing:

- `openai/gpt-4.1-mini` parses as direct provider/model
- `prehen/coder_default` parses as route
- bare or malformed model refs fail with `:invalid_model_ref`

This locks down the new MVP contract.

### 7.2 Gateway Unit Tests

Add pure Gateway tests that inject a fake adapter and verify:

- route request succeeds on primary attempt
- route request falls back when primary is retryable
- route request stops on terminal error
- direct request succeeds without fallback
- direct request with unknown provider fails
- route request with unknown route fails
- request with missing credentials fails

This is the main proof that the Gateway works.

### 7.3 OpenAI-Compatible Integration Tests

Keep a small number of `Bypass`-backed integration tests for:

- `POST /compat/openai/v1/chat/completions` with `model=prehen/coder_default`
- `POST /compat/openai/v1/chat/completions` with `model=openai/gpt-4.1-mini`
- malformed bare `model` returning `400`
- route fallback across two upstream attempts
- response encoding preserving OpenAI-compatible fields expected by clients
- streaming requests encoded back as OpenAI-compatible SSE

These tests prove the full HTTP edge is working without over-testing controller internals.

### 7.4 Pi Smoke Coverage

Keep one smoke path proving the Pi wrapper ultimately calls the canonical OpenAI-compatible endpoint and uses namespaced `model` refs.

## 8. Migration Impact

The existing LLM Gateway work should be adjusted in these ways:

- remove provider override HTTP paths
- move route resolution and credential lookup out of the controller and into the Gateway
- move request and response protocol bridging into a dedicated OpenAI compatibility layer
- make provider execution uniformly flow through `req_llm`, including `openai_compatible` providers
- update Pi launch integration to use only the canonical OpenAI-compatible endpoint
- update tests to use namespaced model refs

The old `provider=prehen`, `model=<route_name>` runtime contract should be considered transitional. The target contract is a single model ref string:

- direct: `<provider>/<model>`
- routed: `prehen/<route_name>`

## 9. Decision

For the MVP, Prehen exposes one canonical OpenAI-compatible chat completions endpoint and requires namespaced model refs.

This is intentionally strict:

- one endpoint
- one `model` field
- one parsing rule
- no provider override path
- no bare model compatibility

That strictness is the point. It makes the Gateway easier to reason about, easier to test, and easier to extend later with additional compatibility surfaces such as Anthropic-compatible APIs.
