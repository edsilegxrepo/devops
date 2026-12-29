# Architecture Reference: Rust Windows Toolchain & Linter Automation

This document provides a detailed architectural specification and user guide for `rust_upgrade_win.sh`, a unified bash utility designed to automate the build, packaging, deployment, and detection of a customized Rust compilation toolchain on Windows environments utilizing Cygwin or MSYS2.

---

## 1. Application Overview and Objectives

The primary objective of `rust_upgrade_win.sh` is to manage the lifecycle of a corporate Rust development toolchain targeting both Windows (`x86_64-pc-windows-gnu`) and Linux (`x86_64-unknown-linux-gnu`) environments. It ensures that developers and CI/CD agents operate with identical compiler versions and pre-configured static analysis (linter) suites.

### Core Objectives:
*   **Version Standardization:** Automated retrieval and compilation of stable Rust compilers directly from the official manifest channels.
*   **Linter Bundling:** Automatic compilation and packaging of high-priority static analysis and security tools into a single linter archive.
*   **Dual-Target Support:** Configures the Windows host toolchain with the Linux target standard libraries, enabling seamless cross-compilation from Windows to Linux.
*   **Zero-Configuration Environment:** Automatically generates runtime shims (`env.sh`, `env.bat`) and Cargo target link configurations (`config.toml`) to bootstrap developer workstations without manual intervention.

---

## 2. Architecture and Design Choices

The utility coordinates system-level processes, compilers, and archive utilities while sourcing shared modules directly from `lib/`: [`lib/pkg_core.sh`](lib/pkg_core.sh), [`lib/pkg_transfer.sh`](lib/pkg_transfer.sh), [`lib/pkg_archive.sh`](lib/pkg_archive.sh), [`lib/pkg_json.sh`](lib/pkg_json.sh), and [`lib/pkg_rust.sh`](lib/pkg_rust.sh) (avoiding unused `pkg_wsl.sh`/`pkg_pipeline.sh`). It divides its behavior into isolated, modular phases (Detect, Build, Package, Deploy) governed by defensive shell execution settings (`set -euo pipefail`).

```mermaid
graph TD
    A[CLI Invocation] --> B{Parse Mode}
    B -->|--detect| C[Shared Detection Engine: pkg_rust.sh]
    B -->|--build| D[Build Sandbox Engine]
    B -->|--deploy| E[Deployment Engine]
    
    C --> C1[Query PATH & target-dir + resolve_cc]
    C --> C2[Query Parallel Linter Versions]
    C --> C3[Generate Report / Strict JSON]
    
    D --> D1[Parallel Download + SHA-256 Cache Reuse]
    D1 --> D2[Parallel Extract to Staging: mktemp]
    D2 --> D3[Persistent Cargo & .rustc_version Tool Cache]
    D3 --> D4[Parallel Compile: cargo-c + LLD Linker]
    D4 --> D5[Atomic Archive Generation: tar + xz -T0]
    
    E --> E1[Validate Entries & Extract to Staging]
    E --> E2[Optional --core-components Filter]
    E --> E3[Backup & Rollback Swap to Target Dir]
    E --> E4[Write Cargo Config, env shims & REG_EXPAND_SZ PATH]
```

### 2.1. Performance and Efficiency Optimizations
To achieve optimal execution speeds under Windows file systems (NTFS) and shell emulation layers (Cygwin/MSYS2), several architectural performance patterns are utilized:

1.  **LLVM Linker (LLD) Optimization & Sandbox-Only Auto-Copying:**
    *   Linking is historically the slowest step of Cargo compilation on Windows.
    *   During linter compilation, the script dynamically scans the resolved GCC installation and the host `PATH` for the LLVM linker (`ld.lld.exe` / `lld.exe`) and validates it with `--version`.
    *   If missing or broken inside our own `BOOTSTRAP_BIN_DIR` sandbox, it copies `rust-lld.exe` to `ld.lld.exe` inside the sandbox. It **never** mutates external/system MinGW directories (emitting a warning instead).
    *   Additionally, the script replaces the forwarding LLD wrapper inside the sandboxed staging directory with the real `rust-lld.exe` binary to prevent relative path lookup errors during bootstrapped Cargo builds.
    *   If a working LLD is detected, `configure_compiler_env` appends `-C link-arg=-fuse-ld=lld` to `RUSTFLAGS` (preserving any existing flags), replacing the default GNU linker (`ld.exe`). It also normalizes `CC` and `CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER` to forward-slash mixed paths (`to_mixed_path`).
