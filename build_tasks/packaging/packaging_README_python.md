# Enterprise Python RPM Packaging Framework Guide
### Unified EL8+ Python Packaging (Non-Isolated `/usr`, Isolated `/opt/lib/pythonXXX`, Legacy `setup.py` & Modern PEP 517, Pure & Binary Extensions)

This guide provides a comprehensive technical manual for building, verifying, and deploying **Python** libraries, CLI tools, native C/Cython/CFFI/Rust extensions, and systemd daemons across **Enterprise Linux 8/9/10+** (`RHEL`, `CentOS Stream`, `Rocky`, `Alma`) and multiple concurrent Python runtimes (`3.13`, `3.14`, `3.15+`) from a unified RPM build workspace.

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
   - [Complete Python `TEMPLATE` Objects Catalog](#complete-python-template-objects-catalog)
   - [New Python RPM Implementation Flow (Sequence Diagram)](#new-python-rpm-implementation-flow-sequence-diagram)
   - [Build, Dependency Discovery & Verification Sequence Diagram](#build-dependency-discovery--verification-sequence-diagram)
4. [Performance and Scalability](#4-performance-and-scalability)
   - [Build Execution & Bytecode Pipeline](#build-execution--bytecode-pipeline)
   - [Multi-Version Python Matrix & Binary Coexistence](#multi-version-python-matrix--binary-coexistence)
   - [Multi-Python Architecture Principles & Spec Category Structure](#multi-python-architecture-principles--spec-category-structure)
   - [Package Distribution Release Channels](#package-distribution-release-channels)
   - [Compiler, Linker & Extension Flags](#compiler-linker--extension-flags)
   - [Wheel & Metadata Determinism](#wheel--metadata-determinism)
5. [Dependencies](#5-dependencies)
   - [Core Toolchain & Utilities](#core-toolchain--utilities)
   - [Automatic Dependency Discovery Matrix (`pkg-pydeps.py`)](#automatic-dependency-discovery-matrix-pkg-pydepspy)
   - [EL8 / EL9 / EL10 Cross-Release Portability Matrix](#el8--el9--el10-cross-release-portability-matrix)
   - [Package Dependency Chart](#package-dependency-chart)
6. [Security Architecture](#6-security-architecture)
   - [Deployment Privilege Separation (Root vs Admin Owner vs Service Account)](#deployment-privilege-separation-root-vs-admin-owner-vs-service-account)
   - [Hybrid Operating Model: `sitearch` RPMs + `sitelib` Non-Root `pip`](#hybrid-operating-model-sitearch-rpms--sitelib-non-root-pip)
   - [Isolated C Cryptographic & Native Library Integration (`/opt/lib`)](#isolated-c-cryptographic--native-library-integration-optlib)
   - [Sandboxing & Hardening Baseline (`template.service`)](#sandboxing--hardening-baseline-templateservice)
   - [Security Architecture Diagram](#security-architecture-diagram)
7. [Security Assessment](#7-security-assessment)
   - [Hermetic Build Enforcement vs Controlled Build Isolation](#hermetic-build-enforcement-vs-controlled-build-isolation)
   - [Secret Management & Configuration Security](#secret-management--configuration-security)
   - [ELF Verification & Shared Library Leak Prevention (`pkg-checkiso.sh`)](#elf-verification--shared-library-leak-prevention-pkg-checkisosh)
   - [Host Integrity & Buildroot Cleanliness (`pkg-pyverify.sh`)](#host-integrity--buildroot-cleanliness-pkg-pyverifysh)
8. [Code Quality & Best Practices Review](#8-code-quality--best-practices-review)
9. [Command Line Arguments & Configuration Toggles](#9-command-line-arguments--configuration-toggles)
   - [RPM Spec `%bcond` Build Condition Flags](#rpm-spec-bcond-build-condition-flags)
   - [Python Spec Configuration Toggles (`pkg-python-template-xg.spec`)](#python-spec-configuration-toggles-pkg-python-template-xgspec)
   - [`pkg-pydeps.py` CLI Options](#pkg-pydepspy-cli-options)
   - [`pkg-pybuild.sh` Subcommands & Options](#pkg-pybuildsh-subcommands--options)
   - [`pkg-pyverify.sh` Options](#pkg-pyverifysh-options)
   - [`pkg-pymatrix.sh` Multi-Version Runner](#pkg-pymatrixsh-multi-version-runner)
   - [`pkg-make.sh --platform python` Scaffold Generator Options](#pkg-makesh---platform-python-scaffold-generator-options)
     - [Template Architecture Tree](#template-architecture-tree)
     - [Template Files & Operational Roles](#template-files--operational-roles)
     - [Scaffold Generation Workflow Diagram](#scaffold-generation-workflow-diagram)
     - [`pkg-make.sh` Python Options Table](#pkg-makesh-python-options-table)
10. [Step-by-Step Packaging & Deployment Examples](#10-step-by-step-packaging--deployment-examples)
    - [Quick Start: Automated Generation via `pkg-make.sh`](#quick-start-automated-generation-via-pkg-makesh)
    - [Scenario A: Pure-Python Library / Tool (`noarch`)](#scenario-a-pure-python-library--tool-noarch)
    - [Scenario B: Binary C / Cython Extension Package (`arch`)](#scenario-b-binary-c--cython-extension-package-arch)
    - [Scenario C: Isolated Python Stack (`/opt/lib/pythonXXX`) & Isolated C Dependencies](#scenario-c-isolated-python-stack-optlibpythonxxx--isolated-c-dependencies)
    - [Scenario D: Standalone Bundled App Daemon (`/opt/<app>` + Systemd)](#scenario-d-standalone-bundled-app-daemon-optapp--systemd)
    - [Deployment & Verification Guide](#deployment--verification-guide)

---

## 1. Application Overview and Objectives

Maintaining enterprise Python RPMs across modern Python releases (`3.13`, `3.14`, `3.15+`) and multiple Enterprise Linux majors (`EL8`, `EL9+`) presents four recurring failure modes in hand-written specs:
1. **Fragile Host Mutation**: Legacy packaging helpers ran `sudo pip install --upgrade ...` during `%prep`, corrupting host `site-packages` outside the RPM database.
2. **Stale Manual Dependency Lists**: Hand-maintained `BuildRequires:` and `Requires:` drifted out of sync with upstream `pyproject.toml`, `setup.cfg`, and `setup.py` changes, or silently ignored Python-version environment markers (`python_version < "3.14"`).
3. **Single-Version Lock-In & Script Collisions**: Hardcoding `/usr/bin/python3.13` and unversioned `/usr/bin/<tool>` paths prevented parallel installation of multiple Python stacks.
4. **Inability to Isolate Runtimes & Native Cryptography**: Standard `/usr` RPM layouts did not support non-root service/admin ownership under `/opt/lib/pythonXXX` or dynamic linking against `/opt/lib` libraries (`libgit2-cs`, OpenSSL vs `aws-lc`).

This framework solves all four through a **DRY, hermetic, template-driven Python RPM stack** built around:

1. **Unified Shared Macros ([`python-common.inc`](./SOURCES/python-common.inc))**:
   Single `%include %{_xg_tpl_src}/python-common.inc` engine calculating `pyver`, `py_prefix`, `python3_sitelib`/`sitearch`, `QA_RPATHS`, `BuildRequires`, `%generate_buildrequires`, `%py_pep517_build`, `%py_pep517_install`, and systemd daemon lifecycle macros from declarative toggles. (Requires the one-time host bootstrap: `/usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh`.)
2. **Dual Runtime & Deployment Topologies (Non-Isolated, Isolated, Bundled)**:
   - **Shared `/usr` (`pythonXXX-<pkg>`)**: Installs into `/usr/lib*/pythonX.Y/site-packages` cleanly alongside other Python versions (`--define "pyver 3.14"`).
   - **Isolated `/opt/lib/pythonXXX` (`pythonXXX-cs-<pkg>`, `--with isolated`)**: Installs into `/opt/lib/pythonXXX` with optional non-root admin ownership (`py_owner` / `py_group`), custom `compileall` stripping, and `%__pythondist_path` integration.
   - **Bundled Standalone Application (`/opt/<name>`, `is_bundled_app 1`)**: Provisions a self-contained venv under `/opt/<name>` plus optional hardened systemd daemon units (`is_daemon 1`).
3. **Static AST & TOML Dependency Engine ([`pkg-pydeps.py`](./SOURCES/pkg-pydeps.py))**:
   Safely inspects `pyproject.toml` (PEP 517/621/635/735), `setup.cfg`, `setup.py` (via two-pass safe AST evaluation—never executing untrusted `setup.py` code), and `Cargo.toml` to evaluate PEP 508 markers for any target Python version.
4. **Multi-Version Binary Versioning & Hygiene ([`pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh), [`pkg-pyverify.sh`](./SOURCES/pkg-pyverify.sh))**:
   Builds PEP 517 wheels strictly offline (`--no-deps --no-index --no-build-isolation` by default), versions console scripts cleanly (`<tool>-<pyver>` + `<tool><pyver>` symlink, updating `.dist-info/RECORD`), verifies `.pyc` buildroot cleanliness, and smoke-imports installed modules (`.py`, `.cpython-*.so`, `.abi3.so`).

### Operational Governance Policy (`pythonXXX` vs `pythonXXX-cs`)

- **Non-Isolated (`/usr`, `pythonXXX`) — Strictly RPM-Managed:** System `/usr/bin/pythonX.Y` and `/usr/lib*/pythonX.Y/site-packages` remain `root:root` and managed exclusively via `rpm`/`dnf` (`EXTERNALLY-MANAGED`). Ad-hoc `pip install` into `/usr` is prohibited so OS packages and system tooling remain deterministic.
- **Isolated (`/opt/lib/pythonXXX`, `pythonXXX-cs`) — Portable `sitearch` RPMs + Non-Root `sitelib` `pip`:** Complex binary `sitearch` packages (`pyyaml`, `cryptography`, `cffi`, `pynacl`, `pygit2`, etc.) are compiled once on the build host and deployed as portable `pythonXXX-cs-*` RPMs (eliminating compilers and `-devel` headers from target servers), while pure-Python `sitelib` application dependencies can be installed freely without `root` by `py_owner` (or app users inside `--system-site-packages` venvs) via `pip`.

---

## 2. Architecture and Design Choices

### Architectural Design Choices

* **RPM-Only Native Packaging for Python**:
  Unlike static Go/Rust binaries, Python packages couple tightly to ABI-versioned CPython bytecode (`python(abi) = X.Y`), C extensions (`cpython-XY-*.so`), and distribution C libraries (`libyaml`, `libsodium`, `libffi`, OpenSSL). Native EL RPMs with `%__pythondist_provides` / `%__pythondist_requires` provide full ABI and `pythonX.Ydist(...)` solver guarantees.
* **Hermetic PEP 517 Wheel Workflow (`pip wheel` + `pip install`)**:
  Direct `python setup.py install` is deprecated upstream and omits `.dist-info` metadata needed by EL9 RPM dependency generators. Building an intermediate wheel in `.rpm-wheels/` and installing it with `--no-deps --no-index --no-build-isolation --ignore-installed` works identically for legacy `setup.py`, `setuptools`, `flit_core`, `cython`, `cffi`, and `maturin`.
* **Safe AST Static Analysis vs Code Execution in `pkg-pydeps.py`**:
  Executing `setup.py egg_info` inside `%generate_buildrequires` fails when `setup.py` imports uninstalled build dependencies (`setuptools`, `Cython`, `cffi`) or runs side effects. [`pkg-pydeps.py`](./SOURCES/pkg-pydeps.py) uses Python's `tomllib`, `configparser`, and a bounded AST resolver (`_SetupAstResolver`) to extract `setup()` metadata hermetically without running upstream code.
* **Three-Tier Dependency & Build Isolation Policy (Python Equivalent of `cargo` / `go get`)**:
  Packaging every PyPI package as an RPM is neither practical nor required. Dependencies split cleanly across three tiers, and `pyproject-rpm-macros` is intentionally **not** required:
  1. **Build-Only Backends (`[build-system].requires`)**: Packages used only during `%build` (`maturin`, `flit_core`, `hatchling`, `setuptools-scm`) do **not** need RPM packaging when `allow_isolated_build 1` is selected (ephemeral `/tmp` build venv discarded after `%build`, or air-gapped via `/opt/py-wheelhouse/<pyver>`). Strict offline `--no-deps --no-index --no-build-isolation` (`allow_isolated_build 0`) remains the default when backends are RPM-packaged.
  2. **Shared `site-packages` RPMs (`is_bundled_app 0`, default)**: Runtime Python dependencies (`cffi`, `cryptography`, `packaging`), native C `-devel` libraries, and `--with tests` dependencies remain **strict show-stoppers** fulfilled by RPMs cleanly via `/usr/lib/rpm/fileattrs/pythondist.attr` and `%generate_buildrequires` (EL8 `%py_check_buildrequires`), with zero host mutation.
  3. **Bundled Standalone App RPMs (`is_bundled_app 1`, `/opt/<app>`)**: For self-contained daemons or CLIs with large PyPI closures, `pip` acts like static `cargo`/`go get`, installing the runtime closure into `/opt/%{srcname}` cleanly outside `/usr/lib*/python*` and outside `pythondist.attr` discovery.
* **Standard `%bcond_with` / `%bcond_without` Build Conditionals**:
  Specs use RPM `%bcond` macros (`isolated`, `tests`, `docs`, `auto_br`, `auto_req`, and optional package-specific toggles such as `wheel_subpkg` or `isolated_build`) rather than raw `with_*` variables so `rpmbuild --with/--without` overrides work uniformly.
  > **Important EL9 Macro Reservation:** Never name a `%bcond_without` flag `bootstrap` when `bootstrap` is enabled by default—EL9's `%{?dist}` macro appends `~bootstrap` to `Release:` whenever `%{with bootstrap}` evaluates true. Use explicit names such as `wheel_subpkg` or `skip_wrapper_patch`.
* **No Host `sudo` / Site-Packages Mutation**:
  The legacy `/opt/scripts/python_buildenv.sh` helper has been fully retired. Build tools must come from RPM `BuildRequires` (or a controlled local wheelhouse `/opt/py-wheelhouse/<pyver>` / ephemeral venv when `allow_isolated_build 1` is explicitly chosen for unpackaged build-only backends like `maturin` or `flit_core`).

### Assumptions & System Prerequisites

* **One-Time Host Bootstrap Prerequisite**: Run [`SOURCES/bootstrap/install.sh`](./SOURCES/bootstrap/install.sh) once per build host to install [`SOURCES/bootstrap/macros.cs-template`](./SOURCES/bootstrap/macros.cs-template) to `/etc/rpm/macros.cs-template` (defining `%{_xg_tpl_root}`, `%{_xg_tpl_src}`, and `%{_xg_tpl_spec}`). The script also always removes stale `/etc/rpm/includes/macros-cs.inc` and warns if any `/etc/rpm/includes/*.inc` (e.g., `macros.perl-cs.inc`) still references it. Shared helpers load directly from `%{_xg_tpl_src}` and must not be copied into `TOPDIR/SOURCES/` (enforced by `pkg-lint.sh` Stage `[2/4]`, which also checks `pkg-lint.sh` itself and validates `/etc/rpm/macros.cs-template`; Stage `[1/4]` checks `bootstrap/install.sh`).
* **Operating System**: Enterprise Linux 8, 9, or 10+ with `rpm-build`, `rpmlint`, `file`, `binutils`, `sed`, and `findutils`.
* **Target Python Runtime**:
  - **Non-isolated (`/usr`)**: `python<pkgver>-devel` and `python<pkgver>-pip` installed (e.g., `python313-devel`, `python313-pip`).
  - **Isolated (`/opt/lib/pythonXXX`)**: `python<pkgver>-cs-devel` and `%{py_prefix}/bin/pip<pyver>` installed under `/opt/lib/pythonXXX` (or custom `py_prefix`).
* **Native Extension Toolchains (Only When Toggled)**:
  - `gcc` (auto-required whenever `is_pure_python 0` or `is_bundled_app 1`).
  - `libffi-devel` + `python<pkgver>-cffi` when `use_cffi 1`.
  - `python<pkgver>-Cython` when `use_cython 1`.
  - `rustc` and `cargo` on `PATH` when `use_rust 1` (provisioned under `/usr/local/bin`, not RPM packages; enforced in `%py_setup_env` via `command -v` rather than `BuildRequires: rust cargo`).
* **Dynamic BuildRequires (`%generate_buildrequires`)**: Supported natively on RHEL 9+ (`rpm >= 4.16`). On RHEL 8, [`python-common.inc`](./SOURCES/python-common.inc) runs `%py_check_buildrequires` inside `%prep` to enforce a hard show-stopper check via `pkg-pydeps.py --mode check-installed`.

### Edge Cases Handled

1. **Both `purelib` (`sitelib`) and `platlib` (`sitearch`) in Binary Packages**:
   Binary wheels (`--pure 0`) that also emit `.data/purelib` Python modules include both `sitearch` and `sitelib` entries in `python_pkg.files`, preventing `%files` unpackaged-file failures, while pure builds (`--pure 1`) fail fast if any compiled `.so` or `platlib` artifact leaks into `BUILDROOT`.
2. **`RECORD` Integrity Across Rewrites & Source Cleanup**:
   - Console-script versioning in [`pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh) rewrites `bin/<tool>,` entries in `.dist-info/RECORD` to `bin/<tool>-<pyver>,` and deletes dropped aliases (`pip3`, `pip3.13`).
   - Stripping `.c`/`.pyx` sources (`clean_c_sources 1`) deletes those relative paths from `RECORD`.
   - Stripping `direct_url.json` / `REQUESTED` updates `RECORD` and stamps `INSTALLER=rpm`.
3. **Bytecode `co_filename` Leak Prevention**:
   RPM's built-in `brp-python-bytecompile` only processes `/usr/lib*/python*`. For `--with isolated` (`/opt/lib/...`) and `is_bundled_app 1` (`/opt/...`), [`pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh) explicitly compiles `-o 0 -o 1` with `-s "$BUILDROOT"`, and [`pkg-pyverify.sh`](./SOURCES/pkg-pyverify.sh) deserializes every `.pyc` via Python `marshal` to verify no `BUILDROOT` string survives in `co_filename`.
4. **Module Discovery Without `top_level.txt` & `.abi3.so` Extensions**:
   Modern PEP 517 backends (`flit_core`, `maturin`, `hatchling`) do not generate `top_level.txt`. [`pkg-pyverify.sh`](./SOURCES/pkg-pyverify.sh) falls back cleanly to directory packages (`__init__.py`), `.py` modules, and `.cpython-*.so` / `.abi3.so` / single-extension `.so` binaries, executing from `/` after stripping `""` and `"/"` from `sys.path`.
5. **EL8 `pythondistdeps.py` Missing `--normalized-names-format pep503`**:
   When host `/usr/lib/rpm/pythondistdeps.py` lacks PEP 503 normalization (EL8), [`pkg-pydeps.py`](./SOURCES/pkg-pydeps.py) transparently falls back to a built-in PEP 440 to RPM rich-boolean translator (`~=`, `==.*`, `!=`, compound specifiers).
6. **Non-Blocking System Shell Isolation & `pipefail` Safety**:
   Python shebang rewriting in [`pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh) delegates to `pathfix3.13.py -n -p -k -o 0 -t '*'` (atomic `os.replace`, flag preservation, zero `sed` escaping issues), and `pkg-pybuild.sh` / `pkg-pyverify.sh` / `pkg-pymatrix.sh` avoid `head | grep -q` pipelines (preventing `SIGPIPE` aborts under `set -eo pipefail`).

### Architecture Diagram

```mermaid
flowchart TD
    subgraph DevTools["Scaffolding & Multi-Version CLI (TEMPLATE/SOURCES/)"]
        PM["pkg-make.sh --platform python\n(Inspect Archive, Auto-Toggles & Scaffold)"]
        MAT["pkg-pymatrix.sh\n(Sequential 3.13 / 3.14 / 3.15+ Builder)"]
    end

    subgraph Macros["RPM Macros & Configs (SPECS/ & SOURCES/)"]
        TPL["pkg-python-template-xg.spec\n(Master Python RPM Spec Template)"]
        INC["python-common.inc\n(%py_init, %bcond, %py_common_buildrequires,\n%py_pep517_*, %py_install_daemon)"]
        SYS["template.{service,sysusers.conf,tmpfiles.conf,env}\n(Daemon CIS Sandboxing Templates)"]
    end

    subgraph Helpers["Execution & Verification Helpers (SOURCES/)"]
        DEPS["pkg-pydeps.py\n(TOML/CFG/AST Setup Analyzer\nPEP 508 + PEP 735 + EL8 Fallback)"]
        BLD["pkg-pybuild.sh\n(PEP 517 Wheel Build/Install,\nScript Versioning & %files Manifest)"]
        VER["pkg-pyverify.sh\n(Leak Scan, .pyc marshal Check,\n& Module Import Smoke Test)"]
        ISO["pkg-isostrip.sh / pkg-checkiso.sh\n(Optional ELF Strip & /opt/lib Verification)"]
    end

    subgraph Targets["Target Topologies (RPMS/)"]
        R_STD["Shared System RPM\npythonXXX-&lt;pkg&gt; (/usr)"]
        R_ISO["Isolated Runtime RPM\npythonXXX-cs-&lt;pkg&gt; (/opt/lib/pythonXXX)"]
        R_APP["Bundled App / Daemon RPM\n&lt;app&gt; (/opt/&lt;app&gt; + systemd)"]
    end

    PM -->|"Reads & instantiates"| TPL
    PM -.->|"Uses metadata preview"| DEPS
    PM -.->|"If --daemon"| SYS
    PM -->|"Loads helpers from %{_xg_tpl_src}"| INC & DEPS & BLD & VER

    INC -->|"Included by specs"| TPL
    TPL -->|"Driven across pyvers"| MAT

    TPL -->|"%generate_buildrequires / %prep"| DEPS
    TPL -->|"%build & %install"| BLD
    TPL -->|"%check"| VER
    TPL -.->|"If use_iso_deps=1 & pure=0"| ISO

    BLD --> R_STD & R_ISO & R_APP
    VER --> R_STD & R_ISO & R_APP
```

---

## 3. Data Flow and Control Logic

### Operational Flow

1. **Preprocessing (`%py_init` in [`python-common.inc`](./SOURCES/python-common.inc))**:
   - Resolves `%bcond` CLI flags (`--with isolated`, `--with tests`, `--with docs`, `--without auto_br`, `--without auto_req`) over spec defaults.
   - Queries target interpreter `sysconfig` (`purelib`, `platlib`) to populate `py_prefix`, `py_target_prefix`, `py_subpkg_name`, `py_devel_pkg`, `__python3`, `python3_sitelib`, and `python3_sitearch`.
   - When `py_isolated 1`, `use_iso_deps 1`, or `is_bundled_app 1` is active: extends `__pythondist_path` for `/opt/lib/python*`, injects `QA_RPATHS=0x0002` into `__brp_check_rpaths` allowing `${srcbase}/` (and `${py_target_prefix}/` when `!= /usr`), excludes `^%{srcbase}/.*$` (and `^%{py_target_prefix}/.*$` only when `py_target_prefix != /usr`) from `__libsymlink_exclude_path` / `__perlcompat_exclude_path`, excludes private `.so` providers, and appends double-escaped `perl(:MODULE_COMPAT_.*)` to `__requires_exclude` without clobbering existing entries.
2. **Preparation & BuildRequires (`%prep` + `%generate_buildrequires`)**:
   - Extracts upstream source archive via `%autosetup`.
   - On EL8 (`0%{?rhel} == 8`): `%py_check_buildrequires` runs `pkg-pydeps.py --mode check-installed` using `%{__python3}` and aborts if any build or runtime distribution dependency is missing.
   - On EL9+ (`0%{?rhel} >= 9`): `%generate_buildrequires` invokes `pkg-pydeps.py --mode rpm-br` emitting exact `pythonX.Ydist(...)` requirements (delegating to `/usr/lib/rpm/pythondistdeps.py`).
3. **Compilation (`%build` via `%py_pep517_build`)**:
   - `%py_setup_env` exports distro `CFLAGS`/`LDFLAGS`, prepends `%{py_prefix}/bin` in isolated mode, injects `/opt/lib/<dep>` (`libdep1`/`libdep2`/`libdep3`/`iso_extra_deps`) `PKG_CONFIG_PATH` (validated with `pkg-config --exists`), exports `CFLAGS`/`CXXFLAGS`/`CPPFLAGS`, applies `%{iso_ld_hardening}` + `-Wl,-rpath` when `use_iso_deps 1`, and maps `LDFLAGS` into `RUSTFLAGS` when `use_rust 1`.
   - Calls `pkg-pybuild.sh build`:
     - `allow_isolated_build 0` (default): `python -m pip wheel --no-deps --no-index --no-build-isolation` into `.rpm-wheels/`.
     - `allow_isolated_build 1`: uses local `/opt/py-wheelhouse/<pyver>` (`--no-index --find-links`) if populated, or ephemeral `/tmp` PEP 517 isolation for build-only backends.
4. **Staging & Manifest Generation (`%install` via `%py_pep517_install`)**:
   - In shared/isolated mode: `pip install <wheel> --root %{buildroot} --prefix %{py_target_prefix} --no-deps --no-index --no-build-isolation --ignore-installed`.
   - In bundled mode (`is_bundled_app 1`): creates `python -m venv --without-pip %{buildroot}%{py_target_prefix}`, normalizes `python*` symlinks and `pyvenv.cfg`/`activate*` paths (no buildroot leaks), installs closure cleanly, and rewrites venv bin Python shebangs via `pathfix3.13.py -n -p -k -o 0 -t '*' -i <prefix>/bin/python<pyver>`.
   - Compiles `-o 0 -o 1` bytecode with `-s %{buildroot}` for non-`/usr` trees, stamps `INSTALLER=rpm`, strips `direct_url.json`/`REQUESTED`, sets `.so` permissions to `0755`, optionally cleans `.c`/`.pyx` sources (pruning `RECORD`), versions binaries `<tool>-<pyver>` + `<tool><pyver>`, and writes `python_pkg.files`.
   - If (`use_iso_deps 1` or `__strip = /bin/true`) and `is_pure_python 0`: runs `pkg-isostrip.sh` from `%{_xg_tpl_src}`.
   - If `is_daemon 1`: `%py_install_daemon` installs systemd unit (rewriting `ExecStart=` to versioned/bundled path), sysusers, tmpfiles, and `.env`.
5. **Verification (`%check` via `%py_verify_install`)**:
   - Runs `pkg-pyverify.sh`: fails on `direct_url.json`, `REQUESTED`, leaked `%{buildroot}` strings in `.dist-info` or `.pyc` `co_filename`, or compiled `.so` files in `is_pure_python 1` builds, then smoke-imports installed modules from `/`.
   - If `use_iso_deps 1` and `is_pure_python 0`: runs `pkg-checkiso.sh` from `%{_xg_tpl_src}` verifying `DT_NEEDED`, `RPATH` allowlist, forbidden SONAMEs, and hermetic `ldd` resolution.
   - Runs `%py_run_tests` when `--with tests` is passed.

### Complete Python `TEMPLATE` Objects Catalog

| Object | Category | Purpose | Description |
| :--- | :--- | :--- | :--- |
| [`packaging_README_python.md`](./packaging_README_python.md) | Documentation | Master Python packaging guide | Documents architecture, non-isolated vs isolated `/opt/lib/pythonXXX`, legacy `setup.py` vs PEP 517 `pyproject.toml`, pure vs binary extensions, CLI reference, and scenarios. |
| [`SPECS/pkg-python-template-xg.spec`](./SPECS/pkg-python-template-xg.spec) | Spec Template | Master RPM spec template for Python | Declarative toggle-based `.spec` including `python-common.inc`, `%bcond_*` flags, dual `/usr` and `/opt/lib/pythonXXX` support, and systemd daemon lifecycle macros. |
| [`SOURCES/python-common.inc`](./SOURCES/python-common.inc) | RPM Macro Include | Shared Python RPM lifecycle macros | Evaluates toggles in `%py_init`, computes `sysconfig` paths, emits `%py_common_buildrequires`, `%py_gen_buildrequires`, `%py_check_buildrequires`, `%py_pep517_*`, `%py_verify_install`, and `%py_*_daemon`. |
| [`SOURCES/pkg-pydeps.py`](./SOURCES/pkg-pydeps.py) | Analyzer Script | Hermetic dependency & metadata extractor | Parses `pyproject.toml`, `setup.cfg`, `setup.py` (safe two-pass AST), and `Cargo.toml`; evaluates PEP 508 markers & PEP 735 groups; supports `rpm-br`, `check-installed`, and `spec-preview`. |
| [`SOURCES/pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh) | Build/Install Script | PEP 517 builder & `%files` manifest engine | Executes `build` and `install`, builds `/opt/<app>` bundled venvs, compiles `-s buildroot` bytecode, versions console scripts + `RECORD`, and outputs `python_pkg.files`. |
| [`SOURCES/pkg-pyverify.sh`](./SOURCES/pkg-pyverify.sh) | Verification Script | Buildroot hygiene & import verifier | Validates absent `direct_url.json`/`REQUESTED`/buildroot leaks in `.dist-info` & `.pyc` `co_filename`, rejects `.so` in pure packages, and smoke-imports modules cleanly from `/`. |
| [`SOURCES/pkg-pymatrix.sh`](./SOURCES/pkg-pymatrix.sh) | Runner Script | Multi-version Python build orchestrator | Iterates `rpmbuild -ba` sequentially over Python versions (e.g., `3.13 3.14 3.15`) with optional `--isolated`, `--py-prefix`, and `--rpmbuild-flags`. |
| [`SOURCES/pkg-make.sh`](./SOURCES/pkg-make.sh) | CLI Helper Script | Python spec & daemon scaffold generator | Inspects source archives with `pkg-pydeps.py --mode spec-preview` (surfacing analyzer errors instead of ignoring them), validates `--name`/`--version`/`--git-hash`/`--src-root`/`--bin-name`, preserves versioned `--buildrequires` (e.g. `"openssl-devel >= 3.0"`), renders `pkg-python-template-xg.spec`, and runs `rpmlint`. |
| [`SOURCES/crypto-common.inc`](./SOURCES/crypto-common.inc) | RPM Macro Include | Opt-in multi-backend TLS selector (`%{_xg_tpl_src}`) | Active when `use_crypto 1` and `is_pure_python 0`; selects `aws-lc` *(default)*, `openssl` (OS 3.5.x), or `openssl-cs` (`/opt/lib/openssl`, default `crypto_soname=41`, `crypto_pc=openssl41`) and provides `%crypto_buildrequires` / `%crypto_requires`. |
| [`SOURCES/pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) | Install Cleanup Script | Isolated ELF strip helper (`%{_xg_tpl_src}`) | Strips ELF shared objects (`*.so*`) cleanly inside `%{python3_sitearch}` or bundled `/opt/<app>` whenever (`use_iso_deps 1` or `__strip = /bin/true`) and `is_pure_python 0`. |
| [`SOURCES/pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) | Verification Script | Isolated ELF RPATH/ldd verifier (`%{_xg_tpl_src}`) | Audits `DT_NEEDED`, `${srcbase}/`/`$ORIGIN` RPATH allowlist, forbidden SONAMEs, and hermetic `ldd` resolution when `use_iso_deps 1` and `is_pure_python 0`. |
| [`SOURCES/template.*`](./SOURCES/template.service) | Daemon Templates | Systemd service, sysusers, tmpfiles & `.env` | Reused verbatim via `Source20`–`Source23` (`%py_install_daemon`, `%py_files_daemon`, `%py_systemd_scriptlets`). |

### New Python RPM Implementation Flow (Sequence Diagram)

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant PM as pkg-make.sh
    participant PD as pkg-pydeps.py
    participant TPL as TEMPLATE/ (SPECS & SOURCES)
    participant TOPDIR as /usr/src/redhat/
    participant RPM as rpmbuild + Helpers

    Dev->>PM: pkg-make.sh --platform python --name pkg --version ver --source-arch archive.tar.gz [flags]
    PM->>TOPDIR: Copy archive to SOURCES/ and unpack to temp dir
    PM->>PD: pkg-pydeps.py --src-dir tmp --pyver pyver --mode spec-preview --json
    PD-->>PM: JSON hints (pure/arch, cffi/cython/rust, native C deps, isolated_build_rec)
    PM->>TPL: Read pkg-python-template-xg.spec (+ template.* if --daemon)
    PM->>TOPDIR: Write SPECS/python-pkg-xg.spec (or SPECS/pkg-xg.spec if bundled)
    Note over PM,TPL: Shared helpers load directly from %{_xg_tpl_src} (never copied)
    PM->>TOPDIR: Run rpmspec -P and rpmlint checks
    PM-->>Dev: Ready to build

    opt Multi-Version or Isolated Targets
        Dev->>TOPDIR: pkg-pymatrix.sh --isolated SPECS/python-pkg-xg.spec 3.13 3.14 3.15
    else Single Target Build
        Dev->>RPM: rpmbuild [--with isolated] -ba SPECS/python-pkg-xg.spec
    end
    RPM-->>Dev: Verified noarch/arch RPM in RPMS/
```

### Build, Dependency Discovery & Verification Sequence Diagram

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant RPM as rpmbuild Engine
    participant Inc as python-common.inc
    participant Deps as pkg-pydeps.py
    participant Bld as pkg-pybuild.sh
    participant Ver as pkg-pyverify.sh
    participant Iso as pkg-checkiso.sh
    participant Out as RPMS/

    Dev->>RPM: rpmbuild -ba SPECS/python-pkg-xg.spec
    RPM->>Inc: %py_init (resolve bconds, sysconfig paths, RPATH rules)
    RPM->>Deps: %prep EL8 check-installed OR %generate_buildrequires rpm-br (EL9+)
    alt Missing Build/Runtime Dep (Strict Mode)
        Deps-->>RPM: Exit 1 / Missing RPM BuildRequires (Show-Stopper)
    end
    RPM->>Inc: %build -> %py_setup_env (CFLAGS/LDFLAGS/PKG_CONFIG_PATH/RUSTFLAGS)
    Inc->>Bld: pkg-pybuild.sh build (offline --no-build-isolation or ephemeral/wheelhouse)
    Bld-->>RPM: Single .whl in .rpm-wheels/
    RPM->>Bld: %install -> pkg-pybuild.sh install (site-packages or /opt/app venv)
    Bld->>Bld: compileall -s buildroot (if /opt/*), strip metadata, version bin/*, emit python_pkg.files
    opt If use_iso_deps=1 and is_pure_python=0
        Inc->>RPM: Run %{_xg_tpl_src}/pkg-isostrip.sh & pkg-checkiso.sh
    end
    RPM->>Ver: %check -> pkg-pyverify.sh (leaks, .pyc marshal scan, import smoke test)
    opt If --with tests
        RPM->>RPM: %py_run_tests (pytest against staged buildroot)
    end
    RPM->>Out: Package pythonXXX-[cs-]pkg RPM via python_pkg.files
```

---

## 4. Performance and Scalability

### Build Execution & Bytecode Pipeline

* **Single-Wheel Staging (`pip wheel` → `pip install`)**: Building once into `.rpm-wheels/*.whl` guarantees wheel reproducibility, makes optional wheel subpackages (`python-*-wheel`) zero-cost (`install` from `.rpm-wheels/`), and prevents duplicate compilation.
* **Parallel Native Compilation**: `CFLAGS="${CFLAGS:-%{optflags}}"` and `LDFLAGS="${LDFLAGS:-%{build_ldflags}}"` are passed cleanly into PEP 517 C/Cython (`setuptools`) and Rust (`maturin`/`setuptools-rust` via `RUSTFLAGS` `-C link-arg=...`) builds.
* **Deterministic Non-`/usr` Bytecode**: Non-`/usr` packages (`/opt/lib/pythonXXX` or `/opt/<app>`) compile `-o 0` (`.pyc`) and `-o 1` (`.opt-1.pyc`) with `-f -s "$BUILDROOT"`, matching EL9 `brp-python-bytecompile` behavior without relying on `/usr` assumptions.

### Multi-Version Python Matrix & Binary Coexistence

Every non-bundled CLI entrypoint generated under `%{py_target_prefix}/bin/` goes through `pkg-pybuild.sh` Phase 1 and Phase 2 binary versioning:

```text
Upstream console_scripts ("pip" + "pip3" + "pip3.13")
  ├── Phase 1 (if base binary exists): purge upstream aliases (pip3, pip3.13) and prune RECORD
  ├── Phase 2 (is_global_default = 0):
  │     ├── Rename base executable:  pip       -> pip-3.13
  │     ├── Versioned symlink:       pip3.13   -> pip-3.13
  │     └── Rewrite RECORD entry:    bin/pip,  -> bin/pip-3.13,
  └── Optional Phase 2 (is_global_default = 1):
        └── Create unversioned links: pip-3 -> pip-3.13, pip3 -> pip3.13, pip -> pip3
```

Because `is_global_default` defaults to `0`, `python313-<pkg>`, `python314-<pkg>`, and `python315-<pkg>` install side-by-side in `/usr` with zero `/usr/bin` file conflicts, while `--with isolated` stacks coexist completely separately under `/opt/lib/python313`, `/opt/lib/python314`, and `/opt/lib/python315`. Use [`pkg-pymatrix.sh`](./SOURCES/pkg-pymatrix.sh) to build a spec across multiple versions in one command.

**Why Parameterized Single Specs Beat Multi-Subpackage SRPMs:**
1. **Clean `noarch` vs Arch Separation**: Pure-Python builds produce `.noarch.rpm` packages per Python version without forcing archful multi-interpreter SRPMs.
2. **Independent Rebuild Cadence**: Adding or patching Python `3.14`/`3.15` never forces rebuilding `3.13` RPMs or installing every interpreter `-devel` stack in one container.
3. **Native `pythondist.attr` Compatibility**: EL9's [`pythondist.attr`](/usr/lib/rpm/fileattrs/pythondist.attr) path regex (`^/usr/lib(64)?/python[3-9]\.[[:digit:]]+/site-packages/[^/]+\.(dist-info|egg-info|egg-link)$`) handles `3.13`–`3.99` natively, while `python-common.inc` extends `%__pythondist_path` seamlessly when `--with isolated` is active.

### Multi-Python Architecture Principles & Spec Category Structure

This section defines the enterprise standard for building **multiple concurrent Python targets** (`3.13`, `3.14`, `3.15+`) in both **non-isolated (`/usr`)** and **isolated (`/opt/lib/pythonXXX`)** modes across **both** dedicated Python packages and C/daemon specs that ship Python bindings.

#### Core Architectural Principles

1. **Single Variable Contract (Zero Legacy Shims):**
   - Python version is always **`--define 'pyver X.Y'`** (e.g., `3.13`, `3.14`, `3.15`; default `3.13`). Legacy `__python3_id` fallbacks are retired from `python-common.inc` and all Python module specs.
   - Python isolation is always **`py_isolated`** (`0` = `/usr`, `1` = `/opt/lib/pythonXXX`).
     - On **dedicated Python specs** (`python-common.inc`), both `--without/--with isolated` and `--define 'py_isolated 0|1'` are honored.
     - On **C-library / daemon specs**, Python isolation **must** use **`py_isolated`** (`%bcond_with py_isolated` or `--define 'py_isolated 0|1'`) so it **never collides** with C-library `--with isolated`.
2. **Default Target Matrix (Build Both Coexisting Targets):**
   - Default runtime & module matrix: **`pyver 3.13` non-isolated (`/usr`)** **AND** **`pyver 3.15` isolated (`/opt/lib/python315`)**.
   - In [`rebuild-stack.sh`](./SOURCES/bootstrap/rebuild-stack.sh), `py-core` builds only those two by default (`287` total steps); pass **`--all-python`** to expand `py-core` to all **6** combinations (`3.13`, `3.14`, `3.15` × non-isolated/isolated, `291` steps).
3. **Compile Non-Python Core / C Libraries Once:**
   - Specs where Python is only a binding or plugin (`uwsgi`, `unit`, C libraries) must **not** recompile their entire non-Python codebase twice just to emit a second Python binding.
4. **Immutable `DT_RPATH` & Zero OS Python Pollution:**
   - Isolated bindings link `/opt/lib/pythonXXX/lib64` (and any `/opt/lib/*` C deps) using immutable `DT_RPATH` (`-Wl,--disable-new-dtags`) — never `DT_RUNPATH` and never `/etc/ld.so.conf.d/`.
   - Non-isolated `/usr` Python remains `root:root` RPM-only; isolated `/opt/lib/pythonXXX` stays strictly self-contained.
5. **Explicit Coexistence & Naming Rules:**
   - Coexisting OS vs isolated bindings must install into disjoint paths or versioned/suffixed filenames so both RPMs can be installed simultaneously without file conflicts:
     - OS package prefix: `python<pkgver>-<name>` (e.g., `python313-libcomps`)
     - Isolated package prefix: `python<pkgver>-cs-<name>` (e.g., `python315-cs-libcomps`)
     - Daemon plugins with coexisting builds add `-cs` on isolated outputs (e.g., `python3.15-cs.unit.so`, `python315_cs_plugin.so`).

#### Spec Category Matrix & Implementation Structure

| Category | Specs | Non-Python Build Count | Target Matrix (Default) | Implementation Strategy | Coexistence on Disk |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **1. Python Runtime** | `python-xg.spec` | N/A | `3.13.18` OS (`-ba`) + `3.15.3` isolated (`-bb`); `--all-python` for all 6 | Dual-mode spec driven by `python_build.sh` and `rebuild-stack.sh` `py-core` expansion. | **Yes** (`/usr` vs `/opt/lib/python315`) |
| **2. Dedicated Python Packages** | `pythonXXX-*` (`python-common.inc`), `mod_wsgi.spec` | Zero waste (Python-only) | `3.13:0` + `3.15:1` (`mod_wsgi.spec`: `3.13:0` only) | Two-pass via `pyver` + `py_isolated` (or `--with isolated` / `pkg-pymatrix.sh --bb`). `mod_wsgi.spec` is single-daemon (`aws-lc` mandatory, not self-isolated) and keeps `Conflicts:` between variants. | **Yes** (except `mod_wsgi_python3.so`) |
| **3. Unversioned Single-Daemon Module** | `freeradius-xg.spec` (`rlm_python3.so`) | **1×** | `3.13:0` only (`3.15:1` on demand) | Unversioned plugin loaded in a single `radiusd` process; never built twice by default. | **No** (single `rlm_python3.so`) |
| **4. Multi-Plugin Daemons** | `unit-xg.spec`, `uwsgi-xg.spec` | **1×** (core + PHP/Perl/Go/Java/Node once) | `3.13:0` + `3.15:1` | Single pass: compile core & non-Python plugins once, then loop **only** the Python plugin step over `py_targets`. Replace legacy `--with python314/315` side-bconds. | **Yes** (`python3.13.unit.so` vs `python3.15-cs.unit.so`; `python313_plugin.so` vs `python315_cs_plugin.so`) |
| **5. Samba `waf` C Libraries** | `libtalloc`, `libtdb`, `libtevent`, `libldb` | **1×** docs/tests; hardlink binding stage per extra target | `3.13:0` + `3.15:1` | Upstream Samba `waf` dropped `--extra-python`, so target 1 builds/installs normally and extra targets build from a hardlink source copy (`cp -al`) copying only `sitearch` + ABI-tagged `libpy*-util.cpython-<pv>*` / `.pc` into `BUILDROOT`. Order: `talloc → tdb → tevent → ldb`. | **Yes** (ABI-tagged `.so` + `/usr` vs `/opt/lib/python315`) |
| **6. CMake / Autotools C-Lib Bindings** | `libcomps`, `libxslt`, `createrepo_c` *(plus `gpgme` when enabled)* | **1×** C lib (`libxslt`) / target-scoped binding build (`libcomps`, `createrepo_c`) | `3.13:0` + `3.15:1` | `libxslt-xg.spec` compiles `libxslt`/`libexslt` **once**, then loops `make -C python` per target. `libcomps-xg.spec` & `createrepo_c-xg.spec` build C lib + docs on target 1 and `--target pycomps` / `--target _createrepo_c` only on extra targets, copying only `sitearch`. *(`gpgme-xg.spec` currently sets `%undefine with_python` and stays excluded until re-enabled.)* | **Yes** (`/usr` vs `/opt/lib/python315`) |

> **Scope Exclusion (Build-Tool-Only Specs):** Specs that invoke Python solely at build time (e.g., `apr-cs-xg`, `curl-xg`, `git-xg`, `glib2-xg`, `jansson-xg`, `libevent-xg`, `libgit2-xg`, `zchunk-xg`, `openpgm-xg`, `proxysql-xg`, `fontconfig-xg`, `librsvg2-xg`) and specs with Python bindings disabled (`rpm-xg`, `lasso-xg`, `graphviz-xg`, `nghttp2-xg`, `rrdtool-xg`, `botan3-xg`) are **not** dual-mode Python module specs and are excluded from this matrix.

#### Shared Binding Helper (`%py_binding_init` in [`macros-cs.inc`](./SOURCES/macros-cs.inc))

To eliminate copy-pasted `__python3` / `python3_pkgversion` / `sysconfig` boilerplate across Categories 3–6 without pulling in `python-common.inc`'s full PEP 517 build engine, C-lib/daemon specs call `%py_binding_init` (defined in `macros-cs.inc`, loaded automatically via `iso-common.inc`) and `%py_binding_parse_target "<ver>:<iso>"` inside `%build`/`%install` loops:

| Derived Macro | `pyver=3.13`, `py_isolated=0` | `pyver=3.15`, `py_isolated=1` |
| :--- | :--- | :--- |
| `py_prefix` | `/usr` | `/opt/lib/python315` |
| `py_bin` (`__python3`) | `/usr/bin/python3.13` | `/opt/lib/python315/bin/python3.15` |
| `py_pkgver` | `313` | `315` |
| `py_subpkg_prefix` | `python313` | `python315-cs` |
| `py_devel_pkg` | `python313-devel` | `python315-cs-devel` |
| `py_sitelib` / `py_sitearch` | `/usr/lib{,64}/python3.13/site-packages` | `/opt/lib/python315/lib{,64}/python3.15/site-packages` |
| `py_rpath_ldflags` | *(none)* | `-Wl,-rpath,/opt/lib/python315/lib64 -Wl,-rpath-link,/opt/lib/python315/lib64 -Wl,--disable-new-dtags` |

*(Automatically provides `py_targets` defaulting to `3.13:0 3.15:1`; each binding spec populates `iso_strip_extra_dirs` across all target `sitearch` directories.)*

#### Rebuild DAG Ordering (`rebuild-stack.sh`)

`py-core` runs right after `tier1|sqlite-xg.spec` (before `libcomps`, `libxslt`, `libtalloc`–`libldb`, `createrepo_c`, `unit`, `uwsgi`, and `mod_wsgi`) so `/opt/lib/python315` is already installed when single-pass binding specs run:

```mermaid
flowchart LR
    T0["tier0 + sqlite\n(aws-lc, expat, sqlite,\nzlib-ng, bzip2, xz, libffi, libb2, zstd)"] --> PY["py-core (python-xg.spec)\nDefault: 3.13.18 OS + 3.15.3 iso\n(--all-python: all 6)"]
    PY --> CLIBS["Single-Pass C-Lib Bindings\nlibcomps, libxslt,\nlibtalloc → libtdb → libtevent → libldb,\ncreaterepo_c"]
    PY --> DAEMONS["Multi-Plugin & App Modules\nunit (3.13 + 3.15-cs),\nuwsgi (3.13 + 3.15-cs),\nfreeradius (3.13 OS),\nmod_wsgi (3.13 OS)"]
    PY --> PYPKGS["Dedicated Python Packages\npython-common.inc (3.13:0 + 3.15:1)\nflit-core/wheel → setuptools →\npycparser → cffi → Cython → cryptography → rest"]
```

*(Isolated Python package bootstrap order above matches [`pkg-python-template-xg.spec`](./SPECS/pkg-python-template-xg.spec).)*

### Package Distribution Release Channels

Release channel tags mirror the rest of `TEMPLATE`:

```spec
%global __channel       xg
Release:        <release_num>%{?dist}.%{__channel}
```

Examples:
* Standard `/usr` Python 3.13 package: `python313-pyyaml-6.0.4-10.el9.xg.x86_64.rpm`
* Isolated `/opt/lib/python315` package: `python315-cs-pyyaml-6.0.4-10.el9.xg.x86_64.rpm`
* Bundled daemon application: `gunicorn-27.0.1-10.el9.xg.x86_64.rpm`

### Compiler, Linker & Extension Flags

| Toggle / Macro | Scope | Effect |
| :--- | :---: | :--- |
| `is_pure_python 1` | `noarch` | Uses `python3_sitelib` (`purelib`); fails if `.so` or `platlib` leaks occur. |
| `is_pure_python 0` | Archful | Requires `gcc`; packages `python3_sitearch` (`platlib`) and any `purelib` subdirs; sets `chmod 0755` on `.so*`. |
| `use_cython 1` | Cython | Pulls `python<pkgver>-Cython` (`BuildRequires`) in non-isolated builds. |
| `use_cffi 1` | CFFI | Pulls `libffi-devel` + `python<pkgver>-cffi` (`BuildRequires` in non-isolated builds). |
| `use_rust 1` | Rust / PyO3 | Verifies `cargo` + `rustc`; injects `LDFLAGS` as `-C link-arg=...` into `RUSTFLAGS` for relro/RPATH hardening. |
| `use_iso_deps 1` | `/opt/lib` C libs | Injects `PKG_CONFIG_PATH`, `-Wl,-rpath,%{srcbase}/<dep>/%{_lib}`, `-Wl,-z,relro`, `-Wl,-z,now`, `--disable-new-dtags` (plus optional `-Wl,-s` / `-Wl,-Bsymbolic`). |
| `clean_c_sources 1` | Cleanup | Deletes intermediate `*.c` and `*.pyx` from installed `site-packages` and prunes them from `RECORD` while strictly preserving shipped `*.h` and `*.pxd` headers (e.g., `multidict`, `PyYAML`). |

#### Packaging Archetypes Reference Matrix

| Archetype | `is_pure_python` | Target Prefix / Dir | Auto `BuildRequires` | ELF, Strip & Metadata Behavior |
| :--- | :---: | :--- | :--- | :--- |
| **Pure Python** (`pip`, `wheel`, `pyOpenSSL`) | `1` (`noarch`) | `%{python3_sitelib}` | `python<pkgver>-{devel,pip}` + `pkg-pydeps.py` | Verifies zero `.so` / `platlib` leaks; `%files -f python_pkg.files`. |
| **C Extension** (`markupsafe`, `psutil`, `multidict`) | `0` (`%{_arch}`) | `%{python3_sitearch}` | Above + `gcc` | Masks `.so` provides; strips C sources while keeping `*.h`/`*.pxd`. |
| **Cython / CFFI** (`PyYAML`, `cffi`, `pynacl`) | `0` (`%{_arch}`) | `%{python3_sitearch}` | Above + `gcc`, `Cython` / `cffi` | Sets `.so*` `0755`; cleans intermediate `*.c`/`*.pyx` cleanly. |
| **Rust / `maturin`** (`cryptography`) | `0` (`%{_arch}`) | `%{python3_sitearch}` | Above + `rust`, `cargo`, runtime `cffi` | Sets `use_rust 1` + `allow_isolated_build 1`; maps `LDFLAGS` to `RUSTFLAGS`. |
| **Isolated C Dep** (`use_iso_deps 1`) | `0` (`%{_arch}`) | `%{python3_sitearch}` | Above + `<dep>-cs-devel` | Sets `PKG_CONFIG_PATH`, `-Wl,-rpath,/opt/lib/...`, `QA_RPATHS=0x0002`, and runs `pkg-checkiso.sh`. |
| **Bundled App / Daemon** (`is_bundled_app 1`) | `0` or `1` | `/opt/%{srcname}` | Base python + native `-devel` (`--no-binary :all:`) | Excludes `/opt/<app>/.*\.so$` provides; `pythondist.attr` ignores `/opt/`; full venv closure. |

### Wheel & Metadata Determinism

* `PIP_BREAK_SYSTEM_PACKAGES=1` avoids PEP 668 `externally-managed-environment` build failures inside isolated/OS interpreters.
* `direct_url.json` and `REQUESTED` files are stripped from all `.dist-info/` directories, `INSTALLER` is stamped `rpm`, and `bin/__pycache__` is purged.

---

## 5. Dependencies

### Core Toolchain & Utilities

* **All Python Builds**: `python<pkgver>-devel` (or `python<pkgver>-cs-devel` when `--with isolated`), `python<pkgver>-pip` (or `%{py_prefix}/bin/pip<pyver>`), `rpm-build`, `findutils`, `sed`.
* **Native Extensions**: `gcc`, plus `libffi-devel`/`Cython`/`rust`/`cargo` and C `-devel` RPMs (auto-mapped by `pkg-pydeps.py`, e.g., `libyaml-devel`, `libgit2-devel`, `libsodium-devel`, `openssl-devel`, `zlib-devel`).
* **Bundled Apps**: `systemd` macros when `is_daemon 1` (`%{?sysusers_requires_compat}` when `Source21` exists).

### Automatic Dependency Discovery Matrix (`pkg-pydeps.py`)

[`pkg-pydeps.py`](./SOURCES/pkg-pydeps.py) normalizes names per PEP 503 and merges metadata in order:

| Input Source | Extracted Fields | Special Handling |
| :--- | :--- | :--- |
| **`pyproject.toml`** | `[build-system].requires` & `build-backend`; `[project].dependencies`, `optional-dependencies`, `requires-python`, `scripts`, `license`, `urls`; `[dependency-groups]` (PEP 735); `[tool.{maturin,setuptools-rust,cffi,cython,setuptools}]` | Resolves `include-group` recursively; detects `maturin`/`setuptools-rust`/`cffi`/`cython`/`ext-modules`. |
| **`setup.cfg`** | `[metadata]`; `[options]` (`install_requires`, `setup_requires`, `tests_require`, `python_requires`); `[options.extras_require]`; `[options.entry_points]` | Strips inline `#` comments; detects `cffi_modules` in `distutils.setup_keywords`. |
| **`setup.py`** (Safe AST) | `setup(...)` & `setup(**kwargs)` args (`name`, `version`, `install_requires`, `setup_requires`, `tests_require`, `extras_require`, `entry_points`, `cffi_modules`, `ext_modules`, `rust_extensions`, `use_scm_version`); `Extension(..., libraries=[...])`; `cythonize(...)` | Two-pass source-order AST walk supporting `+`, `+=`, `.extend()`, `.append()`, `dict()`, `.update()`, `with open(...) as fh:`, `Path(...).read_text().splitlines()`, `os.path.join()`, and INI-string `entry_points`. |
| **`Cargo.toml`** | `[dependencies]`, `[build-dependencies]`, `[workspace.dependencies]` | Detects `use_rust 1`, `is_pure_python 0`, and C crate dev headers (`openssl-sys` → `openssl-devel`, etc.). |
| **Legacy Fallback** | Packages with `setup.py` / `setup.cfg` and **no** `pyproject.toml` | Implicitly adds `setuptools` to build requirements (`setuptools.build_meta:__legacy__`). |

> **Why `pkg-pydeps.py` Pre-Filters Markers Before Calling `pythondistdeps.py -R`:**
> Passing conditional PEP 508 markers such as `; extra == "test"` directly into `/usr/lib/rpm/pythondistdeps.py -R` silently drops the requirement, and `pythondistdeps.py -R` also injects `python(abi) = X.Y`. `pkg-pydeps.py` therefore evaluates **all** environment markers and active extras in Python first, writes marker-free `Requires-Dist:` lines into a temporary `.dist-info/METADATA`, delegates PEP 440 → RPM rich-boolean conversion to `pythondistdeps.py -R -n pep503` (or its built-in EL8 `SpecifierSet` fallback), and strips `python(abi)` lines cleanly.

### EL8 / EL9 / EL10 Cross-Release Portability Matrix

| Component | EL8 (`RPM 4.14.3`) | EL9 (`RPM 4.16.1.3`) | EL10 (`RPM 4.19+`) |
| :--- | :--- | :--- | :--- |
| **Dynamic `BuildRequires`** | `%generate_buildrequires` disabled; `%prep` runs `%py_check_buildrequires` (`--mode check-installed`) as a hard show-stopper. | Native `%generate_buildrequires` (`rpmbuild -br` / `-ba`). | Native `%generate_buildrequires`. |
| **`tomllib` & `packaging`** | Requires Python `3.13+` (fails fast on `< 3.13` and uses stdlib `tomllib`; `pip._vendor.packaging` fallback only if `packaging` is absent). Source-root checks use `Path.is_relative_to()`. | Stdlib `tomllib` (`3.13+` required). | Built-in `tomllib` + `packaging`. |
| **`pythondistdeps.py` CLI** | Probes `-n pep503` support; falls back to built-in PEP 440 `SpecifierSet` translator when absent. | Native `pythondistdeps.py -R -n pep503`. | Native `pythondistdeps.py -R -n pep503`. |
| **PEP 668 / `libsymlink.attr`** | `PIP_BREAK_SYSTEM_PACKAGES=1` safely ignored. | `PIP_BREAK_SYSTEM_PACKAGES=1` supported. | `PIP_BREAK_SYSTEM_PACKAGES=1` bypasses `EXTERNALLY-MANAGED`; `__libsymlink_exclude_path` protects `/opt/*`. |
| **Daemon `sysusers`** | `%sysusers_create_compat` scriptlet (`%if 0%{?rhel} < 10`). | Same (`< 10` scriptlet). | Handled natively by RPM `sysusers.attr`. |

### Package Dependency Chart

```mermaid
flowchart LR
    subgraph Sources["Upstream Source Files"]
        PT["pyproject.toml\n(PEP 517 / 621 / 735)"]
        SC["setup.cfg"]
        SP["setup.py\n(Safe Two-Pass AST)"]
        CG["Cargo.toml\n(Native Crates)"]
    end

    subgraph Engine["pkg-pydeps.py"]
        MRK["PEP 508 Marker Evaluator\n(Target pythonX.Y & Selected Extras)"]
        RPMG["RPM Dep Formatter\n(EL9+ pythondistdeps.py -n pep503\nor EL8 Rich-Dep Fallback)"]
    end

    subgraph Modes["RPM Execution Modes"]
        BR["EL9+ %generate_buildrequires\n(--mode rpm-br)"]
        CHK["EL8 %prep Gate\n(--mode check-installed -> Show-Stopper)"]
        PRE["pkg-make.sh Helper\n(--mode spec-preview --json)"]
    end

    PT & SC & SP & CG --> MRK --> RPMG
    RPMG --> BR & CHK & PRE
```

---

## 6. Security Architecture

### Deployment Privilege Separation (Root vs Admin Owner vs Service Account)

Isolated Python topologies (`/opt/lib/pythonXXX` or `/opt/<app>`) cleanly enforce three-tier privilege separation on target servers:

1. **RPM Install (`root`)**: `rpm`/`dnf` unpacks RPMs initially as `root` and registers sysusers/units.
2. **Runtime & Code Ownership (`py_owner` / `py_group`)**: Non-`/usr` isolated prefixes (`/opt/lib/pythonXXX`, `/opt/<app>`) can be packaged with non-root ownership (e.g., `--define "py_owner pyadm" --define "py_group pyadm"`), keeping web/daemon processes strictly separate from Python code modification rights.
3. **Daemon Runtime Execution (`<app>` / Web Service Account)**: Systemd daemons run read-only over `/opt/lib` or `/opt/<app>` as an unprivileged service user with `NoNewPrivileges=true` and `ProtectSystem=strict`.

### Hybrid Operating Model: `sitearch` RPMs + `sitelib` Non-Root `pip`

Isolated `/opt/lib/pythonXXX` stacks (`pythonXXX-cs`) enable a hybrid model balancing RPM binary determinism with application-level agility:

* **Compiled `sitearch` Extensions via RPM**:
  Package native C/Cython/CFFI/Rust modules (`is_pure_python 0`) as audited `pythonXXX-cs-*` RPMs on the build host. Production/app servers require **zero** `gcc`, `rust`/`cargo`, or C `-devel` headers while retaining portable, identically linked binaries (`DT_RPATH`, RELRO/NOW, pinned TLS/C bindings).
* **Pure-Python `sitelib` via Non-Root `pip`**:
  Application owners (`py_owner`) or per-app venvs (`pythonX.Y -m venv --system-site-packages`) can use `pip install` without `root` or `sudo` for pure-Python dependencies without touching `/usr`. Because RPM-installed `sitearch` packages keep clean `.dist-info/METADATA` + `INSTALLER=rpm`, `pip` detects them automatically and satisfies native dependencies from `/opt/lib/pythonXXX` instead of compiling from source.
* **PEP 668 (`EXTERNALLY-MANAGED`) Split**:
  Keep `/usr/lib*/pythonX.Y/EXTERNALLY-MANAGED` active on non-isolated `/usr` `pythonXXX` runtimes so `pip` refuses accidental system mutations, while omitting `EXTERNALLY-MANAGED` (or exporting `PIP_BREAK_SYSTEM_PACKAGES=1` in the isolated environment profile) under `/opt/lib/pythonXXX`.
* **`PIP_CONSTRAINT` Protection Against Overwrites**:
  Export `PIP_CONSTRAINT=/opt/lib/pythonXXX/rpm-constraints.txt` (generated from installed `.dist-info` directories stamped `INSTALLER=rpm`) in non-root deploy profiles. This pins RPM-owned `sitearch` package versions so `pip install` resolves against them cleanly and cannot replace an audited C/Rust extension RPM with an unverified upstream wheel.

### Isolated C Cryptographic & Native Library Integration (`/opt/lib`)

When building Python bindings that must avoid OS OpenSSL or link custom isolated C libraries (`aws-lc`, custom `libgit2`, custom `libssl` under `/opt/lib`):
- Set `%global is_pure_python 0` and `%global use_iso_deps 1`, naming `%global libdep1` / `%global libpkg1` and `%global iso_forbidden_needed`.
- `%py_setup_env` isolates `PKG_CONFIG_PATH`, adds `-Wl,-rpath,%{srcbase}/<dep>/%{_lib}` + `-Wl,-z,relro -Wl,-z,now -Wl,--disable-new-dtags`, and propagates linker flags to `RUSTFLAGS` for Rust/PyO3 builds (`cryptography`, `maturin`).
- `%py_verify_install` automatically executes [`pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) to prove zero OS library leaks.

### Sandboxing & Hardening Baseline (`template.service`)

When `is_daemon 1`, [`python-common.inc`](./SOURCES/python-common.inc) wires [`template.service`](./SOURCES/template.service), [`template.sysusers.conf`](./SOURCES/template.sysusers.conf), [`template.tmpfiles.conf`](./SOURCES/template.tmpfiles.conf), and [`template.env`](./SOURCES/template.env) identically to Go/Rust templates:
- Rewrites `ExecStart=/usr/bin/<name>` to `%{py_target_prefix}/bin/<name>-<pyver>` (or `<app_prefix>/bin/<name>` for bundled apps) and normalizes `/etc/<name>/<py_subpkg_name>.env`.
- Enforces `NoNewPrivileges=true`, `ProtectSystem=strict`, `ProtectHome=true`, `ProtectKernelTunables=true`, `ProtectKernelModules=true`, `ProtectControlGroups=true`, and `StateDirectory=` / `LogsDirectory=` / `RuntimeDirectory=` (`0750`).
- `RestrictSUIDSGID=true` is commented out in `template.service` for EL8 (systemd v239) compatibility — uncomment/opt in on EL9+ (systemd v242+).
- **Multi-version Python daemons**: Override `StateDirectory=`, `LogsDirectory=`, and `RuntimeDirectory=` with versioned names (e.g., `<name>-py313`) so co-installed Python versions do not share mutable state.

### Security Architecture Diagram

```mermaid
flowchart TD
    subgraph Deploy["Target Host Separation of Duties"]
        RPM_INST["Package Installation\n(root via dnf / rpm)"]
        ADMIN["Python Runtime Owner\n(Non-root pyadm owns /opt/lib/pythonXXX)"]
        SVC["Unprivileged Service User\n(e.g. gunicorn via systemd-sysusers)"]
    end

    subgraph Runtime["Hardened Execution Context"]
        UNIT["template.service\n(NoNewPrivileges=true, ProtectSystem=strict)"]
        PYTHON["/opt/lib/python315/bin/python3.15\nOR /opt/app/bin/app"]
        NAT["Python Native Extension (.so)\nDT_RPATH -> /opt/lib/&lt;dep&gt;/lib64"]
    end

    RPM_INST -->|"Installs & sets %defattr"| ADMIN
    RPM_INST -->|"Provisions non-login user"| SVC
    SVC --> UNIT --> PYTHON --> NAT
    ADMIN -.->|"Owns code & bytecode (read-only to SVC)"| PYTHON
```

---

## 7. Security Assessment

### Hermetic Build Enforcement vs Controlled Build Isolation

* **Strict Offline Default (`allow_isolated_build 0`)**: Runs `pip wheel --no-deps --no-index --no-build-isolation`. Every build backend and dependency must resolve from installed RPM `BuildRequires`.
* **Controlled Build Isolation (`allow_isolated_build 1`)**: Intended strictly for build-only PEP 517 backends not yet packaged as RPMs (e.g., `maturin`, `flit_core`). When `/opt/py-wheelhouse/<pyver>` is populated, builds stay 100% air-gapped (`--no-deps --no-index --find-links=/opt/py-wheelhouse/<pyver>`); otherwise ephemeral `/tmp` isolation fetches only `[build-system].requires` at build time without shipping them in the binary RPM. Runtime dependencies are never omitted from RPM verification unless `is_bundled_app 1` (`--skip-runtime`).
* **Bundled App Native Build Policy (`--no-binary :all:`)**: When `is_bundled_app 1`, `pkg-pybuild.sh install` passes `--no-binary :all:` by default (instead of pulling arbitrary binary `manylinux` PyPI wheels carrying bundled OpenSSL or incompatible `glibc` symbols), forcing all transitive C extensions to compile cleanly against EL `-devel` packages unless explicitly exempted per package via `py_allow_binary`.

### Secret Management & Configuration Security

* Configuration directory `/etc/<name>` uses `%dir %attr(0750,root,<name>)`; environment file `/etc/<name>/<pkg>.env` uses `%config(noreplace) %attr(0640,root,<name>)`.
* System user creation (`%sysusers_create_compat`) and systemd lifecycle scriptlets preserve configs and persistent state directories across upgrades.

### ELF Verification & Shared Library Leak Prevention (`pkg-checkiso.sh`)

For binary isolated builds (`use_iso_deps 1` and `is_pure_python 0`):
- Rejects forbidden `DT_NEEDED` entries matching `iso_forbidden_needed` (for example accidental system OpenSSL `libssl\.so\.[0-9]+` when `aws-lc` is intended).
- Rejects empty RPATH segments, `..` traversal, or RPATHs outside `${srcbase}/` and `$ORIGIN`.
- Runs `ldd` with empty `LD_LIBRARY_PATH` and fails on unresolved or OS-leaked dependency stems (`iso_check_stems`).

### Host Integrity & Buildroot Cleanliness (`pkg-pyverify.sh`)

Every build passes `%check` checks asserting:
- Zero `direct_url.json` or `REQUESTED` files in `BUILDROOT`.
- Presence of `.dist-info` metadata with zero `BUILDROOT` string contamination.
- Zero `BUILDROOT` paths compiled into any `.pyc` `co_filename` via `marshal` inspection.
- Clean import execution of all discovered/configured top-level modules from `/` (`sys.path` stripped of `""` and `"/"`).

---

## 8. Code Quality & Best Practices Review

1. **Shellcheck Verified**: `pkg-pybuild.sh`, `pkg-pyverify.sh`, and `pkg-pymatrix.sh` use `set -eo pipefail`, quote paths safely, and pass `/var/opt/tools/shellcheck` with `0` warnings and `0` errors.
2. **Macro Expansion Verified (`rpmspec -P`)**: All migrated specs expand cleanly for EL8, EL9+, `--with isolated`, `--with wheel_subpkg`, and `--with docs`.
3. **Rpmlint Clean**: Built RPMs across pure-Python, C/Cython (`PyYAML`, `markupsafe`), CFFI (`cffi`, `pynacl`), Rust/C isolated (`cryptography`, `pygit2`), bundled daemon (`gunicorn`), and foundational tooling (`setuptools`, `wheel`, `pip`) pass `rpmlint` with `0` errors.
4. **No Legacy Host Script Dependencies**: `/opt/scripts/python_buildenv.sh` and `/opt/scripts/python_env.sh` are removed; all build logic lives cleanly in versioned `TEMPLATE/SOURCES/` helpers.

---

## 9. Command Line Arguments & Configuration Toggles

### RPM Spec `%bcond` Build Condition Flags

Pass build flags to `rpmbuild` using `--with <flag>` or `--without <flag>`:

| Flag | Default | Description |
| :--- | :---: | :--- |
| `--with isolated` | Disabled (`0`) | Targets isolated `/opt/lib/pythonXXX` (`pythonXXX-cs-<srcname>`) instead of `/usr` (`pythonXXX-<srcname>`). |
| `--with tests` | Disabled (`0`) | Enables test `BuildRequires`, adds `test` extras to `pkg-pydeps.py`, and executes `%py_run_tests`. |
| `--with docs` | Disabled (`0`) | Adds `doc` extras to `pkg-pydeps.py` and activates spec-defined Sphinx/manpage `-doc` blocks where supported. |
| `--without auto_br` | Enabled (`1`) | Runs `%generate_buildrequires` (EL9+) and `%py_check_buildrequires` (EL8). Disable when building offline against non-RPM site-packages dependencies. |
| `--without auto_req` | Enabled (`1`) | Enables RPM's automatic `%__pythondist_requires`. Pass `--without auto_req` to set `%global __pythondist_requires %{nil}`. |
| `--without iso_check` | Enabled (`1`) | Runs `pkg-checkiso.sh` in `%check` whenever `use_iso_deps 1` and `is_pure_python 0`. |

*(Package-specific `%bcond` options used by core tooling specs: `--with wheel_subpkg` on `setuptools`/`wheel`, `--without isolated_build` on `pip`/`wheel` when `python-flit-core` RPM is installed, and `--with skip_wrapper_patch` on `pip`.)*

### Python Spec Configuration Toggles ([`pkg-python-template-xg.spec`](./SPECS/pkg-python-template-xg.spec))

Set above `%py_init` (most can also be overridden on CLI via `--define "<key> <val>"`):

```spec
%global pyver                3.13      # Target Python major.minor (e.g. 3.13, 3.14, 3.15)
%global srcbase              /opt/lib  # Base root for --with isolated (pythonXXX-cs)
%global py_owner             root      # File owner for isolated/bundled site-packages & bin/
%global py_group             root      # File group for isolated/bundled site-packages & bin/
%global is_pure_python       1         # 1 = noarch (purelib); 0 = archful binary/C/Rust (platlib)
%global is_bundled_app       0         # 1 = self-contained venv under /opt/<srcname>
%global use_cffi             0         # 1 = require libffi-devel + CFFI helper
%global use_cython           0         # 1 = require Cython helper
%global use_rust             0         # 1 = require cargo/rustc & wire RUSTFLAGS
%global allow_isolated_build 0         # 0 = strict offline --no-build-isolation; 1 = wheelhouse or /tmp venv
%global use_iso_deps         0         # 1 = link against /opt/lib/<dep> C libraries (+ pkg-isostrip/checkiso)
%global use_crypto           0         # 1 = include crypto-common.inc (archful only; aws-lc, openssl, openssl-cs soname 41)
%global use_ldflags_strip    0         # 1 = prepend -Wl,-s when use_iso_deps = 1
%global use_bsymbolic        0         # 1 = prepend -Wl,-Bsymbolic when use_iso_deps = 1
%global clean_c_sources      1         # 1 = delete *.c/*.pyx from site-packages and prune RECORD
%global is_global_default    0         # 1 = also symlink unversioned /usr/bin/<tool> & -3/3 aliases
%global is_daemon            0         # 1 = activate Source20..Source23 systemd daemon integration
```

Optional overrides read by `python-common.inc`:

| Macro | Default | Purpose |
| :--- | :---: | :--- |
| `srcname` / `src_root` | *(Required)* | PyPI/RPM suffix (`<srcname>`) and unpacked source folder name. |
| `modname` | `%{nil}` | Restrict `clean_c_sources` to `*/site-packages/<modname>/*`. |
| `py_wheelhouse` | `/opt/py-wheelhouse/<pyver>` | Custom local wheelhouse dir when `allow_isolated_build 1` or `is_bundled_app 1`. |
| `py_allow_binary` | `%{nil}` | Passed as `--only-binary` in bundled venv installs (default: `--no-binary :all:`). |
| `py_import_modules` | Auto | Comma-separated modules passed to `pkg-pyverify.sh --import-modules`. |
| `py_exclude_imports` | `%{nil}` | Comma-separated modules skipped during `pkg-pyverify.sh` import smoke test. |
| `py_extras` | `%{nil}` | Extra optional dependency names evaluated by `pkg-pydeps.py` (`--extras`). |
| `extra_br` | `%{nil}` | Additional RPM dependencies emitted inside `%generate_buildrequires`. |
| `libdep{1,2,3}` / `libpkg{1,2,3}` / `iso_extra_*` | `%{nil}` | Isolated `/opt/lib/<dep>` library dirs and `pkg-config` names when `use_iso_deps 1` (`pkg-config --exists` validated, `%{iso_ld_hardening}` applied, `CXXFLAGS`/`CPPFLAGS` exported). |
| `iso_forbidden_needed` / `iso_check_stems` | `%{nil}` | Passed to `pkg-checkiso.sh --forbidden` and `--stems`. |
| `libsoname_regex` | `%{nil}` | Appended to `__requires_exclude` to mask isolated SONAMEs from RPM auto-requires. |
| `crypto_lib` / `crypto_soname` / `crypto_pc` | `aws-lc` / `41` (`openssl-cs`) / `openssl41` | Active when `use_crypto 1` and `is_pure_python 0` (setting `use_crypto 1` with `is_pure_python 1` errors). Appends `crypto_soname_regex` to `__requires_exclude` **after** `%py_init`. |

### [`pkg-pydeps.py`](./SOURCES/pkg-pydeps.py) CLI Options

| Option | Argument | Default | Description |
| :--- | :---: | :---: | :--- |
| `--src-dir` | Dir path | `.` | Unpacked Python source root containing `pyproject.toml`, `setup.cfg`, and/or `setup.py`. |
| `--pyver` | `X.Y` | `3.13` | Target Python version used for PEP 508 environment markers and `pythonX.Ydist(...)` tokens. |
| `--mode` | `rpm-br` \| `check-installed` \| `spec-preview` | *(Required)* | Output RPM lines (`rpm-br`), verify host interpreter (`check-installed`), or emit scaffold analysis (`spec-preview`). |
| `--python-bin` | Binary path | `python<pyver>` | Target Python binary probed via `-s` (`importlib.metadata`) in `check-installed`. |
| `--extras` | CSV | `""` | Extras / dependency-groups to merge (`test`, `doc`, custom extras). |
| `--isolated-build` | Flag | Off | Excludes `[build-system].requires` from checks when `allow_isolated_build 1`. |
| `--skip-runtime` | Flag | Off | Excludes `[project].dependencies` (`install_requires`) for bundled `/opt/<app>` builds. |
| `--json` | Flag | Off | Outputs structured JSON in `spec-preview` mode (consumed by `pkg-make.sh`). |

### [`pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh) Subcommands & Options

| Subcommand | Syntax & Key Flags | Purpose |
| :--- | :--- | :--- |
| `build` | `pkg-pybuild.sh build --python <bin> --pyver <X.Y> --wheel-dir <dir> [--src-dir <dir>] [--isolated-build 0\|1] [--wheelhouse <dir>]` | Compiles exactly one PEP 517 `.whl` artifact cleanly inside `<wheel-dir>`. |
| `install` | `pkg-pybuild.sh install --python <bin> --pyver <X.Y> --buildroot <dir> --prefix <prefix> --wheel-dir <dir> --files-out <file> [--pure 0\|1] [--bundled 0\|1] [--isolated 0\|1] [--owner <u\>] [--group <g\>] [--modname <m\>] [--binary-name <b>] [--global-default 0\|1] [--clean-c-sources 0\|1] [--wheelhouse <dir>] [--allow-binary <spec>]` | Installs wheel into `site-packages` or `/opt/<app>` venv, byte-compiles non-`/usr` trees (`-s buildroot`), strips leak metadata, stamps `INSTALLER=rpm`, cleans `.c`/`.pyx`, versions console scripts (`<tool>-<pyver>`), updates `RECORD`, and emits `%files` manifest. |

### [`pkg-pyverify.sh`](./SOURCES/pkg-pyverify.sh) Options

```text
pkg-pyverify.sh --python <bin> --buildroot <dir> --prefix <prefix> \
  [--pure 0|1] [--bundled 0|1] [--import-modules <csv>] [--exclude-imports <csv>]
```

Verifies absent `direct_url.json`/`REQUESTED`, absent `%{buildroot}` paths in `.dist-info/` and `.pyc` bytecode (`marshal`), zero `.so` files when `--pure 1`, and successful `importlib.import_module()` from `/` (`PYTHONPATH` containing `purelib`/`platlib`).

### [`pkg-pymatrix.sh`](./SOURCES/pkg-pymatrix.sh) Multi-Version Runner

```text
pkg-pymatrix.sh [--isolated] [--py-prefix <dir>] [--rpmbuild-flags "<args>"] <specfile> <ver1> [ver2...]
```

Sequentially runs `rpmbuild --define "pyver <ver>" ... -ba <specfile>` across all listed Python versions.

### [`pkg-make.sh`](./SOURCES/pkg-make.sh) `--platform python` Scaffold Generator Options

#### Template Architecture Tree

```text
/usr/src/packages/TEMPLATE/
├── packaging_README_python.md             # Master Python packaging architecture & reference manual
├── packaging_README_go-rust.md            # Rust, Go & C Isolation reference manual
├── SPECS/
│   └── pkg-python-template-xg.spec        # Master RPM template for Python packages & daemons
└── SOURCES/
    ├── python-common.inc                  # Shared Python RPM lifecycle, dependency & path macros
    ├── pkg-pydeps.py                      # Hermetic TOML/CFG/AST dependency & metadata analyzer
    ├── pkg-pybuild.sh                     # Offline PEP 517 builder, script versioner & manifest generator
    ├── pkg-pyverify.sh                    # Buildroot hygiene, .pyc marshal & import smoke verifier
    ├── pkg-pymatrix.sh                    # Multi-version sequential RPM builder
    ├── bootstrap/
    │   ├── install.sh                     # One-time host prerequisite installer (/etc/rpm/macros.cs-template)
    │   └── macros.cs-template             # Defines %{_xg_tpl_root}, %{_xg_tpl_src}, %{_xg_tpl_spec}
    ├── pkg-isostrip.sh                    # Optional isolated ELF stripping helper (loaded from %{_xg_tpl_src})
    ├── pkg-checkiso.sh                    # Optional isolated ELF DT_NEEDED/RPATH/ldd verifier (loaded from %{_xg_tpl_src})
    ├── pkg-make.sh                        # CLI scaffold generator (--platform python)
    └── template.{service,sysusers.conf,tmpfiles.conf,env}
```

#### Template Files & Operational Roles

* **[`pkg-python-template-xg.spec`](./SPECS/pkg-python-template-xg.spec)**: Master Python RPM spec template replacing legacy `setup.py`/host-mutating specs with declarative toggles and `%py_*` macros.
* **[`python-common.inc`](./SOURCES/python-common.inc)**: Core macro engine shared by all Python specs (including non-isolated `pythonXXX`, isolated `pythonXXX-cs`, and bundled `/opt/<app>` daemons).
* **[`pkg-pydeps.py`](./SOURCES/pkg-pydeps.py)**, **[`pkg-pybuild.sh`](./SOURCES/pkg-pybuild.sh)**, **[`pkg-pyverify.sh`](./SOURCES/pkg-pyverify.sh)**, **[`pkg-pymatrix.sh`](./SOURCES/pkg-pymatrix.sh)**: Out-of-spec helpers loaded directly from `%{_xg_tpl_src}` (never copied into `$TOPDIR/SOURCES/` or declared as `Source90`–`Source92`) so specs stay concise and uniform.

#### Scaffold Generation Workflow Diagram

```mermaid
flowchart TD
    IN["pkg-make.sh --platform python --name &lt;pkg&gt; --version &lt;ver&gt;"] --> ARCH{"--source-arch provided?"}
    ARCH -->|"Yes"| INSPECT["Unpack temp tree -> pkg-pydeps.py --mode spec-preview --json"]
    ARCH -->|"No"| DEFAULTS["Use CLI flags & template defaults"]
    INSPECT --> RENDER["Python Template Engine"]
    DEFAULTS --> RENDER
    TPL["pkg-python-template-xg.spec"] --> RENDER
    DAEMON["template.{service,sysusers.conf,tmpfiles.conf,env}"] -.->|"If --daemon"| RENDER
    RENDER --> SPEC["SPECS/python-&lt;name&gt;-xg.spec\n(or SPECS/&lt;name&gt;-xg.spec if --bundled-app)"]
    RENDER --> NOTE["Shared helpers stay in %{_xg_tpl_src}\n(verified by pkg-lint.sh Stage [2/4])"]
```

#### `pkg-make.sh` Python Options Table

| Option | Argument | Default | Description |
| :--- | :---: | :---: | :--- |
| `--platform` | `python` | *(Required)* | Selects `pkg-python-template-xg.spec` (shared helpers load directly from `%{_xg_tpl_src}`). |
| `--name` | String | *(Required)* | Upstream module/package name (validated against `^[a-z0-9][a-z0-9._+-]*$`; outputs `SPECS/python-<name>-xg.spec`, or `SPECS/<name>-xg.spec` with `--bundled-app`). |
| `--version` | String | *(Required)* | Upstream package version (validated against `/` and `..`, as are `--release`, `--git-hash`, `--src-root`, `--bin-name`). |
| `--source-arch` | Path | `""` | Copies source archive into `SOURCES/` and auto-detects `src_root`, `license_file`, `doclist`, `is_pure_python`, `use_cffi`/`cython`/`rust`, `allow_isolated_build`, and native C `BuildRequires`. |
| `--repo-url` | URL | Auto | Upstream URL (or auto-filled from archive `pyproject.toml`/`setup.py`). |
| `--pyver` | `X.Y` | `3.13` | Default target Python version injected when different from `3.13`. |
| `--py-isolated` | Flag | Disabled | Changes `%bcond_with isolated` to `%bcond_without isolated` (isolated `/opt/lib/pythonXXX` default). |
| `--py-prefix` | Dir path | `""` | Custom isolated Python prefix (implicitly enables `--py-isolated`). |
| `--py-owner` / `--py-group` | String | `root` / `root` | Non-root file owner/group for isolated or bundled packages. |
| `--bundled-app` | Flag | Disabled | Sets `%global is_bundled_app 1` (`/opt/<name>` standalone venv). |
| `--allow-isolated-build` | Flag | Auto | Overrides auto-detected `allow_isolated_build` (`0` or `1`). |
| `--iso-deps` / `--libdep1` / `--libpkg1` | Flags | Disabled | Enables `use_iso_deps 1` and configures `/opt/lib/<dep>` linking. |
| `--daemon` | Flag | Disabled | Enables `is_daemon 1` and renders `.service`, `.sysusers.conf`, `.tmpfiles.conf`, `.env`. |
| `--buildrequires` / `--requires` | List | `""` | Injects extra RPM `BuildRequires:` / `Requires:` lines (preserves versioned constraints such as `"openssl-devel >= 3.0"`). |

---

## 10. Step-by-Step Packaging & Deployment Examples

### Quick Start: Automated Generation via `pkg-make.sh`

```bash
# Example 1: Pure-Python library (auto-detected from source tarball)
/usr/src/packages/TEMPLATE/SOURCES/pkg-make.sh \
  --platform python \
  --name markupsafe \
  --version 3.0.4 \
  --release 10 \
  --source-arch /usr/src/redhat/SOURCES/MarkupSafe-3.0.4.tar.gz

# Example 2: Isolated /opt/lib/python315 package owned by non-root service admin 'pyadm'
/usr/src/packages/TEMPLATE/SOURCES/pkg-make.sh \
  --platform python \
  --name pyyaml \
  --version 6.0.4 \
  --pyver 3.15 \
  --py-isolated \
  --py-owner pyadm \
  --py-group pyadm \
  --source-arch /usr/src/redhat/SOURCES/pyyaml-6.0.4.tar.gz

# Example 3: Standalone bundled daemon application (/opt/gunicorn + systemd)
/usr/src/packages/TEMPLATE/SOURCES/pkg-make.sh \
  --platform python \
  --name gunicorn \
  --version 27.0.1 \
  --bundled-app \
  --daemon \
  --source-arch /usr/src/redhat/SOURCES/gunicorn-27.0.1.tar.gz
```

---

### Scenario A: Pure-Python Library / Tool (`noarch`)

Works identically for both legacy `setup.py` packages (implicitly requiring `setuptools`) and modern PEP 517 `pyproject.toml` packages (such as `wheel` and `pip`):

1. **Generate or Edit Spec**:
   - Keep `%global is_pure_python 1`, `%global is_bundled_app 0`, `%global use_iso_deps 0`, and `BuildArch: noarch`.
   - If the upstream package uses a build backend not yet packaged as an RPM (such as `flit_core` in `pip`/`wheel`), guard with `%bcond_without isolated_build` and wire `%global allow_isolated_build %{with isolated_build}`.
2. **Build**:
   ```bash
   # Default /usr Python 3.13
   rpmbuild -ba /usr/src/redhat/SPECS/python-wheel-xg.spec

   # Parallel target /usr Python 3.14
   rpmbuild --define "pyver 3.14" -ba /usr/src/redhat/SPECS/python-wheel-xg.spec
   ```
3. **Result**:
   Produces `python313-wheel-<ver>.noarch.rpm` with `/usr/bin/wheel-3.13` and symlink `/usr/bin/wheel3.13 -> wheel-3.13`, automatic `python3.13dist(packaging) >= 24` runtime dependency, and zero buildroot/metadata leaks.

---

### Scenario B: Binary C / Cython Extension Package (`arch`)

Example: Packaging `PyYAML` (`6.0.4` / `6.0.5`) with Cython-compiled LibYAML bindings (`_yaml.cpython-313-x86_64-linux-gnu.so`):

1. **Configure Native Extension Toggles**:
   ```spec
   %global is_pure_python       0
   %global use_cython           1
   %global allow_isolated_build 0
   %global clean_c_sources      1
   %global srcname              pyyaml
   %global modname              yaml
   %global py_import_modules    yaml,yaml._yaml
   ```
2. **Build & Enforce Native Library Binding**:
   ```spec
   BuildRequires:  libyaml-devel

   %build
   export PYYAML_FORCE_LIBYAML=1
   %py_pep517_build

   %check
   %py_verify_install
   PYTHONPATH=%{buildroot}%{python3_sitearch}:%{buildroot}%{python3_sitelib} PYTHONDONTWRITEBYTECODE=1 \
     %{__python3} -c 'import yaml; assert yaml.__with_libyaml__'
   ```
3. **Build Output**:
   - `pkg-pydeps.py` automatically pulls `python3.13dist(cython) >= 3` and `python3.13dist(setuptools)`.
   - `pkg-pybuild.sh` compiles `_yaml.cpython-313-x86_64-linux-gnu.so` (`0755`), strips generated `.c` files and prunes them from `RECORD`, and emits `python_pkg.files`.
   - RPM auto-generates ELF requirement `libyaml-0.so.2()(64bit)` alongside `python(abi) = 3.13`.

---

### Scenario C: Isolated Python Stack (`/opt/lib/pythonXXX`) & Isolated C Dependencies

Build any spec—pure or native/Rust—into an isolated runtime prefix with optional non-root admin ownership and isolated `/opt/lib` C libraries:

1. **Isolated Pure or Standard Library Build (`--with isolated`)**:
   ```bash
   rpmbuild \
     --with isolated \
     --define "pyver 3.15" \
     --define "py_owner pyadm" \
     --define "py_group pyadm" \
     -ba /usr/src/redhat/SPECS/python-markupsafe-xg.spec
   ```
   Or build across multiple versions cleanly using [`pkg-pymatrix.sh`](./SOURCES/pkg-pymatrix.sh):
   ```bash
   /usr/src/redhat/SOURCES/pkg-pymatrix.sh --isolated \
     --rpmbuild-flags "--define 'py_owner pyadm' --define 'py_group pyadm'" \
     /usr/src/redhat/SPECS/python-markupsafe-xg.spec 3.13 3.14 3.15
   ```
2. **Linking an Isolated `/opt/lib` C Library (`use_iso_deps 1`)**:
   ```spec
   %global is_pure_python       0
   %global use_cffi             1
   %global use_iso_deps         1
   %global libdep1              libgit2
   %global libpkg1              libgit2
   %global iso_forbidden_needed libssl\.so\.|libcrypto\.so\.
   ```
   - `%py_setup_env` configures `PKG_CONFIG_PATH` and `-Wl,-rpath,/opt/lib/libgit2/lib64` (forwarding into `RUSTFLAGS` when `use_rust 1`).
   - `%py_verify_install` runs both `pkg-pyverify.sh` and `pkg-checkiso.sh`, guaranteeing zero OS library leaks.

---

### Scenario D: Standalone Bundled App Daemon (`/opt/<app>` + Systemd)

Example: Packaging `gunicorn` as a self-contained service in `/opt/gunicorn` running under its own unprivileged user (`is_bundled_app 1`, `is_daemon 1`):

1. **Place Daemon Files (`Source20`–`Source23`)**:
   Ensure `gunicorn.service`, `gunicorn.sysusers.conf`, `gunicorn.tmpfiles.conf`, and `gunicorn.env` exist in `SOURCES/` (automatically rendered when scaffolded via `pkg-make.sh --bundled-app --daemon`).
2. **Set Bundled & Daemon Toggles**:
   ```spec
   %global is_pure_python       0
   %global is_bundled_app       1
   %global allow_isolated_build 0
   %global is_daemon            1
   %global py_owner             root
   %global py_group             gunicorn
   ```
3. **Build**:
   `pkg-pybuild.sh` constructs a relocatable venv at `/opt/gunicorn` (anchoring interpreter symlinks cleanly to host `%{__python3}` with zero buildroot strings), byte-compiles all packages, installs systemd units/sysusers/tmpfiles, and runs `pkg-pyverify.sh` against `/opt/gunicorn`.

---

### Deployment & Verification Guide

#### Installing & Running Isolated / Bundled Packages
```bash
# 1. Install standard or isolated RPM as root
sudo dnf install -y /usr/src/redhat/RPMS/x86_64/python315-cs-pyyaml-6.0.4-10.el9.xg.x86_64.rpm

# 2. Verify isolated directory & file ownership (e.g. non-root admin owner)
rpm -qplv /usr/src/redhat/RPMS/x86_64/python315-cs-pyyaml-6.0.4-10.el9.xg.x86_64.rpm | head -n 15

# 3. Verify daemon status (if is_daemon = 1)
sudo systemctl enable --now <subpkg_name>.service
sudo systemctl status <subpkg_name>.service

# 4. (Optional) Pin RPM-owned sitearch packages before non-root pip installs in /opt/lib/python315
/opt/lib/python315/bin/python3.15 -c '
import importlib.metadata as m
lines = sorted(
    f"{d.name}=={d.version}"
    for d in m.distributions()
    if (d.read_text("INSTALLER") or "").strip() == "rpm"
)
print("\n".join(lines))
' > /opt/lib/python315/rpm-constraints.txt
PIP_CONSTRAINT=/opt/lib/python315/rpm-constraints.txt /opt/lib/python315/bin/pip3.15 install <pure-python-pkg>
```

#### Binary & Metadata Hygiene Verification
```bash
# Confirm versioned CLI tools without unversioned conflicts
rpm -qpl /usr/src/redhat/RPMS/noarch/python313-pip-26.3.1-10.el9.xg.noarch.rpm | grep /bin/
# /usr/bin/pip-3.13
# /usr/bin/pip3.13

# Confirm compiled C extension SONAME dependencies and /opt/lib RPATH (when use_iso_deps = 1)
readelf -d /opt/lib/python315/lib64/python3.15/site-packages/<pkg>/*.so | grep -E 'NEEDED|RUNPATH|RPATH'
ldd /opt/lib/python315/lib64/python3.15/site-packages/<pkg>/*.so

# Confirm pythonX.Ydist(...) provides & requires
rpm -qp --provides /usr/src/redhat/RPMS/noarch/python313-wheel-0.48.0-10.el9.xg.noarch.rpm
rpm -qp --requires /usr/src/redhat/RPMS/noarch/python313-wheel-0.48.0-10.el9.xg.noarch.rpm
```
