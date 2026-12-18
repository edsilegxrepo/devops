#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-pymatrix.sh
# Purpose:     Build an RPM Python spec sequentially across multiple Python
#              versions (e.g. 3.13, 3.14, 3.15) with optional isolated prefix.
#
# Usage:
#   pkg-pymatrix.sh [--isolated] [--py-prefix <dir>] [--rpmbuild-flags "<args>"] <spec> <ver1> [ver2...]
# ==============================================================================
set -eo pipefail

usage() {
  echo "Usage: $(basename "$0") [--isolated] [--py-prefix <dir>] [--rpmbuild-flags \"<args>\"] <specfile> <ver1> [ver2...]" >&2
  exit 1
}

PY_ISOLATED="0"
PY_PREFIX=""
EXTRA_FLAGS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --isolated)       PY_ISOLATED="1"; shift ;;
    --py-prefix)      PY_PREFIX="$2"; shift 2 ;;
    --rpmbuild-flags) EXTRA_FLAGS="$2"; shift 2 ;;
    -h | --help)      usage ;;
    --)               shift; break ;;
    -*)               echo "ERROR: Unknown option: $1" >&2; usage ;;
    *)                break ;;
  esac
done

[ $# -lt 2 ] && usage
SPECFILE="$1"
shift

if [ ! -f "$SPECFILE" ]; then
  echo "ERROR: Spec file '$SPECFILE' not found." >&2
  exit 1
fi

for v in "$@"; do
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
    read -r -a _extra_arr <<< "$EXTRA_FLAGS"
    CMD+=("${_extra_arr[@]}")
  fi
  CMD+=(-ba "$SPECFILE")
  "${CMD[@]}"
done
