#!/usr/bin/python3.13
# ==============================================================================
# Script:      /usr/src/packages/TEMPLATE/SOURCES/control/build_integrity_checks.py
# Purpose:     Read-only fleet integrity auditor for /opt/lib builds, RPM specs,
#              rebuild-stack.sh dependency ordering (DAG), and TEMPLATE health.
#
# Scopes (--scope):
#   live      Installed /opt/lib ELFs (DT_RUNPATH, RPATH, TLS mix, OS leaks),
#             .la/.pc metadata, /usr/local/bin symlinks, ld.so.conf.d,
#             stale /etc/rpm/includes refs, and SRPM-grouped orphan RPMs.
#   specs     All SPECS/*.spec (rpmspec -P + rhel=8, EL8+ syntax, regex
#             escaping, unescaped % comments, hardcoded TEMPLATE paths,
#             crypto strip gating, unsafe symlinks, dual-mode Source/Patch,
#             --enable-new-dtags, Python <3.13, ad-hoc sed shebangs, and
#             unconverted legacy specs).
#   dag       rebuild-stack.sh step integrity (incl. expanded dual-mode php-*),
#             unscheduled specs, duplicates, BuildRequires topological
#             ordering, and dependency cycle checks.
#   template  TEMPLATE script bash -n / Python 3.13 ast.parse, zero obsolete
#             helper copies in TOPDIR/SOURCES, /etc/rpm/macros.cs-template
#             parity, and Markdown relative link checks.
#   module    Focused post-build quality audit for a single module (--module NAME):
#             matching spec checks, installed SRPM/RPM inventory (flags stale
#             duplicate .xg versions), DT_RPATH/DT_RUNPATH/TLS/OS-leak audit
#             across ALL RPM-owned ELFs (both /opt/lib and /usr), duplicate RPATH
#             entries, .la/.pc/static-lib hygiene, and Python 3.13 import smoke.
#   all       Run live, specs, dag, and template scopes (default).
#
# Usage:
#   build_integrity_checks.py [--module NAME]
#                             [--scope all|live|specs|dag|template|module]
#                             [--format text|json|markdown]
#                             [--fail-on critical|high|medium|low|none]
#                             [--allowlist path] [--no-allowlist]
#                             [--only-pkg substring] [--workers N]
# ==============================================================================

from __future__ import annotations

import sys

if sys.version_info < (3, 13):
    sys.exit(
        f"ERROR: build_integrity_checks.py requires Python 3.13+, got {sys.version.split()[0]}."
    )

import argparse
import ast
import concurrent.futures
import fnmatch
import json
import os
import re
import shutil
import subprocess
import threading
from collections import deque
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Iterable

SEVERITY_RANK = {"INFO": 0, "LOW": 1, "MEDIUM": 2, "HIGH": 3, "CRITICAL": 4}

FORBIDDEN_OS_SHADOWS = {
    "python",
    "python3",
    "pip",
    "pip3",
    "perl",
    "php",
    "curl",
    "openssl",
}

FORMAT_UNSAFE_SYMLINK_SPECS = {
    "lmdb-xg.spec",
    "lmdb-cs-xg.spec",
    "libldb-xg.spec",
    "curl-xg.spec",
    "curl-cs-xg.spec",
    "cyrus-sasl-cs-xg.spec",
    "mariadb-connector-c-cs-xg.spec",
    "liboauth2-xg.spec",
    "openssl-cs-xg.spec",
}

CORE_ISO_STEMS = (
    "libssl",
    "libcrypto",
    "libldap",
    "liblber",
    "libcurl",
    "libpq",
    "libmariadb",
    "libsqlite3",
    "libkrb5",
    "libk5crypto",
    "libgssapi_krb5",
    "libsasl2",
    "libssh2",
    "libxml2",
    "libxslt",
    "libz",
    "libzstd",
    "libexpat",
    "libpcre2-8",
    "libnghttp2",
    "libnghttp3",
    "libngtcp2",
    "libbrotlidec",
    "libbrotlienc",
    "libsnappy",
    "liblz4",
    "liblmdb",
    "libtalloc",
    "libtevent",
    "libtdb",
    "libldb",
    "libjansson",
    "libcjose",
    "libjwt",
    "liboauth2",
    "libgnutls",
)

AWSLC_PC_SHADOWS = {"openssl.pc", "libcrypto.pc", "libssl.pc"}

SHARED_HELPERS = (
    "pkg-common.inc",
    "iso-common.inc",
    "crypto-common.inc",
    "php-common.inc",
    "perl-common.inc",
    "python-common.inc",
    "macros-cs.inc",
    "go-toolchain.inc",
    "rust-toolchain.inc",
    "pkg-deb.sh",
    "pkg-verify.sh",
    "pkg-apxs.sh",
    "pkg-isostrip.sh",
    "pkg-checkiso.sh",
    "pkg-pybuild.sh",
    "pkg-pydeps.py",
    "pkg-pymatrix.sh",
    "pkg-pyverify.sh",
    "zig-musl.sh",
    "pkg-make.sh",
    "pkg-lint.sh",
    "pkg-fetch-src.sh",
)

TEMPLATE_INCLUDES = (
    "iso-common.inc",
    "php-common.inc",
    "perl-common.inc",
    "python-common.inc",
    "go-toolchain.inc",
    "rust-toolchain.inc",
    "pkg-common.inc",
)

IGNORE_DIRS_IN_OPTLIB = {"private", "opcache", "session", "wsdlcache", "tmp"}


@dataclass(frozen=True)
class Finding:
    scope: str
    rule: str
    severity: str
    target: str
    message: str
    allowlisted: bool = False
    allow_reason: str = ""


@dataclass(frozen=True)
class AllowRule:
    rule: str
    target_glob: str
    reason: str
    message_glob: str = ""


_NEEDED_CACHE: dict[str, tuple[str, ...]] = {}
_NEEDED_CACHE_LOCK = threading.Lock()
_NEEDED_RE = re.compile(r"\(NEEDED\)\s+Shared library:\s+\[([^\]]+)\]")


def _get_needed_cached(elf_path: str) -> tuple[str, ...]:
    with _NEEDED_CACHE_LOCK:
        cached = _NEEDED_CACHE.get(elf_path)
    if cached is not None:
        return cached
    r = run_cmd(["readelf", "-d", elf_path], timeout=10)
    vals = tuple(_NEEDED_RE.findall(r.stdout)) if r.returncode == 0 else ()
    with _NEEDED_CACHE_LOCK:
        _NEEDED_CACHE[elf_path] = vals
    return vals


def _trace_transitive_via(
    root_needed: list[str], target_lib: str, ldd_map: dict[str, str]
) -> list[str]:
    """Return shortest DT_NEEDED chain from a direct dependency to target_lib's immediate parent."""
    q: deque[list[str]] = deque()
    visited: set[str] = set()
    for dep in root_needed:
        if dep == target_lib:
            return []
        if dep not in visited:
            visited.add(dep)
            q.append([dep])
    while q:
        chain = q.popleft()
        cur = chain[-1]
        cur_path = ldd_map.get(cur)
        if not cur_path or not cur_path.startswith("/"):
            continue
        for nxt in _get_needed_cached(cur_path):
            if nxt == target_lib:
                return chain
            if nxt not in visited:
                visited.add(nxt)
                q.append(chain + [nxt])
    return []


def run_cmd(cmd: list[str], timeout: int = 30) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    return subprocess.run(
        cmd, capture_output=True, text=True, env=env, check=False, timeout=timeout
    )


def load_allowlist(path: Path | None) -> list[AllowRule]:
    if not path or not path.is_file():
        return []
    data = json.loads(path.read_text(encoding="utf-8"))
    rules: list[AllowRule] = []
    for item in data.get("allow", []):
        rules.append(
            AllowRule(
                rule=str(item["rule"]),
                target_glob=str(item["target"]),
                reason=str(item.get("reason", "allowlisted")),
                message_glob=str(item.get("message", "")),
            )
        )
    return rules