2.  **Persistent Compiler Download Cache (SHA-256 Verified):**
    *   The script routes official dist downloads to a persistent cache directory (`${SYS_TMP_DIR}/devops/downloads`, overridable via `RUST_DOWNLOAD_CACHE_DIR`).
    *   Both host toolchain and Linux `rust-std` archives download concurrently in two background calls to `rust_download_dist_archive` ([`lib/pkg_rust.sh`](lib/pkg_rust.sh)), which fetches `.sha256` sidecars, reuses cached archives when their SHA-256 matches, and downloads atomically via `download_asset` (`--max-time 600`, `.part` temp file, re-download on corrupt cache).
3.  **Persistent Cargo Build Cache:**
    *   Normally, sandboxed Cargo builds download registry indexes and package dependencies from scratch.
    *   This script redirects `CARGO_HOME` to a persistent directory (`${SYS_TMP_DIR}/devops/cargo_cache`), allowing Cargo to reuse package indexes and downloads, cutting build initialization times.
    *   This path can be customized by setting the `RUST_CARGO_CACHE_DIR` environment variable.
4.  **Persistent Compiled Tools Cache (`cargo_compiled_tools` + `.rustc_version` Stamp):**
    *   Compiling all linters from source can take over an hour. The script implements a persistent build cache at `${SYS_TMP_DIR}/devops/cargo_compiled_tools` (overridable via `RUST_PERSISTENT_TOOLS_DIR`).
    *   Each cached tool is checked by all executable names returned by `rust_tool_bins` (so multi-binary crates like `cargo-c` require all 4 binaries: `cargo-capi.exe`, `cargo-cbuild.exe`, `cargo-cinstall.exe`, `cargo-ctest.exe`, and `bindgen-cli` checks `bindgen.exe`).
    *   A `.rustc_version` stamp file records the compiler version used to build the cached tools. Upgrading Rust invalidates the stamp and triggers a clean rebuild; if the active `rustc` version is `"unknown"`, the cache is bypassed and the stamp is not updated.
5.  **Process-Optimized Detection Engine (`lib/pkg_rust.sh`):**
    *   Process spawning (forking) is expensive in Windows shell emulation environments.
    *   During `--detect`, both scripts delegate to `rust_run_detect` in [`lib/pkg_rust.sh`](lib/pkg_rust.sh). Core toolchain probes (`rustc --print sysroot`, `rustc -vV`, `cargo --version`, `resolve_cc`/CC version) and all 18 linter/tool probes (including `bindgen` and `sccache`) run concurrently in background subshells, preserving Windows-specific JSON fields (`c_compiler`, `perl`, and legacy `components` alias).
    *   Version parsing, component manifests, and JSON escaping (`json_escape_strict` with `LC_COLLATE=C` in [`lib/pkg_json.sh`](lib/pkg_json.sh)) use pure Bash builtins with zero `sed`/`cut`/`tr` forks. Non-zero `--version` probes are reported as `Broken` (`"broken"`).
    *   Passing `--log` together with `--detect json` redirects only `stderr` to the log file so `stdout` remains pure JSON.
6.  **LTO and Parallel Codegen Acceleration (`--no-lto`):**
    *   Compiling large Rust tools in release mode defaults to single-threaded code generation and expensive Link-Time Optimization (LTO) to produce highly optimized binaries.
    *   Passing the `--no-lto` flag overrides these defaults by exporting `CARGO_PROFILE_RELEASE_LTO="false"` and `CARGO_PROFILE_RELEASE_CODEGEN_UNITS=256` in the environment.
    *   This forces the compiler to parallelize code generation across all CPU cores and skip the slow LTO phase, reducing `rustc` compilation times by up to 50% with minimal runtime speed impact.
7.  **Parallel Linter Workpool (`--jobs` / `-j`) & Parallel Staging:**
    *   Instead of running `cargo install` sequentially across all **12** third-party crates (**15** executables, including `bindgen-cli`'s `bindgen`, `cargo-c`'s 4 binaries, and `sccache`), uncached tools are dispatched through a parallel workpool (auto-sized from host CPU cores or overridden via `--jobs <n>` / `-j <n>` / `RUST_BUILD_JOBS`).
    *   Each worker uses an isolated staging `--root` (preventing `.crates.toml`/`.crates2.json` lock contention), delegates invocation to `rust_cargo_install_tool` (defaults to querying `index.crates.io` with MSRV filtering, downloading SHA-256-verified `.crate` archives from `static.crates.io`, running `cargo update`, and installing from `--path --locked --force`, with guarded fallback to the bundled `Cargo.lock` / registry `--locked` and a security summary listing any fallback crates; override via `RUST_CARGO_LOCKED=true` or `RUST_STRICT_UNLOCKED=true`; optional `--force`, `RUSTC_BOOTSTRAP=1` for `cargo-udeps`, `RUSTC_WRAPPER` auto-unset when building `sccache`, and per-tool extra args such as `--features=vendored-openssl` for `cargo-c`), shares `CARGO_HOME` with sparse registry indexing (`CARGO_REGISTRIES_CRATES_IO_PROTOCOL=sparse`), and budgets `CARGO_BUILD_JOBS` per worker.
    *   During `--build`, package downloads, archive extraction, `citools` archive creation, and disjoint staging directory copies (`bin`, `lib`, `share`, `etc`, `libexec`) execute in parallel. All active background PIDs (`ACTIVE_BG_PIDS` and `ACTIVE_LINTER_PIDS`) are terminated cleanly in `cleanup()` on interruption.
    *   During `--deploy`, the archive is staged on the same filesystem as `--target-dir` when possible so directory swaps are O(1) NTFS renames.

