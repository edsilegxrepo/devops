# Python Module Manager (`py_module_manager.sh`)

## 1. Overview and Objectives
The `py_module_manager.sh` is a modular, cross-platform Bash utility designed to manage the lifecycle of Python packages within specific environments. Its primary objective is to provide a reliable bridge between the live Python environment and a version-controlled registry file, enabling:
- **Environment Replication**: Capturing (`backup`) and recreating (`restore`) package states.
- **Controlled Lifecycle**: Direct installation and removal of packages with automatic registry synchronization.
- **Portability**: Seamless operation across Linux, Cygwin, and MSYS2 environments.
- **Reconciliation**: Auditing live environments against target states to identify drift.

## 2. Architecture and Design Choices
### 2.1 Centralized Configuration (`CONF`)
The script utilizes a single associative array (`CONF`) as the "Source of Truth" for all operational state. This ensures a consistent value resolution hierarchy:
1. **Command Line Flags** (Highest priority)
2. **Environment Variables**
3. **Hardcoded Defaults** (Lowest priority)

### 2.2 Portability Layer (`normalize_path` & `to_py_path`)
To support hybrid Windows/Unix environments (Cygwin/MSYS2) alongside Linux, the script implements a two-way normalization layer:
- `normalize_path()` detects `$OSTYPE` (`cygwin*` / `msys*`) and converts Windows paths to POSIX paths via `cygpath -u` for Bash filesystem checks (`[ -d ]`, `[ -w ]`, `mktemp`, `mv`).
- `validate_env()` probes `sys.platform` once; when the target interpreter is a **native Windows Python (`win32`)** (as opposed to Cygwin/MSYS2 Python), `to_py_path()` converts registry paths passed to `pip install -r` and `status` via `cygpath -m` (`C:/...`), avoiding backslash-escaping issues and Cygwin's lack of automatic POSIX argument conversion.

### 2.3 Fail-Fast Strategy
The script enforces strict error handling using `set -euo pipefail`. Every critical path is protected by explicit validation checks to ensure that incomplete or corrupted state changes are never committed to the registry or the live environment.

## 3. Data Flow and Control Logic

### 3.1 Operational Flow
The utility follows a sequential pipeline from input resolution to state persistence.

```mermaid
graph TD
    A[CLI Args / Env Vars] --> B[parse_args]
    B --> C{Normalization}
    C -->|Cygwin/MSYS| D[cygpath Resolution]
    C -->|Linux| E[Direct Path Usage]
    D --> F[validate_env]
    E --> F
    F --> G{Action Routing}
    G -->|Backup/List| H[Registry Read/Write]
    G -->|Restore/Install/Remove| I[Pip Execution]
    I --> J[Post-Op Registry Sync]
    J --> K[Final Status Report]
```

### 3.2 Code Relations
- **Input Processing**: `parse_args` handles complex colon-prefixed actions (`install:pkg1,pkg2`).
- **Validation**: `validate_env` ensures binary executability and registry write permissions.
- **Reconciliation & Diff Engine**: `status_pkg_list` runs a single-pass Python `importlib.metadata.distributions()` + registry parser (preserving URL `#subdirectory=`/`#egg=` fragments, handling `===`, `==`, ` @ `, evaluating constraints via `packaging.specifiers.SpecifierSet` when available or reporting `CONSTRAINT`, checking `direct_url.json`, normalizing per PEP 503, and emitting `text` or `json`). `diff_registries` compares two snapshots offline in `text` or `json`.
- **Wheelhouse, Dependency Check & ELF Audit**: Supports offline `--no-index` / `--find-links` / `--require-hashes` / `download:<dir>`, standalone `--action=check` (plus warn-only post-op `pip check` after `install`/`remove`/`restore`), and Linux-only `--check-elf` delegating to `TEMPLATE/SOURCES/pkg-checkiso.sh`.

## 4. Dependencies
The script is designed to be lightweight but requires the following external components:

| Dependency | Required For | Note |
| :--- | :--- | :--- |
| **Bash 4.3+** | Base Logic | Required for associative arrays (`declare -A`), namerefs (`local -n`), `mapfile`, and `${var,,}`. |
| **pip / sysconfig / importlib.metadata** | All Live Actions | Accessible as modules (`python -m pip`, `python -m sysconfig`, `importlib.metadata`). |
| **jq** | JSON Output | Hard dependency for `--format=json`. |
| **cygpath** | Windows Portability | Used on Cygwin/MSYS2 (`-u` for Bash paths, `-m` for native `win32` Python). |
| **Standard GNU Tools** | Text & Atomic I/O | `awk`, `mktemp`, `mv`, `chmod`, `printf`, `sort`, `tr`, `wc` (plus optional `rpm` for ownership checks). |

## 5. Safety Features & Best Practices
- **Environment Isolation**: Runs target Python with `env -u PYTHONPATH -u PYTHONUSERBASE <python> -s` so caller environment variables and user site-packages do not pollute queries or installs (while preserving `PYTHONHOME` and `pyvenv.cfg`).
- **Pre-Flight Validation**: Verifies `purelib`/`platlib` existence and writability, `pip` availability, `jq` availability (non-directory), and registry file/directory access **before** running any mutating `pip` operation (including `install`/`remove` and `status`).
- **RPM-Ownership & Option-Injection Guards**: Refuses to modify RPM-managed packages (exit `2`) unless `--force` is passed (`restore` allows exact pinned `==ver` matches already installed), warns on `/usr/` paths outside `/usr/local/`, rejects package tokens starting with `-` or `:`, and passes `--` before package names to `pip`.
- **Atomic Registry Updates**: `backup_packages` writes to same-directory temp files (`mktemp`), preserves permissions, cleans up **all** temp files (including `--exclude` filter staging) via `EXIT`/`INT`/`TERM` traps, and atomically replaces the registry via `mv -f` (note: replaces a symlink path with a regular file).
- **Environment Markers & Compound Specifiers**: Shared `REG_LIB_PY` evaluates `; marker` clauses in `status` (via `packaging.markers.Marker` when available) and routes compound/wildcard specs (`foo>=1.0,==1.5`, `foo==1.0.*`) through `SpecifierSet`.
- **Dry-Run Previews**: Under `--dry-run`, RPM-owned packages emit a warning instead of aborting with exit `2` so the full plan is always shown.
- **JSON Warnings**: `status --format=json` includes duplicate-distribution warnings inside `"warnings": [...]` instead of writing them to `stderr`.
- **Strict Drift Gate**: `status` exits `0` by default when reporting drift; pass `--strict` to exit `1` on any `MISSING_LIVE`, `UNTRACKED`, or `MISMATCH` result.

## 6. Command Line Arguments

| Argument | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `--action` | String | (Required) | Action: `backup`, `restore`, `list`, `install:<pkgs>`, `remove:<pkgs>`, `status:<pkgs>|all`, `diff:<other_registry>`, `download:<wheel_dir>`, `check`. |
| `--python` | Path | `$PYTHON` | Path to the target Python binary (not required for `list` or offline `diff`). |
| `--registry` | Path | `$PYTHON_PKG_REGISTRY` | Path to the package registry file (e.g., `pkgs.txt`). |
| `--jq` | Path | `$JQ` or `jq` | Path to the `jq` binary (optional fallback to PATH). |
| `--format` | String | `text` | Output format for `list`, `status`, and `diff`: `text` or `json` (validated upfront). |
| `--dry-run`, `--simulate` | Flag | `false` | Preview `restore`, `install`, or `remove` without modifying environment or registry. |
| `--no-all` | Flag | `false` | Omit `--all` from `pip freeze` during `backup`. |
| `--exclude=<pkgs>` | String | `""` | Comma-separated packages to exclude during `backup` (e.g., `pip,setuptools,wheel`). |
| `--keep-backup` | Flag | `false` | Save `<registry>.bak` before overwriting an existing registry. |
| `--find-links=<dir>` | Path | `""` | Local wheelhouse directory passed to `pip --find-links`. |
| `--no-index` | Flag | `false` | Disable PyPI index lookups (offline wheelhouse mode). |
| `--require-hashes` | Flag | `false` | Pass `--require-hashes` to `pip install` / `download`. |
| `--check-elf` | Flag | `false` | *(Linux only)* Audit `platlib` `.so` files via `pkg-checkiso.sh` after `install`/`restore`. |
| `--tpl-src=<dir>` | Path | `$XG_TPL_SRC` | Path to `TEMPLATE/SOURCES` containing `pkg-checkiso.sh`. |
| `--srcbase=<dir>` | Path | `$XG_SRCBASE` (`/opt/lib`) | Isolated library root passed to `pkg-checkiso.sh --srcbase`. |
| `--force` | Flag | `false` | Allow modifying RPM-managed packages (not recommended). |
| `--strict` | Flag | `false` | Exit non-zero (`1`) when `status` or `diff` detects drift/differences. |
| `--help` | N/A | N/A | Displays help and usage examples. |

