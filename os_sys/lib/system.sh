#!/usr/bin/env bash
# ==============================================================================
# Library:     /opt/scripts/lib/system.sh
# Version:     2.0.0  2026/11/18
# Standard:    DRY Architecture Framework (Universal System Foundation Layer)
# Author:      DevOps Systems Administration <criticalsys.mis@gmail.com>
# Compatibility: POSIX compliant Linux (Enterprise Linux 8/9/10, Debian 12+,
#              Ubuntu 22.04+, Linux Mint, Fedora, CentOS Stream, Rocky, Alma)
# Description: Production-hardened universal Linux foundation layer supplying
#              core host discovery, superuser privilege enforcement, CLI
#              dependency checks, platform & virtualization detection (WSL),
#              unified console/file/syslog logging, POSIX storage capacity
#              auditing (/ and /boot), atomic symlink mutation, and process
#              lock PID discovery.
# ==============================================================================
# Note: Do not mutate caller shell options (set -e/-u/-o pipefail) or umask when sourced.

# Idempotent include guard
[[ -n "${_SYSTEM_SH_LOADED:-}" ]] && return 0
_SYSTEM_SH_LOADED=1

# Keep system library non-invasive to caller umask.

# ------------------------------------------------------------------------------
# 1. System Host Identity & Discovery
# ------------------------------------------------------------------------------
# Resolve canonical fully-qualified domain name (FQDN) and short hostname
SYS_HOSTNAME="${SYS_HOSTNAME:-$(hostname -f 2>/dev/null || hostname)}"
# shellcheck disable=SC2034 # Exported for sourcing scripts
SHORT_HOSTNAME="${SYS_HOSTNAME%%.*}"

# ------------------------------------------------------------------------------
# 2. Unified Logging Subsystem
# ------------------------------------------------------------------------------
# Global log file target (can be overridden by caller via init_system_logging)
LOG_FILE="${LOG_FILE:-/var/log/sys_devops.log}"

init_system_logging() {
    local target_log="${1:-}"
    if [[ -n "${target_log}" ]]; then
        LOG_FILE="${target_log}"
    fi
    local log_dir
    log_dir="$(dirname "${LOG_FILE}")"
    if [[ ! -d "${log_dir}" ]] && [[ "${EUID}" -eq 0 ]]; then
        mkdir -p "${log_dir}" 2>/dev/null || true
    fi
    if [[ "${EUID}" -eq 0 ]]; then
        if [[ ! -e "${LOG_FILE}" ]]; then
            install -m 0640 /dev/null "${LOG_FILE}" 2>/dev/null || true
        elif [[ -f "${LOG_FILE}" ]]; then
            chmod 0640 "${LOG_FILE}" 2>/dev/null || true
        fi
    fi
}

_is_log_writable() {
    [[ -w "${LOG_FILE}" ]] || { [[ ! -f "${LOG_FILE}" ]] && [[ -w "$(dirname "${LOG_FILE}" 2>/dev/null)" ]]; }
}

_log_msg() {
    local level="$1"
    local prefix="$2"
    local stream="$3"
    local msg="$4"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    if [[ "${stream}" == "stderr" ]]; then
        echo "${prefix} [${ts}] ${msg}" >&2
    else
        echo "${prefix} [${ts}] ${msg}"
    fi
    if _is_log_writable; then
        echo "[${level}] [${ts}] ${msg}" >> "${LOG_FILE}" 2>/dev/null || true
    fi
}

log_info()  { _log_msg "INFO"  "[+]" "stdout" "$1"; }
log_warn()  { _log_msg "WARN"  "[!]" "stderr" "WARNING: $1"; }
log_error() { _log_msg "ERROR" "[-]" "stderr" "ERROR: $1"; }

log_audit() {
    local msg="$1"
    local tag="${2:-system-audit}"
    if command -v logger >/dev/null 2>&1; then
        logger -t "${tag}" "${msg}" 2>/dev/null || true
    fi
}

