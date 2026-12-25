#!/usr/bin/env bash
# ==============================================================================
# Library:     /opt/scripts/lib/rhel_sys.sh
# Version:     2.0.0  2026/11/18
# Standard:    DRY Architecture Framework (Enterprise Linux Domain Layer)
# Author:      DevOps Systems Administration <criticalsys.mis@gmail.com>
# Compatibility: Enterprise Linux 8, 9, 10 (RHEL, AlmaLinux, Rocky, CentOS)
# Description: Production-hardened Enterprise Linux domain library building upon
#              lib/system.sh. Supplies native package manager auto-discovery
#              (DNF/YUM), SQLite database integrity checking and WAL vacuuming,
#              and backward-compatible boot capacity helpers.
# ==============================================================================
# Note: Do not mutate caller shell options (set -e/-u/-o pipefail) or umask when sourced.

# ------------------------------------------------------------------------------
# 1. Include Guard & System Foundation Assertion
# ------------------------------------------------------------------------------
# Enterprise Linux domain layer must only be loaded via lib/system.sh auto-router
if [[ -z "${_SYSTEM_SH_LOADED:-}" ]]; then
    echo "[-] Fatal Error: rhel_sys.sh must not be sourced directly. Source lib/system.sh instead." >&2
    # shellcheck disable=SC2317 # Reached when invoked directly rather than sourced
    return 1 2>/dev/null || exit 1
fi

[[ -n "${_RHEL_SYS_LOADED:-}" ]] && return 0
_RHEL_SYS_LOADED=1

# ------------------------------------------------------------------------------
# 2. Package Manager Discovery & Metadata
# ------------------------------------------------------------------------------
# Auto-detects native package manager binary across Enterprise Linux families.
# Priority: dnf (EL8/9/10, Fedora) -> yum (EL7/legacy) -> dnf
# shellcheck disable=SC2034 # Exported for sourcing scripts
PKG_MGR="${PKG_MGR:-$(command -v dnf 2>/dev/null || command -v yum 2>/dev/null || echo "dnf")}"

# ------------------------------------------------------------------------------
# Function: get_pkg_mgr_info
# Purpose:  Discovers the active package manager executable and primary version string.
# Arguments:
#   None.
# Returns:
#   Outputs formatted package manager string (e.g. "dnf (4.14.0)").
# ------------------------------------------------------------------------------
get_pkg_mgr_info() {
    local mgr="${PKG_MGR:-dnf}"
    local ver
    ver="$("${mgr}" --version 2>/dev/null | head -n 1 || echo "Package Manager")"
    echo "${mgr} (${ver})"
}

