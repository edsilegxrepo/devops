#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-pyverify.sh
# Purpose:     Post-install sanity, hygiene, and import smoke verifier for EL8+
#              Python RPM builds during %check.
#
# Objectives:
#   1. Assert zero build-host leaks (direct_url.json, REQUESTED, buildroot paths).
#   2. Assert pure-Python vs binary ELF layout guarantees & .dist-info presence.
#   3. Smoke-test top-level module imports cleanly inside %{buildroot} without
#      depending on system site-packages or modifying host directories.
# ==============================================================================
set -eo pipefail

usage() {
  local rc="${1:-1}"
  cat >&2 << 'EOF'
Usage:
  pkg-pyverify.sh --python <bin> --buildroot <dir> --prefix <prefix> [--pure 0|1] [--bundled 0|1] [--import-modules <csv>] [--exclude-imports <csv>]
EOF
  exit "$rc"
}

_require_arg() {
  if [ "$2" -lt 2 ]; then
    echo "ERROR: Missing value for option '$1'" >&2
    exit 2
  fi
}

PYTHON_BIN=""
BUILDROOT=""
PREFIX="/usr"
IS_PURE="0"
IS_BUNDLED="0"
IMPORT_MODULES=""
EXCLUDE_IMPORTS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --python)          _require_arg "$1" "$#"; PYTHON_BIN="$2"; shift 2 ;;
    --buildroot)       _require_arg "$1" "$#"; BUILDROOT="$2"; shift 2 ;;
    --prefix)          _require_arg "$1" "$#"; PREFIX="$2"; shift 2 ;;
    --pure)            _require_arg "$1" "$#"; IS_PURE="$2"; shift 2 ;;
    --bundled)         _require_arg "$1" "$#"; IS_BUNDLED="$2"; shift 2 ;;
    --import-modules)  _require_arg "$1" "$#"; IMPORT_MODULES="$2"; shift 2 ;;
    --exclude-imports) _require_arg "$1" "$#"; EXCLUDE_IMPORTS="$2"; shift 2 ;;
    -h|--help)         usage 0 ;;
    *) echo "ERROR: Unknown option: $1" >&2; usage 1 ;;
  esac
done

[ -n "$PYTHON_BIN" ] && [ -n "$BUILDROOT" ] || usage
if [ ! -x "$PYTHON_BIN" ]; then
  echo "ERROR: Python interpreter '$PYTHON_BIN' not found or executable." >&2
  exit 1
fi
if ! "$PYTHON_BIN" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 13) else 1)' >/dev/null 2>&1; then
  echo "ERROR: Python 3.13+ is required (got '$PYTHON_BIN': $("$PYTHON_BIN" --version 2>&1 || echo unknown))." >&2
  exit 1
fi

# 1. Verify metadata cleanliness inside buildroot
echo "==> Checking Python buildroot hygiene (${BUILDROOT})..."
mapfile -t LEAKED_META < <(find "$BUILDROOT" \( -name direct_url.json -o -name REQUESTED \))
if [ "${#LEAKED_META[@]}" -gt 0 ]; then
  echo "ERROR: Leaked PEP 610/pip host metadata in buildroot:" >&2
  printf '  %s\n' "${LEAKED_META[@]}" >&2
  exit 1
fi

mapfile -t DISTINFOS < <(find "$BUILDROOT" -type d -name '*.dist-info')
if [ "${#DISTINFOS[@]}" -eq 0 ]; then
  echo "ERROR: No .dist-info metadata directory found inside buildroot!" >&2
  exit 1
fi

set +e
_leak_out="$(grep -rnF -- "$BUILDROOT" "${DISTINFOS[@]}" 2>&1)"
_grep_rc=$?
set -e
if [ "$_grep_rc" -eq 0 ]; then
  echo "ERROR: Buildroot path leaked into .dist-info metadata:" >&2
  printf '%s\n' "$_leak_out" >&2
  exit 1
elif [ "$_grep_rc" -ne 1 ]; then
  echo "ERROR: grep failed while scanning .dist-info (exit $_grep_rc):" >&2
  printf '%s\n' "$_leak_out" >&2
  exit 1
fi

"$PYTHON_BIN" - "$BUILDROOT" << 'PYCLEANPYC'
import marshal, os, sys
from pathlib import Path

br = sys.argv[1]
def _scan_code(co, path):
    if br in getattr(co, "co_filename", ""):
        sys.exit(f"ERROR: Buildroot path '{br}' leaked into compiled bytecode '{path}' (co_filename={co.co_filename!r})")
    for const in getattr(co, "co_consts", ()):
        if type(const) is type(co):
            _scan_code(const, path)

