# Product Repo Build Groundwork Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Establish the phase-1 product-repository groundwork for Prehen by making the current repo support independent frontend and native VFS builds, wiring the React inbox into the Gateway runtime, and adding explicit product build and CI entrypoints that work locally and in CI.

**Architecture:** Keep the current repository as the product repository and limit this plan to in-repo groundwork. The plan replaces the handwritten inbox shell with the built React frontend, scaffolds `native/vfs` as a Gateway-owned native component, and introduces product build tasks plus path-aware CI without yet extracting the Rust agent into its own repository.

**Tech Stack:** Elixir 1.19, Phoenix 1.8, React 19, Vite 7, Vitest, Bun, Rust/Cargo, ExUnit, GitHub Actions, Make

---

## Scope Check

This spec spans multiple phases, but this plan intentionally implements only the current-repository groundwork:

- frontend build and test entrypoints
- runtime serving of the built React inbox
- native VFS scaffold and packaging path conventions
- explicit local-first product build entrypoints
- path-aware CI for Gateway, frontend, VFS, integration, and packaging

This plan does not cover:

- extracting the Rust agent into a separate repository
- implementing a production Rust VFS protocol
- forcing a literal single-file Gateway executable
- release automation for the future external agent repository

Follow-on plans should cover:

- Rust agent repository extraction and compatibility automation
- final Gateway bundling or launcher strategy once native packaging is proven

## File Structure

### New files

- `docs/superpowers/plans/2026-04-07-product-repo-build-groundwork.md`
  This implementation plan.
- `frontend/src/test/setup.ts`
  Shared Vitest browser test setup.
- `frontend/src/components/SessionList.test.tsx`
  First frontend component test that proves the new test harness works.
- `frontend/vitest.config.ts`
  Vitest configuration for the React app.
- `lib/prehen/build/artifacts.ex`
  Central source of truth for product build paths.
- `test/prehen/build/artifacts_test.exs`
  Path contract tests for build artifact locations.
- `lib/prehen_web/frontend_assets.ex`
  Reads the frontend build manifest and produces HTML asset tags.
- `test/prehen_web/frontend_assets_test.exs`
  Tests manifest loading and generated HTML tags.
- `native/vfs/Cargo.toml`
  Rust crate definition for the Gateway-owned VFS binary.
- `native/vfs/src/main.rs`
  Minimal `prehen-vfs` binary with a stable smoke command.
- `native/vfs/tests/cli_smoke.rs`
  Cargo test that validates the scaffolded binary contract.
- `lib/mix/tasks/prehen.build_frontend.ex`
  Mix task that runs the frontend build and validates the manifest.
- `lib/mix/tasks/prehen.build_vfs.ex`
  Mix task that builds the native VFS binary into the product path.
- `lib/mix/tasks/prehen.package.ex`
  Mix task that assembles the product build by invoking frontend and VFS tasks before release.
- `test/mix/tasks/prehen.build_frontend_test.exs`
  Tests for frontend build task argument and manifest validation behavior.
- `test/mix/tasks/prehen.build_vfs_test.exs`
  Tests for VFS build task path and target behavior.
- `Makefile`
  Stable product-level build and test entrypoints.
- `.github/workflows/product-ci.yml`
  Path-aware product CI pipeline that reuses the same local entrypoints.

### Files to modify

- `frontend/package.json`
  Add the `test` script, Bun-oriented workflow, and testing dependencies.
- `frontend/vite.config.ts`
  Emit a manifest and build into the Gateway-served static layout.
- `frontend/index.html`
  Normalize the app shell title and mount point for packaged use.
- `lib/prehen_web/endpoint.ex`
  Serve the built frontend asset paths instead of the old fixed inbox asset pair.
- `lib/prehen_web/inbox_page.ex`
  Replace the handwritten static HTML shell with a React mount root plus manifest-backed tags.
- `test/prehen_web/controllers/inbox_page_controller_test.exs`
  Update the inbox page controller expectation to match the packaged React shell.
- `README.md`
  Document product-level build, test, and packaging entrypoints.

### Deliberate decomposition choices

