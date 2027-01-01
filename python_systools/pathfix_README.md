# Pathfix: High-Integrity Transactional Shebang Management Engine
**Document Version:** v1.0.2xg (`2026/12/11`)

### 1. Application Overview and Objectives
`pathfix.py` is a high-integrity DevOps utility designed to orchestrate the mass-upgrading of Python interpreter paths (shebang lines) across complex directory topologies. Unlike standard stream editors (like `sed` or `awk`), Pathfix provides **semantic awareness** of the shebang structure and implements a **Safe Transactional Model** to guarantee data safety during bulk mutations.

**Core Objectives:**
*   **Operational Integrity**: Ensure that partial writes or system failures never leave a script in an inconsistent or corrupted state.
*   **Scalable Performance**: Provide `O(n)` traversal on massive repositories by utilizing selective tree-pruning, early no-op exits before creating backups, and low-I/O 1024-byte header inspection.
*   **Agnostic Execution**: Maintain identical behavior across POSIX and Windows environments through abstracted binary I/O, `pathlib`, and metadata handling.

---

### 2. Architecture and Design Choices

#### 2.1 Safe Transactional Model
At the heart of Pathfix is the Safe Transactional Engine (`process_file`). It skips symlinks and checks whether the target shebang actually needs changes **before** writing to disk; when a mutation is needed, it executes an isolated four-phase transaction:
1.  **Staging (Bit-Perfect Backup)**: A mandatory PID-scoped safety copy (`<filename>.<pid>.bak`) is created using `shutil.copy2` to preserve content and metadata.
2.  **Transformation (Isolated Workspace)**: The updated shebang and streamed body (`shutil.copyfileobj`) are written to a hidden temporary file (`tempfile.NamedTemporaryFile` prefixed with `.<filename>.`) in the same directory.
3.  **Atomic Commitment (The Swap)**: Permissions are copied (`shutil.copymode`), `os.replace` atomically swaps the temporary file onto the target path, and `-p` optionally restores nanosecond `atime`/`mtime` via `os.utime(..., ns=...)`.
4.  **Verification & Rollback**: On success, `<filename>.<pid>.bak` is unlinked unless `-b` is specified. Any exception triggers an automatic `os.replace` rollback from `<filename>.<pid>.bak` and removes the temporary file.

#### 2.2 Performance Architecture: Tree Pruning
To handle repositories with hundreds of thousands of files (e.g., `node_modules` or large monorepos), `walk_and_process` implements **Pruning Recursion**. By modifying `os.walk`'s `dirs` list in-place, the crawler enforces `--scope` depth limits and skips hidden folders (`.*`), `DEFAULT_EXCLUDE_DIRS` (`__pycache__`, `node_modules`, `venv`, `build`, `dist`, `artifacts`, `target`, `out`, `reports`, `results`, `logs`, `tmp`, `temp`), and `-x` glob exclusions without descending into their children. Passing `--include-all-dirs` disables hidden and `DEFAULT_EXCLUDE_DIRS` pruning while keeping `-x` exclusions active.

---

### 3. Data Flow and Control Logic

#### 3.1 Operational Flow Diagram
The following Mermaid diagram illustrates the decision tree and transactional boundaries of a single file operation.

```mermaid
graph TD
    A["Start: File Path"] --> S{"Symlink?"}
    S -- "Yes" --> C["Skip File"]
    S -- "No" --> B{"Exclusion / Pattern Scan"}
    B -- "Excluded" --> C
    B -- "Candidate (.py / #! python)" --> D["Read First Line & Compute Shebang"]
    D -- "No Change Needed" --> Q["Success State (No Backup Created)"]
    D -- "Change Needed" --> F["Create Bit-Perfect <file>.<pid>.bak"]

    subgraph Safe Transaction
        F --> J["Write New Shebang + Stream Body to .<file>.<tmp>"]
        J --> K["copymode + Atomic Swap: os.replace"]
        K -- "Failure" --> M["Rollback: Restore from <file>.<pid>.bak"]
        K -- "Success" --> U{"-p Preserve?"}
        U -- "Yes" --> UT["Restore ns Timestamps (os.utime)"]
        U -- "No" --> N{"-b Keep Backup?"}
        UT --> N
        N -- "Yes" --> O["Keep .<pid>.bak"]
        N -- "No" --> P["Unlink .<pid>.bak"]
    end
    O --> Q
    P --> Q
    M --> R["Error State (Exit 1)"]
```

#### 3.2 Data Sequences
*   **Input Sequence**: `Path String` -> `Path` -> `Symlink / Exists Validation` -> `walk_and_process` / `process_file`.
*   **Stream Sequence**: `Binary Read (First Line / 1024-byte Header)` -> `Buffered Stream Copy (shutil.copyfileobj)` to minimize memory footprint.
*   **Metadata Sequence**: `stat(original)` -> `copy2(backup)` -> `copymode(original, temp)` -> `os.replace` -> `utime(final, ns=...)`.

---

### 4. Dependencies
The application adheres strictly to the **Python 3 Standard Library** (`dataclasses` requires Python 3.7+; `from __future__ import annotations` and `X | Y` type unions require Python 3.10+ at runtime if evaluated, 3.7+ with postponed annotations) to ensure zero-bootstrap deployment in restricted CI/CD environments.

