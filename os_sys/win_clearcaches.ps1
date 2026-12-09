<#
.SYNOPSIS
    Audits and cleans temporary files, dev caches, browser/IDE caches, crash dumps, and obsolete Windows Update / WinSxS caches on Drive C:.

.DESCRIPTION
    Three modes with sane defaults:
      -Analyze   Read-only scan of all Drive C: cleanup targets (including Cygwin/MSYS2 caches).
      -Core      Safe cleanup across user temp, updaters, partial downloads, Cygwin /tmp, MSYS2 pacman cache,
                 closed Browser/IDE caches, package caches, .gemini logs, Explorer/RDP caches, Recycle Bin,
                 Windows temp/dumps, SoftwareDistribution\Download, Delivery Optimization, and DISM /StartComponentCleanup.
      -Extended  Runs all -Core cleanups plus higher-impact actions:
                   * wsl --shutdown before clearing %LOCALAPPDATA%\Temp
                   * Clears Browser/IDE caches even if the app is currently running
                   * Adds /ResetBase to DISM /StartComponentCleanup (drops Windows Update rollback data)

    Environment variable overrides for non-standard POSIX locations:
      Cygwin : -CygwinRoot or $env:CYGWIN_HOME / $env:CYGWIN_ROOT
      MSYS2  : -Msys2Root  or $env:MSYS_HOME / $env:MSYS2_HOME / $env:MSYS2_ROOT

.EXAMPLE
    .\win_clearcaches.ps1 -Analyze
    Audits reclaimable space on Drive C: without modifying any files.

.EXAMPLE
    .\win_clearcaches.ps1 -Core -WhatIf
    Previews all safe -Core cleanup operations.

.EXAMPLE
    .\win_clearcaches.ps1 -Core
    Runs all safe -Core cleanups using default settings and environment overrides.

.EXAMPLE
    .\win_clearcaches.ps1 -Extended
    Runs -Core plus wsl --shutdown, running app cache cleanup, and DISM /ResetBase.

.NOTES
    File Name : win_clearcaches.ps1
    Version   : 2.0.0
    Date      : 2026-12-08
    Requires  : PowerShell 5.1 or PowerShell 7+ on Windows 10/11 or Windows Server 2016+ (Run as Administrator)
#>

#requires -RunAsAdministrator

<#
================================================================================
ARCHITECTURE OVERVIEW
================================================================================
Objectives:
  Reclaim disk space safely and predictably on Drive C: using three streamlined
  operational modes (-Analyze, -Core, -Extended) with sane defaults and zero
  silent destructive side effects.

Core Components:
  1. Parameters & Script State : Enforces mode selection, admin privilege, and
                                 shared log/report accumulators.
  2. Embedded FastIO Engine    : Compiled C# helpers (WinClearCachesV2.FastIO)
                                 providing parallel directory sizing, glob+age
                                 matching, and reparse-safe recursive deletion.
  3. Safety & Reporting Helpers: Path/drive/POSIX guards, ShouldProcess wrappers,
                                 structured logging, and tabular metrics capture.
  4. Cleanup Task Invokers     : Isolated per-category handlers covering user/OS
                                 temp, POSIX caches, app/package caches, Recycle
                                 Bin, and Windows Update / DISM WinSxS servicing.
  5. Main Orchestrator         : Resolves environment/POSIX roots, prefetches
                                 sizes in read-only/WhatIf modes, executes steps
                                 via Invoke-SafeStep, and prints C: delta stats.

Data Flow:
  [CLI Params] -> Resolve & validate paths (Profile + POSIX roots)
               -> (If -Analyze/-WhatIf) Parallel size prefetch via FastIO
               -> Sequential Invoke-SafeStep execution across 5 cleanup tasks
                  -> Each task emits Add-ReportRow + Write-CacheLog events
               -> finally: Compute Drive C: free delta, render summary table,
                  persist -LogPath buffer, exit non-zero if ErrorCount > 0.
================================================================================
#>

