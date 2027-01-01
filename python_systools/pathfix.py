#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# pathfix.py
# v1.0.2xg  2026/12/11  XDG / MIS Center
# -----------------------------------------------------------------------------
"""
# OBJECTIVE:
#   A high-integrity utility for updating Python interpreter paths in shebang
#   lines (#!). It is designed for large-scale DevOps environments where
#   data safety, atomic commitment, and performance are critical.
#
# CORE COMPONENTS:
#   1. Safe Transactional Engine: Implements a Write-Ahead-Log style safety
#      net using mandatory backups (.bak) and atomic swaps (os.replace).
#   2. Performance Walker: An optimized directory crawler with pruning for
#      high-speed scanning of massive repositories.
#   3. Flexible Targeting: Advanced glob-based filename and depth filtering.
#
# DATA FLOW:
#   [CLI Input] -> [Config Validation] -> [Target Discovery (os.walk)]
#       -> [Pruning (Excludes/Scope)] -> [Script Identification]
#           -> [Safe Transactional Swap]
#               -> Create .bak -> Write Temp -> Atomic Replace -> Rollback if Error
"""

from __future__ import annotations

import argparse
import fnmatch
import logging
import os
import shutil
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

# Setup logging architecture
logging.basicConfig(level=logging.INFO, format="%(message)s")
logger = logging.getLogger(__name__)

# --- CONFIGURATION & DEFAULTS ---

# Static list of directories that are historically "noise" in development environments.
# These are skipped at the walker level to significantly reduce I/O.
DEFAULT_EXCLUDE_DIRS = {
    "__pycache__",
    "node_modules",
    "venv",
    "build",
    "dist",
    "artifacts",
    "target",
    "out",
    "reports",
    "results",
    "logs",
    "tmp",
    "temp",
}


@dataclass
class Config:
    """
    Centralized configuration state.
    Eliminates global variables and ensures consistent propagation of flags.
    """

    new_interpreter: bytes
    preserve_timestamps: bool
    keep_backup: bool
    keep_flags: bool
    add_flags: bytes
    keep_space: bool
    file_pattern: str | None = None
    max_depth: int | None = None
    custom_excludes: set[str] = field(default_factory=set)
    include_all_dirs: bool = False


# --- CORE UTILITIES ---


def parse_args() -> argparse.Namespace:
    """
    Orchestrates the Command Line Interface (CLI).
    Handles input validation and ensures mandatory paths are provided.
    """
    parser = argparse.ArgumentParser(
        description="Change the #! line (shebang) occurring in Python scripts."
    )
    # Action Flags
    parser.add_argument(
        "-i", "--interpreter", required=True, help="New interpreter (must start with /)"
    )
    parser.add_argument(
        "-v", "--verbose", action="store_true", help="Engineering-level output"
    )
    parser.add_argument(
        "-p", "--preserve", action="store_true", help="Preserve mtime/atime"
    )
    backup_group = parser.add_mutually_exclusive_group()
    backup_group.add_argument(
        "-b",
        "--backup",
        action="store_true",
        help="Commit backup (.bak) to disk after success",
    )
    backup_group.add_argument(
        "-n",
        "--no-backup",
        action="store_true",
        help="Do not keep backup files (Default behavior)",
    )
    parser.add_argument(
        "-s",
        "--keep-space",
        action="store_true",
        help="Preserve original shebang spacing style",
    )
    parser.add_argument(
        "-k",
        "--keep-flags",
        action="store_true",
        help="Inherit flags from the original shebang",
    )
    parser.add_argument(
        "-a", "--add-flags", default="", help="Literal flag string to inject"
    )

    # Filter Controls
    parser.add_argument(
        "-t", "--file-pattern", help="Filename glob pattern (e.g. '*.py')"
    )
    parser.add_argument(
        "-o", "--scope", type=int, help="Recursion depth limit (0 = local)"
    )
    parser.add_argument(
        "-x", "--exclude", help="Comma-separated ignore list (patterns or names)"
    )
    parser.add_argument(
        "--include-all-dirs",
        action="store_true",
        help="Do not prune default excluded dirs (build, dist, out, tmp, etc.)",
    )

    parser.add_argument("paths", nargs="+", help="Target files or root directories")

    args = parser.parse_args()

    # Enable Debug logging if requested
    if args.verbose:
        logger.setLevel(logging.DEBUG)

    # Input validation
    if not args.interpreter.startswith("/"):
        parser.error("The interpreter path must be absolute (starting with '/')")
    if " " in args.add_flags:
        parser.error(
            "Injected flags (-a) cannot contain spaces (standard Linux shebang constraint)"
        )

    return args


