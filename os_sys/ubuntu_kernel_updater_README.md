# ubuntu_kernel_updater.sh - Technical Specification and Architecture Document

This document provides a comprehensive overview of the design, architecture, security model, dependencies, and operational characteristics of the `ubuntu_kernel_updater.sh` utility. It is written for senior IT architects and systems administrators.

---

## 1. Application Overview and Objectives

The `ubuntu_kernel_updater.sh` script is a hardened system utility designed to automate three core tasks on Debian, Ubuntu, and Linux Mint distributions:
1. **Upstream Mainline Kernel Deployment:** Auto-detects the newest stable mainline Linux kernel with a complete `amd64` build from the official Ubuntu kernel archives, verifies integrity via `amd64/CHECKSUMS` (SHA256, plus fail-closed `CHECKSUMS.gpg` verification when available), and performs staged deployment with rollback protection.
2. **Hardened Kernel Purging:** Identifies and purges obsolete mainline (custom/untracked) and official (packaged/tracked) kernel installations (including orphaned untracked base header directories in `/usr/src`) to prevent `/boot` and `/usr/src` exhaustion, while preserving the active booted kernel, the newest packaged distribution kernel, held (`hi`) packaged kernels, and the newest custom mainline kernel.
3. **Atomic Boot Symlink Management:** Automatically maps and updates `/boot/vmlinuz`, `/boot/initrd.img`, and optionally `.old` versions (as well as `/` equivalents if present) to point to the newest and second-newest valid kernels, ensuring no dangling links exist.

### Objectives
- **System Stability:** Stage file deployments, back up overwritten targets, verify checksums, and roll back partial changes (including repairing boot symlinks) on any failure before commit.
- **Space Optimization:** Maintain healthy `/boot` and `/usr/src` partitions by cleaning obsolete modules, headers (including untracked mainline base header dirs), and boot images.
- **Zero Lock-in:** Operate outside the native APT database for mainline deployments, ensuring that the official package manager database remains untouched and compatible.
- **Modular DRY Architecture:** Sources [`lib/system.sh`](lib/system.sh) (which auto-routes to [`lib/debian_sys.sh`](lib/debian_sys.sh) inside `validate_debian_os`) for unified logging (`init_system_logging`), root validation, OS checks, dependency validation, storage capacity safeguards, 4-point APT/dpkg transaction lock auditing, GRUB recovery hardening, and symlink maintenance.

---

## 2. Architecture and Design Choices

### Core Design Principles
- **Decoupled Mainline Deployment:** Mainline kernels downloaded from `kernel.ubuntu.com/mainline/` are extracted via `dpkg-deb -x` and deployed to `/boot`, `/lib/modules`, and `/usr/src` instead of being registered via `dpkg -i`, protecting the host APT database from unresolved dependencies.
- **Two-Layer Foundation Library ([`lib/system.sh`](lib/system.sh) + [`lib/debian_sys.sh`](lib/debian_sys.sh)):**
  - `lib/system.sh` is sourced first and supplies `init_system_logging`, `require_root`, `verify_dependencies`, `validate_debian_os`, `check_storage_capacity`, `update_link`, and `harden_grub_config`. Neither library mutates caller shell options (`set -euo pipefail`) or `umask`.
  - `validate_debian_os` dynamically loads `lib/debian_sys.sh` (failing hard if missing), which supplies `resolve_version_sort_cmd`, `inspect_and_wait_for_package_locks`, `update_boot_symlinks`, `_get_sorted_boot_kernels`, `DEFAULT_APT_OPTS`, and `check_system_reboot_status`.
