# Python Build System: Unified Modular Orchestrator
**Version**: v2.2.0 (`2026/12/11`)  
**Target Platform**: EL8/9/10 (RHEL/AlmaLinux/Rocky/CentOS) & Debian/Ubuntu  
**Distribution Prefix**: `/opt/lib/python3`

## 1. Application Overview and Objectives

The **Python Build System** (`python_build.sh`) is an infrastructure orchestrator designed to produce isolated, relocatable, production-ready **Python 3.13+ / 3.14+** distributions. It decouples the Python runtime from host OS shared libraries to ensure stability across engineering and data-processing workloads.

### Core Objectives:
*   **Total Binary Isolation**: Link against isolated, custom libraries (**AWS-LC** by default or **OpenSSL v3/v4**, **Expat**, **SQLite**) under `/opt/lib` via `--custom-libs`.
*   **Relocatability**: Embed `$ORIGIN`-first `DT_RPATH` headers (with `RUNPATH` disabled via `--disable-new-dtags`) so `/opt/lib/python3` functions cleanly without `/etc/ld.so.conf.d` entries.
*   **Free-Threading (GIL-less) Support**: Orchestrate Python **3.13+** multi-threaded builds (`--mt`), including `t` binary suffixing, `--disable-gil`, and **MT-Delta Packaging** for side-by-side GIL/MT coexistence.
*   **Unified Lifecycle**: Provide one entry point for both standalone `.tar.xz` builds and `rpmbuild` `--step` invocations.
*   **Strict Integrity Auditing**: Run `inspect_python.py` (`30` base modules, `32` on Python `3.14+`), `readelf` RPATH checks, and `BUILDROOT` leak scans before packaging.
*   **IT Business Ready**: Ship with a curated bundle of **13 PyPI packages** (including **Cython**, **CFFI**, and **pip-tools**) and `pathfix.py` shebang rewriting.

---

## 2. Architecture and Design Choices

### 2.1 Centralized Configuration Registry (`CONF`)
The script uses an associative array (`CONF`) as the single source of truth (`SRC_BASE=/usr/src/redhat`, `DISTRIB_BASE=/opt/done`, `TARGET_BASE=/opt/lib`, `SHELL_BUILDUSER=builder`, `PLATLIBDIR=lib64`, `PYREPO_URL=https://www.python.org/ftp/python`).
*   **Advantage**: Prevents scattered globals and guarantees all lifecycle phases (`prep`, `compile`, `install`, `bootstrap`, `validate`, `package`) share consistent derived paths (`PV`, `PBV`, `PBVT`, `ARCHIVE_PATH`).

### 2.2 Relocatable Isolation Strategy (`$ORIGIN` & Per-Module RPATHs)
Under `--custom-libs`, `compile()` uses a strict `DT_RPATH` layout with **no `..` segments** (for `pkg-checkiso.sh` compliance):
*   **Global `LDFLAGS`**: Appends `-Wl,-rpath,'$$ORIGIN'`, `-Wl,-rpath,/opt/lib/python3/lib64`, and `-Wl,-z,origin`.
*   **Module-Scoped Flags**: Exports `LIBEXPAT_CFLAGS`/`LIBEXPAT_LDFLAGS`, `LIBSQLITE3_CFLAGS`/`LIBSQLITE3_LIBS` (with `-Wl,-rpath` and `-Wl,-rpath-link` to `/opt/lib/expat/lib64` and `/opt/lib/sqlite/lib64`), and `OPENSSL_INCLUDES`/`OPENSSL_LDFLAGS`/`OPENSSL_LIBS` alongside `--with-openssl-rpath=/opt/lib/<tls_dir>/lib64` so dependency RPATHs stay isolated to their extensions.
*   **Versioned OpenSSL `.pc` Overlay**: When `--ssl-provider=openssl` or `openssl4` is selected and `openssl.pc` is absent (e.g., `openssl36.pc` / `openssl41.pc`), `compile()` creates temporary symlinks in `.iso_pkgconfig/` and removes them after `make`.

### 2.3 Compiler and Linker Specifications (`CFLAGS`/`LDFLAGS`)
*   **Environment Scrubbing**: Unsets `PYTHONPATH`, `PYTHONHOME`, `LD_PRELOAD`, and `LIBS` before configuring so host or `iso-common.inc` variables cannot leak.
*   **Deduplication (`append_unique`)**: Merges compiler and linker flags using namerefs and literal token checks (preserving `$$ORIGIN` without shell expansion). Strips `-O2` from inherited `CFLAGS` to protect Python's `-O3` PGO, and filters duplicate `/opt/lib` `-L`/`-rpath`/`-rpath-link` flags from inherited `LDFLAGS`.
*   **Hardening `LDFLAGS`**: Applies `-Wl,-Bsymbolic`, `-Wl,-z,relro`, `-Wl,-z,now`, `-Wl,-s`, and `-Wl,--disable-new-dtags` (forcing `DT_RPATH` rather than `DT_RUNPATH`).

