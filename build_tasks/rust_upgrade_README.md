# Rust Upgrade Automation Tool: Architecture & Operational Manual

This document provides a technical reference and operational guide for `rust_upgrade.sh`, an automated shell script designed to manage Rust toolchain deployments and configure target standard libraries on Linux build environments.

---

## 1. Application Overview and Objectives

The `rust_upgrade.sh` utility automates the acquisition, extraction, installation, and post-install linking of the Rust programming language toolchain along with the Windows cross-compilation target (`x86_64-pc-windows-gnu`) and the Linux Musl static compilation target (`x86_64-unknown-linux-musl`). 

### Core Objectives
* **Consistency**: Standardizes the installed compiler and target library versions across build agents.
* **Flexibility**: Supports two discrete installation targets: global system-wide deployment or prefix-isolated local directory installations.
* **Resiliency**: Implements strict error detection at each state transition (downloads, archive extractions, directory navigation, and install scripts) to prevent partial or corrupted installations.

---

## 2. Architecture and Design Choices

The script runs in strict mode (`set -euo pipefail`) and sources shared modules from `lib/`: [`lib/pkg_core.sh`](lib/pkg_core.sh), [`lib/pkg_transfer.sh`](lib/pkg_transfer.sh), [`lib/pkg_archive.sh`](lib/pkg_archive.sh), [`lib/pkg_json.sh`](lib/pkg_json.sh), and [`lib/pkg_rust.sh`](lib/pkg_rust.sh). It uses standard Unix/Linux system utilities alongside those shared helpers.

### Toolchain and Target Packaging Separation
Rust separates host-specific toolchain binaries (`rustc`, `cargo`) from target-specific standard libraries (`rust-std`). The architecture of the script reflects this:
1. It downloads and extracts the host toolchain package (`rust-${VERSION}-${ARCH}-unknown-linux-gnu.tar.xz`).
2. It separately downloads and extracts the target standard library packages:
   - Windows GNU target: `rust-std-${VERSION}-${ARCH}-pc-windows-gnu.tar.xz`
   - Linux Musl target: `rust-std-${VERSION}-${ARCH}-unknown-linux-musl.tar.xz`
3. It sequentially runs the vendor-provided `install.sh` executable for each package (host toolchain, Windows GNU target, and Linux Musl target).

### Installation Target Models

The tool supports two installation modes with distinct system isolation profiles:

| Dimension | SYSTEM Mode (Default) | LOCAL Mode (`--local`) |
| :--- | :--- | :--- |
| **Primary Prefix** | `/usr/local` | `/var/opt/rust` |
| **Binary Linkage** | Direct copy to `/usr/local/bin` | Symbolic links in `/usr/local/bin` pointing to `/var/opt/rust/bin/*` |
| **Directory Owner** | `root:root` | `builder:users` (post-install chown) |
| **Isolation Profile** | Shared (merged with host utilities) | Isolated (confined to a dedicated directory tree) |
| **Target Use Case** | Production builders, containers, clean VM templates | Multi-user development environments, shared hosts |

### Failure Defensiveness
The script uses defensive programming techniques:
* **Strict Mode & Trap Handling**: Runs with `set -euo pipefail`, activating `pkg_core.sh`'s `ERR` trap and routing `INT`/`TERM`/`HUP` cleanly through `cleanup()`.
* **Null-Safety / Quoting**: All variable references are double-quoted to prevent execution failures on paths containing space characters or unexpected wildcard expansions.
* **Input & Archive Safety**: Validates explicit `--version` values via `rust_validate_semver`, rejects `..` in `--package-citools`, verifies upstream `.sha256` checksums before extracting or installing as `root`, and validates archive entry names plus symlink/hardlink targets via `validate_tar_entries` before extracting `--linters` archives.
* **Checked Operations**: Directory traversal operations (`cd`, `pushd`, and `popd`) are validated. Failure to enter a directory immediately aborts execution (`|| exit 1`) instead of executing subsequent operations in the wrong folder.
* **Secure Downloads**: Uses `rust_download_dist_archive` (`lib/pkg_rust.sh` → `download_asset`, `--max-time 600`, atomic `.part` promotion, SHA-256 verification, and verified cache-hit reuse).

---

## 3. Data Flow and Control Logic

### Operational Flow Diagram

