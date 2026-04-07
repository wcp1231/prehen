# Prehen Agent VFS MCP Design

Date: 2026-04-04
Status: Implemented for the current MVP filesystem slice; future shell and virtual-resource phases remain deferred
Builds on:
- `docs/superpowers/specs/2026-03-28-agent-wrapper-integration-design.md`
- `docs/superpowers/specs/2026-04-02-pi-native-wrapper-design.md`
- `docs/superpowers/specs/2026-04-02-profile-runtime-environment-design.md`
- `docs/superpowers/specs/2026-04-04-agent-exec-resource-architecture-design.md`

Implementation note:
- the current codebase includes `Prehen.VFS.*`, `Prehen.MCP.Tools.FS`, session mount freezing, prompt guidance, and end-to-end MCP tests for `fs.*`
- deferred items in this document such as `bash.*`, virtual-resource adapters, and richer exec backends remain future work

## 1. Summary

Prehen will extend its session-scoped MCP surface with filesystem tools so agent runtimes can access files through Prehen instead of relying on direct local shell tooling.

The immediate goal is to support the local coding workflow needed by `pi`-style agents while keeping Prehen in control of:

- which directories a profile can access
- which mounts are read-only vs read-write
- how paths are normalized and authorized
- how future virtual resources are exposed

Prehen will introduce a virtual filesystem layer that presents a stable mounted tree to agents:

- `/workspace/...`
- `/mounts/<mount_id>/...`
- `/tmp/...`

Prehen will also reserve a separate shell compatibility layer for future `bash.*` tools:

- `/home/user` as a compatibility alias for `/workspace`
- `/bin` and `/usr/bin` as shell-runtime-managed command paths

The first implementation will expose MCP tools:

- `fs.read`
- `fs.write`
- `fs.edit`
- `fs.grep`
- `fs.find`
- `fs.ls`

These tools will use a Prehen-managed VFS interface internally, but their request and response shape should stay close to `pi_agent_rust`'s existing built-in file tools. This keeps the first agent integration practical while preserving a clean platform boundary.

The first implementation supports:

- local filesystem mounts
- read-write access for selected local mounts
- reserved read-only mount types for future virtual resources

Virtual resources such as databases or document stores are part of the design, but their adapters are explicitly deferred. The design must still reserve the abstraction boundary needed to add them later without rewriting the MCP tool layer.

## 2. Goals

### 2.1 Goals

- expose local file operations to agents through Prehen MCP
- keep the agent-visible filesystem view stable across runtimes
- let Prehen control which directories each profile can see
- support both reusable global mounts and profile-specific mounts
- make the profile workspace always available as `/workspace`
- make a session temp area available as `/tmp`
- freeze the session mount table when a gateway session starts
- keep tool protocol close to `pi` file tools for easier runtime adoption
- prepare the architecture for future virtual filesystem adapters
- reserve a shell compatibility layer for a future `bash.*` MCP surface
- keep write access limited to explicitly writable local mounts
- add audit and observability for filesystem tool usage

### 2.2 Non-Goals

- implementing database-backed or document-backed virtual filesystems in this phase
- exposing arbitrary shell execution through MCP in this phase
- implementing `bash.*` tools or a shell backend in this phase
- supporting delete, move, rename, or chmod style file operations in this phase
- allowing sessions to dynamically request new mounts at runtime
- implementing a full POSIX or FUSE-compatible filesystem abstraction
- finalizing every future MCP tool category in this phase

## 3. Terminology

### 3.1 Virtual Filesystem

The agent-visible filesystem view exposed by Prehen MCP.

It is not the host operating system filesystem. It is a controlled mount tree owned by Prehen and resolved per gateway session.

### 3.2 Mount

A mount is a named resource bound into the virtual filesystem.

A mount defines:

- its type
- its virtual target path
- its access mode
- its backing source or adapter configuration

### 3.3 Workspace Mount

Each profile's fixed runtime directory under `~/.prehen/profiles/<profile_id>` is automatically mounted as:

- `/workspace`

This mount always exists and is not user-configurable.

### 3.4 Additional Mount

Any mount under:

- `/mounts/<mount_id>`

These may come from globally defined mounts or profile-local mounts.

### 3.5 Local Mount

A mount backed by a real host filesystem directory.

