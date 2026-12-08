#!/bin/bash
# shellcheck disable=SC2329,SC2030,SC2031
# --------------------------------------------------------------------------------
#  gobuild_code-analyzers.sh
#  v1.1.6xg  2026/12/07  XDG
# --------------------------------------------------------------------------------

# Objectives:
#   - Automated Build Pipeline: Provide a streamlined, reproducible process for building a curated suite of Go static analysis and development tools.
#   - Unified Tooling: Maintain a consistent set of essential Go tools in a portable, pre-compiled format.
#   - Cross-Platform Support: Support high-performance, statically linked binaries for both Windows (x86_64-windows-gnu) and Linux (x86_64-linux-musl).
#   - Advanced Compilation: Leverage the Zig toolchain as a drop-in C compiler replacement (CGO_ENABLED=1) to achieve easy cross-compilation with modern C libraries.
#   - Version Integrity: Automatically derive semantic versions or short commit hashes to ensure every binary's origin is traceable.
#
# Core Components:
#   - Global Configuration: Defines centralized paths, build options (PIE, trimpath, buildvcs=false), and cross-compilation environment variables.
#   - Build Utilities: Modular shell functions orchestration (`repoPrep`, `codeAnalysis`, `codeBuild`, `generateArchive`, `buildStandardTool`) that form the backbone of the pipeline.
#   - Tool-Specific Wrappers: Internal `buildStandardTool` / `build_*` builders dispatched via `build --scope ...` for all 22 tools.
#   - Parallel Execution Engine: Process management system using background subshells and PID tracking to build multiple tools concurrently.
#   - Maintenance & Diag/Deploy/Package Engine: Scope-filtered archive purging (`purgeDistrib`), diagnostics (`reportDistrib`, `reportBinaries`, `reportPackages`), OS-aware extraction (`deployDistrib`), and combined repo packaging (`packageDistrib`, `purgeOldToolBundles`).
#
# Data Flows:
#   1. Remote-to-Local: Fetches the latest source code from GitHub repositories (or copies local tool sources like `gosanitize`) into a dedicated `compile` workspace.
#   2. Metadata Extraction: Inspects Git tags and commit history to generate a unique `PKG_VER` identifier.
#   3. Pre-processor: Synchronizes Go modules (`tidy`), handles vendoring, and ensures source code sanity with `fmt` and `vet`.
#   4. Multi-Target Compilation: Dispatches build commands to the Go compiler, injecting version flags via `LDFLAGS` and routing CGO calls through Zig.
#   5. Distribution & Cleanup: Compresses binaries into `.zip` (`zip -9`, Windows) and `.tar.xz` (Linux) archives in `distrib`, and purges temporary working files.
# -------------------------------------------------------------------
# Syntax:  ./gobuild_code-analyzers.sh [options] [build | deploy | diag | package]
# Example: ./gobuild_code-analyzers.sh --clean-cache build --scope all
# Example: ./gobuild_code-analyzers.sh --distrib-base=/tmp/distrib build --scope gosec
# Example: ./gobuild_code-analyzers.sh deploy --install-base=d:/dev/ci-tools --scope="go*,staticcheck"
# Example: ./gobuild_code-analyzers.sh diag --report-type=all --scope="go*,gosec"
# Example: ./gobuild_code-analyzers.sh diag --report-type=package --package-base=n:/softlib/software/public/devel/go/go-citools --scope=all
# Example: ./gobuild_code-analyzers.sh package --install-base=n:/softlib/software/public/devel/go/go-citools --scope=all
#
# References: see below the toolchain organized by the nature of each tool.
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | Tool (22)      | Repo URL                                 | Short Description                          | Recommended Command Line                 |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | TYPE: FORMATTING & STYLE (4)                                                                                                                      |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | gofumpt        | github.com/mvdan/gofumpt                 | Stricter, more opinionated Go formatter    | gofumpt -w -extra .                      |
# | gocritic       | github.com/go-critic/go-critic           | Finds stylistic and performance micro-bugs | gocritic check ./...                     |
# | goconst        | github.com/jgautheron/goconst            | Finds repeated strings to make constants   | goconst -min-occurrences 3 ./...         |
# | go-mnd         | github.com/tommy-muehle/go-mnd           | Detects magic numbers (unnamed constants)  | mnd ./...                                |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | TYPE: STATIC ANALYSIS & LINTING (7)                                                                                                               |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | golangci-lint  | github.com/golangci/golangci-lint        | Fast, parallel runner for dozens of linters| golangci-lint run ./... --no-config      |
# | staticcheck    | github.com/dominikh/go-tools             | Advanced static analysis with all checks   | staticcheck -checks="all" ./...          |
# | nilaway        | github.com/uber-go/nilaway               | Advanced static nil-panic detector         | nilaway -include-pkgs="<pkg>" ./...      |
# | nilness        | golang.org/x/tools                       | Detects potential nil-pointer dereferences | nilness ./...                            |
# | gocyclo        | github.com/fzipp/gocyclo                 | Measures cyclomatic complexity of functions| gocyclo -over 15 .                       |
# | interfacebloat | github.com/sashamelentyev/interfacebloat | Flags interfaces with too many methods     | interfacebloat -max 5 ./...              |
# | copyloopvar    | github.com/karamaru-alpha/copyloopvar    | Detects loop variable pointer issues       | copyloopvar ./...                        |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | TYPE: SECURITY & VULNERABILITY (3)                                                                                                                |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | govulncheck    | github.com/golang/vuln                   | Official vulnerability scanner for Go code | govulncheck ./...                        |
# | gosec          | github.com/securego/gosec                | Inspects source code for security problems | gosec -fmt=text ./...                    |
# | gosanitize     | local (build_tasks/gosanitize)           | Strips & inspects ELF/PE Go buildinfo      | gosanitize -diag <binary>                |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | TYPE: TESTING & PERFORMANCE (3)                                                                                                                   |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | mockery        | github.com/vektra/mockery                | Generates type-safe mocks for interfaces   | mockery --all --inpackage                |
# | goleak         | github.com/uber-go/goleak                | Verifies no Goroutines are leaked in tests | (Inside _test.go) goleak.VerifyNone(t)   |
# | benchstat      | github.com/golang/perf                   | Computes statistics about Go benchmarks    | benchstat old.txt new.txt                |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | TYPE: DEVELOPMENT & VISUALIZATION (4)                                                                                                             |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | gopls          | go.googlesource.com/tools                | Official Go Language Server (IDE logic)    | gopls check ./...                        |
# | delve (dlv)    | github.com/go-delve/delve                | The standard debugger for the Go language  | dlv debug ./main.go                      |
# | go-callvis     | github.com/ondrajz/go-callvis            | Interactive graph visualization of Go code | go-callvis -format=png -file=<output>    |
# | impl           | github.com/josharian/impl                | Generates method stubs for interfaces      | impl 'r *Receiver' io.Reader             |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | TYPE: ASSET MANAGEMENT (1)                                                                                                                        |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+
# | go.rice        | github.com/GeertJohan/go.rice            | Embeds static assets into Go binaries      | rice embed-go                            |
# +----------------+------------------------------------------+--------------------------------------------+------------------------------------------+

# --- Global Configuration & Build Environment ---
# Hardening of shell environment
set -euo pipefail
_SELF_SCRIPT="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
  _SELF_SCRIPT=$(readlink -f "${_SELF_SCRIPT}" 2>/dev/null || printf '%s' "${_SELF_SCRIPT}")
fi
SCRIPT_DIR=$(cd "$(dirname "${_SELF_SCRIPT}")" >/dev/null 2>&1 && pwd)
unset _SELF_SCRIPT
readonly SCRIPT_DIR
readonly GOSANITIZE_SRC="${SCRIPT_DIR}/gosanitize"
# Environment Detection: Dynamically resolve drive prefixes and host platform for Cygwin/MSYS2/WSL/Linux compatibility.
IS_CYGWIN=false
IS_MSYS=false
IS_WSL=false
IS_LINUX=false
DRIVE_PREFIX=""
HOST_PLATFORM=""

case "$(uname -s)" in
  *CYGWIN*)
    # shellcheck disable=SC2034 # Environment indicator
    IS_CYGWIN=true
    DRIVE_PREFIX="/cygdrive"
    HOST_PLATFORM="windows"
    ;;
  *MSYS* | *MINGW*)
    # shellcheck disable=SC2034 # Environment indicator
    IS_MSYS=true
    DRIVE_PREFIX=""
    HOST_PLATFORM="windows"
    ;;
  Linux*)
    # shellcheck disable=SC2034 # Environment indicator
    IS_LINUX=true
    HOST_PLATFORM="linux"
    if [ -n "${WSL_DISTRO_NAME:-}${WSL_INTEROP:-}" ] || grep -qiE "microsoft|wsl" /proc/version 2>/dev/null; then
      IS_WSL=true
      DRIVE_PREFIX="/mnt"
    else
      DRIVE_PREFIX=""
    fi
    ;;
  *)
    echo "Error: Unsupported platform '$(uname -s)'. Expected Cygwin, MSYS2/Git-Bash, WSL, or Linux."
    exit 1
    ;;
esac
readonly HOST_PLATFORM IS_WSL

# Centralized paths for source code, binaries, and distribution archives.
# Precedence: CLI flags > Environment variables > Built-in defaults.
if [ "${IS_LINUX}" = true ] && { [ "${IS_WSL}" = false ] || [ ! -d "${DRIVE_PREFIX}/f" ]; }; then
  readonly DEFAULT_INSTALL_BASE="${HOME:-/tmp}/stage/install"
else
  readonly DEFAULT_INSTALL_BASE="${DRIVE_PREFIX}/f/stage/install"
fi
readonly DEFAULT_DEPLOY_DIR_WINDOWS="d:/dev/ci-tools"
readonly DEFAULT_DEPLOY_DIR_LINUX="/u01/tools"
if [ "${HOST_PLATFORM}" == "windows" ]; then
  readonly DEFAULT_PACKAGE_BASE="n:/softlib/software/public/devel/go/go-citools"
elif [ "${IS_WSL}" = true ] && [ -d "${DRIVE_PREFIX}/n/softlib" ]; then
  readonly DEFAULT_PACKAGE_BASE="${DRIVE_PREFIX}/n/softlib/software/public/devel/go/go-citools"
else
  readonly DEFAULT_PACKAGE_BASE="${HOME:-/tmp}/stage/package"
fi
INSTALL_BASE="${INSTALL_BASE:-${DEFAULT_INSTALL_BASE}}"
COMPILE_BASE="${COMPILE_BASE:-}" # Defaults to ${INSTALL_BASE}/compile after CLI parsing
DISTRIB_BASE="${DISTRIB_BASE:-}" # Defaults to ${INSTALL_BASE}/distrib after CLI parsing
PACKAGE_BASE="${PACKAGE_BASE:-}" # Combined bundle dir in package/diag modes (defaults to DEFAULT_PACKAGE_BASE unless overridden)
readonly BUILD_HOME="bin"        # Subdirectory within each tool where binaries are placed
declare -a TAR_OPTS=(-Jcf) # tar options: J (xz), c (create), f (file)
declare -a ZIP_OPTS=(-9 -q) # zip options: 9 (maximum compression), q (quiet)

# System and execution metadata
CPU_CORES=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2) # Detected CPU cores for parallel optimization
readonly CPU_CORES
GO_JOBS=$((CPU_CORES > 1 ? CPU_CORES / 2 : 1))
readonly GO_JOBS
readonly LOG_PATH="${TMPDIR:-/tmp}/logs/golang" # Path to store build logs for background tasks
SECONDS=0                      # Timer for calculating total execution duration
DO_HELP=false                  # Flag to display CLI usage guide
DO_BUILD_MODE=false            # Build mode (exclusive from deploy and diag)
DO_CLEAN=false                 # Flag to trigger cache cleanup before execution
DO_PURGE_DIST=false            # Flag to purge distribution artifacts
DO_DEPLOY_MODE=false           # Standalone deploy mode (exclusive from build, diag, and package)
DO_DIAG_MODE=false             # Standalone diagnostics/reporting mode (exclusive from build, deploy, and package)
DO_PACKAGE_MODE=false          # Standalone outer-bundle packaging mode (exclusive from build, deploy, and diag)
HAS_CLI_ERROR=false            # Tracks invalid/unknown CLI arguments regardless of order
DO_FLATTEN="${DO_FLATTEN:-true}" # Place archives directly in DISTRIB_BASE by default (use --no-flatten for subdirs)
DO_DEPLOY_MANIFEST="${DO_DEPLOY_MANIFEST:-false}" # Write .gobuild_deployed.tsv manifest in DEPLOY_DIR on deploy (disabled by default)
DO_PKG_PURGE="${DO_PKG_PURGE:-true}" # Remove older per-tool bundles after packaging in package mode (enabled by default; use --no-purge to keep)
PKG_PURGE_EXPLICIT=false       # Tracks whether --purge or --no-purge was explicitly passed on CLI
DO_SCOPE=""                    # Tool scope filter (all, <pkg>, or <pkg1,pkg2,...>; default: all)
REPORT_TYPE=""                 # Diagnostic report type: distrib, binaries, package, or all (diag mode; default: all)
REPORT_TYPE_EXPLICIT=false     # Tracks whether --report-type was explicitly passed on CLI
DEPLOY_DIR=""                  # Target/inspected directory for platform binaries (deploy and diag modes)
INSTALL_BASE_EXPLICIT=false    # Tracks whether --install-base was explicitly passed on CLI
PACKAGE_BASE_EXPLICIT=false    # Tracks whether --package-base was explicitly passed on CLI

# Go build settings & optimizations
readonly GH_BASE_URL="https://github.com"
export GOPROXY="https://proxy.golang.org,direct"
# GO_OPTS: -trimpath (removes local file paths), -buildmode=pie (Security: ASLR support), -buildvcs=false (omits VCS metadata), -p (Parallelism)
declare -a GO_OPTS=(-trimpath -buildmode=pie -buildvcs=false "-p=${GO_JOBS}")
readonly BASE_LDFLAGS="-s -w" # Default size-reduction flags
readonly GOARCH=amd64
# Order matters: build/stage linux before windows so Cygwin/MSYS2 mv on extensionless 'foo' never clobbers PE 'foo.exe'.
declare -a GOOS_LIST=(linux windows)
readonly WINOS_EXT=".exe"

# Master list of all available tools (used for 'all' scope and pattern expansion)
declare -a MASTER_TOOLS=("gofumpt" "govulncheck" "golangci-lint" "staticcheck" "gopls" "delve" "gocyclo" "goconst" "interfacebloat" "nilaway" "nilness" "gosec" "gosanitize" "gorice" "gomnd" "gocritic" "impl" "gocallvis" "benchstat" "mockery" "copyloopvar" "goleak")

if [ "${HOST_PLATFORM}" == "windows" ]; then
  OS_EXT="${WINOS_EXT}"
else
  OS_EXT=""
fi

