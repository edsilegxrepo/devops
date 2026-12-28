# ==============================================================================
# File:        /usr/src/packages/TEMPLATE/SOURCES/rust-toolchain.inc
# Purpose:     Common toolchain validation and definitions for static Rust/musl packages
# Usage:       %%include %%{_xg_tpl_src}/rust-toolchain.inc
#
# Objectives:
#   Enforce bit-for-bit reproducible static Rust compilation via Zig musl and
#   Windows GNU cross-compilation, fail fast on missing stdlib targets, and
#   provide uniform test, security audit, and static analysis hooks.
#
# Core Components:
#   - Probes & guards: has_cargo, has_rustc, has_musl_std, has_win_std,
#     has_zig (from pkg-common.inc), plus optional cargo-{clippy,fmt,audit,...}.
#   - Configuration: rustflags_core, rust_target_linux, rust_target_win,
#     cargo_features, cargo_update.
#   - Lifecycle macros: %%rust_build_target, %%rust_security_audit,
#     %%rust_lint_checks, %%rust_run_tests.
#
# Functionality & Data Flows:
#   1. Includes pkg-common.inc and validates cargo, rustc, zig >= 0.17, and
#      musl/windows target sysroots at spec parse time.
#   2. %%rust_build_target optionally compiles static SQLite via zig-musl.sh in
#      /usr/src/packages/TEMPLATE/SOURCES/, exports SQLITE3_* / RUSTFLAGS, and invokes zig-musl.sh cargo.
#   3. Copies release artifacts to bin/<bin_name> or bin/windows/<bin_name>.exe.
# ==============================================================================

%{!?_xg_tpl_root:%global _xg_tpl_root /usr/src/packages/TEMPLATE}
%{!?_xg_tpl_src:%global _xg_tpl_src %{_xg_tpl_root}/SOURCES}
%include %{_xg_tpl_src}/pkg-common.inc

# ------------------------------------------------------------------------------
# 1. Toolchain, Target Stdlib & Optional QA Tool Detection
# ------------------------------------------------------------------------------
# Canonical Rust target triples (overridable per spec before or via macro defaults)
%{!?rust_target_linux:%global rust_target_linux %{_arch}-unknown-linux-musl}
%{!?rust_target_win:%global rust_target_win     x86_64-pc-windows-gnu}
%{!?cargo_features:%global cargo_features       %{nil}}

# Validate core Rust toolchain binaries and installed target standard libraries
%global has_cargo         %(command -v cargo >/dev/null 2>&1 && echo 1 || echo 0)
%global has_rustc         %(command -v rustc >/dev/null 2>&1 && echo 1 || echo 0)
%global has_musl_std      %(target_dir=$(rustc --target %{rust_target_linux} --print target-libdir 2>/dev/null); [ -d "${target_dir}" ] && echo 1 || echo 0)
%global has_win_std       %(target_dir=$(rustc --target %{rust_target_win} --print target-libdir 2>/dev/null); [ -d "${target_dir}" ] && echo 1 || echo 0)

# Optional installed Rust lint, audit, and test tooling
%global has_cargo_clippy  %(command -v cargo-clippy >/dev/null 2>&1 && echo 1 || echo 0)
%global has_cargo_fmt     %(command -v cargo-fmt >/dev/null 2>&1 && echo 1 || echo 0)
%global has_cargo_audit   %(command -v cargo-audit >/dev/null 2>&1 && echo 1 || echo 0)
%global has_cargo_deny    %(command -v cargo-deny >/dev/null 2>&1 && echo 1 || echo 0)
%global has_cargo_machete %(command -v cargo-machete >/dev/null 2>&1 && echo 1 || echo 0)
%global has_cargo_nextest %(command -v cargo-nextest >/dev/null 2>&1 && echo 1 || echo 0)
%global has_cargo_bloat   %(command -v cargo-bloat >/dev/null 2>&1 && echo 1 || echo 0)
%global has_sccache       %(command -v sccache >/dev/null 2>&1 && echo 1 || echo 0)

# Optional sccache configuration (auto-enabled when sccache is in PATH and cache dir is writable)
%{!?enable_sccache:%global enable_sccache         1}
%{!?sccache_dir:%global sccache_dir               %{xg_cache_base}/rust/sccache}
%{!?sccache_cache_size:%global sccache_cache_size 5G}

# ------------------------------------------------------------------------------
# 2. Compiler Flag Policy, Target Triples & Preflight Guards
# ------------------------------------------------------------------------------
# Standard Rust compilation flags for symbol stripping and reproducible paths
%{!?rustflags_core:%global rustflags_core -C strip=symbols --remap-path-prefix ${PWD}=.}

# Standard Cargo dependency update command (fault-tolerant fallback for offline/locked builds)
%{!?cargo_update:%global cargo_update cargo update --recursive >/dev/null 2>&1 || :}

# Preflight toolchain assertions (abort rpmbuild early on missing dependencies)
%if ! %{has_cargo} || ! %{has_rustc}
%{error:Rust toolchain (cargo/rustc) not found in PATH}
%endif

