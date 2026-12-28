#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-make.sh
# Purpose:     Universal package scaffold generator for Rust, Go, and Python specs.
# Applicability: Static musl RPM/Deb/Tarball (Rust/Go) & EL8+ PEP 517 Python RPMs.
#
# Objectives:
#   Generate ready-to-build <topdir>/SPECS/<name>-xg.spec files, canonical
#   -src.zip source archives, and systemd daemon files from master TEMPLATE/
#   templates with zero manual boilerplate (shared helpers load directly from
#   TEMPLATE/SOURCES via %{_xg_tpl_src}).
#
# Core Components:
#   - Section 1 (CLI Parser)         : Collects platform, metadata, CGO/SQLite, exclusion & daemon options.
#   - Section 2 (Validation)         : Normalizes & validates platform, names, paths, --exclude targets, goipath & git hash.
#   - Section 3 (Source Repackaging) : Repackages arbitrary source tarballs/zips into canonical `<name>-main/` zips.
#   - Section 4 (Daemon Setup)       : Shared helpers load directly from TEMPLATE/SOURCES/; sets daemon output paths.
#   - Section 5 (Python Renderer)    : Substitutes template placeholders, renders daemon configs & target gates.
#   - Section 6 (rpmlint & Summary)  : Runs rpmspec/rpmlint validation and prints build instructions.
#
# Functionality & Data Flows:
#   1. Parses CLI flags -> validates required args and normalizes derived metadata.
#   2. Optionally converts `--source-arch` to `<topdir>/SOURCES/<name>-<ver>-<hash>-src.zip`.
#   3. Exports normalized PKG_* env vars -> inline Python renders TEMPLATE/SPECS/pkg-<platform>-template-xg.spec
#      and template.{service,sysusers.conf,tmpfiles.conf,env}.
#   4. Validates generated spec with `rpmspec` / `rpmlint` and outputs ready-to-run `rpmbuild` commands.
#
# Synopsis:
#   pkg-make.sh --platform <rust|go|python> --name <pkg> --version <ver> [options]
#
# Required Options:
#   --platform <rust|go|python> : Target language compilation ecosystem
#   --name <package>            : Package name (lowercase alphanumeric + hyphens)
#   --version <version>         : Upstream semantic version (e.g. 1.4.0)
#
# Source Options (at least one recommended):
#   --repo-url <url>            : Upstream repository URL (e.g. https://github.com/owner/repo)
#   --source-arch <path>        : Path to source archive (.zip, .tar.gz, .tar.xz)
#   --git-hash <hash>           : Short commit hash (auto-detected if omitted)
#
# Package Metadata Options:
#   --release <number>          : Package release revision number (default: 1)
#   --summary <summary>         : Short single-line summary
#   --description <desc>        : Detailed description (or @path/to/desc.txt)
#   --license <spdx>            : SPDX license identifier (default: Apache-2.0)
#   --group <group>             : RPM package group (default: Applications/System)
#   --buildrequires <pkg...>    : Additional BuildRequires packages (space/multi-flag)
#   --requires <pkg...>         : Additional runtime Requires packages (space/multi-flag)
#   --deb-depends <pkg...>      : Additional Debian runtime dependencies (e.g. "systemd (>= 239)")
#   --exclude <targets...>      : Exclude packaging targets (windows, deb, rpm, archive)
#
# Daemon & Service Scaffolding:
#   --daemon                    : Scaffolds .service, .sysusers.conf, .tmpfiles.conf, .env
#                                 and activates systemd integration in the specfile
#
# Database & Native Library Options:
#   --sqlite                    : Enables embedded SQLite amalgamation (use_sqlite 1)
#
# Go Specific Options:
#   --cgo                       : Enables CGO static musl compilation (use_cgo 1)
#   --bundled-c-lib             : Enables bundled static C library (e.g. libxcrypt)
#   --goipath <path>            : Go import path (defaults to repo-url without https://)
#   --cmd-path <path>           : Relative package path to main package (default: .)
#   --tags <tags>               : Go build tags (e.g. "libsqlite3")
#
# Rust Specific Options:
#   --features <features>       : Cargo feature flags (e.g. "clipboard,pcre2")
#
# Python Specific Options:
#   --pyver <X.Y>               : Default Python version (default: 3.13)
#   --py-isolated               : Target isolated /opt/lib/pythonXXX runtime (pythonXXX-cs; py_isolated 1)
#   --py-prefix <dir>           : Custom Python prefix (default: /opt/lib/pythonXXX when isolated)
#   --py-owner <user>           : Non-root owner for %defattr (default: root)
#   --py-group <group>          : Group owner for %defattr (default: root)
#   --bundled-app               : Bundle full PyPI closure into /opt/<name> venv (is_bundled_app 1)
#   --allow-isolated-build      : Enable ephemeral /tmp PEP 517 backend build (allow_isolated_build 1)
#   --iso-deps                  : Link /opt/lib/<dep> isolated C libs (use_iso_deps 1)
#   --libdep1 <dir>             : Isolated C lib directory under /opt/lib (e.g. libgit2)
#   --libpkg1 <pkg>             : pkg-config package name for --libdep1
# ==============================================================================
set -eo pipefail

TOPDIR="${RPM_TOPDIR:-/usr/src/redhat}"
SPECS_DIR="${TOPDIR}/SPECS"
SOURCES_DIR="${TOPDIR}/SOURCES"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
TEMPLATE_ROOT="$(cd "${SCRIPT_DIR}/.." &>/dev/null && pwd)"
TEMPLATE_SPECS_DIR="${TEMPLATE_ROOT}/SPECS"
TEMPLATE_SOURCES_DIR="${TEMPLATE_ROOT}/SOURCES"

PLATFORM=""
NAME=""
VERSION=""
RELEASE="1"
REPO_URL=""
SOURCE_ARCH=""
SUMMARY=""
SUMMARY_SET=0
DESC=""
LICENSE="Apache-2.0"
GROUP="Applications/System"
GROUP_SET=0
GIT_HASH=""
SRC_ROOT=""
BIN_NAME=""
LICENSE_FILE=""
COMPLETION_CMD=""
VERSION_FLAG="--version"
VERSION_LDFLAGS=""
DOCLIST=""
BUILD_REQUIRES=()
REQUIRES=()
DEB_DEPENDS=""
DEB_SECTION=""
CHECK_VERSION=""
EXCLUDES=()
IS_DAEMON=0

# Go specific flags
USE_CGO=0
USE_SQLITE=0
USE_BUNDLED_C_LIB=0
GOIPATH=""
CMD_PATH="."
BUILD_TAGS=""

# Rust specific flags
CARGO_FEATURES=""

# Python specific flags
PYVER="3.13"
PY_ISOLATED=0
PY_PREFIX=""
PY_OWNER="root"
PY_GROUP="root"
IS_BUNDLED_APP=0
ALLOW_ISOLATED_BUILD=0
ALLOW_ISOLATED_SET=0
USE_ISO_DEPS=0
PY_LIBDEP1=""
PY_LIBPKG1=""
SOURCE_BASENAME=""

