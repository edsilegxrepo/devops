#!/usr/bin/env python3
# ----------------------------------------------
# python_pkg_upgrader.py
# v1.1.0xg  2025/12/09  XDG / MIS Center
# ----------------------------------------------
#
"""
Objective:
    This script is a system utility designed to manage Python packages. It allows
    administrators to inspect installed packages with detailed metadata and
    perform bulk upgrades of all outdated modules.

Core Functionality:
    1. Package Listing (--list):
       - Scans all installed packages.
       - Uses the shared `python_pkg_utils` to resolve the exact on-disk location,
         version, and module type (pure Python vs. compiled extension).
       - Classifies packages as 'system', 'user', or 'custom' based on path.

    2. Bulk Upgrade (--upgrade):
       - Identifies outdated packages using `pip list --outdated`.
       - Performs a bulk upgrade of all identified packages.
       - Supports a simulation mode (--simulate) to preview changes without acting.

    3. Shared Logic:
       - Relies on `python_pkg_utils.py` for robust path resolution and common
         helper functions, ensuring consistency with `python_pkg_info.py`.
"""

import argparse
import sys
import json
import subprocess  # nosec B404
import importlib.metadata
import os

# Ensure sibling python_pkg_utils.py resolves even under `python3 -I`.
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from python_pkg_utils import resolve_package_metadata  # noqa: E402


def list_all_packages(json_output=False, check_latest=False):
    """
    Lists all installed packages with their metadata.

    Args:
        json_output (bool): If True, prints the output in JSON format.
        check_latest (bool): If True, query PyPI for each package's latest version.
    """
    # Retrieve all package distributions from the current environment.
    dists = importlib.metadata.distributions()
    package_list = []

    # Sort distributions by package name for consistent ordering (skip malformed dists without Name).
    named_dists = [d for d in dists if d.metadata.get("Name")]
    for dist in sorted(named_dists, key=lambda d: str(d.metadata.get("Name", "")).lower()):
        package_name = str(dist.metadata["Name"])
        metadata = resolve_package_metadata(package_name, check_pypi=check_latest)
        if "error" not in metadata:
            package_list.append(metadata)

    # Output the data in the specified format.
    if json_output:
        print(json.dumps(package_list, indent=4))
    else:
        # Print a formatted table for human-readable output.
        header = (
            f"{'Package':<30} {'Version':<15} {'Location':<10} {'Type':<18} {'Path'}"
        )
        print(header)
        print("=" * (len(header) + 5))
        for metadata in package_list:
            print(
                f"{metadata['package_name']:<30} {metadata['current_version']:<15} "
                f"{metadata['location_category']:<10} {metadata['module_type']:<18} "
                f"{metadata['exact_path']}"
            )


def get_outdated_packages(target_path=None):
    """
    Gets a list of outdated packages using 'pip list --outdated'.

    Args:
        target_path (str): Optional directory to inspect via '--path'.

    Returns:
        list: A list of dictionaries, where each dictionary represents an outdated package.
    """
    cmd = [sys.executable, "-m", "pip", "list", "--outdated", "--format=json"]
    if target_path:
        cmd.extend(["--path", target_path])
    try:
        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            check=True,
        )  # nosec B603
        return json.loads(result.stdout)
    except (
        subprocess.CalledProcessError,
        FileNotFoundError,
        json.JSONDecodeError,
    ) as e:
        print(f"Error checking for outdated packages: {e}", file=sys.stderr)
        return []


def _find_rpm_owned(package_names):
    """Return dict mapping package -> owning RPM for any RPM-managed packages."""
    owned = {}
    for pkg in package_names:
        meta = resolve_package_metadata(pkg, check_pypi=False)
        rpm_owner = meta.get("owning_rpm", "N/A")
        if rpm_owner not in ("N/A", "unmanaged (not owned by RPM)"):
            owned[pkg] = rpm_owner
    return owned


