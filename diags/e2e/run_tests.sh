#!/usr/bin/env bash
# Generic, reusable Go test runner with orchestrated Docker Compose E2E lifecycle.
# Canonical location: devops/diags/e2e/run_tests.sh
#
# Reads optional project overrides & hooks from `<repo>/test/e2e_project.sh`
# (or E2E_PROJECT_CONFIG).
#
# Usage:
#   run_tests.sh [--repo <dir>] [unit|minimal|int|stress|cleanup|all] [flags]

set -euo pipefail

E2E_ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REPO_ARG="${E2E_REPO_ROOT:-}"
PROJECT_CONFIG_ARG="${E2E_PROJECT_CONFIG:-}"
E2E_CLEANUP_MODE="${E2E_CLEANUP_MODE:-containers}" # containers | all
E2E_PULL_ARGS=()
mode=""

print_usage() {
    cat <<USAGE
Usage: $0 [unit|minimal|int|stress|cleanup|all] [options]

Actions:
  unit                    Run unit tests with -race (no Docker)
  minimal                 Build with minimal tag and run optional minimal smoke hook
  int|integration         Run docker_stack.sh --build, run integration tests (-race), tear down stack
  stress                  Run stress tests
  cleanup                 Invoke docker_stack.sh --cleanup directly
  all                     Run unit + minimal + int + stress (default)

Options:
  --repo <dir>                    Target repository root (default: current working directory)
  --project-config <file>         Override path to project e2e_project.sh hook file
  --cleanup-all, --clean-images   Delete both containers AND images (+ prune unused resources) after E2E
                                  (default teardown deletes containers/volumes only and keeps images)
  --no-pull                       Skip pulling remote image updates (pass --no-pull to docker_stack.sh)
  -h, --help                      Show this help message
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        unit|minimal|int|integration|stress|cleanup|all)
            mode="$1"
            shift
            ;;
        --repo)
            REPO_ARG="${2:?Missing directory after --repo}"
            shift 2
            ;;
        --project-config)
            PROJECT_CONFIG_ARG="${2:?Missing file path after --project-config}"
            shift 2
            ;;
        --cleanup-all|--clean-images)
            E2E_CLEANUP_MODE="all"
            shift
            ;;
        --no-pull)
            E2E_PULL_ARGS+=(--no-pull)
            shift
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            print_usage >&2
            exit 1
            ;;
    esac
done

raw_repo="${REPO_ARG:-${PWD}}"
if [[ ! -d "${raw_repo}" ]]; then
    echo "ERROR: Target repository directory does not exist: ${raw_repo}" >&2
    exit 1
fi
REPO_ROOT="$(cd "${raw_repo}" && pwd)"
export REPO_ROOT
cd "${REPO_ROOT}"

# Generic Go project defaults (overridable via e2e_project.sh or environment)
export CGO_ENABLED="${CGO_ENABLED:-1}"
PROJECT_CMD_PKG="${PROJECT_CMD_PKG:-./...}"
UNIT_TEST_PKG="${UNIT_TEST_PKG:-./...}"
INT_TEST_PKG="${INT_TEST_PKG:-./test/...}"
INT_BUILD_TAG="${INT_BUILD_TAG:-integration}"
INT_TIMEOUT="${INT_TIMEOUT:-10m}"
STRESS_TEST_PKG="${STRESS_TEST_PKG:-./test/...}"
STRESS_BUILD_TAG="${STRESS_BUILD_TAG:-stress}"
STRESS_TIMEOUT="${STRESS_TIMEOUT:-4m}"
MINIMAL_BUILD_TAG="${MINIMAL_BUILD_TAG:-minimal}"
DOCKER_STACK_SCRIPT="${DOCKER_STACK_SCRIPT:-${E2E_ENGINE_DIR}/docker_stack.sh}"

resolved_project_cfg="${PROJECT_CONFIG_ARG:-${REPO_ROOT}/test/e2e_project.sh}"
if [[ -f "${resolved_project_cfg}" ]]; then
    export E2E_PROJECT_CONFIG="${resolved_project_cfg}"
    # shellcheck disable=SC1090
    source "${resolved_project_cfg}"
