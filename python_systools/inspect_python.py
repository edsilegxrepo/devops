#!/usr/bin/env python3
# -----------------------------------------------------------------------------
#  /usr/src/redhat/SOURCES/inspect_python.py
#  v1.2.0  2026/12/11  XdG (Auditor)
# -----------------------------------------------------------------------------
# OBJECTIVE:
#   Act as a "Strict Quality Auditor" for the newly built Python binary.
#   This script is executed by the target interpreter itself during the
#   'validate' phase of the build process.
#
# CORE COMPONENTS:
#   1. ISOLATION ENGINE: Verifies sys.path and internal variables (sys.prefix)
#      to ensure no leakage from the host or build environment.
#   2. FUNCTIONAL VALIDATOR: Performs "Real-World" tests on critical C-extensions
#      (OpenSSL, SQLite, Expat) to ensure dynamic linkage is operational.
#   3. BINARY AUDITOR: Uses 'readelf' to perform recursive static analysis
#      of ELF headers, enforcing RPATH compliance and RUNPATH prohibition.
#   4. PERFORMANCE GATE: Audits sysconfig metadata for PGO/LTO optimizations.
#
# DATA FLOW:
#   1. INGESTION: CLI arguments define the audit strictness and target prefix.
#   2. DISCOVERY: The script recursively locates all ELF binaries in the prefix.
#   3. VERIFICATION: Each binary is audited for header integrity (RPATH) and
#      runtime resolution (ldd) against forbidden system paths.
#   4. AGGREGATION: Violations are collected into a master manifest.
#   5. REPORTING: A structured success/failure report is generated for the
#      orchestrator (python_build.sh).
#
# AUDIT SCOPE:
#   1. Path Isolation: Non-leak check of sys.path against build directories.
#   2. Platform Metadata: Verification of PLATLIBDIR (EL9 lib64 standard).
#   3. Extension Integrity: Verified loading of core shared objects (SSL, etc).
#   4. Binary Isolation: Recursive ELF audit for RPATH/RUNPATH and dependencies.
#   5. State Isolation: Verification of internal Python variables (sys.prefix, etc).
#
# REQUIREMENTS:
#   - readelf (from binutils): Used for static header inspection.
#   - ldd (from glibc-common): Used for dynamic resolution verification.
# -----------------------------------------------------------------------------

import argparse
import contextlib
import importlib.util
import io
import json
import os
import shutil
import sys
import sysconfig

_SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from lib.python_common import (  # noqa: E402
    DEFAULT_TPL_SRC,
    check_sysconfig_hygiene as _shared_sysconfig_hygiene,
    run_checkiso,
)

# --- 0. Configuration & Constants ---
OPT_PREFIX = "/opt/lib"
SRC_PREFIX = os.environ.get("RPM_BUILD_DIR", "/usr/src/redhat")

# Distro Detection
IS_REDHAT = os.path.exists("/etc/redhat-release")
IS_UBUNTU = not IS_REDHAT and os.path.exists("/etc/debian_version")

# --- 1. Audit Utilities ---


def check_tools():
    """Verify that required auditing tools are present in the environment."""
    tools = ["readelf", "ldd"]
    missing = [t for t in tools if not shutil.which(t)]
    if missing:
        print(f"FAILED: Missing required auditing tools: {', '.join(missing)}")
        return False
    return True


# --- 2. Audit Modules ---


def check_path_isolation(prefix, verbose=False):
    """
    Verify that sys.path does not contain any leaks from the BUILD directory.
    """
    cwd = os.getcwd()
    script_dir = os.path.dirname(os.path.abspath(__file__))

    # References to the source BUILD directory indicate a non-relocatable
    # configuration that "leaks" build-time absolute paths into the binary
    # metadata or site-packages discovery logic.
    # Note: We exclude 'cwd' and 'script_dir' as they are naturally added by
    # the interpreter during the audit's own execution.
    leaks = [
        p
        for p in sys.path
        if f"{SRC_PREFIX}/BUILD/" in p
        or (
            f"{SRC_PREFIX}/" in p
            and "/BUILDROOT/" not in p
            and p != cwd
            and p != script_dir
        )
    ]

    if verbose:
        print(f"DEBUG: sys.path contents ({len(sys.path)} items):")
        for p in sys.path:
            print(f"  - {p}")

    if leaks:
        print(f"FAILED: Found build-time leaks in sys.path: {leaks}")
        return False
    print("SUCCESS: sys.path is isolated from build-time sources.")
    return True


