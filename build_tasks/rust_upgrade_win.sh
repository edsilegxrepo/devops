#!/bin/bash
# -----------------------------------------------------------------------------
#  /usr/src/redhat/SPECS/rust_upgrade_win.sh
#  v1.0.1xg  2026/07/11  XDG / MIS Center
# -----------------------------------------------------------------------------
#  Purpose:
#    Automates Rust toolchain downloading, building, and deploying on Windows
#    under Cygwin/MSYS2. Supports building custom unified packages with compiled
#    linters/cargo tools in user-space (no admin rights) and deploying them.
#
#  Syntax:
#    rust_upgrade_win.sh [--build] [--deploy] [--version <version> | --auto]
#                        [--cc <path>] [--path-update <mode>] [--target-dir <path>]
#                        [--build-dir <path>] [--archive-path <path>] [--force]
#                        [--core-components] [--log [file]] [--help]
#    rust_upgrade_win.sh --detect [text|json]
# -----------------------------------------------------------------------------

# ----- ENVIRONMENT AND INITIALIZATION -----
set -e # Exit immediately if a command exits with a non-zero status
set -u # Treat unset variables as an error

LOG_INFO_TO_STDERR=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_LIB="${SCRIPT_DIR}/client_package_common.sh"
if [ ! -f "${COMMON_LIB}" ]; then
  echo -e "\n*** ERROR09: Shared library not found: ${COMMON_LIB}" >&2
  exit 9
fi
# shellcheck source=client_package_common.sh
source "${COMMON_LIB}"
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
RUST_URL_BASE="https://static.rust-lang.org/dist"
XZ_OPTS="xz -T0"

# Global configuration arrays for tools and components (DRY principle)
GLOBAL_CARGO_TOOLS=(
  "cargo-audit" "cargo-bloat" "cargo-deny" "cargo-geiger" "cargo-machete"
  "cargo-nextest" "cargo-outdated" "cargo-semver-checks" "cargo-udeps"
)
GLOBAL_BUILTIN_TOOLS=(
  "cargo-clippy" "clippy-driver" "cargo-fmt" "rustfmt" "rust-analyzer"
)
GLOBAL_OPTIONAL_COMPONENTS=(
  "rust-docs"
  "rust-docs-json-preview"
  "rust-analysis-x86_64-pc-windows-gnu"
  "rust-analysis-x86_64-unknown-linux-gnu"
  "llvm-bitcode-linker-preview"
)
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
DETECT_TMP_DIR=""
DEPLOY_STAGING=""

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