#region Parameters & Script State

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Usage')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Analyze')]
    [Alias('a')]
    [switch]$Analyze,

    [Parameter(Mandatory = $true, ParameterSetName = 'Core')]
    [switch]$Core,

    [Parameter(Mandatory = $true, ParameterSetName = 'Extended')]
    [switch]$Extended,

    [Parameter(Mandatory = $false)]
    [Alias('CygwinHome')]
    [string]$CygwinRoot,

    [Parameter(Mandatory = $false)]
    [Alias('Msys2Home', 'MsysHome')]
    [string]$Msys2Root,

    [Parameter(Mandatory = $false)]
    [string]$LogPath,

    [Parameter(Mandatory = $true, ParameterSetName = 'Help')]
    [Alias('h')]
    [switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Shared script-scoped accumulators collected across steps and flushed in Main's finally block.
$script:LogBuffer = New-Object System.Collections.Generic.List[string]
$script:ReportRows = New-Object System.Collections.Generic.List[PSCustomObject]
$script:PrefetchedStats = $null
$script:ErrorCount = 0

#endregion Parameters & Script State

#region Embedded FastIO Engine

function Initialize-FastIO {
    <#
    .SYNOPSIS
        Compiles and loads the WinClearCachesV2.FastIO C# helper assembly once per session.
    .DESCRIPTION
        Avoids PowerShell Get-ChildItem/Remove-Item overhead across large cache trees while
        enforcing reparse-point non-traversal, read-only stripping, and per-item fault isolation.
    #>
    [CmdletBinding()]
    param()

    # Check both namespace and signature in case a PowerShell host session outlives script edits.
    $existingType = 'WinClearCachesV2.FastIO' -as [type]
    if ($null -ne $existingType -and $null -ne $existingType.GetMethod('MeasureDirectory', [type[]]@([string]))) {
        return
    }

    $csSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace WinClearCachesV2 {
    /// <summary>Aggregate size, file count, and boundary/reparse state for a single directory tree.</summary>
    public sealed class DirStats {
        public long Bytes;
        public long Files;
        public long Inaccessible;
        public bool Exists;
        public bool IsReparse;
    }

    /// <summary>Pattern-matched file totals and resolved concrete paths collected for safe deletion.</summary>
    public sealed class MatchStats {
        public long Bytes;
        public long Files;
        public long Inaccessible;
        public List<string> Paths = new List<string>();
    }

    /// <summary>Outcome counters for DeleteDirectorySafe (locked/errored items and skipped reparse links).</summary>
    public sealed class DeleteStats {
        public long LockedOrFailed;
        public long SkippedReparse;
        public string LastError = string.Empty;
    }

    /// <summary>Reparse-safe iterative/recursive file system sizing and cleanup primitives.</summary>
    public static class FastIO {
        /// <summary>Iteratively measures regular files under rootPath, skipping junctions and symlinks.</summary>
        public static DirStats MeasureDirectory(string rootPath) {
            var res = new DirStats();
            if (string.IsNullOrWhiteSpace(rootPath)) return res;

            DirectoryInfo rootInfo;
            try {
                rootInfo = new DirectoryInfo(rootPath);
                if (!rootInfo.Exists) return res;
                res.Exists = true;
                if ((rootInfo.Attributes & FileAttributes.ReparsePoint) != 0) {
                    res.IsReparse = true;
                    return res;
                }
            } catch {
                res.Inaccessible++;
                return res;
            }

            // Explicit stack avoids deep recursion overhead while pruning reparse subtrees early.
            var stack = new Stack<DirectoryInfo>(64);
            stack.Push(rootInfo);

            while (stack.Count > 0) {
                var current = stack.Pop();
                try {
                    foreach (var f in current.EnumerateFiles()) {
                        if ((f.Attributes & FileAttributes.ReparsePoint) == 0) {
                            res.Bytes += f.Length;
                            res.Files++;
                        }
                    }
                    foreach (var d in current.EnumerateDirectories()) {
                        if ((d.Attributes & FileAttributes.ReparsePoint) == 0) stack.Push(d);
                    }
                } catch {
                    res.Inaccessible++;
                }
            }
            return res;
        }

        /// <summary>Measures unique directory paths in parallel for fast -Analyze and -WhatIf prefetching.</summary>
        public static Dictionary<string, DirStats> MeasureDirectoriesBatch(string[] paths) {
            var unique = new List<string>(paths.Length);
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var p in paths) {
                if (!string.IsNullOrWhiteSpace(p) && seen.Add(p)) unique.Add(p);
            }

            var results = new DirStats[unique.Count];
            Parallel.For(0, unique.Count, i => {
                results[i] = MeasureDirectory(unique[i]);
            });

            var dict = new Dictionary<string, DirStats>(unique.Count, StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < unique.Count; i++) {
                dict[unique[i]] = results[i];
            }
            return dict;
        }

        /// <summary>Finds regular files matching wildcard patterns (optionally filtered by LastWriteTime age).</summary>
        public static MatchStats MeasureMatchingFiles(string rootDir, string[] patterns, int olderThanDays, bool recurse) {
            var res = new MatchStats();
            if (string.IsNullOrWhiteSpace(rootDir) || patterns == null || patterns.Length == 0) return res;

            DirectoryInfo rootInfo;
            try {
                rootInfo = new DirectoryInfo(rootDir);
                if (!rootInfo.Exists || (rootInfo.Attributes & FileAttributes.ReparsePoint) != 0) return res;
            } catch {
                res.Inaccessible++;
                return res;
            }

            var regexes = new Regex[patterns.Length];
            for (int i = 0; i < patterns.Length; i++) {
                var regexPattern = "^" + Regex.Escape(patterns[i]).Replace("\\*", ".*").Replace("\\?", ".") + "$";
                regexes[i] = new Regex(regexPattern, RegexOptions.IgnoreCase | RegexOptions.Compiled);
            }

            DateTime cutoff = olderThanDays > 0 ? DateTime.Now.AddDays(-olderThanDays) : DateTime.MaxValue;
            var stack = new Stack<DirectoryInfo>(64);
            stack.Push(rootInfo);

            while (stack.Count > 0) {
                var current = stack.Pop();
                try {
                    foreach (var f in current.EnumerateFiles()) {
                        if ((f.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                        bool matched = false;
                        for (int i = 0; i < regexes.Length; i++) {
                            if (regexes[i].IsMatch(f.Name)) {
                                matched = true;
                                break;
                            }
                        }
                        if (matched && f.LastWriteTime <= cutoff) {
                            res.Bytes += f.Length;
                            res.Files++;
                            res.Paths.Add(f.FullName);
                        }
                    }
                    if (recurse) {
                        foreach (var d in current.EnumerateDirectories()) {
                            if ((d.Attributes & FileAttributes.ReparsePoint) == 0) stack.Push(d);
                        }
                    }
                } catch {
                    res.Inaccessible++;
                }
            }
            return res;
        }

        /// <summary>Deletes files and subdirectories under rootPath without following junctions/symlinks.</summary>
        public static DeleteStats DeleteDirectorySafe(string rootPath, bool removeSelf) {
            var res = new DeleteStats();
            if (string.IsNullOrWhiteSpace(rootPath)) return res;

            DirectoryInfo rootInfo;
            try {
                rootInfo = new DirectoryInfo(rootPath);
                if (!rootInfo.Exists) return res;
                if ((rootInfo.Attributes & FileAttributes.ReparsePoint) != 0) {
                    res.SkippedReparse++;
                    return res;
                }
            } catch (Exception ex) {
                res.LockedOrFailed++;
                res.LastError = ex.Message;
                return res;
            }

            DeleteRecursive(rootInfo, removeSelf, res);
            return res;
        }

        // Returns true if any reparse point was encountered inside dir so ancestor folders are preserved safely.
        private static bool DeleteRecursive(DirectoryInfo dir, bool deleteDir, DeleteStats stats) {
            bool containsReparse = false;
            try {
                foreach (var f in dir.EnumerateFiles()) {
                    try {
                        if ((f.Attributes & FileAttributes.ReparsePoint) != 0) {
                            stats.SkippedReparse++;
                            containsReparse = true;
                            continue;
                        }
                        if ((f.Attributes & FileAttributes.ReadOnly) != 0) {
                            f.Attributes &= ~FileAttributes.ReadOnly;
                        }
                        f.Delete();
                    } catch (Exception ex) {
                        stats.LockedOrFailed++;
                        stats.LastError = ex.Message;
                    }
                }
            } catch (Exception ex) {
                stats.LockedOrFailed++;
                stats.LastError = ex.Message;
            }

            try {
                foreach (var sub in dir.EnumerateDirectories()) {
                    if ((sub.Attributes & FileAttributes.ReparsePoint) != 0) {
                        stats.SkippedReparse++;
                        containsReparse = true;
                        continue;
                    }
                    if (DeleteRecursive(sub, true, stats)) {
                        containsReparse = true;
                    }
                }
            } catch (Exception ex) {
                stats.LockedOrFailed++;
                stats.LastError = ex.Message;
            }

            if (deleteDir && !containsReparse) {
                try {
                    if ((dir.Attributes & FileAttributes.ReadOnly) != 0) {
                        dir.Attributes &= ~FileAttributes.ReadOnly;
                    }
                    // Non-recursive delete guarantees we never remove unexpected leftover or reparse entries.
                    dir.Delete(false);
                } catch (Exception ex) {
                    dir.Refresh();
                    if (dir.Exists) {
                        stats.LockedOrFailed++;
                        stats.LastError = ex.Message;
                    }
                }
            }
            return containsReparse;
        }
    }
}
'@

    Add-Type -TypeDefinition $csSource -Language CSharp
}

Initialize-FastIO

#endregion Embedded FastIO Engine

#region Helpers (Logging, Safety Guards, Sizing & Safe Deletion)

function Write-CacheLog {
    <#
    .SYNOPSIS
        Appends a timestamped entry to the in-memory log buffer and writes colorized console output.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [Parameter(Mandatory = $false)][ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'ACTION')][string]$Level = 'INFO'
    )

    $line = "[{0}] [{1}] {2}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $script:LogBuffer.Add($line)

    $color = switch ($Level) {
        'INFO' { 'Gray' }
        'OK' { 'Green' }
        'WARN' { 'Yellow' }
        'ERROR' { 'Red' }
        'ACTION' { 'Cyan' }
    }
    Write-Host $line -ForegroundColor $color
}

function Save-LogFile {
    <#
    .SYNOPSIS
        Flushes buffered log lines to disk when -LogPath is supplied, creating parent folders if needed.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $false)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try {
        $parent = Split-Path -Path $Path -Parent
        if ($parent -and -not (Test-PathSafe -Path $parent)) {
            $null = New-Item -Path $parent -ItemType Directory -Force
        }
        $script:LogBuffer | Out-File -FilePath $Path -Append -Encoding utf8
    } catch {
        Write-Warning "Failed to write log file '$Path': $($_.Exception.Message)"
    }
}

function Test-PathSafe {
    <#
    .SYNOPSIS
        Literal-path existence check that traps malformed paths or permission errors as $false.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory = $true)][string]$Path)

    try { return (Test-Path -LiteralPath $Path -ErrorAction Stop) } catch { return $false }
}

function Test-IsReparsePoint {
    <#
    .SYNOPSIS
        Returns $true if Path exists and carries NTFS FileAttributes.ReparsePoint (junction or symlink).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-PathSafe -Path $Path)) { return $false }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    } catch {
        return $false
    }
}

function Test-IsOnDriveC {
    <#
    .SYNOPSIS
        Enforces Drive C: cleanup scope by checking that the canonicalized path begins with 'C:\'.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        return $full.StartsWith('C:\', [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Format-ByteSize {
    <#
    .SYNOPSIS
        Formats a non-negative byte count into human-readable IEC units (B, KiB, MiB, GiB).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][ValidateScript({ $_ -ge 0 })][Int64]$Bytes)

    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-DriveCFreeSpace {
    <#
    .SYNOPSIS
        Queries available free space on Drive C: for before/after physical reclamation deltas.
    #>
    [CmdletBinding()]
    [OutputType([Int64])]
    param()

    try { return [Int64](Get-PSDrive -Name 'C' -ErrorAction Stop).Free } catch { return [Int64]0 }
}

