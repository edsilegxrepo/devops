# Ubuntu Upgrade & Hardening Utility Suite Documentation

This documentation provides an architectural and functional overview of the automated upgrade and system hardening suite, which consists of the orchestrator script [`ubuntu_upgrade.sh`](ubuntu_upgrade.sh), the standalone deployment engine [`ubuntu_kernel_updater.sh`](ubuntu_kernel_updater.sh), and the two-layer foundation library ([`lib/system.sh`](lib/system.sh) auto-routing to [`lib/debian_sys.sh`](lib/debian_sys.sh)).

---

## 1. Application Overview and Objectives

The objective of the upgrade suite is to automate system-level updates, optionally strip tracking/telemetry mechanisms, optimize performance through parallel execution, and manage mainline kernel lifecycles safely.

### Primary Objectives
1. **Automated Package Lifecycle Management:** Non-interactive system package upgrades and kernel distribution upgrades (respecting Ubuntu phased rollouts by default; opt-in bypass via `--include-phased-updates`).
2. **Configurable System Hardening:** Disables and masks telemetry/ESM services and removes `gstreamer1.0-vaapi` by default, with explicit opt-out flags (`--skip-telemetry-cleanup`, `--keep-vaapi`).
3. **Execution Optimization:** Runs Flatpak upgrades concurrently in the background after pre-flight lock and disk checks pass.
4. **Custom Upstream Kernel Deployment:** Chain-loads `ubuntu_kernel_updater.sh` (skipped under WSL) while ensuring `REBOOT-STATUS` and `UPGRADE-COMPLETE` still run even if the kernel updater exits non-zero.
5. **System Sanitation:** Lock-aware recovery of unconfigured/unpacked packages (`dpkg --configure -a` with transient lock retries), orphan cleanup, and residual config (`rc`) purging.
6. **Pre-Flight Safety & Reboot Auditing:** Enforces storage thresholds on `/` and `/boot`, runs 4-point APT/dpkg transaction lock auditing, and checks both `/run/reboot-required` and `/boot/vmlinuz-*` against `uname -r`.

---

## 2. Architecture and Design Choices, Assumptions, and Edge Cases

### Architectural Design Choices
* **Two-Layer Foundation Library ([`lib/system.sh`](lib/system.sh) + [`lib/debian_sys.sh`](lib/debian_sys.sh)):**
  * `ubuntu_upgrade.sh` sources `lib/system.sh` first, calls `init_system_logging "/var/log/ubuntu_upgrade.log"`, enforces `require_root`, and runs `validate_debian_os`.
  * `validate_debian_os` dynamically loads `lib/debian_sys.sh` (failing hard if missing). Neither library mutates caller shell options (`set -euo pipefail`) or `umask`.
* **System-Only Environment Sourcing:** Sources only `/opt/scripts/settings.sh` (never user-home scripts as root) and preserves the original `PATH` and `OS_ID` exported by `validate_debian_os`.
* **Bypassing APT for Mainline Kernels:** Mainline kernels are verified via SHA256 (and fail-closed GPG verification when keys are present), unpacked with `dpkg-deb -x`, and deployed in staged fashion outside the APT database.
* **Post-Preflight Process Parallelism:** Launches `flatpak upgrade -y` (with lock FD `8>&-` closed) **after** `LOCK-INSPECTION` and `DISK-CAPACITY-CHECK` pass so Flatpak is not killed mid-transaction on a pre-flight abort. Skipped for `--disable-autoupgrades-only`.
* **Pre-Flight Filesystem Capacity Safeguards:** `check_storage_capacity()` performs a single `df -P -BM` query per mount point (handling blank/spaced filesystem columns and mount points with spaces), verifying `/` >= 1,024 MB and `/boot` >= 100 MB. On `-f`/`--force`, skips the automatic low-space `max_root.sh` trigger (unless `--max-root` is set) and forwards `--force` to `ubuntu_kernel_updater.sh`.
* **4-Point APT Lock Resilience & Opt-In Auto-Upgrade Disabling:**
  * Applies `DEFAULT_APT_OPTS` (`-qy`, `-o DPkg::Lock::Timeout=120`, `--force-confdef`, `--force-confold`, HTTP no-cache) across APT operations.
  * `inspect_and_wait_for_package_locks()` audits `/var/lib/dpkg/lock-frontend`, `/var/lib/dpkg/lock`, `/var/cache/apt/archives/lock`, and `/var/lib/apt/lists/lock` via `fuser`/`lsof` with `ps -fp` diagnostics, waits up to 120s, and logs remaining locker PIDs/processes on timeout.
  * Persistent D-Bus daemons like `packagekitd` are excluded from the process-table `pgrep` check so idle daemons do not block runs; actual lock contention from them is still caught by `fuser`/`lsof`.
  * `disable_autoupgrades()` is only invoked when `--disable-autoupgrades` or `--disable-autoupgrades-only` is explicitly passed (never silently on lock contention). It runs at most once via `_disable_autoupgrades_once`, stores PID-suffixed backups outside `/etc/apt/apt.conf.d/` in `/var/backups/apt-conf/`, and writes config files via temp-file + `mv -f`.
