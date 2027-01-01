#!/usr/bin/env python3
# ------------------------------------------
# python_sysdiags.py
# v1.4.0xg  2026/12/28  XDG / MIS Center
# ------------------------------------------
"""
A comprehensive Python script to verify the Python interpreter's build environment,
specifically its linkage and capabilities with OpenSSL, and other key system settings.

OBJECTIVES:
  - BUILD AUDIT: Verify OpenSSL linkage, TLS 1.3 support, and core C-extension availability.
  - ISOLATION AUDIT: Inspect RPATH/RUNPATH integrity and module search path hygiene.
  - PERFORMANCE AUDIT: Check for high-performance build flags like PGO and LTO.
  - BUNDLE INVENTORY: List installed 'IT Business Bundle' packages and their architecture status.
  - ENVIRONMENT DIAGNOSTICS: Report interpreter flags, resource limits, and encoding settings.

CORE COMPONENTS:
  - SystemDiagnostics: The diagnostic engine containing logic for all system and build checks.
  - Presentation Layer: Specialized functions (print_text_report, print_json_report) for formatting results.
  - CLI Orchestrator: Argument parsing logic that maps user flags to diagnostic methods.

FUNCTIONALITY:
  The script performs a series of non-destructive probes on the running Python interpreter
  and its host system. It uses standard library modules (sys, ssl, hashlib, sysconfig)
  supplemented by system tools (readelf) to gather a deep state analysis.

DATA FLOW:
  1. USER INPUT: Command-line arguments are parsed to determine the scope of the audit.
  2. DISPATCH: A 'dispatch_map' routes selected flags to specific methods in SystemDiagnostics.
  3. GATHERING: Each method returns a structured dictionary or primitive containing raw data.
  4. AGGREGATION: All individual results are collected into a master 'results' dictionary.
  5. OUTPUT: The master dictionary is passed to a presentation function for final reporting.

Usage:
  python_sysdiags.py [options]

Options:
  --json                 Output results in JSON format.
  --strict, --check-iso  Exit non-zero if isolation leaks, DT_RUNPATH, or
                         sysconfig hygiene warnings occur.
  --compare A_JSON B_JSON
                         Compare two JSON reports generated with --json and exit.
  --env                  Display Python Interpreter & Environment details.
  --build                Display Python Build-Time Configuration.
  --paths                Display Python Module Search Path (sys.path).
  --stdlib               Display Key Standard Library C-Extensions check.
  --math                 Display Math Module C-Functionality Check.
  --ssl                  Display OpenSSL & SSL Module Information.
  --tls13                Display TLS 1.3 Capability Check.
  --hashlib              Display Hashlib Functionality Check.
  --rlimits              Display System Resource Limits (Unix-like only).
  --optimizations        Display Performance & Optimization Audit.
  --isolation            Display Binary Search Strategy (Isolation Audit).
  --pypi_bundle          Display Core Module Inventory.
  --thread               Display Threading & GIL Governance.
  --all                  Display all sections (default if no options specified).
  -h, --help             Show this help message and exit.

If no options are specified, the script will display all sections.

Required: Ensure that the following environment variables are UNSET
          in the shell *before* executing this script to ensure isolation:
          PYTHONPATH, PYTHONHOME, PYTHON, PYTHON_PLATFORM
"""

import ssl
import sys
import hashlib
import sysconfig
import importlib.util  # For checking module presence
import argparse  # For command-line argument parsing
import math  # Added for the math module check
import json
import importlib

try:
    import resource  # Unix-like systems only
except ImportError:
    resource = None  # Will be None on Windows

import os
import re
import shutil
import subprocess  # nosec B404

_SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from lib.python_common import check_sysconfig_hygiene, run_checkiso  # noqa: E402


