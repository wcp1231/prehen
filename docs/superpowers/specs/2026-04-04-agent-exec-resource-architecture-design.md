# Prehen Agent Exec Resource Architecture Design

Date: 2026-04-04
Status: Active long-term architecture reference; intentionally only partially implemented in the current MVP
Builds on:
- `docs/superpowers/specs/2026-03-27-single-node-agent-gateway-mvp-design.md`
- `docs/superpowers/specs/2026-03-28-agent-wrapper-integration-design.md`
- `docs/superpowers/specs/2026-04-02-profile-runtime-environment-design.md`
- `docs/superpowers/specs/2026-04-04-agent-vfs-mcp-design.md`

Positioning note:
- this document is the long-term architecture map for how agent runtimes, exec runners, resource workers, and Prehen control-plane responsibilities should fit together
- it should not be read as claiming that all described layers already exist
- current implemented slices mainly cover the gateway, profile runtime, MCP, VFS, provider routing, and OpenAI-compatible LLM gateway edges

## 1. Summary

Prehen should evolve from a simple gateway into the control plane of a distributed agent platform.

In this model:

- Prehen owns session, profile, capability, routing, placement, policy, and audit
- agent runtimes are replaceable reasoning workers
- shell execution is provided by replaceable exec runners
- resource access is provided by replaceable resource workers
- the virtual filesystem remains a Prehen platform contract rather than a property of any single runtime

The long-term system is not "Prehen plus a few peer services." It is a Prehen-controlled platform with multiple execution workers attached to it.

This design keeps one clean rule:

- Prehen is the control plane and policy plane
- Agent Runtime, Exec Runner, and Resource Worker are execution-plane components

Current reading rule:

- use this document to judge whether later feature specs fit the intended long-term layering
- use later feature-specific specs and plans as the source of truth for what has actually landed

## 2. Goals

### 2.1 Goals

- define a stable long-term architecture for Prehen as the system control plane
- separate reasoning, shell execution, and resource access into clear worker roles
- preserve a canonical Prehen filesystem and tool contract independent of any single backend
- support a future multi-node OTP cluster that behaves like one logical platform
- keep session placement and resource locality explicit and auditable
- allow Rust to be used where it provides clear value without replacing Prehen's control responsibilities
- provide a phased path from single-node MVP to multi-node execution

### 2.2 Non-Goals

- implementing all of these layers in this spec's first delivery batch
- defining every future tool family in detail
- designing a transparent distributed filesystem in this phase
- designing live session migration or transparent failover in this phase
- requiring Node-based backends for shell execution

## 3. Core Principles

### 3.1 Prehen Owns Platform Policy

Prehen is the authority for:

- session lifecycle
- profile resolution
- capability grants
- provider and model selection
- workspace and mount policy
- audit and observability
- node placement
- cross-node routing

Execution workers do not redefine those rules.

### 3.2 Sessions Are The Primary Unit

The primary runtime unit is a gateway session, not a node and not an agent binary.

A session is the unit that owns:

- selected profile
- selected model and provider
- visible capabilities
- workspace and temp area
- routing context
- audit context

### 3.3 Canonical Contracts Stay In Prehen

Prehen defines canonical platform contracts such as:

- VFS paths
- MCP tool names
- capability names
- session metadata

Execution backends may expose compatibility layouts or runtime-specific semantics, but those are secondary to the platform contract.

### 3.4 Workers Are Replaceable

Prehen should not depend on one specific implementation language or backend.

Examples:

- Agent Runtime may be `pi`, a Rust agent, or another future runtime
- Exec Runner may be a Rust shell runner
- Resource Worker may be Elixir today and Rust tomorrow

The protocol boundary matters more than the implementation language.

## 4. Logical Layers

### 4.1 Control Plane

The control plane is the Prehen OTP cluster.

Responsibilities:

- user and channel entrypoints
- session creation and termination
- profile and config resolution
- capability policy
- node discovery and health
- placement
- routing
- auditing
- cluster-level observability

### 4.2 Agent Runtime Layer

Agent runtimes are reasoning workers.

Responsibilities:

- interpret user intent
- maintain conversation semantics
- decide when to call tools
- compose multiple tool invocations into a task

Non-responsibilities:

- direct host filesystem access
- mount policy
- node discovery
- cross-node routing
- platform audit policy

### 4.3 Exec Layer

The exec layer provides execution-oriented tools such as:

- `bash.exec`

Responsibilities:

- shell parsing and execution
- pipelines
- redirection
- command lookup
- per-execution stdout and stderr handling

Non-responsibilities:

- canonical platform filesystem definition
- capability grants
- profile resolution
- audit authority

### 4.4 Resource Layer

The resource layer serves concrete resource access.

Examples:

- local filesystem access
- overlay or snapshot-backed filesystem access
- docs or database adapters
- browser automation

This layer executes operations but does not own policy.

## 5. Component Model

### 5.1 Prehen

Prehen is the platform control plane and policy plane.

Primary modules implied by this architecture:

- session orchestration
- profile and capability resolution
- `Prehen.VFS`
- `Prehen.Exec`
- node registry
- placement engine
- routing layer

### 5.2 Agent Runtime Worker

A worker process or executable that performs reasoning.

It receives:

- system prompt and runtime context
- tool surface
- session identifiers

It returns:

- assistant output
- tool requests
- lifecycle signals

### 5.3 Exec Runner

A worker process or executable that executes shell-like commands.

The MVP contract is:

- no shared shell state between calls
- each `bash.exec` call launches one external runner process
- runner communication uses `stdio` JSON
- backend is expected to be Rust for the first implementation
- only base shell capability is enabled in MVP

Explicit MVP exclusions:

- no `curl`
- no `python`
- no `javascript`
- no persistent shell sessions

### 5.4 Resource Worker

A worker process or backend that serves resource operations.

Examples:

- local filesystem adapter
- overlay filesystem adapter
- docs backend
- db backend

Resource workers may live in Elixir or Rust, but Prehen remains the policy authority.

## 6. Session Home Node Model

### 6.1 Home Node

Each session is assigned a `home_node` when created.

The home node is the default placement target for:

- workspace
- session `/tmp`
- agent runtime
- exec runner
- node-local resources

### 6.2 Why Home Node Exists

The home node model avoids early over-engineering:

- no distributed workspace requirement
- no distributed shell state requirement
- simpler audit and failure semantics
- simpler locality-aware routing

### 6.3 Early Rules

Early multi-node rules should be conservative:

- one session has one home node
- workspace and `/tmp` stay on the home node
- the agent runtime and exec runner default to the home node
- remote resource access is allowed only when a mount explicitly requires it
- do not attempt live migration in early phases

## 7. VFS And Resource Architecture

### 7.1 VFS Policy Layer

The VFS policy layer belongs in Prehen.

Responsibilities:

- canonical path contract
- mount table
- layout metadata
- path authorization
- access modes
- capability checks
- audit context
- backend dispatch decisions

### 7.2 Resource Data Plane

The resource data plane may be implemented by workers or backends, including Rust.

Responsibilities:

- file reads and writes
- directory listing
- grep and find
- path canonicalization
- symlink enforcement
- overlay or snapshot mechanics
- high-performance resource access

### 7.3 Why Rust Fits Here

Rust is most valuable in the data plane:

- memory-safe systems code
- better fit for low-level filesystem and overlay logic
- better fit for performance-sensitive scanning
- stronger implementation foundation for sandbox-oriented components

Rust is less compelling as a replacement for:

- OTP supervision
- distributed session orchestration
- profile and capability resolution
- cluster routing logic

### 7.4 Recommended Split

Recommended long-term split:

- `Prehen.VFS` in Elixir as policy and routing
- local and future advanced resource engines optionally implemented in Rust

This keeps the policy authority stable while allowing the data plane to evolve.

## 8. Agent Runtime And Exec Runner Boundaries

### 8.1 Agent Runtime Is Not The Platform

Agent runtimes must not:

- discover arbitrary resources on their own
- bypass Prehen capability policy
- own workspace or mount rules
- define the tool contract

They are clients of the platform.