# ------------------------------------------------------------------------------
# 3. Privilege & Platform Verification Guards
# ------------------------------------------------------------------------------
require_root() {
    local err_msg="${1:-This script must be executed as root (or via sudo).}"
    if [[ "${EUID}" -ne 0 ]]; then
        echo "[-] Security Error: ${err_msg}" >&2
        exit 1
    fi
}

verify_dependencies() {
    local missing=()
    for bin in "$@"; do
        if ! command -v "${bin}" >/dev/null 2>&1; then
            missing+=("${bin}")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        local err="Missing required CLI dependencies: ${missing[*]}"
        if declare -f log_error >/dev/null 2>&1; then
            log_error "${err}"
        else
            echo "[-] Error: ${err}" >&2
        fi
        return 1
    fi
    return 0
}

is_wsl() {
    [[ -n "${WSL_DISTRO_NAME:-}" ]] || \
    [[ -n "${WSL_INTEROP:-}" ]] || \
    [[ -e /proc/sys/fs/binfmt_misc/WSLInterop ]] || \
    [[ -e /proc/sys/fs/binfmt_misc/WSLInterop-late ]] || \
    grep -qi microsoft /proc/version 2>/dev/null
}

# ------------------------------------------------------------------------------
# Function: validate_os
# Purpose:  Inspects /etc/os-release to detect and validate the host distribution
#           and family. Supports RHEL (RHEL, AlmaLinux, Rocky, CentOS, Fedora,
#           Oracle Linux, Amazon Linux) and Debian (Ubuntu, Debian, Linux Mint, etc.).
# Arguments:
#   $1 (Optional) - Expected OS family constraint: "debian", "rhel", or "any" (default: "any").
# Returns:
#   0 on success; exits 1 on fatal OS incompatibility.
# Variables Exported:
#   OS_FAMILY   - Detected family: "debian" or "rhel"
#   OS_ID       - Lowercase distro ID (e.g., "ubuntu", "rocky", "almalinux")
#   OS_PRETTY   - Human-readable operating system string (e.g. "Ubuntu 22.04.4 LTS")
#   OS_VERSION  - Distro version identifier (e.g. "22.04", "9.3")
# ------------------------------------------------------------------------------
validate_os() {
    local target_family="${1:-any}"

    if [[ ! -f /etc/os-release ]]; then
        log_error "Operating System Error: /etc/os-release not found. Unable to identify distribution."
        exit 1
    fi

    # Read /etc/os-release inside a subshell so ID, NAME, VERSION_ID, etc. do not leak globally
    local os_fields
    os_fields="$(
        # shellcheck disable=SC1091
        . /etc/os-release
        printf '%s\t%s\t%s\t%s\n' \
            "${ID:-unknown}" \
            "${PRETTY_NAME:-${NAME:-unknown}}" \
            "${VERSION_ID:-unknown}" \
            "${ID_LIKE:-}"
    )"
    local id_like=""
    IFS=$'\t' read -r OS_ID OS_PRETTY OS_VERSION id_like <<< "${os_fields}"
    # shellcheck disable=SC2034 # Public library variable exposed by validate_os() for callers
    OS_VERSION="${OS_VERSION:-unknown}"

    # Determine distribution family
    case "${OS_ID}" in
        ubuntu|debian|linuxmint|pop|elementary|zorin|kali)
            OS_FAMILY="debian"
            ;;
        rhel|centos|almalinux|rocky|fedora|ol|amzn)
            OS_FAMILY="rhel"
            ;;
        *)
            if [[ "${id_like}" =~ debian|ubuntu ]]; then
                OS_FAMILY="debian"
            elif [[ "${id_like}" =~ rhel|fedora|centos ]]; then
                OS_FAMILY="rhel"
            else
                OS_FAMILY="unknown"
            fi
            ;;
    esac

    # Validate against requested constraint
    case "${target_family}" in
        debian|ubuntu)
            if [[ "${OS_FAMILY}" != "debian" ]]; then
                log_error "Operating System Error: Detected OS '${OS_ID}' (${OS_PRETTY}). This utility requires Debian, Ubuntu, Linux Mint, or derivative."
                exit 1
            fi
            ;;
        rhel|fedora|centos)
            if [[ "${OS_FAMILY}" != "rhel" ]]; then
                log_error "Operating System Error: Detected OS '${OS_ID}' (${OS_PRETTY}). This utility requires Enterprise Linux (RHEL, AlmaLinux, Rocky, CentOS, Fedora)."
                exit 1
            fi
            ;;
        any)
            if [[ "${OS_FAMILY}" == "unknown" ]]; then
                log_error "Operating System Error: Unsupported operating system '${OS_ID}' (${OS_PRETTY}). Expected RHEL or Debian family."
                exit 1
            fi
            ;;
        *)
            log_error "Internal Error: Unknown target OS family '${target_family}' passed to validate_os."
            exit 1
            ;;
    esac

    # --------------------------------------------------------------------------
    # Dynamic Domain Layer Auto-Router
    # --------------------------------------------------------------------------
    local lib_dir
    lib_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

    if [[ "${OS_FAMILY}" == "rhel" && -z "${_RHEL_SYS_LOADED:-}" ]]; then
        local rhel_lib="${lib_dir}/rhel_sys.sh"
        [[ -f "${rhel_lib}" ]] || rhel_lib="/opt/scripts/lib/rhel_sys.sh"
        if [[ ! -f "${rhel_lib}" ]]; then
            log_error "Fatal Error: Required RHEL domain library not found at ${rhel_lib}"
            exit 1
        fi
        # shellcheck source=/dev/null
        source "${rhel_lib}"
    elif [[ "${OS_FAMILY}" == "debian" && -z "${_DEBIAN_SYS_LOADED:-}" ]]; then
        local deb_lib="${lib_dir}/debian_sys.sh"
        [[ -f "${deb_lib}" ]] || deb_lib="/opt/scripts/lib/debian_sys.sh"
        if [[ ! -f "${deb_lib}" ]]; then
            log_error "Fatal Error: Required Debian domain library not found at ${deb_lib}"
            exit 1
        fi
        # shellcheck source=/dev/null
        source "${deb_lib}"
    fi

    return 0
}

