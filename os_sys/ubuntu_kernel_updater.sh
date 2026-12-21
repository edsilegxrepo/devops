#!/bin/bash
# ----------------------------------------
# /opt/scripts/ubuntu_kernel_updater.sh
# v1.1.0xg  2026/11/06  XDG / MIS Center
# ----------------------------------------

# ==============================================================================
# SUMMARY:
# ------------------------------------------------------------------------------
# Hardened Automated Mainline Kernel Deployment Script (Enterprise Edition)
# Designed for maximum safety: Atomic operations, isolated sandboxing, & strict checks.
# Supports:
#   -h, --help        : Display this structural system help documentation matrix.
#   -f, --force       : Force re-installation of a non-active kernel already on disk and bypass disk capacity warnings (refuses overwriting the running kernel's live /lib/modules).
#   --purge-list      : Safely list redundant custom mainline and packaged distribution kernels eligible for removal.
#   --purge           : Safely remove redundant older custom mainline kernels and older packaged distribution kernels (keeps current active and latest packaged distribution kernel).
#   --detect          : Scan system and print all operations that would be performed without executing writes or deletions (dry-run).
#
# Foundation Library:
#   Sourced from lib/system.sh (auto-routing to lib/debian_sys.sh) for centralized
#   logging, root enforcement, OS validation, version sort detection, storage
#   capacity safeguards, 4-point APT/dpkg lock inspection, GRUB recovery hardening,
#   and boot symlink synchronization.
#
# PURGE MODULE OVERVIEW:
# ------------------------------------------------------------------------------
# Objectives:
#   Reclaim disk space in /boot, /lib/modules, and /usr/src by safely removing
#   obsolete kernels. It cleans both "custom mainline" (untracked by dpkg) 
#   and "packaged distribution" (tracked by dpkg/apt) kernel environments.
#
# Core Safety Mandates:
#   1. NEVER purge the currently booted active runtime kernel (uname -r).
#   2. ALWAYS preserve the latest official packaged distribution kernel as a 
#      failsafe fallback boot option.
#
# Core Components & Logic Flow:
#   1. Packaged Kernel Sweep:
#      Queries dpkg-query for installed 'linux-image-' packages.
#      Extracts version numbers and sorts them using linux-version (or sort -V).
#      Isolates the newest distribution version and the active kernel.
#      Identifies all other older packaged versions as eligible for purging.
#
#   2. Custom Mainline Sweep (Direct Filesystem Deletions):
#      Scans /lib/modules/* directory structures.
#      Matches active and package ownership (via dpkg-query -S on /usr/lib/modules
#      and /lib/modules, plus PACKAGED_KERNELS).
#      Directly deletes custom compiled or downloaded kernel artifacts 
#      from /boot, /lib/modules, and /usr/src/ headers if untracked.
#
#   3. Packaged Distribution Sweep (APT Package Management):
#      Queries all packages (images, headers, modules, tools) ending with
#      eligible versions and gathers their names.
#      Ensures shared base headers (e.g. linux-headers-<ver>) are only purged
#      if no other flavored kernel (like lowlatency) of that version is left.
#      Waits for lock-frontend if held, calculates reclaimed MB, and
#      executes non-interactive apt-get purge followed by autoremove.
#
# Data Flows:
#   [System State: uname -r & dpkg] ---> [Identify Active & Latest Fallback]
#                                                    |
#                                     +--------------+--------------+
#                                     |                             |
#                              (Untracked/Custom)            (Tracked/Packaged)
#                                     v                             v
#                            [Direct rm cleanup]           [Resolve dependencies]
#                                     |                             |
#                                     +--------------+--------------+
#                                                    v
#                                           [update-grub rebuild]
# ==============================================================================
set -euo pipefail
umask 022

MAINLINE_INDEX_URL="https://kernel.ubuntu.com/mainline/"
LOG_FILE="/var/log/kernel_updater.log"
CURL_OPTS=(-sSf --connect-timeout 15 --speed-limit 10240 --speed-time 30 --max-time 900 --retry 5 --retry-delay 3 --retry-all-errors)
PROBE_CURL_OPTS=(-sSf --connect-timeout 15 --max-time 30 --retry 2 --retry-delay 2)

# ==============================================================================
# ENVIRONMENT & FOUNDATION LIBRARY INITIALIZATION
# ------------------------------------------------------------------------------
# Sources the shared Debian/Ubuntu foundation library for logging, storage safety,
# lock management, GRUB bootloader hardening, and kernel symlink synchronization.
# ==============================================================================
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
LIB_SYSTEM="${SCRIPT_DIR}/lib/system.sh"
[[ -f "${LIB_SYSTEM}" ]] || LIB_SYSTEM="/opt/scripts/lib/system.sh"
if [[ ! -f "${LIB_SYSTEM}" ]]; then
    echo "[-] Fatal Error: Universal system foundation library not found at ${LIB_SYSTEM}" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "${LIB_SYSTEM}"

# Initialize logging architecture
init_system_logging "${LOG_FILE}"