- **Upfront Candidate Fallback & Exact ABI Resolution:** Queries `MAINLINE_INDEX_URL` with `PROBE_CURL_OPTS` (no `--retry-all-errors` on HTTP 404) and inspects up to the 10 newest non-RC candidate releases in descending version order. Skips candidates whose `amd64/` directory is missing or lacks the exact 4 generic `.deb` packages (`linux-image-(unsigned-)?*-generic_*_amd64.deb`, `linux-modules-*-generic_*_amd64.deb`, `linux-headers-*-generic_*_amd64.deb`, and `linux-headers-*_all.deb`). Extracts the exact kernel ABI string (`TARGET_KVER`, e.g., `7.4.0-070400-generic`) and base name (`TARGET_BASE`, e.g., `7.4.0-070400`) from the `linux-modules-*` filename to eliminate substring collisions and `.0` release mismatches.
- **Integrity Verification (`CHECKSUMS` + `CHECKSUMS.gpg`):** Downloads `${BASE_URL}/CHECKSUMS` (without `-C -`), extracts the `# Checksums-Sha256:` block for the exact 4 selected filenames, validates 64-hex-digit digests, and enforces `sha256sum -c` before unpacking. When `CHECKSUMS.gpg` and `gpg` are available, inspects `gpg --status-fd 1 --batch --verify`: hard-fails immediately on `BADSIG`, `REVKEYSIG`, `EXPSIG`, `EXPKEYSIG`, or unexpected errors, and warns-and-continues only when the signing key is absent (`NO_PUBKEY`).
- **Staged Deployment & Transactional Rollback:**
  - Traps `EXIT`, `INT`, and `TERM` to clean up staging/temp paths, restore `.bak.$$` backups, and re-run `update_boot_symlinks` if deployment fails before `DEPLOY_COMMITTED=true`.
  - Refuses overwriting the active running kernel's live `/lib/modules/${TARGET_KVER}` tree even when `--force` is passed (failing fast before downloading).
  - Stages `/lib/modules` and `/usr/src` copies into `.staging.$$` before `mv -T`, keeping prior non-active copies in `.bak.$$` until commit.
  - Copies regular non-symlink `/boot/*` payloads to `.tmp.$$`, calls `sync`, backs up existing files to `.bak.$$`, and moves atomically into place. Backs up existing `initrd.img-${MODULE_DIR_NAME}` before `update-initramfs -u` (deleting partial backups immediately on copy failure).
  - Marks `/run/reboot-required` and `/run/reboot-required.pkgs` via `mark_reboot_required()` only **after** `update-grub` succeeds (and when detecting an already-installed pending-reboot kernel on disk in non-detect mode).
- **Atomic Symlink Management:** `update_link()` creates a temporary directory (`mktemp -d`) in the target directory, creates the symlink inside it, and atomically replaces the destination via `mv -Tf`, removing the temp directory on both success and failure.
- **GRUB Recovery Hardening:** `harden_grub_config()` ensures `GRUB_TIMEOUT_STYLE=menu`, `GRUB_TIMEOUT=5`, `GRUB_RECORDFAIL_TIMEOUT=5`, and `panic=30` in `GRUB_CMDLINE_LINUX_DEFAULT`. Preserves `quiet` and omits `nomodeset` unless explicitly opted in (`GRUB_REMOVE_QUIET=true` / `GRUB_FORCE_NOMODESET=true`). Guards against multiple `GRUB_CMDLINE_LINUX_DEFAULT=` entries, strips single or double quotes, and writes timestamped backups (`/etc/default/grub.YYYYMMDD-HHMMSS`) preserving exact trailing newlines.
- **Pre-Flight Storage Capacity Guards:** `check_storage_capacity()` performs a single `df -P -BM` query per mount point (parsing relative to `[0-9]+%` to tolerate empty/spaced filesystem names and mount points with spaces), verifying `/` has at least 2,560 MB and `/boot` has at least 150 MB free before downloading or staging.
- **4-Point APT Lock & Concurrency Management:** `inspect_and_wait_for_package_locks()` audits `/var/lib/dpkg/lock-frontend`, `/var/lib/dpkg/lock`, `/var/cache/apt/archives/lock`, and `/var/lib/apt/lists/lock` via `fuser`/`lsof` with `ps -fp` diagnostics, waits up to 120s on contention, skips remediation hooks when `is_detect=true`, and logs remaining locker PIDs/processes on timeout. Persistent D-Bus daemons like `packagekitd` are excluded from the process-table `pgrep` check so idle daemons do not block execution; real lock contention from them is still caught by `fuser`/`lsof`.
- **usrmerge-Safe Purge Ownership Checking:** `is_packaged_module_dir()` checks `dpkg-query -S` against **both** `/usr/lib/modules/<ver>` and `/lib/modules/<ver>`, plus exact membership in `PACKAGED_KERNELS_ARR`, preventing packaged distro fallback kernels from being misclassified as custom untracked kernels on usrmerge systems (Ubuntu 24.04 / Linux Mint 22.3).
- **Script-Wide Mutual Exclusion:** Enforces single-instance execution via `flock` on file descriptor 9 (`/run/kernel_updater.lock`), closed (`9>&-`) when invoking `update-grub`.
- **Conditional DKMS Autoinstallation:** Detects registered DKMS modules via `dkms status` and runs `dkms autoinstall -k "${MODULE_DIR_NAME}"` prior to initramfs generation.
- **Dry-Run System Auditing (`--detect`):** Non-destructive audit mode that scans purge candidates, probes upstream releases and exact ABIs, checks locks/storage/GRUB without executing writes, hook callbacks, or deletions. When combined with `--purge-list` or `--purge`, exits after reporting purge results without falling through to network deployment checks.

