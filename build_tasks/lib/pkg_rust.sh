#!/usr/bin/env bash
# ==============================================================================
# lib/pkg_rust.sh
#
# Shared Rust toolchain & linter helpers for rust_upgrade.sh (Linux) and
# rust_upgrade_win.sh (Cygwin/MSYS2):
#   - Single source of truth for builtin components, cargo crates, and binary
#     expansions (incl. multi-binary crates like cargo-c)
#   - Semver validation, latest stable resolution, and SHA-256 verified dist
#     downloads with cache-hit reuse
#   - Unified cargo install invocation, linter archive discovery & packaging
#   - Parallel toolchain/linter detection and text/JSON report rendering
#
# Requires: lib/pkg_core.sh, lib/pkg_transfer.sh, lib/pkg_archive.sh, lib/pkg_json.sh
# ==============================================================================
# shellcheck disable=SC2034

[[ -n "${_PKG_RUST_SH_LOADED:-}" ]] && return 0
_PKG_RUST_SH_LOADED=1

RUST_URL_BASE="${RUST_URL_BASE:-https://static.rust-lang.org/dist}"
RUST_CRATES_IO_INDEX="${RUST_CRATES_IO_INDEX:-https://index.crates.io}"
RUST_CRATES_IO_STATIC="${RUST_CRATES_IO_STATIC:-https://static.crates.io/crates}"
RUST_CRATES_IO_UA="${RUST_CRATES_IO_UA:-devops-rust-upgrade/1.1 (+https://github.com/rust-lang/cargo)}"
RUST_XZ_OPTS="${RUST_XZ_OPTS:-xz -T0}"

RUST_BUILTIN_TOOLS=(
  "cargo-clippy"
  "clippy-driver"
  "cargo-fmt"
  "rustfmt"
  "rust-analyzer"
)

RUST_COMMON_CARGO_TOOLS=(
  "bindgen-cli"
  "cargo-audit"
  "cargo-bloat"
  "cargo-c"
  "cargo-deny"
  "cargo-geiger"
  "cargo-machete"
  "cargo-nextest"
  "cargo-outdated"
  "cargo-semver-checks"
  "cargo-udeps"
  "sccache"
)

# ------------------------------------------------------------------------------
# Tool / Component Metadata
# ------------------------------------------------------------------------------
# rust_tool_bins <crate_name>
# Prints installed executable basename(s) (without platform extension).
rust_tool_bins() {
  case "$1" in
    bindgen-cli)
      printf '%s\n' bindgen
      ;;
    cargo-c)
      printf '%s\n' cargo-capi cargo-cbuild cargo-cinstall cargo-ctest
      ;;
    *)
      printf '%s\n' "$1"
      ;;
  esac
}

# rust_populate_tool_arrays <platform:linux|windows>
# Populates RUST_CARGO_TOOLS, RUST_CARGO_BINS, and RUST_DETECT_LINTERS.
rust_populate_tool_arrays() {
  local target_plat="$1"
  RUST_CARGO_TOOLS=("${RUST_COMMON_CARGO_TOOLS[@]}")
  if [[ "${target_plat}" == "linux" ]]; then
    # Insert cargo-tarpaulin in alphabetical order before cargo-udeps
    local -a tmp_tools=()
    local t
    for t in "${RUST_CARGO_TOOLS[@]}"; do
      [[ "${t}" == "cargo-udeps" ]] && tmp_tools+=("cargo-tarpaulin")
      tmp_tools+=("${t}")
    done
    RUST_CARGO_TOOLS=("${tmp_tools[@]}")
  fi

  RUST_CARGO_BINS=()
  local tool bin_name
  for tool in "${RUST_CARGO_TOOLS[@]}"; do
    while IFS= read -r bin_name; do
      RUST_CARGO_BINS+=("${bin_name}")
    done < <(rust_tool_bins "${tool}")
  done

  RUST_DETECT_LINTERS=("${RUST_CARGO_BINS[@]}" "clippy" "rust-analyzer" "rustfmt")
}

# rust_populate_optional_components <platform:linux|windows> <arch>
# Populates RUST_OPTIONAL_COMPONENTS for --core-components and --detect.
rust_populate_optional_components() {
  local target_plat="$1"
  local arch="${2:-x86_64}"
  if [[ "${target_plat}" == "windows" ]]; then
    RUST_OPTIONAL_COMPONENTS=(
      "rust-docs"
      "rust-docs-json-preview"
      "rust-analysis-${arch}-pc-windows-gnu"
      "rust-analysis-${arch}-unknown-linux-gnu"
      "llvm-bitcode-linker-preview"
    )
  else
    RUST_OPTIONAL_COMPONENTS=(
      "rust-docs"
      "rust-docs-json-preview"
      "rust-analysis-${arch}-unknown-linux-gnu"
      "rust-analysis-${arch}-unknown-linux-musl"
      "rust-analysis-${arch}-pc-windows-gnu"
      "llvm-bitcode-linker-preview"
    )
  fi
}