def apply_allowlist(findings: list[Finding], rules: list[AllowRule]) -> list[Finding]:
    out: list[Finding] = []
    for f in findings:
        matched = next(
            (
                r
                for r in rules
                if fnmatch.fnmatch(f.rule, r.rule)
                and fnmatch.fnmatch(f.target, r.target_glob)
                and (not r.message_glob or fnmatch.fnmatch(f.message, r.message_glob))
            ),
            None,
        )
        if matched:
            out.append(
                Finding(
                    scope=f.scope,
                    rule=f.rule,
                    severity=f.severity,
                    target=f.target,
                    message=f.message,
                    allowlisted=True,
                    allow_reason=matched.reason,
                )
            )
        else:
            out.append(f)
    return out


# ------------------------------------------------------------------------------
# Scope 1: TEMPLATE Self-Check
# ------------------------------------------------------------------------------
def audit_template(tpl_root: Path, topdir: Path) -> list[Finding]:
    findings: list[Finding] = []
    src_dir = tpl_root / "SOURCES"
    if not src_dir.is_dir():
        return [Finding("template", "TPL-MISSING", "CRITICAL", str(src_dir), "TEMPLATE/SOURCES missing")]

    # 1. Shell script syntax and executable mode
    sh_files = sorted(src_dir.glob("*.sh")) + sorted((src_dir / "bootstrap").glob("*.sh"))
    for sh in sh_files:
        r = run_cmd(["bash", "-n", str(sh)])
        if r.returncode != 0:
            findings.append(
                Finding("template", "TPL-BASH-SYNTAX", "CRITICAL", str(sh), r.stderr.strip() or "bash -n failed")
            )
        if not os.access(sh, os.X_OK):
            findings.append(
                Finding("template", "TPL-NOT-EXEC", "LOW", str(sh), "Script is not executable (+x)")
            )

    # 2. Python 3.13 syntax
    py_files = sorted(src_dir.glob("*.py")) + sorted((src_dir / "control").glob("*.py"))
    for py in py_files:
        try:
            ast.parse(py.read_text(encoding="utf-8"), filename=str(py))
        except SyntaxError as exc:
            findings.append(
                Finding("template", "TPL-PY-SYNTAX", "CRITICAL", str(py), f"SyntaxError: {exc}")
            )
    for js in sorted((src_dir / "control").glob("*.json")):
        try:
            json.loads(js.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            findings.append(
                Finding("template", "TPL-JSON-SYNTAX", "HIGH", str(js), f"Invalid JSON: {exc}")
            )

    # 3. Obsolete helper copies in TOPDIR/SOURCES
    live_src = topdir / "SOURCES"
    if live_src.is_dir():
        for name in SHARED_HELPERS:
            live = live_src / name
            if live.exists() or live.is_symlink():
                findings.append(
                    Finding(
                        "template",
                        "TPL-OBSOLETE-COPY",
                        "HIGH",
                        str(live),
                        "Obsolete template copy present; helpers must load only from TEMPLATE/SOURCES",
                    )
                )

    # 4. /etc/rpm/macros.cs-template parity
    boot_src = src_dir / "bootstrap" / "macros.cs-template"
    boot_dst = Path("/etc/rpm/macros.cs-template")
    if not boot_dst.is_file():
        findings.append(
            Finding(
                "template",
                "TPL-BOOTSTRAP-MISSING",
                "HIGH",
                str(boot_dst),
                "Missing host prerequisite; run TEMPLATE/SOURCES/bootstrap/install.sh",
            )
        )
    elif boot_src.is_file() and boot_src.read_bytes() != boot_dst.read_bytes():
        findings.append(
            Finding(
                "template",
                "TPL-BOOTSTRAP-DRIFT",
                "MEDIUM",
                str(boot_dst),
                f"Installed file differs from {boot_src}",
            )
        )

    # 5. Relative markdown links in TEMPLATE/*.md
    for doc in sorted(tpl_root.glob("*.md")):
        txt = doc.read_text(encoding="utf-8", errors="replace")
        for m in re.finditer(r"\]\((\./[^)#]+)(#[^)]*)?\)", txt):
            rel = m.group(1)
            if not (tpl_root / rel).exists():
                findings.append(
                    Finding(
                        "template",
                        "TPL-DOC-LINK",
                        "MEDIUM",
                        str(doc),
                        f"Broken relative link '{rel}'",
                    )
                )

    return findings


# ------------------------------------------------------------------------------
# Scope 2: Live /opt/lib, /usr/local/bin, /etc/ld.so.conf.d, /etc/rpm, Drift
# ------------------------------------------------------------------------------
def _collect_optlib_sonames(optlib: Path) -> tuple[dict[str, set[str]], dict[str, Path]]:
    stem_to_sonames: dict[str, set[str]] = {}
    soname_to_path: dict[str, Path] = {}
    if not optlib.is_dir():
        return stem_to_sonames, soname_to_path
    for pkg_dir in sorted(optlib.iterdir()):
        if not pkg_dir.is_dir():
            continue
        for sub in ("lib64", "lib"):
            sd = pkg_dir / sub
            if not sd.is_dir():
                continue
            for p in sd.iterdir():
                if not p.is_file() or p.is_symlink() or ".so" not in p.name:
                    continue
                stem = p.name.split(".so", 1)[0]
                stem_to_sonames.setdefault(stem, set()).add(p.name)
                soname_to_path.setdefault(p.name, p)
    return stem_to_sonames, soname_to_path


_BASE_RUNTIME_RE = re.compile(
    r"^(?:libc|ld-linux[^.]*|libm|libpthread|libdl|librt|libgcc_s|libstdc\+\+)\.so"
)


def _inspect_live_elf(
    elf: Path,
    optlib_str: str,
    watched_stems: set[str],
    allowed_rpath_prefixes: tuple[str, ...],
    check_rpath_dups: bool = False,
    deps_sink: list[dict[str, object]] | None = None,
    deps_lock: threading.Lock | None = None,
) -> list[Finding]:
    out: list[Finding] = []
    r = run_cmd(["readelf", "-d", str(elf)], timeout=15)
    if r.returncode != 0 or "(NEEDED)" not in r.stdout and "PATH)" not in r.stdout:
        return out

    runpaths: list[str] = []
    rpaths: list[str] = []
    needed: list[str] = []
    for ln in r.stdout.splitlines():
        m = re.search(r"\((RUNPATH|RPATH|NEEDED)\).*\[([^\]]*)\]", ln)
        if not m:
            continue
        tag, val = m.group(1), m.group(2)
        if tag == "RUNPATH":
            runpaths.append(val)
        elif tag == "RPATH":
            rpaths.append(val)
        elif tag == "NEEDED":
            needed.append(val)

    s_elf = str(elf)
    if runpaths:
        out.append(
            Finding(
                "live",
                "LIVE-RUNPATH",
                "HIGH",
                s_elf,
                f"Uses DT_RUNPATH instead of DT_RPATH: {':'.join(runpaths)}",
            )
        )

    for raw_rp in rpaths + runpaths:
        if "::" in f":{raw_rp}:":
            # allow single trailing empty segment check cleanly
            segs = raw_rp.split(":")
            if any(seg == "" for seg in segs):
                out.append(
                    Finding(
                        "live",
                        "LIVE-RPATH-EMPTY",
                        "HIGH",
                        s_elf,
                        f"Empty RPATH/RUNPATH segment in [{raw_rp}]",
                    )
                )
        for seg in raw_rp.split(":"):
            if not seg:
                continue
            if "/../" in seg or seg.endswith("/..") or seg == "..":
                out.append(
                    Finding(
                        "live",
                        "LIVE-RPATH-TRAVERSAL",
                        "CRITICAL",
                        s_elf,
                        f"'..' traversal in RPATH/RUNPATH segment '{seg}'",
                    )
                )
            elif not (
                seg.startswith(optlib_str + "/")
                or seg == "$ORIGIN"
                or seg.startswith("$ORIGIN/")
                or any(seg == ap or seg.startswith(ap + "/") for ap in allowed_rpath_prefixes)
            ):
                out.append(
                    Finding(
                        "live",
                        "LIVE-RPATH-OUTSIDE",
                        "MEDIUM",
                        s_elf,
                        f"RPATH/RUNPATH segment outside {optlib_str}/ (or $JAVA_HOME/$ORACLE_HOME): '{seg}'",
                    )
                )
        if check_rpath_dups:
            seen_segs: set[str] = set()
            dup_segs: list[str] = []
            for seg in raw_rp.split(":"):
                if not seg:
                    continue
                if seg in seen_segs and seg not in dup_segs:
                    dup_segs.append(seg)
                seen_segs.add(seg)
            if dup_segs:
                out.append(
                    Finding(
                        "module",
                        "MOD-RPATH-DUPLICATE",
                        "LOW",
                        s_elf,
                        f"Duplicate RPATH/RUNPATH segment(s): {', '.join(dup_segs)}",
                    )
                )

    # Mixed OpenSSL/AWS-LC/openssl-cs ABI inside the same ELF
    tls_families: set[str] = set()
    for n in needed:
        if re.match(r"lib(ssl|crypto)-awslc\.so", n):
            tls_families.add("aws-lc")
        elif re.match(r"lib(ssl|crypto)41\.so", n):
            tls_families.add("openssl-cs-41")
        elif re.match(r"lib(ssl|crypto)\.so\.", n):
            tls_families.add("os-openssl")
    if len(tls_families) > 1:
        out.append(
            Finding(
                "live",
                "LIVE-TLS-MIX",
                "CRITICAL",
                s_elf,
                f"Mixed OpenSSL-ABI families in DT_NEEDED: {', '.join(sorted(tls_families))}",
            )
        )

    # Fast ldd check for unresolved libs and OS leaks of isolated stems
    ldd_r = run_cmd(["ldd", s_elf], timeout=15)
    ldd_map: dict[str, str] = {}
    if ldd_r.returncode == 0:
        os_leaks: list[tuple[str, str]] = []
        for ln in ldd_r.stdout.splitlines():
            s = ln.strip()
            if "=> not found" in s:
                out.append(
                    Finding("live", "LIVE-NOT-FOUND", "CRITICAL", s_elf, f"Unresolved lib: {s}")
                )
                continue
            if "=> " not in s:
                continue
            lib_name = s.split()[0]
            resolved = s.split("=> ", 1)[1].split()[0]
            ldd_map[lib_name] = resolved
            if resolved.startswith(optlib_str + "/"):
                continue
            stem = lib_name.split(".so", 1)[0]
            if stem in watched_stems and not stem.endswith("-awslc"):
                os_leaks.append((lib_name, resolved))
        for lib_name, resolved in os_leaks:
            if lib_name in needed:
                attr = "direct DT_NEEDED"
            else:
                chain = _trace_transitive_via(needed, lib_name, ldd_map)
                attr = f"transitive via {' -> '.join(chain)}" if chain else "transitive"
            out.append(
                Finding(
                    "live",
                    "LIVE-OS-LEAK",
                    "HIGH",
                    s_elf,
                    f"Resolved '{lib_name}' to OS path '{resolved}' instead of {optlib_str}/ ({attr})",
                )
            )

    if deps_sink is not None:
        ext_needed = [n for n in needed if not _BASE_RUNTIME_RE.match(n)]
        if ext_needed:
            rec: dict[str, object] = {
                "elf": s_elf,
                "needed": [f"{n} => {ldd_map.get(n, '?')}" for n in ext_needed],
                "rpath": rpaths,
                "runpath": runpaths,
            }
            if deps_lock is not None:
                with deps_lock:
                    deps_sink.append(rec)
            else:
                deps_sink.append(rec)

    return out


def _iter_optlib_elfs(optlib: Path) -> Iterable[Path]:
    for root, dirs, files in os.walk(optlib):
        dirs[:] = [d for d in dirs if d not in IGNORE_DIRS_IN_OPTLIB and not d.startswith(".git")]
        root_p = Path(root)
        in_bin = root_p.name in ("bin", "sbin")
        for fn in files:
            if ".so" not in fn and not in_bin:
                continue
            p = root_p / fn
            if p.is_symlink():
                continue
            try:
                with p.open("rb") as fh:
                    if fh.read(4) == b"\x7fELF":
                        yield p
            except OSError:
                continue


def audit_live(
    optlib: Path,
    spec_dir: Path,
    only_pkg: str | None,
    workers: int,
    allowed_rpath_prefixes: tuple[str, ...] = (),
) -> list[Finding]:
    findings: list[Finding] = []
    if not optlib.is_dir():
        return [
            Finding(
                "live",
                "LIVE-OPTLIB-MISSING",
                "INFO",
                str(optlib),
                f"{optlib} not accessible in this environment; skipping live checks",
            )
        ]

    optlib_str = str(optlib.resolve())
    stem_to_sonames, _ = _collect_optlib_sonames(optlib)
    watched_stems = set(CORE_ISO_STEMS) | set(stem_to_sonames.keys())

    # 1. /etc/ld.so.conf.d must never reference /opt/lib
    ldconf_dir = Path("/etc/ld.so.conf.d")
    if ldconf_dir.is_dir() and not only_pkg:
        for cf in sorted(ldconf_dir.glob("*.conf")):
            try:
                txt = cf.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if optlib_str in txt:
                findings.append(
                    Finding(
                        "live",
                        "LIVE-LDSO-OPTLIB",
                        "CRITICAL",
                        str(cf),
                        f"Contains forbidden '{optlib_str}' entry",
                    )
                )

    # 2. Stale /etc/rpm/includes/macros-cs.inc references
    rpm_inc = Path("/etc/rpm/includes")
    if rpm_inc.is_dir() and not only_pkg:
        stale = rpm_inc / "macros-cs.inc"
        if stale.exists() or stale.is_symlink():
            findings.append(
                Finding(
                    "live",
                    "LIVE-STALE-MACROS-CS",
                    "MEDIUM",
                    str(stale),
                    "Stale /etc/rpm/includes/macros-cs.inc still present; run bootstrap/install.sh",
                )
            )
        for inc in sorted(rpm_inc.glob("*.inc")):
            if inc.name == "macros-cs.inc":
                continue
            try:
                txt = inc.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if "macros-cs.inc" in txt:
                findings.append(
                    Finding(
                        "live",
                        "LIVE-STALE-MACROS-REF",
                        "LOW",
                        str(inc),
                        "Still references legacy macros-cs.inc as fallback",
                    )
                )

    # 3. /usr/local/bin symlink hygiene
    ulb = Path("/usr/local/bin")
    if ulb.is_dir() and not only_pkg:
        for entry in sorted(ulb.iterdir()):
            if not entry.is_symlink():
                continue
            raw_target = os.readlink(entry)
            if optlib_str not in raw_target:
                continue
            if "//" in raw_target:
                findings.append(
                    Finding(
                        "live",
                        "LIVE-SYMLINK-DOUBLE-SLASH",
                        "LOW",
                        str(entry),
                        f"Symlink target contains '//': {raw_target}",
                    )
                )
            if not entry.exists():
                findings.append(
                    Finding(
                        "live",
                        "LIVE-SYMLINK-DANGLING",
                        "HIGH",
                        str(entry),
                        f"Dangling symlink -> {raw_target}",
                    )
                )
            if entry.name in FORBIDDEN_OS_SHADOWS:
                findings.append(
                    Finding(
                        "live",
                        "LIVE-SYMLINK-FORBIDDEN",
                        "CRITICAL",
                        str(entry),
                        f"Shadows forbidden core OS command '{entry.name}' -> {raw_target}",
                    )
                )

    # 4. Recursive ELF scan
    elfs = [
        p
        for p in _iter_optlib_elfs(optlib)
        if not only_pkg or only_pkg in str(p)
    ]
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [
            ex.submit(_inspect_live_elf, p, optlib_str, watched_stems, allowed_rpath_prefixes)
            for p in elfs
        ]
        for fut in concurrent.futures.as_completed(futs):
            findings.extend(fut.result())

    # 5. Installed .la / .pc metadata leaks
    for pkg_dir in sorted(optlib.iterdir()):
        if not pkg_dir.is_dir():
            continue
        if only_pkg and only_pkg not in pkg_dir.name:
            continue
        for sub in ("lib64", "lib"):
            sd = pkg_dir / sub
            if not sd.is_dir():
                continue
            for la in sd.glob("*.la"):
                if la.is_symlink() or not la.is_file():
                    continue
                try:
                    txt = la.read_text(encoding="utf-8", errors="replace")
                except OSError:
                    continue
                m = re.search(r"^dependency_libs='([^']+)'", txt, re.M)
                if m and m.group(1).strip():
                    findings.append(
                        Finding(
                            "live",
                            "LIVE-LA-DEPS",
                            "MEDIUM",
                            str(la),
                            f"Non-empty dependency_libs='{m.group(1).strip()[:100]}'",
                        )
                    )
            pc_dir = sd / "pkgconfig"
            if pc_dir.is_dir():
                for pc in sorted(pc_dir.glob("*.pc")):
                    if not pc.is_file():
                        continue
                    if pkg_dir.name == "aws-lc" and pc.name in AWSLC_PC_SHADOWS:
                        findings.append(
                            Finding(
                                "live",
                                "LIVE-PC-SHADOW",
                                "INFO",
                                str(pc),
                                "aws-lc ships generic OpenSSL .pc alias (watch PKG_CONFIG_PATH order)",
                            )
                        )
                    try:
                        txt = pc.read_text(encoding="utf-8", errors="replace")
                    except OSError:
                        continue
                    if re.search(r"^(Libs|Libs\.private):.*(/usr/lib64|/usr/lib\b)", txt, re.M):
                        findings.append(
                            Finding(
                                "live",
                                "LIVE-PC-OS-LIBDIR",
                                "MEDIUM",
                                str(pc),
                                "References /usr/lib* in Libs/Libs.private",
                            )
                        )
                    if pkg_dir.name == "apr-util" and re.search(r"^Libs:.*-l(ldap|lber)\b", txt, re.M):
                        findings.append(
                            Finding(
                                "live",
                                "LIVE-PC-LEAK",
                                "HIGH",
                                str(pc),
                                "apr-util.pc leaks -lldap/-llber in Libs:",
                            )
                        )

    # 6. Orphan /opt/lib RPMs (grouped by SRPM, matched against SPECS/ basenames)
    if not only_pkg and shutil.which("rpm"):
        spec_names: set[str] = set()
        if spec_dir.is_dir():
            for sp in spec_dir.glob("*.spec"):
                base = re.sub(r"-xg$", "", sp.stem)
                spec_names.add(base)
                spec_names.add(base.replace("-cs", ""))
                spec_names.add(re.sub(r"^rust-", "", base))
        rpm_r = run_cmd(
            ["rpm", "-qa", "--qf", "%{NAME}\t%{SOURCERPM}\n"],
            timeout=30,
        )
        if rpm_r.returncode == 0:
            seen_srpms: set[str] = set()
            for ln in rpm_r.stdout.splitlines():
                parts = ln.split("\t")
                if len(parts) != 2:
                    continue
                name, srpm = parts
                if not name.endswith("-cs") and "-cs-" not in name:
                    continue
                if name.startswith(("php86-cs-", "perl-cs-")):
                    continue
                if not srpm or srpm == "(none)" or srpm in seen_srpms:
                    continue
                seen_srpms.add(srpm)
                srpm_name = re.sub(r"-[^-]+-[^-]+\.src\.rpm$", "", srpm)
                srpm_stem = re.sub(r"-cs$", "", srpm_name)
                if srpm_name not in spec_names and srpm_stem not in spec_names:
                    findings.append(
                        Finding(
                            "live",
                            "LIVE-ORPHAN-RPM",
                            "MEDIUM",
                            srpm_name,
                            f"Installed SRPM {srpm} has no matching spec in {spec_dir}",
                        )
                    )

    return findings


# ------------------------------------------------------------------------------
# Scope 3: Spec Static + Logical Linting
# ------------------------------------------------------------------------------
def _check_one_spec(spec: Path, topdir: Path, tpl_root: Path) -> list[Finding]:
    findings: list[Finding] = []
    name = spec.name
    txt = spec.read_text(encoding="utf-8", errors="replace")
    lines = txt.splitlines()

    has_tpl = any(inc in txt for inc in TEMPLATE_INCLUDES)
    if not has_tpl:
        findings.append(
            Finding("specs", "SPEC-LEGACY-NO-TPL", "LOW", str(spec), "Does not include any TEMPLATE *.inc file")
        )

    is_dual = "%bcond_with isolated" in txt
    uses_iso = "iso-common.inc" in txt
    uses_crypto = bool(re.search(r"crypto-common\.inc|use_crypto\s+1", txt))

    in_changelog = False
    for idx, ln in enumerate(lines, 1):
        loc = f"{spec}:{idx}"
        stripped = ln.strip()
        if re.match(r"^%changelog\b", stripped):
            in_changelog = True
            continue

        # EL8+ forbidden RPM directives
        if not in_changelog:
            if re.match(r"^%(elif|patchlist)\b", stripped):
                findings.append(
                    Finding("specs", "SPEC-EL8-SYNTAX", "HIGH", loc, f"EL8-incompatible directive: {stripped}")
                )
            if re.match(r"^%bcond\s+[a-zA-Z_][a-zA-Z0-9_]*\s+[01]\b", stripped):
                findings.append(
                    Finding("specs", "SPEC-EL8-SYNTAX", "HIGH", loc, f"EL8-incompatible %bcond syntax: {stripped}")
                )

        # Unescaped single % in comment (outside %changelog)
        if stripped.startswith("#"):
            if not in_changelog and re.search(r"(?<!%)%(?![% \t\d.,:;)\]>\"'\-/]|$)[a-zA-Z_{]", stripped):
                findings.append(
                    Finding("specs", "SPEC-UNESCAPED-PCT-COMMENT", "LOW", loc, f"Unescaped macro-like % in comment: {stripped[:80]}")
                )
            continue

        # Hardcoded TEMPLATE/SOURCES path instead of %{_xg_tpl_src}
        if "/usr/src/packages/TEMPLATE/SOURCES/" in ln:
            findings.append(
                Finding("specs", "SPEC-HARDCODED-TPL", "MEDIUM", loc, "Hardcoded /usr/src/packages/TEMPLATE/SOURCES/; use %{_xg_tpl_src}/")
            )

        # Legacy %{_sourcedir}/<helper> include
        if re.search(r"%include\s+%\{_sourcedir\}/(iso|php|perl|python|pkg|crypto|go|rust)-", ln):
            findings.append(
                Finding("specs", "SPEC-SOURCEDIR-HELPER", "HIGH", loc, "Includes template helper from %{_sourcedir} instead of %{_xg_tpl_src}")
            )

        # Broken perl(:MODULE_COMPAT_.*) regex missing closing paren escape
        if "MODULE_COMPAT_" in ln and "perl\\(:MODULE_COMPAT_.*)" in ln and "perl\\(:MODULE_COMPAT_.*\\)" not in ln:
            findings.append(
                Finding("specs", "SPEC-MODULE-COMPAT-REGEX", "MEDIUM", loc, "Missing closing '\\)' in perl(:MODULE_COMPAT_.*\\)")
            )

        # Dual-mode Source0/Patch* derived from %{name}
        if is_dual and re.match(r"^(Source\d*|Patch\d*):", stripped) and "%{name}" in stripped:
            findings.append(
                Finding("specs", "SPEC-DUALMODE-SOURCE-NAME", "HIGH", loc, "Dual-mode spec derives Source/Patch filename from %{name}")
            )

        # Unsafe with_symlink 1 on format-incompatible or shadow-sensitive specs
        if name in FORMAT_UNSAFE_SYMLINK_SPECS and re.search(r"%(global|define)\s+with_symlink\s+1\b", stripped):
            findings.append(
                Finding("specs", "SPEC-SYMLINK-UNSAFE", "HIGH", loc, "with_symlink 1 on shadow-unsafe/format-incompatible package")
            )

        # Python < 3.13 reference in executable lines
        m_py = re.search(r"\bpython3\.(6|7|8|9|10|11|12)\b|pyver\s+3\.(6|7|8|9|10|11|12)\b", ln)
        if m_py:
            findings.append(
                Finding("specs", "SPEC-PYTHON-OLD", "MEDIUM", loc, f"References Python < 3.13: {m_py.group(0)}")
            )

        # Ad-hoc sed shebang rewrite hint
        if re.search(r"sed\s+.*#!\s*.*python", ln) and "pathfix3.13" not in ln:
            findings.append(
                Finding("specs", "SPEC-SED-SHEBANG", "LOW", loc, "Ad-hoc sed Python shebang rewrite; prefer pathfix3.13.py")
            )

    # Bare %global use_crypto=1 without strip/checkiso gating in PHP/Perl specs
    if uses_crypto and ("php-common.inc" in txt or "perl-common.inc" in txt):
        if re.search(r"%if\s+%\{use_iso_deps\}\s*\n\s*%(php_strip_ext|perl_strip_xs)", txt):
            findings.append(
                Finding("specs", "SPEC-CRYPTO-NO-STRIP", "HIGH", str(spec), "Strip macro gated only on use_iso_deps; gate on (use_iso_deps || use_crypto)")
            )

    # ExtUtils::Embed used without rewriting --enable-new-dtags
    if uses_iso and "ExtUtils::Embed" in txt and "enable-new-dtags" not in txt and "disable-new-dtags" not in txt:
        findings.append(
            Finding("specs", "SPEC-ENABLE-NEW-DTAGS", "MEDIUM", str(spec), "Uses ExtUtils::Embed with iso-common.inc without rewriting --enable-new-dtags")
        )

    # rpmspec -P check (default + rhel 8 simulation)
    base_args = [
        "rpmspec",
        "-P",
        "--define",
        f"_topdir {topdir}",
        "--define",
        f"_sourcedir {topdir / 'SOURCES'}",
        "--define",
        f"_xg_tpl_root {tpl_root}",
        "--define",
        f"_xg_tpl_src {tpl_root / 'SOURCES'}",
    ]
    r = run_cmd(base_args + [str(spec)], timeout=30)
    if r.returncode != 0:
        err = (r.stderr or r.stdout).strip().splitlines()
        findings.append(
            Finding("specs", "SPEC-PARSE", "CRITICAL", str(spec), f"rpmspec -P failed: {err[-1] if err else 'error'}")
        )
    else:
        r8 = run_cmd(base_args + ["--define", "rhel 8", "--define", "dist .el8", str(spec)], timeout=30)
        if r8.returncode != 0:
            err = (r8.stderr or r8.stdout).strip().splitlines()
            findings.append(
                Finding("specs", "SPEC-EL8-PARSE", "HIGH", str(spec), f"rpmspec -P (rhel=8) failed: {err[-1] if err else 'error'}")
            )

    return findings


def audit_specs(
    spec_dir: Path,
    topdir: Path,
    tpl_root: Path,
    only_pkg: str | None,
    workers: int,
) -> list[Finding]:
    specs = [
        s
        for s in sorted(spec_dir.glob("*.spec"))
        if not only_pkg or only_pkg in s.name
    ]
    findings: list[Finding] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(_check_one_spec, s, topdir, tpl_root) for s in specs]
        for fut in concurrent.futures.as_completed(futs):
            findings.extend(fut.result())
    return findings


