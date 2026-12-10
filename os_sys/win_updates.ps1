<#
.SYNOPSIS
    Scans, installs, and verifies Windows updates via WSUS using PSWindowsUpdate.

.DESCRIPTION
    Validates WSUS policy configuration and update services, imports PSWindowsUpdate
    (auto-installing the latest version from -ModuleRepository if missing), installs
    approved updates (or verifies compliance in -VerifyOnly mode), checks Windows Update
    and CBS pending-reboot state, and optionally schedules a reboot.

.PARAMETER AutoReboot
    Schedules a delayed system reboot when updates require a restart and no install failures occurred.

.PARAMETER VerifyOnly
    Runs post-reboot verification: lists recent hotfixes, checks for remaining updates,
    and verifies no reboot is pending. Exits non-zero if updates or a reboot remain pending.

.PARAMETER AllowPublicFallback
    Allows scanning/installing against the default Windows Update source if WSUS policy is not active.

.PARAMETER RebootDelaySeconds
    Delay in seconds (1-300) before shutdown.exe restarts the host when -AutoReboot is used. Default is 15.

.PARAMETER LogPath
    Optional transcript file path for capturing execution logs.

.PARAMETER ModuleRepository
    PowerShell repository used to auto-install PSWindowsUpdate if missing. Default is 'PSGallery'.

.PARAMETER DisableDualScan
    Sets DisableDualScan = 1 (REG_DWORD) under the WindowsUpdate policy key when WSUS is active.

.PARAMETER BlockInternetUpdateLocations
    Sets DoNotConnectToWindowsUpdateInternetLocations = 1 (REG_DWORD) under the WindowsUpdate policy key.

.PARAMETER IncludeMicrosoftUpdate
    Registers (if needed) and scans Microsoft Update to include other Microsoft products
    (Office, SQL Server, etc.). Queries Microsoft Update online and requires -AllowPublicFallback
    (or -BypassWsus) when WSUS policy is active.

.PARAMETER BypassWsus
    Ignores WSUS policy and forces direct scans/installs from public Windows Update
    (or Microsoft Update when combined with -IncludeMicrosoftUpdate) without modifying GPO
    registry keys. Fails if combined with -DisableDualScan or -BlockInternetUpdateLocations.

.EXAMPLE
    .\win_updates.ps1 -AutoReboot

.EXAMPLE
    .\win_updates.ps1 -VerifyOnly

.EXAMPLE
    .\win_updates.ps1 -WhatIf

.NOTES
    Windows Update Agent (IUpdateInstaller) blocks remote COM activation over WinRM.
    Execute locally or via a scheduled task / local automation runner (e.g. Invoke-WUJob).

    Exit Codes:
      0  = Success
      10 = InvalidParameterCombination    11 = WsusPolicyInactive
      12 = WsusMicrosoftUpdateBlocked     13 = PolicyWriteError
      20 = ServiceUnavailable             21 = ModuleBootstrapError
      22 = ModuleImportError              23 = MicrosoftUpdateRegistrationError
      30 = UpdateScanError                31 = UpdateInstallFailed
      32 = UpdateInstallError
      40 = VerifyPendingUpdates           41 = VerifyPendingReboot
      42 = VerifyPendingUpdatesAndReboot
      50 = RebootScheduleError            51 = TranscriptError
      99 = UnhandledError
#>

#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
================================================================================
ARCHITECTURE & DATA FLOW OVERVIEW
================================================================================
Objectives:
  Provide a deterministic, unattended-safe Windows patching workflow for
  Windows 10/11 and Windows Server 2016+ that enforces WSUS targeting,
  bootstraps dependencies when missing, surfaces install/verification failures
  via explicit exit codes, and safely coordinates post-patch reboots.

Core Components:
  1. Logging & Output Utilities   - Timestamped stream logging (Write-Log),
                                    non-truncated table rendering (Format-TableText),
                                    and read-only WhatIf isolation (Invoke-WithoutWhatIf).
  2. Registry & Policy Helpers    - StrictMode-safe DWORD/value reads and writes
                                    (Get-RegistryValue, Set-RegistryDword) and WSUS
                                    policy/Dual Scan enforcement (Assert-WsusConfiguration).
  3. Service & Module Pre-Flight  - Update service readiness (Assert-UpdateServicesReady),
                                    PSWindowsUpdate bootstrap/import (Import-PSWindowsUpdateModule),
                                    and optional Microsoft Update service registration
                                    (Test-MicrosoftUpdateServiceRegistered / Register-MicrosoftUpdateService).
  4. Diagnostics & Reboot State   - WUA history correlation (Get-WuaUpdateHistory),
                                    source-enriched CBS hotfix summary (Show-RecentHotFixSummary),
                                    recent WUA history audit (Show-RecentUpdateHistory),
                                    and multi-source pending reboot detection (Test-PendingReboot).
  5. Main Orchestration           - Optional transcript lifecycle, mode dispatch
                                    (-VerifyOnly vs. Install/-WhatIf), failure aggregation,
                                    and delayed reboot scheduling via shutdown.exe.

Data Flow:
  [Parameters & Registry Policies]
        |
        v
  [Pre-Flight: WSUS Check -> Service Check -> PSWindowsUpdate Import/Bootstrap]
        |
        +--> (-VerifyOnly) ---> [HotFix/WUA Audit + Get-WindowsUpdate + Test-PendingReboot]
        |                              |--> Exit 40/41/42 if updates, reboot, or both remain; else 0
        |
        +--> (-WhatIf) -------> [Read-Only Get-WindowsUpdate Preview + Test-PendingReboot] -> Exit 0
        |
        +--> (Install) -------> [Install-WindowsUpdate -AcceptAll -IgnoreReboot]
                                       |--> Collect Results + Non-Terminating Errors
                                       |--> [HotFix/WUA Audit + Test-PendingReboot]
                                       |--> Exit 31/32 on failed KB/error (no reboot)
                                       +--> Schedule delayed reboot if -AutoReboot & pending -> Exit 0
================================================================================
#>

# ==============================================================================
# SECTION 0: PARAMETERS & RUNTIME STRICTNESS
# ==============================================================================

[CmdletBinding(DefaultParameterSetName = 'Install', SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    # Trigger a delayed restart if updates or CBS indicate a pending reboot after clean install.
    [Parameter(ParameterSetName = 'Install')]
    [switch]$AutoReboot,

    # Post-reboot compliance mode; mutually exclusive with Install-set switches.
    [Parameter(Mandatory, ParameterSetName = 'Verify')]
    [switch]$VerifyOnly,

    # Explicit opt-in to allow scanning/installing from default Windows Update if WSUS is inactive.
    [Parameter()]
    [switch]$AllowPublicFallback,

    # Delay window lets stdout/transcripts flush and WinRM/CI callers disconnect before OS restart.
    [Parameter(ParameterSetName = 'Install')]
    [ValidateRange(1, 300)]
    [int]$RebootDelaySeconds = 15,

    # Optional transcript file path for persistent audit logs.
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$LogPath,

    # Repository used when PSWindowsUpdate must be installed dynamically.
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ModuleRepository = 'PSGallery',

    # Opt-in local policy write to block WUfB Dual Scan when WSUS is active.
    [Parameter()]
    [switch]$DisableDualScan,

    # Opt-in local policy write to block all internet Windows Update endpoints.
    [Parameter()]
    [switch]$BlockInternetUpdateLocations,

    # Opt-in scan/install against Microsoft Update for Office, SQL, and other Microsoft products.
    [Parameter()]
    [switch]$IncludeMicrosoftUpdate,

    # Force direct scans/installs from Microsoft without modifying GPO registry keys.
    [Parameter()]
    [switch]$BypassWsus
)

# Enforce strict property/variable checks and terminate on unhandled cmdlet errors by default.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Granular, deterministic exit code map for automation trapping and alerting.
$Script:ExitCodes = [ordered]@{
    Success                          = 0
    InvalidParameterCombination      = 10
    WsusPolicyInactive               = 11
    WsusMicrosoftUpdateBlocked       = 12
    PolicyWriteError                 = 13
    ServiceUnavailable               = 20
    ModuleBootstrapError             = 21
    ModuleImportError                = 22
    MicrosoftUpdateRegistrationError = 23
    UpdateScanError                  = 30
    UpdateInstallFailed              = 31
    UpdateInstallError               = 32
    VerifyPendingUpdates             = 40
    VerifyPendingReboot              = 41
    VerifyPendingUpdatesAndReboot    = 42
    RebootScheduleError              = 50
    TranscriptError                  = 51
    UnhandledError                   = 99
}

# ==============================================================================
# SECTION 1: LOGGING & OUTPUT UTILITIES
# ==============================================================================

function Write-Log {
    <#
    .SYNOPSIS
        Writes a timestamped log message to the appropriate PowerShell stream.

    .DESCRIPTION
        Formats entries consistently for console, transcript, and CI/CD log parsers.
        Routes WARN to Warning stream, ERROR to Error stream (non-terminating), and INFO to stdout.

    .PARAMETER Message
        Log message text.

    .PARAMETER Level
        Severity level: INFO, WARN, or ERROR.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    $entry = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'WARN'  { Write-Warning $entry }
        # Override global Stop preference so error logging does not prematurely abort cleanup/reporting.
        'ERROR' { Write-Error -Message $entry -ErrorAction Continue }
        default { Write-Output $entry }
    }
}

