#!/usr/bin/env python3
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/pkg-pydeps.py
# Purpose:     Hermetic offline Python package metadata & dependency analyzer
#              for EL8+ RPM packaging (pyproject.toml, setup.cfg, setup.py).
#
# Objectives:
#   1. Extract build, runtime, and extra/group dependencies safely without
#      executing untrusted setup.py code or touching PyPI.
#   2. Evaluate PEP 508 environment markers & PEP 735 dependency groups against
#      any target Python version (3.13, 3.14, 3.15+, or EL8 stacks).
#   3. Emit exact RPM rich-boolean BuildRequires (delegating to
#      /usr/lib/rpm/pythondistdeps.py when available, with EL8 fallback),
#      enforce installed build deps on EL8 (%prep), and supply structured
#      scaffolding hints to pkg-make.sh (--mode spec-preview).
# ==============================================================================

from __future__ import annotations

import argparse
import ast
import configparser
import json
import os
import platform
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

if sys.version_info < (3, 13):
    sys.exit(
        f"ERROR: pkg-pydeps.py requires Python 3.13+, got {sys.version.split()[0]}."
    )

import tomllib  # Python 3.13+ required (stdlib since 3.11)

try:
    from packaging.markers import Marker
    from packaging.requirements import InvalidRequirement, Requirement
    from packaging.specifiers import SpecifierSet
    from packaging.utils import canonicalize_name
    from packaging.version import Version
except ImportError:  # pragma: no cover - fallback bundled inside pip
    from pip._vendor.packaging.markers import Marker  # type: ignore[no-redef]
    from pip._vendor.packaging.requirements import (  # type: ignore[no-redef]
        InvalidRequirement,
        Requirement,
    )
    from pip._vendor.packaging.specifiers import (  # type: ignore[no-redef]
        SpecifierSet,
    )
    from pip._vendor.packaging.utils import (  # type: ignore[no-redef]
        canonicalize_name,
    )
    from pip._vendor.packaging.version import Version  # type: ignore[no-redef]


PYTHONDISTDEPS_BIN = "/usr/lib/rpm/pythondistdeps.py"

# Distro C library heuristics mapped from extension library names or Cargo crates
C_LIB_RPM_MAP: dict[str, str] = {
    "sodium": "libsodium-devel",
    "libsodium": "libsodium-devel",
    "git2": "libgit2-devel",
    "libgit2": "libgit2-devel",
    "ssl": "openssl-devel",
    "crypto": "openssl-devel",
    "openssl": "openssl-devel",
    "openssl-sys": "openssl-devel",
    "ffi": "libffi-devel",
    "libffi": "libffi-devel",
    "z": "zlib-devel",
    "zlib": "zlib-devel",
    "sqlite3": "sqlite-devel",
    "pq": "libpq-devel",
    "xml2": "libxml2-devel",
    "xslt": "libxslt-devel",
    "yaml": "libyaml-devel",
    "pcre2-8": "pcre2-devel",
}

EXTRA_ALIASES: dict[str, tuple[str, ...]] = {
    "test": ("test", "tests", "testing"),
    "tests": ("tests", "test", "testing"),
    "doc": ("doc", "docs", "documentation"),
    "docs": ("docs", "doc", "documentation"),
}


@dataclass
class PackageMetadata:
    """Merged static metadata collected from upstream packaging files."""

    name: str = ""
    version: str = ""
    summary: str = ""
    license: str = ""
    url: str = ""
    requires_python: str = ""
    build_backend: str = "setuptools.build_meta:__legacy__"
    build_requires: list[str] = field(default_factory=list)
    runtime_requires: list[str] = field(default_factory=list)
    setup_requires: list[str] = field(default_factory=list)
    extras_requires: dict[str, list[str]] = field(default_factory=dict)
    dependency_groups: dict[str, list[str]] = field(default_factory=dict)
    console_scripts: list[str] = field(default_factory=list)
    is_pure_python: bool = True
    use_cffi: bool = False
    use_cython: bool = False
    use_rust: bool = False
    native_c_deps: set[str] = field(default_factory=set)
    diagnostics: list[str] = field(default_factory=list)


def normalize_dist_name(name: str) -> str:
    """Return canonical PEP 503 lowercase hyphenated distribution name."""
    return canonicalize_name(name)


def build_marker_env(pyver: str, extra: str = "") -> dict[str, str]:
    """Construct a synthetic PEP 508 environment dict for target Python X.Y."""
    major_minor = ".".join(pyver.split(".")[:2])
    full_ver = f"{major_minor}.0"
    return {
        "python_version": major_minor,
        "python_full_version": full_ver,
        "os_name": "posix",
        "sys_platform": "linux",
        "platform_system": "Linux",
        "platform_machine": platform.machine() or "x86_64",
        "platform_python_implementation": "CPython",
        "implementation_name": "cpython",
        "implementation_version": full_ver,
        "extra": extra,
    }


def _strip_marker(req: Requirement) -> str:
    """Format Requirement without any trailing '; marker' suffix."""
    spec = str(req.specifier) if req.specifier else ""
    extras = f"[{','.join(sorted(req.extras))}]" if req.extras else ""
    if req.url:
        return f"{req.name}{extras} @ {req.url}"
    return f"{req.name}{extras}{spec}"


def filter_requirements(
    raw_reqs: list[str],
    pyver: str,
    selected_extras: tuple[str, ...] = (),
    self_name: str = "",
) -> list[Requirement]:
    """Evaluate PEP 508 markers cleanly and drop non-matching/self deps."""
    self_norm = normalize_dist_name(self_name) if self_name else ""
    kept: list[Requirement] = []
    seen_keys: set[str] = set()

    extra_candidates: list[str] = []
    for ext in selected_extras:
        ext_low = ext.strip().lower()
        if not ext_low:
            continue
        for cand in EXTRA_ALIASES.get(ext_low, (ext_low,)):
            if cand not in extra_candidates:
                extra_candidates.append(cand)

    envs = [build_marker_env(pyver, "")]
    for cand in extra_candidates:
        envs.append(build_marker_env(pyver, cand))

    for raw in raw_reqs:
        raw_clean = raw.strip()
        if not raw_clean:
            continue
        try:
            req = Requirement(raw_clean)
        except InvalidRequirement:
            continue
        if self_norm and normalize_dist_name(req.name) == self_norm:
            continue

        matched = True
        if req.marker is not None:
            matched = any(req.marker.evaluate(env) for env in envs)
        if not matched:
            continue

        no_marker = Requirement(_strip_marker(req))
        key = f"{normalize_dist_name(no_marker.name)}|{no_marker.specifier}"
        if key not in seen_keys:
            seen_keys.add(key)
            kept.append(no_marker)

    return kept