* **Lock-Aware `dpkg --configure -a` Recovery:** `repair_unconfigured_packages()` checks locks via `inspect_and_wait_for_package_locks`, captures `dpkg --configure -a` output in memory (no temp file leaks), logs it to `/var/log/ubuntu_upgrade.log`, retries up to 3 times on transient lock contention (`lock was locked`, `unable to lock`, `frontend lock`), and checks for remaining `unpacked`, `half-configured`, or `half-installed` packages.
* **Script-Wide Mutual Exclusion & Signal Traps:** Uses `flock` on FD 8 (`/run/ubuntu_upgrade.lock`), closing `8>&-` when spawning Flatpak and `ubuntu_kernel_updater.sh`. Traps `EXIT`, `INT`, and `TERM` (`cleanup_on_exit`) to terminate any running `FLATPAK_PID` cleanly.
* **Resilient Kernel Updater Chain-Load & Reboot Audit:** Captures `KERNEL_UPDATE_RC` from `ubuntu_kernel_updater.sh` so `REBOOT-STATUS` and `UPGRADE-COMPLETE` always execute (then exits with `KERNEL_UPDATE_RC`). `check_system_reboot_status()` checks `/run/reboot-required`, `/var/run/reboot-required`, **and** compares `uname -r` against the newest valid kernel in `/boot/vmlinuz-*` (ignoring `*.tmp*` and `*.bak*`), combining reasons when both apply.

### Key Assumptions
* **Execution Context:** Root context (`EUID == 0`), enforced by `require_root`.
* **Active Networking:** Outbound access to Debian/Ubuntu package mirrors and `https://kernel.ubuntu.com/mainline/`.
* **Systemd Availability:** Optional; `systemctl` calls are guarded with `command -v systemctl` and `|| true`.

### Edge Cases Handled
* **Interrupted / Unconfigured Packages:** `repair_unconfigured_packages()` handles transient `dpkg` lock races and reports `unpacked`, `half-configured`, and `half-installed` leftovers.
* **Idle `packagekitd` Daemon:** Does not trigger false 120s lock timeouts when holding no lock files.
* **Mainline Kernel Pending Reboot:** Both `ubuntu_kernel_updater.sh` (via `/run/reboot-required`) and `check_system_reboot_status()` (via `/boot/vmlinuz-*` vs. `uname -r`) detect pending kernel reboots.
* **Kernel Updater Failure:** `REBOOT-STATUS` and `UPGRADE-COMPLETE` still print so pending APT reboots are never hidden.
* **WSL Subsystem Adaptation:** `is_wsl` skips `ubuntu_kernel_updater.sh` on WSL (kernel managed by the Windows host).
* **`--disable-autoupgrades-only`:** Runs `disable_autoupgrades true` immediately before lock waiting and without spawning Flatpak.
* **Spaced or Blank `df` Columns:** `check_storage_capacity()` parses `df -P -BM` around `[0-9]+%` so overlayfs/bind mounts and spaced mount points do not break checks.

> [!NOTE]
> When operating in Windows Subsystem for Linux (WSL), open the session with Bash in **login mode** (e.g., `bash -l` or `wsl.exe -d <distro> bash -l`) so system and user profiles are loaded.