function Format-TableText {
    <#
    .SYNOPSIS
        Renders objects as a non-truncated table string safe for mixed stdout logging.

    .DESCRIPTION
        Converts Format-Table formatting objects into plain text using Out-String -Width 4096
        to prevent PowerShell stream-formatter collisions with Write-Output strings and
        80-column truncation in headless WinRM/CI consoles.

    .PARAMETER InputObject
        Collection of objects to format.

    .PARAMETER Property
        Ordered property names to include as table columns.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$InputObject,

        [Parameter(Mandatory)]
        [string[]]$Property
    )

    if ($InputObject.Count -eq 0) {
        return
    }

    $rendered = ($InputObject | Format-Table -Property $Property -AutoSize | Out-String -Width 4096).TrimEnd()
    if (-not [string]::IsNullOrWhiteSpace($rendered)) {
        Write-Output $rendered
    }
}

function Invoke-WithoutWhatIf {
    <#
    .SYNOPSIS
        Executes a read-only scriptblock with $WhatIfPreference scoped to $false.

    .DESCRIPTION
        Prevents -WhatIf from propagating into read-only PSWindowsUpdate cmdlets
        (such as Get-WindowsUpdate and Get-WURebootStatus) that implement SupportsShouldProcess.

    .PARAMETER ScriptBlock
        Read-only scriptblock to execute.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock]$ScriptBlock
    )

    # Local scope shadows caller $WhatIfPreference for child calls without mutating caller state.
    $WhatIfPreference = $false
    & $ScriptBlock
}

function Stop-WithExitCode {
    <#
    .SYNOPSIS
        Throws a terminating exception tagged with a deterministic exit code.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [Parameter(Mandatory)]
        [int]$ExitCode
    )

    $ex = [System.InvalidOperationException]::new($Message)
    $ex.Data['ExitCode'] = $ExitCode
    throw $ex
}

function Get-ExitCodeName {
    <#
    .SYNOPSIS
        Resolves a numeric exit code to its symbolic name from $Script:ExitCodes.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [int]$ExitCode
    )

    foreach ($entry in $Script:ExitCodes.GetEnumerator()) {
        if ([int]$entry.Value -eq $ExitCode) {
            return [string]$entry.Key
        }
    }

    return 'UnknownExitCode'
}

function Format-HResultHex {
    <#
    .SYNOPSIS
        Formats a numeric HResult into 0xXXXXXXXX hex notation, or returns 'N/A'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [object]$HResult
    )

    $parsed = $HResult -as [int64]
    if ($null -eq $parsed) {
        return 'N/A'
    }

    # Mask to 32-bit unsigned integer so negative COM HRESULTs render as standard 0x8xxxxxxx codes.
    $u32 = [uint32]($parsed -band 0xFFFFFFFFL)
    return ('0x{0:X8}' -f $u32)
}

function Write-RemediationGuidance {
    <#
    .SYNOPSIS
        Emits actionable remediation guidance based on observed failures, HResults, and state.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]]$FailedUpdates = @(),

        [AllowEmptyCollection()]
        [object[]]$InstallErrors = @(),

        [string]$FatalError = '',

        [string]$RebootRequired = 'NotChecked',

        [switch]$VerifyOnly,

        [int]$PendingCount = 0
    )

    $diagnosticSamples = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($FatalError)) {
        $diagnosticSamples.Add($FatalError)
    }
    foreach ($u in $FailedUpdates) {
        if ($u.PSObject.Properties['HResult']) {
            $diagnosticSamples.Add((Format-HResultHex -HResult $u.HResult))
        }
    }
    foreach ($e in $InstallErrors) {
        if ($null -ne $e -and $null -ne $e.Exception) {
            $diagnosticSamples.Add($e.Exception.Message)
        }
    }
    $combinedText = ($diagnosticSamples -join ' | ')

    Write-Log -Message '--- REMEDIATION GUIDANCE ---'
    if ($VerifyOnly -and $PendingCount -gt 0) {
        Write-Log -Message 'Action: Re-run without -VerifyOnly (and with -AutoReboot if permitted) to install remaining pending updates, then re-verify.'
    }
    if ($RebootRequired -eq 'True') {
        Write-Log -Message 'Action: A pending system reboot is detected. Restart the host and re-run win_updates.ps1 to clear blocked/staged updates.'
    }
    if ($combinedText -match '0x80070005|Access is denied|ServerRemoteHost') {
        Write-Log -Message 'Action: Access denied (0x80070005). Execute locally as Administrator/SYSTEM or via Scheduled Task / Invoke-WUJob rather than direct WinRM.'
    }
    if ($combinedText -match 'WSUS policy is not active') {
        Write-Log -Message 'Action: WSUS policy is inactive on this host. Configure WSUS via GPO, or pass -AllowPublicFallback (standalone) / -BypassWsus.'
    } elseif ($combinedText -match '0x80244|0x802404|WSUS|timed out|0x8024002E') {
        Write-Log -Message 'Action: WSUS/network error. Verify WSUS service/IIS health, proxy/firewall rules, or test direct Microsoft scan with -BypassWsus.'
    }
    if ($combinedText -match '0x800F|0x800737|0x80070002|0x80070003') {
        Write-Log -Message 'Action: Component store/CBS error. Run "DISM /Online /Cleanup-Image /RestoreHealth" and "sfc /scannow", then retry.'
    }
    if ($combinedText -match 'PSWindowsUpdate|NuGet|PSGallery|PSRepository') {
        Write-Log -Message 'Action: Module bootstrap error. Verify TLS 1.2/HTTPS egress to PSGallery or pass -ModuleRepository with a reachable internal feed.'
    }
    Write-Log -Message 'Logs: Inspect C:\Windows\Logs\CBS\CBS.log and run Get-WindowsUpdateLog for detailed Windows Update Agent diagnostics.'
}

function Write-AuditSummary {
    <#
    .SYNOPSIS
        Writes a structured end-of-run audit summary block for compliance and troubleshooting.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Audit,

        [Parameter(Mandatory)]
        [timespan]$Duration,

        [Parameter(Mandatory)]
        [int]$ExitCode
    )

    Write-Log -Message '==================== RUN AUDIT SUMMARY ===================='
    Write-Log -Message ("Host={0} | Mode={1} | Source={2} | Outcome={3} | ExitCode={4} ({5}) | Duration={6:hh\:mm\:ss\.ff}" -f $Audit['ComputerName'], $Audit['Mode'], $Audit['UpdateSource'], $Audit['Outcome'], $ExitCode, $Audit['ExitCodeName'], $Duration)
    Write-Log -Message ("Counts: Installed={0}, Failed={1}, InstallErrors={2}, Pending={3} | RebootRequired={4} | RebootScheduled={5}" -f $Audit['InstalledCount'], $Audit['FailedCount'], $Audit['InstallErrors'], $Audit['PendingCount'], $Audit['RebootRequired'], $Audit['RebootScheduled'])
    if (-not [string]::IsNullOrWhiteSpace([string]$Audit['FatalError'])) {
        Write-Log -Level 'ERROR' -Message ("FatalError: {0}" -f $Audit['FatalError'])
    }
    Write-Log -Message '==========================================================='
}