# ----------------------------------------
# Core Analysis Logic
# ----------------------------------------
class SystemDiagnostics:
    """
    DIAGNOSTIC ENGINE
    -----------------
    This class encapsulates all logic for gathering system state.
    It is designed to be 'presentation-agnostic'—every method returns
    structured Python data (dictionaries/lists) which can then be
    serialized to JSON or formatted as text.
    """

    def get_python_env_details(self):
        """Gathers Python Interpreter & Environment details."""
        flags = {}
        for flag_name in dir(sys.flags):
            if not flag_name.startswith("_"):
                value = getattr(sys.flags, flag_name)
                if (
                    value is True
                    or (isinstance(value, int) and value != 0)
                    or isinstance(value, str)
                ):
                    flags[flag_name] = value
        return {
            "executable": sys.executable,
            "version": sys.version,
            "sitelib_path": sysconfig.get_path("purelib"),
            "sitearch_path": sysconfig.get_path("platlib"),
            "platform": sys.platform,
            "default_encoding": sys.getdefaultencoding(),
            "filesystem_encoding": sys.getfilesystemencoding(),
            "interpreter_flags": flags,
        }

    def get_python_build_config(self):
        """Gathers Python Build-Time Configuration and flags polluted sysconfig vars."""
        config_vars = sysconfig.get_config_vars()
        return {
            "compiler": config_vars.get("CC", "N/A"),
            "cflags": config_vars.get("CFLAGS") or "N/A",
            "ldflags": config_vars.get("LDFLAGS") or "N/A",
            "optimization_level": config_vars.get("OPT", "N/A"),
            "debug_build": config_vars.get("PYDEBUG", "N/A"),
            "pymalloc_enabled": config_vars.get("WITH_PYMALLOC", "N/A"),
            "shared_library": config_vars.get("PY_ENABLE_SHARED", "N/A"),
            "hygiene_warnings": check_sysconfig_hygiene(),
        }

    def get_module_search_paths(self):
        """Gathers Python Module Search Path (sys.path)."""
        return {"paths": sys.path}

    def get_stdlib_c_extensions_check(self):
        """Checks status of Key Standard Library C-Extensions."""
        results = {}
        # These modules are critical for a fully functional Python environment.
        # Absence usually indicates missing -devel packages during the build phase.
        c_extensions_to_check = [
            "zlib",
            "_bz2",
            "_lzma",
            "_sqlite3",
            "_curses",
            "_gdbm",
            "_json",
            "_socket",
            "_io",
            "_datetime",
            "_csv",
            "_elementtree",
            "_collections",
            "_thread",
            "_multiprocessing",
            "_ctypes",
            "_decimal",
            "_uuid",
            "_asyncio",
            "_zoneinfo",
            "_ssl",
            "_hashlib",
        ]
        if sys.version_info >= (3, 14):
            c_extensions_to_check.append("_zstd")
        for module_name in c_extensions_to_check:
            spec = importlib.util.find_spec(module_name)
            if spec and spec.origin != "built-in":
                results[module_name] = {"status": "Found", "origin": spec.origin}
            elif spec:
                results[module_name] = {"status": "Found", "origin": "built-in"}
            else:
                results[module_name] = {
                    "status": "Not Found",
                    "details": "May indicate missing development libraries during build",
                }
        return results

    def get_math_module_check(self):
        """Checks the functionality and C-acceleration of the 'math' module."""
        try:
            math.sqrt(16)
            return {
                "status": "OK",
                "details": "math.sqrt(16) worked, indicating C functions are accessible.",
                "file": getattr(math, "__file__", "N/A (Built-in)"),
                "loader": str(getattr(math, "__loader__", "N/A")),
            }
        except Exception as e:  # pylint: disable=broad-exception-caught
            return {"status": "Error", "details": str(e)}

    def get_openssl_info(self):
        """Gathers OpenSSL & SSL Module Information."""
        default_paths = ssl.get_default_verify_paths()
        return {
            "openssl_version": ssl.OPENSSL_VERSION,
            "openssl_version_number": ssl.OPENSSL_VERSION_NUMBER,
            "openssl_built_on": getattr(ssl, "OPENSSL_BUILT_ON", "N/A"),
            "protocol_tlsv1_2": getattr(
                ssl, "PROTOCOL_TLSv1_2", "N/A (removed in OpenSSL 4+)"
            ),
            "protocol_tls_client": ssl.PROTOCOL_TLS_CLIENT,
            "protocol_tls_server": ssl.PROTOCOL_TLS_SERVER,
            "default_ca_info": {
                "ca_file": default_paths.cafile,
                "ca_path": default_paths.capath,
                "ssl_cert_file": getattr(default_paths, "ssl_cert_file", "N/A"),
                "ssl_cert_dir": getattr(default_paths, "ssl_cert_dir", "N/A"),
                "ssl_key_file": getattr(default_paths, "ssl_key_file", "N/A"),
            },
        }

    def get_tls13_capability_check(self):
        """Performs TLS 1.3 Capability Check."""
        try:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            context.minimum_version = ssl.TLSVersion.TLSv1_3
            return {
                "status": "OK",
                "details": "SSLContext created with minimum TLS 1.3 version.",
            }
        except Exception as e:  # pylint: disable=broad-exception-caught
            return {"status": "Error", "details": str(e)}

    def get_hashlib_check(self):
        """Performs Hashlib Functionality Check."""
        try:
            hashlib.blake2b()
            return {
                "status": "OK",
                "details": "hashlib.blake2b() initialization successful.",
            }
        except Exception as e:  # pylint: disable=broad-exception-caught
            return {"status": "Error", "details": str(e)}

    def get_system_resource_limits(self):
        """Gathers System Resource Limits (Unix-like only)."""
        if not resource:
            return {
                "status": "Not Available",
                "details": "Resource module not available on this OS.",
            }

        limits = {}
        limit_names = {
            "RLIMIT_NOFILE": "max_open_files",
            "RLIMIT_AS": "address_space_gb",
            "RLIMIT_NPROC": "max_processes",
        }
        for name, key in limit_names.items():
            try:
                rlimit_id = getattr(resource, name)
                soft, hard = resource.getrlimit(rlimit_id)  # type: ignore

                if "gb" in key:
                    soft = f"{soft / (1024**3):.2f}" if soft != -1 else "Unlimited"
                    hard = f"{hard / (1024**3):.2f}" if hard != -1 else "Unlimited"

                limits[key] = {"soft": soft, "hard": hard}
            except (AttributeError, ValueError):
                limits[key] = {"soft": "N/A", "hard": "N/A"}
        return {"status": "OK", "limits": limits}

    def get_optimization_details(self):
        """
        Audits high-performance build flags.

        Checks if the interpreter was built with PGO (Profile Guided Optimization)
        and LTO (Link-Time Optimization), which significantly impact runtime speed.
        """
        config_vars = sysconfig.get_config_vars()
        pgo_flag = config_vars.get("PGO_PROF_USE_FLAG") or ""
        cflags = config_vars.get("CONFIGURE_CFLAGS") or ""

        lto_active = (
            "yes" if config_vars.get("Py_LTO") == "yes" or "-flto" in cflags else "no"
        )
        pgo_active = (
            "yes" if "-fprofile-use" in cflags or "-fprofile-use" in pgo_flag else "no"
        )

        return {
            "pgo_active": pgo_active,
            "pgo_flags": pgo_flag or "N/A",
            "lto_active": lto_active,
            "computed_gotos": config_vars.get("HAVE_COMPUTED_GOTOS", "N/A"),
        }

    def get_isolation_audit(self):
        """
        Audit sys.executable and core C extensions via lib.python_common.run_checkiso()
        (single source of truth shared with RPM pkg-checkiso.sh).
        """
        try:
            readelf_bin = shutil.which("readelf") or "readelf"
            res = subprocess.run(
                [readelf_bin, "-d", sys.executable],  # type: ignore
                capture_output=True,
                text=True,
                check=True,
            )  # nosec B603
            rpath = re.search(r"\(RPATH\).*?\[(.*?)\]", res.stdout)
            has_runpath = "(RUNPATH)" in res.stdout

            ext_names = [
                "_ssl",
                "_hashlib",
                "_sqlite3",
                "pyexpat",
                "zlib",
                "_bz2",
                "_lzma",
                "_ctypes",
            ]
            if sys.version_info >= (3, 14):
                ext_names.append("_zstd")
            if sys.version_info[:2] == (3, 13):
                ext_names.append("_blake2")

            targets = [sys.executable]
            checked_exts = []
            for ename in ext_names:
                spec = importlib.util.find_spec(ename)
                origin = spec.origin if spec else None
                if origin and origin not in ("built-in", "frozen") and os.path.isfile(origin):
                    checked_exts.append(ename)
                    targets.append(origin)

            chk = run_checkiso(targets)
            issues = [ln for ln in chk["output"] if ln.startswith("ERROR:")]
            return {
                "status": "OK",
                "rpath": rpath.group(1) if rpath else "None",
                "runpath_forbidden_check": "PASS"
                if (not has_runpath and not any("RUNPATH" in i for i in issues))
                else "FAIL (RUNPATH Detected)",
                "origin_prioritized": "YES"
                if rpath and rpath.group(1).startswith("$ORIGIN")
                else "NO",
                "checked_extensions": checked_exts,
                "os_leaks": issues,
                "iso_clean": bool(chk["ok"] and not has_runpath),
            }
        except Exception as e:
            return {"status": "Error", "details": str(e)}

    def get_pypi_bundle_inventory(self):
        """
        Lists the 13-package 'IT Business Bundle' and their architecture status.

        Audits whether core third-party packages are installed in the architecture-
        dependent (lib64) or architecture-independent (lib) directories.
        """
        from importlib.metadata import version, PackageNotFoundError
        import importlib.util

        bundle = [
            "pip",
            "setuptools",
            "wheel",
            "build",
            "installer",
            "requests",
            "certifi",
            "virtualenv",
            "python-dateutil",
            "packaging",
            "pip-tools",
            "cython",
            "cffi",
        ]
        results = {}
        platlib = sysconfig.get_path("platlib")

        for pkg in bundle:
            try:
                v = version(pkg)
                # Find the actual module path to determine if it's in site-arch (lib64)
                import_name = (
                    pkg.replace("-", "_") if pkg != "pip-tools" else "piptools"
                )
                spec = importlib.util.find_spec(import_name)
                origin = spec.origin if spec else ""

                status = (
                    "sitearch" if origin and origin.startswith(platlib) else "sitelib"
                )

                results[pkg] = {
                    "status": status,
                    "version": v,
                }
            except (PackageNotFoundError, ImportError):
                results[pkg] = {"status": "Missing"}
        return results

    def get_gil_status(self):
        """Reports the Global Interpreter Lock status (Python 3.13+)."""
        return {
            "is_gil_enabled": getattr(sys, "_is_gil_enabled", lambda: "N/A (Legacy)")()
        }


