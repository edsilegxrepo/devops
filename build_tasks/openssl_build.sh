#!/bin/bash
# -----------------------------------------------------------------------------
# OpenSSL Build Tool (openssl_build.sh)
# v1.2.0xg  2026/12/11  XdG
#
# OBJECTIVE:
# Provide a unified, automated script for building OpenSSL from source in three
# primary scenarios:
#   1. ARCHIVE mode: Standalone full-lifecycle build for developers. Handles
#      source downloading, logging, and packaging into a distributable archive.
#   2. RPM mode: Phased build integrated into an RPM spec pipeline. Decouples
#      compilation from installation/patching to support standard RPM stages.
#   3. ALL mode: A hybrid mode for spec files that performs RPM-style phased
#      builds but also generates a standalone .tar.xz archive for distribution.
#
# CORE COMPONENTS:
# - Mode-specific Env Setup: Dynamically calculates paths, SSL_ARCH, and SSL_FLAGS.
# - Isolated Staging: Uses DESTDIR to install into a controlled directory tree.
# - Metadata Patching: Modifies ELF headers (SONAME/DT_RPATH/NEEDED)
#   of all artifacts (bins, libs, modules) to allow side-by-side installations
#   in isolated prefixes without system-wide library conflicts.
# - Hardened Stripping: Uses link-time stripping (-Wl,-s) to prevent dynamic
#   loader crashes caused by post-build table misalignment.
# - Path Normalization: Standardizes manpages, docs, pkgconfig, and CA bundle.
#
# DATA FLOW:
#   [CLI Args] -> [parse_args] -> [validate_input] -> [check_prerequisites] -> [setup_build_env] -> [resolve_arch_config]
#      |
#      +-- ARCHIVE: [prepare_sources] -> [compile_source] -> [install_to_staging] -> [apply_post_install] -> [packaging]
#      |
#      +-- RPM (build):   [compile_source]
#      +-- RPM (install): [install_to_staging] -> [apply_post_install (incl. install_cacert)]
#      +-- ALL (build):   [compile_source]
#      +-- ALL (install): [install_to_staging] -> [apply_post_install (incl. install_cacert)] -> [packaging]
#
# PREREQUISITES:
# - patchelf: Mandatory for binary/library header modification.
# - readelf (binutils): Mandatory for ELF metadata inspection.
# - gcc, make, perl: Standard build toolchain (optional g++ enables buildtest-c++).
# - wget: Used for source/CA bundle download in ARCHIVE mode (and optional CA refresh in RPM/ALL).
# - tar: Used for source extraction and archive creation in ARCHIVE/ALL modes.
# - gzip: Used for manpage compression.
# - sed: Used for SONAME, openssl.cnf, and pkgconfig path normalization.
# - zlib-devel: Headers used for OpenSSL zlib compilation.
# - rpm / rpm-build: Used for source directory fallback and RPM spec builds.
# -----------------------------------------------------------------------------

set -o pipefail
set -o errexit
set -o nounset

# --- Global Logic Variables ---
VERSION_INPUT=""                    # Target version to build (e.g., 4.1.1)
BUILD_MODE_INPUT=""                 # Build strategy: 'RPM', 'ARCHIVE', or 'ALL'
ACTION_INPUT=""                     # Targeted phase: 'build' or 'install' (RPM/ALL modes only)
PURGE_INPUT=0                       # Remove downloaded source tarball after unpack (ARCHIVE mode)
OPENSSL_BASE="${OPENSSL_BASE:-}"    # Installation prefix (Inherited from environment or auto-calculated)
TARGET_CPU="${TARGET_CPU:-}"        # Target CPU architecture (defaults to uname -m)
TARGET_OS="${TARGET_OS:-linux}"     # Target OS identifier (defaults to linux)
SSL_ARCH="${SSL_ARCH:-}"            # OpenSSL Configure target (Inherited or derived from TARGET_CPU)
SSL_FLAGS="${SSL_FLAGS:-}"          # Arch-specific Configure flags (Inherited or derived from SSL_ARCH)
WITH_TESTS="${WITH_TESTS:-0}"       # Set to 1 to build/run OpenSSL test suite instead of passing no-tests
WITH_FIPS="${WITH_FIPS:-1}"         # Set to 1 to build upstream FIPS provider module
UPDATE_CACERT="${UPDATE_CACERT:-1}" # Set to 1 to refresh cacert.pem via wget -qN when newer upstream