> [!IMPORTANT]
> **Technical Note: Why `DT_RPATH` + `--disable-new-dtags` Matters**
> Without `--disable-new-dtags`, modern linkers emit `DT_RUNPATH`, which can be preempted or bypassed for transitive libraries and behaves differently than `DT_RPATH`. Putting `$ORIGIN` first in `DT_RPATH` followed by `/opt/lib/python3/lib64` (and per-extension `/opt/lib/<dep>/lib64`) ensures Python and its C-extensions never fall back to host OS `/usr/lib64` libraries and require no `/etc/ld.so.conf.d` files.

### 2.4 Python Configuration Strategy (`./configure`)
`compile()` runs `make clean` and executes `./configure` with the following flags:

| Flag | Purpose | Architect Note |
| :--- | :--- | :--- |
| `--enable-optimizations` | Triggers PGO and LTO | `prep()` sets `PROFILE_TASK='-V'` to accelerate PGO profiling without running the full test suite. |
| `--prefix` / `--libdir` | `/opt/lib/python3` & `.../lib64` | Version-neutral root paired with `--with-platlibdir=lib64`. |
| `--disable-test-modules` | Lean binary footprint | Omits Python's stdlib `test` suite. |
| `--with-ensurepip=no` | Deferred isolated `pip` | Disabled at configure time; `install()` manually invokes staged `python -I -m ensurepip --default-pip` under `LD_PRELOAD`. |
| `--enable-ipv6 --enable-shared` | Network & shared `libpython` | Required for extension modules and `$ORIGIN` linking. |
| `--with-dbmliborder=gdbm:ndbm` | Deterministic DBM backend | Prevents accidental host DBM resolution drift. |
| `--enable-loadable-sqlite-extensions` | SQLite extensions | Enables loadable extension support in `_sqlite3`. |
| `--with-system-expat` | Isolated Expat linking | Links against `/opt/lib/expat` when `--custom-libs` is active. |
| `--with-system-libmpdec` | System/isolated `mpdecimal` | Links `_decimal` against `mpdecimal-devel`. |
| `--with-computed-gotos` | Faster bytecode dispatch | Enables computed goto threading in CPython's eval loop. |
| `--with-lto` | Link-Time Optimization | Serializes cross-unit optimizations at link time. |
| `--with-ssl-default-suites=openssl` | Cipher suite defaults | Applied under `--custom-libs` together with `--with-openssl-rpath=/opt/lib/<tls_dir>/lib64`. |
| `--without-static-libpython` | Dynamic-only linkage | Avoids bulky `libpython*.a` static archives. |
| `--disable-gil` | Free-Threading (`--mt`) | Applied on Python 3.13+ when `--mt` is enabled. |

### 2.5 Modular Phase Separation
1.  **`check_dependencies`**: Verifies/installs host packages via `dnf` or `apt-get` (skipped automatically when `RPM_BUILD_ROOT` is set or `--no-deps` is passed).
2.  **`prep`**: Downloads `Python-<PV>.tar.xz` via `wget -qN` (skipped in RPM mode), extracts to `BUILD/`, patches `PROFILE_TASK`, forces `--disable-new-dtags`, deletes `*.exe`, applies **AWS-LC** (`NID_blake2b512` -> `NID_sha512`, `PySSL_HAVE_POST_HS_AUTH`) and **OpenSSL 4.0** (`_ssl_data_40.h`, `got_eof_error`) compatibility patches, downgrades `AC_PREREQ([2.7x])` to `2.69` if host `autoconf < 2.71`, and runs `autoconf && autoheader`.
3.  **`compile`**: Scrubs environment, configures `pkg-config` / `.iso_pkgconfig` / `LDFLAGS`, runs `./configure`, and compiles with `make -j "$(nproc)"`.
4.  **`install`**: Stages via `make install DESTDIR=...`, bootstraps `pip` via isolated `ensurepip`, copies `pygettext.py`, `msgfmt.py`, and `pathfix.py` (with GIL symlinks), and executes `pathfix` (`-i /opt/lib/python3/bin/python<PBVT> -pn`).
5.  **`bootstrap`**: Installs the 13 PyPI packages using `-I -m pip install --upgrade --ignore-installed` with `LD_PRELOAD` isolation, recompiles `.pyc` via `compileall -f -d`, versions/symlinks 12 CLI tools, strips `INSTALL_BASE` prefixes via `sed`, and calls `cleanup_mt_delta` for `--mt` builds.
6.  **`validate`**: Verifies `readelf -d` has no `${SRC_BASE}` RPATH leaks, runs `inspect_python.py -I --verbose [--custom-libs] --ssl-provider=...` under `LD_PRELOAD`, and `grep`s `INSTALL_BASE` for leftover staging path leaks.
7.  **`package`**: Creates `.tar.xz` atomically (`tmp.$$` -> `mv -f`) in `/opt/done/` and optionally removes `PYTHON_SOURCE` and `INSTALL_BASE` when `--purge` is enabled.

