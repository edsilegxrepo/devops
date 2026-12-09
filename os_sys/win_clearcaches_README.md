# `win_clearcaches.ps1` — Drive `C:` Cache & Windows Servicing Cleaner

Comprehensive technical documentation for [win_clearcaches.ps1](win_clearcaches.ps1) (v2.0.0).

---

## 1. Application Overview and Objectives

`win_clearcaches.ps1` is an administrative PowerShell utility for **Windows 10/11 workstations** and **Windows Server 2016+** hosts (Desktop Experience and Server Core) designed to audit and reclaim wasted storage on **Drive `C:`** across temporary directories, developer toolchain caches, Electron updater leftovers, browser/IDE caches, package manager stores, crash dumps, Explorer/RDP caches, Recycle Bin, and Windows Update / WinSxS servicing components.

### Primary Objectives
- **Minimal, predictable CLI surface**: Three explicit operational modes (`-Analyze`, `-Core`, `-Extended`) with safe defaults and full `-WhatIf` / `-Confirm` (`SupportsShouldProcess`) support.
- **High throughput on large cache trees**: Offload recursive directory enumeration, wildcard/age matching, and deletion to a compiled embedded C# helper (`WinClearCachesV2.FastIO`).
- **Strict safety confinement**: Prevent accidental deletion outside Drive `C:`, protect `C:\tls` shared root and system/driver paths, never traverse NTFS junctions or symlinks (`ReparsePoint`), and preserve live application storage databases (`WebStorage`, `Service Worker`).
- **Auditability & fault isolation**: Isolate category failures via `Invoke-SafeStep`, compute physical Drive `C:` before/after deltas, render a normalized summary table, and optionally persist logs via `-LogPath`.

---

## 2. Architecture and Design Choices

### Key Design Choices
1. **Compiled C# `FastIO` Engine (`Initialize-FastIO`)**:
   - PowerShell cmdlets (`Get-ChildItem`, `Remove-Item`) incur high object-allocation overhead over tens of thousands of cache files. Embedding `WinClearCachesV2.FastIO` via `Add-Type` keeps enumeration and deletion fast in both PowerShell 5.1 and 7+.
   - `Initialize-FastIO` checks both the versioned type name (`WinClearCachesV2.FastIO`) and expected `MeasureDirectory([string])` method signature so long-lived PowerShell sessions reload cleanly across script versions.
2. **Scoped POSIX Customizability (`Resolve-PosixRoot`)**:
   - Cygwin (`/tmp`) and MSYS2 (`var\cache\pacman\pkg`) installations vary across hosts (for example `C:\tls\cygwin`, `C:\tls\msys2`, `C:\msys64`, `D:\msys64`). Precedence runs CLI parameter -> environment variables -> candidate probe paths.
   - `Test-IsOnDriveC` blocks non-`C:` deletion everywhere *except* when callers explicitly pass `-AllowNonCDrive` (`CygwinTemp` and `Msys2Cache`).
3. **Fault-Isolated Cleanup Pipeline (`Invoke-SafeStep` + `try/finally`)**:
   - Startup validation, prefetching, and task dispatch all run inside an outer `try { ... } catch { ... } finally { ... }`. Even startup errors increment `$script:ErrorCount`, emit the summary/delta block, flush `-LogPath`, and return exit code `1`.

### Assumptions
- Target host runs **Windows 10/11** or **Windows Server 2016+** (Desktop Experience or Server Core) with Drive `C:` as the OS volume (`C:\Windows`, `C:\ProgramData`, `C:\$RECYCLE.BIN`). Note: WinSxS `/StartComponentCleanup` works cleanly on Server 2012 R2 / Windows 8.1+, while legacy Server 2008 R2 / Windows 7 are unsupported.
- Script runs in an **elevated** PowerShell 5.1 or PowerShell 7+ session (`#requires -RunAsAdministrator`).
- Non-empty user environment variables (`LOCALAPPDATA`, `APPDATA`, `USERPROFILE`) or their .NET `SpecialFolder` fallbacks point to non-root user directories.
- Custom existing Cygwin roots contain `bin\cygwin1.dll`, and custom existing MSYS2 roots contain `usr\bin\pacman.exe` or `usr\bin\msys-2.0.dll`.

