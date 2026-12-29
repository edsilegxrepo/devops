#!/bin/bash
# -----------------------------------------------------------------------------
#  rust_upgrade.sh
#  v1.1.0xg  2026/12/24  XDG / MIS Center
# -----------------------------------------------------------------------------
#  Purpose:
#    Automates downloading, extracting, and installing specific Rust toolchain
#    versions along with the Windows GNU and Linux Musl target standard libraries.
#    Supports both system-wide and localized directory installs.
#
#  Syntax:
#    rust_upgrade.sh [--version <version> | --auto] [--local] [--force] [--core-components] [--linters [<path>]] [--package-citools [<path>]] [--log [<path>]] [--help]
#    rust_upgrade.sh --detect [text|json]
#    rust_upgrade.sh --linters [<path>]
#
#  Examples:
#    - System-wide install (specific version):   rust_upgrade.sh --version 1.96.0
#    - Local prefix & auto-detect stable:        rust_upgrade.sh --auto --local
#    - Force reinstall version:                  rust_upgrade.sh --version 1.96.0 --force
#    - Standalone linter compilation:            rust_upgrade.sh --linters
#    - Standalone linter archive extraction:     rust_upgrade.sh --linters /path/to/archive.tar.xz
#    - Package linters to default archive:       rust_upgrade.sh --package-citools
#    - Redirect all output to append log file:   rust_upgrade.sh --auto --log
#    - Show detection report in JSON format:     rust_upgrade.sh --detect json
#    - Show help menu:                           rust_upgrade.sh --help
# -----------------------------------------------------------------------------

# ----- ENVIRONMENT AND CONFIGURATION -----
set -euo pipefail

RUST_ARCH=$(uname -m)

LOG_INFO_TO_STDERR=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/lib"
for _lib in pkg_core.sh pkg_transfer.sh pkg_archive.sh pkg_json.sh pkg_rust.sh; do
  if [ ! -f "${LIB_DIR}/${_lib}" ]; then
    echo "ERROR: Shared library not found: ${LIB_DIR}/${_lib}" >&2
    exit 1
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

XZ_OPTS="${RUST_XZ_OPTS}"

# Populate shared tool, binary, and component arrays from lib/pkg_rust.sh
rust_populate_tool_arrays "linux"
rust_populate_optional_components "linux" "${RUST_ARCH}"
GLOBAL_CARGO_TOOLS=("${RUST_CARGO_TOOLS[@]}")
OPTIONAL_COMPONENTS=("${RUST_OPTIONAL_COMPONENTS[@]}")

# Resolve system temporary directory via shared detect_temp_root
SYS_TMP_DIR="$(detect_temp_root)"