# CGO and Cross-Compilation (Zig) settings
# CGO_LDFLAGS: Forces static linking of external libraries (glibc/musl) for portability.
readonly CGO_LDFLAGS="-linkmode external -extldflags '-static'"
if [ "${HOST_PLATFORM}" == "windows" ]; then
  readonly DEFAULT_ZIG_BIN="d:/dev/zig/zig"
elif [ "${IS_WSL}" = true ] && { [ -e "${DRIVE_PREFIX}/d/dev/zig/zig.exe" ] || [ -e "${DRIVE_PREFIX}/d/dev/zig/zig" ]; }; then
  readonly DEFAULT_ZIG_BIN="${DRIVE_PREFIX}/d/dev/zig/zig"
else
  readonly DEFAULT_ZIG_BIN="zig"
fi
ZIG_BIN="${ZIG_BIN:-}" # Resolved in build preflight (--zig-bin > ZIG_BIN env > PATH 'zig' > DEFAULT_ZIG_BIN)
if command -v cygpath >/dev/null 2>&1 && [ -n "${LOCALAPPDATA:-}" ]; then
  ZIG_CACHE="$(cygpath "${LOCALAPPDATA}")/zig"
else
  ZIG_CACHE="${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/zig"
fi
readonly ZIG_CACHE
# CC_* variables: Direct Zig to target specific OS/libc families (finalized after ZIG_BIN resolution).
CC_WINDOWS=""
CC_LINUX=""

# --- Pre-Execution Guard: Instance Locking & Lifecycle Management ---
LOCK_DIR="${TMPDIR:-/tmp}/gobuild_code-analyzers.lock.d"
LOCK_ACQUIRED=false
declare -A pid_map=() # Global PID map for lifecycle tracking

function cleanup() {
  # shellcheck disable=SC2034 # Captured for exit context
  local exit_code=$?
  # 1. Terminate any orphaned background builds
  if [ "${#pid_map[@]}" -gt 0 ]; then
    echo -e "\n[CLEANUP] Terminating ${#pid_map[@]} background builds..."
    kill -TERM "${!pid_map[@]}" 2>/dev/null || true
    wait "${!pid_map[@]}" 2>/dev/null || true
  fi
  # 2. Remove the instance lock only if acquired by this process
  if [ "${LOCK_ACQUIRED}" = true ]; then
    rm -rf "$LOCK_DIR"
  fi
}

function acquireLock() {
  [ "${LOCK_ACQUIRED}" = true ] && return 0
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    local old_pid=""
    [ -f "${LOCK_DIR}/pid" ] && old_pid=$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)
    if [ -n "${old_pid}" ] && kill -0 "${old_pid}" 2>/dev/null; then
      echo -e "\n[FATAL ERROR] Another instance of this script (PID ${old_pid}) is already running."
      echo "Please wait for the current operation to finish or terminate the existing process."
      exit 1
    fi
    # Stale lock directory left by an abrupt crash; reclaim atomically.
    rm -rf "$LOCK_DIR"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
      echo -e "\n[FATAL ERROR] Unable to acquire instance lock at ${LOCK_DIR}."
      exit 1
    fi
  fi
  echo $$ > "${LOCK_DIR}/pid"
  LOCK_ACQUIRED=true
}

# Set up lifecycle traps (lock is acquired after CLI parsing for mutating/deploy operations)
trap cleanup EXIT
trap "exit 1" INT TERM

# Normalizes Windows, POSIX, WSL, or relative paths into a canonical absolute POSIX path.
function normalizePath() {
  local raw="${1:-}"
  if [[ -z "${raw}" || "${raw}" =~ ^[[:space:]]*$ ]]; then
    echo ""
    return 0
  fi
  local norm
  if command -v cygpath >/dev/null 2>&1; then
    norm=$(cygpath -u "${raw}")
  elif [ "${IS_WSL}" = true ] && command -v wslpath >/dev/null 2>&1 && [[ "${raw}" =~ ^[A-Za-z]:[/\\] ]]; then
    norm=$(wslpath -u "${raw}")
  else
    norm="${raw//\\//}"
    if [[ "${norm}" != /* ]]; then
      norm="${PWD}/${norm}"
    fi
  fi
  if command -v realpath >/dev/null 2>&1; then
    norm=$(realpath -m "${norm}")
  else
    while [[ "${norm}" != "/" && "${norm}" == */ ]]; do
      norm="${norm%/}"
    done
  fi
  echo "${norm}"
}

# Guards against dangerous filesystem, system, or drive roots being passed as base directories.
function validateBasePath() {
  local label="$1"
  local path="$2"
  if [[ -z "${path}" || "${path}" == *".."* || "${path}" =~ ^(/+|/bin|/sbin|/etc|/usr|/var|/tmp|/opt|/home|/root|/dev|/proc|/sys|/lib|/lib64|/mnt|/mnt/[a-zA-Z]|/cygdrive|/cygdrive/[a-zA-Z]|/[a-zA-Z])$ ]]; then
    echo "Fatal Error: Unsafe or invalid ${label} path '${path}'. Refusing to operate on filesystem, system, or drive root."
    exit 1
  fi
}

# Displays the script usage guide and available modes/tools.
function displayHelp() {
  echo "-------------------------------------------------------------------"
  echo " Go Build Pipeline - Usage"
  echo "-------------------------------------------------------------------"
  echo "Syntax:  $(basename "$0") [options] [build | deploy | diag | package]"
  echo ""
  echo "Modes (mutually exclusive):"
  echo "  build                 Build and archive tools selected by --scope (default: all)"
  echo "  deploy                Standalone deploy mode. Auto-detects OS (Windows .zip / Linux .tar.xz),"
  echo "                        reads --distrib-base (or default distrib), and deploys tools selected"
  echo "                        by --scope to --install-base (default: ${DEFAULT_DEPLOY_DIR_WINDOWS} | ${DEFAULT_DEPLOY_DIR_LINUX})"
  echo "  diag                  Diagnostics/reporting mode (uses --report-type and --scope)"
  echo "  package               Bundles matching platform archives from --distrib-base into combined"
  echo "                        <tool>-<ver>-<win-lnx|win|lnx>.zip envelopes under --install-base (default: ${DEFAULT_PACKAGE_BASE})"
  echo ""
  echo "Options:"
  echo "  --help, -h               Display this help menu"
  echo "  --scope <all|pkg1,pkg2>  Select tools for build, deploy, diag, package, or purge (default: all)"
  echo "                           Supports comma-separated names and wildcards (e.g., \"go*,staticcheck\")"
  echo "  --report-type <type>     Report target in 'diag' mode: distrib, binaries, package, or all (default: all)"
  echo "                           distrib  = archive versions in --distrib-base"
  echo "                           binaries = installed binary versions in --install-base"
  echo "                           package  = combined bundle versions in --package-base (or --install-base)"
  echo "  --clean-cache            Clean Zig and Go caches (build/maintenance only)"
  echo "  --purge-distrib          Purge distribution artifacts for scoped tools (build/maintenance only)"
  echo "  --flatten                Place all archives directly in distrib-base (default)"
  echo "  --no-flatten             Group archives into per-tool subdirs (<distrib-base>/<tool>/)"
  echo "  --deploy-manifest        Write .gobuild_deployed.tsv digest manifest during 'deploy' (disabled by default)"
  echo "  --purge                  Remove older per-tool bundles in --install-base after 'package' succeeds (default)"
  echo "  --no-purge               Keep older per-tool bundles alongside new ones in 'package' mode"
  echo "  --install-base <dir>     Base directory for compile and distrib in 'build' (default: ${DEFAULT_INSTALL_BASE}),"
  echo "                           installed binaries dir in 'deploy' / 'diag' (or bundle dir with '--report-type package'),"
  echo "                           or bundle output dir in 'package' (default: ${DEFAULT_PACKAGE_BASE})"
  echo "  --compile-base <dir>     Temporary build/clone workspace (default: <install-base>/compile)"
  echo "  --distrib-base <dir>     Release archives directory (default: <install-base>/distrib in 'build', or ${DEFAULT_INSTALL_BASE}/distrib in 'deploy' / 'diag' / 'package')"
  echo "  --package-base <dir>     Combined bundles directory in 'diag' mode (default: ${DEFAULT_PACKAGE_BASE})"
  echo "  --zig-bin <file>         Path to Zig binary for CGO builds (default: zig in PATH or ${DEFAULT_ZIG_BIN})"
  echo ""
  echo "Available Tools (for --scope):"
  echo "  ${MASTER_TOOLS[*]}"
  echo ""
  echo "Examples:"
  echo "  ./$(basename "$0") --clean-cache build --scope all"
  echo "  ./$(basename "$0") build --scope gosec"
  echo "  ./$(basename "$0") build --scope \"gosec,golangci-lint,staticcheck\" # or wildcards like \"go*,staticcheck\""
  echo "  ./$(basename "$0") deploy --install-base ${DEFAULT_DEPLOY_DIR_WINDOWS} --scope \"gosec,golangci-lint\""
  echo "  ./$(basename "$0") diag --report-type all --scope \"gosec,nilness\""
  echo "  ./$(basename "$0") diag --report-type package --package-base ${DEFAULT_PACKAGE_BASE} --scope \"gosec,benchstat\""
  echo "  ./$(basename "$0") package --install-base ${DEFAULT_PACKAGE_BASE} --scope all"
  echo "-------------------------------------------------------------------"
}

# Clears Zig and Go caches to ensure a fresh build environment.
# Functionality: Deletes temporary build artifacts from Zig's local app data and invokes 'go clean'.
# Objective: Prevent stale objects or corrupted caches from affecting the build integrity.
function cleanCache() {
  echo "Cleaning Zig and Go caches..."
  if [ -n "${ZIG_CACHE:-}" ] && [ "${ZIG_CACHE}" != "/" ] && [ -d "${ZIG_CACHE}" ]; then
    rm -rf "${ZIG_CACHE:?}"/*
  fi
  go clean -cache
}

# Deletes distribution directory and flat archives (.tar.xz and .zip) for a single tool.
function purgeToolArchives() {
  local tool="$1"
  if [[ -n "${tool}" && "${tool}" != "/" ]]; then
    rm -rf "${DISTRIB_BASE:?}/${tool:?}"
    rm -f "${DISTRIB_BASE:?}/${tool:?}-"*.tar.xz "${DISTRIB_BASE:?}/${tool:?}-"*.zip
  fi
}

# Returns 0 when scope/filter selects all tools (empty or "all").
function isAllScope() {
  [ -z "${1:-}" ] || [ "${1}" == "all" ]
}

# Resolves a filter/scope string (e.g., gosec, go*, or empty/all) into deduplicated MASTER_TOOLS entries.
function resolveScopeTools() {
  local filter="${1:-}"
  local -n _out_tools="$2"
  _out_tools=()

  if isAllScope "${filter}"; then
    _out_tools=("${MASTER_TOOLS[@]}")
    return 0
  fi

  set -f
  local scope_items="${filter//,/ }"
  local -A seen_tools=()
  local scope_item tool
  for scope_item in ${scope_items}; do
    local matched=false
    for tool in "${MASTER_TOOLS[@]}"; do
      # shellcheck disable=SC2053 # Intentional glob pattern match
      if [[ "${tool}" == ${scope_item} ]]; then
        matched=true
        if [ -z "${seen_tools[$tool]:-}" ]; then
          seen_tools["$tool"]=1
          _out_tools+=("${tool}")
        fi
      fi
    done
    [ "$matched" = false ] && echo "Warning: No tools matched scope pattern '${scope_item}'"
  done
  set +f

  [ "${#_out_tools[@]}" -gt 0 ]
}

# Purges Go analyzer distribution artifacts for the selected target or all tools.
# Arguments: $1 (optional scope filter: comma/wildcard list, or empty/all).
function purgeDistrib() {
  local filter="${1:-}"
  local -a target_tools=()

  if ! resolveScopeTools "${filter}" target_tools; then
    echo "Skipping purge: No valid tools matched scope '${filter}'"
    return 0
  fi

  if isAllScope "${filter}"; then
    echo "Purging all Go analyzer distribution artifacts in ${DISTRIB_BASE}..."
  fi

  local tool
  for tool in "${target_tools[@]}"; do
    if ! isAllScope "${filter}"; then
      echo "Purging distribution artifacts for ${tool}..."
    fi
    purgeToolArchives "${tool}"
  done
}

# Resolves a distribution archive path to its owning tool name from MASTER_TOOLS.
function resolveArchiveToolName() {
  local archive_path="$1"
  local fname="${archive_path##*/}"
  local tmp_dir="${archive_path%/*}"
  local pn_local=""
  local candidate

  if [ "${tmp_dir}" != "${DISTRIB_BASE}" ]; then
    local dir_name="${tmp_dir##*/}"
    for candidate in "${MASTER_TOOLS[@]}"; do
      if [ "${dir_name}" == "${candidate}" ] && [[ "${fname}" == "${candidate}-"* ]]; then
        pn_local="${candidate}"
        break
      fi
    done
  else
    for candidate in "${MASTER_TOOLS[@]}"; do
      if [[ "${fname}" == "${candidate}-"* ]] && [ "${#candidate}" -gt "${#pn_local}" ]; then
        pn_local="${candidate}"
      fi
    done
  fi
  printf '%s' "${pn_local}"
}

# Prefixes date-based or bare numeric version strings (e.g., 20261117 -> v20261117) with 'v'.
function normalizeVersionTag() {
  local raw_ver="${1:-}"
  if [[ "${raw_ver}" =~ ^[0-9] ]]; then
    printf 'v%s' "${raw_ver}"
  else
    printf '%s' "${raw_ver}"
  fi
}

# Scans DISTRIB_BASE (both per-tool subdirs and flat layout) for scoped archives.
# Arguments: $1: scope filter, $2: optional filename suffix (e.g. _windows-amd64.zip), $3: output array name.
# Populates output array with "<tool><US><version><US><archive_path>" records (delimited by 0x1f).
function collectScopedArchives() {
  local filter="${1:-}"
  local suffix_filter="${2:-}"
  local -n _out_records="$3"
  _out_records=()

  local -a allowed_tools=()
  resolveScopeTools "${filter}" allowed_tools || return 1

  local -A allowed_map=()
  local t
  for t in "${allowed_tools[@]}"; do
    allowed_map["$t"]=1
  done

  local -a globs=()
  if [ -n "${suffix_filter}" ]; then
    globs=("${DISTRIB_BASE}"/*/*"${suffix_filter}" "${DISTRIB_BASE}"/*"${suffix_filter}")
  else
    globs=("${DISTRIB_BASE}"/*/*.tar.xz "${DISTRIB_BASE}"/*.tar.xz "${DISTRIB_BASE}"/*/*.zip "${DISTRIB_BASE}"/*.zip)
  fi

  local f fname pn ver
  for f in "${globs[@]}"; do
    [ -f "${f}" ] || continue
    fname="${f##*/}"
    pn=$(resolveArchiveToolName "${f}")
    [ -n "${pn}" ] || continue
    [ -n "${allowed_map[$pn]:-}" ] || continue

    ver="${fname#"${pn}"-}"
    if [ -n "${suffix_filter}" ]; then
      ver="${ver%"${suffix_filter}"}"
    else
      ver="${ver%_*}"
    fi
    [ -n "${ver}" ] || continue
    ver=$(normalizeVersionTag "${ver}")

    _out_records+=("${pn}"$'\x1f'"${ver}"$'\x1f'"${f}")
  done
}