# ==============================================================================
# SECTION 2: REGISTRY & WSUS POLICY HELPERS
# ==============================================================================

function Get-RegistryValue {
    <#
    .SYNOPSIS
        Safely reads a registry value under StrictMode, returning $null if absent.

    .PARAMETER Path
        Registry provider path (e.g., HKLM:\...).

    .PARAMETER Name
        Registry value name to retrieve.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Name
    )

    if (-not (Test-Path -Path $Path)) {
        return $null
    }

    $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
    # Check PSObject.Properties explicitly so missing values do not throw under StrictMode.
    if ($null -ne $item -and $item.PSObject.Properties[$Name]) {
        return $item.PSObject.Properties[$Name].Value
    }

    return $null
}

function Set-RegistryDword {
    <#
    .SYNOPSIS
        Sets a REG_DWORD registry value idempotently while honoring ShouldProcess.

    .DESCRIPTION
        Reads the current value first to avoid redundant writes, respects -WhatIf/-Confirm,
        creates missing parent keys if required, and writes the value as REG_DWORD.

    .PARAMETER Path
        Target registry key path.

    .PARAMETER Name
        Registry value name.

    .PARAMETER Value
        Integer value to store as REG_DWORD.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [int]$Value
    )

    $current = Get-RegistryValue -Path $Path -Name $Name
    if ($current -eq $Value) {
        Write-Log -Message "Policy '$Path\$Name' already equals $Value (no change)."
        return
    }

    if (-not $PSCmdlet.ShouldProcess("$Path\$Name", "Set REG_DWORD to $Value")) {
        return
    }

    try {
        if (-not (Test-Path -Path $Path)) {
            New-Item -Path $Path -Force -ErrorAction Stop | Out-Null
        }

        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType DWord -Force -ErrorAction Stop | Out-Null
        Write-Log -Message "Set policy '$Path\$Name' = $Value (note: domain GPO refreshes may overwrite local policy keys)."
    } catch {
        Stop-WithExitCode -Message "Failed to write policy '$Path\$Name': $($_.Exception.Message)" -ExitCode $Script:ExitCodes.PolicyWriteError
    }
}

function Assert-WsusConfiguration {
    <#
    .SYNOPSIS
        Verifies WSUS policy configuration and optionally provisions Dual Scan / internet-block policies.

    .DESCRIPTION
        Fails closed if UseWUServer != 1 or WUServer is blank unless -AllowPublicFallback is set.
        When WSUS is active, optionally provisions DisableDualScan and/or
        DoNotConnectToWindowsUpdateInternetLocations, and emits a Dual Scan warning only if
        Windows Update for Business (WUfB) deferral policies are present.

    .PARAMETER AllowPublicFallback
        Allows continuing against default/public Windows Update if WSUS is inactive.

    .PARAMETER DisableDualScan
        Sets DisableDualScan = 1 when WSUS is active.

    .PARAMETER BlockInternetUpdateLocations
        Sets DoNotConnectToWindowsUpdateInternetLocations = 1 when WSUS is active.

    .PARAMETER IncludeMicrosoftUpdate
        Validates that Microsoft Update internet scans are permitted (requires -AllowPublicFallback
        or -BypassWsus when WSUS is active, and cannot be combined with -BlockInternetUpdateLocations).

    .PARAMETER BypassWsus
        Skips fail-closed WSUS enforcement, rejects conflicting hardening switches, and warns
        if GPO internet-block keys may still restrict direct Microsoft scans.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$AllowPublicFallback,
        [switch]$DisableDualScan,
        [switch]$BlockInternetUpdateLocations,
        [switch]$IncludeMicrosoftUpdate,
        [switch]$BypassWsus
    )

    if ($IncludeMicrosoftUpdate -and $BlockInternetUpdateLocations) {
        Stop-WithExitCode -Message 'Cannot combine -IncludeMicrosoftUpdate with -BlockInternetUpdateLocations because Microsoft Update requires internet access.' -ExitCode $Script:ExitCodes.InvalidParameterCombination
    }
    if ($BypassWsus -and ($DisableDualScan -or $BlockInternetUpdateLocations)) {
        Stop-WithExitCode -Message 'Cannot combine -BypassWsus with -DisableDualScan or -BlockInternetUpdateLocations.' -ExitCode $Script:ExitCodes.InvalidParameterCombination
    }

    $wuPolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    $auPolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'

    $useWUServer = Get-RegistryValue -Path $auPolicyPath -Name 'UseWUServer'
    $wuServer = Get-RegistryValue -Path $wuPolicyPath -Name 'WUServer'
    $doNotConnectInternetVal = Get-RegistryValue -Path $wuPolicyPath -Name 'DoNotConnectToWindowsUpdateInternetLocations'
    $disableWuAccessVal = Get-RegistryValue -Path $wuPolicyPath -Name 'DisableWindowsUpdateAccess'

    if ($BypassWsus) {
        $targetLabel = if ($IncludeMicrosoftUpdate) { 'Microsoft Update' } else { 'Windows Update' }
        if ($useWUServer -eq 1 -and -not [string]::IsNullOrWhiteSpace([string]$wuServer)) {
            Write-Log -Level 'WARN' -Message "WSUS policy is active ($wuServer), but -BypassWsus was specified; forcing direct scan/install via public $targetLabel without altering GPO registry keys."
        } else {
            Write-Log -Level 'WARN' -Message "Bypassing WSUS policy check due to -BypassWsus; scanning public $targetLabel."
        }

        if ($doNotConnectInternetVal -eq 1 -or $disableWuAccessVal -eq 1) {
            Write-Log -Level 'WARN' -Message "GPO hard-block policy detected (DoNotConnectToWindowsUpdateInternetLocations='$doNotConnectInternetVal', DisableWindowsUpdateAccess='$disableWuAccessVal'); Windows Update Agent may still block direct Microsoft scans."
        }
        foreach ($sourceKey in @('SetPolicyDrivenUpdateSourceForQualityUpdates', 'SetPolicyDrivenUpdateSourceForFeatureUpdates')) {
            if ((Get-RegistryValue -Path $wuPolicyPath -Name $sourceKey) -eq 1) {
                Write-Log -Level 'WARN' -Message "Policy '$sourceKey = 1' is set; Windows Update policy-driven source routing may restrict direct Microsoft scans."
                break
            }
        }
        return
    }

    # Fail closed before any policy mutation or scan if WSUS is required but unconfigured.
    if ($useWUServer -ne 1 -or [string]::IsNullOrWhiteSpace([string]$wuServer)) {
        $message = "WSUS policy is not active (UseWUServer='$useWUServer', WUServer='$wuServer')."
        if ($AllowPublicFallback) {
            Write-Log -Level 'WARN' -Message "$message Proceeding against default update source due to -AllowPublicFallback."
            if ($IncludeMicrosoftUpdate -and $doNotConnectInternetVal -eq 1) {
                Write-Log -Level 'WARN' -Message 'DoNotConnectToWindowsUpdateInternetLocations is set to 1; Microsoft Update internet scans may fail.'
            }
            return
        }
        Stop-WithExitCode -Message "$message Refusing to fall back to public Windows Update. Pass -AllowPublicFallback or -BypassWsus to override." -ExitCode $Script:ExitCodes.WsusPolicyInactive
    }

    Write-Log -Message "Configured WSUS Server: $wuServer"

    if ($IncludeMicrosoftUpdate) {
        if (-not $AllowPublicFallback) {
            Stop-WithExitCode -Message "WSUS policy is active ($wuServer); -IncludeMicrosoftUpdate queries public Microsoft Update and bypasses WSUS. Pass -AllowPublicFallback or -BypassWsus to override." -ExitCode $Script:ExitCodes.WsusMicrosoftUpdateBlocked
        }
        Write-Log -Level 'WARN' -Message 'WSUS policy is active, but -IncludeMicrosoftUpdate and -AllowPublicFallback were specified; scanning public Microsoft Update for OS and other Microsoft products.'
    }

    # Provision optional WSUS hardening keys only after WSUS presence is confirmed.
    if ($DisableDualScan) {
        Set-RegistryDword -Path $wuPolicyPath -Name 'DisableDualScan' -Value 1
    }
    if ($BlockInternetUpdateLocations) {
        Set-RegistryDword -Path $wuPolicyPath -Name 'DoNotConnectToWindowsUpdateInternetLocations' -Value 1
    }

    # Re-read policy state post-provisioning to evaluate effective Dual Scan risk.
    $disableDualScanVal = Get-RegistryValue -Path $wuPolicyPath -Name 'DisableDualScan'
    $doNotConnectInternetVal = Get-RegistryValue -Path $wuPolicyPath -Name 'DoNotConnectToWindowsUpdateInternetLocations'

    if ($disableDualScanVal -ne 1 -and $doNotConnectInternetVal -ne 1) {
        # Dual Scan typically triggers only when WUfB deferral policies coexist with WSUS.
        $hasDeferrals = $false
        foreach ($keyName in @('DeferFeatureUpdates', 'DeferFeatureUpdatesPeriodInDays', 'DeferQualityUpdates', 'DeferQualityUpdatesPeriodInDays')) {
            $val = Get-RegistryValue -Path $wuPolicyPath -Name $keyName
            if ($null -ne $val -and ($val -as [int]) -gt 0) {
                $hasDeferrals = $true
                break
            }
        }

        if ($hasDeferrals) {
            Write-Log -Level 'WARN' -Message "WUfB deferral policies are active while DisableDualScan ('$disableDualScanVal') and DoNotConnectToWindowsUpdateInternetLocations ('$doNotConnectInternetVal') are not 1; Dual Scan may contact Microsoft Update. Pass -DisableDualScan or configure via GPO."
        } else {
            Write-Log -Message "WSUS Dual Scan policies unset (DisableDualScan='$disableDualScanVal', DoNotConnectToWindowsUpdateInternetLocations='$doNotConnectInternetVal'); no WUfB deferrals detected."
        }
    }
}

