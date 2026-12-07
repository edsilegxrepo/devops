# Reusable Docker Compose E2E Testing Framework (`diags/e2e/`)

A generic, project-agnostic **Docker Compose + Go E2E runner** designed to standardize real-dependency integration testing across repositories without per-project bash boilerplate or mocked infrastructure.

---

## 1. Architecture Overview & Design Principles

```text
+---------------------------------------------------------------------------------------------------+
|                                   devops/diags/e2e/ (Shared Engine)                               |
|                                                                                                   |
|  run_tests.sh [--repo <dir>] [unit|minimal|int|stress|cleanup|all] [flags]                        |
|       │                                                                                           |
|       ├──▶ unit / minimal / stress  ──▶  go test / go build in REPO_ROOT                         |
|       │                                                                                           |
|       └──▶ int (orchestrated lifecycle)                                                           |
|               ├──▶ 1. Trap EXIT/INT/TERM cleanup (--cleanup-containers default | --cleanup-all)  |
|               ├──▶ 2. docker_stack.sh --build                                                     |
|               │       ├── Auto-detect Docker backend (native Linux OR Windows `wsl docker`)       |
|               │       ├── Pre-clean any stale containers/volumes                                  |
|               │       ├── Pull image updates (`--policy always` by default)                       |
|               │       ├── Run `<repo>/test/e2e_project.sh` hook: `e2e_prepare_stack()`             |
|               │       ├── Start all services: `docker compose up -d --build --wait`               |
|               │       └── Run hook `e2e_finalize_stack()` -> write `${E2E_STATE_DIR}/stack.env`   |
|               ├──▶ 3. Source `stack.env` + run `go test -race -tags=integration`                  |
|               └──▶ 4. Automatic teardown on exit (containers/volumes OR + images & system prune)  |
+---------------------------------------------------------------------------------------------------+
                                               ▲
                                               │ loads project config & hooks
+---------------------------------------------------------------------------------------------------+
|                                     <project>/test/ (Project-Owned)                               |
|  • compose.yaml       — Real container dependencies with ephemeral ports & healthchecks            |
|  • e2e_project.sh     — Project variables, build tags, `e2e_prepare_stack`, `e2e_finalize_stack`  |
|  • fixtures/          — Optional helper binaries/configs/seeds mounted via Compose volumes        |
|  • *_test.go          — Go E2E tests (`//go:build integration`) consuming `E2E_*` env vars        |
|  • run_tests.sh       — Optional thin 15-line shim forwarding to `devops/diags/e2e/run_tests.sh`  |
+---------------------------------------------------------------------------------------------------+
```

### Core Guarantees
1. **Zero In-Process Dependency Mocks:** Applications test against real containers (`postgres`, `mysql`, `mongo`, `redis`, `nginx`, `coredns`, `fake-gcs-server`, sidecar daemons, etc.).
2. **All Container Lifecycle in Bash/Compose:** Go integration tests never pull images, call `docker run`, or manage daemon teardown; they simply read exported `E2E_*` addresses/credentials from the environment and `t.Skip()` cleanly if `E2E_LIVE_STACK != "1"`.
3. **Always Up-to-Date Images by Default:** `docker_stack.sh --build` defaults to `--pull always` (`E2E_PULL_POLICY=always`), ensuring CI and developer runs pick up image updates automatically (`--no-pull` opts into local cache).
4. **Safe Default Cleanup + Explicit Full Reclaim:** By default, E2E runs delete all containers, networks, and test volumes while keeping pulled images cached for fast re-runs. Passing `--cleanup-all` (or running `cleanup` / `docker_stack.sh --cleanup`) additionally deletes pulled images and prunes wasted Docker resources (`docker system prune -f --volumes`).
5. **Cross-Platform Environments (Linux Native + Windows Cygwin / MSYS / WSL):**
   - **Linux:** Native Bash + Native Docker Engine / Compose (`docker compose`).
   - **Windows (`Cygwin` / `MSYS` / `Git Bash`):** Host Bash executes native Windows `go` while delegating all container lifecycle commands to `wsl docker compose` (automatically disabling MSYS POSIX path conversion via `MSYS_NO_PATHCONV=1`, converting host state dirs with `cygpath -m`, resolving Compose paths via `wslpath -a`, discovering the WSL host IP via `wsl hostname -I`, and isolating WSL `wincred.exe` stalls).
   - **Windows (`WSL2 Bash`):** Runs Linux-native Bash + Docker directly inside WSL2.

---

## 2. Directory Layout & Normalized Project Structure

### 2.1 Shared DevOps E2E Engine (`devops/diags/e2e/`)

```text
devops/diags/e2e/
├── docker_stack.sh               # Compose container lifecycle & helper library
├── run_tests.sh                  # Multi-stage Go test runner orchestrating docker_stack.sh
├── templates/
│   ├── compose.yaml              # Reusable starter Docker Compose template
│   ├── e2e_project.sh            # Reusable starter project config & lifecycle hook template
│   ├── run_tests.sh              # Reusable project-level shim delegating to devops/diags/e2e/run_tests.sh
│   └── test/                     # Reusable Go test scaffolding (stdlib-only)
│       ├── helpers.go            # Port allocation, binary build/CLI/server helpers, secret files
│       ├── live_e2e_test.go      # Starter `//go:build integration` suite template
│       └── stress_test.go        # Starter `//go:build stress` concurrency template
└── README.md                     # This documentation
```

### 2.2 Normalized Consumer Repository Layout (Unit vs `test/`)

Every Go repository adopting this framework follows a strict separation between fast offline unit tests and containerized E2E/stress suites:

```text
<project>/
├── cmd/<app>/main.go
├── internal/<pkg>/
│   ├── foo.go
│   └── foo_test.go               # Untagged unit tests (`go test -race ./...`, zero Docker)
├── pkg/<lib>/
│   ├── bar.go
│   └── bar_test.go               # Untagged unit tests (`go test -race ./...`, zero Docker)
└── test/
    ├── compose.yaml              # Project's real containerized dependencies + healthchecks
    ├── e2e_project.sh            # Hooks (`e2e_prepare_stack`, `e2e_finalize_stack`, `run_minimal_smoke_test`)
    ├── run_tests.sh              # Thin project shim delegating to devops/diags/e2e/run_tests.sh
    ├── helpers.go                # `//go:build integration || stress` (scaffolded from templates/test/)
    ├── fixtures/                 # Optional seed files or standalone fixture daemons built for containers
    ├── *_test.go                 # `//go:build integration` live container E2E suites
    └── *_stress_test.go          # `//go:build stress` high-concurrency load tests