- The first Rust VFS step is only a scaffolded binary contract, not a real filesystem service.
- Build path resolution lives in a dedicated Elixir module so both Mix tasks and runtime asset loading use the same paths.
- Frontend integration is handled in this plan because product packaging is not useful unless the packaged UI is actually served by Gateway.
- Agent repository extraction is intentionally deferred because it is a separate release-boundary project once a Rust agent exists.
- Local build and test commands are first-class. CI should only mirror those commands, not define a separate unreproducible workflow.

## Task 1: Add a real frontend test harness and packageable build output

**Files:**
- Create: `frontend/src/test/setup.ts`
- Create: `frontend/src/components/SessionList.test.tsx`
- Create: `frontend/vitest.config.ts`
- Modify: `frontend/package.json`
- Modify: `frontend/vite.config.ts`
- Modify: `frontend/index.html`

- [ ] **Step 1: Write the failing frontend harness and component test**

```tsx
// frontend/src/components/SessionList.test.tsx
import { render, screen, waitFor } from "@testing-library/react";
import { vi, describe, it, expect } from "vitest";
import SessionList from "./SessionList";

vi.mock("../lib/api", () => ({
  listSessions: vi.fn().mockResolvedValue({
    sessions: [{ session_id: "gw_12345678", status: "idle", inserted_at_ms: 1 }]
  }),
  listAgents: vi.fn().mockResolvedValue({
    agents: [{ agent: "coder", name: "Coder", description: "Default agent" }]
  }),
  createSession: vi.fn(),
  deleteSession: vi.fn()
}));

describe("SessionList", () => {
  it("loads available agents and existing sessions", async () => {
    render(<SessionList onSelectSession={() => undefined} />);

    expect(screen.getByText("Loading...")).toBeInTheDocument();

    await waitFor(() => {
      expect(screen.getByText("Coder")).toBeInTheDocument();
      expect(screen.getByText("Existing Sessions")).toBeInTheDocument();
    });
  });
});
```

```ts
// frontend/src/test/setup.ts
import "@testing-library/jest-dom/vitest";
```

```json
// frontend/package.json
{
  "scripts": {
    "test": "vitest run"
  }
}
```

- [ ] **Step 2: Run the frontend test command and verify it fails**

Run: `cd frontend && bun run test`

Expected: `FAIL` because `vitest`, `@testing-library/react`, and the new config/setup files do not exist yet.

- [ ] **Step 3: Implement the minimal frontend test and build configuration**

```ts
// frontend/vitest.config.ts
import { defineConfig } from "vitest/config";
import react from "@vitejs/plugin-react";

export default defineConfig({
  plugins: [react()],
  test: {
    environment: "jsdom",
    globals: true,
    setupFiles: ["./src/test/setup.ts"]
  }
});
```

```json
// frontend/package.json
{
  "scripts": {
    "dev": "vite",
    "build": "tsc -b && vite build",
    "test": "vitest run",
    "lint": "eslint .",
    "preview": "vite preview"
  },
  "devDependencies": {
    "@testing-library/jest-dom": "^6.9.1",
    "@testing-library/react": "^16.3.0",
    "jsdom": "^27.0.1",
    "vitest": "^3.2.4"
  }
}
```

```ts
// frontend/vite.config.ts
import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

export default defineConfig({
  plugins: [react()],
  build: {
    outDir: "../priv/static/frontend",
    emptyOutDir: true,
    manifest: "manifest.json"
  },
  server: {
    port: 5173,
    proxy: {
      "/api": {
        target: "http://localhost:4000",
        changeOrigin: true,
      },
      "/socket": {
        target: "ws://localhost:4000",
        ws: true,
      },
    },
  },
});
```

```html
<!-- frontend/index.html -->
<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>Prehen Inbox</title>
  </head>
  <body>
    <div id="root"></div>
    <script type="module" src="/src/main.tsx"></script>
  </body>
</html>
```

- [ ] **Step 4: Run the frontend test and build commands and verify they pass**

Run: `cd frontend && bun run test && bun run build`

Expected:
- `PASS` for the Vitest suite
- `PASS` for the Vite build
- `priv/static/frontend/manifest.json` exists after the build