# ----------------------------------------
# Presentation Functions (Output Layer)
# ----------------------------------------
def print_text_report(results):  # pylint: disable=too-many-branches,too-many-statements
    """
    HUMAN-READABLE OUTPUT
    ---------------------
    Iterates through the results dictionary and prints formatted tables
    and status messages to stdout (and errors to stderr).
    """
    if "env" in results:
        data = results["env"]
        print("\n----- Python Interpreter & Environment -----")
        print(f"Python executable: {data['executable']}")
        print(f"Python version: {data['version']}")
        print(f"Python sitelib path (purelib): {data['sitelib_path']}")
        print(f"Python sitearch path (platlib): {data['sitearch_path']}")
        print(f"Python system platform: {data['platform']}")
        print(f"Python default encoding: {data['default_encoding']}")
        print(f"Python filesystem encoding: {data['filesystem_encoding']}")
        print("\nPython interpreter flags:")
        for key, value in data["interpreter_flags"].items():
            print(f"  - {key}: {value}")

    if "build" in results:
        data = results["build"]
        print("\n----- Python Build-Time Configuration -----")
        print(f"Compiler used (CC): {data['compiler']}")
        print(f"CFlags (CFLAGS): {data['cflags']}")
        print(f"LdFlags (LDFLAGS): {data['ldflags']}")
        print(f"Optimization Level (OPT): {data['optimization_level']}")
        print(f"Python Debug Build (PYDEBUG): {data['debug_build']}")
        print(f"PyMALLOC enabled (WITH_PYMALLOC): {data['pymalloc_enabled']}")
        print(f"Built as Shared Library (PY_ENABLE_SHARED): {data['shared_library']}")
        for warn in data.get("hygiene_warnings", []):
            print(f"  [WARN] Sysconfig hygiene: {warn}")

    if "paths" in results:
        data = results["paths"]
        print("\n----- Python Module Search Path (sys.path) -----")
        for i, path in enumerate(data["paths"]):
            print(f"  {i}: {path}")

    if "stdlib" in results:
        data = results["stdlib"]
        print("\n----- Key Standard Library C-Extensions -----")
        for name in sorted(data.keys()):
            info = data[name]
            if info["status"] == "Found":
                print(f"  - {name}: Found (from {info['origin']})")
            else:
                print(
                    f"  - {name}: NOT Found (may indicate missing development libraries "
                    f"during build)",
                    file=sys.stderr,
                )

    if "math" in results:
        data = results["math"]
        print("\n----- Math Module C-Functionality Check -----")
        if data["status"] == "OK":
            print("math module successfully imported.")
            print("math.sqrt(16) worked: 4.0")
            print("This indicates math module's core (C) functions are accessible.")
            print(f"math.__file__: {data['file']}")
            print(f"math.__loader__: {data['loader']}")
        else:
            print(f"Error: {data['details']}", file=sys.stderr)

    if "ssl" in results:
        data = results["ssl"]
        print("\n----- OpenSSL & SSL Module Information -----")
        print(f"OpenSSL version Python is using: {data['openssl_version']}")
        print(f"OpenSSL version number: {data['openssl_version_number']}")
        print(f"OpenSSL built on: {data['openssl_built_on']}")
        print(f"OpenSSL TLS v1.2 protocol constant: {data['protocol_tlsv1_2']}")
        print(
            f"Highest available client-side TLS protocol (PROTOCOL_TLS_CLIENT): "
            f"{data['protocol_tls_client']}"
        )
        print(
            f"Highest available server-side TLS protocol (PROTOCOL_TLS_SERVER): "
            f"{data['protocol_tls_server']}"
        )
        print("\nDefault CA certificate paths (ssl.get_default_verify_paths()):")
        for key, value in data["default_ca_info"].items():
            print(f"  - {key.replace('_', ' ').title()}: {value}")

    if "tls13" in results:
        data = results["tls13"]
        print("\n----- TLS 1.3 Capability Check -----")
        if data["status"] == "OK":
            print(f"TLSVersion.TLSv1_3 constant: {ssl.TLSVersion.TLSv1_3}")
            print("SSLContext successfully created with minimum TLS 1.3 version.")
            print("This confirms active TLS 1.3 support through OpenSSL.")
        else:
            print(f"Error: {data['details']}", file=sys.stderr)

    if "hashlib" in results:
        data = results["hashlib"]
        print("\n----- Hashlib Functionality Check -----")
        if data["status"] == "OK":
            print("hashlib.blake2b() initialization worked successfully.")
            print(
                "This confirms OpenSSL's cryptographic hash algorithms are accessible."
            )
        else:
            print(f"Error: {data['details']}", file=sys.stderr)

    if "rlimits" in results:
        data = results["rlimits"]
        print("\n----- System Resource Limits -----")
        if data["status"] == "OK":
            print(
                f"Max Open Files (RLIMIT_NOFILE): "
                f"{data['limits']['max_open_files']['soft']} / "
                f"{data['limits']['max_open_files']['hard']}"
            )
            addr_space = data["limits"]["address_space_gb"]
            soft, hard = addr_space["soft"], addr_space["hard"]

            def _fmt_gb(val):
                if val in ("Unlimited", "N/A", -1):
                    return "Unlimited" if val in ("Unlimited", -1) else "N/A"
                if isinstance(val, (int, float)):
                    return f"{val / (1024**3):.2f} GB"
                return f"{val} GB"

            print(f"Address Space (RLIMIT_AS): {_fmt_gb(soft)} / {_fmt_gb(hard)}")
            if "max_processes" in data["limits"]:
                proc = data["limits"]["max_processes"]
                print(f"Max Processes (RLIMIT_NPROC): {proc['soft']} / {proc['hard']}")
        else:
            print(data["details"])

    if "optimizations" in results:
        data = results["optimizations"]
        print("\n----- Performance & Optimization Audit -----")
        print(
            f"PGO (Profile Guided Optimization): {data['pgo_active']} ({data['pgo_flags']})"
        )
        print(f"LTO (Link-Time Optimization):     {data['lto_active']}")
        print(
            f"Computed Gotos active:            {'YES' if data['computed_gotos'] == 1 else 'NO'}"
        )

    if "isolation" in results:
        data = results["isolation"]
        print("\n----- Binary Search Strategy (Isolation Audit) -----")
        if data["status"] == "OK":
            print(f"RPATH Integrity:       {data['rpath']}")
            print(f"RUNPATH Forbidden:     {data['runpath_forbidden_check']}")
            print(f"ORIGIN Prioritization: {data['origin_prioritized']}")
            if data.get("checked_extensions"):
                print(
                    f"Extensions Checked:    {len(data['checked_extensions'])} "
                    f"({', '.join(data['checked_extensions'])})"
                )
            if data.get("os_leaks"):
                print("OS Library Leaks Detected:")
                for leak in data["os_leaks"]:
                    print(f"  [FAIL] {leak}")
            else:
                print("OS Library Leaks:      NONE (all watched libs under /opt/lib/)")
        else:
            print(f"Error: {data['details']}", file=sys.stderr)

    if "pypi_bundle" in results:
        data = results["pypi_bundle"]
        print("\n----- IT Business Bundle: Core Module Inventory -----")
        print(f"{'Package':<15} | {'Version':<12} | {'Type'}")
        print("-" * 40)
        for pkg in sorted(data.keys()):
            info = data[pkg]
            print(f"{pkg:<15} | {info.get('version', 'N/A'):<12} | {info['status']}")

    if "thread" in results:
        data = results["thread"]
        print("\n----- Threading & GIL Governance -----")
        val = data["is_gil_enabled"]
        status = (
            "ENABLED (Standard)"
            if val is True
            else "DISABLED (Free-Threading)"
            if val is False
            else val
        )
        print(f"Global Interpreter Lock (GIL): {status}")