def check_platlibdir(verbose=False):
    """Verify that PLATLIBDIR is correctly set for the target distribution."""
    pld = sysconfig.get_config_var("PLATLIBDIR")
    expected = "lib64" if IS_REDHAT else "lib"

    if verbose:
        print(f"DEBUG: sysconfig.get_config_var('PLATLIBDIR') = '{pld}'")
        print(f"DEBUG: Distro: {'RedHat' if IS_REDHAT else 'Ubuntu/Debian'}")

    if pld != expected and not (IS_UBUNTU and pld == "lib"):
        print(
            f"WARNING: PLATLIBDIR is '{pld}', expected '{expected}' (May affect pathing)"
        )
        return True  # Not a hard failure for portability
    print(f"SUCCESS: PLATLIBDIR is '{pld}'")
    return True


def check_core_modules(verbose=False):
    """Verify that essential extension modules can be imported and are isolated."""
    # Added _thread and _multiprocessing to verify concurrency isolation in 3.14t
    modules = [
        "_posixsubprocess",
        "pyexpat",
        "ssl",
        "_ssl",
        "hashlib",
        "_hashlib",
        "sqlite3",
        "zlib",
        "bz2",
        "lzma",
        "_thread",
        "_multiprocessing",
        "_decimal",
        "readline",
        "_curses",
        "_gdbm",
        "_uuid",
    ]
    if not args_global.core_only:
        modules.extend([
            "Cython",
            "cffi",
            "pip",
            "setuptools",
            "wheel",
            "build",
            "certifi",
            "requests",
            "virtualenv",
            "dateutil",
            "packaging",
            "installer",
            "piptools",
        ])
    if sys.version_info >= (3, 14):
        modules.extend(["_zstd", "_hmac"])
    if sys.version_info[:2] == (3, 13):
        modules.append("_blake2")
    failed = []
    expected_root = sys.prefix.rstrip("/")
    print("--- Core Module Isolation Audit ---")
    for m in modules:
        try:
            mod = importlib.import_module(m)
            mod_file = getattr(mod, "__file__", "builtin")
            # C-extensions and stdlib modules must reside strictly within sys.prefix (e.g. BuildRoot or /opt/lib/python3)
            if mod_file != "builtin" and (
                not isinstance(mod_file, str)
                or not mod_file.startswith(f"{expected_root}/")
            ):
                failed.append(f"{m} (loaded from unexpected path: {mod_file})")
            elif verbose:
                print(f"INFO: [OK] Module {m:<18} -> {mod_file}")
        except ImportError as e:
            failed.append(f"{m} ({e})")

    if failed:
        print(f"FAILED: Could not import core modules: {', '.join(failed)}")
        return False
    print(f"SUCCESS: All {len(modules)} core modules imported successfully.")
    return True