def _resolve_dep_group(
    groups: dict[str, Any],
    group_name: str,
    visiting: set[str],
    diagnostics: list[str],
) -> list[str]:
    """Recursively expand PEP 735 [dependency-groups] entries safely."""
    norm_target = group_name.strip().lower()
    actual_key = next(
        (k for k in groups if k.strip().lower() == norm_target),
        None,
    )
    if actual_key is None or actual_key in visiting:
        return []

    visiting.add(actual_key)
    resolved: list[str] = []
    entries = groups.get(actual_key, [])
    if not isinstance(entries, list):
        visiting.remove(actual_key)
        return []

    for item in entries:
        if isinstance(item, str):
            resolved.append(item)
        elif isinstance(item, dict) and "include-group" in item:
            inc = str(item["include-group"])
            resolved.extend(_resolve_dep_group(groups, inc, visiting, diagnostics))
        else:
            diagnostics.append(f"Unsupported dependency-group entry in '{actual_key}': {item!r}")

    visiting.remove(actual_key)
    return resolved


def _poetry_spec_to_pep508(spec: str) -> str:
    """Translate a Poetry version constraint (e.g. '^2.13.0') into PEP 508."""
    if "||" in spec:
        # Poetry disjunctions are not representable in PEP 508; fall back to unversioned dep.
        return ""
    parts: list[str] = []
    for raw in spec.split(","):
        tok = raw.strip()
        if not tok or tok == "*":
            continue
        if tok.startswith("^"):
            ver = tok[1:].strip()
            nums = [int(m.group(1)) for m in re.finditer(r"(\d+)", ver)]
            if not nums:
                continue
            if nums[0] > 0:
                upper = f"{nums[0] + 1}.0.0"
            elif len(nums) > 1 and nums[1] > 0:
                upper = f"0.{nums[1] + 1}.0"
            elif len(nums) > 2:
                upper = f"0.0.{nums[2] + 1}"
            else:
                upper = f"{nums[0] + 1}.0.0"
            parts.append(f">={ver},<{upper}")
        elif tok.startswith("~"):
            ver = tok[1:].strip()
            parts.append(f"~={ver}")
        elif tok[0].isdigit():
            parts.append(f"=={tok}")
        else:
            parts.append(tok)
    return ",".join(parts)


def _parse_poetry_section(poetry: dict[str, object], meta: PackageMetadata) -> None:
    """Populate fallback metadata and runtime deps from [tool.poetry]."""
    if not meta.name and isinstance(poetry.get("name"), str):
        meta.name = poetry["name"].strip()
    if not meta.version and isinstance(poetry.get("version"), str):
        meta.version = poetry["version"].strip()
    if not meta.summary and isinstance(poetry.get("description"), str):
        meta.summary = poetry["description"].strip()
    if not meta.console_scripts and isinstance(poetry.get("scripts"), dict):
        meta.console_scripts.extend(sorted(str(k) for k in poetry["scripts"]))

    pdeps = poetry.get("dependencies")
    if not isinstance(pdeps, dict):
        return
    opt_reqs: dict[str, str] = {}
    use_poetry_deps = not meta.runtime_requires
    for dep_name, dep_val in pdeps.items():
        norm = dep_name.strip()
        if norm.lower() == "python":
            if not meta.requires_python and isinstance(dep_val, str):
                meta.requires_python = _poetry_spec_to_pep508(dep_val)
            continue
        items = dep_val if isinstance(dep_val, list) else [dep_val]
        for item in items:
            optional = False
            markers = ""
            ver_spec = ""
            if isinstance(item, str):
                ver_spec = item.strip()
            elif isinstance(item, dict):
                optional = bool(item.get("optional", False))
                if isinstance(item.get("markers"), str):
                    markers = item["markers"].strip()
                if isinstance(item.get("version"), str):
                    ver_spec = item["version"].strip()
            else:
                continue
            pep_spec = _poetry_spec_to_pep508(ver_spec)
            req = f"{norm}{pep_spec}" if pep_spec else norm
            if markers:
                req = f"{req}; {markers}"
            if optional:
                opt_reqs[norm.lower()] = req
            elif use_poetry_deps:
                meta.runtime_requires.append(req)

    pextras = poetry.get("extras")
    if isinstance(pextras, dict):
        for ex_name, ex_list in pextras.items():
            if isinstance(ex_list, list):
                resolved = [opt_reqs[str(x).strip().lower()] for x in ex_list if str(x).strip().lower() in opt_reqs]
                if resolved:
                    meta.extras_requires.setdefault(ex_name.lower(), []).extend(resolved)


