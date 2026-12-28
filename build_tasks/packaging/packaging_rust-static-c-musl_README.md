# Packaging Methodology: Bundling Static C Libraries in Rust (Musl & Windows PE)
### Enterprise Engineering Guide for 100% Static Multi-Target Rust Packaging via Zig, MinGW, and Cargo

---

## 1. Executive Summary & Objective

Complex Rust CLI suites and services (such as **Sequoia-PGP**: `sq`, `sqv`, `gpg-sq`/`gpgv-sq`, `sq-git`, `sqop`/`sqopv`) commonly depend on native C libraries via `-sys` crates:
- **`openssl-sys`** (`libssl.a`, `libcrypto.a`) for OpenPGP/TLS cryptography
- **`libsqlite3-sys`** (`libsqlite3.a`) for certificate stores / local state
- **`aws-lc-sys`** (compiled from C/ASM by Cargo when `reqwest`/`rustls` pulls in `aws-lc-rs`)
- Tool-time generators (e.g., `capnproto` / `capnp` for `sequoia-ipc`)

### The Traditional Packaging Dilemma
1. **Dynamic Linking & Glibc Lock-in**: Default Cargo builds link dynamically against host `glibc`, `libssl.so`, and `libsqlite3.so`. Binaries built on EL9 fail on EL8/Debian/Ubuntu with missing SONAMEs or `GLIBC_X.XX not found`.
2. **Host `pkg-config` Leakage**: Even when `SQLITE3_LIB_DIR` and `SQLITE3_STATIC=1` are set, `libsqlite3-sys` still invokes `pkg-config sqlite3`, which silently falls through to `/usr/lib64/pkgconfig/sqlite3.pc` and emits `-L/usr/lib64 -lsqlite3`.
3. **Cargo `RUSTFLAGS` Precedence**: Exporting `RUSTFLAGS` causes Cargo to silently **ignore** `CARGO_TARGET_<KEY>_RUSTFLAGS`, dropping `-C linker=.../zig-musl.sh` and linking against host glibc `cc`.
4. **Windows Cross-Build Friction**: OpenSSL 4.1.1's `rand_win.c` calls `BCryptGenRandom`, `openssl-sys` does not emit `-lbcrypt`, in-tree OpenSSL builds collide across Linux/Windows, and Unix-only crates (`daemonix`, unguarded `std::os::unix` calls) break `x86_64-pc-windows-gnu`.

### The Solution
This guide documents the battle-tested methodology used by [`sequoia-xg.spec`](../../redhat/SPECS/sequoia-xg.spec), [`rust-toolchain.inc`](./SOURCES/rust-toolchain.inc), and [`zig-musl.sh`](./SOURCES/zig-musl.sh) to compile static C libraries **once per target OS**, share them across multiple crates with a shared `CARGO_TARGET_DIR`, and emit clean, reproducible artifacts across all 4 formats:
- **RPM** (`.rpm`, distro-neutral `%{pkg_rel_suffix}` = `.el.xg`)
- **Portable Linux archive** (`.tar.xz`)
- **Debian package** (`.deb`, verified with strict `lintian`)
- **Windows PE64 archive** (`.zip`, standalone `.exe`s with zero MinGW runtime DLLs)

---

## 2. Technical Architecture & Blueprint