```mermaid
graph TD
    A["Start Script"] --> B{"Check: Is --help or --detect?"}
    B -- "Yes" --> D["Parse arguments"]
    B -- "No" --> C{"Check: Is root user?"}
    C -- "No" --> E["Exit with Error 02"]
    C -- "Yes" --> D
    D --> F{"Check: Help requested?"}
    F -- "Yes" --> G["Show help & Exit 0"]
    F -- "No" --> H{"Check: Detect requested?"}
    H -- "Yes" --> I["Run detection logic & Exit 0"]
    H -- "No" --> J{"Check: Valid flag combination?"}
    J -- "No" --> K["Show error, help & Exit 1"]
    J -- "Yes" --> K2{"Check: Standalone Linters?"}
    K2 -- "Yes" --> LA["Linter Installation / Extraction"]
    K2 -- "No" --> L["Get local rustc version"]
    L --> M{"Check: Upgrade mode?"}
    M -- "AUTO" --> N["Fetch latest stable version from manifest"]
    N --> O["Set RUST_VERSION to latest stable"]
    M -- "VERSION" --> O
    O --> P{"Check: Local == RUST_VERSION?"}
    P -- "No" --> S{"Check: Install directory exists?"}
    P -- "Yes" --> Q{"Check: Is --force specified?"}
    Q -- "Yes" --> S
    Q -- "No" --> R["Print up-to-date message & Exit 0"]
    S -- "No" --> T["Exit with Error 03"]
    S -- "Yes" --> U{"Check: Disk space >= 1GB (6GB w/ source linters)?"}
    U -- "No" --> V["Exit with Error 08"]
    U -- "Yes" --> W["Clean old extracted dirs"]
    W --> X["Download archives via rust_download_dist_archive (SHA-256 verified, cache reuse)"]
    X --> Y{"Check: Downloads & SHA-256 OK?"}
    Y -- "No" --> Z["Exit with Error 04"]
    Y -- "Yes" --> AA["Extract tar.xz archives (xz -T0)"]
    AA --> AB{"Check: Extraction directories exist?"}
    AB -- "No" --> AC["Exit with Error 06"]
    AB -- "Yes" --> UN{"Check: Install Mode?"}
    UN -- "SYSTEM" --> RUN["Run uninstall.sh if present"]
    UN -- "LOCAL" --> BK["Move RUST_HOME to LOCAL_BACKUP_DIR"]
    RUN --> AD["Execute execInstall for Linux Toolchain"]
    BK --> AD["Execute execInstall for Linux Toolchain"]
    AD --> AE["Execute execInstall for Windows target std lib"]
    AE --> AEM["Execute execInstall for Linux Musl target std lib"]
    AEM --> AF{"Check: Install Mode?"}
    AF -- "SYSTEM" --> AG["Purge downloaded files & folders"]
    AF -- "LOCAL" --> AH["Drop backup, prune dangling & link /usr/local/bin"]
    AH --> AG
    AG --> AI["Verify rustc version & target-list"]
    AI --> AJ{"Check: Linters requested?"}
    AJ -- "No" --> AK["End Script"]
    AJ -- "Yes" --> LA
    
    LA --> LA_CHECK{"Check: Archive provided?"}
    LA_CHECK -- "Yes" --> LA_VAL{"Check: Archive exists & passes traversal check?"}
    LA_VAL -- "No (missing)" --> LA_ERR10["Exit with Error 10"]
    LA_VAL -- "No (corrupted/unsafe)" --> LA_ERR12["Exit with Error 12"]
    LA_VAL -- "Yes" --> LA_EXT["Extract precompiled archive (xz -T0)"]
    LA_EXT --> LA_EXT_VAL{"Check: Extraction OK?"}
    LA_EXT_VAL -- "No" --> LA_ERR12
    LA_EXT_VAL -- "Yes" --> LA_POST{"Check: Install Mode?"}
    
    LA_CHECK -- "No" --> LA_COMP["Check deps & compile linters (fatal exit 16 on failure)"]
    LA_COMP --> LA_POST
    
    LA_POST -- "LOCAL" --> LA_SYM["Generate symlinks in /usr/local/bin"]
    LA_POST -- "SYSTEM" --> AK
    LA_SYM --> AK
```

### Execution Sequencing
1. **Informational Bypass Checks**: Detects if `--help` or `--detect` are specified. If so, permits execution as any user (bypassing the root privilege requirements).
2. **Pre-flight Checks**: Confirms uid is `0` (root) for all installation modes.
3. **Argument Parsing and Validation**: Evaluates command-line flags, checks for mutually exclusive options (`--version`, `--auto`, and `--detect`), validates that `--version` has an argument, and handles `--force` and `--help`.
4. **Rust Detection (if `--detect` is used)**: Scans for an active compiler and packages, parsing sysroot targets and components into a formatted report and terminates immediately.
5. **Version Check and Resolution**: Compares the local version with the target version (either explicitly specified via `--version` or auto-detected via the official stable channel manifest). Exits `0` if they match, unless `--force` is specified.
6. **Download & Space Verification**: Validates free space on `/opt/install` (`1GB` for toolchain-only installs, `6GB` when compiling linters from source including `cargo-c`), removes stale extracted directories, and downloads all 3 archives via `rust_download_dist_archive` (SHA-256 verified against upstream `.sha256` sidecars, atomic `.part` promotion, and verified cache-hit reuse).
7. **Decompression**: Extracts `.tar.xz` archives using parallel `xz -T0` (`tar -I "xz -T0"`) and validates the extracted directory structures.
8. **Backup / Clean Uninstallation**: In `SYSTEM` mode, executes `/usr/local/lib/rustlib/uninstall.sh` if present. In `LOCAL` mode, moves the existing `${RUST_HOME}` to `${RUST_HOME}.bak.$$` (`LOCAL_BACKUP_ACTIVE=true`) so `cleanup()` removes any partial `${RUST_HOME}` and restores the working backup on failure.
9. **Toolchain & Component Installation**: Invokes `execInstall` sequentially for the main toolchain and target standard libraries (Windows GNU and Linux Musl), verifying `$1/install.sh` exists first and passing `--destdir=/var/opt/rust` if `--local` is active.
10. **Linking (Optional)**: If in `LOCAL` mode, removes the backup once all installs succeed, prunes any dangling symlinks in `/usr/local/bin` pointing into `/var/opt/rust/bin/`, and links all executables from `/var/opt/rust/bin/`.
11. **Purge**: Deletes downloaded archives and temporary directories via `safe_rm_f` / `safe_rm_rf` to reclaim disk space.
12. **Verification**: Queries the active `rustc` version and checks target list availability.

---

## 4. Dependencies

The script sources [`lib/pkg_core.sh`](lib/pkg_core.sh) (workspace/trap/safe-rm/`require_opt_value`), [`lib/pkg_transfer.sh`](lib/pkg_transfer.sh) (`fetch_text`/`download_asset`/`verify_file_checksum`), [`lib/pkg_archive.sh`](lib/pkg_archive.sh) (`extract_verified_tar_xz`/`validate_tar_entries`/`create_tar_xz_from_paths`), [`lib/pkg_json.sh`](lib/pkg_json.sh) (`json_escape_strict`), and [`lib/pkg_rust.sh`](lib/pkg_rust.sh) (tool metadata, semver/manifest helpers, verified downloads, `cargo install`, packaging, and unified `--detect`), alongside standard Linux utilities. The following tools must be present on the host environment:

| Dependency | Purpose | Required Minimum Version |
| :--- | :--- | :--- |
| **bash** | Shell interpreter environment | 4.0+ |
| **curl** | HTTPS file downloading | 7.0+ (supporting SSL/TLS protocols) |
| **tar** | Archive extraction | 1.20+ (with `xz` support / `-J` flag) |
| **unzip** | Zip archive processing | 6.0+ |
| **chown** | Target permissions configuration | Coreutils |
| **ln** | Symbolic link generation | Coreutils |

### Linter Compilation Build Dependencies (Source Compilation Only)

When installing linters by compiling them from source (the default behavior of `--linters` when no precompiled linter archive path is provided), the host system must satisfy the following additional library and compilation dependencies:

| Dependency | Purpose | Red Hat/CentOS/Alma (dnf) | Ubuntu/Debian/Mint (apt) |
| :--- | :--- | :--- | :--- |
| **C compiler** | Compiling intermediate C-bindings (gcc or clang) | `gcc` / `gcc-c++` | `build-essential` |
| **pkg-config** | Locating system library paths for Cargo build scripts | `pkgconf` | `pkg-config` |
| **OpenSSL headers** | Development libraries for TLS/HTTPS networking support | `openssl-devel` | `libssl-dev` |
| **zlib headers** *(warn)* | Optional check for `cargo-c` / `libgit2` crates | `zlib-devel` | `zlib1g-dev` |
| **libcurl headers** *(warn)* | Optional check for `cargo-c` / `curl-sys` crates | `libcurl-devel` | `libcurl4-openssl-dev` |

The script executes early-stage validation checks for `gcc`/`clang` (honoring `CC` plus lowercase/uppercase `CC_<target>`), `pkg-config`, and OpenSSL before starting source builds, aborting with exit codes `13` (OpenSSL), `14` (C Compiler), or `15` (pkg-config) if any is missing. Missing `zlib` or `libcurl` headers emit warnings. Setting `RUST_CARGO_CACHE_DIR` reuses a persistent `CARGO_HOME` (with a note that files created as `root` may be root-owned).

> [!IMPORTANT]
> **No Compilation Dependencies for Precompiled Binary Deployments**
>
> If you deploy the linters by extracting a precompiled package (e.g. executing `sudo ./rust_upgrade.sh --linters /opt/done/rust-linters-<version>-<date>-<dist><os_id>-<arch>.tar.xz`), **none of the above compiler or C development libraries are required**. 
> The script will extract the precompiled binaries directly into the sysroot and establish symlinks immediately, avoiding compilation entirely.

---

## 5. Command Line Arguments

The script processes parameters non-positionally:

| Parameter | Type | Description | Default Value | Required |
| :--- | :--- | :--- | :--- | :--- |
| **`--version <version>`** | String | Target Rust toolchain version to install (e.g. `1.96.0`). | *None* | **No** (Either this, `--auto`, or `--detect` must be specified) |
| **`--auto`** | Flag | Auto-detects the latest stable version and upgrades if a new version is available. | *Inactive* | **No** (Either this, `--version`, or `--detect` must be specified) |
| **`--detect [text\|json]`** | Flag + optional arg | Scans the system for an active Rust installation and prints a report listing paths, versions, targets, and toolchain components. The optional argument selects the output format: `text` (default) for a human-readable table; `json` for a machine-readable JSON object. Does **not** require root privileges. | `text` | **No** (Either this, `--version`, or `--auto` must be specified) |
| **`--local`** | Flag | Forces compiler binaries to be installed in `/var/opt/rust` with symbolic link entrypoints, rather than installing to `/usr/local`. | *Inactive* (System Mode) | **No** |
| **`--force`** | Flag | Forces download and installation even if the detected local Rust version matches the target version. Also triggers systematic re-installation of all linters. | *Inactive* | **No** |
| **`--core-components`** | Flag | Excludes optional toolchain components (`rust-docs`, `rust-docs-json-preview`, `rust-analysis-<arch>-unknown-linux-gnu`, `rust-analysis-<arch>-unknown-linux-musl`, `rust-analysis-<arch>-pc-windows-gnu`, and `llvm-bitcode-linker-preview`) during toolchain installation. | *Inactive* | **No** |
| **`--linters [<path>]`** | String (optional) | Installs Rust code quality tools. If `<path>` is specified, validates (including symlink/hardlink targets) and extracts precompiled linter binaries directly from the archive instead of compilation. Otherwise compiles them (including `cargo-c`, which installs `cargo-capi`, `cargo-cbuild`, `cargo-cinstall`, `cargo-ctest`). Requires root. Cannot be combined with `--detect`. | *Inactive* | **No** |
| **`--package-citools [<path>]`** | String (optional) | Packages all installed linter binaries atomically into a `tar.xz` archive (`xz -T0` + integrity check) for distribution. Rejects `..` in `<path>`. Automatically enables `--linters`. If `[<path>]` is omitted, defaults to `/opt/done/rust-linters-<version>-<date>-<dist><os_id>-<arch>.tar.xz`. | *Inactive* | **No** |
| **`--log [<path>]`** | String (optional) | Redirects script output to the specified log file in append mode (when combined with `--detect json`, redirects `stderr` only so `stdout` stays pure JSON). If `[<path>]` is omitted, defaults to `/var/log/rust_upgrade.log`. | `/var/log/rust_upgrade.log` | **No** |
| **`--help, -h`** | Flag | Displays the usage help menu and exits. | *Inactive* | **No** |

### Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `RUST_CARGO_LOCKED` | `false` | Set `true` to skip sparse-index fetch + `cargo update` and run `cargo install --locked` directly against the bundled `Cargo.lock`. |
| `RUST_STRICT_UNLOCKED` | `false` | Set `true` to fail instead of falling back to the bundled `Cargo.lock` / registry `--locked` if fetching, `cargo update`, or building updated dependencies fails (contradicts `RUST_CARGO_LOCKED=true`). |
| `RUST_CARGO_CACHE_DIR` | Ephemeral temp dir | Persistent `CARGO_HOME` override (files created as `root` may be root-owned). |
| `RUST_CRATE_WORK_ROOT` | `/opt/install` (or temp dir) | Optional parent directory for temporary `.crate` extraction and `cargo update` builds. |
| `RUST_CACHE_BASE` | `/var/cache/rust` | Base cache directory for Rust build caches (derives default `SCCACHE_DIR`; root-safe default avoids shared `/tmp`). |
| `SCCACHE_DIR` | `${RUST_CACHE_BASE}/sccache` | Persistent `sccache` directory (created automatically; `RUSTC_WRAPPER` is disabled if unwritable). |
| `RUSTC_WRAPPER` | *(unset)* | Optional wrapper (e.g., `sccache`). Health-checked via `--version`; auto-unset when compiling `sccache` itself, broken, or missing. |
| `SCCACHE_CACHE_SIZE` | `5G` | Maximum `sccache` disk cache size. |

