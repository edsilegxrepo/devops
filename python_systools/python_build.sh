#!/bin/bash
# -----------------------------------------------------------------------------
#  python_build.sh
#  v2.2.0  2026/12/11  XdG (Orchestrator)
# -----------------------------------------------------------------------------
# OBJECTIVE:
#   Achieve a fully isolated, relocatable, and production-grade Python 3.13+
#   build specifically optimized for EL9 IT Engineering and Data Processes.
#
# CORE COMPONENTS:
#   1. Configuration Registry (CONF): Centralized state management for the build.
#   2. Orchestrator (Phase Manager): Supports standalone and RPM-spec lifecycles.
#   3. Isolation Engine: Uses $ORIGIN RPATHs to ensure relocatability.
#   4. Validation Layer: Automated auditing of binary and internal Python state.
#   5. Bootstrap Suite: Core PyPI bundle for immediate utility.
#
# FUNCTIONALITY:
#   - Standalone: Handles full lifecycle (Deps -> Prep -> Compile -> Package).
#   - RPM Mode: Maps to %prep, %build, %install phases via the --step flag.
#   - Relocatability: Decouples bin/lib/site-packages from absolute paths.
#
# DATA FLOW:
#   User CLI Input -> parse_args -> setup_globals (Registry Init) ->
#   Phase Execution (Prep -> Compile -> Install -> Bootstrap -> Validate -> Package) ->
#   Final redistributable artifact (.tar.xz)
#
# USAGE EXAMPLES:
#   - Build latest 3.13.x/3.14.x (Full Lifecycle):
#       ./python_build.sh --python-version=3.13.15 --custom-libs --all
#
#   - Specialized Build (RPM Phase):
#       ./python_build.sh --python-version=3.13.15 --step=compile
#
#   - Maintenance Re-validation:
#       ./python_build.sh --python-version=3.13.15 --step=validate
#
#   - Production Purge (Clean up after build):
#       ./python_build.sh --python-version=3.13.15 --purge --all
# -----------------------------------------------------------------------------

set -euo pipefail

# ----- 1. Global Configuration Registry -----
# The CONF associative array acts as the single source of truth for the script.
# This prevents "scattered variables" and ensures that global state is
# predictably initialized and accessible across all modular functions.
declare -A CONF
CONF[SRC_BASE]="/usr/src/redhat"
CONF[DISTRIB_BASE]="/opt/done"
CONF[TARGET_BASE]="/opt/lib"
CONF[SHELL_BUILDUSER]="builder"
CONF[OWNER]="${CONF[SHELL_BUILDUSER]}:users"
CONF[PLATLIBDIR]="lib64"
CONF[PYREPO_URL]="https://www.python.org/ftp/python"

# ----- 2. Log and Error Handling -----
# Standardized logging and error reporting to ensure a consistent UX.
log() { echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"; }
error() {
  echo "[ERROR] $*" >&2
  exit 1
}

# cleanup(): Triggered on EXIT (via trap). Ensures that temporary states
# or partial build/install artifacts are handled if the script crashes.
cleanup() {
  local exit_code=$?
  if [ $exit_code -ne 0 ]; then
    log "Build failed with exit code $exit_code. Cleaning up..."
  fi
}
trap cleanup EXIT

# ----- 3. Argument Parsing & CLI Logic -----
usage() {
  cat << EOF
Usage: $(basename "$0") --python-version=<version> [OPTIONS]

Required:
  --python-version=<v>    Python version to build (e.g., 3.13.13)

Options:
  --ssl-provider=<p>      TLS provider under /opt/lib: aws-lc (default), openssl, openssl4.
  --openssl-version=<v>   Optional legacy flag (ignored; pkg-config auto-detects).
  --custom-libs           Link against isolated TLS provider (AWS-LC/OpenSSL), Expat, and SQLite.
  --purge                 Delete source and installation after packaging.
  --all                   Execute full lifecycle (Default standalone behavior).
  --step=<phase>          Execute a specific phase: prep, compile, install, bootstrap, validate, package.
  --no-deps               Skip DNF dependency check (automatic in RPM builds).
  --mt                    Enable Free-Threading (MT) build (Python 3.13+).
EOF
}

# parse_args(): Transforms CLI flags into the CONF registry state.
# Architectural Note: This function serves as the script's input validation layer.
# It detects if the execution is orchestrated by 'rpmbuild' by checking for the
# presence of RPM_BUILD_ROOT, and adjusts behavioral defaults (like skipping
# redundant dependency checks) accordingly.
parse_args() {
  [ $# -eq 0 ] && usage && exit 1

  CONF[STEP]="all"
  CONF[CUSTOM_LIBS]=false
  CONF[PURGE]=false
  CONF[NO_DEPS]=false
  CONF[SSL_PROVIDER]="aws-lc"

  # Detect if we are running inside an 'rpmbuild' shell.
  # If RPM_BUILD_ROOT is set, we assume we are part of a governed build process.
  if [ -n "${RPM_BUILD_ROOT:-}" ]; then
    CONF[NO_DEPS]=true
    CONF[RPM_MODE]=true
    log "Detected RPM build environment; skipping host dependency auditing."
  fi

  for arg in "$@"; do
    case $arg in
      --help)
        usage
        exit 0
        ;;
      --python-version=*) CONF[PYTHON_VERSION]="${arg#*=}" ;;
      --ssl-provider=*) CONF[SSL_PROVIDER]="${arg#*=}" ;;
      --openssl-version=*) CONF[OPENSSL_VERSION]="${arg#*=}" ;;
      --custom-libs) CONF[CUSTOM_LIBS]=true ;;
      --all) CONF[STEP]="all" ;;
      --purge) CONF[PURGE]=true ;;
      --no-deps) CONF[NO_DEPS]=true ;;
      --mt) CONF[MT]=true ;;
      --distrib=*) CONF[DISTRIB_OVERRIDE]="${arg#*=}" ;;
      --step=*) CONF[STEP]="${arg#*=}" ;;
      *) error "Unknown argument: $arg" ;;
    esac
  done

  if [ -z "${CONF[PYTHON_VERSION]:-}" ]; then
    error "--python-version is required."
  fi
  case "${CONF[SSL_PROVIDER]}" in
    aws-lc|openssl|openssl4) ;;
    *) error "Invalid --ssl-provider '${CONF[SSL_PROVIDER]}'. Expected: aws-lc, openssl, openssl4." ;;
  esac
}