### 2.6 IT Business Bundle: The 13-Module Core & 12 Versioned CLI Tools
During `bootstrap()`, the orchestrator installs **13 PyPI packages**:
- **Packaging Core:** `pip`, `setuptools`, `wheel`, `build`, `installer`
- **Connectivity & Environment:** `requests`, `certifi`, `virtualenv`, `python-dateutil`, `packaging`
- **Engineering & Extensions:** `pip-tools`, `cython`, `cffi`

And versions **12 CLI binaries** (`pip`, `wheel`, `virtualenv`, `cython`, `cythonize`, `cygdb`, `pip-compile`, `pip-sync`, `pyproject-build`, `normalizer`, `idna`, `cffi-gen-src`) to `<tool><PBVT>` (creating `<tool>` and `<tool>3` symlinks for GIL builds only).

### 2.7 Dynamic Libraries (Isolated Core)
*   **`libpython3.1x.so.1.0`** (`libpython3.1xt.so.1.0` for `--mt`).
*   **TLS Provider (`--ssl-provider`)**: `aws-lc` under `/opt/lib/aws-lc/lib64` (default) or `openssl` (`openssl` / `openssl4`) under `/opt/lib/openssl/lib64`.
*   **`libexpat.so`** (under `/opt/lib/expat/lib64`), **`libsqlite3.so`** (under `/opt/lib/sqlite/lib64`), plus system **`libz`**, **`libbz2`**, **`liblzma`**, **`libmpdec`**.

### 2.8 Dynamic Distribution Detection & Identification
Derives `CONF[DISTRIB]` (e.g., `el8`, `el9`, `el10`) in order:
*   **Tier 1**: `--distrib=<d>` CLI override (leading `.` stripped).
*   **Tier 2**: `/etc/distrib` file contents.
*   **Tier 3**: Parses `VERSION_ID` from `/etc/os-release` and prefixes with `el` (or `unknown` with a warning).

### 2.9 Identity Governance (`SHELL_BUILDUSER`) & Resilience
*   **Identity Check**: In standalone mode (`RPM_BUILD_ROOT` unset), warns if the current user differs from `SHELL_BUILDUSER` (`builder`) rather than aborting.
*   **Safety & Logging**: Enforces `set -euo pipefail`, registers `trap cleanup EXIT`, and tees full `stdout`/`stderr` to `/opt/done/python-<PV>[-GIL|-MT]-build-<DISTRIB>-YYYYMMDD.log` when `--step=all`.
*   **MT-Delta Policy (Python 3.13+)**: `cleanup_mt_delta()` removes non-`PBVT` binaries/symlinks, non-`t` stdlib/include dirs, `libpython3.so`, shared `.pc` files, `etc/ld.so.conf.d`, and `share/` so MT archives overlay cleanly on GIL installations.

---

## 3. Pre-Execution Requirements (Environment Isolation)

`compile()` automatically unsets `PYTHONPATH`, `PYTHONHOME`, `LD_PRELOAD`, and `LIBS`, and `install()`/`bootstrap()`/`validate()` explicitly pass `-I` and `LD_PRELOAD` for staged isolation. For clean standalone invocations, run as `builder` and sanitize caller variables:
```bash
unset PYTHONPATH PYTHONHOME LD_PRELOAD LIBS
```

---

## 4. Data Flow and Control Logic

### 4.1 Operational Flow

