# Python Package Parser (`python_pkg_parser.py`)

## 1. Application Overview and Objectives

`python_pkg_parser.py` analyzes a directory of Python source code and reports all external (third-party) dependencies. It requires **Python 3.10+**, parses `.py` files with `ast` (without executing scanned code by default), filters out standard library and project-local modules, resolves distribution names and versions via `importlib.metadata`, and emits plain text, `requirements.txt`, or RPM `Requires:` output.

## 2. Architecture and Design Choices

*   **Safe AST Parsing (`extract_imports`)**: Uses `ast.parse` to inspect top-level absolute imports (`node.level == 0`) without executing scanned source files.
*   **Standard Library & Local Filtering**: Excludes `sys.stdlib_module_names` (Python 3.10+) and top-level modules/packages local to the scanned directory (`get_local_modules`, disabled via `--include-local`).
*   **Noise Directory Pruning (`find_python_files`)**: Skips `.git`, `__pycache__`, `venv`, `.venv`, `node_modules`, `build`, and `dist` during `os.walk`.
*   **Distribution Mapping & Cached Version Lookup (`get_module_version`)**: Uses shared `lib.python_common.map_import_to_dists()` (backed by `importlib.metadata.packages_distributions()`, mapping e.g. `PIL` → `Pillow`) with per-run result caching.
*   **Safe-by-Default Metadata Resolution**: Only reads `importlib.metadata.version()`. Importing scanned modules to fall back to `__version__` requires the explicit opt-in `--allow-import` flag (because importing executes arbitrary top-level code).
*   **Version Guard Ordering**: Checks `sys.version_info >= (3, 10)` before importing `packages_distributions` so older interpreters print a clean error message.

## 3. Command Line Arguments

| Argument | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `directory` | String | **REQUIRED** | Directory containing Python source files to scan. |
| `--allow-import` | Flag | `False` | Opt-in: allow importing scanned modules to read `__version__` (executes code). |
| `--format` | Choice (`text`, `requirements`, `rpm`) | `text` | Output format: human-readable summary + file-by-file breakdown (`text`), pinned requirements (`requirements`), or RPM `Requires:` lines (`rpm`). |
| `--rpm-prefix` | String | `python3` | Package name prefix used with `--format rpm` (e.g., `python314`, `python314-cs`). |
| `--include-local` | Flag | `False` | Do not filter out top-level `.py` modules or packages found directly under `directory`. |

## 4. Examples on How to Use

### Text Summary (Default Safe Mode)
```bash
python3 python_pkg_parser.py /path/to/my_project
```

Sample output:
```text
Scanning 42 Python files in '/path/to/my_project'...

--- Summary of All Unique Top-Level External/Third-Party Modules (with versions) ---
numpy==1.23.5
pandas==1.5.3
requests==2.28.1
scipy==N/A

--- File-by-File External/Third-Party Dependencies (with versions) ---

/path/to/my_project/data_analysis/core.py:
  - numpy==1.23.5
  - pandas==1.5.3
```

### Generate `requirements.txt` Output
```bash
python3 python_pkg_parser.py --format requirements .
```

### Generate RPM `Requires:` Lines
```bash
python3 python_pkg_parser.py --format rpm --rpm-prefix python314-cs /path/to/my_project
```
Example output:
```text
Requires:       python314-cs-pillow
Requires:       python314-cs-requests
```

### Include Local Modules or Enable `__version__` Import Fallback
```bash
python3 python_pkg_parser.py --include-local --allow-import /path/to/my_project
```