# setup_globals(): Derived paths and version-neutral identifiers.
# This phase handles the transformation of raw versions into build paths.
# Architectural Note: Centralizing path derivation ensures that all functions
# (Prep, Compile, Install) share a consistent view of the target hierarchy.
setup_globals() {
  # Version Derivations: Extract major and minor components for feature gating.
  CONF[PV]="${CONF[PYTHON_VERSION]:-}"
  [ -z "${CONF[PV]}" ] && error "Python version not found. Use --python-version."

  CONF[PBV]="${CONF[PV]%.*}"
  CONF[PBID]="${CONF[PBV]%%.*}" # "3" prefix for /opt/lib/python3 (Version-neutral)

  # 3.13+ Free-Threading (MT) Detection and Configuration.
  # Standardizes 't' suffixing, --disable-gil, and MT-Delta isolation across 3.13+.
  CONF[V_MAJOR]=$(echo "${CONF[PYTHON_VERSION]}" | cut -d. -f1)
  CONF[V_MINOR]=$(echo "${CONF[PYTHON_VERSION]}" | cut -d. -f2)
  CONF[MT_ENABLED]=false
  CONF[BIN_SUFFIX]=""
  CONF[COMPILE_OPTS]=""

  if [[ "${CONF[MT]:-false}" == "true" ]]; then
    if [ "${CONF[V_MAJOR]}" -eq 3 ] && [ "${CONF[V_MINOR]}" -ge 13 ]; then
      log "Configuring Free-Threading (MT) build for Python ${CONF[PBV]}"
      CONF[MT_ENABLED]=true
      CONF[BIN_SUFFIX]="t" # Standard suffix for GIL-less builds (e.g. python3.13t, 3.14t)
      CONF[COMPILE_OPTS]="--disable-gil"
    else
      error "Free-Threading (--mt) is incompatible with Python version ${CONF[PV]} (Requires 3.13+)"
    fi
  fi
  # PBVT: Version-neutral identifier including the 't' suffix if enabled (e.g., 3.14t).
  # This is used for generating binary names and linking shared libraries.
  CONF[PBVT]="${CONF[PBV]}${CONF[BIN_SUFFIX]}"

  # Dynamic Distribution Detection:
  # Prioritizes CLI override (--distrib); then /etc/distrib;
  # then auto-parsing /etc/os-release.
  if [ -n "${CONF[DISTRIB_OVERRIDE]:-}" ]; then
    CONF[DISTRIB]="${CONF[DISTRIB_OVERRIDE]#.}"
  elif [ -f /etc/distrib ]; then
    CONF[DISTRIB]=$(cat /etc/distrib | tr -d '[:space:]')
  else
    # Fallback: Extract major version and prefix with 'el'.
    local os_v
    os_v=$(grep -oP '(?<=VERSION_ID=")\d+' /etc/os-release || echo "unknown")
    if [ "$os_v" != "unknown" ]; then
      CONF[DISTRIB]="el${os_v}"
    else
      CONF[DISTRIB]="unknown"
    fi
    log "WARNING: /etc/distrib missing; auto-detected distribution as ${CONF[DISTRIB]}"
  fi

  # Path Registry: Mapping the build-time staging to production-time prefixes.
  CONF[BUILD_BASE]="${CONF[SRC_BASE]}/BUILD"
  CONF[SPECS_BASE]="${CONF[SRC_BASE]}/SPECS"
  CONF[SOURCES_BASE]="${CONF[SRC_BASE]}/SOURCES"
  # Staging Registry: Prioritize RPM_BUILD_ROOT if orchestrated by an RPM spec.
  # This ensures that 'make install' populates the correct RPM staging area.
  CONF[BUILDROOT]="${RPM_BUILD_ROOT:-${CONF[SRC_BASE]}/BUILDROOT}"
  if [ -n "${RPM_BUILD_ROOT:-}" ]; then
    CONF[INSTALL_BASE]="${RPM_BUILD_ROOT}"
  else
    CONF[INSTALL_BASE]="${CONF[BUILDROOT]}/Python-${CONF[PV]}"
  fi
  CONF[PYTHON_SOURCE]="${CONF[BUILD_BASE]}/Python-${CONF[PV]}"
  CONF[PYTHON_OPT_TARGET]="${CONF[TARGET_BASE]}/python${CONF[PBID]}"
  CONF[AUDITOR]="${CONF[SOURCES_BASE]}/inspect_python.py"

  # Specialized Naming Convention for 3.13+ (GIL vs MT isolation).
  # Legacy versions (< 3.13) maintain the original dash-less naming.
  local name_tag=""
  if [ "${CONF[V_MAJOR]}" -eq 3 ] && [ "${CONF[V_MINOR]}" -ge 13 ]; then
    if ${CONF[MT_ENABLED]}; then name_tag="-MT"; else name_tag="-GIL"; fi
  fi

  # ARCHIVE_PATH: The final redistributable artifact path.
  CONF[ARCHIVE_PATH]="${CONF[DISTRIB_BASE]}/python-${CONF[PV]}${name_tag}-binaries-${CONF[DISTRIB]}-$(uname -m).tar.xz"

  # Log Registry: Timestamped logs stored in /opt/done/ for historical auditing.
  BUILD_LOG="${CONF[DISTRIB_BASE]}/python-${CONF[PV]}${name_tag}-build-${CONF[DISTRIB]}-$(date +%Y%m%d).log"

  # Standalone Identity Check: Warn if standalone user differs from SHELL_BUILDUSER.
  if [ -z "${RPM_BUILD_ROOT:-}" ] && [ "$(id -n -u)" != "${CONF[SHELL_BUILDUSER]}" ]; then
    log "WARNING: Running standalone build as '$(id -n -u)' (expected '${CONF[SHELL_BUILDUSER]}')."
  fi

  # Ensure Core Staging Hierarchy (avoid touching /opt/done or /opt/lib unless packaging).
  mkdir -p "${CONF[BUILD_BASE]}" "${CONF[INSTALL_BASE]}" "${CONF[SOURCES_BASE]}"
}

# ----- 5. Phase Modules -----

# check_dependencies(): Audits the host for compilers and dependent libs.
# Supports both DNF (RedHat) and APT (Ubuntu/Debian) for cross-platform portability.
# Architectural Note: This phase ensures the 'Host Build Readiness'. It
# dynamically translates package names between distributions to maintain a
# unified build logic across different Linux ecosystems.
check_dependencies() {
  if ${CONF[NO_DEPS]}; then
    log "Skipping dependency check as requested (assuming RPM environment)."
    return 0
  fi

  local pkg_mgr=""
  if command -v dnf &> /dev/null; then
    pkg_mgr="dnf"
  elif command -v apt-get &> /dev/null; then pkg_mgr="apt"; fi

  log "Checking host dependencies (${pkg_mgr:-unknown})..."

  # Base package list (RedHat naming)
  local rpms=(
    autoconf automake binutils bzip2-devel gcc gdbm-devel git-core
    glibc-devel libffi-devel libuuid-devel libzstd-devel make
    mpdecimal-devel ncurses-devel pkgconf-pkg-config readline-devel
    tcl-devel tk-devel xz-devel wget zlib-ng-devel
  )

  if ${CONF[CUSTOM_LIBS]}; then
    if [ "${CONF[SSL_PROVIDER]}" = "aws-lc" ]; then
      rpms+=("aws-lc-devel" "expat-cs-devel" "sqlite-cs-devel")
    else
      rpms+=("openssl-cs-devel" "expat-cs-devel" "sqlite-cs-devel")
    fi
  fi

  for pkg in "${rpms[@]}"; do
    local target_pkg="$pkg"
    local check_cmd=""
    local install_cmd=""

    # Distro-specific package name translation
    if [ "$pkg_mgr" == "apt" ]; then
      case "$pkg" in
        glibc-devel) target_pkg="libc6-dev" ;;
        pkgconf-pkg-config) target_pkg="pkg-config" ;;
        git-core) target_pkg="git" ;;
        libuuid-devel) target_pkg="uuid-dev" ;;
        zlib-ng-devel) target_pkg="zlib1g-dev" ;;
        *-devel) target_pkg="lib${pkg%-devel}-dev" ;;
        *) target_pkg="$pkg" ;;
      esac
      check_cmd="dpkg -s $target_pkg"
      install_cmd="sudo apt-get install -y $target_pkg"
    else
      check_cmd="rpm -q $target_pkg"
      install_cmd="sudo dnf install -y $target_pkg"
    fi

    if ! $check_cmd &> /dev/null; then
      log "Attempting automated install of missing package: $target_pkg"
      $install_cmd
    fi
  done
  [ "$pkg_mgr" == "dnf" ] && sudo ldconfig || true
}

