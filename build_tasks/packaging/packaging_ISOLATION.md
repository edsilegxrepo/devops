# `/opt/lib` Isolation Architecture & Reference Design

## Contents
- [1. Goals & Core Principles](#1-goals--core-principles)
- [2. Why This Design (EL8 Lessons Learned)](#2-why-this-design-el8-lessons-learned)
- [3. Architecture & Dependency Flow](#3-architecture--dependency-flow)
- [4. Abstracted Architectural Categories](#4-abstracted-architectural-categories)
  - [4.1 Package Placement Buckets](#41-package-placement-buckets)
  - [4.2 TLS / Crypto Backend Categories](#42-tls--crypto-backend-categories)
  - [4.3 CLI & Symlink Exposure Policy (`/usr/local/bin`)](#43-cli--symlink-exposure-policy-usrlocalbin)
  - [4.4 Data-Format & ABI Compatibility Boundaries](#44-data-format--abi-compatibility-boundaries)
- [5. Verified Current State (AlmaLinux 9.9 Host)](#5-verified-current-state-almalinux-99-host)
- [6. Build, Linking & Metadata Hygiene Contracts](#6-build-linking--metadata-hygiene-contracts)
  - [6.1 Runtime Resolution (`DT_RPATH`)](#61-runtime-resolution-dt_rpath)
  - [6.2 Single-Source-of-Truth `TEMPLATE` & Host Bootstrap](#62-single-source-of-truth-template--host-bootstrap)
  - [6.3 Transitive Metadata Hygiene (`.la`, `.pc`, `*-config`, `libtool`)](#63-transitive-metadata-hygiene-la-pc--config-libtool)
  - [6.4 Toolchain & Runtime Invariants (`gcc-toolset-14`, Python 3.13+, `pathfix3.13.py`)](#64-toolchain--runtime-invariants-gcc-toolset-14-python-313-pathfix313py)
  - [6.5 RPM Metadata & `%check` Isolation Guard (`pkg-checkiso.sh`)](#65-rpm-metadata--check-isolation-guard-pkg-checkisosh)
  - [6.6 `pip` Binary Module Isolation Design](#66-pip-binary-module-isolation-design)
- [7. Operational Considerations & Rebuild DAG](#7-operational-considerations--rebuild-dag)
- [8. Host Bootstrap, Rebuild Orchestration & Integrity Auditing](#8-host-bootstrap-rebuild-orchestration--integrity-auditing)
  - [8.1 `bootstrap/install.sh` (One-Time Host Setup)](#81-bootstrapinstallsh-one-time-host-setup)
  - [8.2 `bootstrap/rebuild-stack.sh` (Dependency-Ordered Rebuilds)](#82-bootstraprebuild-stacksh-dependency-ordered-rebuilds)
  - [8.3 `control/build_integrity_checks.py` (Fleet & Module Auditing)](#83-controlbuild_integrity_checkspy-fleet--module-auditing)
- [9. `aws-lc` Compatibility Watch-Outs & Escape Hatches](#9-aws-lc-compatibility-watch-outs--escape-hatches)
- [10. Open Items & Cleanup Backlog](#10-open-items--cleanup-backlog)
- [11. Related Helpers & Documentation](#11-related-helpers--documentation)

---

## 1. Goals & Core Principles

1. **Leave stock OS libraries stock** — never replace OS packages that share system SONAMEs (`openssl`, `openldap`, `libcurl`, `krb5`, `libssh`, `lmdb`, `platform-python`, `platform-python-pip`). System tools (`dnf`, `rpm`, `sudo`, `sssd`) must stay on the distribution ABI.
2. **All custom `.xg` packages consume the isolated `/opt/lib` C stack** — including custom runtimes (`perl`, `python`, `php`), CLI tools (`git`, `nghttp2`, `ngtcp2`), and proxies/`httpd` modules (`mod_perl`, `mod_php`, `mod_wsgi`), whether the package's own install prefix is `/usr` or `/opt/lib`.
3. **One cohesive default TLS stack (`aws-lc`), with explicit escape hatches** — keep `curl`, `openldap`, `libpq`, `krb5`, `php86`, etc. on `aws-lc`. Use **`gnutls-cs`** when an upstream strictly needs OpenSSL 3.0+ APIs missing in `aws-lc` and shares a process with `aws-lc` consumers (e.g., `libjwt` with `curl-cs`). Reserve **`openssl-cs` 4.1.1** for standalone stacks that do not mix in-process with `aws-lc`.
4. **Per-process TLS & ABI consistency** — every binary and dynamically loaded `.so` module inside a single process (especially `httpd` hosting `mod_perl`, `mod_php`, `mod_wsgi`, and `liboauth2_apache`) must link against the **same** OpenSSL/AWS-LC and OpenLDAP ABI (never mix `libcrypto-awslc.so.1`, `libcrypto41.so`, `libcrypto.so.3`, and `libcrypto.so.1.1`, or `libldap.so.2` and `libldap-2.4.so.2`).
5. **Dual-mode runtime prefixes only where side-by-side is required** — Perl 5.44.x is mandatory-isolated at `/opt/lib/perl5`. Python (`3.13+`) and PHP (`8.6`) support `--with isolated` (`/opt/lib/{python313,314,315,php86}`) and `--without isolated` (`/usr`), always linking against `/opt/lib` C libraries.
6. **Identical behavior across EL8, EL9, and EL10** — isolating shared C libraries, activating `gcc-toolset-14` via `%{xg_enable_dts}`, and requiring **Python 3.13+** across all EL targets removes OS-version drift and dead compatibility shims.
7. **Immutable `DT_RPATH` only — NEVER `DT_RUNPATH` or `ld.so.conf.d`** — all custom `.xg` dynamic ELFs link via immutable **`DT_RPATH`** (`-Wl,--disable-new-dtags`). **`DT_RUNPATH` is forbidden** because `LD_LIBRARY_PATH` overrides `DT_RUNPATH`, creating a library-injection / hijacking security risk (and breaking transitive resolution). **NEVER** add `/etc/ld.so.conf.d/` entries, global `LD_LIBRARY_PATH`, or shell wrapper stubs. The only external RPATH prefixes permitted alongside `/opt/lib/` and `$ORIGIN` are **`$JAVA_HOME`** and **`$ORACLE_HOME`** (still using immutable `DT_RPATH`, never `DT_RUNPATH` or `ld.so.conf.d`).

---

## 2. Why This Design (EL8 Lessons Learned)

Mixing upgraded `.xg` packages into `/usr` caused repeated EL8-only failures while EL9/EL10 passed:

| Symptom on EL8 | Root Cause | Architectural Fix |
| --- | --- | --- |
| `node-gyp` `SyntaxError` on `:=` (`unit-xg.spec`) | EL8 `%{__python3}` is Python 3.6.8 (PEP 572 `:=` requires 3.8+) | Strictly require **Python 3.13+** across all Python builds & TEMPLATE tooling |
| `pkg-pyverify.sh` buildroot leak in `.pyc` | EL8 RPM 4.14 `brp-python-bytecompile` checks `os.path.realpath(path).startswith(build_root)`, skipping all files when `rpmbuild` is a symlink | `pkg-pybuild.sh` runs `--no-compile` + explicit `compileall -q -f -s "$BUILDROOT" -o 0 -o 1` |
| `python313-pip` conflict with `python3-pip` | Leftover EL8-only `Provides`/`Obsoletes: platform-python-pip` | Drop legacy `platform-python-*` tags; keep all Python binaries strictly versioned |
| `php -m` / `pecl` abort: `munmap_chunk(): invalid pointer` | Upgraded OS `openldap-2.7.2` (`libldap.so.2`, OpenSSL 3.5) loaded alongside stock EL8 `libcurl-7.61.1` (`libldap-2.4.so.2`, OpenSSL 1.1) | Isolate both `openldap-cs` and `curl-cs` on `aws-lc` under `/opt/lib` |
| `curl.so` loading both `libcrypto.so.1.1` and `libcrypto.so.3` | Stock EL8 `libcurl-7.61.1` links OpenSSL 1.1 while upgraded `.xg` deps link OpenSSL 3 | Move entire C dependency graph onto `/opt/lib` + `DT_RPATH` |
| `liboauth2_apache.so` leaking OS `libcrypto.so.3` / `libldap.so.2` | `apr-util-cs` exported `-lldap -llber -lexpat` in `.la`, `.pc`, and `apu-1-config` | Clean transitive metadata in `apr-util-cs` + scoped `libtool -shared -Wl,--as-needed` |
| `libjwt 3.8.0` failing against `aws-lc` | Requires OpenSSL 3.0+ `EVP_PKEY_fromdata` / `OSSL_PARAM` APIs unavailable in `aws-lc` | Use **`gnutls-cs`** backend (avoids `openssl-cs`/`aws-lc` symbol collision with `curl-cs`) |

---

## 3. Architecture & Dependency Flow

```mermaid
flowchart TD
    subgraph OS["Base OS Prefix (/usr) — Stock Only"]
        OSLIBS["Stock EL8/9/10 libs\n(openssl, openldap, libcurl, krb5, libssh, lmdb 0.9, python3.6/3.9)"]
        OSTOOLS["OS tools\n(dnf, rpm, sudo, sssd, system python3/pip3)"]
        OSTOOLS --> OSLIBS
    end

    subgraph OPT["Custom .xg Dynamic Stack (All Link /opt/lib C Libs via DT_RPATH)"]
        subgraph TLS["3 Isolated Crypto Stacks (Never Mix OpenSSL ABIs In-Process)"]
            AWSLC["aws-lc (DEFAULT)\nlibcrypto-awslc.so.1 / libssl-awslc.so.1"]
            GNUTLS["gnutls-cs (ESCAPE HATCH)\nlibgnutls.so.30"]
            OSSLCS["openssl-cs 4.1.1 (STANDALONE OPT-IN)\nlibcrypto41.so / libssl41.so"]
        end

        subgraph CLIBS["Isolated C Libraries (189 is_library=1 specs, /opt/lib/<pkg>)"]
            BASE["expat, sqlite, libxml2, libxslt,\nzlib-ng, zstd, jansson, apr"]
            SAMBA["libtalloc -> libtevent -> libtdb\n+ lmdb 1.0.2 -> libldb"]
            AUTHLIB["krb5, cyrus-sasl, openldap"]
            NETDB["libssh2, curl, libpq, mariadb-connector-c,\napr-util, cjose, xmlsec1, lasso, liboauth2"]
            GNULIBS["gnupg2, gsasl, libjwt, libmicrohttpd, libsecret"]
        end

        subgraph RUNTIMES["Language Runtimes"]
            PERL["/opt/lib/perl5 (perl-cs 5.44.x, mandatory isolated)"]
            PY["Python 3.13+ (dual-mode)\n--without isolated: /usr\n--with isolated: /opt/lib/python313|314|315"]
            PHP["PHP 8.6 + 85 php86-cs* RPMs (dual-mode)\n--without isolated: /usr\n--with isolated: /opt/lib/php86"]
        end

        subgraph CONSUMERS["/usr Consumers & Split-Lib Daemons (66 is_library=0 specs)"]
            PROXIES["nginx, haproxy, keepalived, memcached, git,\ncreaterepo_c, mod_perl, unit, uwsgi"]
            SPLIT["freeradius (/usr daemon + /opt/lib/freeradius libs)"]
        end

        BASE --> AUTHLIB --> AWSLC
        BASE --> NETDB --> AWSLC
        NETDB --> AUTHLIB
        SAMBA --> BASE
        GNULIBS --> GNUTLS
        RUNTIMES --> CLIBS
        RUNTIMES --> AWSLC
        CONSUMERS --> CLIBS
    end

    subgraph STATIC["Static Multi-Target CLIs/Daemons (Go / Rust + Zig musl)"]
        MUSL["Zero dynamic deps (no PT_INTERP, no /opt/lib)"]
    end

    subgraph TPL["Single Source of Truth (/usr/src/packages/TEMPLATE)"]
        BOOT["/etc/rpm/macros.cs-template\n(via SOURCES/bootstrap/install.sh)"]
        HELP["SOURCES/*.inc + *.sh + *.py\n(referenced via %%{_xg_tpl_src})"]
    end

    TPL -.-> OPT
    TPL -.-> STATIC
```

---

## 4. Abstracted Architectural Categories

Every custom `.xg` package in this repository is classified along **four orthogonal axes**:

1. **Placement bucket** (where files live and how RPM tracks Provides/Requires)
2. **TLS/crypto backend** (which crypto SONAME family it links)
3. **CLI/symlink exposure** (whether binaries appear in `/usr/local/bin`)
4. **Data-format / ABI boundary** (whether it can coexist safely with OS data files or plugins)

### 4.1 Package Placement Buckets

> **Core rule (`1 spec = 1 .src.rpm`):**
> - **C/C++ shared libraries and core runtimes** → **mandatory isolated** under `/opt/lib/<pkg>` (`-cs` suffix, no `%bcond_with isolated`).
> - **Daemons and CLIs** → **replace OS paths** (`/usr`, `/etc`, systemd) while linking `/opt/lib` strictly via `DT_RPATH` (no `/etc/ld.so.conf.d`).
> - **Split daemons** → `/usr` + `/etc` for daemon/config/plugins, `/opt/lib/<pkg>/{lib64,include}` for `-cs-libs`/`-cs-devel`.
> - **Language ecosystems** → **dual-mode** for PHP and Python (build OS pass with `-ba --without isolated`, isolated pass with `-bb --with isolated`); **mandatory isolated** for Perl (`perl-cs`).

| # | Bucket | Install Prefix | Links `/opt/lib` via `DT_RPATH`? | RPM Guard / Metadata Rules | Spec Template / Count | Concrete Verified Examples |
| :-: | :--- | :--- | :-: | :--- | :--- | :--- |
| **1** | **Mandatory-isolated C/C++ shared library** | `/opt/lib/<pkg>` (`-cs`) | Yes (when consuming `-cs` deps) | `is_library 1`, `iso_check_libdir %{buildroot}%{_libdir}`, `__provides_exclude_from ^%{srcprefix}/.*$`, exclude own + dep SONAMEs in `__requires_exclude`, no `ldconfig` | `pkg-c-isolation-template-xg.spec` (`189` `is_library=1` specs) | `expat-cs`, `sqlite-cs`, `libxml2-cs`, `libxslt-cs`, `zlib-ng-cs`, `libzstd-cs`, `jansson-cs`, `cjose-cs`, `liboauth2-cs`, `libjwt-cs`, `libtalloc-cs`, `libtevent-cs`, `libtdb-cs`, `libldb-cs`, `lmdb-cs`, `gpgme-cs`, `poppler-cs`, `freetds-cs` |
| **2** | **Core isolated runtime / foundation lib** | `/opt/lib/<pkg>` (`-cs`) | Yes | Same as Bucket 1; never overwrites OS runtime/crypto/auth stack | `iso-common.inc` / `perl-common.inc` | `aws-lc`, `openssl-cs`, `gnutls-cs`, `krb5-cs`, `cyrus-sasl-cs`, `openldap-cs`, `curl-cs`, `apr-cs`, `apr-util-cs`, `libpq-cs`, `mariadb-connector-c-cs`, `perl-cs` (`5.44.0`) + `perl-cs-<Dist>` modules (`3` specs) |
| **3** | **Split daemon/CLI + isolated libs** | `/usr` + `/etc` (daemon/CLI/plugins); `/opt/lib/<pkg>/{lib64,include}` (`-cs-libs`/`-cs-devel`) | Yes (pure `DT_RPATH`, zero `ld.so.conf.d`) | `--libdir=%{srcbase}/<pkg>/%{_lib}`, `--includedir=%{srcbase}/<pkg>/include`, `iso_check_libdir %{nil}`, `iso_preload_dir %{buildroot}%{srcbase}/<pkg>/%{_lib}`, exclude private `.so` from `__provides_exclude_from` & `__requires_exclude`, drop `ldconfig` | `iso-common.inc` (`is_library 0`) | `freeradius` (`freeradius-xg.spec` — daemon/config in `/usr` & `/etc`, `freeradius-cs-libs`/`-devel` in `/opt/lib/freeradius`) |
| **4** | **Pure `/usr` consumer** | `/usr` | Yes (`use_iso_deps 1`) | `is_library 0`, `iso_check_libdir %{nil}`, no `__provides_exclude_from`; exclude **only** `-cs` dep SONAMEs in `__requires_exclude` | `iso-common.inc` (`18` `is_library 0` specs incl. split) | `nginx`, `haproxy`, `keepalived`, `memcached`, `git`, `ccache`, `createrepo_c`, `gnupg2`, `mutt`, `njs`, `pinentry`, `tomcat-native`, `unit`, `uwsgi`, `mod_perl` |
| **5** | **Dual-mode language ecosystem** | `/usr` (`--without isolated`) or `/opt/lib/<rt>` (`--with isolated`) | Yes (when linking `-cs` deps) | `%bcond_with isolated`; OS pass `-ba`, isolated pass `-bb`; remapped macros (`php_extdir`, `python3_sitearch`); Python strictly versioned (`3.13+`) | `pkg-php-template-xg.spec` (`52` specs, `85` `php86-cs*` RPMs); `pkg-python-template-xg.spec` | `php86` / `php86-cs`, `php-pecl-solr2` (`php-pecl-solr2` + `php86-cs-pecl-solr2`), `python313`–`315` (`python-cs-*`) |
| **6** | **Hybrid (ships `.so` + CLI)** | Chosen via Decision Test below | Yes | Matches whichever bucket (1 or 4) the decision test selects | Decision Test | `createrepo_c` → Bucket 4 (`/usr` consumer; nothing external links `libcreaterepo_c.so.1`); `gpgme-cs`, `poppler-cs`, `sqlite-cs`, `libxslt-cs` → Bucket 1 (`-cs` isolated) |
| **7** | **Static multi-target CLI / daemon** | `/usr/bin` (plus optional `.deb`, `.tar.xz`, Windows `.zip`) | No (static musl, zero `PT_INTERP`) | Verified via `pkg-verify.sh check` / `check-win` / `check-deb`; built via Zig musl | `pkg-go-template-xg.spec`, `pkg-rust-template-xg.spec` | Go pure/CGO+SQLite and Rust static musl utilities (e.g., `winrm-cli` in `STAGING`) |

#### Decision Test for Hybrid Packages (Bucket 6)
Ask one question: **“Does any OS package link this package’s `.so`, or need an older SONAME / ABI to coexist with it?”**
- **No** (only its own CLI or your `.xg` stack calls it) → **Bucket 4 (`/usr` consumer)** linking `-cs` deps via `DT_RPATH`. Keep `%ldconfig_scriptlets` on `-libs` and leave the package's own `.so` in normal RPM Provides/Requires (exclude **only** `-cs` deps). *Example:* `createrepo_c`.
- **Yes** (OS packages link it or a version/ABI mismatch exists) → **Bucket 1 (mandatory isolated `-cs`)** so its CLIs use its own `.so` via `DT_RPATH` and never collide with `/usr/lib64/*.so`. *Examples:* `gpgme-cs` (protects OS `gpgme` used by `dnf`/`rpm`), `poppler-cs` (built without X11/glib vs OS `poppler-glib`), `sqlite-cs` (`3.55.0` vs OS SQLite).

#### Split Daemon Pattern Deep-Dive (Bucket 3 — Reference: `freeradius-xg.spec`)
1. Isolate `--libdir=%{srcbase}/<pkg>/%{_lib}` and `--includedir=%{srcbase}/<pkg>/include` into `<pkg>-cs-libs` / `<pkg>-cs-devel` (zero `/etc` or `/usr` files).
2. Keep `%{_sbindir}`, `%{_bindir}`, `%{_sysconfdir}`, systemd units, `/var/log/*`, and daemon plugins in the OS-replacing `<pkg>` / `<pkg>-<mod>` subpackages.
3. Prepend `-Wl,-rpath,%{srcbase}/<pkg>/%{_lib}` to `LDFLAGS`, delete any `/etc/ld.so.conf.d/*.conf`, and omit `ldconfig`.
4. Contain RPM metadata: `__provides_exclude_from ^%{srcbase}/<pkg>/%{_lib}/.*$` and add private `.so` regex (e.g., `libfreeradius-.*\.so.*`) to `__requires_exclude`.
5. Verify with `%iso_check_elf` using `iso_check_libdir %{nil}` and `iso_preload_dir %{buildroot}%{srcbase}/<pkg>/%{_lib}`.
6. **Process-boundary caveat:** Isolating `.so` paths does **not** prevent in-process symbol collision. If `freeradius` (`libcrypto41.so`) loads `rlm_python3` or `rlm_perl` linked to OS OpenSSL (`libcrypto.so.3`), either keep those plugins unloaded, link them to the isolated runtime, or match the TLS stack.

---

### 4.2 TLS / Crypto Backend Categories

Every TLS-using package falls into **one** of four categories. Never mix OpenSSL-ABI-incompatible stacks (`aws-lc`, `openssl-cs`, OS OpenSSL) inside the same process.

| Category | SONAMEs | Selection Mechanism | Verified `/opt/lib` Residents | When to Use |
| :--- | :--- | :--- | :--- | :--- |
| **Default isolated (`aws-lc`)** | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Default in `crypto-common.inc` (`iso_default_crypto aws-lc`) | **Direct (28):** `aws-lc`, `cjose`, `curl`, `cyrus-sasl`, `freetds`, `hiredis`, `lasso`, `libarchive`, `libevent`, `libfido2`, `libgit2`, `libmemcached`, `libmongocrypt`, `libpq`, `librdkafka`, `libssh2`, `libwebsockets`, `libzip`, `mariadb-connector-c`, `mongo-c-driver`, `mosquitto`, `net-snmp`, `nghttp2`, `ngtcp2`, `njs`, `openldap`, `php86`, `uw-imap`. **Plugins:** `xmlsec1`, `apr-util`, `krb5`, `python3`. **Transitive:** `liboauth2` (via `cjose`/`curl`). | Standard choice for all web/auth/DB/HTTP stacks and `httpd`/`nginx`/`php86` modules. |
| **Non-OpenSSL escape hatch (`gnutls-cs`)** | `libgnutls.so.30` | Direct `BuildRequires: gnutls-cs-devel` + `use_iso_deps 1` | `gnutls`, `gnupg2`, `gsasl`, `libjwt`, `libmicrohttpd`, `libsecret` (`8` specs total incl. `/usr` consumers `gnupg2`, `mutt`, `glib2`). | When upstream requires OpenSSL 3.0+ APIs absent in `aws-lc` (e.g., `libjwt 3.8.0` needs `EVP_PKEY_fromdata`/`OSSL_PARAM`) **and** shares a process with `aws-lc` consumers (`curl-cs`). Zero OpenSSL/AWS-LC symbol collision! |
| **Standalone OpenSSL ABI (`openssl-cs` 4.1.1)** | `libcrypto41.so`, `libssl41.so` (`openssl41.pc`) | `crypto-common.inc` with `--define 'crypto_lib openssl-cs'` (`27` specs wired to support it) | `openssl`, `freeradius` (`libcrypto41.so`), `rpm-sequoia` (`libcrypto41.so`), `softhsm` (`libcrypto41.so`). | Standalone daemons/tools that genuinely need OpenSSL 3/4 APIs and do **not** load `aws-lc` consumers in-process. |
| **OS OpenSSL (`openssl`)** | `libcrypto.so.3` / `libssl.so.3` | `crypto-common.inc` with `--define 'crypto_lib openssl'` (`>= 3.5` BR/Requires) | None in `/opt/lib` (dedicated NSS driver `apr_crypto_nss-1.so` in `apr-util` uses `libssl3.so`). | Opt-in only on EL9+/EL10 OS-bound builds; **not** valid on EL8 (stock OpenSSL 1.1.1). |

---

### 4.3 CLI & Symlink Exposure Policy (`/usr/local/bin`)

Binaries inside `/opt/lib/<pkg>/bin/` keep their upstream names. Exposure into `/usr/local/bin/` follows **four explicit categories** (always plain symlinks, never shell wrapper stubs; systemd units, `httpd` configs, and shebangs always point straight to `/opt/lib/<pkg>/bin/...`):

| Category | Flag / Mechanism | Rule | Concrete Examples |
| :--- | :--- | :--- | :--- |
| **A. Core interpreters & OS crypto** | Manual / runtime spec | **Never** shadow bare `python`, `python3`, `pip`, `pip3`, `perl`, `php`, `curl`, `openssl`. Use **versioned** names only. | `/usr/local/bin/php86 -> /opt/lib/php86/bin/php` (target pattern: `python3.13`, `pip3.13`, `perl5.44`) |
| **B. Opt-in isolated CLIs** | `with_symlink 1` (`%iso_symlink_bins`, `29` specs) | Expose standalone utilities or intentionally preferred replacements in `/usr/local/bin` via symlink + `symlinks.files`. | `b3sum`, `botan3`, `certtool`, `certutil`, `fido2-*`, `gnutls-*`, `gpg*`, `gsasl`, `h2load`, `jwe-*`/`jwt-*`, `kinit`/`klist`/`kadmin`, `lemon`, `mosquitto_*`, `nghttp*`, `njs`, `p11-kit`, `qjs`, `rnp`, `secret-tool`, `softhsm2-*`, `sqldiff`, `sqlite3*`, `tdb*`, `tsql`, `xmlwf`, `xsltproc`, `xxh*sum` |
| **C. Shadow-unsafe / format-sensitive** | `with_symlink 0` (default in `macros-cs.inc`) | **Do not** expose in `/usr/local/bin` when DB formats are incompatible with OS tools or shadowing OS CLIs is undesirable. | `lmdb-cs` (`1.0.2` vs OS `0.9.36`), `libldb-cs` (`ldb-cs-tools`), `mariadb-connector-c-cs`, `liboauth2-cs`, `cyrus-sasl-cs`, `curl-cs` |
| **D. Isolated Perl module CLIs** | `perl_symlink_bins 1` (default in `perl-common.inc`) | Symlink CLI scripts from `/opt/lib/perl5/bin/` with shebang pinned to `#!/opt/lib/perl5/bin/perl` (disable via `--define 'perl_symlink_bins 0'`). | `/usr/local/bin/exiftool -> /opt/lib/perl5/bin/exiftool` |

#### When to Use vs. Not Use `/usr/local/bin` Symlinks

| Decision | Criteria | Examples |
| :--- | :--- | :--- |
| **Use a symlink (`with_symlink 1` or versioned)** | - Pure ergonomic CLI utility with **no** OS name collision, **or** an intentionally selected replacement whose on-disk format is backwards-compatible.<br>- Runtime entrypoint exposed strictly under a **versioned** name (`php86`, `python3.13`, `pip3.13`, `perl5.44`).<br>- Script shebang is pinned to the isolated interpreter (`pathfix3.13.py` for Python, `perl-common.inc` for Perl).<br>- Symlink target is a real binary/script in `/opt/lib/<pkg>/bin/<name>` (never a shell wrapper stub — preserves `argv[0]`, `sys.executable`, `pyvenv.cfg`, signals, and `ps`). | `b3sum`, `xxh*sum`, `jwt-*`/`jwe-*`, `xmlwf`, `sqlite3`, `sqldiff`, `lemon`, `tdb*`, `xsltproc`, `php86`, `exiftool` |
| **Do NOT symlink (`with_symlink 0`)** | - **Shadows core OS runtime/crypto/tooling** used by `dnf`, `rpm`, `sudo`, `sssd`, or `#!/usr/bin/env` scripts (`python`, `python3`, `pip`, `pip3`, `perl`, `php`, `curl`, `openssl`).<br>- **Incompatible on-disk DB/data format** vs OS tools (risk of corrupting or failing to read OS databases via `PATH`).<br>- **Library-internal / build-time helper** or daemon CLI only meant to be called by absolute `/opt/lib/<pkg>/bin/...` path.<br>- **Systemd units, `httpd` configs, cron jobs, and RPM `%build`/`%check`** (always invoke `/opt/lib/<pkg>/bin/...` directly — never depend on `/usr/local/bin` or `PATH`). | `lmdb-cs` (`1.0.2` vs OS `0.9.36`), `libldb-cs` (`ldb-cs-tools`), `mariadb-connector-c-cs`, `liboauth2-cs`, `cyrus-sasl-cs`, `curl-cs`, `openssl-cs`, `*-config` helpers |

---

### 4.4 Data-Format & ABI Compatibility Boundaries

Isolation covers more than shared library SONAMEs — on-disk database formats and OS tool expectations can break even when `DT_RPATH` is spotless:

- **LMDB 1.0.2 vs OS LMDB 0.9.36:** `lmdb-cs` ships `1.0.2` (on-disk DB format incompatible with OS `0.9.x`). It **must** stay `with_symlink 0` (along with `libldb-cs` / `ldb-cs-tools`), and `lmdb-cs` bundles a `0.9` dump helper (`mdb_dump-0.9`) for explicit conversion rather than silently opening OS LMDB files.
- **No `ld.so.conf.d`:** Even isolated libraries with distinct SONAMEs (`libcrypto-awslc.so.1`, `libcrypto41.so`) stay out of `/etc/ld.so.conf.d/` so OS `ldconfig` never indexes them.

---

## 5. Verified Current State (AlmaLinux 9.9 Host)

Live audit snapshot from `cs-main-vm110` (`AlmaLinux release 9.9`):

| Metric | Live Value |
| :--- | :--- |
| `/opt/lib` directories | **151** |
| Specs under `/usr/src/redhat/SPECS/` | **444** (**189** `is_library=1`, **66** `is_library=0`; remaining non-`iso_lib` specs include Python/PHP/app packages) |
| `rebuild-stack.sh` steps | **658** default (**1290** with `--all-python`) across **21 tiers** (`tier0`–`tier9`, `mongo*`, `apps`, `py-core`, `py-apps`, `php-core`, `post-php`, `php-l1`–`l4`) |
| `/etc/ld.so.conf.d/` entries for `/opt/lib` | **0** *(clean)* |
| `DT_RPATH` vs `DT_RUNPATH` tags in `/opt/lib` | **767 `DT_RPATH`** / **2 `DT_RUNPATH`** *(2 leaks to remediate — see Section 9)* |
| `php86-cs*` RPMs installed | **85** |
| `perl-cs` installed | `perl-cs-5.44.0-13.el9.xg` + module RPMs (`BSD-Resource`, `Image-ExifTool`, `Linux-Pid`) |
| `openssl-cs` installed | `openssl-cs-4.1.1-10.el9.xg` (`libcrypto41.so` / `libssl41.so`) |
| Recent core/stack upgrades verified | `aws-lc`, `gnutls-cs`, `lmdb-cs-1.0.2-10`, `libldb-cs-2.9.2-21`, `libjwt-cs-3.8.0-10`, `liboauth2-cs-2.4.2-10`, `mariadb-connector-c-cs-3.4.11-11` |

*(Non-runtime packaging tools also present in `/opt/lib`: `createrepo_c`, `libcomps`, `lintian`, `repoview`.)*

---

## 6. Build, Linking & Metadata Hygiene Contracts

### 6.1 Runtime Resolution (Immutable `DT_RPATH` — Never `DT_RUNPATH` or `ld.so.conf.d`)
- **NEVER use `/etc/ld.so.conf.d/`** for `/opt/lib`, `$JAVA_HOME`, or `$ORACLE_HOME`.
- **ALWAYS emit immutable `DT_RPATH`, NEVER `DT_RUNPATH`:**
  - `DT_RUNPATH` is overridable by `LD_LIBRARY_PATH` at runtime — a direct security exposure (library hijacking / ABI substitution) and non-transitive across secondary `.so` dependencies.
  - Passing `-Wl,--disable-new-dtags` forces immutable **`DT_RPATH`** (which takes precedence over `LD_LIBRARY_PATH` and applies transitively) under `systemd`, `cron`, `httpd`/`nginx`, RPM `%check`, and interactive shells.
- Standard link flags (from `%{iso_ld_hardening}` in `macros-cs.inc`, used by `%iso_setup_env` and `%py_setup_env`):
  ```bash
  -Wl,-rpath,/opt/lib/<dep>/lib64 \
  -Wl,-rpath-link,/opt/lib/<dep>/lib64 \
  -Wl,-z,relro -Wl,-z,now -Wl,--disable-new-dtags
  ```
- **Whitelisted RPATH prefixes:**
  - `/opt/lib/<dep>/lib64` (and `lib`) — all isolated `.xg` libraries.
  - `$ORIGIN` / `$ORIGIN/...` — sibling libraries inside the same installed tree.
  - **`$JAVA_HOME`** (e.g., `/u01/java/jdk110/...`) — JVM native libraries (`libjvm.so`, JNI).
  - **`$ORACLE_HOME`** (e.g., `/u01/oracle/oraclient21c/...`) — Oracle Instant Client (`libclntsh.so`, `oci8`, `pdo_oci`).
  - *(Both `$JAVA_HOME` and `$ORACLE_HOME` must still be embedded via immutable `DT_RPATH` with `-Wl,--disable-new-dtags` — never `DT_RUNPATH` and never via `/etc/ld.so.conf.d/`.)*

### 6.2 Single-Source-of-Truth `TEMPLATE` & Host Bootstrap
- Shared includes and helper scripts live **only** in `/usr/src/packages/TEMPLATE/SOURCES/` — **never** copied into `/usr/src/redhat/SOURCES/` (enforced by `pkg-lint.sh` Stage `[2/4]`, which fails if obsolete copies exist, including `pkg-lint.sh` itself).
- Run the one-time host bootstrap `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh` on every build host:
  - Installs `SOURCES/bootstrap/macros.cs-template` → `/etc/rpm/macros.cs-template` (defining `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, `%{_xg_tpl_spec}`).
  - Always removes stale `/etc/rpm/includes/macros-cs.inc` (`[ -L ] || [ -f ]`) and warns if any file in `/etc/rpm/includes/` (e.g., `macros.perl-cs.inc`) still references it.
- All specs load includes via `%include %{_xg_tpl_src}/<name>.inc` and invoke helpers via `%{_xg_tpl_src}/<helper>`.

### 6.3 Transitive Metadata Hygiene (`.la`, `.pc`, `*-config`, `libtool`)
Even when a library's own ELF is clean, stale build metadata can leak OS libraries into downstream consumers:
- **Shadowing `.pc` files:** `/opt/lib/aws-lc/lib64/pkgconfig/` ships `openssl.pc`, `libcrypto.pc`, and `libssl.pc` alongside `aws-lc.pc`, `libcrypto-awslc.pc`, and `libssl-awslc.pc`. Leaving that directory in `PKG_CONFIG_PATH` during an OS-OpenSSL build silently redirects `pkg-config openssl` to `aws-lc`.
- **Root-cause metadata cleanup (Case Study: `apr-util-cs 1.6.6-13`):** Downstream `liboauth2_apache.so` leaked OS `libcrypto.so.3`, `libldap.so.2`, `liblber.so.2`, and `libexpat.so.1` because `apr-util-cs` exposed them in build metadata. Fixed at the root by:
  1. Clearing `dependency_libs=''` in `libaprutil-1.la` (or removing `.la`/`.a` via `pkg-isostrip.sh --remove-la --remove-a`, which deletes both regular files and symlinks in **both** `--libdir` and `--extra-dir`).
  2. Stripping `-lldap`/`-llber` from `apr-util-1.pc` `Libs:` and replacing `Libs.private: -lexpat` with `Requires.private: expat`.
  3. Clearing `LDAP_LIBS=""` and `LIBS=""` in `apu-1-config`.
  4. Scoping `libtool` `archive_cmds` with `-shared -Wl,--as-needed` in consumers such as `liboauth2-xg.spec`.
- **Wrapper hygiene for `apxs`:** Use `%{_xg_tpl_src}/pkg-apxs.sh` so `/usr/bin/apxs` queries system `config_vars.mk` with scoped `PKG_CONFIG_PATH` while forwarding isolated `-Wl,-rpath*` flags during `-c` compile/link.

### 6.4 Toolchain & Runtime Invariants (`gcc-toolset-14`, Python 3.13+, `pathfix3.13.py`)
- **`gcc-toolset-14` parity (`%{xg_enable_dts}`):** Defined once in `macros-cs.inc` and invoked by `iso-common.inc`, `perl-common.inc`, and `php-common.inc`. Uses deferred `%%{___build_pre}` inside `__spec_build_pre` (never freezes `___build_pre` eagerly, never duplicates on re-include, tries POSIX `. /opt/rh/gcc-toolset-14/enable` before `scl_source`, safe no-op on EL10+ or when `gcc-toolset-14` is absent). Supports modern C++23 upstreams (e.g., `nghttp2-1.72.0`) on EL8/EL9.
- **Python 3.13+ mandate (EL8+ predictability):** All Python builds and TEMPLATE Python invocations (`python-common.inc`, `pkg-pydeps.py`, `pkg-pybuild.sh`, `pkg-pyverify.sh`, `pkg-make.sh`, `pkg-pymatrix.sh`) **strictly require Python 3.13+** and fail fast on `< 3.13`. Eliminates Python 3.6/3.9 shims, `tomli` fallbacks, and 12-byte `.pyc` header branches.
- **`pathfix3.13.py` shebang pinning:** Always use `/usr/bin/pathfix3.13.py -n -p -k -i <interpreter>` (exported as `%{__pathfix313}` in `python-common.inc`) instead of ad-hoc `sed` loops for Python shebang rewrites — atomic `os.replace`, mode/timestamp preservation, and flag preservation (`pkg-pybuild.sh` runs it with `-o 0 -t '*'` on bundled venv `bin/`).

### 6.5 RPM Metadata & `%check` Isolation Guard (`pkg-checkiso.sh`)
- Exclude `/opt/lib` `.so` files from RPM auto-Provides (`__provides_exclude_from`) and symlink checks (`__libsymlink_exclude_path`), and set `__perlcompat_exclude_path` to block empty EL10 `perl(:MODULE_COMPAT_)` Requires.
- Allow `QA_RPATHS=0x0002` for `%{srcbase}/*` while keeping other RPATH flags fatal.
- Run `%{_xg_tpl_src}/pkg-checkiso.sh` in `%check` instead of ad-hoc `ldd` loops:
  ```bash
  bash %{_xg_tpl_src}/pkg-checkiso.sh \
    --buildroot "%{buildroot}" \
    --srcbase "/opt/lib" \
    --libsubdir "lib64" \
    --deps "aws-lc curl openldap krb5 cyrus-sasl libpq libssh2 mariadb-connector-c" \
    --stems "libssl libcrypto libldap liblber libcurl libpq libkrb5 libsasl2 libssh2 libmariadb" \
    --forbidden "lib(ssl|crypto)\.so\..*|libldap(-2\.4)?\.so\..*|liblber(-2\.4)?\.so\..*"
  ```
  - Pass `--libdir` when the package's newly built `.so` lives in `%{buildroot}` under `/opt/lib`, or `--preload-dir` when preloading buildroot libs without enforcing self-RPATH (e.g., split-lib daemons like `freeradius`). Leave `--libdir` unset (`iso_check_libdir %{nil}`) for pure `/usr` consumers.
  - Runs with `export LC_ALL=C` (line 53), captures `readelf -d` into `_dyn_out` (line 163) to prevent `SIGPIPE` false positives under `set -euo pipefail`, and rejects `DT_RUNPATH` when `--no-allow-rpath` is not set (line 164).
  - **RPATH whitelist policy:** In addition to `${SRCBASE}/` (`/opt/lib/`) and `$ORIGIN`, both `pkg-checkiso.sh` and `control/build_integrity_checks.py` automatically whitelist **`$JAVA_HOME`** and **`$ORACLE_HOME`** when set in the environment (plus repeatable `--allow-rpath-prefix <dir>`), while **still failing hard on `DT_RUNPATH`**, empty segments, and `..` traversal.

### 6.6 `pip` Binary Module Isolation Design
1. **Prefer source builds over vendored `manylinux` wheels** (`--no-binary :all:` in `pkg-pybuild.sh`), pre-building verified wheels against `/opt/lib` into `/opt/py-wheelhouse/<pyver>`.
2. **Scope `/opt/lib` discovery to `%build` only** (`PKG_CONFIG_PATH`, `CFLAGS`/`CXXFLAGS`/`CPPFLAGS`, `LDFLAGS` with `-Wl,-rpath` + `--disable-new-dtags`, plus ecosystem hints like `CURL_CONFIG`, `PG_CONFIG`, `RUSTFLAGS`). Never mutate global `/etc/pip.conf`.
3. **Keep all Python executables strictly versioned** (`python3.13`, `pip3.13`, `<tool>-3.13`) in both `--without isolated` and `--with isolated` modes.
4. **Verify compiled `.so` extensions** with `pkg-checkiso.sh` so `mod_wsgi` and standalone Python never mix vendored/OS TLS with `/opt/lib`.

---

## 7. Operational Considerations & Rebuild DAG

- **Trust store:** `/opt/lib/curl` uses `--with-ca-bundle=/etc/pki/tls/certs/ca-bundle.crt`. Verify equivalent wiring for `aws-lc`, Python (`SSL_CERT_FILE` / `certifi`), and PHP (`openssl.cafile` / `curl.cainfo`).
- **Crypto policies:** `/etc/crypto-policies/` does **not** govern `aws-lc`; manage TLS versions and ciphers explicitly in `nginx`, `haproxy`, `httpd`, and runtime configs.
- **CVE ownership:** OS `dnf update` does **not** patch `/opt/lib`. Track advisories and execute rebuilds via `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh` (**707 default / 1347 with `--all-python` across 25 tiers**).

```mermaid
flowchart LR
    T0["Tier 0 (85)\naws-lc, gnutls-cs, openssl-cs,\nexpat, sqlite, libxml2, libxslt,\nzlib-ng, zstd, jansson, apr"] --> T1["Tier 1 (48)\nkrb5, libssh2, cyrus-sasl,\nlibtalloc, libtevent, libtdb, lmdb 1.0.2"]
    T1 --> T2["Tier 2 (18)\nopenldap, libldb, cjose,\nxmlsec1, lasso"]
    T2 --> T3["Tier 3 (13)\ncurl, libpq, mariadb-connector-c,\napr-util"]
    T3 --> T4["Tier 4 (20)\nlibjwt (gnutls-cs),\nliboauth2 (aws-lc)"]
    T4 --> T5["Runtimes & Apps\nperl5 (5.44), python313+,\nphp-core + php-l1..l4 (85 RPMs),\nnginx, haproxy, freeradius, httpd"]
```

*(Note: `rebuild-stack.sh` orders the full 707 default / 1347 `--all-python` steps across `tier0`–`tier9`, `brotli-boot`, `zxing-cpp-boot`, `boost-boot`, `openldap-boot`, `mongo-boot`/`mongo`, `apps`, `py-core`, `py-apps`, `php-core`, `post-php`, and `php-l1`–`php-l4`.)*

---

## 8. Host Bootstrap, Rebuild Orchestration & Integrity Auditing

Three operational tools under `TEMPLATE/SOURCES/` manage build-host setup, dependency-ordered rebuilds, and post-build/fleet verification.

### 8.1 `bootstrap/install.sh` (One-Time Host Setup)

Path: [`SOURCES/bootstrap/install.sh`](./SOURCES/bootstrap/install.sh)

Installs `macros.cs-template` to `/etc/rpm/macros.cs-template` (defining `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, and `%{_xg_tpl_spec}`), removes any stale `/etc/rpm/includes/macros-cs.inc`, and warns if files under `/etc/rpm/includes/` still reference it. Default mode makes **no network calls** (safe for offline hosts).

| Option | Behavior |
| :--- | :--- |
| *(none)* | Installs `/etc/rpm/macros.cs-template` and checks whether `sccache` is present (prints a `NOTE` if absent). |
| `--with-sccache` | Downloads the latest `mozilla/sccache` static musl binary (`x86_64` or `aarch64`) into `/usr/local/bin/sccache` (skipped if already installed). |
| `-h`, `--help` | Prints usage and exits. |

```bash
# Offline-safe host prerequisite setup
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh

# Host setup + install latest static musl sccache into /usr/local/bin/sccache
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh --with-sccache
```

### 8.2 `bootstrap/rebuild-stack.sh` (Dependency-Ordered Rebuilds)

Path: [`SOURCES/bootstrap/rebuild-stack.sh`](./SOURCES/bootstrap/rebuild-stack.sh)

Orchestrates **707 ordered steps** by default (**1347** with `--all-python`, expanding `py-core` and dedicated `py-apps` Python packages from `3.13.18` OS + `3.15.3` isolated to all 6 `3.13`/`3.14`/`3.15` × OS/isolated combinations) across 25 tiers (`tier0`–`tier9`, `brotli-boot`, `zxing-cpp-boot`, `boost-boot`, `openldap-boot`, `mongo-boot`/`mongo`, `apps`, `py-core`, `py-apps`, `php-core`, `post-php`, `php-l1`–`php-l4`). Uses timestamp markers to install only the RPMs built by each step, logs per-spec output to `${LOG_DIR:-/tmp/xg-rebuild-logs}`, and automatically runs `build_integrity_checks.py --module <srpm> --fail-on high` after each install by default (skipping `*-boot` and OS `--without isolated` PHP passes).

| Option | Behavior |
| :--- | :--- |
| `--list` | Print ordered steps and exit. |
| `--dry-run` | Print exact `rpmbuild`, `sudo rpm -Uvh`, and integrity-check commands without building. |
| `--scope <name>` | Limit to `all` (default), `libs`, `php`, `perl`, `python`, or `modified`. |
| `--all-python` | Expand `py-core` (`python-xg.spec`) to all 6 combinations (`3.13.18`, `3.14.11`, `3.15.3` × OS/isolated) instead of default `3.13.18` OS + `3.15.3` isolated. |
| `--only <spec>` | Build, install, and verify a single spec (e.g. `sequoia-xg.spec`). |
| `--from <spec>` | Resume the ordered plan starting at `<spec>` (printed automatically on failure). |
| `--no-install` | Build RPMs only; skip `sudo rpm -Uvh` and post-install integrity checks. |
| `--no-check` | Skip the automatic post-install `build_integrity_checks.py` run. |
| `--check-fail-on <sev>` | Override post-install check failure threshold: `critical`, `high` (default), `medium`, `low`, or `none`. |

```bash
# Inspect full plan or step count
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh --list
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh --dry-run

# Build, install, and audit a single spec
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh --only sequoia-xg.spec

# Build-only without installing (useful for dry testing specs)
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh --only redis-xg.spec --no-install

# Resume after fixing a failure at a specific spec with stricter checks
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh --from curl-xg.spec --check-fail-on medium

# Rebuild only one ecosystem
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh --scope perl
/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh --scope php
```

### 8.3 `control/build_integrity_checks.py` (Fleet & Module Auditing)

Path: [`SOURCES/control/build_integrity_checks.py`](./SOURCES/control/build_integrity_checks.py)  
Allowlist: [`SOURCES/control/allowlist.json`](./SOURCES/control/allowlist.json)

Read-only Python 3.13+ auditor verifying `/opt/lib` ELFs (immutable `DT_RPATH`, absent `DT_RUNPATH`, zero OS leaks, zero unresolved libs), RPM specs, `rebuild-stack.sh` DAG coverage, and `TEMPLATE` hygiene (no obsolete helper copies in `TOPDIR/SOURCES`). `$JAVA_HOME` and `$ORACLE_HOME` are automatically whitelisted as immutable `DT_RPATH` prefixes when set.

| Option | Behavior |
| :--- | :--- |
| `--scope <scope>` | `all` (default), `live`, `specs`, `dag`, `template`, or `module` (auto-selected when `--module` is passed). |
| `--module <name>` | Focused post-build audit on a single module/SRPM (e.g. `redis`, `uwsgi`, `freeradius`). |
| `--show-deps` | In `--module` mode, list non-base `DT_NEEDED` resolved paths and `RPATH`/`RUNPATH` per ELF. |
| `--only-pkg <substr>` | Filter `live`/`specs` checks to targets matching a substring. |
| `--format <fmt>` | Output format: `text` (default), `json`, or `markdown`. |
| `--fail-on <sev>` | Minimum active severity triggering exit code `1`: `critical`, `high` (default), `medium`, `low`, or `none`. |
| `--no-allowlist` / `--show-allowlisted` | Ignore `allowlist.json` or print allowlisted entries in text mode. |
| `--allow-rpath-prefix <dir>` | Add an extra whitelisted immutable `DT_RPATH` prefix (repeatable). |
| `--workers <N>` | Override worker parallelism. |

```bash
# Audit template hygiene and rebuild-stack.sh DAG coverage
python3.13 /usr/src/packages/TEMPLATE/SOURCES/control/build_integrity_checks.py --scope template --scope dag

# Focused post-build check on one module with full DT_NEEDED / RPATH resolution
python3.13 /usr/src/packages/TEMPLATE/SOURCES/control/build_integrity_checks.py --module redis --show-deps

# Check live /opt/lib binaries matching a substring (ignoring allowlist)
python3.13 /usr/src/packages/TEMPLATE/SOURCES/control/build_integrity_checks.py --scope live --only-pkg curl --no-allowlist

# Full fleet audit exported as JSON (fail on medium or higher)
python3.13 /usr/src/packages/TEMPLATE/SOURCES/control/build_integrity_checks.py --scope all --format json --fail-on medium
```

> **Allowlist discipline:** keep [`allowlist.json`](./SOURCES/control/allowlist.json) minimal and documented with a concrete `reason` on each entry. Remove entries immediately once the underlying spec/binary is fixed or retired.

---

## 9. `aws-lc` Compatibility Watch-Outs & Escape Hatches

| Ecosystem | Smooth on `aws-lc` | Watch-Outs / Escape Hatch |
| :--- | :--- | :--- |
| **C/C++ libraries** | `curl`, `openldap`, `libpq`, `mariadb-connector-c`, `cjose`, `liboauth2`, `libssh2`, `nghttp2`, `ngtcp2`, `librdkafka`, `mongo-c-driver` | **`libjwt 3.8.0`** (needs OpenSSL 3.0+ `EVP_PKEY_fromdata`/`OSSL_PARAM`) → uses **`gnutls-cs`**; **`freeradius`**, **`rpm-sequoia`**, **`softhsm`** → currently on **`openssl-cs` (`libcrypto41.so`)**. |
| **Python 3.13+** | CPython (`ssl`, `hashlib`), `requests`, `urllib3`, `psycopg`, `python-ldap`, `pycurl`, `mysqlclient` | Validate **`cryptography`** (51.x OpenSSL 3 vs AWS-LC gating) and dependents (`paramiko`, `pyOpenSSL`). |
| **PHP 8.6 (`85` RPMs)** | `curl`, `ldap`, `pgsql`, `mysqli`/`pdo_mysql`, `ssh2`, `http`, `oauth`, `redis`, `memcached`, `solr2`, `imagick`, `xdebug`, `zip`, `intl` | Validate `ext/openssl` edge flags (CMS/PKCS#12), `mongodb` (`libmongoc`), and `grpc` (bundled BoringSSL symbol overlap). |
| **Perl 5.44** | `DBD::Pg`, `DBD::MariaDB`, `Net::LDAP`, `IO::Socket::SSL`, `LWP::Protocol::https` | Validate `Net::SSLeay` and `Crypt::OpenSSL::*` for legacy `ENGINE` structs. |

General `aws-lc` gaps: removed/stubbed `ENGINE`, `OSSL_PROVIDER`, MD4, Blowfish, RC2/RC4, GOST, SM2/3/4, and `#if OPENSSL_VERSION_NUMBER` checks that ignore `OPENSSL_IS_AWSLC`.

---

## 10. Open Items & Cleanup Backlog

| # | Item | Verified Evidence & Action |
| :-: | :--- | :--- |
| **1** | **`DT_RUNPATH` enforcement & remaining leaks** | `pkg-checkiso.sh` now rejects `DT_RUNPATH` (unless `--no-allow-rpath`). `freeradius-xg.spec` (`3.2.8-93`) rewrites `ExtUtils::Embed`'s `--enable-new-dtags` → `--disable-new-dtags` and `libcomps-xg.spec` (`0.1.25-10`) strips hardcoded `CMAKE_INSTALL_RPATH_USE_LINK_PATH` (rebuild both to clear live leaks). **Remaining:** 4 Oracle PECL DSOs (`php86-cs-pecl-{oci8,pdo-oci}` NTS/ZTS) currently emit `DT_RUNPATH=/u01/oracle/oraclient21c` — `$ORACLE_HOME` is whitelisted as a path, but must be converted to immutable **`DT_RPATH`** (`-Wl,--disable-new-dtags`) rather than `DT_RUNPATH` or `/etc/ld.so.conf.d/`. |
| **2** | **Stock OS spec remaining** | Only `tzdata.spec` does not use `TEMPLATE` includes (OS data package, intentionally untouched). |
| **3** | **Confirm `freeradius` / `unit` TLS & plugin boundary** | `freeradius` links `libcrypto41.so` (`openssl-cs`); ensure `rlm_python3` / `rlm_perl` do not load OS OpenSSL 3 in-process. Decide whether `unit` plugins stay on `/opt/lib` or OS libs. |
| **4** | **Retire legacy host drift** | Clean `/usr/local/bin/repoview -> /opt/lib/repoview//bin/repoview` (double slash); retire legacy unversioned symlinks in `/opt/lib/python3/bin/` and plan migration to `/opt/lib/python313\|314\|315` during Python rebuilds. |
| **5** | **Check `perl-cs` `AptPkg.so` & rebuild `perl-cs`** | Remove stale `/etc/rpm/includes/macros-cs.inc` fallback inside `/etc/rpm/includes/macros.perl-cs.inc` on next `perl-cs` rebuild; audit `AptPkg.so` → OS `libapt-pkg.so.7.0`. |

---

## 11. Related Helpers & Documentation

| File | Role |
| :--- | :--- |
| [`SOURCES/bootstrap/install.sh`](./SOURCES/bootstrap/install.sh) | One-time host prerequisite installer (`macros.cs-template` → `/etc/rpm/macros.cs-template`; optional `--with-sccache`; removes stale `/etc/rpm/includes/macros-cs.inc` and warns on leftover references) |
| [`SOURCES/bootstrap/rebuild-stack.sh`](./SOURCES/bootstrap/rebuild-stack.sh) | Dependency-ordered 707-step (1347 w/ `--all-python`) / 25-tier rebuild & install orchestrator with automatic post-install integrity checks (`--no-check` to skip) |
| [`SOURCES/control/build_integrity_checks.py`](./SOURCES/control/build_integrity_checks.py) | Read-only Python 3.13+ fleet auditor (`--scope live\|specs\|dag\|template\|module\|all`, `--module --show-deps`, `--format text\|json\|markdown`, `--fail-on`) |
| [`SOURCES/control/allowlist.json`](./SOURCES/control/allowlist.json) | Explicit documented exception list for `build_integrity_checks.py` |
| [`SOURCES/macros-cs.inc`](./SOURCES/macros-cs.inc) | Base isolation macros (`_suffix`, `srcbase`, `with_symlink`, `iso_ld_hardening`) and shared deferred `%{xg_enable_dts}` helper |
| [`SOURCES/iso-common.inc`](./SOURCES/iso-common.inc) | Shared C/C++ isolation directives, `QA_RPATHS=0x0002`, `__os_install_post`, and `%iso_*` lifecycle macros |
| [`SOURCES/crypto-common.inc`](./SOURCES/crypto-common.inc) | Opt-in multi-backend `crypto_lib` selector (`aws-lc` default, `openssl` OS `>= 3.5`, `openssl-cs` soname `41`) |
| [`SOURCES/php-common.inc`](./SOURCES/php-common.inc) | Dual-mode PHP 8.6 extension RPM macros (`/usr` vs `/opt/lib/php86`) |
| [`SOURCES/perl-common.inc`](./SOURCES/perl-common.inc) | Mandatory-isolated Perl 5.44.x (`/opt/lib/perl5`) macros + `perl_symlink_bins` |
| [`SOURCES/python-common.inc`](./SOURCES/python-common.inc) | Dual-mode Python `3.13+` RPM macros (`/usr` vs `/opt/lib/python3xx`) + `%{__pathfix313}` |
| [`SOURCES/pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) | Removes `.la`/`.a` files & symlinks in `--libdir` and `--extra-dir`, and strips ELFs cleanly |
| [`SOURCES/pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) | Hermetic `DT_NEEDED`, `DT_SONAME`, `RPATH`, and `ldd` isolation verifier (`LC_ALL=C`, SIGPIPE-safe) |
| [`SOURCES/pkg-apxs.sh`](./SOURCES/pkg-apxs.sh) | `/usr/bin/apxs` wrapper isolating `PKG_CONFIG_PATH` while forwarding `-Wl,-rpath*` flags |
| [`SOURCES/pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh) | PEP 517 builder (`--no-binary :all:`, Python `3.13+`, `pathfix3.13.py` shebang rewriting, unconditional bytecode compile) |
| [`SOURCES/pkg-lint.sh`](./SOURCES/pkg-lint.sh) | Pre-flight validator (syntax, zero obsolete copies in `TOPDIR/SOURCES`, bootstrap check, `rpmspec -P`, `rpmlint`/`lintian`) |
| [`SOURCES/pkg-make.sh`](./SOURCES/pkg-make.sh) | Scaffold generator for Go, Rust, and Python `3.13+` specs |
| [`packaging_README_c.md`](./packaging_README_c.md) | C/C++ `/opt/lib` isolation template & workflow guide |
| [`packaging_README_php.md`](./packaging_README_php.md) | Dual-mode PHP extension packaging guide |
| [`packaging_README_perl.md`](./packaging_README_perl.md) | Mandatory-isolated Perl module packaging guide |
| [`packaging_README_python.md`](./packaging_README_python.md) | Python `3.13+` RPM packaging template & workflow guide |
| [`packaging_README_go-rust.md`](./packaging_README_go-rust.md) | Static Go/Rust musl packaging guide |