### 8.2 Exec Runner Is A Tool Backend

Exec runners are called through Prehen tools such as `bash.exec`.

They are not peer control systems. They are execution backends managed by Prehen.

### 8.3 All Execution Goes Through Prehen

The intended call path is:

```text
Channel -> Prehen session -> Agent Runtime -> MCP tool call -> Prehen -> Worker
```

Not:

```text
Channel -> Agent Runtime -> direct worker access
```

This rule preserves:

- uniform capability control
- audit coverage
- routing consistency
- multi-node placement consistency

## 9. Exec Architecture

### 9.1 `bash.exec`

The first exec surface should be:

- `bash.exec`

MVP properties:

- stateless per invocation
- supports `script`
- supports `command` plus `args`
- defaults to canonical VFS paths
- default disabled unless explicitly granted by profile or capability set

### 9.2 Runner Protocol

Prehen and the external runner communicate over `stdio` JSON.

Prehen sends one request object and expects one response object.

This protocol should be backend-neutral so the shell runner can be replaced without changing the platform contract.

### 9.3 Backend Choice

The first implementation should target a Rust shell runner rather than introduce a temporary Node backend.

This avoids a throwaway backend layer and keeps the long-term implementation path consistent with the intended Rust data plane direction.

## 10. Multi-Node Cluster Model

### 10.1 Node Capability Registry

Each node should advertise what it can host.

Capability categories include:

- agent runtimes
- exec backends
- resource backends
- local assets or local repositories
- concurrency and resource limits
- health state

### 10.2 Placement Inputs

Session placement should consider:

- requested agent runtime
- requested capabilities
- workspace locality
- mount locality
- node health
- node load

### 10.3 Routing Model

Prehen routes by capability owner while keeping session authority centralized.

That means:

- the session has one authoritative home node
- specific resource calls may be routed elsewhere when necessary
- platform semantics stay uniform across nodes

### 10.4 Early Non-Goals

Early multi-node rollout should not attempt:

- transparent distributed workspace sharing
- live session migration
- transparent failover of in-flight execution
- arbitrary cross-node execution decomposition for one session

## 11. Security Model

### 11.1 Capability First

Workers should only receive capabilities explicitly granted to the session.

### 11.2 Least Privilege

Exec and resource workers should receive only:

- the layout
- the mounts
- the limits
- the specific request being executed

They should not implicitly inherit broader platform authority.

### 11.3 Prehen Remains The Audit Authority

Audit events should be recorded at the Prehen layer even when execution occurs in external workers.

This keeps audit semantics stable across backend changes.

## 12. Implementation Roadmap

### 12.1 Phase 1

Single-node canonical VFS:

- `Prehen.VFS`
- `/workspace`
- `/mounts/<id>`
- `/tmp`
- `fs.*`

### 12.2 Phase 2

Exec MVP:

- `Prehen.Exec`
- `bash.exec`
- stateless execution
- external Rust shell runner
- `stdio` JSON runner protocol
- base shell capability only

### 12.3 Phase 3

Unified worker protocols:

- `Prehen.Exec.Runner`
- `Prehen.VFS.ResourceBackend`
- consistent worker contracts for Rust execution components

### 12.4 Phase 4

Rust data plane expansion:

- Rust local resource worker
- overlay and snapshot support
- future docs or db resource backends

### 12.5 Phase 5

Multi-node placement and routing:

- node capability registry
- session home node placement
- remote resource routing
- node draining and recovery planning

## 13. Testing Strategy

Architecture-level verification should eventually cover:

- single-node session placement
- worker protocol compatibility
- capability gating for `bash.*` and `fs.*`
- audit behavior across worker boundaries
- home-node resource locality
- remote resource routing behavior

## 14. Final Recommendation

Prehen should remain the system control plane rather than become a thin router among peer systems.

The correct long-term shape is:

- Prehen as control plane and policy plane
- Agent Runtime as reasoning worker
- Exec Runner as execution worker
- Resource Worker as resource execution worker
- Rust used primarily for data-plane and execution-plane components

This gives Prehen a stable platform core while allowing execution backends to evolve independently over time.