### Edge Cases Handled
- **NTFS Junctions / Symlinks (`ReparsePoint`)**: Skipped during sizing and deletion. If `DeleteRecursive` encounters a child reparse point inside a directory, `containsReparse` propagates upward so parent folders are retained rather than traversed or forced-deleted.
- **Locked / Read-Only Items**: Read-only attributes on files and removable subdirectories are cleared before deletion; remaining locked files (e.g., active `iconcache_*.db` or swap files) are counted under `LockedOrFailed` with `LastError` logged as `Partial`.
- **`pnpm` Windows Extensionless Shim Bug**: On Windows, invoking extensionless `pnpm` shims can trigger an OS "How do you want to open this file?" prompt. `Invoke-PosixAndPackageToolCleanup` resolves `pnpm.exe` first, or falls back to invoking `node.exe` directly against `node_modules\pnpm\bin\pnpm.mjs` / `pnpm.cjs`.
- **Running Apps & Live DBs**: In `-Core`, an app is skipped completely if any process in `$spec.Processes` is running. In `-Extended`, cache directories are cleaned while active `*\WebStorage` and `*\Service Worker` folders remain protected.
- **Windows Update Services (`wuauserv`, `bits`)**: Only running services are stopped prior to clearing `SoftwareDistribution\Download`, and their original running state is restored in a `finally` block.
- **Reboot-Pending Registry Keys**: Presence of `CBS\RebootPending`, `CBS\RebootInProgress`, or `WindowsUpdate\...\RebootRequired` logs a `[WARN]` diagnostic without blocking cleanup.

### Architecture Diagram

```mermaid
flowchart TD
    CLI["CLI Parameters and Mode Sets"] --> Auth["Privilege Check: #requires -RunAsAdministrator"]
    Auth --> Orch["Main Orchestrator (try/catch/finally)"]

    Orch --> Roots["Path Validation: Get-ValidatedEnvPath + Resolve-PosixRoot"]
    Orch --> Prefetch["Optional Prefetch: MeasureDirectoriesBatch"]
    Prefetch --> Stats["Cache: script:PrefetchedStats"]

    Orch --> StepWrap["Fault Boundary: Invoke-SafeStep"]
    StepWrap --> T1["Invoke-FolderTargetsCleanup"]
    StepWrap --> T2["Invoke-PosixAndPackageToolCleanup"]
    StepWrap --> T3["Invoke-AppCachesCleanup"]
    StepWrap --> T4["Invoke-RecycleBinCleanup"]
    StepWrap --> T5["Invoke-WindowsUpdateCleanup"]

    T1 --> Helpers["Guards & IO: Remove-DirectoryContentsSafe / Remove-MatchingFilesSafe"]
    T2 --> Helpers
    T3 --> Helpers
    T4 --> SysRecycle["Cmdlet: Clear-RecycleBin -DriveLetter C"]
    T5 --> WinTools["Services + DO Cache + Dism.exe"]

    Helpers --> FastIO["WinClearCachesV2.FastIO (Embedded C# Engine)"]
    T1 --> Spec["Get-AppCacheSpec"]
    T3 --> Spec

    T1 & T2 & T3 & T4 & T5 --> Acc["Accumulators: script:ReportRows + script:LogBuffer"]
    Orch --> Final["finally: Drive C: Delta + Summary Table + Save-LogFile"]
    Acc --> Final
```

---

## 3. Data Flow and Control Logic

