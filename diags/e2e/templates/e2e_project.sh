#!/usr/bin/env bash
# shellcheck disable=SC2034 # Sourced by devops/diags/e2e/run_tests.sh and docker_stack.sh
# Template project configuration and lifecycle hooks for devops/diags/e2e.
# Copy to <repo>/test/e2e_project.sh and adapt variables and hooks to your project.
#
# Both docker_stack.sh and run_tests.sh source this file automatically after resolving REPO_ROOT.

# --- 1. Docker Compose Identity & Orchestration ---
E2E_PROJECT="myapp-e2e"
E2E_LABEL="myapp.e2e=true"
E2E_COMPOSE_REL="test/compose.yaml"
# Compose profiles included in `pull` and `down` (e.g. ("setup") for one-shot init containers).
E2E_COMPOSE_PROFILES=("setup")
# Max seconds `docker compose up -d --wait` waits for all healthchecks.
E2E_WAIT_TIMEOUT="90"
# Override pull behavior if desired ("always" auto-updates images by default; "missing" uses cache).
# E2E_PULL_POLICY="always"

# --- 2. Go Test Runner Configuration ---
PROJECT_CMD_PKG="./cmd/myapp"
UNIT_TEST_PKG="./..."
INT_TEST_PKG="./test/..."
INT_BUILD_TAG="integration"
INT_TIMEOUT="10m"
STRESS_TEST_PKG="./test/..."
STRESS_BUILD_TAG="stress"
STRESS_TIMEOUT="4m"
MINIMAL_BUILD_TAG="minimal"

# --- 3. Optional Lifecycle Hooks ---

# Optional: validate the `-tags=${MINIMAL_BUILD_TAG}` binary after build.
# Comment out or omit if your project does not support a minimal build tag smoke test.
run_minimal_smoke_test() {
  local bin_path="$1"
  "${bin_path}" --version
}

# Optional: run BEFORE `docker compose up -d --wait` (after images are pulled and stale stack is gone).
# Ideal for generating secrets, PKI certs, building fixture containers/binaries, or seeding `e2e-data`.
e2e_prepare_stack() {
  E2E_DB_PASS="E2eTestPass2026!"
  E2E_REDIS_PASS="E2eRedisPass2026!"
  export E2E_DB_PASS E2E_REDIS_PASS

  # Example: populate e2e-data using an `init` service in compose.yaml:
  # dkr_compose run --rm --no-deps -T init sh -c 'echo "ready" > /e2e/marker'
}

# Optional: run AFTER all Compose services pass healthchecks.
# Inspect dynamically mapped host ports via `compose_mapped_port <service> <port> [tcp|udp]`,
# perform any extra scratch-container TCP checks via `wait_tcp`, and emit `stack.env` via `write_stack_env`.
e2e_finalize_stack() {
  local http_port pg_port redis_port
  http_port="$(compose_mapped_port http 80)"
  pg_port="$(compose_mapped_port pg 5432)"
  redis_port="$(compose_mapped_port redis 6379)"

  # Export variables into ${E2E_ENV_FILE} so `run_tests.sh` sources them for `go test`.
  write_stack_env "${E2E_ENV_FILE}" \
    "E2E_LIVE_STACK=1" \
    "E2E_DOCKER_HOST=${E2E_DOCKER_HOST}" \
    "E2E_HTTP_URL=http://${E2E_DOCKER_HOST}:${http_port}" \
    "E2E_PG_ADDR=${E2E_DOCKER_HOST}:${pg_port}" \
    "E2E_REDIS_ADDR=${E2E_DOCKER_HOST}:${redis_port}" \
    "E2E_DB_PASS=${E2E_DB_PASS}" \
    "E2E_REDIS_PASS=${E2E_REDIS_PASS}"

  echo "=== ${E2E_PROJECT} Ready ==="
  echo "  HTTP=http://${E2E_DOCKER_HOST}:${http_port} PG=${E2E_DOCKER_HOST}:${pg_port} Redis=${E2E_DOCKER_HOST}:${redis_port}"
}