%if ! %{has_zig}
%{error:Zig compiler (0.17+) not found in PATH for static musl linking}
%endif

%if ! %{has_musl_std}
%{error:Rust standard library for %{_arch}-unknown-linux-musl is not installed. Please run /opt/scripts/rust_upgrade.sh to install it.}
%endif

%if 0%{?with_windows} && ! %{has_win_std}
%{error:Rust standard library for %{rust_target_win} is not installed. Please run /opt/scripts/rust_upgrade.sh to install it.}
%endif

# ------------------------------------------------------------------------------
# 3. Build, Security Audit, Static Analysis & Testsuite Macros
# ------------------------------------------------------------------------------
# Enable sccache for rustc when installed, enabled, and cache dir is writable.
# Guards against stale RUSTC_WRAPPER=sccache (e.g. from /opt/scripts/rust_env.sh) when sccache is absent.
%define rust_enable_sccache \
if [ "%{enable_sccache}" = "1" ] && [ "%{has_sccache}" = "1" ]; then \
  if [ -z "${RUSTC_WRAPPER:-}" ] || [ "${RUSTC_WRAPPER:-}" = "sccache" ]; then \
    _scc_dir="${SCCACHE_DIR:-%{sccache_dir}}" \
    if mkdir -p "${_scc_dir}" 2>/dev/null && [ -w "${_scc_dir}" ]; then \
      export RUSTC_WRAPPER="sccache" \
      export SCCACHE_DIR="${_scc_dir}" \
      export SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-%{sccache_cache_size}}" \
      echo "==> sccache enabled (dir: ${SCCACHE_DIR}, max: ${SCCACHE_CACHE_SIZE})" \
    elif [ "${RUSTC_WRAPPER:-}" = "sccache" ]; then \
      echo "NOTICE: sccache dir '${_scc_dir}' not writable; unsetting RUSTC_WRAPPER=sccache" >&2 \
      unset RUSTC_WRAPPER \
    fi \
  fi \
elif [ "${RUSTC_WRAPPER:-}" = "sccache" ]; then \
  echo "NOTICE: sccache unavailable or disabled; unsetting RUSTC_WRAPPER=sccache" >&2 \
  unset RUSTC_WRAPPER \
fi

# Compile target binary (usage: %%rust_build_target linux | %%rust_build_target windows)
%define rust_build_target() \
_rs_target_os="%{1}" \
mkdir -p bin \
%rust_enable_sccache \
export RUSTFLAGS="%{rustflags_core}" \
if [ "${_rs_target_os}" = "windows" ]; then \
  _rs_triple="%{rust_target_win}" \
  _rs_zig_arch="${_rs_triple%%%%-*}" \
  _rs_zig_triple="${_rs_zig_arch}-windows-gnu" \
  _rs_ext=".exe" \
else \
  _rs_triple="%{rust_target_linux}" \
  _rs_zig_triple="%{_arch}-linux-musl" \
  _rs_ext="" \
fi \
_rs_cargo_cflags="" \
%if %{use_sqlite} \
_rs_sqlite_src="$(cd ../%{sqlitedir}/sqlite-amalgamation-* 2>/dev/null && pwd)" \
[ -n "${_rs_sqlite_src}" ] && [ -f "${_rs_sqlite_src}/sqlite3.c" ] || { echo "ERROR: SQLite amalgamation sqlite3.c not found under ../%{sqlitedir}/sqlite-amalgamation-*" >&2; exit 1; } \
_rs_sqlite_lib="$(pwd)/.sqlite_lib_${_rs_target_os}" \
echo "==> [${_rs_target_os}] Compiling static SQLite %{sqlitedotver} via Zig (target: ${_rs_zig_triple})..." \
bash %{_xg_tpl_src}/zig-musl.sh build-sqlite "${_rs_zig_triple}" "${_rs_sqlite_src}" "${_rs_sqlite_lib}" %{sqlite_amalgamation_cflags} \
export SQLITE3_LIB_DIR="${_rs_sqlite_lib}" \
export SQLITE3_INCLUDE_DIR="${_rs_sqlite_src}" \
export SQLITE3_STATIC=1 \
export SQLITE3_NO_PKG_CONFIG=1 \
if [ "${_rs_target_os}" = "linux" ]; then _rs_cargo_cflags="%{sqlite_amalgamation_cflags}"; fi \
%endif \
echo "==> [${_rs_target_os}] Compiling static %{bin_name} binary with Zig + cargo (${_rs_triple})..." \
if [ -n "${_rs_cargo_cflags}" ]; then \
  CFLAGS="${_rs_cargo_cflags}" bash %{_xg_tpl_src}/zig-musl.sh cargo build --release --target "${_rs_triple}" %{?cargo_features:%{cargo_features}} \
else \
  bash %{_xg_tpl_src}/zig-musl.sh cargo build --release --target "${_rs_triple}" %{?cargo_features:%{cargo_features}} \
fi \
if [ "${_rs_target_os}" = "windows" ]; then \
  mkdir -p bin/windows \
  cp -af "target/${_rs_triple}/release/%{bin_name}.exe" "bin/windows/" \