def parse_pyproject_toml(src_dir: Path, meta: PackageMetadata) -> None:
    """Populate PackageMetadata from pyproject.toml when present."""
    pyproject_path = src_dir / "pyproject.toml"
    if not pyproject_path.is_file():
        return

    with pyproject_path.open("rb") as fh:
        data = tomllib.load(fh)

    build_sys = data.get("build-system")
    if isinstance(build_sys, dict):
        reqs = build_sys.get("requires", [])
        if isinstance(reqs, list):
            meta.build_requires.extend(str(r) for r in reqs if isinstance(r, str))
        backend = build_sys.get("build-backend")
        if isinstance(backend, str) and backend.strip():
            meta.build_backend = backend.strip()
    else:
        # PEP 517 fallback when [build-system] is omitted (e.g. markupsafe)
        meta.build_requires.extend(["setuptools", "wheel"])

    if "maturin" in meta.build_backend:
        meta.use_rust = True
        meta.is_pure_python = False

    proj = data.get("project")
    if isinstance(proj, dict):
        if isinstance(proj.get("name"), str):
            meta.name = proj["name"].strip()
        if isinstance(proj.get("version"), str):
            meta.version = proj["version"].strip()
        if isinstance(proj.get("description"), str):
            meta.summary = proj["description"].strip()
        if isinstance(proj.get("requires-python"), str):
            meta.requires_python = proj["requires-python"].strip()

        lic = proj.get("license")
        if isinstance(lic, str):
            meta.license = lic.strip()
        elif isinstance(lic, dict) and isinstance(lic.get("text"), str):
            meta.license = lic["text"].strip()

        urls = proj.get("urls")
        if isinstance(urls, dict):
            for key in ("Homepage", "homepage", "Source", "source", "Repository"):
                if isinstance(urls.get(key), str):
                    meta.url = urls[key].strip()
                    break

        deps = proj.get("dependencies", [])
        if isinstance(deps, list):
            meta.runtime_requires.extend(str(d) for d in deps if isinstance(d, str))

        opt_deps = proj.get("optional-dependencies", {})
        if isinstance(opt_deps, dict):
            for extra_name, extra_list in opt_deps.items():
                if isinstance(extra_list, list):
                    meta.extras_requires.setdefault(extra_name.lower(), []).extend(
                        str(x) for x in extra_list if isinstance(x, str)
                    )

        scripts = proj.get("scripts")
        if isinstance(scripts, dict):
            meta.console_scripts.extend(sorted(str(k) for k in scripts))

        eps = proj.get("entry-points", {})
        if isinstance(eps, dict):
            dist_kw = eps.get("distutils.setup_keywords", {})
            if isinstance(dist_kw, dict) and "cffi_modules" in dist_kw:
                meta.use_cffi = True
                meta.is_pure_python = False

    dep_groups = data.get("dependency-groups", {})
    if isinstance(dep_groups, dict):
        for grp in dep_groups:
            meta.dependency_groups[grp.lower()] = _resolve_dep_group(
                dep_groups, grp, set(), meta.diagnostics
            )

    tool = data.get("tool", {})
    if isinstance(tool, dict):
        if "maturin" in tool or "setuptools-rust" in tool:
            meta.use_rust = True
            meta.is_pure_python = False
        if "cffi" in tool:
            meta.use_cffi = True
            meta.is_pure_python = False
        if "cython" in tool:
            meta.use_cython = True
            meta.is_pure_python = False
        poetry = tool.get("poetry")
        if isinstance(poetry, dict):
            _parse_poetry_section(poetry, meta)
        st_cfg = tool.get("setuptools", {})
        if isinstance(st_cfg, dict) and st_cfg.get("ext-modules"):
            meta.is_pure_python = False


def _split_cfg_list(raw: str) -> list[str]:
    """Split multi-line configparser requirement values into individual strings."""
    items: list[str] = []
    for line in raw.splitlines():
        stripped = line.split("#", 1)[0].strip()
        if stripped:
            items.append(stripped)
    return items


def _is_within_src(cand: Path, src_root: Path) -> bool:
    """Return True only when resolved candidate path lies inside src_root."""
    resolved_root = src_root.resolve()
    try:
        return cand.is_relative_to(resolved_root)
    except AttributeError:  # Python < 3.9
        return cand == resolved_root or resolved_root in cand.parents


def parse_setup_cfg(src_dir: Path, meta: PackageMetadata) -> None:
    """Populate PackageMetadata from setup.cfg when present."""
    cfg_path = src_dir / "setup.cfg"
    if not cfg_path.is_file():
        return

    parser = configparser.ConfigParser(interpolation=None)
    parser.read(cfg_path, encoding="utf-8")

    if parser.has_section("metadata"):
        meta.name = meta.name or parser.get("metadata", "name", fallback="").strip()
        meta.version = meta.version or parser.get("metadata", "version", fallback="").strip()
        meta.summary = meta.summary or parser.get("metadata", "description", fallback="").strip()
        meta.license = meta.license or parser.get("metadata", "license", fallback="").strip()
        meta.url = meta.url or parser.get("metadata", "url", fallback="").strip()

    if parser.has_section("options"):
        if not meta.requires_python:
            meta.requires_python = parser.get("options", "python_requires", fallback="").strip()
        for opt_key, target in (
            ("setup_requires", meta.setup_requires),
            ("install_requires", meta.runtime_requires),
        ):
            raw_val = parser.get("options", opt_key, fallback="")
            if raw_val:
                target.extend(_split_cfg_list(raw_val))
        tests_raw = parser.get("options", "tests_require", fallback="")
        if tests_raw:
            meta.extras_requires.setdefault("test", []).extend(_split_cfg_list(tests_raw))

    if parser.has_section("options.extras_require"):
        for key, raw_val in parser.items("options.extras_require"):
            meta.extras_requires.setdefault(key.lower(), []).extend(_split_cfg_list(raw_val))

    if parser.has_section("options.entry_points"):
        cs_raw = parser.get("options.entry_points", "console_scripts", fallback="")
        for entry in _split_cfg_list(cs_raw):
            if "=" in entry:
                meta.console_scripts.append(entry.split("=", 1)[0].strip())
        kw_raw = parser.get("options.entry_points", "distutils.setup_keywords", fallback="")
        if "cffi_modules" in kw_raw:
            meta.use_cffi = True
            meta.is_pure_python = False


