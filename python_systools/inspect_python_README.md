# Technical Specification: Python Build Isolation Auditor (`inspect_python.py`)
**Version:** v1.2.0 (`2026/12/11`)

## 1. Application Overview and Objectives
`inspect_python.py` serves as a high-assurance validation gate within the Python 3.13+ / 3.14+ build orchestration pipeline. Its primary objective is to verify that the newly compiled interpreter and its associated extension modules are strictly isolated from the host environment and compliant with architectural hardening requirements.

### Core Objectives:
*   **Environment Neutrality**: Ensure no build-time absolute paths leak into the runtime `sys.path`, module `__file__` locations, or internal `sysconfig` metadata.
*   **Library Isolation**: Validate that core C-extensions (`libpython`, `libexpat`, `libsqlite3`, `libssl`, `libcrypto`) exclusively resolve their dependencies from the isolated `/opt/lib` stack (and the selected TLS provider: `aws-lc` or `openssl`).
*   **Binary Relocatability**: Enforce `$ORIGIN`-first `RPATH` headers and prohibit `RUNPATH` to ensure the prefix remains portable and resistant to `LD_LIBRARY_PATH` hijacking.
*   **Performance & Hardening Verification**: Audit the persistence of PGO, LTO, computed gotos, and linker hardening metadata in the `sysconfig` registry.

## 2. Architecture and Design Choices
The auditor employs a 7-tier sequential validation strategy followed by an informational GIL status report. Tiers 1, 3, 4, 5, and 6 are hard gates (any failure produces exit code `1`); Tiers 2 and 7 emit `WARNING` diagnostics without failing portability across EL8/9/10 and Debian/Ubuntu.

### Granular 7-Tier Audit Sequence:
1.  **Environment Isolation (Tier 1 — `check_path_isolation`)**: Verifies `sys.path` does not contain `/usr/src/redhat/BUILD/` or non-`BUILDROOT` `/usr/src/redhat/` leaks (excluding `cwd` and `script_dir`).
2.  **Distribution Metadata (Tier 2 — `check_platlibdir`)**: Checks `PLATLIBDIR` consistency (`lib64` on RedHat, `lib` on Debian/Ubuntu). Emits a non-fatal `WARNING` on mismatch.
3.  **Core Module Load & Prefix Isolation (Tier 3 — `check_core_modules`)**: Imports **30 base modules** (`_posixsubprocess`, `pyexpat`, `ssl`, `_ssl`, `hashlib`, `_hashlib`, `sqlite3`, `zlib`, `bz2`, `lzma`, `_thread`, `_multiprocessing`, `_decimal`, `readline`, `_curses`, `_gdbm`, `_uuid`, `Cython`, `cffi`, `pip`, `setuptools`, `wheel`, `build`, `certifi`, `requests`, `virtualenv`, `dateutil`, `packaging`, `installer`, `piptools`), plus **`_zstd` and `_hmac`** on Python `>= 3.14` (32 total). Verifies every non-builtin `__file__` resides within `sys.prefix`.
4.  **Deep Functional Integrity (Tier 4 — `check_functional_extensions`)**: Executes real-world tests across Expat XML parsing, SQLite `:memory:` SQL operations, SSL context creation, `hashlib.sha256`, `Cython`, `cffi.FFI()`, `requests`, `python-dateutil`, and PEP 784 `compression.zstd` round-trip compression on Python `>= 3.14`.
5.  **Recursive Binary Audit (Tier 5 — `check_binary_isolation`)**: Walks `sys.prefix`, inspects every non-symlink `\x7fELF` file using `readelf -d` (prohibiting `RUNPATH`, requiring `$ORIGIN` first in `RPATH` when `NEEDED` includes `LIBS_FOR_ISOLATION`, and requiring `/opt/lib` in `RPATH` when `--custom-libs` is active), and runs `ldd` with staged `LD_LIBRARY_PATH` and `LD_PRELOAD` isolation to reject unresolved libs, system-path leaks (`/usr/lib64/`, `/lib64/`, `/usr/lib/`, `/lib/`, `/usr/src/`, plus Debian multiarch `/usr/lib/x86_64-linux-gnu/`, `/lib/x86_64-linux-gnu/`), and mismatched TLS providers.
6.  **Internal State Audit (Tier 6 — `check_internal_variables`)**: Verifies `sys.prefix`, `sys.base_prefix`, `sys.exec_prefix`, `sys.base_exec_prefix`, `sys.executable`, and `sysconfig` paths (`stdlib`, `platstdlib`, `purelib`, `platlib`, `include`) reside within `sys.prefix`.
7.  **Performance & Hardening Metadata (Tier 7 — `check_performance_metadata`)**: Audits `HAVE_COMPUTED_GOTOS`, `Py_LTO` / `-flto`, PGO (`-fprofile-use` / `-fprofile-generate`), and `CONFIGURE_LDFLAGS` (`-Wl,-z,relro`, `-Wl,-z,now`, `-Wl,-s`, plus `redhat-hardened-ld` on RedHat). Emits non-fatal `WARNING`s if absent.
8.  **Threading & GIL Status (Info-Only — `check_gil_status`)**: Prints `sys._is_gil_enabled()`, `sys.flags.nogil`, and (when `--verbose`) `Py_GIL_DISABLED` without affecting the exit code.

