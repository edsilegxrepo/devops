# Technical Specification: Python Build Isolation Auditor (`inspect_python.py`)
**Version:** v1.2.0 (`2026/12/11`)

## 1. Application Overview and Objectives
`inspect_python.py` serves as a validation gate within the Python 3.13+ / 3.14+ / 3.15+ build pipeline. It verifies that the newly compiled interpreter and its extension modules are isolated from the host environment and free of build-time leaks.

### Core Objectives:
*   **Environment Neutrality**: Ensure no build-time absolute paths (`RPM_BUILD_DIR`, defaulting to `/usr/src/redhat`) leak into `sys.path`, module `__file__` locations, or internal `sysconfig` paths.
*   **Binary Isolation (Single Source of Truth)**: Delegate recursive ELF `DT_RPATH` / `DT_RUNPATH` / `ldd` checks to `TEMPLATE/SOURCES/pkg-checkiso.sh` via `lib/python_common.py` (`run_checkiso()`).
*   **Sysconfig Hygiene**: Reject leaked build-only flags (`BUILDROOT`, literal `$$ORIGIN`, `-Wl,-Bsymbolic`, `-flto=auto`) in user-facing `sysconfig` variables.
*   **Performance & Hardening Verification**: Audit PGO, LTO, computed gotos, and linker hardening metadata in `sysconfig`.

## 2. Architecture and Design Choices
The auditor executes an **8-tier sequential validation strategy** followed by an informational GIL status report. Tiers **1, 3, 4, 5, 6, and 7** are hard gates (any failure produces exit code `1`); Tiers **2** and **8** emit `WARNING` diagnostics without failing portability across EL8/9/10 and Debian/Ubuntu.

### Granular 8-Tier Audit Sequence:
1.  **Path Isolation (Tier 1 — `check_path_isolation`, hard gate)**: Verifies `sys.path` does not contain `<SRC_PREFIX>/BUILD/` or non-`BUILDROOT` `<SRC_PREFIX>/` leaks (excluding `cwd` and `script_dir`). `SRC_PREFIX` is read from `RPM_BUILD_DIR` (default `/usr/src/redhat`).
2.  **Distribution Metadata (Tier 2 — `check_platlibdir`, warn-only)**: Checks `PLATLIBDIR` consistency (`lib64` on RedHat, `lib` on Debian/Ubuntu).
3.  **Core Module Load & Prefix Isolation (Tier 3 — `check_core_modules`, hard gate)**: Imports **17 base stdlib modules** (`_posixsubprocess`, `pyexpat`, `ssl`, `_ssl`, `hashlib`, `_hashlib`, `sqlite3`, `zlib`, `bz2`, `lzma`, `_thread`, `_multiprocessing`, `_decimal`, `readline`, `_curses`, `_gdbm`, `_uuid`). Unless `--core-only` is set, also imports **13 legacy PyPI bundle modules** (`Cython`, `cffi`, `pip`, `setuptools`, `wheel`, `build`, `certifi`, `requests`, `virtualenv`, `dateutil`, `packaging`, `installer`, `piptools`). On Python `>= 3.14` adds **`_zstd` and `_hmac`**; on Python `3.13` adds **`_blake2`**. Verifies every non-builtin `__file__` resides under `sys.prefix`.
4.  **Functional Integrity (Tier 4 — `check_functional_extensions`, hard gate)**: Runs real-world checks for Expat XML parsing, SQLite `:memory:` SQL operations, SSL context creation, `hashlib.sha256`, and PEP 784 `compression.zstd` round-trip compression on Python `>= 3.14`. Unless `--core-only` is set, also checks `Cython`, `cffi.FFI()`, `requests`, and `python-dateutil`.
5.  **Recursive Binary Isolation (Tier 5 — `check_binary_isolation`, hard gate)**: Delegates recursive ELF `DT_RPATH`, forbidden `DT_RUNPATH`, and `ldd` resolution auditing across `sys.prefix` to `TEMPLATE/SOURCES/pkg-checkiso.sh` via `lib.python_common.run_checkiso()`. Passes `--srcbase /opt/lib`, `--libdir <prefix>/<platlibdir>` when `/opt/lib` is in `sys.prefix` and `--no-origin` is not set (otherwise `--preload-dir <prefix>/<platlibdir>`), and optional `--stems`.
6.  **Internal State Audit (Tier 6 — `check_internal_variables`, hard gate)**: Verifies `sys.prefix`, `sys.base_prefix`, `sys.exec_prefix`, `sys.base_exec_prefix`, `sys.executable`, and `sysconfig` paths (`stdlib`, `platstdlib`, `purelib`, `platlib`, `include`) reside within `sys.prefix`.
7.  **Sysconfig Hygiene (Tier 7 — `check_sysconfig_hygiene`, hard gate)**: Calls shared `lib.python_common.check_sysconfig_hygiene()` to fail if `BUILDROOT`, literal `$$ORIGIN`, `-Wl,-Bsymbolic`, or `-flto=auto` leaked into user-facing `CFLAGS` / `LDFLAGS` / `CONFIGURE_LDFLAGS`.
8.  **Performance & Hardening Metadata (Tier 8 — `check_performance_metadata`, warn-only)**: Audits `HAVE_COMPUTED_GOTOS`, `Py_LTO` / `-flto`, PGO (`-fprofile-use` / `-fprofile-generate`), and `CONFIGURE_LDFLAGS` (`-Wl,-z,relro`, `-Wl,-z,now`, `-Wl,-s`, plus `redhat-hardened-ld` on RedHat).
9.  **Threading & GIL Status (Info-Only — `check_gil_status`)**: Prints `sys._is_gil_enabled()`, `sys.flags.nogil`, and (when `--verbose`) `Py_GIL_DISABLED` without affecting the exit code.