fi

docker_stack_common_args=(--repo "${REPO_ROOT}")
if [[ -n "${E2E_PROJECT_CONFIG:-}" ]]; then
    docker_stack_common_args+=(--project-config "${E2E_PROJECT_CONFIG}")
fi

run_unit() {
    echo "=== Running unit tests (-race) in ${REPO_ROOT} ==="
    go test -race -count=1 "${UNIT_TEST_PKG}"
}

run_minimal() {
    echo "=== Verifying build tag (-tags=${MINIMAL_BUILD_TAG}) in ${REPO_ROOT} ==="
    local tmp_dir tmp_bin build_bin
    tmp_dir="$(mktemp -d)"
    tmp_bin="${tmp_dir}/minimal_bin"
    case "$(uname -s 2>/dev/null || echo Linux)" in
        MINGW*|MSYS*|CYGWIN*) tmp_bin="${tmp_bin}.exe" ;;
    esac
    if command -v cygpath >/dev/null 2>&1; then
        build_bin="$(cygpath -m "${tmp_bin}")"
    else
        build_bin="${tmp_bin}"
    fi
    go build -tags "${MINIMAL_BUILD_TAG}" -o "${build_bin}" "${PROJECT_CMD_PKG}"
    echo "Minimal binary size: $(wc -c < "${tmp_bin}") bytes"
    if declare -F run_minimal_smoke_test >/dev/null 2>&1; then
        run_minimal_smoke_test "${tmp_bin}" "${build_bin}"
    fi
    rm -rf "${tmp_dir}"
}

run_integration() {
    if [[ ! -f "${DOCKER_STACK_SCRIPT}" ]]; then
        echo "ERROR: Docker stack manager script not found: ${DOCKER_STACK_SCRIPT}" >&2
        return 1
    fi

    export E2E_STATE_DIR
    E2E_STATE_DIR="$(mktemp -d)"

    cleanup_orchestrated_stack() {
        if [[ -n "${E2E_STATE_DIR:-}" ]]; then
            local cleanup_flag="--cleanup-containers"
            if [[ "${E2E_CLEANUP_MODE}" == "all" ]]; then
                cleanup_flag="--cleanup"
            fi
            E2E_STATE_DIR="${E2E_STATE_DIR}" "${DOCKER_STACK_SCRIPT}" \
                "${docker_stack_common_args[@]}" "${cleanup_flag}" || true
        fi
    }
    trap cleanup_orchestrated_stack EXIT INT TERM

    "${DOCKER_STACK_SCRIPT}" "${docker_stack_common_args[@]}" --build ${E2E_PULL_ARGS[@]+"${E2E_PULL_ARGS[@]}"}

    local env_file="${E2E_STATE_DIR}/stack.env"
    if [[ -f "${env_file}" ]]; then
        # shellcheck disable=SC1090
        source "${env_file}"
    fi

    echo "=== Running live E2E integration tests (-race -tags=${INT_BUILD_TAG}) ==="
    go test -race "${INT_TEST_PKG}" -tags="${INT_BUILD_TAG}" -count=1 -v -timeout="${INT_TIMEOUT}"
}

run_stress() {
    echo "=== Running stress tests (-tags=${STRESS_BUILD_TAG}) ==="
    go test "${STRESS_TEST_PKG}" -tags="${STRESS_BUILD_TAG}" -count=1 -v -timeout="${STRESS_TIMEOUT}"
}

run_cleanup() {
    "${DOCKER_STACK_SCRIPT}" "${docker_stack_common_args[@]}" --cleanup
}

case "${mode:-all}" in
    unit)
        run_unit
        ;;
    minimal)
        run_minimal
        ;;
    int|integration)
        run_integration
        ;;
    stress)
        run_stress
        ;;
    cleanup)
        run_cleanup
        ;;
    all|"")
        run_unit
        echo ""
        run_minimal
        echo ""
        run_integration
        echo ""
        run_stress
        ;;
esac