# Check if OS_ID or OS_DISTRIB are declared in the environment; otherwise attempt auto-detection
OS_ID="${OS_ID:-}"
OS_DISTRIB="${OS_DISTRIB:-}"
if [ -z "${OS_ID}" ] || [ -z "${OS_DISTRIB}" ]; then
  if [ -f "/etc/os-release" ]; then
    OS_RELEASE_ID=$(grep -E '^ID=' /etc/os-release | cut -d'=' -f2- | tr -d '"'\' 2>/dev/null || true)
    OS_RELEASE_LIKE=$(grep -E '^ID_LIKE=' /etc/os-release | cut -d'=' -f2- | tr -d '"'\' 2>/dev/null || true)
    OS_COMBINED_LIKE="${OS_RELEASE_ID} ${OS_RELEASE_LIKE}"
    OS_COMBINED_LIKE="${OS_COMBINED_LIKE,,}"

    if [[ "${OS_COMBINED_LIKE}" =~ (rhel|centos|fedora) ]]; then
      [ -z "${OS_DISTRIB}" ] && OS_DISTRIB="el"
      if [ -z "${OS_ID}" ]; then
        if [ -f "/etc/distrib" ]; then
          OS_ID=$(sed 's|[a-zA-Z]||g' /etc/distrib 2>/dev/null || true)
        else
          OS_ID=$(grep -E '^VERSION_ID=' /etc/os-release | cut -d'=' -f2- | tr -d '"'\' | cut -d'.' -f1 2>/dev/null || true)
        fi
      fi
    elif [[ "${OS_COMBINED_LIKE}" =~ (ubuntu|debian|mint) ]]; then
      [ -z "${OS_DISTRIB}" ] && OS_DISTRIB="ubu"
      if [ -z "${OS_ID}" ]; then
        UBUNTU_VER=""
        if [ -f "/etc/upstream-release/lsb-release" ]; then
          UBUNTU_VER=$(grep -E '^DISTRIB_RELEASE=' /etc/upstream-release/lsb-release | cut -d'=' -f2- | tr -d '"'\' 2>/dev/null || true)
        fi
        if [ -z "${UBUNTU_VER}" ]; then
          UBUNTU_VER=$(grep -E '^VERSION_ID=' /etc/os-release | cut -d'=' -f2- | tr -d '"'\' 2>/dev/null || true)
        fi
        OS_ID=$(echo "${UBUNTU_VER}" | cut -d'.' -f1 2>/dev/null || true)
      fi
    fi
  fi

  # General fallback if still unset
  if [ -z "${OS_ID}" ]; then
    if [ -f "/etc/distrib" ]; then
      OS_ID=$(sed 's|[a-zA-Z]||g' /etc/distrib 2>/dev/null || true)
    elif [ -f "/etc/os-release" ]; then
      OS_ID=$(grep -E '^VERSION_ID=' /etc/os-release | cut -d'=' -f2- | tr -d '"'\' | cut -d'.' -f1 2>/dev/null || true)
    fi
  fi

  if [ -z "${OS_DISTRIB}" ] && [ -n "${OS_ID}" ]; then
    OS_DISTRIB="el"
  fi
fi

if [ -z "${OS_ID}" ] || [ -z "${OS_DISTRIB}" ]; then
  echo -e "\n*** ERROR09: OS_DISTRIB or OS_ID environment variable is not declared."
  exit 9
fi

# Destination directories for LOCAL installations
RUST_HOME="/var/opt/rust"
INSTALL_BASE="/opt/install"
TARGET_PATH="/opt/done"
RUST_PERMS="builder:users"
RUST_LOCAL="/usr/local/bin"
RUSTC_BIN="${RUST_LOCAL}/rustc"

# Variables to track temporary paths for signal-trap cleanup
ABS_RUST_INSTALL_ARCH=""
ABS_RUST_STD_WIN_ARCH=""
ABS_RUST_STD_MUSL_ARCH=""
ABS_RUST_INSTALL_BASE=""
ABS_RUST_STD_WIN_BASE=""
ABS_RUST_STD_MUSL_BASE=""
ABS_TEMP_CARGO_HOME=""
ABS_LOCKED_FALLBACK_DIR=""
ABS_CRATE_WORK_ROOT=""
RUST_SCCACHE_ACTIVE_WRAPPER=""
RUST_DETECT_TMP_DIR=""
LOCAL_BACKUP_DIR=""
LOCAL_BACKUP_ACTIVE="false"

# Cleanup function to purge temporary archives and cache folders on script exit
# shellcheck disable=SC2329 # Chained onto EXIT trap
function cleanup() {
  rust_stop_sccache_server
  if [ "${LOCAL_BACKUP_ACTIVE}" == "true" ] && [ -n "${LOCAL_BACKUP_DIR}" ] && [ -d "${LOCAL_BACKUP_DIR}" ]; then
    # Restore backup even if a partial RUST_HOME directory was already created
    safe_rm_rf "${RUST_HOME}"
    mv "${LOCAL_BACKUP_DIR}" "${RUST_HOME}" 2>/dev/null || true
    LOCAL_BACKUP_DIR=""
    LOCAL_BACKUP_ACTIVE="false"
  fi
  safe_rm_rf "${LOCAL_BACKUP_DIR}"
  safe_rm_rf "${RUST_DETECT_TMP_DIR}"
  safe_rm_rf "${ABS_LOCKED_FALLBACK_DIR}"
  safe_rm_rf "${ABS_CRATE_WORK_ROOT}"
  safe_rm_rf "${ABS_TEMP_CARGO_HOME}"
  safe_rm_f "${ABS_RUST_INSTALL_ARCH}" "${ABS_RUST_STD_WIN_ARCH}" "${ABS_RUST_STD_MUSL_ARCH}"
  safe_rm_rf "${ABS_RUST_INSTALL_BASE}"
  safe_rm_rf "${ABS_RUST_STD_WIN_BASE}"
  safe_rm_rf "${ABS_RUST_STD_MUSL_BASE}"
  cleanup_workspace
}

# Trap EXIT cleanly (signals route through pkg_core.sh handlers -> EXIT)
trap cleanup EXIT

# Helper function to display script usage
function show_help() {
  echo "Usage: $(basename "$0") [--version <version> | --auto | --detect [text|json] | --linters [<path>]] [--package-citools [<path>]] [--local] [--force] [--core-components] [--log [<path>]] [--help]"
  echo ""
  echo "Options:"
  echo "  --version <version>  Install/upgrade to a specific Rust version (e.g. 1.96.0)."
  echo "  --auto               Auto-detect the latest stable version and upgrade if needed."
  echo "  --detect [text|json] Detect existing Rust installation status, location, and components."
  echo "                         text  (default) Human-readable formatted report."
  echo "                         json           Machine-readable JSON output."
  echo "  --local              Install to a prefix-isolated path (/var/opt/rust) and symlink."
  echo "  --force              Force download and installation even if the version is already installed."
  echo "  --core-components    Install only core toolchain components, skipping docs, analysis files, and linkers."
  echo "  --linters [<path>]   Install Rust code quality tools (can be combined with --version/--auto,"
  echo "                       or used standalone to add linters to an existing Rust installation)."
  echo "                       If <path> is specified, validates and extracts precompiled linter binaries"
  echo "                       from the archive instead of compilation. Otherwise compiles them:"
  echo "                         Components : clippy, rustfmt, rust-analyzer"
  echo "                         Security   : cargo-audit, cargo-deny"
  echo "                         Analysis   : cargo-geiger, cargo-machete, cargo-semver-checks"
  echo "                         Coverage   : cargo-tarpaulin"
  echo "                         Testing    : cargo-nextest"
  echo "                         Performance: cargo-bloat, cargo-outdated"
  echo "                         C-ABI build: cargo-c (cargo-capi, cargo-cbuild, cargo-cinstall, cargo-ctest)"
  echo "                         FFI bindgen: bindgen-cli (bindgen)"
  echo "                         Build cache: sccache"
  echo "                         Bootstrap  : cargo-udeps (RUSTC_BOOTSTRAP=1)"
  echo "  --package-citools [<path>]"
  echo "                       Generate a tar.xz archive of all installed linter binaries"
  echo "                       for deployment. If [<path>] is omitted, defaults to:"
  echo "                       /opt/done/rust-linters-<version>-<date>-<dist><os_id>-<arch>.tar.xz"
  echo "  --log [<path>]       Redirect all output (stdout and stderr) to the specified log file in append mode."
  echo "                         If [<path>] is omitted, defaults to /var/log/rust_upgrade.log."
  echo "  --help, -h           Show this help message and exit."
  echo ""
}

# Determine if help or detect flags are present before enforcing root privileges
IS_INFORMATIONAL="false"
for arg in "$@"; do
  if [ "${arg}" == "--help" ] || [ "${arg}" == "-h" ] || [ "${arg}" == "--detect" ]; then
    IS_INFORMATIONAL="true"
  fi
done

# ----- PREREQUISITES & ROOT CHECK -----
if [ "${IS_INFORMATIONAL}" == "false" ] && [ "$(id -n -u)" != "root" ]; then
  echo -e "\n*** ERROR02: Shell user must be root to install rust."
  exit 2
fi

# If no arguments are provided, default to displaying the help menu
if [ $# -eq 0 ]; then
  show_help
  exit 0
fi

# Initialize argument flags
INSTALL_MODE="SYSTEM"
UPGRADE_MODE=""
RUST_VERSION=""
HAS_VERSION="false"
HAS_AUTO="false"
HAS_DETECT="false"
SHOW_HELP="false"
FORCE_INSTALL="false"
DETECT_FORMAT="text" # Default output format for --detect
HAS_LINTERS="false"
LINTERS_ARCHIVE=""
HAS_PACKAGE_CITOOLS="false"
PACKAGE_CITOOLS_NAME=""
HAS_CORE_COMPONENTS="false"
HAS_LOG="false"
LOG_FILE=""

# Non-positional argument parser loop
while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      RUST_VERSION=$(require_opt_value "--version" "${2:-}" 1)
      HAS_VERSION="true"
      shift 2
      ;;
    --auto)
      HAS_AUTO="true"
      shift
      ;;
    --detect)
      HAS_DETECT="true"
      # Consume optional format argument: text | json
      if [ -n "${2:-}" ] && [[ "${2:-}" != -* ]]; then
        case "$2" in
          text | json)
            DETECT_FORMAT="$2"
            shift
            ;;
          *)
            echo "ERROR: --detect format must be 'text' or 'json' (got '$2')."
            show_help
            exit 1
            ;;
        esac
      fi
      shift
      ;;
    --local)
      INSTALL_MODE="LOCAL"
      shift
      ;;
    --force)
      FORCE_INSTALL="true"
      shift
      ;;
    --linters)
      HAS_LINTERS="true"
      # Consume optional archive file name
      if [ -n "${2:-}" ] && [[ "${2:-}" != -* ]]; then
        LINTERS_ARCHIVE="$2"
        shift 2
      else
        LINTERS_ARCHIVE=""
        shift
      fi
      ;;
    --package-citools)
      HAS_PACKAGE_CITOOLS="true"
      # Consume optional package file name
      if [ -n "${2:-}" ] && [[ "${2:-}" != -* ]]; then
        PACKAGE_CITOOLS_NAME="$2"
        shift 2
      else
        PACKAGE_CITOOLS_NAME=""
        shift
      fi
      ;;
    --core-components)
      HAS_CORE_COMPONENTS="true"
      shift
      ;;
    --log)
      HAS_LOG="true"
      # Consume optional log file name
      if [ -n "${2:-}" ] && [[ "${2:-}" != -* ]]; then
        LOG_FILE="$2"
        shift 2
      else
        LOG_FILE="/var/log/rust_upgrade.log"
        shift
      fi
      ;;
    --help | -h)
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

