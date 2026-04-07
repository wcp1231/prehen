# Prehen HTTP Route Topology Design

Date: 2026-04-08
Status: Proposed
Builds on:
- `docs/superpowers/specs/2026-03-28-web-inbox-gateway-design.md`
- `docs/superpowers/specs/2026-04-04-agent-vfs-mcp-design.md`
- `docs/superpowers/specs/2026-04-06-llm-gateway-openai-contract-design.md`
- `docs/superpowers/specs/2026-04-06-provider-auth-and-llm-gateway-design.md`

## 1. Summary

Prehen should replace its current mixed HTTP layout with a single explicit route topology that separates:

- product UI
- product UI API
- realtime socket transport
- LLM gateway protocol endpoints
- MCP protocol endpoints
- provider auth browser flows
- operational endpoints

The new topology should be introduced as a hard cut.

Prehen should not preserve the current `inbox`, `frontend`, flat session routes, or `compat/openai` paths for backward compatibility.

The target shape is:

- `/` redirects to `/app`
- `/app` serves the browser UI shell
- `/app/assets/*` serves packaged frontend assets
- `/api/*` serves product API endpoints used by the frontend and other product clients
- `/socket` remains the Phoenix realtime endpoint
- `/llm/openai/v1/*` serves the OpenAI-compatible LLM gateway
- `/mcp/v1` serves the MCP HTTP endpoint
- `/auth/providers/:provider/*` serves OAuth and provider-auth browser flows
- `/healthz` and `/version` provide operational metadata

## 2. Problem Statement

The current route layout has drifted into multiple inconsistent styles:

- UI page entrypoint lives at `/inbox`
- packaged assets live at `/frontend/*`
- frontend code expects `/api/*`
- product APIs are actually split across `/sessions`, `/agents`, `/providers`, and `/inbox/sessions`
- OpenAI-compatible LLM endpoints live under `/compat/openai/v1/*`
- MCP lives at `/mcp`

This creates four practical problems:

1. frontend development assumptions do not match Gateway routing
2. product API boundaries are unclear because there are multiple overlapping session surfaces
3. protocol endpoints do not follow one naming system
4. future provider OAuth callback routes do not yet have an explicit namespace

## 3. Goals

### 3.1 Goals

- define one stable external route tree for Prehen
- separate UI routes from product API routes
- separate product API routes from protocol compatibility routes
- reserve explicit space for OAuth browser callbacks and related auth flows
- make the frontend dev proxy and packaged runtime use the same route assumptions
- remove duplicate session route families
- keep room for future protocol versioning

### 3.2 Non-Goals

- preserving backward compatibility with existing routes
- redesigning the internal Gateway domain model
- changing Phoenix socket topic names
- defining full OAuth provider behavior in this document
- defining MCP auth semantics in this document

## 4. Route Categories

Prehen should treat its external HTTP surface as seven categories plus one operational category.

### 4.1 Root Entry

- `/`

Purpose:

- human-friendly root entrypoint
- stable place to redirect browsers to the primary UI

Behavior:

- `GET /` should redirect to `/app`

### 4.2 UI Pages

- `/app`

Purpose:

- browser-facing UI shell
- root mount point for the packaged React application

### 4.3 UI Static Assets

- `/app/assets/*`

Purpose:

- packaged JS, CSS, manifest-backed static assets used by the UI shell

This keeps UI resources under the same product namespace as the UI page instead of using a separate top-level `/frontend/*` tree.

### 4.4 Product API

- `/api/*`

Purpose:

- first-party product APIs used by the Prehen frontend
- reusable product APIs that may later also be called by CLI, desktop, or automation clients

This namespace should not be used for LLM protocol compatibility or MCP.

### 4.5 Realtime Socket Transport

- `/socket`

Purpose:

- Phoenix WebSocket transport used by the browser client

This should remain a separate protocol endpoint rather than being nested under `/api/*`.

### 4.6 LLM Gateway Protocol

- `/llm/openai/v1/*`

Purpose:

- OpenAI-compatible compatibility surface exposed by the Prehen LLM gateway

This namespace makes the route purpose explicit:

- `llm` identifies the product capability family
- `openai` identifies the protocol dialect
- `v1` preserves room for future protocol versions

### 4.7 MCP Protocol

- `/mcp/v1`

Purpose:

- MCP HTTP entrypoint exposed by Prehen

Using `/v1` now avoids painting the project into an unversioned corner later.

### 4.8 Provider Auth Flows

- `/auth/providers/:provider/start`
- `/auth/providers/:provider/callback`
- `/auth/providers/:provider/status`
- `/auth/providers/:provider/disconnect`

Purpose:

- browser redirects for OAuth and similar auth flows
- provider auth state polling
- credential/session disconnect actions

This keeps auth as the primary route concept and the provider name as a scoped resource.

### 4.9 Operational Endpoints

- `/healthz`
- `/version`

Purpose:

- deployment smoke checks
- launcher or desktop shell integration
- CI and packaging validation
- runtime version inspection

## 5. Final Route Tree