### Operational Flow & Code Relations
1. **Help / No-Mode Dispatch**: If `-Help` (`-h`) is passed or none of `-Analyze`, `-Core`, `-Extended` is selected, prints usage help and exits `0`.
2. **Baseline & Configuration**: Records `$freeBefore` via `Get-DriveCFreeSpace`, resolves `LOCALAPPDATA`, `APPDATA`, `USERPROFILE` (`Get-ValidatedEnvPath`), and validates `CygwinRoot`/`Msys2Root` (`Resolve-PosixRoot`).
3. **Parallel Prefetch (`-Analyze` or `-WhatIf`)**: Collects all known cache directories, dynamic `*-updater` folders, and browser/IDE subpaths from `Get-AppCacheSpec`, then calls `[WinClearCachesV2.FastIO]::MeasureDirectoriesBatch($prefetch.ToArray())` once to warm `$script:PrefetchedStats`.
4. **Sequential Cleanup Invocation**: Five categories run sequentially inside `Invoke-SafeStep`:
   - `FolderTargets`: optionally runs `wsl.exe --shutdown` (`-Extended`), cleans `LocalAppData\Temp`, `CygwinRoot\tmp` (`-AllowNonCDrive`), `Yarn\Cache`, `pnpm-cache`, `.gemini` recordings/logs, Terminal Server cache, `C:\Windows\Temp`, `WER`, `*-updater` folders (`-RemoveSelf`), partial downloads (`>1` day), Explorer `iconcache`/`thumbcache`, and kernel dumps.
   - `PosixAndPkg`: cleans MSYS2 `var\cache\pacman\pkg` via `pacman.exe -Scc --noconfirm` (or safe directory fallback) and prunes `pnpm\package-manager-store`.
   - `AppCaches`: inspects Antigravity IDE, Antigravity, VS Code, Postman (including `Partitions\*\Cache`), Chromium, and Microsoft Edge (`Default` / `Profile *`).
   - `RecycleBin`: inspects `C:\$RECYCLE.BIN` and runs `Clear-RecycleBin -DriveLetter 'C' -Force` (falling back cleanly to `FastIO.DeleteDirectorySafe` on Server Core / systems where Shell COM is absent).
   - `WindowsUpdate`: checks reboot flags, clears `SoftwareDistribution\Download` (bracketing `wuauserv`/`bits` stop/start in `try/finally`), clears Delivery Optimization via `Delete-DeliveryOptimizationCache`, removes `CBS\CbsPersist_*`, and runs `Dism.exe /Online /Cleanup-Image /StartComponentCleanup` (appending `/ResetBase` in `-Extended`).
5. **Aggregation & Exit**: The `finally` block computes `$freeAfter`, prints the `Format-Table` summary across `$script:ReportRows`, sums `RawBefore` and `RawSaved`, logs physical Drive `C:` delta, flushes `$script:LogBuffer` via `Save-LogFile -Path $LogPath`, and exits `1` if `$script:ErrorCount -gt 0`.

### Execution Sequence Diagram

```mermaid
sequenceDiagram
    actor Admin as Elevated Operator
    participant Main as Main Orchestrator
    participant Guard as Path & POSIX Guards
    participant FastIO as WinClearCachesV2.FastIO
    participant Tasks as Category Invokers
    participant OS as Windows / External Tools

    Admin->>Main: Execute win_clearcaches.ps1 (-Analyze / -Core / -Extended)
    Main->>FastIO: Initialize-FastIO (Add-Type if missing)
    Main->>OS: Get-DriveCFreeSpace (freeBefore)
    Main->>Guard: Get-ValidatedEnvPath & Resolve-PosixRoot
    Guard-->>Main: Validated LocalAppData, AppData, UserProfile, Cygwin, MSYS2

    alt Read-Only or Preview (-Analyze or -WhatIf)
        Main->>FastIO: MeasureDirectoriesBatch(allTargetPaths)
        FastIO-->>Main: Dictionary[string, DirStats] -> script:PrefetchedStats
    end

    loop Each Category via Invoke-SafeStep
        Main->>Tasks: Invoke-*Cleanup
        Tasks->>FastIO: MeasureDirectory / MeasureMatchingFiles
        alt Cleaning Enabled & Confirmed via ShouldProcess
            Tasks->>FastIO: DeleteDirectorySafe / Remove-Item
            Tasks->>OS: wsl / pacman / pnpm / Clear-RecycleBin / wuauserv+bits+DISM
        end
        Tasks-->>Main: Add-ReportRow + Write-CacheLog
    end

    Main->>OS: Get-DriveCFreeSpace (freeAfter)
    Main-->>Admin: Render Summary Table + Drive C: Delta + Save-LogFile
```

---

## 4. Performance and Scalability