```text
+-----------------------------------------------------------------------------------------+
|                                     RPM BUILD ROOT                                      |
|                                                                                         |
|  1. Host Prerequisites (once per build host):                                           |
|     +-- SOURCES/bootstrap/install.sh [--with-sccache] -> /etc/rpm/macros.cs-template      |
|     |     (optional --with-sccache installs static sccache to /usr/local/bin/sccache)   |
|     +-- rustc + x86_64-unknown-linux-musl stdlib (+ x86_64-pc-windows-gnu for Windows)  |
|     +-- zig 0.17+ (Linux musl cc/ar/ranlib/linker + Windows SQLite amalgamation)        |
|     +-- x86_64-w64-mingw32-* (MinGW GCC 15+ for Windows OpenSSL & Rust linking)         |
|     +-- Isolated build tools: perl-cs (/opt/lib/perl5/bin/perl), xz-cs, file-cs         |
|     +-- Optional tools: capnproto, dpkg, lintian, zip, unix2dos, sccache                |
|                                                                                         |
|  2. Linux Target Pass (gated by rpm || archive || deb):                                 |
|     +-- OpenSSL -> zig-musl.sh build-openssl %{_arch}-linux-musl <src> <prefix>         |
|     |             (isolated temp copy, Zig wrapper, CFLAGS="-O2 -fPIC")                 |
|     +-- SQLite  -> zig-musl.sh build-sqlite %{_arch}-linux-musl -> _static_sqlite/      |
|     +-- %rust_export_static_c_env ${_rs_triple} ${_ossl_prefix} ${_sqlite_lib} ${_src}  |
|     |     (unquoted args; exports target-scoped OPENSSL_*, PKG_CONFIG_LIBDIR_*,         |
|     |      SQLITE3_NO_PKG_CONFIG=1, RUSTFLAGS="%{rustflags_core}")                      |
|     +-- CARGO_TARGET_DIR=_cargo_target  (shared across all crates!)                     |
|     +-- zig-musl.sh cargo build --release --target x86_64-unknown-linux-musl <features> |
|         (embeds $RUSTFLAGS into CARGO_TARGET_<KEY>_RUSTFLAGS, then unsets $RUSTFLAGS!)  |
|                                                                                         |
|  3. Windows Target Pass (opt-in via --with windows; skips Linux when --without rpm):    |
|     +-- Subshell isolates Windows env from Linux staging                                |
|     +-- OpenSSL -> zig-musl.sh build-openssl x86_64-windows-gnu <src> <prefix>          |
|     |             (isolated temp copy, mingw64, x86_64 arch guard)                      |
|     +-- SQLite  -> zig-musl.sh build-sqlite x86_64-windows-gnu -> _static_sqlite_win/   |
|     +-- %rust_export_static_c_env ${_win_triple} ${_ossl_win} ${_sq_win} ${_sq_src}     |
|     |     (auto-appends `-l dylib=bcrypt` to RUSTFLAGS for Windows OpenSSL 4.1.1!)      |
|     +-- CARGO_TARGET_DIR=_cargo_target_win                                              |
|     +-- zig-musl.sh cargo build --release --target x86_64-pc-windows-gnu <features>     |
|                                                                                         |
|  4. Multi-Format Staging & Verification:                                                |
|     +-- RPM:     gzip -9n man pages, bash completions w/o .bash, skip *.ps1 in zsh      |
|     +-- tar.xz:  same + full doc/LICENSE-*.txt + portable relative activate shim        |
|     |            verified via `tar -tJf` (built into %pkg_check_bins)                   |
|     +-- .deb:    pkg-deb.sh, DEP-5 common-licenses copyright, vendor-completions,       |
|     |            pkg-verify.sh check-deb (strict lintian w/ --with lint)                |
|     +-- Win zip: *.exe + completions/*.ps1 + CRLF docs, `unzip -tq` (%pkg_check_bins),  |
|                  pkg-verify.sh check-win (PE32+ + automatic objdump runtime DLL audit)  |
+-----------------------------------------------------------------------------------------+
```

---

## 3. Critical Rules & Pitfalls

### 3.1 `RUSTFLAGS` vs `CARGO_TARGET_<KEY>_RUSTFLAGS`
Cargo **ignores** `CARGO_TARGET_<KEY>_RUSTFLAGS` whenever `RUSTFLAGS` is set in the environment. If `RUSTFLAGS` leaks into `cargo build`, `-C linker=.../zig-musl.sh -C link-self-contained=no` is silently dropped and Cargo links with host `cc` (gcc-toolset).

- **Framework fix:** [`zig-musl.sh`](./SOURCES/zig-musl.sh) appends `${RUSTFLAGS}` into `CARGO_TARGET_${CARGO_TARGET_KEY}_RUSTFLAGS` and immediately calls `unset RUSTFLAGS` before `exec cargo "$@"`.
- Always invoke Cargo through `bash %{_xg_tpl_src}/zig-musl.sh cargo ...` rather than calling `cargo` directly for Linux musl builds.