def get_shebang_style(line: bytes, config: Config) -> bytes:
    """
    Determines the visual style of the shebang prefix.
    Default: 'Compact' (#!/).
    -s Flag: Respects the original file's spacing if present.
    """
    if config.keep_space:
        return b"#! " if line.startswith(b"#! ") else b"#!"
    return b"#!"


def get_flags(line: bytes, config: Config) -> bytes:
    """
    Extracts existing flags and merges them with user-defined additions.
    Handles the common Linux shell limitation where the entire argument string
    is passed as a single block to the interpreter, ignoring wrapper flags such
    as `env -S` that precede the Python executable token.
    """
    old_flag_tokens = []
    if config.keep_flags:
        tokens = line.rstrip(b"\n\r")[2:].lstrip().split()
        py_idx = next(
            (i for i, tok in enumerate(tokens) if b"python" in tok.lower()),
            None,
        )
        if py_idx is not None:
            for tok in tokens[py_idx + 1 :]:
                if tok.startswith(b"-") and len(tok) > 1:
                    old_flag_tokens.append(tok[1:])

    if not (old_flag_tokens or config.add_flags):
        return b""

    # Avoid duplicating single-letter flags when combining add_flags + old_flags;
    # keep long options (e.g. --isolated) as separate tokens instead of dropping them.
    combined = config.add_flags
    long_flags: list[bytes] = []
    for tok in old_flag_tokens:
        if tok.startswith(b"-"):
            if tok not in long_flags:
                long_flags.append(tok)
            continue
        for ch in tok:
            byte_ch = bytes([ch])
            if byte_ch not in combined:
                combined += byte_ch
    parts = []
    if combined:
        parts.append(b"-" + combined)
    for lf in long_flags:
        parts.append(b"-" + lf)
    return (b" " + b" ".join(parts)) if parts else b""


def fix_line(line: bytes, config: Config) -> bytes:
    """
    Core shebang transformation logic.
    Only proceeds if the line is a valid Python shebang.
    """
    if not line.startswith(b"#!") or b"python" not in line.lower():
        return line

    style = get_shebang_style(line, config)
    flags = get_flags(line, config)
    return style + config.new_interpreter + flags + b"\n"


def is_python_candidate(path_obj: Path, config: Config) -> bool:
    """
    Determines if a file is a valid candidate for shebang fixing.
    Uses a multi-stage check:
    1. Exclusion filter (manual/named/patterns).
    2. Optional filename pattern (-t).
    3. Extension check (.py).
    4. Heuristic header check (Binary read of extensionless files).
    """
    name = path_obj.name

    # 1. Custom Exclusion Audit
    for pattern in config.custom_excludes:
        if fnmatch.fnmatch(name, pattern):
            return False

    # 2. File Pattern filtering
    if config.file_pattern:
        return fnmatch.fnmatch(name, config.file_pattern)

    # 3. Standard Python extensions
    if path_obj.suffix == ".py":
        return True

    # 4. Identification of scripts without extensions (e.g. 'my_tool')
    if not path_obj.suffix:
        try:
            # High-I/O header inspection (Increased buffer for long BUILDROOT paths)
            with open(path_obj, "rb") as f:
                header = f.read(1024)
                return header.startswith(b"#!") and b"python" in header.lower()
        except OSError:
            pass
    return False


# --- TRANSACTIONAL LOGIC ---


