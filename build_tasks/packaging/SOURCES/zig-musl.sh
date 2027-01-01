#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/zig-musl.sh
# Purpose:     Multi-call Zig wrapper providing static musl compilation,
#              Windows PE cross-compilation, static C/SQLite archiving, Cargo
#              environment setup, and legacy ELF/PE verification forwarding.
#
# Objectives:
#   Provide hermetic C/C++/linker/archiver shims over Zig (`zig cc`, `zig c++`,
#   `zig ar`, `zig ranlib`) so Go CGO and Rust builds emit static musl Linux or
#   Windows GNU binaries without host glibc/toolchain leakage.
#
# Core Components:
#   - find_zig()      : Locates zig across $PATH and standard enterprise paths.
#   - cargo           : Exports CARGO_TARGET_* / CC_* / CXX_* / AR_* and runs cargo.
#   - build-sqlite    : Compiles static `libsqlite3.a` from amalgamation source.
#   - build-openssl   : Static cross-compile + install for OpenSSL (musl via Zig / Windows mingw64).
#   - build-autotools : Static cross-compile + install for autotools C libraries.
#   - check/check-win : Legacy verification aliases delegating to `pkg-verify.sh`.
#   - ar/ranlib/cc/c++: Multi-call compiler/linker dispatcher normalizing targets.
#
# Functionality & Data Flows:
#   1. Resolves ZIG_BIN up front; falls back to $CC/$CXX/$AR/MinGW when appropriate.
#   2. Subcommand dispatch (`$1`) routes `cargo`, `build-sqlite`, `build-autotools`,
#      or `check*`; otherwise argv[0]/`$1` acts as `ar`, `ranlib`, `c++`, or `cc`.
#   3. Compiler dispatch strips incompatible flags (`-Wl,--unresolved-symbols*`),
#      deduplicates `--target`/`-target` args, and execs `zig <subcmd> -target ...`.
#
# Synopsis:
#   1. Cargo Build Wrapper:
#        zig-musl.sh cargo <cargo_subcommand> [cargo_flags...]
#        -> Automatically detects target triple, sets CARGO_TARGET_<KEY>_RUSTFLAGS,
#           CC_<target>, CXX_<target>, and AR_<target>, then invokes cargo.
#           Seamlessly handles both Linux musl and Windows PE targets.
#
#   2. Static SQLite Amalgamation Helper:
#        zig-musl.sh build-sqlite <target_triple> <sqlite_src_dir> <out_libdir> [cflags...]
#        -> Compiles sqlite3.c and archives libsqlite3.a via Zig for the target.
#
#   2a. Static OpenSSL Cross-Compile Helper:
#        zig-musl.sh build-openssl <target_triple> <openssl_src_dir> <install_dir> [configure_args...]
#        -> Builds static libcrypto.a/libssl.a in an isolated temp copy of a clean/unconfigured
#           <openssl_src_dir> (Linux musl via Zig, Windows x86_64 via mingw64) and installs into <install_dir>.
#
#   3. Static Autotools C Library Helper:
#        zig-musl.sh build-autotools <target_triple> <src_dir> <install_dir> [configure_args...]
#        -> Cross-compiles an autotools C project statically via Zig and installs into <install_dir>.
#
#   4. Linux / Windows Binary Verification (delegated to pkg-verify.sh):
#        pkg-verify.sh check <binary_path> [expected_version_string] [version_flag]
#        pkg-verify.sh check-win <pe_binary_path>
#
#   5. Multi-call Compiler / Linker / Archiver:
#        Invoked directly as a linker, compiler, or archiver (via symlink or argument):
#        - ar                  -> runs 'zig ar "$@"' (or $AR)
#        - ranlib              -> runs 'zig ranlib "$@"' (or $RANLIB)
#        - c++ | *clang++*     -> runs 'zig c++ -target <arch>-<os> "$@"' (or $CXX)
#        - cc  | * (default)   -> runs 'zig cc  -target <arch>-<os> "$@"' (or $CC)
#
# Environment Variables:
#   TARGET_TRIPLE : Target Rust triple (e.g. x86_64-unknown-linux-musl, x86_64-pc-windows-gnu)
#   TARGET_ARCH   : Target architecture (e.g. x86_64, aarch64; defaults to uname -m)
#   CC / CXX / AR : Fallback toolchain commands honored if Zig is not found in PATH
# ==============================================================================
set -eo pipefail