# --- Path & Metadata Variables ---
# These are populated dynamically in setup_build_env() (with optional env overrides)
BUILD_FOLDER=""                  # Staging root (RPM_BUILD_ROOT or local ./build)
OPENSSL_TAG=""                   # Version tag without dots (e.g. 41)
OPENSSL_SONAME=""                # Custom library identifier (based on tag)
OPENSSL_VERSION=""               # Fully qualified version string
OPENSSL_VERSION_BASE=""          # Major version (e.g. 4)
SOURCES_BASE="${SOURCES_BASE:-}" # Source directory location
BUILD_LOG=""                     # Build log path (Archive mode only)
OPENSSL_URL=""                   # Upstream download URL (ARCHIVE/ALL modes)
OPENSSL_INSTALL_BASE=""          # Unpacked source directory (e.g. openssl-4.1.1)
OPENSSL_INSTALL_ARCH=""          # Filename of source tarball (e.g. openssl-4.1.1.tar.gz)
OPENSSL_BIN_ARCH=""              # Final binary archive name (ARCHIVE/ALL modes)

# --- Constant Layout & Environment Variables ---
BINDIR=bin                                            # Relative binary directory under OPENSSL_BASE
LIBDIR="${LIBDIR:-lib64}"                             # Relative library directory (overridable, e.g. %{_lib})
CONFDIR=conf.d                                        # Modular drop-in config subdirectory under TLSDIR
PKIDIR=pki                                            # Relative PKI and CA hierarchy root under OPENSSL_BASE
TLSDIR=${PKIDIR}/tls                                  # Relative OpenSSL runtime config/certs dir (--openssldir)
MAKE_BUILD="make -j $(nproc 2>/dev/null || echo 1)"   # Parallel make command scaled to available CPU cores
export HASHBANGPERL="${HASHBANGPERL:-/usr/bin/perl}"  # Exported Perl interpreter path for utility shebangs

# Default paths and identifiers (can be overridden by environment if needed)
DEFAULT_TARGET_BASE="${DEFAULT_TARGET_BASE:-/opt/lib}"            # Shared location for all OpenSSL versions
DEFAULT_BUILD_BASE="/opt/done"                                    # Archives and logs are saved here
DEFAULT_SRC_BASE="/usr/src/redhat"                                # Root of the local workspace
DEFAULT_BUILD_USER="builder"                                      # Authorized user for ARCHIVE builds
DEFAULT_ARCH_TAG="$(uname -m)"                                    # Dynamic architecture detection for archives
DISTRIB_INFO_FILE="/etc/distrib"                                  # File containing distribution ID
LD_SO_CONF_ROOT="etc/ld.so.conf.d"                                # System linker configuration directory
OPENSSL_SRC_URL_BASE="https://www.openssl.org/source"             # Upstream source location
CACERT_SRC_URL="${CACERT_SRC_URL:-https://curl.se/ca/cacert.pem}" # Upstream ca-bundle

# --- Helper Functions ---

# usage: Display script usage and exit
usage() {
  cat <<EOF
Usage: $(basename "$0") --version=X.Y.Z --build-mode=[RPM|ARCHIVE|ALL] [--action=build|install]

Description:
  Builds OpenSSL from source for isolated /opt/lib deployment:

  RPM Mode (Integrated):
    - Called from inside an RPM .spec file.
    - Requires RPM_BUILD_ROOT and OPENSSL_BASE (plus optional TARGET_CPU/SSL_ARCH).
    - Performs compilation, installation to \$RPM_BUILD_ROOT, and SONAME/DT_RPATH patching.

  ARCHIVE Mode (Standalone):
    - Standalone build for testing or local distribution (requires user 'builder').
    - Downloads source + cacert.pem, logs to /opt/done, and creates a .tar.xz archive.

  ALL Mode (Hybrid):
    - Called from inside an RPM .spec file; performs RPM-style phased build/install
      and generates a standalone .tar.xz archive during the 'install' phase.

Arguments:
  --version=X.Y.Z      The OpenSSL version to build (e.g., 4.1.1).
  --build-mode=MODE    The build mode: 'RPM', 'ARCHIVE', or 'ALL'.
  --action=ACTION      (RPM/ALL Mode only) Action to perform: 'build' or 'install'.
  --purge              (ARCHIVE Mode only) Remove downloaded source tarball after unpacking.
  -h, --help           Display this help message and exit.
EOF
  exit 0
}

# log_err: Formatted error output for diagnostic visibility
log_err() {
  echo "*** Error: $*" >&2
}

# die: Terminate script with an error message and specific exit code
die() {
  local code=$1
  shift
  log_err "$*"
  exit "$code"
}

# parse_args: Extracts flags and values from command line
parse_args() {
  if [[ $# -eq 0 ]]; then
    usage
  fi

  for i in "$@"; do
    case "$i" in
      -h | --help)
        usage
        ;;
      --version=*)
        VERSION_INPUT="${i#*=}"
        ;;
      --build-mode=*)
        BUILD_MODE_INPUT="${i#*=}"
        ;;
      --action=*)
        ACTION_INPUT="${i#*=}"
        ;;
      --purge)
        PURGE_INPUT=1
        ;;
      *)
        usage
        ;;
    esac
  done
}