# Lists member paths inside a .zip or .tar.xz archive.
function listArchiveMembers() {
  local ext="$1" archive="$2"
  if [ "${ext}" == ".zip" ]; then
    unzip -Z1 "${archive}" 2>/dev/null
  else
    tar -Jtf "${archive}" 2>/dev/null
  fi
}

# Returns the platform archive filename extension (.zip on Windows, .tar.xz on Linux).
function getPlatformArchiveExt() {
  if [ "${HOST_PLATFORM}" == "windows" ]; then
    printf '.zip'
  else
    printf '.tar.xz'
  fi
}

# Computes SHA-256 of a specific archive member stream without extracting to disk.
function getArchiveMemberSha256() {
  local ext="$1" archive="$2" member="$3"
  local -r empty_sha256="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  command -v sha256sum >/dev/null 2>&1 || return 1

  local digest=""
  if [ "${ext}" == ".zip" ]; then
    command -v unzip >/dev/null 2>&1 || return 1
    digest=$(unzip -p "${archive}" "${member}" 2>/dev/null | sha256sum | awk '{print $1}')
  else
    digest=$( { tar -JxOf "${archive}" "${member}" 2>/dev/null || tar -JxOf "${archive}" "./${member}" 2>/dev/null; } | sha256sum | awk '{print $1}' )
  fi
  [ -n "${digest}" ] && [ "${digest}" != "${empty_sha256}" ] || return 1
  printf '%s' "${digest}"
}

# Extracts a .zip or .tar.xz archive into a destination directory.
function extractArchive() {
  local ext="$1" archive="$2" dest="$3"
  if [ "${ext}" == ".zip" ]; then
    unzip -oq "${archive}" -d "${dest}"
  else
    tar -Jxf "${archive}" -C "${dest}" --no-same-owner --unlink-first
  fi
}

# Maps each MASTER_TOOLS name to "<binary_name>|<version_mode>".
function getToolBinaryInfo() {
  case "$1" in
    gofumpt)        echo "gofumpt|--v" ;;
    govulncheck)    echo "govulncheck|-v" ;;
    golangci-lint)  echo "golangci-lint|--v" ;;
    staticcheck)    echo "staticcheck|-v" ;;
    gopls)          echo "gopls|v" ;;
    delve)          echo "dlv|v" ;;
    gocyclo)        echo "gocyclo|meta" ;;
    goconst)        echo "goconst|meta" ;;
    interfacebloat) echo "interfacebloat|meta" ;;
    nilaway)        echo "nilaway|meta" ;;
    nilness)        echo "nilness|meta" ;;
    gosec)          echo "gosec|--v" ;;
    gosanitize)     echo "gosanitize|-v" ;;
    gorice)         echo "rice|meta" ;;
    gomnd)          echo "mnd|meta" ;;
    gocritic)       echo "gocritic|meta" ;;
    impl)           echo "impl|meta" ;;
    gocallvis)      echo "go-callvis|meta" ;;
    benchstat)      echo "benchstat|meta" ;;
    mockery)        echo "mockery|meta" ;;
    copyloopvar)    echo "copyloopvar|meta" ;;
    goleak)         echo "goleak|library" ;;
    *)              return 1 ;;
  esac
}

# Converts a POSIX binary path to a Windows-native path when targeting Windows Go tools (Cygwin/MSYS2/WSL interop).
function toHostToolchainPath() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "${p}"
  elif [ "${IS_WSL}" = true ] && command -v wslpath >/dev/null 2>&1 && [[ "$(command -v go 2>/dev/null || true)" == *.exe ]]; then
    wslpath -w "${p}"
  else
    printf '%s' "${p}"
  fi
}

# Queries an installed binary's single-line version or Go module metadata string.
function queryBinaryVersion() {
  local bin_path="$1" ver_mode="$2"
  local raw_out=""

  case "${ver_mode}" in
    v | -v | --v)
      if [ ! -x "${bin_path}" ] && [ "${HOST_PLATFORM}" == "linux" ]; then
        printf '%s' "installed (not executable)"
        return 0
      fi
      raw_out=$("${bin_path}" "${ver_mode}ersion" 2>&1 || true)
      ;;
    -V)
      if [ ! -x "${bin_path}" ] && [ "${HOST_PLATFORM}" == "linux" ]; then
        printf '%s' "installed (not executable)"
        return 0
      fi
      raw_out=$("${bin_path}" "${ver_mode}=full" 2>&1 || true)
      ;;
    meta)
      if command -v go >/dev/null 2>&1; then
        local target_bin_path
        target_bin_path=$(toHostToolchainPath "${bin_path}")
        local go_m_out go_ver mod_ver
        go_m_out=$(go version -m "${target_bin_path}" 2>/dev/null || true)
        go_ver=$(printf '%s\n' "${go_m_out}" | sed -n '1s/.*: //p')
        mod_ver=$(printf '%s\n' "${go_m_out}" | awk -F'\t' '$2=="mod"{print $4; exit}')
        if [ -n "${mod_ver}" ] && [ -n "${go_ver}" ]; then
          raw_out="${mod_ver} (${go_ver})"
        else
          raw_out="${mod_ver:-${go_ver:-installed (metadata unavailable)}}"
        fi
      else
        raw_out="installed (go toolchain not in PATH)"
      fi
      ;;
    *)
      raw_out="installed"
      ;;
  esac

  raw_out=$(printf '%s' "${raw_out}" | tr '\r' '\n' | awk 'NF{gsub(/^[ \t]+|[ \t]+$/, ""); if(s!="") s=s", "; s=s$0} END{print s}')
  printf '%s' "${raw_out:-(no version output)}"
}

readonly REPORT_COL1=20
readonly REPORT_COL2=25
readonly REPORT_COL3=110

# Formats the 3-column report separator line using shared column widths.
function makeReportSeparator() {
  local total_width=$((REPORT_COL1 + REPORT_COL2 + REPORT_COL3 + 6))
  printf "%${total_width}s" | tr ' ' '-'
}

# Prints a title, top border, 3-column table header, and bottom border.
function printReportTableHeader() {
  local title="$1" hdr1="$2" hdr2="$3" hdr3="$4" sep="$5"
  echo -e "\n${title}:"
  echo "${sep}"
  printf "%-${REPORT_COL1}s | %-${REPORT_COL2}s | %s\n" "${hdr1}" "${hdr2}" "${hdr3}"
  echo "${sep}"
}

# Prints sorted keys of an associative array, one per line.
function sortedKeys() {
  local -n _map_ref="$1"
  echo "${!_map_ref[@]}" | tr ' ' '\n' | sort
}

# Loads deployed binary entries from .gobuild_deployed.tsv into associative arrays.
function loadDeployManifest() {
  local manifest_file="$1"
  local -n _out_ver="$2"
  local -n _out_sha="$3"
  local has_bin_map=false
  if [ -n "${4:-}" ]; then
    local -n _out_bin="$4"
    has_bin_map=true
  fi
  [ -f "${manifest_file}" ] || return 0

  local m_tool m_bin m_ver m_sha
  while IFS=$'\t' read -r m_tool m_bin m_ver m_sha; do
    [ -z "${m_tool}" ] || [[ "${m_tool}" == \#* ]] && continue
    _out_ver["$m_tool"]=$(normalizeVersionTag "${m_ver}")
    _out_sha["$m_tool"]="${m_sha}"
    if [ "${has_bin_map}" = true ]; then
      _out_bin["$m_tool"]="${m_bin}"
    fi
  done < "${manifest_file}"
  return 0
}

# Indexes matching platform archives in DISTRIB_BASE, tracking the newest archive/version per tool.
function indexPlatformArchives() {
  local filter="$1" suffix="$2"
  local -n _out_latest_arch="$3"
  local -n _out_latest_ver="$4"
  local has_all_map=false
  if [ -n "${5:-}" ]; then
    local -n _out_all_arch="$5"
    has_all_map=true
  fi
  [ -d "${DISTRIB_BASE}" ] || return 0

  local -a records=()
  if collectScopedArchives "${filter}" "${suffix}" records; then
    local rec pn ver archive_path
    for rec in "${records[@]}"; do
      IFS=$'\x1f' read -r pn ver archive_path <<< "${rec}"
      if [ "${has_all_map}" = true ]; then
        if [ -z "${_out_all_arch[$pn]:-}" ]; then
          _out_all_arch["$pn"]="${ver}"$'\x1f'"${archive_path}"
        else
          _out_all_arch["$pn"]+=$'\n'"${ver}"$'\x1f'"${archive_path}"
        fi
      fi
      if [ -z "${_out_latest_arch[$pn]:-}" ] || [ "${archive_path}" -nt "${_out_latest_arch[$pn]}" ]; then
        _out_latest_arch["$pn"]="${archive_path}"
        _out_latest_ver["$pn"]="${ver}"
      fi
    done
  fi
}

# Resolves an installed binary version by matching manifest, DISTRIB_BASE archive SHA-256, or native probe.
function resolveInstalledBinaryVersion() {
  local bin_file="$1" ver_mode="$2" bin_sha="$3" latest_ver="$4" latest_arch="$5" all_archives="$6" m_ver="$7" m_sha="$8" archive_ext="$9"
  local cand_sha cand_ver cand_arch matched_ver

  # Fast path: valid deploy manifest matches current binary AND either matches latest archive or no distrib is present
  if [ -n "${bin_sha}" ] && [ -n "${m_ver}" ] && [ "${m_sha}" == "${bin_sha}" ]; then
    if [ -z "${latest_ver}" ] || [ "${m_ver}" == "${latest_ver}" ]; then
      printf '%s' "${m_ver}"
      return 0
    fi
  fi

  # Archive hash check against DISTRIB_BASE (handles pre-existing installs or upgraded distrib)
  if [ -n "${bin_sha}" ] && [ -n "${latest_arch}" ]; then
    cand_sha=$(getArchiveMemberSha256 "${archive_ext}" "${latest_arch}" "${bin_file}" || true)
    if [ -n "${cand_sha}" ] && [ "${cand_sha}" == "${bin_sha}" ]; then
      printf '%s' "${latest_ver}"
      return 0
    elif [ -n "${all_archives}" ]; then
      matched_ver=""
      while IFS=$'\x1f' read -r cand_ver cand_arch; do
        [ -z "${cand_arch}" ] || [ "${cand_arch}" == "${latest_arch}" ] && continue
        cand_sha=$(getArchiveMemberSha256 "${archive_ext}" "${cand_arch}" "${bin_file}" || true)
        if [ -n "${cand_sha}" ] && [ "${cand_sha}" == "${bin_sha}" ]; then
          matched_ver="${cand_ver}"
          break
        fi
      done <<< "${all_archives}"
      if [ -n "${matched_ver}" ]; then
        printf '%s' "${matched_ver} (outdated; distrib: ${latest_ver})"
        return 0
      fi
    fi
  fi

  # Fallback: manifest (when outdated vs distrib) or direct binary/go version -m probe
  local ver_str
  if [ -n "${bin_sha}" ] && [ -n "${m_ver}" ] && [ "${m_sha}" == "${bin_sha}" ]; then
    ver_str="${m_ver}"
  else
    ver_str=$(queryBinaryVersion "${DEPLOY_DIR}/${bin_file}" "${ver_mode}")
  fi
  [ -n "${latest_ver}" ] && ver_str="${ver_str} (differs from distrib: ${latest_ver})"
  printf '%s' "${ver_str}"
}

# Generates a formatted report of all compiled binaries currently in the distribution directory.
# Data Flow: [DISTRIB_BASE] -> [Directory Traversal] -> [Version Extraction] -> [Table Output].
function reportDistrib() {
  local filter="${1:-}"
  local separator
  separator=$(makeReportSeparator)

  printReportTableHeader "Distribution Archives (${DISTRIB_BASE})" "Package Name" "Version" "Archive Names" "${separator}"

  if [ ! -d "${DISTRIB_BASE}" ]; then
    echo "Distribution directory not found at ${DISTRIB_BASE}"
    echo "${separator}"
    return
  fi

  local pkg_count=0
  local -A pkg_archives=()
  local -A pkg_versions=()
  local -a records=()

  if collectScopedArchives "${filter}" "" records; then
    local rec pn version archive_path fname
    for rec in "${records[@]}"; do
      IFS=$'\x1f' read -r pn version archive_path <<< "${rec}"
      fname="${archive_path##*/}"
      if [ -z "${pkg_archives[$pn]:-}" ]; then
        pkg_archives["$pn"]="${fname}"
        pkg_versions["$pn"]="${version}"
      else
        pkg_archives["$pn"]="${pkg_archives[$pn]}, ${fname}"
      fi
    done
  fi

  if [ "${#pkg_archives[@]}" -gt 0 ]; then
    local PN_KEY
    for PN_KEY in $(sortedKeys pkg_archives); do
      printf "%-${REPORT_COL1}s | %-${REPORT_COL2}s | %s\n" "${PN_KEY}" "${pkg_versions[$PN_KEY]}" "${pkg_archives[$PN_KEY]}"
      ((pkg_count += 1))
    done
  fi

  if [ "${pkg_count}" -eq 0 ]; then
    if ! isAllScope "${filter}"; then
      echo "No distribution archives found for target: ${filter}"
    else
      echo "No distribution archives found in ${DISTRIB_BASE}"
    fi
  fi
  echo "${separator}"
}

# Inspects DEPLOY_DIR and reports installed binary versions for tools in scope (sorted ascending).
function reportBinaries() {
  local filter="${1:-}"
  local separator
  separator=$(makeReportSeparator)

  printReportTableHeader "Installed Binaries (${HOST_PLATFORM}-${GOARCH} in ${DEPLOY_DIR})" "Package Name" "Binary Name" "Installed Version" "${separator}"

  if [ ! -d "${DEPLOY_DIR}" ]; then
    echo "Installed binaries directory not found at ${DEPLOY_DIR}"
    echo "${separator}"
    return
  fi

  local -a target_tools=()
  resolveScopeTools "${filter}" target_tools || true

  # 1. Discover existing installed binaries for tools in scope
  local -A pkg_bins=() pkg_modes=()
  local -a check_paths=()
  local missing_count=0 show_library_note=false
  local tool info bin_name ver_mode bin_file

  for tool in "${target_tools[@]}"; do
    info=$(getToolBinaryInfo "${tool}") || continue
    bin_name="${info%%|*}"
    ver_mode="${info#*|}"

    if [ "${ver_mode}" == "library" ]; then
      [ "${#target_tools[@]}" -eq 1 ] && show_library_note=true
      continue
    fi

    bin_file="${bin_name}${OS_EXT}"
    if [ -f "${DEPLOY_DIR}/${bin_file}" ]; then
      pkg_bins["$tool"]="${bin_file}"
      pkg_modes["$tool"]="${ver_mode}"
      check_paths+=("${DEPLOY_DIR}/${bin_file}")
    else
      ((missing_count += 1))
    fi
  done

  if [ "${show_library_note}" = true ]; then
    printf "%-${REPORT_COL1}s | %-${REPORT_COL2}s | %s\n" "goleak" "(library-only)" "N/A (imported via go test)"
  fi

  # 2. Batch-compute SHA-256 digests of installed binaries (single sha256sum process)
  local -A installed_sha=()
  if [ "${#check_paths[@]}" -gt 0 ] && command -v sha256sum >/dev/null 2>&1; then
    local sha_line sha_val sha_path sha_base
    local -A base_to_sha=()
    while IFS= read -r sha_line; do
      sha_val="${sha_line%% *}"
      sha_val="${sha_val#\\}"
      sha_path="${sha_line#* }"
      sha_path="${sha_path#\*}"
      sha_path="${sha_path# }"
      sha_base="${sha_path##*/}"
      [ -n "${sha_val}" ] && [ -n "${sha_base}" ] && base_to_sha["$sha_base"]="${sha_val}"
    done < <(sha256sum "${check_paths[@]}" 2>/dev/null || true)

    for tool in "${!pkg_bins[@]}"; do
      bin_file="${pkg_bins[$tool]}"
      if [ -n "${base_to_sha[$bin_file]:-}" ]; then
        installed_sha["$tool"]="${base_to_sha[$bin_file]}"
      fi
    done
  fi

  # 3. Load deploy manifest and index platform archives in DISTRIB_BASE
  local -A manifest_ver=() manifest_sha=()
  loadDeployManifest "${DEPLOY_DIR}/.gobuild_deployed.tsv" manifest_ver manifest_sha

  local archive_ext platform_suffix
  archive_ext=$(getPlatformArchiveExt)
  platform_suffix="_${HOST_PLATFORM}-${GOARCH}${archive_ext}"
  local -A latest_distrib_archive=() latest_distrib_ver=() all_tool_archives=()
  indexPlatformArchives "${filter}" "${platform_suffix}" latest_distrib_archive latest_distrib_ver all_tool_archives

  # 4. Resolve version per tool and print rows sorted ascending by Package Name
  local installed_count=0
  if [ "${#pkg_bins[@]}" -gt 0 ]; then
    local pn_key ver_str
    for pn_key in $(sortedKeys pkg_bins); do
      bin_file="${pkg_bins[$pn_key]}"
      ver_str=$(resolveInstalledBinaryVersion \
        "${bin_file}" "${pkg_modes[$pn_key]}" "${installed_sha[$pn_key]:-}" \
        "${latest_distrib_ver[$pn_key]:-}" "${latest_distrib_archive[$pn_key]:-}" \
        "${all_tool_archives[$pn_key]:-}" "${manifest_ver[$pn_key]:-}" "${manifest_sha[$pn_key]:-}" "${archive_ext}")
      printf "%-${REPORT_COL1}s | %-${REPORT_COL2}s | %s\n" "${pn_key}" "${bin_file}" "${ver_str}"
      ((installed_count += 1))
    done
  fi

  if [ "${installed_count}" -eq 0 ] && [ "${missing_count}" -gt 0 ]; then
    if ! isAllScope "${filter}"; then
      echo "No installed binaries found for target '${filter}' in ${DEPLOY_DIR}"
    else
      echo "No installed binaries found in ${DEPLOY_DIR}"
    fi
  fi
  echo "${separator}"
  if [ "${installed_count}" -gt 0 ]; then
    echo "Installed binaries summary (${HOST_PLATFORM}-${GOARCH} -> ${DEPLOY_DIR}): ${installed_count} installed, ${missing_count} not installed."
  fi
}

# Summarizes inner archive payloads inside a combined outer .zip bundle.
function summarizeBundleContents() {
  local archive="$1"
  local fallback_tag="${2:-}"

  if ! command -v unzip >/dev/null 2>&1; then
    [ -n "${fallback_tag}" ] && printf '%s' "${fallback_tag//-/, }"
    return 0
  fi

  local listing
  if ! listing=$(unzip -Z1 "${archive}" 2>/dev/null); then
    printf '%s' "unreadable/corrupt zip"
    return 0
  fi

  local -a items=()
  local has_distrib=false has_src=false
  local entry base
  while IFS= read -r entry; do
    [ -z "${entry}" ] && continue
    [[ "${entry}" == */ ]] && continue
    if [[ "${entry}" == bin/distrib/* ]]; then
      has_distrib=true
      continue
    elif [[ "${entry}" == src/* ]]; then
      has_src=true
      continue
    fi
    base="${entry##*/}"
    if [[ "${base}" =~ _((linux|windows)-[^/]+)$ ]]; then
      items+=("${BASH_REMATCH[1]}")
    elif [[ "${entry}" == bin/* || "${entry}" != */* ]]; then
      items+=("${base}")
    fi
  done <<< "${listing}"

  [ "${has_distrib}" = true ] && items+=("+distrib")
  [ "${has_src}" = true ] && items+=("+src")

  if [ "${#items[@]}" -eq 0 ]; then
    printf '%s' "empty"
  else
    local joined
    joined=$(printf ', %s' "${items[@]}")
    printf '%s' "${joined#, }"
  fi
}

# Extracts tool name, bundle version, and platform tag from a combined bundle filename.
function parseBundleFilename() {
  local fname="$1"
  local -n _pkg_tool="$2"
  local -n _pkg_ver="$3"
  local -n _pkg_tag="$4"

  local stem="${fname%.zip}"
  local base_ver="${stem}"
  _pkg_tool=""
  _pkg_ver=""
  _pkg_tag=""

  case "${stem}" in
    *-win-lnx)
      _pkg_tag="win-lnx"
      base_ver="${stem%-win-lnx}"
      ;;
    *-win)
      _pkg_tag="win"
      base_ver="${stem%-win}"
      ;;
    *-lnx)
      _pkg_tag="lnx"
      base_ver="${stem%-lnx}"
      ;;
  esac

  local candidate matched=""
  for candidate in "${MASTER_TOOLS[@]}"; do
    if [[ "${base_ver}" == "${candidate}-"* ]] && [ "${#candidate}" -gt "${#matched}" ]; then
      matched="${candidate}"
    fi
  done

  if [ -n "${matched}" ]; then
    _pkg_tool="${matched}"
    _pkg_ver="${base_ver#"${matched}"-}"
    return 0
  fi

  # Fallback for repository packages outside MASTER_TOOLS (split at first -v?[0-9]* segment)
  local prefix="${base_ver}" rest=""
  if [[ "${base_ver}" =~ ^([a-zA-Z0-9_-]+)-(v?[0-9][0-9A-Za-z._-]*)$ ]]; then
    # Peel trailing segments until prefix has no trailing version-like tokens
    while [[ "${prefix}" =~ ^(.+)-(v?[0-9][^_]*)$ ]]; do
      rest="${BASH_REMATCH[2]}${rest:+-${rest}}"
      prefix="${BASH_REMATCH[1]}"
    done
    _pkg_tool="${prefix}"
    _pkg_ver="${rest}"
    return 0
  fi

  _pkg_tool="${base_ver}"
  _pkg_ver="-"
  return 0
}

