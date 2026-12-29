#!/bin/bash
# -----------------------------------------------------------------------------
#  rust_upgrade_win.sh
#  v1.1.0xg  2026/12/24  XDG / MIS Center
# -----------------------------------------------------------------------------
#  Purpose:
#    Automates Rust toolchain downloading, building, and deploying on Windows
#    under Cygwin/MSYS2. Supports building custom unified packages with compiled
#    linters/cargo tools in user-space by default (system PATH updates require
#    Administrator privileges) and deploying them.
#
#  Syntax:
#    rust_upgrade_win.sh [--build] [--deploy] [--version <version> | --auto]
#                        [--cc <path>] [--path-update <mode>] [--target-dir <path>]
#                        [--build-dir <path>] [--archive-path <path>] [--force]
#                        [--core-components] [--log [file]] [--help]
#    rust_upgrade_win.sh --detect [text|json]
# -----------------------------------------------------------------------------

# ----- ENVIRONMENT AND INITIALIZATION -----
set -euo pipefail # Exit on error, unset variable, or failed pipeline stage

LOG_INFO_TO_STDERR=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/lib"
for _lib in pkg_core.sh pkg_transfer.sh pkg_archive.sh pkg_json.sh pkg_rust.sh; do
  if [ ! -f "${LIB_DIR}/${_lib}" ]; then
    echo -e "\n*** ERROR09: Shared library not found: ${LIB_DIR}/${_lib}" >&2
    exit 9
  fi
done
# shellcheck source=lib/pkg_core.sh
source "${LIB_DIR}/pkg_core.sh"
# shellcheck source=lib/pkg_transfer.sh
source "${LIB_DIR}/pkg_transfer.sh"
# shellcheck source=lib/pkg_archive.sh
source "${LIB_DIR}/pkg_archive.sh"
# shellcheck source=lib/pkg_json.sh
source "${LIB_DIR}/pkg_json.sh"
# shellcheck source=lib/pkg_rust.sh
source "${LIB_DIR}/pkg_rust.sh"
unset _lib
# rust_upgrade_win.sh uses custom granular error codes and explicit messages
trap - ERR

# Validate Windows POSIX host (Cygwin or MSYS2)
OS_ENV="UNKNOWN"
if [ "${PLATFORM}" == "cygwin" ]; then
  OS_ENV="CYGWIN"
elif [ "${PLATFORM}" == "msys2" ]; then
  OS_ENV="MSYS"
fi

if [ "${OS_ENV}" == "UNKNOWN" ]; then
  echo -e "\n*** ERROR09: Unsupported environment. This script must be run inside Cygwin or MSYS2."
  exit 9
fi

# Backward-local convenience wrappers delegating to shared pkg_core.sh helpers
function to_win_path() { to_syspath "$@"; }
function to_unix_path() { to_posix_path "$@"; }

# Default Directories & Configurations (Windows-style paths with forward slashes)
# These are automatically resolved to POSIX paths (MSYS2 or Cygwin format) at startup.
DEFAULT_TARGET_DIR="d:/dev/rust"
DEFAULT_BUILD_DIR="f:/stage/upload/pending"
XZ_OPTS="${RUST_XZ_OPTS}"

# Populate shared tool, binary, and component arrays from lib/pkg_rust.sh
rust_populate_tool_arrays "windows"
rust_populate_optional_components "windows" "x86_64"
GLOBAL_CARGO_TOOLS=("${RUST_CARGO_TOOLS[@]}")
GLOBAL_CARGO_BINS=("${RUST_CARGO_BINS[@]}")
GLOBAL_BUILTIN_TOOLS=("${RUST_BUILTIN_TOOLS[@]}")
GLOBAL_OPTIONAL_COMPONENTS=("${RUST_OPTIONAL_COMPONENTS[@]}")
GLOBAL_EXCLUDE_COMPONENTS=(
  "clippy-preview" "rustfmt-preview" "rust-analyzer-preview" "rust-linters-custom"
  "${GLOBAL_OPTIONAL_COMPONENTS[@]}"
)

# Resolve system temporary directory via shared detect_temp_root
SYS_TMP_DIR="$(detect_temp_root)"

# Resolve host logical CPU count once for parallel pools and thread budgeting
HOST_CPUS=$(nproc 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-4}")
[[ "${HOST_CPUS}" =~ ^[0-9]+$ ]] && [ "${HOST_CPUS}" -ge 1 ] || HOST_CPUS=4

# Staged variables for traps
TEMP_WORKSPACE=""
RUST_DETECT_TMP_DIR=""
RUST_SCCACHE_ACTIVE_WRAPPER=""
DEPLOY_STAGING=""
DEPLOY_BACKUP=""
DEPLOY_IN_PROGRESS="false"
DEPLOY_BACKED_UP_DIRS=()
DEPLOY_MOVED_DIRS=()
ACTIVE_LINTER_PIDS=()
ACTIVE_BG_PIDS=()

# Persistent directory to cache compiled tools across runs (DRY & speed optimization)
# Can be overridden via RUST_PERSISTENT_TOOLS_DIR environment variable
PERSISTENT_TOOLS_DIR=$(to_unix_path "${RUST_PERSISTENT_TOOLS_DIR:-${SYS_TMP_DIR}/devops/cargo_compiled_tools}")

# Persistent isolated CARGO_HOME to cache registry indexes and crates across runs
# Can be overridden via RUST_CARGO_CACHE_DIR environment variable
BOOTSTRAP_CARGO_HOME=$(to_unix_path "${RUST_CARGO_CACHE_DIR:-${SYS_TMP_DIR}/devops/cargo_cache}")
mkdir -p "${PERSISTENT_TOOLS_DIR}" "${BOOTSTRAP_CARGO_HOME}"
CARGO_HOME=$(to_win_path "${BOOTSTRAP_CARGO_HOME}")
export CARGO_HOME

# Safe deletion delegating to pkg_core.sh (--fast-win async NTFS removal), preserving exit 99
function safe_delete() {
  local path
  for path in "$@"; do
    [ -z "${path}" ] && continue
    if [ -d "${path}" ] && [ ! -L "${path}" ]; then
      safe_rm_rf --fast-win "${path}" || exit 99
    else
      safe_rm_f "${path}" || exit 99
    fi
  done
}

# Synchronous safe deletion (NO --fast-win .trash.* rename/background rmdir).
# MUST be used whenever the parent directory will subsequently be moved or copied.
function safe_delete_sync() {
  local path
  for path in "$@"; do
    [ -z "${path}" ] && continue
    if [ -d "${path}" ] && [ ! -L "${path}" ]; then
      safe_rm_rf "${path}" || exit 99
    else
      safe_rm_f "${path}" || exit 99
    fi
  done
}

# shellcheck disable=SC2329 # Chained onto EXIT trap
cleanup() {
  local pid
  if [ "${#ACTIVE_LINTER_PIDS[@]}" -gt 0 ] || [ "${#ACTIVE_BG_PIDS[@]}" -gt 0 ]; then
    for pid in "${ACTIVE_LINTER_PIDS[@]}" "${ACTIVE_BG_PIDS[@]}"; do
      [ -n "${pid}" ] && kill -TERM "${pid}" 2>/dev/null || true
    done
    for pid in "${ACTIVE_LINTER_PIDS[@]}" "${ACTIVE_BG_PIDS[@]}"; do
      [ -n "${pid}" ] && wait "${pid}" 2>/dev/null || true
    done
    ACTIVE_LINTER_PIDS=()
    ACTIVE_BG_PIDS=()
  fi
  rust_stop_sccache_server
  if [ "${DEPLOY_IN_PROGRESS}" == "true" ] && [ -n "${DEPLOY_BACKUP:-}" ] && [ -d "${DEPLOY_BACKUP}" ]; then
    local restore_dir
    for restore_dir in "${DEPLOY_MOVED_DIRS[@]}"; do
      safe_delete_sync "${TARGET_DIR}/${restore_dir}"
    done
    for restore_dir in "${DEPLOY_BACKED_UP_DIRS[@]}"; do
      if [ -d "${DEPLOY_BACKUP}/${restore_dir}" ]; then
        safe_delete_sync "${TARGET_DIR}/${restore_dir}"
        mv "${DEPLOY_BACKUP}/${restore_dir}" "${TARGET_DIR}/${restore_dir}" 2>/dev/null || true
      fi
    done
    safe_delete "${DEPLOY_BACKUP}"
    DEPLOY_BACKUP=""
    DEPLOY_IN_PROGRESS="false"
  elif [ -n "${DEPLOY_BACKUP:-}" ] && [ -d "${DEPLOY_BACKUP}" ]; then
    safe_delete "${DEPLOY_BACKUP}"
    DEPLOY_BACKUP=""
  fi
  safe_delete "${TEMP_WORKSPACE:-}" "${RUST_DETECT_TMP_DIR:-}" "${DEPLOY_STAGING:-}"
  cleanup_workspace
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Function:    configure_compiler_env
# Description: Normalizes compiler paths, exports CC and compiler target variables,
#              and enables LLD linker optimizations if LLD is detected and usable.
# Arguments:   $1 - Path to C compiler
# Returns:     None
# -----------------------------------------------------------------------------
function configure_compiler_env() {
  local cc_path="$1"
  [ -z "${cc_path}" ] && return 0

  local cc_mixed
  cc_mixed=$(to_mixed_path "${cc_path}")
  CC="${cc_mixed}"
  export CC
  CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="${cc_mixed}"
  export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER

  local cc_dir
  cc_dir=$(dirname "${cc_path}")
  local use_lld="false"
  if [ -x "${cc_dir}/ld.lld.exe" ] && "${cc_dir}/ld.lld.exe" --version &>/dev/null; then
    use_lld="true"
  elif [ -x "${cc_dir}/lld.exe" ] && "${cc_dir}/lld.exe" --version &>/dev/null; then
    use_lld="true"
  elif command -v lld.exe &>/dev/null && lld.exe --version &>/dev/null; then
    use_lld="true"
  fi
  if [ "${use_lld}" == "true" ]; then
    if [[ -z "${RUSTFLAGS:-}" ]]; then
      export RUSTFLAGS="-C link-arg=-fuse-ld=lld"
    elif [[ "${RUSTFLAGS}" != *"-fuse-ld=lld"* ]]; then
      export RUSTFLAGS="${RUSTFLAGS} -C link-arg=-fuse-ld=lld"
    fi
  fi

  if [ "${NO_LTO}" == "true" ]; then
    export CARGO_PROFILE_RELEASE_LTO="false"
    export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=256
  fi
}

# -----------------------------------------------------------------------------
# Function:    register_manifest_components
# Description: Scans standard component directories and records folder basenames
#              into the package component registry manifest.
# Arguments:   $1 - Root path of components to scan
#              $2 - Target manifest filepath
# Returns:     None
# -----------------------------------------------------------------------------
function register_manifest_components() {
  local root_dir="$1"
  local manifest_file="$2"
  [ -d "${root_dir}" ] || return 0

  local comp_path comp_name
  for comp_path in "${root_dir}"/*/; do
    if [ -d "${comp_path}" ]; then
      comp_name="${comp_path%/}"
      comp_name="${comp_name##*/}"
      printf '%s\n' "${comp_name}"
    fi
  done >>"${manifest_file}"
}