## 3. Data Flow and Control Logic

```mermaid
graph TD
    A["CLI Ingestion (argparse)"] --> B{"Tool Check: readelf & ldd"}
    B -- "Missing Tools" --> C["Exit Code 1"]
    B -- "Tools OK" --> D["Environment Display"]
    D --> E["Tier 1: Path Isolation"]
    E --> G1["Tier 2: PLATLIBDIR (Warn Only)"]
    G1 --> G2["Tier 3: Core Modules"]
    G2 --> G3["Tier 4: Functional Extensions"]
    G3 --> H["Tier 5: lib.python_common.run_checkiso() -> pkg-checkiso.sh"]
    H --> I1["Tier 6: Internal sys/sysconfig State"]
    I1 --> I2["Tier 7: Sysconfig Hygiene"]
    I2 --> I3["Tier 8: Perf & Hardening (Warn Only)"]
    I3 --> G4["Info Only: check_gil_status"]
    G4 --> K{"Hard Tiers (1,3,4,5,6,7) OK?"}
    K -- "No" --> L["Exit Code 1"]
    K -- "Yes" --> M["Exit Code 0"]
```

## 4. Dependencies

### Shared Helper & Template Verifier:
*   **`lib/python_common.py`**: Supplies `DEFAULT_TPL_SRC`, `check_sysconfig_hygiene()`, and `run_checkiso()`.
*   **`pkg-checkiso.sh`** (under `--tpl-src`, default `$XG_TPL_SRC` or `/usr/src/packages/TEMPLATE/SOURCES`): Executes the recursive ELF `DT_RPATH` / `DT_RUNPATH` / `ldd` audit.

### External Utilities:
*   **`readelf` (`binutils`)** and **`ldd` (`glibc-common` / `libc-bin`)**: Checked upfront by `check_tools()`.

### Python Standard Library Modules:
*   `argparse`, `contextlib`, `importlib.util`, `io`, `json`, `os`, `shutil`, `sys`, `sysconfig`.

## 5. Command Line Arguments

| Argument | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `--verbose` | Flag | `False` | Prints `sys.path`, per-module paths, full `pkg-checkiso.sh` output, OpenSSL strings, `LDFLAGS`, `Py_GIL_DISABLED`, and hardening confirmations. |
| `--custom-libs` | Flag | `False` | Accepted for pipeline compatibility (strict `/opt/lib` ELF isolation is enforced by `pkg-checkiso.sh` with `--srcbase /opt/lib`). |
| `--ssl-provider` | Choice (`aws-lc`, `openssl`, `openssl4`, `openssl-cs`) | `aws-lc` | Accepted TLS provider selector for pipeline compatibility (`aws-lc`, `openssl`, `openssl4`, or `openssl-cs`). |
| `--core-only` | Flag | `False` | Audit stdlib extensions only (skip legacy 13-package PyPI bundle imports and functional tests). |
| `--no-origin` | Flag | `False` | Pass staged `libdir` via `--preload-dir` instead of `--libdir` (used for non-isolated `/usr` alt-python builds). |
| `--json` | Flag | `False` | Emit a structured JSON summary containing per-check `passed` / `output` and `gil_info`. |
| `--tpl-src` | String | `DEFAULT_TPL_SRC` | Path to `TEMPLATE/SOURCES` containing `pkg-checkiso.sh` (env: `XG_TPL_SRC`, default `/usr/src/packages/TEMPLATE/SOURCES`). |
| `--stems` | String | `""` | Space-separated extra library stems passed through to `pkg-checkiso.sh --stems`. |

> [!NOTE]
> The script source currently parses `--custom-libs` and `--ssl-provider` for CLI compatibility with [python_build.sh](file:///usr/src/redhat/SOURCES/python_build.sh), while Tier 5 delegates all library-resolution checks uniformly to `pkg-checkiso.sh` (`--srcbase /opt/lib`).

## 6. Detailed Examples

### Standalone Production Audit (Isolated `/opt/lib` Core Build)
```bash
/opt/lib/python314/bin/python3.14 -I /home/users/builder/scripts/inspect_python.py \
  --verbose --core-only --custom-libs --ssl-provider=aws-lc
```

### Build-Pipeline Integration (`python_build.sh --step verify`)
Typical invocation against a staged `BUILDROOT` (with extra isolated library stems):
```bash
PYTHONHOME="${STAGING_ROOT}" \
LD_LIBRARY_PATH="${STAGING_ROOT}/lib64" \
LD_PRELOAD="${STAGING_ROOT}/lib64/libpython3.14.so.1.0" \
"${STAGING_ROOT}/bin/python3.14" -I /home/users/builder/scripts/inspect_python.py \
  --verbose --core-only --custom-libs --ssl-provider=aws-lc \
  --stems "libssl libcrypto libexpat libsqlite3 libz libbz2 liblzma libffi libzstd"
```

### Non-Isolated `/usr` Alt-Python Audit with JSON Output
```bash
"${STAGING_ROOT}/bin/python3.14" -I /home/users/builder/scripts/inspect_python.py \
  --core-only --no-origin --json
```
