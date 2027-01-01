#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-checkiso.sh
# Purpose:     Verify ELF DT_NEEDED, DT_SONAME, DT_RPATH/DT_RUNPATH, and hermetic
#              ldd resolution for /opt/lib isolated packages and Apache modules.
# Applicability: Native EL C/C++ packages and Apache modules (RPM %check).
#
# Objectives:
#   Ensure dynamic ELF binaries and shared libraries under %{buildroot} resolve
#   against their isolated /opt/lib prefixes rather than OS system libraries,
#   carry non-empty DT_RPATH/DT_RUNPATH when resolving buildroot libs, and avoid
#   forbidden system DT_NEEDED entries (such as OS OpenSSL).
#
# Core Components:
#   - usage()        : Prints CLI synopsis/options and exits cleanly.
#   - _require_arg() : Guard ensuring value-taking CLI options have an argument.
#   - Section 1      : CLI option parsing, path normalization & buildroot validation.
#   - Section 2      : Isolated dependency stem/DT_SONAME discovery (--deps/--stems).
#   - Section 3      : Per-ELF readelf/ldd inspection, self-RPATH & leak checks.
#
# Functionality & Data Flows:
#   1. Parses CLI flags and normalizes BUILDROOT, SRCBASE, and EXTRA_LIBDIR.
#   2. Enumerates shared libraries under ${SRCBASE}/<dep>/${LIBSUBDIR} for --deps
#      and merges explicit --stems to build the watched stem and SONAME sets.
#   3. Walks every dynamic ELF (readelf -l matching DYNAMIC) in BUILDROOT:
#      - Rejects DT_NEEDED entries matching --forbidden.
#      - Enforces strict ${SRCBASE}/* and $ORIGIN RPATH/RUNPATH allowlist (unless
#        --no-allow-rpath is passed), rejecting empty segments and '..' traversal.
#      - Runs ldd (hermetic LD_LIBRARY_PATH="" unless --libdir is provided).
#      - Verifies self-RPATH (${EXTRA_LIBDIR#${BUILDROOT}} or $ORIGIN) when
#        libraries resolve against --libdir.
#      - Cross-checks dep stems against real DT_SONAMEs and rejects OS leaks.
#
# Synopsis:
#   pkg-checkiso.sh --buildroot <dir> [--srcbase <dir>] [--libdir <dir>]
#                   [--preload-dir <dir>] [--libsubdir <name>] [--forbidden <ere>]
#                   [--deps "<dep1> <dep2> ..."] [--stems "<stem1> <stem2> ..."]
#                   [--allow-rpath-prefix <dir>]... [--no-allow-rpath]
#
# Options:
#   --buildroot <dir>   : Staging buildroot to scan for dynamic ELF objects (required)
#   --srcbase <dir>     : Base isolated prefix (default: /opt/lib)
#   --libdir <dir>      : Package buildroot libdir for preload + self-RPATH check
#   --preload-dir <dir> : Buildroot libdir to preload during trace without enforcing self-RPATH
#   --libsubdir <name>  : Library subdirectory under each dep prefix (default: lib64)
#   --forbidden <ere>   : Extended regex of prohibited DT_NEEDED entries
#   --deps "<list>"     : Space-separated isolated dependency directory names
#   --stems "<list>"    : Additional library stems to guard against OS library leaks
#   --allow-rpath-prefix <dir> : Additional allowed immutable DT_RPATH prefix (repeatable;
#                                $JAVA_HOME and $ORACLE_HOME are allowed automatically when set)
#   --no-allow-rpath    : Disable strict ${srcbase}/ + $ORIGIN/$JAVA_HOME/$ORACLE_HOME RPATH & DT_RUNPATH checks
#   -h, --help          : Show usage summary and exit 0
# ==============================================================================
set -euo pipefail
export LC_ALL=C

# ------------------------------------------------------------------------------
# 1. Defaults & CLI Option Parsing
# ------------------------------------------------------------------------------
BUILDROOT=""
SRCBASE="/opt/lib"
EXTRA_LIBDIR=""
PRELOAD_DIR=""
LIBSUBDIR="lib64"
FORBIDDEN_NEEDED=""
DEPS=""
STEMS=""
ALLOW_RPATH=1
ALLOW_RPATH_PREFIXES=()