> [!NOTE]
> **Linter Update and Rebuilding Strategy**
> 
> * **Transitive Dependency Refresh (Security Default)**: Modern `cargo install <crate>` honors the bundled `Cargo.lock` inside published `.crate` tarballs even without `--locked`, so stale or yanked transitive dependencies would otherwise persist. By default, `rust_cargo_install_tool` queries the sparse index CDN (`index.crates.io`) for the highest MSRV-compatible non-yanked stable release, downloads the SHA-256-verified `.crate` from `static.crates.io`, runs `cargo update --manifest-path ...`, and installs from `--path ... --locked --force`. If fetching, updating, or building with the refreshed lockfile fails (and `RUST_STRICT_UNLOCKED` is not `true`), it falls back to the bundled `Cargo.lock` (and then registry `--locked`), emits a security summary warning, saves the full log to `/var/log/rust_upgrade/<crate>.fallback.log` (mode `600`, auto-removed on a subsequent clean build), and prints key error/warning lines to `stderr`.
> * **Strict Locked Mode (`RUST_CARGO_LOCKED=true`)**: Uses `cargo install <crate> --locked` directly against the registry, preserving the bundled `Cargo.lock` and Cargo's default skip behavior when the same top-level crate version is already installed.

---

## 6. Detailed Examples

### Example 1: Global System Installation (Standard Build Server)
Performs a standard upgrade to version `1.96.0` directly under `/usr/local`.
```bash
# Execute as root
sudo ./rust_upgrade.sh --version 1.96.0
```
**Output Log Sample:**
```text
============================ RUST INSTALLER FOR LINUX ========================================

>> 0- Downloading Rust archives: rust-1.96.0-x86_64-unknown-linux-gnu.tar.xz, rust-std-1.96.0-x86_64-pc-windows-gnu.tar.xz, rust-std-1.96.0-x86_64-unknown-linux-musl.tar.xz

>> 1- Extracting Rust archive: rust-1.96.0-x86_64-unknown-linux-gnu.tar.xz, rust-std-1.96.0-x86_64-pc-windows-gnu.tar.xz, rust-std-1.96.0-x86_64-unknown-linux-musl.tar.xz

>> 2- Installing Rust version [1.96.0 -> rust-1.96.0-x86_64-unknown-linux-gnu]
...
>> 2- Installing Rust version [1.96.0 -> rust-std-1.96.0-x86_64-pc-windows-gnu]
...
>> 2- Installing Rust version [1.96.0 -> rust-std-1.96.0-x86_64-unknown-linux-musl]
...
>> 3- SYSTEM mode: Rust binaries are installed in [/usr/local/bin]

>> 4- Purging Rust archives [rust-1.96.0-x86_64-unknown-linux-gnu.tar.xz, rust-std-1.96.0-x86_64-pc-windows-gnu.tar.xz, rust-std-1.96.0-x86_64-unknown-linux-musl.tar.xz]

Rust installation was successful: rustc 1.96.0 (ac68faa20 2026-05-25)

Supported targets:
x86_64-unknown-linux-gnu
x86_64-unknown-linux-musl
x86_64-pc-windows-gnu
```

### Example 2: Prefix-Isolated Installation (Developer Environment)
Installs version `1.96.0` in `/var/opt/rust` and links executable entrypoints.
```bash
# Execute as root
sudo ./rust_upgrade.sh --version 1.96.0 --local
```
**Resulting System Layout:**
* Binaries reside in: `/var/opt/rust/bin/` (e.g. `/var/opt/rust/bin/rustc`)
* Symlinks generated in: `/usr/local/bin/rustc` -> `/var/opt/rust/bin/rustc`
* Ownership configured to: `builder:users` for the `/var/opt/rust` tree.

### Example 3: Force Reinstallation (Up-to-Date Override)
Forces download and reinstallation even if the target version is already detected as active.
```bash
# Execute as root
sudo ./rust_upgrade.sh --version 1.96.0 --force
```

### Example 3b: Core Components Only Installation (Minimal Footprint)
Installs Rust version `1.96.0` globally but skips optional components such as documentation and preview target linkers.
```bash
# Execute as root
sudo ./rust_upgrade.sh --version 1.96.0 --core-components
```

> [!NOTE]
> **Excluded Components Details under `--core-components`**
>
> When the `--core-components` flag is activated, the installer dynamically queries the package manifest and excludes the following optional components:
> 
> * **`rust-docs`**: The local HTML documentation for the Rust standard library, compiler, and book. Used for offline browsing. Skipping this significantly reduces the installation footprint and prevents copying tens of thousands of small HTML files.
> * **`rust-docs-json-preview`**: The JSON-formatted representation of the Rust documentation, used by experimental offline documentation tools.
> * **`rust-analysis-<arch>-unknown-linux-gnu`**: Compiler analysis metadata files for the host Linux compilation target. These files are used by IDEs and code intelligence engines to query types and definitions. They are not required for compiling code or standard Cargo operations.
> * **`rust-analysis-<arch>-unknown-linux-musl`**: Compiler analysis metadata files for the Linux Musl static compilation target (`x86_64-unknown-linux-musl`). These files are used by IDEs and source analysis engines to query types and definitions. They are not required for compiling static Musl binaries.
> * **`rust-analysis-<arch>-pc-windows-gnu`**: Compiler analysis metadata files for the Windows cross-compilation target (`x86_64-pc-windows-gnu`). These files are used by IDEs and source analysis engines to query types and definitions. They are not required for standard cross-compilation or building binaries.
> * **`llvm-bitcode-linker-preview`**: An experimental linker utility allowing direct LLVM bitcode linking. This is an optional toolchain component not required for standard toolchain or target building.