# ==============================================================================
# UTILITY: HELP MATRIX DISPLAY
# ------------------------------------------------------------------------------
# Objective: Print syntax, arguments, options, and file paths to the user.
# ==============================================================================
# Explicit Help Documentation Matrix Block
show_help() {
    cat << EOF
Usage: sudo $(basename "$0") [OPTIONS]

Hardened Automated Mainline Kernel Deployment Utility for Linux Mint / Ubuntu.
Manages cutting-edge upstream kernels safely outside the native APT package database.

Options:
  -h, --help        Show this help message layout matrix and exit.
  -f, --force       Force the system to re-download, unpack, and reinstall a
                    non-active latest upstream kernel already on disk, or bypass
                    pre-flight storage capacity warnings. (Refuses overwriting
                    the currently running kernel's live /lib/modules tree.)
  --purge-list      Scan the system and securely display older custom mainline 
                    kernels and older packaged distribution kernels eligible for removal.
  --purge           Safely remove redundant older custom mainline kernels and older 
                    packaged distribution kernels. Automatically preserves the currently 
                    active running kernel and the latest packaged distribution kernel.
  --detect          Scan system and print all operations that would be performed,
                    without executing any writes, installations, or deletions (dry-run).

Notes:
  This script must be executed with root privileges (sudo).
  Log configurations are written concurrently to: $LOG_FILE
EOF
}

# ==============================================================================
# COMPONENT: INPUT VALIDATION & PARSING
# ------------------------------------------------------------------------------
# Configures initial control flags based on command line options.
# Constraints: Supports combining compatible flags; rejects unknown/conflicting flags.
# ==============================================================================
# Parse CLI parameters safely (reject unknown/extra arguments and conflicting flags)
FORCE_INSTALL=false
PURGE_LIST=false
PURGE_EXECUTE=false
DETECT_MODE=false

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            show_help
            exit 0
            ;;
        -f|--force)
            FORCE_INSTALL=true
            shift
            ;;
        --purge-list)
            PURGE_LIST=true
            shift
            ;;
        --purge)
            PURGE_EXECUTE=true
            shift
            ;;
        --detect)
            DETECT_MODE=true
            shift
            ;;
        *)
            echo "[-] Usage Error: Unknown argument '$1'" >&2
            show_help >&2
            exit 1
            ;;
    esac
done

if [ "$PURGE_LIST" = true ] && [ "$PURGE_EXECUTE" = true ]; then
    echo "[-] Usage Error: --purge-list and --purge are mutually exclusive." >&2
    exit 1
fi

# ==============================================================================
# COMPONENT: ENVIRONMENT & PRIVILEGE VERIFICATION
# ------------------------------------------------------------------------------
# Enforces system administration execution privileges, validates OS compatibility,
# and validates log write-access.
# ==============================================================================
# Ensure script is executed with root privileges
require_root

# Ensure running on a supported Ubuntu, Debian, or Linux Mint distribution
validate_debian_os

# Verify required CLI tools up front before downloading or modifying anything
verify_dependencies curl dpkg-deb dpkg-query sha256sum awk depmod update-initramfs update-grub

# Ensure log file exists with restricted permissions (0640)
if [[ ! -e "$LOG_FILE" ]]; then
    install -m 0640 /dev/null "$LOG_FILE"
else
    chmod 0640 "$LOG_FILE" 2>/dev/null || true
fi

# Enforce script-wide exclusive locking to prevent concurrent executions
exec 9>/run/kernel_updater.lock
if ! flock -n 9; then
    log_error "Another instance of $(basename "$0") is currently running. Aborting."
    exit 1
fi

# Detect version sort command globally
resolve_version_sort_cmd

# ==============================================================================
# COMPONENT: FILESYSTEM STORAGE & LOCK SAFETY CONSTANTS
# ------------------------------------------------------------------------------
# Aligned with DRY Architecture Framework & dnf_check.sh safety standards:
# Storage capacity metrics, lock contention inspection, GRUB hardening,
# and boot symlink management are provided by lib/system.sh and lib/debian_sys.sh.
# ==============================================================================
BOOT_MIN_FREE_MB=150
ROOT_MIN_FREE_MB=2560