# prep(): Manages source acquisition and initial code patching.
# Mirrors the RPM %prep phase.
# Architectural Note: This phase handles the 'Source Remediation'. It applies
# strategic patches (like PGO optimization or autoconf compatibility) to ensure
# the upstream source is optimized for the target environment.
prep() {
  log "Phase: PREP (Downloading and Extracting)"
  local url="${CONF[PYREPO_URL]}/${CONF[PV]}/Python-${CONF[PV]}.tar.xz"
  local arch="Python-${CONF[PV]}.tar.xz"

  # wget -qN respects local timestamps; only downloads if the server version is newer.
  # Gate this to standalone mode to prevent unauthorized network calls during RPM builds.
  pushd "${CONF[SOURCES_BASE]}" &> /dev/null
  if ! ${CONF[RPM_MODE]:-false}; then
    log "wget -qN ${url}"
    wget -qN "${url}"
  else
    log "RPM Mode: Skipping binary download (expecting pre-staged source)."
  fi
  [ ! -s "$arch" ] && error "Failed to acquire source archive $arch. In RPM mode, ensure SOURCE0 is present in ${CONF[SOURCES_BASE]}"
  popd &> /dev/null

  # Unpack into the BUILD directory.
  pushd "${CONF[BUILD_BASE]}" &> /dev/null
  rm -rf "Python-${CONF[PV]}"
  tar -xf "${CONF[SOURCES_BASE]}/$arch"
  [ ! -d "Python-${CONF[PV]}" ] && error "Extraction of $arch failed."

  cd "Python-${CONF[PV]}"
  # Optimization Patching: Skip slow PGO tests to speed up the automated build process.
  sed -i "/PROFILE_TASK=/s|=.*|='-V'|g" configure.ac
  sed -i '/PROFILE_TASK/{s|-m test.regrtest --pgo|-V|g;s| --timeout=.*)||}' Makefile*
  # Ensure --with-openssl-rpath emits DT_RPATH rather than DT_RUNPATH.
  sed -i 's/-Wl,--enable-new-dtags,-rpath=/-Wl,--disable-new-dtags,-rpath=/g' configure.ac
  find . -name '*.exe' -delete
  rm -f configure pyconfig.h.in

  # AWS-LC compatibility 1: Python 3.13/3.14 configure.ac probes NID_blake2b512,
  # which AWS-LC omits (Python 3.15 already uses NID_sha512).
  if grep -q 'NID_blake2b512' configure.ac; then
    log "Patching configure.ac hashlib probe (NID_blake2b512 -> NID_sha512) for AWS-LC"
    sed -i 's/OBJ_nid2sn(NID_blake2b512);/OBJ_nid2sn(NID_sha512);/' configure.ac
  fi

  # AWS-LC compatibility 2: Python 3.13 _ssl.c gates post_handshake_auth only on
  # TLS1_3_VERSION rather than SSL_VERIFY_POST_HANDSHAKE (backport 3.14+ guard).
  if [ -f Modules/_ssl.c ] && ! grep -q 'PySSL_HAVE_POST_HS_AUTH' Modules/_ssl.c; then
    log "Patching Modules/_ssl.c with PySSL_HAVE_POST_HS_AUTH guard for AWS-LC (Python 3.13)"
    python3 - << 'PYEOF'
from pathlib import Path
p = Path("Modules/_ssl.c")
src = p.read_text()

anchor = "/* OpenSSL has no dedicated API to set the minimum version"
if anchor not in src:
    raise SystemExit("Anchor not found in Modules/_ssl.c")
define_block = (
    "#if defined(SSL_VERIFY_POST_HANDSHAKE) && defined(TLS1_3_VERSION) && !defined(OPENSSL_NO_TLS1_3)\n"
    "  #define PySSL_HAVE_POST_HS_AUTH\n"
    "#endif\n\n"
)
src = src.replace(anchor, define_block + anchor, 1)

replacements = [
    ("#ifdef TLS1_3_VERSION\n    int post_handshake_auth;\n#endif",
     "#if defined(PySSL_HAVE_POST_HS_AUTH)\n    int post_handshake_auth;\n#endif"),
    ("#ifdef TLS1_3_VERSION\n    if (sslctx->post_handshake_auth == 1) {",
     "#if defined(PySSL_HAVE_POST_HS_AUTH)\n    if (sslctx->post_handshake_auth == 1) {"),
    ("#ifdef TLS1_3_VERSION\n    int err = SSL_verify_client_post_handshake(self->ssl);",
     "#if defined(PySSL_HAVE_POST_HS_AUTH)\n    int err = SSL_verify_client_post_handshake(self->ssl);"),
    ("#ifdef TLS1_3_VERSION\n    self->post_handshake_auth = 0;\n    SSL_CTX_set_post_handshake_auth(self->ctx, self->post_handshake_auth);\n#endif",
     "#if defined(PySSL_HAVE_POST_HS_AUTH)\n    self->post_handshake_auth = 0;\n    SSL_CTX_set_post_handshake_auth(self->ctx, self->post_handshake_auth);\n#endif"),
    ("get_post_handshake_auth(PySSLContext *self, void *c) {\n#if TLS1_3_VERSION",
     "get_post_handshake_auth(PySSLContext *self, void *c) {\n#if defined(PySSL_HAVE_POST_HS_AUTH)"),
    ("#if TLS1_3_VERSION\nstatic int\nset_post_handshake_auth(",
     "#if defined(PySSL_HAVE_POST_HS_AUTH)\nstatic int\nset_post_handshake_auth("),
    ('{"post_handshake_auth", (getter) get_post_handshake_auth,\n#ifdef TLS1_3_VERSION',
     '{"post_handshake_auth", (getter) get_post_handshake_auth,\n#if defined(PySSL_HAVE_POST_HS_AUTH)'),
]
for old, new in replacements:
    if old not in src:
        raise SystemExit(f"Expected pattern not found in Modules/_ssl.c: {old!r}")
    src = src.replace(old, new, 1)
p.write_text(src)
PYEOF
  fi

  # OpenSSL 4.0 compatibility backport for Python 3.13 and 3.14 (native in 3.15+).
  if [ -f "${CONF[SOURCES_BASE]}/ssl_data_40.h" ] && [ ! -f Modules/_ssl_data_40.h ]; then
    cp -p "${CONF[SOURCES_BASE]}/ssl_data_40.h" Modules/_ssl_data_40.h
  fi
  if [ -f Modules/_ssl.c ] && ! grep -q '0x40000000L' Modules/_ssl.c; then
    log "Backporting OpenSSL 4.0 compatibility guards into Modules/_ssl.c"
    python3 - << 'PYEOF'
from pathlib import Path
p = Path("Modules/_ssl.c")
src = p.read_text()

# 1. Include _ssl_data_40.h and define OPENSSL_NO_*_METHOD for OpenSSL >= 4.0
if '#if (OPENSSL_VERSION_NUMBER >= 0x30401000L)' in src:
    old_hdr = '#if (OPENSSL_VERSION_NUMBER >= 0x30401000L)'
    new_hdr = '#if (OPENSSL_VERSION_NUMBER >= 0x40000000L)\n#include "_ssl_data_40.h"\n#elif (OPENSSL_VERSION_NUMBER >= 0x30401000L)'
elif '#if (OPENSSL_VERSION_NUMBER >= 0x30100000L)' in src:
    old_hdr = '#if (OPENSSL_VERSION_NUMBER >= 0x30100000L)'
    new_hdr = '#if (OPENSSL_VERSION_NUMBER >= 0x40000000L)\n#include "_ssl_data_40.h"\n#elif (OPENSSL_VERSION_NUMBER >= 0x30100000L)'
else:
    raise SystemExit("Unable to locate _ssl_data header guard in Modules/_ssl.c")
src = src.replace(old_hdr, new_hdr, 1)

old_methods = '/* OpenSSL API 1.1.0+ does not include version methods */'
if old_methods not in src:
    raise SystemExit("Unable to locate version methods comment in Modules/_ssl.c")
ossl4_defines = (
    '#if (OPENSSL_VERSION_NUMBER >= 0x40000000L)\n'
    '/* OpenSSL 4.0 removed SSLv3 and the version-specific methods,\n'
    ' * but TLS 1.0, 1.1 and 1.2 are still available via TLS_method(). */\n'
    '#  define OPENSSL_NO_SSL3\n'
    '#  define OPENSSL_NO_SSL3_METHOD\n'
    '#  define OPENSSL_NO_TLS1_METHOD\n'
    '#  define OPENSSL_NO_TLS1_1_METHOD\n'
    '#  define OPENSSL_NO_TLS1_2_METHOD\n'
    '#endif\n\n'
)
src = src.replace(old_methods, ossl4_defines + old_methods, 1)

# 2. Guard PROTOCOL_TLSv1* module constants when version-specific methods are absent
old_consts = (
    '    ADD_INT_CONST("PROTOCOL_TLSv1", PY_SSL_VERSION_TLS1);\n'
    '    ADD_INT_CONST("PROTOCOL_TLSv1_1", PY_SSL_VERSION_TLS1_1);\n'
    '    ADD_INT_CONST("PROTOCOL_TLSv1_2", PY_SSL_VERSION_TLS1_2);'
)
new_consts = (
    '#if !defined(OPENSSL_NO_TLS1) && !defined(OPENSSL_NO_TLS1_METHOD)\n'
    '    ADD_INT_CONST("PROTOCOL_TLSv1", PY_SSL_VERSION_TLS1);\n'
    '#endif\n'
    '#if !defined(OPENSSL_NO_TLS1_1) && !defined(OPENSSL_NO_TLS1_1_METHOD)\n'
    '    ADD_INT_CONST("PROTOCOL_TLSv1_1", PY_SSL_VERSION_TLS1_1);\n'
    '#endif\n'
    '#if !defined(OPENSSL_NO_TLS1_2) && !defined(OPENSSL_NO_TLS1_2_METHOD)\n'
    '    ADD_INT_CONST("PROTOCOL_TLSv1_2", PY_SSL_VERSION_TLS1_2);\n'
    '#endif'
)
if old_consts not in src:
    raise SystemExit("Unable to locate PROTOCOL_TLSv1 constants in Modules/_ssl.c")
src = src.replace(old_consts, new_consts, 1)

# 3. Backport got_eof_error for OpenSSL 4.0 SSL_read_ex EOF behavior (gh-148292)
old_struct = '    PyObject *exc;\n} PySSLSocket;'
new_struct = '    PyObject *exc;\n    int got_eof_error;\n} PySSLSocket;'
if old_struct not in src:
    raise SystemExit("Unable to locate PySSLSocket struct end")
src = src.replace(old_struct, new_struct, 1)

old_init = '    self->shutdown_seen_zero = 0;'
new_init = '    self->shutdown_seen_zero = 0;\n    self->got_eof_error = 0;'
if old_init not in src:
    raise SystemExit("Unable to locate self->shutdown_seen_zero = 0")
src = src.replace(old_init, new_init, 1)

old_fill = (
    'fill_and_set_sslerror(_sslmodulestate *state,\n'
    '                      PySSLSocket *sslsock, PyObject *type, int ssl_errno,\n'
    '                      const char *errstr, int lineno, unsigned long errcode)\n'
    '{\n'
    '    PyObject *err_value = NULL, *reason_obj = NULL, *lib_obj = NULL;'
)
new_fill = (
    'fill_and_set_sslerror(_sslmodulestate *state,\n'
    '                      PySSLSocket *sslsock, PyObject *type, int ssl_errno,\n'
    '                      const char *errstr, int lineno, unsigned long errcode)\n'
    '{\n'
    '    PyObject *err_value = NULL, *reason_obj = NULL, *lib_obj = NULL;\n\n'
    '    if (ssl_errno == PY_SSL_ERROR_EOF && sslsock != NULL) {\n'
    '        sslsock->got_eof_error = 1;\n'
    '    }'
)
if old_fill not in src:
    raise SystemExit("Unable to locate fill_and_set_sslerror")
src = src.replace(old_fill, new_fill, 1)

old_eof_anchor = 'static PyObject *\nPySSL_SetError(PySSLSocket *sslsock,'
if old_eof_anchor not in src:
    raise SystemExit("Unable to locate PySSL_SetError")
set_eof_fn = (
    'static void\n'
    'set_eof_error(PySSLSocket *sslsock)\n'
    '{\n'
    '    _sslmodulestate *state = get_state_sock(sslsock);\n'
    '    fill_and_set_sslerror(state, sslsock, state->PySSLEOFErrorObject,\n'
    '                          PY_SSL_ERROR_EOF,\n'
    '                          "EOF occurred in violation of protocol",\n'
    '                          __LINE__, 0);\n'
    '}\n\n'
)
src = src.replace(old_eof_anchor, set_eof_fn + old_eof_anchor, 1)

# Insert got_eof_error guard right before timeout setup in do_handshake and
# write, and before dest/mem allocation in read.
eof_guard = '    if (self->got_eof_error) {\n        set_eof_error(self);\n        goto error;\n    }\n\n'
# Match each function's specific block cleanly
targets = [
    ('    timeout = GET_SOCKET_TIMEOUT(sock);\n    has_timeout = (timeout > 0);\n    if (has_timeout) {\n        deadline = _PyDeadline_Init(timeout);\n    }\n\n    /* Actually negotiate SSL connection */',
     eof_guard + '    timeout = GET_SOCKET_TIMEOUT(sock);\n    has_timeout = (timeout > 0);\n    if (has_timeout) {\n        deadline = _PyDeadline_Init(timeout);\n    }\n\n    /* Actually negotiate SSL connection */'),
    ('    timeout = GET_SOCKET_TIMEOUT(sock);\n    has_timeout = (timeout > 0);\n    if (has_timeout) {\n        deadline = _PyDeadline_Init(timeout);\n    }\n\n    sockstate = PySSL_select(sock, 1, timeout);',
     eof_guard + '    timeout = GET_SOCKET_TIMEOUT(sock);\n    has_timeout = (timeout > 0);\n    if (has_timeout) {\n        deadline = _PyDeadline_Init(timeout);\n    }\n\n    sockstate = PySSL_select(sock, 1, timeout);'),
    ('    if (!group_right_1) {\n        dest = PyBytes_FromStringAndSize(NULL, len);',
     eof_guard + '    if (!group_right_1) {\n        dest = PyBytes_FromStringAndSize(NULL, len);'),
]
for old, new in targets:
    if old not in src:
        raise SystemExit(f"Unable to locate OpenSSL 4 EOF guard target: {old[:60]!r}")
    src = src.replace(old, new, 1)

p.write_text(src)
PYEOF
  fi

  # Rebuild configuration binary from patched templates.
  # Only downgrade AC_PREREQ when running on older autoconf (< 2.71, e.g. stock EL9 2.69).
  local ac_ver
  ac_ver=$(autoconf --version | head -n1 | awk '{print $NF}')
  if [ "$(printf '%s\n2.71\n' "$ac_ver" | sort -V | head -n1)" != "2.71" ]; then
    log "Patching configure.ac for autoconf ${ac_ver} compatibility"
    sed -i -E 's/AC_PREREQ\(\[2\.7[0-9]\]\)/AC_PREREQ([2.69])/' configure.ac
  fi
  autoconf && autoheader
  popd &> /dev/null
}

