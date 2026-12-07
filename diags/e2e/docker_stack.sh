#!/usr/bin/env bash
# Generic, reusable Docker Compose lifecycle manager for E2E integration tests.
# Canonical location: devops/diags/e2e/docker_stack.sh
#
# Supports native Docker Compose on Linux/macOS and `wsl docker compose` on Windows.
# Loads project defaults and optional lifecycle hooks from `<repo>/test/e2e_project.sh`
# (or E2E_PROJECT_CONFIG).
#
# CLI actions:
#   --build               Auto-update/pull images, run prepare hook, build & start containers, export env
#   --cleanup-containers  Stop and delete containers, networks, volumes, and temp state (images kept)
#   --cleanup             Stop and delete containers, networks, volumes, images, and prune unused resources

E2E_ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Defaults populated lazily by init_stack_config after --repo is parsed.
E2E_REPO_ARG="${E2E_REPO_ROOT:-}"
E2E_PULL_POLICY="${E2E_PULL_POLICY:-always}"
E2E_DOCKER_MODE=""
E2E_DOCKER_HOST=""
E2E_PUBLISH_BIND="127.0.0.1"
E2E_DOCKER_CFG=""
E2E_COMPOSE_FILE=""
E2E_STACK_CONFIG_LOADED=0

e2e_host_path() {
    local p="$1"
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "${p}"
    else
        echo "${p}"
    fi
}

init_stack_config() {
    if [[ "${E2E_STACK_CONFIG_LOADED}" == "1" ]]; then
        return 0
    fi
    local raw_repo="${E2E_REPO_ARG:-${PWD}}"
    if [[ ! -d "${raw_repo}" ]]; then
        echo "ERROR: Target repository directory does not exist: ${raw_repo}" >&2
        return 1
    fi
    REPO_ROOT="$(cd "${raw_repo}" && pwd)"
    export REPO_ROOT

    local default_project
    default_project="$(basename "${REPO_ROOT}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')-e2e"
    E2E_PROJECT="${E2E_PROJECT:-${default_project}}"
    E2E_LABEL="${E2E_LABEL:-${E2E_PROJECT}.e2e=true}"
    E2E_COMPOSE_REL="${E2E_COMPOSE_REL:-test/compose.yaml}"
    E2E_WAIT_TIMEOUT="${E2E_WAIT_TIMEOUT:-90}"
    E2E_STATE_DIR="${E2E_STATE_DIR:-/tmp/${E2E_PROJECT}-state}"
    E2E_HOST_STATE_DIR="$(e2e_host_path "${E2E_STATE_DIR}")"
    export E2E_HOST_STATE_DIR
    E2E_ENV_FILE="${E2E_ENV_FILE:-${E2E_STATE_DIR}/stack.env}"

    if [[ -z "${E2E_COMPOSE_PROFILES+x}" ]]; then
        E2E_COMPOSE_PROFILES=()
    fi

    E2E_PROJECT_CONFIG="${E2E_PROJECT_CONFIG:-${REPO_ROOT}/test/e2e_project.sh}"
    if [[ -f "${E2E_PROJECT_CONFIG}" ]]; then
        # shellcheck disable=SC1090
        source "${E2E_PROJECT_CONFIG}"
    fi

    E2E_STACK_CONFIG_LOADED=1
}

run_wsl() {
    # Disable MSYS/Git-Bash POSIX-to-Windows path mangling for Linux paths passed to wsl.exe
    # and forward exported E2E_* variables (e.g. E2E_PUBLISH_BIND, E2E_DB_PASS) across the WSL boundary.
    local wsl_env="${WSLENV:-}"
    local var
    while IFS= read -r var; do
        [[ -n "${var}" ]] || continue
        case ":${wsl_env}:" in
            *":${var}:"*|*":${var}/"*) ;;
            *) wsl_env="${wsl_env:+${wsl_env}:}${var}" ;;
        esac
    done < <(compgen -e E2E_ 2>/dev/null || true)

    WSLENV="${wsl_env}" MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' wsl "$@"
}

dkr() {
    if [[ "${E2E_DOCKER_MODE}" == "wsl" ]]; then
        if [[ -n "${E2E_DOCKER_CFG}" ]]; then
            run_wsl env "DOCKER_CONFIG=${E2E_DOCKER_CFG}" docker "$@"
        else
            run_wsl docker "$@"
        fi
    else
        if [[ -n "${E2E_DOCKER_CFG}" ]]; then
            DOCKER_CONFIG="${E2E_DOCKER_CFG}" docker "$@"
        else
            docker "$@"
        fi
    fi
}

dkr_compose() {
    dkr compose -f "${E2E_COMPOSE_FILE}" -p "${E2E_PROJECT}" "$@"
}