### Assumptions
- **Architecture:** Target system is `amd64` (`x86_64`).
- **OS Compatibility:** Debian-family distribution (`ubuntu`, `debian`, `linuxmint`, or derivative with `ID_LIKE` matching `debian`/`ubuntu` in `/etc/os-release`).
- **Network Access:** Outbound HTTPS access to `kernel.ubuntu.com`.

### Edge Cases Handled
- **In-Progress Upstream Builds (HTTP 404):** Automatically skips candidate releases missing `amd64/` or any of the 4 core `.deb` packages and selects the newest complete stable build.
- **`.0` Release Naming:** Maps `v7.4` to exact package ABI `7.4.0-070400-generic` and base `7.4.0-070400`.
- **usrmerge Package Ownership:** Protects packaged kernels tracked under `/usr/lib/modules/<ver>` as well as `/lib/modules/<ver>`.
- **Held Packaged Kernels (`hi`):** Preserves `dpkg`-held kernel packages during `--purge`.
- **Untracked Base Header Cleanup:** Removes `/usr/src/linux-headers-${base_kver}` during custom purges only when not owned by `dpkg` and not shared by any active, kept custom, or packaged kernel.
- **Orphaned `/boot` Images & Symlinked Module Dirs:** Warns on `/boot/vmlinuz-*` lacking a `/lib/modules/<ver>` directory and ignores symlinks in `/lib/modules/*`.
- **Leftover Temp/Backup Boot Files:** `_get_sorted_boot_kernels()` skips `*.tmp`, `*.tmp.*`, `*.bak`, and `*.bak.*` files.
- **Shared Base Headers (Packaged):** Only purges base non-flavored packages (`linux-*-<base_ver>`) when no sibling flavor matching `${base_ver}-*` or `${base_ver}` remains installed.
- **Single Kernel Environments:** Removes `.old` symlinks from `/boot` and `/` when only one valid kernel exists.
- **Pre-Reboot Re-installation Prevention & Custom Kernel Protection:** Detects already-installed `TARGET_KVER` pending reboot (writes `/run/reboot-required` and exits cleanly) and protects the newest custom mainline kernel on disk from purging.
- **Missing `linux-version`:** Falls back automatically to `sort -V`.

---

## 3. Data Flow and Control Logic

### Operational Flow Diagram