# ------------------------------------------------------------------------------
# Scope 4: Build Dependency Order / Sequence Audit (rebuild-stack.sh DAG)
# ------------------------------------------------------------------------------
def _parse_rebuild_steps(rebuild_sh: Path) -> list[tuple[str, str, str]]:
    """Return list of (tier, spec, extra_args) in exact expanded build order."""
    txt = rebuild_sh.read_text(encoding="utf-8", errors="replace")
    raw_steps: list[tuple[str, str, str]] = []
    in_steps = False
    for ln in txt.splitlines():
        if re.match(r"^\s*STEPS=\(", ln):
            in_steps = True
            continue
        if in_steps and re.match(r"^\s*\)", ln):
            break
        if not in_steps:
            continue
        m = re.match(r'^\s*"([^|]+)\|([^|]+)\|([^|]*)\|[^"]*"', ln)
        if m:
            raw_steps.append((m.group(1), m.group(2), m.group(3)))

    # Mirror rebuild-stack.sh dual-mode PHP expansion (OS pass, then isolated pass)
    expanded: list[tuple[str, str, str]] = []
    php_iso: list[tuple[str, str, str]] = []
    for tier, spec, extra in raw_steps:
        if tier.startswith("php-") and not extra.strip():
            expanded.append((tier, spec, "--without isolated"))
            php_iso.append((tier, spec, "--with isolated"))
        else:
            expanded.append((tier, spec, extra))
    return expanded + php_iso