# shellcheck disable=SC2329 # Chained onto EXIT trap
cleanup() {
  safe_delete "${TEMP_WORKSPACE:-}" "${DETECT_TMP_DIR:-}" "${DEPLOY_STAGING:-}"
  cleanup_workspace
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Function:    configure_compiler_env
# Description: Normalizes compiler paths, exports CC and compiler target variables,
#              and enables LLD linker optimizations if LLD is detected.
# Arguments:   $1 - Path to C compiler
# Returns:     None
# -----------------------------------------------------------------------------
function configure_compiler_env() {
  local cc_path="$1"
  [ -z "${cc_path}" ] && return 0

  local cc_win
  cc_win=$(to_win_path "${cc_path}")
  CC="${cc_win}"
  export CC
  CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="${cc_win}"
  export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER

  local cc_dir="${cc_path%/*}"
  if [ -f "${cc_dir}/ld.lld.exe" ] || [ -f "${cc_dir}/lld.exe" ] || command -v lld.exe &>/dev/null; then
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
  done >> "${manifest_file}"
}

# -----------------------------------------------------------------------------
# Function:    update_windows_path
# Description: Persistently appends a folder to the Windows PATH environment
#              variable using PowerShell environment classes. Normalizes slashes
#              and handles case-insensitive checks to prevent duplicate paths.
# Arguments:   $1 - Target registry scope ('User' or 'Machine').
#              $2 - Windows path to append.
# Returns:     0 if successfully added, 1 if path was already present.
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
  
  local current_val
  current_val=$(powershell.exe -Command "[Environment]::GetEnvironmentVariable('Path', '${target_scope}')")
  current_val="${current_val//$'\r'/}"
  current_val="${current_val%$'\n'}"
  
  # Compare case-insensitively and normalize existing paths in split registry value
  local path_exists="false"
  local ORIG_IFS="${IFS}"
  IFS=';'
  for p in ${current_val}; do
    local norm_p="${p}"
    while [[ "${norm_p}" == *\\ ]]; do
      norm_p="${norm_p%\\}"
    done
    if [ "${norm_p,,}" == "${norm_add,,}" ]; then
      path_exists="true"
      break
    fi
  done
  IFS="${ORIG_IFS}"
  
  if [ "${path_exists}" == "false" ]; then
    powershell.exe -Command "[Environment]::SetEnvironmentVariable('Path', \"${current_val};${norm_add}\", '${target_scope}')"
    return 0
  else
    return 1
  fi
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
  echo "  --package-citools [p] Package compiled linters into a tar.xz archive."
  echo ""
  echo "Options:"
  echo "  --version <version>  Specify the target Rust version (e.g., 1.96.1)."
  echo "  --auto               Auto-detect the latest stable Rust version."
  echo "  --cc <path>          Path to custom C compiler (e.g., d:/dev/mingw64/bin/gcc.exe)."
  echo "  --path-update <mode> PATH update mode: none (default), user, system, script."
  echo "                         none:   Do not modify environment variables."
  echo "                         user:   Persistently append bin/ to User PATH (via registry/setx)."
  echo "                         system: Persistently append bin/ to System PATH (requires Admin)."
  echo "                         script: Generate local setup scripts (env.sh / env.bat)."
  echo "  --target-dir <path>  Target directory for --deploy (default: d:/dev/rust)."
  echo "  --build-dir <path>   Output directory for built packages (default: f:/stage/upload/pending)."
  echo "  --archive-path <pat> Path to custom archive to deploy (omitting defaults to pending folder)."
  echo "  --force              Force download, compilation, or deployment even if versions match."
  echo "  --core-components    Deploy core compiler only (exclude docs, preview components)."
  echo "  --no-lto             Disable Link-Time Optimization (LTO) and use parallel codegen"
  echo "                       units to speed up Cargo compilation (release build speedup)."
  echo "  --jobs, -j <n>       Number of parallel linter build workers (default: auto from CPU cores)."
  echo "  --log [file]         Redirect stdout/stderr to a log file (default: /var/log/rust_upgrade_win.log)."
  echo "  --help, -h           Show this help message and exit."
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
          text|json) DETECT_FORMAT="$2"; shift 2 ;;
          *) echo "ERROR: --detect format must be 'text' or 'json'." && exit 1 ;;
        esac
      else
        shift
      fi
      ;;
    --version)
      if [ -z "${2:-}" ] || [[ "$2" == -* ]]; then
        echo "ERROR: --version requires an argument (e.g. 1.96.1)." && exit 1
      fi
      RUST_VERSION="$2"
      HAS_VERSION="true"
      shift 2
      ;;
    --auto)
      HAS_AUTO="true"
      shift
      ;;
    --cc)
      if [ -z "${2:-}" ] || [[ "$2" == -* ]]; then
        echo "ERROR: --cc requires a compiler path." && exit 1
      fi
      CC_CUSTOM_PATH="$2"
      shift 2
      ;;
    --path-update)
      if [ -z "${2:-}" ] || [[ "$2" == -* ]]; then
        echo "ERROR: --path-update requires a mode: none, user, system, script." && exit 1
      fi
      case "$2" in
        none|user|system|script) PATH_UPDATE_MODE="$2"; shift 2 ;;
        *) echo "ERROR: Invalid PATH mode. Options: none, user, system, script." && exit 1 ;;
      esac
      ;;
    --target-dir)
      if [ -z "${2:-}" ] || [[ "$2" == -* ]]; then
        echo "ERROR: --target-dir requires a path." && exit 1
      fi
      TARGET_DIR="$2"
      shift 2
      ;;
    --build-dir)
      if [ -z "${2:-}" ] || [[ "$2" == -* ]]; then
        echo "ERROR: --build-dir requires a path." && exit 1
      fi
      BUILD_DIR="$2"
      shift 2
      ;;
    --archive-path)
      if [ -z "${2:-}" ] || [[ "$2" == -* ]]; then
        echo "ERROR: --archive-path requires a path." && exit 1
      fi
      ARCHIVE_PATH="$2"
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
    -j|--jobs)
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
    -h|--help)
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