# Parses a comma/wildcard scope filter safely with globbing disabled into an output array.
function splitScopePatterns() {
  local filter="$1"
  local -n _split_patterns="$2"
  _split_patterns=()

  set -f
  local raw_item
  for raw_item in ${filter//,/ }; do
    [ -n "${raw_item}" ] && _split_patterns+=("${raw_item}")
  done
  set +f
}

# Returns 0 when at least one .zip bundle in PACKAGE_BASE matches the provided scope filter.
function hasMatchingBundleInPackageBase() {
  local filter="${1:-}"
  [ -d "${PACKAGE_BASE}" ] || return 1

  local -a patterns=()
  splitScopePatterns "${filter}" patterns
  [ "${#patterns[@]}" -gt 0 ] || return 1

  local f pn bver btag pat
  for f in "${PACKAGE_BASE}"/*.zip; do
    [ -f "${f}" ] || continue
    parseBundleFilename "${f##*/}" pn bver btag
    for pat in "${patterns[@]}"; do
      # shellcheck disable=SC2053 # Intentional glob pattern match for repository bundles
      if [[ "${pn}" == ${pat} ]]; then
        return 0
      fi
    done
  done
  return 1
}

# Inspects PACKAGE_BASE and reports combined outer .zip bundle versions/contents for tools in scope.
function reportPackages() {
  local filter="${1:-}"
  local separator
  separator=$(makeReportSeparator)

  printReportTableHeader "Packaged Bundles (${PACKAGE_BASE})" "Package Name" "Bundle Version" "Bundle Archives" "${separator}"

  if [ ! -d "${PACKAGE_BASE}" ]; then
    echo "Package directory not found at ${PACKAGE_BASE}"
    echo "${separator}"
    return 0
  fi

  local -A allowed_map=()
  local -a scope_globs=()
  local scope_all=false
  if isAllScope "${filter}"; then
    scope_all=true
  else
    local -a allowed_tools=()
    resolveScopeTools "${filter}" allowed_tools >/dev/null 2>&1 || true
    local t
    for t in "${allowed_tools[@]}"; do
      allowed_map["$t"]=1
    done
    splitScopePatterns "${filter}" scope_globs
  fi

  local -A pkg_bundles=() pkg_versions=() pkg_latest=()
  local f fname pn bver btag contents ver_label entry_str glob_pat matched_extra
  for f in "${PACKAGE_BASE}"/*.zip; do
    [ -f "${f}" ] || continue
    fname="${f##*/}"
    parseBundleFilename "${fname}" pn bver btag

    if [ "${scope_all}" = false ] && [ -z "${allowed_map[$pn]:-}" ]; then
      matched_extra=false
      for glob_pat in "${scope_globs[@]}"; do
        # shellcheck disable=SC2053 # Intentional glob pattern match for repository bundles
        if [[ "${pn}" == ${glob_pat} ]]; then
          matched_extra=true
          break
        fi
      done
      [ "${matched_extra}" = true ] || continue
    fi

    contents=$(summarizeBundleContents "${f}" "${btag}")
    ver_label="${bver}"
    [ -n "${btag}" ] && ver_label="${bver} (${btag})"
    entry_str="${fname} (${contents})"

    if [ -z "${pkg_latest[$pn]:-}" ] || [ "${f}" -nt "${pkg_latest[$pn]}" ]; then
      pkg_latest["$pn"]="${f}"
      pkg_versions["$pn"]="${ver_label}"
    fi
    if [ -z "${pkg_bundles[$pn]:-}" ]; then
      pkg_bundles["$pn"]="${entry_str}"
    else
      pkg_bundles["$pn"]="${pkg_bundles[$pn]}; ${entry_str}"
    fi
  done

  local bundle_count=0
  if [ "${#pkg_bundles[@]}" -gt 0 ]; then
    local pn_key
    for pn_key in $(sortedKeys pkg_bundles); do
      printf "%-${REPORT_COL1}s | %-${REPORT_COL2}s | %s\n" "${pn_key}" "${pkg_versions[$pn_key]}" "${pkg_bundles[$pn_key]}"
      ((bundle_count += 1))
    done
  fi

  if [ "${bundle_count}" -eq 0 ]; then
    if [ "${scope_all}" = false ]; then
      echo "No packaged bundles found for target '${filter}' in ${PACKAGE_BASE}"
    else
      echo "No packaged bundles found in ${PACKAGE_BASE}"
    fi
  fi
  echo "${separator}"
  if [ "${bundle_count}" -gt 0 ]; then
    echo "Packaged bundles summary (${PACKAGE_BASE}): ${bundle_count} tool bundle group(s) listed."
  fi
}

