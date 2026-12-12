# OpenSSL Unified Build Utility (`openssl_build.sh` `v1.2.0xg`) - Technical Documentation

## 1. Application Overview and Objectives

The `openssl_build.sh` script is a sophisticated Bash-based automation tool designed to orchestrate the compilation, installation, and post-build optimization of OpenSSL. It addresses the challenge of maintaining consistent OpenSSL builds across disparate environments—namely standalone developer workspaces and automated RPM packaging pipelines.

### Core Objectives:
- **Environment Parity**: Ensuring identical build parameters (ciphers, security flags, optimizations) regardless of the deployment method.
- **Side-by-Side Versioning**: Facilitating the installation of specific OpenSSL versions into isolated prefixes (e.g., `/opt/lib/openssl`) without conflicting with the system-provided OpenSSL libraries.
- **Security Hardening**: Enforcing modern security standards through specialized compiler directives and post-build binary metadata modification.
- **Modular RPM Integration**: Supporting decoupled Build and Install phases to comply with advanced RPM packaging standards.

---

## 2. Architecture and Design Choices

### 2.1 Mode-Based Logic Partitioning
The script employs a three-mode architecture (`ARCHIVE`, `RPM`, and `ALL`) to cleanly separate standalone and RPM pipeline responsibilities:

- **ARCHIVE Mode**: Operates as a standalone "Full Lifecycle" manager (requires user `builder`). It downloads the upstream tarball and `cacert.pem`, logs output to `/opt/done`, compiles, stages into `${SOURCES_BASE}/openssl-<version>/build`, patches ELF metadata, and creates a `.tar.xz` distribution archive.
- **RPM Mode**: Operates inside an RPM `.spec` build pipeline (`--action=build` or `--action=install`). It delegates source retrieval and logging to `rpmbuild`, inherits host/spec flags (`RPM_OPT_FLAGS`, `RPM_LD_FLAGS` / `LDFLAGS`), installs strictly into `RPM_BUILD_ROOT`, and performs SONAME/`DT_RPATH` patching and layout normalization.
- **ALL Mode**: Hybrid mode invoked inside an RPM `.spec` pipeline (`--action=build` / `--action=install`). It executes the RPM phased build/install, additionally generates the standalone `.tar.xz` archive in `/opt/done` during `--action=install`, and then removes `${RPM_BUILD_ROOT}/etc` so the final RPM payload matches `RPM` mode.

### 2.2 Link-Time SONAME Baking & Post-Install Binary Orchestration
Standard OpenSSL builds often fall short when multiple versions are installed side-by-side on a single host. To isolate versions without corrupting signed FIPS artifacts or ELF symbol versioning:
- **Link-Time SONAME Injection**: Before compilation, `sed` rewrites `-Wl,-soname=libcrypto.so.<base>` / `-Wl,-soname=libssl.so.<base>` in the generated `Makefile` to `libcrypto<tag>.so` / `libssl<tag>.so` (e.g., `libssl41.so`), and creates matching build-root symlinks after `build_libs_nodep`. Both `DT_SONAME` and ELF `VERDEF` base versions match natively at link time.
- **Linker Redirection**: Uses `sed` to rename and rewrite `.pc` (`pkg-config`) files (e.g., `libcrypto41.pc`, `libssl41.pc`, `openssl41.pc`) so downstream applications link against the version-tagged names.
- **Metadata Patching**: Uses `patchelf --force-rpath --set-rpath` and `--set-soname` / `--replace-needed` on libraries, `bin/openssl`, and non-FIPS modules (`ossl-modules`, plus `engines-<base>` on 3.x) so binaries resolve dependencies strictly inside `${OPENSSL_BASE}/${LIBDIR}` via `DT_RPATH`. `fips.so` is intentionally skipped by `patchelf` so its embedded `fipsmodule.cnf` HMAC remains intact.

---

## 3. Data Flow and Control Logic

### 3.1 Operational Sequence
The script follows a deterministic execution pipeline orchestrated by a `main` function.

