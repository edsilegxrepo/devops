# Python Utilities: `python_pkg_utils.py` Module

## 1. Application Overview and Objectives

`python_pkg_utils.py` is a shared backend utility module for Python package analysis and metadata resolution. It is imported by `python_pkg_info.py` and `python_pkg_upgrader.py` to keep package introspection consistent across tools.

Core capabilities:
*   **Metadata Resolution (`resolve_package_metadata(package_name, check_pypi=False)`)**: Gathers package name, import name, exact on-disk path, current version, optional latest PyPI version (`"N/A (skipped)"` by default), module type, location category, `owning_rpm`, summary, Python requirement, license, author, homepage, and full dependency list.
*   **Location Categorization (`get_package_location_category`)**: Classifies paths as `custom` (`MODULEPATH`/`PYTHONPATH`), `user`, `system`, or `unknown` using symlink-safe `Path.relative_to()` containment checks (`_is_within()`).
*   **Module Type Identification (`get_module_type`)**: Scans `dist.files` for compiled suffixes (`.so`, `.pyd`, `.dll`, `.dylib`) to classify `platlib` vs `purelib`.
*   **Graceful Degradation (`DummyRequests`)**: Falls back cleanly (matching `requests.get(url, timeout=5)`) if `requests` is not installed.

## 2. Architecture and Design Choices

*   **Standard `importlib.metadata` (Python 3.8+)**: Uses `importlib.metadata.distribution()`, `metadata_dict.get_all("Requires-Dist")` (preserving all dependency lines instead of just the first), and modern PEP 639 / PEP 621 fallbacks:
    *   `License`: prefers `License-Expression`, then `License`, then `Classifier`.
    *   `Author`: prefers `Author`, then `Author-email`.
    *   `Homepage`: prefers `Home-page`, then `Project-URL` (`homepage`, `home-page`, `home`, `repository`).
*   **Robust `.dist-info`/`.egg-info` Root Resolution**: Walks `dist.locate_file(...)` up to the enclosing `.dist-info` or `.egg-info` directory (handling entries returned *inside* that directory by `dist.files`), falling back to `getattr(dist, "_path", None)`, then `importlib.util.find_spec()`.
*   **Offline by Default**: `check_pypi` defaults to `False` so metadata inspection never performs unexpected network calls.
*   **Shared `lib/python_common.py` Integration**: Imports `get_owning_rpm()` from `lib.python_common` (querying `rpm -qf --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}'`) and adds the scripts directory to `sys.path` for `python3 -I` safety.

## 3. Relationship with Other Scripts

| Module / Script | Role |
| :--- | :--- |
| **`lib/python_common.py`** | Dependency-free shared library (`DEFAULT_TPL_SRC`, `run_checkiso()`, `map_import_to_dists()`, `get_owning_rpm()`, `check_sysconfig_hygiene()`). Supplies `get_owning_rpm()` to `python_pkg_utils.py`. |
| **`python_pkg_info.py`** | CLI consumer using `resolve_package_metadata(..., check_pypi=args.check_latest)` and `set_debug_mode()`. |
| **`python_pkg_upgrader.py`** | CLI consumer using `resolve_package_metadata()` for `--list` (offline unless `--check-latest`) and RPM-ownership safety checks during `--upgrade`. |