### 3.2 Always Set `SQLITE3_NO_PKG_CONFIG=1`
In `libsqlite3-sys` (e.g., `0.38.2/build.rs`), setting `SQLITE3_LIB_DIR`, `SQLITE3_INCLUDE_DIR`, and `SQLITE3_STATIC=1` is **not enough**:
- `libsqlite3-sys` still runs `pkg_config::Config::new().atleast_version("3.34.1").probe("sqlite3")`.
- Because `${SQLITE3_LIB_DIR}/pkgconfig` does not exist, `pkg-config` falls through to host `/usr/lib64/pkgconfig/sqlite3.pc`, emitting `native=/usr/lib64`, `-lm`, `-lz`, and dynamic `-lsqlite3`.
- **Fix:** Export `SQLITE3_NO_PKG_CONFIG=1` (already added to [`rust-toolchain.inc`](./SOURCES/rust-toolchain.inc) and required in custom `%build`/`%check` blocks). Also set `PKG_CONFIG_LIBDIR_<target_snake>` to your static OpenSSL `lib/pkgconfig` directory so no other crate can accidentally discover host `/usr/lib64/pkgconfig/*.pc`.

### 3.3 Use `%rust_export_static_c_env` (Target-Scoped Variables)
Never export unscoped `OPENSSL_DIR` / `OPENSSL_STATIC` when cross-compiling: host `build.rs` scripts compile on glibc and would try to link static musl or MinGW archives.

Use the shared [`rust-toolchain.inc`](./SOURCES/rust-toolchain.inc) macro (invoked from the build root so `${PWD}` in `%{rustflags_core}` matches across `%build` and `%check`, with **unquoted** arguments because the macro quotes `"%{1}"`..`"%{?4}"` internally):

```spec
%rust_export_static_c_env ${_rs_triple} ${_ossl_prefix} ${_sqlite_lib} ${_sqlite_src}
```

| Target | Uppercase key (`<KEY>`) | Snake key (`<snake>`) | Extra behavior |
|---|---|---|---|
| Linux musl (`x86_64`) | `X86_64_UNKNOWN_LINUX_MUSL` | `x86_64_unknown_linux_musl` | Sets `OPENSSL_*`, `PKG_CONFIG_{PATH,LIBDIR}_*`, `SQLITE3_NO_PKG_CONFIG=1` |
| Windows GNU (`x86_64`) | `X86_64_PC_WINDOWS_GNU` | `x86_64_pc_windows_gnu` | Same + auto-appends `-l dylib=bcrypt` to `RUSTFLAGS` when OpenSSL prefix is non-empty |

### 3.4 Use `zig-musl.sh build-openssl` (Isolated Source Trees)
OpenSSL's `./Configure` generates in-tree headers (`crypto/buildinf.h`, `include/openssl/configuration.h`) and `configdata.pm`. Running `./Configure mingw64` after a Linux build in the same directory contaminates headers or fails.

Use [`zig-musl.sh build-openssl`](./SOURCES/zig-musl.sh), which automatically copies a clean/unconfigured `<openssl_src_dir>` into a temporary directory (cleaned via `trap`), prefers isolated `perl-cs` (`/opt/lib/perl5/bin/perl`, honoring `$PERL`), guards Windows targets to `x86_64` (`mingw64`), and builds static `libcrypto.a`/`libssl.a`:

```bash
bash %{_xg_tpl_src}/zig-musl.sh build-openssl "${_target_triple}" "${_ossl_src}" "${_ossl_prefix}"
```

### 3.5 OpenSSL 4.1.1 on Windows Needs `-l dylib=bcrypt`
OpenSSL 4.1.1's `libdefault-lib-rand_win.obj` calls `BCryptGenRandom`. `openssl-sys` does not emit `-lbcrypt`, so crates without `aws-lc-sys` (like `sequoia-sqv`, `sequoia-sop`) fail at link time unless `bcrypt.dll` is linked explicitly.