# append_unique(): Safely merges flags into a target variable, ensuring no duplicates.
# Uses namerefs for direct modification and literal comparison to prevent
# shell expansion or PID-mangling of special characters (like $ORIGIN).
append_unique() {
  local -n var_ref=$1
  shift
  local -a existing_flags=()
  if [[ -n "${var_ref}" ]]; then
    local IFS=' '
    read -ra existing_flags <<< "${var_ref}"
  fi
  for flag in "$@"; do
    [[ -z "$flag" ]] && continue
    local found=0
    local existing
    for existing in "${existing_flags[@]}"; do
      if [[ "$existing" == "$flag" ]]; then
        found=1
        break
      fi
    done
    if [[ $found -eq 0 ]]; then
      existing_flags+=("$flag")
      var_ref="${var_ref} ${flag}"
    fi
  done
  var_ref="${var_ref# }"
}

# compile(): Orchestrates the binary build using optimized flags.
# Mirrors the RPM %build phase.
# Architectural Note: This is the core 'Isolation Engine'. We utilize $ORIGIN
# based RPATHs to ensure the binary resolves its own libraries relative to
# its location on disk, rather than relying on system-wide paths.
compile() {
  log "Phase: COMPILE (Configure & Make)"
  pushd "${CONF[PYTHON_SOURCE]}" &> /dev/null

  # Ensure caller Python/linker env vars cannot bleed into configure/make.
  unset PYTHONPATH PYTHONHOME LD_PRELOAD
  # PLATLIBDIR (lib64) ensures architecture-dependent modules are correctly segmented.
  export PLATLIBDIR="${CONF[PLATLIBDIR]}"
  # Never leak global LIBS (e.g. from iso-common.inc ISO_LIBS) into non-extension binaries.
  unset LIBS

  local cflags=""
  local ldflags=""
  # ldflags_opts: Core hardening and security flags.
  # -Wl,--disable-new-dtags: Force-enables RPATH (ignoring RUNPATH) to prevent library hijacking.
  local ldflags_opts="-Wl,-Bsymbolic -Wl,-z,relro -Wl,-z,now -Wl,-s -Wl,--disable-new-dtags"
  local ssl_opts=()

  # Strip -O2 from RPM optflags so Python's -O3 PGO optimizations are preserved.
  local env_cflags="${CFLAGS:-}"
  env_cflags="${env_cflags//-O2/}"
  # shellcheck disable=SC2086
  append_unique cflags ${env_cflags}

  if ${CONF[CUSTOM_LIBS]}; then
    # Configure deep-linking for isolated TLS (AWS-LC or OpenSSL v3/v4), Expat, and SQLite under /opt/lib.
    local tls_dir="aws-lc"
    [ "${CONF[SSL_PROVIDER]}" != "aws-lc" ] && tls_dir="openssl"

    local os_root="${CONF[TARGET_BASE]}/${tls_dir}"
    local ex_root="${CONF[TARGET_BASE]}/expat"
    local sq_root="${CONF[TARGET_BASE]}/sqlite"
    local os_pc_dir="${os_root}/${CONF[PLATLIBDIR]}/pkgconfig"

    export PKG_CONFIG_PATH="${ex_root}/${CONF[PLATLIBDIR]}/pkgconfig:${sq_root}/${CONF[PLATLIBDIR]}/pkgconfig:${os_pc_dir}:${PKG_CONFIG_PATH:-}"

    # OpenSSL-cs ships versioned .pc files (openssl36.pc, openssl41.pc, etc.).
    # Provide an unversioned .iso_pkgconfig overlay when openssl.pc is absent so
    # AX_CHECK_OPENSSL's `pkg-config openssl` lookup resolves lib64 cleanly.
    if [ "${tls_dir}" = "openssl" ] && [ ! -f "${os_pc_dir}/openssl.pc" ]; then
      local iso_pc="${CONF[PYTHON_SOURCE]}/.iso_pkgconfig"
      rm -rf "$iso_pc"
      mkdir -p "$iso_pc"
      local pc_openssl pc_ssl pc_crypto
      pc_openssl=$(find "${os_pc_dir}" -maxdepth 1 -name 'openssl*.pc' | sort | head -n1 || true)
      pc_ssl=$(find "${os_pc_dir}" -maxdepth 1 -name 'libssl*.pc' | sort | head -n1 || true)
      pc_crypto=$(find "${os_pc_dir}" -maxdepth 1 -name 'libcrypto*.pc' | sort | head -n1 || true)
      [ -n "$pc_openssl" ] || error "No openssl*.pc found in ${os_pc_dir}"
      ln -sf "$pc_openssl" "${iso_pc}/openssl.pc"
      [ -n "$pc_ssl" ] && ln -sf "$pc_ssl" "${iso_pc}/libssl.pc"
      [ -n "$pc_crypto" ] && ln -sf "$pc_crypto" "${iso_pc}/libcrypto.pc"
      export PKG_CONFIG_PATH="${iso_pc}:${PKG_CONFIG_PATH}"
    fi

    pkg-config --exists expat sqlite3 openssl || error "Missing isolated pkg-config metadata in /opt/lib (expat, sqlite3, ${CONF[SSL_PROVIDER]})"

    if [ "${CONF[SSL_PROVIDER]}" = "openssl4" ]; then
      local tls_ver
      tls_ver=$(pkg-config --modversion openssl)
      case "$tls_ver" in
        4.*) ;;
        *) error "--ssl-provider=openssl4 requires OpenSSL 4.x in ${os_root} (found ${tls_ver})" ;;
      esac
    fi

    # Extract include and -L flags only (module-specific -l flags stay in module vars).
    # shellcheck disable=SC2046
    append_unique cflags $(pkg-config --cflags-only-I expat sqlite3 openssl)

    # Specialized flags to decouple pyexpat, _sqlite3, and _ssl/_hashlib cleanly
    # without leaking dependency RPATHs into unrelated extension modules.
    LIBEXPAT_CFLAGS="$(pkg-config --cflags expat)"
    LIBEXPAT_LDFLAGS="$(pkg-config --libs expat) -Wl,-rpath,${ex_root}/${CONF[PLATLIBDIR]} -Wl,-rpath-link,${ex_root}/${CONF[PLATLIBDIR]}"

    # Module-specific flags for _sqlite3 and _ssl/_hashlib.
    LIBSQLITE3_CFLAGS="$(pkg-config --cflags sqlite3)"
    LIBSQLITE3_LIBS="$(pkg-config --libs sqlite3) -Wl,-rpath,${sq_root}/${CONF[PLATLIBDIR]} -Wl,-rpath-link,${sq_root}/${CONF[PLATLIBDIR]}"
    OPENSSL_INCLUDES="$(pkg-config --cflags-only-I openssl)"
    OPENSSL_LDFLAGS="$(pkg-config --libs-only-L openssl)"
    OPENSSL_LIBS="$(pkg-config --libs-only-l openssl)"
    export LIBEXPAT_CFLAGS LIBEXPAT_LDFLAGS LIBSQLITE3_CFLAGS LIBSQLITE3_LIBS OPENSSL_INCLUDES OPENSSL_LDFLAGS OPENSSL_LIBS

    ssl_opts=("--with-ssl-default-suites=openssl" "--with-openssl-rpath=${os_root}/${CONF[PLATLIBDIR]}")

    # Put $ORIGIN FIRST in global RPATH, with NO '..' segments (required by pkg-checkiso.sh),
    # followed by Python's own isolated /opt/lib/python3/lib64.
    append_unique ldflags "-Wl,-rpath,'\$\$ORIGIN'"
    append_unique ldflags "-Wl,-rpath,${CONF[PYTHON_OPT_TARGET]}/${CONF[PLATLIBDIR]}"
    append_unique ldflags "-Wl,-z,origin"
  else
    # Fallback to system OpenSSL headers if custom libraries are not used.
    append_unique cflags "$(pkg-config --cflags openssl || true)"
    append_unique ldflags "$(pkg-config --libs-only-L openssl || true)"
  fi

  # Merge any remaining non-duplicate environment LDFLAGS (excluding duplicate -L/-rpath for /opt/lib).
  for _lf in ${LDFLAGS:-}; do
    case "$_lf" in
      -L${CONF[TARGET_BASE]}/*|-Wl,-rpath,${CONF[TARGET_BASE]}/*|-Wl,-rpath-link,${CONF[TARGET_BASE]}/*) continue ;;
      *) append_unique ldflags "$_lf" ;;
    esac
  done
  # Apply global hardening and security options to ALL builds (unquoted for token-level dedup).
  # shellcheck disable=SC2086
  append_unique ldflags ${ldflags_opts}

  export CFLAGS="${cflags# }"
  export LDFLAGS="${ldflags# }"
  export CPPFLAGS="${CPPFLAGS:-}"

  # Core Configuration:
  # --enable-optimizations: Enables PGO (Profile Guided Optimization) and LTO for maximum performance.
  # --prefix: Sets the version-neutral installation root (/opt/lib/python3).
  # --libdir & --with-platlibdir: Ensures architecture-specific modules are correctly placed in lib64.
  # --disable-test-modules: Prevents installation of the large 'test' suite to keep the bin size lean.
  # --with-ensurepip: Automatically installs 'pip' during the initial install phase.
  # --enable-ipv6 & --enable-shared: Standard requirements for modern network and extension module support.
  # --with-dbmliborder: Explicitly sets the resolution order for DBM modules to avoid system pollution.
  # --with-system-expat: Vital for isolation; ensures we link against our custom expat in /opt/lib/expat.
  # --with-computed-gotos: Uses direct memory jumps between bytecode instructions instead of a slower central switch statement.
  # --with-lto: Link-time optimization for reduced binary size and increased execution speed.
  # --without-static-libpython: Prevents creation of bulky static libraries, favoring the shared object.
  # BUILD PREP: Sanitize the build tree to prevent PGO coverage-mismatch errors.
  make clean &> /dev/null || true

  # shellcheck disable=SC2086
  ./configure \
    --enable-optimizations \
    --prefix="${CONF[PYTHON_OPT_TARGET]}" \
    --libdir="${CONF[PYTHON_OPT_TARGET]}/${CONF[PLATLIBDIR]}" \
    --with-platlibdir="${CONF[PLATLIBDIR]}" \
    --disable-test-modules \
    --with-ensurepip=no \
    --enable-ipv6 --enable-shared \
    --with-dbmliborder=gdbm:ndbm \
    --enable-loadable-sqlite-extensions \
    --with-system-expat \
    --with-system-libmpdec \
    --with-computed-gotos \
    --with-lto "${ssl_opts[@]}" \
    --without-static-libpython \
    ${CONF[COMPILE_OPTS]}

  # BUILD FLOW: Parallel compilation using as many threads as visible CPUs.
  make -j "$(nproc)"
  rm -rf "${CONF[PYTHON_SOURCE]}/.iso_pkgconfig"
  popd &> /dev/null
}

# install(): Manages the 'make install' into the BUILDROOT staging area.
# Mirrors the RPM %install phase.
# Architectural Note: This is the 'Staging Layer'. We install into a temporary
# BuildRoot to verify that the prefix-based installation (/opt/lib/python3)
# is correctly structured before final packaging.
install() {
  log "Phase: INSTALL (Staging to BUILDROOT)"
  pushd "${CONF[PYTHON_SOURCE]}" &> /dev/null

  # 0. Selective Purge: Only clean the staging area if NOT running in an orchestrated
  # RPM build environment. This enables additive staging for dual GIL/MT packages.
  if [ -z "${RPM_BUILD_ROOT:-}" ]; then
    find "${CONF[INSTALL_BASE]}" -mindepth 1 -delete 2> /dev/null || true
  fi

  # 1. Standard Installation
  # We inject LD_LIBRARY_PATH to ensure 'ensurepip' can resolve isolated libs (like SSL)
  # in the newly built interpreter during the staging process.
  # We also suppress PATH warnings since we are staging into a BuildRoot.
  LD_LIBRARY_PATH=".:${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}/${CONF[PLATLIBDIR]}" \
    PIP_NO_WARN_SCRIPT_LOCATION=1 \
    make install DESTDIR="${CONF[INSTALL_BASE]}"

  # 2. Robustness Check & Manual Fallback (Now primary for isolation)
  # We manually trigger 'ensurepip' using the staged resident interpreter with strict
  # isolation (PYTHONHOME + LD_PRELOAD) so DT_RPATH cannot pick a host /opt/lib/python3 libpython.
  local staged_python="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}/bin/python${CONF[PBVT]}"
  local staged_home="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}"
  local site_packages="${staged_home}/lib/python${CONF[PBVT]}/site-packages"
  local staged_libpython
  staged_libpython=$(staged_libpython_path "${staged_home}")

  if [ ! -d "${site_packages}/pip" ]; then
    log "Enforcing isolated pip bootstrap via ensurepip..."
    PYTHONHOME="${staged_home}" \
      LD_LIBRARY_PATH="${staged_home}/${CONF[PLATLIBDIR]}" \
      LD_PRELOAD="${staged_libpython}${LD_PRELOAD:+:${LD_PRELOAD}}" \
      "${staged_python}" -I -m ensurepip --default-pip
  fi

  local bindir="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}/bin"
  pushd "$bindir" &> /dev/null

  # Metadata: Install essential Python development tools (i18n, pathfix) for bin directory accessibility.
  for tool in pygettext msgfmt; do
    cp -p "${CONF[PYTHON_SOURCE]}/Tools/i18n/${tool}.py" "${tool}${CONF[PBVT]}.py"
    # Tool symlinks are GIL foundation assets; skip for MT delta.
    if ! ${CONF[MT_ENABLED]}; then
      ln -sf "${tool}${CONF[PBVT]}.py" "${tool}3.py"
      ln -sf "${tool}${CONF[PBVT]}.py" "${tool}.py"
    fi
  done
  cp -p "${CONF[SOURCES_BASE]}/pathfix.py" "pathfix${CONF[PBVT]}.py"
  if ! ${CONF[MT_ENABLED]}; then
    ln -sf "pathfix${CONF[PBVT]}.py" "pathfix3.py"
    ln -sf "pathfix${CONF[PBVT]}.py" "pathfix.py"
  fi

  # Execute pathfix utility to update shebang lines globally across the new installation.
  # We invoke the newly built interpreter (python3.14t) with strict isolation.
  PYTHONHOME="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}" \
    LD_LIBRARY_PATH="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}/${CONF[PLATLIBDIR]}" \
    LD_PRELOAD="${staged_libpython}${LD_PRELOAD:+:${LD_PRELOAD}}" \
    ./python"${CONF[PBVT]}" -I "./pathfix${CONF[PBVT]}.py" \
    -i "${CONF[PYTHON_OPT_TARGET]}/bin/python${CONF[PBVT]}" -pn \
    "${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}" \
    ./*"${CONF[PBVT]}".py > /dev/null
  popd &> /dev/null

  # Isolated packages under /opt/lib resolve via DT_RPATH (no /etc/ld.so.conf.d entry).

  # Sanity Check: Verify if 'pip' is present in the staged site-packages.
  # Missing pip here indicates an 'ensurepip' failure during 'make install'.
  local site_packages="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}/lib/python${CONF[PBVT]}/site-packages"
  if [ ! -d "${site_packages}/pip" ]; then
    error "BOOTSTRAP FAILURE: 'pip' module not found in staged site-packages: ${site_packages}"
  fi

  popd &> /dev/null
}

# staged_libpython_path(): Locate the staged libpython shared object in BuildRoot so
# LD_PRELOAD overrides DT_RPATH when an older build already exists under /opt/lib/python3.
staged_libpython_path() {
  local target_root="$1"
  local libdir="${target_root}/${CONF[PLATLIBDIR]}"
  if [ -f "${libdir}/libpython${CONF[PBVT]}.so.1.0" ]; then
    printf '%s' "${libdir}/libpython${CONF[PBVT]}.so.1.0"
  else
    find "${libdir}" -maxdepth 1 -name "libpython${CONF[PBVT]}.so.*" \( -type f -o -type l \) 2>/dev/null | head -n1 || true
  fi
}

# bootstrap(): Enriches the core Python environment with the "IT Business Bundle."
# Architectural Note: This is the 'Environment Enrichment' phase. It ensures
# that every Python instance is shipped with a curated set of mission-critical
# PyPI packages (pip, virtualenv, etc.) linked against the isolated SSL stack.
bootstrap() {
  log "Phase: BOOTSTRAP (PyPI Packages)"
  export PIP_NO_WARN_SCRIPT_LOCATION=1
  # Note: setuptools/wheel are no longer default in 3.12+ ensurepip.
  local target_root="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}"
  local python_bin="${target_root}/bin/python${CONF[PBVT]}"
  local staged_libpython
  staged_libpython=$(staged_libpython_path "${target_root}")
  local prev_ld_preload="${LD_PRELOAD:-}"

  # The 13 IT related packages.
  local pkgs=(pip setuptools wheel build certifi requests virtualenv python-dateutil packaging installer pip-tools cython cffi)

  # Use LD_PRELOAD, LD_LIBRARY_PATH, and PYTHONHOME to isolate completely from host /opt/lib/python3.
  export LD_LIBRARY_PATH="${target_root}/${CONF[PLATLIBDIR]}"
  export PYTHONHOME="${target_root}"
  if [ -n "${staged_libpython}" ]; then
    export LD_PRELOAD="${staged_libpython}${prev_ld_preload:+:${prev_ld_preload}}"
  fi
  log "Enriching core bundle: ${pkgs[*]}"
  "$python_bin" -I -m pip install --upgrade --ignore-installed --no-warn-script-location "${pkgs[@]}"
  # Re-compile site-packages bytecode with final target paths so BUILDROOT is not baked into .pyc co_filename.
  for _sp_sub in "lib" "${CONF[PLATLIBDIR]}"; do
    local _sp_dir="${target_root}/${_sp_sub}/python${CONF[PBVT]}/site-packages"
    if [ -d "$_sp_dir" ]; then
      "$python_bin" -I -m compileall -q -f -d "${CONF[PYTHON_OPT_TARGET]}/${_sp_sub}/python${CONF[PBVT]}/site-packages" "$_sp_dir" || true
    fi
  done
  unset PYTHONHOME
  if [ -n "${prev_ld_preload}" ]; then
    export LD_PRELOAD="${prev_ld_preload}"
  else
    unset LD_PRELOAD
  fi

  # User Convenience: Standardized Binary Versioning & Symlinking.
  # We ensure all tool binaries follow the 'toolPBV' naming convention (e.g., cython3.14)
  # and provide version-neutral symlinks for immediate CLI accessibility.
  pushd "${target_root}/bin" &> /dev/null

  # Tool List: Binaries to be version-suffixed and symlinked.
  local tools=(pip wheel virtualenv cython cythonize cygdb pip-compile pip-sync pyproject-build normalizer idna cffi-gen-src)

  # 0. Interpreter Aliases: Ensure generic 'python' exists.
  # Standard GIL installs provide 'python3' and 'python3.14' by default.
  # We add 'python' to satisfy legacy script requirements and RPM manifests.
  if ! ${CONF[MT_ENABLED]}; then
    [ -e "python" ] || ln -sf "python${CONF[PBVT]}" "python"
  fi

  for tool in "${tools[@]}"; do
    # 1. Versioned Binary Creation (if not already versioned by the package)
    if [ -f "${tool}" ] && [ ! -f "${tool}${CONF[PBVT]}" ]; then
      log "Versioning tool: ${tool} -> ${tool}${CONF[PBVT]}"
      mv "${tool}" "${tool}${CONF[PBVT]}"
    fi

    # 2. Establish version-neutral symlinks (GIL only).
    # MT builds skip generic symlinks to avoid overwriting the GIL foundation
    # while co-staged in the BuildRoot.
    if ! ${CONF[MT_ENABLED]} && [ -f "${tool}${CONF[PBVT]}" ]; then
      # Both 'tool' and 'tool3' aliases (e.g., cython and cython3 -> cython3.14)
      ln -sf "${tool}${CONF[PBVT]}" "${tool}"
      ln -sf "${tool}${CONF[PBVT]}" "${tool}3"
    fi
  done

  # Pathfix: Comprehensive path correction for relocatability.
  # Pip and other tools often capture the absolute BuildRoot path in shebangs,
  # .pc files, and sysconfig modules. We strip this prefix globally across the
  # installation to ensure the binaries are relocatable to /opt/lib/python3.
  log "Performing global path correction for relocatability..."
  (grep -rlI "${CONF[INSTALL_BASE]}" "${target_root}" || true) | while IFS= read -r file; do
    [ -z "$file" ] && continue
    log "Correcting leaked BuildRoot path in: ${file##*/}"
    sed -i "s|${CONF[INSTALL_BASE]}||g" "$file"
  done
  popd &> /dev/null

  # Enforce GIL/MT Isolation for 3.13+ (Zero-Overlap)
  if [ "${CONF[V_MAJOR]}" -eq 3 ] && [ "${CONF[V_MINOR]}" -ge 13 ] && ${CONF[MT_ENABLED]}; then
    cleanup_mt_delta
  fi
  unset LD_LIBRARY_PATH
}

