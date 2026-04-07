# Prehen Provider Auth And LLM Gateway Design

Date: 2026-04-06
Status: Partially implemented; HTTP contract details were later tightened by the OpenAI-compatible contract design
Builds on:
- `docs/superpowers/specs/2026-04-02-profile-runtime-environment-design.md`
- `docs/superpowers/specs/2026-04-02-pi-native-wrapper-design.md`
- `docs/superpowers/specs/2026-04-04-agent-exec-resource-architecture-design.md`

Superseded in part by:
- `docs/superpowers/specs/2026-04-06-llm-gateway-openai-contract-design.md`

Implementation note:
- provider config, credential storage, route resolution, and gateway orchestration from this design have substantially landed
- the HTTP edge contract in this document should be read together with the later OpenAI-compatible contract design, which defines the canonical compatibility endpoints and model-ref format

## 1. Summary

Prehen should become the local authority for provider authentication and model routing.

In this design:

- Prehen owns provider credentials and provider auth lifecycle
- Prehen provides a local LLM Gateway to agent runtimes
- agent runtimes do not log in to providers directly
- profile defaults no longer point only to one fixed provider and one fixed model
- Prehen introduces `llm_routes` as reusable routing policies
- an `llm_route` key can be exposed to agent runtimes as a virtual model name
- fallback behavior is decided by Prehen Gateway, not by the agent runtime

This keeps one clean platform rule:

- Prehen is the auth owner and routing authority
- agent runtimes consume model capability through a stable gateway contract

Current contract note:
- this document defines the control-plane ownership split and config model
- the canonical runtime-facing HTTP compatibility contract now lives in `2026-04-06-llm-gateway-openai-contract-design.md`

## 2. Goals

### 2.1 Goals

- move provider login ownership from agent runtimes into Prehen
- let users complete provider login from Prehen Web rather than through agent CLI flows
- define a reusable `providers` and `llm_routes` config model
- support primary model plus ordered fallback models
- keep agent and Prehen interaction explicit through `provider` and `model`
- allow `model` to be either a real model id or a virtual model backed by an `llm_route`
- define a local LLM Gateway path that can serve current and future agent runtimes
- keep phase 1 simple by hard-coding fallback trigger policy inside Gateway

### 2.2 Non-Goals

- building user accounts or multi-tenant credential ownership in this phase
- implementing every future provider surface in this phase
- exposing user-configurable fallback trigger rules in this phase
- requiring agents to understand provider-specific auth protocols
- replacing `pi` as the current runtime in this phase

## 3. Core Decisions

### 3.1 Prehen Owns Provider Credentials

Provider credentials belong to the local Prehen instance.

They are stored under:

- `~/.prehen/providers/<provider_or_auth_ref>/`

The local Prehen node is the credential owner for this phase.

Profiles may reference providers and routes, but profiles do not contain credential material.

### 3.2 Agent Runtimes Never Perform Provider Login

Provider login is not a runtime concern.

Agent runtimes:

- do not initiate provider OAuth or API-key setup
- do not persist provider auth state as their own source of truth
- do not decide fallback routing rules

Agent runtimes only request model capability.

### 3.3 Prehen Is The Routing Authority

Prehen Gateway resolves:

- which provider and model should be attempted first
- which fallback attempts are allowed
- when fallback is permitted

This routing decision happens in Gateway, not in the runtime wrapper and not in the agent executable.

### 3.4 `llm_route` Keys Are Virtual Models

Prehen may expose an `llm_route` key as a virtual model name to the runtime.

That means:

- if the runtime passes a real model id, Prehen treats it as an explicit model override
- if the runtime passes a virtual model name that matches an `llm_route` key, Prehen resolves it through route policy

This lets agent runtimes continue interacting through `provider` and `model` without learning a separate route protocol.

## 4. Responsibility Split

### 4.1 Prehen

Prehen owns:

- provider auth lifecycle
- credential persistence
- provider health and auth status checks
- route resolution
- fallback decisions
- local LLM Gateway API
- profile default LLM resolution
- audit and observability for model attempts

### 4.2 Agent Runtime

The agent runtime owns:

- conversation orchestration
- tool use decisions
- prompt execution
- response handling

The runtime does not own:

- provider credentials
- provider auth flows
- fallback policy
- route resolution policy

