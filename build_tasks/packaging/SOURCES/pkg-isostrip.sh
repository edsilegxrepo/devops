#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-isostrip.sh
# Purpose:     Clean libtool (.la/.a) artifacts and strip ELF binaries and shared
#              libraries cleanly under %{buildroot} during RPM %install.
# Applicability: Native EL isolated C/C++ packages (/opt/lib) and Apache modules.
#
# Objectives:
#   Eliminate duplicated %install stripping and cleanup loops across isolated
#   RPM specs while safely preserving non-ELF scripts (e.g. *-config wrappers)
#   and linker scripts without failing on symlinks or missing directories.
#
# Core Components:
#   - usage()        : Prints CLI synopsis/options and exits cleanly.
#   - _require_arg() : Guard ensuring value-taking CLI options have an argument.
#   - _strip_dir()   : Strips regular non-symlink ELF binaries in a bin directory.
#   - Section 1      : CLI option parsing and target validation.
#   - Section 2      : Optional .la/.a removal and ELF stripping execution.
#
# Functionality & Data Flows:
#   1. Parses --libdir, --bindir, --sbindir, repeatable --extra-dir, --remove-la,
#      and --remove-a flags.
#   2. Optionally deletes *.la and *.a files/symlinks inside --libdir and --extra-dir.
#   3. Verifies ELF headers via readelf -h before normalizing permissions (0755)
#      and running `strip --strip-unneeded` on every verified ELF shared object
#      (`*.so*`) in --libdir (and --extra-dir) and every verified regular
#      non-symlink ELF binary in --bindir / --sbindir.
#
# Synopsis:
#   pkg-isostrip.sh [--libdir <dir>] [--bindir <dir>] [--sbindir <dir>]
#                   [--extra-dir <dir>]... [--remove-la] [--remove-a]
#
# Options:
#   --libdir <dir>      : Directory containing installed shared libs / plugins
#   --bindir <dir>      : Directory containing installed user binaries
#   --sbindir <dir>     : Directory containing installed admin binaries
#   --extra-dir <dir>   : Additional directory to scan for ELF binaries / .so files
#   --remove-la         : Remove libtool *.la files/symlinks under --libdir and --extra-dir
#   --remove-a          : Remove static *.a archives/symlinks under --libdir and --extra-dir
#   -h, --help          : Show usage summary and exit 0
# ==============================================================================
set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Defaults & CLI Option Parsing
# ------------------------------------------------------------------------------
LIBDIR=""
BINDIR=""
SBINDIR=""
EXTRA_DIRS=()
REMOVE_LA=0
REMOVE_A=0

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
    --libdir)    _require_arg "$1" "$#"; LIBDIR="$2"; shift 2 ;;
    --bindir)    _require_arg "$1" "$#"; BINDIR="$2"; shift 2 ;;
    --sbindir)   _require_arg "$1" "$#"; SBINDIR="$2"; shift 2 ;;
    --extra-dir) _require_arg "$1" "$#"; EXTRA_DIRS+=("$2"); shift 2 ;;
    --remove-la) REMOVE_LA=1; shift ;;
    --remove-a)  REMOVE_A=1; shift ;;
    -h|--help)   usage ;;
    *)
      echo "ERROR: Unknown argument '$1'" >&2
      exit 2
      ;;
  esac
done

if [ -z "${LIBDIR}" ] && [ -z "${BINDIR}" ] && [ -z "${SBINDIR}" ] && [ "${#EXTRA_DIRS[@]}" -eq 0 ]; then
  echo "ERROR: At least one target directory (--libdir, --bindir, --sbindir, --extra-dir) is required" >&2
  exit 2
fi

# Remove libtool/static artifacts (regular files and symlinks) from a target directory
_remove_archives() {
  local dir="$1"
  [ -n "${dir}" ] && [ -d "${dir}" ] || return 0
  if [ "${REMOVE_LA}" -eq 1 ]; then
    find "${dir}" \( -type f -o -type l \) -name '*.la' -delete
  fi
  if [ "${REMOVE_A}" -eq 1 ]; then
    find "${dir}" \( -type f -o -type l \) -name '*.a' -delete
  fi
}

# Strip an ELF file cleanly, temporarily adding u+w only if read-only
_strip_elf_file() {
  local f="$1"
  local fix_mode="${2:-0}"
  readelf -h "$f" >/dev/null 2>&1 || return 0
  if [ "${fix_mode}" -eq 1 ]; then
    chmod 0755 "$f"
  elif [ ! -w "$f" ]; then
    chmod u+w "$f"
    strip --strip-unneeded "$f"
    chmod u-w "$f"
    return 0
  fi
  strip --strip-unneeded "$f"
}

# Strip regular non-symlink ELF executables in a binary directory while preserving scripts
_strip_bin_dir() {
  local dir="$1"
  [ -n "${dir}" ] && [ -d "${dir}" ] || return 0
  find "${dir}" -maxdepth 1 -type f -print0 | while IFS= read -r -d '' _f; do
    _strip_elf_file "$_f" 0
  done
}

# ------------------------------------------------------------------------------
# 2. Optional Archive Cleanup & ELF Stripping
# ------------------------------------------------------------------------------
if [ -n "${LIBDIR}" ] && [ -d "${LIBDIR}" ]; then
  _remove_archives "${LIBDIR}"
  find "${LIBDIR}" -type f -name '*.so*' -print0 | while IFS= read -r -d '' _so; do
    _strip_elf_file "$_so" 1
  done
fi

_strip_bin_dir "${BINDIR}"
_strip_bin_dir "${SBINDIR}"

for _edir in "${EXTRA_DIRS[@]}"; do
  [ -n "${_edir}" ] && [ -d "${_edir}" ] || continue
  _remove_archives "${_edir}"
  find "${_edir}" -type f -print0 | while IFS= read -r -d '' _ef; do
    _strip_elf_file "$_ef" 0
  done
done