```mermaid
graph TD
    A[Start] --> B[Source lib/system.sh & init_system_logging]
    B --> C[Parse CLI Flags: while loop & conflict checks]
    C -->|"--help / -h"| H[Show Help & Exit]
    C --> D{require_root EUID == 0}
    D -->|No| D1[Abort: Security Error]
    D -->|Yes| E{validate_debian_os auto-routes lib/debian_sys.sh}
    E -->|Unsupported / Missing lib| E1[Abort]
    E -->|Supported| F[verify_dependencies & 0640 log file]
    F --> G[Acquire flock /run/kernel_updater.lock & resolve_version_sort_cmd]

    G -->|"--purge / --purge-list / --detect"| I[Execute Purge Scan]
    I --> I1[Query dpkg-query for installed & held packaged kernels]
    I1 --> I2[Identify LATEST_PACKAGED_KERNEL, CURRENT_ACTIVE & held kernels]
    I2 --> I3[Identify newest custom mainline kernel via usrmerge-safe check]
    I3 --> I4[Warn on orphaned /boot/vmlinuz-* & list custom/packaged candidates]
    I4 --> I5{Mode?}
    I5 -->|"--purge-list or --detect+--purge*"| I6[Print summary & Exit]
    I5 -->|"--detect (standalone)"| J[Proceed to Dry Deployment Pipeline]
    I5 -->|"--purge"| I7[Remove custom assets & unshared base headers]
    I7 --> I8[Lock wait & apt-get DEFAULT_APT_OPTS purge + autoremove --purge]
    I8 --> I9[harden_grub_config, update_boot_symlinks & update-grub]
    I9 --> I10[Report post-purge metrics & Exit]

    G -->|"-f / --force / Default"| J[Execute Mainline Deployment Pipeline]
    J --> J0[inspect_and_wait_for_package_locks 120 & check_storage_capacity]
    J0 --> J1{Is --detect?}
    J1 -->|No| J2[Create mktemp staging dir & trap EXIT INT TERM rollback]
    J1 -->|Yes| J3[Probe top 10 stable candidates with PROBE_CURL_OPTS]
    J2 --> J3
    J3 --> J4[Select newest complete 4-deb generic set & extract exact TARGET_KVER]
    J4 --> J5{CURRENT_KERNEL == TARGET_KVER?}
    J5 -->|"Yes (--force)"| J5a[Refuse live overwrite & Exit]
    J5 -->|"Yes (no --force)"| J5b[Log & Exit 0]
    J5 -->|No| J6{Installed on disk?}
    J6 -->|"Yes and not --force"| J6a[mark_reboot_required & Exit 0]
    J6 -->|"No or --force"| J7{Is --detect?}
    J7 -->|Yes| J7a[Print resolved plan, harden_grub_config detect & Exit 0]
    J7 -->|No| J8[Download CHECKSUMS + optional CHECKSUMS.gpg]
    J8 --> J9[Verify GPG fail-closed on BADSIG/REVKEYSIG/EXPSIG/EXPKEYSIG]
    J9 --> J10[Download 4 exact .debs & verify SHA256 via sha256sum -c]
    J10 --> J11[Unpack via dpkg-deb -x & validate layout]
    J11 --> J12[Stage /lib/modules & /usr/src via .staging.$$/.bak.$$ + mv -T]
    J12 --> J13[Atomic /boot deploy via .tmp.$$ + sync + .bak.$$ + mv -f]
    J13 --> J14[depmod, conditional dkms autoinstall & backed-up update-initramfs]
    J14 --> J15[harden_grub_config, update_boot_symlinks, update-grub & mark_reboot_required]
    J15 --> J16[DEPLOY_COMMITTED=true, discard backups & report metrics]
```