validate_debian_os() {
    validate_os "debian"
}

validate_rhel_os() {
    validate_os "rhel"
}

# ------------------------------------------------------------------------------
# 4. Storage Capacity & Partition Monitoring Engine
# ------------------------------------------------------------------------------
get_partition_summary() {
    local target_path="$1"
    [[ -d "${target_path}" ]] || target_path="/"
    LC_ALL=C df -h -P "${target_path}" 2>/dev/null | awk 'NR==2 {print $NF " (" $(NF-2) " free / " $(NF-1) " used)"}' || echo "N/A"
}

get_free_mb() {
    local target_path="$1"
    [[ -d "${target_path}" ]] || target_path="/"
    local free_mb=""
    # Try POSIX block-size 1M first (GNU df), indexing from NF to handle empty/spaced Filesystem column
    free_mb="$(LC_ALL=C df -P -BM "${target_path}" 2>/dev/null | awk 'NR==2 {gsub(/M/,"",$(NF-2)); print $(NF-2)}' || true)"
    if [[ "${free_mb}" =~ ^[0-9]+$ ]]; then
        echo "${free_mb}"
        return 0
    fi
    # Fallback to standard 1K blocks
    local free_kb
    free_kb="$(LC_ALL=C df -P "${target_path}" 2>/dev/null | awk 'NR==2 {print $(NF-2)}' || true)"
    if [[ "${free_kb}" =~ ^[0-9]+$ ]]; then
        echo "$((free_kb / 1024))"
        return 0
    fi
    return 1
}

