# Python Package Inspector (`python_pkg_info.py`)

## 1. Application Overview and Objectives

The `python_pkg_info.py` script is a command-line utility designed to provide detailed, accurate, and reliable information about installed Python packages. Its primary objective is to resolve the exact on-disk installation path of a Python module, which can often be ambiguous, and to gather comprehensive metadata related to it.

This tool is essential for developers, system administrators, and automated scripts that need to:
- **Verify Package Installations:** Confirm that a package is installed and determine its exact location.
- **Debug Dependency Issues:** Understand a package's dependencies, version, and Python version requirements.
- **Automate Environment Analysis:** Integrate the tool into larger scripts (e.g., via JSON output) to programmatically inspect a Python environment.
- **Gather Licensing and Author Information:** Quickly retrieve metadata for compliance or reporting purposes.

The script is designed to be a definitive source of truth, overcoming the limitations and inconsistencies of other tools by using Python's own import machinery for path resolution.

## 2. Architecture and Design Choices

The script's architecture follows a clean separation of concerns, distinguishing the command-line interface from the core analytical logic.

-   **`python_pkg_info.py`**: This script serves as the user-facing command-line entry point. Its primary responsibilities are parsing arguments (`argparse`), calling the core logic from the shared utility module, and formatting the results for display (either as text or JSON).
-   **`python_pkg_utils.py`**: This is a shared module that contains the complex, reusable logic for package analysis. It is also used by other tools in this repository (like `python_pkg_upgrader.py`) to ensure consistent and reliable package metadata resolution.

### Core Components:

The core logic resides within `python_pkg_utils.py` and includes the following key functions:

1.  **`resolve_package_metadata(package_name, check_pypi=False)`**: Central function in `python_pkg_utils.py`.
    -   **Metadata First:** Uses `importlib.metadata` to retrieve distribution info (supports PEP 639 `License-Expression`, `Author-email`, `Project-URL` homepage fallback, and full `get_all("Requires-Dist")`).
    -   **Definitive Path Resolution Logic:** Resolves `.dist-info`/`.egg-info` root paths via `dist.files` (with `dist._path` fallback) and locates the module using `top_level.txt` and `importlib.util.find_spec`.
    -   **RPM Ownership:** Includes `owning_rpm` via `lib.python_common.get_owning_rpm()`.
2.  **`get_latest_version_from_pypi(package_name)`**: Called only when `--check-latest` is passed (`latest_version` is `"N/A (skipped)"` by default).
    -   **Network Resilience:** Uses `requests` with `timeout=5` and a `DummyRequests` fallback when `requests` is absent.
3.  **`get_module_type(dist)`**: Inspects a package's file manifest for `.so`/`.pyd`/`.dll`/`.dylib` to categorize it as `platlib` or `purelib`.
4.  **`get_package_location_category(install_path)`**: Classifies the installation path as `custom`, `user`, or `system` using `Path.relative_to()` containment checks.
5.  **Isolated-Mode Safe (`python3 -I`)**: Prepends the script directory to `sys.path` so sibling `python_pkg_utils.py` imports cleanly even under `-I`, and exits non-zero (`1`) when a package lookup returns an error.

The `python_pkg_info.py` script itself contains:
1.  **`main()`**: Parses command-line arguments.
2.  **`display_results()`**: Formats the dictionary returned by `resolve_package_metadata` into human-readable text or JSON.

### Key Design Principles:
- **Modularity and Reusability:** The core logic is centralized in `python_pkg_utils.py` so that it can be shared, ensuring consistent behavior across different tools.
- **Accuracy over Simplicity:** The path resolution logic is intentionally complex to handle edge cases correctly.
- **Resilience:** The script is designed to function without network access and provides clear error messages.
- **Usability:** It offers multiple output formats (`text`, `json`) and verbosity levels (`--quiet`, `--verbose`) to suit different use cases.
- **Standard Library First:** It relies heavily on modern, standard library modules like `importlib.metadata`, `pathlib`, and `argparse`.

## 3. Command-Line Arguments

The script's behavior is controlled through the following command-line arguments.

| Argument      | Type    | Default | Description                                                                                              |
| :------------ | :------ | :------ | :------------------------------------------------------------------------------------------------------- |
| `--package`   | String  |         | **Required.** The name of the package to inspect (e.g., `requests`, `numpy`, `snowflake-connector-python`). |
| `--json`      | Flag    | `False` | If present, outputs all metadata in a structured JSON format, suitable for machine parsing.              |
| `--quiet`     | Flag    | `False` | Suppresses headers and separators in the default text output for a more concise result.                  |
| `--verbose`     | Flag    | `False` | Includes additional details in the output, such as dependencies, author, license, and summary.           |
| `--check-latest`| Flag    | `False` | Query PyPI for the latest published version (offline by default; returns `"N/A (skipped)"` without it). |
| `--debug`       | Flag    | `False` | Enables detailed, step-by-step diagnostic output for the path resolution logic.                          |