# -----------------------------------------------------------------------------
# Function:    update_windows_path
# Description: Persistently appends a folder to the Windows PATH environment
#              variable via Microsoft.Win32.Registry, passing values through
#              environment variables (no command interpolation) and preserving
#              REG_EXPAND_SZ value kind and unexpanded %VAR% entries.
# Arguments:   $1 - Target registry scope ('User' or 'Machine').
#              $2 - Windows path to append.
# Returns:     0 if successfully added, 1 if path was already present,
#              2 if registry access/update failed.
# -----------------------------------------------------------------------------
function update_windows_path() {
  local target_scope="$1"
  local path_to_add="$2"

  # Normalize target path to add (use backslashes, strip trailing slashes)
  local norm_add
  norm_add=$(to_win_path "${path_to_add}")
  while [[ "${norm_add}" == *\\ ]]; do
    norm_add="${norm_add%\\}"
  done

  local ps_rc=0
  # shellcheck disable=SC2016 # Intentional single-quoted PowerShell script; values passed via env vars
  _RUST_PATH_SCOPE="${target_scope}" _RUST_PATH_ADD="${norm_add}" \
    powershell.exe -NoProfile -NonInteractive -Command '
      $scope = $env:_RUST_PATH_SCOPE
      $add = $env:_RUST_PATH_ADD
      if ($scope -eq "User") {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Environment", $true)
      } elseif ($scope -eq "Machine") {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("SYSTEM\CurrentControlSet\Control\Session Manager\Environment", $true)
      } else {
        exit 2
      }
      if (-not $key) { exit 2 }
      try {
        $kind = try { $key.GetValueKind("Path") } catch { [Microsoft.Win32.RegistryValueKind]::ExpandString }
        $current = $key.GetValue("Path", "", [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($null -eq $current) { $current = "" }
        $normAdd = $add.TrimEnd([char]92)
        $parts = @($current -split ";" | Where-Object { $_ -ne "" })
        foreach ($p in $parts) {
          if ($p.TrimEnd([char]92).ToLowerInvariant() -eq $normAdd.ToLowerInvariant()) {
            exit 10
          }
        }
        $newVal = if ($parts.Count -eq 0) { $normAdd } else { ($current.TrimEnd(";") + ";" + $normAdd) }
        $key.SetValue("Path", $newVal, $kind)
        try {
          $sig = "[System.Runtime.InteropServices.DllImport(`"user32.dll`", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Auto)] public static extern System.IntPtr SendMessageTimeout(System.IntPtr hWnd, uint Msg, System.UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out System.UIntPtr lpdwResult);"
          Add-Type -Namespace Win32 -Name NativeMethods -MemberDefinition $sig -ErrorAction Stop
          $res = [System.UIntPtr]::Zero
          [void][Win32.NativeMethods]::SendMessageTimeout([System.IntPtr]0xffff, 0x001A, [System.UIntPtr]::Zero, "Environment", 2, 5000, [ref]$res)
        } catch {
          # Non-fatal: PATH is already persisted in registry
        }
        exit 0
      } finally {
        $key.Close()
      }
    ' || ps_rc=$?

  case "${ps_rc}" in
    0) return 0 ;;
    10) return 1 ;;
    *)
      echo "*** ERROR: Failed to update ${target_scope} PATH registry value (exit=${ps_rc})." >&2
      return 2
      ;;
  esac
}

# -----------------------------------------------------------------------------
# Function:    is_elevated
# Description: Verifies if the script is running with elevated Administrator
#              privileges on Windows.
# Arguments:   None
# Returns:     Prints "true" if running as Administrator, "false" otherwise.
# -----------------------------------------------------------------------------
function is_elevated() {
  net session &>/dev/null && echo "true" || echo "false"
}

# Display script help menu
function show_help() {
  echo "Usage: $(basename "$0") [options]"
  echo ""
  echo "Modes (At least one operational mode, --detect, --linters, or --package-citools must be specified):"
  echo "  --build              Build a custom unified Rust toolchain with compiled linters."
  echo "  --deploy             Deploy/extract a pre-built Rust custom toolchain package."
  echo "  --detect [text|json] Detect current Rust installation and linters status."
  echo "  --linters [<path>]   Install linters/cargo tools. If <path> is provided, extracts"
  echo "                       precompiled binaries directly from that archive."
  echo "  --package-citools [path] Package compiled linters into a tar.xz archive."
  echo ""
  echo "Options:"
  echo "  --version <version>  Specify the target Rust version (e.g., 1.96.1)."
  echo "  --auto               Auto-detect the latest stable Rust version."
  echo "  --cc <path>          Path to custom C compiler (e.g., d:/dev/mingw64/bin/gcc.exe)."
  echo "  --perl <path>        Path to native Windows Perl (e.g., Strawberry Perl root d:/dev/perl,"
  echo "                       bin dir, or perl.exe). Overrides PERL env var."
  echo "  --path-update <mode> PATH update mode: none (default), user, system, script."
  echo "                         none:   Do not modify environment variables."
  echo "                         user:   Persistently append bin/ to User PATH (via registry/setx)."
  echo "                         system: Persistently append bin/ to System PATH (requires Admin)."
  echo "                         script: Generate local setup scripts (env.sh / env.bat)."
  echo "  --target-dir <path>  Target directory for --deploy (default: d:/dev/rust)."
  echo "  --build-dir <path>   Output directory for built packages (default: f:/stage/upload/pending)."
  echo "  --archive-path <path> Path to custom archive to deploy (omitting defaults to pending folder)."
  echo "  --force              Force download, compilation, or deployment even if versions match."
  echo "  --core-components    Deploy core compiler only (exclude docs, preview components)."
  echo "  --no-lto             Disable Link-Time Optimization (LTO) and use parallel codegen"
  echo "                       units to speed up Cargo compilation (release build speedup)."
  echo "  --jobs, -j <n>       Number of parallel linter build workers (default: auto from CPU cores)."
  echo "  --log [file]         Redirect stdout/stderr to a log file (default: /var/log/rust_upgrade_win.log)."
  echo "  --help, -h           Show this help message and exit."
  echo ""
  echo "Bundled cargo tools include bindgen-cli (bindgen), cargo-c (cargo-capi, cargo-cbuild, cargo-cinstall, cargo-ctest), and sccache."
  echo "Cargo install defaults to refreshed deps (index.crates.io + cargo update) with --locked fallback."
  echo "Env overrides: RUST_CARGO_LOCKED=true (strict --locked), RUST_STRICT_UNLOCKED=true (no fallback),"
  echo "               RUST_CACHE_BASE, SCCACHE_DIR, RUSTC_WRAPPER, SCCACHE_CACHE_SIZE (default: 5G)."
  echo ""
}

# ----- ARGUMENT PARSING -----
RUN_BUILD="false"
RUN_DEPLOY="false"
RUN_DETECT="false"
DETECT_FORMAT="text"
RUST_VERSION=""
HAS_VERSION="false"
HAS_AUTO="false"
CC_CUSTOM_PATH=""
PERL_CUSTOM_PATH="${PERL:-}"
PERL_FROM_CLI="false"
PATH_UPDATE_MODE="none"
TARGET_DIR="${DEFAULT_TARGET_DIR}"
BUILD_DIR="${DEFAULT_BUILD_DIR}"
ARCHIVE_PATH=""
FORCE_INSTALL="false"
CORE_COMPONENTS="false"
HAS_LOG="false"
LOG_FILE="/var/log/rust_upgrade_win.log"
HAS_PACKAGE_CITOOLS="false"
PACKAGE_CITOOLS_NAME=""
HAS_LINTERS="false"
LINTERS_ARCHIVE=""
NO_LTO="false"
PARALLEL_JOBS="${RUST_BUILD_JOBS:-}"
SHOW_HELP="false"

while [ $# -gt 0 ]; do
  case "$1" in
    --build)
      RUN_BUILD="true"
      shift
      ;;
    --deploy)
      RUN_DEPLOY="true"
      shift
      ;;
    --detect)
      RUN_DETECT="true"
      if [ -n "${2:-}" ] && [[ "${2}" != -* ]]; then
        case "$2" in
          text | json)
            DETECT_FORMAT="$2"
            shift 2
            ;;
          *) echo "ERROR: --detect format must be 'text' or 'json'." && exit 1 ;;
        esac
      else
        shift
      fi
      ;;
    --version)
      RUST_VERSION=$(require_opt_value "--version" "${2:-}" 1)
      HAS_VERSION="true"
      shift 2
      ;;
    --auto)
      HAS_AUTO="true"
      shift
      ;;
    --cc)
      CC_CUSTOM_PATH=$(require_opt_value "--cc" "${2:-}" 1)
      shift 2
      ;;
    --perl)
      PERL_CUSTOM_PATH=$(require_opt_value "--perl" "${2:-}" 1)
      PERL_FROM_CLI="true"
      shift 2
      ;;
    --path-update)
      val=$(require_opt_value "--path-update" "${2:-}" 1)
      case "${val}" in
        none | user | system | script)
          PATH_UPDATE_MODE="${val}"
          shift 2
          ;;
        *) echo "ERROR: Invalid PATH mode. Options: none, user, system, script." && exit 1 ;;
      esac
      ;;
    --target-dir)
      TARGET_DIR=$(require_opt_value "--target-dir" "${2:-}" 1)
      shift 2
      ;;
    --build-dir)
      BUILD_DIR=$(require_opt_value "--build-dir" "${2:-}" 1)
      shift 2
      ;;
    --archive-path)
      ARCHIVE_PATH=$(require_opt_value "--archive-path" "${2:-}" 1)
      shift 2
      ;;
    --force)
      FORCE_INSTALL="true"
      shift
      ;;
    --core-components)
      CORE_COMPONENTS="true"
      shift
      ;;
    --log)
      HAS_LOG="true"
      if [ -n "${2:-}" ] && [[ "$2" != -* ]]; then
        LOG_FILE=$(to_unix_path "$2")
        shift 2
      else
        shift
      fi
      ;;
    --package-citools)
      HAS_PACKAGE_CITOOLS="true"
      if [ -n "${2:-}" ] && [[ "$2" != -* ]]; then
        PACKAGE_CITOOLS_NAME="$2"
        shift 2
      else
        shift
      fi
      ;;
    --linters)
      HAS_LINTERS="true"
      if [ -n "${2:-}" ] && [[ "$2" != -* ]]; then
        LINTERS_ARCHIVE="$2"
        shift 2
      else
        shift
      fi
      ;;
    --no-lto)
      NO_LTO="true"
      shift
      ;;
    -j | --jobs)
      if [ -z "${2:-}" ] || ! [[ "$2" =~ ^[0-9]+$ ]] || [ "$2" -lt 1 ]; then
        echo "ERROR: $1 requires a positive integer." && exit 1
      fi
      PARALLEL_JOBS="$2"
      shift 2
      ;;
    --jobs=*)
      val="${1#--jobs=}"
      if [ -z "${val}" ] || ! [[ "${val}" =~ ^[0-9]+$ ]] || [ "${val}" -lt 1 ]; then
        echo "ERROR: --jobs requires a positive integer." && exit 1
      fi
      PARALLEL_JOBS="${val}"
      shift
      ;;
    -h | --help)
      SHOW_HELP="true"
      shift
      ;;
    *)
      echo "ERROR: Unknown option: $1"
      show_help
      exit 1
      ;;
  esac
done

if [ "${SHOW_HELP}" == "true" ]; then
  show_help
  exit 0
fi

# Validation: Mutually exclusive modes and requirements
if [ "${RUN_DETECT}" == "true" ]; then
  if [ "${RUN_BUILD}" == "true" ] || [ "${RUN_DEPLOY}" == "true" ]; then
    echo "ERROR: --detect cannot be combined with --build or --deploy." && exit 1
  fi
fi

if [ "${RUN_DETECT}" == "false" ] && [ "${RUN_BUILD}" == "false" ] && [ "${RUN_DEPLOY}" == "false" ] && [ "${HAS_PACKAGE_CITOOLS}" == "false" ] && [ "${HAS_LINTERS}" == "false" ]; then
  echo "ERROR: You must specify --build, --deploy, --detect, --linters, or --package-citools."
  show_help
  exit 1
fi

# Resolve default package name for citools
if [ "${HAS_PACKAGE_CITOOLS}" == "true" ]; then
  HAS_LINTERS="true"
fi

if [ "${RUN_DETECT}" == "false" ] && [ "${HAS_VERSION}" == "false" ] && [ "${HAS_AUTO}" == "false" ] && [ "${HAS_LINTERS}" == "false" ] && [ "${HAS_PACKAGE_CITOOLS}" == "false" ]; then
  echo "ERROR: You must specify a version (--version <version> or --auto) or run in standalone linter mode."
  exit 1
fi

if [ "${HAS_VERSION}" == "true" ] && [ "${HAS_AUTO}" == "true" ]; then
  echo "ERROR: --version and --auto are mutually exclusive."
  exit 1
fi

# Validate explicit --version format to prevent URL/path traversal
if [ "${HAS_VERSION}" == "true" ] && ! rust_validate_semver "${RUST_VERSION}"; then
  echo "ERROR: Invalid --version format '${RUST_VERSION}'. Expected semver (e.g., 1.96.1)."
  exit 1
fi

# Normalize user/default paths to native POSIX format for consistent Cygwin/MSYS2 behavior
TARGET_DIR=$(to_unix_path "${TARGET_DIR}")
BUILD_DIR=$(to_unix_path "${BUILD_DIR}")
[ -n "${ARCHIVE_PATH}" ] && ARCHIVE_PATH=$(to_unix_path "${ARCHIVE_PATH}")
[ -n "${LINTERS_ARCHIVE}" ] && LINTERS_ARCHIVE=$(to_unix_path "${LINTERS_ARCHIVE}")
if [ -n "${PACKAGE_CITOOLS_NAME}" ] && { [[ "${PACKAGE_CITOOLS_NAME}" == */* ]] || [[ "${PACKAGE_CITOOLS_NAME}" == *\\* ]]; }; then
  PACKAGE_CITOOLS_NAME=$(to_unix_path "${PACKAGE_CITOOLS_NAME}")
fi

if [ "${PATH_UPDATE_MODE}" == "system" ] && [ "$(is_elevated)" != "true" ]; then
  echo -e "\n*** ERROR02: Administrator privileges are required for system PATH updates."
  exit 2
fi

# Create unified temporary workspace for all operations
if [ "${RUN_BUILD}" == "true" ] || [ "${RUN_DEPLOY}" == "true" ] || [ "${HAS_LINTERS}" == "true" ] || [ "${HAS_PACKAGE_CITOOLS}" == "true" ]; then
  TIMESTAMP=$(date +%Y%m%d%H%M%S)
  TEMP_WORKSPACE="${SYS_TMP_DIR}/devops/rust-${TIMESTAMP}"
  mkdir -p "${TEMP_WORKSPACE}"
fi

# Log Redirection (preserve clean JSON on stdout for --detect json)
if [ "${HAS_LOG}" == "true" ]; then
  LOG_DIR=$(dirname "${LOG_FILE}")
  mkdir -p "${LOG_DIR}"
  if [ "${RUN_DETECT}" == "true" ] && [ "${DETECT_FORMAT}" == "json" ]; then
    exec 2>>"${LOG_FILE}"
  else
    exec >>"${LOG_FILE}" 2>&1
    echo -e "\n--- Log session started: $(date) ---"
  fi
fi

# -----------------------------------------------------------------------------
# Function:    resolve_cc
# Description: Dynamically locates and validates a suitable C compiler (GCC/MinGW)
#              on the host system. Evaluates CLI custom options, active
#              environment variables, and standard installation directory paths.
#              Excludes native POSIX compilers (Cygwin/MSYS2 native GCC) to
#              avoid runtime DLL dependency conflicts.
# Arguments:   None
# Returns:     Prints the absolute POSIX path of the resolved compiler, or
#              returns empty if no compiler is found.
# -----------------------------------------------------------------------------
function resolve_cc() {
  local cc_resolved=""

  # 1. Check CLI specified path
  if [ -n "${CC_CUSTOM_PATH}" ]; then
    local cli_cc_posix
    cli_cc_posix=$(to_unix_path "${CC_CUSTOM_PATH}")
    if [ -x "${cli_cc_posix}" ]; then
      cc_resolved="${cli_cc_posix}"
    else
      echo "*** WARNING: Specified C compiler at [${CC_CUSTOM_PATH}] was not found or is not executable." >&2
    fi
  fi

  # 2. Check CC environment variable
  if [ -z "${cc_resolved}" ] && [ -n "${CC:-}" ]; then
    local env_cc_posix
    env_cc_posix=$(to_unix_path "${CC}")
    if command -v "${env_cc_posix}" &>/dev/null; then
      local resolved_val
      resolved_val=$(command -v "${env_cc_posix}")
      # Skip Cygwin/MSYS2 native compilers which depend on cygwin1.dll/msys-2.0.dll
      if [[ "${resolved_val}" != "/usr/bin/gcc"* ]] && [[ "${resolved_val}" != "/bin/gcc"* ]] &&
        [[ "${resolved_val}" != "/usr/bin/clang"* ]] && [[ "${resolved_val}" != "/bin/clang"* ]]; then
        cc_resolved="${resolved_val}"
      fi
    elif [ -x "${env_cc_posix}" ]; then
      if [[ "${env_cc_posix}" != "/usr/bin/gcc"* ]] && [[ "${env_cc_posix}" != "/bin/gcc"* ]] &&
        [[ "${env_cc_posix}" != "/usr/bin/clang"* ]] && [[ "${env_cc_posix}" != "/bin/clang"* ]]; then
        cc_resolved="${env_cc_posix}"
      fi
    fi
  fi

  # 3. Check system PATH
  if [ -z "${cc_resolved}" ]; then
    # Look for MinGW-w64 compiler first
    if command -v x86_64-w64-mingw32-gcc.exe &>/dev/null; then
      cc_resolved=$(command -v x86_64-w64-mingw32-gcc.exe)
    elif command -v gcc.exe &>/dev/null; then
      local system_gcc
      system_gcc=$(command -v gcc.exe)
      # Skip Cygwin/MSYS2 native compilers
      if [[ "${system_gcc}" != "/usr/bin/gcc"* ]] && [[ "${system_gcc}" != "/bin/gcc"* ]]; then
        cc_resolved="${system_gcc}"
      fi
    elif command -v clang.exe &>/dev/null; then
      local system_clang
      system_clang=$(command -v clang.exe)
      # Skip Cygwin/MSYS2 native compilers
      if [[ "${system_clang}" != "/usr/bin/clang"* ]] && [[ "${system_clang}" != "/bin/clang"* ]]; then
        cc_resolved="${system_clang}"
      fi
    fi
  fi

  # 4. Check common Windows developer locations (e.g. MinGW64)
  # Resolve Windows drive-prefix paths dynamically using to_unix_path
  if [ -z "${cc_resolved}" ]; then
    local common_paths=(
      "d:/dev/mingw64/bin/gcc.exe"
      "c:/cygwin64/bin/x86_64-w64-mingw32-gcc.exe"
      "c:/msys64/mingw64/bin/gcc.exe"
      "c:/msys64/ucrt64/bin/gcc.exe"
      "/usr/bin/x86_64-w64-mingw32-gcc.exe"
    )
    for path in "${common_paths[@]}"; do
      local posix_path
      posix_path=$(to_unix_path "${path}")
      if [ -x "${posix_path}" ]; then
        cc_resolved="${posix_path}"
        break
      fi
    done
  fi

  # 5. Staging-Bundled Fallback (handled at build-time using staging directories)
  # This returns empty if none found, triggering build pipeline to hook the staging path.
  echo "${cc_resolved}"
}

# -----------------------------------------------------------------------------
# Function:    _normalize_perl_candidate
# Description: Resolves a user-supplied Perl path (root directory like
#              d:/dev/perl, bin directory, or perl.exe) to an executable POSIX
#              path, or prints nothing if not found.
# -----------------------------------------------------------------------------
function _normalize_perl_candidate() {
  local raw="${1:-}"
  [ -z "${raw}" ] && return 0

  local p
  p=$(to_unix_path "${raw}")
  p="${p%/}"

  if [ -f "${p}" ] && [ -x "${p}" ]; then
    echo "${p}"
  elif [ -f "${p}/perl/bin/perl.exe" ] && [ -x "${p}/perl/bin/perl.exe" ]; then
    echo "${p}/perl/bin/perl.exe"
  elif [ -f "${p}/bin/perl.exe" ] && [ -x "${p}/bin/perl.exe" ]; then
    echo "${p}/bin/perl.exe"
  elif [ -f "${p}/perl.exe" ] && [ -x "${p}/perl.exe" ]; then
    echo "${p}/perl.exe"
  fi
}

# -----------------------------------------------------------------------------
# Function:    resolve_perl
# Description: Locates a native Windows Perl (preferring Strawberry Perl over
#              POSIX Cygwin/MSYS /usr/bin/perl) for cargo-c vendored OpenSSL
#              builds. Order: --perl -> PERL env var -> common Strawberry Perl
#              locations -> non-POSIX perl.exe on PATH -> fallback perl on PATH.
# -----------------------------------------------------------------------------
function resolve_perl() {
  local perl_resolved=""

  # 1. Check CLI (--perl) unconditionally, or PERL env var (skipping POSIX perl from env)
  if [ -n "${PERL_CUSTOM_PATH:-}" ]; then
    local candidate
    candidate=$(_normalize_perl_candidate "${PERL_CUSTOM_PATH}")
    if [ -z "${candidate}" ]; then
      echo "*** WARNING: Specified Perl at [${PERL_CUSTOM_PATH}] was not found or is not executable." >&2
    elif [ "${PERL_FROM_CLI:-false}" != "true" ] && { [[ "${candidate}" == "/usr/bin/perl"* ]] || [[ "${candidate}" == "/bin/perl"* ]]; }; then
      : # Skip inherited POSIX Cygwin/MSYS perl in favor of native Strawberry Perl
    else
      perl_resolved="${candidate}"
    fi
  fi

  # 2. Check common native Windows Strawberry Perl locations
  if [ -z "${perl_resolved}" ]; then
    local common_perls=(
      "d:/dev/perl/perl/bin/perl.exe"
      "d:/dev/strawberry/perl/bin/perl.exe"
      "c:/strawberry/perl/bin/perl.exe"
      "c:/dev/perl/perl/bin/perl.exe"
    )
    local p posix_p
    for p in "${common_perls[@]}"; do
      posix_p=$(to_unix_path "${p}")
      if [ -x "${posix_p}" ]; then
        perl_resolved="${posix_p}"
        break
      fi
    done
  fi

  # 3. Check PATH for a non-POSIX perl.exe
  if [ -z "${perl_resolved}" ] && command -v perl.exe &>/dev/null; then
    local path_perl
    path_perl=$(command -v perl.exe)
    if [[ "${path_perl}" != "/usr/bin/perl"* ]] && [[ "${path_perl}" != "/bin/perl"* ]]; then
      perl_resolved="${path_perl}"
    fi
  fi

  # 4. Final fallback: any perl on PATH (may be POSIX Cygwin/MSYS perl)
  if [ -z "${perl_resolved}" ] && command -v perl &>/dev/null; then
    perl_resolved=$(command -v perl)
  fi

  echo "${perl_resolved}"
}

# -----------------------------------------------------------------------------
#  Function: install_linters
#  Description:
#    Installs Rust code quality tools. If LINTERS_ARCHIVE is provided, extracts
#    precompiled binaries directly into the target root. Otherwise, compiles
#    them using the resolved cargo.exe and compiler.
# -----------------------------------------------------------------------------
function install_linters() {
  local install_root="$1"
  local target_bin_dir="${install_root}/bin"
  mkdir -p "${target_bin_dir}"

  # If an archive is specified, validate and extract it via shared pkg_archive.sh
  if [ -n "${LINTERS_ARCHIVE}" ]; then
    if [ ! -f "${LINTERS_ARCHIVE}" ]; then
      echo "*** ERROR10: Archive file [${LINTERS_ARCHIVE}] does not exist." && exit 10
    fi
    echo ""
    echo ">> Extracting precompiled linter binaries from [${LINTERS_ARCHIVE}]..."
    if ! extract_verified_tar_xz "${LINTERS_ARCHIVE}" "${install_root}" "${XZ_OPTS}"; then
      echo "*** ERROR11: Failed to validate or extract [${LINTERS_ARCHIVE}]." >&2
      exit 11
    fi
    echo "   OK"
    return 0
  fi

  # Otherwise, compile them!
  local CARGO_BIN=""
  if [ -x "${BOOTSTRAP_BIN_DIR:-}/bin/cargo.exe" ]; then
    CARGO_BIN="${BOOTSTRAP_BIN_DIR}/bin/cargo.exe"
  elif command -v cargo.exe &>/dev/null; then
    CARGO_BIN=$(command -v cargo.exe)
  elif [ -x "${TARGET_DIR}/bin/cargo.exe" ]; then
    CARGO_BIN="${TARGET_DIR}/bin/cargo.exe"
  fi

  if [ -z "${CARGO_BIN}" ] || ! [ -x "${CARGO_BIN}" ]; then
    echo "*** ERROR: cargo.exe not found. Cannot compile linters." && exit 1
  fi

  local BIN_DIR
  BIN_DIR=$(dirname "${CARGO_BIN}")
  local TOOLCHAIN_ROOT
  TOOLCHAIN_ROOT=$(dirname "${BIN_DIR}")

  # Setup paths and compiler options
  local CC_PATH
  CC_PATH=$(resolve_cc)
  if [ -z "${CC_PATH}" ]; then
    local BUNDLED_GCC_PATH="${TOOLCHAIN_ROOT}/lib/rustlib/x86_64-pc-windows-gnu/bin/self-contained/x86_64-w64-mingw32-gcc.exe"
    if [ -f "${BUNDLED_GCC_PATH}" ]; then
      CC_PATH="${BUNDLED_GCC_PATH}"
    fi
  fi

  # Copy LLD linker only into our own bootstrap sandbox (never mutate system MinGW dirs)
  if [ -n "${CC_PATH}" ]; then
    local cc_dir
    cc_dir=$(dirname "${CC_PATH}")
    local needs_lld="false"
    if [ ! -f "${cc_dir}/ld.lld.exe" ] && [ ! -f "${cc_dir}/lld.exe" ] && ! command -v lld.exe &>/dev/null; then
      needs_lld="true"
    elif [ -f "${cc_dir}/ld.lld.exe" ] && ! "${cc_dir}/ld.lld.exe" --version &>/dev/null; then
      needs_lld="true"
    fi

    if [ "${needs_lld}" == "true" ]; then
      local source_lld="${TOOLCHAIN_ROOT}/lib/rustlib/x86_64-pc-windows-gnu/bin/rust-lld.exe"
      if [ -n "${BOOTSTRAP_BIN_DIR:-}" ] && [[ "${cc_dir}/" == "${BOOTSTRAP_BIN_DIR}/"* ]] && [ -f "${source_lld}" ]; then
        echo "   [+] LLD linker not found or broken in sandbox compiler dir. Copying rust-lld.exe..."
        [ -f "${cc_dir}/ld.lld.exe" ] && rm -f "${cc_dir}/ld.lld.exe"
        if cp "${source_lld}" "${cc_dir}/ld.lld.exe" 2>/dev/null; then
          echo "       Successfully copied LLD to $(to_mixed_path "${cc_dir}/ld.lld.exe")"
        else
          echo "       WARNING: Failed to copy LLD (check write permissions for ${cc_dir})" >&2
        fi
      else
        echo "   [!] WARNING: LLD linker missing or broken in [$(to_mixed_path "${cc_dir}")]; skipping modification of external compiler directory." >&2
      fi
    fi
  fi

  # Run cargo installs (parallelized workpool with isolated staging roots)
  echo -e "\n>> Compiling third-party tools/linters..."
  local ORIGINAL_PATH="${PATH}"
  local cc_dir=""
  [ -n "${CC_PATH:-}" ] && cc_dir=$(dirname "${CC_PATH}")
  export PATH="${PERSISTENT_TOOLS_DIR}/bin:${BIN_DIR}${cc_dir:+:${cc_dir}}:${PATH}"

  configure_compiler_env "${CC_PATH}"
  export CARGO_REGISTRIES_CRATES_IO_PROTOCOL="${CARGO_REGISTRIES_CRATES_IO_PROTOCOL:-sparse}"

  mkdir -p "${PERSISTENT_TOOLS_DIR}/bin"

  # Track active rustc version in cache stamp so Rust upgrades trigger clean rebuilds
  local active_rustc_ver="unknown"
  if [ -x "${BIN_DIR}/rustc.exe" ]; then
    active_rustc_ver=$("${BIN_DIR}/rustc.exe" --version 2>/dev/null | tr -d '\r' || echo "unknown")
    [ -z "${active_rustc_ver}" ] && active_rustc_ver="unknown"
  fi
  local cache_stamp="${PERSISTENT_TOOLS_DIR}/.rustc_version"
  local cached_rustc_ver=""
  [ -f "${cache_stamp}" ] && IFS= read -r cached_rustc_ver <"${cache_stamp}" || true
  local cache_valid="true"
  if [ "${active_rustc_ver}" == "unknown" ] || [ "${cached_rustc_ver}" != "${active_rustc_ver}" ]; then
    if [ "${active_rustc_ver}" == "unknown" ]; then
      echo "   [+] Active rustc version could not be determined; bypassing tool cache."
    elif [ -n "${cached_rustc_ver}" ]; then
      echo "   [+] Cached tools built with [${cached_rustc_ver}], active is [${active_rustc_ver}]; rebuilding all tools."
    fi
    cache_valid="false"
  fi

  local CARGO_TOOLS=("${GLOBAL_CARGO_TOOLS[@]}")
  local pending_tools=()
  local tool
  for tool in "${CARGO_TOOLS[@]}"; do
    # Check if binary (or all binaries for multi-binary crates) already exists in PERSISTENT_TOOLS_DIR/bin
    local is_cached="true"
    local bin_name
    while IFS= read -r bin_name; do
      if [ ! -f "${PERSISTENT_TOOLS_DIR}/bin/${bin_name}.exe" ]; then
        is_cached="false"
        break
      fi
    done < <(rust_tool_bins "${tool}")
    if [ "${FORCE_INSTALL}" != "true" ] && [ "${cache_valid}" == "true" ] && [ "${is_cached}" == "true" ]; then
      echo "   [+] ${tool} is already installed (cached), skipping."
    else
      pending_tools+=("${tool}")
    fi
  done

  # Determine whether cargo-c requires --features=vendored-openssl on Windows GNU
  local cargo_c_extra_args=()
  local cargo_c_perl=""
  local cargo_c_perl_dir=""
  local cargo_c_make=""
  local need_cargo_c="false"
  local pt
  for pt in "${pending_tools[@]}"; do
    [ "${pt}" == "cargo-c" ] && need_cargo_c="true" && break
  done
  local has_ext_openssl="false"
  if [ -n "${OPENSSL_DIR:-}" ] || [ -n "${OPENSSL_INCLUDE_DIR:-}" ]; then
    has_ext_openssl="true"
  elif [ -n "${cc_dir}" ] && { [ -f "${cc_dir}/../include/openssl/ssl.h" ] || [ -f "${cc_dir}/../x86_64-w64-mingw32/include/openssl/ssl.h" ]; }; then
    has_ext_openssl="true"
  fi
  if [ "${need_cargo_c}" == "true" ] && [ "${has_ext_openssl}" == "false" ]; then
    local perl_path=""
    perl_path=$(resolve_perl)
    local has_make="false"
    if command -v make &>/dev/null; then
      has_make="true"
    elif [ -n "${perl_path}" ]; then
      if [[ "${perl_path,,}" == */perl/bin/perl.exe ]]; then
        local perl_root="${perl_path:0:${#perl_path}-18}"
        if [ -x "${perl_root}/c/bin/gmake.exe" ]; then
          has_make="true"
          cargo_c_make=$(to_mixed_path "${perl_root}/c/bin/gmake.exe")
        fi
      fi
    fi
    if [ -n "${perl_path}" ] && [ "${has_make}" == "true" ]; then
      if [[ "${perl_path}" == "/usr/bin/perl"* ]] || [[ "${perl_path}" == "/bin/perl"* ]]; then
        echo "   [!] WARNING: Resolved perl [${perl_path}] is POSIX Cygwin/MSYS perl; set --perl <path> or PERL (e.g. d:/dev/perl) for Strawberry Perl." >&2
      else
        cargo_c_perl=$(to_mixed_path "${perl_path}")
        cargo_c_perl_dir=$(dirname "${perl_path}")
        echo "   [+] Using native Perl for cargo-c: ${cargo_c_perl}"
      fi
      echo "   [+] No external OpenSSL detected for cargo-c; enabling --features=vendored-openssl."
      cargo_c_extra_args=("--features=vendored-openssl")
    else
      echo "*** ERROR14: cargo-c requires OPENSSL_DIR/OPENSSL_INCLUDE_DIR/MinGW OpenSSL headers or native Perl (--perl / PERL) + make for --features=vendored-openssl." >&2
      exit 14
    fi
  fi

  local failed_tools=()
  local locked_fallback_dir=""
  if [ ${#pending_tools[@]} -gt 0 ]; then
    rust_configure_sccache_env "${PERSISTENT_TOOLS_DIR}/bin:${TARGET_DIR}/bin"
    locked_fallback_dir=$(mktemp -d -p "${TEMP_WORKSPACE:-${SYS_TMP_DIR}}" rust-locked-fallback-XXXXXX)
    export RUST_LOCKED_FALLBACK_DIR="${locked_fallback_dir}"
    local crate_work_root=""
    crate_work_root=$(mktemp -d -p "${TEMP_WORKSPACE:-${SYS_TMP_DIR}}" rc-XXXXXX)
    export RUST_CRATE_WORK_ROOT="${crate_work_root}"
    local worker_count
    if [ -n "${PARALLEL_JOBS:-}" ]; then
      worker_count="${PARALLEL_JOBS}"
    elif [ "${HOST_CPUS}" -ge 8 ]; then
      worker_count=4
    elif [ "${HOST_CPUS}" -ge 4 ]; then
      worker_count=2
    else
      worker_count=1
    fi
    [ "${worker_count}" -gt "${#pending_tools[@]}" ] && worker_count="${#pending_tools[@]}"
    [ "${worker_count}" -lt 1 ] && worker_count=1

    local cargo_jobs_per_worker="${CARGO_BUILD_JOBS:-}"
    if [ -z "${cargo_jobs_per_worker}" ]; then
      cargo_jobs_per_worker=$(((HOST_CPUS + worker_count - 1) / worker_count))
      [ "${cargo_jobs_per_worker}" -lt 1 ] && cargo_jobs_per_worker=1
    fi

    _apply_cargo_c_env() {
      if [ "$1" == "cargo-c" ] && [ -n "${cargo_c_perl}" ]; then
        export PERL="${cargo_c_perl}"
        [ -n "${cargo_c_make}" ] && export MAKE="${cargo_c_make}"
        export PATH="${PERSISTENT_TOOLS_DIR}/bin:${BIN_DIR}${cc_dir:+:${cc_dir}}:${cargo_c_perl_dir}:${ORIGINAL_PATH}"
      fi
    }

    if [ "${worker_count}" -eq 1 ]; then
      local win_persistent_root
      win_persistent_root=$(to_win_path "${PERSISTENT_TOOLS_DIR}")
      for tool in "${pending_tools[@]}"; do
        echo "   [+] Installing ${tool}..."
        local -a extra_args=()
        [ "${tool}" == "cargo-c" ] && [ "${#cargo_c_extra_args[@]}" -gt 0 ] && extra_args=("${cargo_c_extra_args[@]}")

        local tool_log="${crate_work_root}/${tool}.log"
        local install_success="true"
        (
          _apply_cargo_c_env "${tool}"
          rust_install_tool_logged "${CARGO_BIN}" "${win_persistent_root}" "${tool}" "${FORCE_INSTALL}" "${cargo_jobs_per_worker}" \
            "${tool_log}" "${locked_fallback_dir}" "${SYS_TMP_DIR}/devops" "true" ${extra_args[@]+"${extra_args[@]}"}
        ) || install_success="false"

        if [ "${install_success}" != "true" ]; then
          echo "      ERROR: failed to install [${tool}]"
          failed_tools+=("${tool}")
        fi
      done
    else
      echo "   [+] Parallel build pool: ${worker_count} workers (${cargo_jobs_per_worker} cargo jobs/worker, ${#pending_tools[@]} tools queued)"
      local work_root
      work_root=$(mktemp -d -p "${TEMP_WORKSPACE:-${SYS_TMP_DIR}}" rust-linters-work-XXXXXX)

      local running_jobs=0
      declare -A job_pids=()
      declare -A job_tools=()
      declare -A job_stages=()
      declare -A job_logs=()

      reap_linter_job() {
        local finished_pid=""
        local job_exit=0

        if ((BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1))); then
          if wait -n -p finished_pid; then
            job_exit=0
          else
            job_exit=$?
          fi
        else
          while [ -z "${finished_pid}" ]; do
            local pid
            for pid in "${!job_pids[@]}"; do
              if ! kill -0 "${pid}" 2>/dev/null; then
                finished_pid="${pid}"
                if wait "${pid}"; then
                  job_exit=0
                else
                  job_exit=$?
                fi
                break
              fi
            done
            [ -z "${finished_pid}" ] && sleep 0.2
          done
        fi

        if [ -n "${finished_pid}" ] && [ -n "${job_tools[${finished_pid}]:-}" ]; then
          local t_name="${job_tools[${finished_pid}]}"
          local t_stage="${job_stages[${finished_pid}]}"
          local t_log="${job_logs[${finished_pid}]}"

          if [ "${job_exit}" -eq 0 ]; then
            shopt -s nullglob
            local built_bins=("${t_stage}/bin"/*.exe)
            shopt -u nullglob
            if [ ${#built_bins[@]} -gt 0 ]; then
              mv -f "${built_bins[@]}" "${PERSISTENT_TOOLS_DIR}/bin/"
            fi
            rust_report_tool_outcome "${t_name}" "${t_log}" "${locked_fallback_dir}" "${SYS_TMP_DIR}/devops" "true" "true"
          else
            echo "   [ERROR] Failed to install [${t_name}] (exit=${job_exit}). Last 30 log lines:" >&2
            tail -n 30 "${t_log}" >&2 || true
            failed_tools+=("${t_name}")
          fi

          safe_delete "${t_stage}" "${t_log}"
          unset "job_pids[${finished_pid}]" "job_tools[${finished_pid}]" "job_stages[${finished_pid}]" "job_logs[${finished_pid}]"
          ACTIVE_LINTER_PIDS=("${!job_pids[@]}")
          running_jobs=$((running_jobs - 1))
        fi
      }

      for tool in "${pending_tools[@]}"; do
        while [ "${running_jobs}" -ge "${worker_count}" ]; do
          reap_linter_job
        done

        local tool_stage="${work_root}/stage_${tool}"
        local tool_log="${work_root}/${tool}.log"
        mkdir -p "${tool_stage}"
        local win_stage
        win_stage=$(to_win_path "${tool_stage}")

        local -a extra_args=()
        [ "${tool}" == "cargo-c" ] && [ "${#cargo_c_extra_args[@]}" -gt 0 ] && extra_args=("${cargo_c_extra_args[@]}")

        echo "   [>>] Queuing ${tool}..."
        (
          _apply_cargo_c_env "${tool}"
          rust_cargo_install_tool "${CARGO_BIN}" "${win_stage}" "${tool}" "${FORCE_INSTALL}" "${cargo_jobs_per_worker}" ${extra_args[@]+"${extra_args[@]}"}
        ) >"${tool_log}" 2>&1 &
        local child_pid=$!

        job_pids["${child_pid}"]=1
        job_tools["${child_pid}"]="${tool}"
        job_stages["${child_pid}"]="${tool_stage}"
        job_logs["${child_pid}"]="${tool_log}"
        ACTIVE_LINTER_PIDS=("${!job_pids[@]}")
        running_jobs=$((running_jobs + 1))
      done

      while [ "${running_jobs}" -gt 0 ]; do
        reap_linter_job
      done
      ACTIVE_LINTER_PIDS=()

      safe_delete "${work_root}"
    fi
  fi

  rust_stop_sccache_server
  rust_report_locked_fallbacks "${locked_fallback_dir}"
  if [ -n "${locked_fallback_dir}" ]; then
    unset RUST_LOCKED_FALLBACK_DIR
    safe_delete "${locked_fallback_dir}"
  fi
  if [ -n "${crate_work_root:-}" ]; then
    unset RUST_CRATE_WORK_ROOT
    safe_delete "${crate_work_root}"
  fi

  if [ ${#failed_tools[@]} -gt 0 ]; then
    echo -e "\n*** ERROR15: Failed to compile or install one or more tools: ${failed_tools[*]}"
    exit 15
  fi

  if [ "${active_rustc_ver}" != "unknown" ]; then
    printf '%s\n' "${active_rustc_ver}" >"${cache_stamp}"
  fi

  # Link/copy the compiled tools from PERSISTENT_TOOLS_DIR/bin to install_root/bin
  # Use CP_CMD (which resolves to cp -rlf) for instant staging, with cross-device fallback
  mkdir -p "${install_root}/bin"
  if [ -d "${PERSISTENT_TOOLS_DIR}/bin" ]; then
    if [ "$(cd "${PERSISTENT_TOOLS_DIR}" && pwd)" != "$(cd "${install_root}" && pwd)" ]; then
      shopt -s nullglob
      local cached_bins=("${PERSISTENT_TOOLS_DIR}/bin"/*)
      shopt -u nullglob
      if [ ${#cached_bins[@]} -gt 0 ]; then
        if [ -n "${CP_CMD:-}" ]; then
          ${CP_CMD} "${cached_bins[@]}" "${install_root}/bin/" 2>/dev/null || cp -Rf "${cached_bins[@]}" "${install_root}/bin/"
        else
          cp -Rlf "${cached_bins[@]}" "${install_root}/bin/" 2>/dev/null || cp -Rf "${cached_bins[@]}" "${install_root}/bin/"
        fi
      fi
    fi
  fi

  export PATH="${ORIGINAL_PATH}"
}

# -----------------------------------------------------------------------------
#  Function: package_linters
#  Description:
#    Packages all compiled/staged linter binaries into a tar.xz archive.
# -----------------------------------------------------------------------------
function package_linters() {
  local source_root="$1"
  local target_archive="$2"

  echo ""
  printf ">> Packaging linter binaries to archive [%s]\n" "$(to_mixed_path "${target_archive}")"

  local retval=0
  rust_package_citools "${source_root}" "${target_archive}" ".exe" "${XZ_OPTS}" || retval=$?
  if [ "${retval}" -eq 0 ]; then
    echo "      OK"
  else
    echo "*** ERROR: Packaging failed with exit code [${retval}]" >&2
    return "${retval}"
  fi
}

# ----- AUTO DETECTION REPORT MODE -----
if [ "${RUN_DETECT}" == "true" ]; then
  RUSTC_PATH=""
  if command -v rustc.exe &>/dev/null; then
    RUSTC_PATH=$(command -v rustc.exe)
  elif [ -x "${TARGET_DIR}/bin/rustc.exe" ]; then
    RUSTC_PATH="${TARGET_DIR}/bin/rustc.exe"
  fi

  CARGO_PATH=""
  if [ -n "${RUSTC_PATH}" ]; then
    BIN_DIR=$(dirname "${RUSTC_PATH}")
    [ -x "${BIN_DIR}/cargo.exe" ] && CARGO_PATH="${BIN_DIR}/cargo.exe"
  fi

  rust_run_detect "${DETECT_FORMAT}" \
    "RUST WINDOWS INSTALLATION DETECTION REPORT" \
    "${RUSTC_PATH}" \
    "${CARGO_PATH}" \
    ".exe" \
    "" \
    "true" \
    "true" \
    "resolve_cc" \
    "true" \
    "empty" \
    "resolve_perl"
  exit 0
fi

# ----- STABLE VERSION RESOLUTION -----
if [ "${HAS_AUTO}" == "true" ]; then
  echo -e "\n>> Auto-detecting latest stable Rust version..."
  RUST_VERSION=$(rust_resolve_latest_stable) || exit 1
  echo "Latest Stable Rust Version: ${RUST_VERSION}"
fi

# Dynamically resolve linter archive if requested but not specified
if [ "${FORCE_INSTALL}" != "true" ] && [ "${HAS_LINTERS}" == "true" ] && [ -z "${LINTERS_ARCHIVE}" ]; then
  echo -e "\n>> Dynamically searching for latest linter archive..."
  if [ "${RUN_BUILD}" == "true" ] && [ -n "${RUST_VERSION}" ]; then
    search_glob="rust-linters-${RUST_VERSION}-*-win-x86_64.tar.xz"
  else
    search_glob="rust-linters-*-win-x86_64.tar.xz"
  fi
  if LINTERS_ARCHIVE=$(rust_find_latest_linter_archive "${BUILD_DIR}" "${search_glob}"); then
    echo "   Resolved to: $(to_mixed_path "${LINTERS_ARCHIVE}")"
  else
    if [ "${RUN_BUILD}" == "true" ]; then
      echo "   No matching precompiled linter archive found for ${RUST_VERSION}. Will compile from source."
    else
      echo "*** ERROR12: No linter archive matching [$(to_mixed_path "${BUILD_DIR}")/rust-linters-*-win-x86_64.tar.xz] found in build directory."
      exit 12
    fi
  fi
fi

# Local current version check
LOCAL_VER=$(rust_get_local_version "${TARGET_DIR}/bin/rustc.exe")
if [ "${LOCAL_VER}" == "0.0.0" ] && command -v rustc.exe &>/dev/null; then
  LOCAL_VER=$(rust_get_local_version "$(command -v rustc.exe)")
fi

# Compare versions if force install is not active and linter tasks are not requested
if [ "${RUN_BUILD}" == "false" ] && [ "${LOCAL_VER}" == "${RUST_VERSION}" ] &&
  [ "${FORCE_INSTALL}" == "false" ] && [ "${HAS_LINTERS}" == "false" ] &&
  [ "${HAS_PACKAGE_CITOOLS}" == "false" ]; then
  echo "Rust is already up to date (Version: ${LOCAL_VER}). No upgrade needed."
  echo "Use --force to override."
  exit 0
fi

# Setup filenames for download
RUST_MAIN_PKG="rust-${RUST_VERSION}-x86_64-pc-windows-gnu"
RUST_MAIN_ARCH="${RUST_MAIN_PKG}.tar.xz"
RUST_STD_LINUX_PKG="rust-std-${RUST_VERSION}-x86_64-unknown-linux-gnu"
RUST_STD_LINUX_ARCH="${RUST_STD_LINUX_PKG}.tar.xz"

# Unified bundle target name
FINAL_BUNDLE_NAME="rust-custom-${RUST_VERSION}-x86_64-pc-windows-gnu.tar.xz"
FINAL_BUNDLE_PATH="${BUILD_DIR}/${FINAL_BUNDLE_NAME}"

# Resolve default linter package name once target Rust version is resolved
if [ "${HAS_PACKAGE_CITOOLS}" == "true" ] && [ -z "${PACKAGE_CITOOLS_NAME}" ]; then
  pkg_ver="${RUST_VERSION:-${LOCAL_VER}}"
  date_str=$(date +%Y%m%d)
  PACKAGE_CITOOLS_NAME="${BUILD_DIR}/rust-linters-${pkg_ver}-${date_str}-win-x86_64.tar.xz"
fi

# ----- PHASE 1: BUILD MODE (`--build`) -----
if [ "${RUN_BUILD}" == "true" ]; then
  echo -e "\n========================================================================="
  echo -e "                         RUST WINDOWS BUILD MODE                         "
  echo -e "========================================================================="

  # Ensure build directory exists
  mkdir -p "${BUILD_DIR}"

  # 1. Download official compiler package and Linux target std library in parallel with SHA-256 verification & cache reuse
  echo -e "\n>> 1. Downloading Rust packages: ${RUST_MAIN_ARCH}, ${RUST_STD_LINUX_ARCH}"
  # Can be overridden via RUST_DOWNLOAD_CACHE_DIR environment variable
  DOWNLOAD_CACHE_DIR=$(to_unix_path "${RUST_DOWNLOAD_CACHE_DIR:-${SYS_TMP_DIR}/devops/downloads}")
  mkdir -p "${DOWNLOAD_CACHE_DIR}"

  rust_download_dist_archive "${RUST_MAIN_ARCH}" "${DOWNLOAD_CACHE_DIR}" "true" &
  dl_pid1=$!
  rust_download_dist_archive "${RUST_STD_LINUX_ARCH}" "${DOWNLOAD_CACHE_DIR}" "true" &
  dl_pid2=$!
  ACTIVE_BG_PIDS=("${dl_pid1}" "${dl_pid2}")
  dl_rc1=0
  dl_rc2=0
  wait "${dl_pid1}" || dl_rc1=$?
  wait "${dl_pid2}" || dl_rc2=$?
  ACTIVE_BG_PIDS=()
  if [ "${dl_rc1}" -ne 0 ] || [ "${dl_rc2}" -ne 0 ]; then
    echo "*** ERROR04: Failed to download or verify Rust installation packages (main=${dl_rc1}, linux-std=${dl_rc2})." >&2
    exit 4
  fi

  # 2. Extract into staging area (parallel decompression, wait for both before checking errors)
  echo -e "\n>> 2. Extracting package components..."
  STAGING_DIR=$(mktemp -d -p "${TEMP_WORKSPACE}" rust-stage-XXXXXX)
  tar --force-local -I "${XZ_OPTS}" -xf "${DOWNLOAD_CACHE_DIR}/${RUST_MAIN_ARCH}" -C "${STAGING_DIR}" &
  pid1=$!
  tar --force-local -I "${XZ_OPTS}" -xf "${DOWNLOAD_CACHE_DIR}/${RUST_STD_LINUX_ARCH}" -C "${STAGING_DIR}" &
  pid2=$!
  ACTIVE_BG_PIDS=("${pid1}" "${pid2}")
  rc1=0
  rc2=0
  wait "${pid1}" || rc1=$?
  wait "${pid2}" || rc2=$?
  ACTIVE_BG_PIDS=()
  if [ "${rc1}" -ne 0 ] || [ "${rc2}" -ne 0 ]; then
    echo "*** ERROR05: Failed to extract Rust archives (main=${rc1}, linux-std=${rc2})." >&2
    exit 5
  fi

  EXTRACTED_ROOT="${STAGING_DIR}/${RUST_MAIN_PKG}"

  # 3. Create sandboxed bootstrapper folder
  echo -e "\n>> 3. Creating bootstrapped compilation sandbox..."
  BOOTSTRAP_BIN_DIR=$(mktemp -d -p "${TEMP_WORKSPACE}" rust-boot-XXXXXX)

  # Determine if we can use hard links to speed up copying (highly recommended on Windows/NTFS)
  CP_CMD="cp -rlf"
  if ! ln "${EXTRACTED_ROOT}/cargo/bin/cargo.exe" "${BOOTSTRAP_BIN_DIR}/test_link.exe" &>/dev/null; then
    CP_CMD="cp -rf"
  else
    safe_delete "${BOOTSTRAP_BIN_DIR}/test_link.exe"
  fi
  echo "   Sandbox copy method: ${CP_CMD}"

  # Copy all component contents from host and Linux std target package to bootstrap bin
  for comp_path in "${EXTRACTED_ROOT}"/*/; do
    if [ -d "${comp_path}" ]; then
      ${CP_CMD} "${comp_path}." "${BOOTSTRAP_BIN_DIR}/"
    fi
  done

  if [ -d "${STAGING_DIR}/${RUST_STD_LINUX_PKG}" ]; then
    for comp_path in "${STAGING_DIR}/${RUST_STD_LINUX_PKG}"/*/; do
      if [ -d "${comp_path}" ]; then
        ${CP_CMD} "${comp_path}." "${BOOTSTRAP_BIN_DIR}/"
      fi
    done
  fi

  # Replace the broken LLD wrapper inside the bootstrapped sandbox with the real linker binary
  sandbox_wrapper="${BOOTSTRAP_BIN_DIR}/lib/rustlib/x86_64-pc-windows-gnu/bin/gcc-ld/ld.lld.exe"
  sandbox_real="${BOOTSTRAP_BIN_DIR}/lib/rustlib/x86_64-pc-windows-gnu/bin/rust-lld.exe"
  if [ -f "${sandbox_real}" ] && [ -f "${sandbox_wrapper}" ]; then
    echo "   [+] Overwriting LLD wrapper in sandbox with real linker binary..."
    rm -f "${sandbox_wrapper}"
    cp "${sandbox_real}" "${sandbox_wrapper}"
  fi

  # 4. Resolve and configure C compiler path
  echo -e "\n>> 4. Resolving C-Compiler..."
  CC_PATH=$(resolve_cc)

  if [ -z "${CC_PATH}" ]; then
    # Fallback to the bundled MinGW compiler in our bootstrap sandbox
    BUNDLED_GCC_PATH="${BOOTSTRAP_BIN_DIR}/lib/rustlib/x86_64-pc-windows-gnu/bin/self-contained/x86_64-w64-mingw32-gcc.exe"
    if [ -f "${BUNDLED_GCC_PATH}" ]; then
      echo "  Using bundled fallback MinGW C Compiler: $(to_mixed_path "${BUNDLED_GCC_PATH}")"
      CC_PATH="${BUNDLED_GCC_PATH}"
    else
      echo "*** ERROR14: No C compiler detected, and bundled fallback is missing." && exit 14
    fi
  else
    echo "  Using C Compiler: $(to_mixed_path "${CC_PATH}")"
  fi

  # Prepend the bootstrapped rustc/cargo to path so cargo is invoked from our sandbox
  ORIGINAL_PATH="${PATH}"
  cc_dir=""
  [ -n "${CC_PATH:-}" ] && cc_dir=$(dirname "${CC_PATH}")
  export PATH="${BOOTSTRAP_BIN_DIR}/bin${cc_dir:+:${cc_dir}}:${PATH}"

  # Setup compiler variables for cargo build-scripts to compile C dependencies
  # Use Windows-style paths since cargo.exe and rustc.exe are native Windows binaries
  configure_compiler_env "${CC_PATH}"

  RUSTC=$(to_win_path "${BOOTSTRAP_BIN_DIR}/bin/rustc.exe")
  export RUSTC

  # 5. Compile linters / cargo tools in the sandbox
  install_linters "${BOOTSTRAP_BIN_DIR}"

  # 6. Package everything into a custom unified archive
  echo -e "\n>> 6. Packaging unified custom Rust + linters toolchain package..."

  # If packaging of linters is requested, run it in background from BOOTSTRAP_BIN_DIR
  # concurrently while PACKAGE_STAGING directories are assembled.
  local_citools_pid=""
  local_citools_log=""
  if [ "${HAS_PACKAGE_CITOOLS}" == "true" ]; then
    local_citools_log="${TEMP_WORKSPACE}/package_citools.log"
    package_linters "${BOOTSTRAP_BIN_DIR}" "${PACKAGE_CITOOLS_NAME}" >"${local_citools_log}" 2>&1 &
    local_citools_pid=$!
  fi

  # Re-arrange the target into standard unified format
  # Staging structure in temporary staging folder
  PACKAGE_STAGING=$(mktemp -d -p "${TEMP_WORKSPACE}" rust-pkg-stage-XXXXXX)
  mkdir -p "${PACKAGE_STAGING}/bin" "${PACKAGE_STAGING}/lib" "${PACKAGE_STAGING}/share" "${PACKAGE_STAGING}/etc" "${PACKAGE_STAGING}/libexec"

  # Copy disjoint top-level directories from bootstrap sandbox to PACKAGE_STAGING in parallel
  copy_pids=()
  for subdir in bin lib share etc libexec; do
    if [ -d "${BOOTSTRAP_BIN_DIR}/${subdir}" ]; then
      (
        shopt -s nullglob
        items=("${BOOTSTRAP_BIN_DIR}/${subdir}"/*)
        shopt -u nullglob
        if [ ${#items[@]} -gt 0 ]; then
          ${CP_CMD} "${items[@]}" "${PACKAGE_STAGING}/${subdir}/"
        fi
      ) &
      copy_pids+=("$!")
    fi
  done

  # Create the component manifest registry concurrently while files link/copy
  MANIFEST_DIR="${PACKAGE_STAGING}/lib/rustlib"
  mkdir -p "${MANIFEST_DIR}"
  register_manifest_components "${EXTRACTED_ROOT}" "${MANIFEST_DIR}/components"
  if [ -d "${STAGING_DIR}/${RUST_STD_LINUX_PKG}" ]; then
    register_manifest_components "${STAGING_DIR}/${RUST_STD_LINUX_PKG}" "${MANIFEST_DIR}/components"
  fi
  echo "rust-linters-custom" >>"${MANIFEST_DIR}/components"

  for cpid in "${copy_pids[@]}"; do
    wait "${cpid}"
  done

  # Wait for citools packaging before running xz -T0 on FINAL_BUNDLE_PATH or cleaning BOOTSTRAP_BIN_DIR
  if [ -n "${local_citools_pid}" ]; then
    wait "${local_citools_pid}"
    cat "${local_citools_log}"
    safe_delete "${local_citools_log}"
  fi

  # Compile package
  tar --force-local -C "${PACKAGE_STAGING}" -I "${XZ_OPTS}" -cf "${FINAL_BUNDLE_PATH}" .

  # Clean up build staging areas (do NOT delete TEMP_WORKSPACE yet, let trap handle it or keep for deploy)
  export PATH="${ORIGINAL_PATH}"
  safe_delete "${PACKAGE_STAGING}" "${BOOTSTRAP_BIN_DIR}" "${STAGING_DIR}"

  echo -e "\n>> Build succeeded!"
  echo "   Custom Package Archive: $(to_mixed_path "${FINAL_BUNDLE_PATH}")"
fi

# ----- PHASE 2: DEPLOY MODE (`--deploy`) -----
if [ "${RUN_DEPLOY}" == "true" ]; then
  echo -e "\n========================================================================="
  echo -e "                        RUST WINDOWS DEPLOY MODE                         "
  echo -e "========================================================================="

  # 1. Resolve archive path
  ACTIVE_ARCHIVE=""
  if [ -n "${ARCHIVE_PATH}" ]; then
    ACTIVE_ARCHIVE="${ARCHIVE_PATH}"
  else
    ACTIVE_ARCHIVE="${FINAL_BUNDLE_PATH}"
  fi

  if [ ! -f "${ACTIVE_ARCHIVE}" ]; then
    echo "*** ERROR04: Archive package [$(to_mixed_path "${ACTIVE_ARCHIVE}")] not found. Ensure Build stage runs first."
    exit 4
  fi

  # 2. Pre-flight disk space and path check
  echo ">> 1. Verifying target directory: $(to_mixed_path "${TARGET_DIR}")"
  mkdir -p "${TARGET_DIR}"

  if [ ! -w "${TARGET_DIR}" ]; then
    echo "*** ERROR03: Target installation directory [$(to_mixed_path "${TARGET_DIR}")] is not writable."
    exit 3
  fi

  # Disk space check (ensure at least 1GB of free space)
  if command -v df &>/dev/null && command -v awk &>/dev/null; then
    FREE_KB=$(df -P "${TARGET_DIR}" 2>/dev/null | tail -1 | awk '{print $4}') || true
    if [[ "${FREE_KB}" =~ ^[0-9]+$ ]] && [ "${FREE_KB}" -lt 1048576 ]; then
      echo ""
      printf "*** ERROR08: Insufficient disk space on %s. At least 1GB of free space is required (found %sMB).\n" "$(to_mixed_path "${TARGET_DIR}")" "$((FREE_KB / 1024))"
      exit 8
    fi
  fi

  # 3. Extract and stage toolchain files on the same drive as TARGET_DIR when possible
  # so the final mv is an instant O(1) NTFS directory rename rather than a cross-drive copy.
  echo -e "\n>> 2. Extracting toolchain files to staging area..."
  DEPLOY_STAGING=$(mktemp -d -p "${TARGET_DIR}" .rust-deploy-stage-XXXXXX 2>/dev/null || mktemp -d -p "${TEMP_WORKSPACE}" rust-deploy-stage-XXXXXX)

  if ! extract_verified_tar_xz "${ACTIVE_ARCHIVE}" "${DEPLOY_STAGING}" "${XZ_OPTS}"; then
    echo "*** ERROR16: Failed to extract toolchain archive."
    safe_delete "${DEPLOY_STAGING}"
    DEPLOY_STAGING=""
    exit 16
  fi

  # Apply core components filtering in the staging directory if requested
  if [ "${CORE_COMPONENTS}" == "true" ]; then
    echo "   Filtering core compiler components..."
    local_opt_tool_paths=()
    local_exclude_comps=("${GLOBAL_OPTIONAL_COMPONENTS[@]}")
    if [ "${HAS_LINTERS}" != "true" ]; then
      # Strip linters only when --linters was not explicitly requested
      for tool in "${GLOBAL_BUILTIN_TOOLS[@]}" "${GLOBAL_CARGO_BINS[@]}"; do
        local_opt_tool_paths+=("${DEPLOY_STAGING}/bin/${tool}.exe")
      done
      local_exclude_comps=("${GLOBAL_EXCLUDE_COMPONENTS[@]}")
    fi
    safe_delete_sync ${local_opt_tool_paths[@]+"${local_opt_tool_paths[@]}"} \
      "${DEPLOY_STAGING}/lib/rustlib/x86_64-pc-windows-gnu/analysis" \
      "${DEPLOY_STAGING}/lib/rustlib/x86_64-unknown-linux-gnu/analysis" \
      "${DEPLOY_STAGING}/share/doc" \
      "${DEPLOY_STAGING}/bin/llvm-bitcode-linker.exe"

    # Filter the components manifest registry
    COMP_FILE="${DEPLOY_STAGING}/lib/rustlib/components"
    if [ -f "${COMP_FILE}" ]; then
      temp_comp_file=$(mktemp -p "${TEMP_WORKSPACE}" comp-filter-XXXXXX)
      regex_pattern="^($(
        IFS='|'
        echo "${local_exclude_comps[*]}"
      ))$"
      grep -vE "${regex_pattern}" "${COMP_FILE}" >"${temp_comp_file}" || true
      mv "${temp_comp_file}" "${COMP_FILE}"
    fi
  fi

  # 4. Swap into target with backup and rollback on failure
  echo -e "\n>> 3. Deploying toolchain files to target..."
  mkdir -p "${TARGET_DIR}"
  DEPLOY_BACKUP=$(mktemp -d -p "${TARGET_DIR}" .rust-deploy-backup-XXXXXX 2>/dev/null || mktemp -d -p "${TEMP_WORKSPACE}" rust-deploy-backup-XXXXXX)
  DEPLOY_IN_PROGRESS="true"
  DEPLOY_BACKED_UP_DIRS=()
  DEPLOY_MOVED_DIRS=()

  for dir in bin lib share etc libexec; do
    if [ -d "${TARGET_DIR}/${dir}" ]; then
      if ! mv "${TARGET_DIR}/${dir}" "${DEPLOY_BACKUP}/${dir}"; then
        echo "*** ERROR17: Failed to move existing [${dir}] aside (files may be locked/in use). Rolling back..." >&2
        for rdir in "${DEPLOY_BACKED_UP_DIRS[@]}"; do
          mv "${DEPLOY_BACKUP}/${rdir}" "${TARGET_DIR}/${rdir}" 2>/dev/null || true
        done
        safe_delete "${DEPLOY_BACKUP}"
        DEPLOY_BACKUP=""
        DEPLOY_IN_PROGRESS="false"
        exit 17
      fi
      DEPLOY_BACKED_UP_DIRS+=("${dir}")
    fi
  done

  move_failed="false"
  for dir in bin lib share etc libexec; do
    if [ -d "${DEPLOY_STAGING}/${dir}" ]; then
      if ! { mv "${DEPLOY_STAGING}/${dir}" "${TARGET_DIR}/" 2>/dev/null || cp -Rf "${DEPLOY_STAGING}/${dir}" "${TARGET_DIR}/"; }; then
        DEPLOY_MOVED_DIRS+=("${dir}")
        move_failed="true"
        break
      fi
      DEPLOY_MOVED_DIRS+=("${dir}")
    fi
  done

  if [ "${move_failed}" == "true" ]; then
    echo "*** ERROR17: Failed to deploy one or more toolchain directories. Rolling back..." >&2
    for rdir in "${DEPLOY_MOVED_DIRS[@]}"; do
      safe_delete_sync "${TARGET_DIR}/${rdir}"
    done
    for rdir in "${DEPLOY_BACKED_UP_DIRS[@]}"; do
      mv "${DEPLOY_BACKUP}/${rdir}" "${TARGET_DIR}/${rdir}" 2>/dev/null || true
    done
    safe_delete "${DEPLOY_BACKUP}"
    DEPLOY_BACKUP=""
    DEPLOY_IN_PROGRESS="false"
    exit 17
  fi

  # Remove old backup and staging areas after successful swap
  DEPLOY_IN_PROGRESS="false"
  DEPLOY_BACKED_UP_DIRS=()
  DEPLOY_MOVED_DIRS=()
  safe_delete "${DEPLOY_BACKUP}" "${DEPLOY_STAGING}"
  DEPLOY_BACKUP=""
  DEPLOY_STAGING=""

  # Generate default Cargo config.toml to enable rust-lld for cross-compilation
  mkdir -p "${TARGET_DIR}/.cargo"
  config_file="${TARGET_DIR}/.cargo/config.toml"
  if [ ! -f "${config_file}" ]; then
    cat <<EOF >"${config_file}"
[target.x86_64-unknown-linux-gnu]
linker = "rust-lld"
EOF
    echo "   Default Cargo config created to enable rust-lld linker for Linux cross-compilation."
  elif ! grep -q "\[target.x86_64-unknown-linux-gnu\]" "${config_file}" 2>/dev/null; then
    cat <<EOF >>"${config_file}"

[target.x86_64-unknown-linux-gnu]
linker = "rust-lld"
EOF
    echo "   Cargo config updated to enable rust-lld linker for Linux cross-compilation."
  fi

  # 5. Generate Environment Setup
  echo -e "\n>> 4. Configuring environment options..."
  RUST_BIN_WIN=$(to_win_path "${TARGET_DIR}/bin")

  if [ "${PATH_UPDATE_MODE}" == "user" ]; then
    echo "   Updating User Environment PATH..."
    path_rc=0
    update_windows_path "User" "${RUST_BIN_WIN}" || path_rc=$?
    case "${path_rc}" in
      0) echo "   PATH updated persistently in User Environment registry." ;;
      1) echo "   PATH already exists in User Environment registry." ;;
      *) exit "${path_rc}" ;;
    esac

  elif [ "${PATH_UPDATE_MODE}" == "system" ]; then
    echo "   Updating System Environment PATH (requires Admin)..."
    path_rc=0
    update_windows_path "Machine" "${RUST_BIN_WIN}" || path_rc=$?
    case "${path_rc}" in
      0) echo "   PATH updated persistently in System Environment registry." ;;
      1) echo "   PATH already exists in System Environment registry." ;;
      *) exit "${path_rc}" ;;
    esac

  elif [ "${PATH_UPDATE_MODE}" == "script" ]; then
    echo "   Generating setup shims in target folder..."

    # Unix source file (escape single quotes safely)
    esc_bin_win="${RUST_BIN_WIN//\'/\'\\\'\'}"
    cargo_home_win=$(to_win_path "${TARGET_DIR}/.cargo")
    esc_cargo_win="${cargo_home_win//\'/\'\\\'\'}"
    cat <<EOF >"${TARGET_DIR}/env.sh"
# Source this file to add Rust to your Cygwin/MSYS2 path
export PATH="\$(cygpath -u '${esc_bin_win}'):\${PATH}"
export CARGO_HOME="\$(cygpath -u '${esc_cargo_win}')"
EOF

    # Batch file for CMD/PowerShell (escape literal '%' in paths)
    bat_bin_win="${RUST_BIN_WIN//%/%%}"
    bat_cargo_win="$(to_win_path "${TARGET_DIR}/.cargo")"
    bat_cargo_win="${bat_cargo_win//%/%%}"
    cat <<EOF >"${TARGET_DIR}/env.bat"
@echo off
rem Run this file to add Rust to your session path
set "PATH=${bat_bin_win};%PATH%"
set "CARGO_HOME=${bat_cargo_win}"
EOF
    echo "   Scripts created: [env.sh] and [env.bat] under $(to_mixed_path "${TARGET_DIR}")."
  fi

  # 6. Verification
  echo -e "\n>> Deployment Complete!"
  echo -e "   Rust compiler version: $("${TARGET_DIR}/bin/rustc.exe" --version | tr -d '\r')\n"

  # Print environment guidance
  echo "========================================================================="
  echo "                  RUST ENVIRONMENT VARIABLES CONFIGURATION               "
  echo "========================================================================="
  echo " To configure Rust globally on this machine, add the following variables:"
  echo ""
  echo " 1. User Environment Variables (Recommended - no Admin required):"
  echo "    [PATH]        -> Add \"${RUST_BIN_WIN}\""
  echo "    [CARGO_HOME]  -> \"$(to_win_path "${TARGET_DIR}/.cargo")\""
  echo ""
  echo " 2. System Environment Variables (Global - Administrator required):"
  echo "    [PATH]        -> Add \"${RUST_BIN_WIN}\""
  echo "    [CARGO_HOME]  -> \"$(to_win_path "${TARGET_DIR}/.cargo")\""
  echo "========================================================================="
  echo ""

  if [ -n "${LINTERS_ARCHIVE}" ]; then
    install_linters "${TARGET_DIR}"
  fi
fi

# ----- STANDALONE LINTERS & CITOOLS PACKAGING MODE -----
if [ "${RUN_BUILD}" == "false" ] && [ "${RUN_DEPLOY}" == "false" ]; then
  if [ "${HAS_LINTERS}" == "true" ]; then
    install_linters "${TARGET_DIR}"
  fi

  if [ "${HAS_PACKAGE_CITOOLS}" == "true" ]; then
    package_linters "${TARGET_DIR}" "${PACKAGE_CITOOLS_NAME}"
  fi
fi

exit 0
