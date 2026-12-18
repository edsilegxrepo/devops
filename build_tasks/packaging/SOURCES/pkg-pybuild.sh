#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-pybuild.sh
# Purpose:     Hermetic PEP 517 wheel builder, installer, binary versioner, and
#              %files manifest generator for EL8+ Python RPM packaging.
#
# Objectives:
#   1. Build PEP 517 wheels strictly offline (--no-deps --no-index
#      --no-build-isolation) by default, or ephemerally in /tmp when
#      allow_isolated_build=1 (using /opt/py-wheelhouse/<pyver> when seeded).
#   2. Install cleanly into %{buildroot} without direct_url.json / REQUESTED /
#      buildroot path leaks, version console scripts (<tool>-<pyver>), and
#      emit a deterministic %files manifest (-f python_pkg.files).
#   3. Support shared /usr site-packages, isolated /opt/lib/python* runtimes,
#      and self-contained /opt/<app> bundled venvs (--bundled 1).
# ==============================================================================
set -eo pipefail

export PIP_BREAK_SYSTEM_PACKAGES=1

usage() {
  cat >&2 << 'EOF'
Usage:
  pkg-pybuild.sh build   --python <bin> --pyver <X.Y> --wheel-dir <dir> [--src-dir <dir>] [--isolated-build 0|1] [--wheelhouse <dir>]
  pkg-pybuild.sh install --python <bin> --pyver <X.Y> --buildroot <dir> --prefix <prefix> --wheel-dir <dir> --files-out <file> [options]
EOF
  exit 1
}