def check_functional_extensions(verbose=False):
    """
    Perform deep functional validation of core dynamic extensions.

    This ensures that the shared libraries we linked against (SSL, SQLite, Expat)
    are not just present, but are operating correctly. For example, the hashlib
    test explicitly verifies that OpenSSL-backed SHA256 arithmetic produces
    consistent results.
    """
    results = []
    print("--- Functional Integrity Audit ---")

    # 1. Test Expat (XML Parsing)
    try:
        import xml.parsers.expat

        parser = xml.parsers.expat.ParserCreate()
        parser.Parse("<root>test</root>", True)
        print("SUCCESS: Expat functional test passed (XML parsing ok)")
        results.append(True)
    except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
        print(f"FAILED: Expat functional test failed: {e}")
        results.append(False)

    # 2. Test SQLite (Memory DB operations)
    try:
        import sqlite3

        conn = sqlite3.connect(":memory:")
        curr = conn.cursor()
        curr.execute("CREATE TABLE test (id INTEGER)")
        curr.execute("INSERT INTO test VALUES (1)")
        res = curr.execute("SELECT id FROM test").fetchone()
        conn.close()
        if res == (1,):
            print("SUCCESS: SQLite functional test passed (Memory DB ops ok)")
            results.append(True)
        else:
            print(f"FAILED: SQLite functional test returned unexpected result: {res}")
            results.append(False)
    except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
        print(f"FAILED: SQLite functional test failed: {e}")
        results.append(False)

    # 3. Test SSL (OpenSSL handshake capabilities)
    try:
        import ssl

        if verbose:
            print(f"DEBUG: OpenSSL Version String: {ssl.OPENSSL_VERSION}")
            print(f"DEBUG: OpenSSL Version Number: {ssl.OPENSSL_VERSION_NUMBER}")
        print(f"INFO: Linked OpenSSL Version: {ssl.OPENSSL_VERSION}")
        ctx = ssl.create_default_context()
        if ctx:
            print("SUCCESS: SSL functional test passed (Context creation ok)")
            results.append(True)
    except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
        print(f"FAILED: SSL functional test failed: {e}")
        results.append(False)

    # 4. Test Hashlib (OpenSSL backed hashing)
    try:
        import hashlib

        h = hashlib.sha256(b"antigravity").hexdigest()
        if verbose:
            print(f"DEBUG: hashlib.sha256(b'antigravity') = {h}")
        if h == "ac0a3dfd6dddb20962cecff6ee5fe65e19d3923be20e52c5ab52ff877f7e4c32":
            print("SUCCESS: Hashlib functional test passed (SHA256 ok)")
            results.append(True)
        else:
            print(f"FAILED: Hashlib functional test returned unexpected hex: {h}")
            results.append(False)
    except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
        print(f"FAILED: Hashlib functional test failed: {e}")
        results.append(False)

    if not args_global.core_only:
        # 5. Test Cython (Imports and version check)
        try:
            import Cython  # type: ignore

            print(f"SUCCESS: Cython functional test passed (Version: {Cython.__version__})")
            results.append(True)
        except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
            print(f"FAILED: Cython functional test failed: {e}")
            results.append(False)

        # 6. Test CFFI (Import and FFI object initialization)
        try:
            import cffi

            cffi.FFI()
            print("SUCCESS: CFFI functional test passed (FFI instantiation ok)")
            results.append(True)
        except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
            print(f"FAILED: CFFI functional test failed: {e}")
            results.append(False)

        # 7. Test Requests (Connectivity headers check)
        try:
            import requests

            if verbose:
                print(f"DEBUG: Requests User-Agent: {requests.utils.default_user_agent()}")
            print(
                f"SUCCESS: Requests functional test passed (Version: {requests.__version__})"
            )
            results.append(True)
        except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
            print(f"FAILED: Requests functional test failed: {e}")
            results.append(False)

        # 8. Test Dateutil (Timezone arithmetic check)
        try:
            from datetime import datetime

            from dateutil.relativedelta import relativedelta

            now = datetime.now()
            plus_month = now + relativedelta(months=1)
            if verbose:
                print(f"DEBUG: dateutil relativedelta test: {now} -> {plus_month}")
            print("SUCCESS: Dateutil functional test passed (Arithmetic ok)")
            results.append(True)
        except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
            print(f"FAILED: Dateutil functional test failed: {e}")
            results.append(False)

    # 9. Test Zstd (3.14+ PEP 784)
    if sys.version_info >= (3, 14):
        try:
            from compression import zstd

            payload = b"isolated-python-zstd-check" * 4
            if zstd.decompress(zstd.compress(payload)) == payload:
                print("SUCCESS: Zstd functional test passed (compression.zstd ok)")
                results.append(True)
            else:
                print("FAILED: Zstd functional test roundtrip mismatch")
                results.append(False)
        except Exception as e:  # noqa: BLE001 — isolate each extension audit so all checks report
            print(f"FAILED: Zstd functional test failed: {e}")
            results.append(False)

    return all(results)


