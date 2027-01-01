#!/usr/bin/env python3
"""
Shared runtime, isolation, metadata, and hygiene helpers for Python applets
under /home/users/builder/scripts.

Kept intentionally small and dependency-free (stdlib only, Python 3.9+ safe):
  - run_checkiso()            : Delegate ELF DT_RPATH/DT_RUNPATH/ldd audits to
                                TEMPLATE/SOURCES/pkg-checkiso.sh.
  - map_import_to_dists()     : Python 3.9-safe packages_distributions() lookup.
  - get_owning_rpm()          : Query owning RPM NEVRA via `rpm -qf`.
  - check_sysconfig_hygiene() : Detect leaked build-only flags in sysconfig.
"""

from __future__ import annotations

import importlib.metadata
import os
import shutil
import subprocess  # nosec B404
import sysconfig
import tempfile
from collections.abc import Iterable, Mapping, Sequence
from typing import Any

DEFAULT_TPL_SRC = os.environ.get("XG_TPL_SRC", "/usr/src/packages/TEMPLATE/SOURCES")


def run_checkiso(
    targets: str | Sequence[str],
    *,
    tpl_src: str = DEFAULT_TPL_SRC,
    srcbase: str = "/opt/lib",
    libdir: str | None = None,
    preload_dir: str | None = None,
    stems: Iterable[str] | None = None,
    forbidden: str | None = None,
    allow_rpath: bool = True,
) -> dict[str, Any]:
    """
    Run TEMPLATE/SOURCES/pkg-checkiso.sh against a directory or sequence of files.

    When `targets` contains individual files (e.g. single-`.so` extensions), they
    are hardlinked (or copied across filesystems) into a TemporaryDirectory because
    pkg-checkiso.sh scans with `find -type f` (which skips symlinks).
    """
    checkiso = os.path.join(tpl_src, "pkg-checkiso.sh")
    if not os.path.isfile(checkiso):
        return {
            "found": False,
            "ok": False,
            "returncode": 127,
            "output": [],
            "error": f"Template verifier not found at {checkiso}.",
        }
    bash_bin = shutil.which("bash") or "/bin/bash"

    def _invoke(buildroot_dir: str) -> subprocess.CompletedProcess[str]:
        cmd = [bash_bin, checkiso, "--buildroot", buildroot_dir, "--srcbase", srcbase]
        if libdir:
            cmd.extend(["--libdir", libdir])
        if preload_dir:
            cmd.extend(["--preload-dir", preload_dir])
        if stems:
            stem_str = " ".join(s for s in stems if s)
            if stem_str:
                cmd.extend(["--stems", stem_str])
        if forbidden:
            cmd.extend(["--forbidden", forbidden])
        if not allow_rpath:
            cmd.append("--no-allow-rpath")
        return subprocess.run(cmd, capture_output=True, text=True, check=False)  # nosec B603

    target_list = [targets] if isinstance(targets, str) else list(targets)
    dirs = [t for t in target_list if os.path.isdir(t)]
    files = [t for t in target_list if os.path.isfile(t)]
    if not dirs and not files:
        return {
            "found": True,
            "ok": True,
            "returncode": 0,
            "output": [],
            "error": None,
        }

    outputs: list[str] = []
    worst_rc = 0
    for dpath in dirs:
        res = _invoke(dpath)
        outputs.extend(
            ln.strip() for ln in (res.stdout + res.stderr).splitlines() if ln.strip()
        )
        if res.returncode != 0:
            worst_rc = res.returncode

    if files:
        with tempfile.TemporaryDirectory(prefix="pycommon-checkiso-") as td:
            for fpath in files:
                base = os.path.basename(fpath)
                dst = os.path.join(td, base)
                if os.path.exists(dst):
                    sub = tempfile.mkdtemp(dir=td)
                    dst = os.path.join(sub, base)
                try:
                    os.link(fpath, dst)
                except OSError:
                    shutil.copy2(fpath, dst)
            res = _invoke(td)
            outputs.extend(
                ln.strip() for ln in (res.stdout + res.stderr).splitlines() if ln.strip()
            )
            if res.returncode != 0:
                worst_rc = res.returncode

    return {
        "found": True,
        "ok": worst_rc == 0,
        "returncode": worst_rc,
        "output": outputs,
        "error": None,
    }


def map_import_to_dists(
    module_name: str,
    pkg_map: Mapping[str, Sequence[str]] | None = None,
) -> list[str]:
    """
    Return ordered unique distribution name candidates for an importable module name.
    Safe on Python 3.9 where `importlib.metadata.packages_distributions` is absent.
    """
    candidates: list[str] = [module_name]
    top_level = module_name.split(".", 1)[0]
    if top_level != module_name:
        candidates.append(top_level)

    resolved_map = pkg_map
    if resolved_map is None:
        fn = getattr(importlib.metadata, "packages_distributions", None)
        if callable(fn):
            raw = fn()
            if isinstance(raw, Mapping):
                resolved_map = raw
    if resolved_map is not None:
        for dname in resolved_map.get(top_level, ()):
            if dname not in candidates:
                candidates.append(dname)
    return candidates


def get_owning_rpm(path: str) -> str:
    """Return owning RPM NEVRA for `path`, or 'N/A' if unmanaged/rpm unavailable."""
    rpm_bin = shutil.which("rpm")
    if not rpm_bin or not path or not os.path.exists(path):
        return "N/A"
    try:
        res = subprocess.run(
            [rpm_bin, "-qf", "--qf", "%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}", path],
            capture_output=True,
            text=True,
            check=False,
        )  # nosec B603
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
        return "unmanaged (not owned by RPM)"
    except OSError:
        return "N/A"


def check_sysconfig_hygiene() -> list[str]:
    """Return warnings for build-only flags or staging paths leaked into sysconfig."""
    config_vars = sysconfig.get_config_vars()
    cflags = str(config_vars.get("CFLAGS") or "")
    ldflags = str(config_vars.get("LDFLAGS") or "")
    cfg_ldflags = str(config_vars.get("CONFIGURE_LDFLAGS") or "")
    issues: list[str] = []
    for marker, label in (
        ("BUILDROOT", "BUILDROOT path leak"),
        ("$$ORIGIN", "literal $$ORIGIN in LDFLAGS"),
        ("-Wl,-Bsymbolic", "-Wl,-Bsymbolic leaked into downstream LDFLAGS"),
    ):
        if marker in ldflags or marker in cfg_ldflags:
            issues.append(label)
    if "-flto=auto" in cflags:
        issues.append("-flto=auto leaked into downstream CFLAGS")
    return issues