```mermaid
graph TD
    Start([Invoke Script]) --> PArgs[parse_args]
    PArgs --> VCheck["validate_input: Version & mode/action checks"]
    VCheck --> PreCheck["check_prerequisites: Verify toolchain binaries"]
    PreCheck --> EnvSetup["setup_build_env -> resolve_arch_config"]

    subgraph "Mode Selection Branch"
    EnvSetup -- ARCHIVE --> AM["ARCHIVE: Require builder, set /opt/done paths"]
    AM --> Prep["prepare_sources: wget source/cacert & unpack"]
    Prep --> Build["compile_source: Configure, SONAME sed, make"]

    EnvSetup -- "RPM / ALL" --> RM["RPM/ALL: Validate RPM_BUILD_ROOT & OPENSSL_BASE"]
    RM -- "--action=build" --> Build
    RM -- "--action=install" --> Install["install_to_staging: install_sw/ssldirs/man/fips"]

    Build -- ARCHIVE --> Install
    end

    subgraph "Post-Build Normalization & Patching"
    Install --> Patch[apply_post_install]
    Patch --> PatchLibs["pkgconfig, SONAME, DT_RPATH & Symlinks"]
    PatchLibs --> PatchBin["Patch openssl binary & non-FIPS modules"]
    PatchBin --> CACert["install_cacert: cert.pem & ca-bundle.crt"]
    end

    CACert -- "ARCHIVE / ALL" --> Pack["packaging: Create .tar.xz archive"]
    CACert -- RPM --> Exit([Exit Successful])
    Pack -- "ALL only" --> CleanEtc["Remove staging etc dir"]
    Pack -- ARCHIVE --> Exit
    CleanEtc --> Exit
```


---

## 4. OpenSSL Configuration Directives

The script utilizes a comprehensive set of directives passed to the OpenSSL `Configure` script. These are selected for a balance of security, performance, and feature richness.

| Directive | Type | Technical Purpose |
| :--- | :--- | :--- |
| `--prefix` / `--libdir` / `--openssldir` | Path | Sets the isolated prefix, library subdir (`LIBDIR`, default `lib64`), and runtime PKI config/cert directory (`${OPENSSL_BASE}/pki/tls`). |
| `-Wl,-Bsymbolic` | Linker | Standalone `ARCHIVE` default (or inherited via `RPM_LD_FLAGS` / `LDFLAGS` from `%iso_setup_env`). Prevents symbol preemption and improves lookup performance. |
| `-Wl,-z,relro -Wl,-z,now` | Security | Enables Full RELRO to protect GOT entries. Passed in standalone `ARCHIVE` mode or inherited from spec flags. |
| `-Wl,-s` | Linker | Standalone `ARCHIVE` default (or inherited via `RPM_LD_FLAGS` / `LDFLAGS`). Performs atomic link-time stripping to preserve `.gnu.version` integrity. |
| `-Wl,-rpath,... -Wl,--disable-new-dtags` | Linker | Embeds `DT_RPATH` pointing to `${OPENSSL_BASE}/${LIBDIR}` at link time (ensuring un-patched `fips.so` retains isolated `DT_RPATH`). Automatically appended if absent from inherited linker flags. |
| `zlib` | Feature | Enables compression support using system `zlib-devel` headers. |
| `enable-ktls` | Performance | Enables **Kernel TLS Support** by default in `SSL_FLAGS`. |
| `enable-fips` | Security | Enabled when `WITH_FIPS=1` (default) to build and install the upstream FIPS provider (`ossl-modules/fips.so`). |
| `enable-rfc3779` / `enable-sslkeylog` | Protocol | Adds X.509 IP/AS extensions (`rfc3779`) and key-logging hook support (`sslkeylog`). |
| `no-mdc2 no-ec2m no-sm2 no-sm3 no-sm4` | Security | Disables legacy/unneeded curves and ShangMi algorithms cleanly. |
| `-DOPENSSL_PEDANTIC_ZEROIZATION` | Security | Enforces strict, audited memory zeroization for sensitive key material. |
| `enable-ec_nistp_64_gcc_128` | Optimization | Enabled automatically in `SSL_FLAGS` on `linux-x86_64`, `linux-aarch64`, and `linux-ppc64le`. |
| `enable-buildtest-c++` | Validation | Enabled automatically when `g++` is present in `PATH`. |
| `shared` | Build | Compiles shared libraries (`.so`) alongside static archives (static `.a` files are subsequently removed in staging). |
| `no-tests` | Optimization | Passed when `WITH_TESTS!=1` (default `0`) to skip test compilation during `%build`/standalone builds. |
| `HASHBANGPERL` | Build Env | Exported (default `/usr/bin/perl`) so installed Perl utilities carry clean interpreter shebangs instead of `env`/build-host paths. |