# validate_input: Performs sanity checks on CLI arguments for structural safety
validate_input() {
  if [[ ! "$VERSION_INPUT" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    die 1 "--version=X.Y[.Z] must be specified (e.g. 4.1.1)."
  fi

  if [[ "$BUILD_MODE_INPUT" != "RPM" ]] && [[ "$BUILD_MODE_INPUT" != "ARCHIVE" ]] && [[ "$BUILD_MODE_INPUT" != "ALL" ]]; then
    die 7 "--build-mode must be 'RPM', 'ARCHIVE', or 'ALL'."
  fi

  if [[ "$BUILD_MODE_INPUT" == "RPM" ]] || [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
    if [[ "$ACTION_INPUT" != "build" ]] && [[ "$ACTION_INPUT" != "install" ]]; then
      die 8 "RPM/ALL mode requires --action to be either 'build' or 'install'."
    fi
  fi
}

# check_prerequisites: Verify that all mandatory system tools are available
check_prerequisites() {
  local tools=("patchelf" "gcc" "make" "perl" "tar" "gzip" "sed" "readelf")
  if [[ "$BUILD_MODE_INPUT" == "ARCHIVE" ]]; then
    tools+=("wget")
  fi

  for tool in "${tools[@]}"; do
    if ! command -v "$tool" &>/dev/null; then
      die 9 "Mandatory tool '$tool' is not installed. Please install the required toolchain."
    fi
  done
}

# resolve_arch_config: Derive OpenSSL Configure target (SSL_ARCH) and arch flags (SSL_FLAGS)
resolve_arch_config() {
  local arch="${TARGET_CPU:-$(uname -m)}"
  local os="${TARGET_OS:-linux}"

  if [[ -z "$SSL_ARCH" ]]; then
    case "$arch" in
      x86_64) SSL_ARCH="linux-x86_64" ;;
      aarch64) SSL_ARCH="linux-aarch64" ;;
      ppc64le) SSL_ARCH="linux-ppc64le" ;;
      s390x) SSL_ARCH="linux64-s390x" ;;
      riscv64) SSL_ARCH="linux64-riscv64" ;;
      loongarch64) SSL_ARCH="linux64-loongarch64" ;;
      *) SSL_ARCH="${os}-${arch}" ;;
    esac
  fi

  if [[ -z "$SSL_FLAGS" ]]; then
    case "${SSL_ARCH}" in
      linux-x86_64 | linux-aarch64 | linux-ppc64le)
        SSL_FLAGS="enable-ec_nistp_64_gcc_128 enable-ktls"
        ;;
      *)
        SSL_FLAGS="enable-ktls"
        ;;
    esac
  fi
}