# Show detailed CLI help message and exit non-zero
usage() {
  local rc="${1:-1}"
  cat << EOF
Usage: $(basename "$0") --platform <rust|go|python> --name <package> --version <version> [options]

Required Options:
  --platform <rust|go|python> Target language platform
  --name <package>            Package name (lowercase alphanumeric + hyphens)
  --version <version>         Upstream semantic version (e.g. 1.4.0)

Source Options:
  --repo-url <url>            Upstream repository URL (e.g. https://github.com/owner/repo)
  --source-arch <path>        Path to source archive (.zip, .tar.gz, .tar.xz)
  --git-hash <hash>           Short commit hash (auto-detected if omitted)

Package Metadata:
  --release <number>          Internal package release number (default: 1)
  --summary <summary>         Short single-line description
  --description <desc>        Detailed description (or @path/to/file.txt)
  --license <spdx>            SPDX license identifier (default: Apache-2.0)
  --group <group>             RPM package group (default: Applications/System)
  --buildrequires <pkg...>    Additional BuildRequires package (repeatable or space-separated)
  --requires <pkg...>         Additional Requires package (repeatable or space-separated)
  --deb-depends <deps>        Explicit Debian runtime dependencies (e.g. "systemd (>= 239)")
  --deb-section <section>     Debian package section (default: utils, e.g. net, httpd)
  --exclude <targets...>      Exclude packaging targets (comma-separated: windows, deb, rpm, archive)

Daemon & Service Scaffolding:
  --daemon                    Automatically scaffold systemd service, sysusers, tmpfiles,
                              and environment file from templates and enable in spec

Database & Native Library Options:
  --sqlite                    Enable embedded SQLite amalgamation via Zig (use_sqlite 1)

Go Specific Options:
  --cgo                       Enable CGO static compilation via Zig musl (use_cgo 1)
  --bundled-c-lib             Enable bundled static C library (e.g. libxcrypt)
  --goipath <path>            Go import path (defaults to repo-url without https://)
  --cmd-path <path>           Relative package path to main (default: .)
  --tags <tags>               Go build tags (e.g. "libsqlite3")

Rust Specific Options:
  --features <features>       Cargo feature flags (e.g. "clipboard,pcre2")

Python Specific Options:
  --pyver <X.Y>               Default Python version (default: 3.13)
  --py-isolated               Target isolated /opt/lib/pythonXXX runtime (pythonXXX-cs; py_isolated 1)
  --py-prefix <dir>           Custom Python prefix (default: /opt/lib/pythonXXX when isolated)
  --py-owner <user>           Non-root owner for isolated/bundled %files (default: root)
  --py-group <group>          Group owner for isolated/bundled %files (default: root)
  --bundled-app               Bundle full PyPI closure into /opt/<name> venv (is_bundled_app 1)
  --allow-isolated-build      Enable ephemeral /tmp PEP 517 backend build (allow_isolated_build 1)
  --iso-deps                  Link /opt/lib/<dep> isolated C libs (use_iso_deps 1)
  --libdep1 <dir>             Isolated C lib directory under /opt/lib (e.g. libgit2)
  --libpkg1 <pkg>             pkg-config package name for --libdep1

  --version-flag <flag>       Version flag for %check (default: --version, or 'none')
  --check-version <ver>       Expected version substring in %check (default: %{version})
  --version-ldflags <flags>   Extra Go -ldflags version injection (e.g. "-X 'main.version=%{pkgver}'")
  --src-root <dir>            Top-level folder name inside source archive (default: <name>-main)
  --bin-name <name>           Compiled executable basename if different from <name>
  --license-file <file>       License filename inside source tree (default: LICENSE)
  --completion-cmd <cmd>      CLI subcommand emitting completions (e.g. "completion" -> stages bash/zsh/fish)
  --doclist <files>           Space-separated doc files for %doc (default: README.md)

Help:
  -h, --help                  Show this help message
EOF
  exit "$rc"
}

_require_arg() {
  if [ "$2" -lt 2 ]; then
    echo "ERROR: Missing value for option '$1'" >&2
    exit 2
  fi
}

# ------------------------------------------------------------------------------
# 1. Argument Parsing
# ------------------------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --platform) _require_arg "$1" "$#"; PLATFORM="$2"; shift 2 ;;
    --name) _require_arg "$1" "$#"; NAME="$2"; shift 2 ;;
    --version) _require_arg "$1" "$#"; VERSION="$2"; shift 2 ;;
    --release) _require_arg "$1" "$#"; RELEASE="$2"; shift 2 ;;
    --repo-url) _require_arg "$1" "$#"; REPO_URL="$2"; shift 2 ;;
    --source-arch) _require_arg "$1" "$#"; SOURCE_ARCH="$2"; shift 2 ;;
    --git-hash) _require_arg "$1" "$#"; GIT_HASH="$2"; shift 2 ;;
    --summary) _require_arg "$1" "$#"; SUMMARY="$2"; SUMMARY_SET=1; shift 2 ;;
    --description) _require_arg "$1" "$#"; DESC="$2"; shift 2 ;;
    --license) _require_arg "$1" "$#"; LICENSE="$2"; shift 2 ;;
    --group) _require_arg "$1" "$#"; GROUP="$2"; GROUP_SET=1; shift 2 ;;
    --deb-depends) _require_arg "$1" "$#"; DEB_DEPENDS="$2"; shift 2 ;;
    --deb-section) _require_arg "$1" "$#"; DEB_SECTION="$2"; shift 2 ;;
    --check-version) _require_arg "$1" "$#"; CHECK_VERSION="$2"; shift 2 ;;
    --exclude)
      shift
      while [ $# -gt 0 ] && [[ "$1" != --* ]]; do
        IFS=',' read -ra ADDR <<< "$1"
        for item in "${ADDR[@]}"; do
          item="$(echo "$item" | tr '[:upper:]' '[:lower:]' | xargs)"
          [ -n "$item" ] && EXCLUDES+=("$item")
        done
        shift
      done
      ;;
    --daemon) IS_DAEMON=1; shift ;;
    --cgo) USE_CGO=1; shift ;;
    --sqlite) USE_SQLITE=1; USE_CGO=1; shift ;;
    --bundled-c-lib) USE_BUNDLED_C_LIB=1; USE_CGO=1; shift ;;
    --goipath) _require_arg "$1" "$#"; GOIPATH="$2"; shift 2 ;;
    --cmd-path) _require_arg "$1" "$#"; CMD_PATH="$2"; shift 2 ;;
    --tags) _require_arg "$1" "$#"; BUILD_TAGS="$2"; shift 2 ;;
    --features) _require_arg "$1" "$#"; CARGO_FEATURES="$2"; shift 2 ;;
    --pyver) _require_arg "$1" "$#"; PYVER="$2"; shift 2 ;;
    --py-isolated) PY_ISOLATED=1; shift ;;
    --py-prefix) _require_arg "$1" "$#"; PY_PREFIX="$2"; PY_ISOLATED=1; shift 2 ;;
    --py-owner) _require_arg "$1" "$#"; PY_OWNER="$2"; shift 2 ;;
    --py-group) _require_arg "$1" "$#"; PY_GROUP="$2"; shift 2 ;;
    --bundled-app) IS_BUNDLED_APP=1; shift ;;
    --allow-isolated-build) ALLOW_ISOLATED_BUILD=1; ALLOW_ISOLATED_SET=1; shift ;;
    --iso-deps) USE_ISO_DEPS=1; shift ;;
    --libdep1) _require_arg "$1" "$#"; PY_LIBDEP1="$2"; USE_ISO_DEPS=1; shift 2 ;;
    --libpkg1) _require_arg "$1" "$#"; PY_LIBPKG1="$2"; USE_ISO_DEPS=1; shift 2 ;;
    --version-flag) _require_arg "$1" "$#"; VERSION_FLAG="$2"; shift 2 ;;
    --version-ldflags) _require_arg "$1" "$#"; VERSION_LDFLAGS="$2"; shift 2 ;;
    --src-root) _require_arg "$1" "$#"; SRC_ROOT="$2"; shift 2 ;;
    --bin-name) _require_arg "$1" "$#"; BIN_NAME="$2"; shift 2 ;;
    --license-file) _require_arg "$1" "$#"; LICENSE_FILE="$2"; shift 2 ;;
    --completion-cmd) _require_arg "$1" "$#"; COMPLETION_CMD="$2"; shift 2 ;;
    --doclist) _require_arg "$1" "$#"; DOCLIST="$2"; shift 2 ;;
    --buildrequires)
      shift
      while [ $# -gt 0 ] && [[ "$1" != --* ]]; do
        BUILD_REQUIRES+=("$1")
        shift
      done
      ;;
    --requires)
      shift
      while [ $# -gt 0 ] && [[ "$1" != --* ]]; do
        REQUIRES+=("$1")
        shift
      done
      ;;
    -h | --help) usage 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage 1
      ;;
  esac
