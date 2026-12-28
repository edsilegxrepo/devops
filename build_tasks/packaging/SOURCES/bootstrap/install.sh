#!/bin/bash
# ==============================================================================
# Script:  /usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh
# Purpose: Install host prerequisite RPM macro file (/etc/rpm/macros.cs-template)
#          so specs can resolve `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, and
#          `%{_xg_tpl_spec}`.
# Usage:   /usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SCRIPT_DIR}/macros.cs-template"
DEST="/etc/rpm/macros.cs-template"
STALE="/etc/rpm/includes/macros-cs.inc"

if [ ! -f "$SRC" ]; then
  echo "ERROR: Missing source macro file: $SRC" >&2
  exit 1
fi

if [ "$(id -u)" -eq 0 ]; then
  RUN=()
else
  RUN=(sudo)
fi

"${RUN[@]}" install -D -m 0644 "$SRC" "$DEST"

if [ -L "$STALE" ] || [ -f "$STALE" ]; then
  echo "Removing stale macro copy: $STALE"
  "${RUN[@]}" rm -f "$STALE"
fi

if [ -d /etc/rpm/includes ]; then
  _stale_refs="$(grep -rnl 'macros-cs\.inc' /etc/rpm/includes/ 2>/dev/null || true)"
  if [ -n "$_stale_refs" ]; then
    echo "WARNING: The following file(s) still reference macros-cs.inc and should be rebuilt/updated:" >&2
    printf '  - %s\n' $_stale_refs >&2
  fi
fi

echo "Installed $DEST:"
echo "  _xg_tpl_root = $(rpm --eval '%{_xg_tpl_root}')"
echo "  _xg_tpl_src  = $(rpm --eval '%{_xg_tpl_src}')"
echo "  _xg_tpl_spec = $(rpm --eval '%{_xg_tpl_spec}')"