# Extracts compiled platform-specific binaries in scope from DISTRIB_BASE into DEPLOY_DIR.
# Arguments: $1 (optional scope filter: comma/wildcard list, or empty/all).
function deployDistrib() {
  local filter="${1:-}"
  local archive_ext
  archive_ext=$(getPlatformArchiveExt)
  local platform_suffix="_${HOST_PLATFORM}-${GOARCH}${archive_ext}"

  if [ ! -d "${DISTRIB_BASE}" ]; then
    echo "Error: Distribution directory not found at ${DISTRIB_BASE}"
    return 1
  fi

  if [ "${archive_ext}" == ".zip" ] && ! command -v unzip >/dev/null 2>&1; then
    echo "Error: 'unzip' is required to extract Windows .zip archives."
    return 1
  fi
  if [ "${archive_ext}" == ".tar.xz" ] && ! command -v tar >/dev/null 2>&1; then
    echo "Error: 'tar' is required to extract Linux .tar.xz archives."
    return 1
  fi

  # 1. Resolve target tools in scope (deduplicated, preserving MASTER_TOOLS order)
  local -a target_tools=()
  if ! resolveScopeTools "${filter}" target_tools; then
    echo "Error: No valid tools matched --scope '${filter}'."
    return 1
  fi

  # 2. Discover newest matching platform archive per scoped tool (tree + flat layouts)
  local -A latest_archive=() latest_version=()
  indexPlatformArchives "${filter}" "${platform_suffix}" latest_archive latest_version

  # 3. Validate archive members and extract binaries into DEPLOY_DIR
  echo -e "\nDeploying ${HOST_PLATFORM}-${GOARCH} (${archive_ext}) binaries from ${DISTRIB_BASE} to ${DEPLOY_DIR}..."
  local deployed_pkgs=0
  local deployed_bins=0
  local deploy_errors=0
  local non_library_targets=0
  local dir_created=false
  local -A deployed_manifest=()
  local tool

  for tool in "${target_tools[@]}"; do
    if [ "${tool}" == "goleak" ]; then
      if [ "${#target_tools[@]}" -eq 1 ]; then
        echo "  [Skipped] goleak (library-only package, no binary archive)"
      fi
      continue
    fi
    ((non_library_targets += 1))

    local archive="${latest_archive[$tool]:-}"
    if [ -z "${archive}" ]; then
      if ! isAllScope "${filter}"; then
        echo "  [Missing] No ${HOST_PLATFORM}-${GOARCH} archive found for '${tool}'"
      fi
      continue
    fi

    local listing=""
    if ! listing=$(listArchiveMembers "${archive_ext}" "${archive}") || [ -z "${listing}" ]; then
      echo "  [FAILED ] Corrupt or empty archive: ${archive##*/}"
      ((deploy_errors += 1))
      continue
    fi

    local -a clean_members=()
    local unsafe_member=false
    local raw_m
    while IFS= read -r raw_m; do
      [ -z "${raw_m}" ] && continue
      local clean_m="${raw_m#./}"
      if [[ -z "${clean_m}" || "${clean_m}" == /* || "${clean_m}" == *".."* || "${clean_m}" == *"/"* || "${clean_m}" == *"\\"* ]]; then
        unsafe_member=true
        break
      fi
      clean_members+=("${clean_m}")
    done <<< "${listing}"

    if [ "${unsafe_member}" = true ] || [ "${#clean_members[@]}" -eq 0 ]; then
      echo "  [FAILED ] Refusing archive with unsafe or non-flat member paths: ${archive##*/}"
      ((deploy_errors += 1))
      continue
    fi

    if [ "${dir_created}" = false ]; then
      if ! mkdir -p "${DEPLOY_DIR}"; then
        echo "  [FAILED ] Unable to create deploy directory: ${DEPLOY_DIR}"
        return 1
      fi
      dir_created=true
    fi

    if extractArchive "${archive_ext}" "${archive}" "${DEPLOY_DIR}"; then
      if [ "${HOST_PLATFORM}" == "linux" ]; then
        local bin_name
        for bin_name in "${clean_members[@]}"; do
          [ -f "${DEPLOY_DIR}/${bin_name}" ] && chmod +x "${DEPLOY_DIR}/${bin_name}"
        done
      fi
      if [ "${DO_DEPLOY_MANIFEST}" = true ] && command -v sha256sum >/dev/null 2>&1; then
        local info_meta primary_bin primary_sha
        info_meta=$(getToolBinaryInfo "${tool}" || true)
        if [ -n "${info_meta}" ]; then
          primary_bin="${info_meta%%|*}${OS_EXT}"
          if [ -f "${DEPLOY_DIR}/${primary_bin}" ]; then
            primary_sha=$(sha256sum "${DEPLOY_DIR}/${primary_bin}" | awk '{print $1}')
            deployed_manifest["$tool"]="${tool}"$'\t'"${primary_bin}"$'\t'"${latest_version[$tool]}"$'\t'"${primary_sha}"
          fi
        fi
      fi
      ((deployed_pkgs += 1))
      ((deployed_bins += ${#clean_members[@]}))
      echo "  [Deployed] ${tool} (${archive##*/}) -> ${clean_members[*]}"
    else
      echo "  [FAILED ] Failed to extract ${archive##*/} to ${DEPLOY_DIR}"
      ((deploy_errors += 1))
    fi
  done

  if [ "${DO_DEPLOY_MANIFEST}" = true ] && [ "${#deployed_manifest[@]}" -gt 0 ]; then
    local manifest_file="${DEPLOY_DIR}/.gobuild_deployed.tsv"
    local manifest_tmp="${manifest_file}.tmp.$$"
    local -A final_manifest=() existing_ver=() existing_sha=() existing_bin=()
    loadDeployManifest "${manifest_file}" existing_ver existing_sha existing_bin
    for tool in "${!existing_ver[@]}"; do
      final_manifest["$tool"]="${tool}"$'\t'"${existing_bin[$tool]}"$'\t'"${existing_ver[$tool]}"$'\t'"${existing_sha[$tool]}"
    done
    for tool in "${!deployed_manifest[@]}"; do
      final_manifest["$tool"]="${deployed_manifest[$tool]}"
    done
    if {
      echo "# gobuild deployed binary manifest"
      for tool in $(sortedKeys final_manifest); do
        printf '%s\n' "${final_manifest[$tool]}"
      done
    } > "${manifest_tmp}" && mv -f "${manifest_tmp}" "${manifest_file}"; then
      :
    else
      rm -f "${manifest_tmp}"
      echo "  [Warning] Unable to update deploy manifest at ${manifest_file}"
    fi
  fi

  echo "Deployment summary (${HOST_PLATFORM}-${GOARCH} -> ${DEPLOY_DIR}): ${deployed_pkgs} package(s), ${deployed_bins} binary(ies) extracted, ${deploy_errors} error(s)."

  if [ "${deploy_errors}" -gt 0 ]; then
    return 1
  fi
  if [ "${deployed_pkgs}" -eq 0 ] && [ "${non_library_targets}" -gt 0 ]; then
    echo "Error: No ${HOST_PLATFORM}-${GOARCH} archives were deployed to ${DEPLOY_DIR}."
    return 1
  fi
  return 0
}

# Normalizes archive version string for combined outer bundle names:
# strips leading 'v' and trailing '-<hexhash|local|head>' (e.g., v20261117-4febdb0 -> 20261117, v0.12.0-36613d3 -> 0.12.0).
function formatBundleVersion() {
  local v="${1:-}"
  v="${v#v}"
  if [[ "${v}" =~ ^(.+)-([0-9a-fA-F]{6,}|local|head)$ ]]; then
    v="${BASH_REMATCH[1]}"
  fi
  printf '%s' "${v}"
}

# Packages one or more platform archives inside a 'bin/' subfolder inside an outer .zip envelope.
function createOuterBundleZip() {
  local out_zip="$1"
  shift
  local -a payloads=("$@")
  local stage_dir tmp_zip rc=0

  if ! stage_dir=$(mktemp -d "${TMPDIR:-/tmp}/gobuild_pkg.XXXXXX" 2>/dev/null); then
    return 1
  fi
  tmp_zip="${stage_dir}/bundle.zip"
  if mkdir -p "${stage_dir}/bin" && cp -f "${payloads[@]}" "${stage_dir}/bin/" && (cd "${stage_dir}" && zip -0 -r -q "${tmp_zip}" bin); then
    mv -f "${tmp_zip}" "${out_zip}" || rc=1
  else
    rc=1
  fi
  rm -rf "${stage_dir}"
  return "${rc}"
}

# Removes older combined .zip bundles for a tool from PACKAGE_BASE, preserving keep_name.
function purgeOldToolBundles() {
  local tool="$1"
  local keep_name="$2"
  local -n _purged_count="$3"

  local old_bundle old_name parsed_tool _bver _btag
  for old_bundle in "${PACKAGE_BASE}"/*.zip; do
    [ -f "${old_bundle}" ] || continue
    old_name="${old_bundle##*/}"
    [ "${old_name}" == "${keep_name}" ] && continue
    parseBundleFilename "${old_name}" parsed_tool _bver _btag
    if [ "${parsed_tool}" == "${tool}" ] && [ -n "${_btag}" ] && [[ "${_bver}" =~ ^[vV]?[0-9] ]]; then
      if rm -f "${old_bundle}"; then
        echo "  [Purged  ] Removed older bundle: ${old_name}"
        ((_purged_count += 1))
      else
        echo "  [Warning ] Failed to remove older bundle: ${old_name}"
      fi
    fi
  done
}

# Packages per-tool archives from DISTRIB_BASE into combined outer .zip envelopes in PACKAGE_BASE.
# Inner layout preserves archives under bin/ (<tool>-<shortver>-<win-lnx|win|lnx>.zip), overwriting existing bundles.
function packageDistrib() {
  local filter="${1:-}"

  if [ ! -d "${DISTRIB_BASE}" ]; then
    echo "Error: Distribution directory not found at ${DISTRIB_BASE}"
    return 1
  fi
  if ! command -v zip >/dev/null 2>&1; then
    echo "Error: 'zip' command is required to create package bundles."
    return 1
  fi

  local -a target_tools=()
  if ! resolveScopeTools "${filter}" target_tools; then
    echo "Error: No valid tools matched --scope '${filter}'."
    return 1
  fi

  local -A win_archives=() win_versions=() lin_archives=() lin_versions=()
  indexPlatformArchives "${filter}" "_windows-${GOARCH}.zip" win_archives win_versions
  indexPlatformArchives "${filter}" "_linux-${GOARCH}.tar.xz" lin_archives lin_versions

  echo -e "\nPackaging archives from ${DISTRIB_BASE} into ${PACKAGE_BASE}..."
  local packaged_count=0 purged_count=0 package_errors=0 non_library_targets=0 dir_created=false
  local tool win_arch lin_arch win_ver lin_ver chosen_ver plat_tag short_ver out_name out_path
  local -a payloads=() payload_names=()

  for tool in "${target_tools[@]}"; do
    if [ "${tool}" == "goleak" ]; then
      if [ "${#target_tools[@]}" -eq 1 ]; then
        echo "  [Skipped] goleak (library-only package, no binary archive)"
      fi
      continue
    fi
    ((non_library_targets += 1))

    win_arch="${win_archives[$tool]:-}"
    lin_arch="${lin_archives[$tool]:-}"
    win_ver="${win_versions[$tool]:-}"
    lin_ver="${lin_versions[$tool]:-}"
    payloads=()
    payload_names=()

    if [ -n "${win_arch}" ] && [ -n "${lin_arch}" ]; then
      plat_tag="win-lnx"
      if [ "${win_ver}" != "${lin_ver}" ]; then
        echo "  [Warning] ${tool}: version mismatch between windows (${win_ver}) and linux (${lin_ver}); using newest archive timestamp"
        if [ "${lin_arch}" -nt "${win_arch}" ]; then chosen_ver="${lin_ver}"; else chosen_ver="${win_ver}"; fi
      else
        chosen_ver="${win_ver}"
      fi
      payloads+=("${lin_arch}" "${win_arch}")
      payload_names+=("${lin_arch##*/}" "${win_arch##*/}")
    elif [ -n "${win_arch}" ]; then
      plat_tag="win"
      chosen_ver="${win_ver}"
      payloads+=("${win_arch}")
      payload_names+=("${win_arch##*/}")
    elif [ -n "${lin_arch}" ]; then
      plat_tag="lnx"
      chosen_ver="${lin_ver}"
      payloads+=("${lin_arch}")
      payload_names+=("${lin_arch##*/}")
    else
      if ! isAllScope "${filter}"; then
        echo "  [Missing] No archives found for '${tool}' in ${DISTRIB_BASE}"
      fi
      continue
    fi

    short_ver=$(formatBundleVersion "${chosen_ver}")
    if [ -z "${short_ver}" ]; then
      echo "  [FAILED  ] Unable to derive version for '${tool}' from '${chosen_ver}'"
      ((package_errors += 1))
      continue
    fi
    out_name="${tool}-${short_ver}-${plat_tag}.zip"
    out_path="${PACKAGE_BASE}/${out_name}"

    if [ "${dir_created}" = false ]; then
      if ! mkdir -p "${PACKAGE_BASE}"; then
        echo "  [FAILED ] Unable to create package directory: ${PACKAGE_BASE}"
        return 1
      fi
      dir_created=true
    fi

    if createOuterBundleZip "${out_path}" "${payloads[@]}"; then
      echo "  [Packaged] ${out_name} (bin/: ${payload_names[*]})"
      ((packaged_count += 1))
      if [ "${DO_PKG_PURGE}" = true ]; then
        purgeOldToolBundles "${tool}" "${out_name}" purged_count
      fi
    else
      echo "  [FAILED  ] Failed to create ${out_name}"
      ((package_errors += 1))
    fi
  done

  echo "Package summary (${DISTRIB_BASE} -> ${PACKAGE_BASE}): ${packaged_count} bundle(s) created, ${purged_count} older bundle(s) purged, ${package_errors} error(s)."

  if [ "${package_errors}" -gt 0 ]; then
    return 1
  fi
  if [ "${packaged_count}" -eq 0 ] && [ "${non_library_targets}" -gt 0 ]; then
    echo "Error: No archives were packaged into ${PACKAGE_BASE}."
    return 1
  fi
  return 0
}

# Updates all Go modules in the current path to their latest versions.
# Functionality: Invokes 'go get -u' which updates dependencies in go.mod.
# Objective: Ensure the tools are built against the most recent bugfixes and features.
function goUpdateModules() {
  go get -u ./...
}

# Locates the compiled binary staging directory via PKG_BIN_PATH or relative BUILD_HOME search.
function resolveBuildBinDir() {
  if [ -n "${PKG_BIN_PATH:-}" ] && [ -f "${PKG_BIN_PATH}" ]; then
    dirname "${PKG_BIN_PATH}"
    return 0
  fi
  local prefix
  for prefix in . .. ../.. ../../..; do
    if [ -d "${prefix}/${BUILD_HOME}" ]; then
      printf '%s' "${prefix}/${BUILD_HOME}"
      return 0
    fi
  done
  return 1
}

# Detects and displays the package version for the compiled binary.
# Arguments: $1 (version flag/mode: v, -v, --v, -V, meta).
# Functionality: Executes the local binary with various version flags or uses 'go version -m' for metadata.
# Data Flow: [Compiled Binary] -> [Version Output] -> [Stdout].
function pkgVersion() {
  local bin_path="${PKG_BIN_PATH:-./${PKG_BIN}${OS_EXT}}"

  if [ ! -f "$bin_path" ]; then
    local bin_dir
    if bin_dir=$(resolveBuildBinDir); then
      [ -f "${bin_dir}/${PKG_BIN}${OS_EXT}" ] && bin_path="${bin_dir}/${PKG_BIN}${OS_EXT}"
    fi
  fi

  case "${1:-}" in
    v | -v | --v)
      "$bin_path" "${1:-}ersion"
      ;;
    -V)
      "$bin_path" "${1:-}=full"
      ;;
    meta)
      local target_bin_path
      target_bin_path=$(toHostToolchainPath "${bin_path}")
      # Pass Windows-native path when on Cygwin/MSYS2 to the Go toolchain for metadata extraction
      go version -m "${target_bin_path}" | grep "^"$'\t'"mod"
      ;;
  esac
}