def _query_spec_graph_meta(
    spec_path: Path, extra_args: str, topdir: Path, tpl_root: Path
) -> tuple[set[str], set[str]]:
    """Return (provided_pkg_names, buildrequires_pkg_names) from rpmspec -P."""
    cmd = [
        "rpmspec",
        "-P",
        "--define",
        f"_topdir {topdir}",
        "--define",
        f"_sourcedir {topdir / 'SOURCES'}",
        "--define",
        f"_xg_tpl_root {tpl_root}",
        "--define",
        f"_xg_tpl_src {tpl_root / 'SOURCES'}",
    ]
    if extra_args.strip():
        cmd.extend(extra_args.split())
    cmd.append(str(spec_path))
    r = run_cmd(cmd, timeout=30)
    if r.returncode != 0:
        return set(), set()

    provides: set[str] = set()
    brs: set[str] = set()
    main_name = ""
    for ln in r.stdout.splitlines():
        s = ln.strip()
        if not main_name:
            m_n = re.match(r"^Name:\s+(\S+)", s)
            if m_n:
                main_name = m_n.group(1)
                provides.add(main_name)
                continue
        m_p = re.match(r"^%package\s+(?:-n\s+)?(\S+)", s)
        if m_p:
            sub = m_p.group(1)
            if "-n " in s:
                provides.add(sub)
            elif main_name:
                provides.add(f"{main_name}-{sub}")
            continue
        m_pr = re.match(r"^Provides:\s+(.+)$", s)
        if m_pr:
            tok = m_pr.group(1).split()[0]
            tok = re.sub(r"\((?:x86-64|aarch64|x86-32)\)$", "", tok)
            provides.add(tok)
            continue
        m_br = re.match(r"^BuildRequires:\s+(.+)$", s)
        if m_br:
            val = m_br.group(1).strip()
            # Ignore rich boolean expressions starting with '(' for simple pkg match
            if val.startswith("("):
                continue
            tok = val.split()[0]
            tok = tok.replace("(x86-64)", "")
            if tok and not tok.startswith("/"):
                brs.add(tok)
    return provides, brs