### 2.2. Architectural Assumptions
*   **MinGW-w64 GCC Runtime:** The host compiler must target `x86_64-pc-windows-gnu` and requires a working MinGW-w64 C compiler (`gcc.exe`) to link native libraries. MSVC toolchains are not supported.
*   **Posix-like Environment:** The host must execute the script via `bash` inside Cygwin or MSYS2. Native Command Prompt or PowerShell script execution is not supported.

### 2.3. Edge Case Mitigation and Error Defensiveness
*   **GNU Tar Colon Bug (`--force-local`):**
    *   GNU `tar` interprets colons in paths (e.g. `f:/stage`) as remote tape drives/hosts.
    *   To prevent extraction failures when handling Windows-style paths, the script appends `--force-local` to all `tar` compress/decompress calls.
*   **Archive Validation & Traversal Protection (`lib/pkg_archive.sh`):**
    *   All toolchain and linter archive extractions go through `extract_verified_tar_xz` → `validate_tar_entries`, which performs a single-pass `awk` scan of `tar -tvf` checking both entry names **and** symlink/hardlink targets for leading `/`, Windows drive prefixes (`^[A-Za-z]:`), and `..` traversal segments.
    *   Standalone linter archives created by `rust_package_citools` use `create_tar_xz_from_paths`, writing atomically via a sibling `.tmp` file and running `verify_tar_xz_integrity` before promotion.
*   **Backup-and-Rollback Deployment:**
    *   The deploy archive is extracted into a staging folder first (`exit 16` on failure).
    *   Existing directories (`bin`, `lib`, `share`, `etc`, `libexec`) are moved aside to `DEPLOY_BACKUP` rather than deleted upfront. If any move or fallback `cp -Rf` fails (including partial copies) or the script is interrupted while `DEPLOY_IN_PROGRESS=true`, all moved/partial directories are cleaned and the original backup is restored (`exit 17`).
*   **Input Validation & Path Normalization:**
    *   Explicit `--version` values are validated via `rust_validate_semver` (`^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$`).
    *   `--target-dir`, `--build-dir`, `--archive-path`, `--linters`, and `--package-citools` paths are normalized via `to_unix_path`.
    *   Linter archive auto-discovery uses `rust_find_latest_linter_archive` (`nullglob` + `is_version_newer` semver ordering with date tie-break); in `--build` mode, it only reuses an archive matching the target `${RUST_VERSION}`.
*   **Core-Components Filtering (`--core-components`):**
    *   During `--deploy --core-components`, the script removes optional linter/cargo executables (all `RUST_BUILTIN_TOOLS` and `RUST_CARGO_BINS`, including `bindgen.exe`, all 4 `cargo-c*.exe`s, and `sccache.exe`), `analysis/`, `share/doc`, `llvm-bitcode-linker.exe`, and excluded manifest entries. It also suppresses auto-resolved `--linters` archive extraction so stripped tools are not re-added.
*   **Smart Cargo Config Merging:**
    *   If a `.cargo/config.toml` already exists in your target directory, the script parses it and appends the Linux target cross-compilation config instead of skipping the file entirely or overwriting it, preserving existing custom configurations.
*   **Force Compilation Override (`--force`):**
    *   If `--force` is specified during Build Mode, the script ignores any auto-discovered precompiled linter packages in the build directory, forcing Cargo to rebuild all code-quality tools from source.
*   **Cygwin cygpath Empty-Input Safeguard:**
    *   By default, calling `cygpath` with an empty string returns `.` (current directory), which could cause accidental folder operations.
    *   The path helper wrappers (`to_win_path`, `to_unix_path`, `to_mixed_path`) delegate to [`lib/pkg_paths.sh`](lib/pkg_paths.sh) (`to_syspath` / `to_posix_path` / `to_mixed_path`) and immediately return `""` on empty inputs.