# ------------------------------------------------------------------------------
# 0. Toolchain Discovery
# ------------------------------------------------------------------------------
CMD="$(basename "$0")"

# Locate zig binary across PATH and standard enterprise system locations
find_zig() {
  if command -v zig > /dev/null 2>&1; then
    command -v zig
  elif [ -x "/var/opt/zig/zig" ]; then
    echo "/var/opt/zig/zig"
  elif [ -x "/u01/zig/zig" ]; then
    echo "/u01/zig/zig"
  elif [ -x "/usr/local/bin/zig" ]; then
    echo "/usr/local/bin/zig"
  elif [ -x "/opt/zig/zig" ]; then
    echo "/opt/zig/zig"
  else
    echo ""
  fi
}

ZIG_BIN="$(find_zig)"

# ------------------------------------------------------------------------------
# 1. Cargo Wrapper Subcommand
# ------------------------------------------------------------------------------
# Ingests cargo arguments, resolves target triple, sets musl/windows environment
# variables, and executes cargo with zig-musl configured as linker and C/C++ compiler.
if [ "$1" = "cargo" ]; then
  shift

  # Dynamically detect target triple from CLI args if not already exported
  if [ -z "$TARGET_TRIPLE" ]; then
    prev=""
    for arg in "$@"; do
      if [[ "$arg" == --target=* ]]; then
        TARGET_TRIPLE="${arg#--target=}"
      elif [ "$prev" = "--target" ]; then
        TARGET_TRIPLE="$arg"
      fi
      prev="$arg"
    done
  fi
  TARGET_TRIPLE="${TARGET_TRIPLE:-${TARGET_ARCH:-$(uname -m)}-unknown-linux-musl}"
  TARGET_SNAKE=$(echo "${TARGET_TRIPLE}" | tr '-' '_')
  CARGO_TARGET_KEY=$(echo "${TARGET_TRIPLE}" | tr '[:lower:]-' '[:upper:]_')

  SELF="$(readlink -f "$0")"
  if [ ! -x "${SELF}" ]; then
    echo "ERROR: ${SELF} must be executable (+x) for cargo wrapper mode!" >&2
    exit 1
  fi
  export TARGET_TRIPLE

  if [[ "$TARGET_TRIPLE" == *windows* ]]; then
    # For Rust Windows target, allow cargo to link via MinGW GCC if available
    WIN_ARCH_PREFIX="${TARGET_TRIPLE%%-*}"
    if command -v "${WIN_ARCH_PREFIX}-w64-mingw32-gcc" > /dev/null 2>&1; then
      export "CC_${TARGET_SNAKE}=${WIN_ARCH_PREFIX}-w64-mingw32-gcc"
      export "CXX_${TARGET_SNAKE}=${WIN_ARCH_PREFIX}-w64-mingw32-g++"
      export "AR_${TARGET_SNAKE}=${WIN_ARCH_PREFIX}-w64-mingw32-ar"
    fi
  else
    export "CARGO_TARGET_${CARGO_TARGET_KEY}_RUSTFLAGS=-C linker=${SELF} -C link-self-contained=no${RUSTFLAGS:+ ${RUSTFLAGS}}"
    # Cargo ignores CARGO_TARGET_<KEY>_RUSTFLAGS whenever RUSTFLAGS is set in env.
    unset RUSTFLAGS
    export "CC_${TARGET_SNAKE}=${SELF}"
    export "TARGET_CC=${SELF}"
    export "CXX_${TARGET_SNAKE}=${SELF} c++"
    export "TARGET_CXX=${SELF} c++"
    export "AR_${TARGET_SNAKE}=${SELF} ar"
    export "TARGET_AR=${SELF} ar"
  fi

  exec cargo "$@"
fi