def audit_dag(
    rebuild_sh: Path,
    spec_dir: Path,
    topdir: Path,
    tpl_root: Path,
    workers: int,
) -> list[Finding]:
    findings: list[Finding] = []
    if not rebuild_sh.is_file():
        return [Finding("dag", "DAG-MISSING-SCRIPT", "HIGH", str(rebuild_sh), "rebuild-stack.sh not found")]

    steps = _parse_rebuild_steps(rebuild_sh)
    if not steps:
        return [Finding("dag", "DAG-EMPTY", "CRITICAL", str(rebuild_sh), "Parsed 0 steps from STEPS=(...)")]

    seen_step: dict[tuple[str, str], int] = {}
    scheduled_specs: set[str] = set()
    valid_steps: list[tuple[int, str, str, str]] = []

    for idx, (tier, spec_name, extra) in enumerate(steps):
        scheduled_specs.add(spec_name)
        key = (spec_name, extra.strip())
        if key in seen_step:
            findings.append(
                Finding(
                    "dag",
                    "DAG-DUPLICATE",
                    "MEDIUM",
                    spec_name,
                    f"Duplicate step in rebuild-stack.sh (tier={tier}, extra='{extra}', first at #{seen_step[key] + 1})",
                )
            )
        else:
            seen_step[key] = idx

        sp = spec_dir / spec_name
        if not sp.is_file():
            findings.append(
                Finding("dag", "DAG-MISSING-SPEC", "CRITICAL", spec_name, f"Referenced in {tier} but missing from {spec_dir}")
            )
            continue
        valid_steps.append((idx, tier, spec_name, extra))

    # Unscheduled specs in SPECS/
    if spec_dir.is_dir():
        for sp in sorted(spec_dir.glob("*.spec")):
            if sp.name not in scheduled_specs:
                findings.append(
                    Finding(
                        "dag",
                        "DAG-UNSCHEDULED",
                        "MEDIUM",
                        sp.name,
                        "Present in SPECS/ but not scheduled in rebuild-stack.sh",
                    )
                )

    # Check PHP core ordering
    php_core_idx = next((i for i, t, _, _ in valid_steps if t == "php-core"), None)
    if php_core_idx is not None:
        for i, t, s, _ in valid_steps:
            if t.startswith("php-l") and i < php_core_idx:
                findings.append(
                    Finding("dag", "DAG-ORDER", "CRITICAL", s, f"Scheduled in {t} before php-core (#{i + 1} < #{php_core_idx + 1})")
                )

    # Parse Provides & BuildRequires across scheduled steps in parallel
    meta_map: dict[int, tuple[set[str], set[str]]] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        fut_map = {
            ex.submit(_query_spec_graph_meta, spec_dir / s, extra, topdir, tpl_root): i
            for i, _, s, extra in valid_steps
        }
        for fut in concurrent.futures.as_completed(fut_map):
            i = fut_map[fut]
            meta_map[i] = fut.result()

    # Map each provided package name to the EARLIEST step index that builds it
    earliest_provider: dict[str, tuple[int, str]] = {}
    for i, _, s, _ in valid_steps:
        provs, _ = meta_map.get(i, (set(), set()))
        for p in provs:
            if p not in earliest_provider:
                earliest_provider[p] = (i, s)

    # Build directed dependency edges (consumer_spec -> provider_spec) & flag out-of-order steps
    edges: dict[str, set[str]] = {}
    for i, tier, s, _ in valid_steps:
        _, brs = meta_map.get(i, (set(), set()))
        for br in sorted(brs):
            if br not in earliest_provider:
                continue
            prov_idx, prov_spec = earliest_provider[br]
            if prov_spec == s:
                continue
            edges.setdefault(s, set()).add(prov_spec)
            if prov_idx > i:
                findings.append(
                    Finding(
                        "dag",
                        "DAG-ORDER",
                        "HIGH",
                        f"{s} -> {prov_spec}",
                        f"Step #{i + 1} ({tier}/{s}) BuildRequires '{br}' built later at step #{prov_idx + 1} ({prov_spec})",
                    )
                )

    # Detect dependency cycles via DFS
    state: dict[str, int] = {}  # 0=unvisited, 1=visiting, 2=done
    reported_cycles: set[tuple[str, ...]] = set()

    def dfs(node: str, stack: list[str]) -> None:
        state[node] = 1
        stack.append(node)
        for nxt in sorted(edges.get(node, ())):
            st = state.get(nxt, 0)
            if st == 1:
                cyc = stack[stack.index(nxt) :]
                canon = tuple(sorted(cyc))
                if canon not in reported_cycles:
                    reported_cycles.add(canon)
                    findings.append(
                        Finding(
                            "dag",
                            "DAG-CYCLE",
                            "HIGH",
                            " <-> ".join(cyc),
                            f"Circular BuildRequires dependency cycle detected: {' -> '.join(cyc + [nxt])}",
                        )
                    )
            elif st == 0:
                dfs(nxt, stack)
        stack.pop()
        state[node] = 2

    for node in sorted(edges):
        if state.get(node, 0) == 0:
            dfs(node, [])

    return findings