# ==============================================================================
# SAFELY MANAGE PURGES (IF REQUESTED)
# ==============================================================================
if [ "$PURGE_LIST" = true ] || [ "$PURGE_EXECUTE" = true ] || [ "$DETECT_MODE" = true ]; then
    CURRENT_ACTIVE=$(uname -r)
    if [ -z "$CURRENT_ACTIVE" ]; then
        log_error "Failed to retrieve the active booted kernel version string via uname -r. Aborting to prevent deletion risk."
        exit 1
    fi
    # ==========================================================================
    # SCAN EXECUTION ROUTINE
    # --------------------------------------------------------------------------
    # Scan the system modules tree and packages to find redundant kernels.
    # Data flow: scans directories under /lib/modules and queries installed packages.
    # ==========================================================================
    boot_path="/boot"
    [[ -d "${boot_path}" ]] || boot_path="/"
    log_info "Current filesystem metrics:"
    log_info "  -> Root (/) : $(get_partition_summary "/")"
    log_info "  -> Boot     : $(get_partition_summary "${boot_path}")"

    if [ "$DETECT_MODE" = true ]; then
        log_info "[DETECT] Scanning system for custom mainline and packaged distribution kernel instances..."
    else
        log_info "Scanning system for custom mainline and deletion/packaged distribution kernel instances..."
    fi
    
    FOUND_ANY=false
    
    # Helper: Determine if a /lib/modules/<ver> directory is owned by dpkg (usrmerge-safe)
    is_packaged_module_dir() {
        local ver="$1"
        if dpkg-query -S "/usr/lib/modules/${ver}" >/dev/null 2>&1 || \
           dpkg-query -S "/lib/modules/${ver}" >/dev/null 2>&1; then
            return 0
        fi
        local pkg_ver
        for pkg_ver in "${PACKAGED_KERNELS_ARR[@]}"; do
            if [[ "${pkg_ver}" == "${ver}" ]]; then
                return 0
            fi
        done
        return 1
    }

    # 1. Identify packaged distribution kernels to purge (keeping latest, active, and held packages)
    PACKAGED_KERNELS_RAW=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | \
        sed -nr 's/^([ih])i  linux-image-(unsigned-)?([0-9]+\.[0-9]+\.[0-9]+.*)/\1 \3/p' || true)

    PACKAGED_HELD_KERNELS=()
    PACKAGED_ALL_UNSORTED=()
    while read -r st kver; do
        [ -n "${kver:-}" ] || continue
        PACKAGED_ALL_UNSORTED+=("$kver")
        if [[ "$st" == "h" ]]; then
            PACKAGED_HELD_KERNELS+=("$kver")
        fi
    done <<< "$PACKAGED_KERNELS_RAW"

    PACKAGED_KERNELS=""
    if [ ${#PACKAGED_ALL_UNSORTED[@]} -gt 0 ]; then
        PACKAGED_KERNELS=$(printf "%s\n" "${PACKAGED_ALL_UNSORTED[@]}" | "${SORT_CMD[@]}" | uniq)
    fi

    PACKAGED_KERNELS_ARR=()
    if [ -n "$PACKAGED_KERNELS" ]; then
        mapfile -t PACKAGED_KERNELS_ARR <<< "$PACKAGED_KERNELS"
    fi

    # Extract newest packaged version string
    LATEST_PACKAGED_KERNEL=""
    if [ ${#PACKAGED_KERNELS_ARR[@]} -gt 0 ]; then
        LATEST_PACKAGED_KERNEL="${PACKAGED_KERNELS_ARR[${#PACKAGED_KERNELS_ARR[@]}-1]}"
    fi

    # Select packaged kernels that are eligible for purging (not latest, active, or held)
    PACKAGED_KERNELS_TO_PURGE=()
    for kver in "${PACKAGED_KERNELS_ARR[@]}"; do
        if [ "$kver" = "$LATEST_PACKAGED_KERNEL" ]; then continue; fi
        if [ "$kver" = "$CURRENT_ACTIVE" ]; then continue; fi
        is_held=false
        for hkver in "${PACKAGED_HELD_KERNELS[@]}"; do
            if [ "$hkver" = "$kver" ]; then
                is_held=true
                break
            fi
        done
        if [ "$is_held" = true ]; then
            log_info "Preserving held packaged kernel: $kver"
            continue
        fi
        PACKAGED_KERNELS_TO_PURGE+=("$kver")
    done

    # Identify the newest custom mainline kernel to protect it from purging
    custom_versions=()
    for dir in /lib/modules/*; do
        [ -d "$dir" ] && [ ! -L "$dir" ] || continue
        cver=$(basename "$dir")
        [[ "$cver" =~ ^[0-9][0-9a-zA-Z.-]+$ ]] || continue
        is_packaged_module_dir "$cver" && continue
        custom_versions+=("$cver")
    done

    latest_custom_kernel=""
    if [ ${#custom_versions[@]} -gt 0 ]; then
        latest_custom_kernel=$(printf "%s\n" "${custom_versions[@]}" | "${SORT_CMD[@]}" | tail -n1)
    fi

    # Warn about orphaned /boot/vmlinuz-* images lacking a /lib/modules/<ver> directory
    for vml in /boot/vmlinuz-*; do
        [ -f "$vml" ] && [ ! -L "$vml" ] || continue
        vml_ver=$(basename "$vml")
        vml_ver="${vml_ver#vmlinuz-}"
        if [[ ! -d "/lib/modules/${vml_ver}" ]]; then
            log_warn "Orphaned boot image detected without /lib/modules/${vml_ver}: ${vml}"
        fi
    done

    # Build list of custom kernels eligible for purging
    CUSTOM_KERNELS_TO_PURGE=()
    CUSTOM_KERNELS_KEPT=()
    for mod_dir in /lib/modules/*; do
        [ -d "$mod_dir" ] && [ ! -L "$mod_dir" ] || continue
        kver=$(basename "$mod_dir")

        # RULE 1: Never target the active running kernel
        if [ "$kver" = "$CURRENT_ACTIVE" ]; then
            CUSTOM_KERNELS_KEPT+=("$kver")
            continue
        fi

        # RULE 2: Protect distribution kernels (usrmerge-safe dpkg check + PACKAGED_KERNELS)
        if is_packaged_module_dir "$kver"; then continue; fi

        # RULE 4: Protect the newest custom mainline kernel (even if not booted yet)
        if [ "$kver" = "$latest_custom_kernel" ]; then
            CUSTOM_KERNELS_KEPT+=("$kver")
            continue
        fi

        CUSTOM_KERNELS_TO_PURGE+=("$kver")
    done

    # 2. Scan and handle custom, untracked kernels
    for kver in "${CUSTOM_KERNELS_TO_PURGE[@]}"; do
        FOUND_ANY=true

        if [ "$PURGE_LIST" = true ]; then
            log_warn "ELIGIBLE FOR PURGE: Custom Kernel [ $kver ]"
        fi

        if [ "$DETECT_MODE" = true ]; then
            log_info "[DETECT] Would purge custom kernel components for version: $kver"
        fi

        if [ "$PURGE_EXECUTE" = true ]; then
            log_warn "Crucial Step: Purging custom kernel components for version: $kver"

            # RULE 3: Strict parameter boundary checks before any deletions
            if [ -n "$kver" ] && [ "${#kver}" -gt 6 ] && [[ "$kver" =~ ^[0-9][0-9a-zA-Z.-]+$ ]]; then
                rm -f "/boot/vmlinuz-$kver"
                rm -f "/boot/initrd.img-$kver"
                rm -f "/boot/System.map-$kver"
                rm -f "/boot/config-$kver"
                rm -rf "/lib/modules/$kver"
                rm -rf "/usr/src/linux-headers-$kver"

                # Also remove the untracked mainline base headers dir (e.g. linux-headers-7.3.7-070307)
                # if no remaining kept/active/packaged kernel shares it and dpkg does not own it.
                base_kver="${kver%-*}"
                if [ -n "$base_kver" ] && [ "$base_kver" != "$kver" ] && [ "${#base_kver}" -gt 6 ] && [[ "$base_kver" =~ ^[0-9][0-9a-zA-Z.-]+$ ]]; then
                    base_in_use=false
                    for kept in "${CUSTOM_KERNELS_KEPT[@]}" "${PACKAGED_KERNELS_ARR[@]}" "$CURRENT_ACTIVE"; do
                        if [[ "$kept" == "${base_kver}-"* || "$kept" == "$base_kver" ]]; then
                            base_in_use=true
                            break
                        fi
                    done
                    if [ "$base_in_use" = false ] && [ -d "/usr/src/linux-headers-${base_kver}" ] && \
                       ! dpkg-query -S "/usr/src/linux-headers-${base_kver}" >/dev/null 2>&1; then
                        rm -rf "/usr/src/linux-headers-${base_kver}"
                    fi
                fi
            else
                log_error "Security Warning: Aborting delete due to unsafe, truncated, or malformed version string: '$kver'."
                exit 1
            fi
        fi
    done
    
    # 3. Handle eligible packaged distribution kernels
    # Resolves all associated packages (images, headers, modules) for old packaged versions
    PACKAGES_TO_PURGE=()
    if [ ${#PACKAGED_KERNELS_TO_PURGE[@]} -gt 0 ]; then
        FOUND_ANY=true
        for kver in "${PACKAGED_KERNELS_TO_PURGE[@]}"; do
            if [ "$PURGE_LIST" = true ]; then
                log_warn "ELIGIBLE FOR PURGE: Packaged Kernel [ $kver ]"
            fi
            
            if [ "$DETECT_MODE" = true ]; then
                log_info "[DETECT] Would purge packaged kernel: $kver"
            fi
            
            if [ "$PURGE_EXECUTE" = true ] || [ "$DETECT_MODE" = true ]; then
                # Find packages matching the flavor version (e.g. linux-*-6.8.0-120-generic)
                pkgs=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' "linux-*-$kver" 2>/dev/null | awk '$1 !~ /^u/ {print $2}' || true)
                for pkg in $pkgs; do
                    PACKAGES_TO_PURGE+=("$pkg")
                done
                
                # Check if we can also purge the base non-flavour version (e.g. linux-*-6.8.0-120)
                # Ensure we do not break shared base version headers for other flavors still installed
                base_ver=$(echo "$kver" | cut -d- -f1,2)
                if [ -n "$base_ver" ]; then
                    other_flavor_installed=false
                    for other_kver in $PACKAGED_KERNELS; do
                        if [ "$other_kver" = "$kver" ]; then continue; fi
                        if [[ "$other_kver" == "${base_ver}-"* || "$other_kver" == "${base_ver}" ]]; then
                            other_flavor_installed=true
                            break
                        fi
                    done
                    if [ "$other_flavor_installed" = false ]; then
                        base_pkgs=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' "linux-*-$base_ver" 2>/dev/null | awk '$1 !~ /^u/ {print $2}' || true)
                        for pkg in $base_pkgs; do
                            PACKAGES_TO_PURGE+=("$pkg")
                        done
                    fi
                fi
            fi
        done
    fi
    
    # Calculate reclaimed space for packaged kernels
    FREED_MB=0
    if [ ${#PACKAGES_TO_PURGE[@]} -gt 0 ]; then
        total_kb=$(dpkg-query -W -f='${Installed-Size}\n' "${PACKAGES_TO_PURGE[@]}" 2>/dev/null | awk '{sum+=$1} END {print sum+0}')
        if [ -n "$total_kb" ] && [ "$total_kb" -gt 0 ]; then
            FREED_MB=$((total_kb / 1024))
        fi
    fi
    
    if [ "$DETECT_MODE" = true ] && [ ${#PACKAGES_TO_PURGE[@]} -gt 0 ]; then
        log_info "[DETECT] Would purge packages: ${PACKAGES_TO_PURGE[*]}"
        log_info "[DETECT] Would run apt-get autoremove --purge -y after purging packaged kernels."
        if [ "$FREED_MB" -gt 0 ]; then
            log_info "[DETECT] Purge would reclaim approximately ${FREED_MB} MB of disk space."
        fi
    fi
    
    if [ "$DETECT_MODE" = true ] && [ "$FOUND_ANY" = true ]; then
        harden_grub_config "$DETECT_MODE"
        log_info "[DETECT] Would update system boot symlinks"
        log_info "[DETECT] Would rebuild system bootloader layout configuration maps (update-grub)"
    fi
    
    # Exit if no eligible kernels were found
    if [ "$FOUND_ANY" = false ]; then
        if [ "$DETECT_MODE" = true ]; then
            log_info "[DETECT] No redundant custom or packaged kernels detected for purging."
        else
            log_info "No redundant custom or packaged kernels detected on this system."
            exit 0
        fi
    fi
    
    # ==========================================================================
    # PURGE TRANSACTION EXECUTION
    # --------------------------------------------------------------------------
    # Conducts non-interactive deletion of resolved packages and updates boot options.
    # ==========================================================================
    if [ "$PURGE_EXECUTE" = true ]; then
        if [ ${#PACKAGES_TO_PURGE[@]} -gt 0 ]; then
            # Comprehensive lock & concurrency check with timeout and process diagnostics
            inspect_and_wait_for_package_locks 120 "$DETECT_MODE"
 
            # Report estimated disk space to be reclaimed
            if [ "$FREED_MB" -gt 0 ]; then
                log_info "This purge will reclaim approximately ${FREED_MB} MB of disk space."
            fi
 
            log_warn "Crucial Step: Purging packaged kernel packages: ${PACKAGES_TO_PURGE[*]}"
            DEBIAN_FRONTEND=noninteractive apt-get "${DEFAULT_APT_OPTS[@]}" purge "${PACKAGES_TO_PURGE[@]}"
            log_info "Running autoremove to clean up unused dependencies..."
            DEBIAN_FRONTEND=noninteractive apt-get "${DEFAULT_APT_OPTS[@]}" autoremove --purge
        fi
        
        harden_grub_config "$DETECT_MODE"
        update_boot_symlinks
        log_info "Rebuilding system bootloader layout configuration maps..."
        update-grub 9>&-
        echo "=========================================================================="
        log_info "Selected custom and packaged kernel configurations successfully purged!"
        echo "=========================================================================="
        boot_path="/boot"
        [[ -d "${boot_path}" ]] || boot_path="/"
        log_info "Post-purge filesystem metrics:"
        log_info "  -> Root (/) : $(get_partition_summary "/")"
        log_info "  -> Boot     : $(get_partition_summary "${boot_path}")"
    fi
    
    if [ "$DETECT_MODE" = false ] || [ "$PURGE_LIST" = true ] || [ "$PURGE_EXECUTE" = true ]; then
        exit 0
    fi
fi

# ==============================================================================
# COMPONENT: MAINLINE DEPLOYMENT PIPELINE
# ------------------------------------------------------------------------------
# Downloads and installs the latest stable upstream mainline kernel.
# ==============================================================================
# STANDARD REPO IMPLEMENTATION PIPELINE
if [ "$DETECT_MODE" = true ]; then
    log_info "[DETECT] Initializing dry mainline kernel deployment pipeline..."
else
    log_info "Initializing hardened kernel deployment pipeline..."
fi

# 1. Package Manager Lock Inspection & Storage Capacity Verification
# Objective: Prevent concurrent transaction collisions and verify filesystem headroom.
inspect_and_wait_for_package_locks 120 "$DETECT_MODE"
check_storage_capacity "${ROOT_MIN_FREE_MB}" "${BOOT_MIN_FREE_MB}" "${FORCE_INSTALL}" "${DETECT_MODE}" "$(basename "$0")" "$(basename "$0") --purge"

if [ "$DETECT_MODE" = false ]; then
    # 2. Secure Staging Allocation
    # Creates isolated sandbox directories for files downloading and extraction.
    STAGE_DIR=$(mktemp -d -t kernel-updater.XXXXXX)
    DOWNLOAD_DIR="${STAGE_DIR}/downloads"
    EXTRACT_DIR="${STAGE_DIR}/extracted"
    mkdir -p "$DOWNLOAD_DIR" "$EXTRACT_DIR"

    # Cleanup & rollback trap to remove staging/temp files, restore overwritten dirs,
    # and repair boot symlinks if deployment fails before commit.
    DEPLOY_COMMITTED=false
    SYMLINKS_UPDATED=false
    DEPLOYED_PATHS=()
    BACKUP_DIRS=()
    # shellcheck disable=SC2329 # Invoked indirectly via trap
    cleanup() {
        local exit_code=$?
        trap - EXIT INT TERM
        if [[ "${DEPLOY_COMMITTED}" == "false" ]]; then
            if [[ ${#DEPLOYED_PATHS[@]} -gt 0 || ${#BACKUP_DIRS[@]} -gt 0 ]]; then
                log_warn "Deployment did not complete cleanly (exit ${exit_code}); rolling back changes..."
                local p
                for p in "${DEPLOYED_PATHS[@]}"; do
                    rm -rf "${p}" 2>/dev/null || true
                done
                local entry bak orig
                for entry in "${BACKUP_DIRS[@]}"; do
                    bak="${entry%%:*}"
                    orig="${entry#*:}"
                    if [[ -e "${bak}" ]]; then
                        rm -rf "${orig}" 2>/dev/null || true
                        mv -T "${bak}" "${orig}" 2>/dev/null || true
                    fi
                done
                if [[ "${SYMLINKS_UPDATED}" == "true" ]]; then
                    update_boot_symlinks || true
                fi
            fi
        else
            local entry bak
            for entry in "${BACKUP_DIRS[@]}"; do
                bak="${entry%%:*}"
                rm -rf "${bak}" 2>/dev/null || true
            done
        fi
        log_info "Cleaning up secure staging directories..."
        rm -rf "$STAGE_DIR"
        exit "$exit_code"
    }
    trap cleanup EXIT INT TERM

    cd "$DOWNLOAD_DIR"
fi

# 3. Stable Kernel Auto-Detection & Asset Discovery
# Queries Ubuntu mainline index and resolves the newest non-RC version with valid amd64 .deb builds.
log_info "Auto-detecting latest stable upstream kernel..."
MAINLINE_INDEX_PAYLOAD=$(curl "${PROBE_CURL_OPTS[@]}" "$MAINLINE_INDEX_URL" 2>/dev/null || true)
if [ -z "$MAINLINE_INDEX_PAYLOAD" ]; then
    log_error "Network Error: Unable to reach Ubuntu mainline index at ${MAINLINE_INDEX_URL}."
    exit 1
fi

CANDIDATE_VERSIONS=$(grep -oE 'v[0-9]+\.[0-9]+[^"/ ]*' <<< "$MAINLINE_INDEX_PAYLOAD" | \
    grep -vE '(-rc|-git|-wip)' | \
    sort -V | \
    uniq | \
    tac | \
    head -n 10 || true)

if [ -z "$CANDIDATE_VERSIONS" ]; then
    log_error "Failed to parse latest stable version string safely from ${MAINLINE_INDEX_URL}."
    exit 1
fi

LATEST_VERSION=""
BASE_URL=""
IMAGE_DEB_NAME=""
MODULES_DEB_NAME=""
HEADERS_GEN_DEB_NAME=""
HEADERS_ALL_DEB_NAME=""
DOWNLOADS_TO_BE_DONE=()
TARGET_KVER=""
TARGET_BASE=""

while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    cand_url="https://kernel.ubuntu.com/mainline/${candidate}/amd64"
    cand_payload=$(curl "${PROBE_CURL_OPTS[@]}" "$cand_url/" 2>/dev/null || true)
    if [ -z "$cand_payload" ]; then
        log_warn "Skipping ${candidate}: amd64 build directory is not available yet."
        continue
    fi

    cand_files=$(grep -oE 'linux-[a-zA-Z0-9_.~+-]+\.deb' <<< "$cand_payload" | sort -u || true)
    if [ -z "$cand_files" ]; then
        log_warn "Skipping ${candidate}: amd64 directory contains no valid Debian packages."
        continue
    fi

    c_img=""
    c_mod=""
    c_hgen=""
    c_hall=""
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        [[ "$file" == *dbg* || "$file" == *64k* || "$file" == *lowlatency* || "$file" == *dkms* ]] && continue
        if [[ -z "$c_img" && "$file" =~ ^linux-image-(unsigned-)?[0-9][0-9a-zA-Z.~+-]*-generic_[0-9a-zA-Z.~+-]+_amd64\.deb$ ]]; then
            c_img="$file"
        elif [[ -z "$c_mod" && "$file" =~ ^linux-modules-[0-9][0-9a-zA-Z.~+-]*-generic_[0-9a-zA-Z.~+-]+_amd64\.deb$ ]]; then
            c_mod="$file"
        elif [[ -z "$c_hgen" && "$file" =~ ^linux-headers-[0-9][0-9a-zA-Z.~+-]*-generic_[0-9a-zA-Z.~+-]+_amd64\.deb$ ]]; then
            c_hgen="$file"
        elif [[ -z "$c_hall" && "$file" =~ ^linux-headers-[0-9][0-9a-zA-Z.~+-]*_[0-9a-zA-Z.~+-]+_all\.deb$ ]]; then
            c_hall="$file"
        fi
    done <<< "$cand_files"

    if [[ -n "$c_img" && -n "$c_mod" && -n "$c_hgen" && -n "$c_hall" ]]; then
        LATEST_VERSION="$candidate"
        BASE_URL="$cand_url"
        IMAGE_DEB_NAME="$c_img"
        MODULES_DEB_NAME="$c_mod"
        HEADERS_GEN_DEB_NAME="$c_hgen"
        HEADERS_ALL_DEB_NAME="$c_hall"
        DOWNLOADS_TO_BE_DONE=("$c_img" "$c_mod" "$c_hgen" "$c_hall")
        # Extract exact kernel ABI string (e.g. linux-modules-7.3.10-070310-generic_... -> 7.3.10-070310-generic)
        TARGET_KVER="${c_mod#linux-modules-}"
        TARGET_KVER="${TARGET_KVER%%_*}"
        TARGET_BASE="${TARGET_KVER%-*}"
        break
    else
        log_warn "Skipping ${candidate}: incomplete amd64 generic Debian package set."
    fi
done <<< "$CANDIDATE_VERSIONS"

if [ -z "$LATEST_VERSION" ] || [ -z "$TARGET_KVER" ]; then
    log_error "Failed to find any recent stable mainline release with a complete amd64 build."
    exit 1
fi

log_info "Latest stable version detected: ${LATEST_VERSION} (target ABI: ${TARGET_KVER})"

# 4. Version Check (exact ABI match avoids substring collisions and .0 release mismatches)
CURRENT_KERNEL=$(uname -r)
if [[ "$CURRENT_KERNEL" == "$TARGET_KVER" ]]; then
    if [ "$FORCE_INSTALL" = true ]; then
        if [ "$DETECT_MODE" = true ]; then
            log_warn "[DETECT] System is already running ${CURRENT_KERNEL}; live /lib/modules/${TARGET_KVER} overwrite is blocked for safety."
            exit 0
        else
            log_error "Safety Guard: Refusing to overwrite active running kernel modules at /lib/modules/${TARGET_KVER} even with --force."
            exit 1
        fi
    else
        if [ "$DETECT_MODE" = true ]; then
            log_info "[DETECT] System is already running ${CURRENT_KERNEL}. No deployment would be performed."
            exit 0
        else
            log_warn "System is already running ${CURRENT_KERNEL}. Aborting safely."
            exit 0
        fi
    fi
fi

mark_reboot_required() {
    local kver="$1"
    if [[ -n "${kver}" && "${kver}" != "$(uname -r)" ]]; then
        printf '*** System restart required ***\n' > /run/reboot-required
        if ! grep -qxF "linux-image-${kver}" /run/reboot-required.pkgs 2>/dev/null; then
            printf 'linux-image-%s\n' "${kver}" >> /run/reboot-required.pkgs
        fi
    fi
}

# Check if exact target ABI is already installed on disk (e.g. pending reboot)
INSTALLED_FILE="/boot/vmlinuz-${TARGET_KVER}"
if [ -f "$INSTALLED_FILE" ] && [ ! -L "$INSTALLED_FILE" ]; then
    if [ "$FORCE_INSTALL" = true ]; then
        if [ "$DETECT_MODE" = true ]; then
            log_info "[DETECT] Kernel ${TARGET_KVER} is already installed on disk, but --force was detected. Would proceed with reinstall..."
        else
            log_warn "Kernel ${TARGET_KVER} is already installed on disk, but --force was detected. Proceeding with reinstall..."
        fi
    else
        if [ "$DETECT_MODE" = true ]; then
            log_info "[DETECT] Kernel ${TARGET_KVER} is already installed on disk (found: $(basename "$INSTALLED_FILE")) but not yet active."
            log_info "[DETECT] System reboot is required to activate. No deployment would be performed."
            exit 0
        else
            inst_base="$(basename "$INSTALLED_FILE")"
            mark_reboot_required "${inst_base#vmlinuz-}"
            log_warn "Kernel ${TARGET_KVER} is already installed on disk (found: ${inst_base}) but not yet active."
            log_warn "Please run 'sudo reboot' to activate the new kernel. Aborting safely."
            exit 0
        fi
    fi
fi

# 5. Asset URL Discovery Summary
if [ "$DETECT_MODE" = true ]; then
    log_info "[DETECT] Resolved remote asset registry matrix at ${BASE_URL}..."
else
    log_info "Resolved remote asset registry matrix at ${BASE_URL}..."
fi

if [ "$DETECT_MODE" = true ]; then
    log_info "[DETECT] Would download core components:"
    for file in "${DOWNLOADS_TO_BE_DONE[@]}"; do
        log_info "[DETECT]   -> $file"
    done
    log_info "[DETECT] Would verify SHA256 checksums from ${BASE_URL}/CHECKSUMS"
    log_info "[DETECT] Would unpack architectures into a temporary secure staging workspace."
    log_info "[DETECT] Would deploy system modules to: /lib/modules/${TARGET_KVER}"
    log_info "[DETECT] Would deploy development headers to: /usr/src/linux-headers-${TARGET_BASE} and /usr/src/linux-headers-${TARGET_KVER}"
    log_info "[DETECT] Would atomically deploy kernel images to: /boot"
    log_info "[DETECT] Would run depmod -a ${TARGET_KVER} to rebuild hardware module maps."
    log_info "[DETECT] Would run dkms autoinstall (if DKMS is registered)"
    log_info "[DETECT] Would compile initial RAM disk boot environment for version: ${TARGET_KVER}"
    harden_grub_config "$DETECT_MODE"
    log_info "[DETECT] Would update system boot symlinks (/boot/vmlinuz -> vmlinuz-${TARGET_KVER}, etc.)"
    log_info "[DETECT] Would update GRUB boot options (update-grub)"
    exit 0
fi

# 6. Asset Download & Integrity Verification Phase
log_info "Downloading checksum manifest and core components..."
curl "${CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/CHECKSUMS" "${BASE_URL}/CHECKSUMS"
if [ ! -s "${DOWNLOAD_DIR}/CHECKSUMS" ]; then
    log_error "Integrity Error: CHECKSUMS manifest at ${BASE_URL}/CHECKSUMS is missing or empty."
    exit 1
fi

# GPG signature check: warn-and-continue ONLY if signing key is missing (NO_PUBKEY);
# hard-fail on any invalid, expired, revoked, or tampered signature.
if curl "${PROBE_CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/CHECKSUMS.gpg" "${BASE_URL}/CHECKSUMS.gpg" 2>/dev/null; then
    if command -v gpg >/dev/null 2>&1; then
        gpg_status=""
        gpg_rc=0
        gpg_status=$(gpg --status-fd 1 --batch --verify "${DOWNLOAD_DIR}/CHECKSUMS.gpg" "${DOWNLOAD_DIR}/CHECKSUMS" 2>/dev/null) || gpg_rc=$?
        if [[ ${gpg_rc} -eq 0 ]]; then
            log_info "GPG signature verified for CHECKSUMS manifest."
        elif grep -qE '^\[GNUPG:\] (BADSIG|REVKEYSIG|EXPSIG|EXPKEYSIG)' <<< "${gpg_status}"; then
            log_error "Integrity Error: GPG signature verification FAILED for CHECKSUMS! Aborting deployment."
            exit 1
        elif grep -q '^\[GNUPG:\] NO_PUBKEY' <<< "${gpg_status}"; then
            log_warn "Ubuntu mainline signing key not in local keyring (NO_PUBKEY); continuing with SHA256 manifest verification."
        else
            log_error "Integrity Error: Unexpected GPG verification failure (rc=${gpg_rc}) for CHECKSUMS! Aborting deployment."
            exit 1
        fi
    else
        log_warn "gpg not installed; skipping CHECKSUMS.gpg verification and enforcing SHA256 manifest verification."
    fi
else
    log_warn "CHECKSUMS.gpg not available at ${BASE_URL}/CHECKSUMS.gpg; enforcing SHA256 manifest verification."
fi

for file in "${DOWNLOADS_TO_BE_DONE[@]}"; do
    log_info "   -> Downloading: $file"
    curl "${CURL_OPTS[@]}" -o "${DOWNLOAD_DIR}/${file}" "${BASE_URL}/${file}"
done

# Extract SHA256 entries for our exact 4 packages and verify with sha256sum
SHA256_MANIFEST="${DOWNLOAD_DIR}/CHECKSUMS.sha256"
awk '/^# Checksums-Sha256:/{flag=1; next} /^#/{flag=0} flag && NF==2' "${DOWNLOAD_DIR}/CHECKSUMS" > "${SHA256_MANIFEST}"

FILTERED_SHA256="${DOWNLOAD_DIR}/CHECKSUMS.selected.sha256"
: > "${FILTERED_SHA256}"
for file in "${DOWNLOADS_TO_BE_DONE[@]}"; do
    match_line=$(awk -v fname="$file" '$2 == fname {print; exit}' "${SHA256_MANIFEST}")
    if [ -z "$match_line" ]; then
        log_error "Integrity Error: No SHA256 checksum entry found for ${file} in CHECKSUMS."
        exit 1
    fi
    match_hash="${match_line%% *}"
    if [[ ! "${match_hash}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        log_error "Integrity Error: Malformed SHA256 digest for ${file} in CHECKSUMS."
        exit 1
    fi
    printf '%s\n' "$match_line" >> "${FILTERED_SHA256}"
done

log_info "Verifying SHA256 checksums for downloaded kernel packages..."
if ! (cd "${DOWNLOAD_DIR}" && sha256sum -c "${FILTERED_SHA256}"); then
    log_error "Integrity Error: SHA256 checksum verification failed! Aborting deployment."
    exit 1
fi
log_info "All downloaded kernel packages passed SHA256 integrity verification."

IMAGE_DEB="${DOWNLOAD_DIR}/${IMAGE_DEB_NAME}"
MODULES_DEB="${DOWNLOAD_DIR}/${MODULES_DEB_NAME}"
HEADERS_GEN_DEB="${DOWNLOAD_DIR}/${HEADERS_GEN_DEB_NAME}"
HEADERS_ALL_DEB="${DOWNLOAD_DIR}/${HEADERS_ALL_DEB_NAME}"

# 7. Package Unpacking Phase
# Unpacks standard Debian archives directly into extracted workspace.
log_info "Unpacking architectures into temporary workspace..."
dpkg-deb -x "$IMAGE_DEB" "$EXTRACT_DIR"
dpkg-deb -x "$MODULES_DEB" "$EXTRACT_DIR"
dpkg-deb -x "$HEADERS_GEN_DEB" "$EXTRACT_DIR"
dpkg-deb -x "$HEADERS_ALL_DEB" "$EXTRACT_DIR"

# 8. Post-Extraction Integrity Validation
log_info "Performing pre-flight disk space and integrity checks..."
if [ ! -d "$EXTRACT_DIR/boot" ] || [ ! -d "$EXTRACT_DIR/usr/src" ]; then
    log_error "Extraction Failure: Expected layout directories (/boot or /usr/src) are missing."
    exit 1
fi

# Locate the correct extracted module path
PAYLOAD_MODULES_ROOT=""
if [ -d "$EXTRACT_DIR/usr/lib/modules" ]; then
    PAYLOAD_MODULES_ROOT="$EXTRACT_DIR/usr/lib/modules"
elif [ -d "$EXTRACT_DIR/lib/modules" ]; then
    PAYLOAD_MODULES_ROOT="$EXTRACT_DIR/lib/modules"
else
    log_error "Extraction Failure: Could not find kernel modules tree payload structure."
    exit 1
fi

MODULE_DIR_PATH=$(find "$PAYLOAD_MODULES_ROOT" -mindepth 1 -maxdepth 1 -type d | head -n1 || true)
if [ -z "$MODULE_DIR_PATH" ]; then
    log_error "Integrity Error: Extracted module directory structure is empty."
    exit 1
fi
MODULE_DIR_NAME=$(basename "$MODULE_DIR_PATH")

log_info "Dynamic Module Target Resolved: ${MODULE_DIR_NAME}"

# 9. Deployment Phase: Stage 1 (Staged Modules & Headers with backup-and-rollback)
log_info "Stage 1: Deploying system modules and development headers..."
MOD_DEST="/lib/modules/${MODULE_DIR_NAME}"
if [[ "${MODULE_DIR_NAME}" == "${CURRENT_KERNEL}" && -d "${MOD_DEST}" ]]; then
    log_error "Safety Guard: Refusing to overwrite active running kernel modules at ${MOD_DEST} in place."
    exit 1
fi

MOD_STAGE="${MOD_DEST}.staging.$$"
rm -rf "${MOD_STAGE}"
DEPLOYED_PATHS+=("${MOD_STAGE}")
cp -R "${PAYLOAD_MODULES_ROOT}/${MODULE_DIR_NAME}" "${MOD_STAGE}"
if [[ -d "${MOD_DEST}" ]]; then
    MOD_BAK="${MOD_DEST}.bak.$$"
    rm -rf "${MOD_BAK}"
    mv -T "${MOD_DEST}" "${MOD_BAK}"
    BACKUP_DIRS+=("${MOD_BAK}:${MOD_DEST}")
fi
mv -T "${MOD_STAGE}" "${MOD_DEST}"
DEPLOYED_PATHS+=("${MOD_DEST}")

for header_path in "$EXTRACT_DIR/usr/src/"*; do
    if [ -d "$header_path" ]; then
        hdr_name=$(basename "$header_path")
        hdr_dest="/usr/src/${hdr_name}"
        hdr_stage="${hdr_dest}.staging.$$"
        rm -rf "${hdr_stage}"
        DEPLOYED_PATHS+=("${hdr_stage}")
        cp -R "$header_path" "${hdr_stage}"
        if [[ -d "${hdr_dest}" ]]; then
            hdr_bak="${hdr_dest}.bak.$$"
            rm -rf "${hdr_bak}"
            mv -T "${hdr_dest}" "${hdr_bak}"
            BACKUP_DIRS+=("${hdr_bak}:${hdr_dest}")
        fi
        mv -T "${hdr_stage}" "${hdr_dest}"
        DEPLOYED_PATHS+=("${hdr_dest}")
    fi
done

# 10. Deployment Phase: Stage 2 (Atomic Boot Deployment; skip symlinks managed by update_boot_symlinks)
log_info "Stage 2: Performing atomic deployment of kernel images to /boot..."
for filepath in "$EXTRACT_DIR/boot/"*; do
    if [ -f "$filepath" ] && [ ! -L "$filepath" ]; then
        filename=$(basename "$filepath")
        boot_dest="/boot/${filename}"
        boot_tmp="/boot/${filename}.tmp.$$"
        DEPLOYED_PATHS+=("${boot_tmp}")
        cp -p "$filepath" "${boot_tmp}"
        sync -f "${boot_tmp}" 2>/dev/null || sync
        if [[ -f "${boot_dest}" && ! -L "${boot_dest}" ]]; then
            boot_bak="${boot_dest}.bak.$$"
            rm -rf "${boot_bak}"
            mv -f "${boot_dest}" "${boot_bak}"
            BACKUP_DIRS+=("${boot_bak}:${boot_dest}")
        fi
        mv -f "${boot_tmp}" "${boot_dest}"
        DEPLOYED_PATHS+=("${boot_dest}")
    fi
done

# 11. Kernel Integration
# Rebuilds driver maps and initializes RAM disk boot images.
log_info "Rebuilding hardware module maps..."
depmod -a "${MODULE_DIR_NAME}"

# Detect if ZFS/Nvidia/other out-of-tree DKMS modules are registered on system
if command -v dkms >/dev/null 2>&1; then
    dkms_status=$(dkms status 2>/dev/null || true)
    if [ -n "$dkms_status" ]; then
        log_info "DKMS modules detected. Triggering autoinstall build for ${MODULE_DIR_NAME}..."
        dkms autoinstall -k "${MODULE_DIR_NAME}" || log_warn "DKMS auto-installation failed. Some custom drivers may be missing."
    else
        log_info "No DKMS modules registered on this system. Skipping DKMS build."
    fi
fi

log_info "Compiling initial RAM disk boot environment..."
INITRD_DEST="/boot/initrd.img-${MODULE_DIR_NAME}"
if [[ -f "${INITRD_DEST}" && ! -L "${INITRD_DEST}" ]]; then
    INITRD_BAK="${INITRD_DEST}.bak.$$"
    rm -f "${INITRD_BAK}"
    if ! cp -p "${INITRD_DEST}" "${INITRD_BAK}"; then
        rm -f "${INITRD_BAK}"
        log_error "Failed to back up existing initrd image ${INITRD_DEST}."
        exit 1
    fi
    BACKUP_DIRS+=("${INITRD_BAK}:${INITRD_DEST}")
else
    DEPLOYED_PATHS+=("${INITRD_DEST}")
fi
if [[ "$FORCE_INSTALL" = true && -f "${INITRD_DEST}" ]]; then
    update-initramfs -u -k "${MODULE_DIR_NAME}"
else
    update-initramfs -c -k "${MODULE_DIR_NAME}"
fi

# 12. Bootloader Configuration Updates
harden_grub_config "$DETECT_MODE"
SYMLINKS_UPDATED=true
update_boot_symlinks
log_info "Updating GRUB boot options..."
update-grub 9>&-
mark_reboot_required "${MODULE_DIR_NAME}"

DEPLOY_COMMITTED=true

boot_path="/boot"; [[ -d "${boot_path}" ]] || boot_path="/"
log_info "Post-deployment filesystem storage metrics:"
log_info "  -> Root (/) : $(get_partition_summary "/")"
log_info "  -> Boot     : $(get_partition_summary "${boot_path}")"

echo "=========================================================================="
log_info "Kernel & Headers for ${MODULE_DIR_NAME} successfully deployed!"
log_info "All transactions completed via atomic verification protocols."
log_info "Your package manager database remains untouched and 100% healthy."
log_info "Run 'sudo reboot' to launch your new kernel version safely."
echo "=========================================================================="