# Display CLI synopsis and options summary from header comments
usage() {
  awk '/^# Synopsis:/,/^# ====/ { if (/^# ====/) exit; sub(/^# ?/, ""); print }' "$0"
  exit 0
}

# Validate that a value-taking option received at least one remaining argument
_require_arg() {
  if [ "$2" -lt 2 ]; then
    echo "ERROR: Missing value for argument '$1'" >&2
    exit 2
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --buildroot)      _require_arg "$1" "$#"; BUILDROOT="$2"; shift 2 ;;
    --srcbase)        _require_arg "$1" "$#"; SRCBASE="$2"; shift 2 ;;
    --libdir)         _require_arg "$1" "$#"; EXTRA_LIBDIR="$2"; shift 2 ;;
    --preload-dir)    _require_arg "$1" "$#"; PRELOAD_DIR="$2"; shift 2 ;;
    --libsubdir)      _require_arg "$1" "$#"; LIBSUBDIR="$2"; shift 2 ;;
    --forbidden)      _require_arg "$1" "$#"; FORBIDDEN_NEEDED="$2"; shift 2 ;;
    --deps)           _require_arg "$1" "$#"; DEPS="$2"; shift 2 ;;
    --stems)              _require_arg "$1" "$#"; STEMS="$2"; shift 2 ;;
    --allow-rpath-prefix) _require_arg "$1" "$#"; ALLOW_RPATH_PREFIXES+=("${2%/}"); shift 2 ;;
    --no-allow-rpath)     ALLOW_RPATH=0; shift ;;
    -h|--help)        usage ;;
    *)
      echo "ERROR: Unknown argument '$1'" >&2
      exit 2
      ;;
  esac
done

BUILDROOT="${BUILDROOT%/}"
SRCBASE="${SRCBASE%/}"
EXTRA_LIBDIR="${EXTRA_LIBDIR%/}"
PRELOAD_DIR="${PRELOAD_DIR%/}"

# Automatically whitelist $JAVA_HOME and $ORACLE_HOME as immutable DT_RPATH prefixes when set
if [ -n "${JAVA_HOME:-}" ]; then
  ALLOW_RPATH_PREFIXES+=("${JAVA_HOME%/}")
fi
if [ -n "${ORACLE_HOME:-}" ]; then
  ALLOW_RPATH_PREFIXES+=("${ORACLE_HOME%/}")
fi

if [ -z "${BUILDROOT}" ] || [ ! -d "${BUILDROOT}" ]; then
  echo "ERROR: Valid --buildroot directory is required (got '${BUILDROOT}')" >&2
  exit 1
fi

if [ -n "${PRELOAD_DIR}" ] && [ ! -d "${PRELOAD_DIR}" ]; then
  echo "WARN: --preload-dir '${PRELOAD_DIR}' does not exist; skipping preload from it" >&2
fi

EXPECTED_SELF_RPATH=""
if [ -n "${EXTRA_LIBDIR}" ]; then
  case "${EXTRA_LIBDIR}" in
    "${BUILDROOT}/"*) EXPECTED_SELF_RPATH="${EXTRA_LIBDIR#"${BUILDROOT}"}" ;;
  esac
fi

# ------------------------------------------------------------------------------
# 2. Isolated Dependency Stem & SONAME Collection
# ------------------------------------------------------------------------------
echo "==> Verifying ELF isolation (readelf NEEDED/RPATH + ldd)..."

_iso_dep_stems=""
_iso_dep_sonames=""
_all_stems=""
for _dep in ${DEPS}; do
  [ -n "$_dep" ] || continue
  _dep_libdir="${SRCBASE}/${_dep}/${LIBSUBDIR}"
  if [ ! -d "${_dep_libdir}" ]; then
    echo "ERROR: Isolated dependency directory '${_dep_libdir}' does not exist (--deps '${_dep}')" >&2
    exit 1
  fi
  for _so_path in "${_dep_libdir}"/lib*.so*; do
    [ -e "$_so_path" ] || continue
    _so_base="$(basename "$_so_path")"
    _so_stem="${_so_base%%.so*}"
    _iso_dep_stems="${_iso_dep_stems}${_so_stem}