# ------------------------------------------------------------------------------
# 2. Static SQLite Amalgamation Helper
# ------------------------------------------------------------------------------
if [ "$1" = "build-sqlite" ]; then
  shift
  CC_TARGET="$1"
  SQLITE_SRC="$2"
  OUT_LIBDIR="$3"
  shift 3 || {
    echo "Usage: $(basename "$0") build-sqlite <target_triple> <sqlite_src_dir> <out_libdir> [cflags...]" >&2
    exit 1
  }
  if [ -z "$ZIG_BIN" ]; then
    echo "ERROR: zig compiler not found in PATH for build-sqlite!" >&2
    exit 1
  fi
  if [ ! -f "${SQLITE_SRC}/sqlite3.c" ]; then
    echo "ERROR: sqlite3.c not found in '${SQLITE_SRC}'!" >&2
    exit 1
  fi
  mkdir -p "${OUT_LIBDIR}"
  rm -f -- "${OUT_LIBDIR}/libsqlite3.a" "${OUT_LIBDIR}/sqlite3.o"
  "$ZIG_BIN" cc -target "${CC_TARGET}" "$@" -c "${SQLITE_SRC}/sqlite3.c" -o "${OUT_LIBDIR}/sqlite3.o"
  "$ZIG_BIN" ar rcs "${OUT_LIBDIR}/libsqlite3.a" "${OUT_LIBDIR}/sqlite3.o"
  exit 0
fi

# ------------------------------------------------------------------------------
# 2a. Static OpenSSL Cross-Compile Helper (Linux musl via Zig / Windows mingw64)
# ------------------------------------------------------------------------------
if [ "$1" = "build-openssl" ]; then
  shift
  OSSL_TARGET="$1"
  OSSL_SRC="$2"
  INSTALL_DIR="$3"
  shift 3 || {
    echo "Usage: $(basename "$0") build-openssl <target_triple> <openssl_src_dir> <install_dir> [configure_args...]" >&2
    exit 1
  }
  if [ -z "$OSSL_TARGET" ] || [ -z "$INSTALL_DIR" ]; then
    echo "ERROR: build-openssl requires non-empty <target_triple> and <install_dir>!" >&2
    exit 1
  fi
  if [ ! -f "${OSSL_SRC}/Configure" ]; then
    echo "ERROR: OpenSSL Configure script not found in '${OSSL_SRC}'!" >&2
    exit 1
  fi
  _inst_real="$(realpath -m -- "$INSTALL_DIR")"
  _src_real="$(realpath -m -- "$OSSL_SRC")"
  case "$_inst_real" in
    ""|"/"|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/sys"|"/tmp"|"/u01"|"/usr"|"/var")
      echo "ERROR: Refusing unsafe INSTALL_DIR '${INSTALL_DIR}' (resolved: '${_inst_real}')!" >&2
      exit 1
      ;;
  esac
  if [ "$_inst_real" = "$_src_real" ]; then
    echo "ERROR: INSTALL_DIR must not equal OSSL_SRC ('${_src_real}')!" >&2
    exit 1
  fi
  rm -rf -- "${_inst_real}"
  mkdir -p "${_inst_real}"
  # Build inside an isolated copy so Linux and Windows targets never share generated headers.
  _ossl_work="$(mktemp -d)"
  trap 'rm -rf -- "${_ossl_work}"' EXIT
  cp -a "${_src_real}" "${_ossl_work}/src"
  SELF="$(readlink -f "$0")"
  # Prefer isolated perl-cs (/opt/lib/perl5/bin/perl) when available.
  _ossl_perl="${PERL:-}"
  if [ -z "$_ossl_perl" ]; then
    if [ -x "/opt/lib/perl5/bin/perl" ]; then
      _ossl_perl="/opt/lib/perl5/bin/perl"
    else
      _ossl_perl="$(command -v perl || true)"
    fi
  fi
  [ -n "$_ossl_perl" ] && [ -x "$_ossl_perl" ] || {
    echo "ERROR: perl not found for OpenSSL Configure (install perl-cs or perl-interpreter)!" >&2
    exit 1
  }
  _ossl_perl_dir="$(dirname "$_ossl_perl")"
  if [[ "$OSSL_TARGET" == *windows* ]] || [[ "$OSSL_TARGET" == *mingw* ]]; then
    _win_arch="${OSSL_TARGET%%-*}"
    case "$_win_arch" in
      x86_64) _ossl_cfg_target="mingw64" ;;
      *) echo "ERROR: Unsupported Windows OpenSSL architecture '${_win_arch}' (expected x86_64)!" >&2; exit 1 ;;
    esac
    _win_prefix="${_win_arch}-w64-mingw32"
    command -v "${_win_prefix}-gcc" >/dev/null 2>&1 || {
      echo "ERROR: ${_win_prefix}-gcc not found in PATH for build-openssl!" >&2
      exit 1
    }
    (
      cd "${_ossl_work}/src"
      unset CC AR RANLIB CFLAGS LDFLAGS
      PATH="${_ossl_perl_dir}:${PATH}" \
      PERL="${_ossl_perl}" \
      ./Configure "${_ossl_cfg_target}" \
        --cross-compile-prefix="${_win_prefix}-" \
        --prefix="${_inst_real}" \
        --libdir=lib \
        no-shared no-tests no-dso no-engine no-async no-zlib \
        "$@"
      PATH="${_ossl_perl_dir}:${PATH}" make -j"$(nproc)" build_libs
      PATH="${_ossl_perl_dir}:${PATH}" make install_dev
    )
  else
    if [ -z "$ZIG_BIN" ]; then
      echo "ERROR: zig compiler not found in PATH for build-openssl!" >&2
      exit 1
    fi
    _o_arch="${OSSL_TARGET%%-*}"
    _wrap="${_ossl_work}/wrap"
    mkdir -p "${_wrap}"
    cat > "${_wrap}/cc" <<EOF_CC