- [ ] **Step 5: Commit the frontend groundwork**

```bash
git add frontend/package.json frontend/vite.config.ts frontend/index.html frontend/vitest.config.ts frontend/src/test/setup.ts frontend/src/components/SessionList.test.tsx
git commit -m "test: add frontend packaging harness"
```

## Task 2: Replace the handwritten inbox shell with the built React frontend

**Files:**
- Create: `lib/prehen/build/artifacts.ex`
- Create: `lib/prehen_web/frontend_assets.ex`
- Create: `test/prehen/build/artifacts_test.exs`
- Create: `test/prehen_web/frontend_assets_test.exs`
- Modify: `lib/prehen_web/endpoint.ex`
- Modify: `lib/prehen_web/inbox_page.ex`
- Modify: `test/prehen_web/controllers/inbox_page_controller_test.exs`

- [ ] **Step 1: Write the failing Elixir tests for build paths and frontend asset tags**

```elixir
# test/prehen/build/artifacts_test.exs
defmodule Prehen.Build.ArtifactsTest do
  use ExUnit.Case, async: true

  alias Prehen.Build.Artifacts

  test "returns stable frontend and native artifact paths" do
    assert Artifacts.frontend_manifest_path() =~ "/priv/static/frontend/manifest.json"
    assert Artifacts.native_vfs_target_path() =~ "/priv/native/prehen-vfs"
  end
end
```

```elixir
# test/prehen_web/frontend_assets_test.exs
defmodule PrehenWeb.FrontendAssetsTest do
  use ExUnit.Case, async: true

  alias PrehenWeb.FrontendAssets

  test "renders stylesheet and module script tags from the manifest" do
    manifest = %{
      "index.html" => %{
        "file" => "assets/index-abc123.js",
        "css" => ["assets/index-abc123.css"]
      }
    }

    html = FrontendAssets.render_tags(manifest)

    assert html =~ ~s(href="/frontend/assets/index-abc123.css")
    assert html =~ ~s(src="/frontend/assets/index-abc123.js")
  end
end
```

- [ ] **Step 2: Run the focused Elixir tests and verify they fail**

Run: `mix test test/prehen/build/artifacts_test.exs test/prehen_web/frontend_assets_test.exs`

Expected: `FAIL` because `Prehen.Build.Artifacts` and `PrehenWeb.FrontendAssets` do not exist yet.

- [ ] **Step 3: Implement build path resolution and manifest-backed inbox HTML**

```elixir
# lib/prehen/build/artifacts.ex
defmodule Prehen.Build.Artifacts do
  @moduledoc false

  def repo_root, do: Path.expand("../..", __DIR__)
  def frontend_build_dir, do: Path.join(repo_root(), "priv/static/frontend")
  def frontend_manifest_path, do: Path.join(frontend_build_dir(), "manifest.json")
  def native_dir, do: Path.join(repo_root(), "priv/native")
  def native_vfs_target_path, do: Path.join(native_dir(), "prehen-vfs")
end
```

```elixir
# lib/prehen_web/frontend_assets.ex
defmodule PrehenWeb.FrontendAssets do
  @moduledoc false

  alias Prehen.Build.Artifacts

  def load_manifest do
    with {:ok, body} <- File.read(Artifacts.frontend_manifest_path()),
         {:ok, manifest} <- Jason.decode(body) do
      {:ok, manifest}
    end
  end

  def render_tags(manifest) do
    entry = Map.fetch!(manifest, "index.html")
    css_tags =
      entry
      |> Map.get("css", [])
      |> Enum.map_join("\n", &~s(<link rel="stylesheet" href="/frontend/#{&1}" />))

    script_tag = ~s(<script type="module" src="/frontend/#{entry["file"]}"></script>)

    Enum.join(Enum.reject([css_tags, script_tag], &(&1 == "")), "\n")
  end
end
```

