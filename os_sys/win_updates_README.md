# `win_updates.ps1` — Technical Documentation & Operations Guide

## 1. Application Overview and Objectives

`win_updates.ps1` is a deterministic, automation-safe PowerShell 5.1+ script for scanning, installing, and verifying Windows updates across **Windows 10, Windows 11, and Windows Server 2016 / 2019 / 2022 / 2025** (including Server Core).

### Core Objectives
- **Fail-Closed WSUS Enforcement:** Prevent hosts from silently falling back to public Microsoft Update servers when WSUS policy is missing or misconfigured, unless `-AllowPublicFallback` is explicitly provided.
- **Unattended Automation Reliability:** Support CI/CD runners, Task Scheduler, and configuration management tools with granular deterministic exit codes (`0` for success; `10–51` and `99` mapped to specific failure phases), non-truncated stdout tables, and delayed restarts that let remote sessions disconnect cleanly.
- **Self-Bootstrapping Dependency Management:** Automatically detect and import `PSWindowsUpdate` (`>= 2.0.0.0`), bootstrapping TLS 1.2 and the `NuGet` provider when missing (compatible with Windows Server 2016 inbox `PackageManagement`/`PowerShellGet 1.0.0.1`).
- **Dual-Mode Compliance (Standalone vs. GPO/WSUS):** Operate seamlessly in enterprise WSUS/GPO environments as well as standalone/workgroup hosts using explicit switches and policy-drift awareness.
- **Dry-Run & Auditability:** Provide full `-WhatIf` / `-Confirm` support (`SupportsShouldProcess`) and optional PowerShell transcript logging (`-LogPath`).

---

## 2. Architecture and Design Choices

### Architecture Diagram

```mermaid
flowchart TD
    Caller["Operator / Scheduler / Local Agent"] -->|"Parameters & Switches"| Entry["win_updates.ps1 (Requires Admin, PS 5.1+, StrictMode)"]
    Entry -->|"Optional -LogPath"| Transcript["Transcript Logger (Start/Stop-Transcript)"]
    Entry -->|"Step 1: Pre-Flight"| Policy["Assert-WsusConfiguration"]
    Policy <-->|"Read/Write Policies"| RegWSUS["HKLM Policies WindowsUpdate & AU"]
    Policy --> Svc["Assert-UpdateServicesReady"]
    Svc <-->|"Query StartType"| WinSvc["Services: wuauserv & TrustedInstaller"]
    Svc --> Mod["Import-PSWindowsUpdateModule"]
    Mod -->|"Missing >= 2.0.0.0"| Repo["PSGallery / Internal -ModuleRepository (TLS 1.2 + NuGet)"]
    Mod -->|"Optional -IncludeMicrosoftUpdate"| MU["Register-MicrosoftUpdateService (Microsoft Update)"]
    MU --> Dispatch{"Execution Mode"}
    Mod -->|"Default"| Dispatch

    Dispatch -->|"-VerifyOnly"| Verify["Post-Reboot Verification (Get-WindowsUpdate + Test-PendingReboot)"]
    Dispatch -->|"-WhatIf / Declined"| Preview["Read-Only Scan (Invoke-WithoutWhatIf)"]
    Dispatch -->|"Install (Default)"| Install["Install-WindowsUpdate -AcceptAll -IgnoreReboot"]

    Install --> Results["Aggregate Results + ErrorVariable"]
    Results --> AuditReport["Show-UpdateAuditReport (HotFix + WUA History)"]
    Results --> RebootTest["Test-PendingReboot (WUA + WU Reg + CBS Reg)"]
    RebootTest -->|"-AutoReboot & Pending & 0 Errors"| Shutdown["shutdown.exe /r /t Delay /d p:2:17"]
    Results -->|"Any Failed KB or Error"| Exit1["Write-RemediationGuidance + Write-AuditSummary -> Exit 31/32"]
    Verify -->|"Pending Updates / Reboot / Both"| ExitV["Write-RemediationGuidance + Write-AuditSummary -> Exit 40/41/42"]
    Verify -->|"Clean"| Exit0["Write-AuditSummary -> Exit 0"]
    Preview --> Exit0
    Shutdown --> Exit0
```