## 3. Data Flow and Control Logic
The application follows a deterministic flow from CLI ingestion and tool verification to sequential tier aggregation.

### Operational Flow Diagram:
```mermaid
graph TD
    A["CLI Ingestion (argparse)"] --> B{"Tool Check: readelf & ldd"}
    B -- "Missing Tools" --> C["Exit Code 1"]
    B -- "Tools OK" --> D["Environment Display"]
    D --> E["Tier 1: Path Isolation"]
    E --> G1["Tier 2: PLATLIBDIR (Warn Only)"]
    G1 --> G2["Tier 3: 30/32 Core Modules"]
    G2 --> G3["Tier 4: Functional Extensions"]
    G3 --> H["Tier 5: Recursive ELF RPATH & ldd"]
    H --> I1["Tier 6: Internal sys/sysconfig State"]
    I1 --> I2["Tier 7: Perf & Hardening (Warn Only)"]
    I2 --> G4["Info Only: check_gil_status"]
    G4 --> K{"Hard Tiers (1,3,4,5,6) OK?"}
    K -- "No" --> L["Exit Code 1"]
    K -- "Yes" --> M["Exit Code 0"]
```

### Control Logic:
*   **Binary Discovery**: Uses `os.walk` for recursive traversal, skipping symlinks and files smaller than 4 bytes. ELF identification checks the `\x7fELF` magic-byte signature rather than file extensions.
*   **Staged `ldd` Isolation**: Before invoking `ldd`, `check_binary_isolation()` strips inherited `LD_PRELOAD`, prepends `prefix/<platlibdir>` to `LD_LIBRARY_PATH`, and sets `LD_PRELOAD` for any `NEEDED` libraries present in `prefix/<platlibdir>` so an existing `/opt/lib/python3` installation on the host does not shadow staged libraries.
*   **TLS Provider Enforcement**: Under `--custom-libs`, `libssl` and `libcrypto` must resolve under `/opt/lib/aws-lc/` (when `--ssl-provider=aws-lc`) or `/opt/lib/openssl/` (when `--ssl-provider=openssl` or `openssl4`). Without `--custom-libs`, `ldd` rejects only `BUILD`-tree leaks outside `sys.prefix`.

## 4. Dependencies
The auditor relies exclusively on binutils/glibc diagnostics and Python Standard Library modules.

### External Utilities:
*   **`readelf` (`binutils`)**: Non-intrusive static inspection of ELF `NEEDED`, `RPATH`, and `RUNPATH` dynamic tags.
*   **`ldd` (`glibc-common` / `libc-bin`)**: Runtime shared-library resolution verification.

### Python Standard Library Modules:
*   **`argparse`**: CLI argument parsing and `--ssl-provider` validation.
*   **`importlib.util`**: Programmatic module import and prefix-anchoring verification.
*   **`os`, `re`, `shutil`, `sys`**: Filesystem traversal, ELF/readelf regex parsing, binary lookup, and interpreter state checks.
*   **`subprocess`**: Invoking `readelf` and `ldd` with sanitized environment variables.
*   **`sysconfig`**: Retrieving `PLATLIBDIR`, `sysconfig` paths, and `CONFIGURE_CFLAGS`/`CONFIGURE_LDFLAGS` metadata.

## 5. Command Line Arguments
The script supports arguments to control audit verbosity, isolation strictness, and expected TLS provider.

| Argument | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `--verbose` | Boolean Flag | `False` | Prints `sys.path`, per-module paths, validated `RPATH` headers, `ldd` resolution paths, OpenSSL strings, `Py_GIL_DISABLED`, and hardening flag confirmations. |
| `--custom-libs` | Boolean Flag | `False` | Enforces strict `/opt/lib` isolation: requires `/opt/lib` in `RPATH`, forbids system-path resolution for `LIBS_FOR_ISOLATION`, and enforces `--ssl-provider` paths. |
| `--ssl-provider` | Choice (`aws-lc`, `openssl`, `openssl4`) | `aws-lc` | Expected isolated TLS provider subdirectory under `/opt/lib` (`aws-lc` or `openssl` for both `openssl` and `openssl4`). |

## 6. Detailed Examples

### Standalone Production Audit
Verify an existing installation in `/opt/lib/python3` linked against AWS-LC:
```bash
/opt/lib/python3/bin/python3.14 -I inspect_python.py --verbose --custom-libs --ssl-provider=aws-lc
```

### Build-Pipeline Integration
Typical invocation during the `validate` phase of `python_build.sh` inside a staging `BUILDROOT`:
```bash
PYTHONHOME="${STAGING_ROOT}" \
LD_LIBRARY_PATH="${STAGING_ROOT}/lib64" \
LD_PRELOAD="${STAGING_ROOT}/lib64/libpython3.14.so.1.0" \
"${STAGING_ROOT}/bin/python3.14" -I inspect_python.py --verbose --custom-libs --ssl-provider=aws-lc
```

### Targeted Library Scope Customization
To adjust which shared libraries must be isolated from system paths, update `LIBS_FOR_ISOLATION` in [inspect_python.py](file:///e:/data/devel/build/code/private/devops/python_systools/inspect_python.py#L64):
```python
# Default: ['libpython', 'libexpat', 'libsqlite3', 'libssl', 'libcrypto']
```