# Prepares the repository for building by setting up the workspace and extracting version metadata.
# Arguments: $1: PKG_NAME (display name), $2: GitHub Org (or local src dir for LOCAL), $3: Repository Name, $4: Tag Filter Regex, $5: [NOCLONE|LOCAL] (optional).
# Functionality: Creates build/distrib directories, clones/copies the source (unless NOCLONE), and calculates the version string.
# Data Flow: [Remote/Local Source] -> [Local Workspace] -> [APP_VERSION/PKG_VER String Generation].
function repoPrep() {
  local PN="${1:-}" ORG="${2:-}" REPO="${3:-}" FILTER="${4:-}" MODE="${5:-}"
  echo -e "\n----- Building ${PN} -----"
  mkdir -p "${COMPILE_BASE}"
  cd "${COMPILE_BASE}" || exit
  # Clean up existing distribution artifacts (both flat and tree layouts) for this tool
  purgeToolArchives "${PN}"
  # Initialize the compile workspace and the final distribution folder
  if [ "${DO_FLATTEN}" = true ]; then
    mkdir -p "${PN}/${BUILD_HOME}" "${DISTRIB_BASE}"
  else
    mkdir -p "${PN}/${BUILD_HOME}" "${DISTRIB_BASE}/${PN}"
  fi
  cd "${PN}" || exit

  if [ "$MODE" == "LOCAL" ]; then
    local local_src="${ORG}"
    if [ ! -d "${local_src}" ]; then
      echo "Fatal: Local source directory not found for ${PN} at ${local_src}"
      exit 1
    fi
    rm -rf "${REPO:?}"
    mkdir -p "${REPO}"
    cp -R "${local_src}/." "${REPO}/"
    cd "${REPO}" || exit
    local git_meta=""
    git_meta=$( (cd "${local_src}" && git -c safe.directory='*' log -1 --format='%cs %h' -- . 2>/dev/null) || true )
    APP_VERSION="${git_meta%% *}"
    APP_VERSION="${APP_VERSION//-/}"
    if [ -z "${APP_VERSION}" ]; then
      APP_VERSION=$(date -u +%Y%m%d)
    fi
    APP_VERSION=$(normalizeVersionTag "${APP_VERSION}")
    APP_HASH="${git_meta#* }"
    [ "${APP_HASH}" == "${git_meta}" ] && APP_HASH=""
    APP_HASH="${APP_HASH:0:7}"
    APP_HASH="${APP_HASH:-local}"
    export PKG_VER="${APP_VERSION}-${APP_HASH}"
    return
  fi

  if [ "$MODE" == "NOCLONE" ]; then
    mkdir -p "${REPO}" && cd "${REPO}" || exit
    # Extract versioning (YYYYMMDD-HASH) without a full repository clone
    local COMMIT_HASH
    COMMIT_HASH=$(git ls-remote "${GH_BASE_URL}/${ORG}/${REPO}" HEAD 2>/dev/null | cut -c1-7)
    local COMMIT_DATE
    COMMIT_DATE=$(go list -m -json "${MOD_PATH:-${REPO}}@latest" 2>/dev/null | sed -n 's/.*"Time": "\(.*\)T.*/\1/p' | tr -d '-')
    APP_VERSION=$(normalizeVersionTag "${COMMIT_DATE:-latest}")
    APP_HASH="${COMMIT_HASH:-head}"
    export PKG_VER="${APP_VERSION}-${APP_HASH}"
    return
  fi

  # Purge old source to ensure a clean clone
  rm -rf "${REPO:?}"
  if ! git clone "${GH_BASE_URL}/${ORG}/${REPO}"; then
    echo "Fatal: Failed to clone repository ${ORG}/${REPO}"
    exit 1
  fi
  cd "${REPO}" || exit

  # HEURISTIC: Determine the latest semantic tag.
  # Use '|| true' to prevent 'set -e' from crashing if no tags match the filter.
  APP_VERSION=$(git tag -l | grep "${FILTER}" | sort -V | grep -v pre | tail -1 | cut -d'/' -f2 || true)
  # FALLBACK: If no tags match, use the last commit date (YYYYMMDD).
  if [ -z "${APP_VERSION}" ]; then
    APP_VERSION=$(git log -1 --format=%cs | tr -d '-')
  fi
  APP_VERSION=$(normalizeVersionTag "${APP_VERSION}")
  APP_HASH=$(git rev-parse --short=7 HEAD)
  # Combine version and hash for a unique identifier (e.g., v1.2.3-abc1234)
  export PKG_VER="${APP_VERSION}-${APP_HASH}"
}

# Runs static analysis tasks and source code preparation on the cloned repository.
# Arguments: $1 (Environment mode: "VENDOR" to force vendoring, "FULL" for lint/format).
# Functionality: Standardizes the Go module state and ensures the code is formatted and vetted.
# Data Flow: [Source Code] -> [Go Toolchain (tidy, vendor, fmt, vet)] -> [Staged Git Commit].
function codeAnalysis() {
  # Mode: VENDOR - Necessary for tools with large dependency trees or non-standard go.mod files.
  if [ "${1:-}" == "VENDOR" ]; then
    go mod vendor
  fi
  # Synchronize go.mod and go.sum with the actual imports in the source code.
  go mod tidy
  # Mode: FULL - Ensures that the binaries are built from standardized, high-quality source code.
  if [ "${1:-}" == "FULL" ]; then
    go fmt ./...
    go vet ./...
  fi
  # Track all local changes (like vendoring or formatting) in a temporary commit for auditability.
  git add . &>/dev/null
  git commit -m "Final build changes" &>/dev/null || true
}

## Core compilation engine that handles cross-platform Go builds with optional CGO/Zig support.
# Arguments: Space-separated flags like "CMD" (subdir build), "SUB" (shallow subdir), "CGO" (enable Zig CC).
# Functionality: Dynamically sets build paths, env vars, and invokes 'go build' for each target OS.
# Data Flow: [Environment/LDFLAGS] -> [Go Compiler + Zig CC (if CGO)] -> [Architecture-Specific Binaries].
function hasBuildFlag() {
  local needle="$1"
  shift
  local token
  for token in "$@"; do
    [ "$token" == "$needle" ] && return 0
  done
  return 1
}

# Lists compiled binaries and exports PKG_BIN_PATH from the build staging directory.
function finalizeBuiltBinaries() {
  local build_base="$1" return_dir="${2:-}"
  cd "${build_base}" || return 1
  ls -l "${PKG_BIN}${WINOS_EXT}" "${PKG_BIN}"
  PKG_BIN_PATH="$(pwd)/${PKG_BIN}${OS_EXT}"
  export PKG_BIN_PATH
  if [ -n "${return_dir}" ]; then
    cd "${return_dir}" || return 1
  fi
}

function codeBuild() {
  local START_DIR=$PWD
  local PATH_REL=".."
  local BUILD_BASE
  local GO_LDFLAGS="${BASE_LDFLAGS:-}" # Initialize from global base flags
  local CGO=0
  local GOOS

  # LOGIC: Navigate to the appropriate subdirectory based on the tool's repository structure.
  if hasBuildFlag "CMD" "$@"; then
    PATH_REL="../../.."
    cd "cmd/${PKG_BIN}" || exit
  elif hasBuildFlag "SUB" "$@"; then
    PATH_REL="../.."
    cd "${PKG_BIN}" || exit
  elif hasBuildFlag "MAIN" "$@"; then
    PATH_REL=".."
  elif hasBuildFlag "PRE" "$@"; then
    PATH_REL="../.."
  fi

  # Calculate the binary destination relative to the current subdirectory.
  BUILD_BASE="${PATH_REL}/${BUILD_HOME}"

  # Define Linker Flags (LDFLAGS) for version injection and size reduction.
  if [ -n "${PKG_VER_LDFLAG:-}" ]; then
    GO_LDFLAGS="${GO_LDFLAGS} ${PKG_VER_LDFLAG}"
  fi

  # Enable CGO if requested (required for tools like Delve).
  if hasBuildFlag "CGO" "$@"; then
    CGO=1
    GO_LDFLAGS="${GO_LDFLAGS} ${CGO_LDFLAGS:-}"
  else
    CGO=0
  fi

  echo -e "\n  - Compiling version ${PKG_VER}"
  # MAIN LOOP: Build for every Operating System defined in GOOS_LIST.
  for GOOS in "${GOOS_LIST[@]}"; do
    echo "Building for GOOS: $GOOS, GOARCH: $GOARCH"
    # Inject Zig CC as the cross-compiler for C-code dependencies.
    if [ "$CGO" -eq 1 ]; then
      case "$GOOS" in
        "windows")
          export CC="${CC_WINDOWS}"
          ;;
        "linux")
          export CC="${CC_LINUX}"
          ;;
      esac
    fi
    # -s: Omit symbol table and debug info. -w: Omit DWARF symbol table.
    CGO_ENABLED=$CGO GOOS="$GOOS" nice -n 10 go build -ldflags "${GO_LDFLAGS}" "${GO_OPTS[@]}" -o "${BUILD_BASE}/" >/dev/null
  done

  # Verify binaries and export Windows binary path for versioning/archiving.
  finalizeBuiltBinaries "${BUILD_BASE}" "${START_DIR}"
}

# Core compilation engine that leverages 'go install' for remote packages.
# Arguments: $1: Package URL (e.g., golang.org/x/tools/...@latest)
# Functionality: Captures cross-compiled binaries generated by 'go install' in GOPATH and moves them to BUILD_HOME.
# Data Flow: [Remote Module] -> [Go Install + GOPATH] -> [Architecture-Specific Binaries].
function codeInstall() {
  local PKG_URL="${1:-}"
  local START_DIR=$PWD
  local PATH_REL=".."
  local BUILD_BASE="${PATH_REL}/${BUILD_HOME}"
  local GOOS

  local go_host_os
  go_host_os=$(go env GOHOSTOS)

  mkdir -p "${BUILD_BASE}"
  for GOOS in "${GOOS_LIST[@]}"; do
    echo "Installing for GOOS: $GOOS"
    CGO_ENABLED=0 GOOS="$GOOS" nice -n 10 go install -ldflags "${BASE_LDFLAGS}" "${GO_OPTS[@]}" "${PKG_URL}" >/dev/null
    # Resolve the primary GOPATH directory (handles multi-path GOPATH and drive letters)
    local go_bin_base
    go_bin_base=$(go env GOPATH)
    if [[ "$go_bin_base" == *";"* ]]; then
      go_bin_base="${go_bin_base%%;*}"
    elif [[ "$go_bin_base" == *":"* && ! "$go_bin_base" =~ ^[A-Za-z]: ]]; then
      go_bin_base="${go_bin_base%%:*}"
    fi
    local bin_src_dir="${go_bin_base}"
    if command -v cygpath >/dev/null 2>&1; then
      bin_src_dir=$(cygpath "${go_bin_base}")
    elif [ "${IS_WSL}" = true ] && command -v wslpath >/dev/null 2>&1 && [[ "${go_bin_base}" =~ ^[A-Za-z]:[/\\] ]]; then
      bin_src_dir=$(wslpath -u "${go_bin_base}")
    fi
    bin_src_dir="${bin_src_dir}/bin"

    local target_ext=""
    [ "$GOOS" == "windows" ] && target_ext="${WINOS_EXT}"
    if [ "$GOOS" == "${go_host_os}" ]; then
      mv -f "${bin_src_dir}/${PKG_BIN}${target_ext}" "${BUILD_BASE}/"
    else
      mv -f "${bin_src_dir}/${GOOS}_${GOARCH}/${PKG_BIN}${target_ext}" "${BUILD_BASE}/"
    fi
  done

  finalizeBuiltBinaries "${BUILD_BASE}" "${START_DIR}"
}

# Collects compiled binaries and packages them into compressed archives for distribution.
# Arguments: $1: Cleanup target directory, $2: List of extra binaries, $3: "NOPURGE" flag to skip cleanup.
# Functionality: Generates .zip (zip -9) bundles for Windows and .tar.xz bundles for Linux.
# Data Flow: [Compiled Binaries] -> [zip/tar Compression] -> [Distrib Folder] -> [Workspace Purge].
function generateArchive() {
  local PKG_BASE_TARGET="${1:-}"
  local EXTRA_BINS="${2:-}"
  local PURGE_MODE="${3:-}"

  # Navigate to the binary directory (bin/) where compiles are staged.
  local bin_dir
  if ! bin_dir=$(resolveBuildBinDir); then
    echo "Error: Could not locate build bin directory for ${PKG_NAME}."
    return 1
  fi
  cd "${bin_dir}" || exit
  
  # Resolve the list of binaries into an array for safe multi-file handling
  read -r -a bin_array <<< "${PKG_BIN} ${EXTRA_BINS}"
  local win_bin_array=()
  local b
  for b in "${bin_array[@]}"; do
    win_bin_array+=("${b}${WINOS_EXT}")
  done

  if ! command -v zip >/dev/null 2>&1; then
    echo "Error: 'zip' command not found in PATH."
    return 1
  fi

  # ATOMIC PACKAGING: Ensure both Windows (.zip) and Linux (.tar.xz) archives are created successfully.
  local distrib_target_dir="${DISTRIB_BASE}/${PKG_NAME}"
  if [ "${DO_FLATTEN}" = true ]; then
    distrib_target_dir="${DISTRIB_BASE}"
  fi
  local win_archive="${distrib_target_dir}/${PKG_NAME}-${PKG_VER}_windows-amd64.zip"
  local lin_archive="${distrib_target_dir}/${PKG_NAME}-${PKG_VER}_linux-amd64.tar.xz"

  rm -f "${win_archive}"
  zip "${ZIP_OPTS[@]}" "${win_archive}" "${win_bin_array[@]}" || return 1

  if tar "${TAR_OPTS[@]}" "${lin_archive}" "${bin_array[@]}"; then
    # CLEANUP: Remove staged binaries only after successful archival
    rm -f "${win_bin_array[@]}" "${bin_array[@]}"
    # COMPRESSION SUCCESS: Display archiving results.
    echo "  [Archived] ${PKG_NAME} Version: ${PKG_VER}"
    echo "  - Windows: ${PKG_NAME}-${PKG_VER}_windows-amd64.zip"
    echo "  - Linux:   ${PKG_NAME}-${PKG_VER}_linux-amd64.tar.xz"

    # WORKSPACE CLEANUP: Remove the temporary compile folders safely under COMPILE_BASE.
    if [ -n "${COMPILE_BASE:-}" ] && [ -d "${COMPILE_BASE}" ]; then
      cd "${COMPILE_BASE}" || exit
    else
      cd ../../ || exit
    fi
    if [ "${PURGE_MODE}" != "NOPURGE" ]; then
      if [[ -n "${PKG_BASE_TARGET}" && "${PKG_BASE_TARGET}" != "/" && -d "./${PKG_NAME}/${PKG_BASE_TARGET}" ]]; then
        rm -rf "./${PKG_NAME:?}/${PKG_BASE_TARGET:?}"
      fi
      if [[ -n "${PKG_NAME}" && -d "./${PKG_NAME}" ]]; then
        rm -rf "./${PKG_NAME:?}"
      fi
    fi
    return 0
  else
    rm -f "${win_archive}"
    return 1
  fi
}

# --- Tool-Specific Build Functions ---
# Each function encapsulates the environment and build steps for a specific tool.

# Shared standard build pipeline for tools without custom patches/flags.
# Arguments: $1: pkg_name, $2: github_org, $3: pkg_base, $4: pkg_bin, $5: analysis_mode, $6: build_mode, $7: ver_mode, $8: [extra_go_opts], $9: [ldflag_mode]
function buildStandardTool() {
  local pkg_name="$1" org="$2" pkg_base="$3" pkg_bin="$4" analysis_mode="$5" build_mode="$6" ver_mode="$7" extra_go_opts="${8:-}" ldflag_mode="${9:-}"
  (
    PKG_NAME="${pkg_name}"
    PKG_BASE="${pkg_base}"
    PKG_BIN="${pkg_bin}"
    if [ -n "${extra_go_opts}" ]; then
      local -a _extra=()
      read -r -a _extra <<< "${extra_go_opts}"
      GO_OPTS+=("${_extra[@]}")
    fi
    repoPrep "${PKG_NAME}" "${org}" "${PKG_BASE}" "v"
    case "${ldflag_mode}" in
      main_version)
        PKG_VER_LDFLAG="-X main.version=${PKG_VER}"
        ;;
      golangci)
        local go_ver build_date
        go_ver=$(go env GOVERSION 2>/dev/null || true)
        build_date=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
        PKG_VER_LDFLAG="-X 'main.version=${APP_VERSION}' -X 'main.commit=${APP_HASH}' -X 'main.date=${build_date}' -X 'main.goVersion=${go_ver:-go}'"
        ;;
      *)
        PKG_VER_LDFLAG=""
        ;;
    esac
    goUpdateModules
    codeAnalysis "${analysis_mode}"
    codeBuild "${build_mode}"
    pkgVersion "${ver_mode}"
    generateArchive "${PKG_BASE}"
  )
}