# ------------------------------------------------------------------------------
# Scope 5: Focused Single-Module Post-Build Quality Audit
# ------------------------------------------------------------------------------
def _safe_is_regular_file(path: Path) -> bool:
    try:
        return not path.is_symlink() and path.is_file()
    except OSError:
        return False


def _is_elf_file(path: Path) -> bool:
    if not _safe_is_regular_file(path):
        return False
    try:
        with path.open("rb") as fh:
            return fh.read(4) == b"\x7fELF"
    except OSError:
        return False


def _match_module_specs(spec_dir: Path, mod_key: str, mod_stem: str) -> list[Path]:
    if not spec_dir.is_dir():
        return []
    candidates = {mod_key, mod_stem, f"{mod_stem}-cs"}
    # Map dual-mode versioned prefixes (e.g. php86-cs-pecl-oci8 -> php-pecl-oci8)
    for pref_re, repl in (
        (r"^php\d+(?:-cs)?-", "php-"),
        (r"^perl\d+(?:-cs)?-", "perl-"),
        (r"^python\d+(?:-cs)?-", "python-"),
    ):
        norm = re.sub(pref_re, repl, mod_key)
        if norm != mod_key:
            candidates.add(norm)
            candidates.add(re.sub(r"-cs$", "", norm))
    matched: list[Path] = []
    for sp in sorted(spec_dir.glob("*.spec")):
        sp_base = re.sub(r"-xg$", "", sp.stem)
        sp_stem = re.sub(r"-cs$", "", sp_base)
        if sp_base in candidates or sp_stem in candidates:
            matched.append(sp)
    return matched