# ==============================================================================
# SECTION 3: SERVICE & MODULE PRE-FLIGHT
# ==============================================================================

function Assert-UpdateServicesReady {
    <#
    .SYNOPSIS
        Ensures required Windows Update services are present and not disabled.

    .DESCRIPTION
        Verifies wuauserv (Windows Update) and TrustedInstaller (Windows Modules Installer)
        exist and are not set to Disabled, avoiding opaque WUA COM failures mid-scan.
    #>
    [CmdletBinding()]
    param()

    $serviceStates = [System.Collections.Generic.List[string]]::new()
    foreach ($serviceName in @('wuauserv', 'TrustedInstaller')) {
        $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
        if ($null -eq $service) {
            Stop-WithExitCode -Message "Required service '$serviceName' was not found on $env:COMPUTERNAME." -ExitCode $Script:ExitCodes.ServiceUnavailable
        }
        if ($service.StartType -eq 'Disabled') {
            Stop-WithExitCode -Message "Required service '$serviceName' is Disabled on $env:COMPUTERNAME." -ExitCode $Script:ExitCodes.ServiceUnavailable
        }
        $serviceStates.Add("${serviceName}(Status=$($service.Status), StartType=$($service.StartType))")
    }
    Write-Log -Message ("Update services ready: {0}" -f ($serviceStates -join ', '))
}

function Import-PSWindowsUpdateModule {
    <#
    .SYNOPSIS
        Imports PSWindowsUpdate, auto-installing the latest version if missing.

    .DESCRIPTION
        Checks whether a qualifying version (>= $MinimumVersion) is already loaded or installed.
        If missing and approved by ShouldProcess, enables TLS 1.2 temporarily, bootstraps NuGet
        if needed, installs PSWindowsUpdate from $Repository (adapting parameters for Server 2016
        PowerShellGet 1.0.0.1 compatibility), and imports the module.

    .PARAMETER MinimumVersion
        Minimum acceptable PSWindowsUpdate v2 API version. Default is 2.0.0.0.

    .PARAMETER Repository
        Registered PowerShellGet repository name. Default is PSGallery.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [version]$MinimumVersion = '2.0.0.0',

        [string]$Repository = 'PSGallery'
    )

    # Fast path: qualifying module version is already active in the current session.
    $loaded = @(Get-Module -Name 'PSWindowsUpdate' | Where-Object { $null -ne $_ })
    $qualifyingLoaded = $loaded | Where-Object { $_.Version -ge $MinimumVersion } | Sort-Object -Property Version -Descending | Select-Object -First 1
    if ($null -ne $qualifyingLoaded) {
        Write-Log -Message "Using loaded module PSWindowsUpdate v$($qualifyingLoaded.Version) from '$($qualifyingLoaded.ModuleBase)'."
        return
    }

    # Check disk before touching PackageManagement/network so offline hosts stay fast.
    $available = @(
        Get-Module -ListAvailable -Name 'PSWindowsUpdate' -ErrorAction SilentlyContinue |
            Where-Object { $null -ne $_ -and $_.Version -ge $MinimumVersion }
    )

    if ($available.Count -eq 0) {
        if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Install PSWindowsUpdate (>= $MinimumVersion) from repository '$Repository'")) {
            return
        }

        Write-Log -Message "PSWindowsUpdate (>= $MinimumVersion) not detected. Installing latest from '$Repository'..."
        $previousSecurityProtocol = [Net.ServicePointManager]::SecurityProtocol
        try {
            # Server 2016 / older Win10 PowerShell 5.1 defaults to TLS 1.0/1.1, which PSGallery rejects.
            [Net.ServicePointManager]::SecurityProtocol = $previousSecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

            # Bootstrap NuGet before calling Get-PSRepository/Install-Module to avoid interactive prompts.
            $nugetProvider = Get-PackageProvider -ListAvailable -ErrorAction SilentlyContinue |
                Where-Object { $null -ne $_ -and $_.Name -eq 'NuGet' -and $_.Version -ge [version]'2.8.5.201' } |
                Select-Object -First 1

            if ($null -eq $nugetProvider) {
                Write-Log -Message 'Bootstrapping NuGet package provider (>= 2.8.5.201)...'
                $nugetParams = @{
                    Name           = 'NuGet'
                    MinimumVersion = '2.8.5.201'
                    Force          = $true
                    Confirm        = $false
                    ErrorAction    = 'Stop'
                }
                # Inbox PackageManagement 1.0.0.1 (Server 2016 RTM) lacks -Scope on Install-PackageProvider.
                if ((Get-Command -Name 'Install-PackageProvider' -ErrorAction Stop).Parameters.ContainsKey('Scope')) {
                    $nugetParams['Scope'] = 'AllUsers'
                }
                Install-PackageProvider @nugetParams | Out-Null
            }

            # Fail clearly if a custom -Repository name is not registered.
            $null = Get-PSRepository -Name $Repository -ErrorAction Stop

            $installParams = @{
                Name           = 'PSWindowsUpdate'
                MinimumVersion = $MinimumVersion
                Repository     = $Repository
                Force          = $true
                Confirm        = $false
                ErrorAction    = 'Stop'
            }
            # Inspect Install-Module parameters dynamically for PowerShellGet 1.0.0.1 compatibility.
            $installCmdParams = (Get-Command -Name 'Install-Module' -ErrorAction Stop).Parameters
            if ($installCmdParams.ContainsKey('Scope')) {
                $installParams['Scope'] = 'AllUsers'
            }
            if ($installCmdParams.ContainsKey('AllowClobber')) {
                $installParams['AllowClobber'] = $true
            }

            Install-Module @installParams
            Write-Log -Message "Successfully installed PSWindowsUpdate from '$Repository'."
        } catch {
            Stop-WithExitCode -Message "Failed to auto-install PSWindowsUpdate from '$Repository' on ${env:COMPUTERNAME}: $($_.Exception.Message)" -ExitCode $Script:ExitCodes.ModuleBootstrapError
        } finally {
            # Restore process-wide .NET SecurityProtocol settings regardless of outcome.
            [Net.ServicePointManager]::SecurityProtocol = $previousSecurityProtocol
        }
    }

    try {
        # Force reload only if an older (< MinimumVersion) module was previously loaded in session.
        $forceReload = ($loaded.Count -gt 0)
        $imported = Import-Module -Name 'PSWindowsUpdate' -MinimumVersion $MinimumVersion -Force:$forceReload -PassThru -ErrorAction Stop |
            Sort-Object -Property Version -Descending |
            Select-Object -First 1
        if ($null -ne $imported) {
            Write-Log -Message "Imported module PSWindowsUpdate v$($imported.Version) from '$($imported.ModuleBase)'."
        }
    } catch {
        Stop-WithExitCode -Message "Failed to import PSWindowsUpdate (>= $MinimumVersion) on ${env:COMPUTERNAME}: $($_.Exception.Message)" -ExitCode $Script:ExitCodes.ModuleImportError
    }
}