`%rust_export_static_c_env` automatically appends `-l dylib=bcrypt` to `RUSTFLAGS` whenever the target triple contains `windows` and an OpenSSL prefix is passed. *(Crates pulling `aws-lc-sys` get `-lbcrypt` transitively, which masks the missing flag until a smaller crate links.)*

### 3.6 `aws-lc-sys` Alongside `openssl-sys`
Even when your crate builds `sequoia-openpgp` with `--no-default-features --features crypto-openssl`, transitive crates like `reqwest` → `rustls` may still pull in `aws-lc-rs` → `aws-lc-sys`. This links cleanly as a static C/ASM archive under both Zig musl and MinGW GCC 15+, though it adds compile time — making a shared `CARGO_TARGET_DIR` especially valuable.

### 3.7 Pass Per-Crate Features via `CARGO_FEATURES` in `%check`
For umbrella specs with multiple crates, `%rust_lint_checks` and `%rust_run_tests` accept a `CARGO_FEATURES` env override (falling back to `%{cargo_features}`). Export `CARGO_FEATURES` inside each crate's subshell so it resets cleanly — and call `%rust_export_static_c_env` beforehand from the build root:

```spec
%rust_export_static_c_env ${_rs_triple} ${_work}/_static_openssl ${_work}/_static_sqlite ${_work}/sqlite-autoconf-%{sqlitever}
(cd "${_work}/sequoia-sq-%{ver_sq}" && export CARGO_FEATURES="%{sq_features}" && %rust_lint_checks)
(cd "${_work}/sequoia-git-%{ver_git}" && export CARGO_FEATURES="%{git_features}" && %rust_run_tests)
```