def audit_module(
    module: str,
    optlib: Path,
    spec_dir: Path,
    topdir: Path,
    tpl_root: Path,
    workers: int,
    allowed_rpath_prefixes: tuple[str, ...],
    show_deps: bool = False,
    srpm_filter: str | None = None,
) -> tuple[list[Finding], dict[str, object]]:
    findings: list[Finding] = []
    mod_key = re.sub(r"-xg\.spec$|\.spec$", "", Path(module).name.strip())
    mod_stem = re.sub(r"-cs$", "", mod_key)
    candidates = {mod_key, mod_stem, f"{mod_stem}-cs"}
    optlib_str = str(optlib.resolve()) if optlib.is_dir() else str(optlib)

    # 1. Resolve matching spec(s) and run spec audit scoped strictly to them
    matched_specs = _match_module_specs(spec_dir, mod_key, mod_stem)
    matched_spec_strs = {str(p) for p in matched_specs}
    if not matched_specs:
        findings.append(
            Finding(
                "module",
                "MOD-SPEC-MISSING",
                "MEDIUM",
                mod_key,
                f"No matching spec found under {spec_dir} for '{module}'",
            )
        )
    else:
        for sp in matched_specs:
            sp_key = re.sub(r"-xg$", "", sp.stem)
            for f in audit_specs(spec_dir, topdir, tpl_root, sp_key, workers):
                if f.target in matched_spec_strs:
                    findings.append(f)

    # 2. Query installed RPMs grouped by SRPM name/stem
    matched_rpms: list[str] = []
    matched_srpms: dict[str, list[str]] = {}
    os_shadow_srpms: list[str] = []
    filtered_srpms: list[str] = []
    rpm_r = run_cmd(["rpm", "-qa", "--qf", "%{NAME}\t%{EVR}\t%{SOURCERPM}\n"], timeout=30)
    if rpm_r.returncode != 0:
        findings.append(
            Finding(
                "module",
                "MOD-RPM-QUERY-FAIL",
                "HIGH",
                mod_key,
                f"rpm -qa failed: {rpm_r.stderr.strip() or 'unknown error'}",
            )
        )
    else:
        for ln in sorted(rpm_r.stdout.splitlines()):
            parts = ln.split("\t")
            if len(parts) != 3:
                continue
            name, evr, srpm = parts
            if not srpm or srpm == "(none)":
                continue
            srpm_name = re.sub(r"-[^-]+-[^-]+\.src\.rpm$", "", srpm)
            srpm_stem = re.sub(r"-cs$", "", srpm_name)
            if srpm_name not in candidates and srpm_stem not in candidates:
                continue
            is_xg = ".xg." in srpm or srpm.endswith(".xg.src.rpm")
            if not is_xg and srpm_name == mod_stem:
                os_shadow_srpms.append(srpm)
                continue
            if mod_key.endswith("-cs") and srpm_name != mod_key:
                os_shadow_srpms.append(srpm)
                continue
            if srpm_filter and srpm != srpm_filter:
                filtered_srpms.append(srpm)
                continue
            matched_rpms.append(f"{name}-{evr}")
            matched_srpms.setdefault(srpm, []).append(name)

    if not matched_rpms:
        findings.append(
            Finding(
                "module",
                "MOD-RPM-MISSING",
                "HIGH",
                mod_key,
                f"No installed .xg RPMs matched module '{module}'",
            )
        )
    elif len(matched_srpms) > 1:
        findings.append(
            Finding(
                "module",
                "MOD-OLD-XG-VERSION",
                "LOW",
                mod_key,
                f"Multiple .xg SRPMs installed for '{mod_stem}': {', '.join(sorted(matched_srpms))}",
            )
        )

    # 3. Gather all owned paths across matched RPMs
    owned_files: list[Path] = []
    seen_paths: set[str] = set()
    if matched_rpms:
        pkg_names = [n for pkgs in matched_srpms.values() for n in pkgs]
        ql_r = run_cmd(["rpm", "-ql", *sorted(set(pkg_names))], timeout=30)
        if ql_r.returncode == 0:
            for ln in ql_r.stdout.splitlines():
                p_str = ln.strip()
                if not p_str or p_str.startswith("(contains ") or p_str in seen_paths:
                    continue
                seen_paths.add(p_str)
                owned_files.append(Path(p_str))

    elfs = [p for p in owned_files if _is_elf_file(p)]
    la_files = [p for p in owned_files if p.suffix == ".la" and _safe_is_regular_file(p)]
    pc_files = [p for p in owned_files if p.suffix == ".pc" and _safe_is_regular_file(p)]
    static_libs = [
        p
        for p in owned_files
        if p.name.startswith("lib")
        and p.suffix == ".a"
        and _safe_is_regular_file(p)
        and str(p).startswith(optlib_str + "/")
        and any(seg in ("lib", "lib64") for seg in p.parts)
    ]

    # 4. Run full ELF isolation + duplicate RPATH audit across ALL owned ELFs
    stem_to_sonames, _ = _collect_optlib_sonames(optlib)
    watched_stems = set(CORE_ISO_STEMS) | set(stem_to_sonames.keys())
    elf_deps: list[dict[str, object]] = []
    deps_lock = threading.Lock()
    if elfs:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as ex:
            futs = [
                ex.submit(
                    _inspect_live_elf,
                    elf,
                    optlib_str,
                    watched_stems,
                    allowed_rpath_prefixes,
                    True,
                    elf_deps if show_deps else None,
                    deps_lock,
                )
                for elf in elfs
            ]
            for fut in concurrent.futures.as_completed(futs):
                findings.extend(fut.result())
    elf_deps.sort(key=lambda d: str(d["elf"]))

    # 5. Hygiene checks on .la, .pc, and static libs owned by the module
    for la in la_files:
        try:
            txt = la.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        m = re.search(r"^dependency_libs='([^']*)'", txt, re.M)
        if m and m.group(1).strip():
            findings.append(
                Finding(
                    "module",
                    "MOD-LA-DEPS",
                    "MEDIUM",
                    str(la),
                    f"Libtool .la file has non-empty dependency_libs='{m.group(1).strip()}'",
                )
            )
    for pc in pc_files:
        if not str(pc).startswith(optlib_str + "/"):
            continue
        try:
            txt = pc.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        m = re.search(r"^libdir=(.+)$", txt, re.M)
        if m and m.group(1).strip() in ("/usr/lib64", "/usr/lib", "/lib64", "/lib"):
            findings.append(
                Finding(
                    "module",
                    "MOD-PC-OS-LIBDIR",
                    "MEDIUM",
                    str(pc),
                    f"Isolated pkg-config file points libdir to OS path '{m.group(1).strip()}'",
                )
            )
    for st in static_libs:
        findings.append(
            Finding(
                "module",
                "MOD-STATIC-LIB",
                "LOW",
                str(st),
                "Static archive installed under isolated /opt/lib tree",
            )
        )

    # 6. Python import smoke test for owned OS (3.13) and isolated (/opt/lib/python*) site-packages
    py_targets: dict[Path, set[str]] = {}
    py_site_re = re.compile(
        r"^(?:/usr/lib(?:64)?/python(3\.13)|"
        + re.escape(optlib_str)
        + r"/(python\d+)/lib(?:64)?/python(3\.\d+))/site-packages/([^/]+)"
    )
    for p in owned_files:
        m = py_site_re.match(str(p))
        if not m:
            continue
        os_ver, iso_dir, iso_ver, entry = m.groups()
        if entry in ("__pycache__",) or entry.endswith((".dist-info", ".egg-info", ".pth")):
            continue
        mod_name = re.sub(r"\.(?:cpython-[^.]+\.|abi3\.)?so$|\.py$", "", entry)
        if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", mod_name):
            continue
        if os_ver:
            py_bin = Path(f"/usr/bin/python{os_ver}")
        else:
            py_bin = optlib / iso_dir / "bin" / f"python{iso_ver}"
        py_targets.setdefault(py_bin, set()).add(mod_name)

    py_checks: dict[str, str] = {}
    for py_bin in sorted(py_targets):
        py_label = py_bin.name
        is_iso = str(py_bin).startswith(optlib_str + "/")
        key_prefix = f"{py_label}-cs:" if is_iso else ""
        if not py_bin.is_file():
            for mod_name in sorted(py_targets[py_bin]):
                py_checks[f"{key_prefix}{mod_name}"] = f"skipped ({py_label} missing)"
            continue
        for mod_name in sorted(py_targets[py_bin]):
            ir = run_cmd([str(py_bin), "-I", "-c", f"import {mod_name}"], timeout=10)
            if ir.returncode == 0:
                py_checks[f"{key_prefix}{mod_name}"] = "ok"
            else:
                err = (ir.stderr or ir.stdout).strip().splitlines()
                detail = err[-1] if err else f"exit {ir.returncode}"
                py_checks[f"{key_prefix}{mod_name}"] = f"FAIL: {detail}"
                findings.append(
                    Finding(
                        "module",
                        "MOD-PY-IMPORT-FAIL",
                        "HIGH",
                        mod_name,
                        f"{py_bin} -I -c 'import {mod_name}' failed: {detail}",
                    )
                )

    summary: dict[str, object] = {
        "module": module,
        "specs": [str(p) for p in matched_specs],
        "srpms": sorted(matched_srpms),
        "os_shadow_srpms": sorted(set(os_shadow_srpms)),
        "filtered_srpms": sorted(set(filtered_srpms)),
        "rpm_count": len(matched_rpms),
        "elf_count": len(elfs),
        "pc_count": len(pc_files),
        "la_count": len(la_files),
        "static_lib_count": len(static_libs),
        "python_imports": py_checks,
    }
    if show_deps:
        summary["elf_deps"] = elf_deps
    return findings, summary


def render_module_header(summary: dict[str, object]) -> str:
    lines = [
        f"==> Module Quality Check: {summary['module']}",
        f"    Specs:        {', '.join(summary['specs']) or 'none'}",  # type: ignore[arg-type]
        f"    SRPMs (.xg):  {', '.join(summary['srpms']) or 'none'} ({summary['rpm_count']} RPMs)",  # type: ignore[arg-type]
    ]
    if summary["os_shadow_srpms"]:
        lines.append(
            f"    Co-installed: {', '.join(summary['os_shadow_srpms'])} (not audited)"  # type: ignore[arg-type]
        )
    if summary.get("filtered_srpms"):
        lines.append(
            f"    Filtered out: {', '.join(summary['filtered_srpms'])} (not audited)"  # type: ignore[arg-type]
        )
    lines.append(
        f"    Scanned:      {summary['elf_count']} ELFs, {summary['pc_count']} .pc, {summary['la_count']} .la, {summary['static_lib_count']} .a"
    )
    py_imports: dict[str, str] = summary["python_imports"]  # type: ignore[assignment]
    if py_imports:
        formatted = ", ".join(f"{k}={v}" for k, v in sorted(py_imports.items()))
        lines.append(f"    Python:       {formatted}")
    if "elf_deps" in summary:
        deps: list[dict[str, object]] = summary["elf_deps"]  # type: ignore[assignment]
        lines.append(f"    External deps ({len(deps)} ELFs with non-base DT_NEEDED):")
        for d in deps:
            rp = d["rpath"]  # type: ignore[assignment]
            runp = d["runpath"]  # type: ignore[assignment]
            tag = ""
            if rp:
                tag = f" [RPATH={':'.join(rp)}]"  # type: ignore[arg-type]
            if runp:
                tag += f" [RUNPATH={':'.join(runp)}]"  # type: ignore[arg-type]
            lines.append(f"      {d['elf']}{tag}")
            for n in d["needed"]:  # type: ignore[union-attr]
                lines.append(f"        {n}")
    return "\n".join(lines)