This is the only implemented mount type in phase 1.

### 3.6 Virtual Resource Mount

A mount backed by a non-filesystem resource such as:

- a document repository
- a database
- another structured content source

These mount types are part of the design but are not implemented in phase 1.

### 3.7 Shell Compatibility Layer

A future runtime-facing compatibility layer that makes the session filesystem look more like a Unix shell environment.

This layer is not the primary Prehen VFS contract. It exists so future shell-oriented exec runners can run against the same session resources without changing the platform-visible filesystem model.

## 4. High-Level Architecture

The extended MCP path becomes:

1. Prehen resolves the selected profile and fixed profile environment.
2. Prehen resolves global and profile-local mount definitions.
3. Session creation freezes a session-specific mount table.
4. The session worker stores that mount table in the session MCP context.
5. The runtime receives MCP connection metadata as it does today.
6. The runtime calls `tools/list` and `tools/call` against Prehen MCP.
7. `fs.*` tools resolve the requested virtual path through `Prehen.VFS`.
8. `Prehen.VFS` dispatches the operation to the appropriate mount adapter.

Future extension path:

1. Prehen resolves the same frozen session mount table and runtime layout metadata.
2. A future `Prehen.Exec` boundary exposes `bash.*` tools.
3. A shell-oriented exec runner consumes the same session resources through a shell compatibility layout.

The responsibility split is:

- `Prehen`
  Owns configuration, mount policy, authorization, path normalization, tool execution, audit, and future adapter extensibility.
- `PiCodingAgent`
  Owns runtime launch integration and MCP connectivity for `pi`.
- `pi`
  Owns reasoning about when to use the tools and how to combine them.

## 5. Agent-Visible Filesystem Contract

### 5.1 Stable Root Layout

The VFS exposed to agents has a fixed top-level structure:

```text
/workspace/...                 # fixed profile runtime directory
/mounts/<mount_id>/...         # additional authorized mounts
/tmp/...                       # session-scoped temporary directory
```

The agent must not see raw host filesystem paths as its primary contract.

### 5.2 `/workspace`

`/workspace` always maps to:

- `~/.prehen/profiles/<profile_id>/`

This mount:

- always exists
- is session-scoped through the selected profile
- is treated as read-write in phase 1

### 5.3 `/mounts/<mount_id>`

Additional resources are exposed under `/mounts/<mount_id>`.

Examples:

- `/mounts/repo_main`
- `/mounts/product_docs`
- `/mounts/scratch`

These mounts:

- are resolved from Prehen configuration
- are frozen at session start
- may be read-only or read-write
- may later represent non-local virtual resources

### 5.4 Relative Path Semantics

To stay close to `pi` tool behavior, filesystem tools may accept relative paths.

Phase-1 rule:

- relative paths are resolved against the virtual current working directory
- the virtual current working directory defaults to `/workspace`

So:

- `src/app.ex` resolves to `/workspace/src/app.ex`
- `./tmp/out.txt` resolves to `/workspace/tmp/out.txt`

Rejected forms:

- paths escaping via `..`
- raw host absolute paths outside the VFS contract
- empty mount targets

### 5.5 `/tmp`

`/tmp` is a Prehen-managed session temporary area.

Phase-1 requirements:

- always exists for every session
- is writable
- is scoped to the current gateway session rather than shared globally
- is part of the stable platform VFS contract

### 5.6 Shell Compatibility Layout

Future shell backends may expose a compatibility layout on top of the same session state:

```text
/home/user   -> compatibility alias of /workspace
/bin         -> shell-runtime-managed command path
/usr/bin     -> shell-runtime-managed command path
```

Rules:

- `/workspace`, `/mounts/<mount_id>`, and `/tmp` remain the canonical Prehen platform paths
- `/home/user` is a compatibility alias, not a separately configurable mount
- `/bin` and `/usr/bin` are not general-purpose VFS mounts in phase 1
- `fs.*` tools are only required to support the canonical Prehen paths in phase 1

## 6. Configuration Model

### 6.1 User-Facing Config Source

The configuration source remains:

- `~/.prehen/config.yaml`

This file will gain mount configuration in addition to the existing profile definitions.

### 6.2 Two-Level Mount Configuration

Mount configuration is split into:

- globally defined reusable mounts
- profile-local mount declarations