```elixir
# lib/prehen_web/inbox_page.ex
defmodule PrehenWeb.InboxPage do
  @moduledoc false

  alias PrehenWeb.FrontendAssets

  def render do
    asset_tags =
      case FrontendAssets.load_manifest() do
        {:ok, manifest} -> FrontendAssets.render_tags(manifest)
        _ -> ~s(<script>document.body.innerText = "Frontend assets missing. Run mix prehen.build_frontend."</script>)
      end

    """
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Prehen Inbox</title>
        #{asset_tags}
      </head>
      <body>
        <div id="root"></div>
      </body>
    </html>
    """
  end
end
```

```elixir
# lib/prehen_web/endpoint.ex
plug(Plug.Static,
  at: "/",
  from: :prehen,
  only: ~w(frontend)
)
```

- [ ] **Step 4: Run the Elixir tests and verify the packaged inbox path works**

Run: `mix test test/prehen/build/artifacts_test.exs test/prehen_web/frontend_assets_test.exs`

Expected: `PASS`

Run: `cd frontend && bun run build && cd .. && mix test test/prehen_web/controllers/inbox_page_controller_test.exs`

Expected: `PASS` after updating or adding the inbox page controller test to assert the response contains `<div id="root"></div>` and a `/frontend/assets/` module script.

- [ ] **Step 5: Commit the packaged inbox runtime integration**

```bash
git add lib/prehen/build/artifacts.ex lib/prehen_web/frontend_assets.ex lib/prehen_web/endpoint.ex lib/prehen_web/inbox_page.ex test/prehen/build/artifacts_test.exs test/prehen_web/frontend_assets_test.exs test/prehen_web/controllers/inbox_page_controller_test.exs
git commit -m "feat: serve packaged react inbox"
```

## Task 3: Scaffold `native/vfs` and add tested product build tasks

**Files:**
- Create: `native/vfs/Cargo.toml`
- Create: `native/vfs/src/main.rs`
- Create: `native/vfs/tests/cli_smoke.rs`
- Create: `lib/mix/tasks/prehen.build_frontend.ex`
- Create: `lib/mix/tasks/prehen.build_vfs.ex`
- Create: `lib/mix/tasks/prehen.package.ex`
- Create: `test/mix/tasks/prehen.build_frontend_test.exs`
- Create: `test/mix/tasks/prehen.build_vfs_test.exs`
- Create: `Makefile`

- [ ] **Step 1: Write the failing native and Mix-task tests**

```rust
// native/vfs/tests/cli_smoke.rs
use std::process::Command;

#[test]
fn healthcheck_exits_successfully() {
    let output = Command::new(env!("CARGO_BIN_EXE_prehen-vfs"))
        .arg("healthcheck")
        .output()
        .expect("spawn prehen-vfs");

    assert!(output.status.success());
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "ok");
}
```

```elixir
# test/mix/tasks/prehen.build_frontend_test.exs
defmodule Mix.Tasks.Prehen.BuildFrontendTest do
  use ExUnit.Case, async: false

  test "raises when the frontend manifest is missing after the build command" do
    assert_raise RuntimeError, ~r/manifest/, fn ->
      Mix.Tasks.Prehen.BuildFrontend.run(["--skip-command"])
    end
  end
end
```

```elixir
# test/mix/tasks/prehen.build_vfs_test.exs
defmodule Mix.Tasks.Prehen.BuildVfsTest do
  use ExUnit.Case, async: false

  alias Prehen.Build.Artifacts

  test "computes the packaged VFS target under priv/native" do
    assert Artifacts.native_vfs_target_path() =~ "/priv/native/prehen-vfs"
  end
end
```

- [ ] **Step 2: Run the failing native and Mix-task tests**

Run: `cargo test --manifest-path native/vfs/Cargo.toml`

Expected: `FAIL` because the crate does not exist yet.

Run: `mix test test/mix/tasks/prehen.build_frontend_test.exs test/mix/tasks/prehen.build_vfs_test.exs`

Expected: `FAIL` because the Mix tasks do not exist yet.

- [ ] **Step 3: Implement the minimal VFS scaffold and product build tasks**

```toml
# native/vfs/Cargo.toml
[package]
name = "prehen-vfs"
version = "0.1.0"
edition = "2024"

[[bin]]
name = "prehen-vfs"
path = "src/main.rs"
```