class _SetupAstResolver:
    """Two-pass safe AST extractor for setup.py symbols and setup() kwargs."""

    def __init__(self, src_dir: Path, diagnostics: list[str], target_pyver: str | None = None) -> None:
        self.src_dir = src_dir
        self.diagnostics = diagnostics
        self.env: dict[str, Any] = {}
        if target_pyver:
            m = re.match(r"^(\d+)\.(\d+)", target_pyver.strip())
            self.target_version_info = (int(m.group(1)), int(m.group(2)), 0) if m else tuple(sys.version_info[:3])
        else:
            self.target_version_info = tuple(sys.version_info[:3])

    def eval_node(self, node: ast.AST) -> Any:
        """Evaluate literal containers, tracked variables, '+' joins, and simple req reads."""
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.Name):
            return self.env.get(node.id, _UNRESOLVED)
        if isinstance(node, (ast.List, ast.Tuple, ast.Set)):
            out = []
            for elt in node.elts:
                val = self.eval_node(elt)
                if val is not _UNRESOLVED:
                    out.append(val)
            return out
        if isinstance(node, ast.Dict):
            res: dict[Any, Any] = {}
            for k_node, v_node in zip(node.keys, node.values):
                if k_node is None:
                    val = self.eval_node(v_node)
                    if isinstance(val, dict):
                        res.update(val)
                    continue
                k_val = self.eval_node(k_node)
                v_val = self.eval_node(v_node)
                if k_val is not _UNRESOLVED and v_val is not _UNRESOLVED:
                    res[k_val] = v_val
            return res
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
            left = self.eval_node(node.left)
            right = self.eval_node(node.right)
            if isinstance(left, list) and isinstance(right, list):
                return left + right
            if isinstance(left, str) and isinstance(right, str):
                return left + right
        if isinstance(node, ast.Call):
            return self._try_eval_call(node)
        return _UNRESOLVED

    def _try_eval_call(self, call: ast.Call) -> Any:
        """Handle harmless static helpers like dict(...) or open('requirements.txt')."""
        func_name = _call_name(call.func)
        if func_name == "dict" and not call.args:
            return {
                kw.arg: self.eval_node(kw.value)
                for kw in call.keywords
                if kw.arg and self.eval_node(kw.value) is not _UNRESOLVED
            }
        # Static requirements file reading: e.g. read_file("requirements.txt").splitlines()
        if func_name == "splitlines" and isinstance(call.func, ast.Attribute):
            inner = call.func.value
            if isinstance(inner, ast.Call) and _call_name(inner.func) == "read":
                target = inner.func.value if isinstance(inner.func, ast.Attribute) else None
                if isinstance(target, ast.Call) and _call_name(target.func) == "open" and target.args:
                    req_file = self.eval_node(target.args[0])
                    if isinstance(req_file, str):
                        cand = (self.src_dir / req_file).resolve()
                        if cand.is_file() and _is_within_src(cand, self.src_dir):
                            return [
                                ln.split("#", 1)[0].strip()
                                for ln in cand.read_text(encoding="utf-8", errors="replace").splitlines()
                                if ln.split("#", 1)[0].strip()
                            ]
        # Static Path("requirements.txt").read_text(...).splitlines()
        if func_name == "splitlines" and isinstance(call.func, ast.Attribute):
            inner = call.func.value
            if isinstance(inner, ast.Call) and _call_name(inner.func) == "read_text":
                target = inner.func.value if isinstance(inner.func, ast.Attribute) else None
                if isinstance(target, ast.Call) and _call_name(target.func) == "Path" and target.args:
                    req_file = self.eval_node(target.args[0])
                    if isinstance(req_file, str):
                        cand = (self.src_dir / req_file).resolve()
                        if cand.is_file() and _is_within_src(cand, self.src_dir):
                            return [
                                ln.split("#", 1)[0].strip()
                                for ln in cand.read_text(encoding="utf-8", errors="replace").splitlines()
                                if ln.split("#", 1)[0].strip()
                            ]
        # Static open("file").read() and Path("file").read_text()
        if func_name == "read" and isinstance(call.func, ast.Attribute):
            target = call.func.value
            if isinstance(target, ast.Call) and _call_name(target.func) == "open" and target.args:
                f_arg = self.eval_node(target.args[0])
                if isinstance(f_arg, str):
                    cand = (self.src_dir / f_arg).resolve()
                    if cand.is_file() and _is_within_src(cand, self.src_dir):
                        return cand.read_text(encoding="utf-8", errors="replace")
            elif isinstance(target, ast.Name) and isinstance(self.env.get(target.id), str):
                return self.env[target.id]
        if func_name == "read_text" and isinstance(call.func, ast.Attribute):
            target = call.func.value
            if isinstance(target, ast.Call) and _call_name(target.func) == "Path" and target.args:
                f_arg = self.eval_node(target.args[0])
                if isinstance(f_arg, str):
                    cand = (self.src_dir / f_arg).resolve()
                    if cand.is_file() and _is_within_src(cand, self.src_dir):
                        return cand.read_text(encoding="utf-8", errors="replace")
        # Static string .splitlines() / .strip() / os.path.join(...)
        if func_name in ("splitlines", "strip") and isinstance(call.func, ast.Attribute):
            base_val = self.eval_node(call.func.value)
            if isinstance(base_val, str):
                if func_name == "strip":
                    return base_val.strip()
                return [ln.split("#", 1)[0].strip() for ln in base_val.splitlines() if ln.split("#", 1)[0].strip()]
        if (
            func_name == "join"
            and isinstance(call.func, ast.Attribute)
            and isinstance(call.func.value, ast.Attribute)
            and call.func.value.attr == "path"
        ):
            parts = [self.eval_node(a) for a in call.args]
            if parts and all(isinstance(p, str) for p in parts):
                return os.path.join(*parts)
        return _UNRESOLVED

    def _walk_stmts(self, stmts: list[ast.stmt]) -> None:
        """Walk AST statement lists in source order resolving static assignments."""
        for stmt in stmts:
            if isinstance(stmt, ast.Assign):
                val = self.eval_node(stmt.value)
                if val is not _UNRESOLVED:
                    for tgt in stmt.targets:
                        if isinstance(tgt, ast.Name):
                            self.env[tgt.id] = val
            elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value:
                val = self.eval_node(stmt.value)
                if val is not _UNRESOLVED:
                    self.env[stmt.target.id] = val
            elif isinstance(stmt, ast.AugAssign) and isinstance(stmt.op, ast.Add) and isinstance(stmt.target, ast.Name):
                cur = self.env.get(stmt.target.id)
                add_val = self.eval_node(stmt.value)
                if isinstance(cur, list) and isinstance(add_val, list):
                    self.env[stmt.target.id] = cur + add_val
                elif isinstance(cur, str) and isinstance(add_val, str):
                    self.env[stmt.target.id] = cur + add_val
            elif isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call):
                call = stmt.value
                cname = _call_name(call.func)
                if isinstance(call.func, ast.Attribute) and isinstance(call.func.value, ast.Name):
                    var_name = call.func.value.id
                    existing = self.env.get(var_name)
                    if cname == "update" and isinstance(existing, dict):
                        for kw in call.keywords:
                            if kw.arg:
                                val = self.eval_node(kw.value)
                                if val is not _UNRESOLVED:
                                    existing[kw.arg] = val
                    elif cname == "extend" and isinstance(existing, list) and call.args:
                        val = self.eval_node(call.args[0])
                        if isinstance(val, list):
                            existing.extend(val)
                    elif cname == "append" and isinstance(existing, list) and call.args:
                        val = self.eval_node(call.args[0])
                        if val is not _UNRESOLVED:
                            existing.append(val)
            elif isinstance(stmt, ast.With):
                for item in stmt.items:
                    if isinstance(item.optional_vars, ast.Name) and isinstance(item.context_expr, ast.Call):
                        if _call_name(item.context_expr.func) == "open" and item.context_expr.args:
                            f_arg = self.eval_node(item.context_expr.args[0])
                            if isinstance(f_arg, str):
                                cand = (self.src_dir / f_arg).resolve()
                                if cand.is_file() and _is_within_src(cand, self.src_dir):
                                    self.env[item.optional_vars.id] = cand.read_text(encoding="utf-8", errors="replace")
                self._walk_stmts(stmt.body)
            elif isinstance(stmt, ast.If):
                guard = self._eval_static_guard(stmt.test)
                if guard is True:
                    self._walk_stmts(stmt.body)
                elif guard is False:
                    self._walk_stmts(stmt.orelse)
                else:
                    self._walk_stmts(stmt.body)
                    self._walk_stmts(stmt.orelse)
            elif isinstance(stmt, (ast.Try, ast.For, ast.While, ast.FunctionDef)):
                self._walk_stmts(stmt.body)

    def _eval_guard_operand(self, node: ast.AST) -> object:
        if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
            if node.value.id == "os" and node.attr == "name":
                return os.name
            if node.value.id == "sys" and node.attr == "platform":
                return sys.platform
            if node.value.id == "sys" and node.attr == "version_info":
                return self.target_version_info
        if isinstance(node, ast.Subscript) and isinstance(node.value, ast.Attribute):
            if (
                isinstance(node.value.value, ast.Name)
                and node.value.value.id == "sys"
                and node.value.attr == "version_info"
                and isinstance(node.slice, ast.Constant)
                and isinstance(node.slice.value, int)
            ):
                idx = node.slice.value
                if -len(self.target_version_info) <= idx < len(self.target_version_info):
                    return self.target_version_info[idx]
                return _UNRESOLVED
        if isinstance(node, ast.Constant) and isinstance(node.value, (str, int, float, bool)):
            return node.value
        if isinstance(node, (ast.Tuple, ast.List)):
            elts = [self._eval_guard_operand(e) for e in node.elts]
            if all(e is not _UNRESOLVED for e in elts):
                return tuple(elts)
        return _UNRESOLVED

    def _eval_static_guard(self, node: ast.AST) -> bool | None:
        """Evaluate simple os.name / sys.platform / sys.version_info guards."""
        if isinstance(node, ast.UnaryOp) and isinstance(node.op, ast.Not):
            inner = self._eval_static_guard(node.operand)
            return None if inner is None else (not inner)
        if isinstance(node, ast.BoolOp) and isinstance(node.op, (ast.And, ast.Or)):
            vals = [self._eval_static_guard(v) for v in node.values]
            if isinstance(node.op, ast.And):
                if False in vals:
                    return False
                return True if all(v is True for v in vals) else None
            if True in vals:
                return True
            return False if all(v is False for v in vals) else None
        if isinstance(node, ast.Compare) and len(node.ops) == 1 and len(node.comparators) == 1:
            left = self._eval_guard_operand(node.left)
            right = self._eval_guard_operand(node.comparators[0])
            if left is _UNRESOLVED or right is _UNRESOLVED:
                return None
            op = node.ops[0]
            try:
                if isinstance(op, ast.Eq):
                    return bool(left == right)
                if isinstance(op, ast.NotEq):
                    return bool(left != right)
                if isinstance(op, ast.Lt):
                    return bool(left < right)  # type: ignore[operator]
                if isinstance(op, ast.LtE):
                    return bool(left <= right)  # type: ignore[operator]
                if isinstance(op, ast.Gt):
                    return bool(left > right)  # type: ignore[operator]
                if isinstance(op, ast.GtE):
                    return bool(left >= right)  # type: ignore[operator]
            except TypeError:
                return None
        return None

    def collect_assignments(self, tree: ast.AST) -> None:
        """Walk module statements in source order collecting constant/list/dict bindings."""
        if isinstance(tree, ast.Module):
            self._walk_stmts(tree.body)