### Example 4: Rust Installation Detection (Text Format — Default)
Runs in informational mode as any user (no root permissions required) to report current Rust installation status and components.
```bash
./rust_upgrade.sh --detect
# or explicitly:
./rust_upgrade.sh --detect text
```
**Output Sample:**
```text
=============================================================================
                      RUST INSTALLATION DETECTION REPORT
=============================================================================
[1] Core Binaries & Locations
-----------------------------
  rustc path:    /usr/local/bin/rustc
  rustc version: rustc 1.96.0 (ac68faa20 2026-05-25)
  cargo path:    /usr/local/bin/cargo
  cargo version: cargo 1.96.0 (30a34c682 2026-05-25)
  Sysroot path:  /usr/local
  Host target:   x86_64-unknown-linux-gnu

[2] Installed Standard Library Targets
--------------------------------------
  - x86_64-unknown-linux-gnu
  - x86_64-unknown-linux-musl
  - x86_64-pc-windows-gnu

[3] Installed Toolchain Components
----------------------------------
  - rustc
  - cargo
  - rust-std
  - rustfmt-preview
  - clippy-preview

[4] Switchable Components
-------------------------
  Component                                  Status
  ---------                                  ------
  rust-docs                                  Installed
  rust-docs-json-preview                     Excluded
  rust-analysis-x86_64-unknown-linux-gnu     Installed
  rust-analysis-x86_64-unknown-linux-musl    Installed
  rust-analysis-x86_64-pc-windows-gnu        Installed
  llvm-bitcode-linker-preview                Excluded

[5] Code Quality & Linter Tools
-------------------------------
  Tool                   Status          Version
  ----                   ------          -------
  bindgen                Not Installed   -
  cargo-audit            Not Installed   -
  cargo-bloat            Not Installed   -
  cargo-capi             Not Installed   -
  cargo-cbuild           Not Installed   -
  cargo-cinstall         Not Installed   -
  cargo-ctest            Not Installed   -
  cargo-deny             Not Installed   -
  cargo-geiger           Not Installed   -
  cargo-machete          Not Installed   -
  cargo-nextest          Not Installed   -
  cargo-outdated         Not Installed   -
  cargo-semver-checks    Not Installed   -
  cargo-tarpaulin        Not Installed   -
  cargo-udeps            Not Installed   -
  sccache                Not Installed   -
  clippy                 Installed       0.1.96 (ac68faa20c 2026-05-25)
  rust-analyzer          Installed       1.96.0 (ac68faa 2026-05-25)
  rustfmt                Installed       1.9.0-stable (ac68faa20c 2026-05-25)
=============================================================================
```

### Example 5: Rust Installation Detection (JSON Format)
Returns a machine-readable JSON object — ideal for CI pipelines, monitoring scripts, or tooling that needs to parse Rust installation metadata programmatically.
```bash
./rust_upgrade.sh --detect json
```
**Output Sample:**
```json
{
  "status": "found",
  "rustc": {
    "path": "/usr/local/bin/rustc",
    "version": "rustc 1.96.0 (ac68faa20 2026-05-25)"
  },
  "cargo": {
    "path": "/usr/local/bin/cargo",
    "version": "cargo 1.96.0 (30a34c682 2026-05-25)"
  },
  "sysroot": "/usr/local",
  "host_target": "x86_64-unknown-linux-gnu",
  "std_targets": [
    "x86_64-unknown-linux-gnu",
    "x86_64-unknown-linux-musl",
    "x86_64-pc-windows-gnu"
  ],
  "toolchain_components": [
    "rustc",
    "cargo",
    "rust-std",
    "rustfmt-preview",
    "clippy-preview"
  ],
  "switchable_components": {
    "rust-docs": "installed",
    "rust-docs-json-preview": "excluded",
    "rust-analysis-x86_64-unknown-linux-gnu": "installed",
    "rust-analysis-x86_64-unknown-linux-musl": "installed",
    "rust-analysis-x86_64-pc-windows-gnu": "installed",
    "llvm-bitcode-linker-preview": "excluded"
  },
  "linters": {
    "bindgen": "not_installed",
    "cargo-audit": "not_installed",
    "cargo-bloat": "not_installed",
    "cargo-capi": "not_installed",
    "cargo-cbuild": "not_installed",
    "cargo-cinstall": "not_installed",
    "cargo-ctest": "not_installed",
    "cargo-deny": "not_installed",
    "cargo-geiger": "not_installed",
    "cargo-machete": "not_installed",
    "cargo-nextest": "not_installed",
    "cargo-outdated": "not_installed",
    "cargo-semver-checks": "not_installed",
    "cargo-tarpaulin": "not_installed",
    "cargo-udeps": "not_installed",
    "sccache": "not_installed",
    "clippy": "installed",
    "rust-analyzer": "installed",
    "rustfmt": "installed"
  },
  "linter_details": {
    "bindgen": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-audit": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-bloat": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-capi": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-cbuild": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-cinstall": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-ctest": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-deny": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-geiger": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-machete": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-nextest": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-outdated": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-semver-checks": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-tarpaulin": {
      "status": "not_installed",
      "version": "-"
    },
    "cargo-udeps": {
      "status": "not_installed",
      "version": "-"
    },
    "sccache": {
      "status": "not_installed",
      "version": "-"
    },
    "clippy": {
      "status": "installed",
      "version": "0.1.96 (ac68faa20c 2026-05-25)"
    },
    "rust-analyzer": {
      "status": "installed",
      "version": "1.96.0 (ac68faa 2026-05-25)"
    },
    "rustfmt": {
      "status": "installed",
      "version": "1.9.0-stable (ac68faa20c 2026-05-25)"
    }
  }
}
```
**Not-found response (JSON):**
```json
{
  "status": "not_found",
  "message": "No active Rust installation detected in PATH or standard location."
}
```

### Example 6: Install with Code Quality Tools
Installs Rust and immediately follows up with the full linter suite. Can be combined with `--version` or `--auto`, and optionally with `--local`.
```bash
# Specific version + linters (system-wide)
sudo ./rust_upgrade.sh --version 1.96.0 --linters

# Auto-detect latest + linters (local prefix)
sudo ./rust_upgrade.sh --auto --local --linters
```

### Example 7: Standalone Linter Installation
Adds code quality tools to an **existing** Rust installation without downloading or modifying the compiler. Useful when Rust is already at the desired version and you just want to layer in the linting suite.
```bash
# Option A: Compile and install linters from source (default)
sudo ./rust_upgrade.sh --linters

# Option B: Extract and install precompiled linters from a tar.xz distribution archive
sudo ./rust_upgrade.sh --linters /opt/done/rust-linters-1.96.0-20260601-el9-x86_64.tar.xz
```
**Note:** `--linters` standalone is **incompatible** with `--detect`. If `--version` or `--auto` is also specified, the full install pipeline runs first and linters are applied after.