*   **Safe Registry `PATH` Updates (`REG_EXPAND_SZ` + Broadcast):**
    *   `update_windows_path` passes scope and path values via environment variables (`_RUST_PATH_SCOPE`, `_RUST_PATH_ADD`) into a single-quoted PowerShell script (zero string interpolation / command injection risk).
    *   It uses `Microsoft.Win32.Registry` with `DoNotExpandEnvironmentNames` to preserve `REG_EXPAND_SZ` and unexpanded `%VAR%` entries, deduplicates case-insensitively with trailing backslashes stripped, handles empty `Path` cleanly, and sends a best-effort `WM_SETTINGCHANGE` (`Environment`) broadcast via `SendMessageTimeout`.
*   **Safe Setup Shims (`--path-update script`):**
    *   `env.sh` single-quote-escapes paths safely; `env.bat` doubles literal `%` characters in paths to prevent premature variable expansion.
*   **Destructive Deletion Safeguard & Fast Deletion (`safe_delete`):**
    *   Delegates directory/file removal to [`safe_rm_rf --fast-win`](lib/pkg_core.sh) / `safe_rm_f` (halting with exit code `99` on unsafe/root paths) instead of raw `rm -rf`.
    *   Uses native Windows `cmd.exe //c rmdir //s //q` in the background for directory removal, preceded by an instantaneous filesystem rename (`mv -f --`) to free the build path instantly.
    *   Addresses Windows CLI parsing bugs by stripping trailing slashes before translation to avoid escaped quote (`\"`) errors, and adds the POSIX option terminator (`--`) to protect against paths starting with a hyphen.
    *   Shielded with `|| true` exit-status protection to ensure file locking errors do not abort script EXIT cleanup traps.

---

## 3. Data Flow and Control Logic

### 3.1. Operational Data Flow Sequence
The operational control sequence varies depending on the operational mode:

```mermaid
sequenceDiagram
    autonumber
    actor CLI as Developer/CI agent
    participant Script as rust_upgrade_win.sh
    participant Web as static.rust-lang.org
    participant Disk as Local Download Cache
    participant Sandbox as Temp Staging Sandbox
    participant Target as Target Dir (D:/dev/rust)

    CLI->>Script: Run script with options
    Script->>Script: Parse arguments & validate permissions
    
    note right of Script: Version & Environment Resolution
    Script->>Web: Fetch stable-channel release manifest (if --auto)
    Web-->>Script: Return TOML manifest
    Script->>Script: Resolve stable version and C compiler

    note right of Script: Build Phase (--build)
    Script->>Disk: Check cache for packages
    opt Package not in cache
        Script->>Web: Download compiler package and Linux std lib
        Web-->>Disk: Write xz archives to cache
    end
    Script->>Sandbox: Extract official packages to staging
    Script->>Sandbox: Compile cargo tools (LLD Linker, cached cargo_compiled_tools)
    Script->>Disk: Package unified toolchain and linters into release directory

    note right of Script: Deploy Phase (--deploy)
    Script->>Target: Extract archive to staging (validated against traversal)
    Script->>Target: (Optional) Strip optional components & share/doc
    Script->>Target: Backup existing dirs & swap staged dirs (rollback on error)
    Script->>Target: (Optional) Extract and merge linter binaries into target bin/
    Script->>Target: Write custom Cargo config.toml and env scripts
    Script->>Script: (Optional) Update Registry PATH (REG_EXPAND_SZ + WM_SETTINGCHANGE)

    Script-->>CLI: Print completion report / return status code
```

### 3.2. Script Execution Logic Flow
1.  **Initialization:** Define path helpers, trap registration (`cleanup` for temporary directories), and global constants.
2.  **Argument Parsing:** Match options via a loop. Windows paths (such as `d:/dev/rust`) are captured in their native forward-slash format.
3.  **Permissions Check:** If system PATH updates are requested, query `net session` to confirm Administrator privileges.
4.  **Stable Version Resolution:** If `--auto` is active, call `rust_resolve_latest_stable` ([`lib/pkg_rust.sh`](lib/pkg_rust.sh)) to fetch `channel-rust-stable.toml` and parse/validate the stable version.
5.  **Up-to-Date Verification:** Query the local target compiler via `rust_get_local_version`. If versions match, and no linter installations or force flags are specified, exit early with status `0`.
6.  **Build Mode Execution:**
    *   Download host toolchain and Linux `rust-std` archives in parallel via `rust_download_dist_archive` (SHA-256 verified, cache-hit reuse, `max_time=600`).
    *   Extract both archives in parallel (tracking PIDs in `ACTIVE_BG_PIDS`) and assemble compiler components in a sandboxed staging directory.
    *   Verify the C compiler path using `resolve_cc` (warnings go to `stderr`), falling back to the sandbox-bundled MinGW GCC (`TOOLCHAIN_ROOT/lib/rustlib/.../self-contained/`).
    *   Overwrite the sandboxed LLD forwarding wrapper with the real `rust-lld.exe` binary.
    *   For `cargo-c`, check `OPENSSL_DIR`, `OPENSSL_INCLUDE_DIR`, and MinGW OpenSSL headers; if absent, automatically add `--features=vendored-openssl` when `perl` + `make` are available (warning if `perl` resolves to POSIX Cygwin/MSYS `/usr/bin/perl`).
    *   Execute Cargo builds via the parallel workpool and `rust_cargo_install_tool` (by default querying the sparse index CDN `index.crates.io` with MSRV filtering, downloading SHA-256-verified `.crate` archives from `static.crates.io`, running `cargo update`, and installing from `--path --locked --force`, with guarded fallback to the bundled `Cargo.lock` / registry `--locked`), honoring the `.rustc_version` cache stamp. On a `--locked` fallback, the full log is saved to `${SYS_TMP_DIR}/devops/<crate>.fallback.log` (mode `600`, auto-removed on a subsequent clean build) and key error/warning lines are printed to `stderr`. Any tool build failure exits `15`.
    *   Package compiled linters atomically via `rust_package_citools` (`create_tar_xz_from_paths` with `xz -T0` and integrity check), and assemble the unified deployment bundle.