# ------------------------------------------------------------------------------
# Version Validation & Resolution
# ------------------------------------------------------------------------------
# rust_validate_semver <version>
# Accepts stable/prerelease semver strings; rejects traversal/injection inputs.
rust_validate_semver() {
  local ver="${1:-}"
  [[ "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]
}

# rust_get_local_version <rustc_bin>
# Prints installed rustc version (e.g. 1.96.1) or "0.0.0" if missing.
rust_get_local_version() {
  local rustc_bin="${1:-}"
  if [[ -n "${rustc_bin}" && -x "${rustc_bin}" ]]; then
    "${rustc_bin}" --version 2>/dev/null | cut -d' ' -f2 | tr -d '\r' || echo "0.0.0"
  else
    echo "0.0.0"
  fi
}

# rust_resolve_latest_stable [base_url]
# Fetches channel-rust-stable.toml and prints the latest stable Rust version.
rust_resolve_latest_stable() {
  local base_url="${1:-${RUST_URL_BASE}}"
  local manifest_data latest_ver
  manifest_data=$(fetch_text "${base_url}/channel-rust-stable.toml" 30 || true)
  if [[ -z "${manifest_data}" ]]; then
    log_error "Failed to fetch Rust release manifest from ${base_url}/channel-rust-stable.toml"
    return 1
  fi
  latest_ver=$(printf '%s\n' "${manifest_data}" | grep -A 2 '\[pkg.rust\]' | grep 'version =' | cut -d'"' -f2 | cut -d' ' -f1 | tr -d '\r' || true)
  if ! rust_validate_semver "${latest_ver}"; then
    log_error "Failed to parse valid Rust version from stable manifest (got '${latest_ver}')."
    return 1
  fi
  printf '%s\n' "${latest_ver}"
}

# ------------------------------------------------------------------------------
# Verified Distribution Downloads & Linter Archive Discovery
# ------------------------------------------------------------------------------
# rust_fetch_sha256 <archive_url>
# Fetches <archive_url>.sha256 and prints the lowercase 64-hex digest.
rust_fetch_sha256() {
  local archive_url="$1"
  local sha_text
  sha_text=$(fetch_text "${archive_url}.sha256" 30 || true)
  if [[ "${sha_text}" =~ ^([0-9a-fA-F]{64}) ]]; then
    printf '%s\n' "${BASH_REMATCH[1],,}"
    return 0
  fi
  return 1
}

# rust_download_dist_archive <archive_name> <dest_dir> [reuse_cache:true|false] [base_url]
# Downloads a Rust dist archive verified by its .sha256 sidecar. When
# reuse_cache=true and dest_dir/archive_name already matches the expected hash,
# skips re-downloading.
rust_download_dist_archive() {
  local archive_name="$1"
  local dest_dir="$2"
  local reuse_cache="${3:-false}"
  local base_url="${4:-${RUST_URL_BASE}}"

  local url="${base_url}/${archive_name}"
  local dest_file="${dest_dir}/${archive_name}"
  mkdir -p "${dest_dir}" || return 1

  local expected_sha
  if ! expected_sha=$(rust_fetch_sha256 "${url}"); then
    log_error "Failed to fetch SHA-256 checksum for [${archive_name}]."
    return 1
  fi

  if [[ "${reuse_cache}" == "true" && -s "${dest_file}" ]]; then
    if verify_file_checksum "${dest_file}" "${expected_sha}" "sha256" 2>/dev/null; then
      log_info "Using verified cached archive: ${archive_name}"
      return 0
    fi
    log_warn "Cached archive [${archive_name}] failed SHA-256 check; re-downloading."
    safe_rm_f "${dest_file}"
  fi

  download_asset "${url}" "${dest_file}" "${expected_sha}" "sha256" false 600
}

# rust_find_latest_linter_archive <search_dir> <glob_name>
# Finds the newest matching rust-linters-<ver>-<date>-*.tar.xz archive using
# semver ordering (via is_version_newer) with date tie-breaking.
rust_find_latest_linter_archive() {
  local search_dir="$1"
  local glob_name="$2"
  [[ -d "${search_dir}" ]] || return 1

  shopt -s nullglob
  # Intentional glob expansion on caller-supplied filename pattern
  # shellcheck disable=SC2206
  local matches=("${search_dir}"/${glob_name})
  shopt -u nullglob

  [[ "${#matches[@]}" -gt 0 ]] || return 1

  local best_file="" best_ver="" best_date="" fallback_file=""
  local f bname ver dt
  for f in "${matches[@]}"; do
    [[ -f "${f}" ]] || continue
    bname=$(basename "${f}")
    if [[ "${bname}" =~ ^rust-linters-([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)-([0-9]{8})- ]]; then
      ver="${BASH_REMATCH[1]}"
      dt="${BASH_REMATCH[3]}"
      if [[ -z "${best_file}" ]] || is_version_newer "${ver}" "${best_ver}" ||
        { [[ "${ver}" == "${best_ver}" && "${dt}" > "${best_date}" ]]; }; then
        best_file="${f}"
        best_ver="${ver}"
        best_date="${dt}"
      fi
    elif [[ -z "${fallback_file}" ]]; then
      fallback_file="${f}"
    fi
  done

  [[ -n "${best_file}" ]] || best_file="${fallback_file}"
  [[ -n "${best_file}" ]] || return 1
  printf '%s\n' "${best_file}"
}

# ------------------------------------------------------------------------------
# Cargo Tool Installation & Packaging
# ------------------------------------------------------------------------------
# _rust_exec_cargo_install <cargo_bin> <crate_name> <jobs> <args...>
# Internal top-level helper shared by both registry and --path cargo installs.
# Unsets RUSTC_WRAPPER when compiling sccache itself to avoid self-wrapping failures.
_rust_exec_cargo_install() {
  local cargo_bin="$1"
  local crate_name="$2"
  local jobs="$3"
  shift 3

  (
    [[ -n "${jobs}" ]] && export CARGO_BUILD_JOBS="${jobs}"
    [[ "${crate_name}" == "cargo-udeps" ]] && export RUSTC_BOOTSTRAP=1
    if [[ "${crate_name}" == "sccache" ]]; then
      env -u RUSTC_WRAPPER "${cargo_bin}" install "$@"
    else
      "${cargo_bin}" install "$@"
    fi
  )
}

# rust_configure_sccache_env [bin_search_dirs_csv] [default_cache_base]
# Normalizes and exports RUST_CACHE_BASE, SCCACHE_DIR, SCCACHE_CACHE_SIZE, and
# RUSTC_WRAPPER across Linux, Cygwin, and MSYS2 (POSIX for mkdir, native Windows
# paths via to_syspath for cargo.exe / sccache.exe).
# Tracks RUST_SCCACHE_ACTIVE_WRAPPER (POSIX path) so callers can stop the daemon
# cleanly before swapping/replacing binaries via rust_stop_sccache_server.
rust_configure_sccache_env() {
  local extra_dirs_csv="${1:-}"
  local default_base="${2:-}"
  if [[ -z "${default_base}" ]]; then
    local sys_tmp
    sys_tmp=$(detect_temp_root)
    default_base="${sys_tmp}/cache/rust"
  fi

  local raw_cache_base="${RUST_CACHE_BASE:-${default_base}}"
  local cache_base_posix
  cache_base_posix=$(to_posix_path "${raw_cache_base}")

  local raw_sccache_dir="${SCCACHE_DIR:-${cache_base_posix}/sccache}"
  local sccache_dir_posix
  sccache_dir_posix=$(to_posix_path "${raw_sccache_dir}")

  if ! mkdir -p "${sccache_dir_posix}" 2>/dev/null || [[ ! -w "${sccache_dir_posix}" ]]; then
    log_warn "SCCACHE_DIR [${sccache_dir_posix}] could not be created or is not writable; disabling RUSTC_WRAPPER for this build."
    unset RUSTC_WRAPPER
    RUST_SCCACHE_ACTIVE_WRAPPER=""
    return 0
  fi

  RUST_CACHE_BASE=$(to_syspath "${cache_base_posix}")
  SCCACHE_DIR=$(to_syspath "${sccache_dir_posix}")
  SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-5G}"
  export RUST_CACHE_BASE SCCACHE_DIR SCCACHE_CACHE_SIZE
  RUST_SCCACHE_ACTIVE_WRAPPER=""

  if [[ -z "${RUSTC_WRAPPER:-}" ]]; then
    return 0
  fi

  local raw_wrapper="${RUSTC_WRAPPER}"
  local wrapper_posix=""
  local bin_ext=""
  if is_windows_platform; then
    bin_ext=".exe"
  fi

  if [[ "${raw_wrapper}" == */* || "${raw_wrapper}" == *\\* ]]; then
    local cand
    cand=$(to_posix_path "${raw_wrapper}")
    if [[ -x "${cand}" ]]; then
      wrapper_posix="${cand}"
    elif [[ -n "${bin_ext}" && -x "${cand}${bin_ext}" ]]; then
      wrapper_posix="${cand}${bin_ext}"
    fi
  else
    if command -v "${raw_wrapper}" >/dev/null 2>&1; then
      wrapper_posix=$(command -v "${raw_wrapper}")
    elif [[ -n "${bin_ext}" ]] && command -v "${raw_wrapper}${bin_ext}" >/dev/null 2>&1; then
      wrapper_posix=$(command -v "${raw_wrapper}${bin_ext}")
    elif [[ -n "${extra_dirs_csv}" ]]; then
      local -a extra_dirs=()
      local orig_ifs="${IFS}"
      IFS=':' read -r -a extra_dirs <<<"${extra_dirs_csv}"
      IFS="${orig_ifs}"
      local d
      for d in "${extra_dirs[@]}"; do
        [[ -z "${d}" ]] && continue
        if [[ -x "${d}/${raw_wrapper}" ]]; then
          wrapper_posix="${d}/${raw_wrapper}"
          break
        elif [[ -n "${bin_ext}" && -x "${d}/${raw_wrapper}${bin_ext}" ]]; then
          wrapper_posix="${d}/${raw_wrapper}${bin_ext}"
          break
        fi
      done
    fi
  fi

  if [[ -z "${wrapper_posix}" ]]; then
    log_warn "RUSTC_WRAPPER [${raw_wrapper}] not found or not executable; unsetting for this build."
    unset RUSTC_WRAPPER
    return 0
  fi

  if ! "${wrapper_posix}" --version >/dev/null 2>&1; then
    log_warn "RUSTC_WRAPPER [${wrapper_posix}] failed health check (--version); unsetting for this build."
    unset RUSTC_WRAPPER
    return 0
  fi

  RUST_SCCACHE_ACTIVE_WRAPPER="${wrapper_posix}"
  RUSTC_WRAPPER=$(to_syspath "${wrapper_posix}")
  export RUSTC_WRAPPER
  log_info "sccache configured: RUSTC_WRAPPER=${RUSTC_WRAPPER}, SCCACHE_DIR=${SCCACHE_DIR}, SCCACHE_CACHE_SIZE=${SCCACHE_CACHE_SIZE}"
}

# rust_stop_sccache_server
# Gracefully stops an active sccache daemon so Windows binaries aren't locked
# during subsequent moves/rebuilds/deployments.
rust_stop_sccache_server() {
  local wrapper_bin="${RUST_SCCACHE_ACTIVE_WRAPPER:-}"
  if [[ -n "${wrapper_bin}" && -x "${wrapper_bin}" ]]; then
    "${wrapper_bin}" --stop-server >/dev/null 2>&1 || true
  fi
  RUST_SCCACHE_ACTIVE_WRAPPER=""
}

# _rust_record_locked_fallback <crate_name>
_rust_record_locked_fallback() {
  local crate_name="$1"
  if [[ -n "${RUST_LOCKED_FALLBACK_DIR:-}" ]]; then
    mkdir -p "${RUST_LOCKED_FALLBACK_DIR}" 2>/dev/null || true
    : >"${RUST_LOCKED_FALLBACK_DIR}/${crate_name}" 2>/dev/null || true
  fi
}

# _rust_sparse_index_path <crate_name>
# Computes the Cargo sparse index relative path for a crate name.
_rust_sparse_index_path() {
  local lc="${1,,}"
  case "${#lc}" in
    1) printf '1/%s\n' "${lc}" ;;
    2) printf '2/%s\n' "${lc}" ;;
    3) printf '3/%s/%s\n' "${lc:0:1}" "${lc}" ;;
    *) printf '%s/%s/%s\n' "${lc:0:2}" "${lc:2:2}" "${lc}" ;;
  esac
}

# _rust_detect_rustc_ver <cargo_bin>
# Returns active rustc major.minor.patch for MSRV filtering (or 999.999.999 if unknown).
_rust_detect_rustc_ver() {
  local cargo_bin="$1"
  local rustc_bin="${RUSTC:-}"
  [[ -n "${rustc_bin}" ]] && rustc_bin=$(to_posix_path "${rustc_bin}")
  if [[ -z "${rustc_bin}" || ! -x "${rustc_bin}" ]]; then
    local cdir
    cdir=$(dirname "${cargo_bin}")
    if [[ -x "${cdir}/rustc.exe" ]]; then
      rustc_bin="${cdir}/rustc.exe"
    elif [[ -x "${cdir}/rustc" ]]; then
      rustc_bin="${cdir}/rustc"
    elif command -v rustc >/dev/null 2>&1; then
      rustc_bin=$(command -v rustc)
    fi
  fi

  local raw_ver=""
  if [[ -n "${rustc_bin}" && -x "${rustc_bin}" ]]; then
    raw_ver=$(rust_get_local_version "${rustc_bin}")
  fi
  if [[ "${raw_ver}" =~ ^([0-9]+\.[0-9]+\.[0-9]+) && "${raw_ver}" != "0.0.0" ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '999.999.999\n'
  fi
}

# _rust_parse_index_meta <sparse_ndjson> [max_rustc_ver]
# Picks the highest semver non-yanked stable release compatible with max_rustc_ver
# (filtering out prereleases and crates whose rust_version > max_rustc_ver) and
# prints "<version>\t<sha256>". Uses jq with a Python 3.6+ fallback.
_rust_parse_index_meta() {
  local ndjson_text="$1"
  local max_rustc_ver="${2:-999.999.999}"
  local parsed=""

  if command -v jq >/dev/null 2>&1; then
    parsed=$(printf '%s\n' "${ndjson_text}" | jq -sr --arg rc "${max_rustc_ver}" '
      def norm: split("+")[0] | split(".") | map(tonumber? // 0) | . + [0,0,0] | .[0:3];
      ($rc | norm) as $m |
      map(select(.yanked == false and ((.vers | split("+")[0]) | test("-") | not) and ((.rust_version // "0.0.0" | norm) <= $m))) |
      sort_by(.vers | norm) | last // empty |
      "\(.vers)\t\(.cksum)"
    ' 2>/dev/null || true)
  elif command -v python3 >/dev/null 2>&1; then
    parsed=$(printf '%s\n' "${ndjson_text}" | python3 -c '
import json, sys

def norm(s):
    parts = str(s or "0.0.0").split("+")[0].split(".")
    vals = []
    for p in parts[:3]:
        try:
            vals.append(int(p))
        except ValueError:
            vals.append(0)
    return tuple((vals + [0, 0, 0])[:3])

max_rc = norm(sys.argv[1])
cands = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    obj = json.loads(line)
    if obj.get("yanked"):
        continue
    vers = str(obj.get("vers", ""))
    if "-" in vers.split("+")[0]:
        continue
    if norm(obj.get("rust_version")) <= max_rc:
        cands.append(obj)
if cands:
    best = sorted(cands, key=lambda o: norm(o.get("vers")))[-1]
    print("{}\t{}".format(best["vers"], best["cksum"]))
' "${max_rustc_ver}" 2>/dev/null || true)
  else
    log_error "Neither jq nor python3 is available to parse crates.io sparse index metadata."
    return 1
  fi

  [[ -z "${parsed}" ]] && return 1

  local ver="" checksum=""
  IFS=$'\t' read -r ver checksum <<<"${parsed}"
  if [[ -z "${ver}" || ! "${ver}" =~ ^[0-9A-Za-z._+-]+$ || "${ver}" == *".."* ]]; then
    return 1
  fi
  if [[ ! "${checksum}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    return 1
  fi

  printf '%s\t%s\n' "${ver}" "${checksum,,}"
}

# _rust_fetch_and_extract_crate <crate_name> <work_dir> <max_rustc_ver>
# Queries the rate-limit-free Cargo sparse index CDN for the latest MSRV-compatible
# non-yanked stable release, downloads and SHA-256-verifies its .crate tarball from
# static.crates.io, validates tar entries, extracts directly into work_dir (short
# path for Windows MAX_PATH safety), and prints the extracted crate directory path.
_rust_fetch_and_extract_crate() {
  local crate_name="$1"
  local work_dir="$2"
  local max_rustc_ver="${3:-999.999.999}"

  if [[ ! "${crate_name}" =~ ^[A-Za-z0-9_-]+$ ]]; then
    log_error "Invalid crate name: [${crate_name}]"
    return 1
  fi

  local idx_rel="" idx_text="" meta_line="" ver="" checksum=""
  idx_rel=$(_rust_sparse_index_path "${crate_name}")
  idx_text=$(fetch_text "${RUST_CRATES_IO_INDEX}/${idx_rel}" 30 false "${RUST_CRATES_IO_UA}") || return 1
  meta_line=$(_rust_parse_index_meta "${idx_text}" "${max_rustc_ver}") || return 1
  IFS=$'\t' read -r ver checksum <<<"${meta_line}"

  local crate_file="${work_dir}/c.crate"
  local dl_url="${RUST_CRATES_IO_STATIC}/${crate_name}/${crate_name}-${ver}.crate"

  download_asset "${dl_url}" "${crate_file}" "${checksum}" "sha256" false 120 "${RUST_CRATES_IO_UA}" || return 1
  validate_tar_entries "${crate_file}" "gzip -dc" || return 1
  tar --force-local --warning=no-unknown-keyword -xzf "${crate_file}" -C "${work_dir}" || return 1
  rm -f -- "${crate_file}" 2>/dev/null || true

  local src_dir="${work_dir}/${crate_name}-${ver}"
  if [[ ! -f "${src_dir}/Cargo.toml" ]]; then
    shopt -s nullglob
    local tops=("${work_dir}"/*)
    shopt -u nullglob
    if [[ "${#tops[@]}" -eq 1 && -f "${tops[0]}/Cargo.toml" ]]; then
      src_dir="${tops[0]}"
    else
      log_error "[${crate_name}] extracted crate archive missing Cargo.toml."
      return 1
    fi
  fi

  printf '%s\n' "${src_dir}"
}

# rust_cargo_install_tool <cargo_bin> <root_dir> <crate> <force:true|false> <jobs> [extra_args...]
# Installs a single crate while ensuring transitive dependencies are genuinely
# refreshed via `cargo update` before compiling.
#
# Why not plain `cargo install <crate>`?
#   Modern Cargo honors the bundled Cargo.lock inside published .crate tarballs
#   by default (even without --locked), so omitting --locked does NOT update
#   stale or yanked transitive dependencies.
#
# Default flow:
#   1. Query sparse index CDN (index.crates.io) for highest MSRV-compatible stable release
#   2. Download SHA-256-verified .crate from static.crates.io & safely extract into a short temp dir
#   3. Back up bundled Cargo.lock (if present) and run `cargo update --manifest-path ...`
#   4. Compile via `cargo install --path <dir> --root <root> --force ... --locked`
#   5. On failure (exit < 128, RUST_STRICT_UNLOCKED != true), restore the bundled
#      Cargo.lock and retry `--path ... --locked`; if that also fails (exit < 128),
#      fall back once to registry `cargo install <crate> --locked`, emit a security
#      warning, and record a sentinel in RUST_LOCKED_FALLBACK_DIR.
#
# Environment overrides:
#   RUST_CARGO_LOCKED=true        Skip source fetch & cargo update; pass --locked directly.
#   RUST_STRICT_UNLOCKED=true     Disable fallback to bundled Cargo.lock on error.
#   RUST_LOCKED_FALLBACK_DIR      Optional dir; records sentinel file per fallback crate.
#   RUST_CRATE_WORK_ROOT          Optional parent dir for temp .crate extraction/builds.
rust_cargo_install_tool() {
  local cargo_bin="$1"
  local root_dir="$2"
  local crate_name="$3"
  local force_flag="${4:-false}"
  local jobs="${5:-}"
  shift 5

  if [[ "${RUST_CARGO_LOCKED:-false}" == "true" && "${RUST_STRICT_UNLOCKED:-false}" == "true" ]]; then
    log_error "Contradictory policy: RUST_CARGO_LOCKED=true and RUST_STRICT_UNLOCKED=true cannot both be set."
    return 2
  fi

  local -a extra_args=("$@")
  local -a registry_args=("--root" "${root_dir}")
  [[ "${force_flag}" == "true" ]] && registry_args+=("--force")
  [[ "${#extra_args[@]}" -gt 0 ]] && registry_args+=("${extra_args[@]}")

  if [[ "${RUST_CARGO_LOCKED:-false}" == "true" ]]; then
    _rust_exec_cargo_install "${cargo_bin}" "${crate_name}" "${jobs}" "${registry_args[@]}" "--locked" "${crate_name}"
    return $?
  fi

  # --path installs require --force to overwrite an existing binary cleanly
  local -a path_args=("--root" "${root_dir}" "--force")
  [[ "${#extra_args[@]}" -gt 0 ]] && path_args+=("${extra_args[@]}")

  local work_parent="${RUST_CRATE_WORK_ROOT:-}"
  if [[ -z "${work_parent}" || ! -d "${work_parent}" || ! -w "${work_parent}" ]]; then
    work_parent=$(detect_temp_root)
  fi
  local work_dir=""
  work_dir=$(mktemp -d -p "${work_parent}" "rc-XXXXXX") || {
    if [[ "${RUST_STRICT_UNLOCKED:-false}" == "true" ]]; then
      log_error "[${crate_name}] failed to create temporary workspace for cargo update."
      return 1
    fi
    log_warn "[!] SECURITY WARNING: [${crate_name}] failed to create temp workspace; falling back to registry --locked (stale transitive dependencies possible)."
    local fb_rc=0
    _rust_exec_cargo_install "${cargo_bin}" "${crate_name}" "${jobs}" "${registry_args[@]}" "--locked" "${crate_name}" || fb_rc=$?
    [[ "${fb_rc}" -eq 0 ]] && _rust_record_locked_fallback "${crate_name}"
    return "${fb_rc}"
  }

  local max_rustc_ver=""
  max_rustc_ver=$(_rust_detect_rustc_ver "${cargo_bin}")

  local src_dir=""
  if ! src_dir=$(_rust_fetch_and_extract_crate "${crate_name}" "${work_dir}" "${max_rustc_ver}"); then
    rm -rf -- "${work_dir}" 2>/dev/null || true
    if [[ "${RUST_STRICT_UNLOCKED:-false}" == "true" ]]; then
      log_error "[${crate_name}] failed to fetch/extract crate source for cargo update; RUST_STRICT_UNLOCKED=true disables --locked fallback."
      return 1
    fi
    log_warn "[!] SECURITY WARNING: [${crate_name}] could not fetch/prepare source for cargo update; falling back to registry --locked (bundled Cargo.lock)."
    local fb_rc=0
    _rust_exec_cargo_install "${cargo_bin}" "${crate_name}" "${jobs}" "${registry_args[@]}" "--locked" "${crate_name}" || fb_rc=$?
    [[ "${fb_rc}" -eq 0 ]] && _rust_record_locked_fallback "${crate_name}"
    return "${fb_rc}"
  fi

  local had_orig_lock="false"
  if [[ -f "${src_dir}/Cargo.lock" ]]; then
    cp -f -- "${src_dir}/Cargo.lock" "${work_dir}/Cargo.lock.orig"
    had_orig_lock="true"
  fi

  local cargo_src_dir cargo_manifest_path
  cargo_src_dir=$(to_syspath "${src_dir}")
  cargo_manifest_path=$(to_syspath "${src_dir}/Cargo.toml")

  local fail_rc=0 fail_reason=""
  local update_rc=0
  log_info "[${crate_name}] Running cargo update on extracted source..."
  "${cargo_bin}" update --manifest-path "${cargo_manifest_path}" || update_rc=$?
  if [[ "${update_rc}" -ge 128 ]]; then
    rm -rf -- "${work_dir}" 2>/dev/null || true
    return "${update_rc}"
  fi

  if [[ "${update_rc}" -eq 0 ]]; then
    local install_rc=0
    _rust_exec_cargo_install "${cargo_bin}" "${crate_name}" "${jobs}" "--path" "${cargo_src_dir}" "${path_args[@]}" "--locked" || install_rc=$?
    if [[ "${install_rc}" -eq 0 ]]; then
      rm -rf -- "${work_dir}" 2>/dev/null || true
      return 0
    fi
    if [[ "${install_rc}" -ge 128 ]]; then
      rm -rf -- "${work_dir}" 2>/dev/null || true
      return "${install_rc}"
    fi
    fail_rc="${install_rc}"
    fail_reason="failed build with updated Cargo.lock (exit=${install_rc})"
  else
    fail_rc="${update_rc}"
    fail_reason="cargo update failed (exit=${update_rc})"
  fi

  if [[ "${RUST_STRICT_UNLOCKED:-false}" == "true" ]]; then
    rm -rf -- "${work_dir}" 2>/dev/null || true
    log_error "[${crate_name}] ${fail_reason}; RUST_STRICT_UNLOCKED=true disables --locked fallback."
    return "${fail_rc}"
  fi

  log_warn "[!] SECURITY WARNING: [${crate_name}] ${fail_reason}; retrying with bundled Cargo.lock (stale/yanked transitive dependencies possible)."
  local locked_rc=0
  if [[ "${had_orig_lock}" == "true" ]]; then
    cp -f -- "${work_dir}/Cargo.lock.orig" "${src_dir}/Cargo.lock"
    _rust_exec_cargo_install "${cargo_bin}" "${crate_name}" "${jobs}" "--path" "${cargo_src_dir}" "${path_args[@]}" "--locked" || locked_rc=$?
    if [[ "${locked_rc}" -ne 0 && "${locked_rc}" -lt 128 ]]; then
      log_warn "[!] [${crate_name}] bundled Cargo.lock --path build failed (exit=${locked_rc}); trying registry cargo install --locked."
      locked_rc=0
      _rust_exec_cargo_install "${cargo_bin}" "${crate_name}" "${jobs}" "${registry_args[@]}" "--locked" "${crate_name}" || locked_rc=$?
    fi
  else
    _rust_exec_cargo_install "${cargo_bin}" "${crate_name}" "${jobs}" "${registry_args[@]}" "--locked" "${crate_name}" || locked_rc=$?
  fi
  rm -rf -- "${work_dir}" 2>/dev/null || true

  if [[ "${locked_rc}" -eq 0 ]]; then
    _rust_record_locked_fallback "${crate_name}"
    return 0
  fi
  return "${locked_rc}"
}

# rust_report_tool_fallback <crate_name> <tool_log> <dest_dir> [use_win_paths:true|false]
# Saves the full fallback log to <dest_dir>/<crate_name>.fallback.log (removing
# any prior file/symlink first) and prints matching error/warning cause lines
# (with 1 line of context) to stderr.
rust_report_tool_fallback() {
  local t_name="$1"
  local t_log="$2"
  local dest_dir="$3"
  local use_win_paths="${4:-false}"

  local fb_log="${dest_dir}/${t_name}.fallback.log"
  mkdir -p "${dest_dir}" 2>/dev/null || true
  rm -f -- "${fb_log}" 2>/dev/null || true
  (
    umask 077
    cp -f -- "${t_log}" "${fb_log}"
  ) 2>/dev/null || fb_log=""

  local display_path=""
  [[ -n "${fb_log}" ]] && display_path=$(_rust_fmt_display_path "${fb_log}" "${use_win_paths}")

  echo "   [OK] ${t_name} installed (via --locked fallback).${display_path:+ Full log: ${display_path}}" >&2
  grep -nE -A 1 'SECURITY WARNING|^[[:space:]]*error(\[|:)|failed to (select|compile|run|build|verify|download|parse)|Caused by:|trying registry' "${t_log}" 2>/dev/null | head -n 30 >&2 || true
}

# rust_report_tool_outcome <crate_name> <tool_log> <fallback_dir> <fb_log_dir>
#                          [use_win_paths:true|false] [show_upd_summary:true|false]
# Shared success reporter for both Windows (parallel/sequential) and Linux/WSL.
# Removes any stale <crate_name>.fallback.log when a crate succeeds cleanly.
rust_report_tool_outcome() {
  local t_name="$1"
  local t_log="$2"
  local fallback_dir="$3"
  local fb_log_dir="$4"
  local use_win_paths="${5:-false}"
  local show_upd_summary="${6:-true}"

  if [[ -n "${fallback_dir}" && -f "${fallback_dir}/${t_name}" ]]; then
    rust_report_tool_fallback "${t_name}" "${t_log}" "${fb_log_dir}" "${use_win_paths}"
  else
    [[ -n "${fb_log_dir}" ]] && rm -f -- "${fb_log_dir}/${t_name}.fallback.log" 2>/dev/null || true
    if [[ "${show_upd_summary}" == "true" ]]; then
      local upd_lines=""
      upd_lines=$(grep -E '^[[:space:]]*(Updating|Adding|Removing) ' "${t_log}" 2>/dev/null | grep -v 'crates\.io index' | head -n 10 || true)
      if [[ -n "${upd_lines}" ]]; then
        echo "   [OK] ${t_name} installed (deps refreshed):"
        printf '%s\n' "${upd_lines}"
      else
        echo "   [OK] ${t_name} installed."
      fi
    else
      echo "      OK"
    fi
  fi
}

# rust_install_tool_logged <cargo_bin> <root_dir> <crate_name> <force:true|false> <jobs>
#                          <tool_log> <fallback_dir> <fb_log_dir> [use_win_paths:true|false]
#                          [extra_args...]
# Streams rust_cargo_install_tool live while preserving separate stdout/stderr
# streams AND capturing both into <tool_log> (flushed via wait before returning).
# Reports fallback diagnostics via rust_report_tool_outcome on success, and
# always removes <tool_log>.
rust_install_tool_logged() {
  local cargo_bin="$1"
  local root_dir="$2"
  local crate_name="$3"
  local force_flag="$4"
  local jobs="$5"
  local tool_log="$6"
  local fallback_dir="$7"
  local fb_log_dir="$8"
  local use_win_paths="${9:-false}"
  shift $(($# >= 9 ? 9 : $#))

  : >"${tool_log}" 2>/dev/null || true
  local rc=0
  (
    inner_rc=0
    rust_cargo_install_tool "${cargo_bin}" "${root_dir}" "${crate_name}" "${force_flag}" "${jobs}" "$@" \
      > >(tee -a "${tool_log}") \
      2> >(tee -a "${tool_log}" >&2) || inner_rc=$?
    wait
    exit "${inner_rc}"
  ) || rc=$?

  if [[ "${rc}" -eq 0 ]]; then
    rust_report_tool_outcome "${crate_name}" "${tool_log}" "${fallback_dir}" "${fb_log_dir}" "${use_win_paths}" "false"
  fi
  rm -f -- "${tool_log}" 2>/dev/null || true
  return "${rc}"
}

# rust_report_locked_fallbacks <fallback_dir>
# Prints a prominent security summary for any crate that fell back to --locked.
rust_report_locked_fallbacks() {
  local fallback_dir="${1:-}"
  [[ -n "${fallback_dir}" && -d "${fallback_dir}" ]] || return 0

  shopt -s nullglob
  local markers=("${fallback_dir}"/*)
  shopt -u nullglob
  [[ "${#markers[@]}" -gt 0 ]] || return 0

  local -a names=()
  local m
  for m in "${markers[@]}"; do
    [[ -f "${m}" ]] && names+=("$(basename "${m}")")
  done
  [[ "${#names[@]}" -gt 0 ]] || return 0

  echo "" >&2
  echo "=========================================================================" >&2
  echo "  [!] SECURITY WARNING: Crates built with --locked fallback:" >&2
  echo "      ${names[*]}" >&2
  echo "      Review transitive dependency advisories or update Rust toolchain." >&2
  echo "=========================================================================" >&2
}

# rust_package_citools <source_root> <target_archive> [bin_ext] [xz_opts]
# Packages all present builtin and cargo tool binaries atomically into a tar.xz.
rust_package_citools() {
  local source_root="$1"
  local target_archive="$2"
  local bin_ext="${3:-}"
  local xz_opts="${4:-${RUST_XZ_OPTS}}"

  if [[ "${#RUST_CARGO_BINS[@]}" -eq 0 ]]; then
    log_error "rust_populate_tool_arrays must be called before rust_package_citools."
    return 1
  fi

  local -a exist_bins=()
  local tool
  for tool in "${RUST_BUILTIN_TOOLS[@]}" "${RUST_CARGO_BINS[@]}"; do
    local rel_path="bin/${tool}${bin_ext}"
    if [[ -n "${bin_ext}" ]]; then
      [[ -f "${source_root}/${rel_path}" ]] && exist_bins+=("${rel_path}")
    else
      [[ -x "${source_root}/${rel_path}" ]] && exist_bins+=("${rel_path}")
    fi
  done

  if [[ "${#exist_bins[@]}" -eq 0 ]]; then
    log_error "No linter binaries found to package under [${source_root}/bin]."
    return 1
  fi

  create_tar_xz_from_paths "${source_root}" "${target_archive}" "${xz_opts}" "${exist_bins[@]}"
}

# ------------------------------------------------------------------------------
# Unified Toolchain & Linter Detection (Text + JSON)
# ------------------------------------------------------------------------------
# _rust_fmt_display_path <path> <use_win_paths:true|false>
_rust_fmt_display_path() {
  local p="${1:-}" use_win="${2:-false}"
  [[ -n "${p}" ]] || {
    printf 'Not Found'
    return 0
  }
  if [[ "${use_win}" == "true" ]]; then
    to_mixed_path "${p}"
  else
    printf '%s' "${p}"
  fi
}

# _rust_fmt_json_path <path> <use_win_paths:true|false>
_rust_fmt_json_path() {
  local p="${1:-}" use_win="${2:-false}"
  [[ -n "${p}" ]] || return 0
  if [[ "${use_win}" == "true" ]]; then
    to_syspath "${p}"
  else
    printf '%s' "${p}"
  fi
}

# rust_run_detect <format:text|json> <title> <rustc_path> <cargo_path> <bin_ext>
#                 <extra_dirs_csv> <use_win_paths:true|false> <include_cc:true|false>
#                 <cc_resolver_fn> <include_components_alias:true|false>
#                 <missing_components_mode:empty|warning> [perl_resolver_fn]
# Sets RUST_DETECT_TMP_DIR so caller EXIT traps clean up on interruption.
rust_run_detect() {
  local detect_format="$1"
  local report_title="$2"
  local rustc_path="$3"
  local cargo_path="$4"
  local bin_ext="$5"
  local extra_dirs_csv="$6"
  local use_win_paths="${7:-false}"
  local include_cc="${8:-false}"
  local cc_resolver_fn="${9:-}"
  local include_components_alias="${10:-false}"
  local missing_components_mode="${11:-empty}"
  local perl_resolver_fn="${12:-}"

  local sys_tmp
  sys_tmp=$(detect_temp_root)

  if [[ -z "${rustc_path}" || ! -x "${rustc_path}" ]]; then
    if [[ "${detect_format}" == "json" ]]; then
      printf '{\n  "status": "not_found",\n  "message": "No active Rust installation detected in PATH or standard location."\n}\n'
    else
      echo ""
      echo "============================================================================="
      printf "  %s\n" "${report_title}"
      echo "============================================================================="
      echo "  Status: No active Rust installation detected in PATH or standard location."
      echo "============================================================================="
      echo ""
    fi
    return 0
  fi

  local bin_dir
  bin_dir=$(dirname "${rustc_path}")
  RUST_DETECT_TMP_DIR=$(mktemp -d -p "${sys_tmp}" rust-detect-XXXXXX)

  # Run core toolchain probes in parallel with linter probes
  (
    local sr=""
    sr=$("${rustc_path}" --print sysroot 2>/dev/null) || sr=""
    printf '%s\n' "${sr//$'\r'/}" >"${RUST_DETECT_TMP_DIR}/sysroot"
  ) &

  (
    local vv="" first_line="" host_t="" line=""
    vv=$("${rustc_path}" -vV 2>/dev/null) || vv=""
    while IFS= read -r line; do
      line="${line//$'\r'/}"
      [[ -z "${first_line}" ]] && first_line="${line}"
      [[ "${line}" == host:\ * ]] && host_t="${line#host: }"
    done <<<"${vv}"
    printf '%s\n' "${first_line}" >"${RUST_DETECT_TMP_DIR}/rustc_ver"
    printf '%s\n' "${host_t}" >"${RUST_DETECT_TMP_DIR}/host_target"
  ) &

  if [[ -n "${cargo_path}" && -x "${cargo_path}" ]]; then
    (
      local cv=""
      cv=$("${cargo_path}" --version 2>/dev/null) || cv=""
      IFS= read -r cv <<<"${cv}" || true
      printf '%s\n' "${cv//$'\r'/}" >"${RUST_DETECT_TMP_DIR}/cargo_ver"
    ) &
  else
    printf '\n' >"${RUST_DETECT_TMP_DIR}/cargo_ver"
  fi

  if [[ "${include_cc}" == "true" && -n "${cc_resolver_fn}" ]]; then
    (
      local cc_p="" cc_v="-" cc_out=""
      cc_p=$("${cc_resolver_fn}") || cc_p=""
      if [[ -n "${cc_p}" ]]; then
        cc_out=$("${cc_p}" --version 2>/dev/null) || cc_out=""
        IFS= read -r cc_v <<<"${cc_out}" || true
        cc_v="${cc_v//$'\r'/}"
        [[ -z "${cc_v}" ]] && cc_v="-"
      fi
      printf '%s\n' "${cc_p}" >"${RUST_DETECT_TMP_DIR}/cc_path"
      printf '%s\n' "${cc_v}" >"${RUST_DETECT_TMP_DIR}/cc_ver"
    ) &
  fi

  if [[ -n "${perl_resolver_fn}" ]]; then
    (
      local pl_p="" pl_v="-" pl_out="" pl_line=""
      pl_p=$("${perl_resolver_fn}") || pl_p=""
      if [[ -n "${pl_p}" ]]; then
        pl_out=$("${pl_p}" --version 2>/dev/null) || pl_out=""
        while IFS= read -r pl_line; do
          pl_line="${pl_line//$'\r'/}"
          if [[ "${pl_line}" == *"This is perl"* ]]; then
            pl_v="${pl_line}"
            break
          elif [[ -n "${pl_line}" && "${pl_v}" == "-" ]]; then
            pl_v="${pl_line}"
          fi
        done <<<"${pl_out}"
      fi
      printf '%s\n' "${pl_p}" >"${RUST_DETECT_TMP_DIR}/perl_path"
      printf '%s\n' "${pl_v}" >"${RUST_DETECT_TMP_DIR}/perl_ver"
    ) &
  fi

  local -a extra_dirs=()
  if [[ -n "${extra_dirs_csv}" ]]; then
    local orig_ifs="${IFS}"
    IFS=':' read -r -a extra_dirs <<<"${extra_dirs_csv}"
    IFS="${orig_ifs}"
  fi

  local i linter binary_name resolved_path extra_dir
  for i in "${!RUST_DETECT_LINTERS[@]}"; do
    linter="${RUST_DETECT_LINTERS[$i]}"
    binary_name="${linter}"
    [[ "${linter}" == "clippy" ]] && binary_name="cargo-clippy"

    resolved_path=""
    if [[ -x "${bin_dir}/${binary_name}${bin_ext}" ]]; then
      resolved_path="${bin_dir}/${binary_name}${bin_ext}"
    elif command -v "${binary_name}${bin_ext}" &>/dev/null; then
      resolved_path=$(command -v "${binary_name}${bin_ext}")
    else
      for extra_dir in "${extra_dirs[@]}"; do
        if [[ -n "${extra_dir}" && -x "${extra_dir}/${binary_name}${bin_ext}" ]]; then
          resolved_path="${extra_dir}/${binary_name}${bin_ext}"
          break
        fi
      done
    fi

    if [[ -n "${resolved_path}" ]]; then
      (
        local local_path="${resolved_path%/*}"
        [[ -n "${cargo_path}" ]] && local_path="${local_path}:${cargo_path%/*}"
        local_path="${local_path}:${PATH}"

        local raw_version="" probe_rc=0 subcmd="" first_line="" clean_ver=""
        if [[ "${binary_name}" == cargo-* && -n "${cargo_path}" && -x "${cargo_path}" ]]; then
          subcmd="${binary_name#cargo-}"
          raw_version=$(PATH="${local_path}" "${cargo_path}" "${subcmd}" --version 2>&1) || probe_rc=$?
        else
          raw_version=$(PATH="${local_path}" "${resolved_path}" --version 2>&1) || probe_rc=$?
        fi

        IFS= read -r first_line <<<"${raw_version}" || true
        first_line="${first_line//$'\r'/}"

        # Some cargo subcommands (e.g. cargo-capi) print help text via `cargo <subcmd> --version`
        # instead of the version string; fall back to invoking the binary directly.
        if [[ "${probe_rc}" -eq 0 && "${binary_name}" == cargo-* && ! "${first_line}" =~ (v?[0-9]+\.[0-9]+\.[0-9]+.*) ]]; then
          local direct_out="" direct_rc=0 direct_line=""
          direct_out=$(PATH="${local_path}" "${resolved_path}" --version 2>&1) || direct_rc=$?
          if [[ "${direct_rc}" -eq 0 ]]; then
            IFS= read -r direct_line <<<"${direct_out}" || true
            direct_line="${direct_line//$'\r'/}"
            [[ "${direct_line}" =~ (v?[0-9]+\.[0-9]+\.[0-9]+.*) ]] && first_line="${direct_line}"
          fi
        fi

        if [[ "${probe_rc}" -ne 0 ]]; then
          printf 'Broken\n' >"${RUST_DETECT_TMP_DIR}/${i}.status"
          printf '%s\n' "${first_line:-Exit ${probe_rc}}" >"${RUST_DETECT_TMP_DIR}/${i}.version"
        else
          if [[ "${first_line}" =~ (v?[0-9]+\.[0-9]+\.[0-9]+.*) ]]; then
            clean_ver="${BASH_REMATCH[1]}"
          else
            clean_ver="${first_line}"
          fi
          printf 'Installed\n' >"${RUST_DETECT_TMP_DIR}/${i}.status"
          printf '%s\n' "${clean_ver:-Unknown}" >"${RUST_DETECT_TMP_DIR}/${i}.version"
        fi
      ) &
    else
      printf 'Not Installed\n' >"${RUST_DETECT_TMP_DIR}/${i}.status"
      printf -- '-\n' >"${RUST_DETECT_TMP_DIR}/${i}.version"
    fi
  done

  wait

  local sysroot="" rustc_ver="" host_target="" cargo_ver="" cc_path="" cc_ver="-" perl_path="" perl_ver="-"
  IFS= read -r sysroot <"${RUST_DETECT_TMP_DIR}/sysroot" || true
  IFS= read -r rustc_ver <"${RUST_DETECT_TMP_DIR}/rustc_ver" || true
  IFS= read -r host_target <"${RUST_DETECT_TMP_DIR}/host_target" || true
  IFS= read -r cargo_ver <"${RUST_DETECT_TMP_DIR}/cargo_ver" || true
  if [[ "${include_cc}" == "true" ]]; then
    IFS= read -r cc_path <"${RUST_DETECT_TMP_DIR}/cc_path" || true
    IFS= read -r cc_ver <"${RUST_DETECT_TMP_DIR}/cc_ver" || true
  fi
  if [[ -n "${perl_resolver_fn}" ]]; then
    IFS= read -r perl_path <"${RUST_DETECT_TMP_DIR}/perl_path" || true
    IFS= read -r perl_ver <"${RUST_DETECT_TMP_DIR}/perl_ver" || true
  fi

  local sysroot_posix="" cc_path_json="" perl_path_json=""
  if [[ -n "${sysroot}" ]]; then
    sysroot_posix=$(to_posix_path "${sysroot}")
  fi
  if [[ -n "${cc_path}" ]]; then
    cc_path_json=$(_rust_fmt_json_path "${cc_path}" "${use_win_paths}")
  fi
  if [[ -n "${perl_path}" ]]; then
    perl_path_json=$(_rust_fmt_json_path "${perl_path}" "${use_win_paths}")
  fi

  local components_file="" components_warning=""
  [[ -n "${sysroot_posix}" ]] && components_file="${sysroot_posix}/lib/rustlib/components"
  local -a std_targets=() tool_components=()
  if [[ -n "${components_file}" && -f "${components_file}" ]]; then
    local line="" line_clean=""
    while IFS= read -r line || [[ -n "${line}" ]]; do
      line_clean="${line//$'\r'/}"
      if [[ "${line_clean}" == rust-std-* ]]; then
        std_targets+=("${line_clean#rust-std-}")
      elif [[ -n "${line_clean}" ]]; then
        tool_components+=("${line_clean}")
      fi
    done <"${components_file}"
  elif [[ "${missing_components_mode}" == "warning" ]]; then
    components_warning="Component registry file not found at: ${components_file}"
  fi

  local -a opt_status=()
  local opt_c c found
  for opt_c in "${RUST_OPTIONAL_COMPONENTS[@]}"; do
    found="false"
    if [[ -z "${components_warning}" ]]; then
      for c in "${tool_components[@]}"; do
        if [[ "${c}" == "${opt_c}" ]]; then
          found="true"
          break
        fi
      done
    fi
    if [[ -n "${components_warning}" ]]; then
      opt_status+=("Unknown")
    elif [[ "${found}" == "true" ]]; then
      opt_status+=("Installed")
    else
      opt_status+=("Excluded")
    fi
  done

  local -a linter_status=() linter_version=()
  local st vr
  for i in "${!RUST_DETECT_LINTERS[@]}"; do
    st=""
    vr=""
    IFS= read -r st <"${RUST_DETECT_TMP_DIR}/${i}.status" || true
    IFS= read -r vr <"${RUST_DETECT_TMP_DIR}/${i}.version" || true
    linter_status+=("${st//$'\r'/}")
    linter_version+=("${vr//$'\r'/}")
  done

  safe_rm_rf "${RUST_DETECT_TMP_DIR}"
  RUST_DETECT_TMP_DIR=""

  if [[ "${detect_format}" == "text" ]]; then
    echo ""
    echo "============================================================================="
    printf "  %s\n" "${report_title}"
    echo "============================================================================="
    echo "[1] Locations & Core Versions"
    printf "  rustc path:    %s\n" "$(_rust_fmt_display_path "${rustc_path}" "${use_win_paths}")"
    printf "  rustc version: %s\n" "${rustc_ver}"
    printf "  cargo path:    %s\n" "$(_rust_fmt_display_path "${cargo_path}" "${use_win_paths}")"
    printf "  cargo version: %s\n" "${cargo_ver:-Not Found}"
    printf "  Sysroot path:  %s\n" "$(_rust_fmt_display_path "${sysroot}" "${use_win_paths}")"
    printf "  Host target:   %s\n" "${host_target:-Unknown}"
    if [[ "${include_cc}" == "true" ]]; then
      printf "  C compiler:    %s\n" "$(_rust_fmt_display_path "${cc_path}" "${use_win_paths}")"
      printf "  CC version:    %s\n" "${cc_ver}"
    fi
    if [[ -n "${perl_resolver_fn}" ]]; then
      printf "  Perl path:     %s\n" "$(_rust_fmt_display_path "${perl_path}" "${use_win_paths}")"
      printf "  Perl version:  %s\n" "${perl_ver}"
    fi
    echo ""
    if [[ -n "${components_warning}" ]]; then
      echo "[2] Installed Targets & Components"
      echo "  Warning: ${components_warning}"
    else
      echo "[2] Target Standard Libraries"
      if [[ "${#std_targets[@]}" -eq 0 ]]; then
        echo "  (No target metadata registry found)"
      else
        for c in "${std_targets[@]}"; do echo "  - ${c}"; done
      fi
      echo ""
      echo "[3] Installed Toolchain Components"
      if [[ "${#tool_components[@]}" -eq 0 ]]; then
        echo "  (No component metadata registry found)"
      else
        for c in "${tool_components[@]}"; do echo "  - ${c}"; done
      fi
    fi
    echo ""
    echo "[4] Switchable Components"
    printf "  %-42s %s\n" "Component" "Status"
    printf "  %-42s %s\n" "---------" "------"
    for i in "${!RUST_OPTIONAL_COMPONENTS[@]}"; do
      printf "  %-42s %s\n" "${RUST_OPTIONAL_COMPONENTS[$i]}" "${opt_status[$i]}"
    done
    echo ""
    echo "[5] Code Quality & Linter Tools"
    printf "  %-22s %-15s %s\n" "Tool" "Status" "Version"
    printf "  %-22s %-15s %s\n" "----" "------" "-------"
    for i in "${!RUST_DETECT_LINTERS[@]}"; do
      printf "  %-22s %-15s %s\n" "${RUST_DETECT_LINTERS[$i]}" "${linter_status[$i]}" "${linter_version[$i]}"
    done
    echo "============================================================================="
    echo ""
  else
    printf '{\n'
    printf '  "status": "found",\n'
    printf '  "rustc": {\n'
    printf '    "path": "%s",\n' "$(json_escape_strict "$(_rust_fmt_json_path "${rustc_path}" "${use_win_paths}")")"
    printf '    "version": "%s"\n' "$(json_escape_strict "${rustc_ver}")"
    printf '  },\n'
    printf '  "cargo": {\n'
    printf '    "path": "%s",\n' "$(json_escape_strict "$(_rust_fmt_json_path "${cargo_path}" "${use_win_paths}")")"
    printf '    "version": "%s"\n' "$(json_escape_strict "${cargo_ver}")"
    printf '  },\n'
    if [[ "${include_cc}" == "true" ]]; then
      printf '  "c_compiler": {\n'
      printf '    "path": "%s",\n' "$(json_escape_strict "${cc_path_json:-Not Found}")"
      printf '    "version": "%s"\n' "$(json_escape_strict "${cc_ver}")"
      printf '  },\n'
    fi
    if [[ -n "${perl_resolver_fn}" ]]; then
      printf '  "perl": {\n'
      printf '    "path": "%s",\n' "$(json_escape_strict "${perl_path_json:-Not Found}")"
      printf '    "version": "%s"\n' "$(json_escape_strict "${perl_ver}")"
      printf '  },\n'
    fi
    printf '  "sysroot": "%s",\n' "$(json_escape_strict "${sysroot}")"
    printf '  "host_target": "%s",\n' "$(json_escape_strict "${host_target}")"

    printf '  "std_targets": ['
    for i in "${!std_targets[@]}"; do
      printf '"%s"' "$(json_escape_strict "${std_targets[$i]}")"
      [[ "${i}" -lt $((${#std_targets[@]} - 1)) ]] && printf ', '
    done
    printf '],\n'

    printf '  "toolchain_components": ['
    for i in "${!tool_components[@]}"; do
      printf '"%s"' "$(json_escape_strict "${tool_components[$i]}")"
      [[ "${i}" -lt $((${#tool_components[@]} - 1)) ]] && printf ', '
    done
    printf '],\n'

    if [[ "${include_components_alias}" == "true" ]]; then
      printf '  "components": ['
      for i in "${!tool_components[@]}"; do
        printf '"%s"' "$(json_escape_strict "${tool_components[$i]}")"
        [[ "${i}" -lt $((${#tool_components[@]} - 1)) ]] && printf ', '
      done
      printf '],\n'
    fi

    local val
    printf '  "switchable_components": {\n'
    for i in "${!RUST_OPTIONAL_COMPONENTS[@]}"; do
      val="unknown"
      [[ "${opt_status[$i]}" == "Excluded" ]] && val="excluded"
      [[ "${opt_status[$i]}" == "Installed" ]] && val="installed"
      printf '    "%s": "%s"' "$(json_escape_strict "${RUST_OPTIONAL_COMPONENTS[$i]}")" "${val}"
      if [[ "${i}" -lt $((${#RUST_OPTIONAL_COMPONENTS[@]} - 1)) ]]; then printf ',\n'; else printf '\n'; fi
    done
    printf '  },\n'

    printf '  "linters": {\n'
    for i in "${!RUST_DETECT_LINTERS[@]}"; do
      val="not_installed"
      [[ "${linter_status[$i]}" == "Installed" ]] && val="installed"
      [[ "${linter_status[$i]}" == "Broken" ]] && val="broken"
      printf '    "%s": "%s"' "$(json_escape_strict "${RUST_DETECT_LINTERS[$i]}")" "${val}"
      if [[ "${i}" -lt $((${#RUST_DETECT_LINTERS[@]} - 1)) ]]; then printf ',\n'; else printf '\n'; fi
    done
    printf '  },\n'

    printf '  "linter_details": {\n'
    for i in "${!RUST_DETECT_LINTERS[@]}"; do
      val="not_installed"
      [[ "${linter_status[$i]}" == "Installed" ]] && val="installed"
      [[ "${linter_status[$i]}" == "Broken" ]] && val="broken"
      printf '    "%s": {\n' "$(json_escape_strict "${RUST_DETECT_LINTERS[$i]}")"
      printf '      "status": "%s",\n' "${val}"
      printf '      "version": "%s"\n' "$(json_escape_strict "${linter_version[$i]}")"
      if [[ "${i}" -lt $((${#RUST_DETECT_LINTERS[@]} - 1)) ]]; then printf '    },\n'; else printf '    }\n'; fi
    done
    printf '  }'

    if [[ -n "${components_warning}" ]]; then
      printf ',\n  "components_warning": "%s"\n' "$(json_escape_strict "${components_warning}")"
    else
      printf '\n'
    fi
    printf '}\n'
  fi
}