# Log Redirection
if [ "${HAS_LOG}" == "true" ]; then
  LOG_DIR=$(dirname "${LOG_FILE}")
  mkdir -p "${LOG_DIR}"
  exec >> "${LOG_FILE}" 2>&1
  echo -e "\n--- Log session started: $(date) ---"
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
      echo "*** WARNING: Specified C compiler at [${CC_CUSTOM_PATH}] was not found or is not executable."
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
      if [[ "${resolved_val}" != "/usr/bin/gcc"* ]] && [[ "${resolved_val}" != "/bin/gcc"* ]] && \
         [[ "${resolved_val}" != "/usr/bin/clang"* ]] && [[ "${resolved_val}" != "/bin/clang"* ]]; then
        cc_resolved="${resolved_val}"
      fi
    elif [ -x "${env_cc_posix}" ]; then
      if [[ "${env_cc_posix}" != "/usr/bin/gcc"* ]] && [[ "${env_cc_posix}" != "/bin/gcc"* ]] && \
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

  # If an archive is specified, extract it
  if [ -n "${LINTERS_ARCHIVE}" ]; then
    if [ ! -f "${LINTERS_ARCHIVE}" ]; then
      echo "*** ERROR10: Archive file [${LINTERS_ARCHIVE}] does not exist." && exit 10
    fi
    echo ""
    echo ">> Extracting precompiled linter binaries from [${LINTERS_ARCHIVE}]..."
    tar --force-local -C "${install_root}" -I "${XZ_OPTS}" -xf "${LINTERS_ARCHIVE}"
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
  
  # Setup paths and compiler options
  local CC_PATH
  CC_PATH=$(resolve_cc)
  if [ -z "${CC_PATH}" ]; then
    local BUNDLED_GCC_PATH="${BIN_DIR}/lib/rustlib/x86_64-pc-windows-gnu/bin/self-contained/x86_64-w64-mingw32-gcc.exe"
    if [ -f "${BUNDLED_GCC_PATH}" ]; then
      CC_PATH="${BUNDLED_GCC_PATH}"
    fi
  fi

  # Copy LLD linker if missing from compiler directory to speed up compilation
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
      local toolchain_root
      toolchain_root=$(dirname "${BIN_DIR}")
      local source_lld="${toolchain_root}/lib/rustlib/x86_64-pc-windows-gnu/bin/rust-lld.exe"
      if [ -f "${source_lld}" ]; then
        echo "   [+] LLD linker not found or broken in compiler directory. Copying from Rust standard library..."
        # Remove potentially broken wrapper if it exists before copying
        [ -f "${cc_dir}/ld.lld.exe" ] && rm -f "${cc_dir}/ld.lld.exe"
        if cp "${source_lld}" "${cc_dir}/ld.lld.exe" 2>/dev/null; then
          echo "       Successfully copied LLD to $(to_mixed_path "${cc_dir}/ld.lld.exe")"
        else
          echo "       WARNING: Failed to copy LLD (check write permissions for ${cc_dir})"
        fi
      fi
    fi
  fi

  # Run cargo installs (parallelized workpool with isolated staging roots)
  echo -e "\n>> Compiling third-party tools/linters..."
  local ORIGINAL_PATH="${PATH}"
  local cc_dir=""
  [ -n "${CC_PATH:-}" ] && cc_dir="${CC_PATH%/*}"
  export PATH="${PERSISTENT_TOOLS_DIR}/bin:${BIN_DIR}:${cc_dir}:${PATH}"

  configure_compiler_env "${CC_PATH}"
  export CARGO_REGISTRIES_CRATES_IO_PROTOCOL="${CARGO_REGISTRIES_CRATES_IO_PROTOCOL:-sparse}"

  mkdir -p "${PERSISTENT_TOOLS_DIR}/bin"

  local CARGO_TOOLS=("${GLOBAL_CARGO_TOOLS[@]}")
  local pending_tools=()
  local tool
  for tool in "${CARGO_TOOLS[@]}"; do
    # Check if binary already exists in PERSISTENT_TOOLS_DIR/bin to bypass redundant installation checks
    if [ "${FORCE_INSTALL}" != "true" ] && [ -f "${PERSISTENT_TOOLS_DIR}/bin/${tool}.exe" ]; then
      echo "   [+] ${tool} is already installed (cached), skipping."
    else
      pending_tools+=("${tool}")
    fi
  done

  local failed_tools=()
  if [ ${#pending_tools[@]} -gt 0 ]; then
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
      cargo_jobs_per_worker=$(( (HOST_CPUS + worker_count - 1) / worker_count ))
      [ "${cargo_jobs_per_worker}" -lt 1 ] && cargo_jobs_per_worker=1
    fi

    if [ "${worker_count}" -eq 1 ]; then
      local win_persistent_root
      win_persistent_root=$(to_win_path "${PERSISTENT_TOOLS_DIR}")
      for tool in "${pending_tools[@]}"; do
        echo "   [+] Installing ${tool}..."
        local install_args=("--root" "${win_persistent_root}" "--locked")
        [ "${FORCE_INSTALL}" == "true" ] && install_args+=("--force")

        local install_success="true"
        if [ "${tool}" == "cargo-udeps" ]; then
          CARGO_BUILD_JOBS="${cargo_jobs_per_worker}" RUSTC_BOOTSTRAP=1 "${CARGO_BIN}" install "${install_args[@]}" "${tool}" || install_success="false"
        else
          CARGO_BUILD_JOBS="${cargo_jobs_per_worker}" "${CARGO_BIN}" install "${install_args[@]}" "${tool}" || install_success="false"
        fi

        if [ "${install_success}" == "true" ]; then
          echo "      OK"
        else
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

        if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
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
            echo "   [OK] ${t_name} installed."
          else
            echo "   [ERROR] Failed to install [${t_name}] (exit=${job_exit}). Last 30 log lines:" >&2
            tail -n 30 "${t_log}" >&2 || true
            failed_tools+=("${t_name}")
          fi

          safe_delete "${t_stage}" "${t_log}"
          unset "job_pids[${finished_pid}]" "job_tools[${finished_pid}]" "job_stages[${finished_pid}]" "job_logs[${finished_pid}]"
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

        local install_args=("--root" "${win_stage}" "--locked")
        [ "${FORCE_INSTALL}" == "true" ] && install_args+=("--force")

        echo "   [>>] Queuing ${tool}..."
        (
          export CARGO_BUILD_JOBS="${cargo_jobs_per_worker}"
          if [ "${tool}" == "cargo-udeps" ]; then
            RUSTC_BOOTSTRAP=1 "${CARGO_BIN}" install "${install_args[@]}" "${tool}"
          else
            "${CARGO_BIN}" install "${install_args[@]}" "${tool}"
          fi
        ) > "${tool_log}" 2>&1 &
        local child_pid=$!

        job_pids["${child_pid}"]=1
        job_tools["${child_pid}"]="${tool}"
        job_stages["${child_pid}"]="${tool_stage}"
        job_logs["${child_pid}"]="${tool_log}"
        running_jobs=$((running_jobs + 1))
      done

      while [ "${running_jobs}" -gt 0 ]; do
        reap_linter_job
      done

      safe_delete "${work_root}"
    fi
  fi

  if [ ${#failed_tools[@]} -gt 0 ]; then
    echo -e "\n*** ERROR15: Failed to compile or install one or more tools: ${failed_tools[*]}"
    exit 15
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
  
  # Ensure target output directory exists
  local archive_dir
  archive_dir=$(dirname "${target_archive}")
  mkdir -p "${archive_dir}"

  local exist_bins=()
  local tool
  for tool in "${GLOBAL_BUILTIN_TOOLS[@]}" "${GLOBAL_CARGO_TOOLS[@]}"; do
    if [ -f "${source_root}/bin/${tool}.exe" ]; then
      exist_bins+=("bin/${tool}.exe")
    fi
  done

  if [ "${#exist_bins[@]}" -eq 0 ]; then
    echo "*** WARNING: No linter binaries found to package under [$(to_mixed_path "${source_root}/bin")]."
  else
    tar --force-local -C "${source_root}" -I "${XZ_OPTS}" -cf "${target_archive}" "${exist_bins[@]}"
    local retval="$?"
    if [ "${retval}" -eq 0 ]; then
      echo "      OK"
    else
      echo "*** WARNING: Packaging failed with exit code [${retval}]"
    fi
  fi
}

# ----- AUTO DETECTION REPORT MODE -----
if [ "${RUN_DETECT}" == "true" ]; then
  # Optional toolchain components that can be skipped via --core-components or audited in --detect
  OPTIONAL_COMPONENTS=("${GLOBAL_OPTIONAL_COMPONENTS[@]}")

  # Determine local rustc location
  RUSTC_PATH=""
  if command -v rustc.exe &>/dev/null; then
    RUSTC_PATH=$(command -v rustc.exe)
  elif [ -x "${TARGET_DIR}/bin/rustc.exe" ]; then
    RUSTC_PATH="${TARGET_DIR}/bin/rustc.exe"
  fi

  if [ -z "${RUSTC_PATH}" ]; then
    if [ "${DETECT_FORMAT}" == "json" ]; then
      printf '{\n  "status": "not_found",\n  "message": "No active Rust installation detected."\n}\n'
    else
      echo -e "\n========================================================================="
      echo -e "                 RUST WINDOWS INSTALLATION DETECTION REPORT              "
      echo -e "========================================================================="
      echo -e "  Status: No active Rust installation detected in PATH or standard folders."
      echo -e "=========================================================================\n"
    fi
    exit 0
  fi

  BIN_DIR="${RUSTC_PATH%/*}"
  CARGO_PATH=""
  if [ -x "${BIN_DIR}/cargo.exe" ]; then
    CARGO_PATH="${BIN_DIR}/cargo.exe"
  fi

  DETECT_TMP_DIR=$(mktemp -d -p "${SYS_TMP_DIR}" rust-detect-XXXXXX)

  # Run core toolchain probes (sysroot, rustc -vV, cargo, CC) in parallel with linter probes
  (
    sr=$("${RUSTC_PATH}" --print sysroot 2>/dev/null) || sr=""
    sr="${sr//$'\r'/}"
    printf '%s\n' "${sr}" > "${DETECT_TMP_DIR}/sysroot"
  ) &

  (
    vv=""
    first_line=""
    host_t=""
    line=""
    vv=$("${RUSTC_PATH}" -vV 2>/dev/null) || vv=""
    while IFS= read -r line; do
      line="${line//$'\r'/}"
      [ -z "${first_line}" ] && first_line="${line}"
      if [[ "${line}" == host:\ * ]]; then
        host_t="${line#host: }"
      fi
    done <<< "${vv}"
    printf '%s\n' "${first_line}" > "${DETECT_TMP_DIR}/rustc_ver"
    printf '%s\n' "${host_t}" > "${DETECT_TMP_DIR}/host_target"
  ) &

  if [ -n "${CARGO_PATH}" ]; then
    (
      cv=$("${CARGO_PATH}" --version 2>/dev/null) || cv=""
      read -r cv <<< "${cv}"
      printf '%s\n' "${cv//$'\r'/}" > "${DETECT_TMP_DIR}/cargo_ver"
    ) &
  else
    printf '\n' > "${DETECT_TMP_DIR}/cargo_ver"
  fi

  (
    cc_p=""
    cc_v="-"
    cc_p=$(resolve_cc)
    if [ -n "${cc_p}" ]; then
      cc_out=$("${cc_p}" --version 2>/dev/null) || cc_out=""
      read -r cc_v <<< "${cc_out}"
      cc_v="${cc_v//$'\r'/}"
      [ -z "${cc_v}" ] && cc_v="-"
    fi
    printf '%s\n' "${cc_p}" > "${DETECT_TMP_DIR}/cc_path"
    printf '%s\n' "${cc_v}" > "${DETECT_TMP_DIR}/cc_ver"
  ) &

  # Linter detection (Parallelized for Windows speed)
  LINTERS=("${GLOBAL_CARGO_TOOLS[@]}" "clippy" "rust-analyzer" "rustfmt")
  LINTER_STATUS=()
  LINTER_VERSION=()

  for i in "${!LINTERS[@]}"; do
    linter="${LINTERS[$i]}"
    binary_name="${linter}"
    if [ "${linter}" == "clippy" ]; then
      binary_name="cargo-clippy"
    elif [ "${linter}" == "rustfmt" ]; then
      binary_name="rustfmt"
    fi

    resolved_path=""
    if [ -x "${BIN_DIR}/${binary_name}.exe" ]; then
      resolved_path="${BIN_DIR}/${binary_name}.exe"
    elif command -v "${binary_name}.exe" &>/dev/null; then
      resolved_path=$(command -v "${binary_name}.exe")
    fi

    if [ -n "${resolved_path}" ]; then
      (
        # Prepend binary and cargo folders to PATH per command to resolve DLL and subcommand dependencies (process-free)
        local_path="${resolved_path%/*}:${CARGO_PATH%/*}:${PATH}"

        raw_version=""
        if [[ "${binary_name}" == cargo-* ]] && [ -n "${CARGO_PATH}" ] && [ -x "${CARGO_PATH}" ]; then
          subcmd="${binary_name#cargo-}"
          raw_version=$(PATH="${local_path}" "${CARGO_PATH}" "${subcmd}" --version 2>&1) || true
        else
          raw_version=$(PATH="${local_path}" "${resolved_path}" --version 2>&1) || true
        fi
        
        # Parse version using 100% native bash builtins (0 processes spawned)
        read -r first_line <<< "${raw_version}"
        first_line="${first_line//$'\r'/}"
        
        clean_ver=""
        if [[ "${first_line}" =~ (v?[0-9]+\.[0-9]+\.[0-9]+.*) ]]; then
          clean_ver="${BASH_REMATCH[1]}"
        else
          clean_ver="${first_line}"
        fi
        
        printf 'Installed\n' > "${DETECT_TMP_DIR}/${i}.status"
        printf '%s\n' "${clean_ver:-Unknown}" > "${DETECT_TMP_DIR}/${i}.version"
      ) &
    else
      printf 'Not Installed\n' > "${DETECT_TMP_DIR}/${i}.status"
      printf '-\n' > "${DETECT_TMP_DIR}/${i}.version"
    fi
  done

  # Wait for all parallel background probes and version queries to complete
  wait

  # Read core probe outputs back without spawning external processes
  SYSROOT=""
  RUSTC_VER=""
  HOST_TARGET=""
  CARGO_VER=""
  CC_PATH=""
  CC_VER="-"
  IFS= read -r SYSROOT < "${DETECT_TMP_DIR}/sysroot" || true
  IFS= read -r RUSTC_VER < "${DETECT_TMP_DIR}/rustc_ver" || true
  IFS= read -r HOST_TARGET < "${DETECT_TMP_DIR}/host_target" || true
  IFS= read -r CARGO_VER < "${DETECT_TMP_DIR}/cargo_ver" || true
  IFS= read -r CC_PATH < "${DETECT_TMP_DIR}/cc_path" || true
  IFS= read -r CC_VER < "${DETECT_TMP_DIR}/cc_ver" || true

  SYSROOT_UNIX=$(to_unix_path "${SYSROOT}")
  CC_PATH_WIN="Not Found"
  if [ -n "${CC_PATH}" ]; then
    CC_PATH_WIN=$(to_win_path "${CC_PATH}")
  fi

  # Extract components from registry if present
  COMPONENTS_FILE="${SYSROOT_UNIX}/lib/rustlib/components"
  STD_TARGETS=()
  TOOL_COMPONENTS=()
  if [ -f "${COMPONENTS_FILE}" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
      line_clean="${line//$'\r'/}"
      if [[ "${line_clean}" == rust-std-* ]]; then
        STD_TARGETS+=("${line_clean#rust-std-}")
      elif [ -n "${line_clean}" ]; then
        TOOL_COMPONENTS+=("${line_clean}")
      fi
    done < "${COMPONENTS_FILE}"
  fi

  # Check status of core components that could be excluded via --core-components
  OPT_COMPONENTS_STATUS=()
  for opt_c in "${OPTIONAL_COMPONENTS[@]}"; do
    found="false"
    for c in "${TOOL_COMPONENTS[@]}"; do
      if [ "${c}" == "${opt_c}" ]; then
        found="true"
        break
      fi
    done

    if [ "${found}" == "true" ]; then
      OPT_COMPONENTS_STATUS+=("Installed")
    else
      OPT_COMPONENTS_STATUS+=("Excluded")
    fi
  done

  # Read linter outputs back without spawning cat/tr
  for i in "${!LINTERS[@]}"; do
    st=""
    vr=""
    IFS= read -r st < "${DETECT_TMP_DIR}/${i}.status" || true
    IFS= read -r vr < "${DETECT_TMP_DIR}/${i}.version" || true
    LINTER_STATUS+=("${st//$'\r'/}")
    LINTER_VERSION+=("${vr//$'\r'/}")
  done

  safe_delete "${DETECT_TMP_DIR}"
  DETECT_TMP_DIR=""

  # Output Formats
  if [ "${DETECT_FORMAT}" == "text" ]; then
    echo ""
    echo "========================================================================="
    echo "                 RUST WINDOWS INSTALLATION DETECTION REPORT              "
    echo "========================================================================="
    echo "[1] Locations & Core Versions"
    printf "  rustc path:    %s\n" "$(to_mixed_path "${RUSTC_PATH}")"
    printf "  rustc version: %s\n" "${RUSTC_VER}"
    printf "  cargo path:    %s\n" "$(to_mixed_path "${CARGO_PATH}")"
    printf "  cargo version: %s\n" "${CARGO_VER:-Not Found}"
    printf "  Sysroot path:  %s\n" "$(to_mixed_path "${SYSROOT}")"
    printf "  Host target:   %s\n" "${HOST_TARGET:-Unknown}"
    printf "  C compiler:    %s\n" "$(to_mixed_path "${CC_PATH_WIN}")"
    printf "  CC version:    %s\n" "${CC_VER}"
    echo ""
    echo "[2] Target Standard Libraries"
    if [ ${#STD_TARGETS[@]} -eq 0 ]; then
      echo "  (No target metadata registry found)"
    else
      for t in "${STD_TARGETS[@]}"; do echo "  - ${t}"; done
    fi
    echo ""
    echo "[3] Installed Toolchain Components"
    if [ ${#TOOL_COMPONENTS[@]} -eq 0 ]; then
      echo "  (No component metadata registry found)"
    else
      for c in "${TOOL_COMPONENTS[@]}"; do echo "  - ${c}"; done
    fi
    echo ""
    echo "[4] Switchable Components"
    printf "  %-42s %s\n" "Component" "Status"
    printf "  %-42s %s\n" "---------" "------"
    for i in "${!OPTIONAL_COMPONENTS[@]}"; do
      printf "  %-42s %s\n" "${OPTIONAL_COMPONENTS[$i]}" "${OPT_COMPONENTS_STATUS[$i]}"
    done
    echo ""
    echo "[5] Code Quality & Linter Tools"
    printf "  %-22s %-15s %s\n" "Tool" "Status" "Version"
    printf "  %-22s %-15s %s\n" "----" "------" "-------"
    for i in "${!LINTERS[@]}"; do
      printf "  %-22s %-15s %s\n" "${LINTERS[$i]}" "${LINTER_STATUS[$i]}" "${LINTER_VERSION[$i]}"
    done
    printf "=========================================================================\n\n"
  else
    # Output JSON (pure bash escaping, 0 sed forks)
    json_str() {
      local s="${1//\\/\\\\}"
      s="${s//\"/\\\"}"
      printf '%s' "${s}"
    }
    printf $'{\n'
    printf $'  "status": "found",\n'
    printf $'  "rustc": {\n'
    printf $'    "path": "%s",\n'    "$(json_str "$(to_win_path "${RUSTC_PATH}")")"
    printf $'    "version": "%s"\n'  "$(json_str "${RUSTC_VER}")"
    printf $'  },\n'
    printf $'  "cargo": {\n'
    printf $'    "path": "%s",\n'    "$(json_str "$(to_win_path "${CARGO_PATH}")")"
    printf $'    "version": "%s"\n'  "$(json_str "${CARGO_VER}")"
    printf $'  },\n'
    printf $'  "c_compiler": {\n'
    printf $'    "path": "%s",\n'    "$(json_str "${CC_PATH_WIN}")"
    printf $'    "version": "%s"\n'  "$(json_str "${CC_VER}")"
    printf $'  },\n'
    printf $'  "sysroot": "%s",\n'   "$(json_str "${SYSROOT}")"
    printf $'  "host_target": "%s",\n' "$(json_str "${HOST_TARGET:-}")"
    
    # std targets array
    printf $'  "std_targets": ['
    for i in "${!STD_TARGETS[@]}"; do
      printf $'"%s"' "$(json_str "${STD_TARGETS[$i]}")"
      [ "$i" -lt $(( ${#STD_TARGETS[@]} - 1 )) ] && printf $', '
    done
    printf $'],\n'
    
    # toolchain components array
    printf $'  "toolchain_components": ['
    for i in "${!TOOL_COMPONENTS[@]}"; do
      printf $'"%s"' "$(json_str "${TOOL_COMPONENTS[$i]}")"
      [ "$i" -lt $(( ${#TOOL_COMPONENTS[@]} - 1 )) ] && printf $', '
    done
    printf $'],\n'
    
    # legacy alias components array
    printf $'  "components": ['
    for i in "${!TOOL_COMPONENTS[@]}"; do
      printf $'"%s"' "$(json_str "${TOOL_COMPONENTS[$i]}")"
      [ "$i" -lt $(( ${#TOOL_COMPONENTS[@]} - 1 )) ] && printf $', '
    done
    printf $'],\n'
    
    # switchable components status
    printf $'  "switchable_components": {\n'
    for i in "${!OPTIONAL_COMPONENTS[@]}"; do
      val="unknown"
      if [ "${OPT_COMPONENTS_STATUS[$i]}" == "Excluded" ]; then
        val="excluded"
      elif [ "${OPT_COMPONENTS_STATUS[$i]}" == "Installed" ]; then
        val="installed"
      fi
      printf $'    "%s": "%s"' "${OPTIONAL_COMPONENTS[$i]}" "${val}"
      if [ "${i}" -lt $(( ${#OPTIONAL_COMPONENTS[@]} - 1 )) ]; then printf $',\n'; else printf $'\n'; fi
    done
    printf $'  },\n'
    
    # Print linters object (v1 backward-compatible/Linux flat layout)
    printf $'  "linters": {\n'
    for i in "${!LINTERS[@]}"; do
      val="not_installed"
      if [ "${LINTER_STATUS[$i]}" == "Installed" ]; then
        val="installed"
      fi
      printf $'    "%s": "%s"' "${LINTERS[$i]}" "${val}"
      if [ "$i" -lt $(( ${#LINTERS[@]} - 1 )) ]; then printf $',\n'; else printf $'\n'; fi
    done
    printf $'  },\n'
    
    # Print detailed linter metadata (v2/Linux linter_details layout)
    printf $'  "linter_details": {\n'
    for i in "${!LINTERS[@]}"; do
      val="not_installed"
      if [ "${LINTER_STATUS[$i]}" == "Installed" ]; then
        val="installed"
      fi
      printf $'    "%s": {\n' "${LINTERS[$i]}"
      printf $'      "status": "%s",\n' "${val}"
      printf $'      "version": "%s"\n' "$(json_str "${LINTER_VERSION[$i]}")"
      if [ "$i" -lt $(( ${#LINTERS[@]} - 1 )) ]; then printf $'    },\n'; else printf $'    }\n'; fi
    done
    printf $'  }\n}\n'
  fi
  exit 0
fi

# ----- STABLE VERSION RESOLUTION -----
if [ "${HAS_AUTO}" == "true" ]; then
  echo -e "\n>> Auto-detecting latest stable Rust version..."
  MANIFEST_URL="https://static.rust-lang.org/dist/channel-rust-stable.toml"
  MANIFEST_DATA=$(fetch_text "$MANIFEST_URL" 30 || true)
  
  if [ -z "$MANIFEST_DATA" ]; then
    echo "ERROR: Failed to download Rust release manifest." && exit 1
  fi
  
  LATEST_VERSION=$(echo "$MANIFEST_DATA" | grep -A 2 '\[pkg.rust\]' | grep 'version =' | cut -d'"' -f2 | cut -d' ' -f1 | tr -d '\r')
  RUST_VERSION="${LATEST_VERSION}"
  echo "Latest Stable Rust Version: ${RUST_VERSION}"
fi

# Dynamically resolve linter archive if requested but not specified
if [ "${FORCE_INSTALL}" != "true" ] && [ "${HAS_LINTERS}" == "true" ] && [ -z "${LINTERS_ARCHIVE}" ]; then
  echo -e "\n>> Dynamically searching for latest linter archive..."
  linter_pattern="${BUILD_DIR}/rust-linters-*-win-x86_64.tar.xz"
  matches=()
  for f in ${linter_pattern}; do
    [ -f "${f}" ] && matches+=("${f}")
  done
  if [ ${#matches[@]} -gt 0 ]; then
    # Sort matches descending (newest version/date first)
    mapfile -t sorted < <(printf "%s\n" "${matches[@]}" | sort -r)
    LINTERS_ARCHIVE="${sorted[0]}"
    echo "   Resolved to: $(to_mixed_path "${LINTERS_ARCHIVE}")"
  else
    if [ "${RUN_BUILD}" == "true" ]; then
      echo "   No precompiled linter archive found. Will compile from source."
    else
      echo "*** ERROR12: No linter archive matching [$(to_mixed_path "${BUILD_DIR}")/rust-linters-*-win-x86_64.tar.xz] found in build directory."
      exit 12
    fi
  fi
fi

# Local current version check
LOCAL_VER="0.0.0"
RUSTC_BIN_LOCAL="${TARGET_DIR}/bin/rustc.exe"
if [ -x "${RUSTC_BIN_LOCAL}" ]; then
  LOCAL_VER=$("${RUSTC_BIN_LOCAL}" --version | cut -d' ' -f2 | tr -d '\r')
fi

# Compare versions if force install is not active and linter tasks are not requested
if [ "${RUN_BUILD}" == "false" ] && [ "${LOCAL_VER}" == "${RUST_VERSION}" ] && \
   [ "${FORCE_INSTALL}" == "false" ] && [ "${HAS_LINTERS}" == "false" ] && \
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
  date_str=$(date +%Y%m%d)
  PACKAGE_CITOOLS_NAME="${BUILD_DIR}/rust-linters-${RUST_VERSION}-${date_str}-win-x86_64.tar.xz"
fi

# ----- PHASE 1: BUILD MODE (`--build`) -----
if [ "${RUN_BUILD}" == "true" ]; then
  echo -e "\n========================================================================="
  echo -e "                         RUST WINDOWS BUILD MODE                         "
  echo -e "========================================================================="
  
  # Ensure build directory exists
  mkdir -p "${BUILD_DIR}"

  # 1. Download official compiler package and Linux target std library
  echo -e "\n>> 1. Downloading Rust packages: ${RUST_MAIN_ARCH}, ${RUST_STD_LINUX_ARCH}"
  # Can be overridden via RUST_DOWNLOAD_CACHE_DIR environment variable
  DOWNLOAD_CACHE_DIR=$(to_unix_path "${RUST_DOWNLOAD_CACHE_DIR:-${SYS_TMP_DIR}/devops/downloads}")
  mkdir -p "${DOWNLOAD_CACHE_DIR}"
  
  ORIG_PWD=$(pwd)
  cd "${DOWNLOAD_CACHE_DIR}"
  
  curl -sSfL --parallel --connect-timeout 15 --retry 3 --retry-delay 2 \
             -C - -O "${RUST_URL_BASE}/${RUST_MAIN_ARCH}" \
             -C - -O "${RUST_URL_BASE}/${RUST_STD_LINUX_ARCH}"
  
  if [ ! -s "${RUST_MAIN_ARCH}" ] || [ ! -s "${RUST_STD_LINUX_ARCH}" ]; then
    echo "*** ERROR04: Failed to download Rust installation packages." && exit 4
  fi
  
  cd "${ORIG_PWD}"
 
  # 2. Extract into staging area (parallel decompression, verify both exit codes)
  echo -e "\n>> 2. Extracting package components..."
  STAGING_DIR=$(mktemp -d -p "${TEMP_WORKSPACE}" rust-stage-XXXXXX)
  tar --force-local -I "${XZ_OPTS}" -xf "${DOWNLOAD_CACHE_DIR}/${RUST_MAIN_ARCH}" -C "${STAGING_DIR}" &
  pid1=$!
  tar --force-local -I "${XZ_OPTS}" -xf "${DOWNLOAD_CACHE_DIR}/${RUST_STD_LINUX_ARCH}" -C "${STAGING_DIR}" &
  pid2=$!
  wait "$pid1"
  wait "$pid2"
 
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
  [ -n "${CC_PATH:-}" ] && cc_dir="${CC_PATH%/*}"
  export PATH="${BOOTSTRAP_BIN_DIR}/bin:${cc_dir}:${PATH}"
  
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
    package_linters "${BOOTSTRAP_BIN_DIR}" "${PACKAGE_CITOOLS_NAME}" > "${local_citools_log}" 2>&1 &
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
  echo "rust-linters-custom" >> "${MANIFEST_DIR}/components"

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
  
  if ! tar --force-local -I "${XZ_OPTS}" -xf "${ACTIVE_ARCHIVE}" -C "${DEPLOY_STAGING}"; then
    echo "*** ERROR16: Failed to extract toolchain archive."
    safe_delete "${DEPLOY_STAGING}"
    DEPLOY_STAGING=""
    exit 16
  fi

  # Apply core components filtering in the staging directory if requested
  if [ "${CORE_COMPONENTS}" == "true" ]; then
    echo "   Filtering core compiler components..."
    # Strip linters and optional tools
    opt_tool_paths=()
    for tool in "${GLOBAL_BUILTIN_TOOLS[@]}" "${GLOBAL_CARGO_TOOLS[@]}"; do
      opt_tool_paths+=("${DEPLOY_STAGING}/bin/${tool}.exe")
    done
    safe_delete "${opt_tool_paths[@]}" \
                "${DEPLOY_STAGING}/lib/rustlib/x86_64-pc-windows-gnu/analysis" \
                "${DEPLOY_STAGING}/lib/rustlib/x86_64-unknown-linux-gnu/analysis" \
                "${DEPLOY_STAGING}/bin/llvm-bitcode-linker.exe"

    # Filter the components manifest registry
    COMP_FILE="${DEPLOY_STAGING}/lib/rustlib/components"
    if [ -f "${COMP_FILE}" ]; then
      temp_comp_file=$(mktemp -p "${TEMP_WORKSPACE}" comp-filter-XXXXXX)
      regex_pattern="^($(IFS='|'; echo "${GLOBAL_EXCLUDE_COMPONENTS[*]}"))$"
      grep -vE "${regex_pattern}" "${COMP_FILE}" > "${temp_comp_file}" || true
      mv "${temp_comp_file}" "${COMP_FILE}"
    fi
  fi

  # 4. Swap and apply new installation atomically
  echo -e "\n>> 3. Deploying toolchain files to target..."
  if [ -x "${TARGET_DIR}/bin/rustc.exe" ]; then
    # Perform clean sweep of primary folders to prevent orphans
    safe_delete "${TARGET_DIR}/bin" "${TARGET_DIR}/lib" "${TARGET_DIR}/share" "${TARGET_DIR}/etc" "${TARGET_DIR}/libexec"
  fi

  # Move folders from staging area to target in parallel (instant O(1) rename on same drive)
  mkdir -p "${TARGET_DIR}"
  move_pids=()
  for dir in bin lib share etc libexec; do
    if [ -d "${DEPLOY_STAGING}/${dir}" ]; then
      (
        mv "${DEPLOY_STAGING}/${dir}" "${TARGET_DIR}/" 2>/dev/null || cp -Rf "${DEPLOY_STAGING}/${dir}" "${TARGET_DIR}/"
      ) &
      move_pids+=("$!")
    fi
  done
  for mpid in "${move_pids[@]}"; do
    wait "${mpid}"
  done

  # Clean up staging area
  safe_delete "${DEPLOY_STAGING}"
  DEPLOY_STAGING=""

  # Generate default Cargo config.toml to enable rust-lld for cross-compilation
  mkdir -p "${TARGET_DIR}/.cargo"
  config_file="${TARGET_DIR}/.cargo/config.toml"
  if [ ! -f "${config_file}" ]; then
    cat <<EOF > "${config_file}"
[target.x86_64-unknown-linux-gnu]
linker = "rust-lld"
EOF
    echo "   Default Cargo config created to enable rust-lld linker for Linux cross-compilation."
  elif ! grep -q "\[target.x86_64-unknown-linux-gnu\]" "${config_file}" 2>/dev/null; then
    cat <<EOF >> "${config_file}"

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
    if update_windows_path "User" "${RUST_BIN_WIN}"; then
      echo "   PATH updated persistently in User Environment registry."
    else
      echo "   PATH already exists in User Environment registry."
    fi

  elif [ "${PATH_UPDATE_MODE}" == "system" ]; then
    echo "   Updating System Environment PATH (requires Admin)..."
    if update_windows_path "Machine" "${RUST_BIN_WIN}"; then
      echo "   PATH updated persistently in System Environment registry."
    else
      echo "   PATH already exists in System Environment registry."
    fi

  elif [ "${PATH_UPDATE_MODE}" == "script" ]; then
    echo "   Generating setup shims in target folder..."
    
    # Unix source file
    cat <<EOF > "${TARGET_DIR}/env.sh"
# Source this file to add Rust to your Cygwin/MSYS2 path
export PATH="\$(cygpath -u '${RUST_BIN_WIN}'):\${PATH}"
export CARGO_HOME="\$(cygpath -u '$(to_win_path "${TARGET_DIR}/.cargo")')"
EOF
    chmod +x "${TARGET_DIR}/env.sh"

    # Batch file for CMD/PowerShell
    cat <<EOF > "${TARGET_DIR}/env.bat"
@echo off
rem Run this file to add Rust to your session path
set "PATH=${RUST_BIN_WIN};%PATH%"
set "CARGO_HOME=$(to_win_path "${TARGET_DIR}/.cargo")"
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