function Test-MicrosoftUpdateServiceRegistered {
    <#
    .SYNOPSIS
        Returns $true if the Microsoft Update service is registered with Windows Update Agent.

    .OUTPUTS
        System.Boolean
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $muServiceId = '7971f918-a847-4430-9279-4a52d1efe18d'
    try {
        $services = @(
            Invoke-WithoutWhatIf { Get-WUServiceManager -ErrorAction Stop } |
                Where-Object { $null -ne $_ }
        )
    } catch {
        Stop-WithExitCode -Message "Failed to query WUA service manager: $($_.Exception.Message)" -ExitCode $Script:ExitCodes.MicrosoftUpdateRegistrationError
    }

    return @(
        $services | Where-Object {
            ($_.PSObject.Properties['ServiceID'] -and $_.ServiceID -eq $muServiceId) -or
            ($_.PSObject.Properties['Name'] -and $_.Name -eq 'Microsoft Update')
        }
    ).Count -gt 0
}

function Register-MicrosoftUpdateService {
    <#
    .SYNOPSIS
        Registers the Microsoft Update service if absent, honoring ShouldProcess.

    .DESCRIPTION
        Enables scanning for other Microsoft products (Office, SQL Server, etc.) via
        Add-WUServiceManager -MicrosoftUpdate without prompting interactively.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (Test-MicrosoftUpdateServiceRegistered) {
        Write-Log -Message 'Microsoft Update service is already registered and enabled.'
        return
    }

    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Register Microsoft Update service (other Microsoft products)')) {
        return
    }

    try {
        Write-Log -Message 'Registering Microsoft Update service for other Microsoft products...'
        Add-WUServiceManager -MicrosoftUpdate -Confirm:$false -ErrorAction Stop | Out-Null
        Write-Log -Message 'Microsoft Update service registered successfully.'
    } catch {
        Stop-WithExitCode -Message "Failed to register Microsoft Update service: $($_.Exception.Message)" -ExitCode $Script:ExitCodes.MicrosoftUpdateRegistrationError
    }
}

# ==============================================================================
# SECTION 4: DIAGNOSTICS & PENDING REBOOT DETECTION
# ==============================================================================

function Resolve-UpdateSourceLabel {
    <#
    .SYNOPSIS
        Maps a WUA ServiceID GUID and ClientApplicationID to a short, readable source label.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()]
        [string]$ServiceID,

        [AllowEmptyString()]
        [string]$ClientApplicationID = '',

        [hashtable]$ServiceMap = @{}
    )

    $key = if ([string]::IsNullOrWhiteSpace($ServiceID)) { '' } else { $ServiceID.Trim('{}').ToLowerInvariant() }
    $clientApp = if ([string]::IsNullOrWhiteSpace($ClientApplicationID)) { '' } else { $ClientApplicationID.Trim() }

    switch ($key) {
        '3da21691-e39d-4da6-8a4b-b43877bcb1b7' { return 'WSUS (GPO)' }
        '9482f4b4-e343-43b6-b170-9a65bc822c77' { return 'direct (MS)' }
        '7971f918-a847-4430-9279-4a52d1efe18d' { return 'direct (MS)' }
        '8b24b027-1dee-4bab-9a99-3400a6d50837' { return 'direct (MS, DCat)' }
        '855e8a7c-ecb4-4ca3-b045-1dfa50104289' { return 'direct (MS, DCat)' }
    }

    if (-not [string]::IsNullOrWhiteSpace($key) -and $ServiceMap.ContainsKey($key)) {
        $svc = $ServiceMap[$key]
        if ($svc.PSObject.Properties['IsManaged'] -and [bool]$svc.IsManaged) {
            return 'WSUS (GPO)'
        }
        if ($svc.PSObject.Properties['Name'] -and $svc.Name -match 'DCat|Flighting') {
            return 'direct (MS, DCat)'
        }
        if ($svc.PSObject.Properties['Name'] -and $svc.Name -match 'Microsoft|Windows') {
            return 'direct (MS)'
        }
        if ($svc.PSObject.Properties['Name'] -and -not [string]::IsNullOrWhiteSpace([string]$svc.Name)) {
            return [string]$svc.Name
        }
    }

    # wusa.exe / DISM / CBS installs create ephemeral per-package ServiceIDs with ClientApplicationID='wusa'.
    if ($clientApp -match '^(wusa|dism|cbs)$') {
        return "Local ($clientApp)"
    }

    if ([string]::IsNullOrWhiteSpace($key) -or $key -eq '00000000-0000-0000-0000-000000000000') {
        if (-not [string]::IsNullOrWhiteSpace($clientApp)) {
            return "Local ($clientApp)"
        }
        if ($key -eq '00000000-0000-0000-0000-000000000000') {
            return 'Local (wusa / CBS)'
        }
        return 'Unknown'
    }

    if (-not [string]::IsNullOrWhiteSpace($clientApp)) {
        return "Other ($clientApp)"
    }

    return 'Other'
}

function ConvertTo-WuaStatusLabel {
    <#
    .SYNOPSIS
        Maps WUA Operation and ResultCode integers into readable status strings.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [int]$Operation,
        [int]$ResultCode
    )

    switch ($ResultCode) {
        0 { return 'NotStarted' }
        1 { return 'InProgress' }
        2 { if ($Operation -eq 2) { return 'Uninstalled' } else { return 'Installed' } }
        3 { if ($Operation -eq 2) { return 'Uninstalled (With Errors)' } else { return 'Installed (With Errors)' } }
        4 { if ($Operation -eq 2) { return 'Uninstall Failed' } else { return 'Failed' } }
        5 { return 'Aborted' }
        default { return "Unknown ($ResultCode)" }
    }
}

function Get-WuaUpdateHistory {
    <#
    .SYNOPSIS
        Queries Windows Update Agent update history with resolved Source and Status labels.

    .DESCRIPTION
        Uses Microsoft.Update.Session COM QueryHistory (newest first) to capture both
        installed and failed update records along with ServiceID -> WSUS (GPO) / direct (MS) mapping.
        Never emits stdout logs so callers receive a clean object array.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 1000)]
        [int]$MaxCount = 250
    )

    $serviceMap = @{}
    if (Get-Command -Name 'Get-WUServiceManager' -ErrorAction SilentlyContinue) {
        try {
            $services = @(Invoke-WithoutWhatIf { Get-WUServiceManager -ErrorAction SilentlyContinue } | Where-Object { $null -ne $_ })
            foreach ($svc in $services) {
                if ($svc.PSObject.Properties['ServiceID'] -and -not [string]::IsNullOrWhiteSpace([string]$svc.ServiceID)) {
                    $serviceMap[$svc.ServiceID.Trim('{}').ToLowerInvariant()] = $svc
                }
            }
        } catch {
            Write-Log -Level 'WARN' -Message "Unable to enumerate WUA services for history correlation: $($_.Exception.Message)"
        }
    }

    try {
        $session = New-Object -ComObject 'Microsoft.Update.Session'
        if ($serviceMap.Count -eq 0) {
            try {
                $svcMgr = $session.CreateUpdateServiceManager()
                foreach ($svc in @($svcMgr.Services)) {
                    if ($null -ne $svc -and $svc.PSObject.Properties['ServiceID'] -and -not [string]::IsNullOrWhiteSpace([string]$svc.ServiceID)) {
                        $serviceMap[$svc.ServiceID.Trim('{}').ToLowerInvariant()] = $svc
                    }
                }
            } catch {
                Write-Log -Level 'WARN' -Message "Unable to query CreateUpdateServiceManager services: $($_.Exception.Message)"
            }
        }
        $searcher = $session.CreateUpdateSearcher()
        $totalCount = [int]$searcher.GetTotalHistoryCount()
        if ($totalCount -le 0) {
            return @()
        }

        $fetchCount = [Math]::Min($totalCount, $MaxCount)
        $rawHistory = @($searcher.QueryHistory(0, $fetchCount) | Where-Object { $null -ne $_ })
        $results = [System.Collections.Generic.List[object]]::new()

        foreach ($entry in $rawHistory) {
            $titleText = if ($entry.PSObject.Properties['Title']) { [string]$entry.Title } else { '' }
            $kbMatch = [regex]::Match($titleText, '\b(KB\d+)\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            $kbId = if ($kbMatch.Success) { $kbMatch.Groups[1].Value.ToUpperInvariant() } else { '' }

            $svcId = if ($entry.PSObject.Properties['ServiceID']) { [string]$entry.ServiceID } else { '' }
            $clientAppId = if ($entry.PSObject.Properties['ClientApplicationID']) { [string]$entry.ClientApplicationID } else { '' }
            $opCode = if ($entry.PSObject.Properties['Operation']) { [int]$entry.Operation } else { 1 }
            $resCode = if ($entry.PSObject.Properties['ResultCode']) { [int]$entry.ResultCode } else { -1 }
            $hrVal = if ($entry.PSObject.Properties['HResult']) { $entry.HResult } else { $null }
            $entryDate = if ($entry.PSObject.Properties['Date']) { $entry.Date } else { $null }

            $results.Add([pscustomobject]@{
                Source     = Resolve-UpdateSourceLabel -ServiceID $svcId -ClientApplicationID $clientAppId -ServiceMap $serviceMap
                Status     = ConvertTo-WuaStatusLabel -Operation $opCode -ResultCode $resCode
                KB         = $kbId
                HResultHex = Format-HResultHex -HResult $hrVal
                Date       = $entryDate
                Title      = $titleText
                Operation  = $opCode
                ResultCode = $resCode
            })
        }

        return @($results)
    } catch {
        Write-Log -Level 'WARN' -Message "Unable to query WUA update history: $($_.Exception.Message)"
        return @()
    }
}