def process_file(file_path: Path, config: Config) -> bool:
    """
    Safe Transactional Implementation.
    Protects original data using a bit-perfect backup and atomic replacement.

    Data Flow in this function:
      1. Stat original metadata.
      2. Write bit-perfect .bak file (Mandatory safety net).
      3. Process shebang transformation in memory.
      4. Write result to hidden temporary file (@+name).
      5. Atomic swap (os.replace).
      6. Metadata restoration (copymode/utime).
      7. Cleanup backup unless -b is set.
    """
    if file_path.is_symlink():
        return True

    backup_path = file_path.with_name(f"{file_path.name}.{os.getpid()}.bak")
    temp_path: Path | None = None

    try:
        # Check whether an update is needed before creating a backup on disk.
        with open(file_path, "rb") as f:
            first_line = f.readline()
            new_first_line = fix_line(first_line, config)
            if first_line == new_first_line:
                return True

        # Phase 1: Security Setup
        original_stat = file_path.stat()
        shutil.copy2(file_path, backup_path)
        logger.debug(f"{file_path}: Established safety net (.bak)")

        # Phase 2: Processing (Closed loop)
        with open(file_path, "rb") as f:
            f.readline()  # Skip original first line already transformed above
            with tempfile.NamedTemporaryFile(
                dir=file_path.parent, prefix=f".{file_path.name}.", delete=False
            ) as g:
                temp_path = Path(g.name)
                logger.info(f"{file_path}: Updating shebang...")
                g.write(new_first_line)
                shutil.copyfileobj(f, g)  # Stream remainder of file efficiently

        # Phase 3: Committal
        # On modern systems, os.replace is atomic (File is never missing or empty).
        shutil.copymode(file_path, temp_path)  # Transfer permission bits
        os.replace(temp_path, file_path)
        temp_path = None

        # Restore timestamps if requested (preserving nanosecond resolution)
        if config.preserve_timestamps:
            os.utime(
                file_path,
                ns=(original_stat.st_atime_ns, original_stat.st_mtime_ns),
            )

        # Final cleanup of the transactional safety net
        if not config.keep_backup:
            backup_path.unlink()

        return True

    except Exception as e:  # noqa: BLE001 — trigger atomic rollback on any swap/write error
        logger.error(f"ENGINE FAILURE: {file_path}: {e}")

        # ROLLBACK ARCHITECTURE
        # If the transaction fails, we attempt to restore the original file state.
        if backup_path.exists():
            logger.warning(
                f"ROLLBACK: Attempting to restore {file_path} from safety backup..."
            )
            try:
                os.replace(backup_path, file_path)
                logger.info("ROLLBACK SUCCESSFUL: File restored to original state.")
            except OSError as roll_err:
                logger.critical(
                    f"FATAL ROLLBACK ERROR: Manual intervention required! Copy at {backup_path}: {roll_err}"
                )

        if temp_path is not None and temp_path.exists():
            temp_path.unlink()

        return False


def walk_and_process(start_path: Path, config: Config) -> int:
    """
    High-performance directory walker with pruning.

    Exclusions:
      - All hidden directories (starting with '.') are skipped.
      - Known 'Noise' directories (node_modules, build, etc.) are skipped.
      - User-defined exclusions are checked via fnmatch.
    """
    errors = 0
    start_depth = len(start_path.parts)

    for root, dirs, files in os.walk(start_path):
        root_path = Path(root)
        current_depth = len(root_path.parts) - start_depth

        # 1. Pruning: Recursive Depth Control
        if config.max_depth is not None and current_depth >= config.max_depth:
            dirs[:] = []  # Instructs os.walk to not enter subdirectories

        # 2. Pruning: Directory Name Exclusion
        if config.include_all_dirs:
            dirs[:] = [
                d
                for d in dirs
                if not any(fnmatch.fnmatch(d, p) for p in config.custom_excludes)
            ]
        else:
            dirs[:] = [
                d
                for d in dirs
                if not d.startswith(".")
                and d not in DEFAULT_EXCLUDE_DIRS
                and not any(fnmatch.fnmatch(d, p) for p in config.custom_excludes)
            ]

        # 3. File Processing loop
        for name in files:
            file_path = root_path / name
            if file_path.is_symlink():
                continue
            if is_python_candidate(file_path, config) and not process_file(
                file_path, config
            ):
                errors += 1
    return errors


# --- INTERFACE ENTRY POINT ---


def main():
    """
    Primary Entry Point.
    Maps CLI arguments to the Config dataclass and initiates the walk.
    """
    args = parse_args()

    # Process comma-separated exclusion strings into a lookup set
    custom_ex = set()
    if args.exclude:
        custom_ex = {x.strip() for x in args.exclude.split(",")}

    config = Config(
        new_interpreter=args.interpreter.encode(),
        preserve_timestamps=args.preserve,
        keep_backup=args.backup,
        keep_flags=args.keep_flags,
        add_flags=args.add_flags.encode(),
        keep_space=args.keep_space,
        file_pattern=args.file_pattern,
        max_depth=args.scope,
        custom_excludes=custom_ex,
        include_all_dirs=args.include_all_dirs,
    )

    # Core processing sequence
    exit_code = 0
    for path_str in args.paths:
        path = Path(path_str)
        if not path.exists():
            logger.warning(f"SKIPPING: {path} (Not found)")
            exit_code = 1
            continue

        if path.is_symlink():
            logger.debug(f"SKIPPING symlink: {path}")
            continue

        if path.is_file():
            # Handle explicit file paths passed on the CLI
            if is_python_candidate(path, config) and not process_file(path, config):
                exit_code = 1
        elif path.is_dir():
            # Handle recursive directory scanning
            exit_code += walk_and_process(path, config)
        else:
            logger.warning(f"SKIPPING: {path} (Invalid file type)")
            exit_code = 1

    # Exit with failure code if any file encountered an error
    sys.exit(1 if exit_code > 0 else 0)


if __name__ == "__main__":
    main()