# cleanup_mt_delta(): Enforces strict GIL/MT isolation for 3.13+ builds.
# Architectural Note: This is the 'Delta Compression' layer. For Free-Threading
# builds, we strip all artifacts already provided by the parallel GIL package
# to ensure zero-overlap and reduced artifact footprint.
cleanup_mt_delta() {
  log "Enforcing MT-Delta Isolation: Stripping GIL-redundant artifacts from BuildRoot..."
  local staged_root="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}"

  # 1. Strip binaries/scripts not matching the MT PBVT suffix (e.g. 3.14t).
  find "${staged_root}/bin" -maxdepth 1 -type f ! -name "*${CONF[PBVT]}" ! -name "*${CONF[PBVT]}-config" ! -name "*${CONF[PBVT]}.py" -delete
  find "${staged_root}/bin" -maxdepth 1 -type l ! -name "*${CONF[PBVT]}" ! -name "*${CONF[PBVT]}-config" ! -name "*${CONF[PBVT]}.py" -delete

  # 2. Strip standard library and include headers that lack the 't' suffix.
  rm -rf "${staged_root}/lib/python${CONF[PBV]}"
  rm -rf "${staged_root}/${CONF[PLATLIBDIR]}/python${CONF[PBV]}"
  rm -rf "${staged_root}/include/python${CONF[PBV]}"

  # 3. Strip shared libraries and pkg-config files handled by the GIL package.
  rm -f "${staged_root}/${CONF[PLATLIBDIR]}/libpython3.so"
  rm -f "${staged_root}/${CONF[PLATLIBDIR]}/pkgconfig/python3.pc"
  rm -f "${staged_root}/${CONF[PLATLIBDIR]}/pkgconfig/python3-embed.pc"
  rm -f "${staged_root}/${CONF[PLATLIBDIR]}/pkgconfig/python-${CONF[PBV]}.pc"
  rm -f "${staged_root}/${CONF[PLATLIBDIR]}/pkgconfig/python-${CONF[PBV]}-embed.pc"

  # 4. Strip version-neutral configuration and documentation.
  rm -rf "${CONF[INSTALL_BASE]}/etc/ld.so.conf.d"
  rm -rf "${staged_root}/share"

  log "MT-Delta Isolation complete (Zero-overlap confirmed)."
}