### Concurrency Model
- **Read/Prefetch Concurrency (`Parallel.For`)**: `FastIO.MeasureDirectoriesBatch` deduplicates candidate directories case-insensitively (`HashSet<string>`), allocates a fixed `DirStats[unique.Count]` output array (each worker writes strictly to index `i`, avoiding lock synchronization overhead), and scans all directory trees in parallel on the .NET ThreadPool before constructing the lookup `Dictionary<string, DirStats>`.
- **Iterative Stack Enumeration**: Both `MeasureDirectory` and `MeasureMatchingFiles` use a pre-sized `Stack<DirectoryInfo>(64)` rather than recursion, avoiding call-stack pressure on deep `node_modules`/cache hierarchies and short-circuiting reparse directories immediately.
- **Sequential Mutation Phase**: All deletion operations (`DeleteDirectorySafe`, `Remove-Item`, `Clear-RecycleBin`), package managers (`pacman`, `pnpm`), and Windows Servicing (`wuauserv`/`bits`, `Dism.exe`) execute **sequentially** to prevent filesystem lock contention, servicing store mutex conflicts, and interleaved console/log corruption.
- **Data Buffering Structures**: No multi-producer async channels are used; instead, `$script:LogBuffer` (`List[string]`) and `$script:ReportRows` (`List[PSCustomObject]`) act as single-writer in-memory append buffers consumed deterministically in `Main`'s `finally` block.
- **Primary Bottleneck**: In `-Core` and `-Extended`, `Dism.exe /Online /Cleanup-Image /StartComponentCleanup` is I/O- and CBS-servicing-bound by Windows and typically takes **5–20+ minutes** depending on WinSxS history and storage speed.

---

## 5. Dependencies

### Runtime & Optional Dependencies
- **Core Required Runtime**:
  - Windows 10/11 or Windows Server 2016+ + PowerShell 5.1 or PowerShell 7+
  - Built-in .NET Base Class Libraries (`System`, `System.IO`, `System.Collections.Generic`, `System.Text.RegularExpressions`, `System.Threading.Tasks`) compiled by `Add-Type`
  - Built-in Windows PowerShell cmdlets (`Microsoft.PowerShell.Management`: `Get-PSDrive`, `Get-ChildItem`, `Remove-Item`, `Get-Service`/`Stop-Service`/`Start-Service`, `Get-Process`; plus `Clear-RecycleBin` with `FastIO` fallback on Server Core)
  - `Dism.exe` (`C:\Windows\System32\Dism.exe`)
- **Optional External Utilities & Modules** (gracefully checked; skipped or fallen back when unavailable):
  - `DeliveryOptimization` PowerShell module (`Delete-DeliveryOptimizationCache`)
  - `wsl.exe` (used only in `-Extended` mode for `wsl --shutdown`)
  - MSYS2 `pacman.exe` (falls back to `Remove-DirectoryContentsSafe` if absent)
  - `pnpm.exe` or `node.exe` + `pnpm.mjs`/`pnpm.cjs` (skips store prune if neither exists)
- **Development / Linting Tooling (Repo QA only, not needed at runtime)**:
  - [pslint.ps1](../audit/pslint.ps1) with `PSScriptAnalyzerSettings.psd1` and `PSScriptAnalyzer` module (`v1.25.0` verified).

```mermaid
flowchart LR
    Script["win_clearcaches.ps1"] --> PS["PowerShell 5.1 / 7+ Host"]
    Script --> CLR[".NET BCL + Add-Type (C# FastIO)"]
    Script --> WinCore["Built-in Cmdlets & Services (Clear-RecycleBin, Service Control)"]
    Script --> Dism["Dism.exe (Windows Servicing)"]

    Script -.->|"Optional (-Extended)"| WSL["wsl.exe"]
    Script -.->|"Optional (pacman cache)"| Pacman["MSYS2 pacman.exe + msys-2.0.dll"]
    Script -.->|"Optional (pnpm store)"| Pnpm["pnpm.exe OR node.exe + pnpm.mjs"]
    Script -.->|"Optional (DO cache)"| DO["Delete-DeliveryOptimizationCache Cmdlet"]
    RepoQA["Repo Lint QA (Dev Only)"] --> Pslint["pslint.ps1 + PSScriptAnalyzer"]
    Pslint -.->|"Audits"| Script
```

---

## 6. Security Architecture

`win_clearcaches.ps1` is a privileged local system administration tool rather than an unprivileged application. Security relies on Windows OS privilege boundaries, canonical path allowlisting, and NTFS reparse non-traversal.

### Security Layers & Access Control
1. **Authentication & RBAC Layer (`#requires -RunAsAdministrator`)**:
   - Enforced by the PowerShell runtime before script execution.
   - Non-elevated invocations fail immediately with `PermissionDenied` (exit code `1`). There is **no unprivileged execution path** because clearing `C:\Windows\Temp`, `C:\$RECYCLE.BIN`, `SoftwareDistribution\Download` (`wuauserv`/`bits`), and running `Dism.exe /Online` requires Windows `Administrators` RBAC privileges.