class _UnresolvedSentinel:
    """Sentinel marking non-static AST expressions."""


_UNRESOLVED = _UnresolvedSentinel()


def _call_name(func: ast.AST) -> str:
    """Extract tail identifier of a function/method AST node."""
    if isinstance(func, ast.Name):
        return func.id
    if isinstance(func, ast.Attribute):
        return func.attr
    return ""


def _has_optional_cython_import(tree: ast.AST) -> bool:
    """Return True when Cython is imported conditionally inside a try/except fallback."""
    for node in ast.walk(tree):
        if isinstance(node, ast.Try):
            for child in ast.walk(node):
                if isinstance(child, ast.Import) and any(
                    a.name.startswith("Cython") for a in child.names
                ):
                    return True
                if (
                    isinstance(child, ast.ImportFrom)
                    and child.module
                    and child.module.startswith("Cython")
                ):
                    return True
    return False


def _inspect_extension_call(node: ast.Call, meta: PackageMetadata) -> None:
    """Inspect Extension(..., libraries=[...]) calls for C -devel hints."""
    for kw in node.keywords:
        if kw.arg == "libraries" and isinstance(kw.value, (ast.List, ast.Tuple)):
            for elt in kw.value.elts:
                if isinstance(elt, ast.Constant) and isinstance(elt.value, str):
                    rpm_dep = C_LIB_RPM_MAP.get(elt.value.strip().lower())
                    if rpm_dep:
                        meta.native_c_deps.add(rpm_dep)


def _scan_setup_native_hints(tree: ast.AST, meta: PackageMetadata) -> None:
    """Detect native C library names from Dict/Assign 'libraries' entries or CFFI/build helpers."""
    for node in ast.walk(tree):
        if isinstance(node, ast.Dict):
            for k_node, v_node in zip(node.keys, node.values):
                if (
                    isinstance(k_node, ast.Constant)
                    and k_node.value == "libraries"
                    and isinstance(v_node, (ast.List, ast.Tuple))
                ):
                    for elt in v_node.elts:
                        if isinstance(elt, ast.Constant) and isinstance(elt.value, str):
                            rpm_dep = C_LIB_RPM_MAP.get(elt.value.strip().lower())
                            if rpm_dep:
                                meta.native_c_deps.add(rpm_dep)
        elif isinstance(node, ast.Constant) and isinstance(node.value, str):
            val_low = node.value.lower()
            for token, rpm_dep in (("libsodium", "libsodium-devel"), ("libgit2", "libgit2-devel")):
                if token in val_low:
                    meta.native_c_deps.add(rpm_dep)