# If package-citools is requested, automatically enable linter installation
if [ "${HAS_PACKAGE_CITOOLS}" == "true" ]; then
  HAS_LINTERS="true"
fi

# Validate mutually exclusive options and required arguments
if [ "${HAS_DETECT}" == "true" ]; then
  if [ "${HAS_VERSION}" == "true" ] || [ "${HAS_AUTO}" == "true" ] || [ "${INSTALL_MODE}" == "LOCAL" ] || [ "${FORCE_INSTALL}" == "true" ] || [ "${HAS_LINTERS}" == "true" ] || [ "${HAS_CORE_COMPONENTS}" == "true" ]; then
    echo "ERROR: --detect is an exclusive option and cannot be combined with other options."
    show_help
    exit 1
  fi
fi

if [ "${HAS_VERSION}" == "true" ] && [ "${HAS_AUTO}" == "true" ]; then
  echo "ERROR: --version and --auto are mutually exclusive options."
  show_help
  exit 1
fi

# Validate explicit --version format to prevent URL/path traversal
if [ "${HAS_VERSION}" == "true" ] && ! rust_validate_semver "${RUST_VERSION}"; then
  echo "ERROR: Invalid --version format '${RUST_VERSION}'. Expected semver (e.g., 1.96.0)."
  exit 1
fi

if [ "${HAS_VERSION}" == "false" ] && [ "${HAS_AUTO}" == "false" ] && [ "${HAS_DETECT}" == "false" ] && [ "${HAS_LINTERS}" == "false" ]; then
  echo "ERROR: You must specify --version <version>, --auto, --detect, or --linters."
  show_help
  exit 1
fi

# ----- LOG REDIRECTION (preserve clean JSON on stdout for --detect json) -----
if [ "${HAS_LOG}" == "true" ]; then
  # Ensure the directory exists
  LOG_DIR=$(dirname "${LOG_FILE}")
  if [ ! -d "${LOG_DIR}" ]; then
    mkdir -p "${LOG_DIR}" || {
      echo "ERROR: Failed to create log directory: ${LOG_DIR}"
      exit 1
    }
  fi
  if [ "${HAS_DETECT}" == "true" ] && [ "${DETECT_FORMAT}" == "json" ]; then
    exec 2>>"${LOG_FILE}" || {
      echo "ERROR: Failed to redirect stderr to log file: ${LOG_FILE}"
      exit 1
    }
  else
    exec >>"${LOG_FILE}" 2>&1 || {
      echo "ERROR: Failed to redirect output to log file: ${LOG_FILE}"
      exit 1
    }
  fi
fi

# Execute detection routine if requested and terminate cleanly
if [ "${HAS_DETECT}" == "true" ]; then
  RUSTC_PATH=$(command -v rustc 2>/dev/null || true)
  if [ -z "${RUSTC_PATH}" ] && [ -x "${RUSTC_BIN}" ]; then
    RUSTC_PATH="${RUSTC_BIN}"
  elif [ -z "${RUSTC_PATH}" ] && [ -x "${RUST_HOME}/bin/rustc" ]; then
    RUSTC_PATH="${RUST_HOME}/bin/rustc"
  fi

  CARGO_PATH=$(command -v cargo 2>/dev/null || true)
  if [ -z "${CARGO_PATH}" ] && [ -n "${RUSTC_PATH}" ]; then
    CARGO_DIR=$(dirname "${RUSTC_PATH}")
    [ -x "${CARGO_DIR}/cargo" ] && CARGO_PATH="${CARGO_DIR}/cargo"
  fi

  rust_run_detect "${DETECT_FORMAT}" \
    "RUST INSTALLATION DETECTION REPORT" \
    "${RUSTC_PATH}" \
    "${CARGO_PATH}" \
    "" \
    "${RUST_LOCAL}:${RUST_HOME}/bin" \
    "false" \
    "false" \
    "" \
    "false" \
    "warning"
  exit 0
fi