def compare_json_reports(path_a, path_b):
    """Print key differences between two python_sysdiags.py --json snapshots."""
    with open(path_a, "r", encoding="utf-8") as fa:
        a = json.load(fa)
    with open(path_b, "r", encoding="utf-8") as fb:
        b = json.load(fb)
    all_keys = sorted(set(a) | set(b))
    diffs = 0
    print(f"=== Comparing {path_a} vs {path_b} ===")
    for k in all_keys:
        if a.get(k) != b.get(k):
            diffs += 1
            print(f"\n[{k}]")
            print(f"  A: {json.dumps(a.get(k), sort_keys=True)}")
            print(f"  B: {json.dumps(b.get(k), sort_keys=True)}")
    if diffs == 0:
        print("Identical reports (0 differences).")
    return diffs


def print_json_report(results):
    """
    STRUCTURED OUTPUT
    -----------------
    Serializes the entire results dictionary into a machine-readable JSON object.
    """
    print(json.dumps(results, indent=2))


# ----------------------------------------
# Main Execution Logic
# ----------------------------------------
def main():
    """
    CLI ORCHESTRATOR
    ----------------
    1. Validates runtime environment (Python version).
    2. Defines CLI arguments and maps them to SystemDiagnostics methods.
    3. Executes selected diagnostics.
    4. Passes aggregated data to the requested presentation function.
    """
    if sys.version_info < (3, 10):
        print("Error: This script requires Python 3.10 or newer.", file=sys.stderr)
        sys.exit(1)

    parser = argparse.ArgumentParser(
        description="A comprehensive Python script to verify the Python interpreter's environment.",
        formatter_class=argparse.RawTextHelpFormatter,
    )

    # Argument definition using a dispatch table pattern
    dispatch_map = {
        "env": "get_python_env_details",
        "build": "get_python_build_config",
        "paths": "get_module_search_paths",
        "stdlib": "get_stdlib_c_extensions_check",
        "math": "get_math_module_check",
        "ssl": "get_openssl_info",
        "tls13": "get_tls13_capability_check",
        "hashlib": "get_hashlib_check",
        "rlimits": "get_system_resource_limits",
        "optimizations": "get_optimization_details",
        "isolation": "get_isolation_audit",
        "pypi_bundle": "get_pypi_bundle_inventory",
        "thread": "get_gil_status",
    }

    parser.add_argument(
        "--json", action="store_true", help="Output results in JSON format."
    )
    parser.add_argument(
        "--all", action="store_true", help="Display all sections (default)."
    )
    parser.add_argument(
        "--strict",
        "--check-iso",
        dest="strict",
        action="store_true",
        help="Exit non-zero if isolation leaks, DT_RUNPATH, or sysconfig hygiene warnings occur.",
    )
    parser.add_argument(
        "--compare",
        nargs=2,
        metavar=("A_JSON", "B_JSON"),
        help="Compare two JSON reports generated with --json and exit.",
    )
    for arg in dispatch_map:
        parser.add_argument(
            f"--{arg}",
            action="store_true",
            help=f"Display {arg.replace('_', ' ')} info.",
        )

    args = parser.parse_args()

    if args.compare:
        diffs = compare_json_reports(args.compare[0], args.compare[1])
        sys.exit(0 if diffs == 0 else 1)

    diagnostics = SystemDiagnostics()
    results = {}

    # Determine which checks to run
    run_all = not any(getattr(args, arg) for arg in dispatch_map) or args.all

    for arg, method_name in dispatch_map.items():
        if run_all or getattr(args, arg) or (args.strict and arg == "isolation"):
            method = getattr(diagnostics, method_name)
            results[arg] = method()

    if args.json:
        print_json_report(results)
    else:
        print_text_report(results)

    if args.strict:
        iso = results.get("isolation", {})
        bld = results.get("build", {})
        failed = (
            iso.get("status") != "OK"
            or not iso.get("iso_clean", False)
            or bool(bld.get("hygiene_warnings"))
        )
        sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