### Data Sequencing (Mainline Pipeline)
1. **Candidate Resolution Phase:** Fetches `https://kernel.ubuntu.com/mainline/` -> Sorts up to 10 newest non-RC tags descending -> Probes `${candidate}/amd64/` -> Selects the newest release containing the exact 4 generic `.deb` files -> Extracts `TARGET_KVER` and `TARGET_BASE`.
2. **Download & Verification Phase:** Downloads `CHECKSUMS` (and `CHECKSUMS.gpg` if available), verifies GPG fail-closed on bad/expired/revoked signatures, downloads the 4 exact `.deb` files (no `-C -`), validates 64-hex-digit digests, and runs `sha256sum -c`.
3. **Staged Deploy & Commit Phase:** Unpacks in staging -> Deploys modules, headers, and `/boot` images with `.staging.$$`/`.tmp.$$` and `.bak.$$` backups -> Runs `depmod`, optional `dkms autoinstall`, `update-initramfs`, `harden_grub_config`, `update_boot_symlinks`, `update-grub`, and `mark_reboot_required` -> Commits and cleans backups.

---

## 4. Dependencies

### Shared Foundation Libraries
- **[`lib/system.sh`](lib/system.sh):** Universal Linux foundation layer (`init_system_logging`, `require_root`, `verify_dependencies`, `validate_debian_os`, `check_storage_capacity`, `get_lock_pids`, `get_active_pkg_managers`, `update_link`, `harden_grub_config`).
- **[`lib/debian_sys.sh`](lib/debian_sys.sh):** Debian/Ubuntu domain layer auto-loaded by `validate_debian_os` (`resolve_version_sort_cmd`, `inspect_and_wait_for_package_locks`, `_get_sorted_boot_kernels`, `update_boot_symlinks`, `DEFAULT_APT_OPTS`, `check_system_reboot_status`).

### System Utilities (verified upfront via `verify_dependencies`)
- **`curl`**, **`dpkg-deb`**, **`dpkg-query`**, **`sha256sum`**, **`awk`**, **`depmod`**, **`update-initramfs`**, **`update-grub`**.

### Additional / Optional Utilities
- **`bash` (>= 4.0)**, **`sed`**, **`grep`**, **`df`**, **`uname`**, **`sync`**, **`install`**, **`flock`**.
- **`gpg` (Optional):** Verifies `CHECKSUMS.gpg` when installed (fails closed on invalid signatures; warns on `NO_PUBKEY`).
- **`fuser` / `lsof` (Optional):** Package manager lock holder PID auditing.
- **`linux-version` (Optional):** Debian kernel version sorting (falls back to `sort -V`).
- **`dkms` (Optional):** Out-of-tree module auto-installer.

---

## 5. Security Assessment

### Encryption & Integrity Verification
- All outgoing requests use **HTTPS** via `curl -sSf`.
- Every downloaded `.deb` is verified against the `# Checksums-Sha256:` block in `${BASE_URL}/CHECKSUMS` using `sha256sum -c` (requiring exact filename match and 64-hex-digit digest) before `dpkg-deb -x` runs.
- `CHECKSUMS.gpg` verification is fail-closed on `BADSIG`, `REVKEYSIG`, `EXPSIG`, `EXPKEYSIG`, or unexpected errors (even when `NO_PUBKEY` also appears); warns-and-continues only on `NO_PUBKEY` alone.

### Log & File Permissions
- Runs with `umask 022` and creates/enforces `0640` permissions on `/var/log/kernel_updater.log`.
- No secrets, API keys, or credentials are stored or handled.

### Authentication & Privilege Model
- Requires `EUID == 0` via `require_root`; non-root callers exit immediately with status `1`.
- Recommended ownership/permissions:
  ```bash
  sudo chown root:root /opt/scripts/ubuntu_kernel_updater.sh
  sudo chmod 700 /opt/scripts/ubuntu_kernel_updater.sh
  ```

### Kernel Preservation Guarantees
1. **Active Kernel Safeguard:** Refuses purging `CURRENT_ACTIVE` (`uname -r`) and refuses overwriting its live `/lib/modules/${CURRENT_ACTIVE}` tree even with `--force`.
2. **Packaged Fallback Safeguard:** Protects `LATEST_PACKAGED_KERNEL` and detects packaged module dirs under both `/usr/lib/modules/<ver>` and `/lib/modules/<ver>`.
3. **Held Package Safeguard:** Preserves `dpkg`-held (`hi`) packaged kernels.
4. **Newest Custom Kernel Safeguard:** Preserves `latest_custom_kernel` pending reboot.
5. **Single-Kernel Fail-Safe:** Exits safely with `FOUND_ANY=false` if no redundant kernels exist.