def check_binary_isolation(prefix, verbose=False):
    """Delegate recursive ELF DT_RPATH/DT_RUNPATH/ldd checks to lib.python_common.run_checkiso()."""
    print(f"--- Deep Binary Isolation Audit: {prefix} ---")
    platlibdir = sysconfig.get_config_var("PLATLIBDIR") or "lib64"
    staged_libdir = os.path.join(prefix.rstrip("/"), platlibdir)
    use_self_libdir = (not args_global.no_origin) and (OPT_PREFIX in prefix)
    res = run_checkiso(
        prefix,
        tpl_src=args_global.tpl_src,
        srcbase=OPT_PREFIX,
        libdir=staged_libdir if use_self_libdir else None,
        preload_dir=staged_libdir if not use_self_libdir else None,
        stems=args_global.stems.split() if args_global.stems else None,
    )
    if not res["found"]:
        print(f"FAILED: {res['error']}")
        return False
    if verbose or not res["ok"]:
        for line in res["output"]:
            if verbose or line.startswith("ERROR:"):
                print(f"  {line}")
    if not res["ok"]:
        print("FAILED: pkg-checkiso.sh reported isolation violation(s).")
        return False
    print("SUCCESS: All ELF binaries passed pkg-checkiso.sh (DT_RPATH/no-RUNPATH/ldd).")
    return True


def check_sysconfig_hygiene(verbose=False):
    """Fail if build-only flags or staging paths leaked into user-facing sysconfig."""
    bad = _shared_sysconfig_hygiene()
    print("--- Sysconfig Hygiene Audit ---")
    if bad:
        for item in bad:
            print(f"FAILED: {item}")
        return False
    if verbose:
        print(f"INFO: [OK] LDFLAGS={sysconfig.get_config_var('LDFLAGS') or ''}")
    print("SUCCESS: User-facing sysconfig LDFLAGS/CFLAGS are clean.")
    return True


def check_internal_variables(prefix, verbose=False):
    """
    Verify core Python internal variables for strict isolation.
    Ensures that prefixes and stdlib paths stay within the version-neutral /opt root.
    """
    expected_prefix = prefix.rstrip("/")

    # 1. Identity Registry
    variables = {
        "sys.prefix": sys.prefix,
        "sys.base_prefix": sys.base_prefix,
        "sys.exec_prefix": sys.exec_prefix,
        "sys.base_exec_prefix": sys.base_exec_prefix,
        "sys.executable": sys.executable,
    }

    violations = []
    print(f"--- Core Variable Isolation Audit: {expected_prefix} ---")

    # 2. Variable Consistency Check
    for name, val in variables.items():
        if val is None:
            continue
        val_str = str(val)
        if val_str != expected_prefix and not val_str.startswith(f"{expected_prefix}/"):
            violations.append(
                f"VARIABLE LEAK: {name} = '{val_str}' (Missing expected root: {expected_prefix})"
            )
        elif verbose:
            print(f"INFO: [OK] {name:<20} = {val_str}")

    # 3. Sysconfig Path Integrity
    for name in ["stdlib", "platstdlib", "purelib", "platlib", "include"]:
        path = sysconfig.get_path(name)
        if path != expected_prefix and not path.startswith(f"{expected_prefix}/"):
            violations.append(
                f"SYSCONFIG LEAK: {name} = '{path}' (Missing expected root: {expected_prefix})"
            )
        elif verbose:
            print(f"INFO: [OK] sysconfig {name:<10} = {path}")

    if violations:
        print(
            f"FAILED: Found {len(violations)} internal variable isolation violations:"
        )
        for v in violations:
            print(f"  - {v}")
        return False

    print("SUCCESS: All core internal variables are correctly isolated.")
    return True


