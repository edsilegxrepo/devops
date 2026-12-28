# Enterprise PHP RPM Packaging Framework Guide
### Unified EL8+ Dual-Mode PHP Extension Packaging (OS `/usr` & Isolated `/opt/lib/phpXX`, Pure PECL, `/opt/lib` C Dependencies & Multi-Backend Crypto)

This guide documents the shared template, macro layer, dependency topology, verification tooling, and best practices for building, verifying, and deploying **PHP** extensions (`php-pecl-*`, `php-<ext>`, `php86-cs-*`) across **Enterprise Linux 8, 9, and 10+** (`RHEL`, `CentOS Stream`, `Rocky`, `Alma`) from a single dual-mode RPM spec workspace.

---

## Table of Contents
1. [Application Overview and Objectives](#1-application-overview-and-objectives)
2. [Architecture and Design Choices](#2-architecture-and-design-choices)
   - [Dual-Mode Macro Strategy (`php-common.inc`)](#dual-mode-macro-strategy-php-commoninc)
   - [Assumptions & System Prerequisites](#assumptions--system-prerequisites)
   - [Edge Cases & Pitfalls Handled](#edge-cases--pitfalls-handled)
   - [Architecture Diagram](#architecture-diagram)
3. [Data Flow, Control Logic & Template Catalog](#3-data-flow-control-logic--template-catalog)
   - [Build Lifecycle Flow](#build-lifecycle-flow)
   - [Complete PHP `TEMPLATE` Objects Catalog](#complete-php-template-objects-catalog)
   - [Include Ordering & Macro Precedence (Sequence Diagram)](#include-ordering--macro-precedence-sequence-diagram)
4. [Stack Topology & Layered Build Order](#4-stack-topology--layered-build-order)
   - [Core Runtime (`php86-xg.spec`) & Virtual ABI Provides](#core-runtime-php86-xgspec--virtual-abi-provides)
   - [49-Spec Stack Inventory & Build Layers](#49-spec-stack-inventory--build-layers)
   - [Inter-Extension Dependency Graph](#inter-extension-dependency-graph)
   - [Multi-Version PHP Support (`php_vertag`)](#multi-version-php-support-php_vertag)
5. [Dependencies & Cross-Release Portability](#5-dependencies--cross-release-portability)
   - [Core Toolchain & Helper Scripts](#core-toolchain--helper-scripts)
   - [Macro Remapping Reference (`php-common.inc`)](#macro-remapping-reference-php-commoninc)
   - [EL8 / EL9 / EL10 Cross-Release Portability Matrix](#el8--el9--el10-cross-release-portability-matrix)
6. [Security & Isolation Architecture](#6-security--isolation-architecture)
   - [Namespace Isolation & Auto-Provides/Requires Containment](#namespace-isolation--auto-providesrequires-containment)
   - [Isolated `/opt/lib` C Dependencies & `DT_RPATH` Enforcement](#isolated-optlib-c-dependencies--dt_rpath-enforcement)
   - [Multi-Backend Crypto Selection (`crypto-common.inc`)](#multi-backend-crypto-selection-crypto-commoninc)
   - [ELF Verification & Stripping Pipeline](#elf-verification--stripping-pipeline)
7. [Code Quality & Best Practices Checklist](#7-code-quality--best-practices-checklist)
8. [Configuration Toggles & CLI Reference](#8-configuration-toggles--cli-reference)
   - [RPM `%bcond` Build Flags](#rpm-bcond-build-flags)
   - [Spec Template Toggles (`pkg-php-template-xg.spec`)](#spec-template-toggles-pkg-php-template-xgspec)
   - [Helper Macro Reference (`php-common.inc`)](#helper-macro-reference-php-commoninc)
   - [`pkg-isostrip.sh` & `pkg-checkiso.sh` Options](#pkg-isostripsh--pkg-checkisosh-options)
9. [Step-by-Step Packaging & Verification Examples](#9-step-by-step-packaging--verification-examples)
   - [Scenario A: Pure PECL Extension (Zero `/opt/lib` C Deps)](#scenario-a-pure-pecl-extension-zero-optlib-c-deps)
   - [Scenario B: Extension Linking Isolated `/opt/lib` C Libraries](#scenario-b-extension-linking-isolated-optlib-c-libraries)
   - [Scenario C: Crypto-Backed Extension (`crypto-common.inc`)](#scenario-c-crypto-backed-extension-crypto-commoninc)
   - [Scenario D: Extension with `-devel` Subpackage, PDO ABI, or Non-PECL Tarball](#scenario-d-extension-with--devel-subpackage-pdo-abi-or-non-pecl-tarball)
   - [Post-Build Audit & Verification Commands](#post-build-audit--verification-commands)

---

## 1. Application Overview and Objectives

Maintaining 48+ PHP extensions across both system `/usr` PHP and isolated `/opt/lib/phpXX` stacks across EL8, EL9, and EL10 introduces five recurring failure modes in traditional Remi/Fedora-style specs:

1. **Hardcoded `/usr` Paths & Package Names:** Standard specs reference `php-devel`, `php(api)`, `/etc/php.d`, `/usr/lib64/php/modules`, and `php-pecl-*` names directly, breaking side-by-side `/opt/lib/php86` (`php86-cs-*`) installations.
2. **PEAR / Scriptlet Failures on Isolated PHP:** Isolated `php86-cs` is built `--without-pear`, so unguarded `BuildRequires: php-pear` and `%post`/`%postun` calls to `%{pecl_install}` / `%{pecl_uninstall}` fail builds or runtime installs.
3. **Silent OS Shared-Library Leaks:** Extensions linking `libssl`, `libcrypto`, `libssh2`, `libhiredis`, `libpq`, `libcurl`, `libxml2`, or `libz` can silently pick up OS `/lib64/*.so` libraries without strict `PKG_CONFIG_PATH`, `DT_RPATH`, and `pkg-checkiso.sh` checks.
4. **RPM Dependency Generator Traps:** Legacy `%{?filter_setup}` disables `_use_internal_dependency_generator` (silently bypassing `%__requires_exclude`), and EL10's `libsymlink.attr` / `perlcompat.attr` generate bogus `Requires` on `/opt/lib` files.
5. **EL8 RPM 4.14 Incompatibilities:** Directives like `%elif`, `%bcond <name> <0|1>`, and `%patchlist` fail on EL8 even when they pass on EL9/EL10.

This framework eliminates all five through a **DRY, dual-mode, template-driven architecture**:

- **Shared Macro Layer ([`SOURCES/php-common.inc`](./SOURCES/php-common.inc)):** Single `%include` that leaves OS `/usr` mode intact by default and transparently remaps all standard Remi/Fedora PHP macros to `macros.php%{php_vertag}` under `--with isolated`.
- **Master Spec Template ([`SPECS/pkg-php-template-xg.spec`](./SPECS/pkg-php-template-xg.spec)):** Copy-and-customize spec covering pure PECL, `-devel` / PDO / GitHub-forge tarballs, isolated `/opt/lib` C dependencies, and multi-backend cryptography (`aws-lc`, `openssl`, `openssl-cs`).
- **Seamless Integration with C & Crypto Isolation Layers:** Pairs directly with [`iso-common.inc`](./SOURCES/iso-common.inc), [`crypto-common.inc`](./SOURCES/crypto-common.inc), [`pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh), and [`pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) — all loaded directly via `%{_xg_tpl_src}/` (never copied into `SOURCES/` or declared as `Source95`–`99`).

---

## 2. Architecture and Design Choices

### Dual-Mode Macro Strategy (`php-common.inc`)

A single spec file builds **two completely independent package families** with zero code duplication:

| Property | OS Mode (default) | Isolated Mode (`--with isolated`) |
| --- | --- | --- |
| Target PHP prefix (`%{php_prefix_dir}`) | `/usr` | `%{srcbase}/php%{php_vertag}` (`/opt/lib/php86`) |
| Package prefix (`%{php_pkg_prefix}`) | `%{?scl_prefix}php` (`php`) | `php%{php_vertag}%{_suffix}` (`php86-cs`) |
| Release tag (`%{__phptag}`) | Derived from `%{php_version}` (e.g. `86`) | `%{php_vertag}` (`86`) |
| Extension dir (`%{php_extdir}` / `%{php_ztsextdir}`) | `/usr/lib64/php{,-zts}/modules` | `/opt/lib/php86/lib64/php{,-zts}/modules` |
| INI drop-in dir (`%{php_inidir}` / `%{php_ztsinidir}`) | `/etc/php{,-zts}.d` | `/opt/lib/php86/etc/php{,-zts}.d` |
| Headers (`%{php_incldir}` / `%{php_ztsincldir}`) | `/usr/include/php{,-zts}` | `/opt/lib/php86/include/php{,-zts}` |
| PECL XML / doc / test dirs | `/var/lib/php/peclxml`, `/usr/share/{doc,tests}/pecl` | `/opt/lib/php86/{var/lib/php/peclxml,share/{doc,tests}/pecl}` |
| `php-pear` BR & `%post`/`%postun` XML scriptlets | Enabled | Disabled (`php86-cs` built `--without-pear`) |
| `%__provides_exclude_from` | Unchanged | Appends `^%{php_prefix_dir}/.*$` |
| Standalone ELF/RPATH post-hooks | Default RPM | Installed by `php-common.inc` when `iso-common.inc` is absent |

### Assumptions & System Prerequisites

- **OS targets:** EL8 (RPM 4.14), EL9 (RPM 4.16), and EL10+ (RPM 4.19+).
- **Isolated mode prerequisites:**
  - `php86-cs-devel` installed (supplies `/usr/lib/rpm/macros.d/macros.php86`, defining `php86_*`, `__php*86`, and `pecl86_xmldir`). If missing, `php-common.inc` **fails fast** with `%{error:macros.php%{php_vertag} not found; install php%{php_vertag}%{_suffix}-devel}` instead of expanding empty macros.
  - `php86-cs-common` owns the shared directories `/opt/lib/php86/{etc/php*.d,lib64/php*/modules,share/{doc,tests}/pecl,var/lib/php/peclxml}`.
  - Run the one-time host bootstrap `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh` on each build host: it installs [`SOURCES/bootstrap/macros.cs-template`](./SOURCES/bootstrap/macros.cs-template) → `/etc/rpm/macros.cs-template` (defining `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, `%{_xg_tpl_spec}`), always removes stale `/etc/rpm/includes/macros-cs.inc`, and warns if any `/etc/rpm/includes/*.inc` (e.g. `macros.perl-cs.inc`) still references it.
  - `%{_xg_tpl_src}/macros-cs.inc` (loaded automatically by `iso-common.inc` or by `php-common.inc` if `%{srcbase}` is undefined).
- **C-dependency extensions (`use_iso_deps=1` / `use_crypto=1`):** Corresponding `<dep>-cs-devel` packages installed under `/opt/lib/<dep>` (and `aws-lc-devel` or `openssl-cs-devel` when `use_crypto=1`).

### Edge Cases & Pitfalls Handled

1. **Include Ordering (`%bcond_with isolated` & `iso-common.inc`):**
   - `%bcond_with isolated` **must** appear **above** `%include %{_xg_tpl_src}/php-common.inc`, or `%{with isolated}` evaluates false during include expansion.
   - `iso-common.inc` **must** be included **before** `php-common.inc`. `php-common.inc` detects `iso-common.inc` via `iso_strip_elf`: when absent (pure PECL), `php-common.inc` supplies standalone `__brp_check_rpaths` (`QA_RPATHS=0x0002`), `__os_install_post` (`brp-compress %{php_prefix_dir}`, `brp-strip`, `brp-strip-comment-note`, `__brp_check_rpaths`), and `__libsymlink_exclude_path` (appending `^%{srcbase}/.*$` with `|`). Unconditionally (for both OS and isolated PHP, and also directly in `php86-xg.spec`), `%__perlcompat_exclude_path` is set to `.*` so EL10's `perlcompat.attr` never emits empty `perl(:MODULE_COMPAT_)` requires on `/usr/lib64/httpd/modules/libphp*.so` or extension DSOs.
2. **`%{name}` Inside `Source0:` / `Patch*:` Filenames:**
   - In isolated mode, `%{name}` expands to `php86-cs-*`. Specs **must** use literal `php-pecl-%{pecl_name}` (or `pkg_name` hardcoded to `php-lz4` / `php-snappy`, never `%global pkg_name %{name}`) for `Source0:` and `Patch*:` filenames.
3. **Legacy `%{?filter_setup}`:**
   - Active `%{?filter_setup}` forces `%global _use_internal_dependency_generator 0`, silently bypassing `%__requires_exclude` and re-introducing OS SONAME `Requires` (e.g., `libssh2.so.1()(64bit)`). Remove it in all EL7+ specs.
4. **Generic `LIBS` Pollution in `configure`:**
   - `%iso_setup_env` exports `LIBS` containing `-l<dep>`. Extensions linking C deps run `unset LIBS` right after `%iso_setup_env` and append system pkg-config paths (`%{_prefix_sys}/%{_lib}/pkgconfig:%{_prefix_sys}/share/pkgconfig`) so PHP `config.m4` feature probes behave accurately.
5. **Unescaped `%` in RPM Comments:**
   - RPM expands macros even inside `#` comment lines. Always write `%%` for literal percent signs in comments (e.g. `# %%{php_pkg_prefix}-pecl-igbinary-devel`).
6. **`php-zts` Optional Presence:**
   - `with_zts` is computed **after** `php-common.inc` (`%global with_zts 0%{!?_without_zts:%{?__ztsphp:1}}`). If `macros.php%{php_vertag}` does not define `__ztsphp%{php_vertag}`, `php-common.inc` cleanly `%undefine`s `__ztsphp`, `__ztsphpize`, and `__ztsphpconfig`.
7. **Core Virtual Provides in `php86-xg.spec`:**
   - Under `--with isolated`, `php86-xg.spec` namespaces ABI and core-module virtual provides (`php86-cs(api)`, `php86-cs(zend-abi)`, `php86-cs(pdo-abi)`, `php86-cs(language)`, `php86-cs-json`, `php86-cs-sockets`, `php86-cs-spl`, `php86-cs-posix`, `php86-cs-simplexml`) so extensions never accidentally pull OS `php-*` packages.

### Architecture Diagram

```mermaid
flowchart TD
    subgraph Spec["Extension Spec (php-pecl-*-xg.spec)"]
        BC["%bcond_with isolated\n%bcond_with tests / docs\nFeature toggles"]
    end

    subgraph Shared["%{_xg_tpl_src}/ (via /etc/rpm/macros.cs-template)"]
        ISO["iso-common.inc\n(optional: C deps / crypto)"]
        PHP["php-common.inc\n(dual-mode PHP macro layer)"]
        CRY["crypto-common.inc\n(optional: aws-lc / openssl / openssl-cs)"]
        STR["pkg-isostrip.sh\n(strip DSOs, drop .la/.a)"]
        CHK["pkg-checkiso.sh\n(DT_NEEDED/RPATH/ldd gate)"]
    end

    subgraph Targets["Build Output Target"]
        OS["OS Mode (default)\n/usr/lib64/php*/modules\n/etc/php*.d\nphp-pecl-<ext>"]
        IS["--with isolated\n/opt/lib/php86/lib64/php*/modules\n/opt/lib/php86/etc/php*.d\nphp86-cs-pecl-<ext>"]
    end

    BC -->|"use_iso_deps=1 or use_crypto=1"| ISO
    ISO --> PHP
    BC -->|"pure PECL (no iso-common.inc)"| PHP
    PHP -->|"use_crypto=1"| CRY
    PHP --> OS
    PHP --> IS
    ISO --> STR
    ISO --> CHK
    STR --> IS
    CHK --> IS
```

---

## 3. Data Flow, Control Logic & Template Catalog

### Build Lifecycle Flow

1. **Header & Toggles:** Define `%bcond_with isolated` (plus `tests`, `docs`) and feature toggles (`has_devel`, `has_pdo`, `has_pecl_xml`, `use_iso_deps`, `use_crypto`, `with_iso_check`). (`_build_id_links none` and `debug_package %{nil}` are set by `php-common.inc`; `__channel` comes from `macros-cs.inc`.)
2. **Macro Includes:** Conditionally include `iso-common.inc` (setting `is_library 0`, `has_bins 0`, `has_mans 0`, `with_static 0`, `iso_check_libdir %{nil}`), then `php-common.inc`, then conditionally `crypto-common.inc`.
3. **Metadata & Dependencies:** Define `Name: %{php_pkg_prefix}-pecl-%{pecl_name}`, `Release: <N>.php%{__phptag}%{?dist}.%{__channel}`, `Source0` (never using `%{name}`), `%php_buildrequires`, `%php_requires_abi` (plus optional `%php_requires_pdo_abi`), isolated C-dep `BuildRequires`/`Requires`, and namespaced virtual `Provides`.
4. **`%prep`:** Unpack tarball (`%setup -qc` for PECL tarballs with `package.xml`, or `%autosetup -p1 -n %{src_dir}` for GitHub forge tarballs), verify header version macro against `%{version}`, generate `40-%{pecl_name}.ini`, create `NTS/` (and `ZTS/` if `%{with_zts}`).
5. **`%build`:** When linking `/opt/lib` deps, run `%iso_setup_env`, `unset LIBS`, and append system pkg-config dirs. Run `%{__phpize}`, patch `INSTALL_ROOT` → `DESTDIR` in `Makefile.global`, and configure/build `NTS` (and `ZTS`) with `--with-php-config=%{__phpconfig}` / `%{__ztsphpconfig}`.
6. **`%install`:** Safely clean `%{buildroot}`, `%make_install -C NTS`, install `%{ini_name}` into `%{php_inidir}` (and `ZTS` into `%{php_ztsinidir}`), optionally install `package.xml` / docs / tests, and strip DSOs via `pkg-isostrip.sh --extra-dir` (or standalone `brp-strip` for pure PECL).
7. **`%check`:** Run `%iso_check_elf` (when `use_iso_deps || use_crypto` and `with_iso_check`), then run minimal `--no-php-ini` load smoke tests for both `NTS` and `ZTS` modules (plus optional upstream `run-tests.php` under `--with tests`).
8. **Scriptlets & `%files`:** Emit `%post`/`%postun` PECL XML registration **only** when `%{without isolated} && %{has_pecl_xml}`. Package `.ini` with `%config(noreplace)`, `.so` under `%{php_extdir}` / `%{php_ztsextdir}`, and optional `-devel` headers under `%{php_incldir}/ext/%{pecl_name}` / `%{php_ztsincldir}/ext/%{pecl_name}`.

### Complete PHP `TEMPLATE` Objects Catalog

| Path (under `/usr/src/packages/TEMPLATE/`) | Role |
| --- | --- |
| [`SPECS/pkg-php-template-xg.spec`](./SPECS/pkg-php-template-xg.spec) | Master dual-mode RPM spec template for PHP PECL/extension packages |
| [`SOURCES/bootstrap/install.sh`](./SOURCES/bootstrap/install.sh) | One-time host prerequisite installer (`SOURCES/bootstrap/macros.cs-template` → `/etc/rpm/macros.cs-template`, defines `%{_xg_tpl_root}`/`%{_xg_tpl_src}`/`%{_xg_tpl_spec}`, removes stale `/etc/rpm/includes/macros-cs.inc`) |
| [`SOURCES/php-common.inc`](./SOURCES/php-common.inc) | Dual-mode PHP macro layer (`php_vertag`, `php_pkg_prefix`, `php_prefix_dir`, macro remapping, `%{xg_enable_dts}`, standalone ELF/RPATH defaults, helper macros) |
| [`SOURCES/iso-common.inc`](./SOURCES/iso-common.inc) | Shared `/opt/lib` isolation layer (`%iso_setup_env`, `%iso_strip_elf`, `%iso_check_elf`, `QA_RPATHS=0x0002`, `%{xg_enable_dts}`, EL10 exclusions) |
| [`SOURCES/crypto-common.inc`](./SOURCES/crypto-common.inc) | Opt-in TLS/crypto backend selector (`aws-lc`, `openssl` with `>= 3.5` BR/Requires, `openssl-cs` with stem `crypto_soname_regex=lib(ssl|crypto)%{crypto_soname}`) |
| [`SOURCES/pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) | ELF stripper with `--extra-dir` support for `%{php_extdir}` / `%{php_ztsextdir}` and `.la`/`.a` cleanup (deletes both regular files and symlinks in both `--libdir` and `--extra-dir`; loaded via `%{_xg_tpl_src}/`) |
| [`SOURCES/pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) | ELF `DT_NEEDED`/`DT_RPATH`/`ldd` leak verifier (loaded via `%{_xg_tpl_src}/`) |
| [`packaging_README_php.md`](./packaging_README_php.md) | This reference guide |

> **Single source of truth:** Shared helpers (`php-common.inc`, `iso-common.inc`, `crypto-common.inc`, `pkg-isostrip.sh`, `pkg-checkiso.sh`) are loaded directly via `%{_xg_tpl_src}/` (from `/etc/rpm/macros.cs-template`, installed by `SOURCES/bootstrap/install.sh`) — do **not** copy them into `SOURCES/` or declare `Source95`–`99` for them, so old `*.src.rpm` installs can never overwrite newer helpers. `pkg-lint.sh` Stage `[2/4]` enforces that no obsolete template copies remain in `TOPDIR/SOURCES`.

### Include Ordering & Macro Precedence (Sequence Diagram)

```mermaid
sequenceDiagram
    participant Spec as php-pecl-*-xg.spec
    participant Iso as iso-common.inc
    participant Php as php-common.inc
    participant Cry as crypto-common.inc
    participant Sys as macros.php86 (from php86-cs-devel)

    Spec->>Spec: Define %bcond_with isolated + toggles
    opt use_iso_deps=1 or use_crypto=1
        Spec->>Iso: %include iso-common.inc
        Iso->>Iso: Load macros-cs.inc, define iso_strip_elf & __os_install_post
        Spec->>Spec: Override is_library=0, iso_check_libdir=%{nil}
    end
    Spec->>Php: %include php-common.inc
    Php->>Sys: Verify php86_core_api exists (fail fast if missing)
    Php->>Php: Remap php_*, __php*, pecl_* & export php_pkg_prefix
    alt iso_strip_elf NOT defined (pure PECL)
        Php->>Php: Install standalone __brp_check_rpaths, __os_install_post, EL10 excludes
    end
    opt use_crypto=1
        Spec->>Cry: %include crypto-common.inc
        Cry->>Spec: Export crypto_dep, crypto_pc, crypto_check_stems, crypto_forbidden_needed
    end
    Spec->>Spec: Compute with_zts (after __ztsphp is finalized)
```

---

## 4. Stack Topology & Layered Build Order

### Core Runtime (`php86-xg.spec`) & Virtual ABI Provides

`php86-xg.spec` builds PHP **8.6.1** (`apiver=20261112`, `zendver=20261112`, `pdover=20240423`) with GCC 14+ (`gcc-toolset-14` via `dtsprefix` + `%___build_pre` on EL8/EL9, native GCC 14+ on EL10+; `%global with_dtrace 0` so `systemtap-sdt-devel` is unused) and sets `%global __perlcompat_exclude_path .*` directly (since it does not include `php-common.inc`). It factors a single base isolated dependency list (`_php_base_deps` / `_php_base_pkgs` / `_php_base_stems`, including `libultrahdr`/`libuhdr` for `gdlib.pc` `Requires.private:`) and uses `php_prov_prefix` (`php` in OS mode, `php86-cs` under `--with isolated`) so **every** core subpackage virtual `Provides:` is emitted symmetrically with zero duplication:

| Subpackage | Virtual `Provides` (prefixed by `%{php_prov_prefix}`) |
| --- | --- |
| `common` | `(api)`, `(zend-abi)`, `(language)`, `-bz2`, `-calendar`, `-core`, `-ctype`, `-curl`, `-date`, `-exif`, `-fileinfo`, `-filter`, `-ftp`, `-gettext`, `-hash`, `-iconv`, `-json`, `-lexbor`, `-libxml`, `-mhash`, `-opcache`, `-openssl`, `-pcre`, `-phar`, `-random`, `-reflection`, `-session`, `-sockets`, `-spl`, `-standard`, `-tokenizer`, `-uri`, `-zlib` |
| `pdo` | `(pdo-abi)`, `-sqlite3`, `-pdo_sqlite` |
| `process` | `-posix`, `-shmop`, `-sysvsem`, `-sysvshm`, `-sysvmsg` |
| `xml` | `-dom`, `-domxml`, `-simplexml`, `-xmlreader`, `-xmlwriter`, `-xsl` |

### 49-Spec Stack Inventory & Build Layers

All 49 PHP specs (`php86-xg.spec` + 48 extensions) are built in strict topological order (orchestrated across the wider stack by `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh`, a stack-wide build tool not specific to PHP):

| Layer | Count | Specs |
| --- | ---: | --- |
| `php-core` | 1 | `php86-xg.spec` |
| `php-l1` | 2 | `php-pecl-apcu`, `php-pecl-raphf` |
| `php-l2` | 6 | `php-pecl-igbinary`, `php-pecl-msgpack`, `php-brotli`, `php-snappy`, `php-lz4`, `php-zstd` |
| `php-l3` | 15 | `php-pecl-crypto`, `php-pecl-event`, `php-pecl-grpc`, `php-pecl-http`, `php-pecl-imagick`, `php-pecl-imap`, `php-pecl-memcached`, `php-pecl-mongodb`, `php-pecl-oauth`, `php-pecl-pq`, `php-pecl-redis`, `php-pecl-rrd`, `php-pecl-ssh2`, `php-pecl-yaml`, `php-xz` |
| `php-l4` | 25 | `php-pecl-amqp`, `php-pecl-apfd`, `php-pecl-crack`, `php-pecl-gearman`, `php-pecl-gnupg`, `php-pecl-inotify`, `php-pecl-ip2location`, `php-pecl-json-post`, `php-pecl-lzf`, `php-pecl-mailparse`, `php-pecl-mcrypt`, `php-pecl-memcache`, `php-pecl-oci8`, `php-pecl-pam`, `php-pecl-pdo-oci`, `php-pecl-protobuf`, `php-pecl-pspell`, `php-pecl-rdkafka`, `php-pecl-rnp`, `php-pecl-rpminfo`, `php-pecl-scrypt`, `php-pecl-uploadprogress`, `php-pecl-xdebug`, `php-phpiredis`, `php-sqlsrv` |

By include profile across the **48 extension specs**:
- **23 Pure PECL** (`php-common.inc` only)
- **25 C-library-backed** (`iso-common.inc` + `php-common.inc`)
  - **6 with `crypto-common.inc`:** `php-pecl-crypto`, `php-pecl-event`, `php-pecl-grpc`, `php-pecl-http`, `php-pecl-imap`, `php-pecl-mongodb`

### Inter-Extension Dependency Graph

```mermaid
flowchart LR
    CORE["php-core\nphp86-xg.spec"]
    APCU["php-l1\npecl-apcu"]
    RAPHF["php-l1\npecl-raphf"]
    IGB["php-l2\npecl-igbinary"]
    MSG["php-l2\npecl-msgpack"]
    COMP["php-l2\nbrotli, lz4, snappy, zstd"]
    HTTP["php-l3\npecl-http"]
    PQ["php-l3\npecl-pq"]
    MC["php-l3\npecl-memcached"]
    RED["php-l3\npecl-redis"]

    CORE --> APCU & RAPHF
    APCU -->|"-devel BR"| IGB & MSG & COMP
    RAPHF -->|"-devel BR / Req"| HTTP & PQ
    IGB -->|"-devel BR / Req"| MC & RED
    MSG -->|"-devel BR / Req"| MC & RED
```

> `php-pecl-raphf-xg.spec` references `%{php_pkg_prefix}-pecl-http >= 2.0.0` only inside `%if %{with tests}` (off by default), so there is **no** circular dependency during normal builds.

### Multi-Version PHP Support (`php_vertag`)

`php-common.inc` defaults `php_vertag` to `86`. To build an extension against a second isolated PHP version (once `php85-cs-devel` and `/usr/lib/rpm/macros.d/macros.php85` exist):

```bash
rpmbuild -bb --with isolated --define 'php_vertag 85' SPECS/php-pecl-<pecl_name>-xg.spec
```

---

## 5. Dependencies & Cross-Release Portability

### Core Toolchain & Helper Scripts

- **Build basics:** `rpm-build`, `make`, `%{?dtsprefix}gcc` (and `%{?dtsprefix}gcc-c++` when needed — `gcc-toolset-14-*` on EL8/EL9, native GCC 14+ on EL10+), `autoconf`, `automake`, `libtool` (when running `phpize`), `binutils`, `pkgconfig`.
  - `php-common.inc` invokes `%{xg_enable_dts}` (shared with `iso-common.inc` and `perl-common.inc` from `macros-cs.inc`): defines `dtsprefix` (`gcc-toolset-14-` on EL8/EL9, empty on EL10+), `dtsenable`, and appends `gcc-toolset-14` activation via deferred `___build_pre` inside `__spec_build_pre` (no eager freezing at `%include` time; safe no-op on EL10+ or when `gcc-toolset-14` is absent) so no per-spec `%{?dtsenable}` boilerplate is needed.
- **PHP runtime devel:** `php-devel` + `php-pear` (OS mode), or `php%{php_vertag}-cs-devel` (isolated mode).
- **Shared helpers:** `pkg-isostrip.sh` and `pkg-checkiso.sh` (loaded via `%{_xg_tpl_src}/`) for extensions with `use_iso_deps=1` or `use_crypto=1`.

### Macro Remapping Reference (`php-common.inc`)

In `--with isolated` mode, `php-common.inc` remaps every standard Remi/Fedora PHP macro to `macros.php%{php_vertag}`:

| Standard Macro | Isolated Source Macro | Typical Expanded Value (`php_vertag=86`) |
| --- | --- | --- |
| `%{php_core_api}` | `%{php86_core_api}` | `20261112` |
| `%{php_zend_api}` | `%{php86_zend_api}` | `20261112` |
| `%{php_pdo_api}` | `%{php86_pdo_api}` | `20240423` |
| `%{php_version}` | `%{php86_version}` | `8.6.1` |
| `%{php_extdir}` / `%{php_ztsextdir}` | `%{php86_extdir}` / `%{php86_ztsextdir}` | `/opt/lib/php86/lib64/php{,-zts}/modules` |
| `%{php_inidir}` / `%{php_ztsinidir}` | `%{php86_inidir}` / `%{php86_ztsinidir}` | `/opt/lib/php86/etc/php{,-zts}.d` |
| `%{php_incldir}` / `%{php_ztsincldir}` | `%{php86_incldir}` / `%{php86_ztsincldir}` | `/opt/lib/php86/include/php{,-zts}` |
| `%{__php}` / `%{__ztsphp}` | `%{__php86}` / `%{__ztsphp86}` | `/opt/lib/php86/bin/{php,zts-php}` |
| `%{__phpize}` / `%{__ztsphpize}` | `%{__phpize86}` / `%{__ztsphpize86}` | `/opt/lib/php86/bin/{phpize,zts-phpize}` |
| `%{__phpconfig}` / `%{__ztsphpconfig}` | `%{__phpconfig86}` / `%{__ztsphpconfig86}` | `/opt/lib/php86/bin/{php-config,zts-php-config}` |
| `%{pecl_xmldir}` | `%{pecl86_xmldir}` | `/opt/lib/php86/var/lib/php/peclxml` |
| `%{pecl_docdir}` / `%{pecl_testdir}` | Derived from `%{php_prefix_dir}` | `/opt/lib/php86/share/{doc,tests}/pecl` |

### EL8 / EL9 / EL10 Cross-Release Portability Matrix

| Feature / Constraint | EL8 (RPM 4.14) | EL9 (RPM 4.16) | EL10+ (RPM 4.19+) | Framework Rule |
| --- | --- | --- | --- | --- |
| `%elif` conditional | **Unsupported** | Supported | Supported | Always use nested `%else` / `%if` / `%endif` |
| `%bcond <name> <0\|1>` | **Unsupported** | Supported | Supported | Always use `%bcond_with` / `%bcond_without` |
| `%patchlist` / `%sourcelist` | **Unsupported** | Supported | Supported | Use numbered `Patch0:`, `Patch1:`, ... |
| `%changelog` strictness | Strict date/order/desc | Strict | Strict | Day-of-week required, descending order, non-empty bullet |
| `libsymlink.attr` | N/A | N/A | Active | Excluded via `__libsymlink_exclude_path` (`^%{srcbase}/.*$`) |
| `perlcompat.attr` | N/A | N/A | Empty `MODULE_COMPAT_` bug | Set `__perlcompat_exclude_path .*` unconditionally in `php-common.inc` and `php86-xg.spec` (covers `/usr/lib64/httpd/modules/libphp*.so` too) |
| Compiler (GCC 14+) | `gcc-toolset-14` via `%{xg_enable_dts}` (deferred `__spec_build_pre`) | `gcc-toolset-14` via `%{xg_enable_dts}` (deferred `__spec_build_pre`) | Native GCC 14+ | Use `BuildRequires: %{?dtsprefix}gcc` (and `gcc-c++`); `%{xg_enable_dts}` handles SCL enablement safely (no-op on EL10+ or when `gcc-toolset-14` is absent) |
| Same-NEVRA reinstall digest check | Strict | Strict | Strict | Pass `--replacepkgs --replacefiles` to `rpm -Uvh` when reinstalling same-NEVRA RPMs |

---

## 6. Security & Isolation Architecture

### Namespace Isolation & Auto-Provides/Requires Containment

- All isolated extension DSOs under `/opt/lib/php86` are excluded from RPM's global auto-provides (`%__provides_exclude_from ^%{php_prefix_dir}/.*$`), preventing an isolated `igbinary.so` or `redis.so` from satisfying OS `php-*` requirements.
- Virtual `Provides:` use `%{php_pkg_prefix}` (`php86-cs-<ext>`, `php86-cs-pecl(<ext>)`, `php86-cs-pie(<vend>/<proj>)`).
- Inter-extension dependencies (`apcu`, `raphf`, `igbinary`, `msgpack`) use `%{php_pkg_prefix}-*` so isolated builds never pull OS PHP extensions.

### Isolated `/opt/lib` C Dependencies & `DT_RPATH` Enforcement

- Extensions linking isolated C libraries set `use_iso_deps 1`, `libdepN`, `libpkgN`, optional `iso_extra_deps`/`iso_extra_pkgs`, `iso_forbidden_needed`, `iso_check_stems`, and `libsoname_regex`.
- `%iso_setup_env` builds `PKG_CONFIG_PATH`, `CFLAGS`/`CPPFLAGS`, and `-Wl,-rpath,/opt/lib/<dep>/lib64 -Wl,--disable-new-dtags` (**`DT_RPATH`**, never `DT_RUNPATH`).
- `QA_RPATHS=0x0002` allows `/opt/lib/*` RPATHs while keeping relative, empty, or `..` RPATH entries fatal.

### Multi-Backend Crypto Selection (`crypto-common.inc`)

Extensions with `use_crypto 1` (`crypto`, `event`, `grpc`, `http`, `imap`, `mongodb`) support three profiles via `--define 'crypto_lib <profile>'`:

| Profile | Library Path | Default `pkg-config` | Forbidden OS / Cross-Stack Needed | `iso_check_stems` |
| --- | --- | --- | --- | --- |
| `aws-lc` *(default)* | `/opt/lib/aws-lc` | `aws-lc` | `libssl\.so\.[0-9]+\|libcrypto\.so\.[0-9]+\|libssl41\.so.*\|libcrypto41\.so.*` | `libssl libcrypto` |
| `openssl` | `/usr` (OS 3.5.x, `>= 3.5` BR/Requires) | `openssl` | `libssl-awslc\.so.*\|libcrypto-awslc\.so.*\|libssl41\.so.*\|libcrypto41\.so.*` | *(none)* |
| `openssl-cs` | `/opt/lib/openssl` (stem `crypto_soname_regex=lib(ssl|crypto)%{crypto_soname}`) | `openssl41` | `libssl\.so\.[0-9]+\|libcrypto\.so\.[0-9]+\|libssl-awslc\.so.*\|libcrypto-awslc\.so.*` | `libssl libcrypto` |

In [pkg-php-template-xg.spec](./SPECS/pkg-php-template-xg.spec), `%php_iso_setup_env` is gated on `%{use_iso_deps}` (promoted to `1` whenever `crypto_is_iso=1`), while `%php_strip_ext` (`pkg-isostrip.sh`) and `%iso_check_elf` (`pkg-checkiso.sh`, guarded by `%{with_iso_check}`) run whenever `%{use_iso_deps} || %{use_crypto}` — so even `--define 'crypto_lib openssl'` builds get stripped and checked against forbidden `aws-lc`/`openssl-cs` leaks.

### ELF Verification & Stripping Pipeline

- **Pure PECL (`iso-common.inc` absent):** `php-common.inc` runs `brp-compress %{php_prefix_dir}`, `brp-strip /usr/bin/strip`, `brp-strip-comment-note`, and `__brp_check_rpaths`.
- **C-dep / Crypto PECL (`iso-common.inc` present):** `%install` invokes `pkg-isostrip.sh --extra-dir "%{buildroot}%{php_extdir}" [--extra-dir "%{buildroot}%{php_ztsextdir}"] --remove-la --remove-a`, and `%check` invokes `%iso_check_elf` (`pkg-checkiso.sh`), failing the build on any forbidden `DT_NEEDED`, non-`/opt/lib` `DT_RPATH`/`DT_RUNPATH`, or `ldd` resolution leak to `/lib64/`.

---

## 7. Code Quality & Best Practices Checklist

- [ ] `%bcond_with isolated` is placed **before** `%include %{_xg_tpl_src}/php-common.inc`.
- [ ] When `use_iso_deps=1` or `use_crypto=1`, `iso-common.inc` is included **before** `php-common.inc`, with `is_library 0` and `iso_check_libdir %{nil}`.
- [ ] `Source0:` and `Patch*:` filenames do **not** contain `%{name}` (use literal `php-pecl-%{pecl_name}` or `%{pecl_name}`).
- [ ] No `%{?filter_setup}` (would disable internal dependency generator and break `%__requires_exclude`).
- [ ] No `%elif`, `%bcond <name> <0|1>`, or `%patchlist`.
- [ ] No hardcoded `/etc/php.d`, `/usr/lib64/php`, `/usr/include/php`, `/usr/share/{doc,tests}/pecl`, or `/var/lib/php/peclxml`.
- [ ] `php-pear` and `%post`/`%postun` (`%{pecl_install}`/`%{pecl_uninstall}`) are guarded by `%if %{without isolated}`.
- [ ] All literal `%` inside `#` comments are escaped as `%%`.
- [ ] `with_zts` is defined **after** `%include %{_xg_tpl_src}/php-common.inc`.
- [ ] `%check` runs both NTS and ZTS `--no-php-ini` module load tests (plus `%iso_check_elf` when linking `/opt/lib` C libs).
- [ ] Use `BuildRequires: %{?dtsprefix}gcc` (and `%{?dtsprefix}gcc-c++` for C++ extensions) so EL8/EL9 pull `gcc-toolset-14-*` and EL10+ uses native GCC 14+ (enabled automatically by `%{xg_enable_dts}` via deferred `__spec_build_pre`).
- [ ] Emit a single non-`-cs` `.src.rpm` per spec: run OS pass with `rpmbuild -ba --without isolated` and isolated pass with `rpmbuild -bb --with isolated`.
- [ ] `%changelog` has day-of-week, descending chronological order, and non-empty descriptions.

---

## 8. Configuration Toggles & CLI Reference

### RPM `%bcond` Build Flags

| Flag | Default | Purpose |
| --- | --- | --- |
| `--with isolated` | off | Build against isolated `/opt/lib/php%{php_vertag}` (`php%{php_vertag}-cs-*`) |
| `--with tests` | off | Run upstream `run-tests.php --show-diff` in `%check` |
| `--with docs` | off | Install PECL `role="doc"` files into `%{pecl_docdir}/%{pecl_name}` |

### Spec Template Toggles ([`pkg-php-template-xg.spec`](./SPECS/pkg-php-template-xg.spec))

All six feature toggles use `%{!?<flag>:%global <flag> <default>}`, supporting both in-file edits and `rpmbuild --define '<flag> <val>'` overrides:

| Macro | Default | Description |
| --- | --- | --- |
| `has_devel` | `0` | Emit `-devel` subpackage shipping `%{php_incldir}/ext/%{pecl_name}` (+ `pecl_testdir` when `has_pecl_xml=1`) |
| `has_pdo` | `0` | Emit `%php_requires_pdo_abi` for PDO driver extensions |
| `has_pecl_xml` | `1` | Install/package PECL `package.xml` and run `%post`/`%postun` XML scriptlets in OS mode; set `0` for GitHub forge tarballs |
| `use_iso_deps` | `0` | Load `iso-common.inc`, enable `%iso_setup_env`, `pkg-isostrip.sh --extra-dir`, and `%iso_check_elf` |
| `use_crypto` | `0` | Enable `crypto-common.inc` (`aws-lc`, `openssl`, `openssl-cs`) |
| `with_iso_check` | `1` | Run `%iso_check_elf` in `%check` when `use_iso_deps=1` or `use_crypto=1` |
| `libdep1` / `libpkg1` | `%{nil}` | Primary `/opt/lib/<dir>` name and `pkg-config` name |
| `libdep2` / `libpkg2` | `%{nil}` | Secondary `/opt/lib/<dir>` name and `pkg-config` name |
| `iso_extra_deps` / `iso_extra_pkgs` | `%{nil}` | Additional transitive `/opt/lib` directories and `pkg-config` names |
| `iso_forbidden_needed` | `%{nil}` | Regex of forbidden `DT_NEEDED` SONAMEs |
| `iso_check_stems` | `%{nil}` | Space-separated SONAME stems checked against OS `/lib64` leaks |
| `libsoname_regex` | `%{nil}` | Regex appended to `%__requires_exclude` for isolated SONAMEs |
| `ext_configure_flags` | `%{nil}` | Extra `./configure` flags passed to both NTS and ZTS builds |
| `test_modules` | `%{nil}` | Space-separated extra modules loaded during `--with tests` |

### Helper Macro Reference (`php-common.inc`)

`php-common.inc` unconditionally sets `_build_id_links none`, `debug_package %{nil}`, `__perlcompat_exclude_path .*`, `%{xg_enable_dts}` (shared `gcc-toolset-14` activation via deferred `__spec_build_pre`, safe no-op on EL10+ or when `gcc-toolset-14` is absent), `php_vertag` (defaulting to `%{iso_php_vertag}`), and `with_zts` (evaluated after `__ztsphp` is finalized). `__channel` (`xg`) is supplied by `macros-cs.inc` rather than `php-common.inc`, and `php-common.inc` does **not** clear `with_tests`/`with_docs`.

| Macro | Expansion / Purpose |
| --- | --- |
| `%php_buildrequires` | `BuildRequires: %{php_pkg_prefix}-devel` (+ `%{php_pkg_prefix}-pear` in OS mode only) |
| `%php_requires_abi` | `Requires: %{php_pkg_prefix}(zend-abi) = %{php_zend_api}` + `Requires: %{php_pkg_prefix}(api) = %{php_core_api}` |
| `%php_requires_pdo_abi` | `Requires: %{php_pkg_prefix}(pdo-abi) = %{php_pdo_api}` |
| `%php_iso_setup_env` | Runs `%iso_setup_env`, `unset LIBS`, appends system `PKG_CONFIG_PATH` |
| `%php_prep_makefile` | Rewrites `INSTALL_ROOT` → `DESTDIR` in `Makefile.global` or `build/Makefile.global` |
| `%php_clean_buildroot` | Safely removes `%{buildroot}` (refuses critical system paths) |
| `%php_strip_ext` | Runs `bash %{_xg_tpl_src}/pkg-isostrip.sh --extra-dir %{buildroot}%{php_extdir}` (+ ZTS when `%{with_zts}`) `--remove-la --remove-a` (deletes both regular files and symlinks matching `*.la`/`*.a` in `--extra-dir` and `--libdir`) |
| `%php_check_load [mod]` | Minimal `--no-php-ini` load smoke test for NTS (and ZTS when `%{with_zts}`); defaults to `%{pecl_name}` |
| `%php_check_version hdr mac` | Verifies `#define <mac>` in `<hdr>` matches `%{version}` (space or tab delimited) |
| `%php_install_pecl_docs [dir]` | Installs `role="doc"` files from `package.xml` into `%{pecl_docdir}/%{pecl_name}` |
| `%php_install_pecl_tests [dir]` | Installs `role="test"` files from `package.xml` into `%{pecl_testdir}/%{pecl_name}` |

> **Note:** Specs should use `%if %{with tests}` / `%if %{with docs}` (not `%if %{with_tests}` / `%if %{with_docs}`), because RPM `%bcond_with` defines `with_*` only when `--with` is passed on the command line (and `php-common.inc` does not clear them).

### `pkg-isostrip.sh` & `pkg-checkiso.sh` Options

- **`pkg-isostrip.sh`:** `--libdir <dir>`, `--bindir <dir>`, `--sbindir <dir>`, `--extra-dir <dir>` *(repeatable — pass `%{buildroot}%{php_extdir}` and `%{buildroot}%{php_ztsextdir}`)*, `--remove-la`, `--remove-a` *(both delete regular files and symlinks via `-type f -o -type l` in both `--libdir` and `--extra-dir`)*.
- **`pkg-checkiso.sh`:** `--buildroot <dir>`, `--srcbase <dir>`, `--libdir <dir>`, `--preload-dir <dir>`, `--libsubdir <dir>`, `--forbidden <regex>`, `--deps <list>`, `--stems <list>`, `--no-allow-rpath`.

> **Stack orchestration:** Batch builds across the full stack (including PHP via `--scope php`) are handled by `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh`, which runs `-ba --without isolated` (emitting the single non-`-cs` `.src.rpm`) followed by `-bb --with isolated` (binary `-cs` RPMs only) for every PHP spec. Because it is a stack-wide tool covering non-PHP tiers as well, it is not documented in detail here.

---

## 9. Step-by-Step Packaging & Verification Examples

### Scenario A: Pure PECL Extension (Zero `/opt/lib` C Deps)

```bash
# One-time host prerequisite (once per build host):
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh

cp /usr/src/packages/TEMPLATE/SPECS/pkg-php-template-xg.spec SPECS/php-pecl-myext-xg.spec
```
*(Shared helpers load directly via `%{_xg_tpl_src}/`.)*
Keep `use_iso_deps 0` and `use_crypto 0`, replace `<placeholder>` fields, and build:
```bash
rpmbuild -ba --without isolated SPECS/php-pecl-myext-xg.spec    # OS /usr PHP + single non-cs .src.rpm
rpmbuild -bb --with isolated SPECS/php-pecl-myext-xg.spec       # /opt/lib/php86 binary RPMs only
```

### Scenario B: Extension Linking Isolated `/opt/lib` C Libraries

Set:
```rpm
%global use_iso_deps         1
%global libdep1              libssh2
%global libpkg1              libssh2
%global iso_forbidden_needed libxml2\\.so\\.2
%global iso_check_stems      libssh2
%global libsoname_regex      libssh2\\.so.*|pkgconfig\\(libssh2\\)
%global ext_configure_flags  --with-ssh2=%{srcbase}/libssh2 --with-libdir=%{_lib}
```

### Scenario C: Crypto-Backed Extension (`crypto-common.inc`)

Set `%global use_crypto 1` and select any backend at build time:
```bash
rpmbuild -bb --with isolated SPECS/php-pecl-crypto-xg.spec                               # aws-lc (default)
rpmbuild -bb --with isolated --define 'crypto_lib openssl' SPECS/php-pecl-crypto-xg.spec
rpmbuild -bb --with isolated --define 'crypto_lib openssl-cs' SPECS/php-pecl-crypto-xg.spec
```

### Scenario D: Extension with `-devel` Subpackage, PDO ABI, or Non-PECL Tarball

- Header-exporting extensions (e.g., `apcu`, `raphf`, `igbinary`, `msgpack`): set `%global has_devel 1`.
- PDO drivers (e.g., `pdo-oci`): set `%global has_pdo 1`.
- GitHub forge tarballs without `package.xml`: set `%global has_pecl_xml 0` and override `Source0:` / `src_dir`. When `has_pecl_xml=0`, `%prep` runs `%autosetup -p1 -n %{src_dir}` (patches in `Patch*:` auto-apply), `NTS/` and `ZTS/` are created inside `%{src_dir}`, `_configure` automatically switches to `../configure`, `%build`/`%check` operate from `%{src_dir}` directly, and `%files` uses `%license LICENSE`.

### Post-Build Audit & Verification Commands

```bash
# 1. Verify spec parses cleanly in both modes
rpmspec -P SPECS/php-pecl-<ext>-xg.spec >/dev/null
rpmspec -P --with isolated SPECS/php-pecl-<ext>-xg.spec >/dev/null

# 2. Inspect generated RPM requirements (confirm zero OS php-* or OS SONAME leaks)
rpm -qpR RPMS/x86_64/php86-cs-pecl-<ext>-*.rpm

# 3. Verify DT_RPATH / zero DT_RUNPATH / zero OS leaks on installed extension DSO
eu-readelf -d /opt/lib/php86/lib64/php/modules/<ext>.so | grep -E 'NEEDED|RPATH|RUNPATH'
ldd /opt/lib/php86/lib64/php/modules/<ext>.so

# 4. Smoke-load module in isolated PHP CLI (NTS and ZTS)
/opt/lib/php86/bin/php --no-php-ini -d extension=<ext>.so --modules | grep -x '<ext>'
/opt/lib/php86/bin/zts-php --no-php-ini -d extension=<ext>.so --modules | grep -x '<ext>'

# 5. Regenerate the single non-cs SRPM
rpmbuild -bs --without isolated SPECS/php-pecl-<ext>-xg.spec
```