# ------------------------------------------------------------------------------
# 3. SQLite Database Integrity Engine (RPM & DNF Databases)
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# Function: _sqlite_precheck
# Purpose:  Validates sqlite3 availability and database file existence.
# Returns:
#   0 - Ready to run SQLite operations.
#   1 - Database file missing (skip gracefully).
#   2 - sqlite3 CLI binary not installed.
# ------------------------------------------------------------------------------
_sqlite_precheck() {
    local db="$1"
    if ! command -v sqlite3 >/dev/null 2>&1; then
        echo "[-] Error: 'sqlite3' CLI utility is not installed." >&2
        return 2
    fi
    if [[ ! -f "${db}" ]]; then
        echo "[-] Notice: Database [${db}] does not exist, skipping."
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Function: sqlite_integrity_check
# Purpose:  Inspects SQLite databases for internal corruption and WAL state.
# Arguments:
#   $1 - Absolute filesystem path to the SQLite database file.
# Returns:
#   0 - Database exists and PRAGMA integrity_check passed ("ok").
#   1 - Database reported corruption or PRAGMA check failed.
#   2 - The sqlite3 CLI binary is not installed on the host.
# ------------------------------------------------------------------------------
sqlite_integrity_check() {
    local db="$1"
    local rc=0
    _sqlite_precheck "${db}" || rc=$?
    if [[ ${rc} -eq 1 ]]; then
        return 0
    elif [[ ${rc} -ne 0 ]]; then
        return ${rc}
    fi

    echo -n "    Checking integrity of [${db}]... "
    local result
    result="$(sqlite3 "${db}" 'PRAGMA integrity_check;' 2>&1 || true)"
    if [[ "${result}" == "ok" ]]; then
        echo "OK"
        if [[ -f "${db}-wal" ]]; then
            local wal_size
            wal_size="$(get_file_size "${db}-wal" || echo "unknown")"
            echo "    [i] Active WAL journal detected: [${db}-wal] (${wal_size} bytes)"
        fi
        return 0
    else
        local summary="${result//$'\n'/ | }"
        if [[ ${#summary} -gt 500 ]]; then
            summary="${summary:0:500}..."
        fi
        echo "FAILED (${summary})"
        return 1
    fi
}

# ------------------------------------------------------------------------------
# Function: sqlite_vacuum_db
# Purpose:  Checkpoints WAL journal and vacuums the target SQLite database to
#           reclaim disk space and prevent journal bloat.
#           Note: Requires free space roughly equal to DB size; callers must
#           ensure no active writers hold locks on live DBs (e.g. rpmdb.sqlite).
# Arguments:
#   $1 - Absolute filesystem path to the SQLite database file.
# Returns:
#   0 on success; 1 on failure.
# ------------------------------------------------------------------------------
sqlite_vacuum_db() {
    local db="$1"
    local rc=0
    _sqlite_precheck "${db}" || rc=$?
    if [[ ${rc} -eq 1 ]]; then
        return 0
    elif [[ ${rc} -ne 0 ]]; then
        return ${rc}
    fi

    echo -n "    Optimizing / vacuuming [${db}]... "
    local jmode
    jmode="$(sqlite3 "${db}" 'PRAGMA journal_mode;' 2>/dev/null || echo "unknown")"
    if [[ "${jmode}" == "wal" ]]; then
        sqlite3 "${db}" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null 2>&1 || true
    fi

    local result
    if result="$(sqlite3 "${db}" 'VACUUM;' 2>&1)"; then
        echo "OK"
        return 0
    else
        echo "FAILED (${result})"
        return 1
    fi
}

# ------------------------------------------------------------------------------
# 4. Backward Compatibility Storage Helper
# ------------------------------------------------------------------------------
# ------------------------------------------------------------------------------
# Function: check_boot_capacity
# Purpose:  Verifies available storage space on /boot to prevent ENOSPC during
#           kernel installations and dracut initramfs generation.
# Arguments:
#   $1 (Optional) - Minimum threshold in megabytes (default: 100).
# Returns:
#   0 if space >= threshold; 1 if space < threshold or capacity check fails.
# ------------------------------------------------------------------------------
check_boot_capacity() {
    local min_free_mb="${1:-100}"
    local boot_path="/boot"
    [[ -d "${boot_path}" ]] || boot_path="/"

    local free_mb
    if ! free_mb="$(get_free_mb "${boot_path}")" || [[ ! "${free_mb}" =~ ^[0-9]+$ ]]; then
        echo "[!] WARNING: Unable to determine free space on ${boot_path}." >&2
        return 1
    fi

    if [[ ${free_mb} -lt ${min_free_mb} ]]; then
        echo "[!] WARNING: ${boot_path} filesystem has only ${free_mb} MB free (minimum recommended: ${min_free_mb} MB)!" >&2
        echo "    Low storage on ${boot_path} may cause initramfs generation to fail during kernel transactions." >&2
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Function: get_default_boot_kernel
# Purpose:  Resolves the current default boot kernel version string.
# ------------------------------------------------------------------------------
get_default_boot_kernel() {
    local default_kernel=""
    local default_kernel_path=""

    if command -v grubby > /dev/null 2>&1; then
        default_kernel_path="$(grubby --default-kernel 2> /dev/null || true)"
        if [[ "${default_kernel_path}" == /boot/vmlinuz-* ]]; then
            default_kernel="${default_kernel_path#/boot/vmlinuz-}"
        fi
    fi

    if [[ -z "${default_kernel}" ]]; then
        default_kernel="$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core 2> /dev/null | sort -V | tail -n 1 || true)"
        if [[ -z "${default_kernel}" ]]; then
            default_kernel="$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel 2> /dev/null | sort -V | tail -n 1 || true)"
        fi
    fi

    echo "${default_kernel}"
}
