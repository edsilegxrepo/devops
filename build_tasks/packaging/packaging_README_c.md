# Enterprise C & C++ Isolated RPM Packaging Framework Guide
### Native EL8+ Isolated Libraries (`/opt/lib/<name>`), Consumer Binaries, Cryptographic Stacks, and Apache Modules (`-cs` & `-xg`)

This guide provides a comprehensive technical manual for building, linking, verifying, and deploying **isolated C and C++ libraries, consumer applications, edge servers, and Apache modules** across **Enterprise Linux 8/9/10+** (`RHEL`, `CentOS Stream`, `Rocky`, `Alma`) using the `/opt/lib/<name>` isolation framework and shared RPM lifecycle macros.

---

## Table of Contents
1. [Application Overview and Objectives](#1-application-overview-and-objectives)
2. [Architecture and Design Choices](#2-architecture-and-design-choices)
   - [Architectural Design Choices](#architectural-design-choices)
   - [Assumptions & System Prerequisites](#assumptions--system-prerequisites)
   - [Edge Cases Handled](#edge-cases-handled)
   - [Architecture Diagram](#architecture-diagram)
3. [Data Flow and Control Logic](#3-data-flow-and-control-logic)
   - [Operational Flow](#operational-flow)
   - [Complete C `TEMPLATE` Objects Catalog](#complete-c-template-objects-catalog)
   - [New Isolated C/C++ RPM Implementation Flow (Sequence Diagram)](#new-isolated-cc-rpm-implementation-flow-sequence-diagram)
   - [Build, Stripping & ELF Verification Sequence Diagram](#build-stripping--elf-verification-sequence-diagram)
4. [Performance and Scalability](#4-performance-and-scalability)
   - [Parallel Compilation Pipeline](#parallel-compilation-pipeline)
   - [Subpackage Topology & Dual System Coexistence](#subpackage-topology--dual-system-coexistence)
   - [Package Distribution Release Channels](#package-distribution-release-channels)
   - [Compiler, Linker & Hardening Optimization Matrix](#compiler-linker--hardening-optimization-matrix)
   - [Archive & Debug Symbol Hygiene](#archive--debug-symbol-hygiene)
5. [Dependencies](#5-dependencies)
   - [Core Toolchain & Utilities](#core-toolchain--utilities)
   - [Isolated `pkg-config`, Header & RPATH Aggregation](#isolated-pkg-config-header--rpath-aggregation)
   - [Apache `apxs` Isolation via `pkg-apxs.sh`](#apache-apxs-isolation-via-pkg-apxssh)
   - [Package Dependency Chart](#package-dependency-chart)
6. [Security Architecture](#6-security-architecture)
   - [Cryptographic Library Isolation Without OS Contamination](#cryptographic-library-isolation-without-os-contamination)
   - [Hardened Dynamic Linking (`RELRO`, `NOW`, `DT_RPATH`, `-Bsymbolic`)](#hardened-dynamic-linking-relro-now-dt_rpath--bsymbolic)
   - [Zero Global Dynamic Linker Pollution (`/etc/ld.so.conf`)](#zero-global-dynamic-linker-pollution-etcldsoconf)
   - [Security Architecture Diagram](#security-architecture-diagram)
7. [Security Assessment](#7-security-assessment)
   - [Forbidden `DT_NEEDED` & OS SONAME Leak Auditing (`pkg-checkiso.sh`)](#forbidden-dt_needed--os-soname-leak-auditing-pkg-checkisosh)
   - [Strict RPATH / RUNPATH Allowlist & Traversal Guards](#strict-rpath--runpath-allowlist--traversal-guards)
   - [Self-RPATH Verification & Hermetic `ldd` Resolution](#self-rpath-verification--hermetic-ldd-resolution)
   - [RPM Auto-Provides/Requires & EL10 Symlink Filter Hygiene](#rpm-auto-providesrequires--el10-symlink-filter-hygiene)
8. [Code Quality & Best Practices Review](#8-code-quality--best-practices-review)
9. [Command Line Arguments & Configuration Toggles](#9-command-line-arguments--configuration-toggles)
   - [Isolation Base Macros (`/usr/src/packages/TEMPLATE/SOURCES/macros-cs.inc`)](#isolation-base-macros-usrsrcpackagestemplatesourcesmacros-csinc)
   - [C Isolation Spec Toggles (`pkg-c-isolation-template-xg.spec` / `iso-common.inc`)](#c-isolation-spec-toggles-pkg-c-isolation-template-xgspec--iso-commoninc)
   - [Shared Lifecycle Macros Reference (`iso-common.inc`)](#shared-lifecycle-macros-reference-iso-commoninc)
   - [`pkg-isostrip.sh` Options](#pkg-isostripsh-options)
   - [`pkg-checkiso.sh` Options](#pkg-checkisosh-options)
   - [`pkg-apxs.sh` Options](#pkg-apxssh-options)
   - [`pkg-lint.sh` Pre-Flight & `[3d/4]` C Isolation Smoke Checks](#pkg-lintsh-pre-flight--3d4-c-isolation-smoke-checks)
   - [Template Architecture Tree & Operational Roles](#template-architecture-tree--operational-roles)
10. [Step-by-Step Packaging & Deployment Examples](#10-step-by-step-packaging--deployment-examples)
    - [Scenario A: Packaging an Isolated Foundation Library (`aws-lc` / Autotools)](#scenario-a-packaging-an-isolated-foundation-library-aws-lc--autotools)
    - [Scenario B: Packaging an Isolated Library Linking Another Isolated Library (`libevent-cs`)](#scenario-b-packaging-an-isolated-library-linking-another-isolated-library-libevent-cs)
    - [Scenario C: Packaging a Consumer Server Linking Isolated `/opt/lib` Libraries (`nginx` / System Prefix)](#scenario-c-packaging-a-consumer-server-linking-isolated-optlib-libraries-nginx--system-prefix)
    - [Scenario D: Packaging an Apache HTTP Module Against `/opt/lib` via `pkg-apxs.sh`](#scenario-d-packaging-an-apache-http-module-against-optlib-via-pkg-apxssh)
    - [Deployment & Binary Structural Verification Guide](#deployment--binary-structural-verification-guide)

---

## 1. Application Overview and Objectives

Enterprise Linux distributions ship core C libraries (`openssl`, `libevent`, `apr`, `libxml2`, `libgit2`, `sqlite`, `curl`, `pcre2`) tightly bound to OS utilities (`dnf`, `systemd`, `rpm`, `sshd`). Upgrading or replacing those libraries in `/usr/lib64` breaks system stability, while compiling custom forks without strict ELF isolation risks accidental runtime binding to OS shared objects (`libssl.so.3` instead of `/opt/lib/aws-lc/lib64/libssl.so` or `libssl-awslc.so.1`) and RPM dependency conflicts.

This framework resolves those challenges via a **strict, declarative `/opt/lib/<name>` C/C++ RPM isolation stack** centered on:

1. **Zero Collision with OS Libraries**:
   Installs isolated libraries, headers, `pkgconfig/*.pc` metadata, and binaries under `/opt/lib/<name>` with the `-cs` package suffix ([`macros-cs.inc`](./SOURCES/macros-cs.inc)), masking internal `.so`/`.pc` symbols from RPM's system `Provides:` and `Requires:`.
2. **Deterministic `DT_RPATH` Resolution Instead of `/etc/ld.so.conf`**:
   Embeds explicit `-Wl,-rpath,%{srcbase}/<dep>/%{_lib}` and `-Wl,--disable-new-dtags` flags via `%iso_setup_env`, ensuring binaries and dependent libraries always resolve isolated libraries reliably regardless of `LD_LIBRARY_PATH`.
3. **Hermetic Build-Time `pkg-config` & Linker Aggregation**:
   [`iso-common.inc`](./SOURCES/iso-common.inc) collects up to three `libdepN`/`libpkgN` dependencies plus arbitrary `iso_extra_deps`/`iso_extra_pkgs`, exports `PKG_CONFIG_PATH`, runs `pkg-config --exists`, and populates `CFLAGS`, `CXXFLAGS`, `CPPFLAGS`, `LIBS`, and `LDFLAGS`.
4. **Automated Stripping & Mandatory ELF Audit (`pkg-isostrip.sh` & `pkg-checkiso.sh`)**:
   Strips ELF binaries/shared objects cleanly while preserving config wrappers (`*-config`), removes `.la`/`.a` libtool debris, rejects forbidden OS `DT_NEEDED` entries, enforces strict `${srcbase}/` + `$ORIGIN` RPATH allowlists, and runs hermetic `ldd` leak verification inside `%check`.
5. **Dual Support for System Consumers & Apache Modules**:
   Supports both full `/opt/lib/<name>` packages ([`pkg-c-isolation-template-xg.spec`](./SPECS/pkg-c-isolation-template-xg.spec)) and system-prefix servers/modules (`nginx`, `perl-cs`, Apache modules via [`pkg-apxs.sh`](./SOURCES/pkg-apxs.sh)) linking `/opt/lib` dependencies safely.

---

## 2. Architecture and Design Choices

### Architectural Design Choices

* **Immutable `DT_RPATH` (`--disable-new-dtags`) — NEVER `DT_RUNPATH` or `/etc/ld.so.conf.d/`**:
  Modern linkers default to `DT_RUNPATH`, which does **not** apply transitively and can be overridden by `LD_LIBRARY_PATH` (a library-hijacking security risk). Always pass `-Wl,--disable-new-dtags` so immutable `DT_RPATH` locks resolution to `/opt/lib` (plus whitelisted `$ORIGIN`, `$JAVA_HOME`, and `$ORACLE_HOME` prefixes when required) — **never** modify `/etc/ld.so.conf.d/`.
* **Shared [`SOURCES/macros-cs.inc`](./SOURCES/macros-cs.inc) + [`SOURCES/iso-common.inc`](./SOURCES/iso-common.inc)**:
  Run the one-time host prerequisite `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh` on each build host: it installs [`SOURCES/bootstrap/macros.cs-template`](./SOURCES/bootstrap/macros.cs-template) → `/etc/rpm/macros.cs-template` (defining `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, `%{_xg_tpl_spec}`), always removes stale `/etc/rpm/includes/macros-cs.inc`, and warns if any `/etc/rpm/includes/*.inc` (e.g. `macros.perl-cs.inc`) still references it. Base naming, prefix, hardening, and DTS constants (`_suffix -cs`, `srcbase /opt/lib`, `_prefix_sys /usr`, `_prefix_local /usr/local`, `with_symlink 0`, `iso_ld_hardening`, `%{xg_enable_dts}`) live in `%{_xg_tpl_src}/macros-cs.inc`, while build policy, `QA_RPATHS=0x0002`, toggles, and lifecycle macros are centralized in [`SOURCES/iso-common.inc`](./SOURCES/iso-common.inc) (`%include %{_xg_tpl_src}/iso-common.inc`, never copied into `%{_sourcedir}`).
* **Explicit Host-Tool Paths Under Isolated `_prefix`**:
  Redefining `%define _prefix %{srcprefix}` (`/opt/lib/<name>`) redirects `%{_bindir}`, `%{_libdir}`, `%{_includedir}`, and `%{_mandir}`. Any spec defining host build tools afterward (such as `PERL_EXECUTABLE` or `%{__python3}`) must reference `%{_prefix_sys}/bin/...` (`/usr/bin/...`) rather than `%{_bindir}`.
* **Dedicated Stripping (`pkg-isostrip.sh`) Over RPM `brp-strip`**:
  [`iso-common.inc`](./SOURCES/iso-common.inc) sets `%global __strip /bin/true` and runs [`pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) (`%iso_strip_elf`) in `%install` so `.la`/`.a` cleanup, `0755` `.so` normalization, config-script preservation (`readelf -h` check), and `strip --strip-unneeded` execute deterministically across custom `/opt/lib` prefixes.
* **`QA_RPATHS=0x0002` with Strict Verification**:
  RPM's `/usr/lib/rpm/check-rpaths` normally rejects `/opt/lib/*` RPATHs with error bit `0x0002`. `iso-common.inc` enables `QA_RPATHS=0x0002` (filtering harmless `WARNING 0002: ... '%{srcbase}/...'` noise) while keeping relative (`0x0004`), insecure `$ORIGIN` (`0x0008`), empty (`0x0010`), and `..` (`0x0020`) RPATH failures fatal—reinforced by `pkg-checkiso.sh`.

### Assumptions & System Prerequisites

* **Operating System**: Enterprise Linux 8, 9, or 10+ with `rpm-build`, `rpmlint`, `make`, `binutils` (`readelf`, `strip`), `gcc`, `gcc-c++`, `pkgconfig`, `findutils`, and `gawk`.
* **Autotools / CMake Tooling**: `autoconf`, `automake`, `libtool` (default autotools template), or `cmake >= 3.0` (`aws-lc` / CMake specs).
* **One-Time Host Bootstrap**: `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh` (installs `/etc/rpm/macros.cs-template` defining `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, and `%{_xg_tpl_spec}`; removes stale `/etc/rpm/includes/macros-cs.inc` and warns on stale `/etc/rpm/includes/*.inc` references).
* **Shared Macro Include**: `%{_xg_tpl_src}/macros-cs.inc` (loaded automatically by `iso-common.inc`).
* **Upstream Dependent Isolated `-devel` Packages**: Any `libdepN` specified with `use_iso_deps 1` must already be installed (`%{libdepN}%{_suffix}-devel`) under `/opt/lib/<dep>/`.
* **Apache Modules (`pkg-apxs.sh`)**: `httpd-devel` (`/usr/bin/apxs` + `/usr/lib64/httpd/build/config_vars.mk`) installed on the build host.

### Edge Cases Handled

1. **Redefined `%__libsymlink_exclude_path` on RHEL 10+ (`rpm >= 4.19`)**:
   RPM 4.19+'s `libsymlink.attr` automatically converts unversioned `lib*.so -> lib*.so.X` symlinks in `-devel` packages into unprovided SONAME `Requires:`. `iso-common.inc` appends `^%{srcbase}/.*$` to `__libsymlink_exclude_path` so isolated `-devel` packages remain cleanly installable.
2. **Scoped `apxs` Querying vs Isolated Module Linking (`pkg-apxs.sh`)**:
   When `PKG_CONFIG_PATH` points into `/opt/lib/apr/lib64/pkgconfig`, `/usr/bin/apxs` fails to locate httpd's `config_vars.mk`. [`pkg-apxs.sh`](./SOURCES/pkg-apxs.sh) overrides `PKG_CONFIG_PATH` strictly for `apxs` execution while scanning `LDFLAGS` when `-c` is present and forwarding `-Wl,-rpath,*`, `-Wl,-rpath-link,*`, and `-Wl,--disable-new-dtags` as `-Wl,<tok>` linker flags.
3. **Custom SONAME Stems (e.g. `aws-lc` `libssl-awslc.so.1`)**:
   Isolated cryptographic packages like `aws-lc` rename SONAMEs (`libssl-awslc.so.1`, `libcrypto-awslc.so.1`). Setting `iso_check_stems="libssl libcrypto"` ensures `pkg-checkiso.sh` checks `ldd` output for **any** OS `libssl.so*`/`libcrypto.so*` leak even when directory library stems differ.
4. **Empty `LD_LIBRARY_PATH` Leak Detection vs Same-Package Libraries**:
   When `iso_check_libdir` is empty (`""`, e.g., consumer binaries without shared libs), `pkg-checkiso.sh` forces `LD_LIBRARY_PATH="" LD_PRELOAD=""` during `ldd` so missing `DT_RPATH` entries fail immediately (`=> not found`). When `iso_check_libdir` is set (`%{buildroot}%{_libdir}` for `is_library 1`), it preloads matching `%{buildroot}%{_libdir}` libraries while strictly enforcing that the binary/library already carries `%{_libdir}` or `$ORIGIN` in its own `DT_RPATH`/`DT_RUNPATH`.
5. **Opt-Out for C++ RTTI / Symbol Interposition (`use_bsymbolic`) & Custom RPATH Consumers (`--no-allow-rpath`)**:
   `use_bsymbolic` defaults to `0` (safe for C++ RTTI/exceptions; enable `1` explicitly for C proxies like `nginx`), and system-prefix specs with legitimate `/usr` RPATHs (e.g., `perl-cs` `CORE`) can pass `--no-allow-rpath` to `pkg-checkiso.sh` while retaining leak checks.
6. **Retaining Libtool `.la` Only When Required (`iso_keep_la`)**:
   Defaults to removing `.la` (`iso_keep_la 0`) and `.a` (`with_static 0`), with `iso_keep_la 1` preserving `.la` files cleanly for plugins/ecosystems like Apache `apr-cs`/`apr-util-cs` that rely on libtool `.la` metadata.

### Architecture Diagram

```mermaid
flowchart TD
    subgraph HostBootstrap["Host Bootstrap (/etc/rpm/macros.cs-template)"]
        BOOT["macros.cs-template\n(via SOURCES/bootstrap/install.sh;\n_xg_tpl_root, _xg_tpl_src, _xg_tpl_spec)"]
    end

    subgraph SystemMacros["TEMPLATE/SOURCES/macros-cs.inc"]
        MCS["macros-cs.inc\n(_suffix=-cs, srcbase=/opt/lib,\n_prefix_sys=/usr, with_symlink=0,\niso_ld_hardening, %xg_enable_dts)"]
    end

    subgraph Template["TEMPLATE Spec & Helpers (SPECS/ & SOURCES/)"]
        TMPL["pkg-c-isolation-template-xg.spec\n(Master C/C++ Isolation Template)"]
        INC["iso-common.inc\n(QA_RPATHS=0x0002, Toggles,\n%iso_setup_env, %iso_* Macros)"]
        STRIP["pkg-isostrip.sh\n(.la/.a Removal & ELF Stripper)"]
        CHK["pkg-checkiso.sh\n(NEEDED/SONAME/RPATH Allowlist\n& Hermetic ldd Verifier)"]
        APXS["pkg-apxs.sh\n(Scoped apxs + RPATH Forwarder)"]
    end

    subgraph Consumers["Concrete RPM Spec Topologies"]
        SPEC_LIB["Isolated Library (is_library=1)\naws-lc, libevent-cs, libxml2-cs"]
        SPEC_BIN["Isolated/System Consumer (is_library=0)\nnginx-xg, custom C tools"]
        SPEC_MOD["Apache Module Spec\nmod_auth_*, mod_ssl* via apxs"]
    end

    subgraph Outputs["Generated Subpackages (RPMS/)"]
        OUT_LIBS["<name>-cs-libs\n(/opt/lib/<name>/lib64/*.so.*)"]
        OUT_DEV["<name>-cs-devel\n(/opt/lib/<name>/{include,lib64/*.so,pkgconfig})"]
        OUT_MAIN["<name>-cs / <name>\n(/opt/lib/<name>/bin or system httpd/nginx)"]
    end

    BOOT -.->|"Defines %{_xg_tpl_src}"| INC
    MCS -->|"Loaded by"| INC
    INC --> TMPL & SPEC_LIB & SPEC_BIN & SPEC_MOD
    TMPL -.->|"Instantiated as"| SPEC_LIB & SPEC_BIN

    SPEC_LIB & SPEC_BIN -->|"%install (%iso_strip_elf)"| STRIP
    SPEC_LIB & SPEC_BIN & SPEC_MOD -->|"%check (%iso_check_elf)"| CHK
    SPEC_MOD -->|"%build (--with-apxs)"| APXS

    SPEC_LIB --> OUT_LIBS & OUT_DEV & OUT_MAIN
    SPEC_BIN & SPEC_MOD --> OUT_MAIN
```

---

## 3. Data Flow and Control Logic

### Operational Flow

1. **Initialization & Path Isolation (Spec Header + `iso-common.inc`)**:
   - Spec sets `%include %{_xg_tpl_src}/iso-common.inc`, overrides feature/dependency toggles (`is_library`, `has_bins`, `has_mans`, `use_iso_deps`, `use_crypto`, `libdepN`, `libpkgN`, `iso_forbidden_needed`, `iso_check_stems`, `iso_preload_dir`), sets `%global srcprefix %{srcbase}/%{srcname}`, and runs `%define _prefix %{srcprefix}`.
   - Spec defines `%global __provides_exclude_from ^%{srcprefix}/.*$` and `%global __requires_exclude ...` combining `libsoname_regex`, `pkgconfig(%{srcname}.*)`, and EL10 empty `perl(:MODULE_COMPAT_.*)`.
2. **Environment Synthesis (`%build` via `%iso_setup_env`)**:
   - Sets hardening `LDFLAGS_OPTS="-Wl,-z,relro -Wl,-z,now -Wl,--disable-new-dtags"`, prepending `-Wl,-s` if `use_ldflags_strip 1` and `-Wl,-Bsymbolic` if `use_bsymbolic 1`.
   - When `is_library 1`: adds `_self_rpath="-Wl,-rpath,%{_libdir}"`.
   - When `use_iso_deps 1`: iterates `libdep1..3` + `iso_extra_deps` to construct `PKG_CONFIG_PATH` and `-Wl,-rpath,<dep_libdir> -Wl,-rpath-link,<dep_libdir>`, verifies `pkg-config --exists ${_iso_pkgs}`, and exports `ISO_CFLAGS`, `ISO_INCS`, `ISO_LIBS`, `ISO_LDPATH`, `CFLAGS`, `CXXFLAGS`, `CPPFLAGS`, `LIBS`, and `LDFLAGS`.
   - Runs `%configure` / `%cmake` and `%make_build` / `%cmake_build` (or `./configure --with-apxs=%{_xg_tpl_src}/pkg-apxs.sh` for Apache modules).
3. **Install, Cleanup & Strip (`%install`)**:
   - Runs `%iso_clean_buildroot` (refusing empty, `/`, or top-level system directories).
   - Runs `%make_install` / `%cmake_install`.
   - Invokes `%iso_strip_elf` (`pkg-isostrip.sh`): deletes `*.la` (unless `iso_keep_la 1`) and `*.a` (unless `with_static 1`), sets `chmod 0755` on `*.so*`, checks `readelf -h` to distinguish real ELF objects from wrapper scripts, and runs `strip --strip-unneeded`.
   - Optionally packages `-doc` files (`with_docs 1`) and creates `/usr/local/bin/*` symlinks (`with_symlink 1`, tracking `symlinks.files`).
4. **Verification (`%check`)**:
   - Runs `%iso_check_elf` (`pkg-checkiso.sh`): audits every dynamic ELF object (`readelf -l` matching `DYNAMIC`) in `%{buildroot}` for RPATH allowlists, forbidden `DT_NEEDED`, SONAME integrity, self-RPATH, and hermetic `ldd` resolution.
   - Optionally runs `%iso_test_ldpath` + `%make_build check` (`with_tests 1`).
5. **Post-Install RPM Processing & Packaging (`%files`)**:
   - Custom `__os_install_post` runs `brp-compress` (for `%{_prefix}`/man dirs), `%{?__brp_strip_lto}`, `%{?__brp_strip_static_archive}`, `%{?__brp_python_bytecompile}`, `%{?__brp_python_hardlink}`, `%{?__brp_mangle_shebangs}`, and `__brp_check_rpaths` (`QA_RPATHS=0x0002`, suppressing valid `%{srcbase}/` warnings while rejecting relative/empty/`..` RPATHs). GCC 14+ toolset activation runs via `%{xg_enable_dts}` (deferred `___build_pre` inside `__spec_build_pre`, safe no-op on EL10+ or when `gcc-toolset-14` is absent).
   - Skips `%post`/`%postun ldconfig` intentionally because `/opt/lib/<name>/%{_lib}` uses `DT_RPATH`, not `/etc/ld.so.conf`.

### Complete C `TEMPLATE` Objects Catalog

| Object | Category | Purpose | Description |
| :--- | :--- | :--- | :--- |
| [`packaging_README_c.md`](./packaging_README_c.md) | Documentation | Master C/C++ packaging guide | Documents `/opt/lib/<name>` isolation, `iso-common.inc`, `pkg-isostrip.sh`, `pkg-checkiso.sh`, `pkg-apxs.sh`, toggles, security audits, and end-to-end scenarios. |
| [`SPECS/pkg-c-isolation-template-xg.spec`](./SPECS/pkg-c-isolation-template-xg.spec) | Spec Template | Master isolated C/C++ RPM spec | Autotools-based isolated template supporting library (`-libs`/`-devel`) and consumer binary modes, dependent `/opt/lib` chaining, docs/static/tests/symlink toggles, and ELF audits. |
| [`SOURCES/bootstrap/install.sh`](./SOURCES/bootstrap/install.sh) | Host Bootstrap | One-time prerequisite installer | Installs `SOURCES/bootstrap/macros.cs-template` → `/etc/rpm/macros.cs-template`, removes stale `/etc/rpm/includes/macros-cs.inc`, and warns if `/etc/rpm/includes/*.inc` (e.g. `macros.perl-cs.inc`) still references it. |
| [`SOURCES/iso-common.inc`](./SOURCES/iso-common.inc) | RPM Macro Include | Core C/C++ isolation directives & macros | Loads `macros-cs.inc` + `%{xg_enable_dts}`, disables `brp-strip`, configures `QA_RPATHS=0x0002`, full `__os_install_post`, and EL10 exclusions, and provides `%iso_clean_buildroot`, `%iso_setup_env`, `%iso_strip_elf`, `%iso_check_elf`, and `%iso_test_ldpath`. |
| [`SOURCES/crypto-common.inc`](./SOURCES/crypto-common.inc) | RPM Macro Include | Opt-in multi-backend TLS selector | Active when `use_crypto 1`; selects `aws-lc` *(default)*, `openssl` (OS 3.5.x, emitting `>= 3.5` BR/Requires), or `openssl-cs` (`/opt/lib/openssl`, default `crypto_soname=41`, `crypto_pc=openssl41`, stem `crypto_soname_regex=lib(ssl|crypto)%{crypto_soname}`) and provides `%crypto_buildrequires` / `%crypto_requires`. |
| [`SOURCES/pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) | Install Helper | Libtool cleanup & ELF stripper | Removes `.la`/`.a` (both regular files and symlinks via `-type f -o -type l` in both `--libdir` and `--extra-dir`), preserves text wrapper scripts (`*-config`), sets `0755` on `.so*`, and runs `strip --strip-unneeded`. |
| [`SOURCES/pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) | Verification Script | Isolated ELF structure & `ldd` auditor | Verifies `DT_NEEDED`, `${srcbase}/`/`$ORIGIN` RPATH allowlist, self-RPATH (or `--preload-dir` without self-RPATH), SONAME matching, forbidden `DT_NEEDED`, and OS library leaks via `ldd` under `LC_ALL=C`. |
| [`SOURCES/pkg-apxs.sh`](./SOURCES/pkg-apxs.sh) | Build Wrapper | Scoped Apache `apxs` wrapper | Isolates `PKG_CONFIG_PATH` to system paths while querying `apxs` and forwards `/opt/lib` RPATH linker flags during `-c` module compiles. |
| [`SOURCES/pkg-lint.sh`](./SOURCES/pkg-lint.sh) | QA Validator | Pre-flight & obsolete-copy checker | Stage `[1/4]` validates `SOURCES/*.sh` + `SOURCES/bootstrap/*.sh`; Stage `[2/4]` verifies NO obsolete copies of TEMPLATE helpers (incl. `pkg-lint.sh` itself) exist in `TOPDIR/SOURCES` and checks `bootstrap/macros.cs-template` vs `/etc/rpm/macros.cs-template`; `[3d/4]` smoke-renders `pkg-c-isolation-template-xg.spec`. |

### New Isolated C/C++ RPM Implementation Flow (Sequence Diagram)

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant TPL as TEMPLATE/ (SPECS & SOURCES)
    participant TOPDIR as /usr/src/redhat/
    participant LINT as pkg-lint.sh
    participant RPM as rpmbuild Engine

    Dev->>TPL: Run SOURCES/bootstrap/install.sh (once per host) & copy template -> SPECS/<name>-cs-xg.spec
    Dev->>TOPDIR: Place upstream tarball & patches in SOURCES/ (helpers load via %{_xg_tpl_src}/)
    Dev->>TOPDIR: Configure is_library, use_iso_deps, use_crypto, libdepN/libpkgN, libsoname_regex, iso_forbidden_needed
    Dev->>LINT: pkg-lint.sh --topdir /usr/src/redhat SPECS/<name>-cs-xg.spec
    LINT-->>Dev: No obsolete copies, bootstrap macro OK, rpmspec -P & rpmlint PASS
    Dev->>RPM: rpmbuild -ba SPECS/<name>-cs-xg.spec
    RPM-->>Dev: Output <name>-cs, <name>-cs-libs, <name>-cs-devel RPMs
```

### Build, Stripping & ELF Verification Sequence Diagram

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant RPM as rpmbuild Engine
    participant IsoInc as iso-common.inc
    participant Compiler as configure/cmake + gcc/ld
    participant Strip as pkg-isostrip.sh
    participant Check as pkg-checkiso.sh
    participant Brp as __os_install_post

    Dev->>RPM: rpmbuild -ba SPECS/<name>-cs-xg.spec
    RPM->>IsoInc: Load macros-cs.inc + overrides + %__libsymlink_exclude_path
    RPM->>IsoInc: %build -> %iso_setup_env (PKG_CONFIG_PATH, ISO_*, -Wl,-rpath,--disable-new-dtags)
    IsoInc->>Compiler: Execute %configure/%cmake + %make_build/%cmake_build
    Compiler-->>RPM: Compiled ELF binaries & lib*.so*
    RPM->>IsoInc: %install -> %iso_clean_buildroot + %make_install
    IsoInc->>Strip: pkg-isostrip.sh --libdir ... --bindir ... [--remove-la] [--remove-a]
    Strip-->>RPM: Stripped ELFs, 0755 .so*, preserved *-config wrappers
    RPM->>IsoInc: %check -> %iso_check_elf
    IsoInc->>Check: pkg-checkiso.sh (readelf DT_NEEDED/RPATH + ldd)
    alt Forbidden SONAME, OS leak, or bad RPATH detected
        Check-->>RPM: Exit 1 (Build Aborted)
    end
    Check-->>RPM: OK per-ELF [NEEDED=...] [RPATH=...]
    RPM->>Brp: brp-compress + QA_RPATHS=0x0002 check-rpaths
    Brp-->>Dev: Packaged RPMs in RPMS/x86_64/
```

---

## 4. Performance and Scalability

### Parallel Compilation Pipeline

* `%make_build` (`make -j%{_smp_build_ncpus}`) and `%cmake_build` saturate all available build cores automatically.
* `--disable-dependency-tracking` in the default autotools `%configure` path eliminates redundant compiler dependency-file I/O during single-shot RPM builds.

### Subpackage Topology & Dual System Coexistence

| Mode | Generated Packages | Primary Contents | Installation Prefix |
| :--- | :--- | :--- | :--- |
| `is_library 1` | `<name>-cs` | Executables (`has_bins 1`), man pages (`has_mans 1`), `%license`/`%doc` | `/opt/lib/<name>` |
| `is_library 1` | `<name>-cs-libs` | Isolated versioned shared objects (`%{_libdir}/*.so.*`) | `/opt/lib/<name>/%{_lib}` |
| `is_library 1` | `<name>-cs-devel` | Headers (`%{_includedir}/*`), `*.so` symlinks, `pkgconfig/*.pc`, optional `*.a` | `/opt/lib/<name>` |
| `is_library 0` | `<name>-cs` (or `<name>`) | Consumer binary/service/module linking `/opt/lib` libs | `/opt/lib/<name>` or `/usr` |
| `with_docs 1` | `<name>-cs-doc` | `doc_pkg_files` (`noarch`) | `/opt/lib/<name>/share/doc` |

### Package Distribution Release Channels

Release channel naming follows `TEMPLATE` conventions:

```spec
%global __channel       xg
Release:        <release_num>%{?dist}.%{__channel}
```

Example outputs:
* `libevent-cs-libs-2.1.13-10.el9.xg.x86_64.rpm`
* `aws-lc-libs-5.18.0-10.el9.xg.x86_64.rpm`

### Compiler, Linker & Hardening Optimization Matrix

| Flag | Active When | Technical Purpose |
| :--- | :--- | :--- |
| `%{optflags}` | Always | Distro C/C++ optimization, `-fexceptions`, `_FORTIFY_SOURCE`, stack protector, and architecture tuning. |
| `-Wl,-z,relro -Wl,-z,now` | Always | Enables Full RELRO (read-only GOT after relocation) protecting function pointers against GOT overwrite attacks. |
| `-Wl,--disable-new-dtags` | Always | Forces immutable `DT_RPATH` instead of `DT_RUNPATH` (prevents `LD_LIBRARY_PATH` hijacking and ensures transitive lookups remain pinned to `/opt/lib`, `$ORIGIN`, `$JAVA_HOME`, or `$ORACLE_HOME`). |
| `-Wl,-rpath,%{_libdir}` | `is_library 1` | Self-RPATH allowing shared libraries and binaries within the same `/opt/lib/<name>` prefix to find sibling `.so` files. |
| `-Wl,-rpath,%{srcbase}/<dep>/%{_lib}` | `use_iso_deps 1` | Pins runtime lookup for every direct/transitive isolated dependency without `/etc/ld.so.conf`. |
| `-Wl,-rpath-link,%{srcbase}/<dep>/%{_lib}` | `use_iso_deps 1` | Guides GNU `ld` during build-time link resolution for indirect shared dependencies. |
| `-Wl,-Bsymbolic` | `use_bsymbolic 1` | Binds global references inside a shared object/module first (kept `0` by default for C++ RTTI/interposition; enabled on C proxies/modules like `nginx`). |
| `-Wl,-s` | `use_ldflags_strip 1` | Optional link-time symbol table stripping alongside `pkg-isostrip.sh`. |

### Archive & Debug Symbol Hygiene

* `%global _build_id_links none` and `%global debug_package %{nil}` suppress debuginfo/build-id collisions against system packages.
* `pkg-isostrip.sh` skips text scripts (`if readelf -h "$_f"`), keeping `*-config` scripts intact while stripping ELF `.so*` and binaries cleanly.

---

## 5. Dependencies

### Core Toolchain & Utilities

* **Compiler & Build**: `make`, `binutils`, `gcc`, `gcc-c++`, `autoconf`, `automake`, `libtool`, `pkgconfig` (or `cmake >= 3.0`).
* **Isolated Build Dependencies (`use_iso_deps 1`)**: `<libdep1>-cs-devel`, `<libdep2>-cs-devel`, etc. (plus matching `-libs%{?_isa}` runtime `Requires:` generated manually alongside ELF SONAME exclusion).

### Isolated `pkg-config`, Header & RPATH Aggregation

When `use_iso_deps 1`, `%iso_setup_env` expands every directory listed in `libdep1`, `libdep2`, `libdep3`, and `iso_extra_deps`:

1. Prepends `%{srcbase}/<dep>/%{_lib}/pkgconfig` to `PKG_CONFIG_PATH`.
2. Verifies every package listed in `libpkg1`, `libpkg2`, `libpkg3`, and `iso_extra_pkgs` exists via `pkg-config --exists` (failing early if any `-devel` package is missing).
3. Queries `ISO_CFLAGS`, `ISO_INCS` (`--cflags-only-I`), `ISO_LIBS` (`--libs-only-l`), and `ISO_LDPATH` (`--libs-only-L`), injecting them cleanly ahead of distro flags so isolated headers override system `/usr/include` headers.

> **Versioned `.pc` Name Tip**: If an upstream configure script hardcodes `pkg-config openssl` while your isolated crypto provider ships `aws-lc.pc` or `libssl.pc` under `/opt/lib/aws-lc/lib64/pkgconfig`, symlink `.iso_pkgconfig/openssl.pc` in `%build` and prepend `$(pwd)/.iso_pkgconfig:` to `PKG_CONFIG_PATH`.

### Apache `apxs` Isolation via `pkg-apxs.sh`

Apache modules linking `/opt/lib` libraries (`apr-cs`, `apr-util-cs`, `aws-lc`, `xmlsec1-cs`, `lasso-cs`, `cjose-cs`) must query httpd's build layout from system `/usr` while linking against `/opt/lib`:

* `./configure --with-apxs=%{_xg_tpl_src}/pkg-apxs.sh` (or `APXS=...`) invokes `pkg-apxs.sh`.
* `pkg-apxs.sh` scopes `PKG_CONFIG_PATH` to `/usr/lib64/pkgconfig:/usr/share/pkgconfig` (overridable via `APXS_SYS_PKGCONFIG`) so `/usr/bin/apxs` resolves `/usr/lib64/httpd/build/config_vars.mk` cleanly.
* Whenever `-c` is passed on the command line, `pkg-apxs.sh` extracts all `-Wl,-rpath,*`, `-Wl,-rpath-link,*`, and `-Wl,--disable-new-dtags` tokens from `LDFLAGS` and passes them as `-Wl,<tok>` arguments so `libtool`/`apxs` embeds `/opt/lib` RPATHs into the `.so` Apache module.

### Package Dependency Chart

```mermaid
flowchart LR
    subgraph DepLibs["Dependent Isolated Packages (/opt/lib)"]
        D1["libdep1-cs-devel / -libs\ne.g. aws-lc or openssl-cs"]
        D2["libdep2-cs-devel / -libs\ne.g. apr-cs or libevent-cs"]
    end

    subgraph EnvMacro["%iso_setup_env (iso-common.inc)"]
        PC["PKG_CONFIG_PATH\n-> ISO_CFLAGS / ISO_INCS / ISO_LIBS"]
        RP["Linker Flags\n-Wl,-rpath -Wl,-rpath-link\n-Wl,--disable-new-dtags"]
    end

    subgraph Target["Target C/C++ Package"]
        BUILD["gcc / g++ / ld\n(or apxs via pkg-apxs.sh)"]
        CHECK["pkg-checkiso.sh\n(Verify DT_NEEDED, RPATH & ldd)"]
    end

    D1 & D2 --> PC & RP --> BUILD --> CHECK
```

---

## 6. Security Architecture

### Cryptographic Library Isolation Without OS Contamination

A primary enterprise use case for this C isolation template is running **dual cryptographic domains** on the same host cleanly:
- **Edge Ingress (`nginx`, `httpd`, edge proxies, `libevent-cs`)**: Links isolated **`aws-lc`** (under `/opt/lib/aws-lc`) for high-throughput TLS, HTTP/3/QUIC, BoringSSL APIs, and independent CVE patching cadence.
- **Application Runtimes (`perl-cs`, `pythonXXX`, `php`, system SSH/DNF)**: Continue using OS OpenSSL `3.5.x` cleanly without symbol collisions or `LD_LIBRARY_PATH` hacks.

### Hardened Dynamic Linking (`RELRO`, `NOW`, `DT_RPATH`, `-Bsymbolic`)

- Every ELF produced via `%iso_setup_env` links with `-Wl,-z,relro -Wl,-z,now`, making GOT entries read-only prior to main execution.
- Optional `%global use_bsymbolic 1` adds `-Wl,-Bsymbolic` for C shared objects/modules (avoiding accidental symbol interposition between isolated libraries and host processes like Apache or Nginx).

### Zero Global Dynamic Linker Pollution (`/etc/ld.so.conf`)

Specs using [`iso-common.inc`](./SOURCES/iso-common.inc) **never** drop files in `/etc/ld.so.conf.d/` and **never** invoke `%ldconfig_scriptlets` in `%post`/`%postun`. OS tools (`dnf`, `sshd`, `sudo`) never see `/opt/lib/*` libraries unless a binary explicitly asks for them via `DT_RPATH`.

### Security Architecture Diagram

```mermaid
flowchart TD
    subgraph OS["System Domain (/usr)"]
        SYS["System Tools (dnf, sshd, systemd)"]
        OS_SSL["OS OpenSSL 3.5.x\n(/usr/lib64/libssl.so.3)"]
    end

    subgraph Edge["Isolated Edge Domain (/opt/lib)"]
        AWS["/opt/lib/aws-lc\n(libssl-awslc.so, libcrypto-awslc.so)"]
        LIB["/opt/lib/libevent\n(DT_RPATH=/opt/lib/aws-lc/lib64:/opt/lib/libevent/lib64)"]
        NGX["Edge Binary / Apache Module\n(NEEDED=aws-lc, RELRO/NOW, -Bsymbolic)"]
    end

    SYS --> OS_SSL
    NGX --> LIB --> AWS
    NGX -.->|"Forbidden by pkg-checkiso.sh\n(--forbidden libssl\\.so\\.[0-9]+)"| OS_SSL
```

---

## 7. Security Assessment

### Forbidden `DT_NEEDED` & OS SONAME Leak Auditing (`pkg-checkiso.sh`)

Every build with `with_iso_check 1` invokes [`pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) during `%check`. For each dynamic ELF (`readelf -l` matching `DYNAMIC`) inside `%{buildroot}`:

1. Rejects any `DT_NEEDED` matching `--forbidden "<regex>"` (e.g., catching accidental system OpenSSL `libssl.so.3` or `libcrypto.so.3` links).
2. Enumerates every shared library `DT_SONAME` under `${srcbase}/<dep>/${libsubdir}` for `--deps` and merges explicit stems from `--stems` (`iso_check_stems`), aborting if `ldd` resolves any matching library stem outside `${srcbase}/` or `--libdir` (`EXTRA_LIBDIR`).
3. Cross-checks each `DT_NEEDED` against actual isolated `DT_SONAME`s so mismatched ABI symlinks fail before packaging.

### Strict RPATH / RUNPATH Allowlist & Traversal Guards

Unless `--no-allow-rpath` is passed explicitly, `pkg-checkiso.sh` rejects:
- Empty RPATH segments (`::`, leading `:`, or trailing `:`).
- Directory traversal segments (`/..` or `/../`).
- Any RPATH entry not beginning with `${srcbase}/` (`/opt/lib/...`) or equal to `$ORIGIN` / `$ORIGIN/...` (preventing accidental `/usr/lib64` or buildroot `/home/...` RPATH leaks).

### Self-RPATH Verification & Hermetic `ldd` Resolution

- Resolves `ldd` with empty `LD_LIBRARY_PATH=""` `LD_PRELOAD=""` when `--libdir` is empty, or preloads only sibling libraries from `--libdir` while confirming the ELF already embeds `EXPECTED_SELF_RPATH` (`%{_libdir}`) or `$ORIGIN` in `DT_RPATH`/`DT_RUNPATH`.
- Fails immediately on any `=> not found` dependency.

### RPM Auto-Provides/Requires & EL10 Symlink Filter Hygiene

- `%global __provides_exclude_from ^%{srcprefix}/.*$` ensures isolated `.so` and `.pc` files never advertise system capabilities.
- `%global __requires_exclude` filters out isolated SONAMEs (`libsoname_regex`), internal `pkgconfig(<name>*)`, and EL10 empty `perl(:MODULE_COMPAT_)` artifacts.
- `%global __libsymlink_exclude_path` prevents EL10's `libsymlink.attr` from turning isolated `-devel` `.so` symlinks into unprovided runtime requirements.

---

## 8. Code Quality & Best Practices Review

1. **Shellcheck Verified Scripts**: [`pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh), [`pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh), and [`pkg-apxs.sh`](./SOURCES/pkg-apxs.sh) enforce `set -euo pipefail`, validate argument counts cleanly (`_require_arg`), and pass `shellcheck`.
2. **Continuous Template Hygiene & Validation ([`pkg-lint.sh`](./SOURCES/pkg-lint.sh))**: Stage `[1/4]` validates `TEMPLATE/SOURCES/*.sh`, `TEMPLATE/SOURCES/bootstrap/*.sh`, and `TOPDIR/SOURCES/*.sh`; Stage `[2/4]` asserts NO obsolete copies of TEMPLATE helpers (including `pkg-lint.sh` itself) remain in `/usr/src/redhat/SOURCES/` and checks `bootstrap/macros.cs-template` against `/etc/rpm/macros.cs-template`; `[3d/4]` smoke-tests `pkg-c-isolation-template-xg.spec` in both library mode (`is_library=1`) and dependent consumer binary mode (`is_library=0, use_iso_deps=1`).
3. **No Legacy `%ldconfig` or Host-Prefix Contamination**: Isolated packages omit `%post`/`%postun ldconfig`, keep `_prefix` confined to `%{srcprefix}`, and clean `%{buildroot}` safely via `%iso_clean_buildroot`.

---

## 9. Command Line Arguments & Configuration Toggles

### Isolation Base Macros (`/usr/src/packages/TEMPLATE/SOURCES/macros-cs.inc`)

Loaded automatically by `iso-common.inc`:

| Macro | Value | Role |
| :--- | :---: | :--- |
| `_suffix` | `-cs` | Subpackage/package suffix (`%{srcname}%{_suffix}`). |
| `srcbase` | `/opt/lib` | Base directory housing all isolated prefixes (`%{srcbase}/%{srcname}`). |
| `_prefix_sys` | `/usr` | Escape hatch for host tools (`%{_prefix_sys}/bin/python3`, `%{_prefix_sys}/bin/perl`) after `_prefix` is redefined. |
| `_prefix_local` | `/usr/local` | Destination root for optional convenience symlinks when `with_symlink 1`. |
| `with_symlink` | `0` | Disabled by default; set `%define with_symlink 1` to symlink `%{_bindir}/*` into `/usr/local/bin/`. |

### C Isolation Spec Toggles ([`pkg-c-isolation-template-xg.spec`](./SPECS/pkg-c-isolation-template-xg.spec) / [`iso-common.inc`](./SOURCES/iso-common.inc))

All defaults below use `%{!?var:...}` in `iso-common.inc` so specs override them cleanly:

| Toggle / Macro | Default | Description |
| :--- | :---: | :--- |
| `is_library` | `1` | `1` = emit `-libs` and `-devel` subpackages plus self-RPATH `-Wl,-rpath,%{_libdir}`; `0` = consumer binary/server only. |
| `has_bins` | `1` | `1` = package `%{_bindir}/*` (and create `/usr/local/bin/*` symlinks if `with_symlink 1`). |
| `has_mans` | `1` | `1` = package `%{_mandir}/man?/*`. |
| `use_iso_deps` | `0` | `1` = aggregate `libdep{1..3}`/`iso_extra_deps` `PKG_CONFIG_PATH`, `CPPFLAGS`/`LIBS`, `-Wl,-rpath`, and enforce dep audits in `%check`. |
| `use_crypto` | `0` | `1` = include `%{_xg_tpl_src}/crypto-common.inc` to select `crypto_lib` (`aws-lc` default, `openssl` OS 3.5.x with `>= 3.5` BR/Requires, or `openssl-cs` `/opt/lib/openssl` with `crypto_soname=41`, `crypto_pc=openssl41`, stem `crypto_soname_regex=lib(ssl|crypto)%{crypto_soname}`). Automatically merges `iso_extra_deps`, `iso_forbidden_needed`, `iso_check_stems`, and `__requires_exclude`, and emits `%crypto_buildrequires` / `%crypto_requires` (`-libs` only when `is_library 1`). |
| `use_bsymbolic` | `0` | `1` = prepend `-Wl,-Bsymbolic` to `LDFLAGS_OPTS` (opt-in; keep `0` for C++ RTTI/interposition). |
| `use_ldflags_strip` | `0` | `1` = prepend `-Wl,-s` to `LDFLAGS_OPTS` during linking. |
| `with_static` | `0` | `1` = retain and package `%{_libdir}/*.a` archives in `-devel`; `0` = `--disable-static` + `--remove-a`. |
| `iso_keep_la` | `0` | `0` = delete `*.la` libtool archives; `1` = keep `*.la` (e.g., `apr-cs`/`apr-util-cs`). |
| `with_docs` | `0` | `1` = install `doc_pkg_files` into `-doc` subpackage (`noarch`). |
| `with_iso_check` | `1` | `1` = run `%iso_check_elf` (`pkg-checkiso.sh`) in `%check`. |
| `with_tests` | `0` | `1` = run `%iso_test_ldpath` + `%make_build check` in `%check`. |
| `libdep{1..3}` / `libpkg{1..3}` | `%{nil}` | Isolated dep dir name under `%{srcbase}` and matching `pkg-config` module name. |
| `iso_extra_deps` / `iso_extra_pkgs` | `%{nil}` | Additional space-separated dep dirs and `pkg-config` package names beyond `libdep3`/`libpkg3`. |
| `iso_forbidden_needed` | `%{nil}` | Extended regex of prohibited `DT_NEEDED` entries passed to `pkg-checkiso.sh --forbidden`. |
| `iso_check_stems` | `%{nil}` | Space-separated SONAME stems passed to `pkg-checkiso.sh --stems` (for libraries whose `.so` basename differs from standard `lib<dep>`, e.g., `libssl libcrypto` for `aws-lc`). |
| `iso_check_libdir` | `%{buildroot}%{_libdir}` | Overrides `--libdir` passed to `pkg-checkiso.sh` (`%{nil}` for consumer specs with no packaged `%{_libdir}`). |
| `iso_preload_dir` | `%{nil}` | Passes `--preload-dir <dir>` to `pkg-checkiso.sh` to preload buildroot libs during trace **without** enforcing self-RPATH (used by split daemon/CLI + isolated-libs packages such as `freeradius`). |
| `iso_strip_extra_dirs` | *(unset)* | Extra `--extra-dir <path>` arguments appended to `pkg-isostrip.sh`. |

### Shared Lifecycle Macros Reference (`iso-common.inc`)

| Macro | Phase | Action |
| :--- | :---: | :--- |
| `%iso_clean_buildroot` | `%install` / `%clean` | Guards against unsafe paths (`""`, `/`, `/usr`, `/opt`, etc.) before `rm -rf %{buildroot}`. |
| `%iso_setup_env` | `%build` | Computes `PKG_CONFIG_PATH`, verifies `pkg-config --exists`, exports `CFLAGS`, `CXXFLAGS`, `CPPFLAGS`, `LIBS`, `LDFLAGS` (with `DT_RPATH`, `RELRO`, `NOW`, `--disable-new-dtags`), `CC`, and `CXX`. |
| `%iso_strip_elf` | `%install` | Invokes `%{_xg_tpl_src}/pkg-isostrip.sh` on `%{_libdir}`, `%{_bindir}`, `%{_sbindir}`, and `iso_strip_extra_dirs`. |
| `%iso_check_elf` | `%check` | Invokes `%{_xg_tpl_src}/pkg-checkiso.sh` verifying `DT_NEEDED`, `RPATH`, `SONAME`s, and `ldd`. |
| `%crypto_buildrequires` / `%crypto_requires` | Preamble | Active when `use_crypto 1` (`crypto-common.inc`); emits `openssl-devel >= 3.5` and `openssl-libs%{?_isa} >= 3.5` for OS `openssl`, or `%{crypto_pkg}-devel` and `%{crypto_pkg}-libs%{?_isa}` otherwise (overridable via `--define 'crypto_lib <aws-lc|openssl|openssl-cs>'`, `--define 'crypto_soname <N>'`, `--define 'crypto_pc <pc>'`). |
| `%{xg_enable_dts}` | Preamble | Shared `gcc-toolset-14` activation helper (defined in `macros-cs.inc`, called by `iso-common.inc`, `perl-common.inc`, and `php-common.inc`). Uses deferred `___build_pre` inside `__spec_build_pre` (no eager freezing at `%include` time); safe no-op on EL10+ or when `gcc-toolset-14` is absent. |
| `%iso_test_ldpath` | `%check` | Exports `LD_LIBRARY_PATH="$(pwd)/.libs:/opt/lib/..."` and `PKG_CONFIG_PATH` before upstream `make check`. |

### [`pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) Options

```text
pkg-isostrip.sh [--libdir <dir>] [--bindir <dir>] [--sbindir <dir>]
                [--extra-dir <dir>]... [--remove-la] [--remove-a]
```

* Deletes both regular files and symlinks (`-type f -o -type l`) matching `*.la` (`--remove-la`) and `*.a` (`--remove-a`) under **both** `--libdir` and `--extra-dir`.
* Sets `0755` on `*.so*` under `--libdir` and strips verified ELF binaries/shared objects via `readelf -h` + `strip --strip-unneeded`, leaving non-ELF shell/perl config wrappers untouched.

### [`pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) Options

```text
pkg-checkiso.sh --buildroot <dir> [--srcbase <dir>] [--libdir <dir>]
                [--preload-dir <dir>] [--libsubdir <name>] [--forbidden <ere>]
                [--deps "<dep1> <dep2> ..."] [--stems "<stem1> <stem2> ..."]
                [--no-allow-rpath]
```

* Scans every dynamic ELF inside `--buildroot`.
* Enforces `${srcbase}/` + `$ORIGIN` RPATH allowlist (unless `--no-allow-rpath`), forbids `::` and `..`, checks `--forbidden` regex against `DT_NEEDED`, verifies self-RPATH when resolving against `--libdir`, cross-checks `DT_NEEDED` against dep `DT_SONAME`s, and aborts on `=> not found` or system library leaks.

### [`pkg-apxs.sh`](./SOURCES/pkg-apxs.sh) Options

```text
./configure --with-apxs=%{_xg_tpl_src}/pkg-apxs.sh ...
```

* Uses `APXS_SYS_PKGCONFIG` (defaults to `/usr/lib64/pkgconfig:/usr/share/pkgconfig`) when executing `APXS_BIN` (`/usr/bin/apxs` or `/usr/sbin/apxs`).
* When `-c` is present in arguments, injects `-Wl,<flag>` for every `-Wl,-rpath,*`, `-Wl,-rpath-link,*`, and `-Wl,--disable-new-dtags` token present in `$LDFLAGS`.

### `pkg-lint.sh` Pre-Flight & `[3d/4]` C Isolation Smoke Checks

[`pkg-lint.sh`](./SOURCES/pkg-lint.sh) validates:
- Stage `[1/4]`: `bash -n`, `+x` mode, and `shellcheck` across `TEMPLATE/SOURCES/*.sh`, `TEMPLATE/SOURCES/bootstrap/*.sh` (including `install.sh`), and `TOPDIR/SOURCES/*.sh`.
- Stage `[2/4]`: Verifies NO obsolete copies of shared TEMPLATE helpers (including `pkg-lint.sh` itself) exist in `/usr/src/redhat/SOURCES/`, and verifies `TEMPLATE/SOURCES/bootstrap/macros.cs-template` matches `/etc/rpm/macros.cs-template` (plus `rpm --eval '%{_xg_tpl_src}'`).
- Stage `[3d/4]`: Smoke-renders `pkg-c-isolation-template-xg.spec` with `rpmspec -P` in both `is_library=1` and `is_library=0, use_iso_deps=1` configurations.

### Template Architecture Tree & Operational Roles

```text
/usr/src/packages/TEMPLATE/
├── packaging_README_c.md                  # Master C/C++ isolation & native build manual
├── packaging_README_go-rust.md            # Static Rust/Go + C isolation overview
├── SPECS/
│   └── pkg-c-isolation-template-xg.spec   # Master RPM template for isolated /opt/lib C/C++ specs
└── SOURCES/
    ├── bootstrap/
    │   ├── install.sh                     # One-time host installer (-> /etc/rpm/macros.cs-template)
    │   └── macros.cs-template             # Defines %{_xg_tpl_root}, %{_xg_tpl_src}, %{_xg_tpl_spec}
    ├── macros-cs.inc                      # Isolation defaults, iso_ld_hardening & %xg_enable_dts
    ├── iso-common.inc                     # Core /opt/lib directives, toggles & %iso_* macros
    ├── crypto-common.inc                  # Multi-backend crypto selector (aws-lc / openssl / openssl-cs)
    ├── pkg-isostrip.sh                    # Install-time .la/.a cleanup (files+symlinks) & ELF strip script
    ├── pkg-checkiso.sh                    # Check-time NEEDED/RPATH/SONAME/ldd verifier
    ├── pkg-apxs.sh                        # Scoped /usr/bin/apxs wrapper for httpd modules
    └── pkg-lint.sh                        # Obsolete-copy check, bootstrap check, shellcheck & rpmspec validator
```

---

## 10. Step-by-Step Packaging & Deployment Examples

### Scenario A: Packaging an Isolated Foundation Library (`aws-lc` / Autotools)

Foundation libraries with no isolated dependencies (`use_iso_deps 0`, `is_library 1`) serve as the bottom of the `/opt/lib` stack:

1. **Copy Template (helpers load directly via `%{_xg_tpl_src}/` after running `bootstrap/install.sh` once per host)**:
   ```bash
   cp /usr/src/packages/TEMPLATE/SPECS/pkg-c-isolation-template-xg.spec /usr/src/redhat/SPECS/aws-lc-xg.spec
   ```
2. **Set Foundation Library Directives**:
   ```spec
   %include %{_xg_tpl_src}/iso-common.inc

   %global is_library 1
   %global use_iso_deps 0
   %define srcname aws-lc
   %define srcprefix %{srcbase}/%{srcname}
   %define _prefix %{srcprefix}

   Name:   %{srcname}
   ...
   %global iso_forbidden_needed libssl\.so\.[0-9]+|libcrypto\.so\.[0-9]+
   %global iso_check_stems libssl libcrypto
   ```
   *(Note: `aws-lc-xg.spec` explicitly overrides `Name: %{srcname}` rather than the template default `%{srcname}%{_suffix}`. For CMake builds such as `aws-lc`, pass `-DCMAKE_INSTALL_LIBDIR=%{_lib}`, `-DCMAKE_SHARED_LINKER_FLAGS="-Wl,-rpath,%{_libdir} ..."`, run `%cmake` / `%cmake_build` / `%cmake_install`, and invoke `%iso_strip_elf` + `%iso_check_elf` directly.)*
3. **Build & Inspect**:
   ```bash
   rpmbuild -ba /usr/src/redhat/SPECS/aws-lc-xg.spec
   ```
   Outputs `aws-lc`, `aws-lc-libs`, and `aws-lc-devel` under `/opt/lib/aws-lc` with verified zero dependency on OS `libssl.so.3` / `libcrypto.so.3`.

---

### Scenario B: Packaging an Isolated Library Linking Another Isolated Library (`libevent-cs`)

When an isolated library depends on another isolated library under `/opt/lib` (e.g., `libevent-cs` linking `aws-lc` or `openssl-cs`):

1. **Configure Library & Isolated Dependency Toggles**:
   ```spec
   %include %{_xg_tpl_src}/iso-common.inc

   %global is_library      1
   %global has_bins        0
   %global has_mans        0
   %global use_iso_deps    1
   %global with_iso_check  1

   %global srcname         libevent
   %global srcprefix       %{srcbase}/%{srcname}
   %define _prefix         %{srcprefix}

   %global __provides_exclude_from ^%{srcprefix}/.*$
   %global libsoname_regex libevent.*\\.so.*|libssl.*\\.so.*|libcrypto.*\\.so.*
   %global __requires_exclude ^(%{libsoname_regex}|pkgconfig\\(%{srcname}.*\\)|perl\\(:MODULE_COMPAT_.*)$

   %global libdep1         aws-lc
   %global libpkg1         libssl
   %global iso_forbidden_needed libssl\\.so\\.[0-9]+|libcrypto\\.so\\.[0-9]+
   %global iso_check_stems libssl libcrypto
   ```
   *(Remember any host helper defined after `%define _prefix %{srcprefix}`, such as `%{__python3}`, must use `%{_prefix_sys}/bin/...`.)*
2. **Validate & Build**:
   ```bash
   /usr/src/packages/TEMPLATE/SOURCES/pkg-lint.sh --topdir /usr/src/redhat /usr/src/redhat/SPECS/libevent-cs-xg.spec
   rpmbuild -ba /usr/src/redhat/SPECS/libevent-cs-xg.spec
   ```
3. **Sample `%check` Verification Output (`pkg-checkiso.sh`)**:
   ```text
   ==> Verifying ELF isolation (readelf NEEDED/RPATH + ldd)...
       OK: /opt/lib/libevent/lib64/libevent-2.1.so.7.0.2 [NEEDED=libc.so.6] [RPATH=/opt/lib/aws-lc/lib64:/opt/lib/libevent/lib64]
       OK: /opt/lib/libevent/lib64/libevent_openssl-2.1.so.7.0.2 [NEEDED=libssl-awslc.so.1 libcrypto-awslc.so.1 libc.so.6] [RPATH=/opt/lib/aws-lc/lib64:/opt/lib/libevent/lib64]
   ```

---

### Scenario C: Packaging a Consumer Server Linking Isolated `/opt/lib` Libraries (`nginx` / System Prefix)

System-prefix servers and tools (`_prefix = /usr`, e.g., `nginx-xg.spec` or consumer binaries under `/opt/lib`) can link isolated `/opt/lib` libraries cleanly while retaining OS packages for system runtime paths:

```spec
%include %{_xg_tpl_src}/iso-common.inc

%global is_library      0
%global has_bins        1
%global use_iso_deps    1
%global use_bsymbolic   1
%global iso_check_libdir %{nil}
%global libdep1         aws-lc
%global libpkg1         libssl
%global iso_forbidden_needed libssl\\.so\\.[0-9]+|libcrypto\\.so\\.[0-9]+
%global iso_check_stems libssl libcrypto
```

* Because `is_library 0` and `iso_check_libdir %{nil}`, `%iso_setup_env` omits self-RPATH and sets `PKG_CONFIG_PATH`, `-Wl,-rpath,/opt/lib/aws-lc/lib64`, and `-Wl,-Bsymbolic`, while `%iso_check_elf` runs `ldd` with `LD_LIBRARY_PATH=""` to confirm `/usr/sbin/nginx` (and any dynamic modules) resolves `/opt/lib/aws-lc/lib64` strictly from its embedded `DT_RPATH`.
* Exclude isolated SONAMEs via `%global libsoname_regex ...` and `%global __requires_exclude` (mirroring `iso-common.inc` consumers).

---

### Scenario D: Packaging an Apache HTTP Module Against `/opt/lib` via `pkg-apxs.sh`

For external `mod_*` specs compiling `.so` modules into `/usr/lib64/httpd/modules` against isolated `/opt/lib` libraries (`aws-lc`, `apr-cs`, `xmlsec1-cs`, `cjose-cs`):

1. **Include Shared Helper Directly**:
   ```spec
   %include %{_xg_tpl_src}/iso-common.inc

   %global is_library       0
   %global use_iso_deps     1
   %global iso_check_libdir %{nil}
   %global libdep1          aws-lc
   %global libpkg1          libssl
   %global iso_forbidden_needed libssl\\.so\\.[0-9]+|libcrypto\\.so\\.[0-9]+
   %global iso_check_stems  libssl libcrypto
   ```
2. **Pass Scoped `apxs` in `%build` & Verify in `%check`**:
   ```spec
   %build
   %iso_setup_env
   ./configure --with-apxs=%{_xg_tpl_src}/pkg-apxs.sh
   %make_build

   %install
   %iso_clean_buildroot
   make DESTDIR=%{buildroot} install
   find %{buildroot}%{_libdir}/httpd/modules -type f -name '*.so' -exec strip --strip-unneeded {} +

   %check
   %iso_check_elf
   ```
   `pkg-apxs.sh` keeps `/usr/bin/apxs` anchored to `/usr/lib64/httpd/build/config_vars.mk` while forwarding `-Wl,-rpath,/opt/lib/aws-lc/lib64` and `-Wl,--disable-new-dtags` into the compiled `.so` module, which `%iso_check_elf` validates hermetically in `%check`.

---

### Deployment & Binary Structural Verification Guide

```bash
# 1. Install isolated library and consumer RPMs (RHEL 8/9/10+)
sudo dnf install -y \
  /usr/src/redhat/RPMS/x86_64/aws-lc-libs-*.rpm \
  /usr/src/redhat/RPMS/x86_64/libevent-cs-libs-*.rpm

# 2. Verify NO global /etc/ld.so.conf.d entries were installed
rpm -ql libevent-cs-libs | grep -E 'ld\.so\.conf' || echo "Clean: isolated via DT_RPATH only"

# 3. Inspect DT_NEEDED, DT_RPATH (not RUNPATH), and zero OS libssl leaks
readelf -d /opt/lib/libevent/lib64/libevent_openssl-*.so.* | grep -E 'NEEDED|RPATH|RUNPATH'
# Expected:
#  (NEEDED) Shared library: [libssl-awslc.so.1]
#  (NEEDED) Shared library: [libcrypto-awslc.so.1]
#  (RPATH)  Library rpath: [/opt/lib/aws-lc/lib64:/opt/lib/libevent/lib64]

# 4. Verify hermetic resolution without LD_LIBRARY_PATH
LD_LIBRARY_PATH="" ldd /opt/lib/libevent/lib64/libevent_openssl-*.so.*
```