## 4. Examples on How to Use

### Basic Usage
To get the primary information for a package like `numpy`.

**Command:**
```sh
python3 python_pkg_info.py --package numpy
```

**Example Output:**
```
Searching for: numpy

--- Package Metadata ---
Found Package:   numpy
Import Name:     numpy
Exact Path:      /usr/lib/python3/dist-packages/numpy
---
Current Version: 1.21.5
Latest Version:  N/A (skipped)
Module Type:     platlib (Binary/Compiled C/C++)
Owning RPM:      unmanaged (not owned by RPM)
```

Pass `--check-latest` to query PyPI for the latest published version:
```sh
python3 python_pkg_info.py --package numpy --check-latest
```

### Getting Verbose Information
To see all available metadata, including dependencies and licensing, for the `requests` package.

**Command:**
```sh
python3 python_pkg_info.py --package requests --verbose
```
**Example Output:**
```
Searching for: requests

--- Package Metadata ---
Found Package:   requests
Import Name:     requests
Exact Path:      /home/user/.local/lib/python3.10/site-packages/requests
---
Current Version: 2.31.0
Latest Version:  N/A (skipped)
Module Type:     purelib (Pure Python code)
Owning RPM:      unmanaged (not owned by RPM)

--- Dependencies & Licensing ---
Summary:         Python HTTP for Humans.
License:         Apache 2.0
Author:          Kenneth Reitz
Homepage URL:    https://requests.readthedocs.io
Python Requires: >=3.7
Dependencies:
    charset-normalizer<4,>=2
    idna<4,>=2.5
    urllib3<3,>=1.21.1
    certifi>=2017.4.17
```

### JSON Output for Automation

#### Standard JSON Output
To get the primary fields in a machine-readable format. This is ideal for most automation tasks.

**Command:**
```sh
python3 python_pkg_info.py --package cffi --json
```

**Example JSON Output:**
```json
{
    "package_name": "cffi",
    "import_name": "cffi",
    "exact_path": "/usr/lib/python3/dist-packages/cffi",
    "current_version": "1.15.1",
    "latest_version": "N/A (skipped)",
    "module_type": "platlib (Binary/Compiled C/C++)",
    "owning_rpm": "unmanaged (not owned by RPM)"
}
```

#### Verbose JSON Output
To get all available metadata in JSON format, including dependencies, author, and license information.

**Command:**
```sh
python3 python_pkg_info.py --package cffi --json --verbose
```

**Example JSON Output:**
```json
{
    "package_name": "cffi",
    "import_name": "cffi",
    "exact_path": "/usr/lib/python3/dist-packages/cffi",
    "current_version": "1.15.1",
    "latest_version": "N/A (skipped)",
    "module_type": "platlib (Binary/Compiled C/C++)",
    "location_category": "system",
    "owning_rpm": "unmanaged (not owned by RPM)",
    "metadata_summary": "Foreign Function Interface for Python calling C code.",
    "required_python_version": ">=3.6",
    "license": "MIT",
    "author": "Armin Rigo, Maciej Fijalkowski",
    "homepage": "https://cffi.readthedocs.io",
    "required_dependencies": [
        "pycparser"
    ]
}
```

### Quiet Output
For a minimal, clean output that is easy to parse in a shell script.

**Command:**
```sh
python3 python_pkg_info.py --package urllib3 --quiet
```

**Example Output:**
```
Found Package:   urllib3
Import Name:     urllib3
Exact Path:      /usr/lib/python3/dist-packages/urllib3
Current Version: 1.26.5
Latest Version:  N/A (skipped)
Module Type:     purelib (Pure Python code)
Owning RPM:      unmanaged (not owned by RPM)
```

### Debugging a Path Resolution
If a package path is not being resolved as expected, the `--debug` flag provides insight into the internal logic.

**Command:**
```sh
python3 python_pkg_info.py --package snowflake-connector-python --debug
```
**Example Debug Output:**
```
Searching for: snowflake-connector-python

--- DEBUG: Path Resolution Start ---
DEBUG 1: Top-Level Module (TML): snowflake
DEBUG 1: Distribution Root (Calculated): /home/user/.local/lib/python3.10/site-packages
DEBUG 2: Constructed Module Path: /home/user/.local/lib/python3.10/site-packages/snowflake
DEBUG 2: Constructed Path Exists?: True
DEBUG FINAL: Resolved Path Before Return: /home/user/.local/lib/python3.10/site-packages/snowflake
--- DEBUG: Path Resolution End ---

--- Package Metadata ---
Found Package:   snowflake-connector-python
Import Name:     snowflake
Exact Path:      /home/user/.local/lib/python3.10/site-packages/snowflake
---
Current Version: 3.8.0
Latest Version:  N/A (skipped)
Module Type:     purelib (Pure Python code)
Owning RPM:      unmanaged (not owned by RPM)
```