function Get-ValidatedEnvPath {
    <#
    .SYNOPSIS
        Resolves a Windows user-profile environment path with SpecialFolder fallback and root guard.
    .DESCRIPTION
        Prevents empty or corrupted environment variables from resolving to a drive root such as 'C:\'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$EnvVarName,
        [Parameter(Mandatory = $true)][System.Environment+SpecialFolder]$FallbackSpecialFolder
    )

    $val = [Environment]::GetEnvironmentVariable($EnvVarName)
    if ([string]::IsNullOrWhiteSpace($val)) {
        $val = [Environment]::GetFolderPath($FallbackSpecialFolder)
    }
    if ([string]::IsNullOrWhiteSpace($val)) {
        throw "Required user profile path '$EnvVarName' is not set."
    }

    $full = [System.IO.Path]::GetFullPath($val.TrimEnd('\'))
    $root = [System.IO.Path]::GetPathRoot($full).TrimEnd('\')
    if ($full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing unsafe root path '$full' for '$EnvVarName'."
    }
    return $full
}

function Resolve-PosixRoot {
    <#
    .SYNOPSIS
        Resolves and validates customizable Cygwin or MSYS2 home directories.
    .DESCRIPTION
        Precedence: explicit CLI switch -> ordered environment variables -> standard candidate paths.
        Rejects drive roots, C:\tls root, protected Windows/driver directories, and existing directories
        that lack required runtime marker binaries (e.g., bin\cygwin1.dll or usr\bin\pacman.exe).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)][string]$ExplicitRoot,
        [Parameter(Mandatory = $true)][string[]]$EnvVarNames,
        [Parameter(Mandatory = $true)][string[]]$CandidatePaths,
        [Parameter(Mandatory = $true)][string[]]$MarkerSubPaths,
        [Parameter(Mandatory = $true)][string]$ToolName
    )

    # 1. Select highest-priority configured or detected root path.
    $chosen = $ExplicitRoot
    if ([string]::IsNullOrWhiteSpace($chosen)) {
        foreach ($envName in $EnvVarNames) {
            $envVal = [Environment]::GetEnvironmentVariable($envName)
            if (-not [string]::IsNullOrWhiteSpace($envVal)) {
                $chosen = $envVal
                break
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($chosen)) {
        foreach ($cand in $CandidatePaths) {
            if (Test-PathSafe -Path $cand) {
                $chosen = $cand
                break
            }
        }
        if ([string]::IsNullOrWhiteSpace($chosen)) { $chosen = $CandidatePaths[0] }
    }

    # 2. Canonicalize and block unsafe top-level roots (including C:\tls shared toolchain root).
    $normalized = [System.IO.Path]::GetFullPath($chosen).TrimEnd('\')
    $driveRoot = [System.IO.Path]::GetPathRoot($normalized).TrimEnd('\')
    if ($normalized.Equals($driveRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
        $normalized.Equals('C:\tls', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing unsafe $ToolName root path '$normalized' (cannot target drive or C:\tls root)."
    }

    # 3. Refuse OS, profile, program, and driver subtrees even if overridden via env vars.
    foreach ($protectedPrefix in @('C:\Windows', 'C:\Users', 'C:\Program Files', 'C:\Program Files (x86)', 'C:\ProgramData', 'C:\tls\driver')) {
        if ($normalized.Equals($protectedPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or
            $normalized.StartsWith("$protectedPrefix\", [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing unsafe $ToolName root path '$normalized' (inside protected directory '$protectedPrefix')."
        }
    }

    # 4. Require at least one installation marker file whenever the target folder already exists.
    if (Test-PathSafe -Path $normalized) {
        $hasMarker = $false
        foreach ($marker in $MarkerSubPaths) {
            if (Test-PathSafe -Path (Join-Path $normalized $marker)) {
                $hasMarker = $true
                break
            }
        }
        if (-not $hasMarker) {
            throw "Directory '$normalized' does not appear to be a valid $ToolName installation (missing $($MarkerSubPaths -join ' or '))."
        }
    }

    return $normalized
}

function Invoke-SafeStep {
    <#
    .SYNOPSIS
        Fault-isolation boundary around each cleanup category so one failure cannot abort remaining steps.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Category,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )

    try {
        & $Action
    } catch {
        $script:ErrorCount++
        $msg = $_.Exception.Message
        Write-CacheLog "Step '$Category' failed: $msg" -Level ERROR
        Add-ReportRow -Category $Category -Target $Category -BeforeBytes 0 -AfterBytes 0 -Status "Failed: $msg"
    }
}

function Measure-DirectorySafe {
    <#
    .SYNOPSIS
        Returns directory byte/file counts using parallel prefetch cache when available, else live FastIO.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param([Parameter(Mandatory = $true)][string]$Path)

    if ($null -ne $script:PrefetchedStats -and $script:PrefetchedStats.ContainsKey($Path)) {
        $s = $script:PrefetchedStats[$Path]
    } else {
        $s = [WinClearCachesV2.FastIO]::MeasureDirectory($Path)
    }

    return [PSCustomObject]@{
        Bytes = [Int64]$s.Bytes
        Files = [Int64]$s.Files
        Inaccessible = [Int64]$s.Inaccessible
        Exists = [bool]$s.Exists
        IsReparse = [bool]$s.IsReparse
    }
}

function Add-ReportRow {
    <#
    .SYNOPSIS
        Appends a formatted metric row (human strings plus raw Int64 totals) to $script:ReportRows.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Category,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][Int64]$BeforeBytes,
        [Parameter(Mandatory = $true)][Int64]$AfterBytes,
        [Parameter(Mandatory = $true)][string]$Status
    )

    $reclaimed = [Math]::Max([Int64]0, ($BeforeBytes - $AfterBytes))
    $script:ReportRows.Add([PSCustomObject]@{
            Category = $Category
            Target = $Target
            Before = Format-ByteSize -Bytes $BeforeBytes
            After = Format-ByteSize -Bytes $AfterBytes
            Reclaimed = Format-ByteSize -Bytes $reclaimed
            RawBefore = $BeforeBytes
            RawSaved = $reclaimed
            Status = $Status
        })
}

function Remove-DirectoryContentsSafe {
    <#
    .SYNOPSIS
        Measures, enforces Drive C: and reparse-point guards, confirms via ShouldProcess, and cleans a directory.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory = $true)][string]$Category,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $false)][string]$Label = $Path,
        [Parameter(Mandatory = $false)][switch]$RemoveSelf,
        [Parameter(Mandatory = $false)][switch]$AllowNonCDrive
    )

    # Guard against redirected Windows folders unless caller explicitly opts in (Cygwin/MSYS2 custom roots).
    if (-not $AllowNonCDrive -and -not (Test-IsOnDriveC -Path $Path)) {
        Write-CacheLog "Skipping non-C: path '$Path' (use Cygwin/MSYS2 overrides for custom drives)." -Level WARN
        return [PSCustomObject]@{ BeforeBytes = [Int64]0; AfterBytes = [Int64]0; Status = 'Skipped (not on Drive C:)' }
    }

    $before = Measure-DirectorySafe -Path $Path
    if (-not $before.Exists) {
        return [PSCustomObject]@{ BeforeBytes = [Int64]0; AfterBytes = [Int64]0; Status = 'NotPresent' }
    }
    if ($before.IsReparse) {
        Write-CacheLog "Skipping reparse point (junction/symlink): $Path" -Level WARN
        return [PSCustomObject]@{ BeforeBytes = [Int64]0; AfterBytes = [Int64]0; Status = 'SkippedReparse' }
    }
    if ($before.Bytes -eq 0 -and $before.Files -eq 0 -and $before.Inaccessible -gt 0) {
        return [PSCustomObject]@{ BeforeBytes = [Int64]0; AfterBytes = [Int64]0; Status = 'Inaccessible' }
    }
    if ($before.Bytes -eq 0 -and $before.Files -eq 0 -and -not $RemoveSelf) {
        return [PSCustomObject]@{ BeforeBytes = [Int64]0; AfterBytes = [Int64]0; Status = 'AlreadyEmpty' }
    }
    if ($Analyze) {
        return [PSCustomObject]@{ BeforeBytes = $before.Bytes; AfterBytes = $before.Bytes; Status = 'Analyzed' }
    }

    $actionDesc = if ($RemoveSelf) { "Delete folder ($(Format-ByteSize -Bytes $before.Bytes))" } else { "Clear contents ($(Format-ByteSize -Bytes $before.Bytes))" }
    if (-not $PSCmdlet.ShouldProcess($Label, $actionDesc)) {
        return [PSCustomObject]@{ BeforeBytes = $before.Bytes; AfterBytes = $before.Bytes; Status = 'WhatIf/Skipped' }
    }

    $del = [WinClearCachesV2.FastIO]::DeleteDirectorySafe($Path, [bool]$RemoveSelf)
    if ($del.SkippedReparse -gt 0) {
        Write-CacheLog "$Label -> skipped $($del.SkippedReparse) child reparse point(s)." -Level WARN
    }
    if ($del.LockedOrFailed -gt 0) {
        Write-CacheLog "$Label -> $($del.LockedOrFailed) item(s) could not be removed ($($del.LastError))." -Level WARN
    }

    $after = if (Test-PathSafe -Path $Path) { Measure-DirectorySafe -Path $Path } else { [PSCustomObject]@{ Bytes = [Int64]0; Files = [Int64]0 } }
    $status = if ($del.LockedOrFailed -gt 0 -or $after.Bytes -gt 0 -or $after.Files -gt 0) {
        'Partial (in-use or locked items)'
    } elseif ($del.SkippedReparse -gt 0) {
        'Cleaned (reparse kept)'
    } else {
        'Cleaned'
    }

    $saved = [Math]::Max([Int64]0, ($before.Bytes - $after.Bytes))
    Write-CacheLog "[$Category] $Label -> reclaimed $(Format-ByteSize -Bytes $saved) ($status)" -Level OK
    return [PSCustomObject]@{ BeforeBytes = $before.Bytes; AfterBytes = $after.Bytes; Status = $status }
}