7.  **Deployment Mode Execution:**
    *   Validate and extract the toolchain archive into a temporary staging folder via `extract_verified_tar_xz` (`exit 16` on failure).
    *   (Optional) If `--core-components` is enabled, strip `analysis/`, `share/doc`, `llvm-bitcode-linker.exe`, and excluded optional manifest entries inside staging (linters and their manifest entries are stripped only when `--linters` is not specified).
    *   Move existing target directories (`bin`, `lib`, `share`, `etc`, `libexec`) into `DEPLOY_BACKUP`, move staged directories into place, and roll back automatically on any failure (`exit 17`) or interruption.
    *   (Optional) If `--linters` is specified, validate and extract the matching linter archive into `${TARGET_DIR}` (can be combined with `--core-components` to deploy core compiler + linters without docs/analysis).
    *   Generate or merge `.cargo/config.toml` to use `rust-lld` for `x86_64-unknown-linux-gnu`.
    *   Configure environment variables: update the Windows Registry scope (`User` or `Machine`, preserving `REG_EXPAND_SZ` and broadcasting `WM_SETTINGCHANGE`) or generate `env.sh` and `env.bat`.

---

## 4. Dependencies

The script relies on standard tools and system shells. It is designed to run in lightweight Windows shell environments without requiring heavyweight Unix virtual machines.

### 4.1. Core Utilities & Shell
*   **Shell:** `bash` (compatible with Bash 4.0 or higher).
*   **Path Converter:** `cygpath` (must be available in the shell path).
*   **Downloader:** `curl` (compiled with SSL/TLS support).
*   **Archive Tools:** `tar` (GNU tar supporting `-I` or `--use-compress-program`), `xz` (supporting multi-threaded `-T0` flags).
*   **Text Processing:** `awk`, `grep`, `sed`.
*   **Directory Monitoring:** `df` (POSIX compatible).

### 4.2. Host Toolchain Dependencies
*   **C Compiler:** A MinGW-w64 GCC implementation (e.g. WinLibs GCC or MSYS2 Mingw-w64). Must target native Windows thread models (UCRT or MSVCRT).
*   **System API Interface:** `powershell.exe` (must be accessible from the shell to query and write Windows Registry environment variables).