# ------------------------------------------------------------------------------
# Reporting & CLI
# ------------------------------------------------------------------------------
def render_text(findings: list[Finding], show_allowlisted: bool) -> str:
    active = [f for f in findings if not f.allowlisted]
    suppressed = [f for f in findings if f.allowlisted]
    counts: dict[str, int] = {}
    for f in active:
        counts[f.severity] = counts.get(f.severity, 0) + 1

    lines = [
        "==> Build Integrity Audit Summary",
        f"    Active: {len(active)} (CRITICAL={counts.get('CRITICAL', 0)}, HIGH={counts.get('HIGH', 0)}, MEDIUM={counts.get('MEDIUM', 0)}, LOW={counts.get('LOW', 0)}, INFO={counts.get('INFO', 0)}) | Allowlisted: {len(suppressed)}",
    ]
    if active:
        lines.append("")
        for f in sorted(active, key=lambda x: (-SEVERITY_RANK[x.severity], x.scope, x.rule, x.target)):
            lines.append(f"[{f.severity:<8}] [{f.scope:<8}] {f.rule:<26} {f.target}: {f.message}")
    if show_allowlisted and suppressed:
        lines.append("")
        lines.append("Allowlisted findings:")
        for f in sorted(suppressed, key=lambda x: (x.scope, x.rule, x.target)):
            lines.append(f"[ALLOW   ] [{f.scope:<8}] {f.rule:<26} {f.target} ({f.allow_reason})")
    return "\n".join(lines)


def render_markdown(findings: list[Finding]) -> str:
    active = [f for f in findings if not f.allowlisted]
    suppressed = [f for f in findings if f.allowlisted]
    out = [
        "# Build Integrity Audit Report",
        "",
        f"Active findings: **{len(active)}** | Allowlisted: **{len(suppressed)}**",
        "",
        "| Severity | Scope | Rule | Target | Message |",
        "| --- | --- | --- | --- | --- |",
    ]
    for f in sorted(active, key=lambda x: (-SEVERITY_RANK[x.severity], x.scope, x.rule, x.target)):
        msg = f.message.replace("|", "\\|")
        out.append(f"| {f.severity} | {f.scope} | `{f.rule}` | `{f.target}` | {msg} |")
    return "\n".join(out)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Read-only fleet integrity auditor for /opt/lib, RPM specs, rebuild-stack.sh DAG, and TEMPLATE."
    )
    parser.add_argument(
        "--scope",
        action="append",
        choices=("all", "live", "specs", "dag", "template", "module"),
        default=None,
        help="Audit scope; repeatable (default: all; automatically set to 'module' when --module is passed)",
    )
    parser.add_argument(
        "--module",
        default="",
        help="Run focused post-build quality audit on a single module (e.g. freeradius, libcomps, rrdtool)",
    )
    parser.add_argument("--optlib", default="/opt/lib", help="Isolated library root (default: /opt/lib)")
    parser.add_argument("--topdir", default="/usr/src/redhat", help="RPM topdir (default: /usr/src/redhat)")
    parser.add_argument(
        "--template-root",
        default="/usr/src/packages/TEMPLATE",
        help="TEMPLATE root (default: /usr/src/packages/TEMPLATE)",
    )
    parser.add_argument(
        "--rebuild-script",
        default="/usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh",
        help="Path to rebuild-stack.sh (default: /usr/src/packages/TEMPLATE/SOURCES/bootstrap/rebuild-stack.sh)",
    )
    parser.add_argument("--allowlist", default="", help="JSON allowlist path (default: sibling allowlist.json)")
    parser.add_argument("--no-allowlist", action="store_true", help="Ignore allowlist.json")
    parser.add_argument("--show-allowlisted", action="store_true", help="Print allowlisted entries in text mode")
    parser.add_argument(
        "--show-deps",
        action="store_true",
        help="In --module mode, list non-base DT_NEEDED resolved paths and RPATH/RUNPATH per ELF",
    )
    parser.add_argument(
        "--srpm",
        default="",
        help="In --module mode, restrict RPM audit to an exact SOURCERPM filename (e.g. python-cffi-2.1.1-11.el9.xg.src.rpm)",
    )
    parser.add_argument("--only-pkg", default="", help="Filter live/specs checks to targets matching substring")
    parser.add_argument("--format", choices=("text", "json", "markdown"), default="text")
    parser.add_argument(
        "--fail-on",
        choices=("critical", "high", "medium", "low", "none"),
        default="high",
        help="Minimum active severity that triggers exit code 1 (default: high)",
    )
    parser.add_argument(
        "--allow-rpath-prefix",
        action="append",
        default=[],
        help="Additional whitelisted immutable DT_RPATH prefix (repeatable; $JAVA_HOME and $ORACLE_HOME added automatically when set)",
    )
    parser.add_argument("--workers", type=int, default=min(8, os.cpu_count() or 4))
    args = parser.parse_args()

    allowed_rpath_prefixes_list = [p.rstrip("/") for p in args.allow_rpath_prefix if p.strip()]
    for env_var in ("JAVA_HOME", "ORACLE_HOME"):
        val = os.environ.get(env_var, "").strip().rstrip("/")
        if val and val not in allowed_rpath_prefixes_list:
            allowed_rpath_prefixes_list.append(val)
    allowed_rpath_prefixes = tuple(allowed_rpath_prefixes_list)

    script_dir = Path(__file__).resolve().parent
    allow_path: Path | None = None
    if not args.no_allowlist:
        allow_path = Path(args.allowlist) if args.allowlist else (script_dir / "allowlist.json")
    rules = load_allowlist(allow_path)

    optlib = Path(args.optlib)
    topdir = Path(args.topdir)
    spec_dir = topdir / "SPECS"
    tpl_root = Path(args.template_root)
    rebuild_sh = Path(args.rebuild_script)
    only_pkg = args.only_pkg.strip() or None

    findings: list[Finding] = []
    module_summary: dict[str, object] | None = None
    module_name = args.module.strip()
    srpm_filter = args.srpm.strip() or None
    if srpm_filter and not module_name:
        parser.error("--srpm requires --module NAME")
    raw_scopes = set(args.scope) if args.scope else {"all"}
    if module_name:
        if not raw_scopes.issubset({"all", "module"}):
            parser.error("--module cannot be combined with --scope other than 'module'")
        effective_scopes = {"module"}
    elif "module" in raw_scopes:
        parser.error("--scope module requires --module NAME")
    else:
        effective_scopes = {"all"} if "all" in raw_scopes else raw_scopes

    if "module" in effective_scopes:
        mod_findings, module_summary = audit_module(
            module_name,
            optlib,
            spec_dir,
            topdir,
            tpl_root,
            args.workers,
            allowed_rpath_prefixes,
            show_deps=args.show_deps,
            srpm_filter=srpm_filter,
        )
        findings.extend(mod_findings)
    if effective_scopes & {"all", "template"}:
        findings.extend(audit_template(tpl_root, topdir))
    if effective_scopes & {"all", "live"}:
        findings.extend(
            audit_live(optlib, spec_dir, only_pkg, args.workers, allowed_rpath_prefixes)
        )
    if effective_scopes & {"all", "specs"}:
        findings.extend(audit_specs(spec_dir, topdir, tpl_root, only_pkg, args.workers))
    if effective_scopes & {"all", "dag"}:
        findings.extend(audit_dag(rebuild_sh, spec_dir, topdir, tpl_root, args.workers))

    findings = apply_allowlist(findings, rules)

    if args.format == "json":
        payload: object = (
            {"module": module_summary, "findings": [asdict(f) for f in findings]}
            if module_summary is not None
            else [asdict(f) for f in findings]
        )
        print(json.dumps(payload, indent=2))
    elif args.format == "markdown":
        if module_summary is not None:
            print(render_module_header(module_summary))
            print()
        print(render_markdown(findings))
    else:
        if module_summary is not None:
            print(render_module_header(module_summary))
        print(render_text(findings, args.show_allowlisted))

    if args.fail_on == "none":
        return 0
    threshold = SEVERITY_RANK[args.fail_on.upper()]
    if any(not f.allowlisted and SEVERITY_RANK[f.severity] >= threshold for f in findings):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