function Remove-MatchingFilesSafe {
    <#
    .SYNOPSIS
        Deletes pattern-matched files (optionally filtered by age and recursion) within Drive C: guardrails.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Category,
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string[]]$Patterns,
        [Parameter(Mandatory = $true)][string]$TargetLabel,
        [Parameter(Mandatory = $false)][int]$OlderThanDays = 0,
        [Parameter(Mandatory = $false)][switch]$Recurse,
        [Parameter(Mandatory = $false)][string]$PartialSuffix = 'in-use files skipped',
        [Parameter(Mandatory = $false)][switch]$AllowNonCDrive
    )

    if (-not $AllowNonCDrive -and -not (Test-IsOnDriveC -Path $Directory)) {
        Write-CacheLog "Skipping non-C: path '$Directory'." -Level WARN
        Add-ReportRow -Category $Category -Target $TargetLabel -BeforeBytes 0 -AfterBytes 0 -Status 'Skipped (not on Drive C:)'
        return
    }

    $scan = [WinClearCachesV2.FastIO]::MeasureMatchingFiles($Directory, $Patterns, $OlderThanDays, [bool]$Recurse)
    if ($scan.Bytes -eq 0 -and $scan.Files -eq 0) {
        $emptyStatus = if ($scan.Inaccessible -gt 0) { 'Inaccessible' } else { 'AlreadyEmpty' }
        Add-ReportRow -Category $Category -Target $TargetLabel -BeforeBytes 0 -AfterBytes 0 -Status $emptyStatus
        return
    }
    if ($Analyze) {
        $anStatus = if ($scan.Inaccessible -gt 0) { 'Analyzed (partial access)' } else { 'Analyzed' }
        Add-ReportRow -Category $Category -Target "$TargetLabel ($($scan.Files) files)" -BeforeBytes $scan.Bytes -AfterBytes $scan.Bytes -Status $anStatus
        return
    }
    if (-not $PSCmdlet.ShouldProcess("$Directory ($($scan.Files) matching files)", "Delete $(Format-ByteSize -Bytes $scan.Bytes)")) {
        Add-ReportRow -Category $Category -Target $TargetLabel -BeforeBytes $scan.Bytes -AfterBytes $scan.Bytes -Status 'WhatIf/Skipped'
        return
    }

    $hadError = $false
    $firstErr = $null
    foreach ($filePath in $scan.Paths) {
        try {
            Remove-Item -LiteralPath $filePath -Force -ErrorAction Stop
        } catch {
            $hadError = $true
            if ($null -eq $firstErr) { $firstErr = $_.Exception.Message }
        }
    }
    if ($hadError -and $firstErr) {
        Write-CacheLog "[$Category] Some files could not be deleted in '$Directory': $firstErr" -Level WARN
    }

    # Re-scan after deletion so locked/active DB files (e.g., Explorer iconcache) stay accurately accounted for.
    $after = [WinClearCachesV2.FastIO]::MeasureMatchingFiles($Directory, $Patterns, $OlderThanDays, [bool]$Recurse)
    $status = if ($hadError -or $after.Files -gt 0 -or $after.Bytes -gt 0) { "Partial ($PartialSuffix)" } else { 'Cleaned' }
    $saved = [Math]::Max([Int64]0, ($scan.Bytes - $after.Bytes))
    Write-CacheLog "[$Category] $TargetLabel -> reclaimed $(Format-ByteSize -Bytes $saved) ($status)" -Level OK
    Add-ReportRow -Category $Category -Target "$TargetLabel ($($scan.Files) files)" -BeforeBytes $scan.Bytes -AfterBytes $after.Bytes -Status $status
}