---

## 6. Code Quality Assessment and Linting

### Linting
Passes **ShellCheck** cleanly across the script and both sourced libraries:
```bash
/var/opt/tools/shellcheck -s bash -x /opt/scripts/ubuntu_kernel_updater.sh /opt/scripts/ubuntu_upgrade.sh /opt/scripts/lib/system.sh /opt/scripts/lib/debian_sys.sh
```

### Key Coding Safeguards
- **`set -euo pipefail` + `umask 022`:** Enforced in the entry script (libraries do not mutate caller options).
- **Signal Traps & Rollback:** `EXIT`, `INT`, and `TERM` trap rolls back incomplete deployments, restores `.bak.$$` backups, cleans staging/temp files, and repairs boot symlinks.
- **Strict Version Regex:** Custom purges enforce `[ "${#kver}" -gt 6 ] && [[ "$kver" =~ ^[0-9][0-9a-zA-Z.-]+$ ]]` (and the same check on `base_kver`) prior to deletion.
- **Strict CLI Parsing:** `while` loop supports compatible combinations (e.g., `--detect --force`), rejects unknown/extra arguments, and rejects conflicting `--purge` + `--purge-list`.

---

## 7. Command Line Arguments

| Option | Long Option | Description | Default |
| :--- | :--- | :--- | :--- |
| `-h` | `--help` | Renders the usage matrix and exits. | `false` |
| `-f` | `--force` | Force re-download, unpack, and reinstall of a non-active kernel already on disk, or bypass pre-flight storage capacity warnings. Refuses overwriting the currently running kernel's live `/lib/modules` tree. | `false` |
| N/A | `--purge-list` | Scans and displays older custom mainline and packaged distribution kernels eligible for removal. | `false` |
| N/A | `--purge` | Safely purges redundant older custom mainline kernels (plus unshared untracked base header dirs) and older non-held packaged distribution kernels, preserving active, newest packaged fallback, and newest custom kernels. | `false` |
| N/A | `--detect` | Dry-run audit mode: scans purge candidates, checks locks/storage/GRUB, probes upstream availability, and prints exact actions without writes or deletions. | `false` |

Compatible flags may be combined (e.g., `--detect --force`, `--detect --purge-list`). `--purge-list` and `--purge` are mutually exclusive.

### Optional Environment Variables (GRUB Hardening)
- `GRUB_REMOVE_QUIET=true` — Remove `quiet` from `GRUB_CMDLINE_LINUX_DEFAULT` (default: `false`).
- `GRUB_FORCE_NOMODESET=true` — Add `nomodeset` to `GRUB_CMDLINE_LINUX_DEFAULT` (default: `false`).

---

## 8. Detailed Operational Examples

### Example 1: Querying Eligible Kernels (`--purge-list`)
```bash
sudo /opt/scripts/ubuntu_kernel_updater.sh --purge-list
```

### Example 2: Purging Obsolete Kernels (`--purge`)
```bash
sudo /opt/scripts/ubuntu_kernel_updater.sh --purge
```

### Example 3: Upstream Stable Kernel Check and Deployment (Default)
```bash
sudo /opt/scripts/ubuntu_kernel_updater.sh
```

### Example 4: Dry-Run Mode (`--detect`)
```bash
sudo /opt/scripts/ubuntu_kernel_updater.sh --detect
```