# ----- STANDALONE LINTERS MODE SHORT-CIRCUIT -----
# If --linters is the only operational flag, skip version detection and the
# full install pipeline entirely. installLinters() is called after its
# function definition further below, and the script exits.
if [ "${HAS_LINTERS}" == "true" ] && [ "${HAS_VERSION}" == "false" ] && [ "${HAS_AUTO}" == "false" ]; then
  STANDALONE_LINTERS="true"
else
  STANDALONE_LINTERS="false"
fi

# Set the upgrade mode based on verified arguments
if [ "${STANDALONE_LINTERS}" == "false" ]; then
  if [ "${HAS_VERSION}" == "true" ]; then
    UPGRADE_MODE="VERSION"
  else
    UPGRADE_MODE="AUTO"
  fi
fi

# ----- GET LOCAL RUSTC VERSION -----
if [ "${STANDALONE_LINTERS}" == "false" ]; then
  if [ "${INSTALL_MODE}" == "LOCAL" ] && [ -x "${RUST_HOME}/bin/rustc" ]; then
    LOCAL_VERSION=$(rust_get_local_version "${RUST_HOME}/bin/rustc")
  else
    LOCAL_VERSION=$(rust_get_local_version "${RUSTC_BIN}")
  fi
fi

# ----- VERSION DETECTION / RESOLUTION -----
if [ "${STANDALONE_LINTERS}" == "false" ] && [ "${UPGRADE_MODE}" == "AUTO" ]; then
  echo -e "\n>> Auto-detecting latest stable Rust version..."
  RUST_VERSION=$(rust_resolve_latest_stable) || exit 1
fi

# ----- COMPARE AND VALIDATE VERSIONS -----
if [ "${STANDALONE_LINTERS}" == "false" ]; then
  if [ "${LOCAL_VERSION}" == "${RUST_VERSION}" ]; then
    if [ "${FORCE_INSTALL}" == "true" ]; then
      echo "Rust version ${RUST_VERSION} is already installed, but --force was specified. Proceeding with installation..."
    else
      echo "Rust is up to date (Version: ${LOCAL_VERSION}). No download/upgrade needed."
      echo "Use --force to force reinstall."
      exit 0
    fi
  else
    echo -e "\n>> Rust version mismatch detected. Proceeding with install/upgrade..."
    echo "Local Version:  ${LOCAL_VERSION}"
    echo "Target Version: ${RUST_VERSION}"
    echo "----------------------------------------"
  fi
fi

# Ensure version variable is not blank (only relevant for install modes)
if [ "${STANDALONE_LINTERS}" == "false" ] && [ -z "${RUST_VERSION}" ]; then
  echo -e "\n*** ERROR01: Rust version must be specified or auto-detected."
  exit 1
fi

# Name and archive variables (only populated for install modes)
if [ "${STANDALONE_LINTERS}" == "false" ]; then
  # Name and archive variables for the main Linux Rust package
  RUST_INSTALL_BASE="rust-${RUST_VERSION}-${RUST_ARCH}-unknown-linux-gnu"
  RUST_INSTALL_ARCH="${RUST_INSTALL_BASE}.tar.xz"

  # Name and archive variables for the Windows GNU target standard library package
  RUST_STD_WIN_BASE="rust-std-${RUST_VERSION}-${RUST_ARCH}-pc-windows-gnu"
  RUST_STD_WIN_ARCH="${RUST_STD_WIN_BASE}.tar.xz"

  # Name and archive variables for the Linux Musl target standard library package
  RUST_STD_MUSL_BASE="rust-std-${RUST_VERSION}-${RUST_ARCH}-unknown-linux-musl"
  RUST_STD_MUSL_ARCH="${RUST_STD_MUSL_BASE}.tar.xz"

  # Populate absolute paths for the cleanup trap
  ABS_RUST_INSTALL_ARCH="${INSTALL_BASE}/${RUST_INSTALL_ARCH}"
  ABS_RUST_STD_WIN_ARCH="${INSTALL_BASE}/${RUST_STD_WIN_ARCH}"
  ABS_RUST_STD_MUSL_ARCH="${INSTALL_BASE}/${RUST_STD_MUSL_ARCH}"
  ABS_RUST_INSTALL_BASE="${INSTALL_BASE}/${RUST_INSTALL_BASE}"
  ABS_RUST_STD_WIN_BASE="${INSTALL_BASE}/${RUST_STD_WIN_BASE}"
  ABS_RUST_STD_MUSL_BASE="${INSTALL_BASE}/${RUST_STD_MUSL_BASE}"
fi