> **DT_RPATH vs. LD_SO_CONF TECHNICAL NOTE**: 
> `openssl_build.sh` uses `patchelf --force-rpath --set-rpath "${OPENSSL_BASE}/${LIBDIR}"` (plus `-Wl,--disable-new-dtags` at link time) so ELF artifacts carry `DT_RPATH` rather than `DT_RUNPATH`.
> 
> For **RPM mode**, system-level registration via `/etc/ld.so.conf.d/` is omitted to preserve isolation. In **ARCHIVE** and **ALL** modes, `etc/ld.so.conf.d/openssl${OPENSSL_TAG}.conf` is written for the `.tar.xz` bundle; in **ALL** mode, `${RPM_BUILD_ROOT}/etc` is deleted right after tarball creation so the RPM payload matches **RPM** mode identically.


---

## 5. Environment & Dependencies

### 5.1 Build-Time Requirements
- **Bash 4.0+**: Essential for arrays, `[[ ]]` tests, and `nounset` safety.
- **patchelf**: Required for modifying ELF metadata (`DT_RPATH` via `--force-rpath`, `DT_SONAME`, `DT_NEEDED`).
- **Toolchain**: `gcc`, `make`, `perl`, `binutils` (`readelf`), `tar`, `sed`, `gzip`, `zlib-devel` (optional `g++` enables `enable-buildtest-c++`).
- **wget**: Required in `ARCHIVE` mode (source/CA download); optional in `RPM`/`ALL` modes when `UPDATE_CACERT=1`.
- **rpm / rpm-build**: Used for `%{_sourcedir}` fallback and integrated RPM spec builds.

### 5.2 Environment Variables

| Variable | Modes | Default / Behavior |
| :--- | :--- | :--- |
| `RPM_BUILD_ROOT` | `RPM`, `ALL` | **Required.** Staging root passed by `rpmbuild`. |
| `OPENSSL_BASE` | `RPM`, `ALL`, `ARCHIVE` | **Required** in `RPM`/`ALL` specs (defaults to `${DEFAULT_TARGET_BASE}/openssl`, `/opt/lib/openssl`, in `ARCHIVE` or `ALL` fallback). |
| `TARGET_CPU` / `TARGET_OS` | All | Optional CPU (`uname -m`) and OS (`linux`) used by `resolve_arch_config()` to derive `SSL_ARCH` and archive names. |
| `SSL_ARCH` / `SSL_FLAGS` | All | Optional overrides; auto-derived from `TARGET_CPU`/`TARGET_OS` when unset (e.g., `linux-x86_64`, `enable-ec_nistp_64_gcc_128 enable-ktls`). |
| `LIBDIR` | All | Library directory relative to prefix (default `lib64`). |
| `SOURCES_BASE` | All | Source/CA bundle directory (auto-resolved via `/usr/src/redhat/SOURCES` or `rpm --eval '%{_sourcedir}'` when unset). |
| `RPM_OPT_FLAGS` / `RPM_LD_FLAGS` | `RPM`, `ALL` | Spec compiler/linker flags (`RPM_LD_FLAGS` falls back to `LDFLAGS`; isolated `-Wl,-rpath` + `--disable-new-dtags` are injected if absent). |
| `WITH_FIPS` / `WITH_TESTS` | All | `1` / `0` defaults (`WITH_FIPS=1` builds/installs FIPS provider; `WITH_TESTS=1` omits `no-tests`). |
| `UPDATE_CACERT` / `CACERT_SRC_URL` | `RPM`, `ALL` | `UPDATE_CACERT=1` attempts a bounded `wget -qN` refresh from `CACERT_SRC_URL` (`https://curl.se/ca/cacert.pem`) with bundled fallback. |
| `HASHBANGPERL` | All | Exported Perl interpreter path (default `/usr/bin/perl`). |