Profiles may:

- reference globally defined mounts
- declare private mounts inline
- use both patterns together

### 6.3 Example Shape

Illustrative configuration:

```yaml
mounts:
  repo_main:
    type: local
    source: /Users/me/code/main-repo
    access: read_write

  docs_product:
    type: docs
    source: docs://product
    access: read_only

profiles:
  coder:
    runtime: pi
    provider: github-copilot
    model: gpt-5.4-mini
    mounts:
      - ref: repo_main
        target: /mounts/repo_main
      - ref: docs_product
        target: /mounts/docs_product

  reviewer:
    runtime: pi
    provider: github-copilot
    model: gpt-5.4-mini
    mounts:
      - id: notes
        type: local
        source: /tmp/prehen-reviewer-notes
        target: /mounts/notes
        access: read_write
```

The profile-level `mounts` field is a list. Each entry is either:

- a mount reference entry with `ref` and `target`
- an inline mount entry with `id`, `type`, `source`, `target`, and `access`

### 6.4 Configuration Constraints

The following rules are required:

- `/workspace` is reserved and cannot be overridden
- `/tmp` is reserved and cannot be overridden
- configured targets must live under `/mounts/<mount_id>`
- `mount_id` must be a safe stable identifier
- local mount `source` values must be absolute host paths
- global mounts may be reused by multiple profiles
- profile-local mounts are visible only to that profile
- inline profile mount declarations must include an explicit `id`
- unsupported mount types must not silently degrade into local mounts
- mount targets must not be `/`
- mount targets must not contain `.` or `..` path segments
- configured mounts must not overlap or nest inside each other

## 7. Session Mount Freezing

### 7.1 Freeze-On-Open Rule

Each gateway session must resolve and freeze its mount table when the session opens.

That frozen mount table includes:

- the implicit `/workspace` mount
- the selected profile's referenced global mounts
- the selected profile's private mounts

### 7.2 Why Freeze At Session Start

This rule avoids ambiguity and race conditions:

- config file edits should not mutate already running sessions
- auth context should describe a stable capability and resource boundary
- audit events should always be explainable from the original session state

### 7.3 Runtime Behavior

After a session starts:

- new config changes affect only future sessions
- current sessions keep their original mount table
- agents cannot request new mounts dynamically in phase 1

## 8. MCP Tool Surface

### 8.1 Tool Names

Filesystem tools are namespaced under `fs.*`:

- `fs.read`
- `fs.write`
- `fs.edit`
- `fs.grep`
- `fs.find`
- `fs.ls`

Future reserved tool:

- `fs.hashline_edit`

### 8.2 Compatibility Goal

The external shape of these tools should stay close to `pi_agent_rust`'s current built-in tools even though they are exposed by Prehen MCP rather than implemented inside the runtime.

That means:

- similar parameter names
- similar result shape
- similar truncation and limit behavior
- support for `hashline` output where applicable

The goal is not byte-for-byte clone behavior, but strong protocol familiarity.

### 8.3 `fs.read`

Expected parameters:

- `path`
- `offset?`
- `limit?`
- `hashline?`

Phase-1 behavior:

- reads text files only
- supports line-oriented windowing
- returns truncation metadata when needed
- supports `hashline=true` output for future stable edit flows
- rejects oversized or unsupported files

Image support is not required in this phase.

### 8.4 `fs.write`

Expected parameters:

- `path`
- `content`

Phase-1 behavior:

- creates the file if missing
- overwrites the file if present
- creates parent directories when allowed
- only works on read-write local mounts

### 8.5 `fs.edit`

Expected parameters:

- `path`
- `oldText`
- `newText`

Phase-1 behavior:

- performs exact text replacement
- requires a unique match
- preserves the file outside the matched region exactly
- returns structured diff details when the edit succeeds

This is the primary file-modification tool for surgical edits in phase 1.

### 8.6 `fs.grep`

Expected parameters:

- `pattern`
- `path?`
- `glob?`
- `ignoreCase?`
- `literal?`
- `context?`
- `limit?`
- `hashline?`

Phase-1 behavior:

- searches within an allowed virtual subtree
- supports result limits and truncation
- returns line-oriented results
- supports `hashline=true` for future stable edit flows

### 8.7 `fs.find`

Expected parameters:

- `pattern`
- `path?`
- `limit?`

Phase-1 behavior:

- searches for files by glob-like pattern
- returns virtual paths
- respects mount boundaries
- limits result count and payload size

### 8.8 `fs.ls`

Expected parameters:

- `path?`
- `limit?`

Phase-1 behavior:

- lists directory contents within the VFS
- returns directory entries sorted alphabetically
- indicates directory entries clearly
- limits result count and payload size

### 8.9 Deferred Tool

`fs.hashline_edit` is part of the design but not required in the first implementation batch.

However, `fs.read` and `fs.grep` should preserve the option to emit hashline-tagged output now, so that `fs.hashline_edit` can be introduced later without redesigning the read protocol.

## 9. VFS Internal Design

### 9.1 Core Modules

Prehen should introduce a VFS subsystem with focused modules:

- `Prehen.VFS`
- `Prehen.VFS.Layout`
- `Prehen.VFS.Path`
- `Prehen.VFS.Mount`
- `Prehen.VFS.MountTable`
- `Prehen.VFS.Adapter`
- `Prehen.VFS.Adapters.Local`
- `Prehen.MCP.Tools.FS`

### 9.2 Responsibilities

`Prehen.VFS`

- public entry point for tool-level filesystem operations

`Prehen.VFS.Layout`

- describe the stable session layout metadata
- define canonical paths and shell compatibility aliases
- keep platform path semantics separate from shell runtime behavior

`Prehen.VFS.Path`

- normalize virtual paths
- resolve relative paths against the virtual cwd
- reject path escape attempts

`Prehen.VFS.Mount`

- represent one resolved mount definition

`Prehen.VFS.MountTable`

- hold the frozen session mount view
- resolve which mount owns a given virtual path

`Prehen.VFS.Adapter`

- behavior for mount adapters

`Prehen.VFS.Adapters.Local`

- implement real host filesystem operations for local mounts

`Prehen.MCP.Tools.FS`

- expose the MCP tool entrypoints
- validate input shapes
- delegate path and access resolution to `Prehen.VFS`

### 9.3 Adapter Interface Style

The adapter behavior should be tool-oriented rather than POSIX-oriented.

Recommended behavior surface:

- `list/2`
- `find/2`
- `grep/2`
- `read_text/2`
- `write_text/2`
- `edit_text/2`

This keeps the abstraction aligned with the MCP surface and avoids overbuilding a fake low-level filesystem API.

Future shell backends may need a broader adapter view, but that should sit behind a separate `Prehen.Exec` boundary rather than stretching the phase-1 `fs.*` adapter API into a fake POSIX surface.

### 9.4 Implemented And Deferred Adapters

Phase-1 implemented adapter:

- `local`

Phase-1 deferred but reserved adapter types:

- `docs`
- `db`
- other future virtual resource backends

If a deferred mount type is configured for active use before its adapter exists, Prehen must fail explicitly rather than exposing partially working behavior.

## 10. Authorization And Security Rules

### 10.1 Tool-Level Capability Boundary

Session MCP capabilities continue to determine which tools are visible and callable.

Phase-1 default filesystem capability set:

- `fs.read`
- `fs.write`
- `fs.edit`
- `fs.grep`
- `fs.find`
- `fs.ls`

This tool-level allowlist stays separate from resource-level authorization.

### 10.2 Resource-Level Authorization

Resource authorization comes from the frozen session mount table.

The model is:

- capabilities decide whether the tool exists
- the mount table decides which paths it may operate on

### 10.3 Write Rules

Phase-1 writes are allowed only on:

- `/workspace`
- local mounts with `access: read_write`

Writes are denied for:

- local mounts with `access: read_only`
- all deferred virtual resource adapters

### 10.4 Path Escape Prevention

Path handling must enforce:

- normalization before resolution
- rejection of `..` escape semantics
- longest-prefix mount ownership lookup
- local adapter realpath validation against mount root
- default symlink rejection for local mounts unless a future design explicitly opts in
- parent-directory containment checks for new file creation
- revalidation around writes where needed to reduce TOCTOU exposure

Tool code must not directly trust raw input paths.

### 10.5 Size And Output Limits

Filesystem tools must enforce bounded behavior.

The exact thresholds can be implementation-tuned, but the design requires:

- capped read size
- capped result counts for `grep`, `find`, and `ls`
- capped payload size for text responses
- binary or unsupported content rejection where needed

### 10.6 No Dynamic Mount Escalation

Agents cannot expand their visible filesystem during a live session in this phase.

Any future dynamic authorization flow would require a separate design.

## 11. Error Model

Filesystem tools should return stable machine-usable failures rather than only free-form text.

Suggested error families:

- `invalid_arguments`
- `invalid_path`
- `not_found`
- `permission_denied`
- `read_only_mount`
- `unsupported_binary`
- `result_too_large`
- `adapter_not_implemented`

Human-readable messages are still useful, but callers must be able to reason about failure categories.

## 12. Prompt And Runtime Guidance

Prompt construction should mention the availability of `fs.*` tools, but should not dump full mount configuration or host filesystem details into the system prompt.

The runtime prompt guidance should stay short and stable:

- use `fs.ls` to explore `/workspace` and `/mounts`
- use `/tmp` for temporary scratch files when needed
- use `fs.find` and `fs.grep` for discovery
- use `fs.edit` for targeted changes
- use `fs.write` for full-file creation or replacement
- expect some mounts to be read-only

Detailed resource discovery should happen through the tools themselves.

Prompt guidance should not describe future shell compatibility aliases as if they already exist unless the active runtime actually exposes a `bash.*` surface.

## 13. Observability And Audit

Filesystem tools are more sensitive than skills tools, so phase 1 must add audit coverage.

Each filesystem tool invocation should at least record:

- `session_id`
- `profile_id`
- `tool_name`
- `virtual_path`
- `mount_id`
- `access_mode`
- success or failure
- error category when failed
- truncation or limit-hit metadata where relevant

Write operations should record:

- byte counts
- path
- diff summary or edit summary

Prehen should not record raw sensitive file contents into trace events by default.

## 14. Testing Strategy

### 14.1 Path Tests

Unit-test virtual path normalization and rejection behavior:

- absolute virtual paths
- relative path resolution
- invalid path forms
- path escape attempts
- reserved root handling for `/workspace` and `/tmp`
- future compatibility alias mapping rules once enabled

### 14.2 Local Adapter Tests

Unit-test the local adapter for:

- read
- write
- edit
- grep
- find
- ls
- read-only vs read-write enforcement
- nonexistent paths
- oversized files
- unsupported binary cases

### 14.3 MCP Integration Tests

Integration-test:

- `tools/list`
- `tools/call`
- capability filtering
- mount scoping per session
- read-only mount failures

### 14.4 End-To-End Smoke

End-to-end smoke should cover:

- session creation with frozen mount table
- access to `/workspace`
- access to configured `/mounts/<id>`
- access to session `/tmp`
- successful file mutation in writable local mounts
- isolation between two sessions or profiles with different mount visibility

## 15. Rollout Scope

### 15.1 Phase 1 Implementation Scope

The first implementation batch should include:

- VFS core modules
- session layout metadata for `/workspace`, `/mounts/<id>`, and `/tmp`
- session mount freezing
- local mount adapter
- MCP tools:
  - `fs.read`
  - `fs.write`
  - `fs.edit`
  - `fs.grep`
  - `fs.find`
  - `fs.ls`
- prompt updates for `fs.*`
- audit and integration coverage

### 15.2 Deferred Scope

Deferred items:

- `fs.hashline_edit`
- non-local adapters
- virtual resource write-back
- runtime-selectable virtual cwd
- dynamic mount authorization flows
- delete, move, rename, or shell-style filesystem operations
- `bash.*` tools, `Prehen.Exec`, and a future shell-oriented exec runner

## 16. Final Recommendation

Prehen should implement a session-scoped VFS-backed MCP filesystem surface now, but keep the first rollout deliberately narrow:

- stable mounted tree
- config-driven mount visibility
- read-write local mounts only
- tool protocol close to `pi`
- internal execution fully controlled by Prehen VFS

This design gives Prehen direct control over filesystem access today while leaving a clean path toward future database-backed and document-backed virtual filesystems without rewriting the tool layer later.

It also preserves a clean extension path for a future shell-oriented execution surface by keeping the canonical Prehen VFS contract separate from any Unix-like compatibility layout that a shell-oriented exec runner may need.