# -----------------------------------------------------------------------------
#  Function: installLinters
#  Description:
#    Installs Rust code quality toolchain components (clippy, rustfmt) and
#    third-party cargo tools across four categories:
#      Security   : cargo-audit, cargo-deny
#      Analysis   : cargo-geiger, cargo-machete, cargo-semver-checks, cargo-udeps*
#      Coverage   : cargo-tarpaulin
#      Testing    : cargo-nextest
#      Performance: cargo-bloat, cargo-outdated
#      C-ABI build: cargo-c (cargo-capi, cargo-cbuild, cargo-cinstall, cargo-ctest)
#      FFI bindgen: bindgen-cli (bindgen)
#      Build cache: sccache
#    (* cargo-udeps is built and run on stable with RUSTC_BOOTSTRAP=1.)
#    Compilation failures are fatal (exit 16).
# -----------------------------------------------------------------------------
function installLinters() {
  # Resolve the cargo binary based on install mode
  local CARGO_BIN
  if [ "${INSTALL_MODE}" == "LOCAL" ]; then
    CARGO_BIN="${RUST_HOME}/bin/cargo"
  else
    CARGO_BIN="${RUST_LOCAL}/cargo"
  fi

  if ! [ -x "${CARGO_BIN}" ]; then
    echo "*** ERROR: cargo not found at [${CARGO_BIN}]. Cannot install linters." >&2
    return 1
  fi

  # Prepend cargo bin directory to PATH to ensure cargo can locate rustc
  local BIN_DIR
  BIN_DIR=$(dirname "${CARGO_BIN}")
  # shellcheck disable=SC2031
  PATH="${BIN_DIR}:${PATH}"
  export PATH
  export RUSTC="${BIN_DIR}/rustc"

  # Set CARGO_HOME to a persistent override if provided, otherwise a temporary directory
  local TEMP_CARGO_HOME=""
  if [ -n "${RUST_CARGO_CACHE_DIR:-}" ]; then
    echo "   [!] NOTE: Using shared RUST_CARGO_CACHE_DIR [${RUST_CARGO_CACHE_DIR}] as root; files created there may be root-owned." >&2
    mkdir -p "${RUST_CARGO_CACHE_DIR}"
    export CARGO_HOME="${RUST_CARGO_CACHE_DIR}"
  else
    local TEMP_PARENT_DIR
    if [ -d "${INSTALL_BASE}" ]; then
      TEMP_PARENT_DIR="${INSTALL_BASE}"
    else
      TEMP_PARENT_DIR="${SYS_TMP_DIR}"
    fi
    TEMP_CARGO_HOME=$(mktemp -d -p "${TEMP_PARENT_DIR}" cargo-linters-XXXXXX)
    export CARGO_HOME="${TEMP_CARGO_HOME}"
    ABS_TEMP_CARGO_HOME="${TEMP_CARGO_HOME}"
  fi

  # Determine system-wide installation root for cargo packages
  local INSTALL_ROOT
  if [ "${INSTALL_MODE}" == "LOCAL" ]; then
    INSTALL_ROOT="${RUST_HOME}"
  else
    INSTALL_ROOT=$(dirname "${RUST_LOCAL}") # Resolves to /usr/local
  fi

  if [ -n "${LINTERS_ARCHIVE}" ]; then
    if [ ! -f "${LINTERS_ARCHIVE}" ]; then
      echo -e "\n*** ERROR10: Archive file [${LINTERS_ARCHIVE}] does not exist."
      exit 10
    fi
    echo -e "\n>> 5- Extracting precompiled linter binaries from archive [${LINTERS_ARCHIVE}]"
    echo "   target root: ${INSTALL_ROOT}"
    echo "-------------------------------------------------------------"

    if extract_verified_tar_xz "${LINTERS_ARCHIVE}" "${INSTALL_ROOT}" "${XZ_OPTS}"; then
      echo "      OK"
    else
      echo -e "\n*** ERROR12: Failed to validate or extract linter archive [${LINTERS_ARCHIVE}] to [${INSTALL_ROOT}]."
      exit 12
    fi

    # Clean up the unused temporary CARGO_HOME directory
    if [ -n "${TEMP_CARGO_HOME}" ] && [ -d "${TEMP_CARGO_HOME}" ]; then
      safe_rm_rf "${TEMP_CARGO_HOME}"
      ABS_TEMP_CARGO_HOME=""
    fi
  else
    echo -e "\n>> 5- Installing Rust code quality tools [--linters]"
    echo "   cargo: ${CARGO_BIN}"
    echo "   root:  ${INSTALL_ROOT}"
    echo "-------------------------------------------------------------"

    # ---- Verify system dependencies for compilation ----
    echo -e "\n>> Verifying system dependencies for linter compilation..."

    # 1. Resolve and validate C compiler (honoring CC and target-scoped CC_* vars)
    local TARGET_CC="${CC:-}"
    if [ -z "${TARGET_CC}" ]; then
      local TARGET_LOWER="${RUST_ARCH}_unknown_linux_gnu"
      local TARGET_UPPER
      TARGET_UPPER=$(echo "${TARGET_LOWER}" | tr '[:lower:]' '[:upper:]' | tr '-' '_')
      TARGET_LOWER=$(echo "${TARGET_LOWER}" | tr '-' '_')
      local TARGET_CC_VAR_LOWER="CC_${TARGET_LOWER}"
      local TARGET_CC_VAR_UPPER="CC_${TARGET_UPPER}"
      TARGET_CC="${!TARGET_CC_VAR_LOWER:-${!TARGET_CC_VAR_UPPER:-}}"
    fi
    if [ -z "${TARGET_CC}" ]; then
      if command -v gcc &>/dev/null; then
        TARGET_CC="gcc"
      elif command -v clang &>/dev/null; then
        TARGET_CC="clang"
      fi
    fi
    if [ -z "${TARGET_CC}" ] || ! command -v "${TARGET_CC}" &>/dev/null; then
      echo -e "\n*** ERROR14: C compiler (gcc/clang) is not installed, or resolved CC=[${TARGET_CC}] is invalid."
      if [ "${OS_DISTRIB}" == "el" ]; then
        echo "    Please install gcc via: sudo dnf groupinstall \"Development Tools\""
      else
        echo "    Please install gcc via: sudo apt-get install build-essential"
      fi
      exit 14
    fi

    # 2. Check for pkg-config
    if ! command -v pkg-config &>/dev/null; then
      echo -e "\n*** ERROR15: pkg-config is not installed."
      if [ "${OS_DISTRIB}" == "el" ]; then
        echo "    Please install it via: sudo dnf install pkgconf"
      else
        echo "    Please install it via: sudo apt-get install pkg-config"
      fi
      exit 15
    fi

    # 3. Check for OpenSSL development headers
    local HAS_OPENSSL="false"
    if pkg-config --exists openssl; then
      HAS_OPENSSL="true"
    elif [ -f "/usr/include/openssl/ssl.h" ]; then
      HAS_OPENSSL="true"
    fi

    if [ "${HAS_OPENSSL}" == "false" ]; then
      echo -e "\n*** ERROR13: OpenSSL development packages are missing."
      if [ "${OS_DISTRIB}" == "el" ]; then
        echo "    Please install it via: sudo dnf install openssl-devel"
      else
        echo "    Please install it via: sudo apt-get install libssl-dev"
      fi
      exit 13
    fi

    # 4. Warn if zlib or libcurl headers needed by cargo-c/libgit2 are missing
    if ! pkg-config --exists zlib && [ ! -f "/usr/include/zlib.h" ]; then
      echo "   [!] WARNING: zlib development headers not found (cargo-c may require zlib-devel / zlib1g-dev)." >&2
    fi
    if ! pkg-config --exists libcurl && [ ! -f "/usr/include/curl/curl.h" ]; then
      echo "   [!] WARNING: libcurl development headers not found (cargo-c may require libcurl-devel / libcurl4-openssl-dev)." >&2
    fi

    echo "   C compiler:      OK (${TARGET_CC})"
    echo "   pkg-config:      OK"
    echo "   OpenSSL headers: OK"

    # ---- Toolchain components (shipped with Rust, added via rustup component) ----
    # On non-rustup installs the components directory may already include them;
    # attempt to add via rustup if present, otherwise skip gracefully.
    local RUSTUP_BIN
    RUSTUP_BIN=$(command -v rustup 2>/dev/null || true)

    local COMPONENTS=("clippy" "rustfmt" "rust-analyzer")
    for comp in "${COMPONENTS[@]}"; do
      echo -e "\n  [+] Component: ${comp}"

      # Check if the component binary is already present in the toolchain bin directory
      local is_installed="false"
      if [ "${comp}" == "clippy" ]; then
        if [ -x "${BIN_DIR}/cargo-clippy" ] || [ -x "${BIN_DIR}/clippy-driver" ]; then
          is_installed="true"
        fi
      elif [ "${comp}" == "rustfmt" ]; then
        if [ -x "${BIN_DIR}/rustfmt" ] || [ -x "${BIN_DIR}/cargo-fmt" ]; then
          is_installed="true"
        fi
      elif [ "${comp}" == "rust-analyzer" ]; then
        if [ -x "${BIN_DIR}/rust-analyzer" ]; then
          is_installed="true"
        fi
      fi

      if [ "${is_installed}" == "true" ]; then
        echo "      OK (already present in sysroot)"
      elif [ -n "${RUSTUP_BIN}" ]; then
        "${RUSTUP_BIN}" component add "${comp}" && echo "      OK" || echo "      WARNING: failed to add component [${comp}]"
      else
        echo "      WARNING: component [${comp}] not found in sysroot, and rustup is not available to install it."
      fi
    done

    # ---- Third-party cargo tools (derived from GLOBAL_CARGO_TOOLS) ----
    local force_rebuild_linters="false"
    # If not in standalone mode and the compiler was upgraded, force rebuild all linters
    if [ "${STANDALONE_LINTERS}" == "false" ] && [ "${LOCAL_VERSION}" != "${RUST_VERSION}" ]; then
      if [ "${LOCAL_VERSION}" == "0.0.0" ]; then
        echo -e "\n>> Fresh Rust ${RUST_VERSION} installation detected; installing all linters..."
      else
        echo -e "\n>> Rust toolchain upgraded from ${LOCAL_VERSION} to ${RUST_VERSION}."
        echo "   Forcing linter rebuilds to compile against the new compiler..."
      fi
      force_rebuild_linters="true"
    fi

    if [ "${FORCE_INSTALL}" == "true" ]; then
      force_rebuild_linters="true"
    fi

    local failed_tools=()
    local locked_fallback_dir=""
    locked_fallback_dir=$(mktemp -d -p "${SYS_TMP_DIR}" rust-locked-fallback-XXXXXX)
    ABS_LOCKED_FALLBACK_DIR="${locked_fallback_dir}"
    export RUST_LOCKED_FALLBACK_DIR="${locked_fallback_dir}"
    local crate_tmp_parent="${SYS_TMP_DIR}"
    [ -d "${INSTALL_BASE}" ] && crate_tmp_parent="${INSTALL_BASE}"
    local crate_work_root=""
    crate_work_root=$(mktemp -d -p "${crate_tmp_parent}" rc-XXXXXX)
    ABS_CRATE_WORK_ROOT="${crate_work_root}"
    export RUST_CRATE_WORK_ROOT="${crate_work_root}"
    local fb_log_dir="/var/log/rust_upgrade"
    rust_configure_sccache_env "${INSTALL_ROOT}/bin:${RUST_LOCAL}" "/var/cache/rust"
    local crate_name
    for crate_name in "${GLOBAL_CARGO_TOOLS[@]}"; do
      if [ "${force_rebuild_linters}" == "true" ]; then
        echo -e "\n  [+] cargo install ${crate_name} (forced rebuild)"
      elif [ "${RUST_CARGO_LOCKED:-false}" == "true" ]; then
        echo -e "\n  [+] cargo install ${crate_name} (conditional update)"
      else
        echo -e "\n  [+] cargo install ${crate_name} (refresh deps + rebuild)"
      fi

      local tool_log="${crate_work_root}/${crate_name}.log"
      if ! rust_install_tool_logged "${CARGO_BIN}" "${INSTALL_ROOT}" "${crate_name}" "${force_rebuild_linters}" "" \
        "${tool_log}" "${locked_fallback_dir}" "${fb_log_dir}" "false"; then
        echo "      ERROR: failed to install [${crate_name}]" >&2
        failed_tools+=("${crate_name}")
      fi
    done

    rust_stop_sccache_server
    rust_report_locked_fallbacks "${locked_fallback_dir}"
    unset RUST_LOCKED_FALLBACK_DIR
    safe_rm_rf "${locked_fallback_dir}"
    ABS_LOCKED_FALLBACK_DIR=""
    unset RUST_CRATE_WORK_ROOT
    safe_rm_rf "${crate_work_root}"
    ABS_CRATE_WORK_ROOT=""

    if [ "${#failed_tools[@]}" -gt 0 ]; then
      echo -e "\n*** ERROR16: Failed to compile or install one or more tools: ${failed_tools[*]}" >&2
      exit 16
    fi
  fi

  # For LOCAL mode, generate symlinks to /usr/local/bin and restore permissions
  if [ "${INSTALL_MODE}" == "LOCAL" ]; then
    echo -e "\n>> Generating symlinks for local mode tools in [${RUST_LOCAL}]"
    pushd "${RUST_LOCAL}" &>/dev/null || exit 1
    for b in "${RUST_HOME}"/bin/*; do
      if [ -e "$b" ] || [ -L "$b" ]; then
        ln -sfv "$b" .
      fi
    done
    popd &>/dev/null || exit 1
    chown -R "${RUST_PERMS}" "${RUST_HOME}"
  fi

  # ---- Generate Package Archive (Optional) ----
  if [ "${HAS_PACKAGE_CITOOLS}" == "true" ]; then
    local RUST_VER_VAL="${RUST_VERSION}"
    if [ -z "${RUST_VER_VAL}" ]; then
      if [ -x "${BIN_DIR}/rustc" ]; then
        RUST_VER_VAL=$("${BIN_DIR}/rustc" --version | cut -d' ' -f2)
      elif [ -x "${RUSTC_BIN}" ]; then
        RUST_VER_VAL=$("${RUSTC_BIN}" --version | cut -d' ' -f2)
      else
        RUST_VER_VAL="0.0.0"
      fi
    fi

    local DATE_STR
    DATE_STR=$(date +%Y%m%d)
    local DEFAULT_NAME="rust-linters-${RUST_VER_VAL}-${DATE_STR}-${OS_DISTRIB}${OS_ID}-${RUST_ARCH}.tar.xz"

    local ARCHIVE_PATH
    if [ -n "${PACKAGE_CITOOLS_NAME}" ]; then
      if [[ "${PACKAGE_CITOOLS_NAME}" =~ (^|[\\/])\.\.($|[\\/]) ]]; then
        echo -e "\n*** ERROR17: Refusing package path containing '..': [${PACKAGE_CITOOLS_NAME}]" >&2
        exit 17
      fi
      if [[ "${PACKAGE_CITOOLS_NAME}" == */* ]]; then
        ARCHIVE_PATH="${PACKAGE_CITOOLS_NAME}"
      else
        ARCHIVE_PATH="${TARGET_PATH}/${PACKAGE_CITOOLS_NAME}"
      fi
    else
      ARCHIVE_PATH="${TARGET_PATH}/${DEFAULT_NAME}"
    fi

    echo -e "\n>> 6- Packaging linter binaries to archive [${ARCHIVE_PATH}]"

    local RETVAL=0
    rust_package_citools "${INSTALL_ROOT}" "${ARCHIVE_PATH}" "" "${XZ_OPTS}" || RETVAL=$?
    if [ "${RETVAL}" -eq 0 ]; then
      echo "      OK"
    else
      echo "*** ERROR18: Packaging failed with exit code [${RETVAL}]" >&2
      exit 18
    fi
  fi

  # Clean up temporary CARGO_HOME directory
  if [ -n "${TEMP_CARGO_HOME}" ] && [ -d "${TEMP_CARGO_HOME}" ]; then
    safe_rm_rf "${TEMP_CARGO_HOME}"
    ABS_TEMP_CARGO_HOME=""
  fi

  echo -e "\n-------------------------------------------------------------"
  echo "   Linter installation complete."
}

