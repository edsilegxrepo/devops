# crypto_mount.ps1
# v3.6.0xg  2026/12/09  XDG / MIS Center
# Generic, config-driven VeraCrypt mount/dismount launcher with --detect, --validate, and --status.
# Loads machine-specific configuration from conf\crypto_mount_<COMPUTERNAME>.json
# (or a path passed via --config).
#
# Objectives:
#   Provide a portable, host-agnostic VeraCrypt orchestrator for Windows 10/11 and
#   Windows Server 2016+ that eliminates fragile \Device\HarddiskX\PartitionY indices
#   in favor of persistent Volume IDs (ID:...), separates code from machine config,
#   and automates onboarding new machines via --detect.
#
# Core Components:
#   1. CLI Dispatcher      : Parses long flags and enforces mode exclusivity.
#   2. Config / Helpers    : Strict JSON access, path/keyfile resolution, VeraStatus
#                            wrapper, Mount/Dismount, clipboard clear, and w32time sync.
#   3. Discovery (--detect): Probes VeraStatus.exe, Storage cmdlets, and Pageant
#                            to generate conf\crypto_mount_<HOST>.json.
#   4. Validation & Status : Build-ValidatedPlan (strict upfront checks before any
#                            mount), Invoke-ValidateReport, and Invoke-StatusReport.
#   5. Execution Engine    : Reverse-order --umount, or --mount sequence (preload ->
#                            keyVolume -> clipboard/keyfile -> volumes -> Pageant ->
#                            optional built-in --timesync -> guaranteed clipboard clear).
#
# Data Flow:
#   conf\crypto_mount_<COMPUTERNAME>.json -> Build-ValidatedPlan -> Execution Engine
#   (or live VeraStatus.exe + Get-Disk/Get-Partition -> Invoke-DetectConfig -> JSON)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# =============================================================================
# SECTION 1: CLI Argument Parsing & Mode Validation
# =============================================================================

$Mount      = $false
$Umount     = $false
$TimeSync   = $false
$Detect     = $false
$Validate   = $false
$Status     = $false
$Force      = $false
$Help       = $false
$ConfigPath = $null
$KeyRelPath = $null

