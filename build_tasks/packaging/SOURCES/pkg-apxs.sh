#!/bin/bash
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-apxs.sh
# Purpose:     Wrapper for Apache's /usr/bin/apxs that forces system
#              PKG_CONFIG_PATH so httpd-2.4.43-apxs.patch locates system
#              config_vars.mk even when isolated /opt/lib PKG_CONFIG_PATH is active.
# Applicability: Apache HTTP Server module specs (RPM %build / ./configure).
#
# Objectives:
#   Eliminate inline apxs-wrap scripts and PKG_CONFIG_PATH overrides across
#   Apache module specs that build against isolated /opt/lib dependencies
#   (aws-lc, apr-cs, apr-util-cs, cjose-cs, xmlsec1-cs, lasso-cs).
#
# Core Components:
#   - usage()   : Prints CLI synopsis/environment details and exits cleanly.
#   - Section 1 : Optional --help check and system PKG_CONFIG_PATH resolution.
#   - Section 2 : Target apxs binary lookup and transparent exec "$@".
#
# Functionality & Data Flows:
#   1. If invoked with `--help`, prints usage from header comments and exits 0.
#   2. Resolves system pkgconfig directory (`APXS_SYS_PKGCONFIG` env var override,
#      else `/usr/lib64/pkgconfig:/usr/share/pkgconfig` or `/usr/lib/pkgconfig:...`).
#   3. Resolves `APXS_BIN` (defaults to `/usr/bin/apxs`, then `/usr/sbin/apxs`).
#   4. When compiling/linking (`-c`), forwards isolated `-Wl,-rpath,*`,
#      `-Wl,-rpath-link,*`, and `-Wl,--disable-new-dtags` tokens from `LDFLAGS`
#      as `-Wl,<tok>` options so apxs embeds `/opt/lib/*` RPATHs beyond httpd's
#      own config_vars.mk, then `exec`s apxs with scoped `PKG_CONFIG_PATH`.
#
# Synopsis:
#   pkg-apxs.sh <apxs-args...>
#   ./configure --with-apxs=/usr/src/packages/TEMPLATE/SOURCES/pkg-apxs.sh ...
#
# Environment Variables:
#   APXS_BIN           : Path to apxs binary (default: /usr/bin/apxs)
#   APXS_SYS_PKGCONFIG : System PKG_CONFIG_PATH used while querying apr-1 libdir
#   LDFLAGS            : Scanned for isolated -Wl,-rpath* flags when `-c` is set
# ==============================================================================
set -euo pipefail

# Display CLI synopsis and environment variables from header comments
usage() {
  awk '/^# Synopsis:/,/^# ====/ { if (/^# ====/) exit; sub(/^# ?/, ""); print }' "$0"
  exit 0
}

# ------------------------------------------------------------------------------
# 1. Help Guard & System PKG_CONFIG_PATH Resolution
# ------------------------------------------------------------------------------
if [ "${1:-}" = "--help" ]; then
  usage
fi

if [ -n "${APXS_SYS_PKGCONFIG:-}" ]; then
  _sys_pc="${APXS_SYS_PKGCONFIG}"
elif [ -d /usr/lib64/pkgconfig ]; then
  _sys_pc="/usr/lib64/pkgconfig:/usr/share/pkgconfig"
else
  _sys_pc="/usr/lib/pkgconfig:/usr/share/pkgconfig"
fi

# ------------------------------------------------------------------------------
# 2. Locate apxs Binary & Execute with Scoped System PKG_CONFIG_PATH
# ------------------------------------------------------------------------------
_apxs="${APXS_BIN:-}"
if [ -z "${_apxs}" ]; then
  if [ -x /usr/bin/apxs ]; then
    _apxs="/usr/bin/apxs"
  elif [ -x /usr/sbin/apxs ]; then
    _apxs="/usr/sbin/apxs"
  else
    echo "ERROR: Could not find executable apxs (/usr/bin/apxs or /usr/sbin/apxs)" >&2
    exit 1
  fi
fi

# Forward isolated RPATH/RPATH-LINK flags from LDFLAGS during apxs compile/link (-c)
_is_compile=0
for _arg in "$@"; do
  if [ "${_arg}" = "-c" ]; then
    _is_compile=1
    break
  fi
done

_extra_args=()
if [ "${_is_compile}" -eq 1 ] && [ -n "${LDFLAGS:-}" ]; then
  read -ra _ld_tokens <<< "${LDFLAGS}"
  for _tok in "${_ld_tokens[@]}"; do
    case "${_tok}" in
      -Wl,-rpath,*|-Wl,-rpath-link,*|-Wl,--disable-new-dtags)
        _extra_args+=("-Wl,${_tok}")
        ;;
    esac
  done
fi

if [ "${#_extra_args[@]}" -gt 0 ]; then
  PKG_CONFIG_PATH="${_sys_pc}" exec "${_apxs}" "${_extra_args[@]}" "$@"
fi
PKG_CONFIG_PATH="${_sys_pc}" exec "${_apxs}" "$@"