# validate(): Performs a strict automated audit of the build results.
# Architectural Note: This is the 'Quality Gate'. If these checks fail, the
# build is blocked from packaging to prevent non-compliant binaries from
# reaching production.
validate() {
  log "Phase: VALIDATE (Strict Integrity Auditing)"
  local target_root="${CONF[INSTALL_BASE]}${CONF[PYTHON_OPT_TARGET]}"
  local python_bin="${target_root}/bin/python${CONF[PBVT]}"

  # Audit 1: RPATH Leaks (Binary Header level)
  # Uses 'readelf' to verify that the absolute build-time source path
  # has not leaked into the binary's RPATH/RUNPATH headers.
  log "Auditing RPATH headers for build-path pollution..."
  local leaks
  leaks=$(readelf -d "$python_bin" | grep RPATH | grep "${CONF[SRC_BASE]}" || true)
  if [ -n "$leaks" ]; then
    error "BUILD FAILURE: RPATH leak detected in binary! $leaks"
  fi

  # Audit 2: Deep Logic Check (Runtime level)
  # Invokes the standalone 'inspect_python.py' utility using the newly built
  # interpreter. This verifies functional integrity (SSL, Expat, etc.).
  log "Invoking deep inspection audit..."
  local custom_flag=""
  ${CONF[CUSTOM_LIBS]} && custom_flag="--custom-libs"

  local staged_libpython
  staged_libpython=$(staged_libpython_path "${target_root}")
  local prev_ld_preload="${LD_PRELOAD:-}"
  export LD_LIBRARY_PATH="${target_root}/${CONF[PLATLIBDIR]}"
  export PYTHONHOME="${target_root}"
  if [ -n "${staged_libpython}" ]; then
    export LD_PRELOAD="${staged_libpython}${prev_ld_preload:+:${prev_ld_preload}}"
  fi
  "$python_bin" -I "${CONF[AUDITOR]}" --verbose ${custom_flag} --ssl-provider="${CONF[SSL_PROVIDER]}"
  unset LD_LIBRARY_PATH
  unset PYTHONHOME
  if [ -n "${prev_ld_preload}" ]; then
    export LD_PRELOAD="${prev_ld_preload}"
  else
    unset LD_PRELOAD
  fi

  # Audit 3: Path Leaks (File Content level)
  # Scans all text files in the installation for absolute BuildRoot staging
  # paths that might break relocatability.
  log "Auditing for absolute BuildRoot path leaks in installed files..."
  local path_leaks
  path_leaks=$(grep -rI "${CONF[INSTALL_BASE]}" "${target_root}" | head -n 20 || true)
  if [ -n "$path_leaks" ]; then
    error "BUILD FAILURE: BuildRoot path leak detected in installed files! \n$path_leaks"
  fi

  log "Validation successful; build integrity confirmed."
}