function Get-AppCacheSpec {
    <#
    .SYNOPSIS
        Builds target cache specifications for Electron/IDE apps and Chromium/Edge browser profiles.
    #>
    [CmdletBinding()]
    param()

    $ideSubs = @('Cache', 'Code Cache', 'GPUCache', 'DawnWebGPUCache', 'DawnGraphiteCache', 'CachedData', 'CachedExtensionVSIXs', 'WebStorage', 'Crashpad', 'logs')
    $browserProfileSubs = @('Cache', 'Code Cache', 'Service Worker', 'GPUCache')

    $specs = @(
        @{ Name = 'Antigravity IDE'; Root = (Join-Path $script:AppData 'Antigravity IDE'); Processes = @('Antigravity', 'Antigravity IDE'); SubDirs = $ideSubs },
        @{ Name = 'Antigravity'; Root = (Join-Path $script:AppData 'Antigravity'); Processes = @('Antigravity'); SubDirs = $ideSubs },
        @{ Name = 'VS Code'; Root = (Join-Path $script:AppData 'Code'); Processes = @('Code'); SubDirs = $ideSubs },
        @{ Name = 'Postman'; Root = (Join-Path $script:AppData 'Postman'); Processes = @('Postman'); SubDirs = @('Cache', 'Code Cache', 'GPUCache', 'Crashpad', 'logs') }
    )

    # Enumerate Default and 'Profile *' browser subdirectories while avoiding reparse points.
    foreach ($b in @(
            @{ Name = 'Chromium'; Root = (Join-Path $script:LocalAppData 'Chromium\User Data'); Processes = @('chrome', 'chromium') },
            @{ Name = 'Microsoft Edge'; Root = (Join-Path $script:LocalAppData 'Microsoft\Edge\User Data'); Processes = @('msedge', 'msedge_proxy') }
        )) {
        $subs = New-Object System.Collections.Generic.List[string]
        $subs.Add('GrShaderCache')
        $subs.Add('Crashpad')
        if ((Test-PathSafe -Path $b.Root) -and -not (Test-IsReparsePoint -Path $b.Root)) {
            $profileDirs = Get-ChildItem -LiteralPath $b.Root -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' }
            foreach ($pd in $profileDirs) {
                if (($pd.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    foreach ($ps in $browserProfileSubs) { $subs.Add((Join-Path $pd.Name $ps)) }
                }
            }
        }
        $specs += @{ Name = $b.Name; Root = $b.Root; Processes = $b.Processes; SubDirs = $subs.ToArray() }
    }
    return $specs
}

#endregion Helpers (Logging, Safety Guards, Sizing & Safe Deletion)

#region Cleanup Tasks

function Invoke-FolderTargetsCleanup {
    <#
    .SYNOPSIS
        Cleans standard temporary directories, POSIX /tmp, Electron updaters, and pattern-matched caches.
    .DESCRIPTION
        In -Extended mode, gracefully terminates WSL2 first so swap.vhdx locks under LocalAppData\Temp
        are released. Preserves existing folder targets on C: (and customizable CygwinRoot\tmp).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    if (-not $Analyze -and $Extended) {
        $wslCmd = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($wslCmd -and $PSCmdlet.ShouldProcess('WSL2 instances', 'Run wsl --shutdown before clearing LocalAppData\Temp')) {
            Write-CacheLog 'Shutting down WSL instances to release swap.vhdx locks...' -Level ACTION
            try {
                $wslOut = & $wslCmd.Source --shutdown 2>&1
                $wslExit = if (Test-Path Variable:\LASTEXITCODE) { $LASTEXITCODE } else { 0 }
                if ($wslExit -ne 0) { Write-CacheLog "wsl --shutdown exited ${wslExit}: $($wslOut -join ' ')" -Level WARN }
            } catch {
                Write-CacheLog "wsl --shutdown failed: $($_.Exception.Message)" -Level WARN
            }
        }
    }

    $targets = @(
        @{ Category = 'UserTemp'; Path = (Join-Path $script:LocalAppData 'Temp') },
        @{ Category = 'CygwinTemp'; Path = (Join-Path $script:ResolvedCygwinRoot 'tmp') },
        @{ Category = 'PackageCaches'; Path = (Join-Path $script:LocalAppData 'Yarn\Cache') },
        @{ Category = 'PackageCaches'; Path = (Join-Path $script:LocalAppData 'pnpm-cache') },
        @{ Category = 'GeminiRecordings'; Path = (Join-Path $script:UserProfile '.gemini\antigravity-ide\browser_recordings') },
        @{ Category = 'TerminalServerCache'; Path = (Join-Path $script:LocalAppData 'Microsoft\Terminal Server Client\Cache') },
        @{ Category = 'WindowsTemp'; Path = 'C:\Windows\Temp' },
        @{ Category = 'WER'; Path = 'C:\ProgramData\Microsoft\Windows\WER' }
    )

    foreach ($t in $targets) {
        # Only CygwinTemp may reside outside Drive C: when explicitly customized by user/env.
        $allowCustomDrive = ($t.Category -eq 'CygwinTemp')
        $r = Remove-DirectoryContentsSafe -Category $t.Category -Path $t.Path -AllowNonCDrive:$allowCustomDrive
        if ($t.Category -ne 'PackageCaches' -or $r.Status -ne 'NotPresent') {
            Add-ReportRow -Category $t.Category -Target $t.Path -BeforeBytes $r.BeforeBytes -AfterBytes $r.AfterBytes -Status $r.Status
        }
    }

    # Electron *-updater folders under LocalAppData
    $updaters = Get-ChildItem -LiteralPath $script:LocalAppData -Directory -Filter '*-updater' -ErrorAction SilentlyContinue | Sort-Object Name
    if (-not $updaters) {
        Add-ReportRow -Category 'Updaters' -Target "$($script:LocalAppData)\*-updater" -BeforeBytes 0 -AfterBytes 0 -Status 'NotPresent'
    } else {
        foreach ($dir in $updaters) {
            $r = Remove-DirectoryContentsSafe -Category 'Updaters' -Path $dir.FullName -RemoveSelf
            Add-ReportRow -Category 'Updaters' -Target $dir.FullName -BeforeBytes $r.BeforeBytes -AfterBytes $r.AfterBytes -Status $r.Status
        }
    }

    # Matching file patterns (downloads, gemini task logs, explorer dbs, kernel dumps)
    $downloadsPath = Join-Path $script:UserProfile 'Downloads'
    Remove-MatchingFilesSafe -Category 'PartialDownloads' -Directory $downloadsPath -Patterns @('*.part', '*.crdownload') -TargetLabel "$downloadsPath\*.part" -OlderThanDays 1

    $brainDir = Join-Path $script:UserProfile '.gemini\antigravity-ide\brain'
    if ((Test-PathSafe -Path $brainDir) -and -not (Test-IsReparsePoint -Path $brainDir)) {
        Remove-MatchingFilesSafe -Category 'GeminiRecordings' -Directory $brainDir -Patterns @('task-*.log') -TargetLabel "$brainDir\...\task-*.log" -Recurse
    }

    $explorerDir = Join-Path $script:LocalAppData 'Microsoft\Windows\Explorer'
    Remove-MatchingFilesSafe -Category 'ExplorerCache' -Directory $explorerDir -Patterns @('iconcache_*.db', 'thumbcache_*.db') -TargetLabel "$explorerDir\icon/thumbcache_*.db" -PartialSuffix 'Explorer locks active DB'

    Remove-MatchingFilesSafe -Category 'KernelDumps' -Directory 'C:\Windows\LiveKernelReports' -Patterns @('*.dmp', '*.hdmp', '*.mdmp') -TargetLabel 'C:\Windows\LiveKernelReports\*.dmp' -Recurse
}

function Invoke-PosixAndPackageToolCleanup {
    <#
    .SYNOPSIS
        Purges MSYS2 pacman package caches and prunes unreferenced pnpm content-addressable store items.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    # MSYS2 pacman cache
    $pkgCache = Join-Path $script:ResolvedMsys2Root 'var\cache\pacman\pkg'
    $pacmanExe = Join-Path $script:ResolvedMsys2Root 'usr\bin\pacman.exe'
    $beforePac = Measure-DirectorySafe -Path $pkgCache
    if (-not $beforePac.Exists) {
        Add-ReportRow -Category 'Msys2Cache' -Target $pkgCache -BeforeBytes 0 -AfterBytes 0 -Status 'NotPresent'
    } elseif ($beforePac.IsReparse) {
        Add-ReportRow -Category 'Msys2Cache' -Target $pkgCache -BeforeBytes 0 -AfterBytes 0 -Status 'SkippedReparse'
    } elseif ($Analyze) {
        Add-ReportRow -Category 'Msys2Cache' -Target $pkgCache -BeforeBytes $beforePac.Bytes -AfterBytes $beforePac.Bytes -Status 'Analyzed'
    } elseif ((Test-PathSafe -Path $pacmanExe) -and $beforePac.Bytes -gt 0) {
        if ($PSCmdlet.ShouldProcess($pkgCache, "Run pacman -Scc --noconfirm ($(Format-ByteSize -Bytes $beforePac.Bytes))")) {
            Write-CacheLog "Purging MSYS2 pacman cache via $pacmanExe -Scc..." -Level ACTION
            $origPath = $env:PATH
            $pacStatus = 'Cleaned (pacman -Scc)'
            try {
                # Temporarily prepend MSYS2 usr\bin so pacman resolves msys-2.0.dll cleanly regardless of host PATH.
                $env:PATH = "$(Join-Path $script:ResolvedMsys2Root 'usr\bin');$origPath"
                $pacOut = "y`ny`n" | & $pacmanExe -Scc --noconfirm 2>&1
                $pacExit = if (Test-Path Variable:\LASTEXITCODE) { $LASTEXITCODE } else { 0 }
                if ($pacExit -ne 0) {
                    $script:ErrorCount++
                    $pacStatus = "Warning (pacman exit $pacExit)"
                    Write-CacheLog "pacman -Scc exited ${pacExit}: $($pacOut -join ' ')" -Level WARN
                }
            } catch {
                $script:ErrorCount++
                $pacStatus = 'Failed (pacman error)'
                Write-CacheLog "pacman -Scc failed: $($_.Exception.Message)" -Level ERROR
            } finally {
                $env:PATH = $origPath
            }
            $afterPac = Measure-DirectorySafe -Path $pkgCache
            if ($pacStatus -eq 'Cleaned (pacman -Scc)' -and $afterPac.Bytes -gt 0) { $pacStatus = 'Partial' }
            Add-ReportRow -Category 'Msys2Cache' -Target $pkgCache -BeforeBytes $beforePac.Bytes -AfterBytes $afterPac.Bytes -Status $pacStatus
        } else {
            Add-ReportRow -Category 'Msys2Cache' -Target $pkgCache -BeforeBytes $beforePac.Bytes -AfterBytes $beforePac.Bytes -Status 'WhatIf/Skipped'
        }
    } else {
        $rPac = Remove-DirectoryContentsSafe -Category 'Msys2Cache' -Path $pkgCache -AllowNonCDrive
        Add-ReportRow -Category 'Msys2Cache' -Target $pkgCache -BeforeBytes $rPac.BeforeBytes -AfterBytes $rPac.AfterBytes -Status $rPac.Status
    }

    # pnpm store prune (prefers pnpm.exe or node + pnpm.mjs to avoid extensionless npm shims opening Windows Open-With dialogs)
    $pnpmStore = Join-Path $script:LocalAppData 'pnpm\package-manager-store'
    if (Test-PathSafe -Path $pnpmStore) {
        $beforePnpm = Measure-DirectorySafe -Path $pnpmStore
        if ($Analyze) {
            Add-ReportRow -Category 'PackageCaches' -Target "$pnpmStore (pnpm store prune)" -BeforeBytes $beforePnpm.Bytes -AfterBytes $beforePnpm.Bytes -Status 'Analyzed'
            return
        }

        $pnpmExe = Get-Command 'pnpm.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        $pnpmShim = Get-Command 'pnpm.cmd', 'pnpm.ps1', 'pnpm' -ErrorAction SilentlyContinue | Select-Object -First 1
        $nodeCmd = Get-Command 'node.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        $pnpmJs = $null

        if (-not $pnpmExe -and $pnpmShim) {
            $shimDir = Split-Path -Path $pnpmShim.Source -Parent
            foreach ($rel in @('node_modules\pnpm\bin\pnpm.mjs', 'node_modules\pnpm\bin\pnpm.cjs')) {
                $cand = Join-Path $shimDir $rel
                if (Test-PathSafe -Path $cand) {
                    $pnpmJs = $cand
                    if (-not $nodeCmd) {
                        $localNode = Join-Path $shimDir 'node.exe'
                        if (Test-PathSafe -Path $localNode) { $nodeCmd = Get-Command $localNode -ErrorAction SilentlyContinue }
                    }
                    break
                }
            }
        }

        if ($pnpmExe -or ($pnpmJs -and $nodeCmd)) {
            if ($PSCmdlet.ShouldProcess($pnpmStore, 'Run pnpm store prune')) {
                Write-CacheLog 'Pruning unreferenced packages from pnpm store...' -Level ACTION
                $pruneStatus = 'Cleaned'
                try {
                    $pruneOut = if ($pnpmExe) { & $pnpmExe.Source store prune 2>&1 } else { & $nodeCmd.Source $pnpmJs store prune 2>&1 }
                    $exitCode = if (Test-Path Variable:\LASTEXITCODE) { $LASTEXITCODE } else { 0 }
                    if ($exitCode -ne 0) {
                        $script:ErrorCount++
                        $pruneStatus = "Warning (exit $exitCode)"
                        Write-CacheLog "pnpm store prune exited ${exitCode}: $($pruneOut -join ' ')" -Level WARN
                    }
                } catch {
                    $script:ErrorCount++
                    $pruneStatus = 'Failed'
                    Write-CacheLog "pnpm store prune failed: $($_.Exception.Message)" -Level ERROR
                }
                $afterPnpm = Measure-DirectorySafe -Path $pnpmStore
                Add-ReportRow -Category 'PackageCaches' -Target "$pnpmStore (pnpm store prune)" -BeforeBytes $beforePnpm.Bytes -AfterBytes $afterPnpm.Bytes -Status $pruneStatus
            } else {
                Add-ReportRow -Category 'PackageCaches' -Target "$pnpmStore (pnpm store prune)" -BeforeBytes $beforePnpm.Bytes -AfterBytes $beforePnpm.Bytes -Status 'WhatIf/Skipped'
            }
        } else {
            Add-ReportRow -Category 'PackageCaches' -Target $pnpmStore -BeforeBytes $beforePnpm.Bytes -AfterBytes $beforePnpm.Bytes -Status 'Skipped (no runnable pnpm)'
        }
    }
}

function Invoke-AppCachesCleanup {
    <#
    .SYNOPSIS
        Audits and clears browser, IDE, and API-client cache folders while protecting active apps/DBs.
    .DESCRIPTION
        -Core skips an application entirely if its host process is running. -Extended cleans
        in-process cache folders but continues skipping active WebStorage and Service Worker DBs.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    foreach ($spec in (Get-AppCacheSpec)) {
        if (-not (Test-PathSafe -Path $spec.Root)) { continue }

        [Int64]$beforeTotal = 0
        [Int64]$afterTotal = 0
        $existingTargets = New-Object System.Collections.Generic.List[string]

        foreach ($sub in $spec.SubDirs) {
            $full = Join-Path $spec.Root $sub
            $m = Measure-DirectorySafe -Path $full
            if ($m.Exists -and -not $m.IsReparse -and $m.Bytes -gt 0) {
                $beforeTotal += $m.Bytes
                $existingTargets.Add($full)
            }
        }

        if ($spec.Name -eq 'Postman') {
            $partitionsDir = Join-Path $spec.Root 'Partitions'
            if ((Test-PathSafe -Path $partitionsDir) -and -not (Test-IsReparsePoint -Path $partitionsDir)) {
                foreach ($pRoot in (Get-ChildItem -LiteralPath $partitionsDir -Directory -ErrorAction SilentlyContinue)) {
                    if (($pRoot.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                    foreach ($cName in @('Cache', 'Code Cache', 'GPUCache')) {
                        $dcPath = Join-Path $pRoot.FullName $cName
                        $m = Measure-DirectorySafe -Path $dcPath
                        if ($m.Bytes -gt 0) {
                            $beforeTotal += $m.Bytes
                            $existingTargets.Add($dcPath)
                        }
                    }
                }
            }
        }

        if ($beforeTotal -eq 0) { continue }
        if ($Analyze) {
            Add-ReportRow -Category 'AppCaches' -Target "$($spec.Name) caches" -BeforeBytes $beforeTotal -AfterBytes $beforeTotal -Status 'Analyzed'
            continue
        }

        $isRunning = $false
        foreach ($procName in $spec.Processes) {
            if (Get-Process -Name $procName -ErrorAction SilentlyContinue) { $isRunning = $true; break }
        }
        if ($isRunning -and -not $Extended) {
            Write-CacheLog "Skipping '$($spec.Name)' caches because host process is running (close app or use -Extended)." -Level WARN
            Add-ReportRow -Category 'AppCaches' -Target "$($spec.Name) caches" -BeforeBytes $beforeTotal -AfterBytes $beforeTotal -Status 'Skipped (app running)'
            continue
        }

        $statuses = New-Object System.Collections.Generic.HashSet[string]
        foreach ($targetPath in $existingTargets) {
            # Even in -Extended, keep live WebStorage/Service Worker stores intact while the app holds locks/state.
            if ($isRunning -and ($targetPath -like '*\WebStorage' -or $targetPath -like '*\Service Worker')) {
                Write-CacheLog "[$($spec.Name)] Skipping live DB folder while running: $targetPath" -Level WARN
                $mSkipped = Measure-DirectorySafe -Path $targetPath
                $afterTotal += $mSkipped.Bytes
                $null = $statuses.Add('Partial (live WebStorage/SW kept)')
                continue
            }
            $r = Remove-DirectoryContentsSafe -Category 'AppCaches' -Path $targetPath
            $afterTotal += $r.AfterBytes
            $null = $statuses.Add($r.Status)
        }
        $finalStatus = if ($statuses.Contains('WhatIf/Skipped')) { 'WhatIf/Skipped' } elseif ($statuses.Contains('Partial (live WebStorage/SW kept)')) { 'Partial (live DB kept)' } elseif ($afterTotal -gt 0) { 'Partial' } else { 'Cleaned' }
        Add-ReportRow -Category 'AppCaches' -Target "$($spec.Name) caches" -BeforeBytes $beforeTotal -AfterBytes $afterTotal -Status $finalStatus
    }
}

function Invoke-RecycleBinCleanup {
    <#
    .SYNOPSIS
        Measures C:\$RECYCLE.BIN and empties Drive C:'s Recycle Bin when non-empty.
    .DESCRIPTION
        Uses Clear-RecycleBin when available (Windows workstations and Server Desktop Experience),
        and falls back cleanly to FastIO.DeleteDirectorySafe when Clear-RecycleBin or Shell COM is unavailable (Server Core).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    $recyclePath = 'C:\$RECYCLE.BIN'
    $before = Measure-DirectorySafe -Path $recyclePath
    if (-not $before.Exists) {
        Add-ReportRow -Category 'RecycleBin' -Target $recyclePath -BeforeBytes 0 -AfterBytes 0 -Status 'NotPresent'
        return
    }
    if ($Analyze) {
        Add-ReportRow -Category 'RecycleBin' -Target $recyclePath -BeforeBytes $before.Bytes -AfterBytes $before.Bytes -Status 'Analyzed'
        return
    }
    if ($before.Bytes -eq 0 -and $before.Files -eq 0) {
        Add-ReportRow -Category 'RecycleBin' -Target $recyclePath -BeforeBytes 0 -AfterBytes 0 -Status 'AlreadyEmpty'
        return
    }
    if ($PSCmdlet.ShouldProcess('Drive C: Recycle Bin', "Empty $(Format-ByteSize -Bytes $before.Bytes)")) {
        $rbFailed = $false
        $useFallback = ($null -eq (Get-Command 'Clear-RecycleBin' -ErrorAction SilentlyContinue))
        if (-not $useFallback) {
            try { Clear-RecycleBin -DriveLetter 'C' -Force -ErrorAction Stop } catch {
                $useFallback = $true
                Write-CacheLog "Clear-RecycleBin unavailable or failed ($($_.Exception.Message)); falling back to direct cleanup of $recyclePath." -Level WARN
            }
        } else {
            Write-CacheLog "Clear-RecycleBin cmdlet not available; using direct cleanup of $recyclePath." -Level INFO
        }
        if ($useFallback) {
            try {
                $rbDel = [WinClearCachesV2.FastIO]::DeleteDirectorySafe($recyclePath, $false)
                if ($rbDel.LockedOrFailed -gt 0) {
                    Write-CacheLog "$recyclePath -> $($rbDel.LockedOrFailed) item(s) could not be removed ($($rbDel.LastError))." -Level WARN
                }
            } catch {
                $rbFailed = $true
                $script:ErrorCount++
                Write-CacheLog "Recycle Bin direct cleanup failed: $($_.Exception.Message)" -Level ERROR
            }
        }
        $after = Measure-DirectorySafe -Path $recyclePath
        $rbStatus = if ($rbFailed) { 'Failed' } elseif ($after.Bytes -gt 0 -or $after.Files -gt 0) { 'Partial' } else { 'Cleaned' }
        Add-ReportRow -Category 'RecycleBin' -Target $recyclePath -BeforeBytes $before.Bytes -AfterBytes $after.Bytes -Status $rbStatus
    } else {
        Add-ReportRow -Category 'RecycleBin' -Target $recyclePath -BeforeBytes $before.Bytes -AfterBytes $before.Bytes -Status 'WhatIf/Skipped'
    }
}

function Invoke-WindowsUpdateCleanup {
    <#
    .SYNOPSIS
        Cleans Windows Update downloads, Delivery Optimization, CBS persist logs, and DISM WinSxS store.
    .DESCRIPTION
        Safely stops wuauserv/bits only if running and restores them in finally; invokes
        Dism.exe /Online /Cleanup-Image /StartComponentCleanup (plus /ResetBase in -Extended).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    $swDist = 'C:\Windows\SoftwareDistribution\Download'
    $doCache = 'C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization'
    $cbsDir = 'C:\Windows\Logs\CBS'
    $winSxS = 'C:\Windows\WinSxS'

    $mSw = Measure-DirectorySafe -Path $swDist
    $mDo = Measure-DirectorySafe -Path $doCache

    if ($Analyze) {
        Add-ReportRow -Category 'WindowsUpdate' -Target $swDist -BeforeBytes $mSw.Bytes -AfterBytes $mSw.Bytes -Status 'Analyzed'
        Add-ReportRow -Category 'WindowsUpdate' -Target $doCache -BeforeBytes $mDo.Bytes -AfterBytes $mDo.Bytes -Status 'Analyzed'
        $mCbs = [WinClearCachesV2.FastIO]::MeasureMatchingFiles($cbsDir, @('CbsPersist_*.log', 'CbsPersist_*.cab'), 0, $false)
        $cbsStatus = if ($mCbs.Bytes -eq 0 -and $mCbs.Files -eq 0) { 'AlreadyEmpty' } else { 'Analyzed' }
        Add-ReportRow -Category 'WindowsUpdate' -Target "$cbsDir\CbsPersist_* ($($mCbs.Files) files)" -BeforeBytes $mCbs.Bytes -AfterBytes $mCbs.Bytes -Status $cbsStatus
        $mSxSTemp = Measure-DirectorySafe -Path (Join-Path $winSxS 'Temp')
        Add-ReportRow -Category 'WindowsUpdate' -Target "$winSxS\Temp (+DISM WinSxS)" -BeforeBytes $mSxSTemp.Bytes -AfterBytes $mSxSTemp.Bytes -Status 'Analyzed (-Core/-Extended runs DISM)'
        return
    }

    # Surface reboot-pending state for diagnostics without aborting cleanup unnecessarily.
    foreach ($k in @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootInProgress',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
        )) {
        if (Test-PathSafe -Path $k) {
            Write-CacheLog "Registry flag '$k' is present; proceeding with cache and DISM cleanup." -Level WARN
            break
        }
    }

    if ($mSw.Bytes -gt 0 -or $mSw.Files -gt 0) {
        if ($PSCmdlet.ShouldProcess($swDist, "Stop wuauserv/bits, clear $(Format-ByteSize -Bytes $mSw.Bytes), restart services")) {
            $wuSvc = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
            $bitsSvc = Get-Service -Name 'bits' -ErrorAction SilentlyContinue
            $wuRunning = ($null -ne $wuSvc -and $wuSvc.Status -eq 'Running')
            $bitsRunning = ($null -ne $bitsSvc -and $bitsSvc.Status -eq 'Running')
            $swDel = $null; $swFailed = $false

            try {
                if ($wuRunning) { Stop-Service -Name 'wuauserv' -Force -ErrorAction Stop }
                if ($bitsRunning) { Stop-Service -Name 'bits' -Force -ErrorAction Stop }
                $swDel = [WinClearCachesV2.FastIO]::DeleteDirectorySafe($swDist, $false)
            } catch {
                $swFailed = $true
                $script:ErrorCount++
                Write-CacheLog "SoftwareDistribution cleanup failed: $($_.Exception.Message)" -Level ERROR
            } finally {
                if ($bitsRunning) {
                    try { Start-Service -Name 'bits' -ErrorAction Stop } catch {
                        $script:ErrorCount++
                        Write-CacheLog "CRITICAL: Failed to restart 'bits': $($_.Exception.Message)" -Level ERROR
                    }
                }
                if ($wuRunning) {
                    try { Start-Service -Name 'wuauserv' -ErrorAction Stop } catch {
                        $script:ErrorCount++
                        Write-CacheLog "CRITICAL: Failed to restart 'wuauserv': $($_.Exception.Message)" -Level ERROR
                    }
                }
            }
            $afterSw = Measure-DirectorySafe -Path $swDist
            $swStatus = if ($swFailed) { 'Failed' } elseif (($null -ne $swDel -and $swDel.LockedOrFailed -gt 0) -or $afterSw.Bytes -gt 0) { 'Partial' } else { 'Cleaned' }
            Add-ReportRow -Category 'WindowsUpdate' -Target $swDist -BeforeBytes $mSw.Bytes -AfterBytes $afterSw.Bytes -Status $swStatus
        } else {
            Add-ReportRow -Category 'WindowsUpdate' -Target $swDist -BeforeBytes $mSw.Bytes -AfterBytes $mSw.Bytes -Status 'WhatIf/Skipped'
        }
    }

    if ($mDo.Bytes -gt 0) {
        if ($PSCmdlet.ShouldProcess($doCache, "Clear Delivery Optimization cache ($(Format-ByteSize -Bytes $mDo.Bytes))")) {
            $doFailed = $false
            if (Get-Command 'Delete-DeliveryOptimizationCache' -ErrorAction SilentlyContinue) {
                $prevProg = $ProgressPreference
                try {
                    $ProgressPreference = 'SilentlyContinue'
                    $null = Delete-DeliveryOptimizationCache -Force -ErrorAction Stop
                } catch {
                    $doFailed = $true; $script:ErrorCount++
                    Write-CacheLog "Delete-DeliveryOptimizationCache failed: $($_.Exception.Message)" -Level WARN
                } finally {
                    $ProgressPreference = $prevProg
                }
            }
            $afterDo = Measure-DirectorySafe -Path $doCache
            $doStatus = if ($doFailed) { 'Failed' } elseif ($afterDo.Bytes -gt 0) { 'Partial (service logs kept)' } else { 'Cleaned' }
            Add-ReportRow -Category 'WindowsUpdate' -Target $doCache -BeforeBytes $mDo.Bytes -AfterBytes $afterDo.Bytes -Status $doStatus
        } else {
            Add-ReportRow -Category 'WindowsUpdate' -Target $doCache -BeforeBytes $mDo.Bytes -AfterBytes $mDo.Bytes -Status 'WhatIf/Skipped'
        }
    }

    Remove-MatchingFilesSafe -Category 'WindowsUpdate' -Directory $cbsDir -Patterns @('CbsPersist_*.log', 'CbsPersist_*.cab') -TargetLabel "$cbsDir\CbsPersist_*"

    $dismArgs = @('/Online', '/Cleanup-Image', '/StartComponentCleanup')
    if ($Extended) { $dismArgs += '/ResetBase' }
    $dismCmd = "Dism.exe $($dismArgs -join ' ')"
    if ($PSCmdlet.ShouldProcess($winSxS, $dismCmd)) {
        $freeBeforeDism = Get-DriveCFreeSpace
        Write-CacheLog "Running $dismCmd (live progress below; may take 5-20+ minutes)..." -Level ACTION
        $proc = Start-Process -FilePath 'Dism.exe' -ArgumentList $dismArgs -NoNewWindow -Wait -PassThru
        if ($null -eq $proc) {
            $script:ErrorCount++
            Write-CacheLog 'Failed to launch Dism.exe.' -Level ERROR
            Add-ReportRow -Category 'WindowsUpdate' -Target "$winSxS ($dismCmd)" -BeforeBytes 0 -AfterBytes 0 -Status 'Failed (process start)'
            return
        }
        # DISM reports space savings indirectly via physical C: free delta rather than a before/after folder diff.
        $dismFreed = [Math]::Max([Int64]0, ((Get-DriveCFreeSpace) - $freeBeforeDism))
        if ($proc.ExitCode -eq 0 -or $proc.ExitCode -eq 3010) {
            Write-CacheLog "DISM completed (exit $($proc.ExitCode), freed $(Format-ByteSize -Bytes $dismFreed) on C:)." -Level OK
            $st = if ($proc.ExitCode -eq 3010) { 'Cleaned (reboot recommended)' } else { 'Cleaned (physical C: delta)' }
            Add-ReportRow -Category 'WindowsUpdate' -Target "$winSxS ($dismCmd)" -BeforeBytes $dismFreed -AfterBytes 0 -Status $st
        } else {
            $script:ErrorCount++
            Write-CacheLog "DISM exited with code $($proc.ExitCode)." -Level ERROR
            Add-ReportRow -Category 'WindowsUpdate' -Target "$winSxS ($dismCmd)" -BeforeBytes 0 -AfterBytes 0 -Status "Failed (exit $($proc.ExitCode))"
        }
    } else {
        Add-ReportRow -Category 'WindowsUpdate' -Target "$winSxS ($dismCmd)" -BeforeBytes 0 -AfterBytes 0 -Status 'WhatIf/Skipped'
    }
}

#endregion Cleanup Tasks

#region Main (Usage Help, Root Resolution, Prefetch, Task Dispatch & Summary)

if ($Help -or (-not ($Analyze -or $Core -or $Extended))) {
    Write-Host @'
win_clearcaches.ps1 - Drive C: Cache & Windows Servicing Cleanup (Run as Administrator)

MODES:
  .\win_clearcaches.ps1 -Analyze    Read-only size audit across all targets
  .\win_clearcaches.ps1 -Core       Safe cleanup (temp, caches, updates, DISM /StartComponentCleanup; skips running apps)
  .\win_clearcaches.ps1 -Extended   Everything in -Core + wsl --shutdown, running app caches, and DISM /ResetBase

OPTIONS:
  -CygwinRoot <dir>   Override Cygwin home (or set $env:CYGWIN_HOME / $env:CYGWIN_ROOT)
  -Msys2Root <dir>    Override MSYS2 home  (or set $env:MSYS_HOME / $env:MSYS2_HOME)
  -LogPath <file>     Append log output to file
  -WhatIf / -Confirm  Preview or confirm actions before executing
'@ -ForegroundColor Cyan
    exit 0
}

$modeName = if ($Analyze) { 'Analyze' } elseif ($Extended) { 'Extended' } else { 'Core' }
$freeBefore = Get-DriveCFreeSpace

try {
    # 1. Resolve and validate profile paths and custom/default POSIX toolchain roots.
    $script:LocalAppData = Get-ValidatedEnvPath -EnvVarName 'LOCALAPPDATA' -FallbackSpecialFolder ([System.Environment+SpecialFolder]::LocalApplicationData)
    $script:AppData = Get-ValidatedEnvPath -EnvVarName 'APPDATA' -FallbackSpecialFolder ([System.Environment+SpecialFolder]::ApplicationData)
    $script:UserProfile = Get-ValidatedEnvPath -EnvVarName 'USERPROFILE' -FallbackSpecialFolder ([System.Environment+SpecialFolder]::UserProfile)

    $script:ResolvedCygwinRoot = Resolve-PosixRoot -ExplicitRoot $CygwinRoot -EnvVarNames @('CYGWIN_HOME', 'CYGWIN_ROOT') -CandidatePaths @('C:\tls\cygwin', 'C:\cygwin64', 'D:\cygwin64') -MarkerSubPaths @('bin\cygwin1.dll') -ToolName 'Cygwin'
    $script:ResolvedMsys2Root = Resolve-PosixRoot -ExplicitRoot $Msys2Root -EnvVarNames @('MSYS_HOME', 'MSYS2_HOME', 'MSYS2_ROOT') -CandidatePaths @('C:\tls\msys2', 'C:\msys64', 'D:\msys64') -MarkerSubPaths @('usr\bin\pacman.exe', 'usr\bin\msys-2.0.dll') -ToolName 'MSYS2'

    Write-CacheLog "Starting win_clearcaches.ps1 (Mode=$modeName, WhatIf=$WhatIfPreference)" -Level INFO
    Write-CacheLog "POSIX roots -> Cygwin='$($script:ResolvedCygwinRoot)' | MSYS2='$($script:ResolvedMsys2Root)'" -Level INFO
    Write-CacheLog "Drive C: free before: $(Format-ByteSize -Bytes $freeBefore)" -Level INFO

    # 2. In read-only/preview modes, batch-measure directories in parallel once up front.
    if ($Analyze -or $WhatIfPreference) {
        $prefetch = New-Object System.Collections.Generic.List[string]
        foreach ($p in @(
                (Join-Path $script:LocalAppData 'Temp'),
                (Join-Path $script:ResolvedCygwinRoot 'tmp'),
                (Join-Path $script:ResolvedMsys2Root 'var\cache\pacman\pkg'),
                (Join-Path $script:LocalAppData 'Yarn\Cache'),
                (Join-Path $script:LocalAppData 'pnpm-cache'),
                (Join-Path $script:LocalAppData 'pnpm\package-manager-store'),
                (Join-Path $script:UserProfile '.gemini\antigravity-ide\browser_recordings'),
                (Join-Path $script:LocalAppData 'Microsoft\Terminal Server Client\Cache'),
                'C:\$RECYCLE.BIN', 'C:\Windows\Temp', 'C:\ProgramData\Microsoft\Windows\WER',
                'C:\Windows\SoftwareDistribution\Download',
                'C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization',
                'C:\Windows\WinSxS\Temp'
            )) { $prefetch.Add($p) }

        Get-ChildItem -LiteralPath $script:LocalAppData -Directory -Filter '*-updater' -ErrorAction SilentlyContinue |
            ForEach-Object { $prefetch.Add($_.FullName) }
        foreach ($spec in (Get-AppCacheSpec)) {
            foreach ($s in $spec.SubDirs) { $prefetch.Add((Join-Path $spec.Root $s)) }
        }
        $script:PrefetchedStats = [WinClearCachesV2.FastIO]::MeasureDirectoriesBatch($prefetch.ToArray())
    }

    # 3. Execute cleanup tasks sequentially within isolated error-capturing step wrappers.
    Invoke-SafeStep -Category 'FolderTargets' -Action { Invoke-FolderTargetsCleanup }
    Invoke-SafeStep -Category 'PosixAndPkg'   -Action { Invoke-PosixAndPackageToolCleanup }
    Invoke-SafeStep -Category 'AppCaches'     -Action { Invoke-AppCachesCleanup }
    Invoke-SafeStep -Category 'RecycleBin'    -Action { Invoke-RecycleBinCleanup }
    Invoke-SafeStep -Category 'WindowsUpdate' -Action { Invoke-WindowsUpdateCleanup }
} catch {
    $script:ErrorCount++
    Write-CacheLog "Startup/configuration error: $($_.Exception.Message)" -Level ERROR
} finally {
    # 4. Always emit summary report, Drive C: physical delta, and persistent log file.
    $freeAfter = Get-DriveCFreeSpace

    Write-Host ''
    Write-Host '=== Summary ===' -ForegroundColor Cyan
    if ($script:ReportRows.Count -gt 0) {
        $script:ReportRows |
            Format-Table -Property Category, Target, Before, After, Reclaimed, Status -AutoSize |
            Out-String -Width 220 |
            Write-Host
    }

    [Int64]$sumScanned = 0
    [Int64]$sumSaved = 0
    foreach ($row in $script:ReportRows) {
        $sumScanned += [Int64]$row.RawBefore
        $sumSaved += [Int64]$row.RawSaved
    }
    $driveDelta = [Math]::Max([Int64]0, ($freeAfter - $freeBefore))

    Write-CacheLog "Total scanned across targets        : $(Format-ByteSize -Bytes $sumScanned)" -Level INFO
    Write-CacheLog "Total reclaimed (target file sum)   : $(Format-ByteSize -Bytes $sumSaved)" -Level OK
    Write-CacheLog "Drive C: free before / after / delta: $(Format-ByteSize -Bytes $freeBefore) -> $(Format-ByteSize -Bytes $freeAfter) (+$(Format-ByteSize -Bytes $driveDelta))" -Level OK

    Save-LogFile -Path $LogPath
}

if ($script:ErrorCount -gt 0) {
    Write-CacheLog "Completed with $($script:ErrorCount) error(s). Review summary/logs above." -Level ERROR
    exit 1
}

#endregion Main (Usage Help, Root Resolution, Prefetch, Task Dispatch & Summary)