function Show-RecentHotFixSummary {
    <#
    .SYNOPSIS
        Displays the most recent CBS hotfixes installed on the host, enriched with Source and Status.

    .DESCRIPTION
        Queries Win32_QuickFixEngineering via Get-HotFix while suppressing per-entry metadata
        errors and normalizing null/non-DateTime InstalledOn values prior to sorting.
        Correlates HotFixID against WUA history to populate Source ('WSUS (GPO)' or 'direct (MS)')
        and Status ('Installed').

    .PARAMETER Count
        Maximum number of recent hotfixes to display. Default is 5.

    .PARAMETER History
        Optional pre-fetched WUA history array from Get-WuaUpdateHistory.
    #>
    [CmdletBinding()]
    param(
        [int]$Count = 5,

        [AllowEmptyCollection()]
        [object[]]$History = @()
    )

    Write-Log -Message "Recent CBS HotFixes (top $Count; excludes Defender/driver/non-QFE updates):"
    try {
        $hotfixes = @(
            Get-HotFix -ErrorAction SilentlyContinue |
                Where-Object { $null -ne $_ } |
                Sort-Object -Property {
                    # Guard against missing or non-DateTime InstalledOn values so sorting never throws.
                    if ($_.PSObject.Properties['InstalledOn'] -and $_.InstalledOn -is [datetime]) {
                        $_.InstalledOn
                    } else {
                        [datetime]::MinValue
                    }
                } -Descending |
                Select-Object -First $Count
        )
        if ($hotfixes.Count -eq 0) {
            Write-Log -Message 'No Win32_QuickFixEngineering hotfix entries returned.'
            return
        }

        $enriched = @(
            foreach ($hf in $hotfixes) {
                $kbId = if ($hf.PSObject.Properties['HotFixID']) { ([string]$hf.HotFixID).Trim().ToUpperInvariant() } else { '' }
                $matched = $null
                if (-not [string]::IsNullOrWhiteSpace($kbId) -and $History.Count -gt 0) {
                    $matched = $History |
                        Where-Object { $_.KB -eq $kbId -and $_.Operation -eq 1 -and $_.ResultCode -in @(2, 3) } |
                        Select-Object -First 1
                    if ($null -eq $matched) {
                        $matched = $History | Where-Object { $_.KB -eq $kbId } | Select-Object -First 1
                    }
                }

                $sourceLabel = if ($null -ne $matched) {
                    $matched.Source
                } elseif ($History.Count -eq 0) {
                    'Local / HistoryUnavailable'
                } else {
                    'Local / Unmatched'
                }

                $descVal = if ($hf.PSObject.Properties['Description']) { $hf.Description } else { '' }
                $instVal = if ($hf.PSObject.Properties['InstalledOn']) { $hf.InstalledOn } else { $null }

                [pscustomobject]@{
                    Source      = $sourceLabel
                    Status      = 'Installed'
                    Description = $descVal
                    HotFixID    = $kbId
                    InstalledOn = $instVal
                }
            }
        )

        Format-TableText -InputObject $enriched -Property @('Source', 'Status', 'Description', 'HotFixID', 'InstalledOn')
    } catch {
        Write-Log -Level 'WARN' -Message "Failed to query Get-HotFix: $($_.Exception.Message)"
    }
}

function Show-RecentUpdateHistory {
    <#
    .SYNOPSIS
        Displays recent Windows Update Agent history entries including Installed and Failed outcomes.

    .PARAMETER Count
        Maximum number of recent history events to display. Default is 10.

    .PARAMETER History
        Optional pre-fetched WUA history array from Get-WuaUpdateHistory.
    #>
    [CmdletBinding()]
    param(
        [int]$Count = 10,

        [AllowEmptyCollection()]
        [object[]]$History = @()
    )

    Write-Log -Message "Recent Windows Update History (top $Count; includes Installed, Failed, and non-QFE updates):"
    if ($History.Count -eq 0) {
        Write-Log -Message 'No Windows Update Agent history entries available.'
        return
    }

    $recent = @($History | Select-Object -First $Count)
    Format-TableText -InputObject $recent -Property @('Source', 'Status', 'KB', 'HResultHex', 'Date', 'Title')
}

function Show-UpdateAuditReport {
    <#
    .SYNOPSIS
        Fetches WUA history once and renders both CBS HotFix and WUA Update History audit tables.
    #>
    [CmdletBinding()]
    param()

    $history = @(Get-WuaUpdateHistory -MaxCount 250)
    Show-RecentHotFixSummary -History $history
    Show-RecentUpdateHistory -History $history
}

function Test-PendingReboot {
    <#
    .SYNOPSIS
        Checks Windows Update and CBS indicators for a pending system reboot.

    .DESCRIPTION
        Aggregates PSWindowsUpdate (Get-WURebootStatus), Windows Update RebootRequired, and
        Component-Based Servicing RebootPending keys into IsPending/Reasons. Tracks
        PendingFileRenameOperations separately as informational to avoid false-positive reboots.

    .OUTPUTS
        PSCustomObject with IsPending (bool), Reasons (string[]), and HasPendingFileRename (bool).
    #>
    [CmdletBinding()]
    param()

    $reasons = [System.Collections.Generic.List[string]]::new()

    try {
        if ([bool](Invoke-WithoutWhatIf { Get-WURebootStatus -Silent -ErrorAction Stop })) {
            $reasons.Add('PSWindowsUpdate:RebootRequired')
        }
    } catch {
        Write-Log -Level 'WARN' -Message "Unable to query Get-WURebootStatus: $($_.Exception.Message)"
    }

    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
        $reasons.Add('Registry:WindowsUpdateRebootRequired')
    }

    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        $reasons.Add('Registry:CbsRebootPending')
    }

    # Informational only: non-update installers/AV frequently leave pending file renames.
    $pendingRename = Get-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations'

    [pscustomobject]@{
        IsPending            = ($reasons.Count -gt 0)
        Reasons              = @($reasons)
        HasPendingFileRename = ($null -ne $pendingRename -and @($pendingRename).Count -gt 0)
    }
}

# ==============================================================================
# SECTION 5: MAIN EXECUTION ORCHESTRATION
# ==============================================================================

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$transcriptStarted = $false
$exitCode = $Script:ExitCodes.Success
$failedUpdates = @()
$installErrors = @()
$audit = [ordered]@{
    ComputerName    = $env:COMPUTERNAME
    Mode            = if ($VerifyOnly) { if ($WhatIfPreference) { 'VerifyOnly (WhatIf)' } else { 'VerifyOnly' } } elseif ($WhatIfPreference) { 'WhatIf' } else { 'Install' }
    UpdateSource    = 'PendingResolution'
    InstalledCount  = 0
    FailedCount     = 0
    InstallErrors   = 0
    PendingCount    = 0
    RebootRequired  = 'NotChecked'
    RebootScheduled = $false
    FatalError      = ''
    ExitCodeName    = 'Success'
    Outcome         = 'UNKNOWN'
}