## 7. Detailed Examples

### 7.1 State Management (Backup & Restore)

**Scenario 1: Full Environment Backup**
Capture the current environment state into a portable registry file.
```bash
./py_module_manager.sh --action=backup --registry=./python-3.14-packages.txt
```

**Scenario 2: Environment Migration**
Replicate the captured state in a new Python environment.
```bash
./py_module_manager.sh --python=/opt/new_python/bin/python3 \
                       --action=restore \
                       --registry=./python-3.14-packages.txt
```

### 7.2 Managed Lifecycle Actions

**Scenario 3: Bulk Installation with Auto-Sync**
Install multiple packages and immediately update the registry to reflect new versions and dependencies.
```bash
./py_module_manager.sh --action=install:requests,jinja2,boto3 \
                       --registry=./registry.txt
```

**Scenario 4: Selective Removal**
Uninstall a package and clean its entry from the registry automatically.
```bash
./py_module_manager.sh --action=remove:pyflakes --registry=./registry.txt
```

### 7.3 Reconciliation & Observability

**Scenario 5: Reconciliation Audit (Status)**
Check if specific packages match the expected registry state. Identifies version drift (MISMATCH) or missing installations (MISSING_LIVE).
```bash
./py_module_manager.sh --action=status:requests,urllib3 --registry=./registry.txt
```

**Scenario 6: Full Environment Reconciliation (CI Strict Gate)**
Audit the entire environment against a registry and exit non-zero (`1`) if any package is untracked, mismatched, or missing.
```bash
./py_module_manager.sh --action=status:all --registry=./registry.txt --strict
```

**Scenario 7: JSON Export for Tool Integration**
Generate a structured JSON view of the registry for use in automated dashboards or reporting tools.
```bash
./py_module_manager.sh --action=list --registry=./registry.txt --format=json --jq="/usr/local/bin/jq" > audit.json
```

### 7.4 Advanced Portability & Environment Variables

**Scenario 8: Cross-Platform Path Normalization (Cygwin/MSYS2)**
Pass native Windows paths directly; the script handles the translation to Unix-style paths.
```bash
./py_module_manager.sh --python="D:\dev\python314\python.exe" \
                       --action=status:requests \
                       --registry="E:\backups\packages.txt"
```

**Scenario 9: Using Environment Variables**
Configure the script via environment variables to simplify CLI calls.
```bash
export PYTHON="/usr/bin/python3.14"
export PYTHON_PKG_REGISTRY="./packages.txt"

# CLI call is now simplified
./py_module_manager.sh --action=backup
```

## 8. Troubleshooting & Error Handling
- **Missing PIP**: The script will validate pip availability before execution. If missing, it returns Exit Code 1 with a descriptive error.
- **JQ Dependency**: If `--format=json` is requested but `jq` is not found, the script provides instructions on how to provide a custom path via `--jq`.
- **Registry Permissions**: If the target registry directory or file is not writable (for `backup`, `install`, `remove`) or unreadable/missing (for `restore`, `list`, `status`), the script fails fast during `validate_env` before mutating anything.
- **RPM-Owned Package Refusal (Exit 2)**: When `rpm` is available, `install`, `remove`, and `restore` (for version changes) refuse to modify RPM-owned packages unless `--force` is passed.
- **Strict Reconciliation Failure (Exit 1)**: Under `--action=status:... --strict`, any `MISSING_LIVE`, `UNTRACKED`, or `MISMATCH` item causes exit code `1` (`CONSTRAINT` matches are non-drift).