[ $# -lt 1 ] && usage
SUBCMD="$1"
shift

case "$SUBCMD" in
  build)
    PYTHON_BIN=""
    PYVER="3.13"
    WHEEL_DIR=""
    SRC_DIR="."
    ISOLATED_BUILD="0"
    WHEELHOUSE_DIR=""

    while [ $# -gt 0 ]; do
      case "$1" in
        --python)         PYTHON_BIN="$2"; shift 2 ;;
        --pyver)          PYVER="$2"; shift 2 ;;
        --wheel-dir)      WHEEL_DIR="$2"; shift 2 ;;
        --src-dir)        SRC_DIR="$2"; shift 2 ;;
        --isolated-build) ISOLATED_BUILD="$2"; shift 2 ;;
        --wheelhouse)     WHEELHOUSE_DIR="$2"; shift 2 ;;
        *) echo "ERROR: Unknown build option: $1" >&2; usage ;;
      esac
    done

    [ -n "$PYTHON_BIN" ] && [ -n "$WHEEL_DIR" ] || usage
    if [ ! -x "$PYTHON_BIN" ]; then
      echo "ERROR: Python interpreter '$PYTHON_BIN' not found or not executable." >&2
      exit 1
    fi

    rm -rf -- "$WHEEL_DIR"
    mkdir -p -- "$WHEEL_DIR"

    if [ "$ISOLATED_BUILD" = "1" ]; then
      _wh="${WHEELHOUSE_DIR:-/opt/py-wheelhouse/${PYVER}}"
      if [ -d "$_wh" ] && [ -n "$(ls -A "$_wh" 2>/dev/null)" ]; then
        echo "==> Building PEP 517 wheel (ephemeral venv, offline wheelhouse: $_wh)..."
        "$PYTHON_BIN" -m pip wheel \
          --no-deps --no-index --find-links="$_wh" \
          --verbose --wheel-dir "$WHEEL_DIR" "$SRC_DIR"
      else
        echo "==> Building PEP 517 wheel (ephemeral /tmp build isolation for build-only backend)..."
        "$PYTHON_BIN" -m pip wheel \
          --no-deps --verbose --wheel-dir "$WHEEL_DIR" "$SRC_DIR"
      fi
    else
      echo "==> Building PEP 517 wheel (strict offline: --no-deps --no-index --no-build-isolation)..."
      "$PYTHON_BIN" -m pip wheel \
        --no-deps --no-index --no-build-isolation \
        --verbose --wheel-dir "$WHEEL_DIR" "$SRC_DIR"
    fi

    mapfile -t BUILT_WHEELS < <(find "$WHEEL_DIR" -maxdepth 1 -type f -name '*.whl' | sort)
    if [ "${#BUILT_WHEELS[@]}" -ne 1 ]; then
      echo "ERROR: Expected exactly 1 wheel in '$WHEEL_DIR', found ${#BUILT_WHEELS[@]}." >&2
      exit 1
    fi
    echo "==> Built wheel: ${BUILT_WHEELS[0]}"
    ;;

  install)
    PYTHON_BIN=""
    PYVER="3.13"
    BUILDROOT=""
    PREFIX="/usr"
    WHEEL_DIR=""
    SRC_DIR="."
    FILES_OUT=""
    IS_PURE="0"
    IS_BUNDLED="0"
    PY_ISOLATED="0"
    PKG_OWNER="root"
    PKG_GROUP="root"
    PKG_MODNAME=""
    BIN_ALIAS_NAME=""
    IS_GLOBAL_DEFAULT="0"
    CLEAN_C_SOURCES="1"
    WHEELHOUSE_DIR=""
    ALLOW_BINARY=""

    while [ $# -gt 0 ]; do
      case "$1" in
        --python)          PYTHON_BIN="$2"; shift 2 ;;
        --pyver)           PYVER="$2"; shift 2 ;;
        --buildroot)       BUILDROOT="$2"; shift 2 ;;
        --prefix)          PREFIX="$2"; shift 2 ;;
        --wheel-dir)       WHEEL_DIR="$2"; shift 2 ;;
        --src-dir)         SRC_DIR="$2"; shift 2 ;;
        --files-out)       FILES_OUT="$2"; shift 2 ;;
        --pure)            IS_PURE="$2"; shift 2 ;;
        --bundled)         IS_BUNDLED="$2"; shift 2 ;;
        --isolated)        PY_ISOLATED="$2"; shift 2 ;;
        --owner)           PKG_OWNER="$2"; shift 2 ;;
        --group)           PKG_GROUP="$2"; shift 2 ;;
        --modname)         PKG_MODNAME="$2"; shift 2 ;;
        --binary-name)     BIN_ALIAS_NAME="$2"; shift 2 ;;
        --global-default)  IS_GLOBAL_DEFAULT="$2"; shift 2 ;;
        --clean-c-sources) CLEAN_C_SOURCES="$2"; shift 2 ;;
        --wheelhouse)      WHEELHOUSE_DIR="$2"; shift 2 ;;
        --allow-binary)    ALLOW_BINARY="$2"; shift 2 ;;
        *) echo "ERROR: Unknown install option: $1" >&2; usage ;;
      esac
    done

    [ -n "$PYTHON_BIN" ] && [ -n "$BUILDROOT" ] && [ -n "$WHEEL_DIR" ] && [ -n "$FILES_OUT" ] || usage
    if [ ! -x "$PYTHON_BIN" ]; then
      echo "ERROR: Python interpreter '$PYTHON_BIN' not found or not executable." >&2
      exit 1
    fi

    mapfile -t BUILT_WHEELS < <(find "$WHEEL_DIR" -maxdepth 1 -type f -name '*.whl' | sort)
    if [ "${#BUILT_WHEELS[@]}" -ne 1 ]; then
      echo "ERROR: Expected exactly 1 wheel in '$WHEEL_DIR', found ${#BUILT_WHEELS[@]}." >&2
      exit 1
    fi
    WHEEL_FILE="${BUILT_WHEELS[0]}"

    if [ "$IS_BUNDLED" = "1" ]; then
      echo "==> Installing bundled standalone app venv into ${BUILDROOT}${PREFIX}..."
      VENV_ROOT="${BUILDROOT}${PREFIX}"
      mkdir -p "$(dirname "$VENV_ROOT")"
      "$PYTHON_BIN" -m venv --without-pip "$VENV_ROOT"

      # Anchor venv python symlinks cleanly to target host interpreter (not buildroot)
      rm -f "${VENV_ROOT}/bin/python" "${VENV_ROOT}/bin/python3" "${VENV_ROOT}/bin/python${PYVER}"
      ln -sf "$PYTHON_BIN" "${VENV_ROOT}/bin/python${PYVER}"
      ln -sf "python${PYVER}" "${VENV_ROOT}/bin/python3"
      ln -sf "python3" "${VENV_ROOT}/bin/python"

      # Strip buildroot prefix from pyvenv.cfg and activate* scripts so RPM check-buildroot passes
      if [ -f "${VENV_ROOT}/pyvenv.cfg" ]; then
        _py_home="$(dirname "$PYTHON_BIN")"
        sed -i -e "s|^home = .*|home = ${_py_home}|" -e "s|${BUILDROOT}||g" "${VENV_ROOT}/pyvenv.cfg"
      fi
      if [ -d "${VENV_ROOT}/bin" ]; then
        find "${VENV_ROOT}/bin" -maxdepth 1 -type f \( -name 'activate*' -o -name 'Activate*' \) \
          -exec sed -i "s|${BUILDROOT}||g" {} +
      fi

      PIP_ARGS=(--python "${VENV_ROOT}/bin/python" install --no-compile --no-warn-script-location --ignore-installed)
      _wh="${WHEELHOUSE_DIR:-/opt/py-wheelhouse/${PYVER}}"
      if [ -n "$WHEELHOUSE_DIR" ] || { [ -d "$_wh" ] && [ -n "$(ls -A "$_wh" 2>/dev/null)" ]; }; then
        PIP_ARGS+=(--no-index --find-links="$_wh")
      fi
      if [ -n "$ALLOW_BINARY" ]; then
        PIP_ARGS+=(--only-binary "$ALLOW_BINARY")
      else
        PIP_ARGS+=(--no-binary :all:)
      fi
      "$PYTHON_BIN" -m pip "${PIP_ARGS[@]}" "$WHEEL_FILE"

      # Rewrite buildroot python shebangs inside bundled venv bin/ (leave non-python scripts untouched)
      if [ -d "${VENV_ROOT}/bin" ]; then
        for f in "${VENV_ROOT}/bin/"*; do
          [ -f "$f" ] && [ ! -L "$f" ] || continue
          IFS= read -r _shebang < "$f" || true
          if [[ "$_shebang" =~ ^#!.*python ]]; then
            sed -i "1s|^#!.*|#!${PREFIX}/bin/python${PYVER}|" "$f"
          fi
        done
      fi
    else
      echo "==> Installing wheel '${WHEEL_FILE}' into '${BUILDROOT}' (prefix: '${PREFIX}')..."
      _pip_compile_arg=""
      if [ "$PY_ISOLATED" = "1" ] || [ "$PREFIX" != "/usr" ]; then
        _pip_compile_arg="--no-compile"
      fi
      "$PYTHON_BIN" -m pip install "$WHEEL_FILE" \
        --root "$BUILDROOT" \
        --prefix "$PREFIX" \
        --no-deps --no-index --no-build-isolation \
        --ignore-installed --no-warn-script-location ${_pip_compile_arg}
    fi

    # 1b. Byte-compile non-/usr trees (brp-python-bytecompile only compiles /usr/lib*/python*)
    if [ "$IS_BUNDLED" = "1" ] || [ "$PY_ISOLATED" = "1" ] || [ "$PREFIX" != "/usr" ]; then
      echo "==> Compiling bytecode under '${PREFIX}' with stripped buildroot prefix..."
      while IFS= read -r -d '' _sp; do
        "$PYTHON_BIN" -m compileall -q -f -s "$BUILDROOT" -o 0 -o 1 "$_sp"
      done < <(find "${BUILDROOT}${PREFIX}" -type d -name site-packages -print0)
    fi

    # 1. Strip build-host metadata artifacts & stamp INSTALLER=rpm cleanly
    find "$BUILDROOT" -name INSTALLER -exec sh -c 'printf "rpm\n" > "$1"' _ {} \;
    while IFS= read -r -d '' di; do
      for drop_f in direct_url.json REQUESTED; do
        if [ -f "${di}/${drop_f}" ]; then
          rm -f -- "${di}/${drop_f}"
          if [ -f "${di}/RECORD" ]; then
            sed -i "/\/${drop_f},/d" "${di}/RECORD"
          fi
        fi
      done
    done < <(find "$BUILDROOT" -type d -name '*.dist-info' -print0)

    # 2. Remove stray bin/__pycache__ directories
    rm -rf -- "${BUILDROOT}${PREFIX}/bin/__pycache__"

    # 3. Fix shared library permissions and optionally purge intermediate C/Cython sources
    if [ "$IS_PURE" = "0" ] || [ "$IS_BUNDLED" = "1" ]; then
      find "$BUILDROOT" -type f \( -name '*.so' -o -name '*.so.*' \) -exec chmod 0755 {} +
    fi

    if [ "$IS_BUNDLED" = "0" ] && [ "$IS_PURE" = "0" ] && [ "$CLEAN_C_SOURCES" = "1" ]; then
      _target_mod="${PKG_MODNAME:+/${PKG_MODNAME}}"
      while IFS= read -r -d '' _cfile; do
        echo "$_cfile"
        _rel_sp="${_cfile#*site-packages/}"
        rm -f -- "$_cfile"
        if [ -n "$_rel_sp" ] && [ "$_rel_sp" != "$_cfile" ]; then
          find "$BUILDROOT" -name RECORD -exec sed -i "\|^${_rel_sp//./\\.},|d" {} +
        fi
      done < <(find "$BUILDROOT" -path "*/site-packages${_target_mod}/*" \( -name '*.c' -o -name '*.pyx' \) -type f -print0)
    fi

    # 4. Version console scripts for multi-version co-existence (shared mode only)
    if [ "$IS_BUNDLED" = "0" ] && [ -d "${BUILDROOT}${PREFIX}/bin" ]; then
      _major="${PYVER%%.*}"
      pushd "${BUILDROOT}${PREFIX}/bin" >/dev/null

      # Phase 1: Drop upstream pre-suffixed aliases if base binary exists
      for f in *; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        _base=""
        if [[ "$f" == *"-${PYVER}" ]]; then
          _base="${f%"-${PYVER}"}"
        elif [[ "$f" == *"${PYVER}" ]]; then
          _base="${f%"${PYVER}"}"
        elif [[ "$f" == *"-${_major}" ]]; then
          _base="${f%"-${_major}"}"
        elif [[ "$f" == *"${_major}" ]]; then
          _base="${f%"${_major}"}"
        fi
        if [ -n "$_base" ] && [ -f "$_base" ]; then
          rm -f -- "$f"
          _f_re="${f//./\\.}"
          find "$BUILDROOT" -name RECORD -exec sed -i "\|bin/${_f_re},|d" {} +
        fi
      done

      # Phase 2: Rename base binaries -> <tool>-<pyver> and link <tool><pyver> -> <tool>-<pyver>
      for f in *; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        [[ "$f" == *"-${PYVER}" || "$f" == *"${PYVER}" ]] && continue
        mv -f -- "$f" "${f}-${PYVER}"
        ln -sf "${f}-${PYVER}" "${f}${PYVER}"
        _f_re="${f//./\\.}"
        find "$BUILDROOT" -name RECORD -exec sed -i "s|bin/${_f_re},|bin/${f}-${PYVER},|g" {} +

        if [ "$IS_GLOBAL_DEFAULT" = "1" ]; then
          if [ -z "$BIN_ALIAS_NAME" ] || [ "$BIN_ALIAS_NAME" = "$f" ]; then
            ln -sf "${f}-${PYVER}" "${f}-${_major}"
            ln -sf "${f}${PYVER}" "${f}${_major}"
            ln -sf "${f}${_major}" "${f}"
          fi
        fi
      done

      popd >/dev/null
    fi

    # 5. Generate deterministic %files manifest covering post-%install bytecompilation cleanly
    "$PYTHON_BIN" - "$PYTHON_BIN" "$BUILDROOT" "$PREFIX" "$IS_PURE" "$IS_BUNDLED" "$PY_ISOLATED" "$PKG_OWNER" "$PKG_GROUP" "$FILES_OUT" << 'PYMANI'
import os, sys, sysconfig
from pathlib import Path

py_bin, buildroot, prefix, is_pure, is_bundled, py_isolated, pkg_owner, pkg_group, files_out = sys.argv[1:10]
br = Path(buildroot)
out_lines: list[str] = []
custom_owner = (py_isolated == "1" or is_bundled == "1") and (pkg_owner != "root" or pkg_group != "root")

if is_bundled == "1":
    if custom_owner:
        out_lines.append(f"%defattr(-,{pkg_owner},{pkg_group},-)")
    out_lines.append(f"{prefix}/")
    if custom_owner:
        out_lines.append("%defattr(-,root,root,-)")
    Path(files_out).write_text("\n".join(out_lines) + "\n", encoding="utf-8")
    sys.exit(0)

vars_map = {"base": prefix, "platbase": prefix}
key = "purelib" if is_pure == "1" else "platlib"
sitedir = sysconfig.get_path(key, vars=vars_map)
alt_key = "platlib" if is_pure == "1" else "purelib"
alt_sitedir = sysconfig.get_path(alt_key, vars=vars_map)

site_br = br / sitedir.lstrip("/")
alt_br = br / alt_sitedir.lstrip("/")

# Guard against pure/arch placement mismatches
if is_pure == "1" and alt_sitedir != sitedir and alt_br.exists():
    so_hits = list(alt_br.rglob("*.so"))
    if so_hits or any(alt_br.iterdir()):
        sys.exit(f"ERROR: Pure-python package unexpectedly populated '{alt_sitedir}': {so_hits}")

if is_pure == "1" and site_br.exists():
    so_hits = list(site_br.rglob("*.so"))
    if so_hits:
        sys.exit(f"ERROR: Pure-python package contains compiled .so file(s): {so_hits}")

if not site_br.exists():
    # Fall back cleanly if pure/plat path resolved identically or alt exists
    if alt_br.exists() and any(alt_br.iterdir()):
        site_br = alt_br
        sitedir = alt_sitedir
    else:
        sys.exit(f"ERROR: Expected installed Python directory missing: {site_br}")

if custom_owner:
    out_lines.append(f"%defattr(-,{pkg_owner},{pkg_group},-)")

for root_dir in ([site_br] + ([alt_br] if (is_pure == "0" and alt_sitedir != sitedir and alt_br.exists()) else [])):
    base_dir = sitedir if root_dir == site_br else alt_sitedir
    for entry in sorted(root_dir.iterdir()):
        rel_rpm = f"{base_dir}/{entry.name}"
        if entry.is_dir():
            # Owning the top-level directory cleanly covers __pycache__/*.pyc created later by brp-python-bytecompile
            out_lines.append(f"{rel_rpm}/")
        elif entry.name.endswith(".py"):
            out_lines.append(f"%pycached {rel_rpm}")
        else:
            out_lines.append(rel_rpm)

bindir_rpm = f"{prefix}/bin"
bindir_br = br / bindir_rpm.lstrip("/")
if bindir_br.is_dir():
    for bentry in sorted(bindir_br.iterdir()):
        out_lines.append(f"{bindir_rpm}/{bentry.name}")

if custom_owner:
    out_lines.append("%defattr(-,root,root,-)")

Path(files_out).write_text("\n".join(out_lines) + "\n", encoding="utf-8")
PYMANI
    echo "==> Generated %files manifest: $FILES_OUT"
    ;;

  *)
    echo "ERROR: Unknown subcommand '$SUBCMD'" >&2
    usage
    ;;
esac