The target route tree should be:

```text
/
  -> redirect to /app

/app
/app/assets/*

/api/agents
/api/providers
/api/providers/:provider/credentials
/api/sessions
/api/sessions/:id
/api/sessions/:id/messages
/api/sessions/:id/history

/llm/openai/v1/chat/completions
/llm/openai/v1/responses

/mcp/v1

/auth/providers/:provider/start
/auth/providers/:provider/callback
/auth/providers/:provider/status
/auth/providers/:provider/disconnect

/socket
/healthz
/version
```

## 6. Current-To-Target Mapping

The current routes should be replaced as follows:

### 6.1 UI And Assets

- `/inbox` -> `/app`
- `/frontend/*` -> `/app/assets/*`

### 6.2 Product API

- `/agents` -> `/api/agents`
- `/providers` -> `/api/providers`
- `/providers/:provider/credentials` -> `/api/providers/:provider/credentials`

### 6.3 Sessions

The current system exposes overlapping session routes:

- `/sessions`
- `/sessions/:id/messages`
- `/inbox/sessions`
- `/inbox/sessions/:id`
- `/inbox/sessions/:id/history`

These should be collapsed into one product API family:

- `POST /api/sessions`
- `GET /api/sessions`
- `GET /api/sessions/:id`
- `DELETE /api/sessions/:id`
- `POST /api/sessions/:id/messages`
- `GET /api/sessions/:id/history`

The frontend should only know about this single route family.

### 6.4 LLM Gateway

- `/compat/openai/v1/chat/completions` -> `/llm/openai/v1/chat/completions`
- `/compat/openai/v1/responses` -> `/llm/openai/v1/responses`

### 6.5 MCP

- `/mcp` -> `/mcp/v1`

## 7. Hard-Cut Migration Strategy

This design intentionally requires a one-shot breaking change.

Prehen should not preserve old routes as aliases or compatibility shims.

The implementation should update all affected code in one change set:

- Phoenix router definitions
- controller tests
- frontend API client paths
- frontend dev proxy rules
- packaged frontend asset path generation
- README and manual validation commands
- any integration or smoke tests that reference current paths

The following old paths should be removed entirely:

- `/inbox`
- `/frontend/*`
- flat `/agents`
- flat `/providers`
- flat `/sessions`
- `/inbox/sessions/*`
- `/compat/openai/v1/*`
- `/mcp`

## 8. Frontend Implications

### 8.1 Frontend Runtime Assumptions

The frontend should assume:

- browser entrypoint is `/app`
- API base is `/api`
- realtime socket stays at `/socket`

### 8.2 Vite Dev Proxy

The Vite dev server should proxy all first-party Gateway route families used during frontend development:

- `/api`
- `/llm`
- `/mcp`
- `/auth`
- `/socket`

This keeps dev-time behavior aligned with packaged runtime behavior.

### 8.3 Packaged Asset References

The manifest-backed asset renderer should emit URLs under `/app/assets/*`, not `/frontend/*`.

## 9. API Semantics Guidance

### 9.1 Product API

`/api/*` should be reserved for product-facing resource operations such as:

- sessions
- agents
- providers
- provider credential management

### 9.2 Protocol API

Protocol endpoints should stay outside `/api/*`:

- `/llm/openai/v1/*`
- `/mcp/v1`

This avoids conflating Prehen's product API with externally consumed protocol compatibility surfaces.

### 9.3 Auth Flows

Provider auth browser routes should stay outside `/api/*` as well, because callback and redirect flows are browser-facing control paths rather than ordinary resource CRUD APIs.

## 10. Testing And Verification

The implementation should verify at least the following:

- `GET /` redirects to `/app`
- `GET /app` returns the packaged UI shell
- packaged asset tags point to `/app/assets/*`
- frontend API calls succeed through `/api/*`
- old paths return `404`
- LLM gateway requests succeed only through `/llm/openai/v1/*`
- MCP requests succeed only through `/mcp/v1`
- Vite dev proxy forwards `/api`, `/llm`, `/mcp`, `/auth`, and `/socket`
- manual validation and README examples use the new path tree

## 11. Design Rationale

This route topology is recommended because it is explicit in the places where Prehen has different consumers:

- humans load `/app`
- product clients use `/api/*`
- browser realtime transport uses `/socket`
- LLM-compatible clients use `/llm/openai/v1/*`
- MCP clients use `/mcp/v1`
- OAuth browser flows use `/auth/providers/:provider/*`

The previous route layout mixed consumer types together and encoded internal history into the public path tree.

The new topology instead models the product surface directly.

## 12. Rejected Alternatives

### 12.1 Keep `/inbox` And `/frontend/*`

Rejected because those names describe implementation history more than product structure.

### 12.2 Put Everything Under `/api/*`

Rejected because protocol compatibility surfaces and browser auth callbacks are not ordinary product resource APIs.

### 12.3 Use A Brand Prefix Such As `/prehen/*`

Rejected because it makes paths longer without adding meaningful clarity in a single-product deployment.
