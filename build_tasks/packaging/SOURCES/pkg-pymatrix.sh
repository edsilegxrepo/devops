#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-pymatrix.sh
# Purpose:     Build an RPM Python spec sequentially across multiple Python
#              versions (e.g. 3.13, 3.14, 3.15) with optional isolated prefix.
#
# Usage:
#   pkg-pymatrix.sh [--isolated] [--bb] [--py-prefix <dir>] [--rpmbuild-flags "<args>"] <spec> <ver1> [ver2...]
# ==============================================================================
set -eo pipefail

usage() {
  local rc="${1:-1}"
  echo "Usage: $(basename "$0") [--isolated] [--bb|--binary-only] [--py-prefix <dir>] [--rpmbuild-flags \"<args>\"] <specfile> <ver1> [ver2...]" >&2
  exit "$rc"
}

_require_arg() {
  if [ "$2" -lt 2 ]; then
    echo "ERROR: Missing value for option '$1'" >&2
    exit 2
  fi
}

PY_ISOLATED="0"
PY_PREFIX=""
EXTRA_FLAGS=""
RPMBUILD_MODE="-ba"

while [ $# -gt 0 ]; do
  case "$1" in
    --isolated)       PY_ISOLATED="1"; shift ;;
    --bb|--binary-only) RPMBUILD_MODE="-bb"; shift ;;
    --py-prefix)      _require_arg "$1" "$#"; PY_PREFIX="$2"; shift 2 ;;
    --rpmbuild-flags) _require_arg "$1" "$#"; EXTRA_FLAGS="$2"; shift 2 ;;
    -h | --help)      usage 0 ;;
    --)               shift; break ;;
    -*)               echo "ERROR: Unknown option: $1" >&2; usage 1 ;;
    *)                break ;;
  esac
done

[ $# -lt 2 ] && usage 1
SPECFILE="$1"
shift

if [ ! -f "$SPECFILE" ]; then
  echo "ERROR: Spec file '$SPECFILE' not found." >&2
  exit 1
fi

_find_python313() {
  local _cand
  for _cand in python3.15 python3.14 python3.13 /opt/lib/python315/bin/python3.15 /opt/lib/python314/bin/python3.14 /opt/lib/python313/bin/python3.13 python3; do
    if command -v "$_cand" >/dev/null 2>&1; then
      if "$_cand" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 13) else 1)' >/dev/null 2>&1; then
        command -v "$_cand"
        return 0
      fi
    fi
  done
  return 1
}

for v in "$@"; do
  if [[ ! "$v" =~ ^3\.([0-9]+)$ ]] || [ "${BASH_REMATCH[1]}" -lt 13 ]; then
    echo "ERROR: Unsupported Python version '${v}'; Python 3.13+ is required." >&2
    exit 1
  fi
  echo "================================================================================"
  echo "==> Building ${SPECFILE} for Python ${v} (py_isolated=${PY_ISOLATED})"
  echo "================================================================================"
  CMD=(rpmbuild --define "pyver ${v}")
  if [ "$PY_ISOLATED" = "1" ]; then
    CMD+=(--with isolated)
  fi
  if [ -n "$PY_PREFIX" ]; then
    CMD+=(--define "py_prefix ${PY_PREFIX}")
  fi
  if [ -n "$EXTRA_FLAGS" ]; then
    _py313="$(_find_python313 || true)"
    if [ -z "$_py313" ]; then
      echo "ERROR: Python 3.13+ interpreter is required to parse --rpmbuild-flags." >&2
      exit 1
    fi
    mapfile -d '' -t _extra_arr < <("$_py313" -c 'import shlex, sys; sys.stdout.buffer.write(b"\0".join(x.encode() for x in shlex.split(sys.argv[1])))' "$EXTRA_FLAGS")
    CMD+=("${_extra_arr[@]}")
  fi
  CMD+=("${RPMBUILD_MODE}" "$SPECFILE")
  "${CMD[@]}"
done