def parse_setup_py(src_dir: Path, meta: PackageMetadata, target_pyver: str | None = None) -> None:
    """Safely extract setup() kwargs and extension hints from setup.py via AST."""
    setup_path = src_dir / "setup.py"
    if not setup_path.is_file():
        return

    try:
        source_text = setup_path.read_text(encoding="utf-8", errors="replace")
        tree = ast.parse(source_text, filename=str(setup_path))
    except SyntaxError as exc:
        meta.diagnostics.append(f"SyntaxError parsing setup.py: {exc}")
        return

    resolver = _SetupAstResolver(src_dir, meta.diagnostics, target_pyver=target_pyver)
    # Run two sweeps so simple forward references in helper blocks resolve
    resolver.collect_assignments(tree)
    resolver.collect_assignments(tree)
    _scan_setup_native_hints(tree, meta)
    optional_cython = _has_optional_cython_import(tree)

    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            cname = _call_name(node.func)
            if cname == "cythonize" and not optional_cython:
                meta.use_cython = True
                meta.is_pure_python = False
            elif cname == "Extension":
                meta.is_pure_python = False
                _inspect_extension_call(node, meta)
            elif cname == "RustExtension":
                meta.use_rust = True
                meta.is_pure_python = False

            if cname != "setup":
                continue

            kwargs: dict[str, Any] = {}
            for kw in node.keywords:
                if kw.arg:
                    val = resolver.eval_node(kw.value)
                    kwargs[kw.arg] = (kw.value, val)
                else:
                    # Handle setup(**kwargs)
                    starred = resolver.eval_node(kw.value)
                    if isinstance(starred, dict):
                        for sk, sv in starred.items():
                            kwargs[str(sk)] = (kw.value, sv)

            for scalar_key, attr_name in (
                ("name", "name"),
                ("version", "version"),
                ("description", "summary"),
                ("license", "license"),
                ("url", "url"),
                ("python_requires", "requires_python"),
            ):
                if scalar_key in kwargs and not getattr(meta, attr_name):
                    _, val = kwargs[scalar_key]
                    if isinstance(val, str):
                        setattr(meta, attr_name, val.strip())

            for req_key, target_list in (
                ("install_requires", meta.runtime_requires),
                ("setup_requires", meta.setup_requires),
            ):
                if req_key in kwargs:
                    raw_node, val = kwargs[req_key]
                    if isinstance(val, list):
                        target_list.extend(str(x) for x in val if isinstance(x, str))
                    elif val is _UNRESOLVED:
                        meta.diagnostics.append(
                            f"setup.py '{req_key}' uses dynamic expression ({ast.dump(raw_node)[:80]}); "
                            "declare static extra_br if needed."
                        )

            if "tests_require" in kwargs:
                _, val = kwargs["tests_require"]
                if isinstance(val, list):
                    meta.extras_requires.setdefault("test", []).extend(
                        str(x) for x in val if isinstance(x, str)
                    )

            if "extras_require" in kwargs:
                raw_node, val = kwargs["extras_require"]
                if isinstance(val, dict):
                    for ek, ev in val.items():
                        if isinstance(ev, list):
                            meta.extras_requires.setdefault(str(ek).lower(), []).extend(
                                str(x) for x in ev if isinstance(x, str)
                            )
                elif val is _UNRESOLVED:
                    meta.diagnostics.append("setup.py 'extras_require' could not be statically resolved.")

            if "cffi_modules" in kwargs:
                meta.use_cffi = True
                meta.is_pure_python = False
            if "ext_modules" in kwargs:
                # Note: markupsafe guards ext_modules conditionally; Presence still warrants arch build
                meta.is_pure_python = False
            if "rust_extensions" in kwargs:
                meta.use_rust = True
                meta.is_pure_python = False
            if "use_scm_version" in kwargs:
                _, val = kwargs["use_scm_version"]
                if val:
                    meta.setup_requires.append("setuptools-scm")
            if "entry_points" in kwargs:
                _, val = kwargs["entry_points"]
                if isinstance(val, dict):
                    for ep in val.get("console_scripts", []):
                        if isinstance(ep, str) and "=" in ep:
                            meta.console_scripts.append(ep.split("=", 1)[0].strip())
                elif isinstance(val, str) and val.strip():
                    ep_parser = configparser.ConfigParser(interpolation=None)
                    try:
                        ep_parser.read_string(val)
                        if ep_parser.has_section("console_scripts"):
                            meta.console_scripts.extend(k.strip() for k, _ in ep_parser.items("console_scripts"))
                    except configparser.Error:
                        pass


def parse_cargo_hints(src_dir: Path, meta: PackageMetadata) -> None:
    """Inspect Cargo.toml for native C library crate dependencies (e.g. openssl-sys)."""
    cargo_path = src_dir / "Cargo.toml"
    if not cargo_path.is_file():
        return
    meta.use_rust = True
    meta.is_pure_python = False
    try:
        data = tomllib.loads(cargo_path.read_text(encoding="utf-8"))
    except Exception:
        return
    deps = set()
    for sec in ("dependencies", "build-dependencies"):
        tbl = data.get(sec, {})
        if isinstance(tbl, dict):
            deps.update(tbl.keys())
    ws = data.get("workspace", {}).get("dependencies", {})
    if isinstance(ws, dict):
        deps.update(ws.keys())
    for dep_name in deps:
        if dep_name in C_LIB_RPM_MAP:
            meta.native_c_deps.add(C_LIB_RPM_MAP[dep_name])


def extract_metadata(src_dir: Path, target_pyver: str | None = None) -> PackageMetadata:
    """Read and merge pyproject.toml, setup.cfg, setup.py, and Cargo.toml."""
    meta = PackageMetadata()
    parse_pyproject_toml(src_dir, meta)
    parse_setup_cfg(src_dir, meta)
    parse_setup_py(src_dir, meta, target_pyver=target_pyver)
    parse_cargo_hints(src_dir, meta)

    # Implicit PEP 517 setuptools fallback for legacy setup.py/setup.cfg packages without pyproject.toml
    if not (src_dir / "pyproject.toml").is_file() and (
        (src_dir / "setup.py").is_file() or (src_dir / "setup.cfg").is_file()
    ):
        meta.build_requires.append("setuptools")

    # Deduplicate console scripts and detect implicit build flags from collected reqs
    meta.console_scripts = sorted(set(meta.console_scripts))
    all_build = [normalize_dist_name(r.split("[")[0].split(";")[0].split(">")[0].split("<")[0].split("=")[0].split("!")[0].split("~")[0].strip()) for r in meta.build_requires + meta.setup_requires if r.strip()]
    if "cython" in all_build:
        meta.use_cython = True
        meta.is_pure_python = False
    if "cffi" in all_build:
        meta.use_cffi = True
        meta.is_pure_python = False
    if "setuptools-rust" in all_build or "maturin" in all_build:
        meta.use_rust = True
        meta.is_pure_python = False
    if meta.use_rust:
        meta.native_c_deps.update({"rust", "cargo"})
    if meta.use_cffi:
        meta.native_c_deps.add("libffi-devel")
    if not meta.is_pure_python:
        meta.native_c_deps.add("gcc")

    return meta