2. **Scope & Boundary Enforcement**:
   - `Get-ValidatedEnvPath`: canonicalizes `LOCALAPPDATA`/`APPDATA`/`USERPROFILE` and aborts if empty or resolved to a volume root (`C:\`).
   - `Test-IsOnDriveC`: restricts directory/file cleanup to `C:\*`, rejecting redirected user folders unless `-AllowNonCDrive` is passed strictly for customizable `CygwinTemp` or `Msys2Cache`.
   - `Resolve-PosixRoot`: blocks drive roots, `C:\tls` shared toolchain root, and protected subtrees (`C:\Windows`, `C:\Users`, `C:\Program Files`, `C:\Program Files (x86)`, `C:\ProgramData`, `C:\tls\driver`), and verifies tool marker binaries (`bin\cygwin1.dll`, `usr\bin\pacman.exe`, `usr\bin\msys-2.0.dll`) whenever an existing folder is specified.
3. **Traversal & Execution Safety**:
   - **Reparse-Point Guard**: Every measurement, matching, and deletion loop checks `FileAttributes.ReparsePoint` and refuses to follow junctions/symlinks outside intended folders.
   - **Interactive / Preview Guard**: `SupportsShouldProcess = $true` (`ConfirmImpact = 'Medium'`) supports `-WhatIf` and `-Confirm`.
   - **Live Process & DB Guard**: Running apps are skipped in `-Core`; running `*\WebStorage` and `*\Service Worker` DBs remain protected even in `-Extended`.
4. **Libraries & Supply-Chain Posture**:
   - Zero third-party NuGet, npm, or Gallery modules are loaded at runtime; `WinClearCachesV2.FastIO` binds exclusively to signed host .NET BCL assemblies (`System.IO`, `System.Text.RegularExpressions`, `System.Threading.Tasks`), inheriting security patches directly from Windows/.NET runtime updates.

```mermaid
flowchart TD
    Caller["Operator / Scheduled Task"] --> RBAC["OS RBAC Gate: #requires -RunAsAdministrator"]
    RBAC -->|"Unprivileged Token"| Deny["Blocked: PermissionDenied (Exit 1)"]
    RBAC -->|"Elevated Admin Token"| ModeGuard["Confirmation Gate: SupportsShouldProcess (-WhatIf / -Confirm)"]

    ModeGuard --> PathGuard["Path Validation: Get-ValidatedEnvPath + Resolve-PosixRoot"]
    PathGuard -->|"Protected / Root / Missing Marker"| AbortCfg["Throw + Log Error in finally (Exit 1)"]
    PathGuard -->|"Validated Roots"| ScopeGuard["Scope Gate: Test-IsOnDriveC (AllowNonCDrive only for POSIX)"]

    ScopeGuard -->|"Non-C: Disallowed"| SkipScope["Skip + Log WARN"]
    ScopeGuard -->|"In Scope"| ReparseGuard["Traversal Gate: ReparsePoint Check (Files & Dirs)"]

    ReparseGuard -->|"Junction / Symlink"| SkipLink["Skip Reparse + Preserve Ancestor Dir"]
    ReparseGuard -->|"Regular FS Entry"| AppGuard["Process & Live DB Guard (-Core vs -Extended WebStorage/SW)"]
    AppGuard -->|"Safe Target"| Mutate["FastIO.DeleteDirectorySafe / Remove-Item / DISM"]
```

---

## 7. Code Quality Assessment and Best Practices

### Observed Strengths
- **Strict Language Semantics**: Enforces `Set-StrictMode -Version Latest` and `$ErrorActionPreference = 'Stop'` globally, catching unset variables (`$LASTEXITCODE` checked via `Test-Path Variable:\LASTEXITCODE`), uninitialized properties, and silent cmdlet failures.
- **Declarative Cmdlet Contracts**: Uses `[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]`, explicit `[OutputType(...)]` declarations, `[ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'ACTION')]`, and `[ValidateScript({ $_ -ge 0 })]` on `Format-ByteSize`.
- **Single-Purpose Helpers & Uniform Reporting**: All directory/file cleanups route through `Remove-DirectoryContentsSafe`, `Remove-MatchingFilesSafe`, `Measure-DirectorySafe`, and `Add-ReportRow`, guaranteeing uniform units, statuses, and `Math.Max(0, ...)` non-negative byte deltas.
- **Static Quality Verification**:
  - Audited with [pslint.ps1](../audit/pslint.ps1) (`PSScriptAnalyzer` v1.25.0, `-Strict` against `PSScriptAnalyzerSettings.psd1`): **PASSED with 0 errors and 0 warnings**.
  - Verified with PowerShell AST parser (`[System.Management.Automation.Language.Parser]::ParseFile`): **`ParseErrors=0`**.
  - Verified helper unit behaviors (`Test-IsOnDriveC`, `Format-ByteSize` negative guard, `Resolve-PosixRoot` rejections & marker checks, and `FastIO.DeleteDirectorySafe` nested NTFS junction protection) after final edits.

### Operational Caveats Reviewed
- **Live Elevation Scope**: End-to-end elevated runs (`-Core` / `-Extended`) invoke OS components (`Dism.exe`, `wuauserv`/`bits`, `Clear-RecycleBin`) whose behavior and runtime depend on live Windows Servicing state and cannot be fully simulated in an unprivileged test shell.
- **Host Process Locks**: Files actively memory-mapped or locked exclusively by Windows (`iconcache_*.db`, active WSL `swap.vhdx` in `-Core`, service logs under DeliveryOptimization) are skipped by design and reported as `Partial`.

---

## 8. Command-Line Arguments

`DefaultParameterSetName = 'Usage'` (displays CLI usage and exits `0` when no mode switch is passed).

| Parameter | Alias(es) | Type | Parameter Set(s) | Mandatory | Default | Description |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `-Analyze` | `-a` | `[switch]` | `Analyze` | Yes (in set) | `$false` | Read-only audit across all Drive `C:` and POSIX targets; does not modify files or stop services. |
| `-Core` | — | `[switch]` | `Core` | Yes (in set) | `$false` | Runs safe cleanups: user/OS temp, updaters, partial downloads, Cygwin `/tmp`, MSYS2 pacman cache, closed app caches, package stores, logs, Explorer/RDP caches, Recycle Bin, `SoftwareDistribution`, DO cache, CBS logs, and `Dism.exe /StartComponentCleanup`. |
| `-Extended` | — | `[switch]` | `Extended` | Yes (in set) | `$false` | Runs all `-Core` actions plus `wsl --shutdown`, running app cache cleanup (still preserving live `WebStorage` and `Service Worker`), and `/ResetBase` on DISM. |
| `-CygwinRoot` | `-CygwinHome` | `[string]` | All | No | Auto-resolved | Explicit Cygwin home directory. Precedence if omitted: `$env:CYGWIN_HOME`, `$env:CYGWIN_ROOT`, then `C:\tls\cygwin`, `C:\cygwin64`, `D:\cygwin64`. |
| `-Msys2Root` | `-Msys2Home`, `-MsysHome` | `[string]` | All | No | Auto-resolved | Explicit MSYS2 home directory. Precedence if omitted: `$env:MSYS_HOME`, `$env:MSYS2_HOME`, `$env:MSYS2_ROOT`, then `C:\tls\msys2`, `C:\msys64`, `D:\msys64`. |
| `-LogPath` | — | `[string]` | All | No | None | Appends UTF-8 timestamped log output to the specified file path (creates parent directories if missing). |
| `-Help` | `-h` | `[switch]` | `Help` | Yes (in set) | `$false` | Prints concise CLI usage text and exits `0`. |
| `-WhatIf` | — | `[switch]` | Common | No | `$false` | Built-in `SupportsShouldProcess` dry-run preview showing what actions would execute without modifying disk state. |
| `-Confirm` | — | `[switch]` | Common | No | `$false` | Built-in `SupportsShouldProcess` interactive confirmation prompt before mutating actions. |

---

## 9. Deployment & Usage Examples

### Deployment Notes
1. Place `win_clearcaches.ps1` in a trusted administrative scripts directory (e.g., `e:\data\devel\build\code\private\devops\os_sys\win_clearcaches.ps1`).
2. Launch **PowerShell 7+ (`pwsh`)** or **Windows PowerShell 5.1** using **Run as Administrator**.
3. If your Cygwin or MSYS2 installations live outside standard locations (`C:\tls\*`, `C:\cygwin64`, `C:\msys64`), configure machine/user environment variables once so default invocations pick them up automatically:
   - `CYGWIN_HOME` (must contain `bin\cygwin1.dll` if existing)
   - `MSYS_HOME` (must contain `usr\bin\pacman.exe` or `usr\bin\msys-2.0.dll` if existing)

### Example 1: Non-Admin Guard Verification (Observed Output)

Running without Administrator elevation fails immediately at the PowerShell `#requires` gate before any script logic runs:

```powershell
pwsh -NoProfile -File e:\data\devel\build\code\private\devops\os_sys\win_clearcaches.ps1 -Analyze
```

```text
PermissionDenied: The script 'win_clearcaches.ps1' cannot be run because it contains a "#requires" statement for running as Administrator. The current PowerShell session is not running as Administrator. Start PowerShell by using the Run as Administrator option, and then try running the script again.
```

### Example 2: Read-Only Size Audit (`-Analyze`)

Run in an elevated prompt to inspect reclaimable space without touching files:

```powershell
e:\data\devel\build\code\private\devops\os_sys\win_clearcaches.ps1 -Analyze
```

Illustrative output (formatted from v2.0.0 log and summary table structure):

```text
[2026-12-08 20:45:10] [INFO] Starting win_clearcaches.ps1 (Mode=Analyze, WhatIf=False)
[2026-12-08 20:45:10] [INFO] POSIX roots -> Cygwin='C:\tls\cygwin' | MSYS2='C:\tls\msys2'
[2026-12-08 20:45:10] [INFO] Drive C: free before: 73.60 GiB

=== Summary ===

Category            Target                                                                                         Before    After     Reclaimed Status
--------            ------                                                                                         ------    -----     --------- ------
UserTemp            C:\Users\root\AppData\Local\Temp                                                               124.3 MiB 124.3 MiB 0 B       Analyzed
CygwinTemp          C:\tls\cygwin\tmp                                                                              18.2 MiB  18.2 MiB  0 B       Analyzed
Msys2Cache          C:\tls\msys2\var\cache\pacman\pkg                                                              312.0 MiB 312.0 MiB 0 B       Analyzed
Updaters            C:\Users\root\AppData\Local\balena-etcher-updater                                              140.8 MiB 140.8 MiB 0 B       Analyzed
AppCaches           VS Code caches                                                                                 833.6 MiB 833.6 MiB 0 B       Analyzed
WindowsUpdate       C:\Windows\SoftwareDistribution\Download                                                       0 B       0 B       0 B       Analyzed
WindowsUpdate       C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization 32.3 MiB  32.3 MiB  0 B       Analyzed
WindowsUpdate       C:\Windows\Logs\CBS\CbsPersist_* (0 files)                                                     0 B       0 B       0 B       AlreadyEmpty
WindowsUpdate       C:\Windows\WinSxS\Temp (+DISM WinSxS)                                                          0 B       0 B       0 B       Analyzed (-Core/-Extended runs DISM)

[2026-12-08 20:45:12] [INFO] Total scanned across targets        : 1.43 GiB
[2026-12-08 20:45:12] [OK] Total reclaimed (target file sum)   : 0 B
[2026-12-08 20:45:12] [OK] Drive C: free before / after / delta: 73.60 GiB -> 73.60 GiB (+0 B)
```