| Module | Purpose |
| :--- | :--- |
| `argparse` | Robust command-line parsing, mutex groups, and validation. |
| `dataclasses` | Structured `Config` state management. |
| `fnmatch` | Shell-style glob pattern matching for `-t` target and `-x` exclude filters. |
| `logging` | Level-aware (`INFO` / `DEBUG` / `ERROR`) status and rollback reporting. |
| `os` | `os.walk` traversal, `os.replace` atomic swaps, `os.utime`, and PID tagging. |
| `pathlib` | Object-oriented filesystem path manipulation (`Path`). |
| `shutil` | Bit-perfect backups (`copy2`), permissions (`copymode`), and streaming (`copyfileobj`). |
| `sys` | Process exit status propagation (`0` on success, `1` on errors). |
| `tempfile` | Secure same-directory temporary file creation (`NamedTemporaryFile`). |

---

### 5. Command Line Arguments

| Short | Long | Type | Default | Description |
| :--- | :--- | :--- | :--- | :--- |
| `-i` | `--interpreter` | `String` | **REQUIRED** | Absolute path to the new interpreter (must start with `/`, e.g., `/usr/bin/python3`). |
| `-v` | `--verbose` | `Flag` | `False` | Enables `DEBUG` level logging (safety backup creation, symlink skips). |
| `-p` | `--preserve` | `Flag` | `False` | Preserve original nanosecond Access/Modification timestamps using `os.utime`. |
| `-b` | `--backup` | `Flag` | `False` | Keep `<filename>.<pid>.bak` on disk after a successful update (mutually exclusive with `-n`). |
| `-n` | `--no-backup` | `Flag` | `False` | Do not keep backup files after success (default behavior; mutually exclusive with `-b`). |
| `-s` | `--keep-space` | `Flag` | `False` | Preserve `#! /` spacing if present in the original shebang. Default is compact `#!/`. |
| `-k` | `--keep-flags` | `Flag` | `False` | Inherit interpreter flags after the `python*` token (ignoring wrapper flags like `env -S`). Single-letter flags are deduplicated with `-a`; long options (e.g., `--isolated`) are preserved as separate tokens. |
| `-a` | `--add-flags` | `String` | `""` | Literal flag string to inject (cannot contain spaces; deduplicated when combined with `-k`). |
| `-t` | `--file-pattern` | `String` | `None` | Restrict candidate selection to a filename glob (e.g., `"test_*.py"`). |
| `-o` | `--scope` | `Int` | `None` | Max recursion depth (`0` = current directory only). |
| `-x` | `--exclude` | `String` | `None` | Comma-separated list of directory/file names or glob patterns to exclude (e.g., `"legacy,*.tmp"`). |
| — | `--include-all-dirs` | `Flag` | `False` | Do not prune hidden (`.*`) or `DEFAULT_EXCLUDE_DIRS` (`build`, `dist`, `out`, `tmp`, etc.); `-x` exclusions still apply. |
| — | `paths` | `Path+` | **REQUIRED** | One or more target files or root directories to scan and update. |

> [!NOTE]
> **Transactional Safety**: `pathfix.py` skips files whose shebang already matches the target output. Whenever a file requires modification, it creates `<filename>.<pid>.bak` as a mandatory safety net and unlinks it upon success unless `-b` (`--backup`) is specified.

---

### 6. Detailed Engineering Examples

#### 6.1 Standard Enterprise Migration
Migrate all scripts to Python 3.12 while preserving original nanosecond timestamps and compacting shebang spacing:
```bash
python3 pathfix.py -i /opt/service/bin/python3.12 -p .
```

#### 6.2 Targeted Rollout with Flag Inheritance
Fix shebangs only for `app_` prefixed scripts within two directory levels, inheriting original flags (like `-s` or `-O`) and retaining `.<pid>.bak` backups for audit purposes:
```bash
python3 pathfix.py -i /usr/bin/python3 -k -b -o 2 -t "app_*.py" .
```

#### 6.3 Maintenance Scan of Build Trees
Update extensionless Python scripts while excluding specific legacy folders and patterns:
```bash
python3 pathfix.py -v -i /usr/bin/python3 -x "build_old,archive_*,temp" .
```

#### 6.4 Cross-Project Mass Migration (Multi-Root)
Update shebangs across multiple independent project roots in a single execution:
```bash
python3 pathfix.py -i /usr/local/bin/python3.13 project_a/src project_b/scripts
```

#### 6.5 Enforcing Unbuffered I/O for CI/CD
Inject the `-u` flag into all scripts ending in `_worker.py` while preserving original `#! ` spacing:
```bash
python3 pathfix.py -i /usr/bin/python3 -a u -s -t "*_worker.py" .
```

#### 6.6 Audited Update with Persistent Rollback Backups
Run in verbose mode while retaining `.<pid>.bak` files on disk so every modified script has a persistent rollback copy:
```bash
python3 pathfix.py -v -i /usr/bin/python3 -b .
```

#### 6.7 Excluding Specific File Generations
Target all Python files except generated files (e.g., Protobuf or Swagger artifacts):
```bash
python3 pathfix.py -i /usr/bin/python3 -x "*_pb2.py,swagger_*" .
```