---

## 6. Command Line Interface

| Flag | Argument | Description |
| :--- | :--- | :--- |
| `--version=` | `X.Y[.Z]` | The OpenSSL version to build (e.g., `4.1.1`). Patch version is optional. |
| `--build-mode=` | `ARCHIVE` \| `RPM` \| `ALL` | Determines lifecycle flow and environment expectations. |
| `--action=` | `build` \| `install` | (`RPM`/`ALL` modes only) Decouples compilation from staging and metadata patching. |
| `--purge` | N/A | (`ARCHIVE` mode only) Remove downloaded upstream source tarball after extraction. |
| `-h`, `--help` | N/A | Display usage message and exit. |

---

## 7. Implementation Deep-Dive: The Patching Sequence

After compilation (`./Configure`, `Makefile` `DT_SONAME` rewrite, and phased `make` targets) and staging (`install_sw`, `install_ssldirs`, `install_man_docs`, optional `install_fips`; skipping `install_html_docs`), `apply_post_install()` performs:

1. **Staging Context & Layout Normalization**: Enters `${BUILD_FOLDER}` (which stays absolute in all modes, including `${SOURCES_BASE}/${OPENSSL_INSTALL_BASE}/build` in `ARCHIVE`), drops `*.dist` configs, renames `man5/config.5` to `openssl.cnf.5`, compresses manpages while retargeting alias symlinks, deletes static `*.a` archives, moves `${TLSDIR}/misc/*` into `bin/`, creates `conf.d` and `pki/CA/{private(0700),certs,crl,newcerts}`, and injects + verifies `.include ${OPENSSL_BASE}/${TLSDIR}/conf.d` in `openssl.cnf`.
2. **Pkg-config Isolation**: Renames `.pc` files (`libcrypto41.pc`, `libssl41.pc`, `openssl41.pc`) and updates internal `Name`/`-l`/dependencies to the tagged SONAME.
3. **Library & Binary Metadata Patching**: Applies `patchelf --set-soname`, `--replace-needed`, and `--force-rpath --set-rpath "${OPENSSL_BASE}/${LIBDIR}"` to `libssl`/`libcrypto` and `bin/openssl`, then builds the `.so.<version>` -> `.so.<base>` -> `.so` symlink chain.
4. **Provider/Engine Patching (FIPS-Safe)**: Scans `ossl-modules` (and `engines-<base>` when present on 3.x) and applies `--replace-needed` + `--force-rpath --set-rpath`, explicitly **skipping `fips.so`** (`! -name "fips.so"`) so its HMAC in `fipsmodule.cnf` is not invalidated.
5. **CA Bundle Staging**: Calls `install_cacert()` to install `pki/tls/cert.pem` and symlink `pki/tls/certs/ca-bundle.crt`.

---

## 8. Usage Examples

### Standalone (ARCHIVE Mode)
```bash
# Must be run as 'builder' user. Defaults to /opt/lib/openssl for isolation.
/bin/bash openssl_build.sh --version=4.1.1 --build-mode=ARCHIVE --purge
```

### RPM Spec File Integration (RPM / ALL Mode)
Modern phased integration alongside `iso-common.inc` (matching the `openssl-cs-xg.spec` pattern):