### Example 3: Safe Dry-Run Preview (`-Core -WhatIf`)

Preview all `-Core` actions (including which running apps would be skipped or cleaned):

```powershell
e:\data\devel\build\code\private\devops\os_sys\win_clearcaches.ps1 -Core -WhatIf
```

### Example 4: Standard Scheduled / Unattended Safe Cleanup (`-Core -LogPath`)

Runs safe cleanups, leaves currently running browsers/IDEs alone, runs standard DISM `/StartComponentCleanup` (keeping update rollback metadata intact), writes a persistent log, and checks exit status:

```powershell
e:\data\devel\build\code\private\devops\os_sys\win_clearcaches.ps1 -Core -LogPath F:\logs\win_clearcaches.log
if ($LASTEXITCODE -ne 0) {
    Write-Warning 'Cleanup reported one or more errors; check F:\logs\win_clearcaches.log'
}
```

### Example 5: Deep Reclamation with Custom MSYS2 Path (`-Extended`)

Shuts down WSL2 to unlock `swap.vhdx`, clears running browser/IDE caches (keeping active `WebStorage` and `Service Worker` intact), overrides MSYS2 location, and runs DISM `/StartComponentCleanup /ResetBase` (cannot uninstall previously committed Windows updates afterward):

```powershell
e:\data\devel\build\code\private\devops\os_sys\win_clearcaches.ps1 -Extended -Msys2Root D:\msys64 -LogPath F:\logs\win_clearcaches_ext.log
```