def check_gil_status(verbose=False):
    """Verify GIL status (Supports 3.13+ free-threading detection)."""
    print("--- Threading & GIL Audit ---")

    # 1. Runtime Status
    try:
        status = sys._is_gil_enabled()  # type: ignore
        print(
            f"INFO: sys._is_gil_enabled(): {'Enabled (Standard)' if status else 'Disabled (Free-Threading)'}"
        )
    except AttributeError:
        print("INFO: sys._is_gil_enabled(): N/A (Legacy build architecture)")

    # 2. Flag Status (3.13+)
    if hasattr(sys.flags, "nogil"):
        print(f"INFO: sys.flags.nogil:      {sys.flags.nogil}")  # type: ignore

    # 3. Build-time Intent
    if verbose:
        py_gil_disabled = sysconfig.get_config_var("Py_GIL_DISABLED")
        print(f"DEBUG: sysconfig Py_GIL_DISABLED: {py_gil_disabled}")


def display_python_environment():
    """Display core Python variables and sysconfig paths for auditing."""
    print("--- Core Environment Report ---")
    print(f"Version:      {sys.version_info.major}.{sys.version_info.minor}")
    print(f"Build Date:   {sysconfig.get_config_var('DATE')}")

    print("\n--- System Paths (sysconfig) ---")
    paths = sysconfig.get_paths()
    for name in ["stdlib", "platstdlib", "purelib", "platlib", "include"]:
        print(f"{name:<12}: {paths.get(name)}")
    print("-------------------------------\n")


def check_performance_metadata(verbose=False):
    """
    Audit the build metadata for performance and hardening consistency.
    Ensures that optimizations (PGO, LTO) and security flags are correctly
    baked into the sysconfig registry.

    Note: For portability across EL8/9/10/Ubuntu, these are treated as
    WARNINGS and do not cause build failure.
    """
    print("--- Performance & Build-Metadata Audit ---")

    # 1. Audit Performance Optimizations
    perf_vars = {
        "HAVE_COMPUTED_GOTOS": 1,
        "Py_LTO": "yes",
    }

    for var, expected in perf_vars.items():
        val = sysconfig.get_config_var(var)
        if val == expected:
            print(f"SUCCESS: {var} is correctly active ({val})")
        else:
            # Fallback check for LTO in CFLAGS / LTOCFLAGS
            cflags = (sysconfig.get_config_var("CONFIGURE_CFLAGS") or "") + " " + (sysconfig.get_config_var("LTOCFLAGS") or "")
            if var == "Py_LTO" and "-flto" in cflags:
                print(f"SUCCESS: {var} is active via CFLAGS/LTOCFLAGS (-flto)")
            else:
                print(
                    f"WARNING: {var} is '{val}', expected '{expected}' (Potential performance loss)"
                )

    # 2. Audit PGO (Profile Guided Optimization) Status
    cflags = sysconfig.get_config_var("CONFIGURE_CFLAGS") or ""
    pgo_flag = sysconfig.get_config_var("PGO_PROF_USE_FLAG") or ""

    if (
        "-fprofile-use" in cflags
        or "-fprofile-generate" in cflags
        or "-fprofile-use" in pgo_flag
    ):
        print(
            f"SUCCESS: PGO (Profile Guided Optimization) active ({pgo_flag or 'via CFLAGS'})"
        )
    else:
        print(
            "WARNING: PGO flags not detected. Verify if 'make profile-opt' was used in orchestrator."
        )

    # 3. Audit Hardening Metadata Persistence
    ldflags = sysconfig.get_config_var("CONFIGURE_LDFLAGS") or ""
    hardening_checks = {
        "RELRO": "-Wl,-z,relro",
        "BIND_NOW": "-Wl,-z,now",
        "STRIP": "-Wl,-s",
    }

    if IS_REDHAT:
        hardening_checks["HARDENED_SPECS"] = "redhat-hardened-ld"

    for name, flag in hardening_checks.items():
        if flag in ldflags:
            if verbose:
                print(f"INFO: [OK] Hardening {name:<15} detected in LDFLAGS metadata.")
        else:
            print(
                f"WARNING: Hardening {name} ({flag}) missing from build metadata LDFLAGS."
            )

    return True  # Metadata violations are not build failures