*(Env var override is used instead of RPM macro args because RPM's macro getopt rejects leading `--` flags such as `--no-default-features`.)*

### 3.8 Avoid Nested Quotes in Feature Macros
Do **not** write `--features "crypto-openssl"` inside a macro expanded inside `"%{sq_features}"` — it produces `"--no-default-features --features "crypto-openssl""` (`shellcheck` `SC2140`). Write:

```spec
%global sq_features     --no-default-features --features crypto-openssl
%global sop_features    --no-default-features --features crypto-openssl,cli,cliv
```

### 3.9 Patch Upstream Crates with `PatchN:` Files
Avoid inline Python/sed edits in `%prep` for non-trivial changes. Use clean unified diff files under `SOURCES/` and apply with `%patch -P0 -p1`, `%patch -P1 -p1` (verified with `patch -p1 --fuzz=0`). Example from Sequoia:
- `Patch0`: switches `sequoia-git-0.6.1/Cargo.toml` from default `crypto-nettle` to `crypto-openssl,compression`.
- `Patch1`: moves Unix-only `daemonix` under `[target."cfg(unix)".dependencies.daemonix]` and guards `parcimonie.rs`, `io.rs`, `argparse/utils.rs`, and `gpg.rs` (`ttyname`, `IntoRawFd`).

---

## 4. Build Performance & Multi-Crate Umbrella Specs

Measured on `sequoia-xg.spec` (OpenSSL 4.1.1 + SQLite 3.55.0 + 5 Rust crates / 7 binaries):

| Optimization | Impact | Notes |
|---|---|---|
| **Shared `CARGO_TARGET_DIR`** (`${_work}/_cargo_target`) | Cuts ~14m 41s / 5.4 GB roughly in half | Reuses `aws-lc-sys`, `libsqlite3-sys`, `openssl-sys`, `tokio`, `syn`, `serde`, `clap` across all crates. Safe because Cargo fingerprints by `(version, features, target, rustflags, env)`. Use a separate `_cargo_target_win` for Windows. |
| **Gate Linux pass on output flags** | Saves ~7–8 min on Windows-only builds | Built into `pkg-rust-template-xg.spec`, `pkg-common.inc` (`%pkg_check_bins`), and `sequoia-xg.spec` via `%if %{with rpm} \|\| (%{enable_archive} && %{with archive}) \|\| (%{enable_deb} && %{with deb})`. |
| **`--without update_deps`** | Reproducibility / offline safety | In local-cache environments, `cargo update` took only ~3s; not the main bottleneck. |
| **`ccache`** | Minor (~1.5–2 min on repeat builds) | Caches C/ASM only (`OpenSSL`, `SQLite`) — **cannot cache `rustc`**. |
| **`sccache`** (`RUSTC_WRAPPER=sccache`) | Major on repeat builds | Auto-enabled by `%rust_enable_sccache` in `rust-toolchain.inc` using `%{xg_cache_base}/rust/sccache` (`${TEMP:-${TMPDIR:-/tmp}}/cache` from `macros-cs.inc`, 5G cap). Install via `bootstrap/install.sh --with-sccache`. Unsets stale `RUSTC_WRAPPER=sccache` if absent. |
| **`XZ_OPT="-T0"`** | Faster `.tar.xz` staging | Parallelizes `xz` compression across all CPU cores (paired with isolated `xz-cs` in `sequoia-xg.spec`). |

---

## 5. Multi-Format Staging & Verification Checklist

When packaging a multi-binary Rust suite across all 4 formats:

| Format | Key Conventions | Verification |
|---|---|---|
| **RPM** (`%{with rpm}`) | `Release: N%{pkg_rel_suffix}` (`.el.xg`), relative symlinks (`../../../bin/...`), bash completions without `.bash` suffix, skip `*.ps1` in zsh completions, compress man pages with `gzip -9n -f`, `%exclude` overlapping man-page globs between subpackages. | `pkg-verify.sh check "%{buildroot}%{_bindir}/${bin}" "" --version` |
| **`.tar.xz`** (`--with archive`) | Flat layout (`bin/`, `share/`, `doc/`), `gzip -9n -f` man pages, bash completions without `.bash`, skip `*.ps1` in zsh, **include full upstream `doc/LICENSE-*.txt`**, relative `activate` shim (never hardcode `/usr/share/...`). | `tar -tJf "%{dist_archive}" >/dev/null` |
| **`.deb`** (`--with deb`) | Built via [`pkg-deb.sh`](./SOURCES/pkg-deb.sh), `--bin <dir>:usr/bin`, `--data <dir>:usr/share/...`, per-binary `--completion-{bash,zsh,fish} src:dest` (zsh in `vendor-completions/`), **DEP-5 `copyright` referencing `/usr/share/common-licenses/{LGPL-2,GPL-2,GPL-3,Apache-2.0}`** (with parenthetical notes in `Comment:`), avoid package name at start of `Summary:`, wrap `pkg_desc` lines < 80 chars, set `%global pkg_url` so subpackage `URL:` tags don't override `Homepage:`, `%global deb_lintian_suppress statically-linked-binary`. | `pkg-verify.sh check-deb "%{dist_deb}" 1 "%{?deb_lintian_suppress}"` (strict `lintian` when `--with lint`) |
| **Windows `.zip`** (`--with windows`) | `*.exe` at top level, PowerShell completions from `_assets_win/` in `completions/*.ps1`, full `doc/LICENSE-*.txt` + `README-*.md` + `changelog.txt` CRLF-converted with `unix2dos -k -q`, pass `-- *` to `zip -9r` / `tar -Jcvf` (`SC2035`). | `pkg-verify.sh check-win` (PE32+ + automatic `x86_64-w64-mingw32-objdump -p` check rejecting `libgcc`/`libwinpthread`/`libstdc++`/`libcrypto`/`libssl`/`libsqlite`/`sqlite3`/`msys`/`cygwin` DLLs), `unzip -tq "%{dist_zip}" >/dev/null` (built into `%pkg_check_bins`) |

> [!TIP]
> For Linux `tar.xz` and `.deb` tweaks, you can test staging + strict `lintian` directly against an existing `BUILD/<name>-<ver>/` tree in seconds instead of waiting for a full Cargo rebuild.

---

## 6. Troubleshooting Quick Reference

| Error / Symptom | Root Cause | Fix |
|---|---|---|
| `error: linking with 'cc' failed` (instead of `zig-musl.sh`) | `RUSTFLAGS` exported in env overrode `CARGO_TARGET_<KEY>_RUSTFLAGS`. | Ensure [`zig-musl.sh`](./SOURCES/zig-musl.sh) calls `unset RUSTFLAGS` after embedding it into `CARGO_TARGET_<KEY>_RUSTFLAGS`. |
| `ld: cannot find -lsqlite3` and `-L /usr/lib64` on link line | `libsqlite3-sys` called `pkg-config sqlite3`, falling through to host `/usr/lib64/pkgconfig/sqlite3.pc`. | Export `SQLITE3_NO_PKG_CONFIG=1` and `PKG_CONFIG_LIBDIR_<target_snake>`. |
| `Failed to execute 'capnp --version'` | `sequoia-ipc` build script requires `capnproto` CLI on host. | Add `BuildRequires: capnproto` and install it. |
| `undefined reference to 'BCryptGenRandom'` (Windows) | OpenSSL 4.1.1 `rand_win.c` needs `bcrypt.dll`; `openssl-sys` omits `-lbcrypt`. | Add `-l dylib=bcrypt` to Windows `RUSTFLAGS`. |
| `cannot find function 'setsid' / 'flock' / ... in libc` (`daemonix`) | Unconditional Unix-only crate dependency. | Move under `[target."cfg(unix)".dependencies.daemonix]` and guard call site with `#[cfg(unix)]` via a `PatchN:` file. |
| `cannot find module 'io'` / `ttyname` / `IntoRawFd` on Windows | Unguarded Unix code in upstream crate. | Guard with `#[cfg(unix)]` / qualify `std::io::` via a `PatchN:` file. |
| `Installed (but unpackaged) file(s): .../_foo.ps1` in `zsh/site-functions/` | `cp _*` matched PowerShell completion files (`_*.ps1`). | Filter `case "${_zsh_f}" in *.ps1) continue ;; esac`. |
| `lintian` `copyright-file-contains-full-*-license` / `old-fsf-address` | Full license text pasted into `.deb` `copyright`. | Use DEP-5 references to `/usr/share/common-licenses/*` in `.deb`; keep full `LICENSE-*.txt` in `.tar.xz` and Windows `.zip`. |
| `Homepage:` in `.deb` shows last subpackage URL | RPM `%{url}` expands to the last `URL:` tag seen in the spec. | Define `%global pkg_url ...` and pass `--homepage "%{pkg_url}"`. |
| `rpmbuild` `--with windows --without rpm` prints usage or builds Linux | Missing `-bb`/`-ba` action, or Linux block not gated on output bconds. | Pass `-bb` and gate Linux `%build`/`%check` on `%if %{with rpm} \|\| (%{enable_archive} && %{with archive}) \|\| (%{enable_deb} && %{with deb})`. |

---

## 7. Quick Pre-Flight Verification Commands

```bash
# Parse-check all build modes
rpmspec -P SPECS/<name>-xg.spec >/dev/null
rpmspec -P --with archive --with deb SPECS/<name>-xg.spec >/dev/null
rpmspec -P --with windows --without rpm SPECS/<name>-xg.spec >/dev/null
rpmspec -P --with windows --with archive --with deb SPECS/<name>-xg.spec >/dev/null

# Verify patches apply cleanly with zero fuzz
patch -p1 --fuzz=0 --dry-run < SOURCES/<patch>.patch

# Build examples
rpmbuild -ba SPECS/<name>-xg.spec                                  # RPM only
rpmbuild --with archive --with deb -ba SPECS/<name>-xg.spec        # RPM + tar.xz + .deb
rpmbuild --with windows --without rpm -bb SPECS/<name>-xg.spec     # Windows .zip only
rpmbuild --with windows --with archive --with deb -ba SPECS/<name>-xg.spec  # All 4 formats

# Integrity checks
python3.13 /usr/src/packages/TEMPLATE/SOURCES/control/build_integrity_checks.py --scope template --scope dag
```