Sample output:
```text
[+] [2026-12-20 16:20:01] Current filesystem metrics:
[+] [2026-12-20 16:20:01]   -> Root (/) : / (104G free / 26% used)
[+] [2026-12-20 16:20:01]   -> Boot     : / (104G free / 26% used)
[+] [2026-12-20 16:20:01] [DETECT] Scanning system for custom mainline and packaged distribution kernel instances...
[+] [2026-12-20 16:20:02] [DETECT] Would purge custom kernel components for version: 6.8.0-155-generic
[+] [2026-12-20 16:20:02] [DETECT] Verifying bootloader configurations for recovery safety...
[+] [2026-12-20 16:20:02] [DETECT] Would update system boot symlinks
[+] [2026-12-20 16:20:02] [DETECT] Would rebuild system bootloader layout configuration maps (update-grub)
[+] [2026-12-20 16:20:02] [DETECT] Initializing dry mainline kernel deployment pipeline...
[+] [2026-12-20 16:20:02] Inspecting APT/dpkg transaction locks and active package managers...
[+] [2026-12-20 16:20:02] No active transaction locks detected. Package manager locks are clear.
[+] [2026-12-20 16:20:02] Filesystem capacity metrics:
[+] [2026-12-20 16:20:02]   -> Root (/) : / (106234M free / 26% used) (free: 106234 MB, recommended >= 2560 MB)
[+] [2026-12-20 16:20:02]   -> Boot     : / (106234M free / 26% used) (free: 106234 MB, recommended >= 150 MB)
[+] [2026-12-20 16:20:02] Storage capacity check passed. Filesystems have sufficient headroom.
[+] [2026-12-20 16:20:02] Auto-detecting latest stable upstream kernel...
[+] [2026-12-20 16:20:04] Latest stable version detected: v7.4 (target ABI: 7.4.0-070400-generic)
[+] [2026-12-20 16:20:04] [DETECT] Resolved remote asset registry matrix at https://kernel.ubuntu.com/mainline/v7.4/amd64...
[+] [2026-12-20 16:20:04] [DETECT] Would download core components:
[+] [2026-12-20 16:20:04] [DETECT]   -> linux-image-unsigned-7.4.0-070400-generic_7.4.0-070400.202612202132_amd64.deb
[+] [2026-12-20 16:20:04] [DETECT]   -> linux-modules-7.4.0-070400-generic_7.4.0-070400.202612202132_amd64.deb
[+] [2026-12-20 16:20:04] [DETECT]   -> linux-headers-7.4.0-070400-generic_7.4.0-070400.202612202132_amd64.deb
[+] [2026-12-20 16:20:04] [DETECT]   -> linux-headers-7.4.0-070400_7.4.0-070400.202612202132_all.deb
[+] [2026-12-20 16:20:04] [DETECT] Would verify SHA256 checksums from https://kernel.ubuntu.com/mainline/v7.4/amd64/CHECKSUMS
[+] [2026-12-20 16:20:04] [DETECT] Would unpack architectures into a temporary secure staging workspace.
[+] [2026-12-20 16:20:04] [DETECT] Would deploy system modules to: /lib/modules/7.4.0-070400-generic
[+] [2026-12-20 16:20:04] [DETECT] Would deploy development headers to: /usr/src/linux-headers-7.4.0-070400 and /usr/src/linux-headers-7.4.0-070400-generic
[+] [2026-12-20 16:20:04] [DETECT] Would atomically deploy kernel images to: /boot
[+] [2026-12-20 16:20:04] [DETECT] Would run depmod -a 7.4.0-070400-generic to rebuild hardware module maps.
[+] [2026-12-20 16:20:04] [DETECT] Would run dkms autoinstall (if DKMS is registered)
[+] [2026-12-20 16:20:04] [DETECT] Would compile initial RAM disk boot environment for version: 7.4.0-070400-generic
[+] [2026-12-20 16:20:04] [DETECT] Verifying bootloader configurations for recovery safety...
[+] [2026-12-20 16:20:04] [DETECT] Would update system boot symlinks (/boot/vmlinuz -> vmlinuz-7.4.0-070400-generic, etc.)
[+] [2026-12-20 16:20:04] [DETECT] Would update GRUB boot options (update-grub)
```