```spec
%global somajor 41
%global srcprefix %{srcbase}/openssl
%define _prefix %{srcprefix}

%build
%iso_setup_env
export OPENSSL_BASE=%{srcprefix}
export LIBDIR=%{_lib}
export TARGET_CPU=%{_target_cpu}
export TARGET_OS=%{_os}
export SOURCES_BASE="$(dirname "%{SOURCE2}")"
export WITH_TESTS=%{with_tests}
export HASHBANGPERL=%{_prefix_sys}/bin/perl
export RPM_OPT_FLAGS="${CFLAGS} -Wa,--noexecstack -Wa,--generate-missing-build-notes=yes -DPURIFY"
export RPM_LD_FLAGS="${LDFLAGS}"
bash %{SOURCE1} --version=%{version} --build-mode=%{build_mode} --action=build

%install
%iso_clean_buildroot
export OPENSSL_BASE=%{srcprefix}
export LIBDIR=%{_lib}
export TARGET_CPU=%{_target_cpu}
export TARGET_OS=%{_os}
export SOURCES_BASE="$(dirname "%{SOURCE2}")"
export UPDATE_CACERT=%{update_cacert}
export WITH_TESTS=%{with_tests}
bash %{SOURCE1} --version=%{version} --build-mode=%{build_mode} --action=install
%iso_strip_elf
# Regenerate fipsmodule.cnf if %%iso_strip_elf strips fips.so afterward
```

### 8.2 Internal Dependency Resolution
To ensure smooth installation of isolated packages, the accompanying spec file filters auto-generated Provides and Requires:

- **Provides Exclusion**: `%global __provides_exclude_from ^%{srcprefix}/.*$` prevents RPM from advertising isolated libraries or pkg-config files as system-wide provides.
- **Requires Exclusion**: `%global libsoname_regex lib(ssl|crypto)%{somajor}\\.so.*` and `%global __requires_exclude ^(%{libsoname_regex}|pkgconfig\\((openssl|libssl|libcrypto).*\\)|perl\\(:MODULE_COMPAT_.*)$` prevent unresolved self-requires inside the isolated subpackages.

> **POST-BUILD STRIPPING vs. LINK-TIME STRIPPING TECHNICAL NOTE**:
> Manual stripping with `strip` or `objcopy` can misalign `.gnu.version` relative to custom `RPATH` / `-Wl,-Bsymbolic` headers and cause dynamic loader crashes. Passing **`-Wl,-s`** at link time creates stripped binaries cleanly without post-hoc ELF section re-indexing; when a spec also runs post-install stripping (`%iso_strip_elf`) on `fips.so`, `openssl fipsinstall` must regenerate `fipsmodule.cnf` afterward so the FIPS HMAC matches the final binary.

---

## 9. Implementation of CA-Bundle

### 9.1 Data Acquisition
In **ARCHIVE** mode, `prepare_sources()` downloads `cacert.pem` alongside the OpenSSL tarball into `SOURCES_BASE`. In **RPM** and **ALL** modes, the spec provides a bundled `cacert.pem` in `SOURCES_BASE`, and when `UPDATE_CACERT=1` (default) `install_cacert()` attempts a bounded refresh (`wget -qN --timeout=15 --tries=1` from `CACERT_SRC_URL`), validates non-empty PEM content (`-----BEGIN CERTIFICATE-----`), and falls back safely to the bundled copy in offline/air-gapped build environments.

### 9.2 Path Hierarchy & Symbolism
The bundle is installed into the isolated prefix to maintain strict environment decoupling:

| Component | Path | Description |
| :--- | :--- | :--- |
| **Primary Bundle** | `${OPENSSL_BASE}/${TLSDIR}/cert.pem` | The physical source file containing the trusted CA roots. |
| **Legacy Symlink** | `${OPENSSL_BASE}/${TLSDIR}/certs/ca-bundle.crt` | A relative symlink pointing to `../cert.pem` for compatibility with applications expecting a `.crt` extension. |

### 9.3 Technical Rationale
By default, OpenSSL looks for its configuration and certificates in the directory defined by `--openssldir` (mapped to `${OPENSSL_BASE}/${TLSDIR}` in this script). Without a manual bundle injection:
- The isolated `openssl` binary would fail to verify peer certificates unless the user manually passed `-CAfile`.
- Relying on the system-wide `/etc/pki/tls/cert.pem` would break the "Side-by-Side" isolation objective and potentially cause failures in minimal containers or environments with outdated root certificates.