done

# ------------------------------------------------------------------------------
# 2. Validation & Normalization
# ------------------------------------------------------------------------------
if [ -z "$PLATFORM" ] || [ -z "$NAME" ] || [ -z "$VERSION" ]; then
  echo "ERROR: --platform, --name, and --version are required." >&2
  usage 1
fi
if [[ ! "$NAME" =~ ^[a-z0-9][a-z0-9._+-]*$ ]]; then
  echo "ERROR: Invalid --name '${NAME}' (must match ^[a-z0-9][a-z0-9._+-]*$)." >&2
  exit 1
fi
for _field_val in "version:${VERSION}" "release:${RELEASE}" "git-hash:${GIT_HASH}" "src-root:${SRC_ROOT}" "bin-name:${BIN_NAME}"; do
  _fn="${_field_val%%:*}"
  _fv="${_field_val#*:}"
  case "$_fv" in
    */*|*..*)
      echo "ERROR: Invalid --${_fn} '${_fv}' (must not contain '/' or '..')." >&2
      exit 1
      ;;
  esac
done

PLATFORM="$(echo "$PLATFORM" | tr '[:upper:]' '[:lower:]')"
if [ "$PLATFORM" != "rust" ] && [ "$PLATFORM" != "go" ] && [ "$PLATFORM" != "python" ]; then
  echo "ERROR: --platform must be 'rust', 'go', or 'python'." >&2
  exit 1
fi

if [ "$PLATFORM" = "python" ] && [ "$GROUP_SET" -eq 0 ] && [ "$IS_DAEMON" -eq 0 ] && [ "$IS_BUNDLED_APP" -eq 0 ]; then
  GROUP="Development/Libraries"
fi

# Validate Python version requirement (strictly Python 3.13+)
if [ "$PLATFORM" = "python" ]; then
  if [[ ! "$PYVER" =~ ^3\.([0-9]+)$ ]] || [ "${BASH_REMATCH[1]}" -lt 13 ]; then
    echo "ERROR: --pyver '${PYVER}' is unsupported; Python 3.13+ is required." >&2
    exit 1
  fi
fi

# Locate a Python 3.13+ interpreter for TEMPLATE tooling
_find_python313() {
  local _cand
  for _cand in "$@"; do
    [ -n "$_cand" ] || continue
    if command -v "$_cand" >/dev/null 2>&1; then
      if "$_cand" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 13) else 1)' >/dev/null 2>&1; then
        command -v "$_cand"
        return 0
      fi
    fi
  done
  return 1
}

PYTHON_TOOL="$(_find_python313 \
  "/opt/lib/python${PYVER//.}/bin/python${PYVER}" \
  "python${PYVER}" \
  python3.15 python3.14 python3.13 \
  "/opt/lib/python315/bin/python3.15" \
  "/opt/lib/python314/bin/python3.14" \
  "/opt/lib/python313/bin/python3.13" \
  "/opt/lib/python3/bin/python${PYVER}" \
  python3 || true)"
if [ -z "$PYTHON_TOOL" ]; then
  echo "ERROR: Python 3.13+ interpreter is required to run $(basename "$0"), but none was found." >&2
  exit 1
fi

for item in "${EXCLUDES[@]}"; do
  case "$item" in
    windows | win | deb | debian | rpm | archive | tarball | tar) ;;
    *)
      echo "ERROR: Unknown target in --exclude: '$item'." >&2
      echo "       Supported targets: windows, deb, rpm, archive" >&2
      exit 1
      ;;
  esac
done

[ -z "$SUMMARY" ] && { [ "$PLATFORM" = "python" ] && SUMMARY="Python ${NAME} package" || SUMMARY="Static ${PLATFORM^} service and utility"; }
if [ -z "$DESC" ]; then
  if [ "$PLATFORM" = "python" ]; then
    DESC="${NAME} - Python package built via Antigravity RPM packaging framework."
  else
    DESC="${NAME} - packaged via Antigravity static packaging framework."
  fi
elif [[ "$DESC" == @* ]]; then
  file_path="${DESC#@}"
  if [ -f "$file_path" ]; then
    DESC="$(cat "$file_path")"
  else
    echo "WARNING: Description file '$file_path' not found. Using literal text." >&2
  fi
fi

if [ -z "$REPO_URL" ] && [ -n "$SOURCE_ARCH" ]; then
  REPO_URL="https://github.com/local/${NAME}"
elif [ -z "$REPO_URL" ]; then
  REPO_URL="https://github.com/example/${NAME}"
fi

# Auto-derive Go import path if not specified
if [ "$PLATFORM" = "go" ] && [ -z "$GOIPATH" ]; then
  GOIPATH="$(echo "$REPO_URL" | sed -e 's|https://||' -e 's|http://||' -e 's|\.git$||')"
fi

# Auto-detect or generate git commit hash (strip package name/version prefix first)
if [ -z "$GIT_HASH" ]; then
  if [ -n "$SOURCE_ARCH" ]; then
    base_arch="$(basename "$SOURCE_ARCH")"
    stripped="${base_arch#"${NAME}"-}"
    stripped="${stripped#"${VERSION}"-}"
    detected="$(echo "$stripped" | grep -o -E '[0-9a-f]{7,8}' | tail -n 1 || true)"
    if [ -n "$detected" ]; then
      GIT_HASH="$detected"
    else
      GIT_HASH="src"
    fi
  else
    GIT_HASH="main"
  fi
fi

if [ "$PLATFORM" != "python" ] && [ -z "$SRC_ROOT" ]; then
  SRC_ROOT="${NAME}-main"
fi

# Default Debian dependencies if not explicitly specified
if [ -z "$DEB_DEPENDS" ] && [ "$IS_DAEMON" -eq 1 ]; then
  DEB_DEPENDS="systemd (>= 239)"
fi

if [ "$PLATFORM" = "python" ]; then
  if [ "$IS_BUNDLED_APP" -eq 1 ]; then
    TARGET_SPEC="${SPECS_DIR}/${NAME}-xg.spec"
  else
    TARGET_SPEC="${SPECS_DIR}/python-${NAME}-xg.spec"
  fi
  if [ -n "$SOURCE_ARCH" ]; then
    SOURCE_BASENAME="$(basename "$SOURCE_ARCH")"
  else
    SOURCE_BASENAME="${NAME}-${VERSION}.tar.gz"
  fi
  TARGET_SOURCE="${SOURCES_DIR}/${SOURCE_BASENAME}"
else
  TARGET_SPEC="${SPECS_DIR}/${NAME}-xg.spec"
  TARGET_SOURCE="${SOURCES_DIR}/${NAME}-${VERSION}-${GIT_HASH}-src.zip"
fi

echo "==> Scaffolding ${PLATFORM^^} package: ${NAME} (${VERSION}-${RELEASE})"

# ------------------------------------------------------------------------------
# 3. Source Archive Handling
# ------------------------------------------------------------------------------
# Safely remove temporary source repackaging workspace if defined
cleanup_tmp_src() {
  if [ -n "${TMP_SRC_DIR:-}" ] && [ "${TMP_SRC_DIR}" != "/" ] && [ -d "${TMP_SRC_DIR}" ]; then
    rm -rf -- "${TMP_SRC_DIR}"
  fi
}

PY_PREVIEW_JSON=""
if [ "$PLATFORM" = "python" ]; then
  if [ -n "$SOURCE_ARCH" ] && [ -f "$SOURCE_ARCH" ]; then
    mkdir -p "${SOURCES_DIR}"
    if [ "$(cd "$(dirname "$SOURCE_ARCH")" && pwd)/$(basename "$SOURCE_ARCH")" != "$TARGET_SOURCE" ]; then
      cp -af "$SOURCE_ARCH" "$TARGET_SOURCE"
      echo "==> Copied Python source archive to: $TARGET_SOURCE"
    fi
    TMP_SRC_DIR="$(mktemp -d -t "py_inspect_XXXXXX")"
    trap cleanup_tmp_src EXIT
    if [[ "$SOURCE_ARCH" == *.zip ]]; then
      unzip -q "$SOURCE_ARCH" -d "$TMP_SRC_DIR"
    else
      tar -xf "$SOURCE_ARCH" -C "$TMP_SRC_DIR"
    fi
    entries=("$TMP_SRC_DIR"/*)
    if [ ${#entries[@]} -eq 1 ] && [ -d "${entries[0]}" ]; then
      _insp_dir="${entries[0]}"
      [ -z "$SRC_ROOT" ] && SRC_ROOT="$(basename "${entries[0]}")"
    else
      _insp_dir="$TMP_SRC_DIR"
      [ -z "$SRC_ROOT" ] && SRC_ROOT="${NAME}-${VERSION}"
    fi
    [ -z "$LICENSE_FILE" ] && LICENSE_FILE="$(cd "$_insp_dir" && ls -1 LICENSE* COPYING* 2>/dev/null | head -n1 || true)"
    [ -z "$LICENSE_FILE" ] && LICENSE_FILE="LICENSE"
    [ -z "$DOCLIST" ] && DOCLIST="$(cd "$_insp_dir" && ls -1 README* CHANGELOG* 2>/dev/null | tr '\n' ' ' | xargs || true)"
    [ -z "$DOCLIST" ] && DOCLIST="README.md"
    if [ -x "${TEMPLATE_SOURCES_DIR}/pkg-pydeps.py" ]; then
      if ! PY_PREVIEW_JSON="$("$PYTHON_TOOL" "${TEMPLATE_SOURCES_DIR}/pkg-pydeps.py" --src-dir "$_insp_dir" --pyver "$PYVER" --mode spec-preview --json)"; then
        echo "WARNING: pkg-pydeps.py failed analyzing '${_insp_dir}'; proceeding with manual Python defaults" >&2
        PY_PREVIEW_JSON=""
      fi
    fi
    cleanup_tmp_src
    trap - EXIT
  else
    [ -z "$SRC_ROOT" ] && SRC_ROOT="${NAME}-${VERSION}"
    [ -z "$LICENSE_FILE" ] && LICENSE_FILE="LICENSE"
    [ -z "$DOCLIST" ] && DOCLIST="README.md"
    if [ ! -f "$TARGET_SOURCE" ]; then
      echo "NOTICE: Source archive not yet present at: $TARGET_SOURCE"
    fi
  fi
elif [ -n "$SOURCE_ARCH" ] && [ -f "$SOURCE_ARCH" ]; then
  echo "==> Preparing canonical source zip with ${NAME}-main root..."
  TMP_SRC_DIR="$(mktemp -d -t "src_convert_XXXXXX")"
  trap cleanup_tmp_src EXIT
  if [[ "$SOURCE_ARCH" == *.zip ]]; then
    unzip -q "$SOURCE_ARCH" -d "$TMP_SRC_DIR"
  else
    tar -xf "$SOURCE_ARCH" -C "$TMP_SRC_DIR"
  fi
  entries=("$TMP_SRC_DIR"/*)
  if [ ${#entries[@]} -eq 1 ] && [ -d "${entries[0]}" ]; then
    if [ "$(basename "${entries[0]}")" != "${NAME}-main" ]; then
      mv "${entries[0]}" "$TMP_SRC_DIR/${NAME}-main"
    fi
  elif [ ${#entries[@]} -gt 1 ]; then
    mkdir -p "$TMP_SRC_DIR/${NAME}-main"
    for e in "${entries[@]}"; do
      [ "$e" != "$TMP_SRC_DIR/${NAME}-main" ] && mv "$e" "$TMP_SRC_DIR/${NAME}-main/"
    done
  fi
  (cd "$TMP_SRC_DIR" && zip -9qr "$TARGET_SOURCE" .)
  cleanup_tmp_src
  trap - EXIT
  echo "==> Created canonical source zip: $TARGET_SOURCE"
else
  if [ ! -f "$TARGET_SOURCE" ]; then
    echo "NOTICE: Source archive not yet present at: $TARGET_SOURCE"
    echo "        Place source files in $TARGET_SOURCE before running rpmbuild."
  fi
fi

# ------------------------------------------------------------------------------
# 4. Optional Daemon Scaffolding Setup (Shared helpers load from TEMPLATE/SOURCES)
# ------------------------------------------------------------------------------
mkdir -p "${SPECS_DIR}" "${SOURCES_DIR}"

if [ "$IS_DAEMON" -eq 1 ]; then
  SVC_OUT="${SOURCES_DIR}/${NAME}.service"
  SYS_OUT="${SOURCES_DIR}/${NAME}.sysusers.conf"
  TMP_OUT="${SOURCES_DIR}/${NAME}.tmpfiles.conf"
  ENV_OUT="${SOURCES_DIR}/${NAME}.env"
fi

# ------------------------------------------------------------------------------
# 5. Spec & Service Generation from Templates via Python Engine
# ------------------------------------------------------------------------------
if [ "$PLATFORM" = "rust" ]; then
  TEMPLATE_BASENAME="pkg-rust-template-xg.spec"
elif [ "$PLATFORM" = "python" ]; then
  TEMPLATE_BASENAME="pkg-python-template-xg.spec"
else
  TEMPLATE_BASENAME="pkg-go-template-xg.spec"
fi

if [ -f "${TEMPLATE_SPECS_DIR}/${TEMPLATE_BASENAME}" ]; then
  TEMPLATE_FILE="${TEMPLATE_SPECS_DIR}/${TEMPLATE_BASENAME}"
elif [ -f "${SPECS_DIR}/${TEMPLATE_BASENAME}" ]; then
  TEMPLATE_FILE="${SPECS_DIR}/${TEMPLATE_BASENAME}"
else
  echo "ERROR: Template '${TEMPLATE_BASENAME}' not found in ${TEMPLATE_SPECS_DIR} or ${SPECS_DIR}" >&2
  exit 1
fi

export PKG_SOURCES_DIR="${SOURCES_DIR}"
export PKG_TEMPLATE_SOURCES_DIR="${TEMPLATE_SOURCES_DIR}"
export PKG_TEMPLATE_FILE="${TEMPLATE_FILE}"
export PKG_TARGET_SPEC="${TARGET_SPEC}"
export PKG_PLATFORM="${PLATFORM}"
export PKG_NAME="${NAME}"
export PKG_VERSION="${VERSION}"
export PKG_RELEASE="${RELEASE}"
export PKG_SUMMARY="${SUMMARY}"
export PKG_DESC="${DESC}"
export PKG_LICENSE="${LICENSE}"
export PKG_REPO_URL="${REPO_URL}"
export PKG_GIT_HASH="${GIT_HASH}"
export PKG_SRC_ROOT="${SRC_ROOT}"
export PKG_BIN_NAME="${BIN_NAME}"
export PKG_LICENSE_FILE="${LICENSE_FILE}"
export PKG_COMPLETION_CMD="${COMPLETION_CMD}"
export PKG_VERSION_FLAG="${VERSION_FLAG}"
export PKG_CHECK_VERSION="${CHECK_VERSION}"
export PKG_VERSION_LDFLAGS="${VERSION_LDFLAGS}"
export PKG_DOCLIST="${DOCLIST}"
export PKG_DEB_SECTION="${DEB_SECTION}"
PKG_CHANGELOG_DATE="$(LC_ALL=C date '+%a %b %d %Y')"
export PKG_CHANGELOG_DATE
export PKG_GROUP="${GROUP}"
export PKG_CARGO_FEATURES="${CARGO_FEATURES}"
export PKG_GOIPATH="${GOIPATH}"
export PKG_CMD_PATH="${CMD_PATH}"
export PKG_BUILD_TAGS="${BUILD_TAGS}"
export PKG_USE_CGO="${USE_CGO}"
export PKG_USE_SQLITE="${USE_SQLITE}"
export PKG_USE_BUNDLED_C_LIB="${USE_BUNDLED_C_LIB}"
export PKG_IS_DAEMON="${IS_DAEMON}"
PKG_EXTRA_BUILD_REQUIRES="$(printf '%s\n' "${BUILD_REQUIRES[@]}")"
PKG_EXTRA_REQUIRES="$(printf '%s\n' "${REQUIRES[@]}")"
export PKG_EXTRA_BUILD_REQUIRES PKG_EXTRA_REQUIRES
export PKG_SUMMARY_SET="${SUMMARY_SET}"
export PKG_DEB_DEPENDS="${DEB_DEPENDS}"
export PKG_EXCLUDES="${EXCLUDES[*]}"
export PKG_PYVER="${PYVER}"
export PKG_PY_ISOLATED="${PY_ISOLATED}"
export PKG_PY_PREFIX="${PY_PREFIX}"
export PKG_PY_OWNER="${PY_OWNER}"
export PKG_PY_GROUP="${PY_GROUP}"
export PKG_IS_BUNDLED_APP="${IS_BUNDLED_APP}"
export PKG_ALLOW_ISOLATED_BUILD="${ALLOW_ISOLATED_BUILD}"
export PKG_ALLOW_ISOLATED_SET="${ALLOW_ISOLATED_SET}"
export PKG_USE_ISO_DEPS="${USE_ISO_DEPS}"
export PKG_PY_LIBDEP1="${PY_LIBDEP1}"
export PKG_PY_LIBPKG1="${PY_LIBPKG1}"
export PKG_SOURCE_BASENAME="${SOURCE_BASENAME}"
export PKG_PY_PREVIEW_JSON="${PY_PREVIEW_JSON}"

"$PYTHON_TOOL" << 'PYEOF'
import json, os, re, sys

template_file = os.environ["PKG_TEMPLATE_FILE"]
target_spec   = os.environ["PKG_TARGET_SPEC"]
platform      = os.environ["PKG_PLATFORM"]
name          = os.environ["PKG_NAME"]
version       = os.environ["PKG_VERSION"]
release       = os.environ["PKG_RELEASE"]
summary       = os.environ["PKG_SUMMARY"]
desc          = os.environ["PKG_DESC"]
license_str   = os.environ["PKG_LICENSE"]
repo_url      = os.environ["PKG_REPO_URL"]
git_hash      = os.environ["PKG_GIT_HASH"]
src_root      = os.environ["PKG_SRC_ROOT"]
bin_name      = os.environ.get("PKG_BIN_NAME", "").strip()
license_file  = os.environ.get("PKG_LICENSE_FILE", "").strip()
completion_cmd = os.environ.get("PKG_COMPLETION_CMD", "").strip()
version_flag  = os.environ["PKG_VERSION_FLAG"]
check_version = os.environ["PKG_CHECK_VERSION"]
ver_ldflags   = os.environ["PKG_VERSION_LDFLAGS"]
doclist       = os.environ["PKG_DOCLIST"]
deb_section   = os.environ["PKG_DEB_SECTION"]
chg_date      = os.environ["PKG_CHANGELOG_DATE"]
group         = os.environ["PKG_GROUP"]
cargo_feat    = os.environ["PKG_CARGO_FEATURES"]
goipath       = os.environ["PKG_GOIPATH"]
cmd_path      = os.environ["PKG_CMD_PATH"]
build_tags    = os.environ["PKG_BUILD_TAGS"]
use_cgo       = os.environ["PKG_USE_CGO"]
use_sqlite    = os.environ["PKG_USE_SQLITE"]
use_clib      = os.environ["PKG_USE_BUNDLED_C_LIB"]
is_daemon     = int(os.environ["PKG_IS_DAEMON"])
summary_set   = os.environ.get("PKG_SUMMARY_SET", "0") == "1"
b_reqs        = [ln for ln in os.environ.get("PKG_EXTRA_BUILD_REQUIRES", "").splitlines() if ln.strip()]
reqs          = [ln for ln in os.environ.get("PKG_EXTRA_REQUIRES", "").splitlines() if ln.strip()]
deb_depends   = os.environ["PKG_DEB_DEPENDS"]
raw_excludes  = os.environ.get("PKG_EXCLUDES", "").split()

# Read maintainer from pkg-common.inc if present
maintainer = "Mis Center <support@criticalsys.net>"
common_inc = os.path.join(os.environ["PKG_TEMPLATE_SOURCES_DIR"], "pkg-common.inc")
if os.path.exists(common_inc):
    with open(common_inc, "r") as cf:
        m = re.search(r"^%global\s+maintainer\s+(.+)$", cf.read(), re.MULTILINE)
        if m:
            maintainer = m.group(1).strip()

excludes = set()
for e in raw_excludes:
    e = e.strip().lower()
    if e in ("windows", "win"):
        excludes.add("windows")
    elif e in ("deb", "debian"):
        excludes.add("deb")
    elif e in ("rpm",):
        excludes.add("rpm")
    elif e in ("archive", "tarball", "tar"):
        excludes.add("archive")

with open(template_file, "r") as f:
    content = f.read()

# Normalize RPM %global pkg_summary / pkg_desc percent signs so RPM avoids macro expansion errors
def escape_rpm_pct(s):
    return re.sub(r"%(?![{%])", "%%", s)

# Replace regex pattern once or globally and abort if placeholder/anchor is missing
def must_sub(pattern, repl, text, label, count=0, flags=0):
    fn = repl if callable(repl) else (lambda _: repl)
    new_text, n = re.subn(pattern, fn, text, count=count, flags=flags)
    if n == 0:
        sys.exit(f"ERROR: Template substitution failed for {label} (pattern not found: {pattern})")
    return new_text

UNRESOLVED_TOKENS = (
    "<name>", "<version>", "<release_num>", "<summary>", "<description>",
    "<license>", "<url>", "<git_hash>", "<changelog_date>", "<maintainer>",
    "<deb_depends>", "<cargo_features>", "<goipath>", "<cmd_path>",
    "<build_tags>", "<version_ldflags>", "<summary_description>",
    "<description_of_daemon>", "<source0>", "<src_root>", "<license_file>",
    "<doclist>", "<is_pure_python>", "<use_cffi>", "<use_cython>",
    "<use_rust>", "<allow_isolated_build>",
)

# Verify no unsubstituted <placeholder> tokens remain before writing generated files
def assert_no_placeholders(text, path):
    found = [tok for tok in UNRESOLVED_TOKENS if tok in text]
    if found:
        sys.exit(f"ERROR: Unresolved template placeholder(s) in {path}: {', '.join(found)}")

py_preview_raw = os.environ.get("PKG_PY_PREVIEW_JSON", "").strip()
py_preview = json.loads(py_preview_raw) if (platform == "python" and py_preview_raw) else {}

if platform == "python" and py_preview:
    if (not summary_set) and py_preview.get("summary"):
        summary = py_preview["summary"]
    if license_str == "Apache-2.0" and py_preview.get("license"):
        license_str = py_preview["license"]
    if ("github.com/local/" in repo_url or "github.com/example/" in repo_url) and py_preview.get("url"):
        repo_url = py_preview["url"]

# Replace metadata
safe_summary = escape_rpm_pct(summary)
content = content.replace("<name>", name)
content = content.replace("<version>", version)
content = content.replace("<release_num>", release)
content = content.replace("<summary>", safe_summary)
content = content.replace("<license>", license_str)
content = content.replace("<url>", repo_url)
content = content.replace("<git_hash>", git_hash)
content = content.replace("<changelog_date>", chg_date)
content = content.replace("<maintainer>", maintainer)
deb_replacement = deb_depends if deb_depends else "%{nil}"
content = content.replace("<deb_depends>", deb_replacement)
content = must_sub(r"^Group:\s+.*$", f"Group:          {group}", content, "group", count=(0 if platform == "python" else 1), flags=re.MULTILINE)

if platform != "python":
    if src_root != f"{name}-main":
        content = must_sub(r"%global src_root\s+\S+", f"%global src_root        {src_root}", content, "src_root")
    if bin_name:
        content = must_sub(r"%global bin_name\s+\S+", f"%global bin_name        {bin_name}", content, "bin_name")
    if license_file:
        content = must_sub(r"%global license_file\s+\S+", f"%global license_file    {license_file}", content, "license_file")
    if completion_cmd:
        content = must_sub(r"%global completion_cmd\s+\S+", f"%global completion_cmd  {completion_cmd}", content, "completion_cmd")
    if version_flag != "--version":
        content = must_sub(r"%global version_flag\s+\S+", f"%global version_flag    {version_flag}", content, "version_flag")
    extra_globals = []
    if check_version:
        extra_globals.append(f"%global check_version   {check_version}")
    if doclist:
        extra_globals.append(f"%global doclist         {doclist}")
    if deb_section:
        extra_globals.append(f"%global deb_section     {deb_section}")
    if extra_globals:
        content = must_sub(
            r"(%global pkgver[^\n]+\n)",
            lambda m: m.group(1) + "\n".join(extra_globals) + "\n",
            content,
            "extra_globals",
            count=1,
        )

# Multi-line description formatting with backslashes
desc_lines = [escape_rpm_pct(l.replace("\\", "")) for l in desc.strip().splitlines()]
formatted_desc = "\\\n".join(desc_lines)
desc_replacement = f"%global pkg_desc        {formatted_desc}"

# Replace the description placeholder
content = must_sub(
    r"%global pkg_desc\s+<description>",
    lambda _: desc_replacement,
    content,
    "pkg_desc",
    count=1,
)

# Platform specific substitutions
if platform == "rust":
    feat_repl = f"--features \"{cargo_feat}\"" if cargo_feat else "%{nil}"
    content = content.replace("<cargo_features>", feat_repl)
    content = must_sub(r"(?:%\{\!\?use_sqlite:)?%global use_sqlite\s+\d+\}?", f"%{{!?use_sqlite:%global use_sqlite         {use_sqlite}}}", content, "use_sqlite")
elif platform == "python":
    pyver_cfg = os.environ.get("PKG_PYVER", "3.13")
    py_iso = os.environ.get("PKG_PY_ISOLATED", "0")
    py_pref = os.environ.get("PKG_PY_PREFIX", "").strip()
    py_own = os.environ.get("PKG_PY_OWNER", "root").strip()
    py_grp = os.environ.get("PKG_PY_GROUP", "root").strip()
    py_bundled = os.environ.get("PKG_IS_BUNDLED_APP", "0")
    py_iso_deps = os.environ.get("PKG_USE_ISO_DEPS", "0")
    py_libdep1 = os.environ.get("PKG_PY_LIBDEP1", "").strip()
    py_libpkg1 = os.environ.get("PKG_PY_LIBPKG1", "").strip()
    src_base = os.environ.get("PKG_SOURCE_BASENAME", f"{name}-{version}.tar.gz")

    is_pure = py_preview.get("is_pure_python", 1)
    u_cffi = py_preview.get("use_cffi", 0)
    u_cython = py_preview.get("use_cython", 0)
    u_rust = py_preview.get("use_rust", 0)
    allow_iso = os.environ["PKG_ALLOW_ISOLATED_BUILD"] if os.environ.get("PKG_ALLOW_ISOLATED_SET") == "1" else str(py_preview.get("allow_isolated_build_recommended", 0))

    content = content.replace("<source0>", src_base)
    content = content.replace("<src_root>", src_root)
    content = content.replace("<license_file>", license_file or "LICENSE")
    content = content.replace("<doclist>", doclist or "README.md")
    content = content.replace("<is_pure_python>", str(is_pure))
    content = content.replace("<use_cffi>", str(u_cffi))
    content = content.replace("<use_cython>", str(u_cython))
    content = content.replace("<use_rust>", str(u_rust))
    content = content.replace("<allow_isolated_build>", str(allow_iso))

    if int(py_iso) == 1:
        content = must_sub(r"%bcond_with\s+isolated\b", "%bcond_without  isolated", content, "isolated")
    content = must_sub(r"(?:%\{\!\?py_owner:)?%global py_owner\s+\S+\}?", f"%{{!?py_owner:%global py_owner             {py_own}}}", content, "py_owner")
    content = must_sub(r"(?:%\{\!\?py_group:)?%global py_group\s+\S+\}?", f"%{{!?py_group:%global py_group             {py_grp}}}", content, "py_group")
    content = must_sub(r"(?:%\{\!\?is_bundled_app:)?%global is_bundled_app\s+\d+\}?", f"%{{!?is_bundled_app:%global is_bundled_app       {py_bundled}}}", content, "is_bundled_app")
    content = must_sub(r"(?:%\{\!\?use_iso_deps:)?%global use_iso_deps\s+\d+\}?", f"%{{!?use_iso_deps:%global use_iso_deps         {py_iso_deps}}}", content, "use_iso_deps")
    if pyver_cfg != "3.13":
        content = must_sub(
            r"(%\{!\?py_owner:[^\n]+\n)",
            lambda m: f"%global pyver                {pyver_cfg}\n" + m.group(1),
            content,
            "pyver",
            count=1,
        )
    if py_pref:
        content = must_sub(
            r"(%\{!\?py_owner:[^\n]+\n)",
            lambda m: f"%global py_prefix            {py_pref}\n" + m.group(1),
            content,
            "py_prefix",
            count=1,
        )
    if py_libdep1:
        content = must_sub(r"%global libdep1\s+\S+", f"%global libdep1              {py_libdep1}", content, "libdep1")
    if py_libpkg1:
        content = must_sub(r"%global libpkg1\s+\S+", f"%global libpkg1              {py_libpkg1}", content, "libpkg1")

    # Auto-add detected native BuildRequires (skip duplicates handled by python-common.inc)
    handled_by_inc = {"gcc", "rust", "cargo", "libffi-devel"}
    for nbr in py_preview.get("native_buildrequires", []):
        if nbr not in handled_by_inc and nbr not in b_reqs:
            b_reqs.append(nbr)
else:
    content = content.replace("<goipath>", goipath)
    content = content.replace("<cmd_path>", cmd_path)
    content = content.replace("<build_tags>", build_tags if build_tags else "%{nil}")
    content = content.replace("<version_ldflags>", ver_ldflags if ver_ldflags else "%{nil}")
    content = must_sub(r"(?:%\{\!\?use_cgo:)?%global use_cgo\s+\d+\}?", f"%{{!?use_cgo:%global use_cgo            {use_cgo}}}", content, "use_cgo")
    content = must_sub(r"(?:%\{\!\?use_sqlite:)?%global use_sqlite\s+\d+\}?", f"%{{!?use_sqlite:%global use_sqlite         {use_sqlite}}}", content, "use_sqlite")
    content = must_sub(r"(?:%\{\!\?use_bundled_c_lib:)?%global use_bundled_c_lib\s+\d+\}?", f"%{{!?use_bundled_c_lib:%global use_bundled_c_lib  {use_clib}}}", content, "use_bundled_c_lib")

# Inject extra BuildRequires / Requires
extra_deps = []
for br in b_reqs:
    extra_deps.append(f"BuildRequires:  {br}")
for r in reqs:
    extra_deps.append(f"Requires:       {r}")
if extra_deps:
    inject_str = "\n".join(extra_deps) + "\n"
    anchor = "%py_common_buildrequires" if platform == "python" else "%pkg_common_buildrequires"
    if anchor not in content:
        sys.exit(f"ERROR: Template missing {anchor} anchor")
    content = content.replace(anchor, inject_str + anchor, 1)

# Daemon systemd services & directives activation
if is_daemon == 1:
    sources_dir = os.environ["PKG_SOURCES_DIR"]
    tmpl_sources_dir = os.environ["PKG_TEMPLATE_SOURCES_DIR"]
    # Resolve daemon template overrides from TOPDIR/SOURCES before falling back to TEMPLATE/SOURCES
    def find_tmpl(fname):
        p = os.path.join(sources_dir, fname)
        return p if os.path.exists(p) else os.path.join(tmpl_sources_dir, fname)

    svc_out = os.path.join(sources_dir, f"{name}.service")
    sys_out = os.path.join(sources_dir, f"{name}.sysusers.conf")
    tmp_out = os.path.join(sources_dir, f"{name}.tmpfiles.conf")

    # Render template.service (escape '%' as '%%' so systemd does not treat it as a unit specifier)
    systemd_summary = summary.replace("%", "%%")
    with open(find_tmpl("template.service"), "r") as f:
        svc_txt = f.read()
    svc_txt = svc_txt.replace("<name>", name).replace("<summary_description>", systemd_summary).replace("<url>", repo_url)
    assert_no_placeholders(svc_txt, svc_out)
    with open(svc_out, "w") as f:
        f.write(svc_txt)
    os.chmod(svc_out, 0o644)

    # Render template.sysusers.conf (sanitize newlines and quotes inside GECOS)
    gecos_summary = re.sub(r"[\r\n]+", " ", summary).replace('"', "'")
    with open(find_tmpl("template.sysusers.conf"), "r") as f:
        sys_txt = f.read()
    sys_txt = sys_txt.replace("<name>", name).replace("<summary_description>", gecos_summary).replace("<description_of_daemon>", gecos_summary)
    assert_no_placeholders(sys_txt, sys_out)
    with open(sys_out, "w") as f:
        f.write(sys_txt)
    os.chmod(sys_out, 0o644)

    # Render template.tmpfiles.conf
    with open(find_tmpl("template.tmpfiles.conf"), "r") as f:
        tmp_txt = f.read()
    tmp_txt = tmp_txt.replace("<name>", name)
    assert_no_placeholders(tmp_txt, tmp_out)
    with open(tmp_out, "w") as f:
        f.write(tmp_txt)
    os.chmod(tmp_out, 0o644)

    # Render template.env
    env_out = os.path.join(sources_dir, f"{name}.env")
    with open(find_tmpl("template.env"), "r") as f:
        env_txt = f.read()
    env_txt = env_txt.replace("<name>", name)
    assert_no_placeholders(env_txt, env_out)
    with open(env_out, "w") as f:
        f.write(env_txt)
    os.chmod(env_out, 0o644)

    # Activate daemon toggle in specfile
    content = must_sub(r"(?:%\{\!\?is_daemon:)?%global is_daemon\s+\d+\}?", "%{!?is_daemon:%global is_daemon          1}", content, "is_daemon")

# ------------------------------------------------------------------------------
# Handle Packaging Exclusions (--exclude windows,deb,rpm,archive) for Go / Rust
# ------------------------------------------------------------------------------
if platform != "python":
    if "windows" in excludes:
        content = must_sub(r"(?:%\{\!\?enable_windows:)?%global enable_windows\s+\d+\}?", "%{!?enable_windows:%global enable_windows     0}", content, "enable_windows")

    if "deb" in excludes:
        content = must_sub(r"(?:%\{\!\?enable_deb:)?%global enable_deb\s+\d+\}?", "%{!?enable_deb:%global enable_deb         0}", content, "enable_deb")

    if "archive" in excludes:
        content = must_sub(r"(?:%\{\!\?enable_archive:)?%global enable_archive\s+\d+\}?", "%{!?enable_archive:%global enable_archive     0}", content, "enable_archive")

    if "rpm" in excludes:
        if "%bcond_without rpm\n" not in content:
            sys.exit("ERROR: Template missing '%bcond_without rpm' directive")
        content = content.replace("%bcond_without rpm\n", "%bcond_with rpm\n")

    # Update Building Instructions comment in spec header based on exclusions
    inst_lines = ["# BUILDING INSTRUCTIONS:"]
    inst_idx = 1
    if "rpm" not in excludes:
        inst_lines.append(f"#   {inst_idx}. Linux RPM Build:\n#        rpmbuild -ba SPECS/{name}-xg.spec")
        inst_idx += 1
    if "archive" not in excludes:
        inst_lines.append(f"#   {inst_idx}. Build Linux Generic Tarball in STAGING:\n#        rpmbuild --with archive -ba SPECS/{name}-xg.spec")
        inst_idx += 1
    if "deb" not in excludes:
        inst_lines.append(f"#   {inst_idx}. Build Debian Package in STAGING:\n#        rpmbuild --with deb -ba SPECS/{name}-xg.spec")
        inst_idx += 1
    if "windows" not in excludes:
        inst_lines.append(f"#   {inst_idx}. Build Windows Zipball in STAGING:\n#        rpmbuild --with windows -ba SPECS/{name}-xg.spec")
        inst_idx += 1

    active_flags = []
    if "archive" not in excludes: active_flags.append("--with archive")
    if "deb" not in excludes: active_flags.append("--with deb")
    if "windows" not in excludes: active_flags.append("--with windows")

    if active_flags:
        flag_str = " ".join(active_flags)
        inst_lines.append(f"#   {inst_idx}. Build All Active Targets:\n#        rpmbuild {flag_str} -ba SPECS/{name}-xg.spec")
    inst_lines.append("#   Optional QA / Dependency Flags:\n#        --with testsuite, --with lint, --with audit, --without update_deps")

    inst_block = "\n".join(inst_lines)
    content = must_sub(
        r"# BUILDING INSTRUCTIONS:.*?(?=# TECHNICAL ARCHITECTURE:)",
        lambda _: inst_block + "\n#\n",
        content,
        "building_instructions",
        count=1,
        flags=re.DOTALL,
    )

assert_no_placeholders(content, target_spec)
with open(target_spec, "w") as f:
    f.write(content)
PYEOF

chmod 0644 "$TARGET_SPEC"
echo "==> Successfully generated spec file: $TARGET_SPEC"

# ------------------------------------------------------------------------------
# 6. Spec Verification via rpmspec & rpmlint
# ------------------------------------------------------------------------------
if command -v rpmspec > /dev/null 2>&1; then
  echo "==> Validating spec parse via rpmspec (${TARGET_SPEC})..."
  rpmspec --define "_topdir ${TOPDIR}" --define "_sourcedir ${SOURCES_DIR}" -P "$TARGET_SPEC" >/dev/null
fi
if command -v rpmlint > /dev/null 2>&1; then
  echo "==> Running rpmlint validation on ${TARGET_SPEC}..."
  if [ "$SOURCES_DIR" = "/usr/src/redhat/SOURCES" ]; then
    rpmlint "$TARGET_SPEC" || true
  else
    echo "NOTICE: Skipping rpmlint external _sourcedir query check for custom RPM_TOPDIR='${TOPDIR}' (validated via rpmspec)."
  fi
fi

# ------------------------------------------------------------------------------
# 7. Active Target Summary & Build Command Output
# ------------------------------------------------------------------------------
# Calculate active release targets and build flags
active_targets=()
build_flags=()

if [[ ! " ${EXCLUDES[*]} " =~ " rpm " ]]; then
  active_targets+=("RPM")
fi

if [[ ! " ${EXCLUDES[*]} " =~ " deb " ]] && [[ ! " ${EXCLUDES[*]} " =~ " debian " ]]; then
  active_targets+=("Debian .deb")
  build_flags+=("--with deb")
fi

if [[ ! " ${EXCLUDES[*]} " =~ " archive " ]] && [[ ! " ${EXCLUDES[*]} " =~ " tarball " ]] && [[ ! " ${EXCLUDES[*]} " =~ " tar " ]]; then
  active_targets+=("Linux tarball")
  build_flags+=("--with archive")
fi

if [[ ! " ${EXCLUDES[*]} " =~ " windows " ]] && [[ ! " ${EXCLUDES[*]} " =~ " win " ]]; then
  active_targets+=("Windows zipball")
  build_flags+=("--with windows")
fi

targets_str=""
for t in "${active_targets[@]}"; do
  [ -n "$targets_str" ] && targets_str="${targets_str}, "
  targets_str="${targets_str}${t}"
done
flags_str="${build_flags[*]}"

echo ""
echo "================================================================================"
echo "Package ${NAME} scaffolded successfully via pkg-make.sh!"
echo "================================================================================"
echo "Specfile:        $TARGET_SPEC"
[ -f "$TARGET_SOURCE" ] && echo "Source Archive:  $TARGET_SOURCE" || echo "Source Archive:  (Pending) Place source in $TARGET_SOURCE"
if [ "$IS_DAEMON" -eq 1 ]; then
  echo "Systemd Service: $SVC_OUT"
  echo "Sysusers Config: $SYS_OUT"
  echo "Tmpfiles Config: $TMP_OUT"
  echo "Environment Cfg: $ENV_OUT"
fi
if [ ${#EXCLUDES[@]} -gt 0 ]; then
  echo "Excluded:        ${EXCLUDES[*]}"
fi
echo ""
if [ "$PLATFORM" = "python" ]; then
  echo "To build Python RPM (default pyver=${PYVER}):"
  echo "  rpmbuild -ba $TARGET_SPEC"
  echo "To build for another Python stack (/usr or isolated /opt/lib/python*):"
  echo "  rpmbuild --define \"pyver 3.14\" -ba $TARGET_SPEC"
  echo "  rpmbuild --with isolated --define \"pyver 3.15\" -ba $TARGET_SPEC"
elif [ ${#active_targets[@]} -gt 0 ]; then
  echo "To build active release targets (${targets_str}):"
  echo "  rpmbuild ${flags_str:+${flags_str} }-ba $TARGET_SPEC"
else
  echo "To compile binary (packaging excluded):"
  echo "  rpmbuild -bc $TARGET_SPEC"
fi
echo "================================================================================"