_check_fs_headroom() {
    local label="$1"
    local free_mb="$2"
    local min_mb="$3"
    local extra_warn="${4:-}"

    if [[ ! "${free_mb}" =~ ^[0-9]+$ ]]; then
        log_warn "Unable to determine free space on ${label}; storage check failed."
        return 1
    elif [[ ${free_mb} -lt ${min_mb} ]]; then
        log_warn "${label} filesystem storage is critically low: ${free_mb} MB free (minimum recommended: ${min_mb} MB)!"
        [[ -n "${extra_warn}" ]] && log_warn "${extra_warn}"
        return 1
    fi
    return 0
}

_get_df_summary() {
    local target_path="$1"
    LC_ALL=C df -P -BM "${target_path}" 2>/dev/null | awk 'NR==2 {if (match($0, /[0-9]+%[[:space:]]+/)) {mnt=substr($0, RSTART+RLENGTH); pct=substr($0, RSTART, RLENGTH); sub(/[[:space:]]+$/,"",pct); pre=substr($0, 1, RSTART-1); n=split(pre, a, /[[:space:]]+/); avail=(a[n]==""?a[n-1]:a[n]); print avail, pct, mnt}}' || true
}

_resolve_fs_metrics() {
    local path="$1"
    local -n __sys_out_free_mb="$2"
    local -n __sys_out_summary="$3"
    local raw pct mnt
    raw="$(_get_df_summary "${path}")"
    if [[ -n "${raw}" ]]; then
        read -r __sys_out_free_mb pct mnt <<< "${raw}"
        __sys_out_free_mb="${__sys_out_free_mb%M}"
        __sys_out_summary="${mnt} (${__sys_out_free_mb}M free / ${pct} used)"
    else
        __sys_out_free_mb="unknown"
        __sys_out_summary="N/A"
    fi
    [[ "${__sys_out_free_mb}" =~ ^[0-9]+$ ]] || __sys_out_free_mb="$(get_free_mb "${path}" || echo unknown)"
}

check_storage_capacity() {
    local root_min_mb="${1:-1024}"
    local boot_min_mb="${2:-100}"
    local force_flag="${3:-false}"
    local is_detect="${4:-false}"
    # $5 (script_name) intentionally unused; kept as positional slot before $6 (purge_hint).
    local purge_hint="${6:-}"

    local boot_path="/boot"
    [[ -d "${boot_path}" ]] || boot_path="/"

    local root_free_mb boot_free_mb root_summary boot_summary
    _resolve_fs_metrics "/" root_free_mb root_summary
    _resolve_fs_metrics "${boot_path}" boot_free_mb boot_summary

    log_info "Filesystem capacity metrics:"
    log_info "  -> Root (/) : ${root_summary} (free: ${root_free_mb} MB, recommended >= ${root_min_mb} MB)"
    log_info "  -> Boot     : ${boot_summary} (free: ${boot_free_mb} MB, recommended >= ${boot_min_mb} MB)"

    local issues=0

    _check_fs_headroom "Root (/)" "${root_free_mb}" "${root_min_mb}" || issues=$((issues + 1))
    _check_fs_headroom "${boot_path}" "${boot_free_mb}" "${boot_min_mb}" \
        "Low storage on ${boot_path} may cause initramfs generation to fail during kernel transactions." || issues=$((issues + 1))

    if [[ ${issues} -gt 0 ]]; then
        if [[ "${is_detect}" == "true" ]]; then
            log_warn "[DETECT] Storage capacity warning: ${issues} filesystem(s) below recommended threshold."
        elif [[ "${force_flag}" == "true" ]]; then
            log_warn "Proceeding with low storage capacity due to '--force' flag."
        else
            log_error "Aborting transaction due to critically low disk capacity (${issues} issue(s) detected)."
            if [[ -n "${purge_hint}" ]]; then
                echo "    Hint: Run 'sudo ${purge_hint}' to remove retired kernels, or pass '-f/--force'." >&2
            else
                echo "    Hint: Clean unneeded packages or pass '-f/--force' to bypass." >&2
            fi
            exit 1
        fi
    else
        log_info "Storage capacity check passed. Filesystems have sufficient headroom."
    fi
    return 0
}