# setup_build_env: Pre-calculates internal variables and paths
# This function is the "brain" of the script, determining where files are
# downloaded, where they are staged, and how they are tagged for isolation.
setup_build_env() {
  # Version Deconstruction: Splits X.Y[.Z] (e.g., 4.1.1) into major/minor/patch components
  OPENSSL_VERSION_BASE=$(echo "$VERSION_INPUT" | cut -d. -f1) # Expected: 3 or 4
  local v_maj v_min
  v_maj=$(echo "$VERSION_INPUT" | cut -d. -f2)
  v_min=$(echo "$VERSION_INPUT" | cut -d. -f3)

  # Construct tags used for isolated path naming (e.g. 4.1.1 -> 41)
  local openssl_v_major="${OPENSSL_VERSION_BASE}.${v_maj}"
  OPENSSL_VERSION="${openssl_v_major}${v_min:+.${v_min}}"
  OPENSSL_TAG="${openssl_v_major//./}"
  OPENSSL_SONAME="${OPENSSL_TAG}"

  if [[ "$BUILD_MODE_INPUT" == "RPM" ]] || [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
    # RPM/ALL Builds: Inherit BUILDROOT from spec file and validate mandatory exports
    if [[ -z "${RPM_BUILD_ROOT:-}" ]]; then
      die 4 "RPM_BUILD_ROOT must be set in RPM/ALL mode."
    fi
    if [[ -z "${OPENSSL_BASE:-}" ]]; then
      die 5 "OPENSSL_BASE must be exported by the spec file."
    fi
    BUILD_FOLDER="${RPM_BUILD_ROOT}"
  else
    # ARCHIVE Mode: Standalone build with local defaults (requires 'builder' user)
    if [[ "$(id -n -u)" != "$DEFAULT_BUILD_USER" ]]; then
      die 2 "Shell user must be $DEFAULT_BUILD_USER to install a local openssl."
    fi
    BUILD_FOLDER="./build"
  fi

  # Source Directory Resolution (used for CA bundle staging)
  if [[ -z "${SOURCES_BASE}" ]]; then
    local src_base="${DEFAULT_SRC_BASE}"
    if [[ "$BUILD_MODE_INPUT" == "ARCHIVE" ]]; then
      if [[ -d "${src_base}/SOURCES" ]]; then
        SOURCES_BASE="${src_base}/SOURCES"
      elif command -v rpm &>/dev/null && [[ -d "$(rpm --eval '%{_sourcedir}' 2>/dev/null)" ]]; then
        SOURCES_BASE="$(rpm --eval '%{_sourcedir}')"
      fi
    else
      if command -v rpm &>/dev/null && [[ -d "$(rpm --eval '%{_sourcedir}' 2>/dev/null)" ]]; then
        SOURCES_BASE="$(rpm --eval '%{_sourcedir}')"
      elif [[ -d "${src_base}/SOURCES" ]]; then
        SOURCES_BASE="${src_base}/SOURCES"
      fi
    fi
  fi
  if [[ -z "${SOURCES_BASE}" ]] || [[ ! -d "${SOURCES_BASE}" ]]; then
    die 3 "Source directory (${SOURCES_BASE:-unset}) is missing."
  fi
  SOURCES_BASE="$(cd "${SOURCES_BASE}" && pwd)"

  # Metadata & Pathing: Hybrid logic for ARCHIVE and ALL modes
  if [[ "$BUILD_MODE_INPUT" == "ARCHIVE" ]] || [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
    local target_base="${DEFAULT_TARGET_BASE}"
    local build_base="${DEFAULT_BUILD_BASE}"

    # Validation: Ensure all ARCHIVE/ALL mode prerequisites exist before proceeding
    if [[ ! -d "$target_base" ]]; then die 3 "Target base ($target_base) is missing."; fi
    if [[ ! -d "$build_base" ]]; then die 3 "Build base ($build_base) is missing."; fi
    if [[ ! -f "$DISTRIB_INFO_FILE" ]]; then die 3 "Distribution info file ($DISTRIB_INFO_FILE) is missing."; fi

    # In ALL mode, fall back to default OPENSSL_BASE if it was not inherited from spec
    if [[ -z "${OPENSSL_BASE:-}" ]]; then
      OPENSSL_BASE="${target_base}/openssl"
    fi

    # Initialize Archive metadata
    OPENSSL_INSTALL_BASE="openssl-${OPENSSL_VERSION}"
    OPENSSL_INSTALL_ARCH="${OPENSSL_INSTALL_BASE}.tar.gz"
    OPENSSL_URL="${OPENSSL_SRC_URL_BASE}/${OPENSSL_INSTALL_ARCH}"

    if [[ "$BUILD_MODE_INPUT" == "ARCHIVE" ]]; then
      # Keep staging path absolute so tar -C works regardless of cwd changes
      BUILD_FOLDER="${SOURCES_BASE}/${OPENSSL_INSTALL_BASE}/build"
    fi

    local distrib_tag arch_tag build_prefix
    distrib_tag="$(cat "$DISTRIB_INFO_FILE")"
    arch_tag="${TARGET_CPU:-${DEFAULT_ARCH_TAG}}"
    build_prefix="${build_base}/${OPENSSL_INSTALL_BASE}-binaries-${distrib_tag}-${arch_tag}"
    BUILD_LOG="${build_prefix}.log"
    OPENSSL_BIN_ARCH="${build_prefix}.tar.xz"
  fi

  # Derive SSL_ARCH and SSL_FLAGS if not already exported
  resolve_arch_config
}

# prepare_sources: Handles source retrieval and log capturing (Archive mode only)
prepare_sources() {
  if [[ "$BUILD_MODE_INPUT" != "ARCHIVE" ]]; then
    return 0 # RPM and ALL modes handle source extraction via spec %setup
  fi

  # Redirect stdout/stderr to a persistent log for Archive builds
  rm -f "${BUILD_LOG}"
  exec > >(tee -a "${BUILD_LOG}") 2>&1

  cd "${SOURCES_BASE}"
  rm -rf "${OPENSSL_INSTALL_BASE}"

  if ! wget -qN "${OPENSSL_URL}" "${CACERT_SRC_URL}"; then
    die 1 "Download failed for openssl archive or CA pem file, investigate."
  fi
  if ! tar -zxf "${OPENSSL_INSTALL_ARCH}"; then
    die 1 "Failed to extract ${OPENSSL_INSTALL_ARCH}."
  fi
  if [[ "$PURGE_INPUT" -eq 1 ]]; then
    rm -f "${OPENSSL_INSTALL_ARCH}"
  fi
  cd "${OPENSSL_INSTALL_BASE}"
}

# compile_source: Executes ./Configure and make
compile_source() {
  # Key Configuration Directives:
  # - openssldir: Sets the runtime location for config/certs (Isolated)
  # - -Bsymbolic: Prevents symbol preemption, improving performance and isolation.
  # - relro/now: Security hardening for the GOT.
  # - -s: Link-time stripping. Ensures atomic ELF creation without a symbol table,
  #       preventing .gnu.version misalignment and "undefined symbol" crashes.
  # - rpath / --disable-new-dtags: Hardcodes DT_RPATH so binaries find their local libs.
  local -a extra_flags=()
  local -a ssl_flags_arr=()

  if [[ -n "${SSL_FLAGS:-}" ]]; then
    read -ra ssl_flags_arr <<<"${SSL_FLAGS}"
    extra_flags+=("${ssl_flags_arr[@]}")
  fi

  if [[ "${WITH_FIPS}" == "1" ]]; then
    extra_flags+=("enable-fips")
  fi

  if [[ "${WITH_TESTS}" != "1" ]]; then
    extra_flags+=("no-tests")
  fi

  if command -v g++ &>/dev/null; then
    extra_flags+=("enable-buildtest-c++")
  fi

  if [[ -n "${RPM_OPT_FLAGS:-}" ]]; then
    # Inherit distribution compiler hardening, RPATH, and optimization flags from spec (%iso_setup_env)
    read -ra opt_flags_arr <<<"${RPM_OPT_FLAGS}"
    extra_flags+=("${opt_flags_arr[@]}")
    local ld_flags_src="${RPM_LD_FLAGS:-${LDFLAGS:-}}"
    if [[ -n "${ld_flags_src}" ]]; then
      read -ra ld_flags_arr <<<"${ld_flags_src}"
      extra_flags+=("${ld_flags_arr[@]}")
    fi
    if [[ "${ld_flags_src}" != *"-Wl,-rpath,"* ]]; then
      extra_flags+=("-Wl,-rpath,${OPENSSL_BASE}/${LIBDIR}" "-Wl,--disable-new-dtags")
    fi
  else
    # Standalone ARCHIVE mode hardening and DT_RPATH
    extra_flags+=(
      "-O2" "-fPIC"
      "-Wl,-Bsymbolic" "-Wl,-s"
      "-Wl,-rpath,${OPENSSL_BASE}/${LIBDIR}"
      "-Wl,--disable-new-dtags" "-Wl,-z,relro" "-Wl,-z,now"
    )
  fi

  ./Configure \
    --prefix="${OPENSSL_BASE}" \
    --libdir="${LIBDIR}" \
    --openssldir="${OPENSSL_BASE}/${TLSDIR}" \
    zlib enable-camellia enable-seed enable-rfc3779 enable-sctp \
    enable-cms enable-md2 enable-rc5 enable-sslkeylog -D_GNU_SOURCE \
    no-mdc2 no-ec2m no-sm2 no-sm3 no-sm4 \
    -DOPENSSL_PEDANTIC_ZEROIZATION \
    shared "${SSL_ARCH}" '-DDEVRANDOM="\"/dev/urandom\""' \
    "${extra_flags[@]}"

  # Bake the version-tagged SONAME directly at link time so both DT_SONAME and
  # ELF VERDEF base version entries match libcrypto<tag>.so / libssl<tag>.so.
  sed -i \
    -e "s|-Wl,-soname=libcrypto\.so\.${OPENSSL_VERSION_BASE}|-Wl,-soname=libcrypto${OPENSSL_SONAME}.so|g" \
    -e "s|-Wl,-soname=libssl\.so\.${OPENSSL_VERSION_BASE}|-Wl,-soname=libssl${OPENSSL_SONAME}.so|g" \
    Makefile
  if ! grep -qF "libcrypto${OPENSSL_SONAME}.so" Makefile || ! grep -qF "libssl${OPENSSL_SONAME}.so" Makefile; then
    die 1 "Failed to rewrite DT_SONAME flags in generated Makefile."
  fi

  ${MAKE_BUILD} build_generated
  ${MAKE_BUILD} depend
  ${MAKE_BUILD} build_libs_nodep
  ln -sf "libcrypto.so.${OPENSSL_VERSION_BASE}" "libcrypto${OPENSSL_SONAME}.so"
  ln -sf "libssl.so.${OPENSSL_VERSION_BASE}" "libssl${OPENSSL_SONAME}.so"

  if [[ "$BUILD_MODE_INPUT" == "RPM" ]] || [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
    ${MAKE_BUILD} build_inst_sw
  else
    ${MAKE_BUILD}
  fi
}

# install_to_staging: Installs OpenSSL software, SSL dirs, manpages, and optional FIPS module
# Skips install_html_docs to avoid generating HTML documentation that is discarded.
install_to_staging() {
  local -a install_targets=("install_sw" "install_ssldirs" "install_man_docs")
  if [[ "${WITH_FIPS}" == "1" ]]; then
    install_targets+=("install_fips")
  fi
  local _tgt
  for _tgt in "${install_targets[@]}"; do
    ${MAKE_BUILD} "${_tgt}" DESTDIR="${BUILD_FOLDER}" MANSUFFIX=""
  done
}

# install_cacert: Stage cacert.pem (refreshing via wget -qN when enabled) and install cert.pem/ca-bundle.crt
install_cacert() {
  local cacert_src="${SOURCES_BASE}/cacert.pem"
  local cacert_tmp=""

  if [[ ! -f "${cacert_src}" ]]; then
    die 3 "CA bundle (${cacert_src}) is missing."
  fi

  if [[ "$BUILD_MODE_INPUT" != "ARCHIVE" ]] && [[ "${UPDATE_CACERT}" == "1" ]]; then
    if command -v wget &>/dev/null; then
      cacert_tmp=$(mktemp -d)
      # shellcheck disable=SC2064
      trap "rm -rf -- '${cacert_tmp}'; trap - RETURN" RETURN
      cp -p "${cacert_src}" "${cacert_tmp}/cacert.pem"
      if ! wget -qN -P "${cacert_tmp}" --timeout=15 --tries=1 "${CACERT_SRC_URL}" ||
        [ ! -s "${cacert_tmp}/cacert.pem" ] ||
        ! grep -q -- "-----BEGIN CERTIFICATE-----" "${cacert_tmp}/cacert.pem"; then
        echo "WARNING: Could not refresh cacert.pem from ${CACERT_SRC_URL}; using bundled ${cacert_src}." >&2
        cp -pf "${cacert_src}" "${cacert_tmp}/cacert.pem"
      fi
      cacert_src="${cacert_tmp}/cacert.pem"
    fi
  fi

  install -p -m 644 "${cacert_src}" "./${TLSDIR}/cert.pem"
  ln -sf ../cert.pem "./${TLSDIR}/certs/ca-bundle.crt"
  ls -l "./${TLSDIR}/cert.pem" "./${TLSDIR}/certs/ca-bundle.crt"
}

# apply_post_install: Normalizes layout, pkgconfig, SONAMEs, and DT_RPATHs in staging
# This is the CORE of the "XG" Strategy. It performs surgical modification of
# headers and paths within the staging directory to allow version isolation.
# NOTE: Manual stripping (strip/objcopy) is avoided here to preserve ELF
# structural integrity; stripping is handled atomically by the linker (-Wl,-s).
apply_post_install() {
  cd "${BUILD_FOLDER}"
  if [[ "$BUILD_MODE_INPUT" == "ARCHIVE" ]] || [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
    # Create system-level registration for standalone/hybrid distribution
    mkdir -p "./${LD_SO_CONF_ROOT}"
    echo "${OPENSSL_BASE}/${LIBDIR}" >"./${LD_SO_CONF_ROOT}/openssl${OPENSSL_TAG}.conf"
  fi

  # Enter staging install directory relative to the current staging folder
  pushd ".${OPENSSL_BASE}" &>/dev/null
  # Remove dist files to finalize configuration
  rm -f ./${TLSDIR}/*.dist

  # Normalize manpages: Move config to openssl.cnf.5, compress files, and retarget symlinks
  # (Needed for ARCHIVE mode; idempotent with rpmbuild brp-compress)
  pushd "share/man" &>/dev/null
  if [[ -f man5/config.5 ]]; then
    mv -f man5/config.5 man5/openssl.cnf.5
  fi
  find man[1-9] -type f ! -name "*.gz" -print0 | xargs -0 -r -P "$(nproc 2>/dev/null || echo 1)" gzip -9
  while IFS= read -r -d '' link; do
    local target
    target=$(readlink "$link")
    ln -sf "${target%.gz}.gz" "${link}.gz"
    rm -f "$link"
  done < <(find man[1-9] -type l ! -name "*.gz" -print0)
  popd &>/dev/null

  # Save space by removing redundant HTML docs
  if [[ -d "share/doc/openssl/html" ]]; then
    rm -rf "share/doc/openssl/html"
  fi

  # Metadata Isolation & Optimization: Delete static archives to enforce shared linkage
  find "./${LIBDIR}" -name "*.a" -delete

  # Refactor internal hierarchy: Move misc scripts and prepare PKI structures
  mv -f ./${TLSDIR}/misc/* ./${BINDIR}/
  install -d -m 0755 "./${TLSDIR}/${CONFDIR}"
  install -d -m 0755 "./${PKIDIR}/CA" "./${PKIDIR}/CA/certs" "./${PKIDIR}/CA/crl" "./${PKIDIR}/CA/newcerts"
  install -d -m 0700 "./${PKIDIR}/CA/private"

  # Update openssl.cnf to support modular includes from conf.d
  sed -i '/#.include filename/a \\n# Includes custom configuration\n.include '"${OPENSSL_BASE}/${TLSDIR}/${CONFDIR}" ./${TLSDIR}/openssl.cnf
  if ! grep -qF ".include ${OPENSSL_BASE}/${TLSDIR}/${CONFDIR}" ./${TLSDIR}/openssl.cnf; then
    die 6 "Failed to inject conf.d .include directive into ${TLSDIR}/openssl.cnf."
  fi
  popd &>/dev/null

  # Fix library naming, SONAMEs, and DT_RPATHs to support side-by-side isolation
  pushd ".${OPENSSL_BASE}/${LIBDIR}" &>/dev/null
  # 1. Rename pkgconfig files to include the version tag (e.g. libcrypto41.pc)
  mv pkgconfig/libcrypto.pc "pkgconfig/libcrypto${OPENSSL_SONAME}.pc"
  mv pkgconfig/libssl.pc "pkgconfig/libssl${OPENSSL_SONAME}.pc"
  mv pkgconfig/openssl.pc "pkgconfig/openssl${OPENSSL_SONAME}.pc"

  # 2. Update internal .pc content so downstream apps request the tagged names
  sed -i "s|libcrypto$|libcrypto${OPENSSL_SONAME}|;s|-lcrypto|-lcrypto${OPENSSL_SONAME}|" "pkgconfig/libcrypto${OPENSSL_SONAME}.pc"
  sed -i "s|libssl$|libssl${OPENSSL_SONAME}|;s|-lssl|-lssl${OPENSSL_SONAME}|;s|libcrypto|libcrypto${OPENSSL_SONAME}|g" "pkgconfig/libssl${OPENSSL_SONAME}.pc"
  sed -i "s|libssl libcrypto|libssl${OPENSSL_SONAME} libcrypto${OPENSSL_SONAME}|" "pkgconfig/openssl${OPENSSL_SONAME}.pc"

  # 3. Patch internal SONAME metadata so the loader sees 'libcrypto<tag>.so'
  patchelf --set-soname "libssl${OPENSSL_SONAME}.so" "libssl.so.${OPENSSL_VERSION_BASE}"
  patchelf --set-soname "libcrypto${OPENSSL_SONAME}.so" "libcrypto.so.${OPENSSL_VERSION_BASE}"

  # 4. Repoint internal linkage so libssl finds libcrypto<tag>.so and enforce DT_RPATH
  patchelf --replace-needed "libcrypto.so.${OPENSSL_VERSION_BASE}" "libcrypto${OPENSSL_SONAME}.so" "libssl.so.${OPENSSL_VERSION_BASE}"
  # --force-rpath preserves DT_RPATH (without it, patchelf rewrites DT_RPATH to DT_RUNPATH)
  patchelf --force-rpath --set-rpath "${OPENSSL_BASE}/${LIBDIR}" "libssl.so.${OPENSSL_VERSION_BASE}"
  patchelf --force-rpath --set-rpath "${OPENSSL_BASE}/${LIBDIR}" "libcrypto.so.${OPENSSL_VERSION_BASE}"

  # Symlinking
  # 5. Rename files on disk to match the new SONAMEs
  mv -f "libcrypto.so.${OPENSSL_VERSION_BASE}" "libcrypto${OPENSSL_SONAME}.so"
  mv -f "libssl.so.${OPENSSL_VERSION_BASE}" "libssl${OPENSSL_SONAME}.so"

  # 6. Reconstruct the symlink chain for standard linker lookup
  ln -sf "libssl${OPENSSL_SONAME}.so" "libssl.so.${OPENSSL_VERSION}"
  ln -sf "libcrypto${OPENSSL_SONAME}.so" "libcrypto.so.${OPENSSL_VERSION}"
  ln -sf "libssl.so.${OPENSSL_VERSION}" "libssl.so.${OPENSSL_VERSION_BASE}"
  ln -sf "libcrypto.so.${OPENSSL_VERSION}" "libcrypto.so.${OPENSSL_VERSION_BASE}"
  ln -sf "libssl.so.${OPENSSL_VERSION_BASE}" libssl.so
  ln -sf "libcrypto.so.${OPENSSL_VERSION_BASE}" libcrypto.so

  # Diagnostic Audit: Print ELF metadata to confirm patching
  readelf -d "libcrypto${OPENSSL_SONAME}.so" | grep -E 'RUNPATH|RPATH|SONAME|NEEDED|SYMBOLIC' || true
  readelf -d "libssl${OPENSSL_SONAME}.so" | grep -E 'RUNPATH|RPATH|SONAME|NEEDED|SYMBOLIC' || true
  popd &>/dev/null

  # Binary Linkage Fix: Ensure the openssl binary uses isolated libraries and DT_RPATH
  pushd ".${OPENSSL_BASE}/bin/" &>/dev/null
  patchelf --replace-needed "libssl.so.${OPENSSL_VERSION_BASE}" "libssl${OPENSSL_SONAME}.so" openssl
  patchelf --replace-needed "libcrypto.so.${OPENSSL_VERSION_BASE}" "libcrypto${OPENSSL_SONAME}.so" openssl
  patchelf --force-rpath --set-rpath "${OPENSSL_BASE}/${LIBDIR}" openssl

  readelf -d openssl | grep -E 'RUNPATH|RPATH|SONAME|NEEDED' || true
  popd &>/dev/null

  # Module Patching: Patch non-FIPS providers/engines (e.g., 'legacy.so').
  # Skip 'fips.so' because modifying its ELF headers invalidates the HMAC in fipsmodule.cnf.
  local -a _mod_dirs=()
  if [[ -d ".${OPENSSL_BASE}/${LIBDIR}/ossl-modules" ]]; then
    _mod_dirs+=(".${OPENSSL_BASE}/${LIBDIR}/ossl-modules")
  fi
  if [[ -d ".${OPENSSL_BASE}/${LIBDIR}/engines-${OPENSSL_VERSION_BASE}" ]]; then
    _mod_dirs+=(".${OPENSSL_BASE}/${LIBDIR}/engines-${OPENSSL_VERSION_BASE}")
  fi
  if [[ ${#_mod_dirs[@]} -gt 0 ]]; then
    while IFS= read -r -d '' _mod; do
      patchelf --replace-needed "libcrypto.so.${OPENSSL_VERSION_BASE}" "libcrypto${OPENSSL_SONAME}.so" "${_mod}" 2>/dev/null || :
      patchelf --replace-needed "libssl.so.${OPENSSL_VERSION_BASE}" "libssl${OPENSSL_SONAME}.so" "${_mod}" 2>/dev/null || :
      patchelf --force-rpath --set-rpath "${OPENSSL_BASE}/${LIBDIR}" "${_mod}"
    done < <(find "${_mod_dirs[@]}" -name "*.so" ! -name "fips.so" -type f -print0)
  fi

  # Populate cacerts as reference ca-bundle
  pushd ".${OPENSSL_BASE}" &>/dev/null
  install_cacert
  popd &>/dev/null
}

# packaging: Creates the final distribution tarball (ARCHIVE and ALL modes)
# Target archive contains the installation prefix (e.g. /opt) and any
# system registration files created in ./etc during the patching phase.
packaging() {
  if [[ "$BUILD_MODE_INPUT" == "ARCHIVE" ]] || [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
    echo "Generating Archive of binaries: ${OPENSSL_BIN_ARCH}"
    # Dynamic discovery of the installation root (handles /opt, /var, etc.)
    local install_root
    install_root=$(echo "${OPENSSL_BASE}" | cut -d/ -f2)
    tar -C "${BUILD_FOLDER}" -Jcf "${OPENSSL_BIN_ARCH}" etc "${install_root}"
  fi
}

# --- Main Entry Point ---
# Orchestrates the build sequence from config parsing down to result generation
main() {
  parse_args "$@"
  validate_input
  check_prerequisites
  setup_build_env
  prepare_sources # Redundant in RPM/ALL modes

  if [[ "$BUILD_MODE_INPUT" == "ARCHIVE" ]]; then
    # Archive Mode performs the entire lifecycle in one pass
    compile_source
    install_to_staging
    apply_post_install
    packaging
  elif [[ "$BUILD_MODE_INPUT" == "RPM" ]] || [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
    # RPM/ALL Mode: Strictly decoupled phases called by the SPEC file stages
    if [[ "$ACTION_INPUT" == "build" ]]; then
      compile_source
    elif [[ "$ACTION_INPUT" == "install" ]]; then
      install_to_staging
      apply_post_install
      # Extra step for ALL mode: generate the tarball during installation
      if [[ "$BUILD_MODE_INPUT" == "ALL" ]]; then
        packaging
        # Clean up registration files so they don't leak into the RPM payload
        # (The RPM should remain identical across RPM and ALL modes)
        rm -rf "${BUILD_FOLDER:?}/etc"
      fi
    fi
  fi
}

# Initialize execution with CLI arguments
main "$@"