def upgrade_modules(simulate=False, json_output=False, target_path=None, force=False):  # pylint: disable=too-many-branches
    """
    Upgrades all installed Python modules.

    Args:
        simulate (bool): If True, lists the packages to be upgraded without performing the upgrade.
        json_output (bool): If True and in simulation mode, prints the output in JSON format.
        target_path (str): Optional. Specifies the target directory for installation.
        force (bool): Allow upgrading RPM-managed packages in place (dangerous).
    """
    outdated_packages = get_outdated_packages(target_path=target_path)

    if not outdated_packages:
        # If there are no outdated packages, inform the user and exit.
        if json_output and simulate:
            print(json.dumps([]))
        else:
            print("All packages are up to date.")
        return

    # If in simulation mode, just print the list of outdated packages.
    if simulate:
        if json_output:
            print(json.dumps(outdated_packages, indent=4))
        else:
            print(f"{'Module':<30} {'Old Version':<15} {'New Version':<15}")
            print("=" * 60)
            for package in outdated_packages:
                print(
                    f"{package['name']:<30} {package['version']:<15} "
                    f"{package['latest_version']:<15}"
                )
    else:
        # If not in simulation mode, proceed with the upgrade.
        package_names = [pkg["name"] for pkg in outdated_packages]
        if not target_path and not force:
            rpm_owned = _find_rpm_owned(package_names)
            if rpm_owned:
                print(
                    "ERROR: Refusing to pip-upgrade RPM-managed package(s) in place "
                    "(use --target <dir> or --force to override):",
                    file=sys.stderr,
                )
                for pkg, owner in sorted(rpm_owned.items()):
                    print(f"  - {pkg} (owned by {owner})", file=sys.stderr)
                sys.exit(2)
        print(f"Upgrading {len(package_names)} packages...")

        # Construct the 'pip install --upgrade' command.
        command = [sys.executable, "-m", "pip", "install", "--upgrade"]

        if target_path:
            # Let pip replace existing packages cleanly instead of deleting them before
            # install (which corrupts target_path if pip fails midway).
            command.extend(["--target", target_path])

        command.extend(package_names)

        try:
            # Merge stderr into stdout to avoid PIPE deadlock when pip emits large stderr output.
            with subprocess.Popen(
                command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
            ) as proc:  # nosec B603
                if proc.stdout:
                    for line in proc.stdout:
                        print(line, end="")
                proc.wait()

                if proc.returncode != 0:
                    raise subprocess.CalledProcessError(proc.returncode, command)

            print("\nSuccessfully upgraded all packages.")
        except subprocess.CalledProcessError as e:
            print(
                f"\nFailed to upgrade packages (exit {e.returncode}).",
                file=sys.stderr,
            )
            sys.exit(e.returncode or 1)
        except FileNotFoundError:
            print(f"Error: The command '{command[0]}' was not found.", file=sys.stderr)
            sys.exit(1)


def main():
    """
    Main function to parse arguments and execute the appropriate action.
    """
    # Set up the command-line argument parser.
    parser = argparse.ArgumentParser(
        description="A tool to list and upgrade Python modules."
    )

    # Create a mutually exclusive group for --list and --upgrade, as they cannot be used together.
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument(
        "--list", action="store_true", help="List all installed packages."
    )
    group.add_argument(
        "--upgrade", action="store_true", help="Upgrade all installed packages."
    )

    # Add optional arguments that can be used with the main commands.
    parser.add_argument(
        "--simulate",
        action="store_true",
        help="Simulate the upgrade process (only works with --upgrade).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Output the results in JSON format (works with --list or --upgrade --simulate).",
    )
    parser.add_argument(
        "--check-latest",
        action="store_true",
        help="Query PyPI for latest versions when used with --list (offline by default).",
    )
    parser.add_argument(
        "--target",
        help="Specify a target directory for the upgrade installation (works with --upgrade).",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="Allow upgrading RPM-managed packages in place (not recommended).",
    )

    # If the script is run without arguments, print the help message.
    if len(sys.argv) == 1:
        parser.print_help(sys.stderr)
        sys.exit(1)

    args = parser.parse_args()

    if args.list and args.simulate:
        parser.error("--simulate can only be used with --upgrade")

    # Call the appropriate function based on the parsed arguments.
    if args.list:
        list_all_packages(json_output=args.json, check_latest=args.check_latest)
    elif args.upgrade:
        upgrade_modules(
            simulate=args.simulate,
            json_output=args.json,
            target_path=args.target,
            force=args.force,
        )


if __name__ == "__main__":
    # This block ensures the main function is called only when the script is executed directly.
    main()