function build_gofumpt() { buildStandardTool "gofumpt" "mvdan" "gofumpt" "gofumpt" "" "MAIN" "--v" "" "main_version"; }
function build_govulncheck() { buildStandardTool "govulncheck" "golang" "vuln" "govulncheck" "" "CMD" "-v"; }
function build_golangci-lint() { buildStandardTool "golangci-lint" "golangci" "golangci-lint" "golangci-lint" "" "CMD" "--v" "" "golangci"; }

# staticcheck: Advanced static analysis with a wide range of checks.
# Objectives: Detect bugs, performance issues, and suggest simplifications.
# Data Flow: repoPrep -> codeAnalysis -> codeBuild (CMD/multiple) -> generateArchive.
function build_staticcheck() {
  (
    PKG_NAME=staticcheck
    PKG_BASE=go-tools
    PKG_BIN=${PKG_NAME}
    PKG_ADDONS="structlayout structlayout-optimize structlayout-pretty"
    repoPrep "${PKG_NAME}" dominikh "${PKG_BASE}" "v"
    PKG_VER_LDFLAG=""
    if [ -f lintcmd/version/version.go ]; then
      sed -i "s|const Version = \"devel\"|const Version = \"${PKG_VER}\"|; s|const MachineVersion = \"devel\"|const MachineVersion = \"${APP_VERSION#v}\"|" lintcmd/version/version.go
    fi
    goUpdateModules
    codeAnalysis
    codeBuild "CMD"
    # Verify main binary version before processing addons
    pkgVersion "-v"
    local a
    for a in ${PKG_ADDONS}; do
      PKG_BIN=$a
      cd "${COMPILE_BASE}/${PKG_NAME}/${PKG_BASE}" || exit
      codeBuild "CMD"
      pkgVersion "-v"
    done
    PKG_BIN=${PKG_NAME}
    generateArchive "${PKG_BASE}" "${PKG_ADDONS}"
  )
}

# gopls: The official Go Language Server (LSP) providing IDE-like logic.
# Objectives: Power IDE features like autocompletion, navigation, and refactoring.
# Data Flow: repoPrep -> codeAnalysis -> codeBuild (PRE) -> generateArchive.
function build_gopls() {
  (
    PKG_NAME=gopls
    PKG_BASE=tools
    PKG_BIN=${PKG_NAME}
    repoPrep "${PKG_NAME}" golang "${PKG_BASE}" "${PKG_NAME}"
    PKG_VER_LDFLAG="-X main.version=${PKG_VER}"
    # Navigate to the gopls subdirectory within the tools repository
    cd "${PKG_NAME}" || exit
    goUpdateModules
    codeAnalysis
    codeBuild "PRE"
    pkgVersion "v"
    generateArchive "${PKG_BASE}"
  )
}

# delve (dlv): The standard debugger for the Go programming language.
# Objectives: Provide interactive debugging capabilities (breakpoints, stack traces).
# Data Flow: repoPrep -> codeAnalysis (VENDOR) -> codeBuild (CMD + CGO) -> generateArchive.
function build_delve() {
  (
    PKG_NAME=delve
    PKG_BASE=${PKG_NAME}
    PKG_BIN=dlv
    # Delve specific: PIE (Position Independent Executable) is not supported for all Delve targets.
    # We filter out the -buildmode=pie flag from the global options for this subshell.
    local temp_opts=() opt
    for opt in "${GO_OPTS[@]}"; do
      [[ "${opt}" != "-buildmode=pie" ]] && temp_opts+=("${opt}")
    done
    GO_OPTS=("${temp_opts[@]}")
    repoPrep "${PKG_NAME}" go-delve "${PKG_BASE}" "v"
    PKG_VER_LDFLAG=""
    goUpdateModules
    codeAnalysis "VENDOR"
    codeBuild "CMD" "CGO"
    pkgVersion "v"
    generateArchive "${PKG_BASE}"
  )
}

function build_gocyclo() { buildStandardTool "gocyclo" "fzipp" "gocyclo" "gocyclo" "" "CMD" "meta"; }
function build_goconst() { buildStandardTool "goconst" "jgautheron" "goconst" "goconst" "" "CMD" "meta"; }
function build_interfacebloat() { buildStandardTool "interfacebloat" "sashamelentyev" "interfacebloat" "interfacebloat" "" "MAIN" "meta"; }
function build_nilaway() { buildStandardTool "nilaway" "uber-go" "nilaway" "nilaway" "" "CMD" "meta"; }

# nilness: Advanced static detector for nil panics, part of golang.org/x/tools.
# Objectives: Statically guarantee nil-safety in Go applications.
# Data Flow: repoPrep -> codeInstall -> generateArchive.
function build_nilness() {
  (
    PKG_NAME=nilness
    PKG_BASE=tools
    PKG_BIN=nilness
    MOD_PATH="golang.org/x/tools"
    repoPrep "${PKG_NAME}" golang "${PKG_BASE}" "v" "NOCLONE"
    codeInstall "golang.org/x/tools/go/analysis/passes/nilness/cmd/nilness@latest"
    pkgVersion "meta"
    generateArchive "${PKG_BASE}"
  )
}

# gosec: Inspects source code for common security vulnerabilities.
# Objectives: Automate security auditing and catch common pitfalls early.
# Data Flow: repoPrep -> codeAnalysis -> codeBuild (CMD) -> generateArchive.
function build_gosec() {
  (
    PKG_NAME=gosec
    PKG_BASE=${PKG_NAME}
    PKG_BIN=${PKG_NAME}
    repoPrep "${PKG_NAME}" securego "${PKG_BASE}" "v"
    PKG_VER_LDFLAG="-X 'main.Version=${APP_VERSION}' -X 'main.GitTag=${APP_HASH}' -X 'main.BuildDate=$(date '+%Y/%m/%d')'"
    goUpdateModules
    # Replace removed anthropic-sdk-go v2.19.0+ constant with its literal model ID
    if [ -f autofix/claude.go ]; then
      sed -i 's/anthropic\.ModelClaudeSonnet4_5_20250929/"claude-sonnet-4-5-20250929"/g' autofix/claude.go
    fi
    codeAnalysis
    codeBuild "CMD"
    pkgVersion "--v"
    generateArchive "${PKG_BASE}"
  )
}

function build_gorice() { buildStandardTool "gorice" "geertjohan" "go.rice" "rice" "" "SUB" "meta" "-tags release"; }

function build_gomnd() { buildStandardTool "gomnd" "tommy-muehle" "go-mnd" "mnd" "VENDOR" "CMD" "meta"; }
function build_gocritic() { buildStandardTool "gocritic" "go-critic" "go-critic" "gocritic" "" "CMD" "meta"; }
function build_impl() { buildStandardTool "impl" "josharian" "impl" "impl" "" "MAIN" "meta"; }
function build_gocallvis() { buildStandardTool "gocallvis" "ondrajz" "go-callvis" "go-callvis" "" "MAIN" "meta"; }
function build_benchstat() { buildStandardTool "benchstat" "golang" "perf" "benchstat" "" "CMD" "meta"; }
function build_mockery() { buildStandardTool "mockery" "vektra" "mockery" "mockery" "" "MAIN" "meta"; }
function build_copyloopvar() { buildStandardTool "copyloopvar" "karamaru-alpha" "copyloopvar" "copyloopvar" "" "CMD" "meta"; }

# gosanitize: Strips and inspects Go ELF/PE buildinfo metadata from compiled binaries.
# Objectives: Provide pure-stdlib ELF/PE sanitization (-remove-buildinfo) and hardening inspection (-diag).
# Data Flow: repoPrep (LOCAL) -> go fmt/vet -> codeBuild (MAIN) -> pkgVersion (-v) -> generateArchive.
function build_gosanitize() {
  (
    PKG_NAME=gosanitize
    PKG_BASE=${PKG_NAME}
    PKG_BIN=${PKG_NAME}
    if [ ! -f "${GOSANITIZE_SRC}/main.go" ]; then
      echo "Fatal: Local gosanitize source not found at ${GOSANITIZE_SRC}"
      exit 1
    fi

    repoPrep "${PKG_NAME}" "${GOSANITIZE_SRC}" "${PKG_BASE}" "" "LOCAL"
    PKG_VER_LDFLAG="-X 'main.version=${PKG_VER}'"

    export GOWORK=off
    go fmt ./... >/dev/null
    go vet ./...
    codeBuild "MAIN"
    pkgVersion "-v"
    generateArchive "${PKG_BASE}"
  )
}

function build_goleak() {
  cat <<"EOF"

GOLEAK INTEGRATION NOTE:
------------------------
goleak is a library imported into test binaries via "go test". 
It acts as a gatekeeper that fails tests if it detects any goroutines 
that were started but never finished.

HOW TO USE IT IN A WORKFLOW:
----------------------------
1. Add it to the Go code: add a TestMain function to *_test.go files.
2. Run the tests: execute "go test ./..."
3. The Result: if a leak is found, the "go test" command itself will exit with 
   a non-zero status (failure) and print the leaked goroutine's stack trace.

EOF
}

# ________________________________________________________________________________________________________________________
# Main Build Logic Entry Point
# ________________________________________________________________________________________________________________________

# 0. Parse Command Line Arguments
function requireFlagValue() {
  local flag="$1"
  local val="${2:-}"
  local remaining="$3"
  if [ "$remaining" -lt 2 ] || [[ -z "${val}" || "${val}" =~ ^[[:space:]]*$ || "${val}" == -* ]]; then
    echo "Fatal Error: ${flag} requires a valid non-empty value."
    exit 1
  fi
}

function assertDisjointPaths() {
  local label_a="$1" path_a="$2" label_b="$3" path_b="$4"
  if [[ "${path_a}" == "${path_b}" || "${path_b}" == "${path_a}/"* || "${path_a}" == "${path_b}/"* ]]; then
    echo "Fatal Error: ${label_a} ('${path_a}') and ${label_b} ('${path_b}') must not be identical or nested within each other."
    exit 1
  fi
}

# Normalize --flag=value into two tokens (--flag value) for uniform validation.
declare -a _normalized_args=()
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --install-base=* | --compile-base=* | --distrib-base=* | --package-base=* | --zig-bin=* | --scope=* | --report-type=*)
      _normalized_args+=("${1%%=*}" "${1#*=}")
      ;;
    *)
      _normalized_args+=("$1")
      ;;
  esac
  shift
done
if [ "${#_normalized_args[@]}" -gt 0 ]; then
  set -- "${_normalized_args[@]}"
fi

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --help | -h)
      DO_HELP=true
      shift
      ;;
    --clean-cache)
      DO_CLEAN=true
      shift
      ;;
    --purge-distrib)
      DO_PURGE_DIST=true
      shift
      ;;
    --flatten)
      DO_FLATTEN=true
      shift
      ;;
    --no-flatten)
      DO_FLATTEN=false
      shift
      ;;
    --deploy-manifest)
      DO_DEPLOY_MANIFEST=true
      shift
      ;;
    --purge)
      DO_PKG_PURGE=true
      PKG_PURGE_EXPLICIT=true
      shift
      ;;
    --no-purge)
      DO_PKG_PURGE=false
      PKG_PURGE_EXPLICIT=true
      shift
      ;;
    --install-base)
      requireFlagValue "$1" "${2:-}" "$#"
      INSTALL_BASE="$2"
      INSTALL_BASE_EXPLICIT=true
      shift 2
      ;;
    --compile-base)
      requireFlagValue "$1" "${2:-}" "$#"
      COMPILE_BASE="$2"
      shift 2
      ;;
    --distrib-base)
      requireFlagValue "$1" "${2:-}" "$#"
      DISTRIB_BASE="$2"
      shift 2
      ;;
    --package-base)
      requireFlagValue "$1" "${2:-}" "$#"
      PACKAGE_BASE="$2"
      PACKAGE_BASE_EXPLICIT=true
      shift 2
      ;;
    --zig-bin)
      requireFlagValue "$1" "${2:-}" "$#"
      ZIG_BIN="$2"
      shift 2
      ;;
    build)
      DO_BUILD_MODE=true
      shift
      ;;
    deploy)
      DO_DEPLOY_MODE=true
      shift
      ;;
    diag)
      DO_DIAG_MODE=true
      shift
      ;;
    package)
      DO_PACKAGE_MODE=true
      shift
      ;;
    --scope)
      requireFlagValue "$1" "${2:-}" "$#"
      DO_SCOPE="$2"
      shift 2
      ;;
    --report-type)
      requireFlagValue "$1" "${2:-}" "$#"
      REPORT_TYPE="$2"
      REPORT_TYPE_EXPLICIT=true
      shift 2
      ;;
    *)
      echo "Error: Unknown target or option '$1'"
      if [[ "$1" == "build_all" ]]; then
        echo "Hint: Use 'build --scope all' instead of 'build_all'."
      elif [[ "$1" == build_* ]]; then
        echo "Hint: Use 'build --scope ${1#build_}' instead of '$1'."
      elif [[ "$1" == "--report-distrib" ]]; then
        echo "Hint: Use 'diag --report-type distrib' instead of '--report-distrib'."
      fi
      if [ "${DO_BUILD_MODE}" = false ] && [ "${DO_DEPLOY_MODE}" = false ] && [ "${DO_DIAG_MODE}" = false ] && [ "${DO_PACKAGE_MODE}" = false ]; then
        DO_HELP=true
      fi
      HAS_CLI_ERROR=true
      shift
      ;;
  esac
done

# 0a. Early Help / CLI Error Exit (before path validation or maintenance side effects)
if [ "${HAS_CLI_ERROR}" = true ]; then
  [ "${DO_HELP}" = true ] && displayHelp
  exit 1
fi
if [ "${DO_HELP}" = true ]; then
  displayHelp
  exit 0
fi

# 0b. Validate Modes, Report Options, and Resolve Base Paths
mode_count=0
[ "${DO_BUILD_MODE}" = true ] && ((mode_count += 1))
[ "${DO_DEPLOY_MODE}" = true ] && ((mode_count += 1))
[ "${DO_DIAG_MODE}" = true ] && ((mode_count += 1))
[ "${DO_PACKAGE_MODE}" = true ] && ((mode_count += 1))
if [ "${mode_count}" -gt 1 ]; then
  echo "Fatal Error: 'build', 'deploy', 'diag', and 'package' modes are mutually exclusive."
  exit 1