```rust
// native/vfs/src/main.rs
fn main() {
    match std::env::args().nth(1).as_deref() {
        Some("healthcheck") => println!("ok"),
        _ => {
            eprintln!("usage: prehen-vfs healthcheck");
            std::process::exit(1);
        }
    }
}
```

```elixir
# lib/mix/tasks/prehen.build_frontend.ex
defmodule Mix.Tasks.Prehen.BuildFrontend do
  use Mix.Task

  alias Prehen.Build.Artifacts

  @shortdoc "Builds the packaged frontend"

  def run(args) do
    {opts, _argv, _invalid} = OptionParser.parse(args, switches: [skip_command: :boolean])

    unless opts[:skip_command] do
      {_, 0} = System.cmd("bun", ["run", "build"], cd: Path.join(Artifacts.repo_root(), "frontend"), into: IO.stream(:stdio, :line))
    end

    unless File.exists?(Artifacts.frontend_manifest_path()) do
      raise "frontend build finished without a manifest at #{Artifacts.frontend_manifest_path()}"
    end
  end
end
```

```elixir
# lib/mix/tasks/prehen.build_vfs.ex
defmodule Mix.Tasks.Prehen.BuildVfs do
  use Mix.Task

  alias Prehen.Build.Artifacts

  @shortdoc "Builds the packaged native VFS binary"

  def run(_args) do
    File.mkdir_p!(Artifacts.native_dir())

    {_, 0} =
      System.cmd("cargo", ["build", "--release"], cd: Path.join(Artifacts.repo_root(), "native/vfs"), into: IO.stream(:stdio, :line))
  end
end
```

```elixir
# lib/mix/tasks/prehen.package.ex
defmodule Mix.Tasks.Prehen.Package do
  use Mix.Task

  @shortdoc "Builds frontend and VFS artifacts before the Gateway release"

  def run(_args) do
    Mix.Task.run("prehen.build_frontend")
    Mix.Task.run("prehen.build_vfs")
  end
end
```

```make
# Makefile
.PHONY: test-gateway test-frontend test-vfs test-integration check build-gateway build-frontend build-vfs package

test-gateway:
	mix test

test-frontend:
	cd frontend && bun run test

test-vfs:
	cargo test --manifest-path native/vfs/Cargo.toml

test-integration:
	mix test --no-start test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen/agents/wrappers/pi_json_v1_contract_test.exs

check: test-gateway test-frontend test-vfs test-integration

build-gateway:
	mix compile

build-frontend:
	mix prehen.build_frontend

build-vfs:
	mix prehen.build_vfs

package:
	mix prehen.package
	mix release
```

- [ ] **Step 4: Run the new component build commands and verify they pass**

Run: `cargo test --manifest-path native/vfs/Cargo.toml`

Expected: `PASS`

Run: `mix test test/mix/tasks/prehen.build_frontend_test.exs test/mix/tasks/prehen.build_vfs_test.exs`

Expected: `PASS`

Run: `make check && make build-frontend && make build-vfs && make package`

Expected:
- all local component and integration tests pass through `make check`
- frontend build succeeds
- cargo build succeeds
- `mix release` succeeds with the packaged artifacts already staged

- [ ] **Step 5: Commit the native scaffold and build entrypoints**

```bash
git add native/vfs/Cargo.toml native/vfs/src/main.rs native/vfs/tests/cli_smoke.rs lib/mix/tasks/prehen.build_frontend.ex lib/mix/tasks/prehen.build_vfs.ex lib/mix/tasks/prehen.package.ex test/mix/tasks/prehen.build_frontend_test.exs test/mix/tasks/prehen.build_vfs_test.exs Makefile
git commit -m "build: add product build entrypoints"
```

## Task 4: Add local-first product CI and document the new workflow

**Files:**
- Create: `.github/workflows/product-ci.yml`
- Modify: `README.md`

- [ ] **Step 1: Write the failing CI and documentation assertions**

```md
## Product Build

- `make test-gateway`
- `make test-frontend`
- `make test-vfs`
- `make test-integration`
- `make check`
- `make build-frontend`
- `make build-vfs`
- `make package`
```