```mermaid
graph TD
    A["CLI Input / rpmbuild"] --> B["main -> parse_args -> setup_globals"]
    B --> C{"--step=all?"}
    C -- "Yes" --> D["Tee Output to BUILD_LOG -> check_dependencies -> prep -> compile -> install -> bootstrap -> validate -> package"]
    C -- "Specific Step" --> E["Run Single Phase: prep | compile | install | bootstrap | validate | package"]
    D --> F{"Exit Status"}
    E --> F
    F -- "Non-Zero" --> G["trap cleanup EXIT"]
    F -- "0 & --step=all/package" --> H["Archive: python-<PV>[-GIL|-MT]-binaries-<DISTRIB>-<ARCH>.tar.xz"]
```

### 4.2 Control Logic: The Validation Gate (`validate`)
1.  **Binary Header RPATH Check**: Scans `python<PBVT>` with `readelf -d` to reject any `${SRC_BASE}` RPATH leak.
2.  **Deep Auditor (`inspect_python.py`)**: Runs `"$python_bin" -I inspect_python.py --verbose [--custom-libs] --ssl-provider=<provider>` with `PYTHONHOME`, `LD_LIBRARY_PATH`, and staged `LD_PRELOAD`.
3.  **Text Leak Scan**: Runs `grep -rI "${CONF[INSTALL_BASE]}" "${target_root}"` to ensure `BuildRoot` paths do not remain in scripts, `.pc` files, or sysconfig metadata.

---

## 5. Dependencies

### 5.1 Host Packages (DNF / Translated to APT on Debian/Ubuntu)
Verified by `check_dependencies()`:
*   **Compiler & Build Tools**: `autoconf`, `automake`, `binutils` (`readelf`), `gcc`, `git-core`, `make`, `pkgconf-pkg-config`, `wget`, `tar`, `sudo` (if missing packages require install).
*   **System Headers & Libraries**: `bzip2-devel`, `gdbm-devel`, `glibc-devel`, `libffi-devel`, `libuuid-devel`, `libzstd-devel`, `mpdecimal-devel`, `ncurses-devel`, `readline-devel`, `tcl-devel`, `tk-devel`, `xz-devel`, `zlib-ng-devel`.
*   **Custom Isolated Libraries (`--custom-libs`)**: `aws-lc-devel` (when `--ssl-provider=aws-lc`) or `openssl-cs-devel` (when `openssl`/`openssl4`), plus `expat-cs-devel` and `sqlite-cs-devel`.

### 5.2 Companion Scripts & Optional Headers (`SOURCES/`)
*   **`inspect_python.py`**: Deep 7-tier isolation and functional auditor executed during `validate()`.
*   **`pathfix.py`**: Transactional shebang updater executed during `install()` and copied into `<prefix>/bin`.
*   **`ssl_data_40.h`** *(optional)*: Copied to `Modules/_ssl_data_40.h` during `prep()` for OpenSSL 4.0 compatibility on Python 3.13/3.14.

---

## 6. Command Line Arguments

| Argument | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `--python-version=<v>` | String | **REQUIRED** | Target Python version (e.g., `3.13.15`, `3.14.0`). |
| `--ssl-provider=<p>` | Enum | `aws-lc` | Isolated TLS provider under `/opt/lib`: `aws-lc`, `openssl`, or `openssl4`. |
| `--openssl-version=<v>` | String | *(ignored)* | Optional legacy flag retained for compatibility (`pkg-config` auto-detects). |
| `--custom-libs` | Flag | `false` | Link against isolated TLS (`--ssl-provider`), Expat, and SQLite under `/opt/lib`. |
| `--step=<phase>` | Enum | `all` | Execute a single phase: `prep`, `compile`, `install`, `bootstrap`, `validate`, or `package`. |
| `--all` | Flag | *(sets `all`)* | Explicitly sets `--step=all` (default behavior). |
| `--purge` | Flag | `false` | Delete `PYTHON_SOURCE` and `INSTALL_BASE` after packaging. |
| `--no-deps` | Flag | `false` | Skip `dnf`/`apt-get` dependency checks (auto-enabled when `RPM_BUILD_ROOT` is set). |
| `--mt` | Flag | `false` | Enable Free-Threading (`--disable-gil`, `t` suffix, MT-Delta packaging) for Python 3.13+. |
| `--distrib=<d>` | String | *(Auto)* | Override distribution tag (e.g., `el9`, `el10`). |
| `--help` | Flag | `false` | Print CLI usage summary and exit `0`. |

---

## 7. Detailed Usage Examples

### 7.1 Standard Production Build (AWS-LC Default)
Generate a fully isolated, relocatable Python 3.13 distribution with cleanup:
```bash
./python_build.sh --python-version=3.13.15 --custom-libs --purge --all
```