> For a complete description of every tool installed, see [Section 7 — Code Quality Tools Reference](#7-code-quality-tools-reference).


### Example 8: Packaging Linter Binaries
Runs the linter verification/installation loop and packages all installed linter binaries into a `.tar.xz` distribution archive under `/opt/done`.
```bash
# Packaging with the default filename (rust-linters-<version>-<date>-<dist><os_id>-<arch>.tar.xz)
sudo ./rust_upgrade.sh --package-citools

# Packaging with a custom archive filename
sudo ./rust_upgrade.sh --package-citools custom-linter-distribution.tar.xz
```

### Example 9: Logging and Output Redirection

Redirects all stdout and stderr output generated by the script to a log file in append mode. This is particularly useful for cron jobs, background upgrades, or automated configuration tooling (e.g., Ansible, Puppet).

```bash
# Redirect to the default log location (/var/log/rust_upgrade.log)
sudo ./rust_upgrade.sh --auto --log

# Redirect to a custom log file FQDN
sudo ./rust_upgrade.sh --version 1.96.0 --local --log /opt/install/logs/rust_install_1.96.0.log
```

**Note:** If the log file or its parent directories do not exist, they will be automatically created (using `mkdir -p`) before execution starts. Because it runs in **append mode**, subsequent runs of the script will append to the end of the log rather than overwriting it, preserving execution histories.

### CI/CD and Production Deployment Best Practices

To achieve fast, reproducible linter deployments across multiple build agents of the same OS platform without compiling them from source on each machine:

1. **Initialize the Master Build Agent**:
   Compile and install the Rust toolchain along with the linter suite and package them into a redistributable archive:
   ```bash
   sudo /opt/scripts/rust_upgrade.sh --auto --package-citools
   ```
   This auto-detects the stable compiler, builds the 13 third-party cargo crates (producing 16 cargo-tool executables including `bindgen-cli`'s `bindgen`, `cargo-c`'s 4 binaries, and `sccache`, plus the builtin components), and packages them atomically to `/opt/done/rust-linters-<version>-<date>-<dist><os_id>-<arch>.tar.xz`.

2. **Deploy Subordinate Build Agents**:
   Distribute the generated archive to target servers and extract it directly into their Rust paths, avoiding compilation time or external dependency fetches:
   ```bash
   sudo /opt/scripts/rust_upgrade.sh --auto --linters /opt/done/rust-linters-<version>-<date>-<dist><os_id>-<arch>.tar.xz
   ```

---

## 7. Code Quality Tools Reference

This section is the authoritative reference for every tool installed by `--linters`, organized by category. These tools collectively cover the full code quality lifecycle from security scanning to binary size profiling.

---

### 7.0 Tool Summary

| Tool | Category | Type | Purpose |
| :--- | :--- | :--- | :--- |
| **clippy** | Linting | Toolchain component | Canonical Rust linter — detects correctness, style, and idiomatic issues |
| **rustfmt** | Formatting | Toolchain component | Official Rust code formatter |
| **rust-analyzer** | Code Analysis | Toolchain component | Real-time IDE diagnostics, autocomplete, and code intelligence |
| **cargo-audit** | Security | Cargo tool | Audits `Cargo.lock` against the RustSec advisory database for known vulnerabilities |
| **cargo-deny** | Security | Cargo tool | Enforces license, duplicate dependency, and advisory policies across the workspace |
| **cargo-geiger** | Analysis | Cargo tool | Detects and counts uses of `unsafe` Rust in crates and their dependencies |
| **cargo-machete** | Analysis | Cargo tool | Detects unused dependencies in `Cargo.toml` (stable, no nightly required) |
| **cargo-semver-checks** | Analysis | Cargo tool | Detects semver-breaking API changes between versions |
| **cargo-tarpaulin** | Coverage | Cargo tool | Generates LCOV/HTML code coverage reports (Linux only) |
| **cargo-nextest** | Testing | Cargo tool | Parallel test runner with JUnit XML output for CI pipelines |
| **cargo-bloat** | Performance | Cargo tool | Analyzes what is consuming space in compiled binaries |
| **cargo-c** | C-ABI Build | Cargo tool | Installs `cargo-capi`, `cargo-cbuild`, `cargo-cinstall`, `cargo-ctest` to build/install C-ABI libs, headers, and `.pc` files |
| **cargo-outdated** | Performance | Cargo tool | Reports crate dependencies that have newer versions available |
| **cargo-udeps** | Analysis | Cargo tool | Unused dependency detection (built and run with `RUSTC_BOOTSTRAP=1`) |
| **sccache** | Build Cache | Cargo tool | Shared compilation cache wrapper (`RUSTC_WRAPPER=sccache`, `SCCACHE_DIR`, `SCCACHE_CACHE_SIZE`) |
| **bindgen-cli** | FFI Bindgen | Cargo tool | Installs `bindgen` to generate Rust FFI bindings from C/C++ headers (uses runtime `libclang`) |

> **Note:** `rust_cargo_install_tool` defaults to querying `index.crates.io` with MSRV filtering, downloading SHA-256-verified `.crate` archives from `static.crates.io`, running `cargo update`, and installing from `--path --locked --force` to pull patched transitive dependencies, with a guarded fallback to the bundled `Cargo.lock` / registry `--locked` and end-of-run security summary warning for any crate that falls back. Set `RUST_CARGO_LOCKED=true` for strict `--locked` builds, or `RUST_STRICT_UNLOCKED=true` to disable the fallback and fail instead. Compilation failures during `--linters` are **fatal** (`exit 16`), and packaging failures exit `18`, ensuring CI/CD pipelines never silently publish incomplete linter archives. Missing `cargo` emits an error and returns `1`. Non-zero `--version` probes in `--detect` are reported as `Broken` (`"broken"`).

---

### 7.1 Linting & Formatting

These tools enforce code correctness and style at the language level. They ship as official Rust toolchain components and are added via `rustup component add`.

#### clippy
- **Type:** Toolchain component
- **Install:** `rustup component add clippy`
- **Objective:** Catch correctness bugs, performance anti-patterns, and non-idiomatic code before compilation errors surface.
- **Description:** Clippy is the official, community-maintained Rust linter with over 700 configurable lint rules grouped into categories: `correctness`, `style`, `complexity`, `perf`, `pedantic`, `nursery`, and `cargo`. Rules can be suppressed per-item with `#[allow(...)]` or configured project-wide via `clippy.toml`. Clippy is integrated into `cargo clippy` and should be run as part of every CI pipeline check.

#### rustfmt
- **Type:** Toolchain component
- **Install:** `rustup component add rustfmt`
- **Objective:** Enforce a consistent, authoritative code style across the entire codebase automatically.
- **Description:** rustfmt formats Rust source code according to the official Rust Style Guide. It is deterministic and idempotent — formatting a formatted file produces no changes. Style rules are configurable via `rustfmt.toml`. Run with `cargo fmt` for workspace-wide formatting, or `cargo fmt --check` in CI to fail on unformatted code.

#### rust-analyzer
- **Type:** Toolchain component
- **Install:** `rustup component add rust-analyzer`
- **Objective:** Provide a fast, state-of-the-art language server for IDE features, autocompletion, compile errors/warnings, and semantic code navigation.
- **Description:** `rust-analyzer` is the official compiler frontend and Language Server Protocol (LSP) implementation for Rust. It parses source code to provide real-time compilation warnings, inline type hints, syntax checking, code formatting, refactoring actions, and code navigation (e.g. go to definition). It is widely integrated into modern IDEs (VS Code, Neovim, IntelliJ) and AI coding agents.

---

### 7.2 Security

These tools identify known vulnerabilities and policy violations in your dependency graph before they reach production.

#### cargo-audit
- **Type:** Cargo tool
- **Install:** `cargo install cargo-audit`
- **Objective:** Identify crates in `Cargo.lock` that have published security advisories in the [RustSec Advisory Database](https://rustsec.org/).
- **Description:** `cargo audit` fetches the RustSec advisory database and cross-references every locked dependency against known CVEs and security advisories. It reports vulnerability severity, affected version ranges, and patched versions. Supports output as JSON for automated pipelines. Should be run regularly and as a mandatory CI gate before any release build.

#### cargo-deny
- **Type:** Cargo tool
- **Install:** `cargo install cargo-deny`
- **Objective:** Enforce workspace-wide policies on licenses, banned crates, duplicate dependencies, and security advisories via a declarative configuration file.
- **Description:** `cargo deny` checks four policy categories: `licenses` (ensure all dependencies use approved SPDX licenses), `bans` (reject specific crates or versions), `advisories` (RustSec-based, like cargo-audit), and `sources` (restrict allowed crate registries). Configured via `deny.toml`. Highly recommended for any project with compliance or supply-chain security requirements.

---

### 7.3 Static Analysis

These tools perform deep structural analysis of your code and dependency graph to surface hidden quality issues.

#### cargo-geiger
- **Type:** Cargo tool
- **Install:** `cargo install cargo-geiger`
- **Objective:** Quantify the `unsafe` Rust surface area across your entire dependency tree to assess risk.
- **Description:** `cargo geiger` recursively scans all crates in your workspace and dependency graph, counting the number of `unsafe` functions, expressions, traits, and implementations in each. It produces a hierarchical report categorizing crates as `safe` (zero unsafe), `unsafe` (contains unsafe code), or `forbids-unsafe` (has `#![forbid(unsafe_code)]`). Essential for security audits and for enforcing memory-safety policies.

#### cargo-machete
- **Type:** Cargo tool
- **Install:** `cargo install cargo-machete`
- **Objective:** Detect dependencies declared in `Cargo.toml` that are never actually used in source code.
- **Description:** `cargo machete` performs static string-matching analysis on your Rust source files to identify `[dependencies]` entries that are not referenced by any `use`, `extern crate`, or feature flag. It runs on the stable toolchain, is extremely fast, and produces zero false positives for common patterns. Ideal for keeping the dependency tree lean and reducing compile times. Compare with `cargo-udeps` for a more thorough alternative.

#### cargo-semver-checks
- **Type:** Cargo tool
- **Install:** `cargo install cargo-semver-checks`
- **Objective:** Automatically detect breaking changes in public Rust APIs between releases to prevent accidental semver violations.
- **Description:** `cargo semver-checks` compares the public API of the current crate version against the previously published version on crates.io (or a locally specified baseline). It flags changes that are breaking under semver rules — removed functions, changed signatures, removed trait impls, etc. — even when the compiler itself does not catch them. Integrates cleanly into release CI pipelines with `cargo semver-checks check-release`.

#### cargo-udeps
- **Type:** Cargo tool
- **Install:** `cargo install cargo-udeps` (installed directly on stable)
- **Objective:** Detect unused dependencies with full compile-time accuracy.
- **Description:** `cargo udeps` checks your crate tree for unused dependencies. While it normally requires a nightly compiler, it can be run on the stable compiler by prefixing the command with `RUSTC_BOOTSTRAP=1` (e.g. `RUSTC_BOOTSTRAP=1 cargo udeps`), making a nightly toolchain or `rustup` completely unnecessary. It catches cases that static analysis tools like `cargo-machete` might miss (such as proc-macro usage).

---

### 7.4 Code Coverage

#### cargo-tarpaulin
- **Type:** Cargo tool
- **Install:** `cargo install cargo-tarpaulin`
- **Platform:** Linux only (uses `ptrace`)
- **Objective:** Measure how much of your source code is actually executed by your test suite.
- **Description:** `cargo tarpaulin` instruments your binary and runs tests, tracking which source lines are hit. It generates reports in multiple formats: plain text (console), LCOV (for integration with coverage dashboards like Codecov or SonarQube), Cobertura XML (Jenkins), and HTML. Particularly useful for identifying untested code paths in complex parsing or error-handling logic. Run with `cargo tarpaulin --out Html --output-dir ./coverage/`.

---

### 7.5 Testing

#### cargo-nextest
- **Type:** Cargo tool
- **Install:** `cargo install cargo-nextest`
- **Objective:** Replace `cargo test` with a faster, more informative test runner designed for CI environments.
- **Description:** `cargo nextest` runs each test in its own process (improving isolation and crash recovery), executes tests in parallel with configurable thread pools, and produces clean, color-coded output. It supports **JUnit XML output** (`--profile ci`) for direct integration with Jenkins, GitHub Actions, and GitLab CI test result parsers. It is a drop-in replacement: `cargo nextest run` instead of `cargo test`. Typically 1.5×–3× faster than the built-in test runner on multi-core build machines.

---

### 7.6 Performance & Dependency Management

#### cargo-bloat
- **Type:** Cargo tool
- **Install:** `cargo install cargo-bloat`
- **Objective:** Identify which functions and crates contribute most to the final binary size.
- **Description:** `cargo bloat` analyzes the compiled binary's symbol table and reports the largest contributors to binary size by function, crate, or section. Run with `cargo bloat --release` for production binaries, or `cargo bloat --release --crates` for a per-crate summary. Especially useful in this environment for monitoring the size of the cross-compiled `leanctx` Windows binary (`cargo bloat --release --target x86_64-pc-windows-gnu`) or static Linux binary (`cargo bloat --release --target x86_64-unknown-linux-musl`).

#### cargo-outdated
- **Type:** Cargo tool
- **Install:** `cargo install cargo-outdated`
- **Objective:** Report which crate dependencies have newer versions available on crates.io.
- **Description:** `cargo outdated` queries the crates.io registry and compares current `Cargo.toml` version constraints against the latest compatible and absolute latest releases. It highlights dependencies that are behind the latest SemVer-compatible release (`--depth 1`) as well as transitive dependencies (`--root-deps-only` to scope to direct deps). Useful for scheduled dependency refresh cycles and for ensuring the project is not accumulating security debt through outdated transitive dependencies.

---

### 7.7 C-ABI Library Building (`cargo-c`)

- **Type:** Cargo tool (multi-binary crate)
- **Install:** `cargo install cargo-c` (via `rust_cargo_install_tool`)
- **Installed binaries:** `cargo-capi`, `cargo-cbuild`, `cargo-cinstall`, `cargo-ctest` (no `cargo-c` executable exists)
- **Objective:** Build, test, and install C-ABI-compatible libraries (`.so`/`.a`/`.dll`), generated C headers (`.h`), and `pkg-config` (`.pc`) files from Rust crates.
- **Notes:** On Linux, `cargo-c` requires OpenSSL development headers and may also need `zlib` and `libcurl` headers (warnings are emitted when absent). All 4 installed binaries are tracked individually in `--detect` and bundled by `--package-citools`.

---

### 7.8 Build Caching (`sccache`)

- **Type:** Cargo tool
- **Install:** `cargo install sccache` (via `rust_cargo_install_tool`; `RUSTC_WRAPPER` is auto-unset while building `sccache` itself)
- **Objective:** Cache compiled Rust artifacts across builds and tool updates to speed up rebuilds.
- **Notes:** Honor `RUST_CACHE_BASE` (default `/var/cache/rust` on Linux), `SCCACHE_DIR` (default `${RUST_CACHE_BASE}/sccache`), `SCCACHE_CACHE_SIZE` (default `5G`), and `RUSTC_WRAPPER` (health-checked with `--version`; auto-unset if missing, broken, or if `SCCACHE_DIR` is not writable). Active daemons are stopped cleanly via `rust_stop_sccache_server` after tool installation and during `cleanup()`.

---

### 7.9 C/C++ FFI Bindings (`bindgen-cli`)

- **Type:** Cargo tool
- **Install:** `cargo install bindgen-cli` (via `rust_cargo_install_tool`)
- **Installed binary:** `bindgen` (no `bindgen-cli` executable exists)
- **Objective:** Automatically generate Rust FFI bindings to C and C++ libraries from header files.
- **Notes:** Default features include `runtime`, so `libclang` is loaded dynamically at runtime via `libloading` rather than linked at compile time (`bindgen --version` exits `0` without loading `libclang`). Executing `bindgen` to parse headers requires LLVM/Clang `libclang 11.0+` on the system (per `bindgen` `0.73.2`'s `clang-sys` `clang_11_0` feature; set `LIBCLANG_PATH` on Windows if not on `PATH`).

---

## 8. Exit Codes Reference

| Exit Code | Error Name / Condition | Description |
| :--- | :--- | :--- |
| `1` | `Argument / Manifest / Cargo Error` | Invalid CLI usage/semver, failed stable manifest fetch, or missing `cargo` binary. |
| `2` | `Root Required` | Non-root user invoked an install/build/package mode. |
| `3` | `Invalid Base Folder` | `/opt/install` does not exist. |
| `4` | `Download / SHA-256 Failure` | Failed to download archive or verify upstream `.sha256` checksum. |
| `5` | `Extraction Error` | Failed to extract one of the downloaded Rust `.tar.xz` archives. |
| `6` | `Extracted Layout Invalid` | Expected extracted directory missing after decompression. |
| `7` | `Vendor Install Failed` | Missing `$dir/install.sh` or non-zero exit from vendor installer (`LOCAL` backup is rolled back). |
| `8` | `Insufficient Disk Space` | Less than `1GB` free (toolchain-only) or `6GB` free (source compilation with `--linters`). |
| `9` | `Missing OS Metadata / Lib` | `OS_DISTRIB`/`OS_ID` could not be determined. |
| `10` | `Linter Archive Missing` | Explicitly specified `--linters <path>` file does not exist. |
| `12` | `Linter Extraction / Validation Failed` | Archive failed integrity, traversal/symlink check, or extraction into `INSTALL_ROOT`. |
| `13` | `OpenSSL Headers Missing` | `openssl-devel` / `libssl-dev` not detected. |
| `14` | `C Compiler Missing` | No valid `gcc`/`clang` resolved (including `CC` / `CC_<target>`). |
| `15` | `pkg-config Missing` | `pkg-config` is not installed. |
| `16` | `Tool Compilation Error` | One or more cargo tools failed to build/install from source. |
| `17` | `Unsafe Package Path` | `--package-citools` path contained `..` traversal. |
| `18` | `Packaging Error` | No linter binaries found or `tar.xz` creation/verification failed. |