### Design Choices
- **Local Helper Isolation:** All logic is modularized into five logical sections inside a single self-contained `.ps1` file so it can be deployed with zero external script dependencies.
- **`ConfirmImpact = 'Medium'`:** Preserves `-WhatIf` and `-Confirm` support without blocking unattended execution (whereas `'High'` would trigger interactive prompts under PowerShell's default `$ConfirmPreference = 'High'`).
- **Delayed `shutdown.exe` over `Restart-Computer -Force`:** Scheduling a restart with a configurable delay (`15s` default) lets transcripts flush and allows orchestrators to receive exit code `0` before the network stack terminates. Reason code `/d p:2:17` records *Operating System: Hot fix (Planned)* in the Windows System Event Log.
- **Collection Normalization (`@(... | Where-Object { $null -ne $_ })`):** Eliminates PowerShell scalar vs. array `.Count` pitfalls and `@($null).Count -eq 1` false positives under `Set-StrictMode -Version Latest`.
- **Non-Terminating Install Error Capture:** `Install-WindowsUpdate` uses `-ErrorAction Continue -ErrorVariable installErrors` so a single failed KB does not abort reporting, hotfix summaries, or pending-reboot evaluation mid-batch.

### Assumptions
- Executed with local Administrator privileges (`#Requires -RunAsAdministrator`) on PowerShell 5.1+ (`#Requires -Version 5.1`).
- Executed locally (interactive, Scheduled Task, local CI runner, or `Invoke-WUJob`), because Windows Update Agent blocks remote `IUpdateInstaller` COM activation over WinRM (`0x80070005`).
- If `PSWindowsUpdate` is not pre-installed, the host can reach `-ModuleRepository` (`PSGallery` by default) over HTTPS/TLS 1.2.

### Edge Cases Handled
- **Inbox Server 2016 `PowerShellGet 1.0.0.1`:** Dynamically inspects `Install-PackageProvider` (`-Scope`) and `Install-Module` (`-Scope`, `-AllowClobber`) before splatting parameters absent in 1.0.0.1.
- **`-WhatIf` Propagation:** `Invoke-WithoutWhatIf` scopes `$WhatIfPreference = $false` around read-only `Get-WindowsUpdate` and `Get-WURebootStatus` calls so previews still scan accurately.
- **Already-Queued Reboot (`shutdown.exe` exit `1190`):** Logged as `WARN` rather than failing an otherwise successful patch run.
- **Unparseable `Get-HotFix` Metadata:** Per-entry metadata errors are suppressed (`-ErrorAction SilentlyContinue`), and non-`[datetime]` `InstalledOn` values are normalized to `[datetime]::MinValue` before sorting.
- **False-Positive Pending Reboots:** `PendingFileRenameOperations` is surfaced as informational only (`HasPendingFileRename`) rather than triggering unnecessary reboots.

### Technical Note: Standalone / Workgroup vs. GPO / WSUS Environments

| Dimension | GPO / WSUS Managed Hosts | Standalone / Workgroup / Non-GPO Hosts |
| :--- | :--- | :--- |
| **WSUS Registry Policy** | `UseWUServer = 1` and `WUServer` populated via AD GPO under `HKLM:\SOFTWARE\Policies\...` | Registry policy keys are typically absent or `UseWUServer != 1` |
| **Default Script Behavior** | Passes WSUS pre-flight automatically and scans only WSUS-approved updates (use `-BypassWsus` to force direct Microsoft updates without editing GPO registry keys) | **Fails closed** (`exit 11`) unless `-AllowPublicFallback` or `-BypassWsus` is specified |
| **Required Switch** | None (default mode); `-BypassWsus` to force direct Microsoft scans | `-AllowPublicFallback` or `-BypassWsus` (for both install and `-VerifyOnly`) |
| **Update Source & Filtering** | WSUS server controls approvals; Office/SQL/drivers included only if enabled in WSUS (passing `-IncludeMicrosoftUpdate` bypasses WSUS and requires `-AllowPublicFallback` or `-BypassWsus`) | Public Microsoft Windows Update (`-AcceptAll` installs OS & drivers; add `-IncludeMicrosoftUpdate` for Office, SQL, and other Microsoft products) |
| **Dual Scan Hardening** | `-DisableDualScan` / `-BlockInternetUpdateLocations` persist only until next `gpupdate` (configure in GPO for permanence) | Local policy writes persist; **do not** use `-BlockInternetUpdateLocations` without WSUS |
| **Reboot Delay (`-AutoReboot`)** | `15s` default suits server maintenance windows | Use a higher `-RebootDelaySeconds` (e.g., `300`) or omit `-AutoReboot` on interactive workstations |

#### Update History Source Labels
`Show-UpdateAuditReport` correlates `ServiceID` and `ClientApplicationID` from Windows Update Agent history (`QueryHistory`) into explicit audit labels:
- **`WSUS (GPO)`** — Managed WSUS service (`3da21691-e39d-4da6-8a4b-b43877bcb1b7` or `IsManaged = True`).
- **`direct (MS)`** — Microsoft Windows Update (`9482f4b4-...`) or Microsoft Update (`7971f918-...`).
- **`direct (MS, DCat)`** — Microsoft cloud Delivery Catalog / Flighting (`DCat Flighting Prod`, e.g., `8b24b027-...` / `855e8a7c-...`). Seeing this on a WSUS-only host indicates Dual Scan, `-BypassWsus`, or manual online checks.
- **`Local (<ClientApplicationID>)` / `Local (wusa / CBS)`** — Local `.msu`/CBS/servicing installs (such as `wusa.exe` ephemeral package GUIDs or `00000000-...`).
- **`Other (<ClientApplicationID>)` / `Other`** — Unregistered or third-party update client/service without raw GUID clutter.

---

## 3. Data Flow and Control Logic

### Operational Flow & Code Relations
1. **Transcript & Parameter Binding (`Section 0` & `Section 5`):** Enforces `Install`, `Verify`, and `Help` (`-Help` / `-h` -> `Show-Usage` and exit `0`) parameter sets, validates `-Wait [max_sec]` (`Resolve-WaitTimeout`), initializes `$exitCode = 0`, and optionally creates `$LogPath` parent directories before `Start-Transcript`.
2. **Pre-Flight (`Section 2` & `Section 3`):**
   - `Assert-WsusConfiguration` calls `Get-RegistryValue` (and optionally `Set-RegistryDword`) to validate `UseWUServer`/`WUServer` and inspect `DisableDualScan`, `DoNotConnectToWindowsUpdateInternetLocations`, and WUfB deferral keys.
   - `Assert-UpdateServicesReady` verifies `wuauserv` and `TrustedInstaller` exist and are not `Disabled`.
   - `Import-PSWindowsUpdateModule` checks loaded/available modules (`>= 2.0.0.0`), bootstrapping `NuGet` and `PSWindowsUpdate` if missing and approved by `ShouldProcess`.
   - If `-IncludeMicrosoftUpdate` is passed, `Register-MicrosoftUpdateService` checks `Test-MicrosoftUpdateServiceRegistered` and registers Microsoft Update (`7971f918-a847-4430-9279-4a52d1efe18d`) via `Add-WUServiceManager -MicrosoftUpdate` (honoring `ShouldProcess`).
3. **Mode Execution (`Section 4` & `Section 5`):**
   - **`-VerifyOnly`:** If `-Wait` is supplied, polls `Wait-UpdateOperationsCompletion` first so post-reboot servicing finishes (exiting `33` if the guardrail expires); then calls `Show-UpdateAuditReport` (`Show-RecentHotFixSummary` + `Show-RecentUpdateHistory` via `Get-WuaUpdateHistory`), scans `Get-WindowsUpdate` via `Invoke-WithoutWhatIf`, calls `Test-PendingReboot`, and sets exit code `40` (pending updates), `41` (pending reboot), or `42` (both).
   - **`-WhatIf`:** Skips installation and `-Wait` polling via `ShouldProcess`, performs a read-only `Get-WindowsUpdate` preview and `Test-PendingReboot`, and exits `0`.
   - **Install:** Records `$installStartUtc`, runs `Install-WindowsUpdate -AcceptAll -IgnoreReboot`, renders `Result` and `Status` via `Format-TableText`, inspects `Result -eq 'Failed'`, non-zero `HResult` (hex), and `$installErrors`, optionally monitors live per-KB WUA/CBS completion via `Wait-UpdateOperationsCompletion` when `-Wait` is enabled (reconciling background completions/failures), prints the audit report and reboot state, exits `31`/`32`/`33` on failures/timeouts, and schedules `shutdown.exe` only when clean and `$rebootState.IsPending -and $AutoReboot`.
4. **Cleanup & Audit Summary:** `finally` emits `Write-RemediationGuidance` (on failures) and `Write-AuditSummary` before stopping any active transcript and exiting with `$exitCode`.

### Sequence Diagram

```mermaid
sequenceDiagram
    autonumber
    participant Caller as Caller / Scheduler
    participant Main as Main Orchestrator
    participant Policy as Assert-WsusConfiguration
    participant Mod as Import-PSWindowsUpdateModule
    participant WUA as PSWindowsUpdate / WUA COM
    participant OS as OS (HotFix / Registry / shutdown)

    Caller->>Main: Invoke win_updates.ps1 [flags]
    Main->>Policy: Check UseWUServer, WUServer, Deferrals
    alt WSUS inactive and no -AllowPublicFallback or -BypassWsus
        Policy-->>Main: Throw WSUS policy error
        Main-->>Caller: Remediation + Audit Summary -> Exit 11
    end
    Policy-->>Main: Policy validated (and optional DWORDs written)
    Main->>OS: Assert-UpdateServicesReady (wuauserv, TrustedInstaller)
    Main->>Mod: Check loaded/local PSWindowsUpdate >= 2.0.0.0
    alt Module missing and ShouldProcess approved
        Mod->>OS: Enable TLS 1.2 + Install NuGet + Install-Module
    end
    Mod-->>Main: Module imported
    alt -VerifyOnly
        opt -Wait specified
            Main->>OS: Wait-UpdateOperationsCompletion (WUA + TiWorker/CBS)
        end
        Main->>OS: Show-UpdateAuditReport (Get-HotFix + QueryHistory)
        Main->>WUA: Get-WindowsUpdate (WithoutWhatIf)
        Main->>OS: Test-PendingReboot
        Main-->>Caller: Audit Summary -> Exit 0 if clean, else 33/40/41/42
    else Install Mode
        Main->>WUA: Install-WindowsUpdate -AcceptAll -IgnoreReboot
        WUA-->>Main: InstallResults + InstallErrors
        opt -Wait specified
            Main->>OS: Wait-UpdateOperationsCompletion (live per-KB + active ops)
        end
        Main->>OS: Show-UpdateAuditReport + Test-PendingReboot
        alt Any failed KB, install error, or -Wait guardrail exceeded
            Main-->>Caller: Failure table + Remediation + Audit Summary -> Exit 31/32/33
        else Clean and -AutoReboot and IsPending
            Main->>OS: shutdown.exe /r /t RebootDelaySeconds /d p:2:17
            Main-->>Caller: Audit Summary -> Exit 0
        end
    end
```

---

## 4. Performance and Scalability

### Concurrency Model
- **Single-Host Execution:** Within a single OS instance, Windows Update Agent (`wuauserv` / `TrustedInstaller`) enforces an exclusive system-wide update lock; `win_updates.ps1` therefore executes sequentially within one PowerShell runspace.
- **Fleet Concurrency:** Multi-host parallelism is handled externally by the orchestration layer (Ansible forks, SCCM/Intune rings, Azure Update Manager, or parallel Scheduled Tasks across hosts). Staggered schedules are recommended to avoid saturating the WSUS HTTP/HTTPS pool (`8530`/`8531`) or upstream bandwidth.

### Channel & Stream Structures
PowerShell uses distinct output streams ("channels") rather than Go-style channels; `win_updates.ps1` isolates each stream intentionally:
- **Success Stream (`1` / `Write-Output`):** Timestamped `[INFO]` messages and pre-rendered plain-text tables from `Format-TableText` (`Out-String -Width 4096`), preventing PowerShell formatting objects from colliding with string logs or wrapping at 80 columns.
- **Warning Stream (`3` / `Write-Warning`):** `[WARN]` diagnostics (e.g., `-AllowPublicFallback`, WinRM session warning, WUfB deferral warning, `shutdown.exe` `1190`).
- **Error Stream (`2` / `Write-Error`):** `[ERROR]` diagnostics emitted with `-ErrorAction Continue` inside `Write-UpdateLog` so all failing KBs and compliance checks print before exiting with `$exitCode = 1`.

---

## 5. Dependencies

### Runtime Dependencies
- **PowerShell:** Windows PowerShell `5.1`+ (or PowerShell `7+` on Windows).
- **PowerShell Modules:**
  - `PSWindowsUpdate` (`>= 2.0.0.0`) — auto-installed if absent.
  - `PackageManagement` and `PowerShellGet` (inbox on Windows 10/11 & Server 2016+) — used only when auto-installing `PSWindowsUpdate`.
  - `NuGet` PackageProvider (`>= 2.8.5.201`) — auto-bootstrapped if absent during module install.
- **Built-in Windows Components & Utilities:**
  - Services: `wuauserv` (Windows Update) and `TrustedInstaller` (Windows Modules Installer).
  - WMI/CIM class: `Win32_QuickFixEngineering` (via `Get-HotFix`).
  - Native binary: `C:\Windows\System32\shutdown.exe`.

### Package Dependency Chart

```mermaid
flowchart LR
    Script["win_updates.ps1 (PS 5.1+)"] --> PSWU["PSWindowsUpdate (>= 2.0.0.0)"]
    Script --> Native["Windows Built-ins (Get-HotFix, Get-Service, shutdown.exe)"]
    Script -.->|"Auto-install if missing"| PSGet["PowerShellGet & PackageManagement"]
    PSGet --> NuGet["NuGet Provider (>= 2.8.5.201)"]
    PSGet --> Repo["PSGallery or Private -ModuleRepository"]
    PSWU --> WUA["Windows Update Agent COM (wuauserv + TrustedInstaller)"]
    Script --> WUAHist["Microsoft.Update.Session COM (QueryHistory)"]
    WUA -->|"WSUS Active"| WSUS["Corporate WSUS Server (HTTP/HTTPS)"]
    WUA -.->|"-AllowPublicFallback / -BypassWsus"| WU["Microsoft Windows Update / DCat"]
    WUA -.->|"-IncludeMicrosoftUpdate"| MU["Microsoft Update (Office, SQL, etc.)"]
```

---

## 6. Security Architecture

```mermaid
flowchart TD
    subgraph AuthN["Authentication & Trust Boundaries"]
        Token["Local Windows Administrator Token (#Requires -RunAsAdministrator)"]
        TLS["TLS 1.2 Session Scope (PSGallery / Repo Download)"]
        WSUSAuth["WSUS Machine Policy (HKLM Policies - Admin/SYSTEM Writable Only)"]
    end

    subgraph RBAC["Access Control & Execution Gates"]
        AdminCheck["Elevation Gate (Local Admins / SYSTEM)"]
        ParamGate["Parameter Set Isolation (Install vs Verify)"]
        ShouldProc["SupportsShouldProcess (-WhatIf / -Confirm)"]
        FailClosed["WSUS Fail-Closed Gate (Throws unless -AllowPublicFallback)"]
    end

    subgraph Target["Protected System Resources"]
        RegPol["HKLM Policy Registry Keys"]
        WUACOM["WUA COM Installer (Blocks Remote WinRM)"]
        PowerCtl["OS Reboot Control (shutdown.exe)"]
    end

    Token --> AdminCheck --> ParamGate --> FailClosed --> ShouldProc
    TLS -->|"Scoped & Restored in finally"| Target
    WSUSAuth --> FailClosed
    ShouldProc --> RegPol
    ShouldProc --> WUACOM
    ShouldProc --> PowerCtl
```

---

## 7. Security Assessment

| Control Area | Assessment & Implementation Details |
| :--- | :--- |
| **Encryption in Transit** | Module auto-install forces **TLS 1.2** (`[Net.SecurityProtocolType]::Tls12`) on `[Net.ServicePointManager]::SecurityProtocol` and restores the prior value in `finally`. Windows Update Agent traffic uses the host's WSUS URL (`https://...:8531` recommended; note `http://...:8530` WSUS relies on signed update payloads/catalogs, though HTTPS WSUS is best practice). |
| **Secret Management** | **No credentials, tokens, or secrets** are stored or accepted by the script. WSUS/WUA uses the host's built-in computer account/system context; private `PowerShellGet` feeds rely on pre-registered repository configuration. |
| **Authentication Configuration** | Enforced by OS elevation (`#Requires -RunAsAdministrator`) and local Windows Update Agent COM security (remote WinRM COM activation is blocked by Windows itself). |
| **RBAC / Least Privilege** | Only members of local `Administrators` or `NT AUTHORITY\SYSTEM` can run the script, write `HKLM:\SOFTWARE\Policies\...`, install `AllUsers` modules, install updates, or invoke `shutdown.exe`. |
| **Library & Supply Chain Posture** | Requires `PSWindowsUpdate >= 2.0.0.0` (maintains publisher signature checks by not passing `-SkipPublisherCheck`). Uses `NuGet >= 2.8.5.201` and supports `-ModuleRepository` to pin installs to a vetted internal feed in regulated environments. |
| **Unprivileged Context** | **Not applicable as an unprivileged application:** Windows Update installation, `HKLM` policy writes, and OS restarts inherently require elevated privileges; `-VerifyOnly` still requires elevation due to `#Requires -RunAsAdministrator` and WUA/transcript operations. |

---

## 8. Code Quality Assessment and Best Practices

- **Strictness & Determinism:** `Set-StrictMode -Version Latest` and `$ErrorActionPreference = 'Stop'` are active globally, with explicit `PSObject.Properties` checks in `Get-RegistryValue` and `HResult` inspection so missing properties never throw.
- **Modular Single-Responsibility Helpers:** Clear separation across five documented sections (`Logging`, `Registry/Policy`, `Service/Module Pre-Flight`, `Diagnostics/Reboot`, `Orchestration`) with zero duplicated hotfix or registry-write logic.
- **Safety Guards:** Mutually exclusive parameter sets (`Install` vs. `Verify`), `SupportsShouldProcess` (`-WhatIf`/`-Confirm`), fail-closed WSUS check, idempotent `Set-RegistryDword`, and `$null`-filtered collection wrappers.
- **Maintainability:** Full PowerShell comment-based help (`.SYNOPSIS`, `.DESCRIPTION`, `.PARAMETER`, `.EXAMPLE`, `.NOTES`), inline rationale comments, and explicit exit codes (`0`/`1`).
- **Known Operational Trade-Off:** `Write-UpdateLog` routes `[INFO]` text through `Write-Output` for straightforward CI/transcript capture rather than emitting structured PowerShell objects; downstream callers should evaluate `$LASTEXITCODE` and console logs rather than parsing pipeline objects.

---

## 9. Command-Line Arguments

| Parameter | Type | Parameter Set | Validation / Constraints | Default | Description |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `-AutoReboot` | `[switch]` | `Install` | Mutually exclusive with `-VerifyOnly` | `$false` | Schedules a delayed reboot via `shutdown.exe` if a reboot is pending and zero install errors occurred. |
| `-VerifyOnly` | `[switch]` | `Verify` (Mandatory) | Mutually exclusive with `Install` parameters | `$false` | Post-reboot verification mode: prints hotfixes/WUA history, checks for remaining updates and pending reboot, exits `40`/`41`/`42` if non-compliant. |
| `-AllowPublicFallback` | `[switch]` | All | — | `$false` | Allows scanning/installing against default public Windows Update when WSUS policy is inactive. |
| `-RebootDelaySeconds` | `[int]` | `Install` | `ValidateRange(1, 300)` | `15` | Delay in seconds before `shutdown.exe /r` executes when `-AutoReboot` triggers. |
| `-LogPath` | `[string]` | All | `ValidateNotNullOrEmpty()` | *(unset)* | Optional transcript file path; missing parent directories are created automatically. |
| `-ModuleRepository` | `[string]` | All | `ValidateNotNullOrEmpty()` | `'PSGallery'` | Registered PowerShell repository used if `PSWindowsUpdate` must be auto-installed. |
| `-DisableDualScan` | `[switch]` | All | Honored when WSUS is active | `$false` | Idempotently writes `DisableDualScan = 1` (`REG_DWORD`) under `HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate`. |
| `-BlockInternetUpdateLocations` | `[switch]` | All | Cannot combine with `-IncludeMicrosoftUpdate` | `$false` | Idempotently writes `DoNotConnectToWindowsUpdateInternetLocations = 1` (`REG_DWORD`) under the same policy key. |
| `-IncludeMicrosoftUpdate` | `[switch]` | All | Requires `-AllowPublicFallback` or `-BypassWsus` when WSUS is active; cannot combine with `-BlockInternetUpdateLocations` | `$false` | Registers (if absent) and scans Microsoft Update so Office, SQL Server, and other Microsoft products are included. |
| `-BypassWsus` | `[switch]` | All | Cannot combine with `-DisableDualScan` or `-BlockInternetUpdateLocations` | `$false` | Ignores WSUS policy without altering GPO registry keys and forces scans/installs directly against Windows Update (or Microsoft Update with `-IncludeMicrosoftUpdate`). |
| `-Wait [max_sec]` | `[switch]` + optional `[int]` | `Install`, `Verify` | Non-negative integer max guardrail in seconds (`0` = no limit) | `$false` (`7200` / 2H guardrail when `-Wait` omits value) | Monitors live WUA per-KB history completion plus active OS servicing workers (`WUA.Installer.IsBusy`, `TiWorker.exe`, `TrustedInstaller`, `wusa.exe`, `MoUsoCoreWorker.exe`, `SetupHost.exe`, `PSJob`) and proceeds immediately once all updates and operations finish. |
| `-Help` (`-h`) | `[switch]` | `Help` (Mandatory) | Mutually exclusive with `Install` and `Verify` parameters | `$false` | Displays concise CLI usage, grouped options, examples, and exit codes (`Show-Usage`), then exits `0`. |
| `-WhatIf` / `-Confirm` | `[switch]` | All | Standard `SupportsShouldProcess` | `$false` | Previews state changes (module install, Microsoft Update registration, registry writes, update install, reboot) without mutating the host. |

### Exit Codes Reference

| Exit Code | Symbolic Name | Category | Meaning / Recommended Handler |
| :--- | :--- | :--- | :--- |
| **`0`** | `Success` | Success | Run succeeded (`Install`, `-VerifyOnly` clean, or `-WhatIf` preview). |
| **`10`** | `InvalidParameterCombination` | Policy / CLI | Conflicting flags passed (e.g., `-BypassWsus` + `-DisableDualScan`, `-IncludeMicrosoftUpdate` + `-BlockInternetUpdateLocations`, or invalid `-Wait` timeout). |
| **`11`** | `WsusPolicyInactive` | WSUS Policy | WSUS not active and neither `-AllowPublicFallback` nor `-BypassWsus` was passed. Apply WSUS GPO or pass opt-in switch. |
| **`12`** | `WsusMicrosoftUpdateBlocked` | WSUS Policy | WSUS active and `-IncludeMicrosoftUpdate` passed without `-AllowPublicFallback` or `-BypassWsus`. |
| **`13`** | `PolicyWriteError` | WSUS Policy | Failed to write `DisableDualScan` or `DoNotConnectToWindowsUpdateInternetLocations` under `HKLM:\SOFTWARE\Policies\...`. |
| **`20`** | `ServiceUnavailable` | Pre-Flight | `wuauserv` or `TrustedInstaller` is missing or `Disabled`. Re-enable service and retry. |
| **`21`** | `ModuleBootstrapError` | Pre-Flight | Failed to bootstrap `NuGet`, query `-ModuleRepository`, or install `PSWindowsUpdate`. Check TLS 1.2/egress or internal repo. |
| **`22`** | `ModuleImportError` | Pre-Flight | Failed to import `PSWindowsUpdate` (`>= 2.0.0.0`), or module auto-install was declined under `-Confirm`. |
| **`23`** | `MicrosoftUpdateRegistrationError` | Pre-Flight | Failed to query or register the Microsoft Update service via `Get-WUServiceManager` / `Add-WUServiceManager`. |
| **`30`** | `UpdateScanError` | Scan / Install | `Get-WindowsUpdate` scan threw an error (WSUS unreachable, network timeout, or WUA COM scan failure). |
| **`31`** | `UpdateInstallFailed` | Scan / Install | One or more updates returned `Result = 'Failed'` or non-zero `HResult` (auto-reboot skipped). |
| **`32`** | `UpdateInstallError` | Scan / Install | `Install-WindowsUpdate` emitted non-terminating error records or threw a terminating COM/cmdlet exception (`0x80070005`, etc.). |
| **`33`** | `WaitTimeout` | Scan / Install | `-Wait` max guardrail elapsed while updates or background WUA/CBS servicing remained active (auto-reboot skipped). |
| **`40`** | `VerifyPendingUpdates` | Verification | `-VerifyOnly` detected remaining pending updates (`RebootRequired = False`). Re-run install mode. |
| **`41`** | `VerifyPendingReboot` | Verification | `-VerifyOnly` detected a pending reboot with zero pending updates. Reboot host and re-verify. |
| **`42`** | `VerifyPendingUpdatesAndReboot` | Verification | `-VerifyOnly` detected **both** pending updates and a pending reboot. Reboot host, then run install mode. |
| **`50`** | `RebootScheduleError` | Runtime / OS | `shutdown.exe` returned a non-zero exit code other than `1190`. |
| **`51`** | `TranscriptError` | Runtime / OS | Failed to create `-LogPath` directory or start `Start-Transcript`. |
| **`99`** | `UnhandledError` | Unexpected | Unclassified terminating error; inspect `FatalError` in `RUN AUDIT SUMMARY`. |

#### Wrapper Trapping Example
```powershell
& D:\admin\scripts\win_updates.ps1 -VerifyOnly
switch ($LASTEXITCODE) {
    0  { Write-Host 'Host is compliant.' }
    40 { & D:\admin\scripts\win_updates.ps1 -AutoReboot }
    41 { Restart-Computer -Force }
    42 { Write-Warning 'Pending reboot blocking remaining updates; rebooting first.'; Restart-Computer -Force }
    11 { Write-Error 'WSUS GPO missing; escalate or pass -AllowPublicFallback.' }
    default { Write-Error "Patching/verification failed with exit code $LASTEXITCODE." }
}
```

---

## 10. Usage, Deployment Examples, and Output Samples

### Scenario A: GPO / WSUS-Managed Server (Standard Patch Window)
```powershell
.\win_updates.ps1 -AutoReboot -LogPath "C:\Logs\Patching\win_updates.log"
# Wait up to default 2H (7200s), custom 1H (3600s), or indefinitely (0) for background servicing:
.\win_updates.ps1 -Wait -AutoReboot
.\win_updates.ps1 -Wait 3600 -AutoReboot
.\win_updates.ps1 -Wait 0 -AutoReboot
```
**Sample Output (Clean WSUS Server, No Pending Updates):**
```text
[2026-12-10 17:01:07] [INFO] ==================== RUN START ====================
[2026-12-10 17:01:07] [INFO] Host=SRV-APP01 | User=NT AUTHORITY\SYSTEM | OS=Microsoft Windows NT 10.0.20348.0 (Build 20348) | PS=5.1.20348.2849 | Mode=Install
[2026-12-10 17:01:07] [INFO] Flags=-AutoReboot | ModuleRepo=PSGallery | RebootDelay=15s | LogPath=C:\Logs\Patching\win_updates.log
[2026-12-10 17:01:07] [INFO] Configured WSUS Server: http://wsus.corp.example:8530
[2026-12-10 17:01:07] [INFO] WSUS Dual Scan policies unset (DisableDualScan='', DoNotConnectToWindowsUpdateInternetLocations=''); no WUfB deferrals detected.
[2026-12-10 17:01:07] [INFO] Update services ready: wuauserv(Status=Running, StartType=Manual), TrustedInstaller(Status=Running, StartType=Manual)
[2026-12-10 17:01:07] [INFO] Imported module PSWindowsUpdate v2.2.1.5 from 'C:\Program Files\WindowsPowerShell\Modules\PSWindowsUpdate\2.2.1.5'.
[2026-12-10 17:01:07] [INFO] Effective update source: WSUS (http://wsus.corp.example:8530)
[2026-12-10 17:01:08] [INFO] Scanning and installing approved updates...
[2026-12-10 17:03:22] [INFO] No pending updates found.
[2026-12-10 17:03:22] [INFO] Recent CBS HotFixes (top 5; excludes Defender/driver/non-QFE updates):

Source     Status    Description     HotFixID  InstalledOn
------     ------    -----------     --------  -----------
WSUS (GPO) Installed Update          KB5137289 12/10/2026 12:00:00 AM
WSUS (GPO) Installed Security Update KB5131085 11/15/2026 12:00:00 AM
WSUS (GPO) Installed Security Update KB5131084 11/15/2026 12:00:00 AM
WSUS (GPO) Installed Security Update KB5126650 10/18/2026 12:00:00 AM
WSUS (GPO) Installed Security Update KB5122875 9/13/2026 12:00:00 AM

[2026-12-10 17:03:23] [INFO] Recent Windows Update History (top 10; includes Installed, Failed, and non-QFE updates):

Source            Status    KB        HResultHex Date                  Title
------            ------    --        ---------- ----                  -----
WSUS (GPO)        Installed KB5137289 0x00000000 12/10/2026 8:05:11 AM 2026-12 Cumulative Update for Windows Server 2022
direct (MS, DCat) Installed KB5134640 0x00000000 12/10/2026 6:30:14 AM 2026-12 Cumulative Update for Windows Server 2022
direct (MS)       Installed KB2267602 0x00000000 12/10/2026 6:12:04 AM Security Intelligence Update for Microsoft Defender Antivirus
Local (wusa)      Installed KB5131085 0x00000000 11/15/2026 5:01:57 AM Update for Windows (KB5131085)

[2026-12-10 17:03:24] [INFO] RebootRequired: False
[2026-12-10 17:03:24] [INFO] ==================== RUN AUDIT SUMMARY ====================
[2026-12-10 17:03:24] [INFO] Host=SRV-APP01 | Mode=Install | Source=WSUS (http://wsus.corp.example:8530) | Outcome=PASSED | ExitCode=0 (Success) | Duration=00:02:17.14
[2026-12-10 17:03:24] [INFO] Counts: Installed=0, Failed=0, InstallErrors=0, Pending=0 | RebootRequired=False | RebootScheduled=False
[2026-12-10 17:03:24] [INFO] ===========================================================
```

**Sample Output (Failure With Remediation Guidance — Exit Code `31`):**
```text
[2026-12-10 18:10:03] [INFO] Scanning and installing approved updates...

ComputerName Result  Status  KB        Size  Title
------------ ------  ------  --        ----  -----
SRV-APP01    Failed  -D----- KB5048667 812MB 2026-12 Cumulative Update for Windows Server 2022

[2026-12-10 18:12:18] [INFO] Install results breakdown: Total=1, Installed=0, Failed=1, Other=0
ERROR: [2026-12-10 18:12:18] [ERROR] Failed update details:

KB        Result HResultHex Status  Title
--        ------ ---------- ------  -----
KB5048667 Failed 0x800F0922 -D----- 2026-12 Cumulative Update for Windows Server 2022

[2026-12-10 18:12:19] [INFO] RebootRequired: False
ERROR: [2026-12-10 18:12:19] [ERROR] 1 failed update(s) and 0 install error(s) detected. Skipping auto-reboot.
[2026-12-10 18:12:19] [INFO] --- REMEDIATION GUIDANCE ---
[2026-12-10 18:12:19] [INFO] Action: Component store/CBS error. Run "DISM /Online /Cleanup-Image /RestoreHealth" and "sfc /scannow", then retry.
[2026-12-10 18:12:19] [INFO] Logs: Inspect C:\Windows\Logs\CBS\CBS.log and run Get-WindowsUpdateLog for detailed Windows Update Agent diagnostics.
[2026-12-10 18:12:19] [INFO] ==================== RUN AUDIT SUMMARY ====================
[2026-12-10 18:12:19] [INFO] Host=SRV-APP01 | Mode=Install | Source=WSUS (https://wsus.corp.example:8531) | Outcome=FAILED | ExitCode=31 (UpdateInstallFailed) | Duration=00:02:16.08
[2026-12-10 18:12:19] [INFO] Counts: Installed=0, Failed=1, InstallErrors=0, Pending=0 | RebootRequired=False | RebootScheduled=False
[2026-12-10 18:12:19] [INFO] ===========================================================
```

### Scenario B: Post-Reboot Verification (WSUS Host)
```powershell
.\win_updates.ps1 -VerifyOnly
```
**Sample Output (Pass — Exit Code `0`):**
```text
[2026-12-10 18:22:10] [INFO] ==================== RUN START ====================
[2026-12-10 18:22:10] [INFO] Host=SRV-APP01 | User=NT AUTHORITY\SYSTEM | OS=Microsoft Windows NT 10.0.20348.0 (Build 20348) | PS=5.1.20348.2849 | Mode=VerifyOnly
[2026-12-10 18:22:10] [INFO] Flags=-VerifyOnly | ModuleRepo=PSGallery | RebootDelay=15s | LogPath=(none)
[2026-12-10 18:22:10] [INFO] Configured WSUS Server: https://wsus.corp.example:8531
[2026-12-10 18:22:10] [INFO] WSUS Dual Scan policies unset (DisableDualScan='', DoNotConnectToWindowsUpdateInternetLocations=''); no WUfB deferrals detected.
[2026-12-10 18:22:10] [INFO] Update services ready: wuauserv(Status=Running, StartType=Manual), TrustedInstaller(Status=Running, StartType=Manual)
[2026-12-10 18:22:10] [INFO] Imported module PSWindowsUpdate v2.2.1.5 from 'C:\Program Files\WindowsPowerShell\Modules\PSWindowsUpdate\2.2.1.5'.
[2026-12-10 18:22:10] [INFO] Effective update source: WSUS (https://wsus.corp.example:8531)
[2026-12-10 18:22:10] [INFO] Recent CBS HotFixes (top 5; excludes Defender/driver/non-QFE updates):
...
[2026-12-10 18:22:12] [INFO] Checking update source for any remaining pending updates...
[2026-12-10 18:22:25] [INFO] Verification passed: zero pending updates and no pending reboot.
[2026-12-10 18:22:25] [INFO] ==================== RUN AUDIT SUMMARY ====================
[2026-12-10 18:22:25] [INFO] Host=SRV-APP01 | Mode=VerifyOnly | Source=WSUS (https://wsus.corp.example:8531) | Outcome=PASSED | ExitCode=0 (Success) | Duration=00:00:15.22
[2026-12-10 18:22:25] [INFO] Counts: Installed=0, Failed=0, InstallErrors=0, Pending=0 | RebootRequired=False | RebootScheduled=False
[2026-12-10 18:22:25] [INFO] ===========================================================
```

### Scenario C: Standalone / Workgroup Workstation or Non-GPO Server
Running without `-AllowPublicFallback` fails closed:
```powershell
.\win_updates.ps1
# ERROR: WSUS policy is not active (UseWUServer='', WUServer=''). Refusing to fall back to public Windows Update. Pass -AllowPublicFallback to override.
```
Pass `-AllowPublicFallback` (and a longer `-RebootDelaySeconds` on interactive workstations; add `-IncludeMicrosoftUpdate` to include Office, SQL Server, and other Microsoft products):
```powershell
.\win_updates.ps1 -AllowPublicFallback -IncludeMicrosoftUpdate -AutoReboot -RebootDelaySeconds 300
```
**Sample Output (Fresh Host Auto-Installing `PSWindowsUpdate`):**
```text
WARNING: [2026-12-10 11:15:01] [WARN] WSUS policy is not active (UseWUServer='', WUServer=''). Proceeding against default update source due to -AllowPublicFallback.
[2026-12-10 11:15:02] [INFO] PSWindowsUpdate (>= 2.0.0.0) not detected. Installing latest from 'PSGallery'...
[2026-12-10 11:15:04] [INFO] Bootstrapping NuGet package provider (>= 2.8.5.201)...
[2026-12-10 11:15:18] [INFO] Successfully installed PSWindowsUpdate from 'PSGallery'.
[2026-12-10 11:15:19] [INFO] Registering Microsoft Update service for other Microsoft products...
[2026-12-10 11:15:20] [INFO] Scanning and installing approved updates...
```
Post-reboot verification on a standalone host also requires `-AllowPublicFallback` (and `-IncludeMicrosoftUpdate` if used during install):
```powershell
.\win_updates.ps1 -VerifyOnly -AllowPublicFallback -IncludeMicrosoftUpdate
```

### Scenario D: Bypass WSUS Temporarily, Dry Run (`-WhatIf`), and Air-Gapped Internal Feed
```powershell
# Force direct Windows Update from Microsoft on a WSUS-managed host (without altering GPO keys)
.\win_updates.ps1 -BypassWsus -AutoReboot

# Force direct Microsoft Update (OS + Office + SQL) bypassing WSUS
.\win_updates.ps1 -BypassWsus -IncludeMicrosoftUpdate -AutoReboot

# Preview pending updates and policy changes without modifying the host
.\win_updates.ps1 -DisableDualScan -WhatIf

# Use an internal PowerShell repository in environments without PSGallery access
.\win_updates.ps1 -ModuleRepository "CorpPSRepo" -AutoReboot
```

### Deployment Patterns
- **Windows Task Scheduler (Recommended for Local Execution):** Register a scheduled task running as `NT AUTHORITY\SYSTEM` with highest privileges:
  - Program: `powershell.exe`
  - Arguments: `-NoProfile -ExecutionPolicy Bypass -File "D:\admin\scripts\win_updates.ps1" -AutoReboot -LogPath "D:\admin\logs\win_updates.log"`
- **Remote Orchestration (Ansible / WinRM):** Invoke via a scheduled task wrapper (`Invoke-WUJob` or `schtasks.exe`) rather than directly inside a WinRM session to avoid the WUA remote COM (`0x80070005`) restriction, then run `.\win_updates.ps1 -VerifyOnly` (plus `-AllowPublicFallback` if non-WSUS) after reboot to gate pipeline completion on exit code `0`.