def check_requires_python(requires_python: str, pyver: str) -> tuple[bool, str]:
    """Validate target pyver against upstream requires-python specifier."""
    if not requires_python.strip():
        return True, ""
    spec = SpecifierSet(requires_python)
    target = Version(f"{pyver}.0")
    if not spec.contains(target, prereleases=True):
        return False, f"Target Python {pyver} violates upstream requires-python '{requires_python}'"
    return True, ""


def _pythondistdeps_supports_pep503() -> bool:
    """Probe whether host /usr/lib/rpm/pythondistdeps.py supports '-n pep503'."""
    if not os.access(PYTHONDISTDEPS_BIN, os.X_OK):
        return False
    try:
        proc = subprocess.run(
            [PYTHONDISTDEPS_BIN, "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        return "--normalized-names-format" in (proc.stdout + proc.stderr)
    except OSError:
        return False


def _bump_rpm_upper(ver_str: str) -> str:
    """Compute exclusive upper bound for PEP 440 ~= compatible release operator."""
    parts: list[int] = []
    for p in ver_str.split("."):
        m = re.match(r"^(\d+)", p)
        if not m:
            break
        parts.append(int(m.group(1)))
    if len(parts) <= 1:
        return str((parts[0] + 1) if parts else 1)
    parts = parts[:-1]
    parts[-1] += 1
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return ".".join(str(p) for p in parts)


def _format_rpm_dep_fallback(req: Requirement, pyver: str) -> str:
    """Pure-Python EL8 fallback translating PEP 440 SpecifierSet to RPM boolean deps."""
    dist_tok = f"python{pyver}dist({normalize_dist_name(req.name)})"
    specs = list(req.specifier)
    if not specs:
        return dist_tok

    clauses: list[str] = []
    for sp in specs:
        op, ver = sp.operator, sp.version
        if op == "==":
            if ver.endswith(".*"):
                base = ver[:-2]
                clauses.append(f"({dist_tok} >= {base} with {dist_tok} < {_bump_rpm_upper(base + '.0')})")
            else:
                clauses.append(f"{dist_tok} = {ver}")
        elif op == "!=":
            if ver.endswith(".*"):
                base = ver[:-2]
                clauses.append(f"({dist_tok} < {base} or {dist_tok} >= {_bump_rpm_upper(base + '.0')})")
            else:
                clauses.append(f"({dist_tok} < {ver} or {dist_tok} > {ver})")
        elif op == "~=":
            clauses.append(f"({dist_tok} >= {ver} with {dist_tok} < {_bump_rpm_upper(ver)})")
        elif op in (">=", "<=", ">", "<"):
            clauses.append(f"{dist_tok} {op} {ver}")
        elif op == "===":
            clauses.append(f"{dist_tok} = {ver}")

    if not clauses:
        return dist_tok
    if len(clauses) == 1:
        return clauses[0]
    return f"({' with '.join(clauses)})"


def format_rpm_dist_deps(reqs: list[Requirement], pyver: str) -> list[str]:
    """Convert filtered Requirements into EL8+ RPM pythonX.Ydist(...) strings."""
    if not reqs:
        return []

    if _pythondistdeps_supports_pep503():
        with tempfile.TemporaryDirectory(prefix="pkg-pydeps-") as tmp:
            dist_info = Path(tmp) / "usr" / "lib" / f"python{pyver}" / "site-packages" / "pkgpydeps-1.0.dist-info"
            dist_info.mkdir(parents=True, exist_ok=True)
            meta_file = dist_info / "METADATA"
            lines = [
                "Metadata-Version: 2.1",
                "Name: pkgpydeps",
                "Version: 1.0",
            ]
            for req in reqs:
                lines.append(f"Requires-Dist: {_strip_marker(req)}")
            meta_file.write_text("\n".join(lines) + "\n", encoding="utf-8")

            proc = subprocess.run(
                [PYTHONDISTDEPS_BIN, "--requires", "--normalized-names-format", "pep503"],
                input=f"{meta_file}\n",
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode == 0:
                out = [
                    ln.strip()
                    for ln in proc.stdout.splitlines()
                    if ln.strip() and not ln.strip().startswith("python(abi)")
                ]
                return sorted(set(out))

    # Fallback path for older EL8 pythondistdeps.py builds
    return sorted({_format_rpm_dep_fallback(req, pyver) for req in reqs})


def resolve_selected_deps(
    meta: PackageMetadata,
    pyver: str,
    extras: tuple[str, ...],
    isolated_build: bool,
    skip_runtime: bool,
) -> tuple[list[Requirement], list[str]]:
    """Collect and evaluate build, setup, runtime, and extra requirements."""
    raw: list[str] = []
    if not isolated_build:
        raw.extend(meta.build_requires)
        raw.extend(meta.setup_requires)
    if not skip_runtime:
        raw.extend(meta.runtime_requires)

    # Include selected optional-dependencies and PEP 735 dependency-groups
    matched_extras: list[str] = []
    for ext in extras:
        ext_low = ext.strip().lower()
        for cand in EXTRA_ALIASES.get(ext_low, (ext_low,)):
            if cand in meta.extras_requires:
                raw.extend(meta.extras_requires[cand])
                matched_extras.append(cand)
            if cand in meta.dependency_groups:
                raw.extend(meta.dependency_groups[cand])
                matched_extras.append(cand)

    filtered = filter_requirements(
        raw,
        pyver=pyver,
        selected_extras=tuple(matched_extras),
        self_name=meta.name,
    )
    return filtered, meta.diagnostics


def check_installed_for_python(
    reqs: list[Requirement],
    python_bin: str,
) -> tuple[list[str], list[str]]:
    """Verify required distributions against installed target Python environment (EL8 check)."""
    if not reqs:
        return [], []

    probe_code = (
        "import importlib.metadata as m, json, re\n"
        "out = {}\n"
        "for d in m.distributions():\n"
        "    name = re.sub(r'[-_.]+', '-', (d.metadata.get('Name') or '')).lower()\n"
        "    if name:\n"
        "        out[name] = d.version\n"
        "print(json.dumps(out))\n"
    )
    proc = subprocess.run(
        [python_bin, "-s", "-c", probe_code],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return [f"Unable to execute '{python_bin}' to check installed packages: {proc.stderr.strip()}"], []

    installed: dict[str, str] = json.loads(proc.stdout)
    missing: list[str] = []
    satisfied: list[str] = []
    for req in reqs:
        norm = normalize_dist_name(req.name)
        if norm not in installed:
            missing.append(f"{norm}{req.specifier or ''} (not installed in {python_bin})")
            continue
        inst_ver = installed[norm]
        try:
            if req.specifier and not req.specifier.contains(inst_ver, prereleases=True):
                missing.append(f"{norm}{req.specifier} (found {inst_ver}, incompatible)")
                continue
        except Exception:
            pass
        satisfied.append(f"{norm}=={inst_ver}")

    return missing, satisfied


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Analyze Python source metadata and emit/check EL8+ RPM dependencies."
    )
    parser.add_argument(
        "--src-dir",
        default=".",
        help="Path to unpacked Python source directory (default: current directory)",
    )
    parser.add_argument(
        "--pyver",
        default="3.13",
        help="Target Python major.minor version (e.g. 3.13, 3.14, 3.15)",
    )
    parser.add_argument(
        "--mode",
        choices=("rpm-br", "check-installed", "spec-preview"),
        required=True,
        help="Execution mode",
    )
    parser.add_argument(
        "--python-bin",
        default="",
        help="Python binary path used by --mode check-installed (default: python<pyver>)",
    )
    parser.add_argument(
        "--extras",
        default="",
        help="Comma-separated extras/dependency-groups to include (e.g. test,docs)",
    )
    parser.add_argument(
        "--isolated-build",
        action="store_true",
        help="Omit [build-system].requires from build checks (for ephemeral PEP 517 backends)",
    )
    parser.add_argument(
        "--skip-runtime",
        action="store_true",
        help="Omit runtime [project].dependencies (for bundled /opt/<app> builds)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit JSON output in --mode spec-preview",
    )
    args = parser.parse_args()

    pyver_match = re.fullmatch(r"3\.(\d+)", args.pyver)
    if not pyver_match or int(pyver_match.group(1)) < 13:
        print(
            f"ERROR: Target --pyver '{args.pyver}' is unsupported; Python 3.13+ is required.",
            file=sys.stderr,
        )
        return 2

    src_dir = Path(args.src_dir)
    if not src_dir.is_dir():
        print(f"ERROR: Source directory '{src_dir}' does not exist.", file=sys.stderr)
        return 2

    extras = tuple(x.strip() for x in args.extras.split(",") if x.strip())
    meta = extract_metadata(src_dir, target_pyver=args.pyver)

    ok_py, py_err = check_requires_python(meta.requires_python, args.pyver)
    if not ok_py:
        print(f"ERROR: {py_err}", file=sys.stderr)
        return 1

    reqs, diagnostics = resolve_selected_deps(
        meta,
        pyver=args.pyver,
        extras=extras,
        isolated_build=args.isolated_build,
        skip_runtime=args.skip_runtime,
    )

    for msg in diagnostics:
        print(f"NOTICE: {msg}", file=sys.stderr)

    if args.mode == "rpm-br":
        for line in format_rpm_dist_deps(reqs, args.pyver):
            print(line)
        return 0

    if args.mode == "check-installed":
        py_bin = args.python_bin or f"python{args.pyver}"
        missing, _ = check_installed_for_python(reqs, py_bin)
        if missing:
            print(
                f"ERROR: Missing required Python dependencies for {py_bin} (RPM BuildRequires show-stopper):",
                file=sys.stderr,
            )
            for item in missing:
                print(f"  - {item}", file=sys.stderr)
            return 1
        return 0

    # spec-preview mode
    all_build = filter_requirements(
        meta.build_requires + meta.setup_requires, pyver=args.pyver, self_name=meta.name
    )
    all_runtime = filter_requirements(
        meta.runtime_requires, pyver=args.pyver, self_name=meta.name
    )
    all_test = filter_requirements(
        meta.extras_requires.get("test", [])
        + meta.extras_requires.get("tests", [])
        + meta.dependency_groups.get("test", [])
        + meta.dependency_groups.get("tests", []),
        pyver=args.pyver,
        selected_extras=("test",),
        self_name=meta.name,
    )
    payload = {
        "name": meta.name,
        "version": meta.version,
        "summary": meta.summary,
        "license": meta.license,
        "url": meta.url,
        "requires_python": meta.requires_python,
        "build_backend": meta.build_backend,
        "is_pure_python": 1 if meta.is_pure_python else 0,
        "use_cffi": 1 if meta.use_cffi else 0,
        "use_cython": 1 if meta.use_cython else 0,
        "use_rust": 1 if meta.use_rust else 0,
        "allow_isolated_build_recommended": 0
        if meta.build_backend.startswith("setuptools")
        else 1,
        "native_buildrequires": sorted(meta.native_c_deps),
        "rpm_buildrequires_build": format_rpm_dist_deps(all_build, args.pyver),
        "rpm_buildrequires_runtime": format_rpm_dist_deps(all_runtime, args.pyver),
        "rpm_buildrequires_test": format_rpm_dist_deps(all_test, args.pyver),
        "console_scripts": meta.console_scripts,
        "diagnostics": diagnostics,
    }
    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        print(f"Package:        {payload['name']} {payload['version']}")
        print(f"Backend:        {payload['build_backend']}")
        print(f"Pure Python:    {payload['is_pure_python']}")
        print(f"Flags:          cffi={payload['use_cffi']} cython={payload['use_cython']} rust={payload['use_rust']} isolated_rec={payload['allow_isolated_build_recommended']}")
        print(f"Native BR:      {' '.join(payload['native_buildrequires']) or '(none)'}")
        print(f"Build BR:       {', '.join(payload['rpm_buildrequires_build']) or '(none)'}")
        print(f"Runtime BR/Req: {', '.join(payload['rpm_buildrequires_runtime']) or '(none)'}")
        print(f"Test BR:        {', '.join(payload['rpm_buildrequires_test']) or '(none)'}")
        print(f"Scripts:        {', '.join(payload['console_scripts']) or '(none)'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