---

## 3. Data Flow and Control Logic

```mermaid
sequenceDiagram
    autonumber
    actor Admin as System Administrator
    participant Upgrader as ubuntu_upgrade.sh
    participant SysLib as lib/system.sh
    participant DebLib as lib/debian_sys.sh
    participant Systemctl as systemctl daemon
    participant APT as apt-get / dpkg
    participant Flatpak as flatpak
    participant Kernel as ubuntu_kernel_updater.sh

    Admin->>Upgrader: Execute with sudo
    activate Upgrader
    Upgrader->>SysLib: source lib/system.sh & init_system_logging
    Upgrader->>SysLib: require_root & validate_debian_os
    SysLib->>DebLib: auto-route lib/debian_sys.sh
    Upgrader->>Upgrader: flock /run/ubuntu_upgrade.lock (FD 8) & trap EXIT INT TERM
    Upgrader->>Upgrader: source /opt/scripts/settings.sh (preserving PATH & OS_ID)

    alt --disable-autoupgrades-only
        Upgrader->>DebLib: disable_autoupgrades true (backup to /var/backups/apt-conf)
        DebLib-->>Admin: Exit 0
    end

    Upgrader->>DebLib: inspect_and_wait_for_package_locks (hook only if --disable-autoupgrades)
    Upgrader->>SysLib: check_storage_capacity (/ >= 1024MB, /boot >= 100MB)

    Note over Upgrader, Flatpak: Parallel Job Spawner (8>&-)
    Upgrader->>Flatpak: Fork flatpak upgrade -y (Background)
    activate Flatpak

    Upgrader->>APT: apt-get clean & update
    Upgrader->>APT: apt-get upgrade & dist-upgrade
    opt unless --skip-telemetry-cleanup
        Upgrader->>Systemctl: Stop/Mask telemetry & ESM services
    end
    Upgrader->>DebLib: repair_unconfigured_packages (lock wait + retry)
    Upgrader->>DebLib: clean_apt_cache_and_orphans & purge_residual_configs
    opt unless --keep-vaapi
        Upgrader->>APT: remove gstreamer1.0-vaapi (if installed)
    end

    Flatpak-->>Upgrader: Wait for FLATPAK_PID
    deactivate Flatpak

    alt Bare Metal / Native VM (Non-WSL)
        Upgrader->>Kernel: Run ubuntu_kernel_updater.sh (8>&-, optional --force)
        Kernel-->>Upgrader: Capture KERNEL_UPDATE_RC
    else WSL Environment
        Upgrader->>Upgrader: Skip mainline kernel updater
    end

    Upgrader->>DebLib: check_system_reboot_status (/run/reboot-required + /boot vs uname -r)
    Upgrader->>SysLib: print_storage_summary
    Upgrader-->>Admin: Exit with KERNEL_UPDATE_RC
    deactivate Upgrader
```

---

## 4. Dependencies

| Dependency | Context of Usage |
| :--- | :--- |
| **[`lib/system.sh`](lib/system.sh)** | Universal layer: logging (`init_system_logging`), `require_root`, `validate_debian_os`, `is_wsl`, `check_storage_capacity`, `update_link`, `harden_grub_config`. |
| **[`lib/debian_sys.sh`](lib/debian_sys.sh)** | Debian/Ubuntu layer (auto-loaded by `validate_debian_os`): `DEFAULT_APT_OPTS`, lock inspection, `disable_autoupgrades`, `repair_unconfigured_packages`, `clean_apt_cache_and_orphans`, `purge_residual_configs`, `check_system_reboot_status`, boot symlink sync. |
| **Bash (`>= 4.0`)** | Control structures and array handling. |
| **apt-get / dpkg / dpkg-query** | Package sync, upgrades, lock-aware repair, and status queries. |
| **df** | Filesystem capacity verification for `/` and `/boot`. |
| **curl / sha256sum / dpkg-deb** | Mainline kernel fetch, SHA256 verification, and unpacking (via `ubuntu_kernel_updater.sh`). |
| **fuser / lsof (Optional)** | Detecting PIDs holding APT/dpkg lock files. |
| **flatpak (Optional)** | Parallel runtime upgrades. |
| **systemctl (Optional)** | Disabling/masking telemetry and (opt-in) background upgrade services. |
| **depmod / update-initramfs / update-grub** | Kernel integration via `ubuntu_kernel_updater.sh`. |