### 4.3 Wrapper Layer

The wrapper remains a translation layer between Prehen session state and one concrete runtime.

It may:

- pass resolved provider and model values
- pass a virtual model when using route-backed defaults
- pass Gateway connection metadata

It should not become the home of provider auth logic.

## 5. Provider Auth Lifecycle

### 5.1 Local Credential Store

The local Prehen root contains provider auth state:

- `~/.prehen/providers/`

Illustrative layout:

- `~/.prehen/providers/openai/credentials.json`
- `~/.prehen/providers/anthropic/credentials.json`
- `~/.prehen/providers/github-copilot/credentials.json`

The exact on-disk schema may vary by provider adapter, but it must be owned by Prehen.

### 5.2 Auth Flow Shape

Prehen Web is the operator-facing auth surface.

Supported auth families may include:

- API key submission
- OAuth redirect flows
- device-code or browser-code style flows

Prehen should normalize these provider differences into one lifecycle:

1. start auth attempt
2. collect required user interaction
3. exchange or validate provider credentials
4. persist credential state under `~/.prehen/providers/...`
5. report provider status back to the UI

### 5.3 Provider Adapter Contract

Each provider adapter should conceptually support:

- `start_auth`
- `complete_auth`
- `status`
- `refresh`

`revoke` may be added later, but is not required for the first design phase.

This contract belongs to Prehen provider adapters, not to agent runtimes.

## 6. LLM Gateway Model

### 6.1 Internal And External Contracts

Prehen should separate its internal LLM contract from its external compatibility surfaces.

Recommended rule:

- internal execution contract is Prehen-native
- external phase-1 compatibility surface is OpenAI-compatible HTTP
- all provider execution flows go through one Prehen-owned bridge onto `req_llm`

This avoids hard-binding the core gateway state machine to one third-party API shape while still keeping provider execution unified.

### 6.2 Internal Gateway Concepts

The internal Gateway should reason about:

- route
- provider
- model
- messages
- tools
- stream mode
- usage
- finish reason
- failure classification
- attempt index
- provider adapter options

This contract is the stable control-plane boundary inside Prehen.

### 6.2.1 Bridge Rule

Prehen should not treat OpenAI-compatible HTTP as a raw upstream proxy contract.

Instead:

- callers speak OpenAI-compatible HTTP to Prehen
- Prehen decodes that request into an internal LLM request
- Prehen resolves route, provider, credentials, and fallback
- Prehen executes the chosen provider through `req_llm`
- Prehen encodes the normalized result back into OpenAI-compatible JSON or SSE

This same bridge rule applies to:

- `openai_compatible` providers
- `github_copilot` style providers
- future provider adapters

The external protocol stays stable even when the upstream provider protocol differs.

### 6.3 Runtime-Facing Usage

The runtime still interacts through `provider` and `model`.

The allowed runtime patterns are:

- `provider=<real_provider>`, `model=<real_model>`
  Prehen treats this as an explicit override request.
- `provider=prehen`, `model=<llm_route_key>`
  Prehen treats this as a virtual model routed through `llm_routes`.

Profile defaults should prefer the route-backed form so that fallback remains available by default.

### 6.4 Session Resolution Rule

Gateway resolves model usage in this order:

1. if the session explicitly provides a real provider and real model, use that as an override
2. otherwise, if the session model matches an `llm_route` key, resolve that route
3. otherwise, use the profile default route-backed model

This keeps the control surface simple:

- profile decides the default
- session may override explicitly
- Gateway decides concrete attempts

## 7. Configuration Model

### 7.1 Providers

`providers` define how Prehen reaches a model provider.

Illustrative shape:

```yaml
providers:
  github-copilot:
    adapter: github_copilot
    auth_ref: github-copilot

  openai:
    adapter: openai_compatible
    base_url: https://api.openai.com/v1
    auth_ref: openai

  anthropic:
    adapter: anthropic_compatible
    base_url: https://api.anthropic.com
    auth_ref: anthropic
```

Provider config references credential storage indirectly through `auth_ref`.

Secrets must not live inline in the main config file.

`adapter` names represent provider execution adapters, not external HTTP edge shapes.

That means:

- the caller-facing edge remains OpenAI-compatible
- the provider adapter may still be `github_copilot`, `openai_compatible`, `anthropic_compatible`, or another adapter
- all of them are executed through the same Prehen -> `req_llm` bridge path

### 7.2 LLM Routes

`llm_routes` define reusable ordered routing policy.

Illustrative shape:

```yaml
llm_routes:
  coder_default:
    primary:
      provider: github-copilot
      model: gpt-5.4-mini
    fallbacks:
      - provider: openai
        model: gpt-4.1-mini
      - provider: anthropic
        model: claude-sonnet-4
```

For this phase, route policy is intentionally simple:

- one primary attempt
- zero or more ordered fallback attempts

No user-facing route trigger customization is introduced in this phase.

### 7.3 Profiles

Profiles remain the user-facing agent choice.

Profiles should no longer encode complex provider failover directly.

Recommended default LLM shape:

```yaml
profiles:
  coder:
    runtime: pi
    label: Coder
    default_llm:
      provider: prehen
      model: coder_default
    prompt_profile: coder_default
    workspace:
      policy:
        mode: scoped
```

This means:

- the profile default provider is the local Prehen Gateway
- the profile default model is the virtual model `coder_default`
- the virtual model resolves to a concrete provider/model attempt list through `llm_routes`

### 7.4 Why `default_provider/default_model` Is Not Enough

The older `default_provider/default_model` shape cannot express:

- multiple fallback models
- cross-provider fallback
- route reuse across profiles

This design therefore introduces `default_llm` plus `llm_routes` as the preferred long-term config contract.

## 8. Fallback Policy

### 8.1 Fixed Gateway Policy In Phase 1

Phase 1 keeps fallback trigger rules inside Gateway code.

They are not user-editable config.

This is intentional because user-configurable failure classification would add operator complexity before the core Gateway path is stable.

### 8.2 Failures That May Trigger Fallback

Fallback is allowed for failures such as:

- timeout
- network failure
- provider unavailable
- model unavailable
- upstream 5xx
- rate limiting
- quota exhaustion
- invalid or revoked auth

### 8.3 Failures That Must Not Trigger Fallback

Fallback should not be used for failures such as:

- prompt construction errors
- tool argument errors
- invalid schema or request-shape errors
- safety or policy refusal that should be surfaced directly

This keeps fallback focused on provider or model availability rather than masking request bugs.

## 9. Phase Delivery

### 9.1 Phase 1: Config And Control Plane

Phase 1 introduces:

- `providers` config
- `llm_routes` config
- route-backed profile defaults
- Prehen-owned provider auth storage
- Prehen Web provider login and status UI
- Gateway route resolution with fixed fallback rules

The current runtime may still receive resolved provider/model values through the existing wrapper path.

### 9.2 Phase 2: Local LLM Gateway API

Phase 2 introduces:

- OpenAI-compatible local Gateway API from Prehen to runtimes
- route-backed virtual model usage through `provider=prehen`
- explicit real provider/model overrides through the same Gateway
- request and response bridge logic between OpenAI-compatible HTTP and normalized `req_llm` execution

This phase makes Gateway a formal runtime dependency rather than only an internal resolver.

### 9.3 Phase 3: Runtime Simplification

Phase 3 removes remaining assumptions that agent runtimes own provider auth state.

At that point:

- runtimes rely on Prehen for provider access
- provider auth lifecycle is fully centralized in Prehen
- wrappers only translate runtime launch and session metadata

## 10. Compatibility Notes

### 10.1 Relationship To Existing Profile Runtime Spec

This design refines the provider/model parts of:

- `docs/superpowers/specs/2026-04-02-profile-runtime-environment-design.md`

Specifically:

- `default_provider/default_model` should be treated as a transitional shape
- `default_llm` plus `llm_routes` is the intended long-term config contract

### 10.2 Support Check Implication

Provider login state should remain separate from runtime support checks.

Support checks validate:

- runtime executable availability
- protocol compatibility
- wrapper launch contract

They should not require active provider login to decide whether a profile is structurally supported.

## 11. Final Design Rule

Prehen is the local provider auth owner and LLM Gateway.

Agent runtimes use model capability through explicit `provider` and `model` values, where `model` may be either:

- a concrete provider model id
- a Prehen virtual model backed by an `llm_route`

Fallback behavior remains a Gateway responsibility.
