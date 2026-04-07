# Prehen Product Repo And Build Architecture Design

Date: 2026-04-07
Status: Proposed
Builds on:
- `docs/superpowers/specs/2026-03-27-agent-gateway-platform-design.md`
- `docs/superpowers/specs/2026-03-28-web-inbox-gateway-design.md`
- `docs/superpowers/specs/2026-04-04-agent-vfs-mcp-design.md`
- `docs/superpowers/specs/2026-04-07-pi-json-wire-protocol-compatibility-design.md`

## 1. Summary

Prehen should use a hybrid repository strategy:

- keep `gateway`, `frontend`, and `vfs` in the current product repository
- move the future Rust `agent` into its own repository
- require each component in the product repository to build and test independently
- keep product release assembly in the product repository so users still experience Prehen as one Gateway product

This design matches the current architectural boundary:

- Gateway is the product entrypoint
- frontend is a Gateway-owned surface, not a separately deployed product
- VFS is a Gateway-owned internal capability, not an agent-facing shared platform
- agent is an external executable that integrates through a stable wire contract

The product goal is:

- users launch one `gateway` entrypoint
- users do not need to understand or manage internal frontend or VFS packaging details
- agent may still be installed, upgraded, and versioned independently

If a true single-file Gateway artifact proves impractical in the early phases, the acceptable fallback is a single-entry Gateway bundle or launcher that still hides internal component layout from the user.

## 2. Goals

### 2.1 Goals

- keep Gateway as the product root and runtime owner
- support independent test and build pipelines for Gateway, frontend, and VFS
- let the Rust agent evolve and release independently
- preserve a simple end-user installation and launch story
- keep protocol compatibility between Gateway and agent explicit
- avoid premature repository fragmentation for Gateway-owned internals
- make CI path-aware so small changes do not always trigger full product packaging

### 2.2 Non-Goals

- turning VFS into a separate product or shared service
- making frontend independently deployable from Gateway
- defining the full Rust agent repository layout in this document
- forcing a true single-file binary at any engineering cost
- introducing multi-repository orchestration for every internal component
- redesigning existing Gateway runtime semantics

## 3. Decision

### 3.1 Repository Boundary Decision

Prehen should adopt the following boundary:

- current repository:
  - Gateway
  - frontend
  - VFS
  - packaging and release assembly
- separate repository:
  - Rust agent executable

This is intentionally not a pure monorepo and not a pure multi-repo setup.

It is a product repository plus an independently released agent repository.

### 3.2 Ownership Model

- Gateway owns:
  - session orchestration
  - profile resolution
  - HTTP and WebSocket surfaces
  - MCP and internal capability exposure
  - runtime launch control for internal helpers
  - product packaging
- frontend owns:
  - browser UI code
  - static assets compiled into the Gateway product
- VFS owns:
  - internal filesystem capability implementation
  - native performance-sensitive logic used by Gateway
- agent owns:
  - reasoning and turn execution
  - its own runtime implementation details
  - conformance to the published Gateway wire contract

### 3.3 Why This Is The Recommended Split

This split fits the product shape better than the main alternatives.

Keeping everything in one repository would blur the fact that the agent has a distinct release boundary.

Splitting frontend and VFS into their own repositories would add versioning and CI overhead without reflecting the actual ownership model, since both are still internal Gateway capabilities.

The recommended split therefore keeps internal product cohesion while respecting the agent as a separately evolving executable.

## 4. Repository Layout

### 4.1 Near-Term Layout

Prehen should evolve the current repository toward this layout first:

```text
prehen/
  lib/                  # Gateway runtime, web, protocol, orchestration
  config/
  priv/
    static/             # built frontend assets
    native/             # packaged internal native binaries such as vfs
  frontend/             # React source
  native/
    vfs/                # Rust VFS source
  scripts/              # component build and packaging scripts
  docs/
  test/
```

This is the recommended first step because it works with the current repository shape and avoids a disruptive refactor.

### 4.2 Later Product Layout

If the product repository grows substantially, it can later be normalized into:

```text
prehen/
  apps/
    gateway/            # Elixir Gateway app
    frontend/           # React app
  native/
    vfs/                # Rust VFS
  packaging/
    release/            # release assembly and installer logic
  docs/
  scripts/
```

That future layout is optional. The important decision is the component boundary, not an immediate directory migration.

### 4.3 Directory Responsibilities

- `lib/` or `apps/gateway/`
  - only Gateway code
- `frontend/`
  - only UI source, build config, and UI tests
- `native/vfs/`
  - only VFS source, native tests, and native build config
- `priv/static/`
  - only compiled frontend artifacts that ship with Gateway
- `priv/native/`
  - only internal helper binaries that ship with Gateway
- `scripts/` or `packaging/`
  - only product assembly logic

This separation keeps build outputs, runtime-owned binaries, and source code easy to reason about.

## 5. Build And Test Strategy

### 5.1 Component-Level Quality Gates

Each internal component must be buildable and testable in isolation.

Required component-level commands should look like:

- Gateway:
  - `mix test`
  - `mix compile`
  - `mix release`
- frontend:
  - `bun run test`
  - `bun run build`
- VFS:
  - `cargo test`
  - `cargo build --release`

These commands should remain meaningful on their own. Product packaging must not be the only way to validate correctness.

Frontend dependency management should use `bun`, not `npm`, so local development, lockfiles, and CI all stay aligned on the same package-manager workflow.

### 5.2 Integration Layer