# -----------------------------------------------------------------------------
#  Function: execInstall
#  Description:
#    Takes an extracted Rust package directory, sets ownership to root, and
#    runs the official Rust vendor-provided install.sh script with parameters
#    corresponding to the installation mode.
# -----------------------------------------------------------------------------
function execInstall() {
  if [ ! -f "$1/install.sh" ]; then
    echo "*** ERROR07: Vendor install script missing [$1/install.sh]" >&2
    exit 7
  fi

  # Set target folder permissions to root before executing installation
  chown -R root:root "$1"
  pushd "$1" &>/dev/null || exit 1

  echo -e "\n>> 2- Installing Rust version [${RUST_VERSION} -> $1]"

  local install_args=()
  if [ "${INSTALL_MODE}" == "LOCAL" ]; then
    install_args+=("--destdir=${RUST_HOME}" "--prefix=/")
  fi

  if [ "${HAS_CORE_COMPONENTS}" == "true" ]; then
    local WITHOUT_COMPONENTS=()
    if [ -f "components" ]; then
      for skip_c in "${OPTIONAL_COMPONENTS[@]}"; do
        if grep -qFx "${skip_c}" components; then
          WITHOUT_COMPONENTS+=("${skip_c}")
        fi
      done
    fi

    if [ "${#WITHOUT_COMPONENTS[@]}" -gt 0 ]; then
      local joined
      joined=$(
        IFS=,
        echo "${WITHOUT_COMPONENTS[*]}"
      )
      install_args+=("--without=${joined}")
    fi
  fi

  local RETVAL=0
  ./install.sh "${install_args[@]}" || RETVAL=$?

  if [ "${INSTALL_MODE}" == "LOCAL" ] && [ "${RETVAL}" -eq 0 ]; then
    chown -R "${RUST_PERMS}" "${RUST_HOME}"
  fi

  popd &>/dev/null || exit 1

  # Verify if vendor install script succeeded
  if [ "${RETVAL}" -ne 0 ]; then
    echo "*** ERROR07: Rust installation failed [$1]" >&2
    exit 7
  fi
}