for ($i = 0; $i -lt $args.Count; $i++) {
    $arg = [string]$args[$i]
    switch ($arg.ToLowerInvariant()) {
        { $_ -in '--mount', '-mount' }       { $Mount = $true }
        { $_ -in '--umount', '-umount' }     { $Umount = $true }
        { $_ -in '--timesync', '-timesync' } { $TimeSync = $true }
        { $_ -in '--detect', '-detect' }     { $Detect = $true }
        { $_ -in '--validate', '-validate' } { $Validate = $true }
        { $_ -in '--status', '-status' }     { $Status = $true }
        { $_ -in '--force', '-force' }       { $Force = $true }
        { $_ -in '--config', '-config' } {
            if ($i + 1 -ge $args.Count) {
                Write-Host "[ERROR] Missing path after $arg." -ForegroundColor Red
                exit 1
            }
            $i++
            $ConfigPath = [string]$args[$i]
        }
        { $_ -in '--key-rel-path', '-key-rel-path' } {
            if ($i + 1 -ge $args.Count) {
                Write-Host "[ERROR] Missing relative path after $arg." -ForegroundColor Red
                exit 1
            }
            $i++
            $rawRel = ([string]$args[$i]).Trim()
            if ([string]::IsNullOrWhiteSpace($rawRel)) {
                Write-Host "[ERROR] Relative key path after $arg cannot be empty." -ForegroundColor Red
                exit 1
            }
            if ([System.IO.Path]::IsPathRooted($rawRel) -or ($rawRel -match '(^|[\\/])\.\.([\\/]|$)')) {
                Write-Host "[ERROR] $arg must be a safe relative path within the key volume (e.g. secure\crypto_keypass.txt), got `"$rawRel`"." -ForegroundColor Red
                exit 1
            }
            $KeyRelPath = $rawRel.Replace('/', '\').TrimStart('\')
        }
        { $_ -in '--help', '-help' } { $Help = $true }
        default {
            Write-Host "[ERROR] Unknown argument: $arg" -ForegroundColor Red
            Write-Host "Usage: crypto_mount.cmd [--mount | --umount | --detect | --validate | --status] [--timesync] [--force] [--key-rel-path <rel>] [--config <path>] [--help]"
            exit 1
        }
    }
}

if ($Help) {
    Write-Host "Usage: crypto_mount.cmd [--mount | --umount | --detect | --validate | --status] [--timesync] [--force] [--key-rel-path <rel>] [--config <path>] [--help]"
    Write-Host "  --mount                Mount configured VeraCrypt volumes (default)"
    Write-Host "  --umount               Dismount configured VeraCrypt volumes (reverse order)"
    Write-Host "  --detect               Generate JSON config from currently mounted VeraCrypt volumes"
    Write-Host "  --validate             Validate JSON config and binary/container paths without mounting"
    Write-Host "  --status               Show mount status for all configured volumes"
    Write-Host "  --force                With --detect, overwrite existing config (creates .bak backup)"
    Write-Host "  --key-rel-path <rel>   With --detect, relative path identifying keyVolume (default: replicate\secure\crypto_keypass.txt or secure\crypto_keypass.txt)"
    Write-Host "  --timesync             Start w32time and force NTP clock resync after mounting"
    Write-Host "  --config <path>        Use/write a specific JSON config file (default: conf\crypto_mount_<COMPUTERNAME>.json)"
    Write-Host "  --help                 Show this help message"
    exit 0
}

$modeCount = ([int]$Mount) + ([int]$Umount) + ([int]$Detect) + ([int]$Validate) + ([int]$Status)
if ($modeCount -gt 1) {
    Write-Host "[ERROR] Specify at most one mode: --mount, --umount, --detect, --validate, or --status." -ForegroundColor Red
    exit 1
}

if ($TimeSync -and ($Umount -or $Detect -or $Validate -or $Status)) {
    Write-Host "[ERROR] --timesync can only be used with --mount." -ForegroundColor Red
    exit 1
}

if ($null -ne $KeyRelPath -and (-not $Detect)) {
    Write-Host "[ERROR] --key-rel-path can only be used with --detect." -ForegroundColor Red
    exit 1
}

# =============================================================================
# SECTION 2: Configuration, Path, Keyfile, Volume & System Helpers
# =============================================================================

# Safely reads an optional property from a ConvertFrom-Json PSCustomObject under StrictMode.
function Get-JsonProp {
    param(
        $Object,
        [Parameter(Mandatory = $true)][string]$Name,
        $Default = $null
    )
    if ($null -eq $Object) {
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop -and $null -ne $prop.Value) {
        return $prop.Value
    }
    return $Default
}

# Validates and normalizes a Windows drive letter ('e:' or 'E' -> 'E').
function Normalize-DriveLetter {
    param(
        [string]$DriveLetter,
        [string]$Context = 'volume'
    )
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) {
        throw "Missing drive letter for $Context."
    }
    $clean = $DriveLetter.Trim().TrimEnd(':').ToUpperInvariant()
    if ($clean -notmatch '^[A-Z]$') {
        throw "Invalid drive letter `"$DriveLetter`" for $Context (expected single letter A-Z)."
    }
    return $clean
}

# Validates VeraCrypt /mountoption values; empty string means fixed/default mount.
function Test-ValidMountMode {
    param(
        [string]$MountMode,
        [string]$Context = 'veracrypt'
    )
    $validModes = @('', 'rm', 'removable', 'ro', 'readonly', 'ts', 'timestamp')
    if ($MountMode.Trim().ToLowerInvariant() -notin $validModes) {
        throw "Invalid mountMode `"$MountMode`" for $Context (allowed: rm, removable, ro, readonly, ts, timestamp, or empty)."
    }
    return $MountMode.Trim()
}

# Resolves either an absolute property (*Path) or relative property (*RelPath) against BaseDir.
function Resolve-ConfigPath {
    param(
        [string]$BaseDir,
        $Object,
        [string]$AbsProp,
        [string]$RelProp,
        [string]$DefaultRel = ''
    )
    $abs = Get-JsonProp -Object $Object -Name $AbsProp
    if (-not [string]::IsNullOrWhiteSpace([string]$abs)) {
        return [string]$abs
    }
    $rel = Get-JsonProp -Object $Object -Name $RelProp
    if (-not [string]::IsNullOrWhiteSpace([string]$rel)) {
        $relStr = [string]$rel
        if ([System.IO.Path]::IsPathRooted($relStr)) {
            throw "Property '$RelProp' must be a relative path, got `"$relStr`"."
        }
        return ([System.IO.Path]::Combine($BaseDir, $relStr))
    }
    if (-not [string]::IsNullOrWhiteSpace($DefaultRel)) {
        return ([System.IO.Path]::Combine($BaseDir, $DefaultRel))
    }
    return $null
}

# Resolves VeraCrypt binary keyfiles (array, single abs/rel path, explicit empty opt-out, or inherited default).
function Resolve-KeyfileList {
    param(
        [string]$BaseDir,
        $Object,
        [string]$AbsProp = 'veraKeyfilePath',
        [string]$RelProp = 'veraKeyfileRelPath',
        [string]$ArrayProp = 'veraKeyfiles',
        [string[]]$DefaultKeyfiles = @()
    )
    if ($null -eq $Object) {
        return @($DefaultKeyfiles)
    }

    $arrProp = $Object.PSObject.Properties[$ArrayProp]
    if ($null -ne $arrProp -and $null -ne $arrProp.Value) {
        $list = @()
        foreach ($item in @($arrProp.Value)) {
            $s = [string]$item
            if ([string]::IsNullOrWhiteSpace($s)) { continue }
            if ([System.IO.Path]::IsPathRooted($s)) {
                $list += $s
            } else {
                $list += ([System.IO.Path]::Combine($BaseDir, $s))
            }
        }
        return @($list)
    }

    $hasAbs = ($null -ne $Object.PSObject.Properties[$AbsProp])
    $hasRel = ($null -ne $Object.PSObject.Properties[$RelProp])
    if ($hasAbs -or $hasRel) {
        $resolved = Resolve-ConfigPath -BaseDir $BaseDir -Object $Object -AbsProp $AbsProp -RelProp $RelProp
        if ([string]::IsNullOrWhiteSpace([string]$resolved)) {
            return @()
        }
        return @([string]$resolved)
    }

    return @($DefaultKeyfiles)
}

# Runs VeraStatus.exe with ErrorActionPreference=Continue so stderr lines under 2>&1
# do not throw terminating NativeCommandError exceptions in PowerShell 5.1.
function Invoke-VeraStatus {
    param(
        [Parameter(Mandatory = $true)][string]$VeraStatusExe,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = & $VeraStatusExe @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    return @{
        ExitCode = $code
        Lines    = @($lines)
    }
}

# Returns $true if DriveLetter is an active mounted VeraCrypt volume.
function Test-VolumeMounted {
    param(
        [string]$DriveLetter,
        [string]$VeraStatusExe
    )

    if ([string]::IsNullOrWhiteSpace($DriveLetter)) {
        return $false
    }
    if ($VeraStatusExe -and (Test-Path -LiteralPath $VeraStatusExe -PathType Leaf)) {
        $res = Invoke-VeraStatus -VeraStatusExe $VeraStatusExe -Arguments @("$($DriveLetter):")
        return ($res.ExitCode -eq 0)
    }
    return (Test-Path -LiteralPath "$($DriveLetter):\")
}

# Idempotently mounts a single VeraCrypt volume (by ID:..., device path, or container file).
function Mount-VeraVolume {
    param(
        [int]$Step,
        [string]$DriveLetter,
        [string]$Target,
        [string]$Description,
        [string]$VeraCryptExe,
        [string]$VeraStatusExe,
        [int]$Pim,
        [string]$Hash,
        [string]$MountMode,
        [string[]]$Keyfiles = @(),
        [bool]$TryEmptyPassword = $false,
        [int]$PostMountDelaySeconds = 1
    )

    if ([string]::IsNullOrWhiteSpace($DriveLetter) -or [string]::IsNullOrWhiteSpace($Target)) {
        Write-Host "[ERROR] [$Step]- Missing drive letter or target for `"$Description`"." -ForegroundColor Red
        return $false
    }
    if (Test-VolumeMounted -DriveLetter $DriveLetter -VeraStatusExe $VeraStatusExe) {
        Write-Host "[$Step]- $Description [$($DriveLetter):] already mounted, skipping."
        return $true
    }

    foreach ($kf in $Keyfiles) {
        if (-not (Test-Path -LiteralPath $kf -PathType Leaf)) {
            Write-Host "[ERROR] [$Step]- Keyfile not found for $Description [$($DriveLetter):]: `"$kf`"." -ForegroundColor Red
            return $false
        }
        if ((Get-Item -LiteralPath $kf).Length -eq 0) {
            Write-Host "[ERROR] [$Step]- Keyfile for $Description [$($DriveLetter):] is empty: `"$kf`"." -ForegroundColor Red
            return $false
        }
    }

    Write-Host "[$Step]- Mounting $Description [$($DriveLetter):]..."
    $vcArgs = @('/quit', 'background', '/letter', $DriveLetter)
    if ($Pim -gt 0) {
        $vcArgs += @('/pim', $Pim)
    }
    if (-not [string]::IsNullOrWhiteSpace($Hash)) {
        $vcArgs += @('/hash', $Hash)
    }
    if (-not [string]::IsNullOrWhiteSpace($MountMode)) {
        $vcArgs += @('/mountoption', $MountMode)
    }
    foreach ($kf in $Keyfiles) {
        $vcArgs += @('/keyfile', "`"$kf`"")
    }
    if ($TryEmptyPassword) {
        $vcArgs += '/tryemptypass'
    }
    $vcArgs += @('/volume', "`"$Target`"")

    $proc = Start-Process -FilePath $VeraCryptExe -ArgumentList $vcArgs -Wait -PassThru
    if ($proc.ExitCode -ne 0) {
        Write-Host "[ERROR] [$Step]- Failed to mount $Description [$($DriveLetter):] (VeraCrypt exit code: $($proc.ExitCode))." -ForegroundColor Red
        return $false
    }

    if ($PostMountDelaySeconds -gt 0) {
        Start-Sleep -Seconds $PostMountDelaySeconds
    }
    return $true
}

# Idempotently dismounts a mounted VeraCrypt volume by drive letter (silent, never forced).
function Dismount-VeraVolume {
    param(
        [string]$DriveLetter,
        [string]$VeraCryptExe,
        [string]$VeraStatusExe
    )

    if ([string]::IsNullOrWhiteSpace($DriveLetter)) {
        return $true
    }
    if (-not (Test-VolumeMounted -DriveLetter $DriveLetter -VeraStatusExe $VeraStatusExe)) {
        return $true
    }

    Write-Host "Dismounting $($DriveLetter):..."
    $proc = Start-Process -FilePath $VeraCryptExe -ArgumentList @('/quit', 'background', '/silent', '/unmount', $DriveLetter) -Wait -PassThru
    if ($proc.ExitCode -ne 0) {
        Write-Host "[WARN] Failed to dismount $($DriveLetter): (VeraCrypt exit code: $($proc.ExitCode))." -ForegroundColor Yellow
        Write-Host "       Possible cause: open files, active processes, or an Explorer/terminal window using $($DriveLetter): (left mounted safely)." -ForegroundColor Yellow
        return $false
    }
    return $true
}

# Overwrites current clipboard slot via echo . | clip (works cleanly in both STA and MTA threads).
function Clear-SystemClipboard {
    $null = Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -ArgumentList '/c', "echo . | `"$env:SystemRoot\System32\clip.exe`"" -NoNewWindow -Wait -PassThru
}

# Ensures the Windows Time service (w32time) is running and forces an NTP resync
# (replaces external timesync.cmd). Runs directly if already Administrator, otherwise
# spawns a hidden UAC-elevated PowerShell process via -EncodedCommand.
function Invoke-TimeSync {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $isAdmin   = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    if ($isAdmin) {
        Start-Service -Name 'w32time' -ErrorAction SilentlyContinue
        & (Join-Path $env:SystemRoot 'System32\w32tm.exe') /resync /force
        return ($LASTEXITCODE -eq 0)
    }

    $psSelf = (Get-Process -Id $PID).Path
    if ([string]::IsNullOrWhiteSpace($psSelf)) {
        $psSelf = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    }

    $syncCmd = "try { Start-Service -Name 'w32time' -ErrorAction SilentlyContinue } catch {}; & (Join-Path `$env:SystemRoot 'System32\w32tm.exe') /resync /force; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($syncCmd))

    $proc = Start-Process -FilePath $psSelf -ArgumentList '-NoProfile', '-EncodedCommand', $encoded -Verb RunAs -Wait -PassThru -WindowStyle Hidden
    return ($proc.ExitCode -eq 0)
}

# =============================================================================
# SECTION 3: Portable Binary Discovery & Config Generation (--detect)
# =============================================================================

# Locates an executable via running process, explicit candidate paths, or PATH.
function Find-Executable {
    param(
        [Parameter(Mandatory = $true)][string]$ExeName,
        [string[]]$CandidatePaths = @(),
        [string]$ProcessName = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($ProcessName)) {
        $proc = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($proc -and $proc.Path -and (Test-Path -LiteralPath $proc.Path -PathType Leaf)) {
            return $proc.Path
        }
    }
    foreach ($candidate in $CandidatePaths) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return $candidate
        }
    }
    $cmd = Get-Command $ExeName -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) {
        return $cmd.Source
    }
    return ''
}

# Builds ordered search paths for VeraCrypt/VeraStatus (portable drive first, then Program Files).
function Get-VeraCryptSearchPaths {
    param(
        [string]$HostRoot,
        [string]$ExeName
    )
    $paths = @(Join-Path $HostRoot "veracrypt\$ExeName")
    if ($env:ProgramFiles) {
        $paths += (Join-Path $env:ProgramFiles "VeraCrypt\$ExeName")
    }
    $pf86 = ${env:ProgramFiles(x86)}
    if ($pf86) {
        $paths += (Join-Path $pf86 "VeraCrypt\$ExeName")
    }
    return $paths
}

# Determines the portable root directory (parent of script folder when hosting veracrypt\, else drive root).
function Get-HostRoot {
    param([string]$ExeRelHint = 'veracrypt\VeraCrypt.exe')

    $parentDir = Split-Path -Parent $PSScriptRoot
    $driveRoot = "$((Split-Path -Qualifier $PSScriptRoot))\"
    if ($parentDir -and (Test-Path -LiteralPath (Join-Path $parentDir $ExeRelHint) -PathType Leaf)) {
        return $parentDir
    }
    return $driveRoot
}

# Maps VeraStatus PKCS-5 PRF names to VeraCrypt CLI /hash switch values.
function Convert-PrfToVeraHash {
    param([string]$Prf)
    switch ($Prf.Trim().ToUpperInvariant()) {
        'HMAC-SHA-512'     { return 'sha512' }
        'HMAC-SHA-256'     { return 'sha256' }
        'HMAC-WHIRLPOOL'   { return 'whirlpool' }
        'HMAC-BLAKE2S-256' { return 'blake2s' }
        'HMAC-STREEBOG'    { return 'streebog' }
        default            { return '' }
    }
}

# Parses mounted VeraCrypt drive letters from `VeraStatus.exe /list`.
function Get-VeraStatusList {
    param([string]$VeraStatusExe)

    $res = Invoke-VeraStatus -VeraStatusExe $VeraStatusExe -Arguments @('/list')
    if ($res.ExitCode -ne 0) {
        throw "VeraStatus.exe /list failed with exit code $($res.ExitCode)."
    }
    $text = ($res.Lines | Out-String)
    if ($text -match 'Mounted volumes:\s*(.+)') {
        $letters = @()
        foreach ($token in ($Matches[1] -split ',')) {
            $t = $token.Trim().TrimEnd(':').ToUpperInvariant()
            if ($t -match '^[A-Z]$') {
                $letters += $t
            }
        }
        return $letters
    }
    return @()
}

# Parses key/value fields for a mounted drive from `VeraStatus.exe <DRV>:`.
function Get-VeraStatusDetail {
    param(
        [string]$VeraStatusExe,
        [string]$DriveLetter
    )

    $res = Invoke-VeraStatus -VeraStatusExe $VeraStatusExe -Arguments @("$($DriveLetter):")
    if ($res.ExitCode -ne 0) {
        throw "VeraStatus.exe $($DriveLetter): failed with exit code $($res.ExitCode)."
    }

    $info = @{}
    foreach ($line in $res.Lines) {
        $s = [string]$line
        if ($s -match '^\s*([^:]+?):\s*(.*)$') {
            $info[$Matches[1].Trim()] = $Matches[2].Trim()
        }
    }
    return $info
}

# Orders detected volumes so any volume hosting a nested file container mounts first.
function Sort-VolumesTopologically {
    param([array]$Entries)

    $remaining = @($Entries)
    $ordered   = @()
    while ($remaining.Count -gt 0) {
        $remainingLetters = @($remaining | ForEach-Object { $_.Letter })
        $ready = @($remaining | Where-Object {
            [string]::IsNullOrWhiteSpace($_.FilePath) -or ($_.HostLetter -notin $remainingLetters)
        })
        if ($ready.Count -eq 0) {
            # Cycle fallback: append remaining items in original order
            $ordered += $remaining
            break
        }
        $readyLetters = @($ready | ForEach-Object { $_.Letter })
        $ordered   += $ready
        $remaining  = @($remaining | Where-Object { $_.Letter -notin $readyLetters })
    }
    return $ordered
}

# Inspects live mounted VeraCrypt volumes and disk metadata to emit a host JSON config.
function Invoke-DetectConfig {
    param(
        [string]$OutputPath,
        [switch]$ForceOverwrite,
        [string]$CustomKeyRelPath = ''
    )

    $hostRoot      = Get-HostRoot
    $veraCryptExe  = Find-Executable -ExeName 'VeraCrypt.exe' -CandidatePaths (Get-VeraCryptSearchPaths -HostRoot $hostRoot -ExeName 'VeraCrypt.exe') -ProcessName 'VeraCrypt'
    $veraStatusExe = Find-Executable -ExeName 'VeraStatus.exe' -CandidatePaths (Get-VeraCryptSearchPaths -HostRoot $hostRoot -ExeName 'VeraStatus.exe')

    if (-not $veraStatusExe) {
        Write-Host "[ERROR] VeraStatus.exe was not found automatically (checked `"$hostRoot\veracrypt`", Program Files, and PATH)." -ForegroundColor Red
        Write-Host "        Ensure VeraStatus.exe is available, or create `"$OutputPath`" manually with `"veracrypt.statusPath`" set." -ForegroundColor Yellow
        return 1
    }
    if (-not $veraCryptExe) {
        Write-Host "[WARN] VeraCrypt.exe was not found automatically; populate `"veracrypt.exePath`" (or `"veracrypt.exeRelPath`") manually in `"$OutputPath`"." -ForegroundColor Yellow
    }

    if (Test-Path -LiteralPath $OutputPath -PathType Container) {
        Write-Host "[ERROR] Output path is a directory: `"$OutputPath`"." -ForegroundColor Red
        return 1
    }
    if ((Test-Path -LiteralPath $OutputPath -PathType Leaf) -and (-not $ForceOverwrite)) {
        Write-Host "[ERROR] Config file already exists: `"$OutputPath`". Re-run with --force to overwrite." -ForegroundColor Red
        return 1
    }

    $keyFileRelCandidates = if (-not [string]::IsNullOrWhiteSpace($CustomKeyRelPath)) {
        @($CustomKeyRelPath)
    } else {
        @('replicate\secure\crypto_keypass.txt', 'secure\crypto_keypass.txt')
    }

    $mountedLetters = @(Get-VeraStatusList -VeraStatusExe $veraStatusExe)
    if ($mountedLetters.Count -eq 0) {
        Write-Host "[ERROR] No mounted VeraCrypt volumes detected. Mount your volumes first, then run --detect." -ForegroundColor Red
        return 1
    }

    $driveMap = @{}
    foreach ($di in [System.IO.DriveInfo]::GetDrives()) {
        $ltr = $di.Name.Substring(0, 1).ToUpperInvariant()
        $driveMap[$ltr] = $di
    }

    $rawEntries = @()
    $pims       = @()
    $hashes     = @()
    $modes      = @()

    foreach ($ltr in $mountedLetters) {
        $st      = Get-VeraStatusDetail -VeraStatusExe $veraStatusExe -DriveLetter $ltr
        $backing = [string]$st['Volume']
        $volId   = [string]$st['Volume ID']
        $prf     = [string]$st['PKCS-5 PRF']
        $hash    = Convert-PrfToVeraHash -Prf $prf
        $pimVal  = 0
        if ([string]$st['Custom PIM used'] -eq 'Yes' -and $st['Custom PIM value'] -match '^\d+$') {
            $pimVal = [int]$st['Custom PIM value']
        }
        $rmMode = if ([string]$st['Removable Media'] -eq 'Yes') { 'removable' } else { '' }

        if ($pimVal -gt 0) { $pims += $pimVal }
        if ($hash) { $hashes += $hash }
        $modes += $rmMode

        $di     = $driveMap[$ltr]
        $label  = if ($di -and $di.IsReady) { $di.VolumeLabel } else { '' }
        $sizeGB = if ($di -and $di.IsReady) { [math]::Round($di.TotalSize / 1GB, 2) } else { $null }

        $entry = [ordered]@{
            Letter     = $ltr
            Backing    = $backing
            VolumeId   = $volId
            Pim        = $pimVal
            Hash       = $hash
            MountMode  = $rmMode
            Label      = $label
            SizeGB     = $sizeGB
            IsKeyVol   = $false
            HostLetter     = ''
            FilePath       = ''
            KeyFileRelPath = ''
            Meta           = [ordered]@{}
        }

        if ($backing -match '^\\Device\\Harddisk(\d+)\\Partition(\d+)$') {
            $diskNum = [int]$Matches[1]
            $partNum = [int]$Matches[2]
            $entry.Meta['target'] = if (-not [string]::IsNullOrWhiteSpace($volId)) { "ID:$volId" } else { $backing }
            try {
                $disk = Get-Disk -Number $diskNum -ErrorAction Stop
                $entry.Meta['bus']    = [string]$disk.BusType
                $entry.Meta['model']  = ([string]$disk.FriendlyName).Trim()
                $entry.Meta['serial'] = ([string]$disk.SerialNumber).Trim()
                if ($partNum -eq 0) {
                    $entry.Meta['type'] = "Partition0 (Whole, $($disk.PartitionStyle))"
                    $entry.SizeGB       = [math]::Round($disk.Size / 1GB, 2)
                } else {
                    $partObj            = Get-Partition -DiskNumber $diskNum -PartitionNumber $partNum -ErrorAction Stop
                    $entry.Meta['type'] = "Partition$partNum ($($disk.PartitionStyle) $($partObj.Type), $([math]::Round($disk.Size / 1GB, 2)) GB disk)"
                    $entry.SizeGB       = [math]::Round($partObj.Size / 1GB, 2)
                }
            } catch {
                $entry.Meta['type'] = "Partition$partNum"
            }
        } elseif ($backing -match '^\\\?\?\\(.+)$') {
            $fp               = $Matches[1]
            $entry.FilePath   = $fp
            $entry.HostLetter = (Split-Path -Qualifier $fp).TrimEnd(':').ToUpperInvariant()
            $entry.Meta['type'] = 'File container'
            try {
                $hostDisk = Get-Partition -DriveLetter $entry.HostLetter -ErrorAction Stop | Get-Disk -ErrorAction Stop
                $entry.Meta['bus'] = [string]$hostDisk.BusType
            } catch { }
            foreach ($kfCandidate in $keyFileRelCandidates) {
                $candidateFull = [System.IO.Path]::Combine("$($ltr):\", $kfCandidate)
                if (Test-Path -LiteralPath $candidateFull -PathType Leaf) {
                    $entry.IsKeyVol       = $true
                    $entry.KeyFileRelPath = $kfCandidate
                    break
                }
            }
        } else {
            $entry.Meta['target'] = $backing
        }

        $rawEntries += $entry
    }

    $defaultPim       = if ($pims.Count -gt 0) { [int]($pims | Group-Object | Sort-Object Count -Descending | Select-Object -First 1).Name } else { 0 }
    $defaultHash      = if ($hashes.Count -gt 0) { [string]($hashes | Group-Object | Sort-Object Count -Descending | Select-Object -First 1).Name } else { 'sha512' }
    $defaultMountMode = if ($modes.Count -gt 0) { [string]($modes | Group-Object | Sort-Object Count -Descending | Select-Object -First 1).Name } else { 'removable' }

    $keyEntry    = $rawEntries | Where-Object { $_.IsKeyVol } | Select-Object -First 1
    if ((-not [string]::IsNullOrWhiteSpace($CustomKeyRelPath)) -and (-not $keyEntry)) {
        Write-Host "[ERROR] No mounted VeraCrypt container contains `"$CustomKeyRelPath`" (<Drive>:\$CustomKeyRelPath)." -ForegroundColor Red
        return 1
    }
    $volEntries  = @($rawEntries | Where-Object { -not $_.IsKeyVol })
    $orderedVols = @(Sort-VolumesTopologically -Entries $volEntries)

    $vcSection = [ordered]@{
        pim                = $defaultPim
        hash               = $defaultHash
        mountMode          = $defaultMountMode
        preloadWaitSeconds = 5
    }
    if ($veraCryptExe -and $veraCryptExe.StartsWith($hostRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $vcSection['exeRelPath'] = $veraCryptExe.Substring($hostRoot.Length)
    } elseif ($veraCryptExe) {
        $vcSection['exePath'] = $veraCryptExe
    } else {
        $vcSection['exePath'] = ''
    }
    if ($veraStatusExe.StartsWith($hostRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $vcSection['statusRelPath'] = $veraStatusExe.Substring($hostRoot.Length)
    } else {
        $vcSection['statusPath'] = $veraStatusExe
    }

    $doc = [ordered]@{
        host        = $env:COMPUTERNAME
        description = "$($env:COMPUTERNAME) VeraCrypt volume configuration (auto-detected)"
        veracrypt   = $vcSection
    }

    if ($keyEntry) {
        $keyObj = [ordered]@{
            name              = 'Encrypted Key'
            part              = $keyEntry.Letter
            postMountDelaySec = 1
        }
        if ($keyEntry.FilePath -and $keyEntry.FilePath.StartsWith($hostRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            $keyObj['targetRelPath'] = $keyEntry.FilePath.Substring($hostRoot.Length)
        } elseif ($keyEntry.FilePath) {
            $keyObj['target'] = $keyEntry.FilePath
        } else {
            $keyObj['target'] = $keyEntry.Meta['target']
        }
        $keyObj['keyFileRelPath'] = $keyEntry.KeyFileRelPath
        if ($keyEntry.Pim -ne $defaultPim) { $keyObj['pim'] = $keyEntry.Pim }
        if ($keyEntry.Hash -and ($keyEntry.Hash -ne $defaultHash)) { $keyObj['hash'] = $keyEntry.Hash }
        if ($keyEntry.MountMode -ne $defaultMountMode) { $keyObj['mountMode'] = $keyEntry.MountMode }
        if ($keyEntry.Label) { $keyObj['label'] = $keyEntry.Label }
        if ($keyEntry.Meta['type']) { $keyObj['type'] = $keyEntry.Meta['type'] }
        if ($keyEntry.Meta['bus']) { $keyObj['bus'] = $keyEntry.Meta['bus'] }
        if ($null -ne $keyEntry.SizeGB) { $keyObj['sizeGB'] = $keyEntry.SizeGB }
        if ($keyEntry.VolumeId) { $keyObj['volumeId'] = $keyEntry.VolumeId }

        $hostDriveLetter = (Split-Path -Qualifier ($hostRoot.TrimEnd('\'))).TrimEnd(':').ToUpperInvariant()
        $hostDi          = $driveMap[$hostDriveLetter]
        try {
            $hd = Get-Partition -DriveLetter $hostDriveLetter -ErrorAction Stop | Get-Disk -ErrorAction Stop
            $keyObj['hostDisk'] = [ordered]@{
                part   = $hostDriveLetter
                label  = if ($hostDi -and $hostDi.IsReady) { $hostDi.VolumeLabel } else { '' }
                type   = "NTFS host disk ($($hd.PartitionStyle))"
                bus    = [string]$hd.BusType
                sizeGB = [math]::Round($hd.Size / 1GB, 2)
                model  = ([string]$hd.FriendlyName).Trim()
                serial = ([string]$hd.SerialNumber).Trim()
            }
        } catch { }

        $doc['keyVolume'] = $keyObj
    }

    $ppkFiles = @()
    foreach ($ltr in $mountedLetters) {
        $keyDir = "$($ltr):\secure\keys"
        if (Test-Path -LiteralPath $keyDir -PathType Container) {
            $ppkFiles += @(Get-ChildItem -LiteralPath $keyDir -Filter '*.ppk' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        }
    }

    $volList = @()
    foreach ($v in $orderedVols) {
        $vo = [ordered]@{
            name = if ($v.Label) { $v.Label } else { "Volume $($v.Letter)" }
            part = $v.Letter
        }
        if ($v.FilePath) {
            if ($v.FilePath.StartsWith($hostRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                $vo['targetRelPath'] = $v.FilePath.Substring($hostRoot.Length)
            } else {
                $vo['target'] = $v.FilePath
            }
            $vo['requiresFile'] = $true
        } else {
            $vo['target'] = $v.Meta['target']
        }
        if ($v.Pim -ne $defaultPim) { $vo['pim'] = $v.Pim }
        if ($v.Hash -and ($v.Hash -ne $defaultHash)) { $vo['hash'] = $v.Hash }
        if ($v.MountMode -ne $defaultMountMode) { $vo['mountMode'] = $v.MountMode }
        $hasKeysOnVol            = @($ppkFiles | Where-Object { $_.StartsWith("$($v.Letter):\", [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
        $vo['postMountDelaySec'] = if ($hasKeysOnVol) { 5 } else { 1 }
        if ($v.Label) { $vo['label'] = $v.Label }
        if ($v.Meta['type']) { $vo['type'] = $v.Meta['type'] }
        if ($v.Meta['bus']) { $vo['bus'] = $v.Meta['bus'] }
        if ($null -ne $v.SizeGB) { $vo['sizeGB'] = $v.SizeGB }
        if ($v.Meta['model']) { $vo['model'] = $v.Meta['model'] }
        if ($v.Meta['serial']) { $vo['serial'] = $v.Meta['serial'] }
        if ($v.VolumeId) { $vo['volumeId'] = $v.VolumeId }

        $volList += $vo
    }
    $doc['volumes'] = $volList

    if ($ppkFiles.Count -gt 0) {
        $pageantCandidates = @(
            (Join-Path $hostRoot 'putty\pageant.exe'),
            (Join-Path $hostRoot 'inet\terminal\putty\pageant.exe')
        )
        if ($env:ProgramFiles) {
            $pageantCandidates += (Join-Path $env:ProgramFiles 'PuTTY\pageant.exe')
        }
        $pf86 = ${env:ProgramFiles(x86)}
        if ($pf86) {
            $pageantCandidates += (Join-Path $pf86 'PuTTY\pageant.exe')
        }
        $pageantExe = Find-Executable -ExeName 'pageant.exe' -CandidatePaths $pageantCandidates -ProcessName 'pageant'
        if (-not $pageantExe) {
            Write-Host "[WARN] pageant.exe not found automatically; set pageant.exe in `"$OutputPath`"." -ForegroundColor Yellow
        }
        $doc['pageant'] = [ordered]@{
            exe  = $pageantExe
            keys = @($ppkFiles)
        }
    }

    $outDir = Split-Path -Parent $OutputPath
    if ($outDir -and (-not (Test-Path -LiteralPath $outDir -PathType Container))) {
        $null = New-Item -ItemType Directory -Path $outDir -Force
    }

    if (Test-Path -LiteralPath $OutputPath -PathType Leaf) {
        $bakPath = "$OutputPath.bak"
        Copy-Item -LiteralPath $OutputPath -Destination $bakPath -Force
        Write-Host "[INFO] Backed up existing config to `"$bakPath`"."
    }

    $jsonText = ($doc | ConvertTo-Json -Depth 6)
    [System.IO.File]::WriteAllText($OutputPath, $jsonText + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[OK] Generated configuration for $($env:COMPUTERNAME) at `"$OutputPath`" ($($volList.Count) volume(s))." -ForegroundColor Green
    return 0
}

# =============================================================================
# SECTION 4: Upfront Plan Validation, --validate & --status Reports
# =============================================================================

# Strictly validates JSON schema, drive letters, binary paths, and keyfile inheritance
# before any VeraCrypt or clipboard operations run.
function Build-ValidatedPlan {
    param(
        $Config,
        [string]$ConfigFile,
        [bool]$IsMountMode = $true
    )

    $cfgHost = [string](Get-JsonProp -Object $Config -Name 'host' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($cfgHost) -and ($cfgHost.ToUpperInvariant() -ne $env:COMPUTERNAME.ToUpperInvariant())) {
        Write-Host "[WARN] Config host `"$cfgHost`" does not match current computer `"$($env:COMPUTERNAME)`"." -ForegroundColor Yellow
    }

    $vcSection = Get-JsonProp -Object $Config -Name 'veracrypt'
    if ($null -eq $vcSection) {
        throw "Missing 'veracrypt' section in `"$ConfigFile`"."
    }
    $vcRelHint = [string](Get-JsonProp -Object $vcSection -Name 'exeRelPath' -Default 'veracrypt\VeraCrypt.exe')
    $hostRoot  = Get-HostRoot -ExeRelHint $vcRelHint

    $veraCryptExe  = Resolve-ConfigPath -BaseDir $hostRoot -Object $vcSection -AbsProp 'exePath' -RelProp 'exeRelPath'
    $veraStatusExe = Resolve-ConfigPath -BaseDir $hostRoot -Object $vcSection -AbsProp 'statusPath' -RelProp 'statusRelPath'

    if ([string]::IsNullOrWhiteSpace($veraCryptExe) -or (-not (Test-Path -LiteralPath $veraCryptExe -PathType Leaf))) {
        throw "VeraCrypt.exe not found (`"$veraCryptExe`"). Set a valid 'veracrypt.exePath' or 'veracrypt.exeRelPath' in `"$ConfigFile`"."
    }
    if ([string]::IsNullOrWhiteSpace($veraStatusExe) -or (-not (Test-Path -LiteralPath $veraStatusExe -PathType Leaf))) {
        throw "VeraStatus.exe not found (`"$veraStatusExe`"). Set a valid 'veracrypt.statusPath' or 'veracrypt.statusRelPath' in `"$ConfigFile`"."
    }

    $defaultPim = [int](Get-JsonProp -Object $vcSection -Name 'pim' -Default 0)
    if ($defaultPim -lt 0) {
        throw "veracrypt.pim cannot be negative ($defaultPim)."
    }
    $preloadWaitSec = [int](Get-JsonProp -Object $vcSection -Name 'preloadWaitSeconds' -Default 5)
    if ($preloadWaitSec -lt 0) {
        throw "veracrypt.preloadWaitSeconds cannot be negative ($preloadWaitSec)."
    }
    $defaultHash             = [string](Get-JsonProp -Object $vcSection -Name 'hash' -Default '')
    $defaultMountMode        = Test-ValidMountMode -MountMode ([string](Get-JsonProp -Object $vcSection -Name 'mountMode' -Default '')) -Context 'veracrypt'
    $defaultKeyfiles         = @(Resolve-KeyfileList -BaseDir $hostRoot -Object $vcSection)
    $defaultTryEmptyPassword = [bool](Get-JsonProp -Object $vcSection -Name 'tryEmptyPassword' -Default $false)

    $seenParts = @{}
    $keyPlan   = $null
    $keyVol    = Get-JsonProp -Object $Config -Name 'keyVolume'
    if ($keyVol) {
        $kp        = Normalize-DriveLetter -DriveLetter ([string](Get-JsonProp -Object $keyVol -Name 'part' -Default '')) -Context 'keyVolume'
        $seenParts[$kp] = 'keyVolume'
        $keyTarget = Resolve-ConfigPath -BaseDir $hostRoot -Object $keyVol -AbsProp 'target' -RelProp 'targetRelPath'
        if ([string]::IsNullOrWhiteSpace($keyTarget)) {
            throw "keyVolume is missing 'target' or 'targetRelPath' in `"$ConfigFile`"."
        }
        $keyDelay = [int](Get-JsonProp -Object $keyVol -Name 'postMountDelaySec' -Default 1)
        $keyPim   = [int](Get-JsonProp -Object $keyVol -Name 'pim' -Default $defaultPim)
        if ($keyDelay -lt 0 -or $keyPim -lt 0) {
            throw "keyVolume has negative 'postMountDelaySec' or 'pim' in `"$ConfigFile`"."
        }
        $kvKeyfiles         = @(Resolve-KeyfileList -BaseDir $hostRoot -Object $keyVol -DefaultKeyfiles $defaultKeyfiles)
        $kvTryEmptyDefault  = if ($kvKeyfiles.Count -gt 0) { if ($null -ne $vcSection.PSObject.Properties['tryEmptyPassword']) { $defaultTryEmptyPassword } else { $true } } else { $false }
        $kvTryEmptyPassword = [bool](Get-JsonProp -Object $keyVol -Name 'tryEmptyPassword' -Default $kvTryEmptyDefault)

        $volKeyfilesDefault = @(Resolve-KeyfileList -BaseDir "$($kp):\" -Object $keyVol -AbsProp 'volumeKeyfilePath' -RelProp 'volumeKeyfileRelPath' -ArrayProp 'volumeKeyfiles' -DefaultKeyfiles $defaultKeyfiles)
        $volHasOwnKeyfiles  = ($null -ne $keyVol.PSObject.Properties['volumeKeyfilePath']) -or ($null -ne $keyVol.PSObject.Properties['volumeKeyfileRelPath']) -or ($null -ne $keyVol.PSObject.Properties['volumeKeyfiles'])
        if ($volKeyfilesDefault.Count -gt 0) {
            $defaultKeyfiles = $volKeyfilesDefault
            if ($null -eq $vcSection.PSObject.Properties['tryEmptyPassword']) {
                $defaultTryEmptyPassword = $true
            }
        } elseif ($volHasOwnKeyfiles) {
            $defaultKeyfiles = @()
        }
        if ($null -ne $keyVol.PSObject.Properties['volumeTryEmptyPassword']) {
            $defaultTryEmptyPassword = [bool]$keyVol.PSObject.Properties['volumeTryEmptyPassword'].Value
        }

        $keyPlan = @{
            Part             = $kp
            Name             = [string](Get-JsonProp -Object $keyVol -Name 'name' -Default 'Encrypted Key')
            Target           = $keyTarget
            KeyFile          = Resolve-ConfigPath -BaseDir "$($kp):\" -Object $keyVol -AbsProp 'keyFilePath' -RelProp 'keyFileRelPath'
            Keyfiles         = $kvKeyfiles
            TryEmptyPassword = $kvTryEmptyPassword
            Delay            = $keyDelay
            Pim              = $keyPim
            Hash             = [string](Get-JsonProp -Object $keyVol -Name 'hash' -Default $defaultHash)
            MountMode        = Test-ValidMountMode -MountMode ([string](Get-JsonProp -Object $keyVol -Name 'mountMode' -Default $defaultMountMode)) -Context 'keyVolume'
        }
    }

    $volBaseDir = if ($keyPlan) { "$($keyPlan.Part):\" } else { $hostRoot }
    $volPlans   = @()
    $rawVolumes = @(Get-JsonProp -Object $Config -Name 'volumes' -Default @())
    foreach ($v in $rawVolumes) {
        if ($null -eq $v) { continue }
        if ([bool](Get-JsonProp -Object $v -Name 'disabled' -Default $false)) { continue }

        $vName = [string](Get-JsonProp -Object $v -Name 'name' -Default 'Volume')
        $vp    = Normalize-DriveLetter -DriveLetter ([string](Get-JsonProp -Object $v -Name 'part' -Default '')) -Context $vName
        if ($seenParts.ContainsKey($vp)) {
            throw "Duplicate drive letter `"$($vp):`" in `"$ConfigFile`" ($($seenParts[$vp]) and $vName)."
        }
        $seenParts[$vp] = $vName

        $vTarget = Resolve-ConfigPath -BaseDir $hostRoot -Object $v -AbsProp 'target' -RelProp 'targetRelPath'
        if ([string]::IsNullOrWhiteSpace($vTarget)) {
            throw "Volume `"$vName`" ($($vp):) is missing 'target' or 'targetRelPath' in `"$ConfigFile`"."
        }
        $vDelay = [int](Get-JsonProp -Object $v -Name 'postMountDelaySec' -Default 1)
        $vPim   = [int](Get-JsonProp -Object $v -Name 'pim' -Default $defaultPim)
        if ($vDelay -lt 0 -or $vPim -lt 0) {
            throw "Volume `"$vName`" ($($vp):) has negative 'postMountDelaySec' or 'pim' in `"$ConfigFile`"."
        }

        $vKeyfiles         = @(Resolve-KeyfileList -BaseDir $volBaseDir -Object $v -DefaultKeyfiles $defaultKeyfiles)
        $vTryEmptyDefault  = if ($vKeyfiles.Count -gt 0) {
            if ($null -ne $vcSection.PSObject.Properties['tryEmptyPassword'] -or ($keyVol -and ($null -ne $keyVol.PSObject.Properties['volumeTryEmptyPassword']))) {
                $defaultTryEmptyPassword
            } elseif ($volKeyfilesDefault.Count -gt 0 -or (-not ($keyPlan -and $keyPlan.KeyFile))) {
                $true
            } else {
                $defaultTryEmptyPassword
            }
        } else {
            $false
        }
        $vTryEmptyPassword = [bool](Get-JsonProp -Object $v -Name 'tryEmptyPassword' -Default $vTryEmptyDefault)

        $volPlans += @{
            Name             = $vName
            Part             = $vp
            Target           = $vTarget
            Delay            = $vDelay
            Pim              = $vPim
            Hash             = [string](Get-JsonProp -Object $v -Name 'hash' -Default $defaultHash)
            MountMode        = Test-ValidMountMode -MountMode ([string](Get-JsonProp -Object $v -Name 'mountMode' -Default $defaultMountMode)) -Context $vName
            Keyfiles         = $vKeyfiles
            TryEmptyPassword = $vTryEmptyPassword
            RequiresFile     = [bool](Get-JsonProp -Object $v -Name 'requiresFile' -Default $false)
        }
    }

    $pageant = Get-JsonProp -Object $Config -Name 'pageant'
    if ($IsMountMode -and $pageant) {
        $pageantKeys = @(Get-JsonProp -Object $pageant -Name 'keys' -Default @() | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        $pageantExe  = [string](Get-JsonProp -Object $pageant -Name 'exe' -Default '')
        if ($pageantKeys.Count -gt 0 -and ([string]::IsNullOrWhiteSpace($pageantExe) -or (-not (Test-Path -LiteralPath $pageantExe -PathType Leaf)))) {
            throw "pageant.exe not found (`"$pageantExe`"). Set a valid 'pageant.exe' path in `"$ConfigFile`"."
        }
    }

    return @{
        HostRoot       = $hostRoot
        VeraCryptExe   = $veraCryptExe
        VeraStatusExe  = $veraStatusExe
        PreloadWaitSec = $preloadWaitSec
        KeyVolume      = $keyPlan
        Volumes        = $volPlans
        Pageant        = $pageant
    }
}

# Verifies configured VeraCrypt keyfiles exist and are non-empty when their host drive is mounted.
function Test-ValidateKeyfiles {
    param(
        [string[]]$Paths,
        [string]$VeraStatusExe
    )
    $allOk = $true
    foreach ($kf in $Paths) {
        $drv = ''
        $qual = Split-Path -Qualifier $kf -ErrorAction SilentlyContinue
        if ($qual) { $drv = $qual.TrimEnd(':').ToUpperInvariant() }
        if ($drv -and (Test-Path -LiteralPath "$($drv):\")) {
            if (-not (Test-Path -LiteralPath $kf -PathType Leaf)) {
                Write-Host "[ERROR] Keyfile not found on mounted $($drv): `"$kf`"." -ForegroundColor Red
                $allOk = $false
            } elseif ((Get-Item -LiteralPath $kf).Length -eq 0) {
                Write-Host "[WARN] Keyfile `"$kf`" is empty (0 bytes)." -ForegroundColor Yellow
                $allOk = $false
            }
        }
    }
    return $allOk
}

# Prints a read-only summary of validated config paths, volumes, and keyfile status.
function Invoke-ValidateReport {
    param(
        $Plan,
        [string]$ConfigFile
    )

    $valExit = 0
    Write-Host "[OK] Configuration valid: `"$ConfigFile`"" -ForegroundColor Green
    Write-Host "     VeraCrypt  : $($Plan.VeraCryptExe)"
    Write-Host "     VeraStatus : $($Plan.VeraStatusExe)"

    if ($Plan.KeyVolume) {
        $kv = $Plan.KeyVolume
        $kvStatus = if (Test-VolumeMounted -DriveLetter $kv.Part -VeraStatusExe $Plan.VeraStatusExe) { 'mounted' } else { 'unmounted' }
        $kvNotes = @($kvStatus)
        if ($kv.Keyfiles.Count -gt 0) {
            $kvNotes += "keyfile: $($kv.Keyfiles -join ', ')"
            if (-not (Test-ValidateKeyfiles -Paths $kv.Keyfiles -VeraStatusExe $Plan.VeraStatusExe)) { $valExit = 1 }
        }
        if ($kv.TryEmptyPassword) { $kvNotes += 'tryemptypass' }
        Write-Host "     KeyVolume  : $($kv.Part): ($($kv.Name), $($kvNotes -join '; ')) -> $($kv.Target)"
        if ($kv.KeyFile) {
            if ($kvStatus -eq 'mounted') {
                if (Test-Path -LiteralPath $kv.KeyFile -PathType Leaf) {
                    $len = (Get-Item -LiteralPath $kv.KeyFile).Length
                    if ($len -eq 0) {
                        Write-Host "[WARN] Key file `"$($kv.KeyFile)`" is empty (0 bytes)." -ForegroundColor Yellow
                        $valExit = 1
                    } else {
                        Write-Host "     KeyFile    : $($kv.KeyFile) ($len bytes)"
                    }
                } else {
                    Write-Host "[ERROR] Key file not found on mounted $($kv.Part): `"$($kv.KeyFile)`"." -ForegroundColor Red
                    $valExit = 1
                }
            } else {
                Write-Host "     KeyFile    : $($kv.KeyFile) (checked after $($kv.Part): mounts)"
            }
        }
    }

    Write-Host "     Volumes    : $($Plan.Volumes.Count) enabled"
    foreach ($vol in $Plan.Volumes) {
        $notes = @()
        if ($vol.RequiresFile) {
            $notes += if (Test-Path -LiteralPath $vol.Target -PathType Leaf) { 'container present' } else { 'container awaits host mount' }
        } else {
            $notes += 'device/ID'
        }
        if ($vol.Keyfiles.Count -gt 0) {
            $notes += "keyfile: $($vol.Keyfiles -join ', ')"
            if (-not (Test-ValidateKeyfiles -Paths $vol.Keyfiles -VeraStatusExe $Plan.VeraStatusExe)) { $valExit = 1 }
        }
        if ($vol.TryEmptyPassword) {
            $notes += 'tryemptypass'
        }
        Write-Host "       - $($vol.Part): ($($vol.Name)) -> $($vol.Target) [$($notes -join '; ')]"
    }

    if ($Plan.Pageant) {
        $pExe  = [string](Get-JsonProp -Object $Plan.Pageant -Name 'exe' -Default '')
        $pKeys = @(Get-JsonProp -Object $Plan.Pageant -Name 'keys' -Default @() | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($pKeys.Count -gt 0) {
            Write-Host "     Pageant    : $pExe ($($pKeys.Count) key(s))"
        }
    }

    Write-Host "     TimeSync   : Built-in (w32time service + w32tm /resync /force)"
    return $valExit
}

# Prints VeraCrypt process state and live mount status table for all configured drives.
function Invoke-StatusReport {
    param(
        $Plan,
        [string]$ConfigFile
    )

    $vcRunning = [bool](Get-Process -Name 'VeraCrypt' -ErrorAction SilentlyContinue)
    Write-Host "Config           : $ConfigFile"
    Write-Host "VeraCrypt process: $(if ($vcRunning) { 'Running' } else { 'Not running' })"
    Write-Host ""

    $items = @()
    if ($Plan.KeyVolume) {
        $items += @{ Role = 'Key'; Part = $Plan.KeyVolume.Part; Name = $Plan.KeyVolume.Name; Target = $Plan.KeyVolume.Target }
    }
    foreach ($vol in $Plan.Volumes) {
        $items += @{ Role = 'Volume'; Part = $vol.Part; Name = $vol.Name; Target = $vol.Target }
    }

    $driveLabels = @{}
    foreach ($di in [System.IO.DriveInfo]::GetDrives()) {
        $ltr = $di.Name.Substring(0, 1).ToUpperInvariant()
        if ($di.IsReady) {
            $driveLabels[$ltr] = $di.VolumeLabel
        }
    }

    $mountedCount = 0
    $rows = @()
    foreach ($item in $items) {
        $res = Invoke-VeraStatus -VeraStatusExe $Plan.VeraStatusExe -Arguments @("$($item.Part):")
        if ($res.ExitCode -eq 0) {
            $mountedCount++
            $detail = Get-VeraStatusDetail -VeraStatusExe $Plan.VeraStatusExe -DriveLetter $item.Part
            $stateText = 'MOUNTED'
            $backing   = [string]$detail['Volume']
            $cipher    = [string]$detail['Encryption Algorithm']
            $pimUsed   = if ([string]$detail['Custom PIM used'] -eq 'Yes') { "PIM $($detail['Custom PIM value'])" } else { 'default PIM' }
            $lbl       = if ($driveLabels.ContainsKey($item.Part)) { $driveLabels[$item.Part] } else { '' }
            $details   = "$lbl [$cipher, $pimUsed] ($backing)".Trim()
        } elseif ($res.ExitCode -eq 3) {
            $stateText = 'UNMOUNTED'
            $details   = $item.Target
        } else {
            $stateText = "ERROR ($($res.ExitCode))"
            $details   = $item.Target
        }

        $rows += [PSCustomObject]@{
            Role    = $item.Role
            Drive   = "$($item.Part):"
            Name    = $item.Name
            Status  = $stateText
            Details = $details
        }
    }

    if ($rows.Count -gt 0) {
        $rows | Format-Table -AutoSize | Out-String | Write-Host -NoNewline
    }
    Write-Host "Summary: $mountedCount / $($items.Count) configured volume(s) mounted."
    return 0
}

# =============================================================================
# SECTION 5: Main Entrypoint & Execution Flow
# =============================================================================

# Resolve config path (defaults to conf\crypto_mount_<COMPUTERNAME>.json alongside this script).
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot "conf\crypto_mount_$($env:COMPUTERNAME).json"
}

# --- Mode: --detect (discovers live volumes/binaries and writes JSON config) ---
if ($Detect) {
    $detectCode = Invoke-DetectConfig -OutputPath $ConfigPath -ForceOverwrite:$Force -CustomKeyRelPath ([string]$KeyRelPath)
    exit $detectCode
}

# --- Load and strictly validate configuration for all remaining modes ---
if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    Write-Host "[ERROR] Configuration file not found: `"$ConfigPath`"." -ForegroundColor Red
    Write-Host "        Run `"crypto_mount.cmd --detect`" with your volumes mounted to generate it." -ForegroundColor Yellow
    exit 1
}

try {
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $plan   = Build-ValidatedPlan -Config $config -ConfigFile $ConfigPath -IsMountMode:(-not ($Umount -or $Status))
} catch {
    Write-Host "[ERROR] Invalid configuration `"$ConfigPath`": $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# --- Mode: --validate / --status (non-mutating inspection modes) ---
if ($Validate) {
    $valCode = Invoke-ValidateReport -Plan $plan -ConfigFile $ConfigPath
    exit $valCode
}

if ($Status) {
    $statusCode = Invoke-StatusReport -Plan $plan -ConfigFile $ConfigPath
    exit $statusCode
}

$exitCode   = 0
$clipLoaded = $false

# --- Mode: --umount (stops Pageant first if running, then dismounts volumes in reverse dependency order, keyVolume last) ---
if ($Umount) {
    $currentSessionId = (Get-Process -Id $PID).SessionId
    $pageantProcs = @(Get-Process -Name 'pageant' -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $currentSessionId })
    if ($pageantProcs.Count -gt 0) {
        Write-Host "Stopping Pageant..."
        try {
            $pageantProcs | Stop-Process -Force -ErrorAction Stop
            $pageantProcs | ForEach-Object { $null = $_.WaitForExit(3000) }
        } catch {
            Write-Host "[WARN] Failed to stop Pageant: $($_.Exception.Message)" -ForegroundColor Yellow
            $exitCode = 1
        }
    }

    $dismountParts = @(
        for ($idx = $plan.Volumes.Count - 1; $idx -ge 0; $idx--) {
            $plan.Volumes[$idx].Part
        }
        if ($plan.KeyVolume) {
            $plan.KeyVolume.Part
        }
    )

    foreach ($drv in $dismountParts) {
        if (-not (Dismount-VeraVolume -DriveLetter $drv -VeraCryptExe $plan.VeraCryptExe -VeraStatusExe $plan.VeraStatusExe)) {
            $exitCode = 1
        }
    }
    exit $exitCode
}

# --- Mode: --mount (default interactive/keyfile mount sequence with guaranteed clipboard clear) ---
try {
    # [0] Preload VeraCrypt background process only if not already running
    if (-not (Get-Process -Name 'VeraCrypt' -ErrorAction SilentlyContinue)) {
        Write-Host "[0]- Preloading Crypto process..."
        Start-Process -FilePath $plan.VeraCryptExe -ArgumentList '/quit', 'background'
        if ($plan.PreloadWaitSec -gt 0) {
            Start-Sleep -Seconds $plan.PreloadWaitSec
        }
    } else {
        Write-Host "[0]- VeraCrypt already running."
    }

    $step = 1

    # [1] Mount keyVolume first (if configured) and optionally stage clipboard password
    if ($plan.KeyVolume) {
        $kv = $plan.KeyVolume
        if (-not (Mount-VeraVolume -Step $step -DriveLetter $kv.Part -Target $kv.Target -Description $kv.Name -VeraCryptExe $plan.VeraCryptExe -VeraStatusExe $plan.VeraStatusExe -Pim $kv.Pim -Hash $kv.Hash -MountMode $kv.MountMode -Keyfiles $kv.Keyfiles -TryEmptyPassword $kv.TryEmptyPassword -PostMountDelaySeconds $kv.Delay)) {
            Write-Host "Aborting mount sequence." -ForegroundColor Red
            exit 1
        }
        $step++

        if ($kv.KeyFile) {
            if (-not (Test-Path -LiteralPath $kv.KeyFile -PathType Leaf)) {
                Write-Host "[ERROR] Key file not found at `"$($kv.KeyFile)`". Aborting." -ForegroundColor Red
                exit 1
            }
            if ((Get-Item -LiteralPath $kv.KeyFile).Length -eq 0) {
                Write-Host "[ERROR] Key file `"$($kv.KeyFile)`" is empty. Aborting." -ForegroundColor Red
                exit 1
            }

            # Only touch clipboard if at least one unmounted volume still requires a password prompt
            $needsClipboard = $false
            # [2..N] Mount each enabled volume in configured order
    foreach ($vol in $plan.Volumes) {
                if ((-not $vol.TryEmptyPassword) -and (-not (Test-VolumeMounted -DriveLetter $vol.Part -VeraStatusExe $plan.VeraStatusExe))) {
                    if ($vol.RequiresFile) {
                        $tQual = Split-Path -Qualifier $vol.Target -ErrorAction SilentlyContinue
                        $tDrv  = if ($tQual) { $tQual.TrimEnd(':').ToUpperInvariant() } else { '' }
                        $hostAlreadyMounted = $tDrv -and (Test-Path -LiteralPath "$($tDrv):\")
                        if ($hostAlreadyMounted -and (-not (Test-Path -LiteralPath $vol.Target -PathType Leaf))) {
                            continue
                        }
                    }
                    $needsClipboard = $true
                    break
                }
            }

            if ($needsClipboard) {
                $clipProc = Start-Process -FilePath "$env:SystemRoot\System32\clip.exe" -RedirectStandardInput $kv.KeyFile -NoNewWindow -Wait -PassThru
                if ($clipProc.ExitCode -ne 0) {
                    Write-Host "[ERROR] Failed to load key file `"$($kv.KeyFile)`" into clipboard (exit code: $($clipProc.ExitCode)). Aborting." -ForegroundColor Red
                    exit 1
                }
                $clipLoaded = $true
                Start-Sleep -Seconds 1
            }
        }
    }

    # [2..N] Mount each enabled volume in configured order
    foreach ($vol in $plan.Volumes) {
        if ($vol.RequiresFile) {
            if (-not (Test-Path -LiteralPath $vol.Target -PathType Leaf)) {
                Write-Host "[$step]- Skipping $($vol.Name); container `"$($vol.Target)`" not found." -ForegroundColor Yellow
                $exitCode = 1
                $step++
                continue
            }
        }

        if (-not (Mount-VeraVolume -Step $step -DriveLetter $vol.Part -Target $vol.Target -Description $vol.Name -VeraCryptExe $plan.VeraCryptExe -VeraStatusExe $plan.VeraStatusExe -Pim $vol.Pim -Hash $vol.Hash -MountMode $vol.MountMode -Keyfiles $vol.Keyfiles -TryEmptyPassword $vol.TryEmptyPassword -PostMountDelaySeconds $vol.Delay)) {
            $exitCode = 1
        }
        $step++
    }

    # [N+1] Optionally load existing PuTTY private keys into Pageant
    $pageant = $plan.Pageant
    if ($pageant) {
        $pageantExe = [string](Get-JsonProp -Object $pageant -Name 'exe' -Default '')
        $configuredKeys = @(Get-JsonProp -Object $pageant -Name 'keys' -Default @() | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        $keysToLoad = @()
        foreach ($pk in $configuredKeys) {
            if (Test-Path -LiteralPath ([string]$pk) -PathType Leaf) {
                $keysToLoad += [string]$pk
            } else {
                Write-Host "[WARN] Pageant key not found: `"$pk`"." -ForegroundColor Yellow
                $exitCode = 1
            }
        }
        if ($keysToLoad.Count -gt 0) {
            if ($pageantExe -and (Test-Path -LiteralPath $pageantExe -PathType Leaf)) {
                Write-Host "[$step]- Loading Pageant private key(s)..."
                try {
                    $quotedKeys = @($keysToLoad | ForEach-Object { "`"$_`"" })
                    Start-Process -FilePath $pageantExe -ArgumentList $quotedKeys
                } catch {
                    Write-Host "[WARN] Failed to launch Pageant: $($_.Exception.Message)" -ForegroundColor Yellow
                    $exitCode = 1
                }
            } else {
                Write-Host "[WARN] pageant.exe not found at `"$pageantExe`"." -ForegroundColor Yellow
                $exitCode = 1
            }
            $step++
        }
    }

    # [N+2] Optionally start w32time and force NTP clock resync (--timesync)
    if ($TimeSync) {
        Write-Host "[$step]- Clock sync (w32time)..."
        try {
            if (-not (Invoke-TimeSync)) {
                Write-Host "[WARN] Clock sync returned a non-zero exit code." -ForegroundColor Yellow
                $exitCode = 1
            }
        } catch {
            Write-Host "[WARN] Clock sync skipped or failed: $($_.Exception.Message)" -ForegroundColor Yellow
            $exitCode = 1
        }
    }
} finally {
    # Always wipe the current clipboard slot if this script loaded crypto_keypass.txt
    if ($clipLoaded) {
        Clear-SystemClipboard
    }
}

exit $exitCode