---

## 5. Security Assessment

* **HTTPS & Checksum Verification:** APT uses native GPG verification; `ubuntu_kernel_updater.sh` uses HTTPS, strict SHA256 verification (`amd64/CHECKSUMS`), and fail-closed `CHECKSUMS.gpg` verification when keys are present.
* **No User-Home Root Execution:** Only `/opt/scripts/settings.sh` is sourced; the previous fallback executing `/home/${SUDO_USER}/scripts/settings.sh` as root was removed.
* **Log & File Permissions:** Runs with `umask 022`; `init_system_logging()` creates/sets `/var/log/ubuntu_upgrade.log` to `0640`.
* **No Secret Handling:** Stores and requires no credentials or API keys.
* **RBAC / Privilege Guard:** Immediately rejects non-root execution (`EUID != 0`).

---

## 6. Code Quality Assessment and Linting

### Linting Compliance
Passes **ShellCheck** cleanly across both scripts and both libraries:
```bash
/var/opt/tools/shellcheck -s bash -x /opt/scripts/ubuntu_kernel_updater.sh /opt/scripts/ubuntu_upgrade.sh /opt/scripts/lib/system.sh /opt/scripts/lib/debian_sys.sh
```

### Hardened Scripting Controls
1. **`set -euo pipefail` + `umask 022`** enforced in entry scripts (libraries stay non-invasive).
2. **Safe Array Handling:** `APT_OPTS` and `KERNEL_ARGS` use Bash arrays (`"${APT_OPTS[@]}"`, `"${KERNEL_ARGS[@]}"`).
3. **`dpkg-query` Safe Parsing:** Exact format strings prevent terminal-width truncation; `xargs -r` prevents empty invocations.

---

## 7. Command Line Arguments

### Orchestrator: `ubuntu_upgrade.sh`
* **`-h, --help`**: Show help documentation and exit.
* **`-f, --force`**: Bypass pre-flight `/` and `/boot` disk capacity warnings (and skip automatic low-space `max_root.sh` trigger), and forward `--force` to `ubuntu_kernel_updater.sh`.
* **`--max-root`**: Run `max_root.sh` (if present) before upgrade to reclaim root partition headroom.
* **`--disable-autoupgrades`**: Permanently stop, disable, and mask automatic background APT timers/services (`apt-daily`, `apt-daily-upgrade`, `unattended-upgrades`) and write `0` periodic settings (backing up originals to `/var/backups/apt-conf/`).
* **`--disable-autoupgrades-only`**: Disable and mask background APT upgrade services/timers, then exit immediately before lock waiting, Flatpak, or package upgrades.
* **`--include-phased-updates`**: Bypass Ubuntu phased rollout protection (`-o APT::Get::Always-Include-Phased-Updates=true`).
* **`--skip-telemetry-cleanup`**: Do not remove ESM announcement/hook files or mask telemetry services.
* **`--keep-vaapi`**: Do not remove `gstreamer1.0-vaapi` if installed.

---

## 8. Detailed Use and Deployment Examples

### Example 1: Standard System Upgrade and Mainline Deployment
```bash
sudo /opt/scripts/ubuntu_upgrade.sh
```

### Example 2: Purging Obsolete System Kernels
```bash
sudo /opt/scripts/ubuntu_kernel_updater.sh --purge-list
sudo /opt/scripts/ubuntu_kernel_updater.sh --purge
```

### Example 3: Disabling Background Automatic Upgrades
```bash
sudo /opt/scripts/ubuntu_upgrade.sh --disable-autoupgrades
```

Or disable and exit without upgrading:
```bash
sudo /opt/scripts/ubuntu_upgrade.sh --disable-autoupgrades-only
```

### Example 4: Preserving Phased Rollouts While Skipping Telemetry/VAAPI Policy Changes
```bash
sudo /opt/scripts/ubuntu_upgrade.sh --skip-telemetry-cleanup --keep-vaapi
```