fi
if { [ "${DO_DEPLOY_MODE}" = true ] || [ "${DO_DIAG_MODE}" = true ] || [ "${DO_PACKAGE_MODE}" = true ]; } && { [ "${DO_CLEAN}" = true ] || [ "${DO_PURGE_DIST}" = true ]; }; then
  echo "Fatal Error: 'deploy', 'diag', and 'package' modes cannot be combined with --clean-cache or --purge-distrib."
  exit 1
fi
if [ "${REPORT_TYPE_EXPLICIT}" = true ] && [ "${DO_DIAG_MODE}" = false ]; then
  echo "Fatal Error: --report-type is only supported in 'diag' mode."
  exit 1
fi
if [ "${PACKAGE_BASE_EXPLICIT}" = true ] && [ "${DO_DIAG_MODE}" = false ]; then
  echo "Fatal Error: --package-base is only supported in 'diag' mode (use --install-base in 'package' mode)."
  exit 1
fi
if [ "${DO_DEPLOY_MANIFEST}" = true ] && [ "${DO_DEPLOY_MODE}" = false ]; then
  echo "Fatal Error: --deploy-manifest is only supported in 'deploy' mode."
  exit 1
fi
if [ "${PKG_PURGE_EXPLICIT}" = true ] && [ "${DO_PACKAGE_MODE}" = false ]; then
  echo "Fatal Error: --purge and --no-purge are only supported in 'package' mode (use --purge-distrib in 'build' or standalone maintenance)."
  exit 1
fi
REPORT_TYPE="${REPORT_TYPE:-all}"
case "${REPORT_TYPE}" in
  distrib | binaries | package | all) ;;
  *)
    echo "Fatal Error: Invalid --report-type '${REPORT_TYPE}'. Expected 'distrib', 'binaries', 'package', or 'all'."
    exit 1
    ;;
esac

if [[ "${DO_FLATTEN}" != "true" && "${DO_FLATTEN}" != "false" ]]; then
  echo "Fatal Error: Invalid DO_FLATTEN value '${DO_FLATTEN}'. Expected 'true' or 'false'."
  exit 1
fi
if [[ "${DO_DEPLOY_MANIFEST}" != "true" && "${DO_DEPLOY_MANIFEST}" != "false" ]]; then
  echo "Fatal Error: Invalid DO_DEPLOY_MANIFEST value '${DO_DEPLOY_MANIFEST}'. Expected 'true' or 'false'."
  exit 1
fi
if [[ "${DO_PKG_PURGE}" != "true" && "${DO_PKG_PURGE}" != "false" ]]; then
  echo "Fatal Error: Invalid DO_PKG_PURGE value '${DO_PKG_PURGE}'. Expected 'true' or 'false'."
  exit 1
fi

INSTALL_BASE="$(normalizePath "${INSTALL_BASE}")"
if [ "${DO_PACKAGE_MODE}" = true ]; then
  DISTRIB_BASE="$(normalizePath "${DISTRIB_BASE:-${DEFAULT_INSTALL_BASE}/distrib}")"
  if [ "${INSTALL_BASE_EXPLICIT}" = true ]; then
    PACKAGE_BASE="${INSTALL_BASE}"
  else
    PACKAGE_BASE="$(normalizePath "${DEFAULT_PACKAGE_BASE}")"
  fi
  COMPILE_BASE=""
elif [ "${DO_DEPLOY_MODE}" = true ] || [ "${DO_DIAG_MODE}" = true ]; then
  DISTRIB_BASE="$(normalizePath "${DISTRIB_BASE:-${DEFAULT_INSTALL_BASE}/distrib}")"
  COMPILE_BASE=""
  if [ "${DO_DIAG_MODE}" = true ] && [ "${REPORT_TYPE}" == "package" ] && [ "${INSTALL_BASE_EXPLICIT}" = true ] && [ "${PACKAGE_BASE_EXPLICIT}" = true ]; then
    echo "Fatal Error: Cannot combine --install-base and --package-base with '--report-type package'. Use one or the other."
    exit 1
  fi
  if [ "${DO_DIAG_MODE}" = true ] && [ "${REPORT_TYPE}" == "package" ] && [ "${INSTALL_BASE_EXPLICIT}" = true ]; then
    PACKAGE_BASE="${INSTALL_BASE}"
  elif [ "${PACKAGE_BASE_EXPLICIT}" = true ]; then
    PACKAGE_BASE="$(normalizePath "${PACKAGE_BASE}")"
  elif [ "${DO_DIAG_MODE}" = true ]; then
    PACKAGE_BASE="$(normalizePath "${DEFAULT_PACKAGE_BASE}")"
  fi
  if [ "${INSTALL_BASE_EXPLICIT}" = true ] && { [ "${DO_DEPLOY_MODE}" = true ] || [ "${REPORT_TYPE}" != "package" ]; }; then
    DEPLOY_DIR="${INSTALL_BASE}"
  elif [ "${HOST_PLATFORM}" == "windows" ]; then
    DEPLOY_DIR="$(normalizePath "${DEFAULT_DEPLOY_DIR_WINDOWS}")"
  else
    DEPLOY_DIR="$(normalizePath "${DEFAULT_DEPLOY_DIR_LINUX}")"
  fi
else
  COMPILE_BASE="$(normalizePath "${COMPILE_BASE:-${INSTALL_BASE}/compile}")"
  DISTRIB_BASE="$(normalizePath "${DISTRIB_BASE:-${INSTALL_BASE}/distrib}")"
fi

validateBasePath "--distrib-base" "${DISTRIB_BASE}"
if [ "${DO_PACKAGE_MODE}" = true ]; then
  validateBasePath "--install-base" "${PACKAGE_BASE}"
  assertDisjointPaths "--install-base" "${PACKAGE_BASE}" "--distrib-base" "${DISTRIB_BASE}"
elif [ "${DO_DEPLOY_MODE}" = false ] && [ "${DO_DIAG_MODE}" = false ]; then
  validateBasePath "--install-base" "${INSTALL_BASE}"
  validateBasePath "--compile-base" "${COMPILE_BASE}"
  assertDisjointPaths "--compile-base" "${COMPILE_BASE}" "--distrib-base" "${DISTRIB_BASE}"
else
  validateBasePath "--install-base" "${DEPLOY_DIR}"
  if [ "${DO_DEPLOY_MODE}" = true ]; then
    assertDisjointPaths "--install-base" "${DEPLOY_DIR}" "--distrib-base" "${DISTRIB_BASE}"
  elif [ "${DO_DIAG_MODE}" = true ]; then
    pkg_base_label="--package-base"
    if [ "${REPORT_TYPE}" == "package" ] && [ "${INSTALL_BASE_EXPLICIT}" = true ]; then
      pkg_base_label="--install-base"
    fi
    validateBasePath "${pkg_base_label}" "${PACKAGE_BASE}"
  fi
fi

readonly INSTALL_BASE COMPILE_BASE DISTRIB_BASE DEPLOY_DIR PACKAGE_BASE DO_FLATTEN DO_DEPLOY_MANIFEST DO_PKG_PURGE

# 1. Pre-Execution Maintenance, Diagnostics, Deploy & Package Phase
maint_target="${DO_SCOPE:-all}"
if [ "${DO_BUILD_MODE}" = true ]; then
  declare -a BUILD_TOOLS=()
  if ! resolveScopeTools "${maint_target}" BUILD_TOOLS; then
    echo "Fatal Error: No valid tools matched --scope '${DO_SCOPE}'."
    exit 1
  fi
  acquireLock
  [ "${DO_CLEAN}" = true ] && cleanCache
  [ "${DO_PURGE_DIST}" = true ] && purgeDistrib "${maint_target}"
elif [ "${DO_DEPLOY_MODE}" = true ]; then
  acquireLock
  deployDistrib "${maint_target}" || exit 1
  exit 0
elif [ "${DO_PACKAGE_MODE}" = true ]; then
  acquireLock
  packageDistrib "${maint_target}" || exit 1
  exit 0
elif [ "${DO_DIAG_MODE}" = true ]; then
  declare -a DIAG_TOOLS=()
  if [ "${REPORT_TYPE}" == "package" ]; then
    if ! resolveScopeTools "${maint_target}" DIAG_TOOLS >/dev/null 2>&1 || [ "${#DIAG_TOOLS[@]}" -eq 0 ]; then
      if ! hasMatchingBundleInPackageBase "${maint_target}"; then
        echo "Fatal Error: No valid tools or packaged bundles matched --scope '${DO_SCOPE}'."
        exit 1
      fi
    fi
    reportPackages "${maint_target}"
  else
    if ! resolveScopeTools "${maint_target}" DIAG_TOOLS || [ "${#DIAG_TOOLS[@]}" -eq 0 ]; then
      echo "Fatal Error: No valid tools matched --scope '${DO_SCOPE}'."
      exit 1
    fi
    [[ "${REPORT_TYPE}" == "distrib" || "${REPORT_TYPE}" == "all" ]] && reportDistrib "${maint_target}"
    [[ "${REPORT_TYPE}" == "binaries" || "${REPORT_TYPE}" == "all" ]] && reportBinaries "${maint_target}"
    [[ "${REPORT_TYPE}" == "all" ]] && reportPackages "${maint_target}"
  fi
  exit 0
elif [ "${DO_CLEAN}" = true ] || [ "${DO_PURGE_DIST}" = true ]; then
  acquireLock
  [ "${DO_CLEAN}" = true ] && cleanCache
  [ "${DO_PURGE_DIST}" = true ] && purgeDistrib "${maint_target}"
  exit 0
else
  # 2b. Display Help Information (when invoked with no mode or maintenance flags)
  displayHelp
  exit 1
fi

# 2c. Build Environment Guards & Zig Toolchain Setup (enforced only when executing builds)
for req_cmd in go git tar zip; do
  if ! command -v "${req_cmd}" >/dev/null 2>&1; then
    echo "Error: Required build dependency '${req_cmd}' not found in PATH."
    exit 1
  fi
done
if [ -z "${GOPATH:-}" ]; then
  GOPATH=$(go env GOPATH 2>/dev/null || true)
fi
if [ -z "${GOPATH:-}" ]; then
  echo "Error: GOPATH is not defined. Please set your Go workspace environment variable."
  exit 1
fi

if [ -z "${ZIG_BIN}" ]; then
  if command -v zig >/dev/null 2>&1; then
    ZIG_BIN=$(command -v zig)
  else
    ZIG_BIN="${DEFAULT_ZIG_BIN}"
  fi
fi
if command -v cygpath >/dev/null 2>&1 && [[ "${ZIG_BIN}" == /* || "${ZIG_BIN}" == *\\* ]]; then
  ZIG_BIN=$(cygpath -m "${ZIG_BIN}")
elif [ "${IS_WSL}" = true ] && command -v wslpath >/dev/null 2>&1 && [[ "$(command -v go 2>/dev/null || true)" == *.exe ]] && [[ "${ZIG_BIN}" == /* ]]; then
  ZIG_BIN=$(wslpath -m "${ZIG_BIN}")
fi
if [[ -z "${ZIG_BIN}" || "${ZIG_BIN}" =~ ^[[:space:]]*$ ]]; then
  echo "Fatal Error: Invalid --zig-bin path '${ZIG_BIN}'."
  exit 1
fi
CC_WINDOWS="${ZIG_BIN} cc -target x86_64-windows-gnu"
CC_LINUX="${ZIG_BIN} cc -target x86_64-linux-musl"
readonly ZIG_BIN CC_WINDOWS CC_LINUX

# 3. Execution Phase: Background Processing and Parallelism
mkdir -p "${LOG_PATH}" "${COMPILE_BASE}" "${DISTRIB_BASE}"
rm -rf "${LOG_PATH:?}"/*.log

SUCCESS_COUNT=0
FAILURE_COUNT=0

if [ "${#BUILD_TOOLS[@]}" -gt 1 ]; then
  echo "Running ${#BUILD_TOOLS[@]} builds in parallel (${BUILD_TOOLS[*]})..."
  declare -a launched_pids=()

  for t in "${BUILD_TOOLS[@]}"; do
    func="build_${t}"
    "$func" >"${LOG_PATH}/${func}.log" 2>&1 &
    pid=$!
    pid_map[$pid]="$func"
    launched_pids+=("$pid")
    echo "  [Started] $func (PID: $pid)"
  done

  function recordBuildResult() {
    local b_pid="$1" b_status="$2"
    [ -n "${b_pid:-}" ] && [ -n "${pid_map[$b_pid]:-}" ] || return 0
    local func_name="${pid_map[$b_pid]}"
    if [ "${b_status}" -eq 0 ]; then
      echo "  [Success] ${func_name} (Finished PID: ${b_pid})"
      ((SUCCESS_COUNT += 1))
    else
      echo "  [FAILED ] ${func_name} - Status: ${b_status} (See ${LOG_PATH}/${func_name}.log)"
      ((FAILURE_COUNT += 1))
    fi
    unset "pid_map[${b_pid}]"
  }

  if [ "${BASH_VERSINFO[0]}" -gt 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 5 ] && [ "${BASH_VERSINFO[1]}" -ge 1 ]; }; then
    while [ "${#pid_map[@]}" -gt 0 ]; do
      finished_pid=""
      exit_status=0
      if wait -n -p finished_pid; then
        exit_status=0
      else
        exit_status=$?
      fi
      recordBuildResult "${finished_pid:-}" "${exit_status}"
    done
  else
    # Fallback for Bash 4.x / 5.0 where 'wait -n -p' is unavailable
    for pid in "${launched_pids[@]}"; do
      exit_status=0
      if wait "$pid"; then
        exit_status=0
      else
        exit_status=$?
      fi
      recordBuildResult "${pid}" "${exit_status}"
    done
  fi
  echo "All parallel build tasks completed."
else
  func="build_${BUILD_TOOLS[0]}"
  echo "Running specific build: ${BUILD_TOOLS[0]}"
  if "$func"; then SUCCESS_COUNT=1; else FAILURE_COUNT=1; fi
fi
BUILD_TOTAL_TIME=$SECONDS

BUILD_STATUS="PASS"
[[ "${FAILURE_COUNT}" -gt 0 ]] && BUILD_STATUS="FAIL" || true

printf "________________________________________________________________________________________________________________________\n"
printf "All builds finished in %dm %ds. Success: %d, Failures: %d, Status: %s\n" "$((BUILD_TOTAL_TIME / 60))" "$((BUILD_TOTAL_TIME % 60))" "${SUCCESS_COUNT}" "${FAILURE_COUNT}" "${BUILD_STATUS}"

printf 'Install Go tools in %s\\ [Windows] or %s [linux] (run '\''%s deploy [--install-base <dir>]'\''), and make sure they are accessible via system path\n' "${DEFAULT_DEPLOY_DIR_WINDOWS//\//\\}" "${DEFAULT_DEPLOY_DIR_LINUX}" "$(basename "$0")"
printf 'On Windows, replicate to %%GOPATH%%\\bin\n'

exit "${FAILURE_COUNT}"