Prehen should also keep a separate integration layer that verifies assembled behavior:

- Gateway serves built frontend assets correctly
- Gateway can launch and use bundled VFS correctly
- Gateway can still interact with the external agent through the published wire contract

This layer is where assembled-product confidence lives. It should not replace unit or component tests.

### 5.3 Product Packaging Layer

The product repository should own final Gateway assembly:

1. build frontend
2. copy frontend artifacts into the Gateway-served static location
3. build VFS release binaries
4. place VFS binaries in the Gateway package layout
5. build the Gateway release
6. emit the Gateway deliverable

The release flow should be expressed through stable entrypoints such as:

- `make test-gateway`
- `make test-frontend`
- `make test-vfs`
- `make test-integration`
- `make check`
- `make build-gateway`
- `make build-frontend`
- `make build-vfs`
- `make package`

The exact task runner is flexible. The important part is keeping component build steps and final assembly explicit.

Those entrypoints must be first-class local workflows. CI should call the same `make`, `mix`, `bun`, and `cargo` commands that a developer can run locally rather than inventing a separate CI-only build procedure.

## 6. Release Artifact Strategy

### 6.1 Preferred User Experience

The preferred user experience is:

- one Gateway entrypoint
- no user-managed frontend deployment
- no user-managed VFS deployment
- agent remains independently installable

Internally, Gateway may still manage multiple packaged resources. That is acceptable as long as the user-facing product entrypoint stays simple.

### 6.2 Single-File Goal And Fallback

The design target is a Gateway artifact that behaves like one executable product.

However, this document does not require engineering teams to force a literal single-file binary if that creates disproportionate complexity for Elixir release packaging.

Acceptable implementations are:

- a true single-file executable if technically practical
- a self-contained Gateway bundle with one obvious launch binary
- a single-entry launcher that prepares embedded resources on first run

The unacceptable outcome is exposing frontend and VFS packaging details to the end user as separate manual deployment concerns.

## 7. Agent Repository And Compatibility Boundary

### 7.1 Agent As A Separate Repository

The Rust agent should live in a separate repository because it has a distinct release and compatibility boundary.

That repository should own:

- the agent executable
- agent-side protocol contract tests
- transcript or fixture-driven compatibility validation
- its own release automation

Gateway should not depend on the agent source tree. It should depend only on:

- an executable launch contract
- support-check semantics
- the published wire protocol

### 7.2 Compatibility Management

Cross-repository compatibility should be managed through explicit protocol versioning and fixtures.

The Gateway repository should publish:

- protocol docs
- fixture-backed contract behavior
- smoke and support-check expectations

The agent repository should validate itself against those published expectations.

Breaking protocol changes must require:

- a protocol version change
- fixture updates
- Gateway-side compatibility updates
- agent-side compatibility updates

This avoids compatibility drift being managed by tribal knowledge.

## 8. CI And Delivery Model

### 8.1 Product Repository CI

The product repository should use path-aware CI jobs:

- `gateway-test`
  - triggered by Gateway code changes
- `frontend-test`
  - triggered by frontend changes
- `vfs-test`
  - triggered by VFS changes
- `integration-test`
  - triggered by changes affecting assembled behavior
- `package-test`
  - triggered on main, release branches, and release workflows

This keeps day-to-day validation efficient while preserving a full product confidence gate when it matters.

CI should mirror local execution as closely as possible:

- install the same toolchains used locally
- invoke the same stable product entrypoints
- avoid CI-only scripts that cannot be reproduced on a developer machine

### 8.2 Agent Repository CI

The agent repository should keep its own pipeline for:

- Rust unit and integration tests
- transcript or fixture contract validation
- black-box executable validation
- optional Gateway compatibility checks against published fixtures

### 8.3 Release Coordination

Release coordination should work like this:

- product repository releases Gateway
- agent repository releases agent
- compatibility is tracked by published protocol support rather than by requiring lockstep repository releases

This allows the agent to move independently without forcing every agent change into the product repository.

## 9. Migration Path

### 9.1 Phase 1

- keep the current repository as the product repository
- keep frontend in `frontend/`
- introduce `native/vfs/`
- add explicit build and packaging entrypoints
- keep Gateway release assembly in the current repository

### 9.2 Phase 2

- extract the Rust agent into its own repository
- keep compatibility enforced through protocol docs and fixtures
- preserve Gateway support-check and smoke validation

### 9.3 Phase 3

- evaluate whether the product repository needs the more normalized `apps/` plus `packaging/` structure
- evaluate whether Gateway can practically ship as a true single-file executable or should remain a single-entry bundle

## 10. Rejected Alternatives

### 10.1 Full Monorepo For Everything

Rejected because it hides the agent's true independent release boundary and makes future versioning awkward.

### 10.2 Separate Repository For Every Component

Rejected because it adds coordination overhead for frontend and VFS even though both are still Gateway-owned internals.

### 10.3 Treat VFS As A Shared Platform For Agent And Gateway

Rejected because it conflicts with the current architecture. VFS is Gateway-managed and not part of the agent's direct responsibility.

## 11. Final Recommendation

Prehen should move forward with:

- one product repository for Gateway, frontend, VFS, and packaging
- one separate repository for the Rust agent
- independent test and build flows for each component
- product-owned release assembly for the Gateway deliverable
- explicit protocol-based compatibility management between Gateway and agent

This gives Prehen the right mix of product cohesion, engineering separation, and future flexibility without overcomplicating the system too early.
