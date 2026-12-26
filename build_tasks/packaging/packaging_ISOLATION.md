# `/opt/lib` Isolation Architecture & Design Flow

## Contents
- [1. Goals & Core Principles](#1-goals--core-principles)
- [2. Why This Design (EL8 Lessons Learned)](#2-why-this-design-el8-lessons-learned)
- [3. Architecture & Dependency Flow](#3-architecture--dependency-flow)
- [4. Verified Current State of `/opt/lib`](#4-verified-current-state-of-optlib)
- [5. Path, Linking & Naming Conventions](#5-path-linking--naming-conventions)
- [6. Operational Considerations](#6-operational-considerations)
- [7. `aws-lc` Compatibility Watch-Outs](#7-aws-lc-compatibility-watch-outs)
- [8. Design & Migration Flow](#8-design--migration-flow)
- [9. Open Decisions](#9-open-decisions)
- [10. Related Helpers & Documentation](#10-related-helpers--documentation)

---

## 1. Goals & Core Principles

1. **Leave stock OS libraries stock** — never replace OS packages that share system SONAMEs (`openssl`, `openldap`, `libcurl`, `krb5`, `libssh`, `platform-python`, `platform-python-pip`). System tools (`dnf`, `rpm`, `sudo`, `sssd`) must stay on the distribution ABI.
2. **All custom `.xg` packages consume the isolated `/opt/lib` C stack** — including custom runtimes (`perl`, `python`, `php`), CLI tools (`git`, `nghttp2`, `ngtcp2`), and proxies/`httpd` modules (`mod_perl`, `mod_php`, `mod_wsgi`), whether the package's own install prefix is `/usr` or `/opt/lib`.
3. **One cohesive `/opt/lib` tree (default `aws-lc`, opt-in `openssl-cs`)** — keep `curl`, `openldap`, `libpq`, `krb5`, etc. on one isolated TLS stack (`aws-lc` default). `openssl-cs` 4.1.1 is available via `crypto-common.inc` for standalone/separate stacks only — never mix it in-process with `aws-lc` consumers (such as `libcurl-cs` or `httpd`).
4. **Per-process TLS consistency** — every binary and dynamically loaded `.so` module inside a single process (especially `httpd` hosting `mod_perl`, `mod_php`, and `mod_wsgi`) must link against the **same** TLS and OpenLDAP stack (no mixing `libcrypto-awslc.so.1`, `libcrypto.so.3`, and `libcrypto.so.1.1`, and no mixing `libldap.so.2` and `libldap-2.4.so.2`).
5. **Dual-mode runtime prefixes for `httpd` interoperability** — Perl 5.44.x resides at `/opt/lib/perl5`, while Python (`3.13`, `3.14`, `3.15`) and PHP (`8.6`) provide conditional `--with isolated` / `--without isolated` builds (`/opt/lib/{python313,314,315,php86}` vs `/usr`), always linking against the isolated `/opt/lib` C libraries so `mod_perl`, `mod_php`, and `mod_wsgi` work safely in-process.
6. **Identical behavior across EL8, EL9, and EL10** — isolating shared C libraries eliminates OS-version drift.
7. **`DT_RPATH` isolation and opt-in runtime prefixes** — all custom `.xg` packages link `/opt/lib` via `DT_RPATH` (no `/etc/ld.so.conf.d/` entries, no global `LD_LIBRARY_PATH`, no shell wrapper stubs, and no shadowing of unversioned OS binary names); only the Python/PHP **install prefix** (`/usr` vs `/opt/lib`) is opt-in via `--with isolated`.

---

## 2. Why This Design (EL8 Lessons Learned)

Mixing upgraded `.xg` packages into the OS prefix caused repeated EL8-only failures while EL9/EL10 passed:

| Symptom on EL8 | Root Cause |
| --- | --- |
| `node-gyp` `SyntaxError` on `:=` (`unit-xg.spec`) | EL8 `%{__python3}` is Python 3.6.8 (PEP 572 `:=` requires 3.8+) |
| `pkg-pyverify.sh` buildroot leak in `.pyc` (`python-cryptography-xg.spec`) | EL8 RPM 4.14 `brp-python-bytecompile` checks `os.path.realpath(path).startswith(build_root)`, skipping all files when `/home/users/builder/rpmbuild` is a symlink to `/usr/src/redhat` and leaving `pip`'s dirty `.pyc` files |
| `python313-pip` conflict with `python3-pip` | Leftover EL8-only `Provides`/`Obsoletes: platform-python-pip` from RHEL 8's base spec |
| `php -m` / `pecl` abort: `munmap_chunk(): invalid pointer` | Upgraded OS `openldap-2.7.2` (`libldap.so.2`, OpenSSL 3.5) loaded alongside stock EL8 `libcurl-7.61.1` (`libldap-2.4.so.2`, OpenSSL 1.1) when `curl.so`/`http.so`/`oauth.so` ran with `ldap.so`/`pq.so` |
| `curl.so` loading both `libcrypto.so.1.1` and `libcrypto.so.3` | Stock EL8 `libcurl-7.61.1` links `libcrypto.so.1.1`, while upgraded `.xg` transitive deps (`libssh`, `krb5-libs`, `libfido2`) link `libcrypto.so.3` |
| `perl-cs` `ExtUtils::Embed` leaking `aws-lc` rpath | `unit-xg.spec` had to `sed` out `-Wl,-rpath,/opt/lib/aws-lc/lib64` from `build/Makefile` |

---

## 3. Architecture & Dependency Flow

```mermaid
flowchart TD
    subgraph OS["Base OS Prefix (/usr) — Stock Only"]
        OSLIBS["Stock EL8/9/10 libs\n(openssl, openldap, libcurl, krb5, libssh, python3)"]
        OSTOOLS["OS tools\n(dnf, rpm, sudo, sssd, system python3/pip3)"]
        OSTOOLS --> OSLIBS
    end

    subgraph OPT["Custom .xg Stack (All Link /opt/lib C Libs; aws-lc default, opt-in openssl-cs 4.1.1)"]
        AWSLC["/opt/lib/aws-lc\n(libcrypto-awslc.so.1, libssl-awslc.so.1)"]

        subgraph CLIBS["Shared C Libraries (DT_RPATH to /opt/lib)"]
            BASE["expat, sqlite, libxml2, libxslt"]
            AUTHLIB["krb5, cyrus-sasl, openldap"]
            NETDB["libssh2, curl, libpq, mariadb-connector-c"]
            APRU["apr, apr-util, cjose, lasso, xmlsec1"]
        end

        subgraph RUNTIMES["Custom Language Runtimes (All Link /opt/lib C Libs)"]
            PERL["/opt/lib/perl5 (Perl 5.44.x)"]
            PY["Python 3.13 / 3.14 / 3.15\n--without isolated: /usr\n--with isolated: /opt/lib/python313|314|315"]
            PHP["PHP 8.6 + PECL\n--without isolated: /usr\n--with isolated: /opt/lib/php86"]
        end

        subgraph PROXIES["Proxies & In-Process Modules (Shared /opt/lib Stack)"]
            NGINX["nginx + modules"]
            HAPROXY["haproxy"]
            HTTPD["httpd + mod_ssl, mod_ldap, mod_auth_*,\nmod_perl, mod_php, mod_wsgi"]
        end

        BASE --> AUTHLIB
        AUTHLIB --> AWSLC
        NETDB --> AWSLC
        NETDB --> AUTHLIB
        APRU --> AWSLC
        APRU --> BASE
        RUNTIMES --> CLIBS
        RUNTIMES --> AWSLC
        PROXIES --> CLIBS
        PROXIES --> AWSLC
    end

    subgraph BIN["Public Entrypoints (/usr/local/bin)"]
        LINKS["Versioned symlinks only (when --with isolated)\n(python3.13/3.14/3.15, pip3.13/3.14/3.15, php86, perl5.44)\nNever bare python, python3, pip, pip3, php, perl, curl, openssl"]
    end

    LINKS -.->|"symlink (no wrapper)"| RUNTIMES
```

> **Boundary rule:** Nothing in `/opt/lib` is registered in `/etc/ld.so.conf.d/`. Stock OS packages stay strictly on stock OS libraries. Custom `.xg` packages — whether installed under `/usr` (e.g. `git`, `nghttp2`, `ngtcp2`, `httpd`, or `--without isolated` Python/PHP) or under `/opt/lib` (`perl5`, `--with isolated` Python/PHP) — link consistently against the isolated `/opt/lib` C library stack via `DT_RPATH`, keeping in-process modules (`mod_perl`, `mod_php`, `mod_wsgi`) ABI- and TLS-consistent inside `httpd`.

---

## 4. Verified Current State of `/opt/lib`

Audit of `/opt/lib` on this **EL9** host (AlmaLinux 9.9; including non-TLS directories):

| Directory | Observed TLS Linkage / Ownership | Scope / Status |
| --- | --- | --- |
| `aws-lc` | `libcrypto-awslc.so.1` | Clean (TLS root) |
| `apr-util` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `cjose` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `curl` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `cyrus-sasl` | `libcrypto-awslc.so.1` | Clean |
| `krb5` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `lasso` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `libpq` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `libssh2` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `mariadb-connector-c` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `openldap` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` | Clean |
| `xmlsec1` | `libcrypto-awslc.so.1` | Clean |
| `python3` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` (`python-cs-3.15.3`) | Clean — dual-mode `--with isolated` target: `/opt/lib/python313\|314\|315` (or `/usr` when `--without isolated`) |
| `perl5` | `libcrypto-awslc.so.1`, `libssl-awslc.so.1` (`perl-cs-5.44.0`) | Permanent prefix `/opt/lib/perl5`; 1 unrelated leak to watch: `AptPkg.so` (`libapt-pkg-perl`) → `/lib64/libapt-pkg.so.7.0` (`apt-libs`) |
| `openssl` | `openssl-cs-4.1.1-10.el9.xg` (`libcrypto41.so`, `libssl41.so`, `openssl41.pc`, `libcrypto41.pc`, `libssl41.pc`) | Installed & verified — opt-in via `crypto-common.inc` (`--define 'crypto_lib openssl-cs'`, default `crypto_soname=41`) |
| `apr`, `expat`, `libxml2`, `libxslt`, `sqlite` | No direct `libssl`/`libcrypto` linkage | Clean supporting C libs *(no `/opt/lib/libevent` on this EL9 host)* |
| `createrepo_c`, `libcomps`, `lintian`, `repoview` | Packaging/repo tooling (non-runtime) | Out of web/runtime scope |
| `php86` *(planned)* | Not yet in `/opt/lib` | Planned migration target |

### Related Host Observations
- `/etc/ld.so.conf.d/` on this EL9 host has **no** `/opt/lib` entry (good). It *does* contain `freeradius-x86_64.conf`, `libnsl2-x86_64.conf`, `llvm18-x86_64.conf`, `llvm19-x86_64.conf`, `mysql-x86_64.conf`, `oracleclient-x86_64.conf`, `pipewire-jack-x86_64.conf`, `rust-installer-v1-rustlib.conf`, `tix-x86_64.conf`, and `varnish-x86_64.conf` — keep in mind when auditing unexpected `ldd` hits.
- Historical EL8 observations (verify per host during migration): `/etc/php.d/40-oci8.ini` warned on missing `libclntsh.so.21.1` (unrelated to `aws-lc`), and leftover `php84` PECL packages (e.g. `php-pecl-rdkafka-6.0.5-10.php84.el8.xg`) were present on EL8.

---

## 5. Path, Linking & Naming Conventions

### 5.1 Runtime Library Resolution (`DT_RPATH`)
- Do **not** use `/etc/ld.so.conf.d/`, global `LD_LIBRARY_PATH`, or shell wrapper stubs.
- Link every custom `.xg` binary and `.so` (whether installed under `/opt/lib` or `/usr`) with explicit `DT_RPATH` flags (matches `%iso_setup_env` in `SOURCES/iso-common.inc` and `%py_setup_env` in `SOURCES/python-common.inc`):
  ```bash
  -Wl,-rpath,/opt/lib/<dep>/lib64 \
  -Wl,-rpath-link,/opt/lib/<dep>/lib64 \
  -Wl,--disable-new-dtags
  ```
- `--disable-new-dtags` emits `DT_RPATH` (instead of `DT_RUNPATH`) so transitive `/opt/lib` dependencies also resolve cleanly.
- Works identically under `systemd`, `cron`, `httpd`/`nginx`/`unit`, RPM `%check`, and interactive shells.

### 5.2 Build-Time Resolution (RPM `%build` Only)
- Never export `/opt/lib` globally in `/etc/profile` or system `PKG_CONFIG_PATH`.
- Configure paths inside shared RPM macro files (`iso-common.inc`, `crypto-common.inc`, `python-common.inc`, `/etc/rpm/includes/macros.perl-cs.inc`):
  - Prepend `/opt/lib/<dep>/lib64/pkgconfig` (and `lib/pkgconfig`) to `PKG_CONFIG_PATH`.
  - Add `-I/opt/lib/<dep>/include` to `CFLAGS` and `-L`/`-Wl,-rpath` flags to `LDFLAGS`.
  - Prevent `aws-lc` rpaths from leaking into unrelated OS-targeted builds via `*-config`, `.pc`, or `ExtUtils::Embed` `ldopts`.
  - **Watch out for shadowing `.pc` files:** `/opt/lib/aws-lc/lib64/pkgconfig/` ships `openssl.pc`, `libcrypto.pc`, and `libssl.pc` alongside `aws-lc.pc`, `libcrypto-awslc.pc`, and `libssl-awslc.pc`. Leaving that directory in `PKG_CONFIG_PATH` during an OS-OpenSSL build (e.g. `--define 'crypto_lib openssl'`) silently redirects `pkg-config openssl` to `aws-lc`.

### 5.3 Binary Naming & Entrypoints
- **Inside `/opt/lib/<pkg>/bin/`:** keep normal upstream layout. Note the *current* installs:
  - `/opt/lib/python3/bin/` (dual-mode `--with isolated` target: `/opt/lib/python313|314|315/bin/`; `--without isolated`: `/usr/bin/python3.13|3.14|3.15`). *Legacy drift on current host*: still contains unversioned symlinks (`pip`, `pip3`, `pip-compile`, `pip-compile3`, `pip-sync`, `pip-sync3`, `python`, `python3`, `python3-config` → `*3.15`) to retire during migration.
  - `/opt/lib/perl5/bin/` (permanent prefix for Perl 5.44.x; contains hardlinked `perl` and `perl5.44.0`).
- **Strict versioning for all Python binaries (including `pip`)**: every custom Python binary and entrypoint — whether installed under `/usr/bin` (`--without isolated`) or exposed via symlink in `/usr/local/bin` (`--with isolated`) — must be strictly versioned (e.g., `python3.13`/`3.14`/`3.15`, `pip3.13`/`3.14`/`3.15`, and versioned console scripts) so versions never conflict with each other or with OS `python`/`python3`/`pip`/`pip3`.
- **Outside `/opt/lib` (`/usr/local/bin/`):** expose **plain symlinks** using **versioned or suffixed names only** (no wrapper scripts):
  ```text
  /usr/local/bin/python3.15 -> /opt/lib/python315/bin/python3.15
  /usr/local/bin/pip3.15    -> /opt/lib/python315/bin/pip3.15
  /usr/local/bin/php86      -> /opt/lib/php86/bin/php
  /usr/local/bin/perl5.44   -> /opt/lib/perl5/bin/perl5.44.0
  ```
- **Never shadow OS names** (`python`, `python3`, `pip`, `pip3`, `php`, `perl`, `curl`, `openssl`) in `/usr/local/bin/` (avoids hijacking OS tools or `#!/usr/bin/env python3` scripts).
- **Systemd units, `httpd` configs, and RPM shebangs:** point directly to `/opt/lib/<pkg>/bin/...` without relying on `PATH` or symlinks; keep `/usr/local/bin` symlinks purely as ergonomic interactive/CLI entrypoints (and ensure symlinked Python/Perl scripts carry a pinned `#!/opt/lib/python3xx/bin/python3.xx` or `#!/opt/lib/perl5/bin/perl` shebang). Isolated `perl-cs-<Dist>` module CLIs symlink into `/usr/local/bin` by default via `perl_symlink_bins=1` in `perl-common.inc` (disable per build with `--define 'perl_symlink_bins 0'`).
- Why symlinks instead of shell stubs: no extra `exec`, and `argv[0]`, `sys.executable`, `pyvenv.cfg`, signal handling, and `ps` output all work accurately.

### 5.4 RPM Metadata & `%check` Isolation Guard (`pkg-checkiso.sh`)
- Exclude `/opt/lib` `.so` files from RPM auto-Provides (`__provides_exclude_from`) so isolated libraries never satisfy OS `Requires:`.
- Exclude `/opt/lib` paths from symlink checks (`__libsymlink_exclude_path`) and allow non-standard `/opt/lib` RPATHs (`QA_RPATHS=0x0002`, keeping other RPATH flags fatal).
- **Use `SOURCES/pkg-checkiso.sh` in `%check`** instead of ad-hoc `ldd` loops — it recursively inspects all `DYNAMIC` ELF files under `%{buildroot}`, enforces the strict `${SRCBASE}/` + `$ORIGIN` RPATH allowlist (rejecting empty segments and `..` traversal), checks `DT_SONAME` mismatches, enforces self-RPATH, and flags OS leaks for every stem in `--deps` and `--stems`:
  ```bash
  bash %{SOURCE99} \
    --buildroot "%{buildroot}" \
    --srcbase "/opt/lib" \
    --libsubdir "lib64" \
    --deps "aws-lc curl openldap krb5 cyrus-sasl libpq libssh2 mariadb-connector-c" \
    --stems "libssl libcrypto libldap liblber libcurl libpq libkrb5 libsasl2 libssh2 libmariadb" \
    --forbidden "lib(ssl|crypto)\.so\..*|libldap(-2\.4)?\.so\..*|liblber(-2\.4)?\.so\..*"
  ```
  *(Pass `--libdir` when checking a package whose own newly built `.so` lives in `%{buildroot}` under `/opt/lib`; leave it unset (`iso_check_libdir %{nil}`) for custom `/usr` packages. Note: `pkg-checkiso.sh` anchors `--forbidden` with `^...$`, so the trailing `.*` is required to match full SONAMEs like `libssl.so.3` or `libldap-2.4.so.2`. For `--stems`, lines 251–254 match `${_so_stem}.so` as a prefix, so `libssl` catches `libssl.so.3`/`libssl.so.1.1` without false-positiving on `libssl-awslc.so.1`.)*
- **Known `pkg-checkiso.sh` blind spot:** line 155 matches both `RPATH` and `RUNPATH` (`(RPATH|RUNPATH)`), so it will **not** catch a build that accidentally dropped `-Wl,--disable-new-dtags` and emitted `DT_RUNPATH`. Current `/opt/lib` libraries are already clean (**214/214** tags are `DT_RPATH`, zero `DT_RUNPATH`), so tightening line 155 to reject `(RUNPATH)` is safe.

### 5.5 `pip` Binary Module Isolation Design

Because `pip install` defaults to downloading prebuilt `manylinux` wheels (which bundle their own OpenSSL, curl, libpq, etc.) or compiling against `/usr` headers/libraries, `pip` must be carefully designed so binary modules always link against `/opt/lib` in priority — whether Python itself is built `--with isolated` (`/opt/lib/python3xx`) or `--without isolated` (`/usr`):

1. **Prefer source builds over vendored wheels** for packages with C/Rust TLS, parser, or DB bindings (`cryptography`, `pycurl`, `psycopg`, `mysqlclient`, `python-ldap`, `pygit2`, `lxml`, `grpcio`, `orjson`, etc.):
   - Pass `--no-binary :all:` (or target specific packages via `--no-binary <pkg>`) in RPM builds and local wheelhouse builds — already implemented in `SOURCES/pkg-pybuild.sh` (line 178).
   - Pre-build verified wheels into a controlled local wheelhouse (`/opt/py-wheelhouse/<pyver>`) compiled against `/opt/lib` — already wired in `SOURCES/pkg-pybuild.sh` (lines 65, 171) and `python-common.inc`.
2. **Prioritize `/opt/lib` during build-time discovery** (scoped to the build command or RPM `%build` — never leaked into system `/etc/profile`):
   - Prepend `/opt/lib/<dep>/lib64/pkgconfig` (and `lib/pkgconfig`) to `PKG_CONFIG_PATH`.
   - Inject `-I/opt/lib/<dep>/include` into `CFLAGS`/`CXXFLAGS`/`CPPFLAGS` and `-L/opt/lib/<dep>/lib64 -Wl,-rpath,/opt/lib/<dep>/lib64 -Wl,-rpath-link,/opt/lib/<dep>/lib64 -Wl,--disable-new-dtags` into `LDFLAGS`.
   - Set ecosystem-specific override variables when applicable so build scripts do not fall back to `/usr` (e.g., `OPENSSL_DIR` / `AWS_LC_*` / `CURL_CONFIG=/opt/lib/curl/bin/curl-config` / `PG_CONFIG=/opt/lib/libpq/bin/pg_config` / `LIBXML2_DIR` / `RUSTFLAGS` carrying the same `-C link-arg=-Wl,-rpath,...` flags).
   - Provide a dedicated `pip` config (`pip.conf` inside `/opt/lib/python3xx` or explicit build wrapper flags) for wheelhouse/no-binary policy, without mutating global `/etc/pip.conf` used by OS `python3`.
   - Keep `pip` and all Python console scripts **strictly versioned** (`pip3.13`, `pip3.14`, `pip3.15`, etc. — never unversioned `pip`/`pip3`/`python`/`python3`) in both `--without isolated` (`/usr/bin`) and `--with isolated` (`/usr/local/bin` symlinks) modes so parallel Python versions never collide with each other or with the OS Python stack.
3. **Verify every compiled `.so` extension** (both in RPM `%check` via `pkg-checkiso.sh` and for out-of-RPM venv installs):
   - Confirm `DT_RPATH` points to `/opt/lib/<dep>/lib64` (no `DT_RUNPATH` if transitive `/opt/lib` deps are needed, no build-dir RPATHs).
   - Confirm `ldd` resolves `libssl-awslc.so.1` / `libcrypto-awslc.so.1` (or `libssl41.so` / `libcrypto41.so` under `openssl-cs`), `libcurl.so.4`, `libldap.so.2`, `libxml2.so.16`, `libpq.so.5`, etc. from `/opt/lib/` rather than `/lib64/` or bundled wheel `.libs/` directories.
   - This guarantees `mod_wsgi` (inside `httpd`) and standalone Python processes never mix vendored/OS TLS or OpenLDAP libraries with `/opt/lib`.

### 5.6 Package Placement Policy (Isolate vs `/usr` Consumer)

> **Guiding rule:**
> 1. **Libraries & headers only** (`<pkg>-cs`, `<pkg>-cs-libs`, `<pkg>-cs-devel`) → isolate under `/opt/lib/<pkg>/{lib64,include}` with zero `/usr` or `/etc` files, side-by-side with OS (zero conflict).
> 2. **Daemon / CLI (and daemon-bound plugins)** → keep standard OS names and paths (`/usr`, `/etc`, systemd) and **replace** the OS package cleanly (linking isolated deps strictly via `DT_RPATH`, no `/etc/ld.so.conf.d`).
> *(Language ecosystems — PHP and Python — are the intentional dual-mode exception because they are application runtimes that do not replace core OS libraries or daemons; Python is additionally strictly versioned so even `/usr` installs never conflict with OS Python. Perl — `perl-cs` and all Perl modules — is **mandatory isolated** by design and must never replace OS Perl modules.)*

Do **not** isolate consumers/daemons under `/opt/lib` when they cannot coexist with their OS equivalents (systemd units, `/etc/*`, standard `/usr/bin/*` entrypoints). Instead, classify every custom `.xg` spec into one of the buckets below:

| Bucket | Install Prefix | Links `/opt/lib` via `DT_RPATH`? | RPM Metadata / Guard Rules | Examples |
| --- | --- | --- | --- | --- |
| **Pure consumer** (daemons, CLIs; no shared lib used by others) | `/usr` | **Yes** (`use_iso_deps 1`) | `is_library 0`, `iso_check_libdir %{nil}`, no `__provides_exclude_from`; exclude **only** `-cs` dep SONAMEs in `__requires_exclude` | `nginx`, `haproxy`, `memcached`, `git` |
| **Shared library** (consumed by multiple specs or must coexist with OS `lib*.so`) | `/opt/lib/<pkg>` (`-cs` suffix, **mandatory isolated** — no `%bcond_with isolated`) | **Yes** (when it has `-cs` deps) | `is_library 1`, `iso_check_libdir %{buildroot}%{_libdir}`, `__provides_exclude_from ^%{srcprefix}/.*$`, exclude own + dep SONAMEs in `__requires_exclude`, no `%ldconfig_scriptlets`; emits single `<name>-cs-*.src.rpm` | `zlib-ng-cs`, `uriparser-cs`, `lizard-cs`, `gpgme-cs` (+ `gpgmepp-cs`), `poppler-cs`, `freetds-cs` |
| **Core isolated runtime** (must never overwrite OS runtime) | `/opt/lib/<pkg>` (`-cs` suffix, **mandatory isolated**) | **Yes** | Same as shared library; emits single `<name>-cs-*.src.rpm` | `perl-cs` (+ all `perl-cs-<Dist>` modules), `curl-cs`, `openssl-cs`, `aws-lc`, `apr-cs`, `apr-util-cs` |
| **Language ecosystem** (runtime + modules intentionally run side-by-side with OS) | `/usr` (default) or `/opt/lib/<rt>` (`--with isolated`) | **Yes** (when linking `-cs` deps) | **Dual-mode (`%bcond_with isolated`)**: OS pass uses `-ba` (single non-`-cs` `.src.rpm`), isolated pass uses `-bb` (binary `-cs` RPMs only) | `php86` + 48 PHP extensions, `pythonXXX-<pkg>` modules |
| **Hybrid** (ships both a `.so` and CLI tools) | Depends on decision test below | **Yes** | Match whichever bucket the decision test selects | `createrepo_c` → `/usr` consumer; `gpgme` / `poppler` → `-cs` isolated |
| **Split daemon/CLI + isolated libs** (daemon/config/CLI/plugins replace OS package; isolated `-cs-libs` / `-cs-devel` live under `/opt/lib/<pkg>/{lib64,include}`) | `/usr` + `/etc` for daemon/CLI/plugins; `/opt/lib/<pkg>/{lib64,include}` for `.so`/headers (`<pkg>-cs-libs`, `<pkg>-cs-devel`) | **Yes** (pure `DT_RPATH`, **no** `/etc/ld.so.conf.d`) | Set `--libdir=%{srcbase}/<pkg>/%{_lib}` and `--includedir=%{srcbase}/<pkg>/include`, add `-Wl,-rpath,%{srcbase}/<pkg>/%{_lib}` to `LDFLAGS`, split `-cs-libs` and `-cs-devel` subpackages with zero `/etc` or `/usr` files, exclude `^%{srcbase}/<pkg>/%{_lib}/.*$` from `__provides_exclude_from`, exclude own `.so` from `__requires_exclude`, drop `ld.so.conf.d`/`ldconfig`, run `%iso_check_elf` with `--preload-dir` | `freeradius` |

#### Mandatory Isolation vs Dual-Mode Policy (`1 spec = 1 .src.rpm`)
- **C/C++ shared libraries and core runtimes are always mandatory isolated** (no `%bcond_with isolated` toggle). We never want an accidental `rpmbuild -ba SPECS/<lib>-xg.spec` to overwrite `/usr/lib64/*.so` on EL8/EL9/EL10. Removing `%bcond_with isolated` eliminates dead OS-mode `%else` branches and ensures `rpmbuild -ba` natively produces a single `<name>-cs-*.src.rpm` alongside the `-cs` binary RPMs.
- **Language ecosystems (PHP, Python) remain dual-mode** (`%bcond_with isolated` via `php-common.inc`, `python-common.inc`) because both OS (`/usr`) and isolated (`/opt/lib/*`) stacks are intentionally built and run side-by-side (and Python is strictly versioned). To preserve the **1 spec = 1 `.src.rpm`** rule, build the OS pass with `rpmbuild -ba --without isolated` (emits the single non-`-cs` `.src.rpm`) and the isolated pass with `rpmbuild -bb --with isolated` (binary `-cs` RPMs only). Perl (`perl-cs` + all `perl-cs-<Dist>` modules) is **mandatory isolated** and must never replace OS Perl modules.
- **Mandatory-isolated template:** New C/C++ library specs start from [pkg-c-isolation-template-xg.spec](./SPECS/pkg-c-isolation-template-xg.spec), which has no `%bcond_with isolated`.

#### Split Daemon / CLI + Isolated Libs Pattern (Reference: `freeradius-xg.spec`)
Use this pattern when a **daemon or CLI** belongs in `/usr`, `/etc`, and systemd (only one instance runs on the host), while its **shared libraries and loadable plugins** must stay isolated with zero OS linker impact:
1. **Isolate `--libdir` and `--includedir`, split `-cs-libs` / `-cs-devel`:** Point `--libdir` to `%{srcbase}/<pkg>/%{_lib}` and `--includedir` to `%{srcbase}/<pkg>/include` (e.g. `/opt/lib/freeradius/{lib64,include}`), and package them in `<pkg>-cs-libs` and `<pkg>-cs-devel` (with zero `/etc`, `/usr/include`, or `/usr/lib64` files so they coexist side-by-side with OS packages). Keep `%{_sbindir}`, `%{_bindir}`, `%{_sysconfdir}`, systemd units, `/var/log/*`, and daemon `rlm_*` plugins in the main `<pkg>` / `<pkg>-<mod>` packages.
2. **Pure `DT_RPATH` — no `/etc/ld.so.conf.d`:** Prepend `-Wl,-rpath,%{srcbase}/<pkg>/%{_lib}` to `LDFLAGS` after `%iso_setup_env`, remove any `/etc/ld.so.conf.d/*.conf` file, and omit `ldconfig`. Nothing outside the package can accidentally load its `.so` files.
3. **Contain RPM Provides/Requires:** Set `%global __provides_exclude_from ^%{srcbase}/<pkg>/%{_lib}/.*$` and add the package's own private `.so` regex (e.g. `libfreeradius-.*\.so.*`) to `__requires_exclude` so companion subpackages (e.g. `freeradius-utils`) rely on `Requires: <pkg> = %{version}-%{release}` rather than unprovided SONAMEs.
4. **Verify with `%iso_check_elf`:** Set `iso_check_libdir %{nil}` and `iso_preload_dir %{buildroot}%{srcbase}/<pkg>/%{_lib}`. Because all `.so` libraries now live under `%{srcbase}`, no `--no-allow-rpath` exception is needed.
5. **Process-boundary caveat (TLS):** Isolating `.so` paths eliminates filesystem and `ld.so.conf` impact, **not** runtime co-residency inside a single process. If the daemon loads OS-runtime plugins (e.g. `rlm_python3` → OS `python3.13`, `rlm_perl` → OS `libperl`) that pull OS OpenSSL (`OPENSSL_3.0.0` / `OPENSSL_1_1_0`) into the same process as `openssl-cs` (`OPENSSL_4.0.0`), either leave those plugins unloaded, build with `--define 'crypto_lib openssl'`, or link them against the isolated runtime (`python3XX-cs` / `perl-cs`).

#### Decision Test for Hybrid Packages
Ask one question: **“Does any OS package link this package’s `.so` or need an older SONAME / ABI to coexist with it?”**

- **No** (only its own CLI or your `.xg` stack calls it) → Treat as a **`/usr` consumer** linking `-cs` deps via `DT_RPATH`.
  - Keep `%ldconfig_scriptlets` on the `-libs` subpackage and leave the package's own `.so` in normal RPM Provides/Requires (exclude **only** the `-cs` dependencies in `__requires_exclude`).
  - Example: `createrepo_c` — nothing outside `createrepo_c` links `libcreaterepo_c.so.1` (`repoview-cs` invokes the CLI), so installing in `/usr` avoids `/opt/lib/createrepo_c/bin` `PATH` friction while still linking `curl-cs`, `sqlite-cs`, `aws-lc`, `glib2-cs`, `libxml2-cs`, `xz-cs`, `libzstd-cs`, and `rpm-cs`.
- **Yes** (OS packages link it, or an OS subpackage/version mismatch exists) → Isolate the **entire package** (library + companion CLIs) under `/opt/lib/<pkg>` (`-cs` suffix, `--with isolated`) so its CLIs use its own `.so` via `DT_RPATH` and never collide with `/usr/bin/*` or `/usr/lib64/*.so`.
  - Examples: `gpgme-cs` (+ `gpgmepp-cs`) protects EL9's OS `gpgme` stack used by system tooling; `poppler-cs` (`26.12.0`, built without X11/glib on EL9) avoids colliding with OS `poppler-glib-21.01.0`.
  - **Language bindings** (e.g. Python/Perl wrappers): either keep them OS-mode only (as in `gpgme-xg.spec` `--without python` when isolated) or install them into the target runtime's `site-packages`/`vendor_perl` with `DT_RPATH` pointing to `/opt/lib/<pkg>/lib64`.

---

## 6. Operational Considerations

### 6.1 Trust Store & System Crypto Policy
- **CA bundle:** `/opt/lib/curl` is **already** configured with `--with-ca-bundle=/etc/pki/tls/certs/ca-bundle.crt` (verified via `curl-config --ca`). Confirm the same trust store wiring for `/opt/lib/aws-lc`, Python (`SSL_CERT_FILE` / `certifi`), and PHP (`openssl.cafile` / `curl.cainfo`). Isolated stacks do not automatically inherit distro defaults.
- **Crypto policies:** EL8/9/10 `/etc/crypto-policies/` does **not** apply to `/opt/lib/aws-lc`. Manage minimum TLS versions and cipher suites explicitly in `nginx`, `haproxy`, `httpd`, and runtime configs.

### 6.2 Dependency Build Order (DAG)
Rebuild `/opt/lib` in dependency order (especially on `aws-lc` or major library bumps):

```mermaid
flowchart LR
    T0["Tier 0\naws-lc, expat, sqlite,\nlibxml2, libxslt, apr"] --> T1A["Tier 1a\nkrb5, libssh2"]
    T1A --> T1B["Tier 1b\ncyrus-sasl"]
    T1B --> T1C["Tier 1c\nopenldap"]
    T1C --> T2["Tier 2\ncurl, libpq, mariadb-connector-c,\napr-util, cjose, xmlsec1, lasso"]
    T2 --> T3["Tier 3\nperl5 (5.44.x), python313/314/315, php86\n(+ extensions, dual-mode /usr or /opt/lib)"]
    T3 --> T4["Tier 4\nnginx, haproxy, httpd\n(+ mod_perl, mod_php, mod_wsgi)"]
```

### 6.3 CVE & Rebuild Ownership
- Base OS `dnf update` does **not** patch `/opt/lib`. Track security advisories and rebuild schedules explicitly for Tier 0–2 internet/parser libraries (`aws-lc`, `curl`, `openldap`, `krb5`, `libpq`, `expat`, `libxml2`, `sqlite`, `libssh2`) and Tier 3–4 runtimes/proxies.

### 6.4 EL8/EL9/EL10 Build Caveats
- **EL8 buildroot symlink:** On EL8 hosts where `/home/users/builder/rpmbuild` is a symlink to `/usr/src/redhat`, EL8 RPM 4.14's `/usr/lib/rpm/brp-python-bytecompile` skips every file due to `os.path.realpath(path).startswith(build_root)`. `SOURCES/pkg-pybuild.sh` already compensates with `--no-compile` + `compileall -q -f -s "$BUILDROOT" -o 0 -o 1`.
- **C++23 toolchain:** Newer upstream releases such as `nghttp2-1.72.0` use C++23 (`std::expected`, `std::span`) and require a modern GCC toolset (e.g., `gcc-toolset-14`) on EL8/EL9.

---

## 7. `aws-lc` Compatibility Watch-Outs

`/opt/lib` is expected to cover ~90%+ of popular modules cleanly. Known areas to validate early:

| Ecosystem | Likely Smooth | Validate / Watch Out |
| --- | --- | --- |
| **Python** | CPython (`ssl`, `hashlib`), `requests`, `urllib3`, `psycopg`, `python-ldap`, `pycurl`, `mysqlclient` | **`cryptography`** (51.x OpenSSL 3 vs AWS-LC/BoringSSL gating), plus dependents (`paramiko`, `pyOpenSSL`) |
| **PHP 8.6** | `curl`, `ldap`, `pq`, `mysqli`/`pdo_mysql`, `ssh2`, `http`, `oauth`, `redis`, `memcached`, `igbinary`, `msgpack`, `yaml`, `imagick`, `xdebug`, `zip`, `intl` | **`ext/openssl`** (OpenSSL 3-specific APIs, CMS/PKCS#12 edge flags), **`mongodb`** (`libmongoc`), **`grpc`** (check for bundled BoringSSL symbol overlap) |
| **Perl** | `DBD::Pg`, `DBD::MariaDB`/`DBD::mysql`, `Net::LDAP`, `IO::Socket::SSL`, `LWP::Protocol::https` | **`Net::SSLeay`** and **`Crypt::OpenSSL::*`** (`RSA`, `X509`, `EC`, `Bignum`) for legacy structs / `ENGINE` APIs |

General `aws-lc` gaps to expect:
- Removed/stubbed legacy algorithms and APIs (`ENGINE`, `OSSL_PROVIDER`, MD4, Blowfish, RC2/RC4, GOST, SM2/3/4, some legacy PKCS#12 flags).
- Upstream `#if OPENSSL_VERSION_NUMBER` checks that don't handle `OPENSSL_IS_AWSLC`.

---

## 8. Design & Migration Flow

```mermaid
flowchart LR
    A["1. Resolve Open\nDecisions"] --> B["2. Litmus Tests\nagainst /opt/lib/aws-lc"]
    B --> C["3. Standardize Macros\n(common.inc + pkg-checkiso.sh)"]
    C --> D["4. Migrate Runtimes\nperl5 → python313/314/315 → php86"]
    D --> E["5. Verify Modules &\nProxies (nginx, haproxy, httpd,\nmod_perl, mod_php, mod_wsgi)"]
    E --> F["6. Stop Replacing OS Libs\non EL8/9/10"]
```

### Checklist
1. **Run the litmus tests first** before repointing everything:
   - [ ] `python-cryptography` built and smoke-tested against `/opt/lib/aws-lc` (both `--with isolated` and `--without isolated`).
   - [ ] `php-8.6` (`ext/openssl`, `curl`, `ldap`) + `php-pecl-pq` + `php-pecl-http` + `php-pecl-oauth` built against `/opt/lib/{aws-lc,curl,openldap,libpq}` and passing `php -m` with exit code `0`.
   - [ ] `Net::SSLeay` and any required `Crypt::OpenSSL::*` modules verified in `/opt/lib/perl5`.
2. **Standardize `.inc` macros** across `iso-common.inc`, `crypto-common.inc`, `python-common.inc`, `macros.perl-cs.inc` (and future `php-common.inc`) so all custom `.xg` builds (whether `/usr` or `/opt/lib`) use consistent `DT_RPATH`, `PKG_CONFIG_PATH`, CA bundle wiring, `__provides_exclude_from`, `QA_RPATHS=0x0002`, and `pkg-checkiso.sh` checks (plus optional `DT_RUNPATH` rejection).
3. **Expose versioned symlinks only** in `/usr/local/bin/` (and update systemd units / `httpd` configs / shebangs to `/opt/lib/.../bin/...`).
4. **Keep the EL8 fixes already applied**:
   - `unit-xg.spec`: force `node-gyp` to use `/usr/bin/python3.13`.
   - `SOURCES/pkg-pybuild.sh`: always pass `--no-compile` to `pip install` and run `compileall -q -f -s "$BUILDROOT" -o 0 -o 1` unconditionally.
   - `python-pip-xg.spec`: remove legacy `Provides`/`Obsoletes: platform-python-pip`.
   - `python-pygit2-xg.spec`: relax the PyPy/Windows-only `setuptools!=84.2.0,!=84.2.1` exclusion in `%prep`.
5. **Validate every proxy + module set** (`nginx`, `haproxy`, `httpd` with `mod_perl`/`mod_php`/`mod_wsgi`) with `pkg-checkiso.sh`.
6. **Clean up host drift** when ready: remove stale `php84` PECL packages (on EL8), address `40-oci8.ini` if unused (on EL8), retire legacy unversioned symlinks in `/opt/lib/python3/bin/`, and keep EL8/9/10 base OS libraries stock (`openssl`, `openldap`, `libcurl`, `krb5`, `libssh`). *(Note: `/opt/lib/openssl` hosts `openssl-cs-4.1.1-10.el9.xg` — opt-in via `crypto-common.inc` `--define 'crypto_lib openssl-cs'`.)*

---

## 9. Open Decisions

| # | Decision | Context |
| --- | --- | --- |
| 1 | Keep `unit` (`unit-perl`, `unit-python*`, `unit-php`) on the isolated `/opt/lib` stack or keep it strictly on OS libs? | `-Wl,-rpath,/opt/lib/aws-lc/lib64` in `perl-cs` `ExtUtils::Embed ldopts` aligns with the new architecture if `unit` uses the isolated `/opt/lib` stack; it only needs stripping if `unit` is intentionally kept on OS OpenSSL. |
| 2 | Tighten `pkg-checkiso.sh` to reject `DT_RUNPATH`? | Currently line 155 accepts both `RPATH` and `RUNPATH`. Verified 214/214 existing `/opt/lib` tags are `DT_RPATH` (0 `DT_RUNPATH`), so tightening is zero-churn. |

*(Resolved: `/opt/lib/openssl` now hosts `openssl-cs-4.1.1-10.el9.xg` (`libcrypto41.so`/`libssl41.so`, `openssl41.pc`) as an opt-in backend via `crypto-common.inc`; Perl 5.44.x stays at `/opt/lib/perl5`; Python `3.13`/`3.14`/`315` and PHP `8.6` use conditional `--with isolated` / `--without isolated` builds (`/opt/lib/{python313,314,315,php86}` vs `/usr`), all linking the isolated `/opt/lib` C libraries for `mod_perl`/`mod_php`/`mod_wsgi` compatibility.)*

---

## 10. Related Helpers & Documentation

| File | Role |
| :--- | :--- |
| [`SOURCES/iso-common.inc`](./SOURCES/iso-common.inc) | Shared C/C++ isolation directives, `QA_RPATHS=0x0002`, and `%iso_*` lifecycle macros |
| [`SOURCES/crypto-common.inc`](./SOURCES/crypto-common.inc) | Opt-in multi-backend `crypto_lib` selector (`aws-lc` default, `openssl` OS 3.5.x, `openssl-cs` soname 41) |
| [`SOURCES/python-common.inc`](./SOURCES/python-common.inc) | Shared Python RPM lifecycle macros (dual-mode `/usr` vs `/opt/lib/python3xx`) |
| `/etc/rpm/includes/macros.perl-cs.inc` | Isolated Perl 5.44.x (`/opt/lib/perl5`) macros |
| [`SOURCES/pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) | Clean `.la`/`.a` removal and ELF stripping |
| [`SOURCES/pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) | Hermetic `DT_NEEDED`, `DT_SONAME`, `RPATH`, and `ldd` isolation verifier |
| [`SOURCES/pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh) | PEP 517 builder (`--no-binary :all:`, `/opt/py-wheelhouse/<pyver>`, unconditional bytecode compile) |
| [`packaging_README_c.md`](./packaging_README_c.md) | C/C++ `/opt/lib` isolation template & workflow guide |
| [`packaging_README_python.md`](./packaging_README_python.md) | Python RPM packaging template & workflow guide |