def main():
    """Main Auditor entry point."""
    global args_global
    parser = argparse.ArgumentParser(
        description="Strict Python Build Isolation Auditor"
    )
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="Provide engineering-level details for each audit step",
    )
    parser.add_argument(
        "--custom-libs",
        action="store_true",
        help="Enforce strict /opt/lib isolation for core libraries",
    )
    parser.add_argument(
        "--ssl-provider",
        choices=["aws-lc", "openssl", "openssl4", "openssl-cs"],
        default="aws-lc",
        help="Expected isolated TLS provider under /opt/lib (default: aws-lc)",
    )
    parser.add_argument(
        "--core-only",
        action="store_true",
        help="Audit stdlib extensions only (skip legacy PyPI bundle packages)",
    )
    parser.add_argument(
        "--no-origin",
        action="store_true",
        help="Do not require $ORIGIN as first RPATH entry (for non-isolated /usr builds)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit structured JSON summary (captures per-check status and log).",
    )
    parser.add_argument(
        "--tpl-src",
        default=DEFAULT_TPL_SRC,
        help="Path to TEMPLATE/SOURCES containing pkg-checkiso.sh.",
    )
    parser.add_argument(
        "--stems",
        default="",
        help="Space-separated extra library stems passed to pkg-checkiso.sh --stems.",
    )
    args_global = parser.parse_args()

    if not check_tools():
        sys.exit(1)

    checks = [
        ("path_isolation", lambda: check_path_isolation(sys.prefix, verbose=args_global.verbose)),
        ("platlibdir", lambda: check_platlibdir(verbose=args_global.verbose)),
        ("core_modules", lambda: check_core_modules(verbose=args_global.verbose)),
        ("functional_extensions", lambda: check_functional_extensions(verbose=args_global.verbose)),
        ("binary_isolation", lambda: check_binary_isolation(sys.prefix, verbose=args_global.verbose)),
        ("internal_variables", lambda: check_internal_variables(sys.prefix, verbose=args_global.verbose)),
        ("sysconfig_hygiene", lambda: check_sysconfig_hygiene(verbose=args_global.verbose)),
        ("performance_metadata", lambda: check_performance_metadata(verbose=args_global.verbose)),
    ]

    if args_global.json:
        summary = {}
        all_ok = True
        for cname, cfn in checks:
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                ok = bool(cfn())
            all_ok = all_ok and ok
            summary[cname] = {"passed": ok, "output": buf.getvalue().splitlines()}
        gil_buf = io.StringIO()
        with contextlib.redirect_stdout(gil_buf):
            check_gil_status(verbose=args_global.verbose)
        print(
            json.dumps(
                {
                    "version": sys.version.split()[0],
                    "executable": sys.executable,
                    "prefix": sys.prefix,
                    "passed": all_ok,
                    "checks": summary,
                    "gil_info": gil_buf.getvalue().splitlines(),
                },
                indent=2,
            )
        )
        sys.exit(0 if all_ok else 1)

    display_python_environment()
    print(f"--- Python Build deep-inspection: {sys.version.split()[0]} ---")
    print(f"Interpreter: {sys.executable}")
    print(f"Prefix:      {sys.prefix}")

    results = [cfn() for _cname, cfn in checks]

    # Information-only check (does not affect final exit code)
    check_gil_status(verbose=args_global.verbose)

    print("-------------------------------------------")
    if all(results):
        print("FINAL RESULT: VERIFICATION PASSED")
        sys.exit(0)
    else:
        print("FINAL RESULT: VERIFICATION FAILED")
        sys.exit(1)


if __name__ == "__main__":
    main()