# ----- STANDALONE LINTERS MODE -----
# If --linters was the only operational flag (no --version or --auto), skip
# the download/install pipeline and apply linters to the existing installation.
if [ "${HAS_LINTERS}" == "true" ] && [ "${HAS_VERSION}" == "false" ] && [ "${HAS_AUTO}" == "false" ]; then
  installLinters
  exit 0
fi

# ----- DOWNLOAD -----
if [ -d "${INSTALL_BASE}" ]; then
  cd "${INSTALL_BASE}" || exit 1

  # Pre-flight check: require 1GB for toolchain-only, 6GB when compiling linters (incl. cargo-c)
  required_kb=1048576
  required_label="1GB"
  if [ "${HAS_LINTERS}" == "true" ] && [ -z "${LINTERS_ARCHIVE}" ]; then
    required_kb=6291456
    required_label="6GB"
  fi
  if command -v df &>/dev/null && command -v awk &>/dev/null; then
    FREE_KB=$(df -P "${INSTALL_BASE}" | tail -1 | awk '{print $4}')
    if [[ "${FREE_KB}" =~ ^[0-9]+$ ]] && [ "${FREE_KB}" -lt "${required_kb}" ]; then
      echo -e "\n*** ERROR08: Insufficient disk space on ${INSTALL_BASE}. At least ${required_label} of free space is required (found $((FREE_KB / 1024))MB)."
      exit 8
    fi
  fi

  echo -e "\n>> 0- Downloading Rust archives (SHA-256 verified): ${RUST_INSTALL_ARCH}, ${RUST_STD_WIN_ARCH}, ${RUST_STD_MUSL_ARCH}"

  safe_rm_rf "${RUST_INSTALL_BASE}"
  safe_rm_rf "${RUST_STD_WIN_BASE}"
  safe_rm_rf "${RUST_STD_MUSL_BASE}"

  for a in "${RUST_INSTALL_ARCH}" "${RUST_STD_WIN_ARCH}" "${RUST_STD_MUSL_ARCH}"; do
    if ! rust_download_dist_archive "${a}" "${INSTALL_BASE}" "true"; then
      echo -e "\n*** ERROR04: Failed to download or verify [${a}]." >&2
      exit 4
    fi
  done