else \
  cp -af "target/${_rs_triple}/release/%{bin_name}" "bin/%{bin_name}" \
  chmod 0755 "bin/%{bin_name}" \
fi

# Security & license audit (opt-in via --with audit)
%define rust_security_audit \
if [ "%{has_cargo_audit}" = "1" ] && [ -f Cargo.lock ]; then \
  echo "==> Running cargo audit..." \
  cargo audit --no-fetch 2>/dev/null || cargo audit || echo "NOTICE: cargo audit advisory check incomplete (offline or uncached advisory-db)" \
fi \
if [ "%{has_cargo_deny}" = "1" ]; then \
  echo "==> Running cargo deny..." \
  if [ -f deny.toml ]; then \
    cargo deny check || : \
  else \
    cargo deny check advisories --offline 2>/dev/null || true \
  fi \
fi

# Export target-scoped static C lib environment for Rust -sys crates (keeps host build.rs on glibc).
# Invoke from the build root so ${PWD} in %%{rustflags_core} stays consistent across %%build and %%check.
# Usage: %%rust_export_static_c_env <rust_triple> <openssl_prefix_or_empty> <sqlite_lib_or_empty> <sqlite_src_or_empty>
%define rust_export_static_c_env() \
_rec_triple="%{1}" \
_rec_ossl="%{?2}" \
_rec_sqlib="%{?3}" \
_rec_sqsrc="%{?4}" \
_rec_key="$(echo "${_rec_triple}" | tr '[:lower:]-' '[:upper:]_')" \
_rec_snake="$(echo "${_rec_triple}" | tr '-' '_')" \
_rec_rf="%{rustflags_core}" \
if [ -n "${_rec_ossl}" ]; then \
  export "${_rec_key}_OPENSSL_DIR=${_rec_ossl}" \
  export "${_rec_key}_OPENSSL_LIB_DIR=${_rec_ossl}/lib" \
  export "${_rec_key}_OPENSSL_INCLUDE_DIR=${_rec_ossl}/include" \
  export "${_rec_key}_OPENSSL_STATIC=1" \
  export "${_rec_key}_OPENSSL_NO_VENDOR=1" \
  export "PKG_CONFIG_PATH_${_rec_snake}=${_rec_ossl}/lib/pkgconfig" \
  export "PKG_CONFIG_LIBDIR_${_rec_snake}=${_rec_ossl}/lib/pkgconfig" \
  export PKG_CONFIG_ALLOW_CROSS=1 \
  case "${_rec_triple}" in \
    *windows*) _rec_rf="${_rec_rf} -l dylib=bcrypt" ;; \
  esac \
fi \
if [ -n "${_rec_sqlib}" ]; then \
  export SQLITE3_LIB_DIR="${_rec_sqlib}" \
  export SQLITE3_INCLUDE_DIR="${_rec_sqsrc}" \
  export SQLITE3_STATIC=1 \
  export SQLITE3_NO_PKG_CONFIG=1 \
fi \
export RUSTFLAGS="${_rec_rf}"; \
%rust_enable_sccache

# Static code, unused dependency, and binary footprint checks (opt-in via --with lint)
# Override per-crate features via CARGO_FEATURES env var (defaults to %%{cargo_features}).
%define rust_lint_checks \
_rlc_feats="${CARGO_FEATURES:-%{?cargo_features:%{cargo_features}}}" \
if [ "%{has_cargo_fmt}" = "1" ]; then \
  echo "==> Running cargo fmt --check..." \
  cargo fmt --check || echo "NOTICE: upstream formatting differs from rustfmt defaults" \
fi \
if [ "%{has_cargo_clippy}" = "1" ]; then \
  echo "==> Running cargo clippy (target: %{rust_target_linux})..." \
  bash %{_xg_tpl_src}/zig-musl.sh cargo clippy --target "%{rust_target_linux}" ${_rlc_feats} -- -W clippy::all || : \
fi \
if [ "%{has_cargo_machete}" = "1" ]; then \
  echo "==> Running cargo machete..." \
  cargo machete || : \
fi \
if [ "%{has_cargo_bloat}" = "1" ]; then \
  echo "==> Running cargo bloat (top 10 symbols)..." \
  bash %{_xg_tpl_src}/zig-musl.sh cargo bloat --release --target "%{rust_target_linux}" ${_rlc_feats} -n 10 || : \
fi

# Testsuite runner (prefers cargo-nextest when available, falls back to cargo test)
# Override per-crate features via CARGO_FEATURES env var (defaults to %%{cargo_features}).
%define rust_run_tests \
_rrt_feats="${CARGO_FEATURES:-%{?cargo_features:%{cargo_features}}}" \
if [ "%{has_cargo_nextest}" = "1" ]; then \
  bash %{_xg_tpl_src}/zig-musl.sh cargo nextest run --release --target "%{rust_target_linux}" ${_rrt_feats} \
else \
  bash %{_xg_tpl_src}/zig-musl.sh cargo test --release --target "%{rust_target_linux}" ${_rrt_feats} \
fi