"
    _all_stems="${_all_stems}${_so_stem}
"
    _so_name="$({ readelf -d "$_so_path" 2>/dev/null || true; } | sed -En 's/.*\(SONAME\).*\[(.*)\]/\1/p' | head -n1 || true)"
    _iso_dep_sonames="${_iso_dep_sonames}${_so_name:-${_so_base}}
"
  done
done

for _s in ${STEMS}; do
  [ -n "$_s" ] || continue
  _all_stems="${_all_stems}${_s}
"
done

# ------------------------------------------------------------------------------
# 3. Per-ELF Dynamic Section, Self-RPATH & Leak Verification
# ------------------------------------------------------------------------------
find "${BUILDROOT}" -type f -print0 | while IFS= read -r -d '' _elf; do
  _phdrs="$(readelf -l "$_elf" 2>/dev/null || true)"
  grep -q "DYNAMIC" <<< "${_phdrs}" || continue
  _dyn_out="$(readelf -d "$_elf" 2>/dev/null || true)"
  if [ "${ALLOW_RPATH}" -eq 1 ] && grep -q "(RUNPATH)" <<< "${_dyn_out}"; then
    echo "ERROR: ${_elf} uses DT_RUNPATH instead of DT_RPATH (pass -Wl,--disable-new-dtags; check for --enable-new-dtags from ExtUtils::Embed/config tools):" >&2
    grep "(RUNPATH)" <<< "${_dyn_out}" >&2
    exit 1
  fi
  _rpaths="$(printf '%s\n' "${_dyn_out}" | sed -En 's/.*\((RPATH|RUNPATH)\).*: \[(.*)\]/\2/p' | tr '\n' ':' | sed 's/:$//')"
  _needed="$(printf '%s\n' "${_dyn_out}" | sed -En 's/.*\(NEEDED\).*\[(.*)\]/\1/p')"
  _needed_inline="$(printf '%s\n' "${_needed}" | tr '\n' ' ' | sed 's/ *$//')"

  if [ "${ALLOW_RPATH}" -eq 1 ] && [ -n "${_rpaths}" ]; then
    case ":${_rpaths}:" in
      *::*)
        echo "ERROR: Empty RPATH/RUNPATH segment in ${_elf} ([${_rpaths}])" >&2
        exit 1
        ;;
    esac
    _old_ifs="$IFS"
    IFS=:
    for _rp in ${_rpaths}; do
      _rp_ok=0
      case "$_rp" in
        "${SRCBASE}/"*|\$ORIGIN|\$ORIGIN/*)
          _rp_ok=1
          ;;
        *)
          for _ap in "${ALLOW_RPATH_PREFIXES[@]}"; do
            [ -n "${_ap}" ] || continue
            if [ "${_rp}" = "${_ap}" ] || [[ "${_rp}" == "${_ap}/"* ]]; then
              _rp_ok=1
              break
            fi
          done
          ;;
      esac
      if [ "${_rp_ok}" -eq 1 ]; then
        case "$_rp" in
          */..|*/../*)
            echo "ERROR: '..' traversal in RPATH '${_rp}' of ${_elf}" >&2
            exit 1
            ;;
        esac
      else
        echo "ERROR: Disallowed RPATH '${_rp}' in ${_elf} (expected ${SRCBASE}/..., \$ORIGIN, \$JAVA_HOME, \$ORACLE_HOME, or --allow-rpath-prefix)" >&2
        exit 1
      fi
    done
    IFS="$_old_ifs"
  fi

  if [ -n "${FORBIDDEN_NEEDED}" ] && [ -n "${_needed}" ]; then
    if grep -Eq "^(${FORBIDDEN_NEEDED})$" <<< "${_needed}"; then
      echo "ERROR: ${_elf} has forbidden DT_NEEDED entry matching '${FORBIDDEN_NEEDED}':" >&2
      printf '%s\n' "${_needed}" >&2
      exit 1
    fi
  fi

  _ld_preload=""
  _extra_preloaded=0
  _nosoname_preload=0
  _trace_libpath=""
  for _pdir in "${EXTRA_LIBDIR}" "${PRELOAD_DIR}"; do
    [ -n "${_pdir}" ] && [ -d "${_pdir}" ] || continue
    case ":${_trace_libpath}:" in
      *":${_pdir}:"*) ;;
      *) _trace_libpath="${_trace_libpath:+${_trace_libpath}:}${_pdir}" ;;
    esac
    for _n in ${_needed}; do
      if [ -e "${_pdir}/${_n}" ]; then
        case ":${_ld_preload}:" in
          *":${_pdir}/${_n}:"*) ;;
          *) _ld_preload="${_ld_preload:+${_ld_preload}:}${_pdir}/${_n}" ;;
        esac
        if [ -n "${EXTRA_LIBDIR}" ] && [ "${_pdir}" = "${EXTRA_LIBDIR}" ]; then
          _extra_preloaded=1
        fi
        _p_dyn="$(readelf -d "${_pdir}/${_n}" 2>/dev/null || true)"
        if ! grep -q "(SONAME)" <<< "${_p_dyn}"; then
          _nosoname_preload=1
        fi
      fi
    done
  done
  _ldso=""
  if [ -n "${_ld_preload}" ]; then
    # Invoke the dynamic linker directly when preloading so -Wl,-z,now libraries
    # with host-executable callbacks (e.g. libc-client mm_dlog) never crash ldd's bash wrapper.
    _ldso="$(printf '%s\n' "${_phdrs}" | sed -En 's/.*\[Requesting program interpreter: (.*)\]/\1/p' | head -n1)"
    if [ -z "${_ldso}" ] || [ ! -x "${_ldso}" ]; then
      _ehdr="$(readelf -h "$_elf" 2>/dev/null || true)"
      if grep -q "ELF32" <<< "${_ehdr}"; then
        _ldso_cands="/lib/ld-linux.so.2 /lib/ld-linux-armhf.so.3"
      else
        _ldso_cands="/lib64/ld-linux-x86-64.so.2 /lib/ld-linux-aarch64.so.1"
      fi
      for _cand in ${_ldso_cands}; do
        if [ -x "${_cand}" ]; then _ldso="${_cand}"; break; fi
      done
    fi
  fi
  if [ -n "${_ld_preload}" ] && [ -n "${_ldso}" ] && [ -x "${_ldso}" ]; then
    if [ "${_nosoname_preload}" -eq 1 ]; then
      # Without DT_SONAME (e.g. libfreeradius-eap.so), glibc cannot deduplicate LD_PRELOAD
      # against DT_NEEDED and still loads the old host copy from DT_RPATH; inhibit the main
      # object's RPATH and search BUILDROOT first, then its own RPATHs (EL8+ compatible).
      _elf_dir="$(dirname "${_elf}")"
      _resolved_rpaths="${_rpaths//\$ORIGIN/${_elf_dir}}"
      _inhibit_libpath="${_trace_libpath}${_resolved_rpaths:+:${_resolved_rpaths}}"
      _ldd_out="$(LD_LIBRARY_PATH="" LD_PRELOAD="" LD_TRACE_LOADED_OBJECTS=1 "${_ldso}" --inhibit-rpath "" --library-path "${_inhibit_libpath}" "$_elf" 2>&1)" || {
        echo "ERROR: ${_ldso} trace failed for ${_elf}:" >&2
        echo "${_ldd_out}" >&2
        exit 1
      }
    else
      # Pass LD_PRELOAD to the statically linked dynamic linker (not --preload, which requires glibc >= 2.30 / EL9+)
      _ldd_out="$(LD_LIBRARY_PATH="" LD_PRELOAD="${_ld_preload}" LD_TRACE_LOADED_OBJECTS=1 "${_ldso}" --library-path "${_trace_libpath}" "$_elf" 2>&1)" || {
        echo "ERROR: ${_ldso} trace failed for ${_elf}:" >&2
        echo "${_ldd_out}" >&2
        exit 1
      }
    fi
  else
    _ldd_out="$(LD_LIBRARY_PATH="${_trace_libpath}" LD_PRELOAD="${_ld_preload}" ldd "$_elf" 2>&1)" || {
      echo "ERROR: ldd failed for ${_elf}:" >&2
      echo "${_ldd_out}" >&2
      exit 1
    }
  fi

  if grep -q "=> not found" <<< "${_ldd_out}"; then
    echo "ERROR: Unresolved shared library in ${_elf} (missing RPATH or lib):" >&2
    echo "${_ldd_out}" >&2
    exit 1
  fi

  if [ -n "${EXPECTED_SELF_RPATH}" ] && [ "${EXPECTED_SELF_RPATH}" != "/usr/lib64" ] && [ "${EXPECTED_SELF_RPATH}" != "/usr/lib" ] && [ "${EXPECTED_SELF_RPATH}" != "/lib64" ] && [ "${EXPECTED_SELF_RPATH}" != "/lib" ] && { [ "${_extra_preloaded}" -eq 1 ] || grep -Fq "=> ${EXTRA_LIBDIR}/" <<< "${_ldd_out}"; }; then
    _has_self_rpath=0
    _old_ifs="$IFS"
    IFS=:
    for _rp in ${_rpaths}; do
      if [ "${_rp}" = "${EXPECTED_SELF_RPATH}" ] || [ "${_rp}" = "\$ORIGIN" ] || [ "${_rp#\$ORIGIN/}" != "${_rp}" ]; then
        _has_self_rpath=1
        break
      fi
    done
    IFS="$_old_ifs"
    if [ "${_has_self_rpath}" -eq 0 ]; then
      echo "ERROR: ${_elf} resolves a library in ${EXTRA_LIBDIR}, but DT_RPATH/DT_RUNPATH ('${_rpaths:-none}') lacks '${EXPECTED_SELF_RPATH}' or \$ORIGIN" >&2
      exit 1
    fi
  fi

  if [ -n "${_iso_dep_sonames}" ]; then
    for _n in ${_needed}; do
      _n_stem="${_n%%.so*}"
      if grep -qxF "${_n_stem}" <<< "${_iso_dep_stems}"; then
        if ! grep -qxF "${_n}" <<< "${_iso_dep_sonames}"; then
          echo "ERROR: ${_elf} DT_NEEDED '${_n}' does not match any isolated DT_SONAME in ${SRCBASE}/ deps" >&2
          exit 1
        fi
      fi
    done
  fi

  for _so_stem in $(printf '%s' "${_all_stems}" | sort -u); do
    [ -n "$_so_stem" ] || continue
    _leak_lines="$(printf '%s\n' "${_ldd_out}" | awk -v stem="${_so_stem}.so" -v src="${SRCBASE}/" -v extra="${EXTRA_LIBDIR:+${EXTRA_LIBDIR}/}" -v preload="${PRELOAD_DIR:+${PRELOAD_DIR}/}" '
      {
        lib = $1
        if (substr(lib, 1, length(stem)) == stem) {
          idx = index($0, "=> ")
          if (idx == 0) next
          rest = substr($0, idx + 3)
          ok_src = (substr(rest, 1, length(src)) == src)
          ok_ext = (extra != "" && substr(rest, 1, length(extra)) == extra)
          ok_pre = (preload != "" && substr(rest, 1, length(preload)) == preload)
          if (!ok_src && !ok_ext && !ok_pre) print $0
        }
      }')"
    if [ -n "${_leak_lines}" ]; then
      echo "ERROR: ${_elf} linked system library matching '${_so_stem}' instead of ${SRCBASE}/:" >&2
      printf '%s\n' "${_leak_lines}" >&2
      exit 1
    fi
  done

  echo "    OK: ${_elf#"${BUILDROOT}"} [NEEDED=${_needed_inline:-none}] [RPATH=${_rpaths:-none}]"
done