```

| Layer | Location | Build Tag | Triggered By | Dependencies |
|---|---|---|---|---|
| **Unit** | Alongside code (`<pkg>/*_test.go`) | *(none)* | `./test/run_tests.sh unit` / `go test -race ./...` | In-memory / offline only |
| **Minimal Smoke** | `e2e_project.sh` (`run_minimal_smoke_test`) | `minimal` | `./test/run_tests.sh minimal` | Zero Docker |
| **Live Integration / E2E** | `test/*_test.go`, `test/helpers.go` | `integration` | `./test/run_tests.sh int` | Live Docker Compose stack (`E2E_LIVE_STACK=1`) |
| **Stress / Concurrency** | `test/*_stress_test.go`, `test/helpers.go` | `stress` | `./test/run_tests.sh stress` | Bounded local/parallel workers |

---

## 3. Prerequisites & Supported Matrix

| Environment | Shell | Docker Backend | Go Toolchain Path Handling |
|---|---|---|---|
| **Linux Native** | `bash` | Native `docker compose` (`127.0.0.1`) | Direct POSIX paths |
| **Windows WSL2** | `wsl bash` | WSL Docker Engine (`127.0.0.1`) | Direct Linux POSIX paths |
| **Windows MSYS / Git Bash** | `bash` (`MINGW*` / `MSYS*`) | `wsl docker compose` (`E2E_DOCKER_HOST` via `wsl hostname -I`) | Auto `MSYS_NO_PATHCONV=1` for `wsl`; `cygpath -m` (`E2E_HOST_STATE_DIR`) for Windows `go.exe` |
| **Windows Cygwin** | `bash` (`CYGWIN*`) | `wsl docker compose` (`E2E_DOCKER_HOST` via `wsl hostname -I`) | `cygpath -m` (`E2E_HOST_STATE_DIR`) for Windows `go.exe` |

> [!TIP]
> **Windows Developers:** All three Bash flavors (`Cygwin`, `MSYS / Git Bash`, and `WSL bash`) are supported with `wsl docker` for container work — never wrap Docker E2E lifecycles in PowerShell.

---

## 4. Onboarding a New Project (3-Step Setup)

### Step 1: Copy Templates into `<project>/test/`

```bash
cp /path/to/devops/diags/e2e/templates/compose.yaml         /path/to/<project>/test/compose.yaml
cp /path/to/devops/diags/e2e/templates/e2e_project.sh       /path/to/<project>/test/e2e_project.sh
cp /path/to/devops/diags/e2e/templates/run_tests.sh         /path/to/<project>/test/run_tests.sh
cp /path/to/devops/diags/e2e/templates/test/helpers.go      /path/to/<project>/test/helpers.go
cp /path/to/devops/diags/e2e/templates/test/live_e2e_test.go /path/to/<project>/test/live_e2e_test.go
cp /path/to/devops/diags/e2e/templates/test/stress_test.go  /path/to/<project>/test/stress_test.go
chmod +x /path/to/<project>/test/run_tests.sh /path/to/<project>/test/e2e_project.sh
```

Customize:
- **`test/compose.yaml`**: Add your project's real dependency containers (`postgres`, `redis`, `kafka`, `nginx`, etc.).
  - Bind every host port with `"${E2E_PUBLISH_BIND:-127.0.0.1}::<container_port>"` (empty host port triggers ephemeral assignment).
  - Attach `labels: { "${E2E_LABEL:-<project>.e2e=true}": "true" }` on every service and volume.
  - Define `healthcheck:` blocks so `docker compose up -d --wait` blocks until every dependency is truly ready to accept connections.
- **`test/e2e_project.sh`**: Set `E2E_PROJECT`, `PROJECT_CMD_PKG`, build tags, and implement `e2e_prepare_stack` (optional) + `e2e_finalize_stack` calling `write_stack_env`.

### Step 2: Write Tag-Isolated Live Go Integration Tests

Gate live tests behind `//go:build integration` so normal `go test ./...` runs stay fast and Docker-free:

```go
//go:build integration
// +build integration

package test

import (
    "os"
    "testing"
)

func TestLiveServiceIntegration(t *testing.T) {
    if os.Getenv("E2E_LIVE_STACK") != "1" {
        t.Skip("Skipping live E2E test: run via devops/diags/e2e/run_tests.sh int")
    }
    httpURL := os.Getenv("E2E_HTTP_URL")
    pgAddr := os.Getenv("E2E_PG_ADDR")
    // Run real compiled CLI / server workflows against httpURL and pgAddr...
}
```

### Step 3: Execute Directly or Add a Thin Shim

Option A — Run the DevOps engine directly against any repository:
```bash
/path/to/devops/diags/e2e/run_tests.sh --repo /path/to/<project> all
```

Option B — Use the copied project shim at `<project>/test/run_tests.sh` (from `templates/run_tests.sh`), which discovers `$DEVOPS_HOME/diags/e2e`, `<repo>/.devops/diags/e2e`, `<repo>/../../private/devops/diags/e2e`, or `<repo>/../devops/diags/e2e` automatically:
```bash
./test/run_tests.sh all
```

---

## 5. CLI & Flag Reference

### 5.1 `run_tests.sh`

```text
run_tests.sh [action] [options]
```

| Action | Behavior |
|---|---|
| `all` *(default)* | Executes `unit` → `minimal` → `int` → `stress` sequentially |
| `unit` | Runs `go test -race -count=1 ${UNIT_TEST_PKG}` (no Docker) |
| `minimal` | Builds `${PROJECT_CMD_PKG}` with `-tags ${MINIMAL_BUILD_TAG}` and runs optional `run_minimal_smoke_test` |
| `int` / `integration` | Runs `docker_stack.sh --build`, sources `stack.env`, executes `go test -race ${INT_TEST_PKG} -tags=${INT_BUILD_TAG}`, tears down on `EXIT`/`INT`/`TERM` |
| `stress` | Executes `go test ${STRESS_TEST_PKG} -tags=${STRESS_BUILD_TAG}` |
| `cleanup` | Invokes `docker_stack.sh --cleanup` directly to wipe containers, volumes, networks, images, and prune Docker |

| Flag | Effect |
|---|---|
| `--repo <dir>` | Target repository root (defaults to `$PWD`) |
| `--project-config <file>` | Override path to `e2e_project.sh` |
| `--cleanup-all`, `--clean-images` | Override default teardown after `int`/`all`: delete **both containers and images** + run `docker system prune -f --volumes` |
| `--no-pull` | Pass `--no-pull` to `docker_stack.sh` (uses cached local images without remote registry check) |
| `-h`, `--help` | Print usage |

**Examples:**
```bash
# Full test pipeline; tears down containers & volumes on finish, keeps images cached
./test/run_tests.sh all

# Integration tests only, using offline cached images
./test/run_tests.sh int --no-pull

# CI / clean-slate mode: pull latest images, run full E2E, delete containers + images + prune Docker
./test/run_tests.sh all --cleanup-all

# Drive another repo directly without touching it
/path/to/devops/diags/e2e/run_tests.sh --repo /path/to/other-service int --cleanup-all
```

### 5.2 `docker_stack.sh`

Can also be driven standalone for interactive debugging of containerized fixtures:

| Flag | Behavior |
|---|---|
| `--build` | Pre-clean stale stack, pull updated images (`--policy always` by default), run `e2e_prepare_stack`, start Compose (`up -d --build --wait`), run `e2e_finalize_stack` |
| `--cleanup-containers` | Run `compose down -v --remove-orphans`, force-remove labeled stray containers, remove `${E2E_STATE_DIR}` |
| `--cleanup` | Run `compose down -v --rmi all --remove-orphans`, remove labeled containers + `${E2E_STATE_DIR}`, prune containers/volumes/networks/images & `docker system prune -f --volumes` |
| `--repo <dir>` | Target repository root |
| `--project-config <file>` | Override `e2e_project.sh` path |
| `--no-pull` / `--pull <always\|missing>` | Override pull policy |

---

## 6. Project Configuration & Hook Contract (`test/e2e_project.sh`)

### Configuration Variables

| Variable | Default in Engine | Purpose |
|---|---|---|
| `E2E_PROJECT` | `<repo-basename>-e2e` | Docker Compose project name (`-p`) |
| `E2E_LABEL` | `${E2E_PROJECT}.e2e=true` | Label applied to all containers & volumes for leak-proof cleanup |
| `E2E_COMPOSE_REL` | `test/compose.yaml` | Compose file path relative to `REPO_ROOT` |
| `E2E_COMPOSE_PROFILES` | `()` (empty array) | Extra Compose profiles included in `pull` and `down` (e.g. `("setup")`) |
| `E2E_PULL_POLICY` | `always` | Compose pull policy (`always` auto-updates; `missing` uses cache) |
| `E2E_WAIT_TIMEOUT` | `90` | Seconds `up --wait` waits for all container healthchecks |
| `E2E_STATE_DIR` | `/tmp/${E2E_PROJECT}-state` | Temporary host dir for `stack.env`, extracted certs/artifacts (`run_tests.sh` sets a unique `mktemp -d`) |
| `E2E_ENV_FILE` | `${E2E_STATE_DIR}/stack.env` | Generated shell script sourced prior to `go test` |
| `PROJECT_CMD_PKG` | `./...` | Package passed to `go build -tags ${MINIMAL_BUILD_TAG}` |
| `UNIT_TEST_PKG` / `INT_TEST_PKG` / `STRESS_TEST_PKG` | `./...` / `./test/...` | Go test target packages |
| `INT_BUILD_TAG` / `STRESS_BUILD_TAG` / `MINIMAL_BUILD_TAG` | `integration` / `stress` / `minimal` | Build tags for each phase |

### Helper Functions Exported to Hooks

When `docker_stack.sh` invokes your hooks (`cd` is already set to `${REPO_ROOT}`), these helpers are in scope:

- `dkr <args...>`: Executes `docker` natively or via `wsl docker` (with headless `DOCKER_CONFIG` fallback).
- `dkr_compose <args...>`: Runs `docker compose -f <resolved_compose> -p ${E2E_PROJECT} <args...>`.
- `compose_mapped_port <service> <container_port> [proto]`: Returns the allocated host port (`compose_mapped_port dns 53 udp` for UDP!).
- `wait_tcp <label> <host> <port> [timeout_sec]`: Host-side `/dev/tcp` wait helper for scratch containers without a shell for healthchecks (e.g., CoreDNS, `fake-gcs-server`).
- `e2e_linux_arch`: Maps Docker daemon host arch (`amd64` / `arm64`) for cross-compiling Linux fixture binaries.
- `write_stack_env <file> "KEY=VAL" ...`: Safely writes `0600` `export KEY=...` declarations into `stack.env` and exports them in the active shell.

### Hook Execution Order

1. **`run_minimal_smoke_test "<tmp_bin_path>"`** *(during `minimal`)*: receives path to the freshly built `-tags=${MINIMAL_BUILD_TAG}` binary.
2. **`e2e_prepare_stack()`** *(during `docker_stack.sh --build`, after `pull` and before `up --wait`)*: build Linux helper fixtures, start any bootstrap service whose mapped port must be embedded into generated config/PKI, and seed named Compose volumes via `dkr_compose run --rm --no-deps -T init ...`.
   > [!IMPORTANT]
   > Because `start_e2e_stack` deletes all old containers beforehand and runs `dkr_compose up -d --build --remove-orphans --wait` afterward without `--force-recreate`, any bootstrap service started during `e2e_prepare_stack` (such as an OCSP responder whose mapped port is baked into TLS certs) **keeps its port mapping** across `up --wait`.
3. **`e2e_finalize_stack()`** *(after all services are healthy)*: collect ephemeral host ports with `compose_mapped_port`, export credentials/URLs via `write_stack_env "${E2E_ENV_FILE}" ...`.

---

## 7. Copying Artifacts Safely Across Windows/WSL Containers

Never bind-mount Windows host temp paths directly into WSL Docker Compose volumes (`-v /mnt/f/TEMP:...` breaks across Windows `go.exe` vs WSL2). Instead, use **Docker Compose named volumes (`e2e-data`) + `init` container stdio streaming**:

```bash
# Push a compiled fixture binary into named volume `e2e-data`
dkr_compose run --rm --no-deps -T init \
    sh -c 'mkdir -p /e2e/bin && cat > /e2e/bin/mytool && chmod 0755 /e2e/bin/mytool' < "${E2E_STATE_DIR}/mytool"

# Pull generated CA cert / fixture out of `e2e-data` to the host
dkr_compose run --rm --no-deps -T init cat /e2e/pki/ca.crt > "${E2E_STATE_DIR}/ca.crt"
```

This works identically across Linux Docker, macOS Docker Desktop, and Windows WSL2 + Rancher Desktop with zero path-translation bugs.

---

## 8. GitHub Actions CI Integration

Since `edsilegxrepo/devops` is public, CI workflows can check it out alongside the project and run clean-slate E2E with `--cleanup-all`:

```yaml
jobs:
  e2e:
    runs-on: ubuntu-24.04
    steps:
      - name: Checkout project
        uses: actions/checkout@v4

      - name: Checkout shared DevOps E2E runner
        uses: actions/checkout@v4
        with:
          repository: edsilegxrepo/devops
          path: .devops

      - name: Set up Go
        uses: actions/setup-go@v5
        with:
          go-version-file: go.mod

      - name: Run full unit + minimal + live Docker E2E + stress suite
        run: .devops/diags/e2e/run_tests.sh --repo . all --cleanup-all
```

---

## 9. Troubleshooting

| Symptom | Cause & Fix |
|---|---|
| `docker compose port ... "53/udp": strconv.ParseUint invalid syntax` | Docker Compose `port` takes `--protocol udp <svc> <port>` rather than `/udp` suffix. Always call `compose_mapped_port dns 53 udp`. |
| `docker-credential-wincred.exe: executable file not found` | Automatically mitigated by `docker_stack.sh`, which detects `wincred.exe` in WSL `~/.docker/config.json` and isolates `DOCKER_CONFIG` when headless. |
| Mongo healthcheck fails with `Error parsing command line: unrecognized option: -p...` | `mongosh` rejects `-pPass` without whitespace. Always use `--password "$${MONGO_INITDB_ROOT_PASSWORD}"` inside Compose `CMD-SHELL`. |
| Nginx `302 /redirect` redirects to `http://127.0.0.1/health` (port 80) | Nginx enables `absolute_redirect on` by default, stripping mapped ephemeral ports. Add `absolute_redirect off;` in `nginx.conf`. |
| Windows `--secret-key-file` / `--db-dsn-file` fails file-security checks in tests | Windows protected-file validation blocks `%TEMP%` and `\temp\` path segments. Create secret files for tests outside `os.TempDir()` (cleaned up via `t.Cleanup`). |