### 7.2 OpenSSL 4.x Build (Explicit Provider)
Build Python 3.14 linked against isolated OpenSSL 4.x under `/opt/lib/openssl`:
```bash
./python_build.sh --python-version=3.14.0 --custom-libs --ssl-provider=openssl4 --all
```

### 7.3 Free-Threading (MT) Delta Build
Build a GIL-less Python 3.14t overlay archive (Python 3.13+ supported):
```bash
./python_build.sh --python-version=3.14.0 --mt --custom-libs --all
```

### 7.4 Specialized Development & Validation
```bash
# Recompile local BUILD changes only
./python_build.sh --python-version=3.13.15 --custom-libs --step=compile

# Re-run validation gate against staged BUILDROOT
./python_build.sh --python-version=3.13.15 --custom-libs --step=validate
```

---

## 8. RPM Integration Reference (`%spec`)

Minimal reference showing how an RPM `.spec` delegates lifecycle steps to `python_build.sh` (relying on `DT_RPATH` with no `/etc/ld.so.conf.d` files):

```spec
Name:           python-cs
Version:        3.13.15
Release:        1%{?dist}
Summary:        Isolated, Relocatable Python Distribution
License:        PSF-2.0
URL:            https://www.python.org/

BuildRequires:  autoconf, automake, binutils, gcc, make, pkgconf-pkg-config
BuildRequires:  aws-lc-devel, expat-cs-devel, sqlite-cs-devel
BuildRequires:  bzip2-devel, gdbm-devel, glibc-devel, libffi-devel, libuuid-devel
BuildRequires:  libzstd-devel, mpdecimal-devel, ncurses-devel, readline-devel
BuildRequires:  tcl-devel, tk-devel, xz-devel, zlib-ng-devel

%description
Fully isolated and relocatable Python distribution under /opt/lib/python3
with 13 pre-installed PyPI packages and DT_RPATH library isolation.

%prep
%{_sourcedir}/python_build.sh --python-version=%{version} --step=prep

%build
%{_sourcedir}/python_build.sh --python-version=%{version} --custom-libs --ssl-provider=aws-lc --step=compile

%install
%{_sourcedir}/python_build.sh --python-version=%{version} --custom-libs --ssl-provider=aws-lc --step=install
%{_sourcedir}/python_build.sh --python-version=%{version} --custom-libs --ssl-provider=aws-lc --step=bootstrap

%check
%{_sourcedir}/python_build.sh --python-version=%{version} --custom-libs --ssl-provider=aws-lc --step=validate

%files
%defattr(-,builder,users,-)
/opt/lib/python3/
```

---

## 9. Mode-Based Governance & Execution Playbook

| Lifecycle Archetype | Governance | Primary Invocation Example | Primary Artifacts | Technical Alignment |
| :--- | :--- | :--- | :--- | :--- |
| **Production RPM (GIL)** | Spec-Governed | `rpmbuild -bb python-cs.spec` | `python-cs` RPM | Standard GIL base distribution under `/opt/lib/python3`. |
| **Production RPM (MT)** | Spec-Governed | `rpmbuild -bb --with mt ...` | `python-cs-mt` RPM | Parallel Free-Threading overlay (`3.13+`) using `cleanup_mt_delta`. |
| **Standalone (GIL / MT)** | Standalone | `./python_build.sh --python-version=... --custom-libs --all` | `.tar.xz` Archive in `/opt/done` | Rapid iteration and portable archive generation. |

---

## 10. Debian/Ubuntu Packaging Portability

`python_build.sh` and `inspect_python.py` both include built-in Debian/Ubuntu support:
*   **Dependency Mapping**: `check_dependencies()` translates RedHat package names (`glibc-devel` -> `libc6-dev`, `pkgconf-pkg-config` -> `pkg-config`, `git-core` -> `git`, `libuuid-devel` -> `uuid-dev`, `zlib-ng-devel` -> `zlib1g-dev`, `*-devel` -> `lib*-dev`) and installs via `apt-get`.
*   **Multiarch Audit (`inspect_python.py`)**: Detects `/etc/debian_version` when `/etc/redhat-release` is absent, adjusts `PLATLIBDIR` expectations to `lib`, and adds `/usr/lib/x86_64-linux-gnu/` and `/lib/x86_64-linux-gnu/` to `FORBIDDEN_SYSTEM_PATHS`.
*   **Unified Symlink Pattern**: Debian packaging (`debian/rules`) can invoke the exact same `python_build.sh` `--step` targets with `--distrib` and `--custom-libs` / `--ssl-provider` flags as RPM builds.