#!/bin/sh
exec bash "${SELF}" cc -target "${OSSL_TARGET}" "\$@"
EOF_CC
    cat > "${_wrap}/ar" <<EOF_AR
#!/bin/sh
exec bash "${SELF}" ar "\$@"
EOF_AR
    cat > "${_wrap}/ranlib" <<EOF_RL
#!/bin/sh
exec bash "${SELF}" ranlib "\$@"
EOF_RL
    chmod 0755 "${_wrap}/cc" "${_wrap}/ar" "${_wrap}/ranlib"
    (
      cd "${_ossl_work}/src"
      PATH="${_ossl_perl_dir}:${PATH}" \
      PERL="${_ossl_perl}" \
      CC="${_wrap}/cc" \
      AR="${_wrap}/ar" \
      RANLIB="${_wrap}/ranlib" \
      CFLAGS="${CFLAGS:--O2 -fPIC}" \
      ./Configure "linux-${_o_arch}" \
        --prefix="${_inst_real}" \
        --openssldir=/etc/pki/tls \
        --libdir=lib \
        no-shared no-tests no-dso no-engine no-async no-zlib \
        "$@"
      PATH="${_ossl_perl_dir}:${PATH}" make -j"$(nproc)" build_libs
      PATH="${_ossl_perl_dir}:${PATH}" make install_dev
    )
  fi
  exit 0
fi