try {
    # Start transcript early if -LogPath was provided, creating parent directories on demand.
    if ($PSBoundParameters.ContainsKey('LogPath')) {
        try {
            $logDir = Split-Path -Path $LogPath -Parent
            if (-not [string]::IsNullOrWhiteSpace($logDir) -and -not (Test-Path -Path $logDir)) {
                Invoke-WithoutWhatIf { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
            }
            Start-Transcript -Path $LogPath -Append | Out-Null
            $transcriptStarted = $true
        } catch {
            Stop-WithExitCode -Message "Failed to initialize transcript at '$LogPath': $($_.Exception.Message)" -ExitCode $Script:ExitCodes.TranscriptError
        }
    }

    # Emit structured run header for audit traceability.
    $osBuild = Get-RegistryValue -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name 'CurrentBuild'
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $activeFlags = @(
        foreach ($flagName in @('AutoReboot', 'VerifyOnly', 'AllowPublicFallback', 'DisableDualScan', 'BlockInternetUpdateLocations', 'IncludeMicrosoftUpdate', 'BypassWsus')) {
            if ($PSBoundParameters.ContainsKey($flagName) -and [bool]$PSBoundParameters[$flagName]) {
                "-$flagName"
            }
        }
    )
    $flagsText = if ($activeFlags.Count -gt 0) { $activeFlags -join ' ' } else { '(none)' }
    Write-Log -Message '==================== RUN START ===================='
    Write-Log -Message ("Host={0} | User={1} | OS={2} (Build {3}) | PS={4} | Mode={5}" -f $env:COMPUTERNAME, $currentUser, [Environment]::OSVersion.VersionString, $osBuild, $PSVersionTable.PSVersion, $audit['Mode'])
    Write-Log -Message ("Flags={0} | ModuleRepo={1} | RebootDelay={2}s | LogPath={3}" -f $flagsText, $ModuleRepository, $RebootDelaySeconds, $(if ($PSBoundParameters.ContainsKey('LogPath')) { $LogPath } else { '(none)' }))

    # 1. Pre-flight validation: WSUS policy, update services, and PSWindowsUpdate availability.
    Assert-WsusConfiguration -AllowPublicFallback:$AllowPublicFallback -DisableDualScan:$DisableDualScan -BlockInternetUpdateLocations:$BlockInternetUpdateLocations -IncludeMicrosoftUpdate:$IncludeMicrosoftUpdate -BypassWsus:$BypassWsus
    Assert-UpdateServicesReady

    $minModuleVersion = [version]'2.0.0.0'
    Import-PSWindowsUpdateModule -MinimumVersion $minModuleVersion -Repository $ModuleRepository

    # Confirm module loaded (it may remain unloaded if -WhatIf/-Confirm skipped auto-install).
    $loadedModule = @(
        Get-Module -Name 'PSWindowsUpdate' |
            Where-Object { $null -ne $_ -and $_.Version -ge $minModuleVersion }
    )
    if ($loadedModule.Count -eq 0) {
        Write-Log -Level 'WARN' -Message 'PSWindowsUpdate is not loaded (auto-install skipped). Exiting without scanning.'
        if (-not $WhatIfPreference) {
            $exitCode = $Script:ExitCodes.ModuleImportError
        }
    } else {
        # Register Microsoft Update service if -IncludeMicrosoftUpdate was requested.
        $useMicrosoftUpdate = $false
        if ($IncludeMicrosoftUpdate) {
            Register-MicrosoftUpdateService
            $useMicrosoftUpdate = Test-MicrosoftUpdateServiceRegistered
            if (-not $useMicrosoftUpdate) {
                Write-Log -Level 'WARN' -Message 'Microsoft Update service is not registered (registration skipped); scanning default update service only.'
            }
        }

        # Select explicit WUA Service target when bypassing WSUS or opting into Microsoft Update.
        $targetSourceParams = @{}
        if ($useMicrosoftUpdate) {
            $targetSourceParams['MicrosoftUpdate'] = $true
            $audit['UpdateSource'] = 'MicrosoftUpdate (Public)'
        } elseif ($BypassWsus) {
            $targetSourceParams['WindowsUpdate'] = $true
            $audit['UpdateSource'] = 'WindowsUpdate (Public)'
        } else {
            $wuServerActive = Get-RegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -Name 'WUServer'
            $useWuActive = Get-RegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -Name 'UseWUServer'
            $audit['UpdateSource'] = if ($useWuActive -eq 1 -and -not [string]::IsNullOrWhiteSpace([string]$wuServerActive)) { "WSUS ($wuServerActive)" } else { 'DefaultUpdateSource (PublicFallback)' }
        }
        Write-Log -Message ("Effective update source: {0}" -f $audit['UpdateSource'])

        # Surface remote COM elevation risk early when invoked directly inside WinRM ServerRemoteHost.
        if (-not $VerifyOnly -and $Host.Name -eq 'ServerRemoteHost') {
            Write-Log -Level 'WARN' -Message 'Running inside a remote WinRM session; Windows Update Agent COM may deny Install-WindowsUpdate (0x80070005) unless executed via a local task.'
        }

        # 2. Post-reboot verification mode: fail with distinct codes for pending updates, pending reboot, or both.
        if ($VerifyOnly) {
            Show-UpdateAuditReport

            Write-Log -Message 'Checking update source for any remaining pending updates...'
            $scanParams = $targetSourceParams.Clone()
            $scanParams['ErrorAction'] = 'Stop'
            try {
                $remaining = @(Invoke-WithoutWhatIf { Get-WindowsUpdate @scanParams } | Where-Object { $null -ne $_ })
            } catch {
                Stop-WithExitCode -Message "Failed to scan update source during verification: $($_.Exception.Message)" -ExitCode $Script:ExitCodes.UpdateScanError
            }
            $audit['PendingCount'] = $remaining.Count
            $rebootState = Test-PendingReboot
            $audit['RebootRequired'] = [string]$rebootState.IsPending

            if ($remaining.Count -gt 0) {
                Write-Log -Level 'ERROR' -Message "Verification failed: $($remaining.Count) pending update(s) remain."
                Format-TableText -InputObject $remaining -Property @('ComputerName', 'Status', 'KB', 'Size', 'Title')
            }
            if ($rebootState.IsPending) {
                Write-Log -Level 'ERROR' -Message "Verification failed: pending reboot detected ($($rebootState.Reasons -join ', '))."
            }

            if ($remaining.Count -gt 0 -and $rebootState.IsPending) {
                $exitCode = $Script:ExitCodes.VerifyPendingUpdatesAndReboot
            } elseif ($remaining.Count -gt 0) {
                $exitCode = $Script:ExitCodes.VerifyPendingUpdates
            } elseif ($rebootState.IsPending) {
                $exitCode = $Script:ExitCodes.VerifyPendingReboot
            } else {
                Write-Log -Message 'Verification passed: zero pending updates and no pending reboot.'
            }
        } else {
            # 3. Scan and install approved updates (or preview read-only when -WhatIf/declined).
            if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Scan and install all approved Windows updates')) {
                Write-Log -Message 'WhatIf/Declined: performing read-only scan of pending updates...'
                $previewParams = $targetSourceParams.Clone()
                $previewParams['ErrorAction'] = 'Stop'
                try {
                    $preview = @(Invoke-WithoutWhatIf { Get-WindowsUpdate @previewParams } | Where-Object { $null -ne $_ })
                } catch {
                    Stop-WithExitCode -Message "Failed to scan update source during preview: $($_.Exception.Message)" -ExitCode $Script:ExitCodes.UpdateScanError
                }
                $audit['PendingCount'] = $preview.Count
                if ($preview.Count -eq 0) {
                    Write-Log -Message 'No pending updates found.'
                } else {
                    Write-Log -Message "Preview found $($preview.Count) pending update(s):"
                    Format-TableText -InputObject $preview -Property @('ComputerName', 'Status', 'KB', 'Size', 'Title')
                }
                $rebootPreview = Test-PendingReboot
                $audit['RebootRequired'] = [string]$rebootPreview.IsPending
                Write-Log -Message "RebootRequired: $($rebootPreview.IsPending)"
            } else {
                Write-Log -Message 'Scanning and installing approved updates...'
                # Collect non-terminating per-KB errors rather than aborting mid-batch before reporting.
                $installErrors = @()
                $installParams = $targetSourceParams.Clone()
                $installParams['AcceptAll'] = $true
                $installParams['IgnoreReboot'] = $true
                $installParams['ErrorAction'] = 'Continue'
                $installParams['ErrorVariable'] = 'installErrors'
                try {
                    $installResults = @(
                        Install-WindowsUpdate @installParams |
                            Where-Object { $null -ne $_ }
                    )
                } catch {
                    Stop-WithExitCode -Message "Install-WindowsUpdate terminated with error: $($_.Exception.Message)" -ExitCode $Script:ExitCodes.UpdateInstallError
                }
                $failedUpdates = @()

                if ($installResults.Count -eq 0) {
                    Write-Log -Message 'No pending updates found.'
                } else {
                    Format-TableText -InputObject $installResults -Property @('ComputerName', 'Result', 'Status', 'KB', 'Size', 'Title')
                    $installedUpdates = @(
                        $installResults | Where-Object {
                            $_.PSObject.Properties['Result'] -and $_.Result -eq 'Installed'
                        }
                    )
                    # Identify failures from either Result='Failed' or non-zero HResult.
                    $failedUpdates = @(
                        $installResults | Where-Object {
                            $hr = if ($_.PSObject.Properties['HResult']) { $_.HResult -as [int64] } else { $null }
                            ($_.PSObject.Properties['Result'] -and $_.Result -eq 'Failed') -or
                            ($null -ne $hr -and $hr -ne 0)
                        }
                    )
                    $otherCount = $installResults.Count - $installedUpdates.Count - $failedUpdates.Count
                    $audit['InstalledCount'] = $installedUpdates.Count
                    $audit['FailedCount'] = $failedUpdates.Count
                    Write-Log -Message ("Install results breakdown: Total={0}, Installed={1}, Failed={2}, Other={3}" -f $installResults.Count, $installedUpdates.Count, $failedUpdates.Count, $otherCount)

                    if ($failedUpdates.Count -gt 0) {
                        $failedDetails = @(
                            foreach ($item in $failedUpdates) {
                                $kbVal = if ($item.PSObject.Properties['KB']) { $item.KB } else { 'N/A' }
                                $resVal = if ($item.PSObject.Properties['Result']) { $item.Result } else { 'Unknown' }
                                $statVal = if ($item.PSObject.Properties['Status']) { $item.Status } else { 'N/A' }
                                $hrHex = if ($item.PSObject.Properties['HResult']) { Format-HResultHex -HResult $item.HResult } else { 'N/A' }
                                $titleVal = if ($item.PSObject.Properties['Title']) { $item.Title } else { 'N/A' }
                                [pscustomobject]@{
                                    KB         = $kbVal
                                    Result     = $resVal
                                    HResultHex = $hrHex
                                    Status     = $statVal
                                    Title      = $titleVal
                                }
                            }
                        )
                        Write-Log -Level 'ERROR' -Message 'Failed update details:'
                        Format-TableText -InputObject $failedDetails -Property @('KB', 'Result', 'HResultHex', 'Status', 'Title')
                    }
                }

                $audit['InstallErrors'] = $installErrors.Count
                foreach ($err in $installErrors) {
                    $errId = if ($null -ne $err -and $err.PSObject.Properties['FullyQualifiedErrorId']) { $err.FullyQualifiedErrorId } else { 'UnknownErrorId' }
                    $errMsg = if ($null -ne $err -and $null -ne $err.Exception) { $err.Exception.Message } else { [string]$err }
                    Write-Log -Level 'ERROR' -Message "Install-WindowsUpdate error [$errId]: $errMsg"
                }

                # 4. Report installed hotfixes, WUA history, and pending reboot state.
                Show-UpdateAuditReport

                $rebootState = Test-PendingReboot
                $audit['RebootRequired'] = [string]$rebootState.IsPending
                $reasonSuffix = if ($rebootState.Reasons.Count -gt 0) { " ($($rebootState.Reasons -join ', '))" } else { '' }
                Write-Log -Message "RebootRequired: $($rebootState.IsPending)$reasonSuffix"
                if ($rebootState.HasPendingFileRename) {
                    Write-Log -Message 'Note: PendingFileRenameOperations entries exist (informational only).'
                }

                # Abort reboot and map granular exit code if any update failed or threw an install error.
                if ($failedUpdates.Count -gt 0) {
                    Write-Log -Level 'ERROR' -Message "$($failedUpdates.Count) failed update(s) and $($installErrors.Count) install error(s) detected. Skipping auto-reboot."
                    $exitCode = $Script:ExitCodes.UpdateInstallFailed
                } elseif ($installErrors.Count -gt 0) {
                    Write-Log -Level 'ERROR' -Message "$($installErrors.Count) Install-WindowsUpdate error(s) detected. Skipping auto-reboot."
                    $exitCode = $Script:ExitCodes.UpdateInstallError
                } elseif ($rebootState.IsPending -and $AutoReboot) {
                    if ($installResults.Count -eq 0) {
                        Write-Log -Level 'WARN' -Message "No updates were installed in this run, but a prior pending reboot was detected$reasonSuffix."
                    }
                    # Use delayed shutdown.exe (/d p:2:17 = Planned OS Hotfix) so script can flush and exit cleanly.
                    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Schedule system reboot in $RebootDelaySeconds seconds")) {
                        Write-Log -Message "Reboot required and -AutoReboot specified. Scheduling restart in $RebootDelaySeconds seconds..."
                        & shutdown.exe /r /t $RebootDelaySeconds /d p:2:17 /c 'Scheduled reboot after Windows Update installation.'
                        # Exit code 1190 indicates a reboot is already queued; warn rather than failing the run.
                        if ($LASTEXITCODE -eq 1190) {
                            Write-Log -Level 'WARN' -Message 'A system restart is already scheduled (shutdown.exe exit code 1190).'
                            $audit['RebootScheduled'] = $true
                        } elseif ($LASTEXITCODE -ne 0) {
                            Stop-WithExitCode -Message "shutdown.exe failed with exit code $LASTEXITCODE." -ExitCode $Script:ExitCodes.RebootScheduleError
                        } else {
                            $audit['RebootScheduled'] = $true
                        }
                    }
                }
            }
        }
    }
} catch {
    $ex = $_.Exception
    if ($null -ne $ex -and $null -ne $ex.Data -and $ex.Data.Contains('ExitCode')) {
        $exitCode = [int]$ex.Data['ExitCode']
    } else {
        $exitCode = $Script:ExitCodes.UnhandledError
    }
    $audit['FatalError'] = if ($null -ne $ex) { $ex.Message } else { [string]$_ }
    Write-Log -Level 'ERROR' -Message ("[{0} / ExitCode={1}] {2}" -f (Get-ExitCodeName -ExitCode $exitCode), $exitCode, $audit['FatalError'])
} finally {
    $stopwatch.Stop()
    $audit['ExitCodeName'] = Get-ExitCodeName -ExitCode $exitCode
    $audit['Outcome'] = if ($exitCode -ne 0) { 'FAILED' } elseif ($WhatIfPreference) { 'WHATIF-PREVIEW' } else { 'PASSED' }

    if ($exitCode -ne 0 -or $audit['FailedCount'] -gt 0 -or $audit['InstallErrors'] -gt 0) {
        Write-RemediationGuidance -FailedUpdates $failedUpdates -InstallErrors $installErrors -FatalError $audit['FatalError'] -RebootRequired $audit['RebootRequired'] -VerifyOnly:$VerifyOnly -PendingCount $audit['PendingCount']
    }
    Write-AuditSummary -Audit $audit -Duration $stopwatch.Elapsed -ExitCode $exitCode

    # Always close active transcript before propagating final exit code.
    if ($transcriptStarted) {
        try {
            Stop-Transcript | Out-Null
        } catch {
            Write-Warning "Failed to stop transcript: $($_.Exception.Message)"
        }
    }
}

exit $exitCode