# ------------------------------------------------------------------------------
# 5. Process & Transaction Lock Inspector
# ------------------------------------------------------------------------------
get_lock_pids() {
    local lock_file="$1"
    local pids=""
    if command -v fuser >/dev/null 2>&1; then
        pids="$(fuser "${lock_file}" 2>/dev/null || true)"
    elif command -v lsof >/dev/null 2>&1; then
        pids="$(lsof -t "${lock_file}" 2>/dev/null || true)"
    fi
    echo "${pids}" | tr '\n' ' ' | xargs 2>/dev/null || echo ""
}

get_active_pkg_managers() {
    local procs=""
    if command -v pgrep >/dev/null 2>&1; then
        procs="$(pgrep -a -x "apt|apt-get|dpkg|dpkg-deb|aptitude|synaptic|dnf|dnf-3|dnf5|yum|rpm|rpmdb" 2>/dev/null || true)"
        local bg_procs
        # Exclude persistent D-Bus daemons like packagekitd; actual lock contention from them is caught by get_lock_pids().
        # Anchor to executable/path boundaries so unrelated commands (e.g. editors/grep) are not matched.
        bg_procs="$(pgrep -a -f "(^|/)(unattended-upgrade|apt\.systemd\.daily|dnf-automatic)([[:space:]]|$)" 2>/dev/null || true)"
        if [[ -n "${bg_procs}" ]]; then
            if [[ -n "${procs}" ]]; then
                procs="${procs}"$'\n'"${bg_procs}"
            else
                procs="${bg_procs}"
            fi
        fi
    fi
    echo "${procs}"
}

# ------------------------------------------------------------------------------
# 6. Atomic Symlink Management
# ------------------------------------------------------------------------------
update_link() {
    local link_path="$1"
    local target="$2"
    local link_dir tmp_dir
    link_dir="$(dirname "${link_path}")"
    tmp_dir="$(mktemp -d "${link_dir}/.link.XXXXXX")" || return 1
    if ! ln -s "${target}" "${tmp_dir}/link" || ! mv -Tf "${tmp_dir}/link" "${link_path}"; then
        rm -rf "${tmp_dir}"
        return 1
    fi
    rmdir "${tmp_dir}"
}