dkr_compose_profiles() {
    local args=()
    local prof
    if (( ${#E2E_COMPOSE_PROFILES[@]} > 0 )); then
        for prof in "${E2E_COMPOSE_PROFILES[@]}"; do
            args+=(--profile "${prof}")
        done
        dkr_compose "${args[@]}" "$@"
    else
        dkr_compose "$@"
    fi
}

detect_docker_backend() {
    init_stack_config
    local uname_s
    uname_s="$(uname -s 2>/dev/null || echo Linux)"
    local local_compose="${REPO_ROOT}/${E2E_COMPOSE_REL}"

    if [[ ! -f "${local_compose}" ]]; then
        echo "ERROR: Compose file not found: ${local_compose}" >&2
        return 1
    fi

    if [[ "${uname_s}" == MINGW* || "${uname_s}" == MSYS* || "${uname_s}" == CYGWIN* ]]; then
        if [[ "${E2E_DOCKER_MODE:-}" != "native" ]] && command -v wsl >/dev/null 2>&1 && run_wsl docker info >/dev/null 2>&1; then
            E2E_DOCKER_MODE="wsl"
            E2E_DOCKER_HOST="$(run_wsl hostname -I | awk '{print $1}' | tr -d '\r\n')"
            if [[ -z "${E2E_DOCKER_HOST}" ]]; then
                E2E_DOCKER_HOST="127.0.0.1"
            fi
            E2E_PUBLISH_BIND="0.0.0.0"
            local win_compose="${local_compose}"
            if command -v cygpath >/dev/null 2>&1; then
                win_compose="$(cygpath -m "${local_compose}")"
            fi
            E2E_COMPOSE_FILE="$(run_wsl wslpath -a "${win_compose}" | tr -d '\r\n')"
        elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
            E2E_DOCKER_MODE="native"
            E2E_DOCKER_HOST="127.0.0.1"
            E2E_PUBLISH_BIND="127.0.0.1"
            E2E_COMPOSE_FILE="${local_compose}"
        else
            echo "ERROR: Neither WSL Docker nor native Docker is available." >&2
            return 1
        fi
    else
        if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
            echo "ERROR: Docker daemon is not running or docker CLI is missing." >&2
            return 1
        fi
        E2E_DOCKER_MODE="native"
        E2E_DOCKER_HOST="127.0.0.1"
        E2E_PUBLISH_BIND="127.0.0.1"
        E2E_COMPOSE_FILE="${local_compose}"
    fi

    export E2E_DOCKER_HOST
    export E2E_PUBLISH_BIND

    # Avoid wincred.exe credential-helper stalls in headless WSL public image pulls.
    if [[ "${E2E_DOCKER_MODE}" == "wsl" ]]; then
        if run_wsl sh -c 'grep -q "wincred.exe" "$HOME/.docker/config.json" 2>/dev/null && ! command -v docker-credential-wincred.exe >/dev/null 2>&1'; then
            E2E_DOCKER_CFG="/tmp/${E2E_PROJECT}-dcfg-$$"
        fi
    else
        if grep -q "wincred.exe" "${HOME}/.docker/config.json" 2>/dev/null && ! command -v docker-credential-wincred.exe >/dev/null 2>&1; then
            E2E_DOCKER_CFG="/tmp/${E2E_PROJECT}-dcfg-$$"
        fi
    fi

    echo "=== E2E Docker Compose backend: ${E2E_DOCKER_MODE} (project=${E2E_PROJECT}, host=${E2E_DOCKER_HOST}) ==="
}

cleanup_e2e_containers() {
    if [[ -z "${E2E_DOCKER_MODE}" ]]; then
        return 0
    fi
    echo "=== Tearing down E2E Docker Compose containers & volumes ==="
    dkr_compose_profiles down -v --remove-orphans >/dev/null 2>&1 || true

    local ids
    ids="$(dkr ps -aq --filter "label=${E2E_LABEL}" 2>/dev/null | tr -d '\r' || true)"
    if [[ -n "${ids}" ]]; then
        # shellcheck disable=SC2086
        dkr rm -f -v ${ids} >/dev/null 2>&1 || true
    fi
}

cleanup_e2e_stack() {
    cleanup_e2e_containers
    if [[ -n "${E2E_STATE_DIR:-}" && -d "${E2E_STATE_DIR}" ]]; then
        rm -rf "${E2E_STATE_DIR}" >/dev/null 2>&1 || true
    fi
}

cleanup_e2e_all() {
    detect_docker_backend
    echo "=== Tearing down E2E containers, volumes, networks, and images ==="
    dkr_compose_profiles down -v --rmi all --remove-orphans >/dev/null 2>&1 || true

    local ids
    ids="$(dkr ps -aq --filter "label=${E2E_LABEL}" 2>/dev/null | tr -d '\r' || true)"
    if [[ -n "${ids}" ]]; then
        # shellcheck disable=SC2086
        dkr rm -f -v ${ids} >/dev/null 2>&1 || true
    fi
    if [[ -n "${E2E_STATE_DIR:-}" && -d "${E2E_STATE_DIR}" ]]; then
        rm -rf "${E2E_STATE_DIR}" >/dev/null 2>&1 || true
    fi

    echo "=== Reclaiming unused Docker resources ==="
    dkr container prune -f >/dev/null 2>&1 || true
    dkr volume prune -f >/dev/null 2>&1 || true
    dkr network prune -f >/dev/null 2>&1 || true
    dkr image prune -f >/dev/null 2>&1 || true
    dkr system prune -f --volumes >/dev/null 2>&1 || true
}

e2e_linux_arch() {
    local arch
    arch="$(dkr info --format '{{.Architecture}}' 2>/dev/null | tr -d '\r\n' || uname -m)"
    case "${arch}" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) echo "amd64" ;;
    esac
}

compose_mapped_port() {
    local service="$1"
    local port="$2"
    local proto="${3:-}"
    local raw
    if [[ -n "${proto}" ]]; then
        raw="$(dkr_compose port --protocol "${proto}" "${service}" "${port}" | head -n 1 | tr -d '\r\n')"
    else
        raw="$(dkr_compose port "${service}" "${port}" | head -n 1 | tr -d '\r\n')"
    fi
    if [[ -z "${raw}" || "${raw}" != *:* ]]; then
        echo "ERROR: Unable to inspect mapped port ${port} for service ${service} (got '${raw}')" >&2
        return 1
    fi
    echo "${raw##*:}"
}

wait_tcp() {
    local name="$1"
    local host="$2"
    local port="$3"
    local timeout_sec="${4:-30}"
    local deadline=$((SECONDS + timeout_sec))
    while (( SECONDS < deadline )); do
        if timeout 1 bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.3
    done
    echo "ERROR: ${name} at ${host}:${port} did not become reachable within ${timeout_sec}s" >&2
    return 1
}

write_stack_env() {
    local env_file="$1"
    shift
    mkdir -p "$(dirname "${env_file}")"
    umask 077
    : > "${env_file}"
    local pair key val
    for pair in "$@"; do
        key="${pair%%=*}"
        val="${pair#*=}"
        printf 'export %s=%q\n' "${key}" "${val}" >> "${env_file}"
        export "${key}=${val}"
    done
    chmod 0600 "${env_file}"
}

default_finalize_stack() {
    write_stack_env "${E2E_ENV_FILE}" \
        "E2E_LIVE_STACK=1" \
        "E2E_DOCKER_HOST=${E2E_DOCKER_HOST}"
    echo "=== E2E Compose Stack Ready (env=${E2E_ENV_FILE}) ==="
}

start_e2e_stack() {
    detect_docker_backend
    cd "${REPO_ROOT}"
    cleanup_e2e_containers

    rm -rf "${E2E_STATE_DIR}"
    mkdir -p "${E2E_STATE_DIR}"
    E2E_HOST_STATE_DIR="$(e2e_host_path "${E2E_STATE_DIR}")"
    export E2E_HOST_STATE_DIR

    echo "=== Pulling/updating Compose images (policy=${E2E_PULL_POLICY}) ==="
    dkr_compose_profiles pull --policy "${E2E_PULL_POLICY}"

    if declare -F e2e_prepare_stack >/dev/null 2>&1; then
        e2e_prepare_stack
    fi

    echo "=== Starting Compose services and waiting for healthchecks ==="
    dkr_compose up -d --build --remove-orphans --wait --wait-timeout "${E2E_WAIT_TIMEOUT}"

    if declare -F e2e_finalize_stack >/dev/null 2>&1; then
        e2e_finalize_stack
    else
        default_finalize_stack
    fi
}

print_stack_usage() {
    cat <<USAGE
Usage: $0 [--build|--cleanup-containers|--cleanup] [options]

Actions:
  --build                 Auto-pull image updates, initialize fixtures, start services, wait for healthchecks
  --cleanup-containers    Stop and delete Compose containers, network, volumes, and state dir (keeps images)
  --cleanup               Delete containers, volumes, networks, images, and prune unused Docker resources

Options:
  --repo <dir>            Target project repository root (default: current working directory)
  --project-config <file> Path to project hook file (default: <repo>/test/e2e_project.sh)
  --no-pull               Skip pulling remote image updates (sets E2E_PULL_POLICY=missing)
  --pull <always|missing> Explicit Compose pull policy (default: always)
  -h, --help              Show this help message
USAGE
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    action=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --build|--cleanup-containers|--cleanup)
                action="$1"
                shift
                ;;
            --repo)
                E2E_REPO_ARG="${2:?Missing directory after --repo}"
                shift 2
                ;;
            --project-config)
                E2E_PROJECT_CONFIG="${2:?Missing file path after --project-config}"
                shift 2
                ;;
            --no-pull)
                E2E_PULL_POLICY="missing"
                shift
                ;;
            --pull)
                E2E_PULL_POLICY="${2:?Missing policy after --pull}"
                shift 2
                ;;
            -h|--help)
                print_stack_usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                print_stack_usage >&2
                exit 1
                ;;
        esac
    done

    case "${action}" in
        --build)
            start_e2e_stack
            ;;
        --cleanup-containers)
            detect_docker_backend
            cd "${REPO_ROOT}"
            cleanup_e2e_stack
            ;;
        --cleanup)
            cleanup_e2e_all
            ;;
        *)
            print_stack_usage >&2
            exit 1
            ;;
    esac
fi