for root, _, files in os.walk(br):
    for fn in files:
        if not fn.endswith(".pyc"):
            continue
        p = Path(root) / fn
        with p.open("rb") as fh:
            hdr = fh.read(16)
            if len(hdr) != 16:
                sys.exit(f"ERROR: Truncated bytecode header in '{p}' ({len(hdr)} bytes)")
            co = marshal.load(fh)
        _scan_code(co, p)
PYCLEANPYC

if [ "$IS_PURE" = "1" ] && [ "$IS_BUNDLED" = "0" ]; then
  mapfile -t BAD_SO < <(find "$BUILDROOT" -type f \( -name '*.so' -o -name '*.so.*' \))
  if [ "${#BAD_SO[@]}" -gt 0 ]; then
    echo "ERROR: Pure-python package contains compiled shared library:" >&2
    printf '  %s\n' "${BAD_SO[@]}" >&2
    exit 1
  fi
elif [ "$IS_PURE" = "0" ] && [ "$IS_BUNDLED" = "0" ]; then
  mapfile -t FOUND_SO < <(find "$BUILDROOT" -type f -regextype posix-extended -regex '.*\.so(\.[0-9]+)*$')
  if [ "${#FOUND_SO[@]}" -eq 0 ]; then
    echo "ERROR: Archful package (is_pure_python=0) produced zero compiled .so extensions (silent pure-Python fallback?)" >&2
    exit 1
  fi
fi

# 2. Import smoke check against staged buildroot site-packages
SITEDIR="$("$PYTHON_BIN" - "$PREFIX" "$IS_PURE" << 'PYPATH'
import sys, sysconfig
prefix, is_pure = sys.argv[1], sys.argv[2]
print(sysconfig.get_path("purelib" if is_pure == "1" else "platlib", vars={"base": prefix, "platbase": prefix}))
PYPATH
)"
ALT_SITEDIR="$("$PYTHON_BIN" - "$PREFIX" "$IS_PURE" << 'PYPATH2'
import sys, sysconfig
prefix, is_pure = sys.argv[1], sys.argv[2]
print(sysconfig.get_path("platlib" if is_pure == "1" else "purelib", vars={"base": prefix, "platbase": prefix}))
PYPATH2
)"

STAGE_SITE="${BUILDROOT}${SITEDIR}"
STAGE_ALT="${BUILDROOT}${ALT_SITEDIR}"
if [ "$IS_BUNDLED" = "1" ]; then
  STAGE_SITE="$(find "${BUILDROOT}${PREFIX}" -type d -name site-packages | head -n1)"
  STAGE_ALT=""
fi

export PYTHONPATH="${STAGE_SITE}${STAGE_ALT:+:${STAGE_ALT}}"
export PYTHONDONTWRITEBYTECODE=1

(
cd /
"$PYTHON_BIN" - "$STAGE_SITE" "$IMPORT_MODULES" "$EXCLUDE_IMPORTS" << 'PYIMPORT'
import importlib, os, sys
from pathlib import Path

sys.path = [p for p in sys.path if p not in ("", "/")]
site_dir = Path(sys.argv[1])
explicit = [m.strip() for m in sys.argv[2].replace(",", " ").split() if m.strip()]
excludes = {e.strip() for e in sys.argv[3].replace(",", " ").split() if e.strip()}

if explicit:
    candidates = explicit
else:
    candidates = []
    # Check .dist-info/top_level.txt first, then fall back to top-level dirs/.py modules
    for tl in sorted(site_dir.glob("*.dist-info/top_level.txt")):
        for line in tl.read_text(encoding="utf-8", errors="ignore").splitlines():
            mod = line.strip()
            if mod and not mod.startswith("_") and mod not in candidates:
                candidates.append(mod)
    if not candidates:
        for entry in sorted(site_dir.iterdir()):
            if entry.name.endswith((".dist-info", ".egg-info", "__pycache__", ".pth")):
                continue
            if entry.is_dir() and (entry / "__init__.py").is_file():
                candidates.append(entry.name)
            elif entry.is_file() and entry.suffix == ".py":
                candidates.append(entry.stem)
            elif entry.is_file() and entry.name.endswith(".so") and (".cpython-" in entry.name or ".abi3." in entry.name or entry.name.count(".") == 1):
                candidates.append(entry.name.split(".", 1)[0])

candidates = [c for c in candidates if c not in excludes]
if not candidates:
    print("NOTICE: No top-level importable Python modules discovered to smoke-test.")
    sys.exit(0)

for mod in candidates:
    print(f"==> Smoke-importing module '{mod}'...")
    importlib.import_module(mod)
print(f"==> Python verification passed ({len(candidates)} module(s) imported cleanly).")
PYIMPORT
)