```yaml
# .github/workflows/product-ci.yml
name: product-ci
```

Add a README-focused test or verification note by extending the existing manual validation section with product build commands.

- [ ] **Step 2: Run the available verification commands and note the missing workflow/docs**

Run: `rg -n "make check|bun run test|product-ci" README.md .github/workflows`

Expected: no matches for the new product workflow yet.

- [ ] **Step 3: Implement path-aware CI and product build documentation**

```yaml
# .github/workflows/product-ci.yml
name: product-ci

on:
  push:
    branches: [main]
  pull_request:

jobs:
  gateway-test:
    if: contains(join(github.event.commits.*.modified, ' '), 'lib/') || github.event_name == 'pull_request'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: '1.19.0'
          otp-version: '27.0'
      - run: mix deps.get
      - run: mix test

  frontend-test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: oven-sh/setup-bun@v2
        with:
          bun-version: '1.2.20'
      - run: cd frontend && bun install --frozen-lockfile
      - run: make test-frontend

  vfs-test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: dtolnay/rust-toolchain@stable
      - run: make test-vfs

  package-test:
    needs: [gateway-test, frontend-test, vfs-test]
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: '1.19.0'
          otp-version: '27.0'
      - uses: oven-sh/setup-bun@v2
        with:
          bun-version: '1.2.20'
      - uses: dtolnay/rust-toolchain@stable
      - run: mix deps.get
      - run: cd frontend && bun install --frozen-lockfile
      - run: make check
      - run: make package
```

```md
## Product Build

Prehen now treats this repository as the product repository for:

- Gateway
- frontend
- VFS packaging

Component-level commands:

- `make test-gateway`
- `make test-frontend`
- `make test-vfs`
- `make test-integration`
- `make check`

Build and package commands:

- `make build-frontend`
- `make build-vfs`
- `make package`

The Rust agent remains a separate executable and is not packaged from this repository.

CI mirrors these same local commands. If a workflow cannot be run locally through `make`, `mix`, `bun`, or `cargo`, it should not be introduced as a CI-only path.
```

- [ ] **Step 4: Run the final targeted verification set**

Run:

```bash
cd frontend && bun install --frozen-lockfile && bun run test && bun run build
cd ..
cargo test --manifest-path native/vfs/Cargo.toml
mix test test/prehen/build/artifacts_test.exs test/prehen_web/frontend_assets_test.exs test/mix/tasks/prehen.build_frontend_test.exs test/mix/tasks/prehen.build_vfs_test.exs
make check
make test-gateway
```

Expected:
- Bun installs frontend dependencies locally with the checked-in lockfile
- frontend tests and build pass
- VFS scaffold tests pass
- Elixir build-path and mix-task tests pass
- the aggregate local test entrypoint passes through `make check`
- gateway test suite still passes

- [ ] **Step 5: Commit CI and documentation updates**

```bash
git add .github/workflows/product-ci.yml README.md
git commit -m "ci: add product repository build pipeline"
```

## Self-Review

Spec coverage check:

- product repository for Gateway, frontend, and VFS: covered by Tasks 1 through 4
- external agent remains separate: documented in Task 4 and preserved by scope
- independent test and build pipelines: covered by Tasks 1, 3, and 4
- Gateway-served packaged frontend: covered by Task 2
- native VFS scaffold and packaged path conventions: covered by Task 3
- path-aware CI and product assembly entrypoints: covered by Tasks 3 and 4
- Bun-based frontend dependency management and local-first workflows: covered by Tasks 1, 3, and 4

Placeholder scan:

- no `TODO` or `TBD`
- every task lists exact file paths
- every code-changing step includes concrete code snippets
- every verification step includes exact commands and expected results

Type consistency check:

- build path references consistently use `Prehen.Build.Artifacts`
- frontend manifest rendering consistently uses `PrehenWeb.FrontendAssets`
- native binary name is consistently `prehen-vfs`
- product entrypoints consistently use `make`, `mix prehen.*`, `bun`, and `cargo`
