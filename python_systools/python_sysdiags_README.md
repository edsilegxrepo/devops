# Python System Diagnostics (`python_sysdiags.py`)

## 1. Application Overview and Objectives

The **Python System Diagnostics** script is a command-line tool designed to provide a comprehensive, detailed report on the Python interpreter's configuration and its interaction with the underlying system. Its primary objective is to help developers, system administrators, and security engineers quickly diagnose issues related to the Python build environment, library linkage (especially OpenSSL), and system capabilities.

The script can produce output in either a human-readable text format or a machine-readable JSON format, making it suitable for both interactive use and automated CI/CD pipelines.

## 2. Architecture and Design Choices

The script is designed with a focus on **modularity**, **separation of concerns**, and **extensibility**.

### 2.1 Core Components

- **`SystemDiagnostics` Class**: Encapsulates all data-gathering logic as atomic methods returning structured dictionaries.
- **Shared Helpers (`lib/python_common.py`)**: Delegates ELF `DT_RPATH`/`DT_RUNPATH`/`ldd` audits in `get_isolation_audit()` to `TEMPLATE/SOURCES/pkg-checkiso.sh` via `run_checkiso()`, and calls `check_sysconfig_hygiene()` in `get_python_build_config()` (`hygiene_warnings`).
- **Separation of Concerns (Data vs. Presentation)**: Passes aggregated dictionaries to `print_text_report()`, `print_json_report()`, or `compare_json_reports()`.
- **Dispatch Table & Strict Gate**: Maps CLI flags to `SystemDiagnostics` methods; `--strict` / `--check-iso` exits non-zero if isolation fails or `hygiene_warnings` are present.
- **Platform-Aware and Version-Safe**: Enforces Python 3.10+, gates `_zstd` on Python `>= 3.14` and `_blake2` on `3.13`, guards `ssl.PROTOCOL_TLSv1_2` for OpenSSL 4.0+ (`"N/A (removed in OpenSSL 4+)"`), handles `None` in `CFLAGS`/`LDFLAGS`/`PGO_PROF_USE_FLAG`, and formats `RLIMIT_AS` safely for both numeric and `"Unlimited"` values.

## 3. Operational Flow and Control Logic

The following diagram illustrates the sequence from CLI invocation to report generation.

```mermaid
graph TD
    A[CLI Invocation] --> B{argparse: Parse Arguments}
    B --> C[Validate Python Version >= 3.10]
    C --> D[Initialize SystemDiagnostics Engine]
    D --> E[Dispatch Map Selection]
    
    subgraph "Diagnostic Engine (SystemDiagnostics)"
        E --> F[get_python_env_details]
        E --> G[get_openssl_info]
        E --> H[get_isolation_audit]
        E --> I[...]
    end
    
    F & G & H & I --> J[Aggregate Results Dictionary]
    J --> K{Output Format Selection}
    K -->|Text| L[print_text_report]
    K -->|JSON| M[print_json_report]
    L --> N[Output to STDOUT]
    M --> N
```

## 4. Dependencies

### 4.1 Internal Dependencies (Standard Library)
The utility relies primarily on the Python Standard Library:
- `ssl`, `hashlib`: Cryptographic and protocol auditing.
- `sysconfig`: Access to build-time configuration variables.
- `importlib`: Dynamic module resolution.
- `argparse`: Command-line interface management.
- `subprocess`, `re`: Binary header inspection.
- `resource`: (Unix-only) System resource limits.

### 4.2 External & Shared Dependencies
- **`lib/python_common.py`**: Provides `check_sysconfig_hygiene()` and `run_checkiso()`.
- **`TEMPLATE/SOURCES/pkg-checkiso.sh`**: Invoked by `--isolation` / `--strict` to check `sys.executable` plus 8 base C extensions (`_ssl`, `_hashlib`, `_sqlite3`, `pyexpat`, `zlib`, `_bz2`, `_lzma`, `_ctypes`), plus `_zstd` (3.14+) and `_blake2` (3.13).
- **`readelf`**: Required for the `--isolation` header summary (`RPATH` / `RUNPATH`).

## 5. Pre-Execution Requirements (Environment Isolation)

To ensure accurate diagnostic results, it is recommended to unset environment variables that might shadow the interpreter's default behavior:
```bash
unset PYTHONPATH PYTHONHOME PYTHON PYTHON_PLATFORM
```

## 6. Command-Line Arguments

If no specific check is requested, `--all` is assumed.

| Argument | Description |
| :--- | :--- |
| `--json` | Output results in JSON format. |
| `--strict`, `--check-iso` | Exit non-zero if isolation leaks, `DT_RUNPATH`, or `sysconfig` `hygiene_warnings` occur (automatically includes `--isolation`). |
| `--compare A_JSON B_JSON` | Compare two JSON snapshots generated with `--json` and exit `0` if identical or `1` if differences are found. |
| `--env` | Display Python Interpreter & Environment details. |
| `--build` | Display Python Build-Time Configuration (includes `hygiene_warnings`). |
| `--paths` | Display Python Module Search Path (`sys.path`). |
| `--stdlib` | Display Key Standard Library C-Extensions check. |
| `--math` | Display Math Module C-Functionality Check. |
| `--ssl` | Display OpenSSL & SSL Module Information. |
| `--tls13` | Display TLS 1.3 Capability Check. |
| `--hashlib` | Display Hashlib Functionality Check. |
| `--rlimits` | Display System Resource Limits (Unix-like only). |
| `--optimizations` | Display Performance & Optimization Audit (PGO/LTO). |
| `--isolation` | Display Binary Search Strategy (Isolation Audit). |
| `--pypi_bundle` | Display Core Module Inventory (IT Business Bundle). |
| `--thread` | Display Threading & GIL Governance status. |
| `--all` | Display all sections (default). |
| `-h, --help` | Show this help message and exit. |

## 7. Examples

### Example 1: Running a Full System Diagnostic (Human-Readable)

To get a complete report in the default text format, run the script with no arguments.

```bash
python3 python_sysdiags.py
```

### Example 2: Getting a Full Report in JSON Format

To get all diagnostic data in a structured JSON format, use the `--json` flag. This is ideal for automation.

```bash
python3 python_sysdiags.py --json
```
```json
{
  "env": {
    "executable": "/usr/bin/python3",
    "version": "3.12.3 ...",
    "platform": "linux"
  },
  "build": {
    "compiler": "gcc",
    "debug_build": "no"
  }
}
```

### Example 3: Targeted Diagnostic (SSL & TLS 1.3)
```bash
python3 python_sysdiags.py --ssl --tls13 --json
```
```json
{
  "ssl": {
    "openssl_version": "OpenSSL 3.0.13 30 Jan 2024",
    "protocol_tls_client": "Protocol.TLS_CLIENT"
  },
  "tls13": {
    "status": "OK",
    "details": "SSLContext created with minimum TLS 1.3 version."
  }
}
```

### Example 4: Security & Isolation Audit
Performs a live binary header audit to verify RPATH/RUNPATH integrity.
```bash
python3 python_sysdiags.py --isolation
```

### Example 5: Performance & Optimization Audit
Checks for PGO and LTO build-time optimizations.
```bash
python3 python_sysdiags.py --optimizations
```

### Example 6: Strict CI Isolation & Hygiene Gate
```bash
/opt/lib/python314/bin/python3.14 python_sysdiags.py --build --isolation --strict
```

### Example 7: Comparing Two Environment Snapshots
```bash
python3 python_sysdiags.py --compare before.json after.json
```