> [!NOTE]
> The C compiler search order prioritizes active environment configurations:
> 1. CLI specified compiler path (`--cc`).
> 2. `CC` environment variable.
> 3. System `PATH` (`command -v`).
> 4. Hardcoded fallback directory locations (such as `d:/dev/mingw64/bin/gcc.exe`).
>
> **`cargo-c` Build Requirements (Windows GNU):** When compiling `cargo-c` from source without `OPENSSL_DIR`, `OPENSSL_INCLUDE_DIR`, or MinGW OpenSSL headers, `perl` and `make` are required for `--features=vendored-openssl`. `resolve_perl` prefers native Windows Strawberry Perl in this order (avoiding POSIX Cygwin/MSYS `/usr/bin/perl` and exporting `PERL`—plus `MAKE` from `<perl_root>/c/bin/gmake.exe` if `make` is absent from `PATH`—strictly scoped to `cargo-c` while keeping MinGW GCC ahead of Strawberry's bundled `c/bin`):
> 1. CLI specified path (`--perl <path>` — accepts root dir like `d:/dev/perl`, `bin/`, or `perl.exe`).
> 2. Standard `PERL` environment variable.
> 3. Common Strawberry Perl locations (`d:/dev/perl/perl/bin/perl.exe`, `d:/dev/strawberry/perl/bin/perl.exe`, `c:/strawberry/perl/bin/perl.exe`, `c:/dev/perl/perl/bin/perl.exe`).
> 4. Non-POSIX `perl.exe` on `PATH`, falling back to POSIX `perl` (with a warning).
>
> **`bindgen-cli` Runtime Requirements (Windows):** `bindgen-cli` builds with its default `runtime` feature (dynamic `libclang` loading via `libloading`), so no compile-time `libclang` headers are required, and `bindgen --version` works without `libclang`. Generating bindings from C/C++ headers at runtime requires LLVM/Clang `libclang 11.0+` (`libclang.dll` on `PATH` or `LIBCLANG_PATH` pointing to the directory containing `libclang.dll`).

---

## 5. Security Assessment

This section details the security controls, boundary assumptions, and access constraints implemented by the application.

### 5.1. Encryption in Transit
*   **Mechanism:** All downloads (including compiler packages and release manifests) are conducted via HTTPS.
*   **Control:** `curl` is invoked with security options (`-sSfL`), enforcing TLS 1.2 or TLS 1.3 protocol validation. Cert validation is handled natively by the shell environment's CA certificate bundle.

### 5.2. Secrets Management
*   **Control:** The application is entirely self-contained. It contains no hardcoded API keys, passwords, private keys, or credentials.
*   **Integrity:** All Rust distribution archives are verified against upstream `.sha256` sidecars (`https://static.rust-lang.org/dist/*.sha256`) before extraction, and all linter/toolchain archive extractions validate entry names and symlink/hardlink targets against path traversal (`validate_tar_entries`).
*   **Input & Command Safety:** Explicit `--version` inputs are validated as semver; Windows Registry updates pass arguments via environment variables into a single-quoted PowerShell block (no string interpolation).

### 5.3. Authentication and Privilege Escalation
*   **Boundary:** By default, the script executes in an unprivileged user context.
*   **User Account Control (UAC):** If `--path-update system` is specified, the script attempts to write to the local system registry (`HKLM\System\CurrentControlSet\Control\Session Manager\Environment`). The script validates administrative privileges at startup via `net session` and aborts early if privileges are insufficient, preventing partial/corrupted configurations.

### 5.4. RBAC and System Access
*   **Least Privilege:** Developers can install, build, and deploy the entire toolchain to user directories (e.g., `D:/dev/rust`) and update their local environment path (`--path-update user` or `script`) without requiring Administrator privileges.
*   **Write Restriction:** System-level modifications are isolated exclusively to appending the compiler's `bin/` path to the Registry. The script does not modify system files or change registry permissions.

---

## 6. Command Line Arguments

The script parsing logic processes the following CLI parameters:

| Parameter | Type | Default Value | Description |
| :--- | :--- | :--- | :--- |
| `--build` | Flag | `false` | Enables Build Mode. Packages compiler and compiles linter tools. |
| `--deploy` | Flag | `false` | Enables Deploy Mode. Installs compiler and linters to target directory. |
| `--detect` | String | `text` | Enables Detection Mode. Evaluates compiler, target, and linter versions. Options: `text` or `json`. |
| `--linters` | String | (Optional Path) | Installs linters. In Deploy mode, omitting the path triggers auto-discovery of the newest matching archive. |
| `--package-citools` | String | (Optional Path) | Packages compiled linter binaries into a standalone `tar.xz` archive. |
| `--version` | String | `""` | Manually specifies the target Rust version (e.g., `1.97.0`). |
| `--auto` | Flag | `false` | Auto-detects the latest stable Rust version from the official manifest. |
| `--cc` | String | `""` | Overrides the C compiler path (e.g., `d:/dev/mingw64/bin/gcc.exe`). |
| `--perl` | String | `""` | Overrides native Windows Perl for `cargo-c` vendored OpenSSL (accepts root dir e.g. `d:/dev/perl`, `bin/`, or `perl.exe`). Overrides `PERL`. |
| `--path-update` | String | `none` | Updates PATH variable. Options: `none`, `user`, `system`, `script`. |
| `--target-dir` | String | `d:/dev/rust` | Target directory for installation and deployment. |
| `--build-dir` | String | `f:/stage/upload/pending` | Output directory for built package archives. |
| `--archive-path` | String | `""` | Path to a custom toolchain package archive to deploy. |
| `--force` | Flag | `false` | Forces build/deploy actions even if versions match, and forces linter recompilation from source (ignoring cached archives). |
| `--core-components` | Flag | `false` | Limits deployment strictly to core compiler binaries and libraries (excludes docs). |
| `--no-lto` | Flag | `false` | Disables Link-Time Optimization (LTO) and forces 256 parallel codegen units to speed up Cargo compilation times. |
| `--jobs`, `-j` | Integer | Auto | Number of parallel linter build workers (auto-scaled from CPU cores, or set via `RUST_BUILD_JOBS`). |
| `--log` | String | `""` | Redirects script output to the specified log file path. |

### Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PERL` | Auto-detect | Native Windows Perl for `cargo-c` vendored OpenSSL (e.g., `d:/dev/perl/perl/bin/perl.exe`). Overridden by `--perl`; POSIX `/usr/bin/perl` from env is skipped in favor of Strawberry Perl. |
| `RUST_CARGO_LOCKED` | `false` | Set `true` to skip sparse-index fetch + `cargo update` and run `cargo install --locked` directly against the bundled `Cargo.lock`. |
| `RUST_STRICT_UNLOCKED` | `false` | Set `true` to fail instead of falling back to the bundled `Cargo.lock` / registry `--locked` if fetching, `cargo update`, or building updated dependencies fails (contradicts `RUST_CARGO_LOCKED=true`). |
| `RUST_BUILD_JOBS` | Auto | Default worker count for `--jobs` / `-j`. |
| `RUST_DOWNLOAD_CACHE_DIR` | `${SYS_TMP_DIR}/devops/downloads` | Persistent official dist archive cache. |
| `RUST_CARGO_CACHE_DIR` | `${SYS_TMP_DIR}/devops/cargo_cache` | Persistent `CARGO_HOME` registry/crate cache. |
| `RUST_PERSISTENT_TOOLS_DIR` | `${SYS_TMP_DIR}/devops/cargo_compiled_tools` | Persistent compiled tools cache (`.rustc_version` stamped). |
| `RUST_CRATE_WORK_ROOT` | `${TEMP_WORKSPACE}` temp dir | Optional parent directory for temporary `.crate` extraction and `cargo update` builds. |
| `RUST_CACHE_BASE` | `${SYS_TMP_DIR}/cache/rust` | Base cache directory (normalized via `to_posix_path` / `to_syspath` on Cygwin/MSYS2). |
| `SCCACHE_DIR` | `${RUST_CACHE_BASE}/sccache` | Persistent `sccache` directory (created automatically; exported as Windows path to `cargo.exe`; `RUSTC_WRAPPER` is disabled if unwritable). |
| `RUSTC_WRAPPER` | *(unset)* | Optional wrapper (e.g., `sccache`). Health-checked via `--version` and normalized via `to_syspath` on Windows; auto-unset when compiling `sccache` itself, broken, or missing. |
| `SCCACHE_CACHE_SIZE` | `5G` | Maximum `sccache` disk cache size. |

---

## 7. Operational Walkthroughs and Execution Logs

This section provides representative command executions and output logs for standard deployment and detection tasks.

### 7.1. Unified Deployment Command
This command auto-detects the stable Rust version, pulls the corresponding compiler and linter archives from the pending folder, extracts and validates the toolchain in staging, swaps it into the target directory with backup/rollback, merges the linters, and generates local environment setup shims.

```bash
./rust_upgrade_win.sh --deploy --auto --linters --path-update script
```

#### Representative Console Output:
```
>> Auto-detecting latest stable Rust version...
Latest Stable Rust Version: 1.97.0

>> Dynamically searching for latest linter archive...
   Resolved to: F:/stage/upload/pending/rust-linters-1.97.0-20260710-win-x86_64.tar.xz

=========================================================================
                        RUST WINDOWS DEPLOY MODE
=========================================================================
>> 1. Verifying target directory: D:/dev/rust

>> 2. Extracting toolchain files to staging area...

>> 3. Deploying toolchain files to target...
   Default Cargo config created to enable rust-lld linker for Linux cross-compilation.

>> 4. Configuring environment options...
   Generating setup shims in target folder...
   Scripts created: [env.sh] and [env.bat] under D:/dev/rust.

>> Deployment Complete!
   Rust compiler version: rustc 1.97.0 (2d8144b78 2026-07-07)

=========================================================================
                  RUST ENVIRONMENT VARIABLES CONFIGURATION
=========================================================================
 To configure Rust globally on this machine, add the following variables:

 1. User Environment Variables (Recommended - no Admin required):
    [PATH]        -> Add "D:\dev\rust\bin"
    [CARGO_HOME]  -> "D:\dev\rust\.cargo"

 2. System Environment Variables (Global - Administrator required):
    [PATH]        -> Add "D:\dev\rust\bin"
    [CARGO_HOME]  -> "D:\dev\rust\.cargo"
=========================================================================

>> Extracting precompiled linter binaries from [f:/stage/upload/pending/rust-linters-1.97.0-20260710-win-x86_64.tar.xz]...
   OK
```

### 7.2. System Detection Report Command
This command runs the optimized parallel detection routine and outputs a summary of the compiler, targets, installed components, and static analysis tools.

```bash
./rust_upgrade_win.sh --detect
```

#### Representative Console Output:
```
=========================================================================
                 RUST WINDOWS INSTALLATION DETECTION REPORT
=========================================================================
[1] Locations & Core Versions
  rustc path:    D:/dev/rust/bin/rustc.exe
  rustc version: rustc 1.97.0 (2d8144b78 2026-07-07)
  cargo path:    D:/dev/rust/bin/cargo.exe
  cargo version: cargo 1.97.0 (c980f4866 2026-06-30)
  Sysroot path:  D:/dev/rust
  Host target:   x86_64-pc-windows-gnu
  C compiler:    D:/dev/mingw64/bin/gcc.exe
  CC version:    gcc.exe (MinGW-W64 x86_64-ucrt-posix-seh, built by Brecht Sanders, r3) 16.1.0
  Perl path:     D:/dev/perl/perl/bin/perl.exe
  Perl version:  This is perl 5, version 42, subversion 3 (v5.42.3) built for MSWin32-x64-multi-thread

[2] Target Standard Libraries
  - x86_64-pc-windows-gnu
  - x86_64-unknown-linux-gnu

[3] Installed Toolchain Components
  - cargo
  - clippy-preview
  - llvm-bitcode-linker-preview
  - llvm-tools-preview
  - rust-analysis-x86_64-pc-windows-gnu
  - rust-analyzer-preview
  - rustc
  - rust-docs
  - rust-docs-json-preview
  - rustfmt-preview
  - rust-mingw
  - rust-linters-custom

[4] Switchable Components
  Component                                  Status
  ---------                                  ------
  rust-docs                                  Installed
  rust-docs-json-preview                     Installed
  rust-analysis-x86_64-pc-windows-gnu        Installed
  rust-analysis-x86_64-unknown-linux-gnu     Excluded
  llvm-bitcode-linker-preview                Installed

[5] Code Quality & Linter Tools
  Tool                   Status          Version
  ----                   ------          -------
  bindgen                Installed       0.73.2
  cargo-audit            Installed       0.22.2
  cargo-bloat            Installed       0.12.1
  cargo-capi             Installed       0.10.12
  cargo-cbuild           Installed       0.10.12
  cargo-cinstall         Installed       0.10.12
  cargo-ctest            Installed       0.10.12
  cargo-deny             Installed       0.20.2
  cargo-geiger           Installed       0.13.0
  cargo-machete          Installed       0.9.2
  cargo-nextest          Installed       0.9.140 (a9fef2964 2026-07-05)
  cargo-outdated         Installed       0.19.0
  cargo-semver-checks    Installed       0.48.0
  cargo-udeps            Installed       0.1.61
  sccache                Installed       0.23.0
  clippy                 Installed       0.1.97 (2d8144b788 2026-07-07)
  rust-analyzer          Installed       1.97.0 (2d8144b7 2026-07-07)
  rustfmt                Installed       1.9.0-stable (2d8144b788 2026-07-07)
=========================================================================
```

---

## 8. Exit Codes Reference

The script exits with a non-zero code on errors to ensure reliability in automated pipelines:

| Exit Code | Error Name / Condition | Description |
| :--- | :--- | :--- |
| `1` | `Cargo Not Found` | Native `cargo.exe` is missing or not executable. |
| `2` | `UAC Elevation Required` | Attempted system registry PATH updates without Admin privileges. |
| `3` | `Write Access Denied` | Target installation directory is not writable. |
| `4` | `Retrieval Failure` | Failed to download Rust installation packages or active archive not found. |
| `8` | `Disk Space Depleted` | Less than 1GB of free disk space found on target directory. |
| `9` | `Unsupported Environment` | Running outside of a supported Cygwin or MSYS2 Bash shell. |
| `10` | `Archive Missing` | Explicitly specified linter archive path does not exist. |
| `11` | `Invalid / Unsafe Archive` | Linter archive failed `tar.xz` integrity or traversal/symlink validation. |
| `12` | `Linter Resolution Failure` | No matching linter package archive found in build directory (deploy mode). |
| `14` | `C Compiler / OpenSSL Deps Missing` | No valid GCC/MinGW compiler resolved, or `cargo-c` lacks OpenSSL headers and `perl`+`make`. |
| `15` | `Tool Compilation Error` | Failed to build or install one or more code quality/linter tools from source. |
| `16` | `Deploy Extraction Error` | Validation or extraction of the toolchain archive to staging failed. |
| `17` | `Deploy Swap / Rollback Error` | Moving existing or staged toolchain directories failed (automatic rollback attempted). |
| `99` | `Dangerous Deletion Blocked` | An unsafe file path deletion (e.g. root or drive root) was prevented. |
