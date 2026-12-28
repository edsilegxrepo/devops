#!/bin/bash
# ==============================================================================
# Script:  /usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh
# Purpose: Install host prerequisite RPM macro file (/etc/rpm/macros.cs-template)
#          so specs can resolve `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, and
#          `%{_xg_tpl_spec}`, with optional `sccache` installation into
#          `/usr/local/bin/sccache` for Rust builds.
# Usage:   /usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh [--with-sccache]
#
# Options:
#   --with-sccache   Download and install the latest static musl sccache release
#                    from github.com/mozilla/sccache into /usr/local/bin/sccache
#                    (skipped if sccache is already installed).
#   -h, --help       Show this help message and exit.
# ==============================================================================
set -euo pipefail

INSTALL_SCCACHE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --with-sccache) INSTALL_SCCACHE=1; shift ;;
    -h|--help)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1 (try --help)" >&2
      exit 2
      ;;
  esac
done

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
    printf '  - %s\n' "${_stale_refs//$'\n'/$'\n  - '}" >&2
  fi
fi

echo "Installed $DEST:"
echo "  _xg_tpl_root = $(rpm --eval '%{_xg_tpl_root}')"
echo "  _xg_tpl_src  = $(rpm --eval '%{_xg_tpl_src}')"
echo "  _xg_tpl_spec = $(rpm --eval '%{_xg_tpl_spec}')"

install_sccache() {
  if command -v sccache >/dev/null 2>&1; then
    echo "sccache already installed: $(command -v sccache) ($(sccache --version))"
    return 0
  fi

  local arch ver tmp asset url bin
  arch="$(uname -m)"
  case "$arch" in
    x86_64|aarch64) ;;
    *)
      echo "ERROR: Unsupported architecture '$arch' for prebuilt sccache (expected x86_64 or aarch64)" >&2
      exit 1
      ;;
  esac

  for cmd in curl tar python3.13; do
    command -v "$cmd" >/dev/null 2>&1 || {
      echo "ERROR: Required tool '$cmd' not found in PATH for --with-sccache" >&2
      exit 1
    }
  done

  ver="$(curl -fsSL https://api.github.com/repos/mozilla/sccache/releases/latest \
    | python3.13 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])')"
  [ -n "$ver" ] || { echo "ERROR: Could not determine latest sccache release tag" >&2; exit 1; }

  asset="sccache-${ver}-${arch}-unknown-linux-musl"
  url="https://github.com/mozilla/sccache/releases/download/${ver}/${asset}.tar.gz"
  tmp="$(mktemp -d)"
  trap 'rm -rf -- "${tmp}"' RETURN

  echo "Downloading ${url}..."
  curl -fsSL "$url" | tar -xz -C "$tmp"
  bin="${tmp}/${asset}/sccache"
  [ -f "$bin" ] || { echo "ERROR: Extracted sccache binary not found at '$bin'" >&2; exit 1; }

  "${RUN[@]}" install -m 0755 "$bin" /usr/local/bin/sccache
  echo "Installed /usr/local/bin/sccache ($(/usr/local/bin/sccache --version))"
}

if [ "$INSTALL_SCCACHE" -eq 1 ]; then
  install_sccache
elif ! command -v sccache >/dev/null 2>&1; then
  echo "NOTE: sccache is not installed (optional for Rust builds)."
  echo "      Install with: $0 --with-sccache"
fi