# ------------------------------------------------------------------------------
# 2b. Static Autotools Cross-Compile Helper
# ------------------------------------------------------------------------------
if [ "$1" = "build-autotools" ]; then
  shift
  CC_TARGET="$1"
  CLIB_SRC="$2"
  INSTALL_DIR="$3"
  shift 3 || {
    echo "Usage: $(basename "$0") build-autotools <target_triple> <src_dir> <install_dir> [configure_args...]" >&2
    exit 1
  }
  if [ -z "$ZIG_BIN" ]; then
    echo "ERROR: zig compiler not found in PATH for build-autotools!" >&2
    exit 1
  fi
  if [ -z "$CC_TARGET" ] || [ -z "$INSTALL_DIR" ]; then
    echo "ERROR: build-autotools requires non-empty <target_triple> and <install_dir>!" >&2
    exit 1
  fi
  # Reject path traversal or separators in CC_TARGET before constructing CLIB_BUILD
  case "$CC_TARGET" in
    */*|*..*|-*)
      echo "ERROR: Unsafe CC_TARGET '${CC_TARGET}'!" >&2
      exit 1
      ;;
  esac
  # Canonicalize and guard against destructive rm -rf on shallow/system paths or CLIB_SRC
  _inst_real="$(realpath -m -- "$INSTALL_DIR")"
  _src_real="$(realpath -m -- "$CLIB_SRC")"
  case "$_inst_real" in
    ""|"/"|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/sys"|"/tmp"|"/u01"|"/usr"|"/var")
      echo "ERROR: Refusing unsafe INSTALL_DIR '${INSTALL_DIR}' (resolved: '${_inst_real}')!" >&2
      exit 1
      ;;
  esac
  if [ "$_inst_real" = "$_src_real" ]; then
    echo "ERROR: INSTALL_DIR must not equal CLIB_SRC ('${_src_real}')!" >&2
    exit 1
  fi
  if [ ! -f "${CLIB_SRC}/configure" ]; then
    echo "ERROR: configure script not found in '${CLIB_SRC}'!" >&2
    exit 1
  fi
  CLIB_BUILD="${_src_real}/build-${CC_TARGET}"
  INSTALL_DIR="${_inst_real}"
  rm -rf -- "${CLIB_BUILD}" "${INSTALL_DIR}"
  mkdir -p "${CLIB_BUILD}" "${INSTALL_DIR}"
  pushd "${CLIB_BUILD}" >/dev/null
  # Map Zig Windows target triple (*-windows-gnu) to autotools/config.sub host (*-w64-mingw32)
  AUTOTOOLS_HOST="${CC_TARGET}"
  case "${CC_TARGET}" in
    *-windows-gnu) AUTOTOOLS_HOST="${CC_TARGET%%-*}-w64-mingw32" ;;
  esac
  # Default -fPIC so generated static archives link cleanly under Linux CGO -static-pie
  _build_log="${CLIB_BUILD}/build.log"
  if ! (
    CC="${ZIG_BIN} cc -target ${CC_TARGET}" \
    CXX="${ZIG_BIN} c++ -target ${CC_TARGET}" \
    AR="${ZIG_BIN} ar" \
    RANLIB="${ZIG_BIN} ranlib" \
    CFLAGS="${CFLAGS:--O2 -fPIC}" \
    "${CLIB_SRC}/configure" --host="${AUTOTOOLS_HOST}" \
      --prefix="${INSTALL_DIR}" \
      --libdir="${INSTALL_DIR}/lib" \
      --enable-static \
      --disable-shared \
      "$@" && \
    make -j"$(nproc)" && \
    make install
  ) >"${_build_log}" 2>&1; then
    echo "ERROR: autotools build failed for '${CLIB_SRC}' (target: ${CC_TARGET}); last 80 log lines:" >&2
    tail -n 80 "${_build_log}" >&2 || true
    exit 1
  fi
  popd >/dev/null
  exit 0
fi

# ------------------------------------------------------------------------------
# 3. Binary Verification Forwarding (canonical implementation in pkg-verify.sh)
# ------------------------------------------------------------------------------
if [ "$1" = "check" ] || [ "$1" = "check-win" ]; then
  SCRIPT_DIR="$(cd "$(dirname "$0")" &>/dev/null && pwd)"
  if [ -x "${SCRIPT_DIR}/pkg-verify.sh" ]; then
    exec "${SCRIPT_DIR}/pkg-verify.sh" "$@"
  elif [ -f "${SCRIPT_DIR}/pkg-verify.sh" ]; then
    exec bash "${SCRIPT_DIR}/pkg-verify.sh" "$@"
  else
    echo "ERROR: '$1' requires pkg-verify.sh in '${SCRIPT_DIR}'!" >&2
    exit 1
  fi
fi

# ------------------------------------------------------------------------------
# 4. Archiver / Ranlib Dispatch
# ------------------------------------------------------------------------------
if [[ "$CMD" =~ (^|[-_])ar([.-]|$) ]] || [ "$1" = "ar" ]; then
  [ "$1" = "ar" ] && shift
  if [ -n "$ZIG_BIN" ]; then
    exec "$ZIG_BIN" ar "$@"
  elif [ -n "$AR" ]; then
    echo "NOTICE: zig not found; honoring AR=${AR}" >&2
    exec "$AR" "$@"
  elif command -v ar > /dev/null 2>&1; then
    exec ar "$@"
  else
    echo "ERROR: Neither zig nor ar found in PATH!" >&2
    exit 1
  fi
fi

if [[ "$CMD" =~ (^|[-_])ranlib([.-]|$) ]] || [ "$1" = "ranlib" ]; then
  [ "$1" = "ranlib" ] && shift
  if [ -n "$ZIG_BIN" ]; then
    exec "$ZIG_BIN" ranlib "$@"
  elif [ -n "$RANLIB" ]; then
    echo "NOTICE: zig not found; honoring RANLIB=${RANLIB}" >&2
    exec "$RANLIB" "$@"
  elif command -v ranlib > /dev/null 2>&1; then
    exec ranlib "$@"
  else
    exit 0
  fi
fi

# ------------------------------------------------------------------------------
# 5. C++ / C Compiler Dispatch
# ------------------------------------------------------------------------------
if [[ "$CMD" =~ (^|[-_])(c\+\+|g\+\+|clang\+\+)([.-]|$) ]] || [ "$1" = "c++" ]; then
  [ "$1" = "c++" ] && shift
  SUB_CMD="c++"
  FALLBACK_CC="${CXX:-g++}"
else
  [ "$1" = "cc" ] && shift
  SUB_CMD="cc"
  FALLBACK_CC="${CC:-gcc}"
fi

# ------------------------------------------------------------------------------
# 6. C Compiler / Linker Dispatch with Target Triple Normalization
# ------------------------------------------------------------------------------
# Normalizes architecture and OS target (linux-musl or windows-gnu), avoiding
# redundant flags and dispatching to Zig or honoring $CC / $CXX fallback.
ARCH="${TARGET_ARCH:-$(uname -m)}"
TARGET_OS="linux-musl"
if [[ "$TARGET_TRIPLE" == *windows* ]] || [[ "$TARGET_TRIPLE" == *mingw* ]]; then
  TARGET_OS="windows-gnu"
fi

ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --target=* | -target=*)
      TARGET_VAL="${1#*=}"
      if [[ "$TARGET_VAL" == *windows* ]] || [[ "$TARGET_VAL" == *mingw* ]]; then
        DETECTED_ARCH="${TARGET_VAL%%-*}"
        [ -n "$DETECTED_ARCH" ] && ARCH="$DETECTED_ARCH"
        TARGET_OS="windows-gnu"
      elif [[ "$TARGET_VAL" == *musl* ]] || [[ "$TARGET_VAL" == *-unknown-* ]] || [[ "$TARGET_VAL" == *linux* ]]; then
        DETECTED_ARCH="${TARGET_VAL%%-*}"
        [ -n "$DETECTED_ARCH" ] && ARCH="$DETECTED_ARCH"
        TARGET_OS="linux-musl"
      else
        ARGS+=("$1")
      fi
      shift
      ;;
    --target | -target)
      if [ -n "$2" ] && [[ "$2" == *windows* || "$2" == *mingw* ]]; then
        DETECTED_ARCH="${2%%-*}"
        [ -n "$DETECTED_ARCH" ] && ARCH="$DETECTED_ARCH"
        TARGET_OS="windows-gnu"
        shift 2
      elif [ -n "$2" ] && [[ "$2" == *musl* || "$2" == *-unknown-* || "$2" == *linux* ]]; then
        DETECTED_ARCH="${2%%-*}"
        [ -n "$DETECTED_ARCH" ] && ARCH="$DETECTED_ARCH"
        TARGET_OS="linux-musl"
        shift 2
      else
        ARGS+=("$1")
        shift
      fi
      ;;
    -Wl,--unresolved-symbols*)
      shift
      ;;
    *)
      ARGS+=("$1")
      shift
      ;;
  esac
done

if [ -n "$ZIG_BIN" ]; then
  exec "$ZIG_BIN" "${SUB_CMD}" -target "${ARCH}-${TARGET_OS}" "${ARGS[@]}"
elif [ -n "$CC" ] && [ "$SUB_CMD" = "cc" ]; then
  echo "NOTICE: zig not found; honoring CC=${CC}" >&2
  exec "$CC" "${ARGS[@]}"
elif [ -n "$CXX" ] && [ "$SUB_CMD" = "c++" ]; then
  echo "NOTICE: zig not found; honoring CXX=${CXX}" >&2
  exec "$CXX" "${ARGS[@]}"
elif command -v "$FALLBACK_CC" > /dev/null 2>&1; then
  echo "NOTICE: zig not found; falling back to system ${FALLBACK_CC}" >&2
  exec "$FALLBACK_CC" "${ARGS[@]}"
else
  echo "ERROR: zig compiler not found in PATH (/var/opt/zig, /u01/zig, /usr/local/bin, /opt/zig) and no CC fallback available!" >&2
  exit 1
fi