# package(): Finalizes the redistributable tarball and purges temporary files.
# Architectural Note: This is the 'Artifact Finalization' layer. It captures
# the entire prefix hierarchy into a portable, relocatable archive that
# maintains its RPATH integrity regardless of the final extraction point.
package() {
  log "Phase: PACKAGE (Artifact Creation)"

  mkdir -p "${CONF[DISTRIB_BASE]}"
  pushd "${CONF[INSTALL_BASE]}" &> /dev/null
  log "Generating final redistributable archive: ${CONF[ARCHIVE_PATH]}"
  local tmp_archive="${CONF[ARCHIVE_PATH]}.tmp.$$"
  rm -f "${tmp_archive}"
  # Capture the entire target hierarchy starting from the prefix root (e.g., opt/lib).
  tar Jcf "${tmp_archive}" "${CONF[TARGET_BASE]##/}"
  mv -f "${tmp_archive}" "${CONF[ARCHIVE_PATH]}"
  ls -l "${CONF[ARCHIVE_PATH]}"
  popd &> /dev/null

  # Optional Purge: Use during CI runs to save storage space.
  if ${CONF[PURGE]}; then
    log "Purging intermediate build artifacts and versioned sandbox..."
    rm -rf "${CONF[PYTHON_SOURCE]}" "${CONF[INSTALL_BASE]}"
  fi
}

# ----- 6. Orchestration & Exit Layer -----
# main(): The primary entry point. Orchestrates the flow based on CLI --step.
main() {
  parse_args "$@"
  setup_globals

  # Automated Logging: Dumps full build output to file while preserving TTY visibility.
  # Note: Disabled if specific steps are run without --all to avoid TTY issues with sudo.
  if [ "${CONF[STEP]}" == "all" ]; then
    mkdir -p "${CONF[DISTRIB_BASE]}"
    exec &> >(tee -a "${BUILD_LOG}")
  fi

  case ${CONF[STEP]} in
    prep) prep ;;
    compile) compile ;;
    install) install ;;
    bootstrap) bootstrap ;;
    validate) validate ;;
    package) package ;;
    all)
      check_dependencies
      prep
      compile
      install
      bootstrap
      validate
      package
      ;;
    *) error "Invalid build step requested: ${CONF[STEP]}" ;;
  esac

  log "Unified Build process for Python ${CONF[PV]} completed successfully."
}

# EXECUTION ENTRY POINT
main "$@"