# ------------------------------------------------------------------------------
# 7. Bootloader Configuration Hardening (GNU GRUB)
# ------------------------------------------------------------------------------
harden_grub_config() {
    local is_detect="${1:-false}"
    if [[ "${is_detect}" == "true" ]]; then
        log_info "[DETECT] Verifying bootloader configurations for recovery safety..."
    else
        log_info "Verifying bootloader configurations for recovery safety..."
    fi
    local grub_conf="/etc/default/grub"

    if [[ ! -f "${grub_conf}" ]]; then
        log_warn "/etc/default/grub not found. Skipping bootloader safety hardening."
        return 0
    fi

    local orig_grub=""
    local backup_written=false
    local timestamp_backup=""
    if [[ "${is_detect}" == "false" ]]; then
        # Append and strip sentinel 'x' to preserve exact trailing newlines from original file
        orig_grub="$(cat "${grub_conf}"; printf 'x')"
        orig_grub="${orig_grub%x}"
    fi

    _ensure_grub_backup() {
        if [[ "${backup_written}" == "false" ]]; then
            timestamp_backup="${grub_conf}.$(date '+%Y%m%d-%H%M%S')"
            printf '%s' "${orig_grub}" > "${timestamp_backup}"
            chmod --reference="${grub_conf}" "${timestamp_backup}" 2>/dev/null || chmod 0644 "${timestamp_backup}"
            backup_written=true
        fi
    }

    local modified=false
    local force_nomodeset="${GRUB_FORCE_NOMODESET:-false}"
    local remove_quiet="${GRUB_REMOVE_QUIET:-false}"

    # 1. Enforce visible recovery menu style
    if grep -qE "^GRUB_TIMEOUT_STYLE=hidden[[:space:]]*$" "${grub_conf}"; then
        if [[ "${is_detect}" == "true" ]]; then
            log_info "[DETECT]   -> Would change GRUB_TIMEOUT_STYLE from 'hidden' to 'menu' for menu visibility."
        else
            log_info "  -> Changing GRUB_TIMEOUT_STYLE from 'hidden' to 'menu' for menu visibility."
            _ensure_grub_backup
            sed -i -E 's/^GRUB_TIMEOUT_STYLE=hidden([[:space:]]*)$/GRUB_TIMEOUT_STYLE=menu\1/' "${grub_conf}"
            modified=true
        fi
    fi

    # 2. Enforce minimum recovery timeout of 5 seconds
    if grep -qE "^GRUB_TIMEOUT=0[[:space:]]*$" "${grub_conf}"; then
        if [[ "${is_detect}" == "true" ]]; then
            log_info "[DETECT]   -> Would change GRUB_TIMEOUT from '0' to '5' to allow fallback selection."
        else
            log_info "  -> Changing GRUB_TIMEOUT from '0' to '5' to allow fallback selection."
            _ensure_grub_backup
            sed -i -E 's/^GRUB_TIMEOUT=0([[:space:]]*)$/GRUB_TIMEOUT=5\1/' "${grub_conf}"
            modified=true
        fi
    fi

    # 3. Optimize default kernel parameters in GRUB_CMDLINE_LINUX_DEFAULT:
    #    - Add 'panic=30' if absent (to enable auto-reboot on crash)
    #    - Optionally remove 'quiet' only if GRUB_REMOVE_QUIET=true
    #    - Optionally add 'nomodeset' only if GRUB_FORCE_NOMODESET=true (avoids breaking KMS/GPU acceleration)
    local cmdline_count
    cmdline_count="$(grep -c "^GRUB_CMDLINE_LINUX_DEFAULT=" "${grub_conf}" || true)"
    if [[ "${cmdline_count}" -gt 1 ]]; then
        log_warn "Multiple GRUB_CMDLINE_LINUX_DEFAULT entries found in ${grub_conf}; skipping kernel parameter rewrite."
    elif [[ "${cmdline_count}" -eq 1 ]]; then
        local current_line current_val
        current_line="$(grep "^GRUB_CMDLINE_LINUX_DEFAULT=" "${grub_conf}")"
        current_val="${current_line#GRUB_CMDLINE_LINUX_DEFAULT=}"
        if [[ "${current_val}" == \"*\" ]]; then
            current_val="${current_val#\"}"
            current_val="${current_val%\"}"
        elif [[ "${current_val}" == \'*\' ]]; then
            current_val="${current_val#\'}"
            current_val="${current_val%\'}"
        fi

        local -a params=()
        local -a new_params=()
        read -r -a params <<< "${current_val}"

        local has_nomodeset=false
        local has_panic=false

        for param in "${params[@]}"; do
            [[ -z "${param}" ]] && continue
            if [[ "${param}" == "quiet" && "${remove_quiet}" == "true" ]]; then
                continue
            fi
            if [[ "${param}" == "nomodeset" ]]; then
                has_nomodeset=true
            fi
            if [[ "${param}" =~ ^panic= ]]; then
                has_panic=true
            fi
            new_params+=("${param}")
        done

        if [[ "${force_nomodeset}" == "true" && "${has_nomodeset}" == "false" ]]; then
            new_params+=("nomodeset")
        fi
        if [[ "${has_panic}" == "false" ]]; then
            new_params+=("panic=30")
        fi

        local new_val="${new_params[*]}"
        local new_line="GRUB_CMDLINE_LINUX_DEFAULT=\"${new_val}\""

        if [[ "${current_line}" != "${new_line}" ]]; then
            if [[ "${is_detect}" == "true" ]]; then
                log_info "[DETECT]   -> Would update GRUB_CMDLINE_LINUX_DEFAULT to: ${new_line}"
            else
                log_info "  -> Updating GRUB_CMDLINE_LINUX_DEFAULT to: ${new_line}"
                local escaped_line
                escaped_line="${new_line//\\/\\\\}"
                escaped_line="${escaped_line//&/\\&}"
                escaped_line="${escaped_line//|/\\|}"
                _ensure_grub_backup
                sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|${escaped_line}|" "${grub_conf}"
                modified=true
            fi
        fi
    fi

    # 4. Enforce GRUB_RECORDFAIL_TIMEOUT to prevent headless boot hangs on failure
    if ! grep -q "^GRUB_RECORDFAIL_TIMEOUT=" "${grub_conf}"; then
        if [[ "${is_detect}" == "true" ]]; then
            log_info "[DETECT]   -> Would append 'GRUB_RECORDFAIL_TIMEOUT=5' to prevent boot menu hangs after failed boot."
        else
            log_info "  -> Appending 'GRUB_RECORDFAIL_TIMEOUT=5' to prevent boot menu hangs after failed boot."
            _ensure_grub_backup
            echo "GRUB_RECORDFAIL_TIMEOUT=5" >> "${grub_conf}"
            modified=true
        fi
    fi

    if [[ "${is_detect}" == "false" ]]; then
        if [[ "${modified}" == "true" ]]; then
            log_info "Bootloader settings hardened successfully! Backup saved to ${timestamp_backup}."
        else
            log_info "Bootloader recovery settings are already hardened and healthy."
        fi
    fi
}

# ------------------------------------------------------------------------------
# 8. System Maintenance, Locking & UI Helpers
# ------------------------------------------------------------------------------
is_reboot_required() {
    if [[ -f /run/reboot-required ]]; then
        return 0
    fi
    if command -v needs-restarting >/dev/null 2>&1; then
        if ! needs-restarting -r >/dev/null 2>&1; then
            return 0
        fi
    fi
    return 1
}

acquire_script_lock() {
    local script_base
    script_base="$(basename "$0" .sh)"
    local lock_file="${1:-/run/${script_base}.lock}"

    exec {SCRIPT_LOCK_FD}>"${lock_file}"
    if ! flock -n "${SCRIPT_LOCK_FD}"; then
        log_error "Another instance of $(basename "$0") is currently running (lock ${lock_file} held). Aborting."
        exit 1
    fi
}

get_safe_hostname() {
    printf '%s' "${SYS_HOSTNAME:-$(hostname -f 2>/dev/null || hostname 2>/dev/null || uname -n || echo "localhost")}" | tr -dc 'a-zA-Z0-9_.-'
}

utc_now() {
    date -u '+%Y-%m-%d %H:%M:%S UTC'
}

get_file_size() {
    local target="$1"
    stat -c %s "${target}" 2>/dev/null || stat -f %z "${target}" 2>/dev/null || return 1
}

set_owner_perms() {
    local target="$1"
    local mode="$2"
    local owner="${3:-}"
    chmod "${mode}" "${target}" 2>/dev/null || true
    if [[ -n "${owner}" ]]; then
        chown "${owner}" "${target}" 2>/dev/null || true
    fi
}

print_section_header() {
    local title="$1"
    local tag="${2:-${NODE_TAG:-$(get_safe_hostname)}}"
    local formatted_title="${title}->${tag}"
    local total_len=75
    local current_len=${#formatted_title}
    local fill_len=$((total_len - current_len - 5))
    if [[ ${fill_len} -lt 1 ]]; then fill_len=1; fi

    printf '_____%s' "${formatted_title}"
    local fill
    printf -v fill "%0${fill_len}d" 0
    echo "${fill//0/_}"
}

print_header() {
    print_section_header "$@"
}

print_storage_summary() {
    local boot_path="${1:-/boot}"
    [[ -d "${boot_path}" ]] || boot_path="/"
    log_info "Post-transaction filesystem storage metrics:"
    log_info "  -> Root (/) : $(get_partition_summary "/")"
    log_info "  -> Boot     : $(get_partition_summary "${boot_path}")"
}