else
  echo -e "\nERROR03: Invalid base installation folder [${INSTALL_BASE}]"
  exit 3
fi

# ----- EXTRACTION -----
echo -e "\n>> 1- Extracting Rust archive: ${RUST_INSTALL_ARCH}, ${RUST_STD_WIN_ARCH}, ${RUST_STD_MUSL_ARCH}"
for a in "${RUST_INSTALL_ARCH}" "${RUST_STD_WIN_ARCH}" "${RUST_STD_MUSL_ARCH}"; do
  if ! tar -I "${XZ_OPTS}" -xf "$a"; then
    echo "*** ERROR05: Rust archive [$a] extraction failed"
    exit 5
  fi
done

# Confirm the directories extracted successfully
if ! [ -d "${RUST_INSTALL_BASE}" ] || ! [ -d "${RUST_STD_WIN_BASE}" ] || ! [ -d "${RUST_STD_MUSL_BASE}" ]; then
  echo "*** ERROR06: Base Rust install folder [${RUST_INSTALL_BASE}], [${RUST_STD_WIN_BASE}], or [${RUST_STD_MUSL_BASE}] is missing or invalid."
  exit 6
fi

# ----- BACKUP / UNINSTALL PREVIOUS VERSION (IF PRESENT) -----
# In LOCAL mode, move the existing prefix aside so cleanup() restores it on install failure.
if [ "${INSTALL_MODE}" == "SYSTEM" ]; then
  if [ -x "/usr/local/lib/rustlib/uninstall.sh" ]; then
    echo -e "\n>> Uninstalling existing global Rust installation..."
    /usr/local/lib/rustlib/uninstall.sh
  fi
else
  if [ -d "${RUST_HOME}" ]; then
    LOCAL_BACKUP_DIR="${RUST_HOME}.bak.$$"
    LOCAL_BACKUP_ACTIVE="true"
    echo -e "\n>> Backing up existing local Rust installation to [${LOCAL_BACKUP_DIR}]..."
    mv "${RUST_HOME}" "${LOCAL_BACKUP_DIR}"
  fi
fi

# ----- INSTALLATION EXECUTION -----
# Run installer for main compiler toolchain
execInstall "${RUST_INSTALL_BASE}"
# Run installer for windows GNU target standard library
execInstall "${RUST_STD_WIN_BASE}"
# Run installer for linux musl target standard library
execInstall "${RUST_STD_MUSL_BASE}"

# All installs succeeded; disarm rollback and drop LOCAL backup if created
LOCAL_BACKUP_ACTIVE="false"
if [ -n "${LOCAL_BACKUP_DIR}" ] && [ -d "${LOCAL_BACKUP_DIR}" ]; then
  safe_rm_rf "${LOCAL_BACKUP_DIR}"
  LOCAL_BACKUP_DIR=""
fi

# ----- SYMLINKS GENERATION (LOCAL MODE ONLY) -----
if [ "${INSTALL_MODE}" == "LOCAL" ]; then
  echo -e ">> 3- ${INSTALL_MODE} mode: Generating symlinks [${RUST_LOCAL}]"
  pushd "${RUST_LOCAL}" &>/dev/null || exit 1
  # Prune any dangling symlinks pointing into the previous RUST_HOME/bin
  for link in *; do
    if [ -L "${link}" ] && [ ! -e "${link}" ]; then
      link_target=$(readlink "${link}" 2>/dev/null || true)
      if [[ "${link_target}" == "${RUST_HOME}/bin/"* ]]; then
        rm -f -- "${RUST_LOCAL}/${link}"
      fi
    fi
  done
  for b in "${RUST_HOME}"/bin/*; do
    if [ -e "$b" ] || [ -L "$b" ]; then
      ln -sfv "$b" .
    fi
  done
  popd &>/dev/null || exit 1
else
  echo -e ">> 3- ${INSTALL_MODE} mode: Rust binaries are installed in [${RUST_LOCAL}]"
fi

# ----- PURGE & CLEANUP -----
echo -e "\n>> 4- Purging Rust archives [${RUST_INSTALL_ARCH}, ${RUST_STD_WIN_ARCH}, ${RUST_STD_MUSL_ARCH}]"
echo "        and base folders [${RUST_INSTALL_BASE}, ${RUST_STD_WIN_BASE}, ${RUST_STD_MUSL_BASE}]"
safe_rm_f "${RUST_INSTALL_ARCH}"
safe_rm_f "${RUST_STD_WIN_ARCH}"
safe_rm_f "${RUST_STD_MUSL_ARCH}"
safe_rm_rf "${RUST_INSTALL_BASE}"
safe_rm_rf "${RUST_STD_WIN_BASE}"
safe_rm_rf "${RUST_STD_MUSL_BASE}"
ABS_RUST_INSTALL_ARCH=""
ABS_RUST_STD_WIN_ARCH=""
ABS_RUST_STD_MUSL_ARCH=""
ABS_RUST_INSTALL_BASE=""
ABS_RUST_STD_WIN_BASE=""
ABS_RUST_STD_MUSL_BASE=""

# ----- VERIFICATION -----
echo -e "\nRust installation was successful: $("${RUSTC_BIN}" --version)\n"
echo -e "Supported targets:"
"${RUSTC_BIN}" --print target-list | grep -E "${RUST_ARCH}-(unknown-linux-(gnu|musl)|pc-windows-gnu)"
echo ""

# ----- LINTER INSTALLATION (OPTIONAL) -----
if [ "${HAS_LINTERS}" == "true" ]; then
  installLinters
fi
